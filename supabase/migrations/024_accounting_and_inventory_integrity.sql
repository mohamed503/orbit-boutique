-- ============================================================================
-- Orbit Boutique Women ERP — Migration 024: Accounting & Inventory Integrity
-- Track: v7.0.0-adversarial-hardening | Phase 2 (v7.0.0-P2-accounting-integrity)
--
-- Part A (V7-2.1 — P0-8, P0-9):
--   1. public.set_order_status:
--      - Add 'delivery_failed' and 'failed_delivery' to the strict terminal
--        state guard to prevent double-restock / post-failure status mutation.
--      - Block direct transitions to 'delivery_failed' / 'failed_delivery' via
--        set_order_status so failed deliveries always flow through
--        record_failed_delivery_accounting (atomic restock + GL reversal).
--   2. public.post_order_sale_accounting:
--      - Block posting sales invoices for 'delivery_failed' / 'failed_delivery'
--        orders (in addition to 'cancelled').
--      - Enforce GL 2120 (CUSTOMER_DEPOSITS) integrity: require a valid,
--        posted deposit_journal_entry_id on the order before debiting 2120,
--        preventing abnormal negative/debit balances on liability account 2120.
--
-- Part B (V7-2.2 — P0-3):
--   3. public.record_failed_delivery_accounting:
--      - Support trusted internal invocation from courier_update_status via
--        transaction-local GUC app.courier_rpc_order_id scoped to p_order_id.
--      - Guard 'failed_delivery' alongside 'cancelled' and 'delivery_failed'.
--      - Rely on trg_orders_release_deposit_reservation for reserved_qty release
--        so non-deposit failed deliveries cannot decrement another order's reserve.
--   4. public.courier_update_status:
--      - Atomically wire 'delivered' -> post_order_sale_accounting (LYD 3dp,
--        Africa/Tripoli) so courier POD immediately posts GL revenue/COGS/COD.
--      - Atomically wire 'delivery_failed' -> record_failed_delivery_accounting
--        so courier failure immediately restocks inventory and reverses GL/COD
--        if the order was already posted.
--
-- Part C (V7-2.3 — P0-10, P1-7):
--   5. public.post_return_or_exchange_accounting:
--      - Add NOT COALESCE(v_ret_var.is_dynamic, false) guard before restocking
--        product_variants / inserting RETURN_RESTOCK / EXCHANGE_IN / debiting
--        INVENTORY (1200) & crediting COGS (5100), and guard v_exc_var.is_dynamic
--        on replacement COGS/INVENTORY lines so dynamic variants never corrupt
--        stock_qty or GL 1200.
--   6. public.get_daily_executive_summary:
--      - Include exchange upgrade revenue (returns.return_mode = 'exchange',
--        price_diff > 0) in today_net_sales / yesterday.net_sales.
--      - Include replacement exchange COGS (stock_movements.movement_type =
--        'EXCHANGE_OUT') in today_cogs / yesterday.cogs so exchanges do not
--        understate COGS or overstate net profit.
--      - Restrict open_cod_custody to posted COD orders
--        (sales_journal_entry_id IS NOT NULL) matching GL 1130 &
--        settle_courier_cod_accounting.
--      - Replace non-sargable (created_at AT TIME ZONE 'Africa/Tripoli')::DATE
--        predicates with index-friendly TIMESTAMPTZ range bounds.
--
-- Part D (V7-2.4 — P0-6):
--   7. public.record_zreport_close:
--      - Authoritative SECURITY DEFINER RPC to record immutable daily Z-Report
--        close snapshots into public.audit_logs (closing the RLS-blocked silent
--        failure where client direct INSERT into audit_logs was swallowed).
-- ============================================================================

BEGIN;

-- ============================================================================
-- PART A (V7-2.1): P0-8 & P0-9 — set_order_status & post_order_sale_accounting
-- ============================================================================

-- ----------------------------------------------------------------------------
-- A.1 Harden public.set_order_status (P0-8)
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


-- ----------------------------------------------------------------------------
-- A.2 Harden public.post_order_sale_accounting (P0-8, P0-9 & V7-2.2 courier hook)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.post_order_sale_accounting(
  p_order_id           UUID,
  p_posting_date       DATE DEFAULT NULL,
  p_collection_channel TEXT DEFAULT NULL -- 'cash' | 'bank' | 'cod' | 'ar'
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
  FOR v_oi IN
    SELECT oi.id, oi.variant_id, oi.quantity, oi.unit_cost_snapshot,
           COALESCE(pv.moving_avg_cost, pv.cost_price, 0) AS current_avg_cost
    FROM public.order_items oi
    LEFT JOIN public.product_variants pv ON pv.id = oi.variant_id
    WHERE oi.order_id = p_order_id
    ORDER BY oi.id
  LOOP
    IF v_oi.variant_id IS NOT NULL THEN
      -- Prefer moving_avg_cost snapshot if unit_cost_snapshot was 0 or rounded from old cost_price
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

      -- Stamp IAS 2 cost onto SALE stock_movements linked to this order & variant
      UPDATE public.stock_movements
      SET unit_cost      = v_item_cost,
          total_cost     = -v_item_cogs,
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
-- PART B (V7-2.2): P0-3 — Wire courier_update_status to Accounting RPCs
-- ============================================================================

-- ----------------------------------------------------------------------------
-- B.1 Harden public.record_failed_delivery_accounting (trusted courier hook + guard)
-- ----------------------------------------------------------------------------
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
  IF NOT (
    public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager','cashier'])
    OR current_setting('app.courier_rpc_order_id', true) = p_order_id::text
  ) THEN
    RAISE EXCEPTION 'FORBIDDEN: تسجيل فشل التوصيل يتطلب صلاحية موظف مخوّل';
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


-- ----------------------------------------------------------------------------
-- B.2 Wire public.courier_update_status to Accounting & Inventory RPCs (P0-3)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.courier_update_status(
  p_token       TEXT,
  p_order_id    UUID,
  p_action      TEXT,
  p_fail_reason TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_sess     RECORD;
  v_order    RECORD;
  v_today    DATE := (now() AT TIME ZONE 'Africa/Tripoli')::DATE;
  v_prev_sub TEXT;
  v_acct_res JSONB := NULL;
BEGIN
  SELECT * INTO v_sess
  FROM public.courier_sessions
  WHERE token = p_token AND expires_at > now();

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'جلسة المندوب غير صالحة');
  END IF;

  SELECT * INTO v_order
  FROM public.orders
  WHERE id = p_order_id
    AND courier_id = v_sess.courier_id
    AND restaurant_id = v_sess.restaurant_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'الطلب غير مسند إليك');
  END IF;

  IF p_action NOT IN ('out_for_delivery', 'delivered', 'delivery_failed') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'إجراء غير مدعوم');
  END IF;

  -- Strict State Machine
  IF v_order.status NOT IN ('assigned', 'out_for_delivery') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'لا يمكن تحديث حالة طلب منتهٍ (' || v_order.status || ')');
  END IF;

  IF v_order.status = 'out_for_delivery' AND p_action = 'out_for_delivery' THEN
    RETURN jsonb_build_object('ok', true, 'order_id', p_order_id, 'status', p_action, 'unchanged', true);
  END IF;

  IF p_action = 'out_for_delivery' THEN
    UPDATE public.orders
    SET
      status       = 'out_for_delivery',
      picked_up_at = COALESCE(picked_up_at, now()),
      updated_at   = now()
    WHERE id = p_order_id;

    UPDATE public.delivery_assignments
    SET
      status       = 'out_for_delivery',
      picked_up_at = COALESCE(picked_up_at, now())
    WHERE order_id = p_order_id
      AND courier_id = v_sess.courier_id
      AND status IN ('assigned', 'out_for_delivery');

    INSERT INTO public.order_status_events (restaurant_id, order_id, from_status, to_status, actor_role)
    VALUES (v_order.restaurant_id, p_order_id, v_order.status, 'out_for_delivery', 'courier');

    RETURN jsonb_build_object('ok', true, 'order_id', p_order_id, 'status', p_action);
  END IF;

  IF p_action = 'delivered' THEN
    UPDATE public.orders
    SET
      status         = 'delivered',
      delivered_at   = now(),
      completed_at   = now(),
      payment_status = CASE WHEN payment_status = 'cod_pending' THEN 'cod_collected' ELSE payment_status END,
      pod_note       = CASE WHEN p_fail_reason IS NOT NULL THEN p_fail_reason ELSE pod_note END,
      updated_at     = now()
    WHERE id = p_order_id;

    UPDATE public.delivery_assignments
    SET
      status        = 'delivered',
      delivered_at  = now(),
      cod_collected = cod_expected
    WHERE order_id = p_order_id
      AND courier_id = v_sess.courier_id
      AND status IN ('assigned', 'out_for_delivery');

    INSERT INTO public.order_status_events (restaurant_id, order_id, from_status, to_status, actor_role)
    VALUES (v_order.restaurant_id, p_order_id, v_order.status, 'delivered', 'courier');

    -- V7-2.2 (P0-3): Atomically post sales invoice & IAS 2 COGS/COD to General Ledger
    v_prev_sub := COALESCE(current_setting('request.jwt.claim.sub', true), '');
    PERFORM set_config('app.courier_rpc_order_id', p_order_id::text, true);
    PERFORM set_config('request.jwt.claim.sub', '', true);
    BEGIN
      v_acct_res := public.post_order_sale_accounting(p_order_id, v_today, NULL);
    EXCEPTION WHEN OTHERS THEN
      PERFORM set_config('app.courier_rpc_order_id', '', true);
      PERFORM set_config('request.jwt.claim.sub', v_prev_sub, true);
      RAISE;
    END;
    PERFORM set_config('app.courier_rpc_order_id', '', true);
    PERFORM set_config('request.jwt.claim.sub', v_prev_sub, true);

    RETURN jsonb_build_object(
      'ok', true,
      'order_id', p_order_id,
      'status', p_action,
      'accounting', v_acct_res
    );
  END IF;

  -- p_action = 'delivery_failed':
  -- V7-2.2 (P0-3): Call record_failed_delivery_accounting FIRST (while status is still assigned/out_for_delivery)
  -- so inventory is atomically restocked and any posted GL/COD entry is reversed.
  v_prev_sub := COALESCE(current_setting('request.jwt.claim.sub', true), '');
  PERFORM set_config('app.courier_rpc_order_id', p_order_id::text, true);
  PERFORM set_config('request.jwt.claim.sub', '', true);
  BEGIN
    v_acct_res := public.record_failed_delivery_accounting(
      v_order.restaurant_id,
      p_order_id,
      'none',
      v_today,
      COALESCE(NULLIF(btrim(p_fail_reason), ''), 'تعذّر التسليم — المندوب'),
      'COURIER_FAIL:' || p_order_id::text
    );
  EXCEPTION WHEN OTHERS THEN
    PERFORM set_config('app.courier_rpc_order_id', '', true);
    PERFORM set_config('request.jwt.claim.sub', v_prev_sub, true);
    RAISE;
  END;
  PERFORM set_config('app.courier_rpc_order_id', '', true);
  PERFORM set_config('request.jwt.claim.sub', v_prev_sub, true);

  UPDATE public.orders
  SET
    delivery_fail_reason = COALESCE(NULLIF(btrim(p_fail_reason), ''), 'تعذّر التسليم'),
    updated_at           = now()
  WHERE id = p_order_id;

  UPDATE public.delivery_assignments
  SET
    status        = 'delivery_failed',
    failed_reason = p_fail_reason
  WHERE order_id = p_order_id
    AND courier_id = v_sess.courier_id
    AND status IN ('assigned', 'out_for_delivery');

  INSERT INTO public.order_status_events (restaurant_id, order_id, from_status, to_status, actor_role)
  VALUES (v_order.restaurant_id, p_order_id, v_order.status, 'delivery_failed', 'courier');

  RETURN jsonb_build_object(
    'ok', true,
    'order_id', p_order_id,
    'status', p_action,
    'accounting', v_acct_res
  );
END;
$$;

REVOKE ALL ON FUNCTION public.courier_update_status(TEXT, UUID, TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.courier_update_status(TEXT, UUID, TEXT, TEXT) TO anon, authenticated;



-- ============================================================================
-- PART C (V7-2.3): P0-10 & P1-7 — Dynamic Variant Return Guard & Z-Report Fixes
-- ============================================================================

-- ----------------------------------------------------------------------------
-- C.1 Harden public.post_return_or_exchange_accounting (P0-10: is_dynamic guard)
-- ----------------------------------------------------------------------------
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
  v_existing              RECORD;
  v_oi                    RECORD;
  v_ord                   RECORD;
  v_ret_var               RECORD;
  v_exc_var               RECORD;
  v_remaining             INTEGER;
  v_order_remaining_qty   INTEGER := 0;
  v_already_reversed_disc NUMERIC(15,3) := 0;
  v_remaining_disc        NUMERIC(15,3) := 0;
  v_first_lock            UUID;
  v_second_lock           UUID;
  v_post_date             DATE;
  v_cn_number             TEXT;
  v_return_id             UUID := gen_random_uuid();
  v_gross_ret             NUMERIC(15,3) := 0;
  v_prop_disc             NUMERIC(15,3) := 0;
  v_ret_price             NUMERIC(15,3) := 0;
  v_ret_cost              NUMERIC(15,3) := 0;
  v_exc_gross             NUMERIC(15,3) := 0;
  v_exc_price             NUMERIC(15,3) := 0;
  v_exc_cost              NUMERIC(15,3) := 0;
  v_price_diff            NUMERIC(15,3) := 0;
  v_cod_adj               NUMERIC(15,3) := 0;
  v_new_qty               INTEGER;
  v_new_avg               NUMERIC(14,4);
  v_exc_new_qty           INTEGER;
  v_settle_key            TEXT;
  v_party_type            TEXT := NULL;
  v_party_id              UUID := NULL;
  v_je_lines              JSONB := '[]'::jsonb;
  v_je_res                JSONB;
  v_entry_type            TEXT;
  v_ret_unit_cost         NUMERIC(14,4);
  v_ret_is_stocked        BOOLEAN := false;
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

  -- Lock parent order to serialize concurrent partial returns/exchanges on the same order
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

  v_ret_is_stocked := (v_ret_var.id IS NOT NULL AND NOT COALESCE(v_ret_var.is_dynamic, false));

  v_post_date := COALESCE(p_posting_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);

  IF LOWER(COALESCE(p_refund_method, 'cash')) = 'bank' THEN
    v_settle_key := 'BANK';
  ELSIF LOWER(COALESCE(p_refund_method, 'cash')) = 'cod' THEN
    IF COALESCE(v_ord.cod_settled, false) IS TRUE THEN
      RAISE EXCEPTION 'COD_ALREADY_SETTLED: تمت تسوية عهدة المندوب لهذا الطلب مسبقاً؛ يرجى اختيار طريقة رد أخرى (cash أو bank أو ar)';
    END IF;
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

  -- Proportional coupon discount allocation with last-item residual cap (LYD 3dp)
  v_gross_ret := ROUND(p_qty * v_oi.unit_price, 3);
  IF COALESCE(v_ord.subtotal_amount, 0) > 0 AND COALESCE(v_ord.discount_amount, 0) > 0 THEN
    SELECT COALESCE(SUM(oi_all.quantity - COALESCE(oi_all.returned_qty, 0)), 0)
    INTO v_order_remaining_qty
    FROM public.order_items oi_all
    WHERE oi_all.order_id = v_ord.id;

    SELECT COALESCE(SUM(COALESCE((elem->>'proportional_discount')::numeric, 0)), 0)
    INTO v_already_reversed_disc
    FROM public.returns r,
         LATERAL jsonb_array_elements(COALESCE(r.items, '[]'::jsonb)) AS elem
    WHERE r.order_id = v_ord.id
      AND r.status = 'completed';

    v_remaining_disc := GREATEST(0, ROUND(v_ord.discount_amount - v_already_reversed_disc, 3));

    IF p_qty >= v_order_remaining_qty THEN
      v_prop_disc := v_remaining_disc;
    ELSE
      v_prop_disc := LEAST(
        v_remaining_disc,
        ROUND((v_gross_ret / v_ord.subtotal_amount) * v_ord.discount_amount, 3)
      );
    END IF;
  END IF;
  v_ret_price := GREATEST(0, ROUND(v_gross_ret - v_prop_disc, 3));

  v_ret_unit_cost := COALESCE(NULLIF(v_oi.unit_cost_snapshot, 0), v_ret_var.moving_avg_cost, 0);
  v_ret_cost      := ROUND(p_qty * v_ret_unit_cost, 3);

  -- V7-2.3 (P0-10): Guard NOT v_ret_var.is_dynamic so dynamic (made-to-order) variants are never restocked
  IF p_restock AND v_ret_is_stocked THEN
    v_new_qty := v_ret_var.stock_qty + p_qty;
    v_new_avg := CASE WHEN v_new_qty > 0
      THEN ROUND(((v_ret_var.stock_qty * v_ret_var.moving_avg_cost) + v_ret_cost) / v_new_qty, 4)
      ELSE v_ret_var.moving_avg_cost END;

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

    IF p_restock AND v_ret_is_stocked AND v_ret_cost > 0 THEN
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
    IF NOT COALESCE(v_exc_var.is_dynamic, false) AND v_exc_var.stock_qty < p_qty THEN
      RAISE EXCEPTION 'INSUFFICIENT_STOCK: رصيد الصنف البديل (%) غير كافٍ للاستبدال', v_exc_var.sku;
    END IF;

    v_exc_gross := ROUND(p_qty * v_exc_var.price, 3);
    -- Equal-price size/color exchange preserves original coupon discount (zero overcharge)
    IF ROUND(v_exc_var.price, 3) = ROUND(v_oi.unit_price, 3) THEN
      v_exc_price := v_ret_price;
    ELSE
      v_exc_price := v_exc_gross;
    END IF;
    v_exc_cost := ROUND(p_qty * COALESCE(NULLIF(v_exc_var.moving_avg_cost, 0), v_exc_var.cost_price, 0), 3);

    IF NOT COALESCE(v_exc_var.is_dynamic, false) THEN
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

    IF p_restock AND v_ret_is_stocked AND v_ret_cost > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(
        jsonb_build_object('system_key', 'INVENTORY', 'debit', v_ret_cost, 'credit', 0, 'memo', 'إعادة الصنف المستبدل — ' || v_cn_number),
        jsonb_build_object('system_key', 'COGS', 'debit', 0, 'credit', v_ret_cost, 'memo', 'عكس تكلفة الصنف المستبدل — ' || v_cn_number)
      );
    END IF;

    IF NOT COALESCE(v_exc_var.is_dynamic, false) AND v_exc_cost > 0 THEN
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
    (p_restock AND v_ret_is_stocked),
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

REVOKE ALL ON FUNCTION public.post_return_or_exchange_accounting(UUID, TEXT, INTEGER, BOOLEAN, UUID, TEXT, TEXT, DATE, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_return_or_exchange_accounting(UUID, TEXT, INTEGER, BOOLEAN, UUID, TEXT, TEXT, DATE, TEXT) TO authenticated, service_role;


-- ----------------------------------------------------------------------------
-- C.2 Fix public.get_daily_executive_summary (P1-7: Exchange Rev/COGS, COD, Sargable Ranges)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_daily_executive_summary(
  p_restaurant_id UUID,
  p_date          DATE DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_can_see_costs       BOOLEAN := false;
  v_target_date         DATE;
  v_prev_date           DATE;
  v_day_start           TIMESTAMPTZ;
  v_day_end             TIMESTAMPTZ;
  v_prev_start          TIMESTAMPTZ;
  v_prev_end            TIMESTAMPTZ;

  v_today_orders        INTEGER := 0;
  v_today_net_sales     NUMERIC(15,3) := 0;
  v_today_exc_rev       NUMERIC(15,3) := 0;
  v_today_expenses      NUMERIC(15,3) := 0;
  v_today_cogs          NUMERIC(15,3) := 0;
  v_today_exc_cogs      NUMERIC(15,3) := 0;
  v_today_net_profit    NUMERIC(15,3) := 0;

  v_prev_orders         INTEGER := 0;
  v_prev_net_sales      NUMERIC(15,3) := 0;
  v_prev_exc_rev        NUMERIC(15,3) := 0;
  v_prev_expenses       NUMERIC(15,3) := 0;
  v_prev_cogs           NUMERIC(15,3) := 0;
  v_prev_exc_cogs       NUMERIC(15,3) := 0;
  v_prev_net_profit     NUMERIC(15,3) := 0;

  v_open_cod_custody    NUMERIC(15,3) := 0;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager', 'cashier']) THEN
    RAISE EXCEPTION 'UNAUTHORIZED_STAFF: صلاحية غير كافية لعرض ملخص إغلاق اليوم';
  END IF;

  v_can_see_costs := public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']);
  v_target_date   := COALESCE(p_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_prev_date     := v_target_date - 1;

  -- V7-2.3 (P1-7): Sargable Africa/Tripoli day boundaries (enables B-tree index range scans)
  v_day_start  := (v_target_date::TIMESTAMP AT TIME ZONE 'Africa/Tripoli');
  v_day_end    := ((v_target_date + 1)::TIMESTAMP AT TIME ZONE 'Africa/Tripoli');
  v_prev_start := (v_prev_date::TIMESTAMP AT TIME ZONE 'Africa/Tripoli');
  v_prev_end   := v_day_start;

  -- Today's orders count & net sales
  SELECT
    COUNT(*)::INTEGER,
    ROUND(COALESCE(SUM(GREATEST(0, COALESCE(total_amount, 0) - COALESCE(returned_amount, 0))), 0), 3)
  INTO v_today_orders, v_today_net_sales
  FROM public.orders
  WHERE restaurant_id = p_restaurant_id
    AND created_at >= v_day_start
    AND created_at <  v_day_end
    AND status NOT IN ('cancelled', 'failed_delivery', 'delivery_failed');

  -- V7-2.3 (P1-7): Add positive exchange upgrade revenue (price_diff > 0) for today
  SELECT ROUND(COALESCE(SUM(GREATEST(0, COALESCE((elem->>'price_diff')::NUMERIC, 0))), 0), 3)
  INTO v_today_exc_rev
  FROM public.returns r,
       LATERAL jsonb_array_elements(COALESCE(r.items, '[]'::jsonb)) AS elem
  WHERE r.restaurant_id = p_restaurant_id
    AND r.status = 'completed'
    AND r.return_mode = 'exchange'
    AND r.created_at >= v_day_start
    AND r.created_at <  v_day_end;

  v_today_net_sales := ROUND(v_today_net_sales + v_today_exc_rev, 3);

  -- Yesterday's orders count & net sales
  SELECT
    COUNT(*)::INTEGER,
    ROUND(COALESCE(SUM(GREATEST(0, COALESCE(total_amount, 0) - COALESCE(returned_amount, 0))), 0), 3)
  INTO v_prev_orders, v_prev_net_sales
  FROM public.orders
  WHERE restaurant_id = p_restaurant_id
    AND created_at >= v_prev_start
    AND created_at <  v_prev_end
    AND status NOT IN ('cancelled', 'failed_delivery', 'delivery_failed');

  -- V7-2.3 (P1-7): Add positive exchange upgrade revenue (price_diff > 0) for yesterday
  SELECT ROUND(COALESCE(SUM(GREATEST(0, COALESCE((elem->>'price_diff')::NUMERIC, 0))), 0), 3)
  INTO v_prev_exc_rev
  FROM public.returns r,
       LATERAL jsonb_array_elements(COALESCE(r.items, '[]'::jsonb)) AS elem
  WHERE r.restaurant_id = p_restaurant_id
    AND r.status = 'completed'
    AND r.return_mode = 'exchange'
    AND r.created_at >= v_prev_start
    AND r.created_at <  v_prev_end;

  v_prev_net_sales := ROUND(v_prev_net_sales + v_prev_exc_rev, 3);

  -- Today's & yesterday's operating expenses
  SELECT ROUND(COALESCE(SUM(amount), 0), 3)
  INTO v_today_expenses
  FROM public.operating_expenses
  WHERE restaurant_id = p_restaurant_id
    AND expense_date = v_target_date;

  SELECT ROUND(COALESCE(SUM(amount), 0), 3)
  INTO v_prev_expenses
  FROM public.operating_expenses
  WHERE restaurant_id = p_restaurant_id
    AND expense_date = v_prev_date;

  -- Today's & yesterday's COGS (owner/manager only), including EXCHANGE_OUT replacement COGS
  IF v_can_see_costs THEN
    SELECT ROUND(COALESCE(SUM(
      GREATEST(0, COALESCE(oi.quantity, 0) - COALESCE(oi.returned_qty, 0))
      * COALESCE(oi.unit_cost_snapshot, 0)
    ), 0), 3)
    INTO v_today_cogs
    FROM public.order_items oi
    JOIN public.orders o ON o.id = oi.order_id
    WHERE o.restaurant_id = p_restaurant_id
      AND o.created_at >= v_day_start
      AND o.created_at <  v_day_end
      AND o.status NOT IN ('cancelled', 'failed_delivery', 'delivery_failed');

    SELECT ROUND(COALESCE(SUM(ABS(COALESCE(sm.total_cost, 0))), 0), 3)
    INTO v_today_exc_cogs
    FROM public.stock_movements sm
    WHERE sm.restaurant_id = p_restaurant_id
      AND sm.movement_type = 'EXCHANGE_OUT'
      AND sm.created_at >= v_day_start
      AND sm.created_at <  v_day_end;

    v_today_cogs := ROUND(v_today_cogs + v_today_exc_cogs, 3);

    SELECT ROUND(COALESCE(SUM(
      GREATEST(0, COALESCE(oi.quantity, 0) - COALESCE(oi.returned_qty, 0))
      * COALESCE(oi.unit_cost_snapshot, 0)
    ), 0), 3)
    INTO v_prev_cogs
    FROM public.order_items oi
    JOIN public.orders o ON o.id = oi.order_id
    WHERE o.restaurant_id = p_restaurant_id
      AND o.created_at >= v_prev_start
      AND o.created_at <  v_prev_end
      AND o.status NOT IN ('cancelled', 'failed_delivery', 'delivery_failed');

    SELECT ROUND(COALESCE(SUM(ABS(COALESCE(sm.total_cost, 0))), 0), 3)
    INTO v_prev_exc_cogs
    FROM public.stock_movements sm
    WHERE sm.restaurant_id = p_restaurant_id
      AND sm.movement_type = 'EXCHANGE_OUT'
      AND sm.created_at >= v_prev_start
      AND sm.created_at <  v_prev_end;

    v_prev_cogs := ROUND(v_prev_cogs + v_prev_exc_cogs, 3);

    v_today_net_profit := ROUND(v_today_net_sales - v_today_cogs - v_today_expenses, 3);
    v_prev_net_profit  := ROUND(v_prev_net_sales - v_prev_cogs - v_prev_expenses, 3);
  END IF;

  -- V7-2.3 (P1-7): Open courier COD custody strictly for posted COD orders (matches GL 1130 & settle_courier_cod_accounting)
  SELECT ROUND(COALESCE(SUM(GREATEST(0, ROUND(
    COALESCE(subtotal_amount, 0)
    + COALESCE(delivery_fee, 0)
    - COALESCE(discount_amount, 0)
    - COALESCE(deposit_paid, 0)
    + COALESCE(cod_receivable_adjustment, 0),
    3
  ))), 0), 3)
  INTO v_open_cod_custody
  FROM public.orders
  WHERE restaurant_id = p_restaurant_id
    AND payment_method = 'cod'
    AND sales_journal_entry_id IS NOT NULL
    AND COALESCE(cod_settled, false) = false
    AND COALESCE(payment_status, '') <> 'paid'
    AND status NOT IN ('cancelled', 'failed_delivery', 'delivery_failed');

  RETURN jsonb_build_object(
    'ok', true,
    'timezone', 'Africa/Tripoli',
    'report_date', v_target_date,
    'previous_date', v_prev_date,
    'today_orders_count', v_today_orders,
    'today_net_sales', v_today_net_sales,
    'today_expenses', v_today_expenses,
    'today_cogs', CASE WHEN v_can_see_costs THEN v_today_cogs ELSE NULL END,
    'today_net_profit', CASE WHEN v_can_see_costs THEN v_today_net_profit ELSE NULL END,
    'open_cod_custody', v_open_cod_custody,
    'yesterday', jsonb_build_object(
      'orders_count', v_prev_orders,
      'net_sales', v_prev_net_sales,
      'expenses', v_prev_expenses,
      'cogs', CASE WHEN v_can_see_costs THEN v_prev_cogs ELSE NULL END,
      'net_profit', CASE WHEN v_can_see_costs THEN v_prev_net_profit ELSE NULL END
    ),
    'deltas', jsonb_build_object(
      'orders_count', v_today_orders - v_prev_orders,
      'net_sales', ROUND(v_today_net_sales - v_prev_net_sales, 3),
      'expenses', ROUND(v_today_expenses - v_prev_expenses, 3),
      'cogs', CASE WHEN v_can_see_costs THEN ROUND(v_today_cogs - v_prev_cogs, 3) ELSE NULL END,
      'net_profit', CASE WHEN v_can_see_costs THEN ROUND(v_today_net_profit - v_prev_net_profit, 3) ELSE NULL END
    )
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_daily_executive_summary(UUID, DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_daily_executive_summary(UUID, DATE) TO authenticated, service_role;



-- ============================================================================
-- PART D (V7-2.4): P0-6 — Authoritative Z-Report Close Audit RPC
-- ============================================================================

CREATE OR REPLACE FUNCTION public.record_zreport_close(
  p_restaurant_id UUID,
  p_report_date   DATE DEFAULT NULL,
  p_note          TEXT DEFAULT ''
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_date    DATE := COALESCE(p_report_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_summary JSONB;
  v_reason  TEXT;
  v_log_id  UUID;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager', 'cashier']) THEN
    RAISE EXCEPTION 'UNAUTHORIZED_STAFF: صلاحية غير كافية لتوثيق إغلاق اليوم (Z-Report)';
  END IF;

  -- Compute authoritative server-side Z-Report snapshot (LYD 3dp, Africa/Tripoli, role-aware)
  v_summary := public.get_daily_executive_summary(p_restaurant_id, v_date);

  v_reason := 'إغلاق يوم ' || v_date::TEXT || ' (طرابلس) — طلبات: '
    || COALESCE(v_summary->>'today_orders_count', '0')
    || ' · صافي المبيعات ' || COALESCE(v_summary->>'today_net_sales', '0.000') || ' د.ل'
    || ' · المصاريف ' || COALESCE(v_summary->>'today_expenses', '0.000') || ' د.ل'
    || ' · عهدة COD ' || COALESCE(v_summary->>'open_cod_custody', '0.000') || ' د.ل'
    || COALESCE(' — ' || NULLIF(btrim(p_note), ''), '');

  INSERT INTO public.audit_logs (
    restaurant_id,
    actor_user_id,
    entity_table,
    entity_id,
    action,
    new_data,
    reason
  )
  VALUES (
    p_restaurant_id,
    (select auth.uid()),
    'daily_sales_summary',
    NULL,
    'INSERT',
    jsonb_build_object(
      'event', 'Z_REPORT_CLOSE',
      'report_date', v_date,
      'timezone', 'Africa/Tripoli',
      'summary', v_summary,
      'note', COALESCE(NULLIF(btrim(p_note), ''), '')
    ),
    v_reason
  )
  RETURNING id INTO v_log_id;

  RETURN jsonb_build_object(
    'ok', true,
    'audit_log_id', v_log_id,
    'report_date', v_date,
    'reason', v_reason,
    'summary', v_summary
  );
END;
$$;

REVOKE ALL ON FUNCTION public.record_zreport_close(UUID, DATE, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_zreport_close(UUID, DATE, TEXT) TO authenticated, service_role;

COMMIT;
