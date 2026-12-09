-- ============================================================================
-- Migration 051: v8.2.1 Phase 3 (P2 Hardening — RT-08)
--   1. RT-08.1a: Harden get_meta_catalog_feed_rows (exact 2-arg signature preserved)
--                with per-IP / null-IP / per-store rate limits, LIMIT 2000 row cap,
--                and DB canonical URL precedence over untrusted p_base_url.
--   2. RT-08.1b: Harden get_llms_txt_payload (exact 2-arg signature preserved)
--                with rate limits and DB canonical URL precedence over untrusted p_base_url.
--   3. RT-08.2:  Fix 22P02 invalid numeric syntax crash in upsert_abandoned_cart
--                when unit_price contains malformed values like "1.2.3" or ".".
--   4. RT-08.3:  Atomically release marketing_campaigns.budget_used_lyd once when
--                an order transitions to cancelled / failed_delivery / delivery_failed,
--                without interfering with accounting triggers or posted-invoice guards.
--
-- Append-only & 100% idempotent. ZERO edits to core.sql, store.sql, or 001..050.
-- ============================================================================

BEGIN;

-- ============================================================================
-- PART 1 (RT-08.1a): Harden get_meta_catalog_feed_rows
--   - Exact signature preserved: (UUID, TEXT DEFAULT '') -> JSONB
--   - Rate-limited via enforce_rpc_rate_limit + _rate_limit_client_fp
--   - Prefers DB canonical URL (store_policies.canonical_url ->
--     restaurant_marketing_secrets.default_store_url) over untrusted p_base_url
--   - Capped at LIMIT 2000 rows
--   - STRICTLY ZERO cost_price / moving_avg_cost exposure
-- ============================================================================

CREATE OR REPLACE FUNCTION public.get_meta_catalog_feed_rows(
  p_restaurant_id UUID,
  p_base_url      TEXT DEFAULT ''
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_store_name TEXT := 'Orbit Boutique Women';
  v_req_base   TEXT := regexp_replace(btrim(COALESCE(p_base_url, '')), '/+$', '');
  v_db_canon   TEXT := '';
  v_db_mkt     TEXT := '';
  v_base       TEXT := '';
  v_feed_on    BOOLEAN := true;
  v_rows       JSONB;
  v_fp         TEXT;
BEGIN
  IF p_restaurant_id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'معرّف المتجر مطلوب', 'rows', '[]'::jsonb);
  END IF;

  -- Per-IP, NULL-IP bucket, and per-store global rate limits
  v_fp := public._rate_limit_client_fp('');
  IF NOT public.enforce_rpc_rate_limit('meta_catalog_feed:' || p_restaurant_id::text || ':' || v_fp, 30, 60) THEN
    RETURN jsonb_build_object('ok', false, 'rate_limited', true, 'error', 'محاولات كثيرة — يرجى الانتظار دقيقة', 'rows', '[]'::jsonb);
  END IF;

  IF v_fp LIKE 'fp:%' THEN
    IF NOT public.enforce_rpc_rate_limit('meta_catalog_feed:' || p_restaurant_id::text || ':null_ip_store', 90, 60) THEN
      RETURN jsonb_build_object('ok', false, 'rate_limited', true, 'error', 'محاولات كثيرة — يرجى الانتظار دقيقة', 'rows', '[]'::jsonb);
    END IF;
  END IF;

  IF NOT public.enforce_rpc_rate_limit('meta_catalog_feed:' || p_restaurant_id::text || ':global', 240, 60) THEN
    RETURN jsonb_build_object('ok', false, 'rate_limited', true, 'error', 'الخدمة مزدحمة حالياً', 'rows', '[]'::jsonb);
  END IF;

  SELECT COALESCE(NULLIF(btrim(r.name), ''), 'Orbit Boutique Women')
  INTO v_store_name
  FROM public.restaurants r
  WHERE r.id = p_restaurant_id AND r.is_active = true;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'المتجر غير موجود أو غير نشط', 'rows', '[]'::jsonb);
  END IF;

  SELECT COALESCE(regexp_replace(btrim(COALESCE(sp.canonical_url, '')), '/+$', ''), '')
  INTO v_db_canon
  FROM public.store_policies sp
  WHERE sp.restaurant_id = p_restaurant_id;

  SELECT
    COALESCE(s.catalog_feed_enabled, true),
    COALESCE(regexp_replace(btrim(COALESCE(s.default_store_url, '')), '/+$', ''), '')
  INTO v_feed_on, v_db_mkt
  FROM public.restaurant_marketing_secrets s
  WHERE s.restaurant_id = p_restaurant_id;

  IF NOT FOUND THEN
    v_feed_on := true;
    v_db_mkt := '';
  END IF;

  IF NOT v_feed_on THEN
    RETURN jsonb_build_object('ok', false, 'error', 'تغذية كتالوج ميتا معطّلة لهذا المتجر', 'rows', '[]'::jsonb);
  END IF;

  -- Prefer DB-configured canonical URL over untrusted caller p_base_url
  IF v_db_canon ~* '^https?://[^\s<>"]+$' THEN
    v_base := v_db_canon;
  ELSIF v_db_mkt ~* '^https?://[^\s<>"]+$' THEN
    v_base := v_db_mkt;
  ELSIF v_req_base ~* '^https?://[^\s<>"]+$' THEN
    v_base := v_req_base;
  ELSE
    v_base := 'https://orbit-boutique.example';
  END IF;

  -- STRICT: NEVER select cost_price or moving_avg_cost; bounded to 2000 rows
  SELECT COALESCE(jsonb_agg(sub.row_obj), '[]'::jsonb)
  INTO v_rows
  FROM (
    SELECT jsonb_build_object(
      'id', COALESCE(NULLIF(btrim(pv.sku), ''), pv.id::text),
      'item_group_id', p.id::text,
      'title', btrim(p.name || CASE WHEN COALESCE(pv.size, '') <> '' OR COALESCE(pv.color, '') <> ''
                                    THEN ' - ' || concat_ws(' / ', NULLIF(pv.color, ''), NULLIF(pv.size, ''))
                                    ELSE '' END),
      'description', COALESCE(NULLIF(btrim(p.description), ''), p.name),
      'availability', CASE WHEN COALESCE(pv.stock_qty, 0) > 0 THEN 'in stock' ELSE 'out of stock' END,
      'condition', 'new',
      'price', to_char(ROUND(COALESCE(NULLIF(pv.price, 0), p.base_price, 0), 3), 'FM999999990.000') || ' LYD',
      'link', v_base || '/?product=' || p.id::text,
      'image_link', COALESCE(NULLIF(btrim(p.images->>0), ''), ''),
      'brand', v_store_name,
      'size', COALESCE(pv.size, ''),
      'color', COALESCE(pv.color, '')
    ) AS row_obj
    FROM public.product_variants pv
    JOIN public.products p ON p.id = pv.product_id
    WHERE pv.restaurant_id = p_restaurant_id
      AND pv.is_active = true
      AND p.is_active = true
      AND COALESCE(pv.is_dynamic, false) = false
    ORDER BY p.name ASC, pv.sku ASC
    LIMIT 2000
  ) sub;

  RETURN jsonb_build_object(
    'ok', true,
    'brand', v_store_name,
    'base_url', v_base,
    'count', jsonb_array_length(v_rows),
    'rows', v_rows
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_meta_catalog_feed_rows(UUID, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_meta_catalog_feed_rows(UUID, TEXT) TO anon, authenticated;

-- ============================================================================
-- PART 2 (RT-08.1b): Harden get_llms_txt_payload
--   - Exact signature preserved: (UUID, TEXT DEFAULT '') -> JSONB
--   - Rate-limited via enforce_rpc_rate_limit + _rate_limit_client_fp
--   - Prefers DB store_policies.canonical_url (then restaurant_marketing_secrets.default_store_url)
--     over untrusted p_base_url
--   - Keeps LIMIT 200 and STRICTLY ZERO cost_price / moving_avg_cost exposure
-- ============================================================================

CREATE OR REPLACE FUNCTION public.get_llms_txt_payload(
  p_restaurant_id UUID,
  p_base_url      TEXT DEFAULT ''
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_pol      JSONB;
  v_req_base TEXT := regexp_replace(btrim(COALESCE(p_base_url, '')), '/+$', '');
  v_db_canon TEXT := '';
  v_db_mkt   TEXT := '';
  v_base     TEXT := '';
  v_zones    JSONB := '[]'::jsonb;
  v_products JSONB := '[]'::jsonb;
  v_fp       TEXT;
BEGIN
  IF p_restaurant_id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'معرّف المتجر مطلوب');
  END IF;

  -- Per-IP, NULL-IP bucket, and per-store global rate limits
  v_fp := public._rate_limit_client_fp('');
  IF NOT public.enforce_rpc_rate_limit('llms_txt:' || p_restaurant_id::text || ':' || v_fp, 30, 60) THEN
    RETURN jsonb_build_object('ok', false, 'rate_limited', true, 'error', 'محاولات كثيرة — يرجى الانتظار دقيقة');
  END IF;

  IF v_fp LIKE 'fp:%' THEN
    IF NOT public.enforce_rpc_rate_limit('llms_txt:' || p_restaurant_id::text || ':null_ip_store', 90, 60) THEN
      RETURN jsonb_build_object('ok', false, 'rate_limited', true, 'error', 'محاولات كثيرة — يرجى الانتظار دقيقة');
    END IF;
  END IF;

  IF NOT public.enforce_rpc_rate_limit('llms_txt:' || p_restaurant_id::text || ':global', 240, 60) THEN
    RETURN jsonb_build_object('ok', false, 'rate_limited', true, 'error', 'الخدمة مزدحمة حالياً');
  END IF;

  v_pol := public.get_public_store_seo_and_policies(p_restaurant_id);
  IF NOT COALESCE((v_pol->>'ok')::boolean, false) THEN
    RETURN v_pol;
  END IF;

  IF NOT COALESCE((v_pol->>'llms_enabled')::boolean, true) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'ملف llms.txt معطّل لهذا المتجر');
  END IF;

  v_db_canon := regexp_replace(btrim(COALESCE(v_pol->>'canonical_url', '')), '/+$', '');
  SELECT COALESCE(regexp_replace(btrim(COALESCE(s.default_store_url, '')), '/+$', ''), '')
  INTO v_db_mkt
  FROM public.restaurant_marketing_secrets s
  WHERE s.restaurant_id = p_restaurant_id;

  -- Prefer DB canonical URL over untrusted caller p_base_url
  IF v_db_canon ~* '^https?://[^\s<>"]+$' THEN
    v_base := v_db_canon;
  ELSIF v_db_mkt ~* '^https?://[^\s<>"]+$' THEN
    v_base := v_db_mkt;
  ELSIF v_req_base ~* '^https?://[^\s<>"]+$' THEN
    v_base := v_req_base;
  ELSE
    v_base := 'https://orbit-boutique.example';
  END IF;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'name', dz.name,
    'fee_lyd', ROUND(COALESCE(dz.fee, 0), 3)
  ) ORDER BY dz.fee ASC, dz.name ASC), '[]'::jsonb)
  INTO v_zones
  FROM public.delivery_zones dz
  WHERE dz.restaurant_id = p_restaurant_id
    AND dz.is_active = true;

  -- STRICT: NEVER select cost_price or moving_avg_cost
  SELECT COALESCE(jsonb_agg(prod_row), '[]'::jsonb)
  INTO v_products
  FROM (
    SELECT jsonb_build_object(
      'id', p.id,
      'name', p.name,
      'category', COALESCE(c.name, 'عام'),
      'description', COALESCE(NULLIF(btrim(p.description), ''), p.name),
      'price_lyd', ROUND(COALESCE(MIN(NULLIF(pv.price, 0)), p.base_price, 0), 3),
      'in_stock', COALESCE(SUM(GREATEST(COALESCE(pv.stock_qty, 0), 0)), 0) > 0,
      'url', v_base || '/?product=' || p.id::text
    ) AS prod_row
    FROM public.products p
    LEFT JOIN public.categories c ON c.id = p.category_id
    LEFT JOIN public.product_variants pv
      ON pv.product_id = p.id
     AND pv.restaurant_id = p_restaurant_id
     AND pv.is_active = true
    WHERE p.restaurant_id = p_restaurant_id
      AND p.is_active = true
    GROUP BY p.id, p.name, c.name, p.description, p.base_price
    ORDER BY p.name ASC
    LIMIT 200
  ) sub;

  RETURN jsonb_build_object(
    'ok', true,
    'base_url', v_base,
    'store', v_pol,
    'delivery_zones', v_zones,
    'products', v_products
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_llms_txt_payload(UUID, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_llms_txt_payload(UUID, TEXT) TO anon, authenticated;

-- ============================================================================
-- PART 3 (RT-08.2): Fix 22P02 Crash in upsert_abandoned_cart
--   - Exact 7-arg signature & anon/authenticated grants preserved
--   - Safely guards malformed unit_price (e.g. "1.2.3", ".", "abc") -> 0.000
--     and malformed/overflowing qty -> 1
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

  -- Sanitize items payload: allow only safe storefront keys, cap at 30 items,
  -- and validate numeric formats via strict regex before casting (prevents 22P02 / 22003)
  IF p_items IS NOT NULL AND jsonb_typeof(p_items) = 'array' THEN
    SELECT COALESCE(jsonb_agg(clean_elem), '[]'::jsonb)
      INTO v_safe_items
      FROM (
        SELECT jsonb_build_object(
          'product_id',    elem->>'product_id',
          'variant_id',    elem->>'variant_id',
          'name',          left(COALESCE(elem->>'name', ''), 120),
          'variant_label', left(COALESCE(elem->>'variant_label', ''), 100),
          'qty',           CASE
                             WHEN COALESCE(elem->>'qty', '') ~ '^\s*[0-9]{1,4}\s*$'
                               THEN GREATEST(1, LEAST(99, btrim(elem->>'qty')::integer))
                             ELSE 1
                           END,
          'unit_price',    CASE
                             WHEN COALESCE(elem->>'unit_price', '') ~ '^\s*[0-9]+(\.[0-9]+)?\s*$'
                               THEN GREATEST(0.000, ROUND(btrim(elem->>'unit_price')::numeric, 3))
                             ELSE 0.000
                           END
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
-- PART 4 (RT-08.3): Atomic Single-Release of marketing_campaigns.budget_used_lyd
--   on Order Cancellation or Failed COD Delivery
--   - Guard column: public.orders.campaign_budget_released BOOLEAN NOT NULL DEFAULT false
--   - Non-accounting AFTER UPDATE OF status trigger (zero ledger / stock / treasury writes)
--   - Handles 'cancelled', 'failed_delivery', and 'delivery_failed'
--   - Atomic single-release claim prevents double-release on repeated status transitions
-- ============================================================================

ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS campaign_budget_released BOOLEAN NOT NULL DEFAULT false;

CREATE OR REPLACE FUNCTION public.trg_fn_orders_release_campaign_budget()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_promo_id UUID;
BEGIN
  IF NEW.status IN ('cancelled', 'failed_delivery', 'delivery_failed')
     AND OLD.status IS DISTINCT FROM NEW.status
     AND COALESCE(OLD.status, '') NOT IN ('cancelled', 'failed_delivery', 'delivery_failed')
     AND COALESCE(OLD.campaign_budget_released, false) = false
     AND COALESCE(NEW.campaign_budget_released, false) = false
     AND COALESCE(OLD.discount_amount, 0) > 0
     AND NULLIF(btrim(COALESCE(OLD.promo_code, '')), '') IS NOT NULL
  THEN
    -- Atomic single-release claim (prevents double-decrement even under concurrent updates)
    UPDATE public.orders
    SET campaign_budget_released = true
    WHERE id = NEW.id
      AND campaign_budget_released = false;

    IF FOUND THEN
      SELECT pc.id
      INTO v_promo_id
      FROM public.promo_codes pc
      WHERE pc.restaurant_id = NEW.restaurant_id
        AND UPPER(btrim(pc.code)) = UPPER(btrim(OLD.promo_code))
      LIMIT 1;

      IF v_promo_id IS NOT NULL THEN
        UPDATE public.marketing_campaigns
        SET budget_used_lyd = GREATEST(0.000, ROUND(budget_used_lyd - OLD.discount_amount, 3)),
            updated_at = now()
        WHERE restaurant_id = NEW.restaurant_id
          AND auto_coupon_id = v_promo_id;
      END IF;
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.trg_fn_orders_release_campaign_budget() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_orders_release_campaign_budget ON public.orders;
CREATE TRIGGER trg_orders_release_campaign_budget
  AFTER UPDATE OF status ON public.orders
  FOR EACH ROW
  EXECUTE FUNCTION public.trg_fn_orders_release_campaign_budget();

COMMIT;
