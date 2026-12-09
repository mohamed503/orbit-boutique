-- ============================================================================
-- Migration 047: v8.2-P1 — Meta CAPI (Confirmed-COD Only), Meta Catalog Feed,
--                Campaign Links/Budgets, Buy-X-Get-Y & Real-Profit Attribution
-- ============================================================================
-- Guardrails:
--   1. Append-only & 100% idempotent (001..046 untouched).
--   2. Zero writes to journal_entries, stock_movements, or treasuries (0.000 drift).
--   3. Zero cost_price / moving_avg_cost exposure in catalog feed or anon RPCs.
--   4. Free-Tier safe daily UPSERT counters (campaign_daily_stats, product_funnel_daily).
--   5. Strict RBAC: CAPI secrets, campaign ROI, offline CSV -> owner/manager ONLY.
--   6. Currency: LYD NUMERIC(15,3) | Timezone: Africa/Tripoli (UTC+2).
-- ============================================================================

-- ============================================================================
-- PART A: Schema, Full Non-Partial FK Indexes & Strict RLS
-- ============================================================================

-- A.1 Owner/Manager Meta CAPI & Catalog Feed Settings (Token locked from client SELECT)
CREATE TABLE IF NOT EXISTS public.restaurant_marketing_secrets (
  restaurant_id            UUID PRIMARY KEY REFERENCES public.restaurants(id) ON DELETE CASCADE,
  meta_pixel_id            TEXT,
  meta_capi_token          TEXT,
  meta_test_event_code     TEXT,
  capi_enabled             BOOLEAN NOT NULL DEFAULT false,
  catalog_feed_enabled     BOOLEAN NOT NULL DEFAULT true,
  default_store_url        TEXT,
  updated_at               TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_by               UUID
);

ALTER TABLE public.restaurant_marketing_secrets ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.restaurant_marketing_secrets FROM PUBLIC, anon, authenticated;

-- A.2 Meta CAPI Dispatch Log (Deduplicated by restaurant_id + event_id)
CREATE TABLE IF NOT EXISTS public.meta_capi_dispatch_log (
  id                    UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id         UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  order_id              UUID NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  event_name            TEXT NOT NULL DEFAULT 'Purchase' CHECK (event_name IN ('Purchase')),
  event_id              TEXT NOT NULL,
  order_status_at_send  TEXT NOT NULL CHECK (order_status_at_send IN ('accepted', 'confirmed', 'preparing', 'ready', 'assigned', 'out_for_delivery', 'delivered', 'completed')),
  value_lyd             NUMERIC(15,3) NOT NULL DEFAULT 0.000,
  currency              TEXT NOT NULL DEFAULT 'LYD',
  dispatch_status       TEXT NOT NULL DEFAULT 'pending'
                        CHECK (dispatch_status IN ('pending', 'sent', 'failed', 'skipped')),
  http_status           INTEGER,
  response_summary      JSONB NOT NULL DEFAULT '{}'::jsonb,
  dispatched_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (restaurant_id, event_id)
);

CREATE INDEX IF NOT EXISTS idx_meta_capi_log_restaurant_id
  ON public.meta_capi_dispatch_log (restaurant_id, dispatched_at DESC);
CREATE INDEX IF NOT EXISTS idx_meta_capi_log_order_id
  ON public.meta_capi_dispatch_log (order_id);

ALTER TABLE public.meta_capi_dispatch_log ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.meta_capi_dispatch_log FROM PUBLIC, anon;
GRANT SELECT ON public.meta_capi_dispatch_log TO authenticated;
DROP POLICY IF EXISTS meta_capi_log_mgr_read ON public.meta_capi_dispatch_log;
CREATE POLICY meta_capi_log_mgr_read ON public.meta_capi_dispatch_log
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

-- A.3 Marketing Campaigns (Short links, Auto-Coupon, LYD Budgets, Ad Spend LYD/USD)
CREATE TABLE IF NOT EXISTS public.marketing_campaigns (
  id                UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id     UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  code              TEXT NOT NULL,
  name              TEXT NOT NULL,
  utm_source        TEXT NOT NULL DEFAULT 'facebook',
  utm_medium        TEXT NOT NULL DEFAULT 'paid_social',
  utm_campaign      TEXT NOT NULL,
  auto_coupon_id    UUID REFERENCES public.promo_codes(id) ON DELETE SET NULL,
  budget_limit_lyd  NUMERIC(15,3) NOT NULL DEFAULT 0.000 CHECK (budget_limit_lyd >= 0),
  budget_used_lyd   NUMERIC(15,3) NOT NULL DEFAULT 0.000 CHECK (budget_used_lyd >= 0),
  ad_spend_lyd      NUMERIC(15,3) NOT NULL DEFAULT 0.000 CHECK (ad_spend_lyd >= 0),
  ad_spend_usd      NUMERIC(15,3) NOT NULL DEFAULT 0.000 CHECK (ad_spend_usd >= 0),
  fx_rate_lyd       NUMERIC(15,4) NOT NULL DEFAULT 1.0000 CHECK (fx_rate_lyd > 0),
  is_active         BOOLEAN NOT NULL DEFAULT true,
  starts_at         TIMESTAMPTZ,
  ends_at           TIMESTAMPTZ,
  notes             TEXT,
  created_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (restaurant_id, code)
);

CREATE INDEX IF NOT EXISTS idx_marketing_campaigns_restaurant_id
  ON public.marketing_campaigns (restaurant_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_marketing_campaigns_auto_coupon_id
  ON public.marketing_campaigns (auto_coupon_id);
CREATE INDEX IF NOT EXISTS idx_marketing_campaigns_rest_utm
  ON public.marketing_campaigns (restaurant_id, utm_campaign);

ALTER TABLE public.marketing_campaigns ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.marketing_campaigns FROM PUBLIC, anon;
GRANT SELECT ON public.marketing_campaigns TO authenticated;
DROP POLICY IF EXISTS marketing_campaigns_mgr_read ON public.marketing_campaigns;
CREATE POLICY marketing_campaigns_mgr_read ON public.marketing_campaigns
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

-- A.4 Daily Aggregated Campaign Clicks (Free-Tier UPSERT Protection)
CREATE TABLE IF NOT EXISTS public.campaign_daily_stats (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id   UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  campaign_id     UUID NOT NULL REFERENCES public.marketing_campaigns(id) ON DELETE CASCADE,
  stat_date       DATE NOT NULL DEFAULT ((now() AT TIME ZONE 'Africa/Tripoli')::date),
  clicks_count    INTEGER NOT NULL DEFAULT 0 CHECK (clicks_count >= 0),
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (restaurant_id, campaign_id, stat_date)
);

CREATE INDEX IF NOT EXISTS idx_campaign_daily_stats_restaurant_id
  ON public.campaign_daily_stats (restaurant_id, stat_date DESC);
CREATE INDEX IF NOT EXISTS idx_campaign_daily_stats_campaign_id
  ON public.campaign_daily_stats (campaign_id);

ALTER TABLE public.campaign_daily_stats ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.campaign_daily_stats FROM PUBLIC, anon;
GRANT SELECT ON public.campaign_daily_stats TO authenticated;
DROP POLICY IF EXISTS campaign_daily_stats_mgr_read ON public.campaign_daily_stats;
CREATE POLICY campaign_daily_stats_mgr_read ON public.campaign_daily_stats
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

-- A.5 Daily Aggregated Product Funnel (1 row/product/day — Free-Tier Safe)
CREATE TABLE IF NOT EXISTS public.product_funnel_daily (
  id                UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id     UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  product_id        UUID NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  stat_date         DATE NOT NULL DEFAULT ((now() AT TIME ZONE 'Africa/Tripoli')::date),
  views             INTEGER NOT NULL DEFAULT 0 CHECK (views >= 0),
  add_to_cart       INTEGER NOT NULL DEFAULT 0 CHECK (add_to_cart >= 0),
  begin_checkout    INTEGER NOT NULL DEFAULT 0 CHECK (begin_checkout >= 0),
  orders_confirmed  INTEGER NOT NULL DEFAULT 0 CHECK (orders_confirmed >= 0),
  revenue_lyd       NUMERIC(15,3) NOT NULL DEFAULT 0.000,
  updated_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (restaurant_id, product_id, stat_date)
);

CREATE INDEX IF NOT EXISTS idx_product_funnel_daily_restaurant_id
  ON public.product_funnel_daily (restaurant_id, stat_date DESC);
CREATE INDEX IF NOT EXISTS idx_product_funnel_daily_product_id
  ON public.product_funnel_daily (product_id);

ALTER TABLE public.product_funnel_daily ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.product_funnel_daily FROM PUBLIC, anon;
GRANT SELECT ON public.product_funnel_daily TO authenticated;
DROP POLICY IF EXISTS product_funnel_daily_mgr_read ON public.product_funnel_daily;
CREATE POLICY product_funnel_daily_mgr_read ON public.product_funnel_daily
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

-- A.6 Extend promo_codes with buy_x_get_y support (idempotent)
ALTER TABLE public.promo_codes
  ADD COLUMN IF NOT EXISTS buy_qty          INTEGER NOT NULL DEFAULT 0 CHECK (buy_qty >= 0),
  ADD COLUMN IF NOT EXISTS get_qty          INTEGER NOT NULL DEFAULT 0 CHECK (get_qty >= 0),
  ADD COLUMN IF NOT EXISTS get_discount_pct NUMERIC(5,2) NOT NULL DEFAULT 100.00
    CHECK (get_discount_pct >= 0 AND get_discount_pct <= 100);

DO $$
DECLARE
  v_con TEXT;
BEGIN
  FOR v_con IN
    SELECT c.conname
    FROM pg_constraint c
    JOIN pg_class t ON t.oid = c.conrelid
    JOIN pg_namespace n ON n.oid = t.relnamespace
    WHERE n.nspname = 'public'
      AND t.relname = 'promo_codes'
      AND c.contype = 'c'
      AND pg_get_constraintdef(c.oid) ILIKE '%discount_type%'
  LOOP
    EXECUTE format('ALTER TABLE public.promo_codes DROP CONSTRAINT %I', v_con);
  END LOOP;

  ALTER TABLE public.promo_codes
    ADD CONSTRAINT promo_codes_discount_type_check
    CHECK (discount_type IN ('percent', 'fixed', 'free_delivery', 'buy_x_get_y'));
END;
$$;

-- ============================================================================
-- PART B: Helpers (SHA-256 Libyan Phone, Buy-X-Get-Y) & Order/Promo Upgrade
-- ============================================================================

CREATE OR REPLACE FUNCTION public._libyan_phone_sha256(p_phone TEXT)
RETURNS TEXT
LANGUAGE plpgsql
IMMUTABLE
SET search_path = public
AS $$
DECLARE
  v_norm TEXT := public._normalize_libyan_phone(p_phone);
  v_e164 TEXT;
BEGIN
  IF v_norm IS NULL OR v_norm = '' THEN
    RETURN NULL;
  END IF;
  -- Meta CAPI/Offline requires lowercase trimmed digits with country code, no '+' or spaces: 2189xxxxxxxx
  IF v_norm LIKE '09%' AND length(v_norm) = 10 THEN
    v_e164 := '218' || substr(v_norm, 2);
  ELSIF v_norm LIKE '218%' THEN
    v_e164 := v_norm;
  ELSE
    v_e164 := regexp_replace(v_norm, '[^0-9]', '', 'g');
  END IF;
  IF v_e164 = '' THEN
    RETURN NULL;
  END IF;
  RETURN encode(sha256(convert_to(v_e164, 'UTF8')), 'hex');
END;
$$;

REVOKE ALL ON FUNCTION public._libyan_phone_sha256(TEXT) FROM PUBLIC;

-- Deterministic Buy-X-Get-Y calculator: discounts cheapest eligible units
CREATE OR REPLACE FUNCTION public._compute_buy_x_get_y_discount(
  p_buy_qty          INTEGER,
  p_get_qty          INTEGER,
  p_get_discount_pct NUMERIC,
  p_items_json       JSONB
)
RETURNS NUMERIC(15,3)
LANGUAGE plpgsql
IMMUTABLE
SET search_path = public
AS $$
DECLARE
  v_group_size   INTEGER;
  v_total_units  INTEGER := 0;
  v_free_units   INTEGER := 0;
  v_discount     NUMERIC(15,3) := 0;
  v_pct          NUMERIC := LEAST(100, GREATEST(0, COALESCE(p_get_discount_pct, 100)));
  v_unit_prices  NUMERIC[] := '{}';
  v_item         JSONB;
  v_qty          INTEGER;
  v_price        NUMERIC(15,3);
  v_i            INTEGER;
  v_sorted       NUMERIC[];
BEGIN
  IF COALESCE(p_buy_qty, 0) <= 0 OR COALESCE(p_get_qty, 0) <= 0 OR v_pct <= 0 THEN
    RETURN 0.000;
  END IF;
  IF p_items_json IS NULL OR jsonb_typeof(p_items_json) <> 'array' THEN
    RETURN 0.000;
  END IF;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_items_json)
  LOOP
    v_qty := GREATEST(0, COALESCE((v_item->>'qty')::int, (v_item->>'quantity')::int, 0));
    v_price := GREATEST(0, ROUND(COALESCE((v_item->>'unit_price')::numeric, 0), 3));
    IF v_qty > 0 AND v_price > 0 THEN
      FOR v_i IN 1..LEAST(v_qty, 100) LOOP
        v_unit_prices := array_append(v_unit_prices, v_price);
        v_total_units := v_total_units + 1;
      END LOOP;
    END IF;
  END LOOP;

  v_group_size := p_buy_qty + p_get_qty;
  IF v_total_units < v_group_size THEN
    RETURN 0.000;
  END IF;

  v_free_units := (v_total_units / v_group_size) * p_get_qty;

  SELECT ARRAY(SELECT p FROM unnest(v_unit_prices) AS p ORDER BY p ASC)
    INTO v_sorted;

  FOR v_i IN 1..LEAST(v_free_units, COALESCE(array_length(v_sorted, 1), 0)) LOOP
    v_discount := ROUND(v_discount + ROUND(v_sorted[v_i] * (v_pct / 100.0), 3), 3);
  END LOOP;

  RETURN COALESCE(v_discount, 0.000);
END;
$$;

REVOKE ALL ON FUNCTION public._compute_buy_x_get_y_discount(INTEGER, INTEGER, NUMERIC, JSONB) FROM PUBLIC;

-- Upgrade validate_promo_code preserving exact 3-arg signature + returning buy_x_get_y metadata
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
  v_fp         TEXT;
  v_today      DATE := (now() AT TIME ZONE 'Africa/Tripoli')::date;
BEGIN
  v_fp := public._rate_limit_client_fp();

  IF NOT public.enforce_rpc_rate_limit(
    'validate_promo_code:' || COALESCE(p_restaurant_id::text, 'none') || ':' || v_fp,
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

  -- Check linked campaign budget limit if any
  PERFORM 1
  FROM public.marketing_campaigns mc
  WHERE mc.restaurant_id = p_restaurant_id
    AND mc.auto_coupon_id = v_promo.id
    AND mc.is_active = true
    AND mc.budget_limit_lyd > 0
    AND mc.budget_used_lyd >= mc.budget_limit_lyd;
  IF FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'تم استنفاد ميزانية الحملة الترويجية لهذا الكوبون');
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
    'free_delivery', (v_promo.discount_type = 'free_delivery'),
    'buy_qty', COALESCE(v_promo.buy_qty, 0),
    'get_qty', COALESCE(v_promo.get_qty, 0),
    'get_discount_pct', COALESCE(v_promo.get_discount_pct, 100.00)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.validate_promo_code(UUID, TEXT, NUMERIC) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.validate_promo_code(UUID, TEXT, NUMERIC) TO anon, authenticated;

-- Upgrade 20-arg create_odoo_store_order with buy_x_get_y & campaign budget cap
CREATE OR REPLACE FUNCTION public.create_odoo_store_order(
  p_restaurant_id     UUID,
  p_customer_name     TEXT,
  p_customer_phone    TEXT,
  p_customer_whatsapp TEXT,
  p_delivery_address  TEXT,
  p_gps_lat           DOUBLE PRECISION,
  p_gps_lng           DOUBLE PRECISION,
  p_delivery_fee      NUMERIC(15,3),
  p_deposit_paid      NUMERIC(15,3),
  p_order_note        TEXT,
  p_items             JSONB,
  p_delivery_zone_id  UUID,
  p_promo_code        TEXT,
  p_idempotency_key   TEXT,
  p_fbclid            TEXT,
  p_fbc               TEXT,
  p_fbp               TEXT,
  p_utm_source        TEXT,
  p_utm_medium        TEXT,
  p_utm_campaign      TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_tz               TEXT;
  v_today            DATE;
  v_display_number   INTEGER;
  v_cycle_number     SMALLINT;
  v_tracking_code    TEXT;
  v_is_staff         BOOLEAN := false;
  v_fp               TEXT;
  v_idem_key         TEXT := NULLIF(left(btrim(COALESCE(p_idempotency_key, '')), 120), '');
  v_existing_ord     public.orders%ROWTYPE;
  v_order_id         UUID;
  v_item             JSONB;
  v_prod_id          UUID;
  v_var_id           UUID;
  v_explicit_var     BOOLEAN;
  v_ptav_ids         UUID[];
  v_no_var_ids       UUID[];
  v_no_var_extra     NUMERIC(15,3) := 0;
  v_custom_vals      JSONB;
  v_qty              INTEGER;
  v_var              RECORD;
  v_unit_price       NUMERIC(15,3);
  v_subtotal         NUMERIC(15,3) := 0;
  v_delivery_fee     NUMERIC(15,3) := 0;
  v_discount_amount  NUMERIC(15,3) := 0;
  v_promo_code_clean TEXT := NULLIF(upper(btrim(COALESCE(p_promo_code, ''))), '');
  v_promo            public.promo_codes%ROWTYPE;
  v_free_delivery    BOOLEAN := false;
  v_zone_name        TEXT := NULL;
  v_quote            JSONB;
  v_deposit_paid     NUMERIC(15,3) := 0;
  v_total            NUMERIC(15,3);
  v_new_balance      INTEGER;
  v_variant_label    TEXT;
  v_items_json       JSONB := '[]'::jsonb;
  v_resolved_items   JSONB := '[]'::jsonb;
  v_lock_var_ids     UUID[] := '{}';
  v_ord_idx          INTEGER := 0;
  v_risk             JSONB;
BEGIN
  v_is_staff := public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager','cashier']);

  IF v_idem_key IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(
      hashtext('ord_idem:' || p_restaurant_id::text || ':' || v_idem_key)
    );

    SELECT * INTO v_existing_ord
    FROM public.orders
    WHERE restaurant_id = p_restaurant_id
      AND idempotency_key = v_idem_key
    LIMIT 1;

    IF FOUND THEN
      RETURN jsonb_build_object(
        'idempotent_replay', true,
        'order_id', v_existing_ord.id,
        'display_number', v_existing_ord.display_number,
        'tracking_code', v_existing_ord.tracking_code,
        'subtotal', v_existing_ord.subtotal_amount,
        'promo_code', v_existing_ord.promo_code,
        'discount_amount', COALESCE(v_existing_ord.discount_amount, 0),
        'delivery_fee', COALESCE(v_existing_ord.delivery_fee, 0),
        'total', v_existing_ord.total_amount,
        'deposit_paid', COALESCE(v_existing_ord.deposit_paid, 0),
        'cod_due', GREATEST(0, ROUND(v_existing_ord.total_amount - COALESCE(v_existing_ord.deposit_paid, 0), 3))
      );
    END IF;
  END IF;

  v_fp := public._rate_limit_client_fp('');

  IF NOT public.enforce_rpc_rate_limit(
       'create_odoo_store_order:' || p_restaurant_id::text || ':' || v_fp,
       CASE WHEN v_is_staff THEN 60 ELSE 10 END,
       60
     ) THEN
    RAISE EXCEPTION 'RATE_LIMIT_EXCEEDED: تم تجاوز الحد المسموح للطلبات من هذا الاتصال — يرجى المحاولة بعد دقيقة';
  END IF;

  IF v_fp LIKE 'fp:%' THEN
    IF NOT public.enforce_rpc_rate_limit(
         'create_odoo_store_order:' || p_restaurant_id::text || ':null_ip_store',
         CASE WHEN v_is_staff THEN 60 ELSE 30 END,
         60
       ) THEN
      RAISE EXCEPTION 'RATE_LIMIT_EXCEEDED: الضغط مرتفع حالياً على المتجر — يرجى المحاولة بعد دقيقة';
    END IF;
  END IF;

  IF NOT v_is_staff THEN
    IF NOT public.enforce_rpc_rate_limit(
         'create_odoo_store_order:' || p_restaurant_id::text || ':client:' || md5(COALESCE(NULLIF(regexp_replace(COALESCE(p_customer_phone, ''), '\D', '', 'g'), ''), 'anon')),
         5, 60
       ) THEN
      RAISE EXCEPTION 'RATE_LIMIT_EXCEEDED: تم تجاوز الحد المسموح لطلباتك — يرجى المحاولة بعد دقيقة';
    END IF;
  END IF;
  IF NOT public.enforce_rpc_rate_limit('create_odoo_store_order:' || p_restaurant_id::text || ':global', 120, 60) THEN
    RAISE EXCEPTION 'RATE_LIMIT_EXCEEDED: الضغط مرتفع حالياً على المتجر — يرجى المحاولة بعد دقيقة';
  END IF;

  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'Order must contain at least one item';
  END IF;
  IF jsonb_array_length(p_items) > 50 THEN
    RAISE EXCEPTION 'Order cannot exceed 50 items';
  END IF;

  SELECT timezone INTO v_tz
  FROM public.restaurants
  WHERE id = p_restaurant_id AND is_active = true;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'STORE_NOT_FOUND: المتجر غير موجود أو غير نشط';
  END IF;

  IF NOT v_is_staff
     AND p_delivery_zone_id IS NULL
     AND EXISTS (
       SELECT 1 FROM public.delivery_zones dz
       WHERE dz.restaurant_id = p_restaurant_id AND dz.is_active = true
     ) THEN
    RAISE EXCEPTION 'DELIVERY_ZONE_REQUIRED: يجب اختيار منطقة التوصيل لإتمام الطلب';
  END IF;

  v_today := (now() AT TIME ZONE COALESCE(v_tz, 'Africa/Tripoli'))::date;
  v_deposit_paid := 0;

  SELECT nq.display_number, nq.cycle_number
  INTO v_display_number, v_cycle_number
  FROM public.next_queue_number(p_restaurant_id, v_today) AS nq;

  v_tracking_code := 'OB-' || upper(substr(md5(gen_random_uuid()::text), 1, 8));

  INSERT INTO public.orders (
    restaurant_id, service_date, display_number, cycle_number, tracking_code,
    order_type, source_channel,
    customer_name, customer_phone, customer_whatsapp,
    delivery_zone_id, delivery_address, delivery_lat, delivery_lng, gps_lat, gps_lng,
    delivery_fee, deposit_paid, general_notes,
    payment_method, payment_status, status,
    subtotal_amount, discount_amount, total_amount, idempotency_key,
    fbclid, fbc, fbp, utm_source, utm_medium, utm_campaign
  )
  VALUES (
    p_restaurant_id, v_today, v_display_number, v_cycle_number, v_tracking_code,
    'store_delivery', 'storefront',
    left(btrim(COALESCE(p_customer_name, '')), 120),
    left(btrim(COALESCE(p_customer_phone, '')), 30),
    left(btrim(COALESCE(NULLIF(p_customer_whatsapp, ''), p_customer_phone, '')), 30),
    p_delivery_zone_id,
    left(btrim(COALESCE(p_delivery_address, '')), 300),
    CASE WHEN p_gps_lat IS NOT NULL THEN round(p_gps_lat::numeric, 6) ELSE NULL END,
    CASE WHEN p_gps_lng IS NOT NULL THEN round(p_gps_lng::numeric, 6) ELSE NULL END,
    p_gps_lat, p_gps_lng,
    0, v_deposit_paid,
    left(COALESCE(p_order_note, ''), 500),
    'cod', 'cod_pending', 'pending',
    0, 0, 0, v_idem_key,
    NULLIF(left(btrim(COALESCE(p_fbclid, '')), 150), ''),
    NULLIF(left(btrim(COALESCE(p_fbc, '')), 150), ''),
    NULLIF(left(btrim(COALESCE(p_fbp, '')), 150), ''),
    NULLIF(left(btrim(COALESCE(p_utm_source, '')), 80), ''),
    NULLIF(left(btrim(COALESCE(p_utm_medium, '')), 80), ''),
    NULLIF(left(btrim(COALESCE(p_utm_campaign, '')), 120), '')
  )
  RETURNING id INTO v_order_id;

  FOR v_item IN
    SELECT elem AS value
    FROM jsonb_array_elements(p_items) WITH ORDINALITY AS t(elem, ord)
    ORDER BY ord ASC
  LOOP
    v_ord_idx := v_ord_idx + 1;
    v_prod_id := NULLIF(v_item->>'product_id', '')::uuid;
    v_qty := COALESCE((v_item->>'qty')::integer, 1);
    IF v_qty < 1 OR v_qty > 100 THEN
      RAISE EXCEPTION 'INVALID_QTY: الكمية لكل صنف يجب أن تكون بين 1 و 100 (المُدخل: %)', v_qty;
    END IF;

    SELECT COALESCE(array_agg(x::uuid), '{}') INTO v_ptav_ids
    FROM jsonb_array_elements_text(COALESCE(v_item->'selected_ptav_ids', '[]'::jsonb)) AS x;

    IF NULLIF(v_item->>'variant_id', '') IS NOT NULL THEN
      v_explicit_var := true;
      v_var_id := (v_item->>'variant_id')::uuid;
    ELSE
      v_explicit_var := false;
      v_var_id := public.resolve_or_create_dynamic_variant(v_prod_id, v_ptav_ids);
    END IF;

    v_lock_var_ids := array_append(v_lock_var_ids, v_var_id);
    v_resolved_items := v_resolved_items || jsonb_build_array(jsonb_build_object(
      'ord', v_ord_idx,
      'variant_id', v_var_id,
      'explicit_var', v_explicit_var,
      'qty', v_qty,
      'selected_ptav_ids', COALESCE(v_item->'selected_ptav_ids', '[]'::jsonb),
      'no_variant_ptav_ids', COALESCE(v_item->'no_variant_ptav_ids', '[]'::jsonb),
      'custom_values', COALESCE(v_item->'custom_values', '{}'::jsonb),
      'variant_label', COALESCE(v_item->>'variant_label', ''),
      'item_note', COALESCE(v_item->>'item_note', '')
    ));
  END LOOP;

  PERFORM pv.id
  FROM public.product_variants pv
  WHERE pv.id = ANY(v_lock_var_ids)
    AND pv.restaurant_id = p_restaurant_id
  ORDER BY pv.id ASC
  FOR UPDATE OF pv;

  FOR v_item IN
    SELECT elem AS value
    FROM jsonb_array_elements(v_resolved_items) AS t(elem)
    ORDER BY (elem->>'variant_id')::uuid ASC, (elem->>'ord')::integer ASC
  LOOP
    v_var_id := (v_item->>'variant_id')::uuid;
    v_explicit_var := COALESCE((v_item->>'explicit_var')::boolean, false);
    v_qty := (v_item->>'qty')::integer;
    v_custom_vals := COALESCE(v_item->'custom_values', '{}'::jsonb);

    SELECT COALESCE(array_agg(x::uuid), '{}') INTO v_ptav_ids
    FROM jsonb_array_elements_text(COALESCE(v_item->'selected_ptav_ids', '[]'::jsonb)) AS x;

    SELECT COALESCE(array_agg(x::uuid), '{}') INTO v_no_var_ids
    FROM jsonb_array_elements_text(COALESCE(v_item->'no_variant_ptav_ids', '[]'::jsonb)) AS x;

    SELECT pv.id, pv.product_id, pv.sku, pv.size, pv.color, pv.price, pv.cost_price,
           pv.moving_avg_cost, pv.stock_qty, pv.is_dynamic, p.name AS product_name
    INTO v_var
    FROM public.product_variants pv
    JOIN public.products p ON p.id = pv.product_id
    WHERE pv.id = v_var_id
      AND pv.restaurant_id = p_restaurant_id
      AND pv.is_active = true
      AND p.is_active = true
    FOR UPDATE OF pv;

    IF v_var.id IS NULL THEN
      RAISE EXCEPTION 'Active variant not found: %', v_var_id;
    END IF;

    IF NOT v_var.is_dynamic AND v_var.stock_qty < v_qty THEN
      RAISE EXCEPTION 'Insufficient stock for SKU % (available: %, requested: %)', v_var.sku, v_var.stock_qty, v_qty;
    END IF;

    SELECT COALESCE(SUM(GREATEST(0, COALESCE(ptav.price_extra, 0))), 0)
    INTO v_no_var_extra
    FROM public.product_template_attribute_values ptav
    JOIN public.product_attributes pa ON pa.id = ptav.attribute_id
    WHERE ptav.id = ANY(v_no_var_ids)
      AND ptav.product_id = v_var.product_id
      AND ptav.restaurant_id = p_restaurant_id
      AND ptav.ptav_active = true
      AND pa.create_variant = 'no_variant';

    IF v_explicit_var THEN
      v_unit_price := ROUND(GREATEST(0, COALESCE(v_var.price, 0)) + v_no_var_extra, 3);
    ELSIF cardinality(v_ptav_ids) > 0 THEN
      v_unit_price := ROUND(GREATEST(0, public.calculate_combination_price(v_var.product_id, v_ptav_ids)) + v_no_var_extra, 3);
    ELSE
      v_unit_price := ROUND(GREATEST(0, COALESCE(v_var.price, 0)) + v_no_var_extra, 3);
    END IF;

    IF NOT v_var.is_dynamic THEN
      v_new_balance := v_var.stock_qty - v_qty;
      UPDATE public.product_variants
      SET stock_qty = v_new_balance, updated_at = now()
      WHERE id = v_var.id;

      INSERT INTO public.stock_movements (
        restaurant_id, variant_id, movement_type, qty_delta, balance_after, ref_order_id, note
      )
      VALUES (
        p_restaurant_id, v_var.id, 'SALE', -v_qty, v_new_balance, v_order_id, 'بيع طلب متجر'
      );
    END IF;

    v_variant_label := COALESCE(
      NULLIF(btrim(COALESCE(v_item->>'variant_label', '')), ''),
      NULLIF(btrim(concat_ws(' / ', NULLIF(v_var.color, ''), NULLIF(v_var.size, ''))), ''),
      v_var.sku
    );

    INSERT INTO public.order_items (
      restaurant_id, order_id, dish_id, variant_id, sku, variant_label,
      dish_name, unit_price, unit_cost_snapshot, quantity,
      no_variant_ptav_ids, custom_values, item_note
    )
    VALUES (
      p_restaurant_id, v_order_id, v_var.product_id, v_var.id, v_var.sku, v_variant_label,
      v_var.product_name || ' [' || v_var.sku || ']',
      v_unit_price, COALESCE(NULLIF(v_var.moving_avg_cost, 0), v_var.cost_price, 0), v_qty,
      v_no_var_ids, v_custom_vals,
      COALESCE(v_item->>'item_note', '')
    );

    v_items_json := v_items_json || jsonb_build_array(jsonb_build_object(
      'product_id', v_var.product_id,
      'variant_id', v_var.id,
      'sku', v_var.sku,
      'name', v_var.product_name,
      'variant_label', v_variant_label,
      'qty', v_qty,
      'unit_price', v_unit_price,
      'line_total', ROUND(v_unit_price * v_qty, 3)
    ));

    v_subtotal := ROUND(v_subtotal + ROUND(v_unit_price * v_qty, 3), 3);
  END LOOP;

  IF v_promo_code_clean IS NOT NULL THEN
    SELECT * INTO v_promo
    FROM public.promo_codes
    WHERE restaurant_id = p_restaurant_id
      AND upper(code) = v_promo_code_clean
      AND is_active = true
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'INVALID_PROMO_CODE: كود الخصم (%) غير صالح أو غير نشط', v_promo_code_clean;
    END IF;
    IF v_promo.expires_at IS NOT NULL AND v_promo.expires_at < v_today THEN
      RAISE EXCEPTION 'PROMO_EXPIRED: انتهت صلاحية كود الخصم (%)', v_promo_code_clean;
    END IF;
    IF v_promo.max_uses IS NOT NULL AND v_promo.used_count >= v_promo.max_uses THEN
      RAISE EXCEPTION 'PROMO_LIMIT_REACHED: تم استنفاد الحد الأقصى لاستخدام الكوبون (%)', v_promo_code_clean;
    END IF;
    IF v_subtotal < COALESCE(v_promo.min_order_amount, 0) THEN
      RAISE EXCEPTION 'PROMO_MIN_ORDER: الحد الأدنى للطلب لهذا الكوبون هو % د.ل', v_promo.min_order_amount;
    END IF;

    IF v_promo.discount_type = 'percent' THEN
      v_discount_amount := LEAST(v_subtotal, ROUND(v_subtotal * (v_promo.discount_value / 100.0), 3));
    ELSIF v_promo.discount_type = 'fixed' THEN
      v_discount_amount := LEAST(v_subtotal, ROUND(v_promo.discount_value, 3));
    ELSIF v_promo.discount_type = 'free_delivery' THEN
      v_free_delivery := true;
    ELSIF v_promo.discount_type = 'buy_x_get_y' THEN
      v_discount_amount := LEAST(
        v_subtotal,
        public._compute_buy_x_get_y_discount(
          COALESCE(v_promo.buy_qty, 0),
          COALESCE(v_promo.get_qty, 0),
          COALESCE(v_promo.get_discount_pct, 100.00),
          v_items_json
        )
      );
    END IF;

    -- v8.2-P1: Enforce linked marketing campaign LYD budget cap if configured
    IF v_discount_amount > 0 THEN
      PERFORM 1
      FROM public.marketing_campaigns mc
      WHERE mc.restaurant_id = p_restaurant_id
        AND mc.auto_coupon_id = v_promo.id
        AND mc.is_active = true
        AND mc.budget_limit_lyd > 0
        AND (mc.budget_used_lyd + v_discount_amount) > mc.budget_limit_lyd;
      IF FOUND THEN
        RAISE EXCEPTION 'CAMPAIGN_BUDGET_EXCEEDED: تم استنفاد ميزانية الحملة الترويجية لهذا الكوبون (%)', v_promo_code_clean;
      END IF;

      UPDATE public.marketing_campaigns
      SET budget_used_lyd = ROUND(budget_used_lyd + v_discount_amount, 3),
          updated_at = now()
      WHERE restaurant_id = p_restaurant_id
        AND auto_coupon_id = v_promo.id
        AND is_active = true;
    END IF;

    UPDATE public.promo_codes
    SET used_count = used_count + 1
    WHERE id = v_promo.id;
  END IF;

  IF p_delivery_zone_id IS NOT NULL THEN
    v_quote := public.get_delivery_quote(p_restaurant_id, p_delivery_zone_id, v_subtotal);
    IF COALESCE((v_quote->>'ok')::boolean, false) IS NOT TRUE THEN
      RAISE EXCEPTION 'INVALID_DELIVERY_ZONE: %', COALESCE(v_quote->>'error', 'منطقة التوصيل غير صالحة');
    END IF;
    v_delivery_fee := ROUND(COALESCE((v_quote->>'fee')::numeric, 0), 3);
    v_zone_name := v_quote->>'zone_name';
  ELSIF v_is_staff THEN
    v_delivery_fee := GREATEST(0, ROUND(COALESCE(p_delivery_fee, 0), 3));
  ELSE
    v_delivery_fee := 0;
  END IF;

  IF v_free_delivery THEN
    v_delivery_fee := 0;
  END IF;

  v_total := GREATEST(0, ROUND(v_subtotal - v_discount_amount + v_delivery_fee, 3));

  -- v8.1-P1: Compute deterministic COD Risk Score (excluding current in-flight order)
  v_risk := public._compute_cod_risk_score(
    p_restaurant_id, p_customer_phone, v_total, p_delivery_zone_id, v_order_id
  );

  UPDATE public.orders
  SET subtotal_amount    = v_subtotal,
      promo_code         = v_promo_code_clean,
      discount_amount    = v_discount_amount,
      delivery_fee       = v_delivery_fee,
      delivery_zone_name = v_zone_name,
      deposit_paid       = v_deposit_paid,
      total_amount       = v_total,
      items_json         = v_items_json,
      cod_risk_score     = COALESCE((v_risk->>'score')::smallint, 0),
      cod_risk_reasons   = COALESCE(v_risk->'reasons', '[]'::jsonb),
      updated_at         = now()
  WHERE id = v_order_id;

  RETURN jsonb_build_object(
    'order_id', v_order_id,
    'display_number', v_display_number,
    'tracking_code', v_tracking_code,
    'subtotal', v_subtotal,
    'promo_code', v_promo_code_clean,
    'discount_amount', v_discount_amount,
    'delivery_fee', v_delivery_fee,
    'total', v_total,
    'deposit_paid', v_deposit_paid,
    'cod_due', GREATEST(0, ROUND(v_total - v_deposit_paid, 3))
  );
END;
$$;

REVOKE ALL ON FUNCTION public.create_odoo_store_order(
  UUID, TEXT, TEXT, TEXT, TEXT, DOUBLE PRECISION, DOUBLE PRECISION,
  NUMERIC, NUMERIC, TEXT, JSONB, UUID, TEXT, TEXT,
  TEXT, TEXT, TEXT, TEXT, TEXT, TEXT
) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.create_odoo_store_order(
  UUID, TEXT, TEXT, TEXT, TEXT, DOUBLE PRECISION, DOUBLE PRECISION,
  NUMERIC, NUMERIC, TEXT, JSONB, UUID, TEXT, TEXT,
  TEXT, TEXT, TEXT, TEXT, TEXT, TEXT
) TO anon, authenticated;

-- ============================================================================
-- PART C: Meta CAPI Settings, Confirmed-COD Dispatch & Offline CSV Export
-- ============================================================================

CREATE OR REPLACE FUNCTION public.save_meta_capi_settings(
  p_restaurant_id         UUID,
  p_meta_pixel_id         TEXT DEFAULT NULL,
  p_capi_token            TEXT DEFAULT NULL,
  p_test_event_code       TEXT DEFAULT NULL,
  p_capi_enabled          BOOLEAN DEFAULT NULL,
  p_catalog_feed_enabled  BOOLEAN DEFAULT NULL,
  p_default_store_url     TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_row public.restaurant_marketing_secrets%ROWTYPE;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: إدارة إعدادات Meta CAPI مقتصرة على المالك والمدير فقط';
  END IF;

  INSERT INTO public.restaurant_marketing_secrets (
    restaurant_id, meta_pixel_id, meta_capi_token, meta_test_event_code,
    capi_enabled, catalog_feed_enabled, default_store_url, updated_at, updated_by
  )
  VALUES (
    p_restaurant_id,
    NULLIF(btrim(COALESCE(p_meta_pixel_id, '')), ''),
    NULLIF(btrim(COALESCE(p_capi_token, '')), ''),
    NULLIF(btrim(COALESCE(p_test_event_code, '')), ''),
    COALESCE(p_capi_enabled, false),
    COALESCE(p_catalog_feed_enabled, true),
    NULLIF(btrim(COALESCE(p_default_store_url, '')), ''),
    now(),
    auth.uid()
  )
  ON CONFLICT (restaurant_id) DO UPDATE SET
    meta_pixel_id        = CASE WHEN p_meta_pixel_id IS NULL THEN public.restaurant_marketing_secrets.meta_pixel_id
                                ELSE NULLIF(btrim(p_meta_pixel_id), '') END,
    meta_capi_token      = CASE WHEN p_capi_token IS NULL OR btrim(p_capi_token) = '' THEN public.restaurant_marketing_secrets.meta_capi_token
                                ELSE btrim(p_capi_token) END,
    meta_test_event_code = CASE WHEN p_test_event_code IS NULL THEN public.restaurant_marketing_secrets.meta_test_event_code
                                ELSE NULLIF(btrim(p_test_event_code), '') END,
    capi_enabled         = COALESCE(p_capi_enabled, public.restaurant_marketing_secrets.capi_enabled),
    catalog_feed_enabled = COALESCE(p_catalog_feed_enabled, public.restaurant_marketing_secrets.catalog_feed_enabled),
    default_store_url    = CASE WHEN p_default_store_url IS NULL THEN public.restaurant_marketing_secrets.default_store_url
                                ELSE NULLIF(btrim(p_default_store_url), '') END,
    updated_at           = now(),
    updated_by           = auth.uid()
  RETURNING * INTO v_row;

  RETURN jsonb_build_object(
    'ok', true,
    'meta_pixel_id', v_row.meta_pixel_id,
    'has_capi_token', (v_row.meta_capi_token IS NOT NULL AND length(v_row.meta_capi_token) > 0),
    'meta_test_event_code', v_row.meta_test_event_code,
    'capi_enabled', v_row.capi_enabled,
    'catalog_feed_enabled', v_row.catalog_feed_enabled,
    'default_store_url', v_row.default_store_url,
    'updated_at', v_row.updated_at
  );
END;
$$;

REVOKE ALL ON FUNCTION public.save_meta_capi_settings(UUID, TEXT, TEXT, TEXT, BOOLEAN, BOOLEAN, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.save_meta_capi_settings(UUID, TEXT, TEXT, TEXT, BOOLEAN, BOOLEAN, TEXT) TO authenticated;

CREATE OR REPLACE FUNCTION public.get_meta_capi_settings(p_restaurant_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_row        public.restaurant_marketing_secrets%ROWTYPE;
  v_sent_count INTEGER := 0;
  v_fail_count INTEGER := 0;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: عرض إعدادات Meta CAPI مقتصر على المالك والمدير فقط';
  END IF;

  SELECT * INTO v_row
  FROM public.restaurant_marketing_secrets
  WHERE restaurant_id = p_restaurant_id;

  SELECT
    COUNT(*) FILTER (WHERE dispatch_status = 'sent'),
    COUNT(*) FILTER (WHERE dispatch_status = 'failed')
  INTO v_sent_count, v_fail_count
  FROM public.meta_capi_dispatch_log
  WHERE restaurant_id = p_restaurant_id;

  RETURN jsonb_build_object(
    'ok', true,
    'meta_pixel_id', COALESCE(v_row.meta_pixel_id, ''),
    'has_capi_token', (v_row.meta_capi_token IS NOT NULL AND length(v_row.meta_capi_token) > 0),
    'meta_test_event_code', COALESCE(v_row.meta_test_event_code, ''),
    'capi_enabled', COALESCE(v_row.capi_enabled, false),
    'catalog_feed_enabled', COALESCE(v_row.catalog_feed_enabled, true),
    'default_store_url', COALESCE(v_row.default_store_url, ''),
    'sent_count', v_sent_count,
    'failed_count', v_fail_count,
    'updated_at', v_row.updated_at
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_meta_capi_settings(UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_meta_capi_settings(UUID) TO authenticated;

-- Returns Confirmed-COD-only Meta CAPI payload for an order (rejects unconfirmed/cancelled/failed)
CREATE OR REPLACE FUNCTION public.get_meta_capi_order_payload(
  p_restaurant_id UUID,
  p_order_id      UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ord         public.orders%ROWTYPE;
  v_event_id    TEXT;
  v_already     BOOLEAN := false;
  v_phone_hash  TEXT;
  v_content_ids TEXT[];
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تجهيز حدث Meta CAPI مقتصر على المالك والمدير فقط';
  END IF;

  SELECT * INTO v_ord
  FROM public.orders
  WHERE id = p_order_id AND restaurant_id = p_restaurant_id;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'code', 'not_found', 'error', 'الطلب غير موجود');
  END IF;

  -- STRICT Confirmed-COD Only Rule: never send Purchase for new/pending/cancelled/delivery_failed
  IF v_ord.status NOT IN ('accepted', 'preparing', 'ready', 'assigned', 'out_for_delivery', 'delivered', 'completed') THEN
    RETURN jsonb_build_object(
      'ok', false,
      'code', 'order_not_confirmed',
      'status', v_ord.status,
      'error', 'لا يُرسل حدث Purchase إلى Meta CAPI إلا للطلبات المؤكدة أو المسلّمة فقط'
    );
  END IF;

  v_event_id := 'purchase_' || v_ord.id::text;

  SELECT EXISTS (
    SELECT 1 FROM public.meta_capi_dispatch_log
    WHERE restaurant_id = p_restaurant_id
      AND event_id = v_event_id
      AND dispatch_status = 'sent'
  ) INTO v_already;

  v_phone_hash := public._libyan_phone_sha256(v_ord.customer_phone);

  SELECT COALESCE(array_agg(DISTINCT oi.variant_id::text) FILTER (WHERE oi.variant_id IS NOT NULL), '{}')
  INTO v_content_ids
  FROM public.order_items oi
  WHERE oi.order_id = v_ord.id;

  RETURN jsonb_build_object(
    'ok', true,
    'already_sent', v_already,
    'event_name', 'Purchase',
    'event_id', v_event_id,
    'event_time', floor(extract(epoch FROM COALESCE(v_ord.updated_at, v_ord.created_at)))::bigint,
    'order_id', v_ord.id,
    'display_number', v_ord.display_number,
    'order_status', v_ord.status,
    'currency', 'LYD',
    'value', ROUND(COALESCE(v_ord.total_amount, 0), 3),
    'ph_sha256', v_phone_hash,
    'fbc', v_ord.fbc,
    'fbp', v_ord.fbp,
    'fbclid', v_ord.fbclid,
    'content_ids', to_jsonb(v_content_ids),
    'content_type', 'product'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_meta_capi_order_payload(UUID, UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_meta_capi_order_payload(UUID, UUID) TO authenticated;

CREATE OR REPLACE FUNCTION public.record_meta_capi_dispatch(
  p_restaurant_id    UUID,
  p_order_id         UUID,
  p_event_id         TEXT,
  p_order_status     TEXT,
  p_value_lyd        NUMERIC,
  p_dispatch_status  TEXT,
  p_http_status      INTEGER DEFAULT NULL,
  p_response_summary JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_id UUID;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تسجيل حالة Meta CAPI مقتصر على المالك والمدير فقط';
  END IF;

  INSERT INTO public.meta_capi_dispatch_log (
    restaurant_id, order_id, event_name, event_id, order_status_at_send,
    value_lyd, currency, dispatch_status, http_status, response_summary, dispatched_at
  )
  VALUES (
    p_restaurant_id, p_order_id, 'Purchase', btrim(p_event_id), p_order_status,
    ROUND(COALESCE(p_value_lyd, 0), 3), 'LYD', p_dispatch_status, p_http_status,
    COALESCE(p_response_summary, '{}'::jsonb), now()
  )
  ON CONFLICT (restaurant_id, event_id) DO UPDATE SET
    dispatch_status  = CASE WHEN public.meta_capi_dispatch_log.dispatch_status = 'sent'
                            THEN 'sent' ELSE EXCLUDED.dispatch_status END,
    http_status      = COALESCE(EXCLUDED.http_status, public.meta_capi_dispatch_log.http_status),
    response_summary = EXCLUDED.response_summary,
    dispatched_at    = now()
  RETURNING id INTO v_id;

  RETURN jsonb_build_object('ok', true, 'id', v_id, 'event_id', btrim(p_event_id), 'dispatch_status', p_dispatch_status);
END;
$$;

REVOKE ALL ON FUNCTION public.record_meta_capi_dispatch(UUID, UUID, TEXT, TEXT, NUMERIC, TEXT, INTEGER, JSONB) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.record_meta_capi_dispatch(UUID, UUID, TEXT, TEXT, NUMERIC, TEXT, INTEGER, JSONB) TO authenticated;

-- Zero-API Manual Upload CSV for Meta Ads Manager Offline Conversions (Confirmed/Delivered Only)
CREATE OR REPLACE FUNCTION public.export_meta_offline_conversions_csv(
  p_restaurant_id  UUID,
  p_date_from      DATE DEFAULT NULL,
  p_date_to        DATE DEFAULT NULL,
  p_only_delivered BOOLEAN DEFAULT false
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_from  DATE := COALESCE(p_date_from, ((now() AT TIME ZONE 'Africa/Tripoli')::date - 30));
  v_to    DATE := COALESCE(p_date_to, (now() AT TIME ZONE 'Africa/Tripoli')::date);
  v_rows  JSONB;
  v_total NUMERIC(15,3) := 0;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تصدير تحويلات ميتا أوفلاين مقتصر على المالك والمدير فقط';
  END IF;

  SELECT
    COALESCE(jsonb_agg(jsonb_build_object(
      'event_name', 'Purchase',
      'event_time', to_char(o.created_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
      'currency', 'LYD',
      'value', ROUND(COALESCE(o.total_amount, 0), 3),
      'order_id', 'ORD-' || COALESCE(o.display_number::text, left(o.id::text, 8)),
      'event_id', 'purchase_' || o.id::text,
      'phone_sha256', public._libyan_phone_sha256(o.customer_phone),
      'utm_campaign', COALESCE(o.utm_campaign, ''),
      'status', o.status
    ) ORDER BY o.created_at DESC), '[]'::jsonb),
    COALESCE(ROUND(SUM(COALESCE(o.total_amount, 0)), 3), 0.000)
  INTO v_rows, v_total
  FROM public.orders o
  WHERE o.restaurant_id = p_restaurant_id
    AND (
      (p_only_delivered AND o.status = 'delivered')
      OR (NOT p_only_delivered AND o.status IN ('accepted', 'preparing', 'ready', 'assigned', 'out_for_delivery', 'delivered', 'completed'))
    )
    AND (o.created_at AT TIME ZONE 'Africa/Tripoli')::date BETWEEN v_from AND v_to;

  RETURN jsonb_build_object(
    'ok', true,
    'date_from', v_from,
    'date_to', v_to,
    'count', jsonb_array_length(v_rows),
    'total_value_lyd', v_total,
    'rows', v_rows
  );
END;
$$;

REVOKE ALL ON FUNCTION public.export_meta_offline_conversions_csv(UUID, DATE, DATE, BOOLEAN) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.export_meta_offline_conversions_csv(UUID, DATE, DATE, BOOLEAN) TO authenticated;

-- ============================================================================
-- PART D: Public Meta Product Catalog Feed RPC (STRICTLY ZERO COST EXPOSURE)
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
  v_base       TEXT := regexp_replace(btrim(COALESCE(p_base_url, '')), '/+$', '');
  v_feed_on    BOOLEAN := true;
  v_rows       JSONB;
BEGIN
  SELECT COALESCE(NULLIF(btrim(r.name), ''), 'Orbit Boutique Women')
  INTO v_store_name
  FROM public.restaurants r
  WHERE r.id = p_restaurant_id AND r.is_active = true;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'المتجر غير موجود أو غير نشط', 'rows', '[]'::jsonb);
  END IF;

  SELECT
    COALESCE(s.catalog_feed_enabled, true),
    COALESCE(NULLIF(v_base, ''), NULLIF(regexp_replace(btrim(COALESCE(s.default_store_url, '')), '/+$', ''), ''), 'https://orbit-boutique.example')
  INTO v_feed_on, v_base
  FROM public.restaurant_marketing_secrets s
  WHERE s.restaurant_id = p_restaurant_id;

  IF NOT FOUND THEN
    v_feed_on := true;
    v_base := COALESCE(NULLIF(v_base, ''), 'https://orbit-boutique.example');
  END IF;

  IF NOT v_feed_on THEN
    RETURN jsonb_build_object('ok', false, 'error', 'تغذية كتالوج ميتا معطّلة لهذا المتجر', 'rows', '[]'::jsonb);
  END IF;

  -- STRICT: NEVER select cost_price or moving_avg_cost
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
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
  ) ORDER BY p.name ASC, pv.sku ASC), '[]'::jsonb)
  INTO v_rows
  FROM public.product_variants pv
  JOIN public.products p ON p.id = pv.product_id
  WHERE pv.restaurant_id = p_restaurant_id
    AND pv.is_active = true
    AND p.is_active = true
    AND COALESCE(pv.is_dynamic, false) = false;

  RETURN jsonb_build_object(
    'ok', true,
    'brand', v_store_name,
    'count', jsonb_array_length(v_rows),
    'rows', v_rows
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_meta_catalog_feed_rows(UUID, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_meta_catalog_feed_rows(UUID, TEXT) TO anon, authenticated;

-- ============================================================================
-- PART E: Marketing Campaigns, Daily Funnel UPSERT & Real-Profit Attribution
-- ============================================================================

CREATE OR REPLACE FUNCTION public.upsert_marketing_campaign(
  p_restaurant_id    UUID,
  p_code             TEXT,
  p_name             TEXT,
  p_utm_campaign     TEXT DEFAULT NULL,
  p_utm_source       TEXT DEFAULT 'facebook',
  p_utm_medium       TEXT DEFAULT 'paid_social',
  p_auto_coupon_id   UUID DEFAULT NULL,
  p_budget_limit_lyd NUMERIC DEFAULT 0,
  p_ad_spend_lyd     NUMERIC DEFAULT 0,
  p_ad_spend_usd     NUMERIC DEFAULT 0,
  p_fx_rate_lyd      NUMERIC DEFAULT 1.0000,
  p_is_active        BOOLEAN DEFAULT true,
  p_notes            TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_code TEXT := upper(regexp_replace(btrim(COALESCE(p_code, '')), '[^A-Za-z0-9_-]', '', 'g'));
  v_utm  TEXT := COALESCE(NULLIF(btrim(COALESCE(p_utm_campaign, '')), ''), lower(v_code));
  v_row  public.marketing_campaigns%ROWTYPE;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: إدارة الحملات التسويقية مقتصرة على المالك والمدير فقط';
  END IF;

  IF v_code = '' THEN
    RAISE EXCEPTION 'INVALID_CAMPAIGN_CODE: يرجى إدخال رمز قصير صالح للحملة (أحرف إنجليزية وأرقام)';
  END IF;

  IF btrim(COALESCE(p_name, '')) = '' THEN
    RAISE EXCEPTION 'INVALID_CAMPAIGN_NAME: يرجى إدخال اسم الحملة';
  END IF;

  IF p_auto_coupon_id IS NOT NULL THEN
    PERFORM 1 FROM public.promo_codes
    WHERE id = p_auto_coupon_id AND restaurant_id = p_restaurant_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'INVALID_AUTO_COUPON: الكوبون المربوط غير موجود في هذا المتجر';
    END IF;
  END IF;

  INSERT INTO public.marketing_campaigns (
    restaurant_id, code, name, utm_source, utm_medium, utm_campaign,
    auto_coupon_id, budget_limit_lyd, ad_spend_lyd, ad_spend_usd, fx_rate_lyd,
    is_active, notes, updated_at
  )
  VALUES (
    p_restaurant_id,
    v_code,
    left(btrim(p_name), 120),
    COALESCE(NULLIF(btrim(p_utm_source), ''), 'facebook'),
    COALESCE(NULLIF(btrim(p_utm_medium), ''), 'paid_social'),
    left(v_utm, 120),
    p_auto_coupon_id,
    GREATEST(0, ROUND(COALESCE(p_budget_limit_lyd, 0), 3)),
    GREATEST(0, ROUND(COALESCE(p_ad_spend_lyd, 0), 3)),
    GREATEST(0, ROUND(COALESCE(p_ad_spend_usd, 0), 3)),
    GREATEST(0.0001, ROUND(COALESCE(p_fx_rate_lyd, 1.0000), 4)),
    COALESCE(p_is_active, true),
    NULLIF(left(btrim(COALESCE(p_notes, '')), 400), ''),
    now()
  )
  ON CONFLICT (restaurant_id, code) DO UPDATE SET
    name             = EXCLUDED.name,
    utm_source       = EXCLUDED.utm_source,
    utm_medium       = EXCLUDED.utm_medium,
    utm_campaign     = EXCLUDED.utm_campaign,
    auto_coupon_id   = EXCLUDED.auto_coupon_id,
    budget_limit_lyd = EXCLUDED.budget_limit_lyd,
    ad_spend_lyd     = EXCLUDED.ad_spend_lyd,
    ad_spend_usd     = EXCLUDED.ad_spend_usd,
    fx_rate_lyd      = EXCLUDED.fx_rate_lyd,
    is_active        = EXCLUDED.is_active,
    notes            = EXCLUDED.notes,
    updated_at       = now()
  RETURNING * INTO v_row;

  RETURN jsonb_build_object(
    'ok', true,
    'id', v_row.id,
    'code', v_row.code,
    'name', v_row.name,
    'utm_campaign', v_row.utm_campaign,
    'budget_limit_lyd', v_row.budget_limit_lyd,
    'budget_used_lyd', v_row.budget_used_lyd,
    'ad_spend_lyd', v_row.ad_spend_lyd,
    'ad_spend_usd', v_row.ad_spend_usd,
    'fx_rate_lyd', v_row.fx_rate_lyd,
    'is_active', v_row.is_active
  );
END;
$$;

REVOKE ALL ON FUNCTION public.upsert_marketing_campaign(
  UUID, TEXT, TEXT, TEXT, TEXT, TEXT, UUID, NUMERIC, NUMERIC, NUMERIC, NUMERIC, BOOLEAN, TEXT
) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.upsert_marketing_campaign(
  UUID, TEXT, TEXT, TEXT, TEXT, TEXT, UUID, NUMERIC, NUMERIC, NUMERIC, NUMERIC, BOOLEAN, TEXT
) TO authenticated;

-- Public short-link campaign resolver + Free-Tier daily UPSERT click counter (0 cost/spend leak)
CREATE OR REPLACE FUNCTION public.resolve_campaign_landing(
  p_restaurant_id UUID,
  p_campaign_code TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_code       TEXT := upper(regexp_replace(btrim(COALESCE(p_campaign_code, '')), '[^A-Za-z0-9_-]', '', 'g'));
  v_fp         TEXT := public._rate_limit_client_fp();
  v_today      DATE := (now() AT TIME ZONE 'Africa/Tripoli')::date;
  v_camp       public.marketing_campaigns%ROWTYPE;
  v_coupon     TEXT := NULL;
BEGIN
  IF v_code = '' THEN
    RETURN jsonb_build_object('ok', false, 'error', 'رمز الحملة فارغ');
  END IF;

  IF NOT public.enforce_rpc_rate_limit(
    'resolve_campaign_landing:' || COALESCE(p_restaurant_id::text, 'none') || ':' || v_fp,
    40,
    60
  ) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'RATE_LIMITED');
  END IF;

  SELECT * INTO v_camp
  FROM public.marketing_campaigns
  WHERE restaurant_id = p_restaurant_id
    AND code = v_code
    AND is_active = true
  LIMIT 1;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'الحملة غير موجودة أو متوقفة');
  END IF;

  INSERT INTO public.campaign_daily_stats (restaurant_id, campaign_id, stat_date, clicks_count, updated_at)
  VALUES (p_restaurant_id, v_camp.id, v_today, 1, now())
  ON CONFLICT (restaurant_id, campaign_id, stat_date) DO UPDATE SET
    clicks_count = public.campaign_daily_stats.clicks_count + 1,
    updated_at   = now();

  IF v_camp.auto_coupon_id IS NOT NULL THEN
    SELECT pc.code INTO v_coupon
    FROM public.promo_codes pc
    WHERE pc.id = v_camp.auto_coupon_id
      AND pc.restaurant_id = p_restaurant_id
      AND pc.is_active = true
      AND (v_camp.budget_limit_lyd = 0 OR v_camp.budget_used_lyd < v_camp.budget_limit_lyd);
  END IF;

  RETURN jsonb_build_object(
    'ok', true,
    'campaign_code', v_camp.code,
    'utm_source', v_camp.utm_source,
    'utm_medium', v_camp.utm_medium,
    'utm_campaign', v_camp.utm_campaign,
    'auto_coupon_code', v_coupon
  );
END;
$$;

REVOKE ALL ON FUNCTION public.resolve_campaign_landing(UUID, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.resolve_campaign_landing(UUID, TEXT) TO anon, authenticated;

-- Free-Tier Safe Daily Aggregated Product Funnel Counter (UPSERT 1 row/product/day)
CREATE OR REPLACE FUNCTION public.record_product_funnel_event(
  p_restaurant_id UUID,
  p_product_id    UUID,
  p_event_type    TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_evt   TEXT := lower(btrim(COALESCE(p_event_type, '')));
  v_today DATE := (now() AT TIME ZONE 'Africa/Tripoli')::date;
  v_fp    TEXT := public._rate_limit_client_fp();
BEGIN
  IF v_evt NOT IN ('view', 'add_to_cart', 'begin_checkout') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'INVALID_EVENT_TYPE');
  END IF;

  IF NOT public.enforce_rpc_rate_limit(
    'funnel_evt:' || COALESCE(p_restaurant_id::text, 'none') || ':' || v_fp,
    120,
    60
  ) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'RATE_LIMITED');
  END IF;

  PERFORM 1 FROM public.products
  WHERE id = p_product_id AND restaurant_id = p_restaurant_id AND is_active = true;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'PRODUCT_NOT_FOUND');
  END IF;

  INSERT INTO public.product_funnel_daily (
    restaurant_id, product_id, stat_date, views, add_to_cart, begin_checkout, updated_at
  )
  VALUES (
    p_restaurant_id, p_product_id, v_today,
    CASE WHEN v_evt = 'view' THEN 1 ELSE 0 END,
    CASE WHEN v_evt = 'add_to_cart' THEN 1 ELSE 0 END,
    CASE WHEN v_evt = 'begin_checkout' THEN 1 ELSE 0 END,
    now()
  )
  ON CONFLICT (restaurant_id, product_id, stat_date) DO UPDATE SET
    views          = public.product_funnel_daily.views          + CASE WHEN v_evt = 'view' THEN 1 ELSE 0 END,
    add_to_cart    = public.product_funnel_daily.add_to_cart    + CASE WHEN v_evt = 'add_to_cart' THEN 1 ELSE 0 END,
    begin_checkout = public.product_funnel_daily.begin_checkout + CASE WHEN v_evt = 'begin_checkout' THEN 1 ELSE 0 END,
    updated_at     = now();

  RETURN jsonb_build_object('ok', true, 'event_type', v_evt, 'stat_date', v_today);
END;
$$;

REVOKE ALL ON FUNCTION public.record_product_funnel_event(UUID, UUID, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.record_product_funnel_event(UUID, UUID, TEXT) TO anon, authenticated;

-- Non-accounting trigger: increment product_funnel_daily.orders_confirmed & revenue_lyd once on confirmed/delivered
CREATE OR REPLACE FUNCTION public._trg_orders_funnel_confirmed()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_today DATE := (now() AT TIME ZONE 'Africa/Tripoli')::date;
BEGIN
  IF (NEW.status IN ('accepted', 'preparing', 'ready', 'assigned', 'out_for_delivery', 'delivered', 'completed'))
     AND (COALESCE(OLD.status, '') NOT IN ('accepted', 'preparing', 'ready', 'assigned', 'out_for_delivery', 'delivered', 'completed')) THEN
    INSERT INTO public.product_funnel_daily (
      restaurant_id, product_id, stat_date, orders_confirmed, revenue_lyd, updated_at
    )
    SELECT
      NEW.restaurant_id,
      pv.product_id,
      v_today,
      1,
      ROUND(COALESCE(SUM(oi.line_total), 0), 3),
      now()
    FROM public.order_items oi
    JOIN public.product_variants pv ON pv.id = oi.variant_id
    WHERE oi.order_id = NEW.id
      AND pv.product_id IS NOT NULL
    GROUP BY pv.product_id
    ON CONFLICT (restaurant_id, product_id, stat_date) DO UPDATE SET
      orders_confirmed = public.product_funnel_daily.orders_confirmed + EXCLUDED.orders_confirmed,
      revenue_lyd      = ROUND(public.product_funnel_daily.revenue_lyd + EXCLUDED.revenue_lyd, 3),
      updated_at       = now();
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_orders_funnel_confirmed ON public.orders;
CREATE TRIGGER trg_orders_funnel_confirmed
  AFTER UPDATE OF status ON public.orders
  FOR EACH ROW
  EXECUTE FUNCTION public._trg_orders_funnel_confirmed();

-- Real-Profit Campaign Attribution Report (joins Orders + COGS 5100 stock_movements + delivery_fee_mode + RTO %)
CREATE OR REPLACE FUNCTION public.get_campaign_profitability_report(
  p_restaurant_id UUID,
  p_date_from     DATE DEFAULT NULL,
  p_date_to       DATE DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_from  DATE := COALESCE(p_date_from, ((now() AT TIME ZONE 'Africa/Tripoli')::date - 30));
  v_to    DATE := COALESCE(p_date_to, (now() AT TIME ZONE 'Africa/Tripoli')::date);
  v_items JSONB;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تقرير ربحية الحملات مقتصر على المالك والمدير فقط';
  END IF;

  WITH order_cogs AS (
    SELECT
      COALESCE(sm.ref_order_id, CASE WHEN sm.ref_table = 'orders' THEN sm.ref_id ELSE NULL END) AS order_id,
      ROUND(COALESCE(SUM(
        CASE
          WHEN sm.movement_type IN ('SALE', 'EXCHANGE_OUT') THEN ABS(COALESCE(sm.total_cost, 0))
          WHEN sm.movement_type IN ('RETURN_RESTOCK', 'EXCHANGE_IN', 'CANCEL_RESTOCK') THEN -ABS(COALESCE(sm.total_cost, 0))
          ELSE 0
        END
      ), 0), 3) AS net_cogs_lyd
    FROM public.stock_movements sm
    WHERE sm.restaurant_id = p_restaurant_id
      AND COALESCE(sm.ref_order_id, CASE WHEN sm.ref_table = 'orders' THEN sm.ref_id ELSE NULL END) IS NOT NULL
    GROUP BY COALESCE(sm.ref_order_id, CASE WHEN sm.ref_table = 'orders' THEN sm.ref_id ELSE NULL END)
  ),
  camp_clicks AS (
    SELECT
      cds.campaign_id,
      COALESCE(SUM(cds.clicks_count), 0)::int AS clicks
    FROM public.campaign_daily_stats cds
    WHERE cds.restaurant_id = p_restaurant_id
      AND cds.stat_date BETWEEN v_from AND v_to
    GROUP BY cds.campaign_id
  ),
  camp_orders AS (
    SELECT
      mc.id AS campaign_id,
      COUNT(o.id)::int AS total_orders,
      COUNT(o.id) FILTER (WHERE o.status IN ('accepted', 'preparing', 'ready', 'assigned', 'out_for_delivery', 'delivered', 'completed'))::int AS confirmed_orders,
      COUNT(o.id) FILTER (WHERE o.status = 'delivered')::int AS delivered_orders,
      COUNT(o.id) FILTER (WHERE o.status IN ('delivery_failed', 'failed_delivery', 'cancelled'))::int AS rto_orders,
      ROUND(COALESCE(SUM(o.total_amount), 0), 3) AS gross_revenue_lyd,
      ROUND(COALESCE(SUM(o.total_amount) FILTER (WHERE o.status = 'delivered'), 0), 3) AS delivered_revenue_lyd,
      ROUND(COALESCE(SUM(COALESCE(oc.net_cogs_lyd, 0)) FILTER (WHERE o.status = 'delivered'), 0), 3) AS cogs_lyd,
      ROUND(COALESCE(SUM(
        CASE
          WHEN o.status = 'delivered' AND COALESCE(o.delivery_fee_mode, 'store_revenue') = 'store_absorbed'
            THEN COALESCE(o.courier_delivery_cost, o.delivery_fee, 0)
          WHEN o.status IN ('delivery_failed', 'failed_delivery')
            THEN COALESCE(o.courier_delivery_cost, 0)
          ELSE 0
        END
      ), 0), 3) AS absorbed_delivery_lyd
    FROM public.marketing_campaigns mc
    LEFT JOIN public.orders o
      ON o.restaurant_id = mc.restaurant_id
     AND (o.created_at AT TIME ZONE 'Africa/Tripoli')::date BETWEEN v_from AND v_to
     AND (
       lower(COALESCE(o.utm_campaign, '')) = lower(mc.utm_campaign)
       OR upper(COALESCE(o.utm_campaign, '')) = upper(mc.code)
       OR (
         mc.auto_coupon_id IS NOT NULL
         AND EXISTS (
           SELECT 1 FROM public.promo_codes pc
           WHERE pc.id = mc.auto_coupon_id
             AND upper(COALESCE(o.promo_code, '')) = upper(pc.code)
         )
       )
     )
    LEFT JOIN order_cogs oc ON oc.order_id = o.id
    WHERE mc.restaurant_id = p_restaurant_id
    GROUP BY mc.id
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'id', mc.id,
    'code', mc.code,
    'name', mc.name,
    'utm_source', mc.utm_source,
    'utm_medium', mc.utm_medium,
    'utm_campaign', mc.utm_campaign,
    'auto_coupon_id', mc.auto_coupon_id,
    'auto_coupon_code', pc.code,
    'is_active', mc.is_active,
    'budget_limit_lyd', mc.budget_limit_lyd,
    'budget_used_lyd', mc.budget_used_lyd,
    'ad_spend_lyd', mc.ad_spend_lyd,
    'ad_spend_usd', mc.ad_spend_usd,
    'fx_rate_lyd', mc.fx_rate_lyd,
    'ad_spend_total_lyd', ROUND(mc.ad_spend_lyd + ROUND(mc.ad_spend_usd * mc.fx_rate_lyd, 3), 3),
    'clicks', COALESCE(cc.clicks, 0),
    'total_orders', COALESCE(co.total_orders, 0),
    'confirmed_orders', COALESCE(co.confirmed_orders, 0),
    'delivered_orders', COALESCE(co.delivered_orders, 0),
    'rto_orders', COALESCE(co.rto_orders, 0),
    'rto_pct', CASE WHEN COALESCE(co.total_orders, 0) > 0
                    THEN ROUND((co.rto_orders::numeric / co.total_orders::numeric) * 100.0, 1)
                    ELSE 0.0 END,
    'gross_revenue_lyd', COALESCE(co.gross_revenue_lyd, 0.000),
    'delivered_revenue_lyd', COALESCE(co.delivered_revenue_lyd, 0.000),
    'cogs_lyd', COALESCE(co.cogs_lyd, 0.000),
    'absorbed_delivery_lyd', COALESCE(co.absorbed_delivery_lyd, 0.000),
    'real_net_profit_lyd', ROUND(
      COALESCE(co.delivered_revenue_lyd, 0)
      - COALESCE(co.cogs_lyd, 0)
      - COALESCE(co.absorbed_delivery_lyd, 0)
      - ROUND(mc.ad_spend_lyd + ROUND(mc.ad_spend_usd * mc.fx_rate_lyd, 3), 3),
      3
    ),
    'roas', CASE WHEN ROUND(mc.ad_spend_lyd + ROUND(mc.ad_spend_usd * mc.fx_rate_lyd, 3), 3) > 0
                 THEN ROUND(
                   COALESCE(co.delivered_revenue_lyd, 0)
                   / ROUND(mc.ad_spend_lyd + ROUND(mc.ad_spend_usd * mc.fx_rate_lyd, 3), 3),
                   2
                 )
                 ELSE 0.00 END
  ) ORDER BY mc.created_at DESC), '[]'::jsonb)
  INTO v_items
  FROM public.marketing_campaigns mc
  LEFT JOIN public.promo_codes pc ON pc.id = mc.auto_coupon_id
  LEFT JOIN camp_clicks cc ON cc.campaign_id = mc.id
  LEFT JOIN camp_orders co ON co.campaign_id = mc.id
  WHERE mc.restaurant_id = p_restaurant_id;

  RETURN jsonb_build_object(
    'ok', true,
    'date_from', v_from,
    'date_to', v_to,
    'items', v_items
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_campaign_profitability_report(UUID, DATE, DATE) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_campaign_profitability_report(UUID, DATE, DATE) TO authenticated;

-- 30-Day Product Funnel Report (Owner/Manager Only)
CREATE OR REPLACE FUNCTION public.get_product_funnel_30d(
  p_restaurant_id UUID,
  p_days          INTEGER DEFAULT 30
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_days  INTEGER := LEAST(90, GREATEST(1, COALESCE(p_days, 30)));
  v_from  DATE := ((now() AT TIME ZONE 'Africa/Tripoli')::date - v_days);
  v_items JSONB;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تقرير قمع المنتجات مقتصر على المالك والمدير فقط';
  END IF;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'product_id', agg.product_id,
    'product_name', COALESCE(p.name, 'منتج'),
    'views', agg.views,
    'add_to_cart', agg.add_to_cart,
    'begin_checkout', agg.begin_checkout,
    'orders_confirmed', agg.orders_confirmed,
    'revenue_lyd', agg.revenue_lyd,
    'atc_rate_pct', CASE WHEN agg.views > 0 THEN ROUND((agg.add_to_cart::numeric / agg.views::numeric) * 100.0, 1) ELSE 0.0 END,
    'order_rate_pct', CASE WHEN agg.views > 0 THEN ROUND((agg.orders_confirmed::numeric / agg.views::numeric) * 100.0, 1) ELSE 0.0 END
  ) ORDER BY agg.revenue_lyd DESC, agg.views DESC), '[]'::jsonb)
  INTO v_items
  FROM (
    SELECT
      f.product_id,
      SUM(f.views)::int AS views,
      SUM(f.add_to_cart)::int AS add_to_cart,
      SUM(f.begin_checkout)::int AS begin_checkout,
      SUM(f.orders_confirmed)::int AS orders_confirmed,
      ROUND(COALESCE(SUM(f.revenue_lyd), 0), 3) AS revenue_lyd
    FROM public.product_funnel_daily f
    WHERE f.restaurant_id = p_restaurant_id
      AND f.stat_date >= v_from
    GROUP BY f.product_id
  ) agg
  LEFT JOIN public.products p ON p.id = agg.product_id;

  RETURN jsonb_build_object(
    'ok', true,
    'days', v_days,
    'date_from', v_from,
    'items', v_items
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_product_funnel_30d(UUID, INTEGER) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_product_funnel_30d(UUID, INTEGER) TO authenticated;
