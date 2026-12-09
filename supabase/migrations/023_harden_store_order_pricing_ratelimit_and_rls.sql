-- ============================================================================
-- Migration 023 — V7 Phase 1: Storefront Order Hardening & RLS Lockdown
-- ============================================================================
-- Part A (V7-1.1 — P0-1, P0-2, P0-9):
--   1) Authoritative pricing in create_odoo_store_order:
--      - Explicit variant_id ALWAYS uses product_variants.price as base (cannot
--        be downgraded by attacker-supplied selected_ptav_ids).
--      - no_variant_ptav_ids strictly scoped to same product_id, restaurant_id,
--        create_variant = 'no_variant', and non-negative price_extra >= 0.
--   2) Per-item quantity cap: v_qty MUST be between 1 and 100 (blocks dynamic
--      variant overflow / astronomical fake orders).
--   3) Delivery zone enforcement for anon: rejects NULL p_delivery_zone_id when
--      the store has active delivery_zones (closes 0-LYD free-delivery bypass).
--   4) IP-based rate-limiting (cf-connecting-ip / x-forwarded-for / x-real-ip)
--      alongside phone + global buckets (10/min anon, 60/min staff) to stop
--      rotating-phone inventory exhaustion attacks.
--   5) Force deposit_paid = 0 inside create_odoo_store_order so customer
--      deposits are recorded exclusively via record_customer_deposit_accounting
--      (prevents negative GL 2120 / missing cash 1110).
-- ============================================================================

BEGIN;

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
  v_tz              TEXT;
  v_today           DATE;
  v_display_number  INTEGER;
  v_cycle_number    SMALLINT;
  v_tracking_code   TEXT;
  v_is_staff        BOOLEAN := false;
  v_headers         JSONB := '{}'::jsonb;
  v_client_ip       TEXT := NULL;
  v_order_id        UUID;
  v_item            JSONB;
  v_prod_id         UUID;
  v_var_id          UUID;
  v_explicit_var    BOOLEAN;
  v_ptav_ids        UUID[];
  v_no_var_ids      UUID[];
  v_no_var_extra    NUMERIC(15,3) := 0;
  v_custom_vals     JSONB;
  v_qty             INTEGER;
  v_var             RECORD;
  v_unit_price      NUMERIC(15,3);
  v_subtotal        NUMERIC(15,3) := 0;
  v_delivery_fee    NUMERIC(15,3) := 0;
  v_discount_amount NUMERIC(15,3) := 0;
  v_promo_code_clean TEXT := NULLIF(upper(btrim(COALESCE(p_promo_code, ''))), '');
  v_promo           public.promo_codes%ROWTYPE;
  v_free_delivery   BOOLEAN := false;
  v_zone_name       TEXT := NULL;
  v_quote           JSONB;
  v_deposit_paid    NUMERIC(15,3) := 0;
  v_total           NUMERIC(15,3);
  v_new_balance     INTEGER;
  v_variant_label   TEXT;
  v_items_json      JSONB := '[]'::jsonb;
BEGIN
  v_is_staff := public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager','cashier']);

  -- V7-1.1 (P0-2): Extract real client IP from PostgREST/Cloudflare headers
  BEGIN
    v_headers := COALESCE(NULLIF(current_setting('request.headers', true), '')::jsonb, '{}'::jsonb);
  EXCEPTION WHEN OTHERS THEN
    v_headers := '{}'::jsonb;
  END;

  v_client_ip := NULLIF(btrim(COALESCE(
    v_headers->>'cf-connecting-ip',
    split_part(COALESCE(v_headers->>'x-forwarded-for', ''), ',', 1),
    v_headers->>'x-real-ip',
    ''
  )), '');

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

  -- V7-1.1 (P0-1): Anon storefront orders must choose an active delivery zone when zones exist
  IF NOT v_is_staff
     AND p_delivery_zone_id IS NULL
     AND EXISTS (
       SELECT 1 FROM public.delivery_zones dz
       WHERE dz.restaurant_id = p_restaurant_id AND dz.is_active = true
     ) THEN
    RAISE EXCEPTION 'DELIVERY_ZONE_REQUIRED: يجب اختيار منطقة التوصيل لإتمام الطلب';
  END IF;

  v_today := (now() AT TIME ZONE COALESCE(v_tz, 'Africa/Tripoli'))::date;

  -- V7-1.1 (P0-9): Deposits MUST be recorded via record_customer_deposit_accounting (GL 2120)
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
    ORDER BY COALESCE(NULLIF(elem->>'variant_id', ''), elem->>'product_id', '') ASC, ord ASC
  LOOP
    v_prod_id := NULLIF(v_item->>'product_id', '')::uuid;
    v_qty := COALESCE((v_item->>'qty')::integer, 1);
    IF v_qty < 1 OR v_qty > 100 THEN
      RAISE EXCEPTION 'INVALID_QTY: الكمية لكل صنف يجب أن تكون بين 1 و 100 (المُدخل: %)', v_qty;
    END IF;
    v_custom_vals := COALESCE(v_item->'custom_values', '{}'::jsonb);

    SELECT COALESCE(array_agg(x::uuid), '{}') INTO v_ptav_ids
    FROM jsonb_array_elements_text(COALESCE(v_item->'selected_ptav_ids', '[]'::jsonb)) AS x;

    SELECT COALESCE(array_agg(x::uuid), '{}') INTO v_no_var_ids
    FROM jsonb_array_elements_text(COALESCE(v_item->'no_variant_ptav_ids', '[]'::jsonb)) AS x;

    IF NULLIF(v_item->>'variant_id', '') IS NOT NULL THEN
      v_explicit_var := true;
      v_var_id := (v_item->>'variant_id')::uuid;
    ELSE
      v_explicit_var := false;
      v_var_id := public.resolve_or_create_dynamic_variant(v_prod_id, v_ptav_ids);
    END IF;

    SELECT pv.id, pv.product_id, pv.sku, pv.size, pv.color, pv.price, pv.cost_price,
           pv.moving_avg_cost, pv.stock_qty, pv.is_dynamic, p.name AS product_name
    INTO v_var
    FROM public.product_variants pv
    JOIN public.products p ON p.id = pv.product_id
    WHERE pv.id = v_var_id AND pv.restaurant_id = p_restaurant_id AND pv.is_active = true
    FOR UPDATE OF pv;

    IF v_var.id IS NULL THEN
      RAISE EXCEPTION 'Active variant not found: %', v_var_id;
    END IF;

    IF NOT v_var.is_dynamic AND v_var.stock_qty < v_qty THEN
      RAISE EXCEPTION 'Insufficient stock for SKU % (available: %, requested: %)', v_var.sku, v_var.stock_qty, v_qty;
    END IF;

    -- V7-1.1 (P0-1): Strictly scope no_variant extras to the exact product, tenant, attribute mode & non-negative price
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
      -- Explicit variant_id ALWAYS uses authoritative product_variants.price (ignores attacker selected_ptav_ids)
      v_unit_price := ROUND(GREATEST(0, COALESCE(v_var.price, 0)) + v_no_var_extra, 3);
    ELSIF cardinality(v_ptav_ids) > 0 THEN
      -- Dynamic variant resolved from product_id + selected_ptav_ids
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

  -- Server-side authoritative promo code validation & atomic usage increment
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
-- Part B (V7-1.2 — P0-4, P0-5): Manager RLS Alignment, Cashier Cost & Write
--         Lockdown, and Column-Level Protection on couriers.pin_hash
-- ============================================================================

-- 1. P0-4: Include 'manager' on order_items, order_status_events,
--    order_item_addons, and daily_sales_summary SELECT policies
DROP POLICY IF EXISTS "staff_read_order_items" ON public.order_items;
CREATE POLICY "staff_read_order_items" ON public.order_items
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager', 'cashier', 'kitchen']));

DROP POLICY IF EXISTS "staff_read_status_events" ON public.order_status_events;
CREATE POLICY "staff_read_status_events" ON public.order_status_events
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager', 'cashier', 'kitchen']));

DROP POLICY IF EXISTS "staff_read_order_item_addons" ON public.order_item_addons;
CREATE POLICY "staff_read_order_item_addons" ON public.order_item_addons
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager', 'cashier', 'kitchen']));

DROP POLICY IF EXISTS daily_sales_summary_staff_read ON public.daily_sales_summary;
CREATE POLICY daily_sales_summary_staff_read ON public.daily_sales_summary
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager', 'cashier']));

-- 2. P0-5a: Restrict wholesale cost tables (purchase_invoices,
--    purchase_invoice_lines, supplier_payments) to owner/manager only
DROP POLICY IF EXISTS purchase_invoices_staff_select ON public.purchase_invoices;
CREATE POLICY purchase_invoices_staff_select ON public.purchase_invoices
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

DROP POLICY IF EXISTS purchase_lines_staff_select ON public.purchase_invoice_lines;
CREATE POLICY purchase_lines_staff_select ON public.purchase_invoice_lines
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

DROP POLICY IF EXISTS supplier_payments_staff_select ON public.supplier_payments;
CREATE POLICY supplier_payments_staff_select ON public.supplier_payments
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

-- 3. P0-5b: Lock down direct cashier writes on returns & shipments
--    (cashier reads via SELECT; mutates strictly via audited SECURITY DEFINER RPCs)
DROP POLICY IF EXISTS staff_manage_returns ON public.returns;
DROP POLICY IF EXISTS staff_read_returns ON public.returns;
DROP POLICY IF EXISTS managers_insert_returns ON public.returns;
DROP POLICY IF EXISTS managers_update_returns ON public.returns;
DROP POLICY IF EXISTS managers_delete_returns ON public.returns;

CREATE POLICY staff_read_returns ON public.returns
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager', 'cashier']));

CREATE POLICY managers_insert_returns ON public.returns
  FOR INSERT TO authenticated
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

CREATE POLICY managers_update_returns ON public.returns
  FOR UPDATE TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']))
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

CREATE POLICY managers_delete_returns ON public.returns
  FOR DELETE TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

DROP POLICY IF EXISTS staff_manage_shipments ON public.shipments;
DROP POLICY IF EXISTS staff_read_shipments ON public.shipments;
DROP POLICY IF EXISTS managers_insert_shipments ON public.shipments;
DROP POLICY IF EXISTS managers_update_shipments ON public.shipments;
DROP POLICY IF EXISTS managers_delete_shipments ON public.shipments;

CREATE POLICY staff_read_shipments ON public.shipments
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager', 'cashier']));

CREATE POLICY managers_insert_shipments ON public.shipments
  FOR INSERT TO authenticated
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

CREATE POLICY managers_update_shipments ON public.shipments
  FOR UPDATE TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']))
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

CREATE POLICY managers_delete_shipments ON public.shipments
  FOR DELETE TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

-- 4. P0-5c: Column-level protection hiding couriers.pin_hash from authenticated
DO $$
DECLARE
  v_courier_cols TEXT;
BEGIN
  SELECT string_agg(quote_ident(column_name), ', ' ORDER BY ordinal_position)
  INTO v_courier_cols
  FROM information_schema.columns
  WHERE table_schema = 'public'
    AND table_name = 'couriers'
    AND column_name <> 'pin_hash';

  IF v_courier_cols IS NOT NULL THEN
    EXECUTE 'REVOKE SELECT ON public.couriers FROM authenticated';
    EXECUTE format('GRANT SELECT (%s) ON public.couriers TO authenticated', v_courier_cols);
  END IF;
END $$;

COMMIT;
