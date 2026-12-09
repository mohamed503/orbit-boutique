-- ============================================================================
-- Migration 025 — V7 Phase 3 (V7-3.1: P1-3, P1-4, P2-4)
--   A) IP-Based Rate-Limits on Public RPCs:
--      - public.validate_promo_code (20 calls / 60s per restaurant + IP)
--      - public.get_loyalty_status  (20 calls / 60s per restaurant + IP; VOLATILE)
--      - public.courier_login       (15 calls / 60s per IP, before DB lookup)
--   B) Database Performance & Bounded Queries:
--      - 10 remaining unindexed Foreign Key indexes (zero unindexed FKs left)
--      - Composite index on stock_movements (restaurant_id, movement_type, created_at DESC)
--      - pg_trgm extension + 4 GIN trigram indexes on orders search columns
--        matching fetchAdminOrders (customer_name, customer_phone, tracking_code, delivery_zone_name)
--      - p_limit parameter (default 200, hard cap 500) on get_dead_stock_variants
--   C) Payload Bloat Guard:
--      - No-Base64 CHECK constraint on public.restaurants.theme_config
-- ============================================================================
-- Idempotent & Zero-Regression. Timezone: Africa/Tripoli. Currency: LYD (3dp).
-- ============================================================================

BEGIN;

-- ============================================================================
-- PART A (P1-3): IP-BASED RATE-LIMITS ON PUBLIC RPCs
-- ============================================================================

-- A.1 validate_promo_code — 20 req / 60s per (restaurant_id, client IP)
CREATE OR REPLACE FUNCTION public.validate_promo_code(
  p_restaurant_id UUID,
  p_code          TEXT,
  p_subtotal      NUMERIC
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_code       TEXT := upper(btrim(COALESCE(p_code, '')));
  v_promo      public.promo_codes%ROWTYPE;
  v_discount   NUMERIC(15,3) := 0;
  v_headers    JSONB := '{}'::jsonb;
  v_client_ip  TEXT := 'unknown';
  v_today      DATE := (now() AT TIME ZONE 'Africa/Tripoli')::date;
BEGIN
  BEGIN
    v_headers := COALESCE(NULLIF(current_setting('request.headers', true), '')::jsonb, '{}'::jsonb);
  EXCEPTION WHEN OTHERS THEN
    v_headers := '{}'::jsonb;
  END;

  v_client_ip := COALESCE(
    NULLIF(btrim(COALESCE(v_headers->>'cf-connecting-ip', '')), ''),
    NULLIF(btrim(split_part(COALESCE(v_headers->>'x-forwarded-for', ''), ',', 1)), ''),
    NULLIF(btrim(COALESCE(v_headers->>'x-real-ip', '')), ''),
    'unknown'
  );

  IF NOT public.enforce_rpc_rate_limit(
    'validate_promo_code:' || COALESCE(p_restaurant_id::text, 'none') || ':ip:' || substr(md5(v_client_ip), 1, 16),
    20,
    60
  ) THEN
    RETURN jsonb_build_object(
      'ok', false,
      'error', 'تم تجاوز الحد المسموح للتحقق من أكواد الخصم. يرجى المحاولة بعد دقيقة.'
    );
  END IF;

  IF v_code = '' THEN
    RETURN jsonb_build_object('ok', false, 'error', 'يرجى إدخال كود الخصم');
  END IF;

  SELECT * INTO v_promo
  FROM public.promo_codes
  WHERE restaurant_id = p_restaurant_id
    AND upper(code) = v_code
    AND is_active = true
  LIMIT 1;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'كود الخصم غير صالح أو غير نشط');
  END IF;

  IF v_promo.expires_at IS NOT NULL AND v_promo.expires_at < v_today THEN
    RETURN jsonb_build_object('ok', false, 'error', 'انتهت صلاحية كود الخصم');
  END IF;

  IF v_promo.max_uses IS NOT NULL AND v_promo.used_count >= v_promo.max_uses THEN
    RETURN jsonb_build_object('ok', false, 'error', 'تم استنفاد الحد الأقصى لاستخدام هذا الكوبون');
  END IF;

  IF COALESCE(p_subtotal, 0) < COALESCE(v_promo.min_order_amount, 0) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'الحد الأدنى للطلب لهذا الكوبون هو ' || v_promo.min_order_amount || ' د.ل');
  END IF;

  IF v_promo.discount_type = 'percent' THEN
    v_discount := LEAST(COALESCE(p_subtotal, 0), ROUND(COALESCE(p_subtotal, 0) * (v_promo.discount_value / 100.0), 3));
  ELSIF v_promo.discount_type = 'fixed' THEN
    v_discount := LEAST(COALESCE(p_subtotal, 0), ROUND(v_promo.discount_value, 3));
  END IF;

  RETURN jsonb_build_object(
    'ok', true,
    'promo_id', v_promo.id,
    'code', v_promo.code,
    'discount_type', v_promo.discount_type,
    'discount_value', v_promo.discount_value,
    'discount_amount', v_discount,
    'free_delivery', (v_promo.discount_type = 'free_delivery')
  );
END;
$$;

REVOKE ALL ON FUNCTION public.validate_promo_code(UUID, TEXT, NUMERIC) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.validate_promo_code(UUID, TEXT, NUMERIC) TO anon, authenticated;


-- A.2 get_loyalty_status — 20 req / 60s per (restaurant_id, client IP)
--     NOTE: Changed from STABLE to VOLATILE because enforce_rpc_rate_limit writes to rpc_rate_limits.
CREATE OR REPLACE FUNCTION public.get_loyalty_status(
  p_restaurant_id  UUID,
  p_customer_phone TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_phone     TEXT := regexp_replace(COALESCE(p_customer_phone, ''), '[^0-9]', '', 'g');
  v_pts       INTEGER := 0;
  v_headers   JSONB := '{}'::jsonb;
  v_client_ip TEXT := 'unknown';
BEGIN
  BEGIN
    v_headers := COALESCE(NULLIF(current_setting('request.headers', true), '')::jsonb, '{}'::jsonb);
  EXCEPTION WHEN OTHERS THEN
    v_headers := '{}'::jsonb;
  END;

  v_client_ip := COALESCE(
    NULLIF(btrim(COALESCE(v_headers->>'cf-connecting-ip', '')), ''),
    NULLIF(btrim(split_part(COALESCE(v_headers->>'x-forwarded-for', ''), ',', 1)), ''),
    NULLIF(btrim(COALESCE(v_headers->>'x-real-ip', '')), ''),
    'unknown'
  );

  IF NOT public.enforce_rpc_rate_limit(
    'get_loyalty_status:' || COALESCE(p_restaurant_id::text, 'none') || ':ip:' || substr(md5(v_client_ip), 1, 16),
    20,
    60
  ) THEN
    RETURN jsonb_build_object(
      'ok', false,
      'error', 'تم تجاوز الحد المسموح للاستعلام عن نقاط الولاء. يرجى المحاولة بعد دقيقة.'
    );
  END IF;

  IF length(v_phone) < 6 THEN
    RETURN jsonb_build_object('ok', true, 'points', 0, 'reward_unlocked', false, 'threshold', 3);
  END IF;

  SELECT COALESCE(SUM(points_delta), 0) INTO v_pts
  FROM public.loyalty_ledger
  WHERE restaurant_id = p_restaurant_id AND customer_phone = v_phone;

  RETURN jsonb_build_object(
    'ok', true,
    'points', GREATEST(0, v_pts),
    'reward_unlocked', (v_pts >= 3),
    'threshold', 3,
    'discount_percent', CASE WHEN v_pts >= 3 THEN 10 ELSE 0 END
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_loyalty_status(UUID, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_loyalty_status(UUID, TEXT) TO anon, authenticated;


-- A.3 courier_login — 15 req / 60s per client IP (defense-in-depth on top of 5-fail/15m per-courier lockout)
CREATE OR REPLACE FUNCTION public.courier_login(
  p_slug  TEXT,
  p_phone TEXT,
  p_pin   TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_rest      RECORD;
  v_courier   RECORD;
  v_token     TEXT;
  v_headers   JSONB := '{}'::jsonb;
  v_client_ip TEXT := 'unknown';
BEGIN
  BEGIN
    v_headers := COALESCE(NULLIF(current_setting('request.headers', true), '')::jsonb, '{}'::jsonb);
  EXCEPTION WHEN OTHERS THEN
    v_headers := '{}'::jsonb;
  END;

  v_client_ip := COALESCE(
    NULLIF(btrim(COALESCE(v_headers->>'cf-connecting-ip', '')), ''),
    NULLIF(btrim(split_part(COALESCE(v_headers->>'x-forwarded-for', ''), ',', 1)), ''),
    NULLIF(btrim(COALESCE(v_headers->>'x-real-ip', '')), ''),
    'unknown'
  );

  IF NOT public.enforce_rpc_rate_limit(
    'courier_login:ip:' || substr(md5(v_client_ip), 1, 16),
    15,
    60
  ) THEN
    RETURN jsonb_build_object(
      'ok', false,
      'error', 'محاولات تسجيل دخول كثيرة من نفس الشبكة. يرجى المحاولة بعد دقيقة.'
    );
  END IF;

  SELECT id, slug, name INTO v_rest FROM public.restaurants
  WHERE slug = lower(trim(p_slug)) AND is_active = true LIMIT 1;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'رمز الفرع غير صحيح');
  END IF;

  SELECT * INTO v_courier FROM public.couriers
  WHERE restaurant_id = v_rest.id
    AND regexp_replace(phone, '[^0-9]', '', 'g') = regexp_replace(p_phone, '[^0-9]', '', 'g')
    AND is_active = true
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'رقم الهاتف أو الرمز السري غلط');
  END IF;

  IF v_courier.locked_until IS NOT NULL AND v_courier.locked_until > now() THEN
    RETURN jsonb_build_object('ok', false, 'error', 'تم قفل الحساب مؤقتاً لعدة محاولات خاطئة — حاول بعد 15 دقيقة');
  END IF;

  IF v_courier.pin_hash <> crypt(p_pin, v_courier.pin_hash) THEN
    UPDATE public.couriers
    SET failed_login_attempts = failed_login_attempts + 1,
        locked_until = CASE WHEN failed_login_attempts + 1 >= 5 THEN now() + interval '15 minutes' ELSE locked_until END,
        updated_at = now()
    WHERE id = v_courier.id;
    RETURN jsonb_build_object('ok', false, 'error', 'رقم الهاتف أو الرمز السري غلط');
  END IF;

  UPDATE public.couriers
  SET failed_login_attempts = 0, locked_until = NULL, updated_at = now()
  WHERE id = v_courier.id;

  v_token := encode(gen_random_bytes(24), 'hex');
  INSERT INTO public.courier_sessions (token, restaurant_id, courier_id, expires_at)
  VALUES (v_token, v_rest.id, v_courier.id, now() + interval '24 hours');

  RETURN jsonb_build_object(
    'ok', true,
    'token', v_token,
    'courier', jsonb_build_object('id', v_courier.id, 'full_name', v_courier.full_name, 'phone', v_courier.phone, 'vehicle_type', v_courier.vehicle_type),
    'restaurant', jsonb_build_object('id', v_rest.id, 'slug', v_rest.slug, 'name', v_rest.name)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.courier_login(TEXT, TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.courier_login(TEXT, TEXT, TEXT) TO anon, authenticated;


-- ============================================================================
-- PART B (P1-4): 10 REMAINING FK INDEXES, COMPOSITE INDEX, PG_TRGM & DEAD-STOCK CAP
-- ============================================================================

-- B.1 Remaining 10 Unindexed Foreign Keys
CREATE INDEX IF NOT EXISTS idx_courier_settlements_journal_entry_id
  ON public.courier_settlements (journal_entry_id)
  WHERE journal_entry_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_inventory_adjustments_journal_entry_id
  ON public.inventory_adjustments (journal_entry_id)
  WHERE journal_entry_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_journal_lines_account_id
  ON public.journal_lines (account_id);

CREATE INDEX IF NOT EXISTS idx_operating_expenses_journal_entry_id
  ON public.operating_expenses (journal_entry_id)
  WHERE journal_entry_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_orders_cod_settlement_id
  ON public.orders (cod_settlement_id)
  WHERE cod_settlement_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_orders_sales_journal_entry_id
  ON public.orders (sales_journal_entry_id)
  WHERE sales_journal_entry_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_ptav_attribute_id
  ON public.product_template_attribute_values (attribute_id);

CREATE INDEX IF NOT EXISTS idx_purchase_invoices_original_invoice_id
  ON public.purchase_invoices (original_invoice_id)
  WHERE original_invoice_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_returns_journal_entry_id
  ON public.returns (journal_entry_id)
  WHERE journal_entry_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_supplier_payments_journal_entry_id
  ON public.supplier_payments (journal_entry_id);

-- B.2 stock_movements Composite Index for Z-Report / Dead-Stock / COGS scans
CREATE INDEX IF NOT EXISTS idx_stock_movements_rest_type_created
  ON public.stock_movements (restaurant_id, movement_type, created_at DESC);

-- B.3 pg_trgm GIN Indexes on orders ILIKE search columns (fetchAdminOrders)
CREATE EXTENSION IF NOT EXISTS pg_trgm;

CREATE INDEX IF NOT EXISTS idx_orders_customer_name_trgm
  ON public.orders USING gin (customer_name gin_trgm_ops);

CREATE INDEX IF NOT EXISTS idx_orders_customer_phone_trgm
  ON public.orders USING gin (customer_phone gin_trgm_ops);

CREATE INDEX IF NOT EXISTS idx_orders_tracking_code_trgm
  ON public.orders USING gin (tracking_code gin_trgm_ops);

CREATE INDEX IF NOT EXISTS idx_orders_delivery_zone_name_trgm
  ON public.orders USING gin (delivery_zone_name gin_trgm_ops);

-- B.4 Dead-Stock Analytics RPC with bounded p_limit (default 200, hard cap 500)
DROP FUNCTION IF EXISTS public.get_dead_stock_variants(UUID, INTEGER);

CREATE OR REPLACE FUNCTION public.get_dead_stock_variants(
  p_restaurant_id UUID,
  p_days          INTEGER DEFAULT 30,
  p_limit         INTEGER DEFAULT 200
)
RETURNS TABLE (
  variant_id        UUID,
  sku               TEXT,
  stock_qty         INTEGER,
  moving_avg_cost   NUMERIC(12,4),
  locked_capital    NUMERIC(15,3),
  last_sale_at      TIMESTAMPTZ,
  days_unsold       INTEGER
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_days  INTEGER := GREATEST(1, COALESCE(p_days, 30));
  v_limit INTEGER := GREATEST(1, LEAST(COALESCE(p_limit, 200), 500));
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: عرض تقرير المخزون الراكد يتطلب صلاحية المالك أو المدير';
  END IF;

  RETURN QUERY
  WITH last_sales AS (
    SELECT
      sm.variant_id,
      MAX(sm.created_at) AS last_sale_at
    FROM public.stock_movements sm
    WHERE sm.restaurant_id = p_restaurant_id
      AND sm.movement_type = 'SALE'
    GROUP BY sm.variant_id
  )
  SELECT
    pv.id AS variant_id,
    pv.sku,
    pv.stock_qty,
    pv.moving_avg_cost,
    ROUND(pv.stock_qty * pv.moving_avg_cost, 3) AS locked_capital,
    ls.last_sale_at,
    GREATEST(
      0,
      FLOOR(EXTRACT(EPOCH FROM (now() - COALESCE(ls.last_sale_at, pv.created_at))) / 86400)::INTEGER
    ) AS days_unsold
  FROM public.product_variants pv
  LEFT JOIN last_sales ls ON ls.variant_id = pv.id
  WHERE pv.restaurant_id = p_restaurant_id
    AND pv.is_active = TRUE
    AND pv.stock_qty > 0
    AND COALESCE(ls.last_sale_at, pv.created_at) <= (now() - make_interval(days => v_days))
  ORDER BY locked_capital DESC, days_unsold DESC
  LIMIT v_limit;
END;
$$;

REVOKE ALL ON FUNCTION public.get_dead_stock_variants(UUID, INTEGER, INTEGER) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_dead_stock_variants(UUID, INTEGER, INTEGER) TO authenticated;


-- ============================================================================
-- PART C (P2-4): NO-BASE64 CHECK CONSTRAINT ON public.restaurants.theme_config
-- ============================================================================
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE conrelid = 'public.restaurants'::regclass
      AND conname = 'chk_restaurants_theme_config_no_base64'
  ) THEN
    ALTER TABLE public.restaurants
      ADD CONSTRAINT chk_restaurants_theme_config_no_base64
      CHECK (theme_config::text !~* 'data:image/|;base64,');
  END IF;
END;
$$;

COMMIT;
