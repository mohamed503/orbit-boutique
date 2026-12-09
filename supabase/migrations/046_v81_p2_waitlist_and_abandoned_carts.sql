-- ============================================================================
-- Orbit Boutique Women — Migration 046 (v8.1-P2)
-- Variant Back-in-Stock Waitlist & Abandoned Cart Recovery
-- ============================================================================
-- Guardrails:
--   1. Append-only & 100% idempotent (001-045 untouched).
--   2. Zero writes to journal_entries, stock_movements, or treasuries.
--   3. NUMERIC(15,3) LYD precision, Africa/Tripoli timezone.
--   4. Zero cost_price / moving_avg_cost exposure; strict RBAC & rate limiting.
--   5. Zero unindexed foreign keys; Free-Tier safe UPSERT per checkout session.
-- ============================================================================

BEGIN;

-- ============================================================================
-- PART A: Variant Back-in-Stock Waitlist Table + Indexes + RLS
-- ============================================================================
CREATE TABLE IF NOT EXISTS public.variant_waitlist (
  id                 UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id      UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  variant_id         UUID NOT NULL REFERENCES public.product_variants(id) ON DELETE CASCADE,
  customer_phone     TEXT NOT NULL CHECK (char_length(btrim(customer_phone)) BETWEEN 7 AND 30),
  customer_name      TEXT,
  status             TEXT NOT NULL DEFAULT 'waiting' CHECK (status IN ('waiting', 'notified', 'converted')),
  converted_order_id UUID REFERENCES public.orders(id) ON DELETE SET NULL,
  created_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
  notified_at        TIMESTAMPTZ
);

-- Full FK coverage (non-partial indexes for every FK) + operational access paths
CREATE INDEX IF NOT EXISTS idx_variant_waitlist_rest_status_created
  ON public.variant_waitlist (restaurant_id, status, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_variant_waitlist_variant_status
  ON public.variant_waitlist (variant_id, status);

CREATE INDEX IF NOT EXISTS idx_variant_waitlist_converted_order
  ON public.variant_waitlist (converted_order_id);

-- Deduplicate active waiting requests per (restaurant, variant, normalized phone)
CREATE UNIQUE INDEX IF NOT EXISTS uq_variant_waitlist_active_phone
  ON public.variant_waitlist (restaurant_id, variant_id, customer_phone)
  WHERE status = 'waiting';

ALTER TABLE public.variant_waitlist ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.variant_waitlist FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.variant_waitlist TO authenticated;
GRANT ALL ON public.variant_waitlist TO service_role;

DROP POLICY IF EXISTS variant_waitlist_staff_read ON public.variant_waitlist;
CREATE POLICY variant_waitlist_staff_read ON public.variant_waitlist
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager', 'cashier']));

-- ============================================================================
-- PART B: Abandoned Carts Table + Indexes + RLS
-- ============================================================================
CREATE TABLE IF NOT EXISTS public.abandoned_carts (
  id                 UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id      UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  session_token      TEXT NOT NULL CHECK (char_length(btrim(session_token)) BETWEEN 8 AND 128),
  customer_phone     TEXT CHECK (customer_phone IS NULL OR char_length(btrim(customer_phone)) <= 30),
  customer_name      TEXT,
  items              JSONB NOT NULL DEFAULT '[]'::jsonb,
  subtotal           NUMERIC(15,3) NOT NULL DEFAULT 0.000 CHECK (subtotal >= 0),
  campaign_code      TEXT,
  status             TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'reminded_1h', 'reminded_24h', 'recovered', 'expired')),
  recovered_order_id UUID REFERENCES public.orders(id) ON DELETE SET NULL,
  reminded_1h_at     TIMESTAMPTZ,
  reminded_24h_at    TIMESTAMPTZ,
  recovered_at       TIMESTAMPTZ,
  created_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT uq_abandoned_carts_rest_session UNIQUE (restaurant_id, session_token)
);

-- Full FK coverage (non-partial) + 1h/24h queue & phone lookup indexes
CREATE INDEX IF NOT EXISTS idx_abandoned_carts_rest_status_updated
  ON public.abandoned_carts (restaurant_id, status, updated_at DESC);

CREATE INDEX IF NOT EXISTS idx_abandoned_carts_rest_phone
  ON public.abandoned_carts (restaurant_id, customer_phone);

CREATE INDEX IF NOT EXISTS idx_abandoned_carts_recovered_order
  ON public.abandoned_carts (recovered_order_id);

ALTER TABLE public.abandoned_carts ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.abandoned_carts FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.abandoned_carts TO authenticated;
GRANT ALL ON public.abandoned_carts TO service_role;

DROP POLICY IF EXISTS abandoned_carts_staff_read ON public.abandoned_carts;
CREATE POLICY abandoned_carts_staff_read ON public.abandoned_carts
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager', 'cashier']));

-- ============================================================================
-- PART C: Public Rate-Limited Waitlist RPC (join_variant_waitlist)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.join_variant_waitlist(
  p_restaurant_id  UUID,
  p_variant_id     UUID,
  p_customer_phone TEXT,
  p_customer_name  TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_norm_phone TEXT := public._normalize_libyan_phone(p_customer_phone);
  v_clean_name TEXT := left(NULLIF(btrim(COALESCE(p_customer_name, '')), ''), 120);
  v_fp         TEXT;
  v_rl_key     TEXT;
  v_var        RECORD;
  v_existing   UUID;
  v_wl_id      UUID;
BEGIN
  IF p_restaurant_id IS NULL OR p_variant_id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'بيانات الصنف غير مكتملة');
  END IF;

  IF NOT (v_norm_phone ~ '^09[1-5][0-9]{7}$') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'يرجى إدخال رقم هاتف ليبي صحيح (091 / 092 / 094 / 093)');
  END IF;

  -- Rate limiting (per-client + null-IP fallback + global store cap)
  v_fp := public._rate_limit_client_fp('');
  v_rl_key := 'join_waitlist:' || p_restaurant_id::text || ':' || v_fp;
  IF NOT public.enforce_rpc_rate_limit(v_rl_key, 15, 60) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'محاولات كثيرة — يرجى الانتظار دقيقة');
  END IF;

  IF v_fp LIKE 'fp:%' THEN
    IF NOT public.enforce_rpc_rate_limit('join_waitlist:' || p_restaurant_id::text || ':null_ip_store', 40, 60) THEN
      RETURN jsonb_build_object('ok', false, 'error', 'محاولات كثيرة — يرجى الانتظار دقيقة');
    END IF;
  END IF;

  IF NOT public.enforce_rpc_rate_limit('join_waitlist:' || p_restaurant_id::text || ':global', 120, 60) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'المتجر مزدحم حالياً — يرجى المحاولة بعد لحظة');
  END IF;

  -- Verify active restaurant and active variant (strictly no cost columns selected)
  SELECT pv.id, pv.stock_qty, pv.is_active, r.is_active AS rest_active
    INTO v_var
    FROM public.product_variants pv
    JOIN public.restaurants r ON r.id = pv.restaurant_id
   WHERE pv.id = p_variant_id
     AND pv.restaurant_id = p_restaurant_id;

  IF NOT FOUND OR NOT COALESCE(v_var.rest_active, false) OR NOT COALESCE(v_var.is_active, false) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'هذا الخيار غير متاح حالياً');
  END IF;

  IF COALESCE(v_var.stock_qty, 0) > 0 THEN
    RETURN jsonb_build_object(
      'ok', false,
      'code', 'in_stock',
      'error', 'هذا المقاس متوفر حالياً بالمخزون — يمكنك إضافته مباشرة للسلة'
    );
  END IF;

  SELECT vw.id INTO v_existing
    FROM public.variant_waitlist vw
   WHERE vw.restaurant_id = p_restaurant_id
     AND vw.variant_id = p_variant_id
     AND vw.customer_phone = v_norm_phone
     AND vw.status = 'waiting'
   LIMIT 1;

  IF v_existing IS NOT NULL THEN
    IF v_clean_name IS NOT NULL THEN
      UPDATE public.variant_waitlist
         SET customer_name = v_clean_name
       WHERE id = v_existing;
    END IF;
    RETURN jsonb_build_object(
      'ok', true,
      'waitlist_id', v_existing,
      'already_waiting', true,
      'status', 'waiting',
      'customer_phone', v_norm_phone
    );
  END IF;

  INSERT INTO public.variant_waitlist (
    restaurant_id, variant_id, customer_phone, customer_name, status
  )
  VALUES (
    p_restaurant_id, p_variant_id, v_norm_phone, v_clean_name, 'waiting'
  )
  RETURNING id INTO v_wl_id;

  RETURN jsonb_build_object(
    'ok', true,
    'waitlist_id', v_wl_id,
    'already_waiting', false,
    'status', 'waiting',
    'customer_phone', v_norm_phone
  );
END;
$$;

REVOKE ALL ON FUNCTION public.join_variant_waitlist(UUID, UUID, TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.join_variant_waitlist(UUID, UUID, TEXT, TEXT) TO anon, authenticated;

-- ============================================================================
-- PART D: Staff Waitlist Match & Status RPCs
--   Matches variants where stock_qty > 0 (e.g. right after post_purchase_invoice)
--   with waiting customers. Zero cost_price / moving_avg_cost exposure.
-- ============================================================================
CREATE OR REPLACE FUNCTION public.list_restocked_waitlist_matches(
  p_restaurant_id       UUID,
  p_include_all_waiting BOOLEAN DEFAULT false
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_restocked_cnt INTEGER := 0;
  v_waiting_cnt   INTEGER := 0;
  v_notified_cnt  INTEGER := 0;
  v_converted_cnt INTEGER := 0;
  v_items         JSONB := '[]'::jsonb;
BEGIN
  IF p_restaurant_id IS NULL THEN
    RAISE EXCEPTION 'restaurant_id is required';
  END IF;

  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager', 'cashier']) THEN
    RAISE EXCEPTION 'FORBIDDEN: staff role required';
  END IF;

  SELECT
    COUNT(*) FILTER (WHERE vw.status = 'waiting' AND COALESCE(pv.stock_qty, 0) > 0),
    COUNT(*) FILTER (WHERE vw.status = 'waiting'),
    COUNT(*) FILTER (WHERE vw.status = 'notified'),
    COUNT(*) FILTER (WHERE vw.status = 'converted')
    INTO v_restocked_cnt, v_waiting_cnt, v_notified_cnt, v_converted_cnt
    FROM public.variant_waitlist vw
    JOIN public.product_variants pv ON pv.id = vw.variant_id
   WHERE vw.restaurant_id = p_restaurant_id;

  SELECT COALESCE(jsonb_agg(row_obj), '[]'::jsonb)
    INTO v_items
    FROM (
      SELECT jsonb_build_object(
        'id', vw.id,
        'variant_id', vw.variant_id,
        'product_id', pv.product_id,
        'product_name', COALESCE(p.name, ''),
        'sku', COALESCE(pv.sku, ''),
        'size', COALESCE(pv.size, ''),
        'color', COALESCE(pv.color, ''),
        'price', ROUND(COALESCE(pv.price, 0)::numeric, 3),
        'stock_qty', COALESCE(pv.stock_qty, 0),
        'is_restocked', (COALESCE(pv.stock_qty, 0) > 0),
        'customer_phone', vw.customer_phone,
        'customer_name', COALESCE(vw.customer_name, ''),
        'status', vw.status,
        'converted_order_id', vw.converted_order_id,
        'created_at', vw.created_at,
        'notified_at', vw.notified_at
      ) AS row_obj
        FROM public.variant_waitlist vw
        JOIN public.product_variants pv ON pv.id = vw.variant_id
        JOIN public.products p ON p.id = pv.product_id
       WHERE vw.restaurant_id = p_restaurant_id
         AND (
           COALESCE(p_include_all_waiting, false) = true
           OR (vw.status = 'waiting' AND COALESCE(pv.stock_qty, 0) > 0)
         )
       ORDER BY
         (vw.status = 'waiting' AND COALESCE(pv.stock_qty, 0) > 0) DESC,
         (vw.status = 'waiting') DESC,
         vw.created_at DESC
       LIMIT 200
    ) s;

  RETURN jsonb_build_object(
    'ok', true,
    'restocked_waiting_count', v_restocked_cnt,
    'total_waiting_count', v_waiting_cnt,
    'notified_count', v_notified_cnt,
    'converted_count', v_converted_cnt,
    'items', v_items
  );
END;
$$;

REVOKE ALL ON FUNCTION public.list_restocked_waitlist_matches(UUID, BOOLEAN) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_restocked_waitlist_matches(UUID, BOOLEAN) TO authenticated;

CREATE OR REPLACE FUNCTION public.mark_waitlist_entry_status(
  p_restaurant_id      UUID,
  p_waitlist_id        UUID,
  p_status             TEXT,
  p_converted_order_id UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_status TEXT := lower(btrim(COALESCE(p_status, '')));
  v_row    RECORD;
BEGIN
  IF p_restaurant_id IS NULL OR p_waitlist_id IS NULL THEN
    RAISE EXCEPTION 'restaurant_id and waitlist_id are required';
  END IF;

  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager', 'cashier']) THEN
    RAISE EXCEPTION 'FORBIDDEN: staff role required';
  END IF;

  IF v_status NOT IN ('waiting', 'notified', 'converted') THEN
    RAISE EXCEPTION 'Invalid waitlist status: %', p_status;
  END IF;

  IF p_converted_order_id IS NOT NULL THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.orders o
       WHERE o.id = p_converted_order_id
         AND o.restaurant_id = p_restaurant_id
    ) THEN
      RAISE EXCEPTION 'Converted order not found in this store';
    END IF;
  END IF;

  UPDATE public.variant_waitlist
     SET status = v_status,
         notified_at = CASE
           WHEN v_status IN ('notified', 'converted') THEN COALESCE(notified_at, now())
           ELSE notified_at
         END,
         converted_order_id = CASE
           WHEN v_status = 'converted' THEN COALESCE(p_converted_order_id, converted_order_id)
           ELSE converted_order_id
         END
   WHERE id = p_waitlist_id
     AND restaurant_id = p_restaurant_id
  RETURNING id, status, notified_at, converted_order_id INTO v_row;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'السجل غير موجود في قائمة الانتظار');
  END IF;

  RETURN jsonb_build_object(
    'ok', true,
    'id', v_row.id,
    'status', v_row.status,
    'notified_at', v_row.notified_at,
    'converted_order_id', v_row.converted_order_id
  );
END;
$$;

REVOKE ALL ON FUNCTION public.mark_waitlist_entry_status(UUID, UUID, TEXT, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.mark_waitlist_entry_status(UUID, UUID, TEXT, UUID) TO authenticated;

-- ============================================================================
-- PART E: Public Rate-Limited Abandoned Cart Upsert RPC (upsert_abandoned_cart)
--   Free-Tier protection: 1 row per (restaurant_id, session_token) via UPSERT.
-- ============================================================================
CREATE OR REPLACE FUNCTION public.upsert_abandoned_cart(
  p_restaurant_id  UUID,
  p_session_token  TEXT,
  p_customer_phone TEXT,
  p_customer_name  TEXT DEFAULT NULL,
  p_items          JSONB DEFAULT '[]'::jsonb,
  p_subtotal       NUMERIC(15,3) DEFAULT 0.000,
  p_campaign_code  TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_token      TEXT := left(btrim(COALESCE(p_session_token, '')), 128);
  v_norm_phone TEXT := public._normalize_libyan_phone(p_customer_phone);
  v_clean_name TEXT := left(NULLIF(btrim(COALESCE(p_customer_name, '')), ''), 120);
  v_clean_camp TEXT := left(NULLIF(btrim(COALESCE(p_campaign_code, '')), ''), 80);
  v_subtotal   NUMERIC(15,3) := GREATEST(0.000, ROUND(COALESCE(p_subtotal, 0)::numeric, 3));
  v_safe_items JSONB := '[]'::jsonb;
  v_fp         TEXT;
  v_rl_key     TEXT;
  v_cart       RECORD;
BEGIN
  IF p_restaurant_id IS NULL OR char_length(v_token) < 8 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'معرّف الجلسة غير صالح');
  END IF;

  IF NOT (v_norm_phone ~ '^09[1-5][0-9]{7}$') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'يرجى إدخال رقم هاتف ليبي صحيح');
  END IF;

  -- Rate limiting
  v_fp := public._rate_limit_client_fp('');
  v_rl_key := 'upsert_cart:' || p_restaurant_id::text || ':' || v_fp;
  IF NOT public.enforce_rpc_rate_limit(v_rl_key, 20, 60) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'محاولات كثيرة — يرجى الانتظار دقيقة');
  END IF;

  IF v_fp LIKE 'fp:%' THEN
    IF NOT public.enforce_rpc_rate_limit('upsert_cart:' || p_restaurant_id::text || ':null_ip_store', 60, 60) THEN
      RETURN jsonb_build_object('ok', false, 'error', 'محاولات كثيرة — يرجى الانتظار دقيقة');
    END IF;
  END IF;

  IF NOT public.enforce_rpc_rate_limit('upsert_cart:' || p_restaurant_id::text || ':global', 200, 60) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'المتجر مزدحم حالياً');
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.restaurants r
     WHERE r.id = p_restaurant_id AND r.is_active = true
  ) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'المتجر غير نشط');
  END IF;

  -- Sanitize items payload: allow only safe storefront keys, cap at 30 items
  IF p_items IS NOT NULL AND jsonb_typeof(p_items) = 'array' THEN
    SELECT COALESCE(jsonb_agg(clean_elem), '[]'::jsonb)
      INTO v_safe_items
      FROM (
        SELECT jsonb_build_object(
          'product_id',    elem->>'product_id',
          'variant_id',    elem->>'variant_id',
          'name',          left(COALESCE(elem->>'name', ''), 120),
          'variant_label', left(COALESCE(elem->>'variant_label', ''), 100),
          'qty',           GREATEST(1, LEAST(99, COALESCE(NULLIF(regexp_replace(COALESCE(elem->>'qty', '1'), '[^0-9]', '', 'g'), '')::integer, 1))),
          'unit_price',    GREATEST(0.000, ROUND(COALESCE(NULLIF(regexp_replace(COALESCE(elem->>'unit_price', '0'), '[^0-9.]', '', 'g'), '')::numeric, 0), 3))
        ) AS clean_elem
          FROM jsonb_array_elements(p_items) WITH ORDINALITY AS t(elem, ord)
         WHERE jsonb_typeof(elem) = 'object'
           AND ord <= 30
      ) s;
  END IF;

  IF jsonb_array_length(v_safe_items) = 0 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'السلة فارغة');
  END IF;

  INSERT INTO public.abandoned_carts (
    restaurant_id, session_token, customer_phone, customer_name,
    items, subtotal, campaign_code, status, updated_at
  )
  VALUES (
    p_restaurant_id, v_token, v_norm_phone, v_clean_name,
    v_safe_items, v_subtotal, v_clean_camp, 'open', now()
  )
  ON CONFLICT (restaurant_id, session_token) DO UPDATE
    SET customer_phone = EXCLUDED.customer_phone,
        customer_name  = COALESCE(EXCLUDED.customer_name, public.abandoned_carts.customer_name),
        items          = EXCLUDED.items,
        subtotal       = EXCLUDED.subtotal,
        campaign_code  = COALESCE(EXCLUDED.campaign_code, public.abandoned_carts.campaign_code),
        status         = CASE
          WHEN public.abandoned_carts.status = 'expired' THEN 'open'
          ELSE public.abandoned_carts.status
        END,
        updated_at     = now()
    WHERE public.abandoned_carts.status <> 'recovered'
  RETURNING id, status, updated_at INTO v_cart;

  IF NOT FOUND THEN
    -- Already recovered
    SELECT id, status, updated_at INTO v_cart
      FROM public.abandoned_carts
     WHERE restaurant_id = p_restaurant_id
       AND session_token = v_token;
  END IF;

  RETURN jsonb_build_object(
    'ok', true,
    'cart_id', v_cart.id,
    'status', v_cart.status,
    'updated_at', v_cart.updated_at
  );
END;
$$;

REVOKE ALL ON FUNCTION public.upsert_abandoned_cart(UUID, TEXT, TEXT, TEXT, JSONB, NUMERIC, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.upsert_abandoned_cart(UUID, TEXT, TEXT, TEXT, JSONB, NUMERIC, TEXT) TO anon, authenticated;

-- ============================================================================
-- PART F: Staff Abandoned Cart Queue & Status RPCs
-- ============================================================================
CREATE OR REPLACE FUNCTION public.mark_abandoned_cart_status(
  p_restaurant_id      UUID,
  p_cart_id            UUID,
  p_status             TEXT,
  p_recovered_order_id UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_status TEXT := lower(btrim(COALESCE(p_status, '')));
  v_row    RECORD;
BEGIN
  IF p_restaurant_id IS NULL OR p_cart_id IS NULL THEN
    RAISE EXCEPTION 'restaurant_id and cart_id are required';
  END IF;

  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager', 'cashier']) THEN
    RAISE EXCEPTION 'FORBIDDEN: staff role required';
  END IF;

  IF v_status NOT IN ('open', 'reminded_1h', 'reminded_24h', 'recovered', 'expired') THEN
    RAISE EXCEPTION 'Invalid abandoned cart status: %', p_status;
  END IF;

  IF p_recovered_order_id IS NOT NULL THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.orders o
       WHERE o.id = p_recovered_order_id
         AND o.restaurant_id = p_restaurant_id
    ) THEN
      RAISE EXCEPTION 'Recovered order not found in this store';
    END IF;
  END IF;

  UPDATE public.abandoned_carts
     SET status = v_status,
         reminded_1h_at = CASE
           WHEN v_status = 'reminded_1h' THEN COALESCE(reminded_1h_at, now())
           ELSE reminded_1h_at
         END,
         reminded_24h_at = CASE
           WHEN v_status = 'reminded_24h' THEN COALESCE(reminded_24h_at, now())
           ELSE reminded_24h_at
         END,
         recovered_at = CASE
           WHEN v_status = 'recovered' THEN COALESCE(recovered_at, now())
           ELSE recovered_at
         END,
         recovered_order_id = CASE
           WHEN v_status = 'recovered' THEN COALESCE(p_recovered_order_id, recovered_order_id)
           ELSE recovered_order_id
         END,
         updated_at = now()
   WHERE id = p_cart_id
     AND restaurant_id = p_restaurant_id
  RETURNING id, status, reminded_1h_at, reminded_24h_at, recovered_at, recovered_order_id
    INTO v_row;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'السلة المتروكة غير موجودة');
  END IF;

  RETURN jsonb_build_object(
    'ok', true,
    'id', v_row.id,
    'status', v_row.status,
    'reminded_1h_at', v_row.reminded_1h_at,
    'reminded_24h_at', v_row.reminded_24h_at,
    'recovered_at', v_row.recovered_at,
    'recovered_order_id', v_row.recovered_order_id
  );
END;
$$;

REVOKE ALL ON FUNCTION public.mark_abandoned_cart_status(UUID, UUID, TEXT, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.mark_abandoned_cart_status(UUID, UUID, TEXT, UUID) TO authenticated;

CREATE OR REPLACE FUNCTION public.list_abandoned_carts_queue(
  p_restaurant_id UUID,
  p_status        TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_filter         TEXT := lower(NULLIF(btrim(COALESCE(p_status, '')), ''));
  v_open_cnt       INTEGER := 0;
  v_due_1h_cnt     INTEGER := 0;
  v_due_24h_cnt    INTEGER := 0;
  v_rem_1h_cnt     INTEGER := 0;
  v_rem_24h_cnt    INTEGER := 0;
  v_rec_cnt        INTEGER := 0;
  v_exp_cnt        INTEGER := 0;
  v_rec_lyd        NUMERIC(15,3) := 0.000;
  v_open_lyd       NUMERIC(15,3) := 0.000;
  v_items          JSONB := '[]'::jsonb;
BEGIN
  IF p_restaurant_id IS NULL THEN
    RAISE EXCEPTION 'restaurant_id is required';
  END IF;

  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager', 'cashier']) THEN
    RAISE EXCEPTION 'FORBIDDEN: staff role required';
  END IF;

  SELECT
    COUNT(*) FILTER (WHERE ac.status = 'open'),
    COUNT(*) FILTER (WHERE ac.status = 'open' AND ac.updated_at <= now() - INTERVAL '1 hour' AND ac.updated_at > now() - INTERVAL '24 hours'),
    COUNT(*) FILTER (WHERE ac.status IN ('open', 'reminded_1h') AND ac.updated_at <= now() - INTERVAL '24 hours'),
    COUNT(*) FILTER (WHERE ac.status = 'reminded_1h'),
    COUNT(*) FILTER (WHERE ac.status = 'reminded_24h'),
    COUNT(*) FILTER (WHERE ac.status = 'recovered'),
    COUNT(*) FILTER (WHERE ac.status = 'expired'),
    COALESCE(ROUND(SUM(ac.subtotal) FILTER (WHERE ac.status = 'recovered'), 3), 0.000),
    COALESCE(ROUND(SUM(ac.subtotal) FILTER (WHERE ac.status IN ('open', 'reminded_1h', 'reminded_24h')), 3), 0.000)
    INTO v_open_cnt, v_due_1h_cnt, v_due_24h_cnt, v_rem_1h_cnt, v_rem_24h_cnt, v_rec_cnt, v_exp_cnt, v_rec_lyd, v_open_lyd
    FROM public.abandoned_carts ac
   WHERE ac.restaurant_id = p_restaurant_id;

  SELECT COALESCE(jsonb_agg(row_obj), '[]'::jsonb)
    INTO v_items
    FROM (
      SELECT jsonb_build_object(
        'id', ac.id,
        'session_token', ac.session_token,
        'customer_phone', COALESCE(ac.customer_phone, ''),
        'customer_name', COALESCE(ac.customer_name, ''),
        'items', ac.items,
        'subtotal', ROUND(COALESCE(ac.subtotal, 0)::numeric, 3),
        'campaign_code', COALESCE(ac.campaign_code, ''),
        'status', ac.status,
        'queue_bucket', CASE
          WHEN ac.status = 'recovered' THEN 'recovered'
          WHEN ac.status = 'expired' THEN 'expired'
          WHEN ac.status IN ('open', 'reminded_1h') AND ac.updated_at <= now() - INTERVAL '24 hours' THEN 'due_24h'
          WHEN ac.status = 'open' AND ac.updated_at <= now() - INTERVAL '1 hour' THEN 'due_1h'
          WHEN ac.status = 'reminded_24h' THEN 'reminded_24h'
          WHEN ac.status = 'reminded_1h' THEN 'reminded_1h'
          ELSE 'fresh'
        END,
        'age_minutes', GREATEST(0, FLOOR(EXTRACT(EPOCH FROM (now() - ac.updated_at)) / 60.0)::integer),
        'recovered_order_id', ac.recovered_order_id,
        'reminded_1h_at', ac.reminded_1h_at,
        'reminded_24h_at', ac.reminded_24h_at,
        'recovered_at', ac.recovered_at,
        'created_at', ac.created_at,
        'updated_at', ac.updated_at
      ) AS row_obj
        FROM public.abandoned_carts ac
       WHERE ac.restaurant_id = p_restaurant_id
         AND (
           v_filter IS NULL
           OR v_filter = 'all'
           OR (v_filter = 'due_1h' AND ac.status = 'open' AND ac.updated_at <= now() - INTERVAL '1 hour' AND ac.updated_at > now() - INTERVAL '24 hours')
           OR (v_filter = 'due_24h' AND ac.status IN ('open', 'reminded_1h') AND ac.updated_at <= now() - INTERVAL '24 hours')
           OR ac.status = v_filter
         )
       ORDER BY
         (ac.status IN ('open', 'reminded_1h') AND ac.updated_at <= now() - INTERVAL '1 hour') DESC,
         ac.updated_at DESC
       LIMIT 200
    ) s;

  RETURN jsonb_build_object(
    'ok', true,
    'open_count', v_open_cnt,
    'due_1h_count', v_due_1h_cnt,
    'due_24h_count', v_due_24h_cnt,
    'reminded_1h_count', v_rem_1h_cnt,
    'reminded_24h_count', v_rem_24h_cnt,
    'recovered_count', v_rec_cnt,
    'expired_count', v_exp_cnt,
    'recovered_lyd', v_rec_lyd,
    'open_potential_lyd', v_open_lyd,
    'items', v_items
  );
END;
$$;

REVOKE ALL ON FUNCTION public.list_abandoned_carts_queue(UUID, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_abandoned_carts_queue(UUID, TEXT) TO authenticated;

-- ============================================================================
-- PART G: Automatic Non-Accounting Recovery Triggers
--   Strictly touches ONLY abandoned_carts and variant_waitlist (ZERO writes
--   to journal_entries, stock_movements, treasuries, or orders).
-- ============================================================================
CREATE OR REPLACE FUNCTION public._trg_auto_recover_abandoned_cart()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_norm_phone TEXT;
BEGIN
  v_norm_phone := public._normalize_libyan_phone(NEW.customer_phone);
  IF v_norm_phone <> '' THEN
    UPDATE public.abandoned_carts
       SET status = 'recovered',
           recovered_order_id = NEW.id,
           recovered_at = COALESCE(recovered_at, now()),
           updated_at = now()
     WHERE restaurant_id = NEW.restaurant_id
       AND customer_phone = v_norm_phone
       AND status IN ('open', 'reminded_1h', 'reminded_24h')
       AND updated_at >= now() - INTERVAL '7 days';
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public._trg_auto_recover_abandoned_cart() FROM PUBLIC;

DROP TRIGGER IF EXISTS trg_orders_auto_recover_abandoned_cart ON public.orders;
CREATE TRIGGER trg_orders_auto_recover_abandoned_cart
  AFTER INSERT ON public.orders
  FOR EACH ROW
  EXECUTE FUNCTION public._trg_auto_recover_abandoned_cart();

CREATE OR REPLACE FUNCTION public._trg_auto_convert_waitlist_item()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ord        RECORD;
  v_norm_phone TEXT;
BEGIN
  IF NEW.variant_id IS NULL THEN
    RETURN NEW;
  END IF;

  SELECT o.restaurant_id, o.customer_phone
    INTO v_ord
    FROM public.orders o
   WHERE o.id = NEW.order_id;

  IF NOT FOUND THEN
    RETURN NEW;
  END IF;

  v_norm_phone := public._normalize_libyan_phone(v_ord.customer_phone);
  IF v_norm_phone <> '' THEN
    UPDATE public.variant_waitlist
       SET status = 'converted',
           converted_order_id = NEW.order_id,
           notified_at = COALESCE(notified_at, now())
     WHERE restaurant_id = v_ord.restaurant_id
       AND variant_id = NEW.variant_id
       AND customer_phone = v_norm_phone
       AND status IN ('waiting', 'notified');
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public._trg_auto_convert_waitlist_item() FROM PUBLIC;

DROP TRIGGER IF EXISTS trg_order_items_auto_convert_waitlist ON public.order_items;
CREATE TRIGGER trg_order_items_auto_convert_waitlist
  AFTER INSERT ON public.order_items
  FOR EACH ROW
  EXECUTE FUNCTION public._trg_auto_convert_waitlist_item();

COMMIT;
