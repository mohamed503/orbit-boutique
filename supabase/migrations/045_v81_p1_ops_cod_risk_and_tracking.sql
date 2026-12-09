-- ============================================================================
-- Orbit Boutique Women — Migration 045 (v8.1-P1)
-- Daily Ops Command, Messenger Order Intake, COD Risk Guard & 5-Step Tracking
-- ============================================================================
-- Guardrails:
--   1. Append-only & 100% idempotent (001-044 untouched).
--   2. Zero writes to journal_entries, stock_movements, or treasuries.
--   3. NUMERIC(15,3) LYD precision, Africa/Tripoli timezone.
--   4. Zero cost_price / moving_avg_cost exposure; strict RBAC & rate limiting.
-- ============================================================================

BEGIN;

-- ============================================================================
-- PART A: Attribution & COD Risk Columns on public.orders (Idempotent)
-- ============================================================================
ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS fbclid           TEXT,
  ADD COLUMN IF NOT EXISTS fbc              TEXT,
  ADD COLUMN IF NOT EXISTS fbp              TEXT,
  ADD COLUMN IF NOT EXISTS utm_source       TEXT,
  ADD COLUMN IF NOT EXISTS utm_medium       TEXT,
  ADD COLUMN IF NOT EXISTS utm_campaign     TEXT,
  ADD COLUMN IF NOT EXISTS cod_risk_score   SMALLINT NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS cod_risk_reasons JSONB NOT NULL DEFAULT '[]'::jsonb;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
     WHERE conrelid = 'public.orders'::regclass
       AND conname  = 'chk_orders_cod_risk_score'
  ) THEN
    ALTER TABLE public.orders
      ADD CONSTRAINT chk_orders_cod_risk_score
      CHECK (cod_risk_score >= 0 AND cod_risk_score <= 100);
  END IF;
END $$;

CREATE INDEX IF NOT EXISTS idx_orders_rest_phone_created
  ON public.orders (restaurant_id, customer_phone, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_orders_rest_cod_risk_open
  ON public.orders (restaurant_id, cod_risk_score DESC, created_at DESC)
  WHERE status IN ('pending', 'accepted', 'preparing');

-- ============================================================================
-- PART B: Libyan Phone Normalization Helper
-- ============================================================================
CREATE OR REPLACE FUNCTION public._normalize_libyan_phone(p_phone TEXT)
RETURNS TEXT
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
  v_digits TEXT := regexp_replace(COALESCE(p_phone, ''), '\D', '', 'g');
BEGIN
  IF v_digits = '' THEN
    RETURN '';
  END IF;
  IF v_digits LIKE '00218%' THEN
    v_digits := '0' || substr(v_digits, 6);
  ELSIF v_digits LIKE '218%' THEN
    v_digits := '0' || substr(v_digits, 4);
  ELSIF char_length(v_digits) = 9 AND left(v_digits, 1) = '9' THEN
    v_digits := '0' || v_digits;
  END IF;
  RETURN v_digits;
END;
$$;

REVOKE ALL ON FUNCTION public._normalize_libyan_phone(TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public._normalize_libyan_phone(TEXT) TO authenticated;

-- ============================================================================
-- PART C: Deterministic COD Risk Engine (0–100)
--   Internal helper `_compute_cod_risk_score` (called by create_odoo_store_order
--   & staff RPCs) + Staff-gated `compute_cod_risk_score`.
-- ============================================================================
CREATE OR REPLACE FUNCTION public._compute_cod_risk_score(
  p_restaurant_id UUID,
  p_phone         TEXT,
  p_total         NUMERIC(15,3),
  p_zone_id       UUID DEFAULT NULL,
  p_exclude_order UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_norm_phone    TEXT := public._normalize_libyan_phone(p_phone);
  v_phone_valid   BOOLEAN := (v_norm_phone ~ '^09[1-5][0-9]{7}$');
  v_score         INTEGER := 0;
  v_reasons       JSONB := '[]'::jsonb;
  v_delivered     INTEGER := 0;
  v_failed        INTEGER := 0;
  v_recent_24h    INTEGER := 0;
  v_store_orders  INTEGER := 0;
  v_avg_total     NUMERIC(15,3) := 250.000;
  v_zone_total    INTEGER := 0;
  v_zone_failed   INTEGER := 0;
  v_level         TEXT;
BEGIN
  -- 1) Libyan phone format validation (091/092/094/093/095 + 7 digits)
  IF NOT v_phone_valid THEN
    v_score := v_score + 35;
    v_reasons := v_reasons || jsonb_build_array('رقم الهاتف غير مطابق لصيغة ليبيا (091/092/094/093)');
  END IF;

  -- 2) Historical delivery vs. failure/cancellation ratio for this phone
  IF v_norm_phone <> '' THEN
    SELECT
      COUNT(*) FILTER (WHERE o.status = 'delivered'),
      COUNT(*) FILTER (WHERE o.status IN ('delivery_failed', 'failed_delivery', 'cancelled')),
      COUNT(*) FILTER (WHERE o.status <> 'cancelled' AND o.created_at >= now() - INTERVAL '24 hours')
      INTO v_delivered, v_failed, v_recent_24h
      FROM public.orders o
     WHERE o.restaurant_id = p_restaurant_id
       AND (p_exclude_order IS NULL OR o.id <> p_exclude_order)
       AND public._normalize_libyan_phone(o.customer_phone) = v_norm_phone;

    IF v_failed >= 2 THEN
      v_score := v_score + 45;
      v_reasons := v_reasons || jsonb_build_array('سجل سابق يحتوي على ' || v_failed || ' طلبات فاشلة أو ملغاة');
    ELSIF v_failed = 1 THEN
      v_score := v_score + 25;
      v_reasons := v_reasons || jsonb_build_array('يوجد طلب سابق فاشل التوصيل أو ملغي');
    END IF;

    IF v_delivered >= 2 AND v_failed = 0 THEN
      v_score := GREATEST(0, v_score - 20);
      v_reasons := v_reasons || jsonb_build_array('عميلة موثوقة (' || v_delivered || ' طلبات مستلمة سابقاً)');
    ELSIF v_delivered = 0 AND v_failed = 0 THEN
      v_score := v_score + 10;
      v_reasons := v_reasons || jsonb_build_array('أول طلب لهذا الرقم (بدون سجل تسليم سابق)');
    END IF;

    -- 3) Duplicate / rapid orders within 24 hours
    IF v_recent_24h >= 2 THEN
      v_score := v_score + 25;
      v_reasons := v_reasons || jsonb_build_array('تكرار ' || v_recent_24h || ' طلبات من نفس الرقم خلال 24 ساعة');
    ELSIF v_recent_24h = 1 THEN
      v_score := v_score + 10;
      v_reasons := v_reasons || jsonb_build_array('يوجد طلب آخر من نفس الرقم خلال 24 ساعة');
    END IF;
  END IF;

  -- 4) Order value vs. store average
  IF COALESCE(p_total, 0) > 0 THEN
    SELECT COUNT(*), COALESCE(AVG(o.total_amount), 250.000)
      INTO v_store_orders, v_avg_total
      FROM public.orders o
     WHERE o.restaurant_id = p_restaurant_id
       AND o.status <> 'cancelled'
       AND (p_exclude_order IS NULL OR o.id <> p_exclude_order);

    IF v_store_orders < 3 THEN
      v_avg_total := 250.000;
    END IF;

    IF p_total >= GREATEST(ROUND(v_avg_total * 2.0, 3), 400.000) THEN
      v_score := v_score + 20;
      v_reasons := v_reasons || jsonb_build_array('قيمة الطلب مرتفعة مقارنة بمتوسط المتجر');
    ELSIF p_total >= GREATEST(ROUND(v_avg_total * 1.5, 3), 250.000) THEN
      v_score := v_score + 10;
      v_reasons := v_reasons || jsonb_build_array('قيمة الطلب أعلى من متوسط المتجر');
    END IF;
  END IF;

  -- 5) Zone failure rate (when zone has >= 5 historical outcomes)
  IF p_zone_id IS NOT NULL THEN
    SELECT
      COUNT(*) FILTER (WHERE o.status IN ('delivered', 'delivery_failed', 'failed_delivery')),
      COUNT(*) FILTER (WHERE o.status IN ('delivery_failed', 'failed_delivery'))
      INTO v_zone_total, v_zone_failed
      FROM public.orders o
     WHERE o.restaurant_id = p_restaurant_id
       AND o.delivery_zone_id = p_zone_id
       AND (p_exclude_order IS NULL OR o.id <> p_exclude_order);

    IF v_zone_total >= 5 AND (v_zone_failed::numeric / v_zone_total::numeric) >= 0.30 THEN
      v_score := v_score + 10;
      v_reasons := v_reasons || jsonb_build_array('منطقة توصيل ذات نسبة رجيع مرتفعة');
    END IF;
  END IF;

  v_score := LEAST(100, GREATEST(0, v_score));
  v_level := CASE
    WHEN v_score >= 60 THEN 'high'
    WHEN v_score >= 30 THEN 'medium'
    ELSE 'low'
  END;

  RETURN jsonb_build_object(
    'ok', true,
    'score', v_score,
    'level', v_level,
    'recommend_deposit', (v_score >= 60),
    'suggested_deposit_pct', CASE WHEN v_score >= 60 THEN 25 ELSE 0 END,
    'reasons', v_reasons,
    'stats', jsonb_build_object(
      'normalized_phone', v_norm_phone,
      'phone_valid', v_phone_valid,
      'delivered', v_delivered,
      'failed', v_failed,
      'recent_24h', v_recent_24h
    )
  );
END;
$$;

REVOKE ALL ON FUNCTION public._compute_cod_risk_score(UUID, TEXT, NUMERIC, UUID, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public._compute_cod_risk_score(UUID, TEXT, NUMERIC, UUID, UUID) FROM anon;
REVOKE ALL ON FUNCTION public._compute_cod_risk_score(UUID, TEXT, NUMERIC, UUID, UUID) FROM authenticated;

CREATE OR REPLACE FUNCTION public.compute_cod_risk_score(
  p_restaurant_id UUID,
  p_phone         TEXT,
  p_total         NUMERIC(15,3),
  p_zone_id       UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager','cashier']) THEN
    RAISE EXCEPTION 'FORBIDDEN: صلاحية الموظف مطلوبة لتقييم مخاطر الدفع عند الاستلام';
  END IF;

  RETURN public._compute_cod_risk_score(p_restaurant_id, p_phone, p_total, p_zone_id, NULL);
END;
$$;

REVOKE ALL ON FUNCTION public.compute_cod_risk_score(UUID, TEXT, NUMERIC, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.compute_cod_risk_score(UUID, TEXT, NUMERIC, UUID) FROM anon;
GRANT EXECUTE ON FUNCTION public.compute_cod_risk_score(UUID, TEXT, NUMERIC, UUID) TO authenticated;

-- ============================================================================
-- PART D: Upgrade create_odoo_store_order (Backwards-Compatible 20-arg)
--   Persists fbclid / fbc / fbp / utm_* and computes cod_risk_score server-side.
--   Zero change to stock/accounting semantics; never leaks risk score to anon.
-- ============================================================================
-- 20-arg overload with FB/UTM attribution (no DEFAULT on last 6 args so 14-arg remains unambiguous)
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

-- 14-arg backwards-compatible overload (preserves v7.x signature & AUD-07 advisory lock)
CREATE OR REPLACE FUNCTION public.create_odoo_store_order(
  p_restaurant_id     UUID,
  p_customer_name     TEXT,
  p_customer_phone    TEXT,
  p_customer_whatsapp TEXT DEFAULT '',
  p_delivery_address  TEXT DEFAULT '',
  p_gps_lat           DOUBLE PRECISION DEFAULT NULL,
  p_gps_lng           DOUBLE PRECISION DEFAULT NULL,
  p_delivery_fee      NUMERIC(15,3) DEFAULT 0,
  p_deposit_paid      NUMERIC(15,3) DEFAULT 0,
  p_order_note        TEXT DEFAULT '',
  p_items             JSONB DEFAULT '[]'::jsonb,
  p_delivery_zone_id  UUID DEFAULT NULL,
  p_promo_code        TEXT DEFAULT NULL,
  p_idempotency_key   TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_idem_key TEXT := NULLIF(left(btrim(COALESCE(p_idempotency_key, '')), 120), '');
BEGIN
  IF v_idem_key IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(
      hashtext('ord_idem:' || p_restaurant_id::text || ':' || v_idem_key)
    );
  END IF;
  RETURN public.create_odoo_store_order(
    p_restaurant_id, p_customer_name, p_customer_phone, p_customer_whatsapp,
    p_delivery_address, p_gps_lat, p_gps_lng, p_delivery_fee, p_deposit_paid,
    p_order_note, p_items, p_delivery_zone_id, p_promo_code, p_idempotency_key,
    NULL::text, NULL::text, NULL::text, NULL::text, NULL::text, NULL::text
  );
END;
$$;

REVOKE ALL ON FUNCTION public.create_odoo_store_order(
  UUID, TEXT, TEXT, TEXT, TEXT, DOUBLE PRECISION, DOUBLE PRECISION,
  NUMERIC, NUMERIC, TEXT, JSONB, UUID, TEXT, TEXT
) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.create_odoo_store_order(
  UUID, TEXT, TEXT, TEXT, TEXT, DOUBLE PRECISION, DOUBLE PRECISION,
  NUMERIC, NUMERIC, TEXT, JSONB, UUID, TEXT, TEXT
) TO anon, authenticated;

-- ============================================================================
-- PART E: get_open_tasks_inbox(p_restaurant_id UUID)
--   Live operational inbox for Owner, Manager, and Cashier (RBAC-filtered).
--   Strictly ZERO cost_price / moving_avg_cost fields.
-- ============================================================================
CREATE OR REPLACE FUNCTION public.get_open_tasks_inbox(
  p_restaurant_id UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_is_manager            BOOLEAN := false;
  v_pending_cnt           INTEGER := 0;
  v_delivered_unpost_cnt  INTEGER := 0;
  v_high_risk_cnt         INTEGER := 0;
  v_low_stock_cnt         INTEGER := 0;
  v_open_shifts_cnt       INTEGER := 0;
  v_overdue_ar_cnt        INTEGER := 0;
  v_overdue_ar_total      NUMERIC(15,3) := 0;
  v_pending_items         JSONB := '[]'::jsonb;
  v_unpost_items          JSONB := '[]'::jsonb;
  v_high_risk_items       JSONB := '[]'::jsonb;
  v_low_stock_items       JSONB := '[]'::jsonb;
  v_open_shift_items      JSONB := '[]'::jsonb;
  v_overdue_ar_items      JSONB := '[]'::jsonb;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager','cashier']) THEN
    RAISE EXCEPTION 'FORBIDDEN: صلاحية الموظف مطلوبة للوصول إلى صندوق المهام المفتوحة';
  END IF;

  v_is_manager := public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager']);

  -- 1) New unconfirmed orders
  SELECT COUNT(*) INTO v_pending_cnt
    FROM public.orders o
   WHERE o.restaurant_id = p_restaurant_id
     AND o.status = 'pending';

  SELECT COALESCE(jsonb_agg(row_obj), '[]'::jsonb) INTO v_pending_items
    FROM (
      SELECT jsonb_build_object(
        'id', o.id,
        'order_number', 'ORD-' || o.display_number,
        'tracking_code', o.tracking_code,
        'customer_name', o.customer_name,
        'customer_phone', o.customer_phone,
        'delivery_zone', COALESCE(o.delivery_zone_name, ''),
        'total_amount', o.total_amount,
        'deposit_paid', COALESCE(o.deposit_paid, 0),
        'cod_risk_score', COALESCE(o.cod_risk_score, 0),
        'cod_risk_reasons', COALESCE(o.cod_risk_reasons, '[]'::jsonb),
        'created_at', o.created_at
      ) AS row_obj
        FROM public.orders o
       WHERE o.restaurant_id = p_restaurant_id
         AND o.status = 'pending'
       ORDER BY COALESCE(o.cod_risk_score, 0) DESC, o.created_at ASC
       LIMIT 10
    ) s;

  -- 2) Delivered orders pending accounting posting or COD settlement
  SELECT COUNT(*) INTO v_delivered_unpost_cnt
    FROM public.orders o
   WHERE o.restaurant_id = p_restaurant_id
     AND o.status = 'delivered'
     AND (o.sales_journal_entry_id IS NULL OR (o.payment_method = 'cod' AND COALESCE(o.cod_settled, false) = false));

  SELECT COALESCE(jsonb_agg(row_obj), '[]'::jsonb) INTO v_unpost_items
    FROM (
      SELECT jsonb_build_object(
        'id', o.id,
        'order_number', 'ORD-' || o.display_number,
        'customer_name', o.customer_name,
        'total_amount', o.total_amount,
        'needs_posting', (o.sales_journal_entry_id IS NULL),
        'needs_cod_settlement', (o.payment_method = 'cod' AND COALESCE(o.cod_settled, false) = false),
        'created_at', o.created_at
      ) AS row_obj
        FROM public.orders o
       WHERE o.restaurant_id = p_restaurant_id
         AND o.status = 'delivered'
         AND (o.sales_journal_entry_id IS NULL OR (o.payment_method = 'cod' AND COALESCE(o.cod_settled, false) = false))
       ORDER BY o.created_at ASC
       LIMIT 10
    ) s;

  -- 3) High-risk COD orders (>= 60) with no deposit yet
  SELECT COUNT(*) INTO v_high_risk_cnt
    FROM public.orders o
   WHERE o.restaurant_id = p_restaurant_id
     AND o.status IN ('pending', 'accepted', 'preparing')
     AND COALESCE(o.cod_risk_score, 0) >= 60
     AND COALESCE(o.deposit_paid, 0) <= 0;

  SELECT COALESCE(jsonb_agg(row_obj), '[]'::jsonb) INTO v_high_risk_items
    FROM (
      SELECT jsonb_build_object(
        'id', o.id,
        'order_number', 'ORD-' || o.display_number,
        'customer_name', o.customer_name,
        'customer_phone', o.customer_phone,
        'total_amount', o.total_amount,
        'cod_risk_score', o.cod_risk_score,
        'cod_risk_reasons', COALESCE(o.cod_risk_reasons, '[]'::jsonb),
        'status', o.status
      ) AS row_obj
        FROM public.orders o
       WHERE o.restaurant_id = p_restaurant_id
         AND o.status IN ('pending', 'accepted', 'preparing')
         AND COALESCE(o.cod_risk_score, 0) >= 60
         AND COALESCE(o.deposit_paid, 0) <= 0
       ORDER BY o.cod_risk_score DESC, o.created_at ASC
       LIMIT 10
    ) s;

  -- 4) Low-stock variants (<= 5, strictly NO cost_price / moving_avg_cost)
  SELECT COUNT(*) INTO v_low_stock_cnt
    FROM public.product_variants pv
    JOIN public.products p ON p.id = pv.product_id
   WHERE pv.restaurant_id = p_restaurant_id
     AND pv.is_active = true
     AND p.is_active = true
     AND COALESCE(pv.is_dynamic, false) = false
     AND pv.stock_qty <= 5;

  SELECT COALESCE(jsonb_agg(row_obj), '[]'::jsonb) INTO v_low_stock_items
    FROM (
      SELECT jsonb_build_object(
        'variant_id', pv.id,
        'product_id', pv.product_id,
        'product_name', p.name,
        'sku', pv.sku,
        'size', COALESCE(pv.size, ''),
        'color', COALESCE(pv.color, ''),
        'stock_qty', pv.stock_qty,
        'price', pv.price
      ) AS row_obj
        FROM public.product_variants pv
        JOIN public.products p ON p.id = pv.product_id
       WHERE pv.restaurant_id = p_restaurant_id
         AND pv.is_active = true
         AND p.is_active = true
         AND COALESCE(pv.is_dynamic, false) = false
         AND pv.stock_qty <= 5
       ORDER BY pv.stock_qty ASC, pv.sku ASC
       LIMIT 10
    ) s;

  -- 5) Open cashier shifts
  SELECT COUNT(*) INTO v_open_shifts_cnt
    FROM public.cashier_shifts cs
   WHERE cs.restaurant_id = p_restaurant_id
     AND cs.closed_at IS NULL;

  SELECT COALESCE(jsonb_agg(row_obj), '[]'::jsonb) INTO v_open_shift_items
    FROM (
      SELECT jsonb_build_object(
        'id', cs.id,
        'cashier_name', cs.cashier_name,
        'opening_float', cs.opening_float,
        'opened_at', cs.opened_at
      ) AS row_obj
        FROM public.cashier_shifts cs
       WHERE cs.restaurant_id = p_restaurant_id
         AND cs.closed_at IS NULL
       ORDER BY cs.opened_at ASC
       LIMIT 5
    ) s;

  -- 6) Overdue AR (1140) — strictly owner/manager only
  IF v_is_manager THEN
    SELECT COUNT(*), COALESCE(ROUND(SUM(o.ar_balance_due), 3), 0)
      INTO v_overdue_ar_cnt, v_overdue_ar_total
      FROM public.orders o
     WHERE o.restaurant_id = p_restaurant_id
       AND o.status <> 'cancelled'
       AND COALESCE(o.ar_balance_due, 0) > 0
       AND (o.ar_due_date IS NULL OR o.ar_due_date < (now() AT TIME ZONE 'Africa/Tripoli')::date);

    SELECT COALESCE(jsonb_agg(row_obj), '[]'::jsonb) INTO v_overdue_ar_items
      FROM (
        SELECT jsonb_build_object(
          'id', o.id,
          'order_number', 'ORD-' || o.display_number,
          'customer_name', o.customer_name,
          'customer_phone', o.customer_phone,
          'ar_balance_due', o.ar_balance_due,
          'ar_due_date', o.ar_due_date
        ) AS row_obj
          FROM public.orders o
         WHERE o.restaurant_id = p_restaurant_id
           AND o.status <> 'cancelled'
           AND COALESCE(o.ar_balance_due, 0) > 0
           AND (o.ar_due_date IS NULL OR o.ar_due_date < (now() AT TIME ZONE 'Africa/Tripoli')::date)
         ORDER BY o.ar_due_date ASC NULLS FIRST
         LIMIT 10
      ) s;
  END IF;

  RETURN jsonb_build_object(
    'ok', true,
    'generated_at', now(),
    'counts', jsonb_build_object(
      'pending_orders', v_pending_cnt,
      'delivered_unsettled', v_delivered_unpost_cnt,
      'high_risk_cod', v_high_risk_cnt,
      'low_stock', v_low_stock_cnt,
      'open_shifts', v_open_shifts_cnt,
      'overdue_ar', v_overdue_ar_cnt,
      'overdue_ar_total', v_overdue_ar_total,
      'total_actionable', v_pending_cnt + v_delivered_unpost_cnt + v_high_risk_cnt + v_low_stock_cnt + v_open_shifts_cnt + v_overdue_ar_cnt
    ),
    'items', jsonb_build_object(
      'pending_orders', v_pending_items,
      'delivered_unsettled', v_unpost_items,
      'high_risk_cod', v_high_risk_items,
      'low_stock', v_low_stock_items,
      'open_shifts', v_open_shift_items,
      'overdue_ar', v_overdue_ar_items
    )
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_open_tasks_inbox(UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.get_open_tasks_inbox(UUID) FROM anon;
GRANT EXECUTE ON FUNCTION public.get_open_tasks_inbox(UUID) TO authenticated;

-- ============================================================================
-- PART F: lookup_customer_by_phone(p_restaurant_id UUID, p_phone TEXT)
--   Fast customer lookup for manual/Messenger intake (auto-fills name, zone,
--   address, AR 1140, wallet 2125, delivery history & COD risk preview).
-- ============================================================================
CREATE OR REPLACE FUNCTION public.lookup_customer_by_phone(
  p_restaurant_id UUID,
  p_phone         TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_norm_phone    TEXT := public._normalize_libyan_phone(p_phone);
  v_latest        RECORD;
  v_orders_cnt    INTEGER := 0;
  v_delivered_cnt INTEGER := 0;
  v_failed_cnt    INTEGER := 0;
  v_cancelled_cnt INTEGER := 0;
  v_total_spent   NUMERIC(15,3) := 0;
  v_ar_balance    NUMERIC(15,3) := 0;
  v_wallet_bal    NUMERIC(15,3) := 0;
  v_risk          JSONB;
  v_found         BOOLEAN := false;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager','cashier']) THEN
    RAISE EXCEPTION 'FORBIDDEN: صلاحية الموظف مطلوبة للبحث عن بيانات العميلة';
  END IF;

  IF char_length(v_norm_phone) < 7 THEN
    RETURN jsonb_build_object(
      'ok', true,
      'found', false,
      'normalized_phone', v_norm_phone,
      'customer', NULL,
      'cod_risk', public._compute_cod_risk_score(p_restaurant_id, p_phone, 0, NULL, NULL)
    );
  END IF;

  SELECT
    o.customer_name,
    o.customer_phone,
    o.delivery_zone_id,
    o.delivery_zone_name,
    o.delivery_address,
    o.created_at
    INTO v_latest
    FROM public.orders o
   WHERE o.restaurant_id = p_restaurant_id
     AND public._normalize_libyan_phone(o.customer_phone) = v_norm_phone
   ORDER BY o.created_at DESC
   LIMIT 1;

  v_found := FOUND;

  SELECT
    COUNT(*),
    COUNT(*) FILTER (WHERE o.status = 'delivered'),
    COUNT(*) FILTER (WHERE o.status IN ('delivery_failed', 'failed_delivery')),
    COUNT(*) FILTER (WHERE o.status = 'cancelled'),
    COALESCE(ROUND(SUM(o.total_amount) FILTER (WHERE o.status = 'delivered'), 3), 0),
    COALESCE(ROUND(SUM(COALESCE(o.ar_balance_due, 0)) FILTER (WHERE o.status <> 'cancelled'), 3), 0)
    INTO v_orders_cnt, v_delivered_cnt, v_failed_cnt, v_cancelled_cnt, v_total_spent, v_ar_balance
    FROM public.orders o
   WHERE o.restaurant_id = p_restaurant_id
     AND public._normalize_libyan_phone(o.customer_phone) = v_norm_phone;

  SELECT COALESCE(ROUND(SUM(cw.balance), 3), 0)
    INTO v_wallet_bal
    FROM public.customer_wallets cw
   WHERE cw.restaurant_id = p_restaurant_id
     AND public._normalize_libyan_phone(cw.customer_phone) = v_norm_phone;

  v_risk := public._compute_cod_risk_score(
    p_restaurant_id,
    v_norm_phone,
    0,
    CASE WHEN v_found THEN v_latest.delivery_zone_id ELSE NULL END,
    NULL
  );

  RETURN jsonb_build_object(
    'ok', true,
    'found', v_found,
    'normalized_phone', v_norm_phone,
    'customer', CASE WHEN v_found THEN jsonb_build_object(
      'name', COALESCE(v_latest.customer_name, ''),
      'phone', COALESCE(v_latest.customer_phone, v_norm_phone),
      'last_zone_id', v_latest.delivery_zone_id,
      'last_zone_name', COALESCE(v_latest.delivery_zone_name, ''),
      'last_address', COALESCE(v_latest.delivery_address, ''),
      'last_order_at', v_latest.created_at,
      'orders_count', v_orders_cnt,
      'delivered_count', v_delivered_cnt,
      'failed_count', v_failed_cnt,
      'cancelled_count', v_cancelled_cnt,
      'total_spent', v_total_spent,
      'ar_balance', v_ar_balance,
      'wallet_balance', v_wallet_bal
    ) ELSE NULL END,
    'cod_risk', v_risk
  );
END;
$$;

REVOKE ALL ON FUNCTION public.lookup_customer_by_phone(UUID, TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.lookup_customer_by_phone(UUID, TEXT) FROM anon;
GRANT EXECUTE ON FUNCTION public.lookup_customer_by_phone(UUID, TEXT) TO authenticated;

-- ============================================================================
-- PART G: Hardened track_order_public — 5-Step Status Timeline + Phone Last-4
--   Preserves exact 2-arg signature (UUID, TEXT) for backwards compatibility
--   with v7.x tests AND adds 3-arg overload (UUID, TEXT, TEXT) supporting
--   ORD-### lookup gated by last 4 digits of customer_phone (zero PII/cost leak).
-- ============================================================================
CREATE OR REPLACE FUNCTION public._build_order_tracking_timeline(p_status TEXT)
RETURNS JSONB
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
  v_st  TEXT := lower(COALESCE(p_status, 'pending'));
  v_idx INTEGER;
BEGIN
  v_idx := CASE
    WHEN v_st = 'pending' THEN 1
    WHEN v_st IN ('accepted', 'confirmed') THEN 2
    WHEN v_st = 'preparing' THEN 3
    WHEN v_st IN ('out_for_delivery', 'shipped') THEN 4
    WHEN v_st = 'delivered' THEN 5
    ELSE 0
  END;

  RETURN jsonb_build_array(
    jsonb_build_object('step', 1, 'key', 'pending',          'label', 'تم استلام الطلب',     'done', (v_idx >= 1), 'current', (v_idx = 1)),
    jsonb_build_object('step', 2, 'key', 'accepted',         'label', 'تم تأكيد الطلب',      'done', (v_idx >= 2), 'current', (v_idx = 2)),
    jsonb_build_object('step', 3, 'key', 'preparing',        'label', 'قيد التجهيز والتغليف', 'done', (v_idx >= 3), 'current', (v_idx = 3)),
    jsonb_build_object('step', 4, 'key', 'out_for_delivery', 'label', 'مع المندوب للتوصيل',  'done', (v_idx >= 4), 'current', (v_idx = 4)),
    jsonb_build_object('step', 5, 'key', 'delivered',        'label', 'تم التسليم بنجاح',    'done', (v_idx >= 5), 'current', (v_idx = 5))
  );
END;
$$;

REVOKE ALL ON FUNCTION public._build_order_tracking_timeline(TEXT) FROM PUBLIC;

CREATE OR REPLACE FUNCTION public.track_order_public(
  p_restaurant_id UUID,
  p_tracking_code TEXT,
  p_phone_last4   TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_code       TEXT := upper(btrim(COALESCE(p_tracking_code, '')));
  v_last4      TEXT := regexp_replace(COALESCE(p_phone_last4, ''), '\D', '', 'g');
  v_fp         TEXT;
  v_rl_key     TEXT;
  v_ord        RECORD;
  v_items      JSONB;
  v_disp_num   INTEGER := NULL;
  v_is_ord_num BOOLEAN := false;
BEGIN
  IF p_restaurant_id IS NULL OR char_length(v_code) < 1 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'يرجى إدخال كود تتبع أو رقم طلب صحيح');
  END IF;

  v_fp := public._rate_limit_client_fp('');
  v_rl_key := 'track_order:' || p_restaurant_id::text || ':' || v_fp;

  IF NOT public.enforce_rpc_rate_limit(v_rl_key, 30, 60) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'محاولات كثيرة — يرجى الانتظار دقيقة');
  END IF;

  IF v_fp LIKE 'fp:%' THEN
    IF NOT public.enforce_rpc_rate_limit('track_order:' || p_restaurant_id::text || ':null_ip_store', 60, 60) THEN
      RETURN jsonb_build_object('ok', false, 'error', 'محاولات كثيرة — يرجى الانتظار دقيقة');
    END IF;
  END IF;

  -- Detect ORD-### or pure numeric display_number lookup
  IF v_code ~ '^ORD-[0-9]+$' THEN
    v_is_ord_num := true;
    v_disp_num := substr(v_code, 5)::integer;
  ELSIF v_code ~ '^[0-9]{1,8}$' THEN
    v_is_ord_num := true;
    v_disp_num := v_code::integer;
  END IF;

  IF v_is_ord_num THEN
    -- Sequential order numbers strictly require matching last 4 digits of phone
    IF char_length(v_last4) <> 4 THEN
      RETURN jsonb_build_object('ok', false, 'error', 'للتتبع برقم الطلب يرجى إدخال آخر 4 أرقام من رقم الهاتف');
    END IF;

    SELECT id, display_number, tracking_code, invoice_number, status,
           delivery_zone_name, subtotal_amount, discount_amount, delivery_fee,
           total_amount, deposit_paid, returned_amount, cod_receivable_adjustment,
           created_at, updated_at
      INTO v_ord
      FROM public.orders
     WHERE restaurant_id = p_restaurant_id
       AND display_number = v_disp_num
       AND right(regexp_replace(COALESCE(customer_phone, ''), '\D', '', 'g'), 4) = v_last4
     ORDER BY created_at DESC
     LIMIT 1;
  ELSE
    IF char_length(v_code) < 4 THEN
      RETURN jsonb_build_object('ok', false, 'error', 'يرجى إدخال كود تتبع صحيح');
    END IF;

    SELECT id, display_number, tracking_code, invoice_number, status,
           delivery_zone_name, subtotal_amount, discount_amount, delivery_fee,
           total_amount, deposit_paid, returned_amount, cod_receivable_adjustment,
           created_at, updated_at
      INTO v_ord
      FROM public.orders
     WHERE restaurant_id = p_restaurant_id
       AND upper(tracking_code) = v_code
       AND (
         v_last4 = ''
         OR (char_length(v_last4) = 4 AND right(regexp_replace(COALESCE(customer_phone, ''), '\D', '', 'g'), 4) = v_last4)
       )
     ORDER BY created_at DESC
     LIMIT 1;
  END IF;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'لم يتم العثور على طلب مطابق للبيانات المدخلة');
  END IF;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'name', oi.dish_name,
    'variant_label', COALESCE(oi.variant_label, ''),
    'qty', oi.quantity,
    'returned_qty', COALESCE(oi.returned_qty, 0),
    'line_total', oi.line_total
  ) ORDER BY oi.created_at ASC), '[]'::jsonb)
    INTO v_items
    FROM public.order_items oi
   WHERE oi.order_id = v_ord.id;

  RETURN jsonb_build_object(
    'ok', true,
    'order', jsonb_build_object(
      'order_number', 'ORD-' || v_ord.display_number,
      'tracking_code', v_ord.tracking_code,
      'invoice_number', v_ord.invoice_number,
      'status', v_ord.status,
      'is_terminal_issue', (v_ord.status IN ('cancelled', 'delivery_failed', 'failed_delivery')),
      'timeline', public._build_order_tracking_timeline(v_ord.status),
      'delivery_zone', COALESCE(v_ord.delivery_zone_name, ''),
      'subtotal', v_ord.subtotal_amount,
      'discount', COALESCE(v_ord.discount_amount, 0),
      'delivery_fee', COALESCE(v_ord.delivery_fee, 0),
      'total', v_ord.total_amount,
      'deposit_paid', COALESCE(v_ord.deposit_paid, 0),
      'returned_amount', COALESCE(v_ord.returned_amount, 0),
      'cod_due', GREATEST(0, ROUND(v_ord.total_amount - COALESCE(v_ord.deposit_paid, 0) + COALESCE(v_ord.cod_receivable_adjustment, 0), 3)),
      'created_at', v_ord.created_at,
      'updated_at', v_ord.updated_at,
      'items', v_items
    )
  );
END;
$$;

REVOKE ALL ON FUNCTION public.track_order_public(UUID, TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.track_order_public(UUID, TEXT, TEXT) TO anon, authenticated;

-- 2-arg backwards-compatible overload (delegates to 3-arg with NULL phone_last4)
CREATE OR REPLACE FUNCTION public.track_order_public(
  p_restaurant_id UUID,
  p_tracking_code TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  RETURN public.track_order_public(p_restaurant_id, p_tracking_code, NULL);
END;
$$;

REVOKE ALL ON FUNCTION public.track_order_public(UUID, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.track_order_public(UUID, TEXT) TO anon, authenticated;

COMMIT;
