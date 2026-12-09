-- ============================================================================
-- Migration 028: v7.3.0 Red-Team Remediation (Forward-Only, Idempotent)
-- Phase 1 (AUD-01 / P0): Harden resolve_or_create_dynamic_variant & active product check
-- ============================================================================
BEGIN;

-- ============================================================================
-- PART A (AUD-01 / P0): Prevent dynamic variant fabrication & out-of-stock bypass
-- ============================================================================
CREATE OR REPLACE FUNCTION public.resolve_or_create_dynamic_variant(
  p_product_id UUID,
  p_ptav_ids   UUID[]
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_prod           RECORD;
  v_expected_lines INTEGER := 0;
  v_dynamic_lines  INTEGER := 0;
  v_matched_lines  INTEGER := 0;
  v_variant_ids    UUID[];
  v_indices        TEXT;
  v_variant_id     UUID;
  v_price_extra    NUMERIC(10,2);
BEGIN
  IF p_product_id IS NULL OR p_ptav_ids IS NULL OR cardinality(p_ptav_ids) = 0 THEN
    RAISE EXCEPTION 'Attribute values are required';
  END IF;

  IF NOT public.enforce_rpc_rate_limit('resolve_dynamic_var:' || p_product_id::text, 30, 60) THEN
    RAISE EXCEPTION 'RATE_LIMIT_EXCEEDED: يرجى الانتظار قليلاً قبل المحاولة مجدداً';
  END IF;

  IF public.is_combination_excluded(p_product_id, p_ptav_ids) THEN
    RAISE EXCEPTION 'Selected attribute combination is excluded for this product';
  END IF;

  SELECT p.id, p.restaurant_id, p.base_price, COALESCE(NULLIF(p.slug, ''), left(p.id::text, 8)) AS code_prefix
  INTO v_prod
  FROM public.products p
  JOIN public.restaurants r ON r.id = p.restaurant_id
  WHERE p.id = p_product_id AND p.is_active = true AND r.is_active = true
  FOR UPDATE OF p;

  IF v_prod.id IS NULL THEN
    RAISE EXCEPTION 'Active product not found';
  END IF;

  -- Count all active variant-creating attribute lines on this product
  SELECT
    COUNT(*)::INTEGER,
    COUNT(*) FILTER (WHERE pa.create_variant = 'dynamic')::INTEGER
  INTO v_expected_lines, v_dynamic_lines
  FROM public.product_template_attribute_lines ptal
  JOIN public.product_attributes pa ON pa.id = ptal.attribute_id
  WHERE ptal.product_id = p_product_id
    AND ptal.is_active = true
    AND pa.is_active = true
    AND pa.create_variant IN ('always', 'dynamic');

  IF v_expected_lines = 0 THEN
    RAISE EXCEPTION 'INVALID_VARIANT_COMBINATION: هذا المنتج لا يدعم التركيبات الديناميكية';
  END IF;

  -- Require exact 1:1 coverage of every active variant-creating attribute line
  SELECT
    array_agg(ptav.id ORDER BY ptav.id),
    COUNT(DISTINCT ptav.attribute_line_id)::INTEGER
  INTO v_variant_ids, v_matched_lines
  FROM public.product_template_attribute_values ptav
  JOIN public.product_template_attribute_lines ptal ON ptal.id = ptav.attribute_line_id
  JOIN public.product_attributes pa ON pa.id = ptal.attribute_id
  WHERE ptav.product_id = p_product_id
    AND ptav.ptav_active = true
    AND ptal.is_active = true
    AND pa.is_active = true
    AND ptav.id = ANY(p_ptav_ids)
    AND pa.create_variant IN ('always', 'dynamic');

  IF v_variant_ids IS NULL
     OR v_matched_lines <> v_expected_lines
     OR cardinality(v_variant_ids) <> v_expected_lines THEN
    RAISE EXCEPTION 'INVALID_VARIANT_COMBINATION: يجب تحديد كافة خصائص المنتج الصالحة';
  END IF;

  v_indices := public.build_combination_indices(v_variant_ids);

  SELECT id INTO v_variant_id
  FROM public.product_variants
  WHERE product_id = p_product_id AND combination_indices = v_indices;

  IF v_variant_id IS NOT NULL THEN
    RETURN v_variant_id;
  END IF;

  -- Never fabricate a new is_dynamic=true variant for pure 'always' stocked products
  IF v_dynamic_lines = 0 THEN
    RAISE EXCEPTION 'VARIANT_NOT_FOUND: التركيبة المحددة غير متوفرة لهذا المنتج';
  END IF;

  SELECT COALESCE(SUM(price_extra), 0) INTO v_price_extra
  FROM public.product_template_attribute_values
  WHERE id = ANY(v_variant_ids);

  INSERT INTO public.product_variants (
    product_id, restaurant_id, sku, combination_indices,
    price_extra, price, stock_qty, is_active, is_dynamic
  )
  VALUES (
    p_product_id, v_prod.restaurant_id,
    upper(v_prod.code_prefix) || '-DYN-' || upper(substr(md5(v_indices), 1, 6)),
    v_indices, v_price_extra, GREATEST(0, v_prod.base_price + v_price_extra),
    999, true, true
  )
  RETURNING id INTO v_variant_id;

  INSERT INTO public.product_variant_ptav_rel (variant_id, ptav_id)
  SELECT v_variant_id, x FROM unnest(v_variant_ids) AS x
  ON CONFLICT DO NOTHING;

  RETURN v_variant_id;
END;
$$;

REVOKE ALL ON FUNCTION public.resolve_or_create_dynamic_variant(UUID, UUID[]) FROM PUBLIC, anon, authenticated;

-- Harden create_odoo_store_order: also enforce p.is_active = true in Phase 3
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
  p_promo_code        TEXT DEFAULT NULL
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
  v_client_ip        TEXT := NULL;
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
BEGIN
  v_is_staff := public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager','cashier']);

  v_client_ip := public._extract_trusted_client_ip();

  IF v_client_ip IS NOT NULL THEN
    IF NOT public.enforce_rpc_rate_limit(
         'create_odoo_store_order:' || p_restaurant_id::text || ':ip:' || substr(md5(v_client_ip), 1, 16),
         CASE WHEN v_is_staff THEN 60 ELSE 10 END,
         60
       ) THEN
      RAISE EXCEPTION 'RATE_LIMIT_EXCEEDED: تم تجاوز الحد المسموح للطلبات من هذا الاتصال — يرجى المحاولة بعد دقيقة';
    END IF;
  END IF;

  IF NOT public.enforce_rpc_rate_limit(
       'create_odoo_store_order:' || p_restaurant_id::text || ':client:' || md5(COALESCE(NULLIF(regexp_replace(COALESCE(p_customer_phone, ''), '\D', '', 'g'), ''), 'anon')),
       5, 60
     ) THEN
    RAISE EXCEPTION 'RATE_LIMIT_EXCEEDED: تم تجاوز الحد المسموح لطلباتك — يرجى المحاولة بعد دقيقة';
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
    subtotal_amount, discount_amount, total_amount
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
    0, 0, 0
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

  UPDATE public.orders
  SET subtotal_amount    = v_subtotal,
      promo_code         = v_promo_code_clean,
      discount_amount    = v_discount_amount,
      delivery_fee       = v_delivery_fee,
      delivery_zone_name = v_zone_name,
      deposit_paid       = v_deposit_paid,
      total_amount       = v_total,
      items_json         = v_items_json,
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

REVOKE ALL ON FUNCTION public.create_odoo_store_order(UUID, TEXT, TEXT, TEXT, TEXT, DOUBLE PRECISION, DOUBLE PRECISION, NUMERIC, NUMERIC, TEXT, JSONB, UUID, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.create_odoo_store_order(UUID, TEXT, TEXT, TEXT, TEXT, DOUBLE PRECISION, DOUBLE PRECISION, NUMERIC, NUMERIC, TEXT, JSONB, UUID, TEXT) TO anon, authenticated;


-- ============================================================================
-- PART B (AUD-03 / P1): Verify posted JE status & order status on COD/deposit ops
-- ============================================================================
CREATE OR REPLACE FUNCTION public.record_failed_delivery_accounting(
  p_restaurant_id       UUID,
  p_order_id            UUID,
  p_delivery_fee_bearer TEXT DEFAULT 'store', -- 'store' | 'customer_deposit' | 'customer' | 'none'
  p_post_date           DATE DEFAULT NULL,
  p_note                TEXT DEFAULT '',
  p_idempotency_key     TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ord                   public.orders%ROWTYPE;
  v_date                  DATE := COALESCE(p_post_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_bearer                TEXT := LOWER(COALESCE(NULLIF(btrim(p_delivery_fee_bearer), ''), 'store'));
  v_item                  RECORD;
  v_var                   RECORD;
  v_new_qty               INTEGER;
  v_new_avg               NUMERIC(14,4);
  v_line_cost             NUMERIC(15,3);
  v_total_cost            NUMERIC(15,3) := 0;
  v_orig_collection_key   TEXT := NULL;
  v_orig_collection_amt   NUMERIC(15,3) := NULL;
  v_orig_deposit_debited  NUMERIC(15,3) := 0;
  v_collection_rev        NUMERIC(15,3) := 0;
  v_cod_due               NUMERIC(15,3) := 0;
  v_deliv_fee             NUMERIC(15,3) := 0;
  v_avail_deposit         NUMERIC(15,3) := 0;
  v_deposit_forfeit       NUMERIC(15,3) := 0;
  v_store_fee_absorbed    NUMERIC(15,3) := 0;
  v_je_lines              JSONB := '[]'::jsonb;
  v_je_type               TEXT := 'sales_return';
  v_je_res                JSONB;
  v_exp_key               TEXT := 'OPEX_DELIVERY';
BEGIN
  IF NOT (
    public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager','cashier'])
    OR current_setting('app.courier_rpc_order_id', true) = p_order_id::text
  ) THEN
    RAISE EXCEPTION 'FORBIDDEN: تسجيل فشل التوصيل يتطلب صلاحية موظف مخوّل';
  END IF;

  IF v_bearer = 'customer' THEN
    v_bearer := 'customer_deposit';
  END IF;

  IF v_bearer NOT IN ('store', 'customer_deposit', 'none') THEN
    RAISE EXCEPTION 'INVALID_BEARER: قيمة متحمل رسوم التوصيل غير صالحة (%)', p_delivery_fee_bearer;
  END IF;

  SELECT * INTO v_ord
  FROM public.orders
  WHERE id = p_order_id AND restaurant_id = p_restaurant_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ORDER_NOT_FOUND: الطلب غير موجود';
  END IF;

  IF v_ord.status IN ('cancelled', 'delivery_failed', 'failed_delivery') THEN
    RAISE EXCEPTION 'ALREADY_CLOSED: الطلب ملغى أو مسجّل كفشل توصيل مسبقاً';
  END IF;

  IF v_ord.cod_settled THEN
    RAISE EXCEPTION 'COD_ALREADY_SETTLED: تمت تصفية عهدة هذا الطلب مسبقاً — استخدم شاشة المرتجعات';
  END IF;

  -- Restock remaining physical items in deterministic variant_id order
  FOR v_item IN
    SELECT oi.id, oi.variant_id, GREATEST(0, oi.quantity - COALESCE(oi.returned_qty, 0))::int AS rem_qty,
           oi.unit_cost_snapshot
    FROM public.order_items oi
    WHERE oi.order_id = v_ord.id AND oi.variant_id IS NOT NULL
    ORDER BY oi.variant_id ASC
  LOOP
    IF v_item.rem_qty <= 0 THEN CONTINUE; END IF;

    SELECT * INTO v_var
    FROM public.product_variants
    WHERE id = v_item.variant_id AND restaurant_id = p_restaurant_id
    FOR UPDATE;

    IF FOUND AND NOT v_var.is_dynamic THEN
      v_line_cost := ROUND(v_item.rem_qty * COALESCE(NULLIF(v_item.unit_cost_snapshot, 0), v_var.moving_avg_cost, 0), 3);
      v_total_cost := ROUND(v_total_cost + v_line_cost, 3);
      v_new_qty := v_var.stock_qty + v_item.rem_qty;
      v_new_avg := CASE WHEN v_new_qty > 0
        THEN ROUND(((v_var.stock_qty * v_var.moving_avg_cost) + v_line_cost) / v_new_qty, 4)
        ELSE v_var.moving_avg_cost END;

      -- Note: deposit reserved_qty release is handled idempotently by trg_orders_release_deposit_reservation
      UPDATE public.product_variants
      SET stock_qty       = v_new_qty,
          moving_avg_cost = v_new_avg,
          cost_price      = ROUND(v_new_avg, 3),
          updated_at      = now()
      WHERE id = v_var.id;

      INSERT INTO public.stock_movements (
        restaurant_id, variant_id, movement_type, qty_delta, balance_after,
        unit_cost, total_cost, avg_cost_after, ref_order_id, note
      )
      VALUES (
        p_restaurant_id, v_var.id, 'RETURN_RESTOCK', v_item.rem_qty, v_new_qty,
        COALESCE(NULLIF(v_item.unit_cost_snapshot, 0), v_var.moving_avg_cost, 0),
        v_line_cost, v_new_avg, v_ord.id,
        'إرجاع مخزون — فشل توصيل' || COALESCE(': ' || NULLIF(btrim(p_note), ''), '')
      );
    END IF;
  END LOOP;

  v_deliv_fee := ROUND(COALESCE(v_ord.delivery_fee, 0), 3);

  IF NOT EXISTS (
    SELECT 1 FROM public.chart_of_accounts
    WHERE restaurant_id = p_restaurant_id AND system_key = 'OPEX_DELIVERY'
  ) THEN
    v_exp_key := 'OPEX_GENERAL';
  END IF;

  -- 1) If order was posted to GL, reverse actual collection account + cleared deposit + COGS
  IF v_ord.sales_journal_entry_id IS NOT NULL THEN
    -- Resolve actual collection account from original posted sales journal entry
    SELECT a.system_key, ROUND(SUM(jl.debit), 3)
    INTO v_orig_collection_key, v_orig_collection_amt
    FROM public.journal_lines jl
    JOIN public.chart_of_accounts a ON a.id = jl.account_id
    WHERE jl.journal_entry_id = v_ord.sales_journal_entry_id
      AND a.system_key IN ('CASH', 'BANK', 'AR_CUSTOMERS', 'COD_RECEIVABLE')
      AND jl.debit > 0
    GROUP BY a.system_key
    ORDER BY SUM(jl.debit) DESC
    LIMIT 1;

    -- Fallback to payment_method mapping if net_due was 0 (e.g., 100% covered by deposit)
    IF v_orig_collection_key IS NULL THEN
      v_orig_collection_key := CASE
        WHEN LOWER(COALESCE(v_ord.payment_method, 'cod')) IN ('cash', 'pos_cash') THEN 'CASH'
        WHEN LOWER(COALESCE(v_ord.payment_method, 'cod')) IN ('bank', 'card', 'transfer', 'lypay', 'sadad', 'moamalat') THEN 'BANK'
        WHEN LOWER(COALESCE(v_ord.payment_method, 'cod')) IN ('ar', 'credit') THEN 'AR_CUSTOMERS'
        ELSE 'COD_RECEIVABLE'
      END;
    END IF;

    -- Resolve any customer deposit (GL 2120) that was cleared when the sale was posted
    SELECT COALESCE(ROUND(SUM(jl.debit), 3), 0)
    INTO v_orig_deposit_debited
    FROM public.journal_lines jl
    JOIN public.chart_of_accounts a ON a.id = jl.account_id
    WHERE jl.journal_entry_id = v_ord.sales_journal_entry_id
      AND a.system_key = 'CUSTOMER_DEPOSITS'
      AND jl.debit > 0;

    IF v_orig_collection_key = 'COD_RECEIVABLE' THEN
      v_collection_rev := GREATEST(0, ROUND(
        COALESCE(v_ord.subtotal_amount, 0) + COALESCE(v_ord.delivery_fee, 0)
        - COALESCE(v_ord.discount_amount, 0) - COALESCE(v_ord.deposit_paid, 0)
        + COALESCE(v_ord.cod_receivable_adjustment, 0),
        3
      ));
      v_cod_due := v_collection_rev;
    ELSE
      v_collection_rev := GREATEST(0, COALESCE(
        v_orig_collection_amt,
        ROUND(
          COALESCE(v_ord.subtotal_amount, 0) + COALESCE(v_ord.delivery_fee, 0)
          - COALESCE(v_ord.discount_amount, 0) - COALESCE(v_ord.deposit_paid, 0),
          3
        )
      ));
      v_cod_due := 0;
    END IF;

    IF v_collection_rev > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(
        jsonb_build_object(
          'system_key', 'SALES_RETURNS',
          'debit', v_collection_rev,
          'credit', 0,
          'memo', 'إلغاء مبيعات — فشل توصيل طلب #' || COALESCE(v_ord.display_number::text, '')
        ),
        jsonb_build_object(
          'system_key', v_orig_collection_key,
          'debit', 0,
          'credit', v_collection_rev,
          'party_type', CASE WHEN v_orig_collection_key = 'COD_RECEIVABLE' AND v_ord.courier_id IS NOT NULL THEN 'courier' ELSE NULL END,
          'party_id', CASE WHEN v_orig_collection_key = 'COD_RECEIVABLE' THEN v_ord.courier_id ELSE NULL END,
          'memo', CASE WHEN v_orig_collection_key = 'COD_RECEIVABLE'
                       THEN 'إقفال عهدة COD لفشل التوصيل'
                       ELSE 'عكس تحصيل مبيعات لفشل التوصيل (' || v_orig_collection_key || ')' END
        )
      );
    END IF;

    -- Restore cleared deposit back to GL 2120 (CUSTOMER_DEPOSITS) so liability stays accurate
    IF v_orig_deposit_debited > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(
        jsonb_build_object(
          'system_key', 'SALES_RETURNS',
          'debit', v_orig_deposit_debited,
          'credit', 0,
          'memo', 'إلغاء مبيعات (جزء العربون) — فشل توصيل طلب #' || COALESCE(v_ord.display_number::text, '')
        ),
        jsonb_build_object(
          'system_key', 'CUSTOMER_DEPOSITS',
          'debit', 0,
          'credit', v_orig_deposit_debited,
          'memo', 'استعادة التزام عربون زبون (2120) لفشل التوصيل'
        )
      );
    END IF;

    IF v_total_cost > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(
        jsonb_build_object('system_key', 'INVENTORY', 'debit', v_total_cost, 'credit', 0, 'memo', 'إعادة مخزون فشل التوصيل'),
        jsonb_build_object('system_key', 'COGS', 'debit', 0, 'credit', v_total_cost, 'memo', 'عكس تكلفة البضاعة لفشل التوصيل')
      );
    END IF;
  END IF;

  -- 2) Delivery fee handling — ALWAYS evaluated (both posted and unposted orders)
  IF v_bearer = 'store' AND v_deliv_fee > 0 THEN
    v_store_fee_absorbed := v_deliv_fee;
    v_je_lines := v_je_lines || jsonb_build_array(
      jsonb_build_object(
        'system_key', v_exp_key,
        'debit', v_deliv_fee,
        'credit', 0,
        'memo', 'تحمل المتجر رسوم توصيل فاشل #' || COALESCE(v_ord.display_number::text, '')
      ),
      jsonb_build_object(
        'system_key', 'CASH',
        'debit', 0,
        'credit', v_deliv_fee,
        'memo', 'سداد أجرة مندوب لتوصيل فاشل'
      )
    );
  ELSIF v_bearer = 'customer_deposit' AND v_deliv_fee > 0 THEN
    -- Only debit GL 2120 up to posted deposit balance; absorb any uncovered remainder
    v_avail_deposit := CASE
      WHEN v_ord.deposit_journal_entry_id IS NOT NULL
       AND EXISTS (
         SELECT 1 FROM public.journal_entries je
         WHERE je.id = v_ord.deposit_journal_entry_id
           AND je.restaurant_id = p_restaurant_id
           AND je.status = 'posted'
       )
        THEN GREATEST(0, ROUND(COALESCE(v_ord.deposit_paid, 0), 3))
      ELSE 0
    END;
    v_deposit_forfeit := LEAST(v_avail_deposit, v_deliv_fee);
    v_store_fee_absorbed := ROUND(v_deliv_fee - v_deposit_forfeit, 3);

    IF v_deposit_forfeit > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(
        jsonb_build_object(
          'system_key', 'CUSTOMER_DEPOSITS',
          'debit', v_deposit_forfeit,
          'credit', 0,
          'memo', 'خصم رسوم توصيل فاشل من عربون الزبون (2120) — طلب #' || COALESCE(v_ord.display_number::text, '')
        ),
        jsonb_build_object(
          'system_key', 'DELIVERY_REVENUE',
          'debit', 0,
          'credit', v_deposit_forfeit,
          'memo', 'إيراد توصيل مستقطع من عربون فشل التوصيل #' || COALESCE(v_ord.display_number::text, '')
        )
      );
    END IF;

    IF v_store_fee_absorbed > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(
        jsonb_build_object(
          'system_key', v_exp_key,
          'debit', v_store_fee_absorbed,
          'credit', 0,
          'memo', 'تحمل المتجر متبقي رسوم توصيل فاشل #' || COALESCE(v_ord.display_number::text, '')
        ),
        jsonb_build_object(
          'system_key', 'CASH',
          'debit', 0,
          'credit', v_store_fee_absorbed,
          'memo', 'سداد متبقي أجرة مندوب لتوصيل فاشل'
        )
      );
    END IF;
  END IF;

  -- 3) Post balanced journal entry if any accounting lines were generated
  IF jsonb_array_length(v_je_lines) >= 2 THEN
    v_je_type := CASE
      WHEN v_ord.sales_journal_entry_id IS NOT NULL THEN 'sales_return'
      WHEN v_bearer = 'store' THEN 'expense'
      ELSE 'sales_return'
    END;

    v_je_res := public.post_journal_entry(
      p_restaurant_id,
      v_date,
      v_je_type,
      'قيد فشل توصيل طلب #' || COALESCE(v_ord.display_number::text, '') || COALESCE(' — ' || NULLIF(btrim(p_note), ''), ''),
      v_je_lines,
      'orders',
      v_ord.id,
      COALESCE(NULLIF(btrim(p_idempotency_key), ''), 'FAILED_DELIV:' || v_ord.id::text)
    );
  END IF;

  UPDATE public.order_items
  SET returned_qty = quantity
  WHERE order_id = v_ord.id
    AND quantity > COALESCE(returned_qty, 0);

  UPDATE public.orders
  SET status        = 'delivery_failed',
      cancel_reason = COALESCE(NULLIF(btrim(p_note), ''), 'فشل التوصيل — رفض الاستلام'),
      cod_settled   = CASE WHEN sales_journal_entry_id IS NOT NULL THEN true ELSE cod_settled END,
      deposit_paid  = CASE
                        WHEN v_deposit_forfeit > 0
                          THEN ROUND(GREATEST(0, COALESCE(deposit_paid, 0) - v_deposit_forfeit), 3)
                        ELSE deposit_paid
                      END,
      updated_at    = now()
  WHERE id = v_ord.id;

  RETURN jsonb_build_object(
    'ok', true,
    'order_id', v_ord.id,
    'status', 'delivery_failed',
    'restocked_cost', v_total_cost,
    'cod_cleared', v_cod_due,
    'collection_account_reversed', v_orig_collection_key,
    'collection_reversed', v_collection_rev,
    'deposit_restored', v_orig_deposit_debited,
    'deposit_forfeited', v_deposit_forfeit,
    'store_fee_absorbed', v_store_fee_absorbed,
    'delivery_fee_bearer', v_bearer,
    'journal_entry_id', CASE WHEN v_je_res IS NOT NULL THEN v_je_res->>'journal_entry_id' ELSE NULL END
  );
END;
$$;

REVOKE ALL ON FUNCTION public.record_failed_delivery_accounting(UUID, UUID, TEXT, DATE, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_failed_delivery_accounting(UUID, UUID, TEXT, DATE, TEXT, TEXT) TO authenticated;

CREATE OR REPLACE FUNCTION public.settle_courier_cod_accounting(
  p_restaurant_id   UUID,
  p_courier_id      UUID,
  p_order_ids       UUID[],
  p_payment_method  TEXT DEFAULT 'cash',
  p_settlement_date DATE DEFAULT NULL,
  p_notes           TEXT DEFAULT '',
  p_idempotency_key TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_existing    RECORD;
  v_courier     RECORD;
  v_ord         RECORD;
  v_ord_net     NUMERIC(15,3);
  v_total_cod   NUMERIC(15,3) := 0;
  v_order_count INTEGER := 0;
  v_set_date    DATE := COALESCE(p_settlement_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_set_id      UUID := gen_random_uuid();
  v_set_number  TEXT;
  v_debit_key   TEXT;
  v_je_res      JSONB;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager', 'cashier']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تصفية عهدة المناديب تتطلب صلاحية موظف مخوّل';
  END IF;

  IF p_payment_method NOT IN ('cash', 'bank') THEN
    RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: طريقة التوريد يجب أن تكون cash أو bank';
  END IF;

  IF p_order_ids IS NULL OR array_length(p_order_ids, 1) IS NULL THEN
    RAISE EXCEPTION 'NO_ORDERS: يجب تحديد طلب واحد على الأقل للتصفية';
  END IF;

  IF p_idempotency_key IS NOT NULL THEN
    SELECT id, settlement_number, total_cod_amount, orders_count, journal_entry_id
    INTO v_existing
    FROM public.courier_settlements
    WHERE restaurant_id = p_restaurant_id AND idempotency_key = p_idempotency_key
    LIMIT 1;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'settlement_id', v_existing.id,
        'settlement_number', v_existing.settlement_number,
        'total_cod_amount', v_existing.total_cod_amount,
        'orders_count', v_existing.orders_count,
        'journal_entry_id', v_existing.journal_entry_id
      );
    END IF;
  END IF;

  SELECT id, full_name AS name INTO v_courier
  FROM public.couriers
  WHERE id = p_courier_id AND restaurant_id = p_restaurant_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'COURIER_NOT_FOUND: المندوب غير موجود';
  END IF;

  FOR v_ord IN
    SELECT * FROM public.orders
    WHERE id = ANY(p_order_ids) AND restaurant_id = p_restaurant_id
    ORDER BY id
    FOR UPDATE
  LOOP
    IF v_ord.courier_id IS DISTINCT FROM p_courier_id THEN
      RAISE EXCEPTION 'COURIER_MISMATCH: الطلب #% غير مسند لهذا المندوب', v_ord.display_number;
    END IF;
    IF v_ord.status IN ('cancelled', 'delivery_failed', 'failed_delivery') THEN
      RAISE EXCEPTION 'ORDER_CLOSED_FOR_SETTLEMENT: لا يمكن تصفية عهدة طلب ملغى أو فاشل التوصيل (#%)', v_ord.display_number;
    END IF;
    IF v_ord.sales_journal_entry_id IS NULL THEN
      RAISE EXCEPTION 'ORDER_NOT_POSTED: الطلب #% لم يتم ترحيل فاتورته محاسبياً بعد', v_ord.display_number;
    END IF;
    IF COALESCE(LOWER(v_ord.payment_method), '') <> 'cod' THEN
      RAISE EXCEPTION 'NOT_COD_ORDER: الطلب #% ليس طلب دفع عند الاستلام (COD)', v_ord.display_number;
    END IF;
    IF NOT EXISTS (
      SELECT 1
      FROM public.journal_lines jl
      JOIN public.journal_entries je ON je.id = jl.journal_entry_id
      JOIN public.chart_of_accounts a ON a.id = jl.account_id
      WHERE jl.journal_entry_id = v_ord.sales_journal_entry_id
        AND je.restaurant_id = p_restaurant_id
        AND je.status = 'posted'
        AND a.restaurant_id = p_restaurant_id
        AND a.system_key = 'COD_RECEIVABLE'
        AND jl.debit > 0
    ) THEN
      RAISE EXCEPTION 'NOT_COD_POSTED: الطلب #% لم يُرحّل على ذمة المناديب (COD_RECEIVABLE) أو تم عكس قيده', v_ord.display_number;
    END IF;
    IF v_ord.cod_settled THEN
      RAISE EXCEPTION 'ORDER_ALREADY_SETTLED: عهدة الطلب #% تمت تصفيتها مسبقاً', v_ord.display_number;
    END IF;

    v_ord_net := GREATEST(0, ROUND(
      COALESCE(v_ord.subtotal_amount, 0)
      + COALESCE(v_ord.delivery_fee, 0)
      - COALESCE(v_ord.discount_amount, 0)
      - COALESCE(v_ord.deposit_paid, 0)
      + COALESCE(v_ord.cod_receivable_adjustment, 0),
      3
    ));

    v_total_cod   := ROUND(v_total_cod + v_ord_net, 3);
    v_order_count := v_order_count + 1;
  END LOOP;

  IF v_order_count <> array_length(p_order_ids, 1) THEN
    RAISE EXCEPTION 'ORDER_NOT_FOUND: بعض الطلبات المحددة غير موجودة في هذا المتجر';
  END IF;
  IF v_total_cod <= 0 THEN
    RAISE EXCEPTION 'ZERO_COD_AMOUNT: إجمالي العهدة القابل للتصفية يساوي صفراً';
  END IF;

  v_set_number := public.next_accounting_number(
    p_restaurant_id, 'CODS', EXTRACT(YEAR FROM v_set_date)::INTEGER
  );
  v_debit_key := CASE p_payment_method WHEN 'bank' THEN 'BANK' ELSE 'CASH' END;

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    v_set_date,
    'cod_settlement',
    'تصفية عهدة مندوب ' || v_set_number || ' — ' || v_courier.name || ' (' || v_order_count || ' طلبات)',
    jsonb_build_array(
      jsonb_build_object(
        'system_key', v_debit_key, 'debit', v_total_cod, 'credit', 0,
        'party_type', 'courier', 'party_id', p_courier_id,
        'memo', 'توريد عهدة المندوب — ' || v_courier.name
      ),
      jsonb_build_object(
        'system_key', 'COD_RECEIVABLE', 'debit', 0, 'credit', v_total_cod,
        'party_type', 'courier', 'party_id', p_courier_id,
        'memo', 'إقفال عهدة تحصيل COD — ' || v_set_number
      )
    ),
    'courier_settlements',
    v_set_id,
    CASE WHEN p_idempotency_key IS NOT NULL THEN 'JE:' || p_idempotency_key ELSE NULL END
  );

  INSERT INTO public.courier_settlements (
    id, restaurant_id, courier_id, settled_by, orders_count, total_cod_amount,
    notes, settlement_number, payment_method, journal_entry_id, idempotency_key
  )
  VALUES (
    v_set_id, p_restaurant_id, p_courier_id, auth.uid(), v_order_count, v_total_cod,
    COALESCE(btrim(p_notes), ''), v_set_number, p_payment_method,
    (v_je_res->>'journal_entry_id')::UUID, p_idempotency_key
  );

  UPDATE public.orders
  SET cod_settled       = true,
      cod_settlement_id = v_set_id,
      payment_status    = 'paid'
  WHERE id = ANY(p_order_ids) AND restaurant_id = p_restaurant_id;

  RETURN jsonb_build_object(
    'ok', true,
    'settlement_id', v_set_id,
    'settlement_number', v_set_number,
    'orders_count', v_order_count,
    'total_cod_amount', v_total_cod,
    'journal_entry_id', v_je_res->>'journal_entry_id',
    'entry_number', v_je_res->>'entry_number'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.settle_courier_cod_accounting(UUID, UUID, UUID[], TEXT, DATE, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.settle_courier_cod_accounting(UUID, UUID, UUID[], TEXT, DATE, TEXT, TEXT) TO authenticated, service_role;


-- ============================================================================
-- PART C (AUD-04 / P1): Prefer proxy-appended x-forwarded-for & inet validation
-- ============================================================================
CREATE OR REPLACE FUNCTION public._extract_trusted_client_ip()
RETURNS TEXT
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_headers   JSONB := '{}'::jsonb;
  v_ip        TEXT := NULL;
  v_xff       TEXT := NULL;
  v_xff_parts TEXT[];
  v_candidate TEXT;
  v_parsed    INET;
  v_idx       INTEGER;
BEGIN
  BEGIN
    v_headers := COALESCE(NULLIF(current_setting('request.headers', true), '')::jsonb, '{}'::jsonb);
  EXCEPTION WHEN OTHERS THEN
    v_headers := '{}'::jsonb;
  END;

  -- Prefer the rightmost valid IP in proxy-appended x-forwarded-for to resist client-spoofed x-real-ip
  v_xff := NULLIF(btrim(COALESCE(v_headers->>'x-forwarded-for', '')), '');
  IF v_xff IS NOT NULL THEN
    v_xff_parts := string_to_array(v_xff, ',');
    IF array_length(v_xff_parts, 1) IS NOT NULL THEN
      FOR v_idx IN REVERSE array_upper(v_xff_parts, 1) .. array_lower(v_xff_parts, 1) LOOP
        v_candidate := NULLIF(btrim(v_xff_parts[v_idx]), '');
        IF v_candidate IS NOT NULL THEN
          BEGIN
            v_parsed := v_candidate::INET;
            v_ip := host(v_parsed);
            EXIT;
          EXCEPTION WHEN OTHERS THEN
            v_ip := NULL;
          END;
        END IF;
      END LOOP;
    END IF;
  END IF;

  IF v_ip IS NULL THEN
    v_candidate := NULLIF(btrim(COALESCE(v_headers->>'x-real-ip', '')), '');
    IF v_candidate IS NOT NULL THEN
      BEGIN
        v_parsed := v_candidate::INET;
        v_ip := host(v_parsed);
      EXCEPTION WHEN OTHERS THEN
        v_ip := NULL;
      END;
    END IF;
  END IF;

  IF v_ip IS NOT NULL THEN
    v_ip := left(v_ip, 128);
  END IF;

  RETURN v_ip;
END;
$$;

REVOKE ALL ON FUNCTION public._extract_trusted_client_ip() FROM PUBLIC, anon, authenticated;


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
  v_client_ip TEXT := 'unknown';
BEGIN
  v_client_ip := COALESCE(public._extract_trusted_client_ip(), 'unknown');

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

  IF NOT public.enforce_rpc_rate_limit(
    'courier_login:store:' || substr(md5(lower(trim(COALESCE(p_slug, '')))), 1, 16),
    60,
    60
  ) THEN
    RETURN jsonb_build_object(
      'ok', false,
      'error', 'محاولات تسجيل دخول كثيرة على هذا الفرع. يرجى المحاولة بعد دقيقة.'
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
-- PART D (AUD-06 / P2): Lock down trigger functions, tighten anon RLS, and
--                       revoke anon SELECT on restaurants.owner_id
-- ============================================================================
DO $$
BEGIN
  IF to_regprocedure('public.audit_variant_changes()') IS NOT NULL THEN
    REVOKE ALL ON FUNCTION public.audit_variant_changes() FROM PUBLIC, anon, authenticated;
  END IF;

  IF to_regprocedure('public.prevent_audit_log_mutation()') IS NOT NULL THEN
    REVOKE ALL ON FUNCTION public.prevent_audit_log_mutation() FROM PUBLIC, anon, authenticated;
  END IF;
END $$;

DROP POLICY IF EXISTS pae_public_read ON public.product_attribute_exclusions;
CREATE POLICY pae_public_read ON public.product_attribute_exclusions
  FOR SELECT USING (
    EXISTS (
      SELECT 1 FROM public.products p
      JOIN public.restaurants r ON r.id = p.restaurant_id
      WHERE p.id = product_id
        AND p.is_active = true
        AND r.is_active = true
    )
    OR public.has_restaurant_role(restaurant_id, ARRAY['owner','manager'])
  );

DROP POLICY IF EXISTS pv_ptav_rel_read ON public.product_variant_ptav_rel;
CREATE POLICY pv_ptav_rel_read ON public.product_variant_ptav_rel
  FOR SELECT USING (
    EXISTS (
      SELECT 1 FROM public.product_variants pv
      JOIN public.products p ON p.id = pv.product_id
      JOIN public.restaurants r ON r.id = pv.restaurant_id
      WHERE pv.id = variant_id
        AND pv.is_active = true
        AND p.is_active = true
        AND r.is_active = true
    )
    OR EXISTS (
      SELECT 1 FROM public.product_variants pv
      WHERE pv.id = variant_id
        AND public.has_restaurant_role(pv.restaurant_id, ARRAY['owner','manager','cashier'])
    )
  );

DO $$
DECLARE
  v_cols TEXT;
BEGIN
  SELECT string_agg(quote_ident(column_name), ', ' ORDER BY ordinal_position)
  INTO v_cols
  FROM information_schema.columns
  WHERE table_schema = 'public'
    AND table_name = 'restaurants'
    AND column_name <> 'owner_id';

  IF v_cols IS NOT NULL THEN
    REVOKE SELECT ON public.restaurants FROM PUBLIC, anon;
    EXECUTE format('GRANT SELECT (%s) ON public.restaurants TO anon', v_cols);
  END IF;
END $$;

COMMIT;
