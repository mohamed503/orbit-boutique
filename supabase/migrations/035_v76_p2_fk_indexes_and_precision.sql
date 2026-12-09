-- ============================================================================
-- Migration 035: v7.6.0 Phase 4 (P2) — FK Indexes, Cancel Sync & Precision
-- Fixes:
--   AUD-09 (DB): Sync delivery_assignments.status = 'cancelled' and
--                order_items.returned_qty = quantity on cancellation in
--                set_order_status (plus allow 'cancelled' in status CHECK).
--   AUD-11 (P2): Add btree indexes for all 23 unindexed foreign keys in public.
--   AUD-12 (P2): Fix multi-line same-variant stock_movements.total_cost
--                stamping in post_order_sale_accounting
--                (-(ROUND(ABS(qty_delta) * v_item_cost, 3))).
--   AUD-14 (P2): Restrict resolve_my_restaurant_role to owner or active staff,
--                and revoke SELECT (reserved_qty) on public.product_variants
--                from authenticated.
--   AUD-15 (P2): Round unit_cost to 4dp in post_purchase_invoice pre-subtotal
--                query to match the line processing loop exactly.
-- ============================================================================

BEGIN;

-- ============================================================================
-- PART A: AUD-09 (DB) — Sync delivery_assignments & order_items on cancel
-- ============================================================================
ALTER TABLE public.delivery_assignments
  DROP CONSTRAINT IF EXISTS delivery_assignments_status_check;

ALTER TABLE public.delivery_assignments
  ADD CONSTRAINT delivery_assignments_status_check
  CHECK (status IN ('assigned', 'out_for_delivery', 'delivered', 'delivery_failed', 'reassigned', 'cancelled'));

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

  -- V7-2.1 (P0-8): Strict Terminal State Guard (prevents double-cancel / double-restock after failed delivery)
  IF v_order.status IN ('delivered', 'completed', 'cancelled', 'delivery_failed', 'failed_delivery') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'لا يمكن تعديل طلب منتهٍ أو ملغى أو فشل توصيله (' || v_order.status || ')');
  END IF;

  -- V7-2.1 (P0-8): Failed deliveries must go through record_failed_delivery_accounting for atomic restock + GL reversal
  IF p_status IN ('delivery_failed', 'failed_delivery') THEN
    RETURN jsonb_build_object(
      'ok', false,
      'error', 'لا يمكن تسجيل فشل التوصيل عبر set_order_status مباشرة — يرجى استخدام record_failed_delivery_accounting لإرجاع المخزون وعكس القيد'
    );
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

    -- AUD-09 (DB): Mark cancelled order_items as returned & cancel active courier assignments
    UPDATE public.order_items
    SET returned_qty = quantity
    WHERE order_id = p_order_id
      AND COALESCE(returned_qty, 0) < quantity;

    UPDATE public.delivery_assignments
    SET status        = 'cancelled',
        failed_reason = COALESCE(NULLIF(btrim(COALESCE(p_cancel_reason, '')), ''), failed_reason)
    WHERE order_id = p_order_id
      AND status IN ('assigned', 'out_for_delivery');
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

REVOKE ALL ON FUNCTION public.set_order_status(UUID, TEXT, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_order_status(UUID, TEXT, TEXT, TEXT) TO authenticated;

-- ============================================================================
-- PART B: AUD-11 — Add indexes for all 23 unindexed foreign keys in public
-- ============================================================================
CREATE INDEX IF NOT EXISTS idx_orders_cod_settlement_id
  ON public.orders (cod_settlement_id);
CREATE INDEX IF NOT EXISTS idx_orders_courier_id
  ON public.orders (courier_id);
CREATE INDEX IF NOT EXISTS idx_orders_delivery_zone_id
  ON public.orders (delivery_zone_id);
CREATE INDEX IF NOT EXISTS idx_orders_deposit_journal_entry_id
  ON public.orders (deposit_journal_entry_id);
CREATE INDEX IF NOT EXISTS idx_orders_sales_journal_entry_id
  ON public.orders (sales_journal_entry_id);
CREATE INDEX IF NOT EXISTS idx_orders_shift_id
  ON public.orders (shift_id);
CREATE INDEX IF NOT EXISTS idx_order_items_variant_id
  ON public.order_items (variant_id);
CREATE INDEX IF NOT EXISTS idx_courier_settlements_journal_entry_id
  ON public.courier_settlements (journal_entry_id);
CREATE INDEX IF NOT EXISTS idx_operating_expenses_journal_entry_id
  ON public.operating_expenses (journal_entry_id);
CREATE INDEX IF NOT EXISTS idx_loyalty_ledger_order_id
  ON public.loyalty_ledger (order_id);
CREATE INDEX IF NOT EXISTS idx_products_category_id
  ON public.products (category_id);
CREATE INDEX IF NOT EXISTS idx_products_restaurant_id
  ON public.products (restaurant_id);
CREATE INDEX IF NOT EXISTS idx_shipments_courier_id
  ON public.shipments (courier_id);
CREATE INDEX IF NOT EXISTS idx_returns_journal_entry_id
  ON public.returns (journal_entry_id);
CREATE INDEX IF NOT EXISTS idx_ptav_product_id
  ON public.product_template_attribute_values (product_id);
CREATE INDEX IF NOT EXISTS idx_stock_movements_ref_order_id
  ON public.stock_movements (ref_order_id);
CREATE INDEX IF NOT EXISTS idx_chart_of_accounts_parent_id
  ON public.chart_of_accounts (parent_id);
CREATE INDEX IF NOT EXISTS idx_journal_entries_reversal_entry_id
  ON public.journal_entries (reversal_entry_id);
CREATE INDEX IF NOT EXISTS idx_journal_entries_reversed_entry_id
  ON public.journal_entries (reversed_entry_id);
CREATE INDEX IF NOT EXISTS idx_purchase_invoices_journal_entry_id
  ON public.purchase_invoices (journal_entry_id);
CREATE INDEX IF NOT EXISTS idx_purchase_invoices_original_invoice_id
  ON public.purchase_invoices (original_invoice_id);
CREATE INDEX IF NOT EXISTS idx_supplier_payments_purchase_invoice_id
  ON public.supplier_payments (purchase_invoice_id);
CREATE INDEX IF NOT EXISTS idx_inventory_adjustments_journal_entry_id
  ON public.inventory_adjustments (journal_entry_id);

-- ============================================================================
-- PART C: AUD-12 — Per-row total_cost stamping in post_order_sale_accounting
-- ============================================================================
CREATE OR REPLACE FUNCTION public.post_order_sale_accounting(
  p_order_id           UUID,
  p_posting_date       DATE DEFAULT NULL,
  p_collection_channel TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ord         RECORD;
  v_oi          RECORD;
  v_post_date   DATE;
  v_inv_number  TEXT;
  v_channel     TEXT;
  v_debit_key   TEXT;
  v_net_due     NUMERIC(15,3);
  v_item_cost   NUMERIC(12,4);
  v_item_cogs   NUMERIC(15,3);
  v_total_cogs  NUMERIC(15,3) := 0;
  v_je_lines    JSONB := '[]'::jsonb;
  v_je_res      JSONB;
  v_party_type  TEXT := NULL;
  v_party_id    UUID := NULL;
BEGIN
  SELECT * INTO v_ord
  FROM public.orders
  WHERE id = p_order_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ORDER_NOT_FOUND: الطلب غير موجود';
  END IF;

  IF NOT (
    public.has_restaurant_role(v_ord.restaurant_id, ARRAY['owner', 'manager', 'cashier'])
    OR current_setting('app.courier_rpc_order_id', true) = p_order_id::text
  ) THEN
    RAISE EXCEPTION 'FORBIDDEN: ترحيل فواتير المبيعات يتطلب صلاحية موظف مخوّل';
  END IF;

  -- Idempotent replay if already posted
  IF v_ord.sales_journal_entry_id IS NOT NULL THEN
    RETURN jsonb_build_object(
      'ok', true,
      'idempotent_replay', true,
      'order_id', v_ord.id,
      'invoice_number', v_ord.invoice_number,
      'journal_entry_id', v_ord.sales_journal_entry_id
    );
  END IF;

  -- V7-2.1 (P0-8): Block posting sales accounting for cancelled or failed-delivery orders
  IF v_ord.status = 'cancelled' THEN
    RAISE EXCEPTION 'CANNOT_POST_CANCELLED_ORDER: لا يمكن ترحيل فاتورة لطلب ملغى';
  END IF;

  IF v_ord.status IN ('delivery_failed', 'failed_delivery') THEN
    RAISE EXCEPTION 'CANNOT_POST_FAILED_DELIVERY_ORDER: لا يمكن ترحيل فاتورة لطلب فشل توصيله (%)', v_ord.status;
  END IF;

  -- V7-2.1 (P0-9): Require valid posted deposit_journal_entry_id before debiting GL 2120 (CUSTOMER_DEPOSITS)
  IF COALESCE(v_ord.deposit_paid, 0) < 0 THEN
    RAISE EXCEPTION 'INVALID_DEPOSIT_AMOUNT: قيمة العربون لا يمكن أن تكون سالبة (%)', v_ord.deposit_paid;
  END IF;

  IF COALESCE(v_ord.deposit_paid, 0) > 0 THEN
    IF v_ord.deposit_journal_entry_id IS NULL THEN
      RAISE EXCEPTION 'UNPOSTED_DEPOSIT_ERROR: لا يمكن تسوية عربون (% د.ل) من حساب 2120 بدون قيد عربون مرحّل (deposit_journal_entry_id) — يرجى تسجيل العربون عبر record_customer_deposit_accounting أولاً', ROUND(v_ord.deposit_paid, 3);
    END IF;

    IF NOT EXISTS (
      SELECT 1
      FROM public.journal_entries je
      WHERE je.id = v_ord.deposit_journal_entry_id
        AND je.restaurant_id = v_ord.restaurant_id
        AND je.status = 'posted'
    ) THEN
      RAISE EXCEPTION 'INVALID_DEPOSIT_JOURNAL_ENTRY: قيد العربون المرتبط بالطلب غير مرحّل أو غير صالح (%)', v_ord.deposit_journal_entry_id;
    END IF;
  END IF;

  v_post_date := COALESCE(p_posting_date, v_ord.service_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);

  -- Resolve collection channel
  v_channel := LOWER(COALESCE(NULLIF(btrim(p_collection_channel), ''), v_ord.payment_method, 'cod'));
  IF v_channel IN ('cash', 'pos_cash') THEN
    v_debit_key := 'CASH';
  ELSIF v_channel IN ('bank', 'card', 'transfer', 'lypay', 'sadad', 'moamalat') THEN
    v_debit_key := 'BANK';
  ELSIF v_channel IN ('ar', 'credit') THEN
    v_debit_key := 'AR_CUSTOMERS';
  ELSE
    v_debit_key := 'COD_RECEIVABLE';
    IF v_ord.courier_id IS NOT NULL THEN
      v_party_type := 'courier';
      v_party_id   := v_ord.courier_id;
    END IF;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.chart_of_accounts WHERE restaurant_id = v_ord.restaurant_id LIMIT 1) THEN
    RAISE EXCEPTION 'COA_NOT_INITIALIZED: يرجى تهيئة دليل الحسابات أولاً بصلاحية المالك أو المدير';
  END IF;

  -- Calculate net receivable/collected = subtotal + delivery - discount - deposit
  v_net_due := ROUND(
    COALESCE(v_ord.subtotal_amount, 0)
    + COALESCE(v_ord.delivery_fee, 0)
    - COALESCE(v_ord.discount_amount, 0)
    - COALESCE(v_ord.deposit_paid, 0),
    3
  );

  IF v_net_due < 0 THEN
    RAISE EXCEPTION 'INVALID_ORDER_AMOUNTS: صافي المستحق على الطلب سالب (%)', v_net_due;
  END IF;

  v_inv_number := public.next_accounting_number(
    v_ord.restaurant_id, 'INV', EXTRACT(YEAR FROM v_post_date)::INTEGER
  );

  -- Revenue & Collection lines
  IF v_net_due > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', v_debit_key,
      'debit', v_net_due,
      'credit', 0,
      'party_type', v_party_type,
      'party_id', v_party_id,
      'memo', 'تحصيل/استحقاق فاتورة مبيعات ' || v_inv_number
    ));
  END IF;

  IF COALESCE(v_ord.deposit_paid, 0) > 0 AND v_ord.deposit_journal_entry_id IS NOT NULL THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'CUSTOMER_DEPOSITS',
      'debit', ROUND(v_ord.deposit_paid, 3),
      'credit', 0,
      'memo', 'تسوية عربون زبون لفاتورة ' || v_inv_number
    ));
  END IF;

  IF COALESCE(v_ord.discount_amount, 0) > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'SALES_DISCOUNTS',
      'debit', ROUND(v_ord.discount_amount, 3),
      'credit', 0,
      'memo', 'خصم مبيعات / كوبون لفاتورة ' || v_inv_number
    ));
  END IF;

  IF COALESCE(v_ord.subtotal_amount, 0) > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'SALES_REVENUE',
      'debit', 0,
      'credit', ROUND(v_ord.subtotal_amount, 3),
      'memo', 'إيراد مبيعات فاتورة ' || v_inv_number
    ));
  END IF;

  IF COALESCE(v_ord.delivery_fee, 0) > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'DELIVERY_REVENUE',
      'debit', 0,
      'credit', ROUND(v_ord.delivery_fee, 3),
      'memo', 'إيراد توصيل فاتورة ' || v_inv_number
    ));
  END IF;

  -- IAS 2 Perpetual COGS Calculation from order_items + moving_avg_cost snapshot
  -- V7.1-2.2 (P1-3): Skip COGS & stock_movements cost-stamping for is_dynamic = true variants
  FOR v_oi IN
    SELECT oi.id, oi.variant_id, oi.quantity, oi.unit_cost_snapshot,
           COALESCE(pv.moving_avg_cost, pv.cost_price, 0) AS current_avg_cost,
           COALESCE(pv.is_dynamic, false) AS is_dynamic
    FROM public.order_items oi
    LEFT JOIN public.product_variants pv ON pv.id = oi.variant_id
    WHERE oi.order_id = p_order_id
    ORDER BY oi.id
  LOOP
    IF v_oi.variant_id IS NOT NULL AND NOT v_oi.is_dynamic THEN
      v_item_cost := CASE
        WHEN COALESCE(v_oi.current_avg_cost, 0) > 0 AND COALESCE(v_oi.unit_cost_snapshot, 0) = 0
          THEN v_oi.current_avg_cost
        WHEN COALESCE(v_oi.current_avg_cost, 0) > 0 AND ABS(v_oi.current_avg_cost - v_oi.unit_cost_snapshot) < 0.001
          THEN v_oi.current_avg_cost
        ELSE COALESCE(v_oi.unit_cost_snapshot, 0)
      END;

      IF v_oi.unit_cost_snapshot IS DISTINCT FROM ROUND(v_item_cost, 3) THEN
        UPDATE public.order_items
        SET unit_cost_snapshot = ROUND(v_item_cost, 3)
        WHERE id = v_oi.id;
      END IF;

      v_item_cogs := ROUND(v_oi.quantity * v_item_cost, 3);
      v_total_cogs := v_total_cogs + v_item_cogs;

      -- AUD-12: Stamp each SALE movement row using its own ABS(qty_delta) * v_item_cost
      UPDATE public.stock_movements
      SET unit_cost      = v_item_cost,
          total_cost     = -(ROUND(ABS(qty_delta) * v_item_cost, 3)),
          avg_cost_after = v_item_cost,
          ref_table      = 'orders',
          ref_id         = p_order_id
      WHERE ref_order_id = p_order_id
        AND variant_id   = v_oi.variant_id
        AND movement_type = 'SALE'
        AND total_cost   = 0;
    END IF;
  END LOOP;

  IF v_total_cogs > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(
      jsonb_build_object(
        'system_key', 'COGS', 'debit', v_total_cogs, 'credit', 0,
        'memo', 'تكلفة البضاعة المباعة (IAS 2) — ' || v_inv_number
      ),
      jsonb_build_object(
        'system_key', 'INVENTORY', 'debit', 0, 'credit', v_total_cogs,
        'memo', 'صرف مخزون مباع (IAS 2) — ' || v_inv_number
      )
    );
  END IF;

  -- Post balanced double-entry journal entry
  v_je_res := public.post_journal_entry(
    v_ord.restaurant_id,
    v_post_date,
    'sale',
    'فاتورة مبيعات رقم ' || v_inv_number || ' — طلب #' || v_ord.display_number,
    v_je_lines,
    'orders',
    v_ord.id,
    'SALE:' || v_ord.id::TEXT
  );

  -- Lock invoice_number & sales_journal_entry_id onto order
  UPDATE public.orders
  SET invoice_number         = v_inv_number,
      sales_journal_entry_id = (v_je_res->>'journal_entry_id')::UUID,
      payment_status         = CASE
                                 WHEN v_debit_key IN ('CASH', 'BANK') THEN 'paid'
                                 ELSE payment_status
                               END
  WHERE id = v_ord.id;

  RETURN jsonb_build_object(
    'ok', true,
    'order_id', v_ord.id,
    'invoice_number', v_inv_number,
    'journal_entry_id', (v_je_res->>'journal_entry_id')::UUID,
    'entry_number', v_je_res->>'entry_number',
    'revenue_subtotal', v_ord.subtotal_amount,
    'delivery_fee', v_ord.delivery_fee,
    'discount_amount', v_ord.discount_amount,
    'net_due', v_net_due,
    'cogs_total', v_total_cogs,
    'debit_account', v_debit_key
  );
END;
$$;

REVOKE ALL ON FUNCTION public.post_order_sale_accounting(UUID, DATE, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_order_sale_accounting(UUID, DATE, TEXT) TO authenticated;

-- ============================================================================
-- PART D: AUD-14 — Restrict resolve_my_restaurant_role & revoke reserved_qty
-- ============================================================================
CREATE OR REPLACE FUNCTION public.resolve_my_restaurant_role(p_target_ref TEXT DEFAULT NULL)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid        UUID := auth.uid();
  v_ref        TEXT := btrim(COALESCE(p_target_ref, ''));
  v_rest       public.restaurants%ROWTYPE;
  v_is_owner   BOOLEAN := false;
  v_is_staff   BOOLEAN := false;
BEGIN
  IF v_uid IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'is_owner', false);
  END IF;

  IF v_ref ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    SELECT *
      INTO v_rest
      FROM public.restaurants
     WHERE id = v_ref::uuid
     LIMIT 1;
  ELSIF v_ref <> '' THEN
    SELECT *
      INTO v_rest
      FROM public.restaurants
     WHERE lower(slug) = lower(v_ref)
     LIMIT 1;
  END IF;

  IF v_rest.id IS NULL AND v_ref = '' THEN
    SELECT *
      INTO v_rest
      FROM public.restaurants
     WHERE owner_id = v_uid
     ORDER BY created_at ASC
     LIMIT 1;
  END IF;

  IF v_rest.id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'is_owner', false);
  END IF;

  v_is_owner := (v_rest.owner_id = v_uid);
  IF NOT v_is_owner THEN
    SELECT EXISTS (
      SELECT 1
      FROM public.restaurant_staff s
      WHERE s.restaurant_id = v_rest.id
        AND s.user_id = v_uid
        AND s.is_active = true
    ) INTO v_is_staff;
  END IF;

  -- AUD-14: Deny unrelated authenticated callers (prevent cross-tenant metadata enumeration)
  IF NOT v_is_owner AND NOT v_is_staff THEN
    RETURN jsonb_build_object('ok', false, 'is_owner', false);
  END IF;

  RETURN jsonb_build_object(
    'ok', true,
    'restaurant_id', v_rest.id,
    'restaurant_name', v_rest.name,
    'store_slug', v_rest.slug,
    'is_active', v_rest.is_active,
    'is_owner', v_is_owner
  );
END;
$$;

REVOKE ALL ON FUNCTION public.resolve_my_restaurant_role(TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.resolve_my_restaurant_role(TEXT) TO authenticated;

-- AUD-14: Revoke SELECT on product_variants.reserved_qty from authenticated
REVOKE SELECT ON public.product_variants FROM authenticated;
GRANT SELECT (
  id, product_id, restaurant_id, sku, size, color, color_hex, price,
  stock_qty, is_active, sort_order, created_at, updated_at, barcode,
  combination_indices, price_extra, image_url, reorder_level, is_dynamic
) ON public.product_variants TO authenticated;

-- ============================================================================
-- PART E: AUD-15 — Align 4dp unit_cost rounding in post_purchase_invoice
-- ============================================================================
CREATE OR REPLACE FUNCTION public.post_purchase_invoice(
  p_restaurant_id       UUID,
  p_supplier_id         UUID,
  p_invoice_date        DATE,
  p_payment_method      TEXT,
  p_lines               JSONB,
  p_freight_cost        NUMERIC DEFAULT 0,
  p_discount_amount     NUMERIC DEFAULT 0,
  p_paid_now            NUMERIC DEFAULT 0,
  p_supplier_invoice_no TEXT DEFAULT '',
  p_due_date            DATE DEFAULT NULL,
  p_notes               TEXT DEFAULT '',
  p_idempotency_key     TEXT DEFAULT NULL,
  p_currency_code       TEXT DEFAULT 'LYD',
  p_exchange_rate       NUMERIC DEFAULT 1
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_existing        RECORD;
  v_sup             RECORD;
  v_inv_id          UUID := gen_random_uuid();
  v_inv_number      TEXT;
  v_currency        TEXT := UPPER(COALESCE(NULLIF(btrim(p_currency_code), ''), 'LYD'));
  v_fx_rate         NUMERIC(12,6);
  v_foreign_freight NUMERIC(15,3) := ROUND(COALESCE(p_freight_cost, 0), 3);
  v_foreign_disc    NUMERIC(15,3) := ROUND(COALESCE(p_discount_amount, 0), 3);
  v_foreign_sub     NUMERIC(15,3) := 0;
  v_foreign_total   NUMERIC(15,3) := 0;
  v_freight         NUMERIC(15,3) := 0;
  v_discount        NUMERIC(15,3) := 0;
  v_subtotal        NUMERIC(15,3) := 0;
  v_total_amount    NUMERIC(15,3) := 0;
  v_paid_amount     NUMERIC(15,3) := 0;
  v_balance_due     NUMERIC(15,3) := 0;
  v_net_adj         NUMERIC(15,3) := 0;
  v_alloc_running   NUMERIC(15,3) := 0;
  v_line_count      INTEGER := 0;
  v_line_idx        INTEGER := 0;
  v_rec             RECORD;
  v_var             RECORD;
  v_line_base       NUMERIC(15,3);
  v_line_adj        NUMERIC(15,3);
  v_line_cap_total  NUMERIC(15,3);
  v_unit_cost_lyd   NUMERIC(12,4);
  v_eff_unit_cost   NUMERIC(12,4);
  v_alloc_freight_u NUMERIC(12,4);
  v_new_qty         INTEGER;
  v_new_avg         NUMERIC(12,4);
  v_je_lines        JSONB := '[]'::jsonb;
  v_je_res          JSONB;
  v_fx_note         TEXT := '';
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: ترحيل فواتير المشتريات يتطلب صلاحية المالك أو المدير';
  END IF;

  IF v_currency NOT IN ('LYD', 'USD', 'EUR', 'TRY') THEN
    RAISE EXCEPTION 'INVALID_CURRENCY: العملة المدعومة هي LYD أو USD أو EUR أو TRY فقط';
  END IF;

  IF v_currency = 'LYD' THEN
    v_fx_rate := 1.000000;
  ELSE
    v_fx_rate := ROUND(COALESCE(p_exchange_rate, 0), 6);
    IF v_fx_rate <= 0 THEN
      RAISE EXCEPTION 'INVALID_EXCHANGE_RATE: سعر الصرف يجب أن يكون أكبر من صفر للعملة %', v_currency;
    END IF;
    v_fx_note := ' [' || v_currency || ' @ ' || v_fx_rate::TEXT || ']';
  END IF;

  IF p_payment_method NOT IN ('credit', 'cash', 'bank') THEN
    RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: طريقة الدفع يجب أن تكون credit أو cash أو bank';
  END IF;

  IF v_foreign_freight < 0 OR v_foreign_disc < 0 OR COALESCE(p_paid_now, 0) < 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: لا يمكن إدخال مبالغ سالبة في فاتورة الشراء';
  END IF;

  IF p_lines IS NULL OR jsonb_typeof(p_lines) <> 'array' OR jsonb_array_length(p_lines) < 1 THEN
    RAISE EXCEPTION 'EMPTY_PURCHASE_LINES: يجب أن تحتوي فاتورة الشراء على صنف واحد على الأقل';
  END IF;

  -- Idempotency check
  IF p_idempotency_key IS NOT NULL THEN
    SELECT id, invoice_number, journal_entry_id, total_amount, balance_due, currency_code, exchange_rate, foreign_total
    INTO v_existing
    FROM public.purchase_invoices
    WHERE restaurant_id = p_restaurant_id
      AND idempotency_key = p_idempotency_key
    LIMIT 1;

    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'purchase_invoice_id', v_existing.id,
        'invoice_number', v_existing.invoice_number,
        'journal_entry_id', v_existing.journal_entry_id,
        'currency_code', v_existing.currency_code,
        'exchange_rate', v_existing.exchange_rate,
        'foreign_total', v_existing.foreign_total,
        'total_amount', v_existing.total_amount,
        'balance_due', v_existing.balance_due
      );
    END IF;
  END IF;

  -- Validate supplier belongs to tenant and is active
  SELECT id, name, payment_terms_days, is_active
  INTO v_sup
  FROM public.suppliers
  WHERE id = p_supplier_id AND restaurant_id = p_restaurant_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'SUPPLIER_NOT_FOUND: المورد غير موجود في هذا المتجر';
  END IF;
  IF NOT v_sup.is_active THEN
    RAISE EXCEPTION 'SUPPLIER_INACTIVE: المورد (%) غير نشط', v_sup.name;
  END IF;

  -- AUD-15: Pre-validate lines using ROUND(unit_cost, 4) to match loop calculation exactly
  SELECT
    COUNT(*),
    COALESCE(SUM(ROUND((elem->>'qty')::INTEGER * ROUND((elem->>'unit_cost')::NUMERIC, 4), 3)), 0),
    COALESCE(SUM(ROUND((elem->>'qty')::INTEGER * ROUND((elem->>'unit_cost')::NUMERIC, 4) * v_fx_rate, 3)), 0)
  INTO v_line_count, v_foreign_sub, v_subtotal
  FROM jsonb_array_elements(p_lines) AS elem;

  IF v_foreign_sub <= 0 OR v_subtotal <= 0 THEN
    RAISE EXCEPTION 'INVALID_SUBTOTAL: إجمالي أصناف الفاتورة يجب أن يكون أكبر من صفر';
  END IF;
  IF v_foreign_disc > v_foreign_sub THEN
    RAISE EXCEPTION 'INVALID_DISCOUNT: الخصم (%) أكبر من إجمالي الأصناف (%)', v_foreign_disc, v_foreign_sub;
  END IF;

  v_foreign_total := ROUND(v_foreign_sub - v_foreign_disc + v_foreign_freight, 3);
  v_freight       := ROUND(v_foreign_freight * v_fx_rate, 3);
  v_discount      := ROUND(v_foreign_disc * v_fx_rate, 3);
  v_total_amount  := ROUND(v_subtotal - v_discount + v_freight, 3);

  IF v_total_amount <= 0 THEN
    RAISE EXCEPTION 'INVALID_TOTAL: صافي فاتورة الشراء يجب أن يكون أكبر من صفر';
  END IF;

  -- Determine paid_amount & balance_due (in LYD functional currency)
  IF p_payment_method IN ('cash', 'bank') THEN
    v_paid_amount := v_total_amount;
    v_balance_due := 0;
  ELSE
    v_paid_amount := ROUND(COALESCE(p_paid_now, 0), 3);
    IF v_paid_amount > v_total_amount THEN
      RAISE EXCEPTION 'OVERPAYMENT_NOT_ALLOWED: الدفعة المقدمة (%) تتجاوز إجمالي الفاتورة (%)', v_paid_amount, v_total_amount;
    END IF;
    v_balance_due := ROUND(v_total_amount - v_paid_amount, 3);
  END IF;

  -- Ensure COA seeded & generate invoice number
  PERFORM public.seed_default_coa(p_restaurant_id);
  v_inv_number := public.next_accounting_number(
    p_restaurant_id, 'PUR', EXTRACT(YEAR FROM p_invoice_date)::INTEGER
  );

  -- Build balanced double-entry journal lines (IAS 2: DR Inventory = total LYD capitalized cost)
  v_je_lines := jsonb_build_array(jsonb_build_object(
    'system_key', 'INVENTORY',
    'debit', v_total_amount,
    'credit', 0,
    'memo', 'إدخال مشتريات للمخزون (IAS 2) — ' || v_inv_number || v_fx_note
  ));

  IF p_payment_method = 'cash' THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'CASH', 'debit', 0, 'credit', v_total_amount,
      'party_type', 'supplier', 'party_id', p_supplier_id,
      'memo', 'سداد نقدي لفاتورة شراء — ' || v_sup.name || v_fx_note
    ));
  ELSIF p_payment_method = 'bank' THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'BANK', 'debit', 0, 'credit', v_total_amount,
      'party_type', 'supplier', 'party_id', p_supplier_id,
      'memo', 'تحويل مصرفي لفاتورة شراء — ' || v_sup.name || v_fx_note
    ));
  ELSE
    IF v_paid_amount > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
        'system_key', 'CASH', 'debit', 0, 'credit', v_paid_amount,
        'party_type', 'supplier', 'party_id', p_supplier_id,
        'memo', 'دفعة نقدية مقدمة للمورد — ' || v_sup.name
      ));
    END IF;
    IF v_balance_due > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
        'system_key', 'AP_SUPPLIERS', 'debit', 0, 'credit', v_balance_due,
        'party_type', 'supplier', 'party_id', p_supplier_id,
        'memo', 'استحقاق ذمة مورد — ' || v_sup.name || v_fx_note
      ));
    END IF;
  END IF;

  -- Post journal entry first (validates open fiscal period & strict 0.000 balance)
  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    p_invoice_date,
    'purchase',
    'فاتورة شراء رقم ' || v_inv_number || ' — المورد: ' || v_sup.name || v_fx_note,
    v_je_lines,
    'purchase_invoices',
    v_inv_id,
    CASE WHEN p_idempotency_key IS NOT NULL THEN 'JE:' || p_idempotency_key ELSE NULL END
  );

  -- Insert invoice header with FX metadata
  INSERT INTO public.purchase_invoices (
    id, restaurant_id, invoice_number, invoice_type, supplier_id,
    supplier_invoice_no, invoice_date, due_date, status, payment_method,
    currency_code, exchange_rate, foreign_total,
    subtotal, freight_cost, discount_amount, total_amount, paid_amount, balance_due,
    journal_entry_id, idempotency_key, notes
  )
  VALUES (
    v_inv_id, p_restaurant_id, v_inv_number, 'purchase', p_supplier_id,
    COALESCE(btrim(p_supplier_invoice_no), ''), p_invoice_date,
    COALESCE(p_due_date, p_invoice_date + v_sup.payment_terms_days),
    'posted', p_payment_method,
    v_currency, v_fx_rate, v_foreign_total,
    v_subtotal, v_freight, v_discount, v_total_amount, v_paid_amount, v_balance_due,
    (v_je_res->>'journal_entry_id')::UUID, p_idempotency_key, COALESCE(btrim(p_notes), '')
  );

  -- Net LYD adjustment to allocate proportionally (freight - discount) per IAS 2.11
  v_net_adj := ROUND(v_freight - v_discount, 3);

  -- Process lines in deterministic variant_id order (prevents deadlocks)
  FOR v_rec IN
    SELECT
      (elem->>'variant_id')::UUID AS variant_id,
      (elem->>'qty')::INTEGER AS qty,
      ROUND((elem->>'unit_cost')::NUMERIC, 4) AS unit_cost_fx
    FROM jsonb_array_elements(p_lines) AS elem
    ORDER BY (elem->>'variant_id')::UUID
  LOOP
    v_line_idx := v_line_idx + 1;

    IF v_rec.variant_id IS NULL OR v_rec.qty IS NULL OR v_rec.qty <= 0 OR v_rec.unit_cost_fx IS NULL OR v_rec.unit_cost_fx < 0 THEN
      RAISE EXCEPTION 'INVALID_PURCHASE_LINE: سطر فاتورة شراء غير صالح في السطر %', v_line_idx;
    END IF;

    SELECT id, stock_qty, moving_avg_cost, cost_price, is_dynamic
    INTO v_var
    FROM public.product_variants
    WHERE id = v_rec.variant_id AND restaurant_id = p_restaurant_id
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'VARIANT_NOT_FOUND: الصنف/المتغير (%) غير موجود في هذا المتجر', v_rec.variant_id;
    END IF;

    -- AUD-14 (v7.5): Reject dynamic/non-stocked variants in purchase invoices
    IF COALESCE(v_var.is_dynamic, false) THEN
      RAISE EXCEPTION 'DYNAMIC_VARIANT_NOT_STOCKED: لا يمكن إدخال فاتورة شراء لصنف ديناميكي بدون مخزون (%)', v_rec.variant_id;
    END IF;

    v_unit_cost_lyd := ROUND(v_rec.unit_cost_fx * v_fx_rate, 4);
    v_line_base     := ROUND(v_rec.qty * v_rec.unit_cost_fx * v_fx_rate, 3);

    -- Allocate (freight - discount) proportionally; assign rounding remainder to final line
    IF v_line_idx = v_line_count THEN
      v_line_adj := ROUND(v_net_adj - v_alloc_running, 3);
    ELSE
      v_line_adj := ROUND(v_net_adj * (v_line_base / v_subtotal), 3);
      v_alloc_running := v_alloc_running + v_line_adj;
    END IF;

    v_line_cap_total  := ROUND(v_line_base + v_line_adj, 3);
    IF v_line_cap_total < 0 THEN
      RAISE EXCEPTION 'INVALID_ALLOCATION: التكلفة المرسملة للسطر % أصبحت سالبة', v_line_idx;
    END IF;

    v_eff_unit_cost   := ROUND(v_line_cap_total / v_rec.qty, 4);
    v_alloc_freight_u := ROUND(v_line_adj / v_rec.qty, 4);

    -- IAS 2 Moving Weighted Average Cost Formula (in LYD)
    v_new_qty := v_var.stock_qty + v_rec.qty;
    v_new_avg := ROUND(((v_var.stock_qty * v_var.moving_avg_cost) + v_line_cap_total) / v_new_qty, 4);

    UPDATE public.product_variants
    SET stock_qty       = v_new_qty,
        moving_avg_cost = v_new_avg,
        cost_price      = ROUND(v_new_avg, 3),
        updated_at      = now()
    WHERE id = v_var.id;

    INSERT INTO public.purchase_invoice_lines (
      restaurant_id, purchase_invoice_id, line_no, variant_id, qty,
      unit_cost, allocated_freight, effective_unit_cost, line_total,
      avg_cost_before, avg_cost_after
    )
    VALUES (
      p_restaurant_id, v_inv_id, v_line_idx, v_var.id, v_rec.qty,
      v_unit_cost_lyd, v_alloc_freight_u, v_eff_unit_cost, v_line_cap_total,
      v_var.moving_avg_cost, v_new_avg
    );

    INSERT INTO public.stock_movements (
      restaurant_id, variant_id, movement_type, qty_delta, balance_after,
      unit_cost, total_cost, avg_cost_after, ref_table, ref_id, note
    )
    VALUES (
      p_restaurant_id, v_var.id, 'PURCHASE_IN', v_rec.qty, v_new_qty,
      v_eff_unit_cost, v_line_cap_total, v_new_avg,
      'purchase_invoices', v_inv_id,
      'فاتورة شراء ' || v_inv_number || ' — ' || v_sup.name || v_fx_note
    );
  END LOOP;

  INSERT INTO public.audit_logs (
    restaurant_id, entity_table, entity_id, action, new_data, reason
  )
  VALUES (
    p_restaurant_id, 'purchase_invoices', v_inv_id, 'INSERT',
    jsonb_build_object(
      'invoice_number', v_inv_number,
      'supplier_id', p_supplier_id,
      'currency_code', v_currency,
      'exchange_rate', v_fx_rate,
      'foreign_total', v_foreign_total,
      'total_amount', v_total_amount,
      'balance_due', v_balance_due,
      'journal_entry_id', v_je_res->>'journal_entry_id'
    ),
    'ترحيل فاتورة مشتريات (IAS 2)' || v_fx_note
  );

  RETURN jsonb_build_object(
    'ok', true,
    'purchase_invoice_id', v_inv_id,
    'invoice_number', v_inv_number,
    'journal_entry_id', (v_je_res->>'journal_entry_id')::UUID,
    'entry_number', v_je_res->>'entry_number',
    'currency_code', v_currency,
    'exchange_rate', v_fx_rate,
    'foreign_total', v_foreign_total,
    'subtotal', v_subtotal,
    'freight_cost', v_freight,
    'discount_amount', v_discount,
    'total_amount', v_total_amount,
    'paid_amount', v_paid_amount,
    'balance_due', v_balance_due
  );
END;
$$;

REVOKE ALL ON FUNCTION public.post_purchase_invoice(UUID, UUID, DATE, TEXT, JSONB, NUMERIC, NUMERIC, NUMERIC, TEXT, DATE, TEXT, TEXT, TEXT, NUMERIC) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_purchase_invoice(UUID, UUID, DATE, TEXT, JSONB, NUMERIC, NUMERIC, NUMERIC, TEXT, DATE, TEXT, TEXT, TEXT, NUMERIC) TO authenticated;

COMMIT;
