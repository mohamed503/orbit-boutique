-- ============================================================================
-- Migration 055: v8.4.1-P1 CGNAT-Safe Rate-Limit Fingerprint & Bounded Pruning
-- ============================================================================
-- Idempotent migration (safe to run multiple times).
-- Fixes:
--   1) Libyan mobile carriers (Libyana / Almadar) place many concurrent shoppers
--      behind shared CGNAT IPv4 addresses. Combining trusted client IP with a
--      bounded User-Agent hash isolates distinct shopper devices behind CGNAT
--      while keeping x-real-ip tamper-proof against cf-connecting-ip rotation
--      and preserving per-store global flood caps.
--   2) Upgrades enforce_rpc_rate_limit probabilistic cleanup to a bounded batch
--      DELETE (LIMIT 500) to avoid long table locks during traffic spikes.
-- ============================================================================

BEGIN;

CREATE INDEX IF NOT EXISTS idx_rpc_rate_limits_window_start
  ON public.rpc_rate_limits (window_start);

CREATE OR REPLACE FUNCTION public._rate_limit_client_fp(p_scope TEXT DEFAULT '')
RETURNS TEXT
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ip  TEXT;
  v_hdr JSONB := '{}'::jsonb;
  v_ua  TEXT := '';
BEGIN
  BEGIN
    v_hdr := COALESCE(NULLIF(current_setting('request.headers', true), '')::jsonb, '{}'::jsonb);
  EXCEPTION WHEN OTHERS THEN
    v_hdr := '{}'::jsonb;
  END;
  v_ua := left(btrim(COALESCE(v_hdr->>'user-agent', '')), 160);

  v_ip := public._extract_trusted_client_ip();
  IF v_ip IS NOT NULL AND btrim(v_ip) <> '' THEN
    IF v_ua <> '' THEN
      RETURN 'cgnat:' || substr(md5(btrim(v_ip) || '|' || v_ua), 1, 16);
    END IF;
    RETURN 'ip:' || substr(md5(btrim(v_ip)), 1, 16);
  END IF;

  RETURN 'fp:' || substr(md5(v_ua || '|' || COALESCE(p_scope, '')), 1, 16);
END;
$$;

REVOKE ALL ON FUNCTION public._rate_limit_client_fp(TEXT) FROM PUBLIC;

CREATE OR REPLACE FUNCTION public.enforce_rpc_rate_limit(
  p_bucket         TEXT,
  p_max_calls      INTEGER,
  p_window_seconds INTEGER
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_count INTEGER;
BEGIN
  IF p_bucket IS NULL OR char_length(p_bucket) = 0 OR p_max_calls < 1 OR p_window_seconds < 1 THEN
    RETURN true;
  END IF;

  -- Bounded batch cleanup (~5% of calls, max 500 rows) keeps rpc_rate_limits lean without lock spikes
  IF random() < 0.05 THEN
    DELETE FROM public.rpc_rate_limits
    WHERE ctid IN (
      SELECT ctid
      FROM public.rpc_rate_limits
      WHERE window_start < now() - interval '1 hour'
      LIMIT 500
    );
  END IF;

  INSERT INTO public.rpc_rate_limits (bucket, window_start, call_count)
  VALUES (left(p_bucket, 180), now(), 1)
  ON CONFLICT (bucket) DO UPDATE
  SET
    window_start = CASE
      WHEN public.rpc_rate_limits.window_start + make_interval(secs => p_window_seconds) <= now()
        THEN now()
      ELSE public.rpc_rate_limits.window_start
    END,
    call_count = CASE
      WHEN public.rpc_rate_limits.window_start + make_interval(secs => p_window_seconds) <= now()
        THEN 1
      ELSE public.rpc_rate_limits.call_count + 1
    END
  RETURNING call_count INTO v_count;

  RETURN v_count <= p_max_calls;
END;
$$;

REVOKE ALL ON FUNCTION public.enforce_rpc_rate_limit(TEXT, INTEGER, INTEGER) FROM PUBLIC, anon, authenticated;

COMMIT;
