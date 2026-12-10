-- ============================================================================
-- Migration 056: v8.5.0 Phase 1 (P0) — IAS 2 Costing, Exact Reconciliation,
--                Cost Immutability Guard & IAS 7 Cash Flow Statement
-- ============================================================================
-- Idempotent migration (safe to run multiple times).
-- Fixes:
--   AUD-01 (P0): Fix reserved_qty double-counting in get_reconciliation_report
--                and value unposted order items at historical unit_cost_snapshot.
--   AUD-02 (P0): Recalculate moving_avg_cost on pending-order cancellation in
--                set_order_status using order_items.unit_cost_snapshot so a
--                purchase price change while an order is pending never distorts
--                inventory valuation or COGS.
--   AUD-11 (P2): Harden guard_variant_stock_direct_write to also block direct
--                cost_price mutations by anon/authenticated.
--   AUD-06 (P1): Add IAS 7 get_cash_flow_statement RPC (Operating / Investing /
--                Financing) with exact 0.000 opening-to-closing cash proof.
-- ============================================================================

-- 1. Widen order_items.unit_cost_snapshot to NUMERIC(18,6) to match moving_avg_cost
DROP VIEW IF EXISTS public.v_ai_order_items;

ALTER TABLE public.order_items
  ALTER COLUMN unit_cost_snapshot TYPE NUMERIC(18,6);

CREATE OR REPLACE VIEW public.v_ai_order_items AS
SELECT
  oi.id,
  oi.restaurant_id,
  oi.order_id,
  o.service_date,
  o.invoice_number,
  o.status AS order_status,
  o.payment_status,
  oi.dish_id AS product_id,
  oi.variant_id,
  oi.sku,
  oi.dish_name AS product_name,
  oi.category_name,
  oi.variant_label,
  oi.quantity,
  oi.returned_qty,
  (oi.quantity - COALESCE(oi.returned_qty, 0)) AS net_qty,
  oi.unit_price,
  oi.addons_total,
  oi.line_total,
  oi.unit_cost_snapshot,
  oi.created_at
FROM public.order_items oi
JOIN public.orders o
  ON o.id = oi.order_id
 AND o.restaurant_id = oi.restaurant_id
WHERE oi.restaurant_id = NULLIF(current_setting('app.ai_restaurant_id', true), '')::uuid;

REVOKE ALL ON public.v_ai_order_items FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.v_ai_order_items TO service_role;

-- 2. AUD-11: Harden guard_variant_stock_direct_write to include cost_price
CREATE OR REPLACE FUNCTION public.guard_variant_stock_direct_write()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
  IF current_user IN ('anon', 'authenticated') THEN
    IF TG_OP = 'DELETE' THEN
      IF COALESCE(OLD.stock_qty, 0) <> 0 OR COALESCE(OLD.reserved_qty, 0) <> 0 THEN
        RAISE EXCEPTION 'DIRECT_VARIANT_DELETE_FORBIDDEN: لا يمكن حذف صنف لديه مخزون أو حجز مباشر — استخدم safe_delete_or_archive_variant';
      END IF;
      RETURN OLD;
    END IF;

    IF TG_OP = 'UPDATE' THEN
      IF NEW.stock_qty          IS DISTINCT FROM OLD.stock_qty
         OR NEW.moving_avg_cost IS DISTINCT FROM OLD.moving_avg_cost
         OR NEW.cost_price      IS DISTINCT FROM OLD.cost_price
         OR NEW.reserved_qty    IS DISTINCT FROM OLD.reserved_qty
      THEN
        RAISE EXCEPTION 'DIRECT_VARIANT_STOCK_UPDATE_FORBIDDEN: لا يمكن تعديل المخزون أو التكلفة مباشرة — استخدم التسويات أو فواتير المشتريات المعتمدة';
      END IF;
    END IF;
  END IF;

  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END;
$$;

-- 3. AUD-02: Recalculate moving_avg_cost on unposted-order cancellation in set_order_status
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
  v_var         RECORD;
  v_new_bal     INTEGER;
  v_new_mac     NUMERIC(18,6);
  v_restock_val NUMERIC(18,6);
  v_unit_snap   NUMERIC(18,6);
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

  -- Strict Terminal State Guard
  IF v_order.status IN ('delivered', 'completed', 'cancelled', 'delivery_failed', 'failed_delivery') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'لا يمكن تعديل طلب منتهٍ أو ملغى أو فشل توصيله (' || v_order.status || ')');
  END IF;

  -- Failed deliveries must go through record_failed_delivery_accounting
  IF p_status IN ('delivery_failed', 'failed_delivery') THEN
    RETURN jsonb_build_object(
      'ok', false,
      'error', 'لا يمكن تسجيل فشل التوصيل عبر set_order_status مباشرة — يرجى استخدام record_failed_delivery_accounting لإرجاع المخزون وعكس القيد'
    );
  END IF;

  IF v_order.status = p_status THEN
    RETURN jsonb_build_object('ok', true, 'id', p_order_id, 'status', p_status, 'unchanged', true);
  END IF;

  -- Guard: if sales accounting entry is already posted, cannot silently cancel
  IF p_status = 'cancelled' AND v_order.sales_journal_entry_id IS NOT NULL THEN
    RETURN jsonb_build_object(
      'ok', false,
      'error', 'الطلب مرحّل محاسبياً بالفعل — يرجى استخدام شاشة المرتجعات أو عكس القيد المحاسبي بدلاً من الإلغاء المباشر'
    );
  END IF;

  -- Block cancelling an unposted order that still holds an unrefunded customer deposit
  IF p_status = 'cancelled' AND COALESCE(v_order.deposit_paid, 0) > 0 THEN
    RETURN jsonb_build_object(
      'ok', false,
      'error', 'UNREFUNDED_DEPOSIT: الطلب يحتوي على عربون مدفوع (' || ROUND(v_order.deposit_paid, 3)::text || ' د.ل) — يرجى رد العربون محاسبياً أولاً قبل الإلغاء'
    );
  END IF;

  -- Atomic product_variants stock restoration + IAS 2 weighted moving_avg_cost re-blending
  IF p_status = 'cancelled' THEN
    FOR v_item IN
      SELECT
        oi.variant_id,
        SUM(GREATEST(0, oi.quantity - COALESCE(oi.returned_qty, 0)))::int AS restock_qty,
        SUM(GREATEST(0, oi.quantity - COALESCE(oi.returned_qty, 0)) * COALESCE(oi.unit_cost_snapshot, 0))::NUMERIC(18,6) AS snap_total
      FROM public.order_items oi
      WHERE oi.order_id = p_order_id
        AND oi.variant_id IS NOT NULL
      GROUP BY oi.variant_id
      HAVING SUM(GREATEST(0, oi.quantity - COALESCE(oi.returned_qty, 0))) > 0
      ORDER BY oi.variant_id ASC
    LOOP
      SELECT id, stock_qty, moving_avg_cost, is_dynamic
      INTO v_var
      FROM public.product_variants
      WHERE id = v_item.variant_id
        AND restaurant_id = v_order.restaurant_id
        AND is_dynamic = false
      FOR UPDATE;

      IF FOUND THEN
        v_new_bal := COALESCE(v_var.stock_qty, 0) + v_item.restock_qty;
        IF v_item.snap_total > 0 THEN
          v_restock_val := v_item.snap_total;
        ELSE
          v_restock_val := v_item.restock_qty * COALESCE(v_var.moving_avg_cost, 0);
        END IF;

        IF v_new_bal > 0 THEN
          v_new_mac := ROUND(
            ((COALESCE(v_var.stock_qty, 0) * COALESCE(v_var.moving_avg_cost, 0)) + v_restock_val) / v_new_bal,
            6
          );
        ELSE
          v_new_mac := COALESCE(v_var.moving_avg_cost, 0);
        END IF;

        v_unit_snap := ROUND(v_restock_val / GREATEST(v_item.restock_qty, 1), 6);

        UPDATE public.product_variants
        SET stock_qty       = v_new_bal,
            moving_avg_cost = v_new_mac,
            cost_price      = ROUND(v_new_mac, 3),
            updated_at      = now()
        WHERE id = v_var.id;

        INSERT INTO public.stock_movements (
          restaurant_id, variant_id, movement_type, qty_delta, balance_after,
          unit_cost, total_cost, ref_order_id, note
        )
        VALUES (
          v_order.restaurant_id,
          v_item.variant_id,
          'RETURN_RESTOCK',
          v_item.restock_qty,
          v_new_bal,
          ROUND(v_unit_snap, 4),
          ROUND(v_restock_val, 3),
          p_order_id,
          'إرجاع مخزون — إلغاء طلب' || COALESCE(': ' || NULLIF(btrim(p_cancel_reason), ''), '')
        );
      END IF;
    END LOOP;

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

-- 4. AUD-01: Patched get_reconciliation_report (removes reserved_qty double-counting)
CREATE OR REPLACE FUNCTION public.get_reconciliation_report(p_restaurant_id uuid, p_as_of_date date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_today          DATE := (now() AT TIME ZONE 'Africa/Tripoli')::DATE;
  v_as_of          DATE := COALESCE(p_as_of_date, v_today);

  -- Core GL balances
  v_tb_debit       NUMERIC(15,3) := 0;
  v_tb_credit      NUMERIC(15,3) := 0;
  v_tb_var         NUMERIC(15,3) := 0;

  v_bs             JSONB;
  v_bs_assets      NUMERIC(15,3) := 0;
  v_bs_liab_eq     NUMERIC(15,3) := 0;
  v_bs_var         NUMERIC(15,3) := 0;

  v_gl_cash        NUMERIC(15,3) := 0;
  v_gl_drawer      NUMERIC(15,3) := 0;
  v_gl_bank        NUMERIC(15,3) := 0;
  v_gl_clearing    NUMERIC(15,3) := 0;
  v_gl_all_tr      NUMERIC(15,3) := 0;
  v_treasuries     JSONB         := '[]'::jsonb;

  -- Subledger 3: Inventory (1200)
  v_gl_inv         NUMERIC(15,3) := 0;
  v_sub_inv        NUMERIC(15,3) := 0;
  v_inv_var        NUMERIC(15,3) := 0;

  -- Subledger 4: COD Receivable (1130)
  v_gl_cod         NUMERIC(15,3) := 0;
  v_sub_cod        NUMERIC(15,3) := 0;
  v_cod_var        NUMERIC(15,3) := 0;
  v_courier_rows   JSONB         := '[]'::jsonb;

  -- Subledger 5: Customers AR (1140)
  v_gl_ar          NUMERIC(15,3) := 0;
  v_sub_ar         NUMERIC(15,3) := 0;
  v_ar_var         NUMERIC(15,3) := 0;

  -- Subledger 6: Suppliers AP (2110)
  v_gl_ap          NUMERIC(15,3) := 0;
  v_sub_ap         NUMERIC(15,3) := 0;
  v_ap_var         NUMERIC(15,3) := 0;

  -- Subledger 7: Supplier Advances (1150)
  v_gl_sadv        NUMERIC(15,3) := 0;
  v_sub_sadv       NUMERIC(15,3) := 0;
  v_sadv_var       NUMERIC(15,3) := 0;

  -- Subledger 8: Customer Deposits (2120)
  v_gl_dep         NUMERIC(15,3) := 0;
  v_sub_dep        NUMERIC(15,3) := 0;
  v_dep_var        NUMERIC(15,3) := 0;

  -- Subledger 9: Customer Wallets (2125)
  v_gl_wlt         NUMERIC(15,3) := 0;
  v_sub_wlt        NUMERIC(15,3) := 0;
  v_wlt_var        NUMERIC(15,3) := 0;

  -- Subledger 10: Accrued Expenses (2130)
  v_gl_accr        NUMERIC(15,3) := 0;
  v_sub_accr_opex  NUMERIC(15,3) := 0;
  v_open_accr_gl   NUMERIC(15,3) := 0;
  v_sub_accr       NUMERIC(15,3) := 0;
  v_accr_var       NUMERIC(15,3) := 0;

  -- Subledger 11: Courier Payable (2140)
  v_gl_cpay        NUMERIC(15,3) := 0;
  v_sub_cpay       NUMERIC(15,3) := 0;
  v_cpay_var       NUMERIC(15,3) := 0;

  -- Subledger 12: Fixed Assets / PPE (1510..1530 & 1590)
  v_gl_ppe_cost    NUMERIC(15,3) := 0;
  v_gl_ppe_accum   NUMERIC(15,3) := 0;
  v_sub_ppe_cost   NUMERIC(15,3) := 0;
  v_sub_ppe_accum  NUMERIC(15,3) := 0;
  v_ppe_cost_var   NUMERIC(15,3) := 0;
  v_ppe_accum_var  NUMERIC(15,3) := 0;
  v_ppe_ok         BOOLEAN       := false;

  -- Summary
  v_unreconciled   TEXT[]        := ARRAY[]::TEXT[];
  v_checks_total   INTEGER       := 12;
  v_checks_passed  INTEGER       := 0;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تقرير المطابقة مقتصر على المالك أو المدير فقط';
  END IF;

  -- 1. Single-pass GL totals up to v_as_of
  SELECT
    COALESCE(SUM(jl.debit), 0)::NUMERIC(15,3),
    COALESCE(SUM(jl.credit), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.code = '1110' THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.code = '1111' THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.code LIKE '112%' AND a.code <> '1129' THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.code = '1129' OR a.system_key = 'PAYMENT_CLEARING' THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.system_key = 'INVENTORY'          THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.system_key = 'COD_RECEIVABLE'     THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.system_key = 'AR_CUSTOMERS'       THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.system_key = 'AP_SUPPLIERS'       THEN jl.credit - jl.debit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.system_key = 'SUPPLIER_ADVANCES'  THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.system_key = 'CUSTOMER_DEPOSITS'  THEN jl.credit - jl.debit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.system_key = 'CUSTOMER_WALLETS'   THEN jl.credit - jl.debit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.system_key = 'ACCRUED_EXPENSES'   THEN jl.credit - jl.debit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.system_key = 'ACCRUED_EXPENSES' AND je.entry_type = 'opening' THEN jl.credit - jl.debit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.system_key = 'COURIER_PAYABLE'    THEN jl.credit - jl.debit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.system_key IN ('PPE_FURNITURE','PPE_EQUIPMENT','PPE_IT_POS') THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.system_key = 'ACCUM_DEPRECIATION' THEN jl.credit - jl.debit ELSE 0 END), 0)::NUMERIC(15,3)
  INTO
    v_tb_debit, v_tb_credit,
    v_gl_cash, v_gl_drawer, v_gl_bank, v_gl_clearing,
    v_gl_inv, v_gl_cod, v_gl_ar, v_gl_ap,
    v_gl_sadv, v_gl_dep, v_gl_wlt,
    v_gl_accr, v_open_accr_gl, v_gl_cpay,
    v_gl_ppe_cost, v_gl_ppe_accum
  FROM public.journal_lines jl
  JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE jl.restaurant_id = p_restaurant_id
    AND je.status IN ('posted', 'reversed')
    AND je.posting_date <= v_as_of;

  v_tb_var := ROUND(v_tb_debit - v_tb_credit, 3);

  -- Dynamic Treasuries Breakdown
  WITH tr AS (
    SELECT
      t.id AS treasury_id,
      t.code,
      t.name_ar,
      t.treasury_type,
      coa.code AS gl_code,
      COALESCE(SUM(jl.debit - jl.credit), 0)::NUMERIC(15,3) AS gl_balance
    FROM public.treasuries t
    JOIN public.chart_of_accounts coa ON coa.id = t.gl_account_id
    LEFT JOIN public.journal_lines jl
      ON jl.account_id = t.gl_account_id
     AND jl.restaurant_id = p_restaurant_id
    LEFT JOIN public.journal_entries je
      ON je.id = jl.journal_entry_id
     AND je.status IN ('posted', 'reversed')
     AND je.posting_date <= v_as_of
    WHERE t.restaurant_id = p_restaurant_id
      AND t.is_active = true
    GROUP BY t.id, t.code, t.name_ar, t.treasury_type, coa.code
    ORDER BY coa.code ASC, t.code ASC
  )
  SELECT
    COALESCE(jsonb_agg(to_jsonb(tr)), '[]'::jsonb),
    COALESCE(SUM(gl_balance), 0)::NUMERIC(15,3)
  INTO v_treasuries, v_gl_all_tr
  FROM tr;

  -- 2. Balance Sheet Equation Check
  v_bs         := public.get_balance_sheet(p_restaurant_id, v_as_of);
  v_bs_assets  := COALESCE((v_bs->>'total_assets')::NUMERIC, 0);
  v_bs_liab_eq := COALESCE((v_bs->>'total_liabilities_and_equity')::NUMERIC, 0);
  v_bs_var     := ROUND(v_bs_assets - v_bs_liab_eq, 3);

  -- 3. Inventory Subledger (IAS 2 — Exact 0.000)
  -- v8.5.0 AUD-01: Remove reserved_qty double-counting (deposited unposted orders are already
  -- included in unposted order_items) and value unposted items at their historical unit_cost_snapshot
  -- so open pending orders stay reconciled 0.000 with GL 1200 even across purchase price changes.
  SELECT COALESCE(SUM(
    ROUND(COALESCE(pv.stock_qty, 0) * pv.moving_avg_cost, 3)
    + COALESCE((
        SELECT SUM(ROUND(
          GREATEST(0, oi.quantity - COALESCE(oi.returned_qty, 0))
          * COALESCE(NULLIF(oi.unit_cost_snapshot, 0), pv.moving_avg_cost),
          3
        ))
        FROM public.order_items oi
        JOIN public.orders o ON o.id = oi.order_id
        WHERE oi.variant_id = pv.id
          AND o.restaurant_id = p_restaurant_id
          AND o.sales_journal_entry_id IS NULL
          AND COALESCE(o.status, '') NOT IN ('cancelled', 'delivery_failed')
      ), 0)
  ), 0)::NUMERIC(15,3)
  INTO v_sub_inv
  FROM public.product_variants pv
  WHERE pv.restaurant_id = p_restaurant_id
    AND pv.is_dynamic = false;

  v_inv_var := ROUND(v_gl_inv - v_sub_inv, 3);

  -- 4. COD Receivable Subledger (1130 — Point-in-time, split-payment & legacy aware)
  WITH open_cod_orders AS (
    SELECT
      o.id,
      o.courier_id,
      CASE
        WHEN EXISTS (SELECT 1 FROM public.order_payments op WHERE op.order_id = o.id) THEN
          CASE
            WHEN EXISTS (
              SELECT 1 FROM public.order_payments op
              JOIN public.chart_of_accounts oa ON oa.id = op.gl_account_id
              WHERE op.order_id = o.id AND oa.system_key = 'COD_RECEIVABLE'
            ) THEN
              GREATEST(0, ROUND(
                COALESCE((
                  SELECT SUM(op.gross_amount)
                  FROM public.order_payments op
                  JOIN public.chart_of_accounts oa ON oa.id = op.gl_account_id
                  WHERE op.order_id = o.id AND oa.system_key = 'COD_RECEIVABLE'
                ), 0) + COALESCE(o.cod_receivable_adjustment, 0), 3
              ))
            ELSE 0
          END
        WHEN o.payment_method = 'cod' THEN
          GREATEST(0, ROUND(
            COALESCE(o.subtotal_amount, 0) + COALESCE(o.delivery_fee, 0)
            - COALESCE(o.discount_amount, 0) - COALESCE(o.deposit_paid, 0)
            + COALESCE(o.cod_receivable_adjustment, 0), 3
          ))
        ELSE 0
      END AS cod_amount
    FROM public.orders o
    JOIN public.journal_entries sje ON sje.id = o.sales_journal_entry_id
    LEFT JOIN public.courier_settlements cs ON cs.id = o.cod_settlement_id
    LEFT JOIN public.journal_entries csje ON csje.id = cs.journal_entry_id
    WHERE o.restaurant_id = p_restaurant_id
      AND o.sales_journal_entry_id IS NOT NULL
      AND sje.status IN ('posted', 'reversed')
      AND sje.posting_date <= v_as_of
      AND o.status NOT IN ('delivery_failed', 'failed_delivery', 'cancelled')
      AND (o.cod_settled = false OR csje.posting_date > v_as_of)
  )
  SELECT COALESCE(SUM(cod_amount), 0)::NUMERIC(15,3)
  INTO v_sub_cod
  FROM open_cod_orders
  WHERE cod_amount > 0;

  v_cod_var := ROUND(v_gl_cod - v_sub_cod, 3);

  WITH open_cod_orders AS (
    SELECT
      o.id,
      o.courier_id,
      CASE
        WHEN EXISTS (SELECT 1 FROM public.order_payments op WHERE op.order_id = o.id) THEN
          CASE
            WHEN EXISTS (
              SELECT 1 FROM public.order_payments op
              JOIN public.chart_of_accounts oa ON oa.id = op.gl_account_id
              WHERE op.order_id = o.id AND oa.system_key = 'COD_RECEIVABLE'
            ) THEN
              GREATEST(0, ROUND(
                COALESCE((
                  SELECT SUM(op.gross_amount)
                  FROM public.order_payments op
                  JOIN public.chart_of_accounts oa ON oa.id = op.gl_account_id
                  WHERE op.order_id = o.id AND oa.system_key = 'COD_RECEIVABLE'
                ), 0) + COALESCE(o.cod_receivable_adjustment, 0), 3
              ))
            ELSE 0
          END
        WHEN o.payment_method = 'cod' THEN
          GREATEST(0, ROUND(
            COALESCE(o.subtotal_amount, 0) + COALESCE(o.delivery_fee, 0)
            - COALESCE(o.discount_amount, 0) - COALESCE(o.deposit_paid, 0)
            + COALESCE(o.cod_receivable_adjustment, 0), 3
          ))
        ELSE 0
      END AS cod_amount
    FROM public.orders o
    JOIN public.journal_entries sje ON sje.id = o.sales_journal_entry_id
    LEFT JOIN public.courier_settlements cs ON cs.id = o.cod_settlement_id
    LEFT JOIN public.journal_entries csje ON csje.id = cs.journal_entry_id
    WHERE o.restaurant_id = p_restaurant_id
      AND o.sales_journal_entry_id IS NOT NULL
      AND sje.status IN ('posted', 'reversed')
      AND sje.posting_date <= v_as_of
      AND o.status NOT IN ('delivery_failed', 'failed_delivery', 'cancelled')
      AND (o.cod_settled = false OR csje.posting_date > v_as_of)
  ),
  cb AS (
    SELECT
      c.id AS courier_id,
      c.full_name AS courier_name,
      COUNT(o.id) FILTER (WHERE o.cod_amount > 0)::INTEGER AS unsettled_orders,
      COALESCE(SUM(o.cod_amount), 0)::NUMERIC(15,3) AS cod_pending
    FROM public.couriers c
    LEFT JOIN open_cod_orders o ON o.courier_id = c.id AND o.cod_amount > 0
    WHERE c.restaurant_id = p_restaurant_id
    GROUP BY c.id, c.full_name
    ORDER BY cod_pending DESC, c.full_name ASC
  )
  SELECT COALESCE(jsonb_agg(to_jsonb(cb)), '[]'::jsonb)
  INTO v_courier_rows
  FROM cb;

  -- 5. Customers AR Subledger (1140 — Point-in-time)
  SELECT COALESCE(SUM(ROUND(
    COALESCE(o.ar_balance_due, 0)
    + COALESCE((
        SELECT SUM(cp.amount)
        FROM public.customer_payments cp
        JOIN public.journal_entries cpje ON cpje.id = cp.journal_entry_id
        WHERE cp.order_id = o.id
          AND cpje.status IN ('posted', 'reversed')
          AND cpje.posting_date > v_as_of
      ), 0)
    + COALESCE((
        SELECT SUM(cwt.amount)
        FROM public.customer_wallet_transactions cwt
        JOIN public.journal_entries wje ON wje.id = cwt.journal_entry_id
        WHERE cwt.order_id = o.id
          AND cwt.tx_type = 'order_redemption'
          AND wje.status IN ('posted', 'reversed')
          AND wje.posting_date > v_as_of
      ), 0), 3
  )), 0)::NUMERIC(15,3)
  INTO v_sub_ar
  FROM public.orders o
  JOIN public.journal_entries sje ON sje.id = o.sales_journal_entry_id
  WHERE o.restaurant_id = p_restaurant_id
    AND o.sales_journal_entry_id IS NOT NULL
    AND sje.status IN ('posted', 'reversed')
    AND sje.posting_date <= v_as_of
    AND o.status NOT IN ('delivery_failed', 'failed_delivery', 'cancelled')
    AND (
      COALESCE(o.ar_balance_due, 0) > 0
      OR COALESCE(o.ar_paid_amount, 0) > 0
    );

  v_ar_var := ROUND(v_gl_ar - v_sub_ar, 3);

  -- 6. Suppliers AP Subledger (2110 — Point-in-time incl. cash_discount & advance applications)
  SELECT COALESCE(SUM(ROUND(
    pi.balance_due
    + COALESCE((
        SELECT SUM(sp.amount + COALESCE(sp.cash_discount, 0))
        FROM public.supplier_payments sp
        JOIN public.journal_entries spje ON spje.id = sp.journal_entry_id
        WHERE sp.purchase_invoice_id = pi.id
          AND spje.status IN ('posted', 'reversed')
          AND spje.posting_date > v_as_of
      ), 0)
    + COALESCE((
        SELECT SUM(saa.amount)
        FROM public.supplier_advance_applications saa
        JOIN public.journal_entries saaje ON saaje.id = saa.journal_entry_id
        WHERE saa.purchase_invoice_id = pi.id
          AND saaje.status IN ('posted', 'reversed')
          AND saaje.posting_date > v_as_of
      ), 0), 3
  )), 0)::NUMERIC(15,3)
  INTO v_sub_ap
  FROM public.purchase_invoices pi
  JOIN public.journal_entries pije ON pije.id = pi.journal_entry_id
  WHERE pi.restaurant_id = p_restaurant_id
    AND pi.invoice_type = 'purchase'
    AND pi.status = 'posted'
    AND pije.status IN ('posted', 'reversed')
    AND pije.posting_date <= v_as_of;

  v_ap_var := ROUND(v_gl_ap - v_sub_ap, 3);

  -- 7. Supplier Advances Subledger (1150 — Point-in-time)
  SELECT COALESCE(SUM(ROUND(
    sa.amount
    - COALESCE((
        SELECT SUM(saa.amount)
        FROM public.supplier_advance_applications saa
        JOIN public.journal_entries saaje ON saaje.id = saa.journal_entry_id
        WHERE saa.supplier_advance_id = sa.id
          AND saaje.status IN ('posted', 'reversed')
          AND saaje.posting_date <= v_as_of
      ), 0), 3
  )), 0)::NUMERIC(15,3)
  INTO v_sub_sadv
  FROM public.supplier_advances sa
  JOIN public.journal_entries saje ON saje.id = sa.journal_entry_id
  WHERE sa.restaurant_id = p_restaurant_id
    AND saje.status IN ('posted', 'reversed')
    AND saje.posting_date <= v_as_of;

  v_sadv_var := ROUND(v_gl_sadv - v_sub_sadv, 3);

  -- 8. Customer Deposits Subledger (2120 — Point-in-time)
  SELECT COALESCE(SUM(ROUND(COALESCE(o.deposit_paid, 0), 3)), 0)::NUMERIC(15,3)
  INTO v_sub_dep
  FROM public.orders o
  JOIN public.journal_entries dje ON dje.id = o.deposit_journal_entry_id
  LEFT JOIN public.journal_entries sje ON sje.id = o.sales_journal_entry_id
  WHERE o.restaurant_id = p_restaurant_id
    AND o.deposit_journal_entry_id IS NOT NULL
    AND COALESCE(o.deposit_paid, 0) > 0
    AND dje.status IN ('posted', 'reversed')
    AND dje.posting_date <= v_as_of
    AND o.status NOT IN ('cancelled', 'delivery_failed', 'failed_delivery')
    AND (o.sales_journal_entry_id IS NULL OR sje.posting_date > v_as_of);

  v_dep_var := ROUND(v_gl_dep - v_sub_dep, 3);

  -- 9. Customer Wallets Subledger (2125 — Point-in-time)
  SELECT COALESCE(SUM(cwt.signed_delta), 0)::NUMERIC(15,3)
  INTO v_sub_wlt
  FROM public.customer_wallet_transactions cwt
  JOIN public.journal_entries wje ON wje.id = cwt.journal_entry_id
  WHERE cwt.restaurant_id = p_restaurant_id
    AND wje.status IN ('posted', 'reversed')
    AND wje.posting_date <= v_as_of;

  v_wlt_var := ROUND(v_gl_wlt - v_sub_wlt, 3);

  -- 10. Accrued Expenses Subledger (2130 — Point-in-time + Opening Accruals)
  SELECT COALESCE(SUM(ROUND(
    oe.amount
    - COALESCE((
        SELECT SUM(aes.amount)
        FROM public.accrued_expense_settlements aes
        JOIN public.journal_entries aesje ON aesje.id = aes.journal_entry_id
        WHERE aes.expense_id = oe.id
          AND aesje.status IN ('posted', 'reversed')
          AND aesje.posting_date <= v_as_of
      ), 0), 3
  )), 0)::NUMERIC(15,3)
  INTO v_sub_accr_opex
  FROM public.operating_expenses oe
  JOIN public.journal_entries oeje ON oeje.id = oe.journal_entry_id
  WHERE oe.restaurant_id = p_restaurant_id
    AND oe.is_accrued = true
    AND oeje.status IN ('posted', 'reversed')
    AND oeje.posting_date <= v_as_of;

  v_sub_accr := ROUND(v_sub_accr_opex + v_open_accr_gl, 3);
  v_accr_var := ROUND(v_gl_accr - v_sub_accr, 3);

  -- 11. Courier Payable Subledger (2140 — Point-in-time)
  SELECT COALESCE(SUM(ROUND(COALESCE(o.delivery_fee, 0), 3)), 0)::NUMERIC(15,3)
  INTO v_sub_cpay
  FROM public.orders o
  JOIN public.journal_entries sje ON sje.id = o.sales_journal_entry_id
  LEFT JOIN public.courier_settlements cs ON cs.id = o.cod_settlement_id
  LEFT JOIN public.journal_entries csje ON csje.id = cs.journal_entry_id
  WHERE o.restaurant_id = p_restaurant_id
    AND o.sales_journal_entry_id IS NOT NULL
    AND sje.status IN ('posted', 'reversed')
    AND sje.posting_date <= v_as_of
    AND o.delivery_fee_mode = 'third_party_courier'
    AND COALESCE(o.delivery_fee, 0) > 0
    AND o.status NOT IN ('delivery_failed', 'failed_delivery', 'cancelled')
    AND (o.cod_settled = false OR csje.posting_date > v_as_of);

  v_cpay_var := ROUND(v_gl_cpay - v_sub_cpay, 3);

  -- 12. Fixed Assets / PPE Subledger (1510..1530 & 1590 — Point-in-time)
  SELECT
    COALESCE(SUM(fa.acquisition_cost), 0)::NUMERIC(15,3),
    COALESCE(SUM(ROUND(
      fa.accumulated_depreciation
      - COALESCE((
          SELECT SUM(fad.depreciation_amount)
          FROM public.fixed_asset_depreciations fad
          JOIN public.journal_entries fadje ON fadje.id = fad.journal_entry_id
          WHERE fad.fixed_asset_id = fa.id
            AND fadje.status IN ('posted', 'reversed')
            AND fadje.posting_date > v_as_of
        ), 0), 3
    )), 0)::NUMERIC(15,3)
  INTO v_sub_ppe_cost, v_sub_ppe_accum
  FROM public.fixed_assets fa
  LEFT JOIN public.journal_entries aje ON aje.id = fa.acquisition_journal_entry_id
  LEFT JOIN public.journal_entries dje ON dje.id = fa.disposal_journal_entry_id
  WHERE fa.restaurant_id = p_restaurant_id
    AND COALESCE(aje.posting_date, fa.acquisition_date) <= v_as_of
    AND (fa.status <> 'disposed' OR COALESCE(dje.posting_date, fa.disposal_date) > v_as_of);

  v_ppe_cost_var  := ROUND(v_gl_ppe_cost  - v_sub_ppe_cost, 3);
  v_ppe_accum_var := ROUND(v_gl_ppe_accum - v_sub_ppe_accum, 3);
  v_ppe_ok        := (v_ppe_cost_var = 0 AND v_ppe_accum_var = 0);

  -- Tally all 12 checks (strict 0.000 variance)
  IF v_tb_var = 0    THEN v_checks_passed := v_checks_passed + 1; ELSE v_unreconciled := array_append(v_unreconciled, 'trial_balance'); END IF;
  IF v_bs_var = 0    THEN v_checks_passed := v_checks_passed + 1; ELSE v_unreconciled := array_append(v_unreconciled, 'balance_sheet'); END IF;
  IF v_inv_var = 0   THEN v_checks_passed := v_checks_passed + 1; ELSE v_unreconciled := array_append(v_unreconciled, 'inventory'); END IF;
  IF v_cod_var = 0   THEN v_checks_passed := v_checks_passed + 1; ELSE v_unreconciled := array_append(v_unreconciled, 'cod'); END IF;
  IF v_ar_var = 0    THEN v_checks_passed := v_checks_passed + 1; ELSE v_unreconciled := array_append(v_unreconciled, 'customers_ar'); END IF;
  IF v_ap_var = 0    THEN v_checks_passed := v_checks_passed + 1; ELSE v_unreconciled := array_append(v_unreconciled, 'suppliers_ap'); END IF;
  IF v_sadv_var = 0  THEN v_checks_passed := v_checks_passed + 1; ELSE v_unreconciled := array_append(v_unreconciled, 'supplier_advances'); END IF;
  IF v_dep_var = 0   THEN v_checks_passed := v_checks_passed + 1; ELSE v_unreconciled := array_append(v_unreconciled, 'customer_deposits'); END IF;
  IF v_wlt_var = 0   THEN v_checks_passed := v_checks_passed + 1; ELSE v_unreconciled := array_append(v_unreconciled, 'customer_wallets'); END IF;
  IF v_accr_var = 0  THEN v_checks_passed := v_checks_passed + 1; ELSE v_unreconciled := array_append(v_unreconciled, 'accrued_expenses'); END IF;
  IF v_cpay_var = 0  THEN v_checks_passed := v_checks_passed + 1; ELSE v_unreconciled := array_append(v_unreconciled, 'courier_payable'); END IF;
  IF v_ppe_ok        THEN v_checks_passed := v_checks_passed + 1; ELSE v_unreconciled := array_append(v_unreconciled, 'fixed_assets_ppe'); END IF;

  RETURN jsonb_build_object(
    'ok', true,
    'as_of_date', v_as_of,
    'is_historical', (v_as_of < v_today),
    'tolerance', 0.000,
    'liquidity', jsonb_build_object(
      'cash_gl', v_gl_cash,
      'pos_drawer_gl', v_gl_drawer,
      'bank_gl', v_gl_bank,
      'clearing_gl', v_gl_clearing,
      'all_treasuries_gl', v_gl_all_tr,
      'total_liquidity', ROUND(v_gl_cash + v_gl_drawer + v_gl_bank + v_gl_clearing, 3)
    ),
    'treasuries', v_treasuries,
    'trial_balance', jsonb_build_object(
      'total_debit', v_tb_debit,
      'total_credit', v_tb_credit,
      'variance', v_tb_var,
      'is_reconciled', (v_tb_var = 0)
    ),
    'balance_sheet', jsonb_build_object(
      'total_assets', v_bs_assets,
      'total_liabilities_and_equity', v_bs_liab_eq,
      'variance', v_bs_var,
      'is_reconciled', (v_bs_var = 0)
    ),
    'inventory', jsonb_build_object(
      'gl_balance', v_gl_inv,
      'subledger_valuation', v_sub_inv,
      'variance', v_inv_var,
      'is_reconciled', (v_inv_var = 0)
    ),
    'cod', jsonb_build_object(
      'gl_balance', v_gl_cod,
      'unsettled_orders_total', v_sub_cod,
      'variance', v_cod_var,
      'is_reconciled', (v_cod_var = 0),
      'couriers', v_courier_rows
    ),
    'customers_ar', jsonb_build_object(
      'gl_balance', v_gl_ar,
      'subledger_total', v_sub_ar,
      'variance', v_ar_var,
      'is_reconciled', (v_ar_var = 0)
    ),
    'suppliers_ap', jsonb_build_object(
      'gl_balance', v_gl_ap,
      'open_invoices_total', v_sub_ap,
      'variance', v_ap_var,
      'is_reconciled', (v_ap_var = 0)
    ),
    'supplier_advances', jsonb_build_object(
      'gl_balance', v_gl_sadv,
      'subledger_total', v_sub_sadv,
      'variance', v_sadv_var,
      'is_reconciled', (v_sadv_var = 0)
    ),
    'customer_deposits', jsonb_build_object(
      'gl_balance', v_gl_dep,
      'subledger_total', v_sub_dep,
      'variance', v_dep_var,
      'is_reconciled', (v_dep_var = 0)
    ),
    'customer_wallets', jsonb_build_object(
      'gl_balance', v_gl_wlt,
      'subledger_total', v_sub_wlt,
      'variance', v_wlt_var,
      'is_reconciled', (v_wlt_var = 0)
    ),
    'accrued_expenses', jsonb_build_object(
      'gl_balance', v_gl_accr,
      'subledger_total', v_sub_accr,
      'opex_accrued_open', v_sub_accr_opex,
      'opening_accruals_gl', v_open_accr_gl,
      'variance', v_accr_var,
      'is_reconciled', (v_accr_var = 0)
    ),
    'courier_payable', jsonb_build_object(
      'gl_balance', v_gl_cpay,
      'subledger_total', v_sub_cpay,
      'variance', v_cpay_var,
      'is_reconciled', (v_cpay_var = 0)
    ),
    'fixed_assets_ppe', jsonb_build_object(
      'cost_gl', v_gl_ppe_cost,
      'cost_subledger', v_sub_ppe_cost,
      'cost_variance', v_ppe_cost_var,
      'accum_depr_gl', v_gl_ppe_accum,
      'accum_depr_subledger', v_sub_ppe_accum,
      'accum_depr_variance', v_ppe_accum_var,
      'nbv_gl', ROUND(v_gl_ppe_cost - v_gl_ppe_accum, 3),
      'nbv_subledger', ROUND(v_sub_ppe_cost - v_sub_ppe_accum, 3),
      'nbv_variance', ROUND((v_gl_ppe_cost - v_gl_ppe_accum) - (v_sub_ppe_cost - v_sub_ppe_accum), 3),
      'is_reconciled', v_ppe_ok
    ),
    'summary', jsonb_build_object(
      'checks_total', v_checks_total,
      'checks_passed', v_checks_passed,
      'checks_failed', v_checks_total - v_checks_passed,
      'all_reconciled', (v_checks_passed = v_checks_total),
      'unreconciled_keys', to_jsonb(v_unreconciled)
    ),
    'all_reconciled', (v_checks_passed = v_checks_total)
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.get_reconciliation_report(UUID, DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_reconciliation_report(UUID, DATE) TO authenticated;

-- 5. AUD-06: IAS 7 Cash Flow Statement (Direct Method from Posted Cash/Bank GL Accounts)
CREATE OR REPLACE FUNCTION public.get_cash_flow_statement(
  p_restaurant_id UUID,
  p_from_date     DATE DEFAULT NULL,
  p_to_date       DATE DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_from            DATE := COALESCE(p_from_date, date_trunc('year', (now() AT TIME ZONE 'Africa/Tripoli')::DATE)::DATE);
  v_to              DATE := COALESCE(p_to_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_opening_cash    NUMERIC(15,3) := 0;
  v_closing_cash    NUMERIC(15,3) := 0;
  v_operating_net   NUMERIC(15,3) := 0;
  v_investing_net   NUMERIC(15,3) := 0;
  v_financing_net   NUMERIC(15,3) := 0;
  v_net_change      NUMERIC(15,3) := 0;
  v_variance        NUMERIC(15,3) := 0;
  v_operating_lines JSONB := '[]'::jsonb;
  v_investing_lines JSONB := '[]'::jsonb;
  v_financing_lines JSONB := '[]'::jsonb;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: عرض قائمة التدفقات النقدية يتطلب صلاحية المالك أو المدير';
  END IF;

  IF v_from > v_to THEN
    RAISE EXCEPTION 'INVALID_DATE_RANGE: تاريخ البداية أكبر من تاريخ النهاية';
  END IF;

  WITH cash_accounts AS (
    SELECT DISTINCT coa.id
    FROM public.chart_of_accounts coa
    WHERE coa.restaurant_id = p_restaurant_id
      AND (
        coa.system_key IN ('CASH', 'CASH_DRAWER', 'BANK', 'BANK_CLEARING')
        OR coa.code LIKE '111%'
        OR coa.code LIKE '112%'
        OR EXISTS (
          SELECT 1 FROM public.treasuries t
          WHERE t.restaurant_id = p_restaurant_id AND t.gl_account_id = coa.id
        )
      )
  )
  SELECT
    COALESCE(SUM(CASE WHEN je.posting_date < v_from THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN je.posting_date <= v_to  THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(15,3)
  INTO v_opening_cash, v_closing_cash
  FROM public.journal_lines jl
  JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN cash_accounts ca ON ca.id = jl.account_id
  WHERE je.restaurant_id = p_restaurant_id
    AND je.status IN ('posted', 'reversed');

  WITH cash_accounts AS (
    SELECT DISTINCT coa.id
    FROM public.chart_of_accounts coa
    WHERE coa.restaurant_id = p_restaurant_id
      AND (
        coa.system_key IN ('CASH', 'CASH_DRAWER', 'BANK', 'BANK_CLEARING')
        OR coa.code LIKE '111%'
        OR coa.code LIKE '112%'
        OR EXISTS (
          SELECT 1 FROM public.treasuries t
          WHERE t.restaurant_id = p_restaurant_id AND t.gl_account_id = coa.id
        )
      )
  ),
  period_flows AS (
    SELECT
      je.entry_type,
      CASE
        WHEN je.entry_type IN ('ppe_acquisition', 'ppe_disposal') THEN 'investing'
        WHEN je.entry_type IN ('opening', 'equity_capital', 'equity_drawing') THEN 'financing'
        ELSE 'operating'
      END AS cf_section,
      CASE je.entry_type
        WHEN 'sale'                 THEN 'متحصلات مبيعات نقدية وبنكية وعربون'
        WHEN 'sales_return'         THEN 'مدفوعات مرتجعات مبيعات للزبونات'
        WHEN 'exchange'             THEN 'فروقات استبدال الأصناف'
        WHEN 'cod_settlement'       THEN 'تحصيل عهدة مناديب التوصيل (COD)'
        WHEN 'ar_payment'           THEN 'تحصيل ذمم عملاء مدينة'
        WHEN 'purchase'             THEN 'مدفوعات مشتريات بضاعة نقدية وبنكية'
        WHEN 'purchase_return'      THEN 'استردادات مرتجعات مشتريات من الموردين'
        WHEN 'landed_cost'          THEN 'مدفوعات شحن وجمرك (مصاريف استيراد)'
        WHEN 'payment'              THEN 'سداد موردين وسلف موردين'
        WHEN 'expense'              THEN 'مدفوعات مصاريف تشغيلية'
        WHEN 'accrual_settlement'   THEN 'سداد مصاريف مستحقة'
        WHEN 'wallet_transaction'   THEN 'حركات محافظ العملاء النقدية'
        WHEN 'shift_variance'       THEN 'فروقات جرد ورديات الكاشير'
        WHEN 'treasury_transfer'    THEN 'تحويلات داخلية بين الخزائن (صافي صفري)'
        WHEN 'clearing_settlement'  THEN 'تسوية حسابات المقاصة البنكية (صافي صفري)'
        WHEN 'ppe_acquisition'      THEN 'شراء أصول ثابتة ومعدات (IAS 16)'
        WHEN 'ppe_disposal'         THEN 'متحصلات بيع/استبعاد أصول ثابتة'
        WHEN 'opening'              THEN 'أرصدة نقدية وبنكية افتتاحية (رأس مال)'
        WHEN 'equity_capital'       THEN 'ضخ رأس مال إضافي من المالك'
        WHEN 'equity_drawing'       THEN 'مسحوبات المالك النقدية'
        WHEN 'reversal'             THEN 'قيود عكسية مؤثرة على النقد'
        ELSE 'حركات نقدية تشغيلية أخرى (' || je.entry_type || ')'
      END AS label_ar,
      ROUND(COALESCE(SUM(jl.debit - jl.credit), 0), 3)::NUMERIC(15,3) AS net_amount
    FROM public.journal_lines jl
    JOIN public.journal_entries je ON je.id = jl.journal_entry_id
    JOIN cash_accounts ca ON ca.id = jl.account_id
    WHERE je.restaurant_id = p_restaurant_id
      AND je.status IN ('posted', 'reversed')
      AND je.posting_date >= v_from
      AND je.posting_date <= v_to
    GROUP BY je.entry_type
    HAVING ROUND(COALESCE(SUM(jl.debit - jl.credit), 0), 3) <> 0
  )
  SELECT
    COALESCE(SUM(CASE WHEN cf_section = 'operating' THEN net_amount ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN cf_section = 'investing' THEN net_amount ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN cf_section = 'financing' THEN net_amount ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(jsonb_agg(jsonb_build_object('entry_type', entry_type, 'label_ar', label_ar, 'amount', net_amount) ORDER BY ABS(net_amount) DESC) FILTER (WHERE cf_section = 'operating'), '[]'::jsonb),
    COALESCE(jsonb_agg(jsonb_build_object('entry_type', entry_type, 'label_ar', label_ar, 'amount', net_amount) ORDER BY ABS(net_amount) DESC) FILTER (WHERE cf_section = 'investing'), '[]'::jsonb),
    COALESCE(jsonb_agg(jsonb_build_object('entry_type', entry_type, 'label_ar', label_ar, 'amount', net_amount) ORDER BY ABS(net_amount) DESC) FILTER (WHERE cf_section = 'financing'), '[]'::jsonb)
  INTO
    v_operating_net, v_investing_net, v_financing_net,
    v_operating_lines, v_investing_lines, v_financing_lines
  FROM period_flows;

  v_net_change := ROUND(v_operating_net + v_investing_net + v_financing_net, 3);
  v_variance   := ROUND(v_closing_cash - (v_opening_cash + v_net_change), 3);

  RETURN jsonb_build_object(
    'ok', true,
    'standard', 'IAS 7',
    'from_date', v_from,
    'to_date', v_to,
    'opening_cash_balance', v_opening_cash,
    'operating_cash_flow', v_operating_net,
    'investing_cash_flow', v_investing_net,
    'financing_cash_flow', v_financing_net,
    'net_change_in_cash', v_net_change,
    'closing_cash_balance', v_closing_cash,
    'reconciliation_variance', v_variance,
    'is_reconciled', (v_variance = 0),
    'operating_lines', v_operating_lines,
    'investing_lines', v_investing_lines,
    'financing_lines', v_financing_lines
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_cash_flow_statement(UUID, DATE, DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_cash_flow_statement(UUID, DATE, DATE) TO authenticated;
