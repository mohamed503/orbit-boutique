-- ============================================================================
-- Orbit Suite — Migration 010: LYD 3-Decimal Precision (ISO 4217),
-- Server-Side Promo Codes, Customer Deposits (2120) & Stock Reservation,
-- COD/Return/Exchange/Failed-Delivery Accounting, Year-End Closing (3200),
-- Owner-Only Reversal, Owner Equity (3300/3100) & Libyan Bank Accounts
-- Tasks: R2.0, R2.1, R2.2, R2.3, R2.4 (v4.0.0 Remediation Track)
-- ============================================================================

BEGIN;

-- ============================================================================
-- [R2.0] UPGRADE MONETARY PRECISION TO 3 DECIMAL PLACES (LYD — NUMERIC(15,3))
-- Keeps unit_cost / moving_avg_cost at NUMERIC(14,4) for IAS 2 accuracy.
-- ============================================================================

ALTER TABLE public.journal_lines
  ALTER COLUMN debit  TYPE NUMERIC(15,3),
  ALTER COLUMN credit TYPE NUMERIC(15,3);

ALTER TABLE public.orders
  ALTER COLUMN subtotal_amount TYPE NUMERIC(15,3),
  ALTER COLUMN delivery_fee    TYPE NUMERIC(15,3),
  ALTER COLUMN discount_amount TYPE NUMERIC(15,3),
  ALTER COLUMN total_amount    TYPE NUMERIC(15,3),
  ALTER COLUMN deposit_paid    TYPE NUMERIC(15,3),
  ALTER COLUMN returned_amount TYPE NUMERIC(15,3);

ALTER TABLE public.order_items
  DROP COLUMN IF EXISTS line_total,
  ALTER COLUMN unit_price TYPE NUMERIC(15,3),
  ADD COLUMN line_total NUMERIC(15,3) GENERATED ALWAYS AS (ROUND(unit_price * quantity, 3)) STORED;

ALTER TABLE public.product_variants
  ALTER COLUMN price           TYPE NUMERIC(15,3),
  ALTER COLUMN cost_price      TYPE NUMERIC(15,3),
  ALTER COLUMN moving_avg_cost TYPE NUMERIC(14,4);

ALTER TABLE public.purchase_invoices
  ALTER COLUMN subtotal        TYPE NUMERIC(15,3),
  ALTER COLUMN freight_cost    TYPE NUMERIC(15,3),
  ALTER COLUMN discount_amount TYPE NUMERIC(15,3),
  ALTER COLUMN total_amount    TYPE NUMERIC(15,3),
  ALTER COLUMN paid_amount     TYPE NUMERIC(15,3),
  ALTER COLUMN balance_due     TYPE NUMERIC(15,3);

ALTER TABLE public.purchase_invoice_lines
  ALTER COLUMN line_total TYPE NUMERIC(15,3);

ALTER TABLE public.supplier_payments
  ALTER COLUMN amount TYPE NUMERIC(15,3);

ALTER TABLE public.stock_movements
  ALTER COLUMN total_cost TYPE NUMERIC(15,3);

ALTER TABLE public.returns
  ALTER COLUMN refund_amount TYPE NUMERIC(15,3);

ALTER TABLE public.inventory_adjustments
  ALTER COLUMN total_cost TYPE NUMERIC(15,3);

ALTER TABLE public.operating_expenses
  ALTER COLUMN amount TYPE NUMERIC(15,3);

ALTER TABLE public.courier_settlements
  ALTER COLUMN total_cod_amount TYPE NUMERIC(15,3);

ALTER TABLE public.promo_codes
  ALTER COLUMN discount_value   TYPE NUMERIC(15,3),
  ALTER COLUMN min_order_amount TYPE NUMERIC(15,3);

-- Upgrade balance enforcement trigger to NUMERIC(15,3)
CREATE OR REPLACE FUNCTION public.enforce_journal_entry_balance()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_entry_id UUID;
  v_entry    RECORD;
  v_cnt      INTEGER;
  v_debit    NUMERIC(15,3);
  v_credit   NUMERIC(15,3);
BEGIN
  IF TG_TABLE_NAME = 'journal_entries' THEN
    v_entry_id := NEW.id;
  ELSE
    v_entry_id := COALESCE(NEW.journal_entry_id, OLD.journal_entry_id);
  END IF;

  SELECT id, entry_number, status INTO v_entry
  FROM public.journal_entries WHERE id = v_entry_id;

  IF NOT FOUND OR v_entry.status = 'draft' THEN
    RETURN NULL;
  END IF;

  SELECT COUNT(*), COALESCE(SUM(debit), 0), COALESCE(SUM(credit), 0)
  INTO v_cnt, v_debit, v_credit
  FROM public.journal_lines
  WHERE journal_entry_id = v_entry_id;

  IF v_cnt < 2 THEN
    RAISE EXCEPTION 'UNBALANCED_JOURNAL_ENTRY: يجب أن يحتوي القيد (%) على سطرين على الأقل', v_entry.entry_number;
  END IF;

  IF v_debit <= 0 OR v_debit <> v_credit THEN
    RAISE EXCEPTION 'UNBALANCED_JOURNAL_ENTRY: القيد (%) غير متوازن (المدين: % ≠ الدائن: %)',
      v_entry.entry_number, v_debit, v_credit;
  END IF;

  RETURN NULL;
END;
$$;

-- Upgrade post_journal_entry to NUMERIC(15,3) & ROUND(..., 3)
CREATE OR REPLACE FUNCTION public.post_journal_entry(
  p_restaurant_id   UUID,
  p_posting_date    DATE,
  p_entry_type      TEXT,
  p_description     TEXT,
  p_lines           JSONB,
  p_reference_table TEXT DEFAULT NULL,
  p_reference_id    UUID DEFAULT NULL,
  p_idempotency_key TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_allowed_roles TEXT[];
  v_existing      RECORD;
  v_period_id     UUID;
  v_entry_number  TEXT;
  v_entry_id      UUID;
  v_currency      TEXT;
  v_line          JSONB;
  v_line_no       SMALLINT := 0;
  v_account_id    UUID;
  v_debit         NUMERIC(15,3);
  v_credit        NUMERIC(15,3);
  v_total_debit   NUMERIC(15,3) := 0;
  v_total_credit  NUMERIC(15,3) := 0;
  v_idem          TEXT := NULLIF(btrim(COALESCE(p_idempotency_key, '')), '');
BEGIN
  IF p_entry_type IN ('manual', 'opening', 'closing', 'inventory_adjustment') THEN
    v_allowed_roles := ARRAY['owner','manager'];
  ELSE
    v_allowed_roles := ARRAY['owner','manager','cashier'];
  END IF;

  IF (select auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(p_restaurant_id, v_allowed_roles) THEN
    RAISE EXCEPTION 'FORBIDDEN: صلاحيتك لا تسمح بترحيل هذا النوع من القيود (%)', p_entry_type;
  END IF;

  IF p_lines IS NULL OR jsonb_typeof(p_lines) <> 'array' OR jsonb_array_length(p_lines) < 2 THEN
    RAISE EXCEPTION 'UNBALANCED_JOURNAL_ENTRY: يجب أن يحتوي القيد على سطرين على الأقل';
  END IF;

  IF v_idem IS NOT NULL THEN
    SELECT id, entry_number, fiscal_period_id INTO v_existing
    FROM public.journal_entries
    WHERE restaurant_id = p_restaurant_id AND idempotency_key = v_idem
    LIMIT 1;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'journal_entry_id', v_existing.id,
        'entry_number', v_existing.entry_number,
        'fiscal_period_id', v_existing.fiscal_period_id
      );
    END IF;
  END IF;

  SELECT COALESCE(currency_code, 'LYD') INTO v_currency
  FROM public.restaurants WHERE id = p_restaurant_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'STORE_NOT_FOUND: المتجر غير موجود';
  END IF;

  v_period_id := public.ensure_fiscal_period(p_restaurant_id, p_posting_date);
  v_entry_number := public.next_accounting_number(p_restaurant_id, 'JE', EXTRACT(YEAR FROM p_posting_date)::integer);

  INSERT INTO public.journal_entries (
    restaurant_id, entry_number, fiscal_period_id, posting_date,
    entry_type, status, description, reference_table, reference_id,
    idempotency_key, currency_code, created_by
  )
  VALUES (
    p_restaurant_id, v_entry_number, v_period_id, p_posting_date,
    p_entry_type, 'posted', COALESCE(p_description, ''), p_reference_table, p_reference_id,
    v_idem, v_currency, (select auth.uid())
  )
  RETURNING id INTO v_entry_id;

  FOR v_line IN SELECT value FROM jsonb_array_elements(p_lines)
  LOOP
    v_line_no := v_line_no + 1;
    v_account_id := NULL;

    IF NULLIF(v_line->>'account_id', '') IS NOT NULL THEN
      v_account_id := (v_line->>'account_id')::uuid;
    ELSIF NULLIF(v_line->>'account_code', '') IS NOT NULL THEN
      SELECT id INTO v_account_id
      FROM public.chart_of_accounts
      WHERE restaurant_id = p_restaurant_id AND code = btrim(v_line->>'account_code')
      LIMIT 1;
    ELSIF NULLIF(v_line->>'system_key', '') IS NOT NULL THEN
      SELECT id INTO v_account_id
      FROM public.chart_of_accounts
      WHERE restaurant_id = p_restaurant_id AND system_key = upper(btrim(v_line->>'system_key'))
      LIMIT 1;
    END IF;

    IF v_account_id IS NULL THEN
      RAISE EXCEPTION 'INVALID_ACCOUNT: تعذر تحديد الحساب في السطر رقم %', v_line_no;
    END IF;

    v_debit  := ROUND(COALESCE((v_line->>'debit')::numeric, 0), 3);
    v_credit := ROUND(COALESCE((v_line->>'credit')::numeric, 0), 3);
    v_total_debit  := v_total_debit + v_debit;
    v_total_credit := v_total_credit + v_credit;

    INSERT INTO public.journal_lines (
      restaurant_id, journal_entry_id, line_no, account_id,
      debit, credit, party_type, party_id, memo
    )
    VALUES (
      p_restaurant_id, v_entry_id, v_line_no, v_account_id,
      v_debit, v_credit,
      NULLIF(v_line->>'party_type', ''),
      CASE WHEN NULLIF(v_line->>'party_id', '') IS NOT NULL THEN (v_line->>'party_id')::uuid ELSE NULL END,
      COALESCE(v_line->>'memo', '')
    );
  END LOOP;

  IF v_total_debit <= 0 OR v_total_debit <> v_total_credit THEN
    RAISE EXCEPTION 'UNBALANCED_JOURNAL_ENTRY: القيد (%) غير متوازن (المدين: % ≠ الدائن: %)',
      v_entry_number, v_total_debit, v_total_credit;
  END IF;

  INSERT INTO public.audit_logs (restaurant_id, actor_user_id, entity_table, entity_id, action, new_data, reason)
  VALUES (
    p_restaurant_id, (select auth.uid()), 'journal_entries', v_entry_id, 'INSERT',
    jsonb_build_object('entry_number', v_entry_number, 'entry_type', p_entry_type, 'total', v_total_debit, 'posting_date', p_posting_date),
    COALESCE(p_description, '')
  );

  RETURN jsonb_build_object(
    'ok', true,
    'journal_entry_id', v_entry_id,
    'entry_number', v_entry_number,
    'fiscal_period_id', v_period_id,
    'total_debit', v_total_debit,
    'total_credit', v_total_credit
  );
END;
$$;

-- Preserve R1.2 security revocation on post_journal_entry
REVOKE ALL ON FUNCTION public.post_journal_entry(UUID, DATE, TEXT, TEXT, JSONB, TEXT, UUID, TEXT)
  FROM PUBLIC, anon, authenticated;

-- Upgrade validate_promo_code to 3 decimal places (LYD)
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
  v_code     TEXT := upper(btrim(COALESCE(p_code, '')));
  v_promo    public.promo_codes%ROWTYPE;
  v_discount NUMERIC(15,3) := 0;
BEGIN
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

  IF v_promo.expires_at IS NOT NULL AND v_promo.expires_at < CURRENT_DATE THEN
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


-- ============================================================================
-- [R2.1] SERVER-SIDE PROMO CODE VALIDATION IN create_odoo_store_order (LYD 3dp)
-- ============================================================================
DROP FUNCTION IF EXISTS public.create_odoo_store_order(UUID, TEXT, TEXT, TEXT, TEXT, DOUBLE PRECISION, DOUBLE PRECISION, NUMERIC, NUMERIC, TEXT, JSONB, UUID);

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
  v_order_id        UUID;
  v_item            JSONB;
  v_prod_id         UUID;
  v_var_id          UUID;
  v_ptav_ids        UUID[];
  v_no_var_ids      UUID[];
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
    v_deposit_paid := GREATEST(0, ROUND(COALESCE(p_deposit_paid, 0), 3));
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
      v_unit_price := ROUND(public.calculate_combination_price(v_var.product_id, v_ptav_ids || v_no_var_ids), 3);
    ELSE
      v_unit_price := ROUND(v_var.price + COALESCE((
        SELECT SUM(price_extra) FROM public.product_template_attribute_values
        WHERE id = ANY(v_no_var_ids) AND ptav_active = true
      ), 0), 3);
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
  v_deposit_paid := LEAST(v_total, v_deposit_paid);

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
-- [R2.2] CUSTOMER DEPOSITS ACCOUNTING (2120) & STOCK RESERVATION (reserved_qty)
-- ============================================================================
ALTER TABLE public.product_variants
  ADD COLUMN IF NOT EXISTS reserved_qty INTEGER NOT NULL DEFAULT 0 CHECK (reserved_qty >= 0);

ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS deposit_journal_entry_id UUID REFERENCES public.journal_entries(id) ON DELETE RESTRICT;

CREATE OR REPLACE FUNCTION public.record_customer_deposit_accounting(
  p_restaurant_id         UUID,
  p_order_id              UUID,
  p_amount                NUMERIC,
  p_treasury_account_code TEXT DEFAULT '1110',
  p_deposit_date          DATE DEFAULT NULL,
  p_note                  TEXT DEFAULT '',
  p_idempotency_key       TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ord         public.orders%ROWTYPE;
  v_amt         NUMERIC(15,3) := ROUND(COALESCE(p_amount, 0), 3);
  v_date        DATE := COALESCE(p_deposit_date, CURRENT_DATE);
  v_t_code      TEXT := COALESCE(NULLIF(btrim(p_treasury_account_code), ''), '1110');
  v_je_res      JSONB;
  v_item        RECORD;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager','cashier']) THEN
    RAISE EXCEPTION 'FORBIDDEN: صلاحيتك لا تسمح بتسجيل عربون زبون';
  END IF;

  IF v_amt <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: يجب أن يكون مبلغ العربون أكبر من صفر';
  END IF;

  SELECT * INTO v_ord
  FROM public.orders
  WHERE id = p_order_id AND restaurant_id = p_restaurant_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ORDER_NOT_FOUND: الطلب غير موجود';
  END IF;

  IF v_ord.status IN ('cancelled', 'delivery_failed') THEN
    RAISE EXCEPTION 'ORDER_CANCELLED: لا يمكن تسجيل عربون لطلب ملغى';
  END IF;

  IF v_ord.sales_journal_entry_id IS NOT NULL THEN
    RAISE EXCEPTION 'ORDER_ALREADY_POSTED: الطلب مرحّل محاسبياً بالفعل — استخدم تسوية المبيعات';
  END IF;

  IF ROUND(COALESCE(v_ord.deposit_paid, 0) + v_amt, 3) > ROUND(COALESCE(v_ord.total_amount, 0), 3) THEN
    RAISE EXCEPTION 'DEPOSIT_EXCEEDS_TOTAL: إجمالي العربون يتجاوز قيمة الطلب (% د.ل)', v_ord.total_amount;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.chart_of_accounts
    WHERE restaurant_id = p_restaurant_id AND code = v_t_code
  ) THEN
    v_t_code := '1110';
  END IF;

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    v_date,
    'payment',
    'استلام عربون حجز للطلب #' || COALESCE(v_ord.display_number::text, '') || COALESCE(' — ' || NULLIF(btrim(p_note), ''), ''),
    jsonb_build_array(
      jsonb_build_object(
        'account_code', v_t_code, 'debit', v_amt, 'credit', 0,
        'memo', 'قبض عربون زبون — ' || COALESCE(v_ord.customer_name, '')
      ),
      jsonb_build_object(
        'system_key', 'CUSTOMER_DEPOSITS', 'debit', 0, 'credit', v_amt,
        'memo', 'التزام عربون حجز (2120) — طلب #' || COALESCE(v_ord.display_number::text, '')
      )
    ),
    'orders',
    v_ord.id,
    COALESCE(p_idempotency_key, 'DEP:' || v_ord.id::text || ':' || v_amt::text || ':' || v_date::text)
  );

  -- Reserve stock quantities on first deposit if not already reserved
  IF COALESCE(v_ord.deposit_paid, 0) = 0 THEN
    FOR v_item IN
      SELECT oi.variant_id, SUM(oi.quantity)::int AS qty
      FROM public.order_items oi
      WHERE oi.order_id = v_ord.id AND oi.variant_id IS NOT NULL
      GROUP BY oi.variant_id
      ORDER BY oi.variant_id ASC
    LOOP
      UPDATE public.product_variants
      SET reserved_qty = reserved_qty + v_item.qty, updated_at = now()
      WHERE id = v_item.variant_id AND restaurant_id = p_restaurant_id AND is_dynamic = false;
    END LOOP;
  END IF;

  UPDATE public.orders
  SET deposit_paid = ROUND(COALESCE(deposit_paid, 0) + v_amt, 3),
      deposit_journal_entry_id = COALESCE(deposit_journal_entry_id, (v_je_res->>'journal_entry_id')::uuid),
      updated_at = now()
  WHERE id = v_ord.id;

  RETURN jsonb_build_object(
    'ok', true,
    'order_id', v_ord.id,
    'deposit_added', v_amt,
    'deposit_paid_total', ROUND(COALESCE(v_ord.deposit_paid, 0) + v_amt, 3),
    'journal_entry_id', v_je_res->>'journal_entry_id',
    'entry_number', v_je_res->>'entry_number'
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.refund_customer_deposit_accounting(
  p_restaurant_id         UUID,
  p_order_id              UUID,
  p_treasury_account_code TEXT DEFAULT '1110',
  p_refund_date           DATE DEFAULT NULL,
  p_reason                TEXT DEFAULT '',
  p_idempotency_key       TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ord    public.orders%ROWTYPE;
  v_amt    NUMERIC(15,3);
  v_date   DATE := COALESCE(p_refund_date, CURRENT_DATE);
  v_t_code TEXT := COALESCE(NULLIF(btrim(p_treasury_account_code), ''), '1110');
  v_je_res JSONB;
  v_item   RECORD;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: رد العربون مقتصر على المالك أو المدير فقط';
  END IF;

  SELECT * INTO v_ord
  FROM public.orders
  WHERE id = p_order_id AND restaurant_id = p_restaurant_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ORDER_NOT_FOUND: الطلب غير موجود';
  END IF;

  IF v_ord.sales_journal_entry_id IS NOT NULL THEN
    RAISE EXCEPTION 'ORDER_ALREADY_POSTED: الطلب مرحّل محاسبياً — استخدم شاشة المرتجعات';
  END IF;

  v_amt := ROUND(COALESCE(v_ord.deposit_paid, 0), 3);
  IF v_amt <= 0 THEN
    RAISE EXCEPTION 'NO_DEPOSIT: لا يوجد عربون مسجّل على هذا الطلب';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.chart_of_accounts
    WHERE restaurant_id = p_restaurant_id AND code = v_t_code
  ) THEN
    v_t_code := '1110';
  END IF;

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    v_date,
    'payment',
    'رد عربون حجز للطلب #' || COALESCE(v_ord.display_number::text, '') || COALESCE(' — ' || NULLIF(btrim(p_reason), ''), ''),
    jsonb_build_array(
      jsonb_build_object(
        'system_key', 'CUSTOMER_DEPOSITS', 'debit', v_amt, 'credit', 0,
        'memo', 'إقفال التزام عربون حجز (2120) — رد للزبون'
      ),
      jsonb_build_object(
        'account_code', v_t_code, 'debit', 0, 'credit', v_amt,
        'memo', 'صرف رد عربون للزبون — ' || COALESCE(v_ord.customer_name, '')
      )
    ),
    'orders',
    v_ord.id,
    COALESCE(p_idempotency_key, 'DEP_REFUND:' || v_ord.id::text)
  );

  FOR v_item IN
    SELECT oi.variant_id, SUM(oi.quantity)::int AS qty
    FROM public.order_items oi
    WHERE oi.order_id = v_ord.id AND oi.variant_id IS NOT NULL
    GROUP BY oi.variant_id
    ORDER BY oi.variant_id ASC
  LOOP
    UPDATE public.product_variants
    SET reserved_qty = GREATEST(0, reserved_qty - v_item.qty), updated_at = now()
    WHERE id = v_item.variant_id AND restaurant_id = p_restaurant_id AND is_dynamic = false;
  END LOOP;

  UPDATE public.orders
  SET deposit_paid = 0, updated_at = now()
  WHERE id = v_ord.id;

  RETURN jsonb_build_object(
    'ok', true,
    'order_id', v_ord.id,
    'refunded_amount', v_amt,
    'journal_entry_id', v_je_res->>'journal_entry_id',
    'entry_number', v_je_res->>'entry_number'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.record_customer_deposit_accounting(UUID, UUID, NUMERIC, TEXT, DATE, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_customer_deposit_accounting(UUID, UUID, NUMERIC, TEXT, DATE, TEXT, TEXT) TO authenticated;

REVOKE ALL ON FUNCTION public.refund_customer_deposit_accounting(UUID, UUID, TEXT, DATE, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.refund_customer_deposit_accounting(UUID, UUID, TEXT, DATE, TEXT, TEXT) TO authenticated;


-- ============================================================================
-- [R2.3] FIX PARTIAL RETURN COUPON MATH, COD EXCHANGE RECONCILIATION &
--        ADD FAILED DELIVERY ACCOUNTING (LYD 3dp)
-- ============================================================================
ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS cod_receivable_adjustment NUMERIC(15,3) NOT NULL DEFAULT 0;

CREATE OR REPLACE FUNCTION public.post_return_or_exchange_accounting(
  p_order_item_id       UUID,
  p_mode                TEXT,
  p_qty                 INTEGER,
  p_restock             BOOLEAN DEFAULT true,
  p_exchange_variant_id UUID DEFAULT NULL,
  p_refund_method       TEXT DEFAULT 'cash',
  p_reason              TEXT DEFAULT '',
  p_posting_date        DATE DEFAULT NULL,
  p_idempotency_key     TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_existing      RECORD;
  v_oi            RECORD;
  v_ord           RECORD;
  v_ret_var       RECORD;
  v_exc_var       RECORD;
  v_remaining     INTEGER;
  v_first_lock    UUID;
  v_second_lock   UUID;
  v_post_date     DATE;
  v_cn_number     TEXT;
  v_return_id     UUID := gen_random_uuid();
  v_gross_ret     NUMERIC(15,3) := 0;
  v_prop_disc     NUMERIC(15,3) := 0;
  v_ret_price     NUMERIC(15,3) := 0;
  v_ret_cost      NUMERIC(15,3) := 0;
  v_exc_price     NUMERIC(15,3) := 0;
  v_exc_cost      NUMERIC(15,3) := 0;
  v_price_diff    NUMERIC(15,3) := 0;
  v_cod_adj       NUMERIC(15,3) := 0;
  v_new_qty       INTEGER;
  v_new_avg       NUMERIC(14,4);
  v_exc_new_qty   INTEGER;
  v_settle_key    TEXT;
  v_party_type    TEXT := NULL;
  v_party_id      UUID := NULL;
  v_je_lines      JSONB := '[]'::jsonb;
  v_je_res        JSONB;
  v_entry_type    TEXT;
  v_ret_unit_cost NUMERIC(14,4);
BEGIN
  IF p_mode NOT IN ('return', 'exchange') THEN
    RAISE EXCEPTION 'INVALID_MODE: نوع العملية يجب أن يكون return أو exchange';
  END IF;
  IF p_qty IS NULL OR p_qty <= 0 THEN
    RAISE EXCEPTION 'INVALID_QTY: الكمية يجب أن تكون أكبر من صفر';
  END IF;

  SELECT oi.*, o.restaurant_id AS ord_rest_id
  INTO v_oi
  FROM public.order_items oi
  JOIN public.orders o ON o.id = oi.order_id
  WHERE oi.id = p_order_item_id
  FOR UPDATE OF oi;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ORDER_ITEM_NOT_FOUND: سطر الطلب غير موجود';
  END IF;

  IF NOT public.has_restaurant_role(v_oi.ord_rest_id, ARRAY['owner', 'manager', 'cashier']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تنفيذ المرتجعات والاستبدال يتطلب صلاحية موظف مخوّل';
  END IF;

  IF p_idempotency_key IS NOT NULL THEN
    SELECT id, credit_note_number, journal_entry_id, refund_amount
    INTO v_existing
    FROM public.returns
    WHERE restaurant_id = v_oi.ord_rest_id
      AND idempotency_key = p_idempotency_key
    LIMIT 1;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'return_id', v_existing.id,
        'credit_note_number', v_existing.credit_note_number,
        'journal_entry_id', v_existing.journal_entry_id,
        'refund_amount', v_existing.refund_amount
      );
    END IF;
  END IF;

  SELECT * INTO v_ord
  FROM public.orders
  WHERE id = v_oi.order_id
  FOR UPDATE;

  IF v_ord.sales_journal_entry_id IS NULL THEN
    RAISE EXCEPTION 'ORDER_NOT_POSTED: يجب ترحيل فاتورة المبيعات أولاً قبل إصدار إشعار دائن أو استبدال';
  END IF;

  v_remaining := v_oi.quantity - COALESCE(v_oi.returned_qty, 0);
  IF p_qty > v_remaining THEN
    RAISE EXCEPTION 'RETURN_QTY_EXCEEDS_SOLD: الكمية المطلوب إرجاعها (%) تتجاوز المتبقي من الصنف (%)', p_qty, v_remaining;
  END IF;

  IF p_mode = 'exchange' AND p_exchange_variant_id IS NULL THEN
    RAISE EXCEPTION 'EXCHANGE_VARIANT_REQUIRED: يجب تحديد الصنف البديل عند الاستبدال';
  END IF;

  IF p_mode = 'exchange' AND p_exchange_variant_id <> v_oi.variant_id THEN
    v_first_lock  := LEAST(v_oi.variant_id, p_exchange_variant_id);
    v_second_lock := GREATEST(v_oi.variant_id, p_exchange_variant_id);
    PERFORM 1 FROM public.product_variants WHERE id = v_first_lock FOR UPDATE;
    PERFORM 1 FROM public.product_variants WHERE id = v_second_lock FOR UPDATE;
  ELSE
    PERFORM 1 FROM public.product_variants WHERE id = v_oi.variant_id FOR UPDATE;
  END IF;

  SELECT * INTO v_ret_var
  FROM public.product_variants
  WHERE id = v_oi.variant_id AND restaurant_id = v_ord.restaurant_id;

  v_post_date := COALESCE(p_posting_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);

  IF LOWER(COALESCE(p_refund_method, 'cash')) = 'bank' THEN
    v_settle_key := 'BANK';
  ELSIF LOWER(COALESCE(p_refund_method, 'cash')) = 'cod' THEN
    v_settle_key := 'COD_RECEIVABLE';
    IF v_ord.courier_id IS NOT NULL THEN
      v_party_type := 'courier';
      v_party_id   := v_ord.courier_id;
    END IF;
  ELSIF LOWER(COALESCE(p_refund_method, 'cash')) = 'ar' THEN
    v_settle_key := 'AR_CUSTOMERS';
  ELSE
    v_settle_key := 'CASH';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.chart_of_accounts WHERE restaurant_id = v_ord.restaurant_id LIMIT 1) THEN
    RAISE EXCEPTION 'COA_NOT_INITIALIZED: يرجى تهيئة دليل الحسابات أولاً بصلاحية المالك أو المدير';
  END IF;

  v_cn_number := public.next_accounting_number(
    v_ord.restaurant_id, 'CN', EXTRACT(YEAR FROM v_post_date)::INTEGER
  );

  -- R2.3: Proportional coupon discount allocation on partial/full returns (LYD 3dp)
  v_gross_ret := ROUND(p_qty * v_oi.unit_price, 3);
  IF COALESCE(v_ord.subtotal_amount, 0) > 0 AND COALESCE(v_ord.discount_amount, 0) > 0 THEN
    v_prop_disc := ROUND((v_gross_ret / v_ord.subtotal_amount) * v_ord.discount_amount, 3);
  END IF;
  v_ret_price := GREATEST(0, ROUND(v_gross_ret - v_prop_disc, 3));

  v_ret_unit_cost := COALESCE(NULLIF(v_oi.unit_cost_snapshot, 0), v_ret_var.moving_avg_cost, 0);
  v_ret_cost      := ROUND(p_qty * v_ret_unit_cost, 3);

  IF p_restock AND v_ret_var.id IS NOT NULL THEN
    v_new_qty := v_ret_var.stock_qty + p_qty;
    v_new_avg := ROUND(((v_ret_var.stock_qty * v_ret_var.moving_avg_cost) + v_ret_cost) / v_new_qty, 4);

    UPDATE public.product_variants
    SET stock_qty       = v_new_qty,
        moving_avg_cost = v_new_avg,
        cost_price      = ROUND(v_new_avg, 3),
        updated_at      = now()
    WHERE id = v_ret_var.id;

    INSERT INTO public.stock_movements (
      restaurant_id, variant_id, movement_type, qty_delta, balance_after,
      unit_cost, total_cost, avg_cost_after, ref_order_id, ref_table, ref_id, note
    )
    VALUES (
      v_ord.restaurant_id, v_ret_var.id,
      CASE WHEN p_mode = 'exchange' THEN 'EXCHANGE_IN' ELSE 'RETURN_RESTOCK' END,
      p_qty, v_new_qty, v_ret_unit_cost, v_ret_cost, v_new_avg,
      v_ord.id, 'returns', v_return_id,
      'إشعار دائن ' || v_cn_number || COALESCE(' — ' || NULLIF(btrim(p_reason), ''), '')
    );
  END IF;

  IF p_mode = 'return' THEN
    v_entry_type := 'sales_return';
    IF v_ret_price > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(
        jsonb_build_object(
          'system_key', 'SALES_RETURNS', 'debit', v_ret_price, 'credit', 0,
          'memo', 'مردودات مبيعات صافية بعد الخصم — ' || v_cn_number
        ),
        jsonb_build_object(
          'system_key', v_settle_key, 'debit', 0, 'credit', v_ret_price,
          'party_type', v_party_type, 'party_id', v_party_id,
          'memo', 'رد/تخفيض قيمة المرتجع — ' || v_cn_number
        )
      );
      IF v_settle_key = 'COD_RECEIVABLE' THEN
        v_cod_adj := -v_ret_price;
      END IF;
    END IF;

    IF p_restock AND v_ret_cost > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(
        jsonb_build_object(
          'system_key', 'INVENTORY', 'debit', v_ret_cost, 'credit', 0,
          'memo', 'إعادة المخزون بالتكلفة التاريخية — ' || v_cn_number
        ),
        jsonb_build_object(
          'system_key', 'COGS', 'debit', 0, 'credit', v_ret_cost,
          'memo', 'عكس تكلفة البضاعة المباعة — ' || v_cn_number
        )
      );
    END IF;
  ELSE
    v_entry_type := 'exchange';
    SELECT * INTO v_exc_var
    FROM public.product_variants
    WHERE id = p_exchange_variant_id AND restaurant_id = v_ord.restaurant_id AND is_active = true;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'EXCHANGE_VARIANT_NOT_FOUND: الصنف البديل غير موجود أو غير نشط';
    END IF;
    IF NOT v_exc_var.is_dynamic AND v_exc_var.stock_qty < p_qty THEN
      RAISE EXCEPTION 'INSUFFICIENT_STOCK: رصيد الصنف البديل (%) غير كافٍ للاستبدال', v_exc_var.sku;
    END IF;

    v_exc_price := ROUND(p_qty * v_exc_var.price, 3);
    v_exc_cost  := ROUND(p_qty * COALESCE(NULLIF(v_exc_var.moving_avg_cost, 0), v_exc_var.cost_price, 0), 3);

    IF NOT v_exc_var.is_dynamic THEN
      v_exc_new_qty := v_exc_var.stock_qty - p_qty;
      UPDATE public.product_variants
      SET stock_qty = v_exc_new_qty, updated_at = now()
      WHERE id = v_exc_var.id;

      INSERT INTO public.stock_movements (
        restaurant_id, variant_id, movement_type, qty_delta, balance_after,
        unit_cost, total_cost, avg_cost_after, ref_order_id, ref_table, ref_id, note
      )
      VALUES (
        v_ord.restaurant_id, v_exc_var.id, 'EXCHANGE_OUT', -p_qty, v_exc_new_qty,
        COALESCE(NULLIF(v_exc_var.moving_avg_cost, 0), v_exc_var.cost_price, 0),
        v_exc_cost, v_exc_var.moving_avg_cost,
        v_ord.id, 'returns', v_return_id,
        'صرف بديل استبدال ' || v_cn_number
      );
    END IF;

    IF p_restock AND v_ret_cost > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(
        jsonb_build_object('system_key', 'INVENTORY', 'debit', v_ret_cost, 'credit', 0, 'memo', 'إعادة الصنف المستبدل — ' || v_cn_number),
        jsonb_build_object('system_key', 'COGS', 'debit', 0, 'credit', v_ret_cost, 'memo', 'عكس تكلفة الصنف المستبدل — ' || v_cn_number)
      );
    END IF;

    IF v_exc_cost > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(
        jsonb_build_object('system_key', 'COGS', 'debit', v_exc_cost, 'credit', 0, 'memo', 'تكلفة الصنف البديل — ' || v_cn_number),
        jsonb_build_object('system_key', 'INVENTORY', 'debit', 0, 'credit', v_exc_cost, 'memo', 'صرف الصنف البديل من المخزون — ' || v_cn_number)
      );
    END IF;

    v_price_diff := ROUND(v_exc_price - v_ret_price, 3);
    IF v_price_diff > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(
        jsonb_build_object(
          'system_key', v_settle_key, 'debit', v_price_diff, 'credit', 0,
          'party_type', v_party_type, 'party_id', v_party_id,
          'memo', 'تحصيل فرق سعر الاستبدال — ' || v_cn_number
        ),
        jsonb_build_object(
          'system_key', 'SALES_REVENUE', 'debit', 0, 'credit', v_price_diff,
          'memo', 'إيراد فرق سعر الاستبدال — ' || v_cn_number
        )
      );
      IF v_settle_key = 'COD_RECEIVABLE' THEN
        v_cod_adj := v_price_diff;
      END IF;
    ELSIF v_price_diff < 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(
        jsonb_build_object(
          'system_key', 'SALES_RETURNS', 'debit', ABS(v_price_diff), 'credit', 0,
          'memo', 'تخفيض مبيعات (فرق استبدال) — ' || v_cn_number
        ),
        jsonb_build_object(
          'system_key', v_settle_key, 'debit', 0, 'credit', ABS(v_price_diff),
          'party_type', v_party_type, 'party_id', v_party_id,
          'memo', 'رد فرق سعر الاستبدال للزبون — ' || v_cn_number
        )
      );
      IF v_settle_key = 'COD_RECEIVABLE' THEN
        v_cod_adj := -ABS(v_price_diff);
      END IF;
    END IF;
  END IF;

  IF jsonb_array_length(v_je_lines) >= 2 THEN
    v_je_res := public.post_journal_entry(
      v_ord.restaurant_id,
      v_post_date,
      v_entry_type,
      (CASE WHEN p_mode = 'exchange' THEN 'قيد استبدال ' ELSE 'إشعار دائن مرتجع ' END)
        || v_cn_number || ' — فاتورة ' || COALESCE(v_ord.invoice_number, ''),
      v_je_lines,
      'returns',
      v_return_id,
      CASE WHEN p_idempotency_key IS NOT NULL THEN 'JE:' || p_idempotency_key ELSE NULL END
    );
  END IF;

  INSERT INTO public.returns (
    id, restaurant_id, order_id, status, reason, refund_amount, restocked,
    items, processed_by, credit_note_number, return_mode, journal_entry_id, idempotency_key
  )
  VALUES (
    v_return_id, v_ord.restaurant_id, v_ord.id, 'completed',
    COALESCE(btrim(p_reason), ''),
    CASE WHEN p_mode = 'return' THEN v_ret_price ELSE GREATEST(0, -v_price_diff) END,
    p_restock,
    jsonb_build_array(jsonb_build_object(
      'order_item_id', p_order_item_id,
      'variant_id', v_oi.variant_id,
      'qty', p_qty,
      'proportional_discount', v_prop_disc,
      'net_return_value', v_ret_price,
      'exchange_variant_id', p_exchange_variant_id,
      'price_diff', v_price_diff,
      'cod_receivable_adjustment', v_cod_adj
    )),
    auth.uid(), v_cn_number, p_mode,
    CASE WHEN v_je_res IS NOT NULL THEN (v_je_res->>'journal_entry_id')::UUID ELSE NULL END,
    p_idempotency_key
  );

  UPDATE public.order_items
  SET returned_qty = COALESCE(returned_qty, 0) + p_qty
  WHERE id = p_order_item_id;

  UPDATE public.orders
  SET returned_amount = CASE
        WHEN p_mode = 'return' THEN ROUND(COALESCE(returned_amount, 0) + v_ret_price, 3)
        WHEN v_price_diff < 0  THEN ROUND(COALESCE(returned_amount, 0) + ABS(v_price_diff), 3)
        ELSE COALESCE(returned_amount, 0)
      END,
      cod_receivable_adjustment = ROUND(COALESCE(cod_receivable_adjustment, 0) + v_cod_adj, 3),
      updated_at = now()
  WHERE id = v_ord.id;

  INSERT INTO public.audit_logs (restaurant_id, entity_table, entity_id, action, new_data, reason)
  VALUES (
    v_ord.restaurant_id, 'returns', v_return_id, 'RETURN',
    jsonb_build_object(
      'credit_note_number', v_cn_number,
      'mode', p_mode,
      'qty', p_qty,
      'proportional_discount', v_prop_disc,
      'net_return_price', v_ret_price,
      'price_diff', v_price_diff,
      'cod_adj', v_cod_adj,
      'journal_entry_id', CASE WHEN v_je_res IS NOT NULL THEN v_je_res->>'journal_entry_id' ELSE NULL END
    ),
    COALESCE(btrim(p_reason), '')
  );

  RETURN jsonb_build_object(
    'ok', true,
    'return_id', v_return_id,
    'credit_note_number', v_cn_number,
    'mode', p_mode,
    'proportional_discount', v_prop_disc,
    'refund_amount', CASE WHEN p_mode = 'return' THEN v_ret_price ELSE GREATEST(0, -v_price_diff) END,
    'price_diff', v_price_diff,
    'cod_receivable_adjustment', v_cod_adj,
    'journal_entry_id', CASE WHEN v_je_res IS NOT NULL THEN v_je_res->>'journal_entry_id' ELSE NULL END,
    'entry_number', CASE WHEN v_je_res IS NOT NULL THEN v_je_res->>'entry_number' ELSE NULL END
  );
END;
$$;

-- Update settle_courier_cod_accounting to use cod_receivable_adjustment (LYD 3dp)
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
    IF v_ord.sales_journal_entry_id IS NULL THEN
      RAISE EXCEPTION 'ORDER_NOT_POSTED: الطلب #% لم يتم ترحيل فاتورته محاسبياً بعد', v_ord.display_number;
    END IF;
    IF v_ord.cod_settled THEN
      RAISE EXCEPTION 'ORDER_ALREADY_SETTLED: عهدة الطلب #% تمت تصفيتها مسبقاً', v_ord.display_number;
    END IF;

    -- Uses cod_receivable_adjustment (tracks exact GL 1130 movements only)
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

-- Update get_reconciliation_report to use cod_receivable_adjustment & NUMERIC(15,3)
CREATE OR REPLACE FUNCTION public.get_reconciliation_report(
  p_restaurant_id UUID,
  p_as_of_date    DATE DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_as_of        DATE := COALESCE(p_as_of_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_gl_cash      NUMERIC(15,3) := 0;
  v_gl_bank      NUMERIC(15,3) := 0;
  v_gl_inv       NUMERIC(15,3) := 0;
  v_gl_cod       NUMERIC(15,3) := 0;
  v_gl_ap        NUMERIC(15,3) := 0;
  v_sub_inv      NUMERIC(15,3) := 0;
  v_sub_cod      NUMERIC(15,3) := 0;
  v_sub_ap       NUMERIC(15,3) := 0;
  v_courier_rows JSONB := '[]'::jsonb;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تقرير المطابقة مقتصر على المالك أو المدير فقط';
  END IF;

  SELECT
    COALESCE(SUM(CASE WHEN a.code = '1110' THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.code LIKE '112%' THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.system_key = 'INVENTORY' THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.system_key = 'COD_RECEIVABLE' THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.system_key = 'AP_SUPPLIERS' THEN jl.credit - jl.debit ELSE 0 END), 0)::NUMERIC(15,3)
  INTO v_gl_cash, v_gl_bank, v_gl_inv, v_gl_cod, v_gl_ap
  FROM public.journal_lines jl
  JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE jl.restaurant_id = p_restaurant_id
    AND je.status IN ('posted', 'reversed')
    AND je.posting_date <= v_as_of;

  SELECT COALESCE(SUM(ROUND(stock_qty * moving_avg_cost, 3)), 0)::NUMERIC(15,3)
  INTO v_sub_inv
  FROM public.product_variants
  WHERE restaurant_id = p_restaurant_id;

  SELECT COALESCE(SUM(GREATEST(0, ROUND(
    COALESCE(subtotal_amount, 0) + COALESCE(delivery_fee, 0)
    - COALESCE(discount_amount, 0) - COALESCE(deposit_paid, 0)
    + COALESCE(cod_receivable_adjustment, 0), 3
  ))), 0)::NUMERIC(15,3)
  INTO v_sub_cod
  FROM public.orders
  WHERE restaurant_id = p_restaurant_id
    AND sales_journal_entry_id IS NOT NULL
    AND cod_settled = false
    AND payment_method = 'cod'
    AND status <> 'delivery_failed'
    AND service_date <= v_as_of;

  WITH cb AS (
    SELECT
      c.id AS courier_id,
      c.full_name AS courier_name,
      COUNT(o.id)::INTEGER AS unsettled_orders,
      COALESCE(SUM(GREATEST(0, ROUND(
        COALESCE(o.subtotal_amount, 0) + COALESCE(o.delivery_fee, 0)
        - COALESCE(o.discount_amount, 0) - COALESCE(o.deposit_paid, 0)
        + COALESCE(o.cod_receivable_adjustment, 0), 3
      ))), 0)::NUMERIC(15,3) AS cod_pending
    FROM public.couriers c
    LEFT JOIN public.orders o
      ON o.courier_id = c.id
     AND o.restaurant_id = p_restaurant_id
     AND o.sales_journal_entry_id IS NOT NULL
     AND o.cod_settled = false
     AND o.payment_method = 'cod'
     AND o.status <> 'delivery_failed'
     AND o.service_date <= v_as_of
    WHERE c.restaurant_id = p_restaurant_id
    GROUP BY c.id, c.full_name
    ORDER BY cod_pending DESC, c.full_name ASC
  )
  SELECT COALESCE(jsonb_agg(to_jsonb(cb)), '[]'::jsonb)
  INTO v_courier_rows
  FROM cb;

  SELECT COALESCE(SUM(balance_due), 0)::NUMERIC(15,3)
  INTO v_sub_ap
  FROM public.purchase_invoices
  WHERE restaurant_id = p_restaurant_id
    AND invoice_type = 'purchase'
    AND status = 'posted'
    AND invoice_date <= v_as_of;

  RETURN jsonb_build_object(
    'ok', true,
    'as_of_date', v_as_of,
    'liquidity', jsonb_build_object(
      'cash_gl', v_gl_cash,
      'bank_gl', v_gl_bank,
      'total_liquidity', ROUND(v_gl_cash + v_gl_bank, 3)
    ),
    'inventory', jsonb_build_object(
      'gl_balance', v_gl_inv,
      'subledger_valuation', v_sub_inv,
      'variance', ROUND(v_gl_inv - v_sub_inv, 3),
      'is_reconciled', (ABS(v_gl_inv - v_sub_inv) <= 0.005)
    ),
    'cod', jsonb_build_object(
      'gl_balance', v_gl_cod,
      'unsettled_orders_total', v_sub_cod,
      'variance', ROUND(v_gl_cod - v_sub_cod, 3),
      'is_reconciled', (v_gl_cod = v_sub_cod),
      'couriers', v_courier_rows
    ),
    'suppliers_ap', jsonb_build_object(
      'gl_balance', v_gl_ap,
      'open_invoices_total', v_sub_ap,
      'variance', ROUND(v_gl_ap - v_sub_ap, 3),
      'is_reconciled', (v_gl_ap = v_sub_ap)
    ),
    'all_reconciled', (
      ABS(v_gl_inv - v_sub_inv) <= 0.005
      AND v_gl_cod = v_sub_cod
      AND v_gl_ap = v_sub_ap
    )
  );
END;
$$;

-- Failed Delivery (Refused at door) Accounting RPC
CREATE OR REPLACE FUNCTION public.record_failed_delivery_accounting(
  p_restaurant_id       UUID,
  p_order_id            UUID,
  p_delivery_fee_bearer TEXT DEFAULT 'store', -- 'store' | 'customer_deposit' | 'none'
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
  v_ord        public.orders%ROWTYPE;
  v_date       DATE := COALESCE(p_post_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_item       RECORD;
  v_var        RECORD;
  v_new_qty    INTEGER;
  v_new_avg    NUMERIC(14,4);
  v_line_cost  NUMERIC(15,3);
  v_total_cost NUMERIC(15,3) := 0;
  v_cod_due    NUMERIC(15,3) := 0;
  v_deliv_fee  NUMERIC(15,3) := 0;
  v_je_lines   JSONB := '[]'::jsonb;
  v_je_res     JSONB;
  v_exp_key    TEXT := 'OPEX_DELIVERY';
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager','cashier']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تسجيل فشل التوصيل يتطلب صلاحية موظف مخوّل';
  END IF;

  SELECT * INTO v_ord
  FROM public.orders
  WHERE id = p_order_id AND restaurant_id = p_restaurant_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ORDER_NOT_FOUND: الطلب غير موجود';
  END IF;

  IF v_ord.status IN ('cancelled', 'delivery_failed') THEN
    RAISE EXCEPTION 'ALREADY_CLOSED: الطلب ملغى أو مسجّل كفشل توصيل مسبقاً';
  END IF;

  IF v_ord.cod_settled THEN
    RAISE EXCEPTION 'COD_ALREADY_SETTLED: تمت تصفية عهدة هذا الطلب مسبقاً — استخدم شاشة المرتجعات';
  END IF;

  -- Restock remaining items in deterministic variant_id order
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

      UPDATE public.product_variants
      SET stock_qty       = v_new_qty,
          reserved_qty    = GREATEST(0, reserved_qty - v_item.rem_qty),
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

  -- If order was posted to GL, reverse COD receivable + COGS & record delivery fee absorption
  IF v_ord.sales_journal_entry_id IS NOT NULL THEN
    v_cod_due := GREATEST(0, ROUND(
      COALESCE(v_ord.subtotal_amount, 0) + COALESCE(v_ord.delivery_fee, 0)
      - COALESCE(v_ord.discount_amount, 0) - COALESCE(v_ord.deposit_paid, 0)
      + COALESCE(v_ord.cod_receivable_adjustment, 0),
      3
    ));
    v_deliv_fee := ROUND(COALESCE(v_ord.delivery_fee, 0), 3);

    IF NOT EXISTS (SELECT 1 FROM public.chart_of_accounts WHERE restaurant_id = p_restaurant_id AND system_key = 'OPEX_DELIVERY') THEN
      v_exp_key := 'OPEX_GENERAL';
    END IF;

    IF v_cod_due > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(
        jsonb_build_object('system_key', 'SALES_RETURNS', 'debit', v_cod_due, 'credit', 0, 'memo', 'إلغاء مبيعات — فشل توصيل طلب #' || COALESCE(v_ord.display_number::text, '')),
        jsonb_build_object('system_key', 'COD_RECEIVABLE', 'debit', 0, 'credit', v_cod_due, 'party_type', CASE WHEN v_ord.courier_id IS NOT NULL THEN 'courier' ELSE NULL END, 'party_id', v_ord.courier_id, 'memo', 'إقفال عهدة COD لفشل التوصيل')
      );
    END IF;

    IF v_total_cost > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(
        jsonb_build_object('system_key', 'INVENTORY', 'debit', v_total_cost, 'credit', 0, 'memo', 'إعادة مخزون فشل التوصيل'),
        jsonb_build_object('system_key', 'COGS', 'debit', 0, 'credit', v_total_cost, 'memo', 'عكس تكلفة البضاعة لفشل التوصيل')
      );
    END IF;

    IF p_delivery_fee_bearer = 'store' AND v_deliv_fee > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(
        jsonb_build_object('system_key', v_exp_key, 'debit', v_deliv_fee, 'credit', 0, 'memo', 'تحمل المتجر رسوم توصيل فاشل #' || COALESCE(v_ord.display_number::text, '')),
        jsonb_build_object('system_key', 'CASH', 'debit', 0, 'credit', v_deliv_fee, 'memo', 'سداد أجرة مندوب لتوصيل فاشل')
      );
    END IF;

    IF jsonb_array_length(v_je_lines) >= 2 THEN
      v_je_res := public.post_journal_entry(
        p_restaurant_id, v_date, 'sales_return',
        'قيد فشل توصيل طلب #' || COALESCE(v_ord.display_number::text, '') || COALESCE(' — ' || NULLIF(btrim(p_note), ''), ''),
        v_je_lines, 'orders', v_ord.id,
        COALESCE(p_idempotency_key, 'FAILED_DELIV:' || v_ord.id::text)
      );
    END IF;
  END IF;

  UPDATE public.orders
  SET status        = 'delivery_failed',
      cancel_reason = COALESCE(NULLIF(btrim(p_note), ''), 'فشل التوصيل — رفض الاستلام'),
      cod_settled   = CASE WHEN sales_journal_entry_id IS NOT NULL THEN true ELSE cod_settled END,
      updated_at    = now()
  WHERE id = v_ord.id;

  RETURN jsonb_build_object(
    'ok', true,
    'order_id', v_ord.id,
    'status', 'delivery_failed',
    'restocked_cost', v_total_cost,
    'cod_cleared', v_cod_due,
    'delivery_fee_bearer', p_delivery_fee_bearer,
    'journal_entry_id', CASE WHEN v_je_res IS NOT NULL THEN v_je_res->>'journal_entry_id' ELSE NULL END
  );
END;
$$;

REVOKE ALL ON FUNCTION public.record_failed_delivery_accounting(UUID, UUID, TEXT, DATE, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_failed_delivery_accounting(UUID, UUID, TEXT, DATE, TEXT, TEXT) TO authenticated;


-- ============================================================================
-- [R2.4] OWNER-ONLY REVERSAL (>=10 CHAR REASON), YEAR-END CLOSING (3200),
--        OWNER EQUITY (3300/3100), LIBYAN BANK ACCOUNTS & JOURNAL REGISTER
-- ============================================================================

-- 1) Harden reverse_journal_entry: owner-only + mandatory reason >= 10 chars + LYD 3dp
CREATE OR REPLACE FUNCTION public.reverse_journal_entry(
  p_journal_entry_id UUID,
  p_reversal_date    DATE DEFAULT NULL,
  p_reason           TEXT DEFAULT ''
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_orig       RECORD;
  v_rev_date   DATE;
  v_period_id  UUID;
  v_rev_number TEXT;
  v_rev_id     UUID;
  v_total      NUMERIC(15,3);
  v_reason     TEXT := btrim(COALESCE(p_reason, ''));
BEGIN
  IF char_length(v_reason) < 10 THEN
    RAISE EXCEPTION 'REASON_REQUIRED: يجب كتابة سبب واضح لعكس القيد لا يقل عن 10 أحرف';
  END IF;

  SELECT * INTO v_orig
  FROM public.journal_entries
  WHERE id = p_journal_entry_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'JOURNAL_ENTRY_NOT_FOUND: القيد غير موجود';
  END IF;

  IF (select auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(v_orig.restaurant_id, ARRAY['owner']) THEN
    RAISE EXCEPTION 'FORBIDDEN: عكس القيود المحاسبية مقتصر على المالك فقط';
  END IF;

  IF v_orig.status <> 'posted' OR v_orig.reversal_entry_id IS NOT NULL THEN
    RAISE EXCEPTION 'ALREADY_REVERSED: القيد (%) معكوس مسبقاً أو غير مرحّل', v_orig.entry_number;
  END IF;

  v_rev_date   := COALESCE(p_reversal_date, GREATEST(v_orig.posting_date, (now() AT TIME ZONE 'Africa/Tripoli')::date));
  v_period_id  := public.ensure_fiscal_period(v_orig.restaurant_id, v_rev_date);
  v_rev_number := public.next_accounting_number(v_orig.restaurant_id, 'REV', EXTRACT(YEAR FROM v_rev_date)::integer);

  INSERT INTO public.journal_entries (
    restaurant_id, entry_number, fiscal_period_id, posting_date,
    entry_type, status, description, reference_table, reference_id,
    reversed_entry_id, currency_code, created_by
  )
  VALUES (
    v_orig.restaurant_id, v_rev_number, v_period_id, v_rev_date,
    'reversal', 'posted',
    'قيد عكسي للقيد ' || v_orig.entry_number || ' — السبب: ' || v_reason,
    v_orig.reference_table, v_orig.reference_id,
    v_orig.id, v_orig.currency_code, (select auth.uid())
  )
  RETURNING id INTO v_rev_id;

  INSERT INTO public.journal_lines (
    restaurant_id, journal_entry_id, line_no, account_id,
    debit, credit, party_type, party_id, memo
  )
  SELECT
    restaurant_id, v_rev_id, line_no, account_id,
    credit, debit, party_type, party_id,
    'عكس: ' || COALESCE(memo, '')
  FROM public.journal_lines
  WHERE journal_entry_id = v_orig.id
  ORDER BY line_no;

  SELECT COALESCE(SUM(debit), 0) INTO v_total
  FROM public.journal_lines
  WHERE journal_entry_id = v_rev_id;

  UPDATE public.journal_entries
  SET status = 'reversed', reversal_entry_id = v_rev_id
  WHERE id = v_orig.id;

  INSERT INTO public.audit_logs (restaurant_id, actor_user_id, entity_table, entity_id, action, new_data, reason)
  VALUES (
    v_orig.restaurant_id, (select auth.uid()), 'journal_entries', v_rev_id, 'INSERT',
    jsonb_build_object('original_entry_id', v_orig.id, 'original_entry_number', v_orig.entry_number, 'reversal_number', v_rev_number, 'total', v_total),
    v_reason
  );

  RETURN jsonb_build_object(
    'ok', true,
    'original_entry_id', v_orig.id,
    'reversal_entry_id', v_rev_id,
    'reversal_number', v_rev_number,
    'total', v_total
  );
END;
$$;

-- 2) Seed Libyan Bank & Treasury sub-accounts (1121 Tadawul/Card, 1122 Jumhouria, 1123 BCD)
CREATE OR REPLACE FUNCTION public.seed_libyan_bank_accounts(p_restaurant_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_added INTEGER := 0;
BEGIN
  IF (select auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تهيئة حسابات المصارف تتطلب صلاحية المالك أو المدير';
  END IF;

  PERFORM public.seed_default_coa(p_restaurant_id);

  INSERT INTO public.chart_of_accounts (restaurant_id, code, name_ar, name_en, account_type, normal_balance, is_system, system_key)
  VALUES
    (p_restaurant_id, '1121', 'بطاقة مصرفية / تداول',        'Card / Tadawul POS',      'asset', 'debit', true, 'BANK_TADAWUL'),
    (p_restaurant_id, '1122', 'مصرف الجمهورية',               'Jumhouria Bank',          'asset', 'debit', true, 'BANK_JUMHOURIA'),
    (p_restaurant_id, '1123', 'مصرف التجارة والتنمية',         'Bank of Commerce & Dev',  'asset', 'debit', true, 'BANK_BCD')
  ON CONFLICT (restaurant_id, code) DO NOTHING;

  GET DIAGNOSTICS v_added = ROW_COUNT;

  RETURN jsonb_build_object('ok', true, 'added_accounts', v_added);
END;
$$;

-- 3) Owner Equity Transactions (3300 Drawings / 3100 Additional Capital)
CREATE OR REPLACE FUNCTION public.post_owner_equity_transaction(
  p_restaurant_id         UUID,
  p_type                  TEXT, -- 'drawing' | 'capital'
  p_amount                NUMERIC,
  p_treasury_account_code TEXT DEFAULT '1110',
  p_tx_date               DATE DEFAULT NULL,
  p_note                  TEXT DEFAULT '',
  p_idempotency_key       TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_amt    NUMERIC(15,3) := ROUND(COALESCE(p_amount, 0), 3);
  v_date   DATE := COALESCE(p_tx_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_t_code TEXT := COALESCE(NULLIF(btrim(p_treasury_account_code), ''), '1110');
  v_lines  JSONB;
  v_desc   TEXT;
  v_je_res JSONB;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner']) THEN
    RAISE EXCEPTION 'FORBIDDEN: مسحوبات المالك وضخ رأس المال مقتصرة على المالك فقط';
  END IF;

  IF p_type NOT IN ('drawing', 'capital') THEN
    RAISE EXCEPTION 'INVALID_TYPE: النوع يجب أن يكون drawing أو capital';
  END IF;

  IF v_amt <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: المبلغ يجب أن يكون أكبر من صفر';
  END IF;

  PERFORM public.seed_libyan_bank_accounts(p_restaurant_id);

  IF NOT EXISTS (SELECT 1 FROM public.chart_of_accounts WHERE restaurant_id = p_restaurant_id AND code = v_t_code) THEN
    RAISE EXCEPTION 'INVALID_TREASURY: حساب الخزينة/المصرف (%) غير موجود', v_t_code;
  END IF;

  IF p_type = 'drawing' THEN
    v_desc := 'مسحوبات شخصية للمالك' || COALESCE(' — ' || NULLIF(btrim(p_note), ''), '');
    v_lines := jsonb_build_array(
      jsonb_build_object('system_key', 'OWNER_DRAWINGS', 'debit', v_amt, 'credit', 0, 'memo', v_desc),
      jsonb_build_object('account_code', v_t_code, 'debit', 0, 'credit', v_amt, 'memo', 'صرف مسحوبات مالك من الحساب ' || v_t_code)
    );
  ELSE
    v_desc := 'ضخ رأس مال إضافي من المالك' || COALESCE(' — ' || NULLIF(btrim(p_note), ''), '');
    v_lines := jsonb_build_array(
      jsonb_build_object('account_code', v_t_code, 'debit', v_amt, 'credit', 0, 'memo', 'توريد رأس مال إلى الحساب ' || v_t_code),
      jsonb_build_object('system_key', 'OWNER_CAPITAL', 'debit', 0, 'credit', v_amt, 'memo', v_desc)
    );
  END IF;

  v_je_res := public.post_journal_entry(
    p_restaurant_id, v_date, 'manual', v_desc, v_lines,
    'owner_equity', NULL, p_idempotency_key
  );

  RETURN jsonb_build_object(
    'ok', true,
    'type', p_type,
    'amount', v_amt,
    'treasury_account_code', v_t_code,
    'journal_entry_id', v_je_res->>'journal_entry_id',
    'entry_number', v_je_res->>'entry_number'
  );
END;
$$;

-- 4) Year-End Fiscal Closing Entry -> Transfer Net Profit/Loss to 3200 RETAINED_EARNINGS
CREATE OR REPLACE FUNCTION public.close_fiscal_year_to_retained_earnings(
  p_restaurant_id UUID,
  p_year          INTEGER
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_start      DATE := make_date(p_year, 1, 1);
  v_end        DATE := make_date(p_year, 12, 31);
  v_rec        RECORD;
  v_lines      JSONB := '[]'::jsonb;
  v_net_profit NUMERIC(15,3) := 0;
  v_je_res     JSONB;
  v_idem       TEXT := 'YEAR_CLOSE:' || p_restaurant_id::text || ':' || p_year::text;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner']) THEN
    RAISE EXCEPTION 'FORBIDDEN: إقفال السنة المالية مقتصر على المالك فقط';
  END IF;

  IF p_year < 2020 OR p_year > 2100 THEN
    RAISE EXCEPTION 'INVALID_YEAR: سنة مالية غير صالحة (%)', p_year;
  END IF;

  PERFORM public.seed_default_coa(p_restaurant_id);

  FOR v_rec IN
    SELECT
      a.id AS account_id,
      a.code,
      a.name_ar,
      a.account_type,
      ROUND(COALESCE(SUM(jl.debit - jl.credit), 0), 3) AS net_dr_minus_cr
    FROM public.chart_of_accounts a
    JOIN public.journal_lines jl ON jl.account_id = a.id AND jl.restaurant_id = p_restaurant_id
    JOIN public.journal_entries je ON je.id = jl.journal_entry_id
    WHERE a.restaurant_id = p_restaurant_id
      AND a.account_type IN ('revenue', 'expense')
      AND je.status IN ('posted', 'reversed')
      AND je.posting_date BETWEEN v_start AND v_end
    GROUP BY a.id, a.code, a.name_ar, a.account_type
    HAVING ROUND(COALESCE(SUM(jl.debit - jl.credit), 0), 3) <> 0
    ORDER BY a.code ASC
  LOOP
    IF v_rec.net_dr_minus_cr < 0 THEN
      -- Credit balance (e.g. revenue): debit to close, adds to net profit
      v_lines := v_lines || jsonb_build_array(jsonb_build_object(
        'account_id', v_rec.account_id,
        'debit', ABS(v_rec.net_dr_minus_cr),
        'credit', 0,
        'memo', 'إقفال حساب ' || v_rec.code || ' — ' || v_rec.name_ar || ' لسنة ' || p_year
      ));
      v_net_profit := ROUND(v_net_profit + ABS(v_rec.net_dr_minus_cr), 3);
    ELSE
      -- Debit balance (e.g. expense / COGS / sales returns): credit to close, subtracts from net profit
      v_lines := v_lines || jsonb_build_array(jsonb_build_object(
        'account_id', v_rec.account_id,
        'debit', 0,
        'credit', v_rec.net_dr_minus_cr,
        'memo', 'إقفال حساب ' || v_rec.code || ' — ' || v_rec.name_ar || ' لسنة ' || p_year
      ));
      v_net_profit := ROUND(v_net_profit - v_rec.net_dr_minus_cr, 3);
    END IF;
  END LOOP;

  IF jsonb_array_length(v_lines) = 0 THEN
    RETURN jsonb_build_object('ok', true, 'year', p_year, 'net_profit', 0, 'message', 'لا توجد أرصدة إيرادات أو مصروفات مفتوحة لهذه السنة');
  END IF;

  IF v_net_profit > 0 THEN
    v_lines := v_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'RETAINED_EARNINGS', 'debit', 0, 'credit', v_net_profit,
      'memo', 'ترحيل صافي ربح سنة ' || p_year || ' إلى الأرباح المحتجزة (3200)'
    ));
  ELSIF v_net_profit < 0 THEN
    v_lines := v_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'RETAINED_EARNINGS', 'debit', ABS(v_net_profit), 'credit', 0,
      'memo', 'ترحيل صافي خسارة سنة ' || p_year || ' إلى الأرباح المحتجزة (3200)'
    ));
  END IF;

  v_je_res := public.post_journal_entry(
    p_restaurant_id, v_end, 'closing',
    'قيد الإقفال السنوي وترحيل الأرباح المحتجزة لسنة ' || p_year,
    v_lines, 'fiscal_periods', NULL, v_idem
  );

  UPDATE public.fiscal_periods
  SET status = 'locked', closed_at = COALESCE(closed_at, now()), closed_by = COALESCE(closed_by, auth.uid())
  WHERE restaurant_id = p_restaurant_id
    AND start_date >= v_start AND end_date <= v_end;

  RETURN jsonb_build_object(
    'ok', true,
    'year', p_year,
    'net_profit_transferred', v_net_profit,
    'journal_entry_id', v_je_res->>'journal_entry_id',
    'entry_number', v_je_res->>'entry_number'
  );
END;
$$;

-- 5) Paginated Journal Entries Register (owner/manager only)
CREATE OR REPLACE FUNCTION public.get_journal_entries_paginated(
  p_restaurant_id UUID,
  p_from_date     DATE DEFAULT NULL,
  p_to_date       DATE DEFAULT NULL,
  p_entry_type    TEXT DEFAULT NULL,
  p_limit         INTEGER DEFAULT 50,
  p_offset        INTEGER DEFAULT 0
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_lim   INTEGER := GREATEST(1, LEAST(COALESCE(p_limit, 50), 200));
  v_off   INTEGER := GREATEST(0, COALESCE(p_offset, 0));
  v_total INTEGER := 0;
  v_rows  JSONB := '[]'::jsonb;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: دفتر اليومية مقتصر على المالك أو المدير فقط';
  END IF;

  SELECT COUNT(*)::INTEGER INTO v_total
  FROM public.journal_entries je
  WHERE je.restaurant_id = p_restaurant_id
    AND (p_from_date IS NULL OR je.posting_date >= p_from_date)
    AND (p_to_date IS NULL OR je.posting_date <= p_to_date)
    AND (p_entry_type IS NULL OR je.entry_type = p_entry_type);

  WITH paged AS (
    SELECT je.id, je.entry_number, je.posting_date, je.entry_type, je.status,
           je.description, je.reference_table, je.reference_id,
           je.reversal_entry_id, je.reversed_entry_id, je.created_at
    FROM public.journal_entries je
    WHERE je.restaurant_id = p_restaurant_id
      AND (p_from_date IS NULL OR je.posting_date >= p_from_date)
      AND (p_to_date IS NULL OR je.posting_date <= p_to_date)
      AND (p_entry_type IS NULL OR je.entry_type = p_entry_type)
    ORDER BY je.posting_date DESC, je.created_at DESC
    LIMIT v_lim OFFSET v_off
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'id', p.id,
    'entry_number', p.entry_number,
    'posting_date', p.posting_date,
    'entry_type', p.entry_type,
    'status', p.status,
    'description', p.description,
    'reference_table', p.reference_table,
    'reversal_entry_id', p.reversal_entry_id,
    'reversed_entry_id', p.reversed_entry_id,
    'total_debit', (SELECT COALESCE(SUM(jl.debit), 0) FROM public.journal_lines jl WHERE jl.journal_entry_id = p.id),
    'lines', (
      SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'line_no', jl.line_no,
        'account_code', a.code,
        'account_name', a.name_ar,
        'debit', jl.debit,
        'credit', jl.credit,
        'memo', jl.memo
      ) ORDER BY jl.line_no), '[]'::jsonb)
      FROM public.journal_lines jl
      JOIN public.chart_of_accounts a ON a.id = jl.account_id
      WHERE jl.journal_entry_id = p.id
    )
  )), '[]'::jsonb)
  INTO v_rows
  FROM paged p;

  RETURN jsonb_build_object(
    'ok', true,
    'total_count', v_total,
    'limit', v_lim,
    'offset', v_off,
    'entries', v_rows
  );
END;
$$;

REVOKE ALL ON FUNCTION public.seed_libyan_bank_accounts(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.seed_libyan_bank_accounts(UUID) TO authenticated;

REVOKE ALL ON FUNCTION public.post_owner_equity_transaction(UUID, TEXT, NUMERIC, TEXT, DATE, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_owner_equity_transaction(UUID, TEXT, NUMERIC, TEXT, DATE, TEXT, TEXT) TO authenticated;

REVOKE ALL ON FUNCTION public.close_fiscal_year_to_retained_earnings(UUID, INTEGER) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.close_fiscal_year_to_retained_earnings(UUID, INTEGER) TO authenticated;

REVOKE ALL ON FUNCTION public.get_journal_entries_paginated(UUID, DATE, DATE, TEXT, INTEGER, INTEGER) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_journal_entries_paginated(UUID, DATE, DATE, TEXT, INTEGER, INTEGER) TO authenticated;


-- Upgrade existing 006/007/008 accounting & report RPCs from 2-decimal to 3-decimal LYD (NUMERIC 15,3 & ROUND 3)
DO $$
DECLARE
  v_sig TEXT;
  v_def TEXT;
BEGIN
  FOREACH v_sig IN ARRAY ARRAY[
    'public.post_opening_balances(uuid,date,numeric,numeric,jsonb,text,text)',
    'public.post_purchase_invoice(uuid,uuid,text,date,jsonb,numeric,numeric,numeric,text,text,text)',
    'public.post_purchase_return(uuid,uuid,text,date,jsonb,text,text)',
    'public.record_supplier_payment(uuid,uuid,numeric,text,date,uuid,text,text)',
    'public.post_order_sale_accounting(uuid,date,text)',
    'public.post_operating_expense(uuid,text,numeric,text,text,date,text,text)',
    'public.post_inventory_adjustment(uuid,uuid,integer,text,date,text)',
    'public.get_trial_balance(uuid,date,date)',
    'public.get_general_ledger(uuid,text,date,date)',
    'public.get_income_statement(uuid,date,date)',
    'public.get_balance_sheet(uuid,date)'
  ]
  LOOP
    BEGIN
      SELECT pg_get_functiondef(v_sig::regprocedure) INTO v_def;
      IF v_def IS NOT NULL THEN
        v_def := regexp_replace(v_def, 'numeric\(1[024],\s*2\)', 'NUMERIC(15,3)', 'gi');
        v_def := regexp_replace(v_def, ',\s*2\s*\)', ', 3)', 'g');
        EXECUTE v_def;
      END IF;
    EXCEPTION WHEN undefined_function THEN
      NULL;
    END;
  END LOOP;
END $$;

COMMIT;
