-- ============================================================================
-- Orbit Suite — Migration 009: Security Hardening, Cancel Bug Fix & Lock Order
-- Task: R1.2 (v4.0.0 Remediation Track)
-- Fixes:
--   1. set_order_status('cancelled'): replace non-existent public.dishes with
--      atomic public.product_variants restock + stock_movements (RETURN_RESTOCK).
--   2. Close cashier privilege escalation:
--      - Split products & product_variants RLS: cashier SELECT only; owner/manager write.
--      - Restrict journal_entries & journal_lines SELECT to owner/manager only.
--      - REVOKE direct EXECUTE on post_journal_entry from authenticated/anon
--        (internal SECURITY DEFINER RPCs in 006/007 remain functional).
--      - Restrict get_period_analytics & get_executive_analytics to owner/manager.
--      - REVOKE EXECUTE on legacy non-accounting RPCs (settle_courier_cod,
--        process_order_return, process_store_return, process_item_return_or_exchange).
--   3. create_odoo_store_order: sort items by variant_id ASC before FOR UPDATE
--      to prevent concurrent deadlocks, and populate orders.items_json.
-- ============================================================================

BEGIN;

-- ----------------------------------------------------------------------------
-- 1. FIX set_order_status: ATOMIC product_variants RESTOCK ON CANCEL
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.set_order_status(
  p_order_id      UUID,
  p_status        TEXT,
  p_cancel_reason TEXT DEFAULT NULL,
  p_actor_role    TEXT DEFAULT 'cashier'
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_order       RECORD;
  v_actual_role TEXT;
  v_item        RECORD;
  v_new_bal     INTEGER;
BEGIN
  SELECT * INTO v_order FROM public.orders WHERE id = p_order_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'الطلب غير موجود');
  END IF;

  IF EXISTS (SELECT 1 FROM public.restaurants r WHERE r.id = v_order.restaurant_id AND r.owner_id = (select auth.uid())) THEN
    v_actual_role := 'owner';
  ELSE
    SELECT s.role INTO v_actual_role
    FROM public.restaurant_staff s
    WHERE s.restaurant_id = v_order.restaurant_id
      AND s.user_id = (select auth.uid())
      AND s.is_active = true
      AND s.role IN ('owner', 'manager', 'cashier', 'kitchen')
    LIMIT 1;
  END IF;

  IF v_actual_role IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'غير مصرّح بتعديل هذا الطلب');
  END IF;

  IF v_actual_role = 'kitchen' AND p_status NOT IN ('accepted', 'preparing', 'ready') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'صلاحية المطبخ تقتصر على حالات التحضير والجاهزية فقط');
  END IF;

  -- Strict Terminal State Guard (prevents double-cancel / double-restock)
  IF v_order.status IN ('delivered', 'completed', 'cancelled') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'لا يمكن تعديل طلب منتهٍ أو ملغى (' || v_order.status || ')');
  END IF;

  IF v_order.status = p_status THEN
    RETURN jsonb_build_object('ok', true, 'id', p_order_id, 'status', p_status, 'unchanged', true);
  END IF;

  -- Guard: if sales accounting entry is already posted, cannot silently cancel without accounting return/reversal
  IF p_status = 'cancelled' AND v_order.sales_journal_entry_id IS NOT NULL THEN
    RETURN jsonb_build_object(
      'ok', false,
      'error', 'الطلب مرحّل محاسبياً بالفعل — يرجى استخدام شاشة المرتجعات أو عكس القيد المحاسبي بدلاً من الإلغاء المباشر'
    );
  END IF;

  -- Atomic product_variants stock restoration in deterministic variant_id order
  IF p_status = 'cancelled' THEN
    FOR v_item IN
      SELECT oi.variant_id, SUM(GREATEST(0, oi.quantity - COALESCE(oi.returned_qty, 0)))::int AS restock_qty
      FROM public.order_items oi
      WHERE oi.order_id = p_order_id
        AND oi.variant_id IS NOT NULL
      GROUP BY oi.variant_id
      HAVING SUM(GREATEST(0, oi.quantity - COALESCE(oi.returned_qty, 0))) > 0
      ORDER BY oi.variant_id ASC
    LOOP
      UPDATE public.product_variants pv
      SET stock_qty  = pv.stock_qty + v_item.restock_qty,
          updated_at = now()
      WHERE pv.id = v_item.variant_id
        AND pv.restaurant_id = v_order.restaurant_id
        AND pv.is_dynamic = false
      RETURNING pv.stock_qty INTO v_new_bal;

      IF FOUND THEN
        INSERT INTO public.stock_movements (
          restaurant_id, variant_id, movement_type, qty_delta, balance_after, ref_order_id, note
        )
        VALUES (
          v_order.restaurant_id,
          v_item.variant_id,
          'RETURN_RESTOCK',
          v_item.restock_qty,
          v_new_bal,
          p_order_id,
          'إرجاع مخزون — إلغاء طلب' || COALESCE(': ' || NULLIF(btrim(p_cancel_reason), ''), '')
        );
      END IF;
    END LOOP;
  END IF;

  UPDATE public.orders
  SET
    status        = p_status,
    cancel_reason = COALESCE(NULLIF(btrim(COALESCE(p_cancel_reason, '')), ''), cancel_reason),
    accepted_at   = CASE WHEN p_status IN ('accepted','preparing') AND accepted_at IS NULL THEN now() ELSE accepted_at END,
    preparing_at  = CASE WHEN p_status = 'preparing' AND preparing_at IS NULL THEN now() ELSE preparing_at END,
    ready_at      = CASE WHEN p_status = 'ready' THEN now() ELSE ready_at END,
    delivered_at  = CASE WHEN p_status = 'delivered' AND delivered_at IS NULL THEN now() ELSE delivered_at END,
    completed_at  = CASE WHEN p_status IN ('completed','delivered') THEN now() ELSE completed_at END,
    updated_at    = now()
  WHERE id = p_order_id;

  INSERT INTO public.order_status_events (restaurant_id, order_id, from_status, to_status, actor_role)
  VALUES (v_order.restaurant_id, p_order_id, v_order.status, p_status, CASE WHEN v_actual_role IN ('owner','manager') THEN 'cashier' ELSE v_actual_role END);

  RETURN jsonb_build_object('ok', true, 'id', p_order_id, 'status', p_status);
END;
$$;

-- ----------------------------------------------------------------------------
-- 2. CLOSE CASHIER PRIVILEGE ESCALATION ON PRODUCTS & PRODUCT_VARIANTS
-- ----------------------------------------------------------------------------
DROP POLICY IF EXISTS staff_manage_products ON public.products;
DROP POLICY IF EXISTS staff_read_products ON public.products;
DROP POLICY IF EXISTS managers_write_products ON public.products;

CREATE POLICY staff_read_products ON public.products
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager', 'cashier']));

CREATE POLICY managers_write_products ON public.products
  FOR INSERT TO authenticated
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

DROP POLICY IF EXISTS managers_update_products ON public.products;
CREATE POLICY managers_update_products ON public.products
  FOR UPDATE TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']))
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

DROP POLICY IF EXISTS managers_delete_products ON public.products;
CREATE POLICY managers_delete_products ON public.products
  FOR DELETE TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

DROP POLICY IF EXISTS staff_manage_variants ON public.product_variants;
DROP POLICY IF EXISTS staff_read_variants ON public.product_variants;
DROP POLICY IF EXISTS managers_insert_variants ON public.product_variants;
DROP POLICY IF EXISTS managers_update_variants ON public.product_variants;
DROP POLICY IF EXISTS managers_delete_variants ON public.product_variants;

CREATE POLICY staff_read_variants ON public.product_variants
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager', 'cashier']));

CREATE POLICY managers_insert_variants ON public.product_variants
  FOR INSERT TO authenticated
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

CREATE POLICY managers_update_variants ON public.product_variants
  FOR UPDATE TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']))
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

CREATE POLICY managers_delete_variants ON public.product_variants
  FOR DELETE TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

-- ----------------------------------------------------------------------------
-- 3. LOCK DOWN JOURNAL TABLES & DIRECT post_journal_entry ACCESS
-- ----------------------------------------------------------------------------
DROP POLICY IF EXISTS journal_entries_staff_select ON public.journal_entries;
CREATE POLICY journal_entries_staff_select ON public.journal_entries
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

DROP POLICY IF EXISTS journal_lines_staff_select ON public.journal_lines;
CREATE POLICY journal_lines_staff_select ON public.journal_lines
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

-- Revoke direct PostgREST RPC access to post_journal_entry so no client role
-- (especially cashier) can forge arbitrary GL lines; SECURITY DEFINER RPCs
-- in 006/007 execute as owner and continue invoking it seamlessly.
REVOKE ALL ON FUNCTION public.post_journal_entry(UUID, DATE, TEXT, TEXT, JSONB, TEXT, UUID, TEXT)
  FROM PUBLIC, anon, authenticated;

-- ----------------------------------------------------------------------------
-- 4. RESTRICT ANALYTICS RPCs TO owner/manager ONLY
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_period_analytics(
  p_restaurant_id UUID,
  p_days          INT DEFAULT 30
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_days    INT := GREATEST(1, LEAST(COALESCE(p_days, 30), 365));
  v_since   DATE := (CURRENT_DATE - (v_days - 1));
  v_summary JSONB;
  v_by_type JSONB;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager']) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'غير مصرّح بعرض التقارير');
  END IF;

  SELECT jsonb_build_object(
    'days', v_days,
    'since_date', v_since,
    'total_orders', COUNT(*) FILTER (WHERE status NOT IN ('cancelled','delivery_failed')),
    'cancelled_orders', COUNT(*) FILTER (WHERE status IN ('cancelled','delivery_failed')),
    'priced_orders', COUNT(*) FILTER (WHERE status NOT IN ('cancelled','delivery_failed') AND total_amount > 0),
    'total_revenue', COALESCE(ROUND(SUM(total_amount) FILTER (WHERE status NOT IN ('cancelled','delivery_failed')), 2), 0),
    'delivery_revenue', COALESCE(ROUND(SUM(delivery_fee) FILTER (WHERE status NOT IN ('cancelled','delivery_failed') AND order_type = 'store_delivery'), 2), 0),
    'avg_invoice', COALESCE(ROUND(AVG(total_amount) FILTER (WHERE status NOT IN ('cancelled','delivery_failed') AND total_amount > 0), 2), 0)
  )
  INTO v_summary
  FROM public.orders
  WHERE restaurant_id = p_restaurant_id
    AND service_date >= v_since;

  SELECT COALESCE(jsonb_object_agg(order_type, cnt), '{}'::jsonb)
  INTO v_by_type
  FROM (
    SELECT order_type, COUNT(*) AS cnt
    FROM public.orders
    WHERE restaurant_id = p_restaurant_id
      AND service_date >= v_since
      AND status NOT IN ('cancelled','delivery_failed')
    GROUP BY order_type
  ) t;

  RETURN jsonb_build_object('ok', true, 'summary', v_summary, 'by_type', v_by_type);
END;
$$;

-- Restrict get_executive_analytics: wrap check without dropping signature
DO $$
DECLARE
  v_def TEXT;
BEGIN
  SELECT pg_get_functiondef('public.get_executive_analytics(uuid,integer)'::regprocedure) INTO v_def;
  IF v_def IS NOT NULL AND position('''cashier''' IN v_def) > 0 THEN
    v_def := replace(v_def, 'ARRAY[''owner'',''manager'',''cashier'']', 'ARRAY[''owner'',''manager'']');
    v_def := replace(v_def, 'ARRAY[''owner'', ''manager'', ''cashier'']', 'ARRAY[''owner'', ''manager'']');
    EXECUTE v_def;
  END IF;
END $$;

-- ----------------------------------------------------------------------------
-- 5. REVOKE LEGACY NON-ACCOUNTING RPCs FROM authenticated/anon
-- ----------------------------------------------------------------------------
REVOKE ALL ON FUNCTION public.settle_courier_cod(UUID, UUID, TEXT)
  FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.process_order_return(UUID, NUMERIC, TEXT)
  FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.process_store_return(UUID, TEXT, JSONB, BOOLEAN)
  FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.process_item_return_or_exchange(UUID, TEXT, INTEGER, BOOLEAN, UUID, TEXT)
  FROM PUBLIC, anon, authenticated;

-- ----------------------------------------------------------------------------
-- 6. HARDEN create_odoo_store_order: SORT VARIANT LOCKS (NO DEADLOCK) + items_json
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.create_odoo_store_order(
  p_restaurant_id     UUID,
  p_customer_name     TEXT,
  p_customer_phone    TEXT,
  p_customer_whatsapp TEXT DEFAULT '',
  p_delivery_address  TEXT DEFAULT '',
  p_gps_lat           DOUBLE PRECISION DEFAULT NULL,
  p_gps_lng           DOUBLE PRECISION DEFAULT NULL,
  p_delivery_fee      NUMERIC(10,2) DEFAULT 0,
  p_deposit_paid      NUMERIC(10,2) DEFAULT 0,
  p_order_note        TEXT DEFAULT '',
  p_items             JSONB DEFAULT '[]'::jsonb,
  p_delivery_zone_id  UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_tz             TEXT;
  v_today          DATE;
  v_display_number INTEGER;
  v_cycle_number   SMALLINT;
  v_tracking_code  TEXT;
  v_is_staff       BOOLEAN := false;
  v_order_id       UUID;
  v_item           JSONB;
  v_prod_id        UUID;
  v_var_id         UUID;
  v_ptav_ids       UUID[];
  v_no_var_ids     UUID[];
  v_custom_vals    JSONB;
  v_qty            INTEGER;
  v_var            RECORD;
  v_unit_price     NUMERIC(10,2);
  v_subtotal       NUMERIC(10,2) := 0;
  v_delivery_fee   NUMERIC(10,2) := 0;
  v_zone_name      TEXT := NULL;
  v_quote          JSONB;
  v_deposit_paid   NUMERIC(10,2) := 0;
  v_total          NUMERIC(10,2);
  v_new_balance    INTEGER;
  v_variant_label  TEXT;
  v_items_json     JSONB := '[]'::jsonb;
BEGIN
  -- R1.4: Per-client scoped rate limit (5 orders/min per phone hash) + high store ceiling (120/min)
  -- Prevents a single abusive client from causing a global store DoS.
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

  v_today := (now() AT TIME ZONE COALESCE(v_tz, 'Africa/Tripoli'))::date;
  v_is_staff := public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager','cashier']);

  IF v_is_staff THEN
    v_deposit_paid := GREATEST(0, COALESCE(p_deposit_paid, 0));
  ELSE
    v_deposit_paid := 0;
  END IF;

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
    subtotal_amount, total_amount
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
    0, 0
  )
  RETURNING id INTO v_order_id;

  -- Deterministic sort by variant_id/product_id ASC prevents deadlocks on concurrent multi-item orders
  FOR v_item IN
    SELECT elem AS value
    FROM jsonb_array_elements(p_items) WITH ORDINALITY AS t(elem, ord)
    ORDER BY COALESCE(NULLIF(elem->>'variant_id', ''), elem->>'product_id', '') ASC, ord ASC
  LOOP
    v_prod_id := (v_item->>'product_id')::uuid;
    v_qty := GREATEST(1, COALESCE((v_item->>'qty')::integer, 1));
    v_custom_vals := COALESCE(v_item->'custom_values', '{}'::jsonb);

    SELECT COALESCE(array_agg(x::uuid), '{}') INTO v_ptav_ids
    FROM jsonb_array_elements_text(COALESCE(v_item->'selected_ptav_ids', '[]'::jsonb)) AS x;

    SELECT COALESCE(array_agg(x::uuid), '{}') INTO v_no_var_ids
    FROM jsonb_array_elements_text(COALESCE(v_item->'no_variant_ptav_ids', '[]'::jsonb)) AS x;

    IF NULLIF(v_item->>'variant_id', '') IS NOT NULL THEN
      v_var_id := (v_item->>'variant_id')::uuid;
    ELSE
      v_var_id := public.resolve_or_create_dynamic_variant(v_prod_id, v_ptav_ids);
    END IF;

    SELECT pv.id, pv.product_id, pv.sku, pv.size, pv.color, pv.price, pv.cost_price,
           pv.stock_qty, pv.is_dynamic, p.name AS product_name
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

    IF cardinality(v_ptav_ids) > 0 THEN
      v_unit_price := public.calculate_combination_price(v_var.product_id, v_ptav_ids || v_no_var_ids);
    ELSE
      v_unit_price := v_var.price + COALESCE((
        SELECT SUM(price_extra) FROM public.product_template_attribute_values
        WHERE id = ANY(v_no_var_ids) AND ptav_active = true
      ), 0);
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
      v_unit_price, COALESCE(v_var.cost_price, 0), v_qty,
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
      'line_total', ROUND(v_unit_price * v_qty, 2)
    ));

    v_subtotal := v_subtotal + (v_unit_price * v_qty);
  END LOOP;

  IF p_delivery_zone_id IS NOT NULL THEN
    v_quote := public.get_delivery_quote(p_restaurant_id, p_delivery_zone_id, v_subtotal);
    IF COALESCE((v_quote->>'ok')::boolean, false) IS NOT TRUE THEN
      RAISE EXCEPTION 'INVALID_DELIVERY_ZONE: %', COALESCE(v_quote->>'error', 'منطقة التوصيل غير صالحة');
    END IF;
    v_delivery_fee := COALESCE((v_quote->>'fee')::numeric, 0);
    v_zone_name := v_quote->>'zone_name';
  ELSIF v_is_staff THEN
    v_delivery_fee := GREATEST(0, COALESCE(p_delivery_fee, 0));
  ELSE
    v_delivery_fee := 0;
  END IF;

  v_total := v_subtotal + v_delivery_fee;
  v_deposit_paid := LEAST(v_total, v_deposit_paid);

  UPDATE public.orders
  SET subtotal_amount    = v_subtotal,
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
    'delivery_fee', v_delivery_fee,
    'total', v_total,
    'deposit_paid', v_deposit_paid,
    'cod_due', GREATEST(0, v_total - v_deposit_paid)
  );
END;
$$;

COMMIT;
