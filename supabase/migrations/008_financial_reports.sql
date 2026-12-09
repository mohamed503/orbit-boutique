-- ============================================================================
-- Orbit Suite — Migration 008 (S08):
-- IFRS Financial Statements & Audit-Grade Sub-Ledger Reconciliation RPCs
--
-- Execution Order:
--   core.sql -> store.sql -> 001 -> 002 -> 003 -> 004 -> 005 -> 006 -> 007 -> 008
--
-- Reports Included (RBAC: owner/manager only, ZERO anon access):
--   1. get_trial_balance         — ميزان المراجعة (مع الأرصدة الافتتاحية والحركة والختامي)
--   2. get_general_ledger        — دفتر الأستاذ العام لحساب محدد مع الرصيد التراكمي
--   3. get_income_statement      — قائمة الدخل (P&L) والتفصيل الشهري
--   4. get_balance_sheet         — الميزانية العمومية (الأصول = الالتزامات + حقوق الملكية)
--   5. get_reconciliation_report — مطابقة المخزون (1200) وعهدة المناديب (1130) والموردين (2110) والسيولة
-- ============================================================================

BEGIN;

-- ============================================================================
-- 1. TRIAL BALANCE (ميزان المراجعة)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.get_trial_balance(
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
  v_rows               JSONB;
  v_total_period_dr    NUMERIC(14,2) := 0;
  v_total_period_cr    NUMERIC(14,2) := 0;
  v_total_closing_dr   NUMERIC(14,2) := 0;
  v_total_closing_cr   NUMERIC(14,2) := 0;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: عرض ميزان المراجعة يتطلب صلاحية المالك أو المدير';
  END IF;

  WITH account_totals AS (
    SELECT
      coa.id AS account_id,
      coa.code,
      coa.name_ar,
      coa.account_type,
      coa.normal_balance,
      coa.system_key,
      COALESCE(SUM(CASE
        WHEN p_from_date IS NOT NULL AND je.posting_date < p_from_date
        THEN jl.debit - jl.credit ELSE 0
      END), 0)::NUMERIC(14,2) AS opening_net,
      COALESCE(SUM(CASE
        WHEN (p_from_date IS NULL OR je.posting_date >= p_from_date)
         AND (p_to_date   IS NULL OR je.posting_date <= p_to_date)
        THEN jl.debit ELSE 0
      END), 0)::NUMERIC(14,2) AS period_debit,
      COALESCE(SUM(CASE
        WHEN (p_from_date IS NULL OR je.posting_date >= p_from_date)
         AND (p_to_date   IS NULL OR je.posting_date <= p_to_date)
        THEN jl.credit ELSE 0
      END), 0)::NUMERIC(14,2) AS period_credit,
      COALESCE(SUM(CASE
        WHEN p_to_date IS NULL OR je.posting_date <= p_to_date
        THEN jl.debit - jl.credit ELSE 0
      END), 0)::NUMERIC(14,2) AS closing_net
    FROM public.chart_of_accounts coa
    LEFT JOIN public.journal_lines jl
      ON jl.account_id = coa.id AND jl.restaurant_id = p_restaurant_id
    LEFT JOIN public.journal_entries je
      ON je.id = jl.journal_entry_id AND je.status IN ('posted', 'reversed')
    WHERE coa.restaurant_id = p_restaurant_id
      AND coa.is_group = false
    GROUP BY coa.id, coa.code, coa.name_ar, coa.account_type, coa.normal_balance, coa.system_key
  ),
  shaped AS (
    SELECT
      account_id, code, name_ar, account_type, normal_balance, system_key,
      opening_net,
      period_debit,
      period_credit,
      CASE WHEN closing_net > 0 THEN closing_net ELSE 0::NUMERIC(14,2) END AS closing_debit,
      CASE WHEN closing_net < 0 THEN ABS(closing_net) ELSE 0::NUMERIC(14,2) END AS closing_credit
    FROM account_totals
    WHERE opening_net <> 0 OR period_debit <> 0 OR period_credit <> 0 OR closing_net <> 0
    ORDER BY code
  )
  SELECT
    COALESCE(jsonb_agg(to_jsonb(shaped) ORDER BY code), '[]'::jsonb),
    COALESCE(SUM(period_debit), 0),
    COALESCE(SUM(period_credit), 0),
    COALESCE(SUM(closing_debit), 0),
    COALESCE(SUM(closing_credit), 0)
  INTO v_rows, v_total_period_dr, v_total_period_cr, v_total_closing_dr, v_total_closing_cr
  FROM shaped;

  RETURN jsonb_build_object(
    'ok', true,
    'from_date', p_from_date,
    'to_date', p_to_date,
    'rows', v_rows,
    'total_period_debit', v_total_period_dr,
    'total_period_credit', v_total_period_cr,
    'total_closing_debit', v_total_closing_dr,
    'total_closing_credit', v_total_closing_cr,
    'is_balanced', (v_total_closing_dr = v_total_closing_cr)
  );
END;
$$;

-- ============================================================================
-- 2. GENERAL LEDGER (الأستاذ العام التفصيلي لحساب مع الرصيد التراكمي)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.get_general_ledger(
  p_restaurant_id UUID,
  p_account_code  TEXT,
  p_from_date     DATE DEFAULT NULL,
  p_to_date       DATE DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_acc             RECORD;
  v_sign            INTEGER;
  v_opening_balance NUMERIC(14,2) := 0;
  v_closing_balance NUMERIC(14,2) := 0;
  v_entries         JSONB;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: عرض دفتر الأستاذ العام يتطلب صلاحية المالك أو المدير';
  END IF;

  SELECT id, code, name_ar, account_type, normal_balance, system_key
  INTO v_acc
  FROM public.chart_of_accounts
  WHERE restaurant_id = p_restaurant_id
    AND is_group = false
    AND (code = btrim(p_account_code) OR system_key = upper(btrim(p_account_code)))
  LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ACCOUNT_NOT_FOUND: الحساب (%) غير موجود في دليل الحسابات', p_account_code;
  END IF;

  v_sign := CASE WHEN v_acc.normal_balance = 'credit' THEN -1 ELSE 1 END;

  IF p_from_date IS NOT NULL THEN
    SELECT COALESCE(SUM((jl.debit - jl.credit) * v_sign), 0)::NUMERIC(14,2)
    INTO v_opening_balance
    FROM public.journal_lines jl
    JOIN public.journal_entries je ON je.id = jl.journal_entry_id
    WHERE jl.restaurant_id = p_restaurant_id
      AND jl.account_id = v_acc.id
      AND je.status IN ('posted', 'reversed')
      AND je.posting_date < p_from_date;
  END IF;

  WITH ledger_rows AS (
    SELECT
      je.entry_number,
      je.posting_date,
      je.entry_type,
      je.status,
      je.description,
      jl.memo,
      jl.debit,
      jl.credit,
      (v_opening_balance + SUM((jl.debit - jl.credit) * v_sign) OVER (
        ORDER BY je.posting_date ASC, je.created_at ASC, jl.line_no ASC
      ))::NUMERIC(14,2) AS running_balance
    FROM public.journal_lines jl
    JOIN public.journal_entries je ON je.id = jl.journal_entry_id
    WHERE jl.restaurant_id = p_restaurant_id
      AND jl.account_id = v_acc.id
      AND je.status IN ('posted', 'reversed')
      AND (p_from_date IS NULL OR je.posting_date >= p_from_date)
      AND (p_to_date   IS NULL OR je.posting_date <= p_to_date)
    ORDER BY je.posting_date ASC, je.created_at ASC, jl.line_no ASC
  )
  SELECT COALESCE(jsonb_agg(to_jsonb(ledger_rows)), '[]'::jsonb)
  INTO v_entries
  FROM ledger_rows;

  SELECT COALESCE(
    (v_entries->(jsonb_array_length(v_entries) - 1)->>'running_balance')::NUMERIC(14,2),
    v_opening_balance
  ) INTO v_closing_balance;

  RETURN jsonb_build_object(
    'ok', true,
    'account', jsonb_build_object(
      'id', v_acc.id,
      'code', v_acc.code,
      'name_ar', v_acc.name_ar,
      'account_type', v_acc.account_type,
      'normal_balance', v_acc.normal_balance,
      'system_key', v_acc.system_key
    ),
    'from_date', p_from_date,
    'to_date', p_to_date,
    'opening_balance', v_opening_balance,
    'closing_balance', v_closing_balance,
    'entries', v_entries
  );
END;
$$;

-- ============================================================================
-- 3. INCOME STATEMENT / P&L (قائمة الدخل والأرباح والخسائر + التفصيل الشهري)
-- ============================================================================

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
  v_gross_sales    NUMERIC(14,2) := 0;
  v_delivery_rev   NUMERIC(14,2) := 0;
  v_sales_returns  NUMERIC(14,2) := 0;
  v_sales_disc     NUMERIC(14,2) := 0;
  v_net_revenue    NUMERIC(14,2) := 0;
  v_cogs           NUMERIC(14,2) := 0;
  v_gross_profit   NUMERIC(14,2) := 0;
  v_inv_adj        NUMERIC(14,2) := 0;
  v_opex_pack      NUMERIC(14,2) := 0;
  v_opex_mkt       NUMERIC(14,2) := 0;
  v_opex_gen       NUMERIC(14,2) := 0;
  v_other_exp      NUMERIC(14,2) := 0;
  v_total_opex     NUMERIC(14,2) := 0;
  v_net_profit     NUMERIC(14,2) := 0;
  v_margin_pct     NUMERIC(8,2)  := 0;
  v_monthly        JSONB         := '[]'::jsonb;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: عرض قائمة الدخل يتطلب صلاحية المالك أو المدير';
  END IF;

  SELECT
    COALESCE(SUM(CASE WHEN coa.system_key = 'SALES_REVENUE'        THEN jl.credit - jl.debit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'DELIVERY_REVENUE'     THEN jl.credit - jl.debit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'SALES_RETURNS'        THEN jl.debit - jl.credit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'SALES_DISCOUNTS'      THEN jl.debit - jl.credit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'COGS'                 THEN jl.debit - jl.credit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'INVENTORY_ADJUSTMENT' THEN jl.debit - jl.credit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'OPEX_PACKAGING'       THEN jl.debit - jl.credit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'OPEX_MARKETING'       THEN jl.debit - jl.credit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'OPEX_GENERAL'         THEN jl.debit - jl.credit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.account_type = 'expense'
                       AND COALESCE(coa.system_key, '') NOT IN ('COGS','INVENTORY_ADJUSTMENT','OPEX_PACKAGING','OPEX_MARKETING','OPEX_GENERAL')
                      THEN jl.debit - jl.credit ELSE 0 END), 0)
  INTO
    v_gross_sales, v_delivery_rev, v_sales_returns, v_sales_disc,
    v_cogs, v_inv_adj, v_opex_pack, v_opex_mkt, v_opex_gen, v_other_exp
  FROM public.journal_lines jl
  JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts coa ON coa.id = jl.account_id
  WHERE jl.restaurant_id = p_restaurant_id
    AND je.status IN ('posted', 'reversed')
    AND coa.account_type IN ('revenue', 'expense')
    AND (p_from_date IS NULL OR je.posting_date >= p_from_date)
    AND (p_to_date   IS NULL OR je.posting_date <= p_to_date);

  v_net_revenue  := ROUND(v_gross_sales + v_delivery_rev - v_sales_returns - v_sales_disc, 2);
  v_gross_profit := ROUND(v_net_revenue - v_cogs, 2);
  v_total_opex   := ROUND(v_opex_pack + v_opex_mkt + v_opex_gen + v_other_exp, 2);
  v_net_profit   := ROUND(v_gross_profit - v_inv_adj - v_total_opex, 2);
  v_margin_pct   := CASE WHEN v_net_revenue > 0 THEN ROUND((v_gross_profit / v_net_revenue) * 100, 2) ELSE 0 END;

  -- Monthly P&L breakdown
  WITH m AS (
    SELECT
      to_char(je.posting_date, 'YYYY-MM') AS month,
      COALESCE(SUM(CASE WHEN coa.account_type = 'revenue' THEN jl.credit - jl.debit ELSE 0 END), 0)::NUMERIC(14,2) AS net_revenue,
      COALESCE(SUM(CASE WHEN coa.system_key = 'COGS' THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(14,2) AS cogs,
      COALESCE(SUM(CASE WHEN coa.account_type = 'expense' AND COALESCE(coa.system_key, '') <> 'COGS' THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(14,2) AS opex_and_adj
    FROM public.journal_lines jl
    JOIN public.journal_entries je ON je.id = jl.journal_entry_id
    JOIN public.chart_of_accounts coa ON coa.id = jl.account_id
    WHERE jl.restaurant_id = p_restaurant_id
      AND je.status IN ('posted', 'reversed')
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
    'gross_profit', ROUND(m.net_revenue - m.cogs, 2),
    'opex_and_adj', m.opex_and_adj,
    'net_profit', ROUND(m.net_revenue - m.cogs - m.opex_and_adj, 2)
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
    'cogs', v_cogs,
    'gross_profit', v_gross_profit,
    'gross_margin_pct', v_margin_pct,
    'inventory_adjustment', v_inv_adj,
    'opex_packaging', v_opex_pack,
    'opex_marketing', v_opex_mkt,
    'opex_general', v_opex_gen,
    'other_expenses', v_other_exp,
    'total_operating_expenses', v_total_opex,
    'net_profit', v_net_profit,
    'monthly_breakdown', v_monthly
  );
END;
$$;

-- ============================================================================
-- 4. BALANCE SHEET (الميزانية العمومية — الأصول = الالتزامات + حقوق الملكية)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.get_balance_sheet(
  p_restaurant_id UUID,
  p_as_of_date    DATE DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_as_of       DATE := COALESCE(p_as_of_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_assets      JSONB := '[]'::jsonb;
  v_liabilities JSONB := '[]'::jsonb;
  v_equity      JSONB := '[]'::jsonb;
  v_tot_assets  NUMERIC(14,2) := 0;
  v_tot_liab    NUMERIC(14,2) := 0;
  v_tot_eq_acct NUMERIC(14,2) := 0;
  v_net_income  NUMERIC(14,2) := 0;
  v_tot_equity  NUMERIC(14,2) := 0;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: عرض الميزانية العمومية يتطلب صلاحية المالك أو المدير';
  END IF;

  -- Assets (normal debit: debit - credit)
  WITH a AS (
    SELECT coa.code, coa.name_ar, coa.system_key,
           COALESCE(SUM(jl.debit - jl.credit), 0)::NUMERIC(14,2) AS balance
    FROM public.chart_of_accounts coa
    LEFT JOIN public.journal_lines jl ON jl.account_id = coa.id AND jl.restaurant_id = p_restaurant_id
    LEFT JOIN public.journal_entries je ON je.id = jl.journal_entry_id AND je.status IN ('posted','reversed') AND je.posting_date <= v_as_of
    WHERE coa.restaurant_id = p_restaurant_id AND coa.is_group = false AND coa.account_type = 'asset'
      AND (je.id IS NOT NULL)
    GROUP BY coa.code, coa.name_ar, coa.system_key
    HAVING COALESCE(SUM(jl.debit - jl.credit), 0) <> 0
    ORDER BY coa.code
  )
  SELECT COALESCE(jsonb_agg(to_jsonb(a) ORDER BY code), '[]'::jsonb), COALESCE(SUM(balance), 0)
  INTO v_assets, v_tot_assets
  FROM a;

  -- Liabilities (normal credit: credit - debit)
  WITH l AS (
    SELECT coa.code, coa.name_ar, coa.system_key,
           COALESCE(SUM(jl.credit - jl.debit), 0)::NUMERIC(14,2) AS balance
    FROM public.chart_of_accounts coa
    LEFT JOIN public.journal_lines jl ON jl.account_id = coa.id AND jl.restaurant_id = p_restaurant_id
    LEFT JOIN public.journal_entries je ON je.id = jl.journal_entry_id AND je.status IN ('posted','reversed') AND je.posting_date <= v_as_of
    WHERE coa.restaurant_id = p_restaurant_id AND coa.is_group = false AND coa.account_type = 'liability'
      AND (je.id IS NOT NULL)
    GROUP BY coa.code, coa.name_ar, coa.system_key
    HAVING COALESCE(SUM(jl.credit - jl.debit), 0) <> 0
    ORDER BY coa.code
  )
  SELECT COALESCE(jsonb_agg(to_jsonb(l) ORDER BY code), '[]'::jsonb), COALESCE(SUM(balance), 0)
  INTO v_liabilities, v_tot_liab
  FROM l;

  -- Equity accounts (normal credit: credit - debit; drawings are contra-equity so negative)
  WITH e AS (
    SELECT coa.code, coa.name_ar, coa.system_key,
           COALESCE(SUM(jl.credit - jl.debit), 0)::NUMERIC(14,2) AS balance
    FROM public.chart_of_accounts coa
    LEFT JOIN public.journal_lines jl ON jl.account_id = coa.id AND jl.restaurant_id = p_restaurant_id
    LEFT JOIN public.journal_entries je ON je.id = jl.journal_entry_id AND je.status IN ('posted','reversed') AND je.posting_date <= v_as_of
    WHERE coa.restaurant_id = p_restaurant_id AND coa.is_group = false AND coa.account_type = 'equity'
      AND (je.id IS NOT NULL)
    GROUP BY coa.code, coa.name_ar, coa.system_key
    HAVING COALESCE(SUM(jl.credit - jl.debit), 0) <> 0
    ORDER BY coa.code
  )
  SELECT COALESCE(jsonb_agg(to_jsonb(e) ORDER BY code), '[]'::jsonb), COALESCE(SUM(balance), 0)
  INTO v_equity, v_tot_eq_acct
  FROM e;

  -- Cumulative unclosed Net Income (Revenue - Expenses up to v_as_of)
  SELECT COALESCE(SUM(jl.credit - jl.debit), 0)::NUMERIC(14,2)
  INTO v_net_income
  FROM public.journal_lines jl
  JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts coa ON coa.id = jl.account_id
  WHERE jl.restaurant_id = p_restaurant_id
    AND je.status IN ('posted', 'reversed')
    AND je.posting_date <= v_as_of
    AND coa.account_type IN ('revenue', 'expense');

  v_tot_equity := ROUND(v_tot_eq_acct + v_net_income, 2);

  RETURN jsonb_build_object(
    'ok', true,
    'as_of_date', v_as_of,
    'assets', v_assets,
    'total_assets', v_tot_assets,
    'liabilities', v_liabilities,
    'total_liabilities', v_tot_liab,
    'equity', v_equity,
    'current_net_income', v_net_income,
    'total_equity', v_tot_equity,
    'total_liabilities_and_equity', ROUND(v_tot_liab + v_tot_equity, 2),
    'difference', ROUND(v_tot_assets - (v_tot_liab + v_tot_equity), 2),
    'is_balanced', (v_tot_assets = ROUND(v_tot_liab + v_tot_equity, 2))
  );
END;
$$;

-- ============================================================================
-- 5. AUDIT RECONCILIATION REPORT (مطابقة المخزون + العهدة + الموردين + السيولة)
-- ============================================================================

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
  v_as_of        DATE := COALESCE(p_as_of_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_gl_cash      NUMERIC(14,2) := 0;
  v_gl_bank      NUMERIC(14,2) := 0;
  v_gl_inv       NUMERIC(14,2) := 0;
  v_sub_inv      NUMERIC(14,2) := 0;
  v_gl_cod       NUMERIC(14,2) := 0;
  v_sub_cod      NUMERIC(14,2) := 0;
  v_gl_ap        NUMERIC(14,2) := 0;
  v_sub_ap       NUMERIC(14,2) := 0;
  v_courier_rows JSONB := '[]'::jsonb;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: عرض تقرير المطابقة المالية يتطلب صلاحية المالك أو المدير';
  END IF;

  -- General Ledger balances up to v_as_of
  SELECT
    COALESCE(SUM(CASE WHEN coa.system_key = 'CASH'           THEN jl.debit - jl.credit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'BANK'           THEN jl.debit - jl.credit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'INVENTORY'      THEN jl.debit - jl.credit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'COD_RECEIVABLE' THEN jl.debit - jl.credit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'AP_SUPPLIERS'   THEN jl.credit - jl.debit ELSE 0 END), 0)
  INTO v_gl_cash, v_gl_bank, v_gl_inv, v_gl_cod, v_gl_ap
  FROM public.journal_lines jl
  JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts coa ON coa.id = jl.account_id
  WHERE jl.restaurant_id = p_restaurant_id
    AND je.status IN ('posted', 'reversed')
    AND je.posting_date <= v_as_of;

  -- Sub-ledger 1: IAS 2 Inventory Valuation from product_variants
  SELECT COALESCE(SUM(ROUND(stock_qty * moving_avg_cost, 2)), 0)::NUMERIC(14,2)
  INTO v_sub_inv
  FROM public.product_variants
  WHERE restaurant_id = p_restaurant_id;

  -- Sub-ledger 2: Unsettled Posted COD Orders
  SELECT COALESCE(SUM(GREATEST(0, ROUND(
    COALESCE(subtotal_amount, 0) + COALESCE(delivery_fee, 0)
    - COALESCE(discount_amount, 0) - COALESCE(deposit_paid, 0)
    - COALESCE(returned_amount, 0), 2
  ))), 0)::NUMERIC(14,2)
  INTO v_sub_cod
  FROM public.orders
  WHERE restaurant_id = p_restaurant_id
    AND sales_journal_entry_id IS NOT NULL
    AND cod_settled = false
    AND payment_method = 'cod'
    AND service_date <= v_as_of;

  -- Per-courier COD breakdown
  WITH cb AS (
    SELECT
      c.id AS courier_id,
      c.full_name AS courier_name,
      COUNT(o.id)::INTEGER AS unsettled_orders,
      COALESCE(SUM(GREATEST(0, ROUND(
        COALESCE(o.subtotal_amount, 0) + COALESCE(o.delivery_fee, 0)
        - COALESCE(o.discount_amount, 0) - COALESCE(o.deposit_paid, 0)
        - COALESCE(o.returned_amount, 0), 2
      ))), 0)::NUMERIC(14,2) AS cod_pending
    FROM public.couriers c
    LEFT JOIN public.orders o
      ON o.courier_id = c.id
     AND o.restaurant_id = p_restaurant_id
     AND o.sales_journal_entry_id IS NOT NULL
     AND o.cod_settled = false
     AND o.payment_method = 'cod'
     AND o.service_date <= v_as_of
    WHERE c.restaurant_id = p_restaurant_id
    GROUP BY c.id, c.full_name
    ORDER BY cod_pending DESC, c.full_name ASC
  )
  SELECT COALESCE(jsonb_agg(to_jsonb(cb)), '[]'::jsonb)
  INTO v_courier_rows
  FROM cb;

  -- Sub-ledger 3: Open Supplier Purchase Invoices
  SELECT COALESCE(SUM(balance_due), 0)::NUMERIC(14,2)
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
      'total_liquidity', ROUND(v_gl_cash + v_gl_bank, 2)
    ),
    'inventory', jsonb_build_object(
      'gl_balance', v_gl_inv,
      'subledger_valuation', v_sub_inv,
      'variance', ROUND(v_gl_inv - v_sub_inv, 2),
      'is_reconciled', (v_gl_inv = v_sub_inv)
    ),
    'cod', jsonb_build_object(
      'gl_balance', v_gl_cod,
      'unsettled_orders_total', v_sub_cod,
      'variance', ROUND(v_gl_cod - v_sub_cod, 2),
      'is_reconciled', (v_gl_cod = v_sub_cod),
      'couriers', v_courier_rows
    ),
    'suppliers_ap', jsonb_build_object(
      'gl_balance', v_gl_ap,
      'open_invoices_total', v_sub_ap,
      'variance', ROUND(v_gl_ap - v_sub_ap, 2),
      'is_reconciled', (v_gl_ap = v_sub_ap)
    )
  );
END;
$$;

-- ============================================================================
-- 6. STRICT LEAST-PRIVILEGE GRANTS (ZERO anon ACCESS)
-- ============================================================================

REVOKE ALL ON FUNCTION public.get_trial_balance(UUID, DATE, DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_trial_balance(UUID, DATE, DATE) TO authenticated;

REVOKE ALL ON FUNCTION public.get_general_ledger(UUID, TEXT, DATE, DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_general_ledger(UUID, TEXT, DATE, DATE) TO authenticated;

REVOKE ALL ON FUNCTION public.get_income_statement(UUID, DATE, DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_income_statement(UUID, DATE, DATE) TO authenticated;

REVOKE ALL ON FUNCTION public.get_balance_sheet(UUID, DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_balance_sheet(UUID, DATE) TO authenticated;

REVOKE ALL ON FUNCTION public.get_reconciliation_report(UUID, DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_reconciliation_report(UUID, DATE) TO authenticated;

COMMIT;
