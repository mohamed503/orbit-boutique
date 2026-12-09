-- ============================================================================
-- Migration 044: v8.0.0 Phase 5 — Exact 0.000 Subledger-to-GL Reconciliation
--                & Full IFRS Financial Statement Alignment
-- ============================================================================
-- Rules:
--   * Append-only, 100% Idempotent (safe to re-run)
--   * Currency: LYD NUMERIC(15,3) (exact 0.000 tolerance — zero fudge factors)
--   * Timezone: Africa/Tripoli
--   * Zero Hardcoding: Dynamic treasuries breakdown + full v8.0 COA coverage
--   * Strict RBAC: SECURITY DEFINER, REVOKED from PUBLIC & anon
-- ============================================================================

BEGIN;

-- ============================================================================
-- PART A: Upgrade public.get_income_statement (Exact IFRS P&L == BS Net Income)
-- ============================================================================
-- Fixes gap where non-sales revenue accounts (e.g. 4300 PURCHASE_CASH_DISCOUNT,
-- 4310 GAIN_ON_DISPOSAL, or custom revenue accounts) were omitted from top-level
-- net_profit, ensuring 0.000 parity with get_balance_sheet.current_net_income.

CREATE OR REPLACE FUNCTION public.get_income_statement(
  p_restaurant_id UUID,
  p_from_date     DATE DEFAULT NULL,
  p_to_date       DATE DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_gross_sales     NUMERIC(15,3) := 0;
  v_delivery_rev    NUMERIC(15,3) := 0;
  v_sales_returns   NUMERIC(15,3) := 0;
  v_sales_disc      NUMERIC(15,3) := 0;
  v_other_rev       NUMERIC(15,3) := 0;
  v_purch_cash_disc NUMERIC(15,3) := 0;
  v_gain_disposal   NUMERIC(15,3) := 0;
  v_net_revenue     NUMERIC(15,3) := 0;
  v_cogs            NUMERIC(15,3) := 0;
  v_gross_profit    NUMERIC(15,3) := 0;
  v_inv_adj         NUMERIC(15,3) := 0;
  v_cash_short_over NUMERIC(15,3) := 0;
  v_opex_pack       NUMERIC(15,3) := 0;
  v_opex_mkt        NUMERIC(15,3) := 0;
  v_opex_gen        NUMERIC(15,3) := 0;
  v_depr_exp        NUMERIC(15,3) := 0;
  v_gateway_fees    NUMERIC(15,3) := 0;
  v_loss_disposal   NUMERIC(15,3) := 0;
  v_other_exp       NUMERIC(15,3) := 0;
  v_total_opex      NUMERIC(15,3) := 0;
  v_net_profit      NUMERIC(15,3) := 0;
  v_margin_pct      NUMERIC(8,2)  := 0;
  v_monthly         JSONB         := '[]'::jsonb;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: عرض قائمة الدخل يتطلب صلاحية المالك أو المدير';
  END IF;

  SELECT
    COALESCE(SUM(CASE WHEN coa.system_key = 'SALES_REVENUE'          THEN jl.credit - jl.debit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'DELIVERY_REVENUE'       THEN jl.credit - jl.debit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'SALES_RETURNS'          THEN jl.debit - jl.credit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'SALES_DISCOUNTS'        THEN jl.debit - jl.credit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'PURCHASE_CASH_DISCOUNT' THEN jl.credit - jl.debit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'GAIN_ON_DISPOSAL'       THEN jl.credit - jl.debit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.account_type = 'revenue'
                       AND COALESCE(coa.system_key, '') NOT IN ('SALES_REVENUE','DELIVERY_REVENUE','SALES_RETURNS','SALES_DISCOUNTS')
                      THEN jl.credit - jl.debit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'COGS'                   THEN jl.debit - jl.credit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'INVENTORY_ADJUSTMENT'   THEN jl.debit - jl.credit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'CASH_SHORT_OVER'        THEN jl.debit - jl.credit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'OPEX_PACKAGING'         THEN jl.debit - jl.credit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'OPEX_MARKETING'         THEN jl.debit - jl.credit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'OPEX_GENERAL'           THEN jl.debit - jl.credit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'OPEX_DEPRECIATION'   THEN jl.debit - jl.credit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'OPEX_BANK_FEES'           THEN jl.debit - jl.credit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'LOSS_ON_DISPOSAL'       THEN jl.debit - jl.credit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.account_type = 'expense'
                       AND COALESCE(coa.system_key, '') NOT IN ('COGS','INVENTORY_ADJUSTMENT','OPEX_PACKAGING','OPEX_MARKETING','OPEX_GENERAL')
                      THEN jl.debit - jl.credit ELSE 0 END), 0)
  INTO
    v_gross_sales, v_delivery_rev, v_sales_returns, v_sales_disc,
    v_purch_cash_disc, v_gain_disposal, v_other_rev,
    v_cogs, v_inv_adj, v_cash_short_over,
    v_opex_pack, v_opex_mkt, v_opex_gen,
    v_depr_exp, v_gateway_fees, v_loss_disposal, v_other_exp
  FROM public.journal_lines jl
  JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts coa ON coa.id = jl.account_id
  WHERE jl.restaurant_id = p_restaurant_id
    AND je.status IN ('posted', 'reversed')
    AND je.entry_type <> 'closing'
    AND coa.account_type IN ('revenue', 'expense')
    AND (p_from_date IS NULL OR je.posting_date >= p_from_date)
    AND (p_to_date   IS NULL OR je.posting_date <= p_to_date);

  v_net_revenue  := ROUND(v_gross_sales + v_delivery_rev - v_sales_returns - v_sales_disc, 3);
  v_gross_profit := ROUND(v_net_revenue - v_cogs, 3);
  v_total_opex   := ROUND(v_opex_pack + v_opex_mkt + v_opex_gen + v_other_exp, 3);
  v_net_profit   := ROUND(v_gross_profit + v_other_rev - v_inv_adj - v_total_opex, 3);
  v_margin_pct   := CASE WHEN v_net_revenue > 0 THEN ROUND((v_gross_profit / v_net_revenue) * 100, 2) ELSE 0 END;

  WITH m AS (
    SELECT
      to_char(je.posting_date, 'YYYY-MM') AS month,
      COALESCE(SUM(CASE WHEN coa.account_type = 'revenue' THEN jl.credit - jl.debit ELSE 0 END), 0)::NUMERIC(15,3) AS net_revenue,
      COALESCE(SUM(CASE WHEN coa.system_key = 'COGS' THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(15,3) AS cogs,
      COALESCE(SUM(CASE WHEN coa.account_type = 'expense' AND COALESCE(coa.system_key, '') <> 'COGS' THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(15,3) AS opex_and_adj
    FROM public.journal_lines jl
    JOIN public.journal_entries je ON je.id = jl.journal_entry_id
    JOIN public.chart_of_accounts coa ON coa.id = jl.account_id
    WHERE jl.restaurant_id = p_restaurant_id
      AND je.status IN ('posted', 'reversed')
      AND je.entry_type <> 'closing'
      AND coa.account_type IN ('revenue', 'expense')
      AND (p_from_date IS NULL OR je.posting_date >= p_from_date)
      AND (p_to_date   IS NULL OR je.posting_date <= p_to_date)
    GROUP BY to_char(je.posting_date, 'YYYY-MM')
    ORDER BY month DESC
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'month', m.month,
    'net_revenue', m.net_revenue,
    'cogs', m.cogs,
    'gross_profit', ROUND(m.net_revenue - m.cogs, 3),
    'opex_and_adj', m.opex_and_adj,
    'net_profit', ROUND(m.net_revenue - m.cogs - m.opex_and_adj, 3)
  )), '[]'::jsonb)
  INTO v_monthly
  FROM m;

  RETURN jsonb_build_object(
    'ok', true,
    'from_date', p_from_date,
    'to_date', p_to_date,
    'gross_sales', v_gross_sales,
    'delivery_revenue', v_delivery_rev,
    'sales_returns', v_sales_returns,
    'sales_discounts', v_sales_disc,
    'net_revenue', v_net_revenue,
    'other_revenue', v_other_rev,
    'purchase_cash_discount', v_purch_cash_disc,
    'gain_on_disposal', v_gain_disposal,
    'cogs', v_cogs,
    'gross_profit', v_gross_profit,
    'gross_margin_pct', v_margin_pct,
    'inventory_adjustment', v_inv_adj,
    'cash_short_over', v_cash_short_over,
    'opex_packaging', v_opex_pack,
    'opex_marketing', v_opex_mkt,
    'opex_general', v_opex_gen,
    'depreciation_expense', v_depr_exp,
    'gateway_fees', v_gateway_fees,
    'loss_on_disposal', v_loss_disposal,
    'other_expenses', v_other_exp,
    'total_opex', v_total_opex,
    'net_profit', v_net_profit,
    'monthly', v_monthly
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_income_statement(UUID, DATE, DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_income_statement(UUID, DATE, DATE) TO authenticated, service_role;


-- ============================================================================
-- PART B: Upgrade public.get_reconciliation_report (12-Way Exact 0.000 Audit)
-- ============================================================================
-- Covers:
--  1. Trial Balance (SUM(debit) == SUM(credit), 0.000)
--  2. Balance Sheet Equation (Assets == Liabilities + Equity + Net Income, 0.000)
--  3. Inventory IAS 2 (GL 1200 vs product_variants valuation, exact 0.000)
--  4. COD Receivable (GL 1130 vs unsettled posted COD orders, point-in-time)
--  5. Customers AR (GL 1140 vs open AR orders, point-in-time)
--  6. Suppliers AP (GL 2110 vs open purchase invoices, point-in-time incl. cash_discount & advances)
--  7. Supplier Advances (GL 1150 vs open/partial supplier_advances, point-in-time)
--  8. Customer Deposits (GL 2120 vs active unposted deposit orders, point-in-time)
--  9. Customer Wallets (GL 2125 vs customer_wallet_transactions, point-in-time)
-- 10. Accrued Expenses (GL 2130 vs open accrued operating_expenses + opening accruals, point-in-time)
-- 11. Courier Payable (GL 2140 vs unsettled third_party_courier orders, point-in-time)
-- 12. Fixed Assets / PPE (GL 1510..1530 & 1590 vs fixed_assets & fixed_asset_depreciations, point-in-time)
-- Plus Dynamic Treasuries & Liquidity breakdown (1110, 1111, 1120..1129, custom treasuries).

CREATE OR REPLACE FUNCTION public.get_reconciliation_report(
  p_restaurant_id UUID,
  p_as_of_date    DATE DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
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

  -- 3. Inventory Subledger (IAS 2 — Exact 0.000, includes reserved_qty for unposted orders still in GL 1200)
  SELECT COALESCE(SUM(ROUND((COALESCE(stock_qty, 0) + COALESCE(reserved_qty, 0)) * moving_avg_cost, 3)), 0)::NUMERIC(15,3)
  INTO v_sub_inv
  FROM public.product_variants
  WHERE restaurant_id = p_restaurant_id
    AND is_dynamic = false;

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
$$;

REVOKE ALL ON FUNCTION public.get_reconciliation_report(UUID, DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_reconciliation_report(UUID, DATE) TO authenticated, service_role;


-- ============================================================================
-- PART C: Comprehensive Exact 0.000 Audit RPC (run_exact_reconciliation_audit)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.run_exact_reconciliation_audit(
  p_restaurant_id UUID,
  p_as_of_date    DATE DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_today          DATE := (now() AT TIME ZONE 'Africa/Tripoli')::DATE;
  v_as_of          DATE := COALESCE(p_as_of_date, v_today);
  v_rec            JSONB;
  v_pl             JSONB;
  v_bs             JSONB;
  v_pl_net         NUMERIC(15,3) := 0;
  v_bs_net         NUMERIC(15,3) := 0;
  v_closed_net     NUMERIC(15,3) := 0;
  v_net_var        NUMERIC(15,3) := 0;
  v_unbalanced_je  INTEGER := 0;
  v_neg_stock      INTEGER := 0;
  v_passed         BOOLEAN := false;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تشغيل التدقيق المحاسبي الشامل يتطلب صلاحية المالك أو المدير';
  END IF;

  v_rec := public.get_reconciliation_report(p_restaurant_id, v_as_of);
  v_pl  := public.get_income_statement(p_restaurant_id, NULL, v_as_of);
  v_bs  := public.get_balance_sheet(p_restaurant_id, v_as_of);

  v_pl_net := COALESCE((v_pl->>'net_profit')::NUMERIC, 0);
  v_bs_net := COALESCE((v_bs->>'current_net_income')::NUMERIC, 0);

  -- Account for any closed fiscal years (entry_type = 'closing' zeroes P&L into 3110 Retained Earnings)
  SELECT COALESCE(SUM(jl.debit - jl.credit), 0)::NUMERIC(15,3)
  INTO v_closed_net
  FROM public.journal_lines jl
  JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts coa ON coa.id = jl.account_id
  WHERE jl.restaurant_id = p_restaurant_id
    AND je.status IN ('posted', 'reversed')
    AND je.entry_type = 'closing'
    AND je.posting_date <= v_as_of
    AND coa.account_type IN ('revenue', 'expense');

  v_net_var := ROUND((v_pl_net - v_closed_net) - v_bs_net, 3);

  -- Check 0 unbalanced journal entries
  SELECT COUNT(*)::INTEGER
  INTO v_unbalanced_je
  FROM (
    SELECT je.id
    FROM public.journal_entries je
    JOIN public.journal_lines jl ON jl.journal_entry_id = je.id
    WHERE je.restaurant_id = p_restaurant_id
      AND je.status IN ('posted', 'reversed')
      AND je.posting_date <= v_as_of
    GROUP BY je.id
    HAVING ROUND(SUM(jl.debit) - SUM(jl.credit), 3) <> 0
  ) u;

  -- Check 0 negative stock variants
  SELECT COUNT(*)::INTEGER
  INTO v_neg_stock
  FROM public.product_variants
  WHERE restaurant_id = p_restaurant_id
    AND is_dynamic = false
    AND stock_qty < 0;

  v_passed := (
    COALESCE((v_rec->>'all_reconciled')::BOOLEAN, false)
    AND v_net_var = 0
    AND v_unbalanced_je = 0
    AND v_neg_stock = 0
  );

  RETURN jsonb_build_object(
    'ok', true,
    'as_of_date', v_as_of,
    'passed', v_passed,
    'pl_net_profit_unclosed', ROUND(v_pl_net - v_closed_net, 3),
    'bs_current_net_income', v_bs_net,
    'pl_vs_bs_net_income_variance', v_net_var,
    'unbalanced_journal_entries_count', v_unbalanced_je,
    'negative_stock_variants_count', v_neg_stock,
    'reconciliation', v_rec
  );
END;
$$;

REVOKE ALL ON FUNCTION public.run_exact_reconciliation_audit(UUID, DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.run_exact_reconciliation_audit(UUID, DATE) TO authenticated, service_role;


-- ============================================================================
-- PART D: Align post_inventory_nrv_writedown (IAS 2.9) with Store-Owned Qty
-- ============================================================================
-- Under perpetual inventory, unposted orders have reserved_qty > 0 whose cost
-- still sits in GL 1200 INVENTORY. NRV write-down must cover all store-owned
-- units (stock_qty + reserved_qty) so GL 1200 and subledger remain 0.000-exact.

CREATE OR REPLACE FUNCTION public.post_inventory_nrv_writedown(
  p_restaurant_id     UUID,
  p_variant_id        UUID,
  p_new_nrv_unit_cost NUMERIC,
  p_writedown_date    DATE DEFAULT NULL,
  p_reason            TEXT DEFAULT '',
  p_idempotency_key   TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_existing    RECORD;
  v_var         RECORD;
  v_date        DATE := COALESCE(p_writedown_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_nrv_unit    NUMERIC(14,4) := ROUND(COALESCE(p_new_nrv_unit_cost, -1), 4);
  v_idem        TEXT := NULLIF(btrim(COALESCE(p_idempotency_key, '')), '');
  v_owned_qty   INTEGER;
  v_old_val     NUMERIC(15,3);
  v_new_val     NUMERIC(15,3);
  v_wd_amt      NUMERIC(15,3);
  v_wd_id       UUID := gen_random_uuid();
  v_wd_num      TEXT;
  v_je_res      JSONB;
BEGIN
  IF (SELECT auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: هبوط قيمة المخزون (NRV - IAS 2.9) يتطلب صلاحية المالك أو المدير';
  END IF;

  IF v_nrv_unit < 0 THEN
    RAISE EXCEPTION 'INVALID_NRV: صافي القيمة القابلة للتحقق يجب أن يكون صفراً أو أكبر';
  END IF;

  IF v_idem IS NOT NULL THEN
    SELECT id, writedown_number, journal_entry_id, writedown_amount, new_nrv_unit_cost
    INTO v_existing
    FROM public.inventory_nrv_writedowns
    WHERE restaurant_id = p_restaurant_id AND idempotency_key = v_idem
    LIMIT 1;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'writedown_id', v_existing.id,
        'writedown_number', v_existing.writedown_number,
        'journal_entry_id', v_existing.journal_entry_id,
        'writedown_amount', v_existing.writedown_amount,
        'new_nrv_unit_cost', v_existing.new_nrv_unit_cost
      );
    END IF;
  END IF;

  SELECT * INTO v_var
  FROM public.product_variants
  WHERE id = p_variant_id AND restaurant_id = p_restaurant_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'VARIANT_NOT_FOUND: الصنف غير موجود في هذا المتجر';
  END IF;

  IF COALESCE(v_var.is_dynamic, false) THEN
    RAISE EXCEPTION 'DYNAMIC_VARIANT_FORBIDDEN: لا ينطبق تقييم المخزون (IAS 2) على الأصناف الديناميكية';
  END IF;

  v_owned_qty := COALESCE(v_var.stock_qty, 0) + COALESCE(v_var.reserved_qty, 0);
  IF v_owned_qty <= 0 THEN
    RAISE EXCEPTION 'ZERO_STOCK: لا توجد كمية متوفرة في المخزون لتنفيذ هبوط NRV';
  END IF;

  IF v_nrv_unit >= COALESCE(v_var.moving_avg_cost, 0) THEN
    RAISE EXCEPTION 'NRV_NOT_LOWER_THAN_COST: وفق IAS 2.9 يجب أن تكون قيمة NRV (%) أقل من متوسط التكلفة الحالي (%)', v_nrv_unit, COALESCE(v_var.moving_avg_cost, 0);
  END IF;

  PERFORM public.seed_default_coa(p_restaurant_id);

  v_old_val := ROUND(v_owned_qty * v_var.moving_avg_cost, 3);
  v_new_val := ROUND(v_owned_qty * v_nrv_unit, 3);
  v_wd_amt  := ROUND(v_old_val - v_new_val, 3);

  IF v_wd_amt <= 0 THEN
    RAISE EXCEPTION 'ZERO_WRITEDOWN: قيمة الهبوط المحسوبة تساوي صفراً';
  END IF;

  v_wd_num := public.next_accounting_number(p_restaurant_id, 'NRV', EXTRACT(YEAR FROM v_date)::INTEGER);

  UPDATE public.product_variants
  SET moving_avg_cost = v_nrv_unit,
      cost_price      = v_nrv_unit
  WHERE id = v_var.id;

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    v_date,
    'nrv_writedown',
    'هبوط قيمة مخزون (IAS 2.9 NRV) ' || v_wd_num || COALESCE(' — ' || NULLIF(btrim(p_reason), ''), ''),
    jsonb_build_array(
      jsonb_build_object(
        'system_key', 'INVENTORY_ADJUSTMENT',
        'debit', v_wd_amt, 'credit', 0,
        'memo', 'خسارة هبوط NRV للصنف ' || COALESCE(v_var.sku, v_var.id::text)
      ),
      jsonb_build_object(
        'system_key', 'INVENTORY',
        'debit', 0, 'credit', v_wd_amt,
        'memo', 'تخفيض قيمة المخزون إلى NRV (' || v_nrv_unit || ')'
      )
    ),
    'inventory_nrv_writedowns',
    v_wd_id,
    CASE WHEN v_idem IS NOT NULL THEN 'JE:' || v_idem ELSE NULL END
  );

  INSERT INTO public.inventory_nrv_writedowns (
    id, restaurant_id, writedown_number, writedown_date, variant_id,
    qty_on_hand, old_unit_cost, new_nrv_unit_cost,
    old_total_value, new_total_value, writedown_amount,
    reason, journal_entry_id, idempotency_key, created_by
  ) VALUES (
    v_wd_id, p_restaurant_id, v_wd_num, v_date, v_var.id,
    v_owned_qty, v_var.moving_avg_cost, v_nrv_unit,
    v_old_val, v_new_val, v_wd_amt,
    COALESCE(btrim(p_reason), ''),
    (v_je_res->>'journal_entry_id')::UUID, v_idem, (SELECT auth.uid())
  );

  INSERT INTO public.stock_movements (
    restaurant_id, variant_id, movement_type, qty_delta, balance_after,
    unit_cost, total_cost, avg_cost_after, ref_table, ref_id, note
  ) VALUES (
    p_restaurant_id, v_var.id, 'NRV_WRITEDOWN', 0, v_var.stock_qty,
    v_nrv_unit, -v_wd_amt, v_nrv_unit, 'inventory_nrv_writedowns', v_wd_id,
    'هبوط قيمة المخزون (IAS 2.9) ' || v_wd_num || COALESCE(' — ' || NULLIF(btrim(p_reason), ''), '')
  );

  RETURN jsonb_build_object(
    'ok', true,
    'writedown_id', v_wd_id,
    'writedown_number', v_wd_num,
    'variant_id', v_var.id,
    'stock_qty', v_owned_qty,
    'old_unit_cost', v_var.moving_avg_cost,
    'new_nrv_unit_cost', v_nrv_unit,
    'writedown_amount', v_wd_amt,
    'journal_entry_id', v_je_res->>'journal_entry_id',
    'entry_number', v_je_res->>'entry_number'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.post_inventory_nrv_writedown(UUID, UUID, NUMERIC, DATE, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_inventory_nrv_writedown(UUID, UUID, NUMERIC, DATE, TEXT, TEXT) TO authenticated, service_role;

COMMIT;
