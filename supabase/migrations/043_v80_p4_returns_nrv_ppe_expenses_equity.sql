-- ============================================================================
-- Migration 043: v8.0.0 Phase 4 (P4) — Damaged vs. Restockable Returns,
-- Customer Wallets (2125), Inventory NRV Write-Down (IAS 2.9), Dynamic OpEx &
-- Accrued Expenses (2130), PPE Fixed Assets & Depreciation/Disposal (IAS 16),
-- Comprehensive Opening Voucher & Dynamic Owner Equity/Drawings
-- ============================================================================
-- Strictly Append-Only & 100% Idempotent (PostgreSQL 15 / Supabase).
-- Currency: LYD NUMERIC(15,3) | Timezone: Africa/Tripoli | 0 Unindexed FKs.
-- Zero Hardcoding via treasuries/payment_methods | 100% Backwards Compatible.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- PART A: COA Additions (IAS 16 Disposal Gain/Loss), Entry Types & Reversal Guards
-- ----------------------------------------------------------------------------

-- 1. Extend seed_default_coa with IAS 16 Disposal Gain (4310) & Loss (5295)
CREATE OR REPLACE FUNCTION public.seed_default_coa(p_restaurant_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_assets_id      UUID;
  v_liab_id        UUID;
  v_equity_id      UUID;
  v_rev_id         UUID;
  v_exp_id         UUID;
  v_inserted_count INTEGER := 0;
BEGIN
  IF (select auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: يتطلب صلاحية المالك أو المدير لتهيئة دليل الحسابات';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.restaurants WHERE id = p_restaurant_id) THEN
    RAISE EXCEPTION 'STORE_NOT_FOUND: المتجر غير موجود';
  END IF;

  -- Root Group Accounts (Level 1)
  INSERT INTO public.chart_of_accounts (restaurant_id, code, name_ar, name_en, account_type, normal_balance, is_group, is_system, system_key)
  VALUES
    (p_restaurant_id, '1000', 'الأصول',             'Assets',      'asset',     'debit',  true, true, 'GRP_ASSETS'),
    (p_restaurant_id, '2000', 'الالتزامات',         'Liabilities', 'liability', 'credit', true, true, 'GRP_LIABILITIES'),
    (p_restaurant_id, '3000', 'حقوق الملكية',       'Equity',      'equity',    'credit', true, true, 'GRP_EQUITY'),
    (p_restaurant_id, '4000', 'الإيرادات',          'Revenue',     'revenue',   'credit', true, true, 'GRP_REVENUE'),
    (p_restaurant_id, '5000', 'التكاليف والمصاريف', 'Expenses',    'expense',   'debit',  true, true, 'GRP_EXPENSES')
  ON CONFLICT (restaurant_id, code) DO NOTHING;

  SELECT id INTO v_assets_id FROM public.chart_of_accounts WHERE restaurant_id = p_restaurant_id AND code = '1000';
  SELECT id INTO v_liab_id   FROM public.chart_of_accounts WHERE restaurant_id = p_restaurant_id AND code = '2000';
  SELECT id INTO v_equity_id FROM public.chart_of_accounts WHERE restaurant_id = p_restaurant_id AND code = '3000';
  SELECT id INTO v_rev_id    FROM public.chart_of_accounts WHERE restaurant_id = p_restaurant_id AND code = '4000';
  SELECT id INTO v_exp_id    FROM public.chart_of_accounts WHERE restaurant_id = p_restaurant_id AND code = '5000';

  -- Leaf Posting Accounts (Level 2 — IFRS / IAS 2 / IAS 16 Libyan Retail Standard)
  INSERT INTO public.chart_of_accounts (
    restaurant_id, code, name_ar, name_en, account_type, normal_balance,
    is_contra, parent_id, is_group, is_system, system_key
  )
  VALUES
    -- Assets (Current & Non-Current)
    (p_restaurant_id, '1110', 'الصندوق الرئيسي (كاش)',               'Main Cash Treasury',          'asset',     'debit',  false, v_assets_id, false, true, 'CASH'),
    (p_restaurant_id, '1111', 'درج الكاشير (نقطة البيع)',            'POS Cash Drawer',             'asset',     'debit',  false, v_assets_id, false, true, 'CASH_DRAWER'),
    (p_restaurant_id, '1120', 'المصرف / التحويلات البنكية',          'Bank Account',                'asset',     'debit',  false, v_assets_id, false, true, 'BANK'),
    (p_restaurant_id, '1129', 'حساب تسوية وسيط للمدفوعات الإلكترونية','Payment Gateway Clearing',    'asset',     'debit',  false, v_assets_id, false, true, 'PAYMENT_CLEARING'),
    (p_restaurant_id, '1130', 'عهدة المناديب (تحصيل COD)',           'Courier COD Receivable',      'asset',     'debit',  false, v_assets_id, false, true, 'COD_RECEIVABLE'),
    (p_restaurant_id, '1140', 'ذمم العملاء',                         'Accounts Receivable',         'asset',     'debit',  false, v_assets_id, false, true, 'AR_CUSTOMERS'),
    (p_restaurant_id, '1150', 'دفعات مقدمة للموردين',                'Supplier Advances',           'asset',     'debit',  false, v_assets_id, false, true, 'SUPPLIER_ADVANCES'),
    (p_restaurant_id, '1160', 'عُهد وسلف الموظفين',                  'Employee Custodies & Adv.',   'asset',     'debit',  false, v_assets_id, false, true, 'EMPLOYEE_CUSTODIES'),
    (p_restaurant_id, '1170', 'مصروفات مدفوعة مقدماً',               'Prepaid Expenses',            'asset',     'debit',  false, v_assets_id, false, true, 'PREPAID_EXPENSES'),
    (p_restaurant_id, '1200', 'المخزون السلعي (IAS 2)',              'Merchandise Inventory',       'asset',     'debit',  false, v_assets_id, false, true, 'INVENTORY'),
    (p_restaurant_id, '1510', 'أثاث وتجهيزات المتجر (IAS 16)',       'Store Furniture & Fixtures',  'asset',     'debit',  false, v_assets_id, false, true, 'PPE_FURNITURE'),
    (p_restaurant_id, '1520', 'أجهزة وحواسيب ونقاط بيع (IAS 16)',    'POS & IT Equipment',          'asset',     'debit',  false, v_assets_id, false, true, 'PPE_EQUIPMENT'),
    (p_restaurant_id, '1530', 'ديكورات وتحسينات العقار (IAS 16)',    'Leasehold Improvements',      'asset',     'debit',  false, v_assets_id, false, true, 'PPE_LEASEHOLD'),
    (p_restaurant_id, '1590', 'مجمع إهلاك الأصول الثابتة (IAS 16)',  'Accumulated Depreciation',    'asset',     'credit', true,  v_assets_id, false, true, 'ACCUM_DEPRECIATION'),
    -- Liabilities
    (p_restaurant_id, '2110', 'ذمم الموردين',                        'Accounts Payable',            'liability', 'credit', false, v_liab_id,   false, true, 'AP_SUPPLIERS'),
    (p_restaurant_id, '2120', 'عربون ودفعات مقدمة من الزبائن',       'Customer Deposits',           'liability', 'credit', false, v_liab_id,   false, true, 'CUSTOMER_DEPOSITS'),
    (p_restaurant_id, '2125', 'أرصدة ومحافظ العملاء',                'Customer Store Wallets',      'liability', 'credit', false, v_liab_id,   false, true, 'CUSTOMER_WALLETS'),
    (p_restaurant_id, '2130', 'مصاريف مستحقة الدفع',                 'Accrued Expenses',            'liability', 'credit', false, v_liab_id,   false, true, 'ACCRUED_EXPENSES'),
    (p_restaurant_id, '2140', 'أمانات شركات ومناديب التوصيل',        'Courier Delivery Payable',    'liability', 'credit', false, v_liab_id,   false, true, 'COURIER_PAYABLE'),
    (p_restaurant_id, '2160', 'ضريبة مبيعات مستحقة (جاهز مستقبلاً)', 'Sales Tax / VAT Payable',     'liability', 'credit', false, v_liab_id,   false, true, 'SALES_TAX_PAYABLE'),
    (p_restaurant_id, '2210', 'جاري المالك / الشركاء',               'Owner / Partner Current Acct','liability', 'credit', false, v_liab_id,   false, true, 'OWNER_CURRENT_ACCOUNT'),
    -- Equity
    (p_restaurant_id, '3100', 'رأس المال',                           'Owner Capital',               'equity',    'credit', false, v_equity_id, false, true, 'OWNER_CAPITAL'),
    (p_restaurant_id, '3200', 'الأرباح المحتجزة',                    'Retained Earnings',           'equity',    'credit', false, v_equity_id, false, true, 'RETAINED_EARNINGS'),
    (p_restaurant_id, '3300', 'مسحوبات المالك',                      'Owner Drawings',              'equity',    'debit',  true,  v_equity_id, false, true, 'OWNER_DRAWINGS'),
    -- Revenue
    (p_restaurant_id, '4100', 'إيراد المبيعات',                      'Sales Revenue',               'revenue',   'credit', false, v_rev_id,    false, true, 'SALES_REVENUE'),
    (p_restaurant_id, '4110', 'مردودات ومسموحات المبيعات',           'Sales Returns & Allowances',  'revenue',   'debit',  true,  v_rev_id,    false, true, 'SALES_RETURNS'),
    (p_restaurant_id, '4120', 'خصومات المبيعات والكوبونات',          'Sales Discounts',             'revenue',   'debit',  true,  v_rev_id,    false, true, 'SALES_DISCOUNTS'),
    (p_restaurant_id, '4200', 'إيراد خدمات التوصيل والشحن',          'Delivery Revenue',            'revenue',   'credit', false, v_rev_id,    false, true, 'DELIVERY_REVENUE'),
    (p_restaurant_id, '4300', 'خصم نقدي مكتسب من الموردين',          'Purchase Cash Discounts',     'revenue',   'credit', false, v_rev_id,    false, true, 'PURCHASE_CASH_DISCOUNT'),
    (p_restaurant_id, '4310', 'أرباح استبعاد أصول ثابتة (IAS 16)',   'Gain on Disposal of PPE',     'revenue',   'credit', false, v_rev_id,    false, true, 'GAIN_ON_DISPOSAL'),
    -- Expenses & COGS
    (p_restaurant_id, '5100', 'تكلفة البضاعة المباعة (COGS)',        'Cost of Goods Sold',          'expense',   'debit',  false, v_exp_id,    false, true, 'COGS'),
    (p_restaurant_id, '5110', 'فروقات الجرد والعجز والتالف',         'Inventory Shrinkage & Adj.',  'expense',   'debit',  false, v_exp_id,    false, true, 'INVENTORY_ADJUSTMENT'),
    (p_restaurant_id, '5115', 'فروق صندوق الكاشير (عجز/زيادة)',      'Cashier Shift Short / Over',  'expense',   'debit',  false, v_exp_id,    false, true, 'CASH_SHORT_OVER'),
    (p_restaurant_id, '5210', 'مصاريف التغليف والشحن',               'Packaging & Shipping OpEx',   'expense',   'debit',  false, v_exp_id,    false, true, 'OPEX_PACKAGING'),
    (p_restaurant_id, '5220', 'مصاريف التسويق والإعلانات',           'Marketing & Ads OpEx',        'expense',   'debit',  false, v_exp_id,    false, true, 'OPEX_MARKETING'),
    (p_restaurant_id, '5230', 'مصروف الإيجار',                       'Rent Expense',                'expense',   'debit',  false, v_exp_id,    false, true, 'OPEX_RENT'),
    (p_restaurant_id, '5240', 'مصروف الرواتب والأجور',               'Salaries & Wages Expense',    'expense',   'debit',  false, v_exp_id,    false, true, 'OPEX_SALARIES'),
    (p_restaurant_id, '5250', 'عمولات بنكية وبوابات دفع',            'Bank & Payment Gateway Fees', 'expense',   'debit',  false, v_exp_id,    false, true, 'OPEX_BANK_FEES'),
    (p_restaurant_id, '5260', 'كهرباء ومياه وإنترنت ومرافق',         'Utilities & Telecom Expense', 'expense',   'debit',  false, v_exp_id,    false, true, 'OPEX_UTILITIES'),
    (p_restaurant_id, '5270', 'مصروف الصيانة والتشغيل',              'Maintenance Expense',         'expense',   'debit',  false, v_exp_id,    false, true, 'OPEX_MAINTENANCE'),
    (p_restaurant_id, '5280', 'مصروف إهلاك الأصول الثابتة (IAS 16)', 'Depreciation Expense',        'expense',   'debit',  false, v_exp_id,    false, true, 'OPEX_DEPRECIATION'),
    (p_restaurant_id, '5290', 'مصاريف تشغيلية وإدارية عامة',         'General Operating Expenses',  'expense',   'debit',  false, v_exp_id,    false, true, 'OPEX_GENERAL'),
    (p_restaurant_id, '5295', 'خسائر استبعاد أصول ثابتة (IAS 16)',   'Loss on Disposal of PPE',     'expense',   'debit',  false, v_exp_id,    false, true, 'LOSS_ON_DISPOSAL')
  ON CONFLICT (restaurant_id, code) DO NOTHING;

  SELECT COUNT(*) INTO v_inserted_count
  FROM public.chart_of_accounts
  WHERE restaurant_id = p_restaurant_id;

  RETURN jsonb_build_object(
    'ok', true,
    'restaurant_id', p_restaurant_id,
    'accounts_count', v_inserted_count
  );
END;
$$;

-- 2. Expand journal_entries.entry_type CHECK for P4 operational types
DO $$
DECLARE
  v_con RECORD;
BEGIN
  FOR v_con IN
    SELECT conname
    FROM pg_constraint
    WHERE conrelid = 'public.journal_entries'::regclass
      AND contype = 'c'
      AND pg_get_constraintdef(oid) ILIKE '%entry_type%'
  LOOP
    EXECUTE format('ALTER TABLE public.journal_entries DROP CONSTRAINT IF EXISTS %I', v_con.conname);
  END LOOP;

  ALTER TABLE public.journal_entries
    ADD CONSTRAINT chk_journal_entries_entry_type CHECK (entry_type IN (
      'manual', 'opening', 'sale', 'sales_return', 'exchange',
      'purchase', 'purchase_return', 'landed_cost', 'cod_settlement',
      'expense', 'inventory_adjustment', 'nrv_writedown', 'payment',
      'ar_payment', 'treasury_transfer', 'clearing_settlement',
      'shift_variance', 'wallet_transaction',
      'ppe_acquisition', 'depreciation', 'ppe_disposal',
      'accrual', 'accrual_settlement',
      'equity_drawing', 'equity_capital', 'closing', 'reversal'
    ));
END $$;

-- 3. Update post_journal_entry role matrix for P4 entry types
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
  IF p_entry_type IN (
    'manual', 'opening', 'closing', 'inventory_adjustment',
    'landed_cost', 'ppe_acquisition', 'depreciation', 'ppe_disposal',
    'accrual', 'accrual_settlement', 'equity_drawing', 'equity_capital',
    'nrv_writedown'
  ) THEN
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

  SELECT COALESCE(NULLIF(btrim(currency_code), ''), 'LYD')
  INTO v_currency
  FROM public.restaurants
  WHERE id = p_restaurant_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'STORE_NOT_FOUND: المتجر غير موجود';
  END IF;

  v_period_id    := public.ensure_fiscal_period(p_restaurant_id, p_posting_date);
  v_entry_number := public.next_accounting_number(p_restaurant_id, 'JE', EXTRACT(YEAR FROM p_posting_date)::INTEGER);

  INSERT INTO public.journal_entries (
    restaurant_id, entry_number, fiscal_period_id, posting_date,
    entry_type, status, description, reference_table, reference_id,
    currency_code, idempotency_key, created_by
  )
  VALUES (
    p_restaurant_id, v_entry_number, v_period_id, p_posting_date,
    p_entry_type, 'posted', COALESCE(btrim(p_description), ''),
    p_reference_table, p_reference_id, v_currency, v_idem, (select auth.uid())
  )
  RETURNING id INTO v_entry_id;

  FOR v_line IN SELECT * FROM jsonb_array_elements(p_lines)
  LOOP
    v_line_no := v_line_no + 1;
    v_debit   := ROUND(COALESCE((v_line->>'debit')::NUMERIC, 0), 3);
    v_credit  := ROUND(COALESCE((v_line->>'credit')::NUMERIC, 0), 3);

    IF v_debit < 0 OR v_credit < 0 OR (v_debit = 0 AND v_credit = 0) OR (v_debit > 0 AND v_credit > 0) THEN
      RAISE EXCEPTION 'INVALID_JOURNAL_LINE: السطر (%) يحتوي على قيم مدين/دائن غير صالحة (مدين=%, دائن=%)', v_line_no, v_debit, v_credit;
    END IF;

    v_account_id := NULL;
    IF NULLIF(v_line->>'account_id', '') IS NOT NULL THEN
      SELECT id INTO v_account_id
      FROM public.chart_of_accounts
      WHERE id = (v_line->>'account_id')::UUID
        AND restaurant_id = p_restaurant_id
        AND is_active = true
        AND is_group = false;
    ELSIF NULLIF(v_line->>'system_key', '') IS NOT NULL THEN
      SELECT id INTO v_account_id
      FROM public.chart_of_accounts
      WHERE restaurant_id = p_restaurant_id
        AND system_key = v_line->>'system_key'
        AND is_active = true
        AND is_group = false
      LIMIT 1;
    ELSIF NULLIF(v_line->>'account_code', '') IS NOT NULL THEN
      SELECT id INTO v_account_id
      FROM public.chart_of_accounts
      WHERE restaurant_id = p_restaurant_id
        AND code = v_line->>'account_code'
        AND is_active = true
        AND is_group = false
      LIMIT 1;
    END IF;

    IF v_account_id IS NULL THEN
      RAISE EXCEPTION 'ACCOUNT_NOT_FOUND: الحساب في السطر (%) غير موجود أو غير نشط أو حساب تجميعي (%)',
        v_line_no, COALESCE(v_line->>'account_id', v_line->>'system_key', v_line->>'account_code', 'NULL');
    END IF;

    INSERT INTO public.journal_lines (
      restaurant_id, journal_entry_id, line_no, account_id,
      debit, credit, party_type, party_id, memo
    )
    VALUES (
      p_restaurant_id, v_entry_id, v_line_no, v_account_id,
      v_debit, v_credit,
      NULLIF(v_line->>'party_type', ''),
      CASE WHEN NULLIF(v_line->>'party_id', '') IS NOT NULL THEN (v_line->>'party_id')::UUID ELSE NULL END,
      COALESCE(v_line->>'memo', '')
    );

    v_total_debit  := v_total_debit + v_debit;
    v_total_credit := v_total_credit + v_credit;
  END LOOP;

  IF v_total_debit <= 0 OR v_total_debit <> v_total_credit THEN
    RAISE EXCEPTION 'UNBALANCED_JOURNAL_ENTRY: القيد غير متوازن (مجموع المدين=% د.ل، مجموع الدائن=% د.ل)', v_total_debit, v_total_credit;
  END IF;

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

-- 4. Extend reverse_journal_entry to protect all P4 operational subledgers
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

  IF (SELECT auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(v_orig.restaurant_id, ARRAY['owner']) THEN
    RAISE EXCEPTION 'FORBIDDEN: عكس القيود المحاسبية مقتصر على المالك فقط';
  END IF;

  IF v_orig.status <> 'posted' OR v_orig.reversal_entry_id IS NOT NULL THEN
    RAISE EXCEPTION 'ALREADY_REVERSED: القيد (%) معكوس مسبقاً أو غير مرحّل', v_orig.entry_number;
  END IF;

  IF COALESCE(LOWER(v_orig.entry_type), '') IN (
       'sale', 'sales', 'sales_return', 'return', 'exchange',
       'cod_settlement', 'purchase', 'purchase_return', 'landed_cost',
       'inventory_adj', 'inventory_adjustment', 'nrv_writedown',
       'opening', 'failed_delivery', 'treasury_transfer', 'clearing_settlement',
       'shift_variance', 'wallet_transaction',
       'ppe_acquisition', 'depreciation', 'ppe_disposal',
       'accrual', 'accrual_settlement', 'ar_payment'
     )
     OR COALESCE(LOWER(v_orig.reference_table), '') IN (
       'orders', 'order_payments', 'returns', 'courier_settlements',
       'purchase_invoices', 'purchase_landed_costs',
       'inventory_adjustments', 'inventory_nrv_writedowns',
       'supplier_payments', 'supplier_advances', 'supplier_advance_applications',
       'treasury_transfers', 'customer_payments', 'customer_wallet_transactions',
       'cashier_shifts', 'fixed_assets', 'fixed_asset_depreciations',
       'accrued_expense_settlements'
     )
  THEN
    RAISE EXCEPTION 'SUBLEDGER_REVERSAL_FORBIDDEN: لا يمكن عكس قيد مرتبط بسجل تشغيلي (% / %) مباشرة من دفتر اليومية — استخدم الشاشة التشغيلية المختصة للحفاظ على تطابق الدفاتر الفرعية',
      COALESCE(v_orig.entry_type, '—'), COALESCE(v_orig.reference_table, '—');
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
    v_orig.id, v_orig.currency_code, (SELECT auth.uid())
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
    v_orig.restaurant_id, (SELECT auth.uid()), 'journal_entries', v_rev_id, 'INSERT',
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

-- ----------------------------------------------------------------------------
-- PART B: Customer Store Wallets Subledger (2125) & Damaged/Restockable Returns
-- ----------------------------------------------------------------------------

-- 1. Customer Wallets table (Subledger matching GL 2125 CUSTOMER_WALLETS)
CREATE TABLE IF NOT EXISTS public.customer_wallets (
  id             UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id  UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  customer_phone TEXT NOT NULL,
  customer_name  TEXT NOT NULL DEFAULT '',
  balance        NUMERIC(15,3) NOT NULL DEFAULT 0 CHECK (balance >= 0),
  created_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT uq_customer_wallets_phone UNIQUE (restaurant_id, customer_phone)
);

CREATE INDEX IF NOT EXISTS idx_customer_wallets_rest ON public.customer_wallets (restaurant_id);

CREATE OR REPLACE FUNCTION public.guard_customer_wallets_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'IMMUTABLE_CUSTOMER_WALLET: لا يمكن حذف محفظة عميل مسجلة في النظام المحاسبي';
  END IF;
  IF TG_OP = 'UPDATE' THEN
    IF NEW.restaurant_id IS DISTINCT FROM OLD.restaurant_id
       OR NEW.customer_phone IS DISTINCT FROM OLD.customer_phone THEN
      RAISE EXCEPTION 'IMMUTABLE_CUSTOMER_WALLET: لا يمكن تغيير المتجر أو رقم هاتف محفظة العميل';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_customer_wallets_guard ON public.customer_wallets;
CREATE TRIGGER trg_customer_wallets_guard
  BEFORE UPDATE OR DELETE ON public.customer_wallets
  FOR EACH ROW EXECUTE FUNCTION public.guard_customer_wallets_mutation();

ALTER TABLE public.customer_wallets ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS customer_wallets_staff_select ON public.customer_wallets;
CREATE POLICY customer_wallets_staff_select ON public.customer_wallets
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier']));

REVOKE ALL ON TABLE public.customer_wallets FROM PUBLIC, anon;
REVOKE INSERT, UPDATE, DELETE ON TABLE public.customer_wallets FROM authenticated;
GRANT SELECT ON TABLE public.customer_wallets TO authenticated;

-- 2. Immutable Customer Wallet Transactions ledger
CREATE TABLE IF NOT EXISTS public.customer_wallet_transactions (
  id                UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id     UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  wallet_id         UUID NOT NULL REFERENCES public.customer_wallets(id) ON DELETE RESTRICT,
  tx_number         TEXT NOT NULL,
  tx_date           DATE NOT NULL,
  tx_type           TEXT NOT NULL CHECK (tx_type IN ('return_credit', 'deposit_topup', 'order_redemption', 'cash_refund')),
  amount            NUMERIC(15,3) NOT NULL CHECK (amount > 0),
  signed_delta      NUMERIC(15,3) NOT NULL CHECK (signed_delta <> 0),
  balance_after     NUMERIC(15,3) NOT NULL CHECK (balance_after >= 0),
  order_id          UUID REFERENCES public.orders(id) ON DELETE RESTRICT,
  return_id         UUID REFERENCES public.returns(id) ON DELETE RESTRICT,
  payment_method_id UUID REFERENCES public.payment_methods(id) ON DELETE RESTRICT,
  treasury_id       UUID REFERENCES public.treasuries(id) ON DELETE RESTRICT,
  journal_entry_id  UUID NOT NULL REFERENCES public.journal_entries(id) ON DELETE RESTRICT,
  notes             TEXT NOT NULL DEFAULT '',
  idempotency_key   TEXT,
  created_by        UUID,
  created_at        TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_cwt_rest_id     ON public.customer_wallet_transactions (restaurant_id);
CREATE INDEX IF NOT EXISTS idx_cwt_wallet_id   ON public.customer_wallet_transactions (wallet_id);
CREATE INDEX IF NOT EXISTS idx_cwt_order_id    ON public.customer_wallet_transactions (order_id);
CREATE INDEX IF NOT EXISTS idx_cwt_return_id   ON public.customer_wallet_transactions (return_id);
CREATE INDEX IF NOT EXISTS idx_cwt_pm_id       ON public.customer_wallet_transactions (payment_method_id);
CREATE INDEX IF NOT EXISTS idx_cwt_treasury_id ON public.customer_wallet_transactions (treasury_id);
CREATE INDEX IF NOT EXISTS idx_cwt_je_id       ON public.customer_wallet_transactions (journal_entry_id);

CREATE UNIQUE INDEX IF NOT EXISTS uq_cwt_number
  ON public.customer_wallet_transactions (restaurant_id, tx_number);
CREATE UNIQUE INDEX IF NOT EXISTS uq_cwt_idempotency
  ON public.customer_wallet_transactions (restaurant_id, idempotency_key)
  WHERE idempotency_key IS NOT NULL;

CREATE OR REPLACE FUNCTION public.guard_customer_wallet_tx_immutable()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  RAISE EXCEPTION 'IMMUTABLE_WALLET_TX: لا يمكن تعديل أو حذف حركة محفظة عميل مرحّلة (%)', COALESCE(OLD.tx_number, OLD.id::text);
END;
$$;

DROP TRIGGER IF EXISTS trg_customer_wallet_tx_immutable ON public.customer_wallet_transactions;
CREATE TRIGGER trg_customer_wallet_tx_immutable
  BEFORE UPDATE OR DELETE ON public.customer_wallet_transactions
  FOR EACH ROW EXECUTE FUNCTION public.guard_customer_wallet_tx_immutable();

ALTER TABLE public.customer_wallet_transactions ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS customer_wallet_tx_staff_select ON public.customer_wallet_transactions;
CREATE POLICY customer_wallet_tx_staff_select ON public.customer_wallet_transactions
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier']));

REVOKE ALL ON TABLE public.customer_wallet_transactions FROM PUBLIC, anon;
REVOKE INSERT, UPDATE, DELETE ON TABLE public.customer_wallet_transactions FROM authenticated;
GRANT SELECT ON TABLE public.customer_wallet_transactions TO authenticated;

-- 3. Expand public.returns for damaged vs restockable + dynamic refund treasury + wallet link
ALTER TABLE public.returns
  ADD COLUMN IF NOT EXISTS item_condition        TEXT NOT NULL DEFAULT 'restockable'
    CHECK (item_condition IN ('restockable', 'damaged')),
  ADD COLUMN IF NOT EXISTS refund_treasury_id    UUID REFERENCES public.treasuries(id) ON DELETE RESTRICT,
  ADD COLUMN IF NOT EXISTS wallet_transaction_id UUID REFERENCES public.customer_wallet_transactions(id) ON DELETE RESTRICT;

CREATE INDEX IF NOT EXISTS idx_returns_refund_treasury_id ON public.returns (refund_treasury_id);
CREATE INDEX IF NOT EXISTS idx_returns_wallet_tx_id       ON public.returns (wallet_transaction_id);

-- 4. Upgrade public.post_return_or_exchange_accounting (100% backwards compatible)
-- 12-arg overload (params 1..10 required so 9-arg v7.x signature remains unambiguous)
CREATE OR REPLACE FUNCTION public.post_return_or_exchange_accounting(
  p_order_item_id            UUID,
  p_mode                     TEXT,
  p_qty                      INTEGER,
  p_restock                  BOOLEAN,
  p_exchange_variant_id      UUID,
  p_refund_method            TEXT,
  p_reason                   TEXT,
  p_posting_date             DATE,
  p_idempotency_key          TEXT,
  p_item_condition           TEXT,
  p_refund_payment_method_id UUID DEFAULT NULL,
  p_refund_treasury_id       UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_lookup                RECORD;
  v_existing              RECORD;
  v_oi                    RECORD;
  v_ord                   RECORD;
  v_ret_var               RECORD;
  v_exc_var               RECORD;
  v_ch                    RECORD;
  v_remaining             INTEGER;
  v_order_remaining_qty   INTEGER := 0;
  v_already_reversed_disc NUMERIC(15,3) := 0;
  v_remaining_disc        NUMERIC(15,3) := 0;
  v_cod_remaining         NUMERIC(15,3) := 0;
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
  v_settle_mode           TEXT := LOWER(btrim(COALESCE(p_refund_method, 'cash')));
  v_settle_key            TEXT := NULL;
  v_settle_gl_id          UUID := NULL;
  v_refund_pm_id          UUID := NULL;
  v_refund_tr_id          UUID := NULL;
  v_party_type            TEXT := NULL;
  v_party_id              UUID := NULL;
  v_je_lines              JSONB := '[]'::jsonb;
  v_je_res                JSONB;
  v_entry_type            TEXT;
  v_ret_unit_cost         NUMERIC(14,4);
  v_ret_is_stocked        BOOLEAN := false;
  v_condition             TEXT;
  v_effective_restock     BOOLEAN;
  v_refund_out            NUMERIC(15,3) := 0;
  v_wallet_id             UUID := NULL;
  v_wallet_tx_id          UUID := NULL;
  v_wallet_tx_num         TEXT := NULL;
  v_wallet_phone          TEXT := NULL;
  v_wallet_bal            NUMERIC(15,3) := 0;
  v_ar_credit_applied     NUMERIC(15,3) := 0;
BEGIN
  IF p_mode NOT IN ('return', 'exchange') THEN
    RAISE EXCEPTION 'INVALID_MODE: نوع العملية يجب أن يكون return أو exchange';
  END IF;
  IF p_qty IS NULL OR p_qty <= 0 THEN
    RAISE EXCEPTION 'INVALID_QTY: الكمية يجب أن تكون أكبر من صفر';
  END IF;

  IF p_item_condition IS NOT NULL AND LOWER(btrim(p_item_condition)) NOT IN ('restockable', 'damaged') THEN
    RAISE EXCEPTION 'INVALID_CONDITION: حالة المرتجع يجب أن تكون restockable أو damaged';
  END IF;

  v_condition := COALESCE(
    NULLIF(LOWER(btrim(p_item_condition)), ''),
    CASE WHEN COALESCE(p_restock, true) THEN 'restockable' ELSE 'damaged' END
  );
  v_effective_restock := (COALESCE(p_restock, true) AND v_condition = 'restockable');

  -- Unlocked lookup to resolve order_id & variant_id before canonical lock order:
  -- Lock 1: public.orders -> Lock 2: public.product_variants (UUID ASC) -> Lock 3: public.order_items
  SELECT oi.order_id, oi.variant_id, o.restaurant_id AS ord_rest_id
  INTO v_lookup
  FROM public.order_items oi
  JOIN public.orders o ON o.id = oi.order_id
  WHERE oi.id = p_order_item_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ORDER_ITEM_NOT_FOUND: سطر الطلب غير موجود';
  END IF;

  IF (SELECT auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(v_lookup.ord_rest_id, ARRAY['owner', 'manager', 'cashier']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تنفيذ المرتجعات والاستبدال يتطلب صلاحية موظف مخوّل';
  END IF;

  -- Lock 1: public.orders
  SELECT * INTO v_ord
  FROM public.orders
  WHERE id = v_lookup.order_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ORDER_NOT_FOUND: الطلب غير موجود';
  END IF;

  -- Idempotency check serialized under the orders row lock
  IF p_idempotency_key IS NOT NULL THEN
    SELECT id, credit_note_number, journal_entry_id, refund_amount, item_condition, wallet_transaction_id
    INTO v_existing
    FROM public.returns
    WHERE restaurant_id = v_ord.restaurant_id
      AND idempotency_key = p_idempotency_key
    LIMIT 1;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'return_id', v_existing.id,
        'credit_note_number', v_existing.credit_note_number,
        'journal_entry_id', v_existing.journal_entry_id,
        'refund_amount', v_existing.refund_amount,
        'item_condition', v_existing.item_condition,
        'wallet_transaction_id', v_existing.wallet_transaction_id
      );
    END IF;
  END IF;

  IF v_ord.status IN ('cancelled', 'delivery_failed', 'failed_delivery') THEN
    RAISE EXCEPTION 'ORDER_CLOSED_FOR_RETURNS: لا يمكن تنفيذ مرتجع أو استبدال على طلب ملغى أو فشل توصيله (%)', v_ord.status;
  END IF;

  IF v_ord.sales_journal_entry_id IS NULL THEN
    RAISE EXCEPTION 'ORDER_NOT_POSTED: يجب ترحيل فاتورة المبيعات أولاً قبل إصدار إشعار دائن أو استبدال';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.journal_entries je
    WHERE je.id = v_ord.sales_journal_entry_id
      AND je.restaurant_id = v_ord.restaurant_id
      AND je.status = 'posted'
  ) THEN
    RAISE EXCEPTION 'ORDER_SALES_JE_NOT_POSTED: قيد مبيعات الطلب غير مرحّل أو تم عكسه مسبقاً (%)', v_ord.sales_journal_entry_id;
  END IF;

  IF p_mode = 'exchange' AND p_exchange_variant_id IS NULL THEN
    RAISE EXCEPTION 'EXCHANGE_VARIANT_REQUIRED: يجب تحديد الصنف البديل عند الاستبدال';
  END IF;

  -- Lock 2: public.product_variants in deterministic UUID ASC order
  IF p_mode = 'exchange' AND v_lookup.variant_id IS NOT NULL AND p_exchange_variant_id <> v_lookup.variant_id THEN
    v_first_lock  := LEAST(v_lookup.variant_id, p_exchange_variant_id);
    v_second_lock := GREATEST(v_lookup.variant_id, p_exchange_variant_id);
    PERFORM 1 FROM public.product_variants WHERE id = v_first_lock FOR UPDATE;
    PERFORM 1 FROM public.product_variants WHERE id = v_second_lock FOR UPDATE;
  ELSE
    IF v_lookup.variant_id IS NOT NULL THEN
      PERFORM 1 FROM public.product_variants WHERE id = v_lookup.variant_id FOR UPDATE;
    END IF;
    IF p_mode = 'exchange' AND (v_lookup.variant_id IS NULL OR p_exchange_variant_id <> v_lookup.variant_id) THEN
      PERFORM 1 FROM public.product_variants WHERE id = p_exchange_variant_id FOR UPDATE;
    END IF;
  END IF;

  -- Lock 3: public.order_items
  SELECT oi.*, v_ord.restaurant_id AS ord_rest_id
  INTO v_oi
  FROM public.order_items oi
  WHERE oi.id = p_order_item_id
    AND oi.order_id = v_ord.id
  FOR UPDATE OF oi;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ORDER_ITEM_NOT_FOUND: سطر الطلب غير موجود';
  END IF;

  v_remaining := v_oi.quantity - COALESCE(v_oi.returned_qty, 0);
  IF p_qty > v_remaining THEN
    RAISE EXCEPTION 'RETURN_QTY_EXCEEDS_SOLD: الكمية المطلوب إرجاعها (%) تتجاوز المتبقي من الصنف (%)', p_qty, v_remaining;
  END IF;

  SELECT * INTO v_ret_var
  FROM public.product_variants
  WHERE id = v_oi.variant_id AND restaurant_id = v_ord.restaurant_id;

  v_ret_is_stocked := (v_ret_var.id IS NOT NULL AND NOT COALESCE(v_ret_var.is_dynamic, false));

  IF NOT EXISTS (SELECT 1 FROM public.chart_of_accounts WHERE restaurant_id = v_ord.restaurant_id LIMIT 1) THEN
    RAISE EXCEPTION 'COA_NOT_INITIALIZED: يرجى تهيئة دليل الحسابات أولاً بصلاحية المالك أو المدير';
  END IF;

  v_post_date := COALESCE(p_posting_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);

  -- Resolve settlement channel (Zero-Hardcoding + Wallet 2125 + COD + AR + Dynamic Treasuries)
  IF v_settle_mode = 'cod' AND p_refund_treasury_id IS NULL AND p_refund_payment_method_id IS NULL THEN
    IF COALESCE(v_ord.cod_settled, false) IS TRUE THEN
      RAISE EXCEPTION 'COD_ALREADY_SETTLED: تمت تسوية عهدة المندوب لهذا الطلب مسبقاً؛ يرجى اختيار طريقة رد أخرى (cash أو bank أو wallet أو ar)';
    END IF;
    IF COALESCE(LOWER(v_ord.payment_method), '') <> 'cod' THEN
      RAISE EXCEPTION 'COD_NOT_APPLICABLE: لا يمكن تسوية المرتجع على عهدة المندوب لأن طريقة دفع الطلب هي (%) وليست cod', COALESCE(v_ord.payment_method, 'unknown');
    END IF;
    IF NOT EXISTS (
      SELECT 1
      FROM public.journal_lines jl
      JOIN public.chart_of_accounts coa ON coa.id = jl.account_id
      WHERE jl.journal_entry_id = v_ord.sales_journal_entry_id
        AND coa.system_key = 'COD_RECEIVABLE'
        AND jl.debit > 0
    ) THEN
      RAISE EXCEPTION 'COD_RECEIVABLE_NOT_FOUND: لا يوجد رصيد عهدة مندوب (COD) مرحّل على قيد مبيعات هذا الطلب';
    END IF;

    v_cod_remaining := GREATEST(0, ROUND(
      COALESCE(v_ord.total_amount, 0)
      - COALESCE(v_ord.deposit_paid, 0)
      + COALESCE(v_ord.cod_receivable_adjustment, 0),
      3
    ));
    v_settle_key := 'COD_RECEIVABLE';
    IF v_ord.courier_id IS NOT NULL THEN
      v_party_type := 'courier';
      v_party_id   := v_ord.courier_id;
    END IF;

  ELSIF v_settle_mode = 'ar' AND p_refund_treasury_id IS NULL AND p_refund_payment_method_id IS NULL THEN
    v_settle_key := 'AR_CUSTOMERS';

  ELSIF v_settle_mode = 'wallet' AND p_refund_treasury_id IS NULL AND p_refund_payment_method_id IS NULL THEN
    v_settle_key := 'CUSTOMER_WALLETS';

  ELSE
    -- Dynamic treasury / payment_method resolution (cash -> 1110, bank -> 1120, or any custom treasury/method)
    SELECT * INTO v_ch
    FROM public._resolve_purchase_payment_channel(
      v_ord.restaurant_id,
      COALESCE(NULLIF(v_settle_mode, ''), 'cash'),
      p_refund_payment_method_id,
      p_refund_treasury_id
    );
    IF v_ch.method_type = 'credit' OR v_ch.gl_account_id IS NULL THEN
      RAISE EXCEPTION 'INVALID_REFUND_METHOD: وسيلة رد المرتجع يجب أن ترتبط بخزينة أو حساب دفع صالح';
    END IF;
    v_settle_gl_id := v_ch.gl_account_id;
    v_refund_pm_id := v_ch.payment_method_id;
    v_refund_tr_id := v_ch.treasury_id;
  END IF;

  v_cn_number := public.next_accounting_number(
    v_ord.restaurant_id, 'CN', EXTRACT(YEAR FROM v_post_date)::INTEGER
  );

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
      AND r.status = 'completed'
      AND r.journal_entry_id IS NOT NULL;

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

  IF v_settle_key = 'COD_RECEIVABLE' AND p_mode = 'return' AND v_ret_price > v_cod_remaining THEN
    RAISE EXCEPTION 'COD_REFUND_EXCEEDS_RECEIVABLE: قيمة المرتجع (% د.ل) تتجاوز المتبقي من عهدة المندوب (% د.ل)؛ استخدم cash أو bank أو wallet أو ar', v_ret_price, v_cod_remaining;
  END IF;

  v_ret_unit_cost := COALESCE(NULLIF(v_oi.unit_cost_snapshot, 0), v_ret_var.moving_avg_cost, 0);
  v_ret_cost      := ROUND(p_qty * v_ret_unit_cost, 3);

  -- Restock only if restockable (NOT damaged) and stocked variant
  IF v_effective_restock AND v_ret_is_stocked THEN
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
    v_refund_out := v_ret_price;

    IF v_ret_price > 0 THEN
      IF v_settle_gl_id IS NOT NULL THEN
        v_je_lines := v_je_lines || jsonb_build_array(
          jsonb_build_object(
            'system_key', 'SALES_RETURNS', 'debit', v_ret_price, 'credit', 0,
            'memo', 'مردودات مبيعات صافية بعد الخصم — ' || v_cn_number
          ),
          jsonb_build_object(
            'account_id', v_settle_gl_id, 'debit', 0, 'credit', v_ret_price,
            'memo', 'رد قيمة المرتجع من الخزينة — ' || v_cn_number
          )
        );
      ELSE
        v_je_lines := v_je_lines || jsonb_build_array(
          jsonb_build_object(
            'system_key', 'SALES_RETURNS', 'debit', v_ret_price, 'credit', 0,
            'memo', 'مردودات مبيعات صافية بعد الخصم — ' || v_cn_number
          ),
          jsonb_build_object(
            'system_key', v_settle_key, 'debit', 0, 'credit', v_ret_price,
            'party_type', v_party_type, 'party_id', v_party_id,
            'memo', CASE WHEN v_settle_key = 'CUSTOMER_WALLETS'
              THEN 'إيداع قيمة المرتجع في محفظة العميل — ' || v_cn_number
              ELSE 'رد/تخفيض قيمة المرتجع — ' || v_cn_number END
          )
        );
      END IF;

      IF v_settle_key = 'COD_RECEIVABLE' THEN
        v_cod_adj := -v_ret_price;
      ELSIF v_settle_key = 'AR_CUSTOMERS' AND COALESCE(v_ord.ar_balance_due, 0) > 0 THEN
        v_ar_credit_applied := LEAST(v_ord.ar_balance_due, v_ret_price);
      END IF;
    END IF;

    -- Cost side: Restockable -> DR 1200 INVENTORY / CR 5100 COGS
    --            Damaged     -> DR 5110 INVENTORY_ADJUSTMENT / CR 5100 COGS (write-off loss, no restock)
    IF v_ret_is_stocked AND v_ret_cost > 0 THEN
      IF v_effective_restock THEN
        v_je_lines := v_je_lines || jsonb_build_array(
          jsonb_build_object(
            'system_key', 'INVENTORY', 'debit', v_ret_cost, 'credit', 0,
            'memo', 'إعادة المخزون القابل للبيع بالتكلفة التاريخية — ' || v_cn_number
          ),
          jsonb_build_object(
            'system_key', 'COGS', 'debit', 0, 'credit', v_ret_cost,
            'memo', 'عكس تكلفة البضاعة المباعة — ' || v_cn_number
          )
        );
      ELSE
        v_je_lines := v_je_lines || jsonb_build_array(
          jsonb_build_object(
            'system_key', 'INVENTORY_ADJUSTMENT', 'debit', v_ret_cost, 'credit', 0,
            'memo', 'شطب/خسارة مرتجع تالف غير قابل لإعادة التخزين — ' || v_cn_number
          ),
          jsonb_build_object(
            'system_key', 'COGS', 'debit', 0, 'credit', v_ret_cost,
            'memo', 'إعادة تصنيف تكلفة المرتجع التالف من COGS — ' || v_cn_number
          )
        );
      END IF;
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
    IF ROUND(v_exc_var.price, 3) = ROUND(v_oi.unit_price, 3) THEN
      v_exc_price := v_ret_price;
    ELSE
      v_exc_price := v_exc_gross;
    END IF;
    v_exc_cost := ROUND(p_qty * COALESCE(NULLIF(v_exc_var.moving_avg_cost, 0), v_exc_var.cost_price, 0), 3);

    v_price_diff := ROUND(v_exc_price - v_ret_price, 3);
    v_refund_out := GREATEST(0, -v_price_diff);

    IF v_settle_key = 'COD_RECEIVABLE' AND v_price_diff < 0 AND ABS(v_price_diff) > v_cod_remaining THEN
      RAISE EXCEPTION 'COD_REFUND_EXCEEDS_RECEIVABLE: فرق رد الاستبدال (% د.ل) يتجاوز المتبقي من عهدة المندوب (% د.ل)؛ استخدم cash أو bank أو wallet أو ar', ABS(v_price_diff), v_cod_remaining;
    END IF;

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

    IF v_ret_is_stocked AND v_ret_cost > 0 THEN
      IF v_effective_restock THEN
        v_je_lines := v_je_lines || jsonb_build_array(
          jsonb_build_object('system_key', 'INVENTORY', 'debit', v_ret_cost, 'credit', 0, 'memo', 'إعادة الصنف المستبدل — ' || v_cn_number),
          jsonb_build_object('system_key', 'COGS', 'debit', 0, 'credit', v_ret_cost, 'memo', 'عكس تكلفة الصنف المستبدل — ' || v_cn_number)
        );
      ELSE
        v_je_lines := v_je_lines || jsonb_build_array(
          jsonb_build_object('system_key', 'INVENTORY_ADJUSTMENT', 'debit', v_ret_cost, 'credit', 0, 'memo', 'شطب/خسارة الصنف المستبدل التالف — ' || v_cn_number),
          jsonb_build_object('system_key', 'COGS', 'debit', 0, 'credit', v_ret_cost, 'memo', 'إعادة تصنيف تكلفة الصنف المستبدل التالف — ' || v_cn_number)
        );
      END IF;
    END IF;

    IF NOT COALESCE(v_exc_var.is_dynamic, false) AND v_exc_cost > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(
        jsonb_build_object('system_key', 'COGS', 'debit', v_exc_cost, 'credit', 0, 'memo', 'تكلفة الصنف البديل — ' || v_cn_number),
        jsonb_build_object('system_key', 'INVENTORY', 'debit', 0, 'credit', v_exc_cost, 'memo', 'صرف الصنف البديل من المخزون — ' || v_cn_number)
      );
    END IF;

    IF v_price_diff > 0 THEN
      IF v_settle_key = 'CUSTOMER_WALLETS' THEN
        RAISE EXCEPTION 'WALLET_UPGRADE_USE_REDEMPTION: لتحصيل فرق ترقية الاستبدال من المحفظة استخدم سداد من المحفظة أو وسيلة دفع نقدية/بنكية';
      END IF;
      IF v_settle_gl_id IS NOT NULL THEN
        v_je_lines := v_je_lines || jsonb_build_array(
          jsonb_build_object('account_id', v_settle_gl_id, 'debit', v_price_diff, 'credit', 0, 'memo', 'تحصيل فرق سعر الاستبدال — ' || v_cn_number),
          jsonb_build_object('system_key', 'SALES_REVENUE', 'debit', 0, 'credit', v_price_diff, 'memo', 'إيراد فرق سعر الاستبدال — ' || v_cn_number)
        );
      ELSE
        v_je_lines := v_je_lines || jsonb_build_array(
          jsonb_build_object('system_key', v_settle_key, 'debit', v_price_diff, 'credit', 0, 'party_type', v_party_type, 'party_id', v_party_id, 'memo', 'تحصيل فرق سعر الاستبدال — ' || v_cn_number),
          jsonb_build_object('system_key', 'SALES_REVENUE', 'debit', 0, 'credit', v_price_diff, 'memo', 'إيراد فرق سعر الاستبدال — ' || v_cn_number)
        );
      END IF;
      IF v_settle_key = 'COD_RECEIVABLE' THEN
        v_cod_adj := v_price_diff;
      END IF;
    ELSIF v_price_diff < 0 THEN
      IF v_settle_gl_id IS NOT NULL THEN
        v_je_lines := v_je_lines || jsonb_build_array(
          jsonb_build_object('system_key', 'SALES_RETURNS', 'debit', ABS(v_price_diff), 'credit', 0, 'memo', 'تخفيض مبيعات (فرق استبدال) — ' || v_cn_number),
          jsonb_build_object('account_id', v_settle_gl_id, 'debit', 0, 'credit', ABS(v_price_diff), 'memo', 'رد فرق سعر الاستبدال للزبون — ' || v_cn_number)
        );
      ELSE
        v_je_lines := v_je_lines || jsonb_build_array(
          jsonb_build_object('system_key', 'SALES_RETURNS', 'debit', ABS(v_price_diff), 'credit', 0, 'memo', 'تخفيض مبيعات (فرق استبدال) — ' || v_cn_number),
          jsonb_build_object('system_key', v_settle_key, 'debit', 0, 'credit', ABS(v_price_diff), 'party_type', v_party_type, 'party_id', v_party_id, 'memo', 'رد فرق سعر الاستبدال للزبون — ' || v_cn_number)
        );
      END IF;
      IF v_settle_key = 'COD_RECEIVABLE' THEN
        v_cod_adj := -ABS(v_price_diff);
      ELSIF v_settle_key = 'AR_CUSTOMERS' AND COALESCE(v_ord.ar_balance_due, 0) > 0 THEN
        v_ar_credit_applied := LEAST(v_ord.ar_balance_due, ABS(v_price_diff));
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
    item_condition, refund_payment_method_id, refund_treasury_id,
    items, processed_by, credit_note_number, return_mode, journal_entry_id, idempotency_key
  )
  VALUES (
    v_return_id, v_ord.restaurant_id, v_ord.id, 'completed',
    COALESCE(btrim(p_reason), ''),
    v_refund_out,
    (v_effective_restock AND v_ret_is_stocked),
    v_condition, v_refund_pm_id, v_refund_tr_id,
    jsonb_build_array(jsonb_build_object(
      'order_item_id', p_order_item_id,
      'variant_id', v_oi.variant_id,
      'qty', p_qty,
      'item_condition', v_condition,
      'proportional_discount', v_prop_disc,
      'net_return_value', v_ret_price,
      'exchange_variant_id', p_exchange_variant_id,
      'price_diff', v_price_diff,
      'cod_receivable_adjustment', v_cod_adj
    )),
    (SELECT auth.uid()), v_cn_number, p_mode,
    CASE
      WHEN v_settle_key = 'CUSTOMER_WALLETS' AND v_refund_out > 0 AND v_je_res IS NOT NULL THEN NULL
      WHEN v_je_res IS NOT NULL THEN (v_je_res->>'journal_entry_id')::UUID
      ELSE NULL
    END,
    p_idempotency_key
  );

  -- If refund settled to Customer Wallet (2125), credit subledger atomically
  IF v_settle_key = 'CUSTOMER_WALLETS' AND v_refund_out > 0 AND v_je_res IS NOT NULL THEN
    v_wallet_phone := COALESCE(NULLIF(btrim(v_ord.customer_phone), ''), 'WALKIN-' || v_ord.id::text);

    INSERT INTO public.customer_wallets (restaurant_id, customer_phone, customer_name, balance)
    VALUES (v_ord.restaurant_id, v_wallet_phone, COALESCE(btrim(v_ord.customer_name), ''), 0)
    ON CONFLICT (restaurant_id, customer_phone) DO NOTHING;

    SELECT id, balance INTO v_wallet_id, v_wallet_bal
    FROM public.customer_wallets
    WHERE restaurant_id = v_ord.restaurant_id AND customer_phone = v_wallet_phone
    FOR UPDATE;

    v_wallet_bal := ROUND(v_wallet_bal + v_refund_out, 3);
    UPDATE public.customer_wallets
    SET balance       = v_wallet_bal,
        customer_name = COALESCE(NULLIF(btrim(v_ord.customer_name), ''), customer_name),
        updated_at    = now()
    WHERE id = v_wallet_id;

    v_wallet_tx_id  := gen_random_uuid();
    v_wallet_tx_num := public.next_accounting_number(
      v_ord.restaurant_id, 'WLT', EXTRACT(YEAR FROM v_post_date)::INTEGER
    );

    INSERT INTO public.customer_wallet_transactions (
      id, restaurant_id, wallet_id, tx_number, tx_date, tx_type,
      amount, signed_delta, balance_after, order_id, return_id,
      journal_entry_id, notes, idempotency_key, created_by
    )
    VALUES (
      v_wallet_tx_id, v_ord.restaurant_id, v_wallet_id, v_wallet_tx_num, v_post_date, 'return_credit',
      v_refund_out, v_refund_out, v_wallet_bal, v_ord.id, v_return_id,
      (v_je_res->>'journal_entry_id')::UUID,
      'إيداع مرتجع في المحفظة — ' || v_cn_number,
      CASE WHEN p_idempotency_key IS NOT NULL THEN 'WLT:' || p_idempotency_key ELSE NULL END,
      (SELECT auth.uid())
    );

    UPDATE public.returns
    SET wallet_transaction_id = v_wallet_tx_id,
        journal_entry_id      = (v_je_res->>'journal_entry_id')::UUID
    WHERE id = v_return_id;
  END IF;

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
      ar_balance_due = CASE
        WHEN v_ar_credit_applied > 0 THEN GREATEST(0, ROUND(COALESCE(ar_balance_due, 0) - v_ar_credit_applied, 3))
        ELSE ar_balance_due
      END,
      updated_at = now()
  WHERE id = v_ord.id;

  INSERT INTO public.audit_logs (restaurant_id, entity_table, entity_id, action, new_data, reason)
  VALUES (
    v_ord.restaurant_id, 'returns', v_return_id, 'RETURN',
    jsonb_build_object(
      'credit_note_number', v_cn_number,
      'mode', p_mode,
      'item_condition', v_condition,
      'restocked', (v_effective_restock AND v_ret_is_stocked),
      'qty', p_qty,
      'proportional_discount', v_prop_disc,
      'net_return_price', v_ret_price,
      'price_diff', v_price_diff,
      'cod_adj', v_cod_adj,
      'wallet_transaction_id', v_wallet_tx_id,
      'journal_entry_id', CASE WHEN v_je_res IS NOT NULL THEN v_je_res->>'journal_entry_id' ELSE NULL END
    ),
    COALESCE(btrim(p_reason), '')
  );

  RETURN jsonb_build_object(
    'ok', true,
    'return_id', v_return_id,
    'credit_note_number', v_cn_number,
    'mode', p_mode,
    'item_condition', v_condition,
    'restocked', (v_effective_restock AND v_ret_is_stocked),
    'proportional_discount', v_prop_disc,
    'refund_amount', v_refund_out,
    'price_diff', v_price_diff,
    'cod_receivable_adjustment', v_cod_adj,
    'wallet_id', v_wallet_id,
    'wallet_transaction_id', v_wallet_tx_id,
    'wallet_balance_after', CASE WHEN v_wallet_id IS NOT NULL THEN v_wallet_bal ELSE NULL END,
    'journal_entry_id', CASE WHEN v_je_res IS NOT NULL THEN v_je_res->>'journal_entry_id' ELSE NULL END,
    'entry_number', CASE WHEN v_je_res IS NOT NULL THEN v_je_res->>'entry_number' ELSE NULL END
  );
END;
$$;

REVOKE ALL ON FUNCTION public.post_return_or_exchange_accounting(UUID, TEXT, INTEGER, BOOLEAN, UUID, TEXT, TEXT, DATE, TEXT, TEXT, UUID, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_return_or_exchange_accounting(UUID, TEXT, INTEGER, BOOLEAN, UUID, TEXT, TEXT, DATE, TEXT, TEXT, UUID, UUID) TO authenticated, service_role;

-- 9-arg v7.x backwards-compatible overload (preserves AUD-07 canonical lock order & signature)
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
  v_oid UUID;
  v_vid UUID;
BEGIN
  SELECT order_id, variant_id INTO v_oid, v_vid
  FROM public.order_items WHERE id = p_order_item_id;

  IF v_oid IS NOT NULL THEN
    PERFORM 1 FROM public.orders WHERE id = v_oid FOR UPDATE;
  END IF;
  IF v_vid IS NOT NULL THEN
    PERFORM 1 FROM public.product_variants WHERE id = v_vid FOR UPDATE;
  END IF;
  PERFORM 1 FROM public.order_items oi WHERE oi.id = p_order_item_id FOR UPDATE OF oi;

  RETURN public.post_return_or_exchange_accounting(
    p_order_item_id,
    p_mode,
    p_qty,
    COALESCE(p_restock, true),
    p_exchange_variant_id,
    COALESCE(p_refund_method, 'cash'),
    COALESCE(p_reason, ''),
    p_posting_date,
    p_idempotency_key,
    CASE WHEN COALESCE(p_restock, true) THEN 'restockable' ELSE 'damaged' END,
    NULL::UUID,
    NULL::UUID
  );
END;
$$;

REVOKE ALL ON FUNCTION public.post_return_or_exchange_accounting(UUID, TEXT, INTEGER, BOOLEAN, UUID, TEXT, TEXT, DATE, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_return_or_exchange_accounting(UUID, TEXT, INTEGER, BOOLEAN, UUID, TEXT, TEXT, DATE, TEXT) TO authenticated, service_role;

-- 5. Redeem (against AR order) or Cash-Refund Customer Wallet (2125)
CREATE OR REPLACE FUNCTION public.redeem_or_refund_customer_wallet(
  p_restaurant_id     UUID,
  p_customer_phone    TEXT,
  p_mode              TEXT, -- 'order_redemption' | 'cash_refund'
  p_amount            NUMERIC,
  p_order_id          UUID DEFAULT NULL,
  p_payment_method    TEXT DEFAULT 'cash',
  p_payment_method_id UUID DEFAULT NULL,
  p_treasury_id       UUID DEFAULT NULL,
  p_tx_date           DATE DEFAULT NULL,
  p_notes             TEXT DEFAULT '',
  p_idempotency_key   TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_existing RECORD;
  v_wallet   RECORD;
  v_ord      RECORD;
  v_ch       RECORD;
  v_phone    TEXT := btrim(COALESCE(p_customer_phone, ''));
  v_amt      NUMERIC(15,3) := ROUND(COALESCE(p_amount, 0), 3);
  v_date     DATE := COALESCE(p_tx_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_idem     TEXT := NULLIF(btrim(COALESCE(p_idempotency_key, '')), '');
  v_tx_id    UUID := gen_random_uuid();
  v_tx_num   TEXT;
  v_new_bal  NUMERIC(15,3);
  v_je_lines JSONB;
  v_je_res   JSONB;
  v_pm_id    UUID := NULL;
  v_tr_id    UUID := NULL;
BEGIN
  IF (SELECT auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager','cashier']) THEN
    RAISE EXCEPTION 'FORBIDDEN: استخدام أو استرداد محفظة العميل يتطلب صلاحية موظف مخوّل';
  END IF;

  IF p_mode NOT IN ('order_redemption', 'cash_refund') THEN
    RAISE EXCEPTION 'INVALID_WALLET_MODE: نوع العملية يجب أن يكون order_redemption أو cash_refund';
  END IF;

  IF v_phone = '' THEN
    RAISE EXCEPTION 'PHONE_REQUIRED: يجب تحديد رقم هاتف العميل';
  END IF;

  IF v_amt <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: المبلغ يجب أن يكون أكبر من صفر';
  END IF;

  IF v_idem IS NOT NULL THEN
    SELECT id, tx_number, wallet_id, amount, balance_after, journal_entry_id
    INTO v_existing
    FROM public.customer_wallet_transactions
    WHERE restaurant_id = p_restaurant_id AND idempotency_key = v_idem
    LIMIT 1;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'wallet_transaction_id', v_existing.id,
        'tx_number', v_existing.tx_number,
        'wallet_id', v_existing.wallet_id,
        'amount', v_existing.amount,
        'balance_after', v_existing.balance_after,
        'journal_entry_id', v_existing.journal_entry_id
      );
    END IF;
  END IF;

  -- Canonical lock order: orders (if applicable) -> customer_wallets
  IF p_mode = 'order_redemption' THEN
    IF p_order_id IS NULL THEN
      RAISE EXCEPTION 'ORDER_REQUIRED: يجب تحديد الطلب عند استخدام رصيد محفظة العميل';
    END IF;

    SELECT * INTO v_ord
    FROM public.orders
    WHERE id = p_order_id AND restaurant_id = p_restaurant_id
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'ORDER_NOT_FOUND: الطلب غير موجود في هذا المتجر';
    END IF;
    IF v_ord.sales_journal_entry_id IS NULL THEN
      RAISE EXCEPTION 'ORDER_NOT_POSTED: يجب ترحيل فاتورة المبيعات أولاً قبل السداد من المحفظة';
    END IF;
    IF COALESCE(v_ord.ar_balance_due, 0) < v_amt THEN
      RAISE EXCEPTION 'AMOUNT_EXCEEDS_AR_DUE: المبلغ (% د.ل) يتجاوز الرصيد المستحق على الطلب (% د.ل)', v_amt, COALESCE(v_ord.ar_balance_due, 0);
    END IF;
  END IF;

  SELECT * INTO v_wallet
  FROM public.customer_wallets
  WHERE restaurant_id = p_restaurant_id AND customer_phone = v_phone
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'WALLET_NOT_FOUND: لا توجد محفظة مسجلة للعميل (%)', v_phone;
  END IF;

  IF v_wallet.balance < v_amt THEN
    RAISE EXCEPTION 'INSUFFICIENT_WALLET_BALANCE: رصيد محفظة العميل (% د.ل) غير كافٍ للعملية (% د.ل)', v_wallet.balance, v_amt;
  END IF;

  v_tx_num := public.next_accounting_number(p_restaurant_id, 'WLT', EXTRACT(YEAR FROM v_date)::INTEGER);

  IF p_mode = 'order_redemption' THEN
    v_je_lines := jsonb_build_array(
      jsonb_build_object(
        'system_key', 'CUSTOMER_WALLETS', 'debit', v_amt, 'credit', 0,
        'memo', 'استخدام رصيد محفظة العميل لسداد طلب — ' || v_tx_num
      ),
      jsonb_build_object(
        'system_key', 'AR_CUSTOMERS', 'debit', 0, 'credit', v_amt,
        'memo', 'تسوية ذمة طلب ' || COALESCE(v_ord.invoice_number, v_ord.id::text) || ' من المحفظة — ' || v_tx_num
      )
    );
  ELSE
    SELECT * INTO v_ch
    FROM public._resolve_purchase_payment_channel(
      p_restaurant_id, p_payment_method, p_payment_method_id, p_treasury_id
    );
    IF v_ch.method_type = 'credit' OR v_ch.gl_account_id IS NULL THEN
      RAISE EXCEPTION 'INVALID_TREASURY: وسيلة صرف استرداد المحفظة غير صالحة';
    END IF;
    v_pm_id := v_ch.payment_method_id;
    v_tr_id := v_ch.treasury_id;

    v_je_lines := jsonb_build_array(
      jsonb_build_object(
        'system_key', 'CUSTOMER_WALLETS', 'debit', v_amt, 'credit', 0,
        'memo', 'استرداد رصيد محفظة العميل نقداً/مصرفياً — ' || v_tx_num
      ),
      jsonb_build_object(
        'account_id', v_ch.gl_account_id, 'debit', 0, 'credit', v_amt,
        'memo', 'صرف استرداد محفظة عميل — ' || v_tx_num
      )
    );
  END IF;

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    v_date,
    'wallet_transaction',
    (CASE WHEN p_mode = 'order_redemption' THEN 'استخدام محفظة عميل ' ELSE 'استرداد محفظة عميل ' END)
      || v_tx_num || ' — ' || v_phone,
    v_je_lines,
    'customer_wallet_transactions',
    v_tx_id,
    CASE WHEN v_idem IS NOT NULL THEN 'JE:' || v_idem ELSE NULL END
  );

  v_new_bal := ROUND(v_wallet.balance - v_amt, 3);
  UPDATE public.customer_wallets
  SET balance = v_new_bal, updated_at = now()
  WHERE id = v_wallet.id;

  INSERT INTO public.customer_wallet_transactions (
    id, restaurant_id, wallet_id, tx_number, tx_date, tx_type,
    amount, signed_delta, balance_after, order_id,
    payment_method_id, treasury_id, journal_entry_id,
    notes, idempotency_key, created_by
  )
  VALUES (
    v_tx_id, p_restaurant_id, v_wallet.id, v_tx_num, v_date, p_mode,
    v_amt, -v_amt, v_new_bal, p_order_id,
    v_pm_id, v_tr_id, (v_je_res->>'journal_entry_id')::UUID,
    COALESCE(btrim(p_notes), ''), v_idem, (SELECT auth.uid())
  );

  IF p_mode = 'order_redemption' THEN
    UPDATE public.orders
    SET ar_paid_amount = ROUND(COALESCE(ar_paid_amount, 0) + v_amt, 3),
        ar_balance_due = GREATEST(0, ROUND(COALESCE(ar_balance_due, 0) - v_amt, 3)),
        payment_status = CASE
          WHEN GREATEST(0, ROUND(COALESCE(ar_balance_due, 0) - v_amt, 3)) = 0 THEN 'paid'
          ELSE 'partial'
        END,
        updated_at = now()
    WHERE id = v_ord.id;
  END IF;

  RETURN jsonb_build_object(
    'ok', true,
    'wallet_transaction_id', v_tx_id,
    'tx_number', v_tx_num,
    'wallet_id', v_wallet.id,
    'mode', p_mode,
    'amount', v_amt,
    'balance_after', v_new_bal,
    'journal_entry_id', (v_je_res->>'journal_entry_id')::UUID,
    'entry_number', v_je_res->>'entry_number'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.redeem_or_refund_customer_wallet(UUID, TEXT, TEXT, NUMERIC, UUID, TEXT, UUID, UUID, DATE, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.redeem_or_refund_customer_wallet(UUID, TEXT, TEXT, NUMERIC, UUID, TEXT, UUID, UUID, DATE, TEXT, TEXT) TO authenticated;

-- 6. Customer Wallet Subledger vs GL 2125 Reconciliation RPC
CREATE OR REPLACE FUNCTION public.get_customer_wallet_reconciliation(
  p_restaurant_id UUID,
  p_as_of_date    DATE DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_as_of    DATE := COALESCE(p_as_of_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_sub_bal  NUMERIC(15,3) := 0;
  v_tx_sum   NUMERIC(15,3) := 0;
  v_gl_2125  NUMERIC(15,3) := 0;
  v_wallets  INTEGER := 0;
BEGIN
  IF (SELECT auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: مطابقة محافظ العملاء تتطلب صلاحية المالك أو المدير';
  END IF;

  SELECT COUNT(*), COALESCE(ROUND(SUM(balance), 3), 0)
  INTO v_wallets, v_sub_bal
  FROM public.customer_wallets
  WHERE restaurant_id = p_restaurant_id;

  SELECT COALESCE(ROUND(SUM(signed_delta), 3), 0)
  INTO v_tx_sum
  FROM public.customer_wallet_transactions
  WHERE restaurant_id = p_restaurant_id
    AND tx_date <= v_as_of;

  SELECT COALESCE(ROUND(SUM(jl.credit - jl.debit), 3), 0)
  INTO v_gl_2125
  FROM public.journal_lines jl
  JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE je.restaurant_id = p_restaurant_id
    AND je.status = 'posted'
    AND je.posting_date <= v_as_of
    AND a.system_key = 'CUSTOMER_WALLETS';

  RETURN jsonb_build_object(
    'ok', true,
    'as_of_date', v_as_of,
    'wallets_count', v_wallets,
    'subledger_wallets_total', v_sub_bal,
    'subledger_tx_net_total', v_tx_sum,
    'gl_2125_balance', v_gl_2125,
    'variance', ROUND(v_tx_sum - v_gl_2125, 3)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_customer_wallet_reconciliation(UUID, DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_customer_wallet_reconciliation(UUID, DATE) TO authenticated;

-- ----------------------------------------------------------------------------
-- PART C: Inventory NRV Write-Down (IAS 2.9 — NRV_WRITEDOWN, qty_delta = 0)
-- ----------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS public.inventory_nrv_writedowns (
  id                UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id     UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  writedown_number  TEXT NOT NULL,
  writedown_date    DATE NOT NULL,
  variant_id        UUID NOT NULL REFERENCES public.product_variants(id) ON DELETE RESTRICT,
  qty_on_hand       INTEGER NOT NULL CHECK (qty_on_hand > 0),
  old_unit_cost     NUMERIC(14,4) NOT NULL CHECK (old_unit_cost > 0),
  new_nrv_unit_cost NUMERIC(14,4) NOT NULL CHECK (new_nrv_unit_cost >= 0),
  old_total_value   NUMERIC(15,3) NOT NULL CHECK (old_total_value > 0),
  new_total_value   NUMERIC(15,3) NOT NULL CHECK (new_total_value >= 0),
  writedown_amount  NUMERIC(15,3) NOT NULL CHECK (writedown_amount > 0),
  reason            TEXT NOT NULL DEFAULT '',
  journal_entry_id  UUID NOT NULL REFERENCES public.journal_entries(id) ON DELETE RESTRICT,
  idempotency_key   TEXT,
  created_by        UUID,
  created_at        TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_nrv_rest_id    ON public.inventory_nrv_writedowns (restaurant_id);
CREATE INDEX IF NOT EXISTS idx_nrv_variant_id ON public.inventory_nrv_writedowns (variant_id);
CREATE INDEX IF NOT EXISTS idx_nrv_je_id      ON public.inventory_nrv_writedowns (journal_entry_id);

CREATE UNIQUE INDEX IF NOT EXISTS uq_nrv_number
  ON public.inventory_nrv_writedowns (restaurant_id, writedown_number);
CREATE UNIQUE INDEX IF NOT EXISTS uq_nrv_idempotency
  ON public.inventory_nrv_writedowns (restaurant_id, idempotency_key)
  WHERE idempotency_key IS NOT NULL;

CREATE OR REPLACE FUNCTION public.guard_nrv_writedown_immutable()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  RAISE EXCEPTION 'IMMUTABLE_NRV_WRITEDOWN: لا يمكن تعديل أو حذف قيد هبوط قيمة المخزون المرحّل (%)', COALESCE(OLD.writedown_number, OLD.id::text);
END;
$$;

DROP TRIGGER IF EXISTS trg_nrv_writedown_immutable ON public.inventory_nrv_writedowns;
CREATE TRIGGER trg_nrv_writedown_immutable
  BEFORE UPDATE OR DELETE ON public.inventory_nrv_writedowns
  FOR EACH ROW EXECUTE FUNCTION public.guard_nrv_writedown_immutable();

ALTER TABLE public.inventory_nrv_writedowns ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS nrv_writedowns_mgr_select ON public.inventory_nrv_writedowns;
CREATE POLICY nrv_writedowns_mgr_select ON public.inventory_nrv_writedowns
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']));

REVOKE ALL ON TABLE public.inventory_nrv_writedowns FROM PUBLIC, anon;
REVOKE INSERT, UPDATE, DELETE ON TABLE public.inventory_nrv_writedowns FROM authenticated;
GRANT SELECT ON TABLE public.inventory_nrv_writedowns TO authenticated;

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

  IF COALESCE(v_var.stock_qty, 0) <= 0 THEN
    RAISE EXCEPTION 'ZERO_STOCK: لا توجد كمية متوفرة في المخزون لتنفيذ هبوط NRV';
  END IF;

  IF v_nrv_unit >= COALESCE(v_var.moving_avg_cost, 0) THEN
    RAISE EXCEPTION 'NRV_NOT_LOWER_THAN_COST: وفق IAS 2.9 يجب أن تكون قيمة NRV (%) أقل من متوسط التكلفة الحالي (%)', v_nrv_unit, COALESCE(v_var.moving_avg_cost, 0);
  END IF;

  PERFORM public.seed_default_coa(p_restaurant_id);

  v_old_val := ROUND(v_var.stock_qty * v_var.moving_avg_cost, 3);
  v_new_val := ROUND(v_var.stock_qty * v_nrv_unit, 3);
  v_wd_amt  := ROUND(v_old_val - v_new_val, 3);

  IF v_wd_amt <= 0 THEN
    RAISE EXCEPTION 'ZERO_WRITEDOWN: قيمة الهبوط المحسوبة تساوي صفراً';
  END IF;

  v_wd_num := public.next_accounting_number(p_restaurant_id, 'NRV', EXTRACT(YEAR FROM v_date)::INTEGER);

  UPDATE public.product_variants
  SET moving_avg_cost = v_nrv_unit,
      cost_price      = ROUND(v_nrv_unit, 3),
      updated_at      = now()
  WHERE id = v_var.id;

  INSERT INTO public.stock_movements (
    restaurant_id, variant_id, movement_type, qty_delta, balance_after,
    unit_cost, total_cost, avg_cost_after, ref_table, ref_id, note
  )
  VALUES (
    p_restaurant_id, v_var.id, 'NRV_WRITEDOWN', 0, v_var.stock_qty,
    v_nrv_unit, -v_wd_amt, v_nrv_unit, 'inventory_nrv_writedowns', v_wd_id,
    'هبوط قيمة المخزون (IAS 2.9) ' || v_wd_num || COALESCE(' — ' || NULLIF(btrim(p_reason), ''), '')
  );

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    v_date,
    'nrv_writedown',
    'هبوط قيمة المخزون إلى صافي القيمة القابلة للتحقق (IAS 2.9) ' || v_wd_num,
    jsonb_build_array(
      jsonb_build_object(
        'system_key', 'INVENTORY_ADJUSTMENT', 'debit', v_wd_amt, 'credit', 0,
        'memo', 'خسارة هبوط مخزون NRV — ' || v_wd_num || ' (' || COALESCE(v_var.sku, v_var.id::text) || ')'
      ),
      jsonb_build_object(
        'system_key', 'INVENTORY', 'debit', 0, 'credit', v_wd_amt,
        'memo', 'تخفيض القيمة الدفترية للمخزون إلى NRV — ' || v_wd_num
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
  )
  VALUES (
    v_wd_id, p_restaurant_id, v_wd_num, v_date, v_var.id,
    v_var.stock_qty, v_var.moving_avg_cost, v_nrv_unit,
    v_old_val, v_new_val, v_wd_amt,
    COALESCE(btrim(p_reason), ''), (v_je_res->>'journal_entry_id')::UUID,
    v_idem, (SELECT auth.uid())
  );

  INSERT INTO public.audit_logs (restaurant_id, actor_user_id, entity_table, entity_id, action, new_data, reason)
  VALUES (
    p_restaurant_id, (SELECT auth.uid()), 'inventory_nrv_writedowns', v_wd_id, 'INSERT',
    jsonb_build_object(
      'writedown_number', v_wd_num, 'variant_id', v_var.id,
      'qty', v_var.stock_qty, 'old_cost', v_var.moving_avg_cost,
      'new_nrv', v_nrv_unit, 'writedown_amount', v_wd_amt
    ),
    COALESCE(NULLIF(btrim(p_reason), ''), 'NRV Write-Down IAS 2.9')
  );

  RETURN jsonb_build_object(
    'ok', true,
    'writedown_id', v_wd_id,
    'writedown_number', v_wd_num,
    'variant_id', v_var.id,
    'qty_on_hand', v_var.stock_qty,
    'old_unit_cost', v_var.moving_avg_cost,
    'new_nrv_unit_cost', v_nrv_unit,
    'old_total_value', v_old_val,
    'new_total_value', v_new_val,
    'writedown_amount', v_wd_amt,
    'journal_entry_id', (v_je_res->>'journal_entry_id')::UUID,
    'entry_number', v_je_res->>'entry_number'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.post_inventory_nrv_writedown(UUID, UUID, NUMERIC, DATE, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_inventory_nrv_writedown(UUID, UUID, NUMERIC, DATE, TEXT, TEXT) TO authenticated;

-- ----------------------------------------------------------------------------
-- PART D: Dynamic Operating Expenses & Accrued Expenses (2130)
-- ----------------------------------------------------------------------------

ALTER TABLE public.operating_expenses
  ADD COLUMN IF NOT EXISTS expense_account_id UUID REFERENCES public.chart_of_accounts(id) ON DELETE RESTRICT,
  ADD COLUMN IF NOT EXISTS is_accrued         BOOLEAN NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS payment_status     TEXT NOT NULL DEFAULT 'paid'
    CHECK (payment_status IN ('paid', 'unpaid', 'partial')),
  ADD COLUMN IF NOT EXISTS paid_amount        NUMERIC(15,3) NOT NULL DEFAULT 0 CHECK (paid_amount >= 0),
  ADD COLUMN IF NOT EXISTS balance_due        NUMERIC(15,3) NOT NULL DEFAULT 0 CHECK (balance_due >= 0),
  ADD COLUMN IF NOT EXISTS due_date           DATE,
  ADD COLUMN IF NOT EXISTS vendor_name        TEXT NOT NULL DEFAULT '';

CREATE INDEX IF NOT EXISTS idx_operating_expenses_exp_acct_id
  ON public.operating_expenses (expense_account_id);

-- Upgrade guard_posted_expense to allow ONLY settlement tracking updates on accrued expenses
CREATE OR REPLACE FUNCTION public.guard_posted_expense()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF TG_OP = 'DELETE' AND OLD.journal_entry_id IS NOT NULL THEN
    RAISE EXCEPTION 'IMMUTABLE_EXPENSE: لا يمكن حذف مصروف تشغيلي مرحّل (%)', COALESCE(OLD.expense_number, OLD.id::TEXT);
  END IF;

  IF TG_OP = 'UPDATE' AND OLD.journal_entry_id IS NOT NULL THEN
    IF NOT COALESCE(OLD.is_accrued, false) THEN
      RAISE EXCEPTION 'IMMUTABLE_EXPENSE: لا يمكن تعديل أو حذف مصروف تشغيلي مرحّل (%)', COALESCE(OLD.expense_number, OLD.id::TEXT);
    END IF;

    IF NEW.restaurant_id       IS DISTINCT FROM OLD.restaurant_id
       OR NEW.expense_number   IS DISTINCT FROM OLD.expense_number
       OR NEW.expense_date     IS DISTINCT FROM OLD.expense_date
       OR NEW.amount           IS DISTINCT FROM OLD.amount
       OR NEW.category         IS DISTINCT FROM OLD.category
       OR NEW.account_system_key IS DISTINCT FROM OLD.account_system_key
       OR NEW.expense_account_id IS DISTINCT FROM OLD.expense_account_id
       OR NEW.is_accrued       IS DISTINCT FROM OLD.is_accrued
       OR NEW.journal_entry_id IS DISTINCT FROM OLD.journal_entry_id
    THEN
      RAISE EXCEPTION 'IMMUTABLE_EXPENSE: لا يمكن تعديل البيانات المالية الأساسية للمصروف المستحق (%)', COALESCE(OLD.expense_number, OLD.id::TEXT);
    END IF;
  END IF;

  RETURN COALESCE(NEW, OLD);
END;
$$;

-- Accrued Expense Settlements subledger table
CREATE TABLE IF NOT EXISTS public.accrued_expense_settlements (
  id                UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id     UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  settlement_number TEXT NOT NULL,
  expense_id        UUID NOT NULL REFERENCES public.operating_expenses(id) ON DELETE RESTRICT,
  settlement_date   DATE NOT NULL,
  amount            NUMERIC(15,3) NOT NULL CHECK (amount > 0),
  payment_method    TEXT NOT NULL DEFAULT 'cash',
  payment_method_id UUID REFERENCES public.payment_methods(id) ON DELETE RESTRICT,
  treasury_id       UUID REFERENCES public.treasuries(id) ON DELETE RESTRICT,
  gl_account_id     UUID NOT NULL REFERENCES public.chart_of_accounts(id) ON DELETE RESTRICT,
  journal_entry_id  UUID NOT NULL REFERENCES public.journal_entries(id) ON DELETE RESTRICT,
  notes             TEXT NOT NULL DEFAULT '',
  idempotency_key   TEXT,
  created_by        UUID,
  created_at        TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_aes_rest_id     ON public.accrued_expense_settlements (restaurant_id);
CREATE INDEX IF NOT EXISTS idx_aes_expense_id  ON public.accrued_expense_settlements (expense_id);
CREATE INDEX IF NOT EXISTS idx_aes_pm_id       ON public.accrued_expense_settlements (payment_method_id);
CREATE INDEX IF NOT EXISTS idx_aes_treasury_id ON public.accrued_expense_settlements (treasury_id);
CREATE INDEX IF NOT EXISTS idx_aes_gl_acct_id  ON public.accrued_expense_settlements (gl_account_id);
CREATE INDEX IF NOT EXISTS idx_aes_je_id       ON public.accrued_expense_settlements (journal_entry_id);

CREATE UNIQUE INDEX IF NOT EXISTS uq_aes_number
  ON public.accrued_expense_settlements (restaurant_id, settlement_number);
CREATE UNIQUE INDEX IF NOT EXISTS uq_aes_idempotency
  ON public.accrued_expense_settlements (restaurant_id, idempotency_key)
  WHERE idempotency_key IS NOT NULL;

CREATE OR REPLACE FUNCTION public.guard_accrued_settlement_immutable()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  RAISE EXCEPTION 'IMMUTABLE_ACCRUED_SETTLEMENT: لا يمكن تعديل أو حذف تسوية مصروف مستحق مرحّلة (%)', COALESCE(OLD.settlement_number, OLD.id::text);
END;
$$;

DROP TRIGGER IF EXISTS trg_accrued_settlement_immutable ON public.accrued_expense_settlements;
CREATE TRIGGER trg_accrued_settlement_immutable
  BEFORE UPDATE OR DELETE ON public.accrued_expense_settlements
  FOR EACH ROW EXECUTE FUNCTION public.guard_accrued_settlement_immutable();

ALTER TABLE public.accrued_expense_settlements ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS aes_mgr_select ON public.accrued_expense_settlements;
CREATE POLICY aes_mgr_select ON public.accrued_expense_settlements
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']));

REVOKE ALL ON TABLE public.accrued_expense_settlements FROM PUBLIC, anon;
REVOKE INSERT, UPDATE, DELETE ON TABLE public.accrued_expense_settlements FROM authenticated;
GRANT SELECT ON TABLE public.accrued_expense_settlements TO authenticated;

-- Upgrade post_operating_expense (100% backwards compatible + dynamic treasuries + accrued 2130)
DROP FUNCTION IF EXISTS public.post_operating_expense(UUID, TEXT, NUMERIC, TEXT, DATE, TEXT, TEXT, TEXT);

CREATE OR REPLACE FUNCTION public.post_operating_expense(
  p_restaurant_id      UUID,
  p_category           TEXT,
  p_amount             NUMERIC,
  p_payment_method     TEXT DEFAULT 'cash',
  p_expense_date       DATE DEFAULT NULL,
  p_account_system_key TEXT DEFAULT 'OPEX_GENERAL',
  p_note               TEXT DEFAULT '',
  p_idempotency_key    TEXT DEFAULT NULL,
  p_payment_method_id  UUID DEFAULT NULL,
  p_treasury_id        UUID DEFAULT NULL,
  p_is_accrued         BOOLEAN DEFAULT false,
  p_expense_account_id UUID DEFAULT NULL,
  p_due_date           DATE DEFAULT NULL,
  p_vendor_name        TEXT DEFAULT ''
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_existing      RECORD;
  v_exp_acct      RECORD;
  v_ch            RECORD;
  v_exp_id        UUID := gen_random_uuid();
  v_exp_number    TEXT;
  v_exp_date      DATE := COALESCE(p_expense_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_amt           NUMERIC(15,3) := ROUND(COALESCE(p_amount, 0), 3);
  v_idem          TEXT := NULLIF(btrim(COALESCE(p_idempotency_key, '')), '');
  v_accrued       BOOLEAN := COALESCE(p_is_accrued, false) OR LOWER(btrim(COALESCE(p_payment_method, ''))) = 'accrued';
  v_pm_code       TEXT;
  v_pm_id         UUID := NULL;
  v_tr_id         UUID := NULL;
  v_credit_line   JSONB;
  v_entry_type    TEXT;
  v_je_res        JSONB;
BEGIN
  IF (SELECT auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: ترحيل المصاريف التشغيلية يتطلب صلاحية المالك أو المدير';
  END IF;

  IF v_amt <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: مبلغ المصروف يجب أن يكون أكبر من صفر';
  END IF;

  IF v_idem IS NOT NULL THEN
    SELECT id, expense_number, journal_entry_id, amount, is_accrued, payment_status, balance_due
    INTO v_existing
    FROM public.operating_expenses
    WHERE restaurant_id = p_restaurant_id
      AND idempotency_key = v_idem
    LIMIT 1;

    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'expense_id', v_existing.id,
        'expense_number', v_existing.expense_number,
        'journal_entry_id', v_existing.journal_entry_id,
        'amount', v_existing.amount,
        'is_accrued', v_existing.is_accrued,
        'payment_status', v_existing.payment_status,
        'balance_due', v_existing.balance_due
      );
    END IF;
  END IF;

  PERFORM public.seed_default_coa(p_restaurant_id);

  -- Resolve Expense GL account dynamically (blocking COGS 5100 to protect gross margin)
  IF p_expense_account_id IS NOT NULL THEN
    SELECT id, code, COALESCE(system_key, code) AS sys_key
    INTO v_exp_acct
    FROM public.chart_of_accounts
    WHERE id = p_expense_account_id
      AND restaurant_id = p_restaurant_id
      AND account_type = 'expense'
      AND is_active = true
      AND is_group = false
      AND COALESCE(system_key, '') <> 'COGS';
    IF NOT FOUND THEN
      RAISE EXCEPTION 'INVALID_EXPENSE_ACCOUNT: حساب المصروف المحدد غير صالح أو غير نشط';
    END IF;
  ELSE
    SELECT id, code, COALESCE(system_key, code) AS sys_key
    INTO v_exp_acct
    FROM public.chart_of_accounts
    WHERE restaurant_id = p_restaurant_id
      AND account_type = 'expense'
      AND is_active = true
      AND is_group = false
      AND COALESCE(system_key, '') <> 'COGS'
      AND (system_key = p_account_system_key OR code = p_account_system_key)
    LIMIT 1;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'INVALID_EXPENSE_ACCOUNT: حساب المصروف (%) غير موجود في دليل الحسابات', COALESCE(p_account_system_key, 'NULL');
    END IF;
  END IF;

  v_exp_number := public.next_accounting_number(
    p_restaurant_id, 'EXP', EXTRACT(YEAR FROM v_exp_date)::INTEGER
  );

  IF v_accrued THEN
    v_entry_type := 'accrual';
    v_pm_code    := 'accrued';
    v_credit_line := jsonb_build_object(
      'system_key', 'ACCRUED_EXPENSES', 'debit', 0, 'credit', v_amt,
      'memo', 'استحقاق مصروف ' || v_exp_number || COALESCE(' — ' || NULLIF(btrim(p_vendor_name), ''), '')
    );
  ELSE
    SELECT * INTO v_ch
    FROM public._resolve_purchase_payment_channel(
      p_restaurant_id, p_payment_method, p_payment_method_id, p_treasury_id
    );
    IF v_ch.method_type = 'credit' OR v_ch.gl_account_id IS NULL THEN
      RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: للمصاريف الآجلة/المستحقة استخدم p_is_accrued = true (حساب 2130)';
    END IF;
    v_entry_type  := 'expense';
    v_pm_code     := v_ch.resolved_code;
    v_pm_id       := v_ch.payment_method_id;
    v_tr_id       := v_ch.treasury_id;
    v_credit_line := jsonb_build_object(
      'account_id', v_ch.gl_account_id, 'debit', 0, 'credit', v_amt,
      'memo', 'صرف مصروف ' || v_exp_number
    );
  END IF;

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    v_exp_date,
    v_entry_type,
    (CASE WHEN v_accrued THEN 'مصروف مستحق ' ELSE 'مصروف تشغيلي ' END)
      || v_exp_number || ' — ' || COALESCE(NULLIF(btrim(p_category), ''), 'مصروف عام'),
    jsonb_build_array(
      jsonb_build_object(
        'account_id', v_exp_acct.id, 'debit', v_amt, 'credit', 0,
        'memo', COALESCE(NULLIF(btrim(p_note), ''), btrim(p_category))
      ),
      v_credit_line
    ),
    'operating_expenses',
    v_exp_id,
    CASE WHEN v_idem IS NOT NULL THEN 'JE:' || v_idem ELSE NULL END
  );

  INSERT INTO public.operating_expenses (
    id, restaurant_id, category, amount, note, expense_date,
    expense_number, payment_method, payment_method_id, treasury_id,
    account_system_key, expense_account_id,
    is_accrued, payment_status, paid_amount, balance_due, due_date, vendor_name,
    journal_entry_id, idempotency_key
  )
  VALUES (
    v_exp_id, p_restaurant_id, COALESCE(NULLIF(btrim(p_category), ''), 'عام'),
    v_amt, COALESCE(btrim(p_note), ''), v_exp_date,
    v_exp_number, v_pm_code, v_pm_id, v_tr_id,
    v_exp_acct.sys_key, v_exp_acct.id,
    v_accrued,
    CASE WHEN v_accrued THEN 'unpaid' ELSE 'paid' END,
    CASE WHEN v_accrued THEN 0 ELSE v_amt END,
    CASE WHEN v_accrued THEN v_amt ELSE 0 END,
    p_due_date, COALESCE(btrim(p_vendor_name), ''),
    (v_je_res->>'journal_entry_id')::UUID, v_idem
  );

  INSERT INTO public.audit_logs (
    restaurant_id, actor_user_id, entity_table, entity_id, action, new_data, reason
  )
  VALUES (
    p_restaurant_id, (SELECT auth.uid()), 'operating_expenses', v_exp_id, 'INSERT',
    jsonb_build_object(
      'expense_number', v_exp_number, 'category', p_category, 'amount', v_amt,
      'account', v_exp_acct.sys_key, 'is_accrued', v_accrued, 'treasury_id', v_tr_id
    ),
    CASE WHEN v_accrued THEN 'ترحيل مصروف مستحق (2130)' ELSE 'ترحيل مصروف تشغيلي' END
  );

  RETURN jsonb_build_object(
    'ok', true,
    'expense_id', v_exp_id,
    'expense_number', v_exp_number,
    'journal_entry_id', (v_je_res->>'journal_entry_id')::UUID,
    'entry_number', v_je_res->>'entry_number',
    'amount', v_amt,
    'is_accrued', v_accrued,
    'payment_status', CASE WHEN v_accrued THEN 'unpaid' ELSE 'paid' END,
    'balance_due', CASE WHEN v_accrued THEN v_amt ELSE 0 END,
    'treasury_id', v_tr_id,
    'payment_method_id', v_pm_id
  );
END;
$$;

REVOKE ALL ON FUNCTION public.post_operating_expense(UUID, TEXT, NUMERIC, TEXT, DATE, TEXT, TEXT, TEXT, UUID, UUID, BOOLEAN, UUID, DATE, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_operating_expense(UUID, TEXT, NUMERIC, TEXT, DATE, TEXT, TEXT, TEXT, UUID, UUID, BOOLEAN, UUID, DATE, TEXT) TO authenticated;

-- Canonical alias RPC matching v8.0.0 naming (record_operating_expense_accounting)
CREATE OR REPLACE FUNCTION public.record_operating_expense_accounting(
  p_restaurant_id      UUID,
  p_category           TEXT,
  p_amount             NUMERIC,
  p_payment_method     TEXT DEFAULT 'cash',
  p_expense_date       DATE DEFAULT NULL,
  p_account_system_key TEXT DEFAULT 'OPEX_GENERAL',
  p_note               TEXT DEFAULT '',
  p_idempotency_key    TEXT DEFAULT NULL,
  p_payment_method_id  UUID DEFAULT NULL,
  p_treasury_id        UUID DEFAULT NULL,
  p_is_accrued         BOOLEAN DEFAULT false,
  p_expense_account_id UUID DEFAULT NULL,
  p_due_date           DATE DEFAULT NULL,
  p_vendor_name        TEXT DEFAULT ''
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  RETURN public.post_operating_expense(
    p_restaurant_id, p_category, p_amount, p_payment_method, p_expense_date,
    p_account_system_key, p_note, p_idempotency_key,
    p_payment_method_id, p_treasury_id, p_is_accrued, p_expense_account_id,
    p_due_date, p_vendor_name
  );
END;
$$;

REVOKE ALL ON FUNCTION public.record_operating_expense_accounting(UUID, TEXT, NUMERIC, TEXT, DATE, TEXT, TEXT, TEXT, UUID, UUID, BOOLEAN, UUID, DATE, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_operating_expense_accounting(UUID, TEXT, NUMERIC, TEXT, DATE, TEXT, TEXT, TEXT, UUID, UUID, BOOLEAN, UUID, DATE, TEXT) TO authenticated;

-- Settle an accrued expense (DR 2130 ACCRUED_EXPENSES / CR Dynamic Treasury GL)
CREATE OR REPLACE FUNCTION public.settle_accrued_expense(
  p_restaurant_id     UUID,
  p_expense_id        UUID,
  p_amount            NUMERIC,
  p_payment_method    TEXT DEFAULT 'cash',
  p_payment_method_id UUID DEFAULT NULL,
  p_treasury_id       UUID DEFAULT NULL,
  p_settlement_date   DATE DEFAULT NULL,
  p_notes             TEXT DEFAULT '',
  p_idempotency_key   TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_existing    RECORD;
  v_exp         RECORD;
  v_ch          RECORD;
  v_amt         NUMERIC(15,3) := ROUND(COALESCE(p_amount, 0), 3);
  v_date        DATE := COALESCE(p_settlement_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_idem        TEXT := NULLIF(btrim(COALESCE(p_idempotency_key, '')), '');
  v_set_id      UUID := gen_random_uuid();
  v_set_num     TEXT;
  v_new_paid    NUMERIC(15,3);
  v_new_due     NUMERIC(15,3);
  v_je_res      JSONB;
BEGIN
  IF (SELECT auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: سداد المصاريف المستحقة يتطلب صلاحية المالك أو المدير';
  END IF;

  IF v_amt <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: مبلغ السداد يجب أن يكون أكبر من صفر';
  END IF;

  IF v_idem IS NOT NULL THEN
    SELECT id, settlement_number, journal_entry_id, amount
    INTO v_existing
    FROM public.accrued_expense_settlements
    WHERE restaurant_id = p_restaurant_id AND idempotency_key = v_idem
    LIMIT 1;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'settlement_id', v_existing.id,
        'settlement_number', v_existing.settlement_number,
        'journal_entry_id', v_existing.journal_entry_id,
        'amount', v_existing.amount
      );
    END IF;
  END IF;

  SELECT * INTO v_exp
  FROM public.operating_expenses
  WHERE id = p_expense_id AND restaurant_id = p_restaurant_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'EXPENSE_NOT_FOUND: المصروف غير موجود في هذا المتجر';
  END IF;

  IF NOT COALESCE(v_exp.is_accrued, false) THEN
    RAISE EXCEPTION 'NOT_ACCRUED_EXPENSE: هذا المصروف مدفوع مسبقاً وليس مصروفاً مستحقاً (2130)';
  END IF;

  IF v_amt > COALESCE(v_exp.balance_due, 0) THEN
    RAISE EXCEPTION 'SETTLEMENT_EXCEEDS_DUE: مبلغ السداد (% د.ل) يتجاوز المتبقي المستحق (% د.ل)', v_amt, COALESCE(v_exp.balance_due, 0);
  END IF;

  SELECT * INTO v_ch
  FROM public._resolve_purchase_payment_channel(
    p_restaurant_id, p_payment_method, p_payment_method_id, p_treasury_id
  );
  IF v_ch.method_type = 'credit' OR v_ch.gl_account_id IS NULL THEN
    RAISE EXCEPTION 'INVALID_TREASURY: وسيلة سداد المصروف المستحق يجب أن ترتبط بخزينة أو مصرف صالح';
  END IF;

  v_set_num := public.next_accounting_number(p_restaurant_id, 'AES', EXTRACT(YEAR FROM v_date)::INTEGER);

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    v_date,
    'accrual_settlement',
    'سداد مصروف مستحق ' || v_set_num || ' — ' || COALESCE(v_exp.expense_number, ''),
    jsonb_build_array(
      jsonb_build_object(
        'system_key', 'ACCRUED_EXPENSES', 'debit', v_amt, 'credit', 0,
        'memo', 'إقفال/تخفيض مصروف مستحق ' || COALESCE(v_exp.expense_number, '')
      ),
      jsonb_build_object(
        'account_id', v_ch.gl_account_id, 'debit', 0, 'credit', v_amt,
        'memo', 'صرف سداد مصروف مستحق ' || v_set_num
      )
    ),
    'accrued_expense_settlements',
    v_set_id,
    CASE WHEN v_idem IS NOT NULL THEN 'JE:' || v_idem ELSE NULL END
  );

  INSERT INTO public.accrued_expense_settlements (
    id, restaurant_id, settlement_number, expense_id, settlement_date,
    amount, payment_method, payment_method_id, treasury_id, gl_account_id,
    journal_entry_id, notes, idempotency_key, created_by
  )
  VALUES (
    v_set_id, p_restaurant_id, v_set_num, v_exp.id, v_date,
    v_amt, v_ch.resolved_code, v_ch.payment_method_id, v_ch.treasury_id, v_ch.gl_account_id,
    (v_je_res->>'journal_entry_id')::UUID, COALESCE(btrim(p_notes), ''), v_idem, (SELECT auth.uid())
  );

  v_new_paid := ROUND(COALESCE(v_exp.paid_amount, 0) + v_amt, 3);
  v_new_due  := GREATEST(0, ROUND(COALESCE(v_exp.balance_due, 0) - v_amt, 3));

  UPDATE public.operating_expenses
  SET paid_amount    = v_new_paid,
      balance_due    = v_new_due,
      payment_status = CASE WHEN v_new_due = 0 THEN 'paid' ELSE 'partial' END
  WHERE id = v_exp.id;

  RETURN jsonb_build_object(
    'ok', true,
    'settlement_id', v_set_id,
    'settlement_number', v_set_num,
    'expense_id', v_exp.id,
    'amount', v_amt,
    'balance_due_after', v_new_due,
    'payment_status', CASE WHEN v_new_due = 0 THEN 'paid' ELSE 'partial' END,
    'journal_entry_id', (v_je_res->>'journal_entry_id')::UUID,
    'entry_number', v_je_res->>'entry_number'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.settle_accrued_expense(UUID, UUID, NUMERIC, TEXT, UUID, UUID, DATE, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.settle_accrued_expense(UUID, UUID, NUMERIC, TEXT, UUID, UUID, DATE, TEXT, TEXT) TO authenticated;

-- ----------------------------------------------------------------------------
-- PART E: Fixed Assets, Straight-Line Depreciation & Disposal (PPE — IAS 16)
-- ----------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS public.fixed_assets (
  id                           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id                UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  asset_code                   TEXT NOT NULL,
  name_ar                      TEXT NOT NULL,
  name_en                      TEXT NOT NULL DEFAULT '',
  category                     TEXT NOT NULL DEFAULT 'equipment'
    CHECK (category IN ('furniture', 'equipment', 'leasehold', 'vehicle', 'other')),
  asset_gl_account_id          UUID NOT NULL REFERENCES public.chart_of_accounts(id) ON DELETE RESTRICT,
  accum_depr_gl_account_id     UUID NOT NULL REFERENCES public.chart_of_accounts(id) ON DELETE RESTRICT,
  depr_expense_gl_account_id   UUID NOT NULL REFERENCES public.chart_of_accounts(id) ON DELETE RESTRICT,
  acquisition_date             DATE NOT NULL,
  in_service_date              DATE NOT NULL,
  acquisition_cost             NUMERIC(15,3) NOT NULL CHECK (acquisition_cost > 0),
  salvage_value                NUMERIC(15,3) NOT NULL DEFAULT 0 CHECK (salvage_value >= 0),
  useful_life_months           INTEGER NOT NULL CHECK (useful_life_months > 0),
  depreciation_method          TEXT NOT NULL DEFAULT 'straight_line'
    CHECK (depreciation_method IN ('straight_line')),
  accumulated_depreciation     NUMERIC(15,3) NOT NULL DEFAULT 0 CHECK (accumulated_depreciation >= 0),
  net_book_value               NUMERIC(15,3) NOT NULL CHECK (net_book_value >= 0),
  status                       TEXT NOT NULL DEFAULT 'active'
    CHECK (status IN ('active', 'fully_depreciated', 'disposed')),
  payment_method               TEXT NOT NULL DEFAULT 'bank',
  payment_method_id            UUID REFERENCES public.payment_methods(id) ON DELETE RESTRICT,
  treasury_id                  UUID REFERENCES public.treasuries(id) ON DELETE RESTRICT,
  supplier_id                  UUID REFERENCES public.suppliers(id) ON DELETE RESTRICT,
  acquisition_journal_entry_id UUID REFERENCES public.journal_entries(id) ON DELETE RESTRICT,
  disposal_date                DATE,
  disposal_proceeds            NUMERIC(15,3),
  disposal_gain_loss           NUMERIC(15,3),
  disposal_journal_entry_id    UUID REFERENCES public.journal_entries(id) ON DELETE RESTRICT,
  notes                        TEXT NOT NULL DEFAULT '',
  idempotency_key              TEXT,
  created_by                   UUID,
  created_at                   TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at                   TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT chk_fixed_assets_salvage_lt_cost CHECK (salvage_value < acquisition_cost)
);

CREATE INDEX IF NOT EXISTS idx_fa_rest_id          ON public.fixed_assets (restaurant_id);
CREATE INDEX IF NOT EXISTS idx_fa_asset_gl         ON public.fixed_assets (asset_gl_account_id);
CREATE INDEX IF NOT EXISTS idx_fa_accum_gl         ON public.fixed_assets (accum_depr_gl_account_id);
CREATE INDEX IF NOT EXISTS idx_fa_depr_exp_gl      ON public.fixed_assets (depr_expense_gl_account_id);
CREATE INDEX IF NOT EXISTS idx_fa_pm_id            ON public.fixed_assets (payment_method_id);
CREATE INDEX IF NOT EXISTS idx_fa_treasury_id      ON public.fixed_assets (treasury_id);
CREATE INDEX IF NOT EXISTS idx_fa_supplier_id      ON public.fixed_assets (supplier_id);
CREATE INDEX IF NOT EXISTS idx_fa_acq_je_id        ON public.fixed_assets (acquisition_journal_entry_id);
CREATE INDEX IF NOT EXISTS idx_fa_disp_je_id       ON public.fixed_assets (disposal_journal_entry_id);

CREATE UNIQUE INDEX IF NOT EXISTS uq_fixed_assets_code
  ON public.fixed_assets (restaurant_id, asset_code);
CREATE UNIQUE INDEX IF NOT EXISTS uq_fixed_assets_idempotency
  ON public.fixed_assets (restaurant_id, idempotency_key)
  WHERE idempotency_key IS NOT NULL;

CREATE OR REPLACE FUNCTION public.guard_fixed_assets_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'IMMUTABLE_FIXED_ASSET: لا يمكن حذف أصل ثابت مسجل (%) — استخدم استبعاد الأصل (dispose_fixed_asset)', OLD.asset_code;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    IF OLD.status = 'disposed' THEN
      RAISE EXCEPTION 'IMMUTABLE_DISPOSED_ASSET: لا يمكن تعديل أصل ثابت تم استبعاده (%)', OLD.asset_code;
    END IF;

    IF NEW.restaurant_id                   IS DISTINCT FROM OLD.restaurant_id
       OR NEW.asset_code                   IS DISTINCT FROM OLD.asset_code
       OR NEW.asset_gl_account_id          IS DISTINCT FROM OLD.asset_gl_account_id
       OR NEW.acquisition_date             IS DISTINCT FROM OLD.acquisition_date
       OR NEW.acquisition_cost             IS DISTINCT FROM OLD.acquisition_cost
       OR NEW.salvage_value                IS DISTINCT FROM OLD.salvage_value
       OR NEW.useful_life_months           IS DISTINCT FROM OLD.useful_life_months
       OR (OLD.acquisition_journal_entry_id IS NOT NULL
           AND NEW.acquisition_journal_entry_id IS DISTINCT FROM OLD.acquisition_journal_entry_id)
    THEN
      RAISE EXCEPTION 'IMMUTABLE_FIXED_ASSET: لا يمكن تعديل التكلفة التاريخية أو بيانات الاستحواذ الأساسية للأصل الثابت (%)', OLD.asset_code;
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_fixed_assets_guard ON public.fixed_assets;
CREATE TRIGGER trg_fixed_assets_guard
  BEFORE UPDATE OR DELETE ON public.fixed_assets
  FOR EACH ROW EXECUTE FUNCTION public.guard_fixed_assets_mutation();

ALTER TABLE public.fixed_assets ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS fixed_assets_mgr_select ON public.fixed_assets;
CREATE POLICY fixed_assets_mgr_select ON public.fixed_assets
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']));

REVOKE ALL ON TABLE public.fixed_assets FROM PUBLIC, anon;
REVOKE INSERT, UPDATE, DELETE ON TABLE public.fixed_assets FROM authenticated;
GRANT SELECT ON TABLE public.fixed_assets TO authenticated;

-- Fixed Asset Monthly Depreciations (Immutable Subledger)
CREATE TABLE IF NOT EXISTS public.fixed_asset_depreciations (
  id                  UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id       UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  fixed_asset_id      UUID NOT NULL REFERENCES public.fixed_assets(id) ON DELETE RESTRICT,
  depreciation_number TEXT NOT NULL,
  period_year         INTEGER NOT NULL CHECK (period_year BETWEEN 2000 AND 2100),
  period_month        INTEGER NOT NULL CHECK (period_month BETWEEN 1 AND 12),
  posting_date        DATE NOT NULL,
  depreciation_amount NUMERIC(15,3) NOT NULL CHECK (depreciation_amount > 0),
  accumulated_after   NUMERIC(15,3) NOT NULL CHECK (accumulated_after >= 0),
  nbv_after           NUMERIC(15,3) NOT NULL CHECK (nbv_after >= 0),
  journal_entry_id    UUID NOT NULL REFERENCES public.journal_entries(id) ON DELETE RESTRICT,
  idempotency_key     TEXT,
  created_by          UUID,
  created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT uq_fad_asset_period UNIQUE (fixed_asset_id, period_year, period_month)
);

CREATE INDEX IF NOT EXISTS idx_fad_rest_id  ON public.fixed_asset_depreciations (restaurant_id);
CREATE INDEX IF NOT EXISTS idx_fad_asset_id ON public.fixed_asset_depreciations (fixed_asset_id);
CREATE INDEX IF NOT EXISTS idx_fad_je_id    ON public.fixed_asset_depreciations (journal_entry_id);

CREATE UNIQUE INDEX IF NOT EXISTS uq_fad_number
  ON public.fixed_asset_depreciations (restaurant_id, depreciation_number);
CREATE UNIQUE INDEX IF NOT EXISTS uq_fad_idempotency
  ON public.fixed_asset_depreciations (restaurant_id, idempotency_key)
  WHERE idempotency_key IS NOT NULL;

CREATE OR REPLACE FUNCTION public.guard_fixed_asset_depr_immutable()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  RAISE EXCEPTION 'IMMUTABLE_DEPRECIATION: لا يمكن تعديل أو حذف قيد إهلاك مرحّل (%)', COALESCE(OLD.depreciation_number, OLD.id::text);
END;
$$;

DROP TRIGGER IF EXISTS trg_fixed_asset_depr_immutable ON public.fixed_asset_depreciations;
CREATE TRIGGER trg_fixed_asset_depr_immutable
  BEFORE UPDATE OR DELETE ON public.fixed_asset_depreciations
  FOR EACH ROW EXECUTE FUNCTION public.guard_fixed_asset_depr_immutable();

ALTER TABLE public.fixed_asset_depreciations ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS fad_mgr_select ON public.fixed_asset_depreciations;
CREATE POLICY fad_mgr_select ON public.fixed_asset_depreciations
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']));

REVOKE ALL ON TABLE public.fixed_asset_depreciations FROM PUBLIC, anon;
REVOKE INSERT, UPDATE, DELETE ON TABLE public.fixed_asset_depreciations FROM authenticated;
GRANT SELECT ON TABLE public.fixed_asset_depreciations TO authenticated;

-- 1. Register / Acquire Fixed Asset (IAS 16)
CREATE OR REPLACE FUNCTION public.register_fixed_asset(
  p_restaurant_id       UUID,
  p_name_ar             TEXT,
  p_category            TEXT DEFAULT 'equipment',
  p_acquisition_cost    NUMERIC DEFAULT 0,
  p_salvage_value       NUMERIC DEFAULT 0,
  p_useful_life_months  INTEGER DEFAULT 60,
  p_acquisition_date    DATE DEFAULT NULL,
  p_payment_method      TEXT DEFAULT 'bank',
  p_payment_method_id   UUID DEFAULT NULL,
  p_treasury_id         UUID DEFAULT NULL,
  p_supplier_id         UUID DEFAULT NULL,
  p_asset_gl_account_id UUID DEFAULT NULL,
  p_name_en             TEXT DEFAULT '',
  p_notes               TEXT DEFAULT '',
  p_idempotency_key     TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_existing      RECORD;
  v_ch            RECORD;
  v_cost          NUMERIC(15,3) := ROUND(COALESCE(p_acquisition_cost, 0), 3);
  v_salvage       NUMERIC(15,3) := ROUND(COALESCE(p_salvage_value, 0), 3);
  v_date          DATE := COALESCE(p_acquisition_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_idem          TEXT := NULLIF(btrim(COALESCE(p_idempotency_key, '')), '');
  v_cat           TEXT := LOWER(btrim(COALESCE(p_category, 'equipment')));
  v_pm_mode       TEXT := LOWER(btrim(COALESCE(p_payment_method, 'bank')));
  v_asset_id      UUID := gen_random_uuid();
  v_asset_code    TEXT;
  v_asset_gl_id   UUID;
  v_accum_gl_id   UUID;
  v_depr_gl_id    UUID;
  v_credit_line   JSONB;
  v_pm_id         UUID := NULL;
  v_tr_id         UUID := NULL;
  v_je_res        JSONB;
BEGIN
  IF (SELECT auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تسجيل واستحواذ الأصول الثابتة يتطلب صلاحية المالك أو المدير';
  END IF;

  IF NULLIF(btrim(COALESCE(p_name_ar, '')), '') IS NULL THEN
    RAISE EXCEPTION 'NAME_REQUIRED: يجب إدخال اسم الأصل الثابت';
  END IF;
  IF v_cat NOT IN ('furniture', 'equipment', 'leasehold', 'vehicle', 'other') THEN
    RAISE EXCEPTION 'INVALID_CATEGORY: تصنيف الأصل يجب أن يكون furniture أو equipment أو leasehold أو vehicle أو other';
  END IF;
  IF v_cost <= 0 THEN
    RAISE EXCEPTION 'INVALID_COST: تكلفة الأصل يجب أن تكون أكبر من صفر';
  END IF;
  IF v_salvage < 0 OR v_salvage >= v_cost THEN
    RAISE EXCEPTION 'INVALID_SALVAGE: القيمة التخريدية يجب أن تكون >= 0 وأقل من تكلفة الأصل';
  END IF;
  IF p_useful_life_months IS NULL OR p_useful_life_months <= 0 THEN
    RAISE EXCEPTION 'INVALID_USEFUL_LIFE: العمر الإنتاجي بالأشهر يجب أن يكون أكبر من صفر';
  END IF;

  IF v_idem IS NOT NULL THEN
    SELECT id, asset_code, acquisition_journal_entry_id, acquisition_cost, net_book_value
    INTO v_existing
    FROM public.fixed_assets
    WHERE restaurant_id = p_restaurant_id AND idempotency_key = v_idem
    LIMIT 1;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'fixed_asset_id', v_existing.id,
        'asset_code', v_existing.asset_code,
        'journal_entry_id', v_existing.acquisition_journal_entry_id,
        'acquisition_cost', v_existing.acquisition_cost,
        'net_book_value', v_existing.net_book_value
      );
    END IF;
  END IF;

  PERFORM public.seed_default_coa(p_restaurant_id);

  IF p_asset_gl_account_id IS NOT NULL THEN
    SELECT id INTO v_asset_gl_id
    FROM public.chart_of_accounts
    WHERE id = p_asset_gl_account_id
      AND restaurant_id = p_restaurant_id
      AND account_type = 'asset'
      AND is_active = true
      AND is_group = false;
  ELSE
    SELECT id INTO v_asset_gl_id
    FROM public.chart_of_accounts
    WHERE restaurant_id = p_restaurant_id
      AND system_key = CASE v_cat
        WHEN 'furniture' THEN 'PPE_FURNITURE'
        WHEN 'leasehold' THEN 'PPE_LEASEHOLD'
        ELSE 'PPE_EQUIPMENT'
      END
      AND is_active = true
    LIMIT 1;
  END IF;

  SELECT id INTO v_accum_gl_id FROM public.chart_of_accounts
  WHERE restaurant_id = p_restaurant_id AND system_key = 'ACCUM_DEPRECIATION' AND is_active = true LIMIT 1;

  SELECT id INTO v_depr_gl_id FROM public.chart_of_accounts
  WHERE restaurant_id = p_restaurant_id AND system_key = 'OPEX_DEPRECIATION' AND is_active = true LIMIT 1;

  IF v_asset_gl_id IS NULL OR v_accum_gl_id IS NULL OR v_depr_gl_id IS NULL THEN
    RAISE EXCEPTION 'PPE_COA_MISSING: حسابات الأصول الثابتة أو الإهلاك غير مهيأة في دليل الحسابات';
  END IF;

  v_asset_code := public.next_accounting_number(p_restaurant_id, 'FA', EXTRACT(YEAR FROM v_date)::INTEGER);

  IF v_pm_mode IN ('opening', 'capital') AND p_treasury_id IS NULL AND p_payment_method_id IS NULL THEN
    v_credit_line := jsonb_build_object(
      'system_key', 'OWNER_CAPITAL', 'debit', 0, 'credit', v_cost,
      'memo', 'مساهمة أصل ثابت في رأس المال — ' || v_asset_code
    );
  ELSIF v_pm_mode = 'credit' AND p_treasury_id IS NULL AND p_payment_method_id IS NULL THEN
    v_credit_line := jsonb_build_object(
      'system_key', 'AP_SUPPLIERS', 'debit', 0, 'credit', v_cost,
      'party_type', CASE WHEN p_supplier_id IS NOT NULL THEN 'supplier' ELSE NULL END,
      'party_id', p_supplier_id,
      'memo', 'شراء أصل ثابت على الحساب — ' || v_asset_code
    );
  ELSE
    SELECT * INTO v_ch
    FROM public._resolve_purchase_payment_channel(
      p_restaurant_id, v_pm_mode, p_payment_method_id, p_treasury_id
    );
    IF v_ch.gl_account_id IS NULL THEN
      RAISE EXCEPTION 'INVALID_TREASURY: وسيلة سداد الاستحواذ على الأصل الثابت غير صالحة';
    END IF;
    v_pm_mode := v_ch.resolved_code;
    v_pm_id   := v_ch.payment_method_id;
    v_tr_id   := v_ch.treasury_id;
    v_credit_line := jsonb_build_object(
      'account_id', v_ch.gl_account_id, 'debit', 0, 'credit', v_cost,
      'memo', 'سداد استحواذ أصل ثابت — ' || v_asset_code
    );
  END IF;

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    v_date,
    'ppe_acquisition',
    'استحواذ أصل ثابت (IAS 16) ' || v_asset_code || ' — ' || btrim(p_name_ar),
    jsonb_build_array(
      jsonb_build_object(
        'account_id', v_asset_gl_id, 'debit', v_cost, 'credit', 0,
        'memo', 'رسملة أصل ثابت ' || v_asset_code || ' — ' || btrim(p_name_ar)
      ),
      v_credit_line
    ),
    'fixed_assets',
    v_asset_id,
    CASE WHEN v_idem IS NOT NULL THEN 'JE:' || v_idem ELSE NULL END
  );

  INSERT INTO public.fixed_assets (
    id, restaurant_id, asset_code, name_ar, name_en, category,
    asset_gl_account_id, accum_depr_gl_account_id, depr_expense_gl_account_id,
    acquisition_date, in_service_date, acquisition_cost, salvage_value,
    useful_life_months, depreciation_method, accumulated_depreciation, net_book_value,
    status, payment_method, payment_method_id, treasury_id, supplier_id,
    acquisition_journal_entry_id, notes, idempotency_key, created_by
  )
  VALUES (
    v_asset_id, p_restaurant_id, v_asset_code, btrim(p_name_ar), btrim(COALESCE(p_name_en, '')), v_cat,
    v_asset_gl_id, v_accum_gl_id, v_depr_gl_id,
    v_date, v_date, v_cost, v_salvage,
    p_useful_life_months, 'straight_line', 0, v_cost,
    'active', v_pm_mode, v_pm_id, v_tr_id, p_supplier_id,
    (v_je_res->>'journal_entry_id')::UUID, COALESCE(btrim(p_notes), ''), v_idem, (SELECT auth.uid())
  );

  RETURN jsonb_build_object(
    'ok', true,
    'fixed_asset_id', v_asset_id,
    'asset_code', v_asset_code,
    'acquisition_cost', v_cost,
    'salvage_value', v_salvage,
    'useful_life_months', p_useful_life_months,
    'monthly_depreciation', ROUND((v_cost - v_salvage) / p_useful_life_months, 3),
    'net_book_value', v_cost,
    'journal_entry_id', (v_je_res->>'journal_entry_id')::UUID,
    'entry_number', v_je_res->>'entry_number'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.register_fixed_asset(UUID, TEXT, TEXT, NUMERIC, NUMERIC, INTEGER, DATE, TEXT, UUID, UUID, UUID, UUID, TEXT, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.register_fixed_asset(UUID, TEXT, TEXT, NUMERIC, NUMERIC, INTEGER, DATE, TEXT, UUID, UUID, UUID, UUID, TEXT, TEXT, TEXT) TO authenticated;

-- 2. Post Monthly Straight-Line Depreciation (IAS 16)
CREATE OR REPLACE FUNCTION public.post_monthly_depreciation(
  p_restaurant_id   UUID,
  p_period_year     INTEGER,
  p_period_month    INTEGER,
  p_posting_date    DATE DEFAULT NULL,
  p_asset_id        UUID DEFAULT NULL,
  p_idempotency_key TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_month_end   DATE;
  v_post_date   DATE;
  v_asset       RECORD;
  v_depr_base   NUMERIC(15,3);
  v_rem_depr    NUMERIC(15,3);
  v_monthly     NUMERIC(15,3);
  v_new_accum   NUMERIC(15,3);
  v_new_nbv     NUMERIC(15,3);
  v_new_status  TEXT;
  v_fad_id      UUID;
  v_fad_num     TEXT;
  v_je_res      JSONB;
  v_total_depr  NUMERIC(15,3) := 0;
  v_count       INTEGER := 0;
  v_items       JSONB := '[]'::jsonb;
  v_idem        TEXT := NULLIF(btrim(COALESCE(p_idempotency_key, '')), '');
BEGIN
  IF (SELECT auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: ترحيل الإهلاك الشهري يتطلب صلاحية المالك أو المدير';
  END IF;

  IF p_period_year IS NULL OR p_period_year NOT BETWEEN 2000 AND 2100
     OR p_period_month IS NULL OR p_period_month NOT BETWEEN 1 AND 12 THEN
    RAISE EXCEPTION 'INVALID_PERIOD: السنة أو الشهر غير صالح';
  END IF;

  v_month_end := (make_date(p_period_year, p_period_month, 1) + INTERVAL '1 month' - INTERVAL '1 day')::DATE;
  v_post_date := COALESCE(p_posting_date, v_month_end);

  FOR v_asset IN
    SELECT *
    FROM public.fixed_assets
    WHERE restaurant_id = p_restaurant_id
      AND status = 'active'
      AND in_service_date <= v_month_end
      AND (p_asset_id IS NULL OR id = p_asset_id)
    ORDER BY id ASC
    FOR UPDATE
  LOOP
    -- Skip if already depreciated for this period (idempotent per asset/period)
    IF EXISTS (
      SELECT 1 FROM public.fixed_asset_depreciations
      WHERE fixed_asset_id = v_asset.id
        AND period_year = p_period_year
        AND period_month = p_period_month
    ) THEN
      CONTINUE;
    END IF;

    v_depr_base := ROUND(v_asset.acquisition_cost - v_asset.salvage_value, 3);
    v_rem_depr  := ROUND(v_depr_base - v_asset.accumulated_depreciation, 3);
    IF v_rem_depr <= 0 THEN
      UPDATE public.fixed_assets
      SET status = 'fully_depreciated', updated_at = now()
      WHERE id = v_asset.id;
      CONTINUE;
    END IF;

    v_monthly   := LEAST(v_rem_depr, ROUND(v_depr_base / v_asset.useful_life_months, 3));
    IF v_monthly <= 0 THEN CONTINUE; END IF;

    v_new_accum  := ROUND(v_asset.accumulated_depreciation + v_monthly, 3);
    v_new_nbv    := ROUND(v_asset.acquisition_cost - v_new_accum, 3);
    v_new_status := CASE WHEN v_new_accum >= v_depr_base THEN 'fully_depreciated' ELSE 'active' END;
    v_fad_id     := gen_random_uuid();
    v_fad_num    := public.next_accounting_number(p_restaurant_id, 'DEP', p_period_year);

    v_je_res := public.post_journal_entry(
      p_restaurant_id,
      v_post_date,
      'depreciation',
      'إهلاك شهري ' || v_fad_num || ' (' || p_period_year || '-' || LPAD(p_period_month::text, 2, '0') || ') — ' || v_asset.asset_code,
      jsonb_build_array(
        jsonb_build_object(
          'account_id', v_asset.depr_expense_gl_account_id, 'debit', v_monthly, 'credit', 0,
          'memo', 'مصروف إهلاك ' || v_asset.name_ar || ' — ' || v_asset.asset_code
        ),
        jsonb_build_object(
          'account_id', v_asset.accum_depr_gl_account_id, 'debit', 0, 'credit', v_monthly,
          'memo', 'مجمع إهلاك ' || v_asset.name_ar || ' — ' || v_asset.asset_code
        )
      ),
      'fixed_asset_depreciations',
      v_fad_id,
      CASE WHEN v_idem IS NOT NULL THEN 'JE:' || v_idem || ':' || v_asset.id::text ELSE NULL END
    );

    INSERT INTO public.fixed_asset_depreciations (
      id, restaurant_id, fixed_asset_id, depreciation_number,
      period_year, period_month, posting_date,
      depreciation_amount, accumulated_after, nbv_after,
      journal_entry_id, idempotency_key, created_by
    )
    VALUES (
      v_fad_id, p_restaurant_id, v_asset.id, v_fad_num,
      p_period_year, p_period_month, v_post_date,
      v_monthly, v_new_accum, v_new_nbv,
      (v_je_res->>'journal_entry_id')::UUID,
      CASE WHEN v_idem IS NOT NULL THEN v_idem || ':' || v_asset.id::text ELSE NULL END,
      (SELECT auth.uid())
    );

    UPDATE public.fixed_assets
    SET accumulated_depreciation = v_new_accum,
        net_book_value           = v_new_nbv,
        status                   = v_new_status,
        updated_at               = now()
    WHERE id = v_asset.id;

    v_total_depr := ROUND(v_total_depr + v_monthly, 3);
    v_count      := v_count + 1;
    v_items      := v_items || jsonb_build_array(jsonb_build_object(
      'fixed_asset_id', v_asset.id,
      'asset_code', v_asset.asset_code,
      'depreciation_id', v_fad_id,
      'depreciation_number', v_fad_num,
      'depreciation_amount', v_monthly,
      'accumulated_after', v_new_accum,
      'nbv_after', v_new_nbv,
      'status', v_new_status,
      'journal_entry_id', (v_je_res->>'journal_entry_id')::UUID
    ));
  END LOOP;

  RETURN jsonb_build_object(
    'ok', true,
    'period_year', p_period_year,
    'period_month', p_period_month,
    'posting_date', v_post_date,
    'assets_depreciated', v_count,
    'total_depreciation', v_total_depr,
    'items', v_items
  );
END;
$$;

REVOKE ALL ON FUNCTION public.post_monthly_depreciation(UUID, INTEGER, INTEGER, DATE, UUID, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_monthly_depreciation(UUID, INTEGER, INTEGER, DATE, UUID, TEXT) TO authenticated;

-- 3. Dispose Fixed Asset (IAS 16.67-71 Derecognition + Gain/Loss)
CREATE OR REPLACE FUNCTION public.dispose_fixed_asset(
  p_restaurant_id     UUID,
  p_fixed_asset_id    UUID,
  p_disposal_date     DATE DEFAULT NULL,
  p_proceeds          NUMERIC DEFAULT 0,
  p_payment_method    TEXT DEFAULT 'cash',
  p_payment_method_id UUID DEFAULT NULL,
  p_treasury_id       UUID DEFAULT NULL,
  p_notes             TEXT DEFAULT '',
  p_idempotency_key   TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_asset       RECORD;
  v_ch          RECORD;
  v_date        DATE := COALESCE(p_disposal_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_proceeds    NUMERIC(15,3) := ROUND(COALESCE(p_proceeds, 0), 3);
  v_nbv         NUMERIC(15,3);
  v_gain_loss   NUMERIC(15,3);
  v_je_lines    JSONB := '[]'::jsonb;
  v_je_res      JSONB;
  v_idem        TEXT := NULLIF(btrim(COALESCE(p_idempotency_key, '')), '');
BEGIN
  IF (SELECT auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: استبعاد الأصول الثابتة يتطلب صلاحية المالك أو المدير';
  END IF;

  IF v_proceeds < 0 THEN
    RAISE EXCEPTION 'INVALID_PROCEEDS: متحصلات الاستبعاد لا يمكن أن تكون سالبة';
  END IF;

  SELECT * INTO v_asset
  FROM public.fixed_assets
  WHERE id = p_fixed_asset_id AND restaurant_id = p_restaurant_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ASSET_NOT_FOUND: الأصل الثابت غير موجود في هذا المتجر';
  END IF;

  IF v_asset.status = 'disposed' THEN
    IF v_idem IS NOT NULL AND EXISTS (
      SELECT 1 FROM public.journal_entries
      WHERE id = v_asset.disposal_journal_entry_id AND idempotency_key = 'JE:' || v_idem
    ) THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'fixed_asset_id', v_asset.id,
        'asset_code', v_asset.asset_code,
        'disposal_proceeds', v_asset.disposal_proceeds,
        'disposal_gain_loss', v_asset.disposal_gain_loss,
        'journal_entry_id', v_asset.disposal_journal_entry_id
      );
    END IF;
    RAISE EXCEPTION 'ALREADY_DISPOSED: الأصل الثابت (%) مستبعد مسبقاً', v_asset.asset_code;
  END IF;

  PERFORM public.seed_default_coa(p_restaurant_id);

  v_nbv       := ROUND(v_asset.acquisition_cost - v_asset.accumulated_depreciation, 3);
  v_gain_loss := ROUND(v_proceeds - v_nbv, 3);

  -- DR Proceeds (if > 0)
  IF v_proceeds > 0 THEN
    SELECT * INTO v_ch
    FROM public._resolve_purchase_payment_channel(
      p_restaurant_id, p_payment_method, p_payment_method_id, p_treasury_id
    );
    IF v_ch.method_type = 'credit' OR v_ch.gl_account_id IS NULL THEN
      RAISE EXCEPTION 'INVALID_TREASURY: وسيلة استلام متحصلات الاستبعاد غير صالحة';
    END IF;
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'account_id', v_ch.gl_account_id, 'debit', v_proceeds, 'credit', 0,
      'memo', 'متحصلات بيع/استبعاد أصل ثابت — ' || v_asset.asset_code
    ));
  END IF;

  -- DR Accumulated Depreciation (if > 0)
  IF v_asset.accumulated_depreciation > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'account_id', v_asset.accum_depr_gl_account_id, 'debit', v_asset.accumulated_depreciation, 'credit', 0,
      'memo', 'إقفال مجمع إهلاك الأصل المستبعد — ' || v_asset.asset_code
    ));
  END IF;

  -- DR Loss on Disposal (if v_gain_loss < 0)
  IF v_gain_loss < 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'LOSS_ON_DISPOSAL', 'debit', ABS(v_gain_loss), 'credit', 0,
      'memo', 'خسارة استبعاد أصل ثابت — ' || v_asset.asset_code
    ));
  END IF;

  -- CR Asset Historical Cost
  v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
    'account_id', v_asset.asset_gl_account_id, 'debit', 0, 'credit', v_asset.acquisition_cost,
    'memo', 'استبعاد التكلفة التاريخية للأصل الثابت — ' || v_asset.asset_code
  ));

  -- CR Gain on Disposal (if v_gain_loss > 0)
  IF v_gain_loss > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'GAIN_ON_DISPOSAL', 'debit', 0, 'credit', v_gain_loss,
      'memo', 'ربح استبعاد أصل ثابت — ' || v_asset.asset_code
    ));
  END IF;

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    v_date,
    'ppe_disposal',
    'استبعاد أصل ثابت (IAS 16) ' || v_asset.asset_code || ' — ' || v_asset.name_ar,
    v_je_lines,
    'fixed_assets',
    v_asset.id,
    CASE WHEN v_idem IS NOT NULL THEN 'JE:' || v_idem ELSE NULL END
  );

  UPDATE public.fixed_assets
  SET status                    = 'disposed',
      net_book_value            = 0,
      disposal_date             = v_date,
      disposal_proceeds         = v_proceeds,
      disposal_gain_loss        = v_gain_loss,
      disposal_journal_entry_id = (v_je_res->>'journal_entry_id')::UUID,
      notes                     = CASE WHEN NULLIF(btrim(p_notes), '') IS NOT NULL
                                    THEN btrim(COALESCE(notes, '') || ' | ' || btrim(p_notes))
                                    ELSE notes END,
      updated_at                = now()
  WHERE id = v_asset.id;

  RETURN jsonb_build_object(
    'ok', true,
    'fixed_asset_id', v_asset.id,
    'asset_code', v_asset.asset_code,
    'disposal_date', v_date,
    'acquisition_cost', v_asset.acquisition_cost,
    'accumulated_depreciation', v_asset.accumulated_depreciation,
    'net_book_value_at_disposal', v_nbv,
    'disposal_proceeds', v_proceeds,
    'disposal_gain_loss', v_gain_loss,
    'journal_entry_id', (v_je_res->>'journal_entry_id')::UUID,
    'entry_number', v_je_res->>'entry_number'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.dispose_fixed_asset(UUID, UUID, DATE, NUMERIC, TEXT, UUID, UUID, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.dispose_fixed_asset(UUID, UUID, DATE, NUMERIC, TEXT, UUID, UUID, TEXT, TEXT) TO authenticated;

-- ----------------------------------------------------------------------------
-- PART F: Comprehensive Opening Voucher & Dynamic Owner Equity / Drawings
-- ----------------------------------------------------------------------------

-- 1. Upgrade post_opening_balances (100% backwards compatible + dynamic treasuries, extra GL lines, opening PPE)
DROP FUNCTION IF EXISTS public.post_opening_balances(UUID, DATE, NUMERIC, NUMERIC, JSONB, TEXT, TEXT);

CREATE OR REPLACE FUNCTION public.post_opening_balances(
  p_restaurant_id     UUID,
  p_posting_date      DATE,
  p_cash_amount       NUMERIC DEFAULT 0,
  p_bank_amount       NUMERIC DEFAULT 0,
  p_inventory_lines   JSONB DEFAULT '[]'::jsonb,
  p_description       TEXT DEFAULT 'قيد الأرصدة الافتتاحية وبضاعة أول المدة',
  p_idempotency_key   TEXT DEFAULT NULL,
  p_treasury_balances JSONB DEFAULT '[]'::jsonb,
  p_extra_lines       JSONB DEFAULT '[]'::jsonb,
  p_ppe_assets        JSONB DEFAULT '[]'::jsonb
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_cash           NUMERIC(15,3) := ROUND(COALESCE(p_cash_amount, 0), 3);
  v_bank           NUMERIC(15,3) := ROUND(COALESCE(p_bank_amount, 0), 3);
  v_inv_total      NUMERIC(15,3) := 0;
  v_tr_total       NUMERIC(15,3) := 0;
  v_ppe_cost_tot   NUMERIC(15,3) := 0;
  v_ppe_accum_tot  NUMERIC(15,3) := 0;
  v_extra_dr_tot   NUMERIC(15,3) := 0;
  v_extra_cr_tot   NUMERIC(15,3) := 0;
  v_total_dr       NUMERIC(15,3) := 0;
  v_total_cr       NUMERIC(15,3) := 0;
  v_equity_plug    NUMERIC(15,3) := 0;
  v_existing_je    RECORD;
  v_rec            RECORD;
  v_var            RECORD;
  v_tr             RECORD;
  v_elem           JSONB;
  v_new_qty        INTEGER;
  v_new_avg        NUMERIC(14,4);
  v_line_val       NUMERIC(15,3);
  v_je_lines       JSONB := '[]'::jsonb;
  v_je_res         JSONB;
  v_items_count    INTEGER := 0;
  v_ppe_count      INTEGER := 0;
  v_ppe_ids        UUID[] := ARRAY[]::UUID[];
  v_fa_id          UUID;
  v_fa_code        TEXT;
  v_fa_gl          UUID;
  v_accum_gl       UUID;
  v_depr_gl        UUID;
  v_fa_cost        NUMERIC(15,3);
  v_fa_accum       NUMERIC(15,3);
  v_fa_salvage     NUMERIC(15,3);
  v_fa_life        INTEGER;
  v_fa_cat         TEXT;
  v_line_dr        NUMERIC(15,3);
  v_line_cr        NUMERIC(15,3);
BEGIN
  IF (SELECT auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: ترحيل الأرصدة الافتتاحية يتطلب صلاحية المالك أو المدير';
  END IF;

  IF v_cash < 0 OR v_bank < 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: لا يمكن أن يكون الرصيد الافتتاحي للنقدية أو المصرف سالباً';
  END IF;

  IF p_inventory_lines IS NULL OR jsonb_typeof(p_inventory_lines) <> 'array' THEN
    RAISE EXCEPTION 'INVALID_LINES: يجب تمرير سطور المخزون الافتتاحي كمصفوفة JSON';
  END IF;
  IF p_treasury_balances IS NULL OR jsonb_typeof(p_treasury_balances) <> 'array' THEN
    RAISE EXCEPTION 'INVALID_TREASURY_BALANCES: يجب تمرير أرصدة الخزائن الافتتاحية كمصفوفة JSON';
  END IF;
  IF p_extra_lines IS NULL OR jsonb_typeof(p_extra_lines) <> 'array' THEN
    RAISE EXCEPTION 'INVALID_EXTRA_LINES: يجب تمرير السطور الافتتاحية الإضافية كمصفوفة JSON';
  END IF;
  IF p_ppe_assets IS NULL OR jsonb_typeof(p_ppe_assets) <> 'array' THEN
    RAISE EXCEPTION 'INVALID_PPE_ASSETS: يجب تمرير الأصول الثابتة الافتتاحية كمصفوفة JSON';
  END IF;

  IF p_idempotency_key IS NOT NULL THEN
    SELECT id, entry_number, fiscal_period_id INTO v_existing_je
    FROM public.journal_entries
    WHERE restaurant_id = p_restaurant_id
      AND idempotency_key = p_idempotency_key
    LIMIT 1;

    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'journal_entry_id', v_existing_je.id,
        'entry_number', v_existing_je.entry_number
      );
    END IF;
  END IF;

  PERFORM public.seed_default_coa(p_restaurant_id);

  -- 1. Inventory Opening Lines (deterministic variant_id order)
  FOR v_rec IN
    SELECT
      (elem->>'variant_id')::UUID AS variant_id,
      (elem->>'qty')::INTEGER AS qty,
      ROUND((elem->>'unit_cost')::NUMERIC, 4) AS unit_cost
    FROM jsonb_array_elements(p_inventory_lines) AS elem
    ORDER BY (elem->>'variant_id')::UUID
  LOOP
    IF v_rec.variant_id IS NULL OR v_rec.qty IS NULL OR v_rec.qty <= 0 OR v_rec.unit_cost IS NULL OR v_rec.unit_cost < 0 THEN
      RAISE EXCEPTION 'INVALID_OPENING_LINE: سطر مخزون افتتاحي غير صالح (الكمية > 0 والتكلفة >= 0)';
    END IF;

    SELECT id, stock_qty, moving_avg_cost, cost_price
    INTO v_var
    FROM public.product_variants
    WHERE id = v_rec.variant_id AND restaurant_id = p_restaurant_id
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'VARIANT_NOT_FOUND: الصنف/المتغير (%) غير موجود في هذا المتجر', v_rec.variant_id;
    END IF;

    v_line_val := ROUND(v_rec.qty * v_rec.unit_cost, 3);
    v_new_qty  := v_var.stock_qty + v_rec.qty;
    v_new_avg  := ROUND(((v_var.stock_qty * v_var.moving_avg_cost) + v_line_val) / v_new_qty, 4);

    UPDATE public.product_variants
    SET stock_qty       = v_new_qty,
        moving_avg_cost = v_new_avg,
        cost_price      = ROUND(v_new_avg, 3),
        updated_at      = now()
    WHERE id = v_var.id;

    INSERT INTO public.stock_movements (
      restaurant_id, variant_id, movement_type, qty_delta, balance_after,
      unit_cost, total_cost, avg_cost_after, ref_table, note
    )
    VALUES (
      p_restaurant_id, v_var.id, 'OPENING_BALANCE', v_rec.qty, v_new_qty,
      v_rec.unit_cost, v_line_val, v_new_avg, 'opening_balances',
      COALESCE(NULLIF(btrim(p_description), ''), 'بضاعة أول المدة')
    );

    v_inv_total   := ROUND(v_inv_total + v_line_val, 3);
    v_items_count := v_items_count + 1;
  END LOOP;

  -- 2. Legacy cash/bank opening amounts
  IF v_cash > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'CASH', 'debit', v_cash, 'credit', 0, 'memo', 'رصيد افتتاحي — الصندوق'
    ));
  END IF;
  IF v_bank > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'BANK', 'debit', v_bank, 'credit', 0, 'memo', 'رصيد افتتاحي — المصرف'
    ));
  END IF;
  IF v_inv_total > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'INVENTORY', 'debit', v_inv_total, 'credit', 0, 'memo', 'بضاعة أول المدة (IAS 2)'
    ));
  END IF;

  -- 3. Dynamic Treasury Opening Balances
  FOR v_elem IN SELECT * FROM jsonb_array_elements(p_treasury_balances)
  LOOP
    v_line_dr := ROUND(COALESCE((v_elem->>'amount')::NUMERIC, 0), 3);
    IF v_line_dr <= 0 THEN
      RAISE EXCEPTION 'INVALID_TREASURY_OPENING: رصيد الخزينة الافتتاحي يجب أن يكون أكبر من صفر';
    END IF;
    SELECT id, name_ar, gl_account_id INTO v_tr
    FROM public.treasuries
    WHERE id = (v_elem->>'treasury_id')::UUID
      AND restaurant_id = p_restaurant_id
      AND is_active = true;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'INVALID_TREASURY: الخزينة الافتتاحية غير موجودة أو غير نشطة';
    END IF;

    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'account_id', v_tr.gl_account_id, 'debit', v_line_dr, 'credit', 0,
      'memo', 'رصيد افتتاحي — ' || v_tr.name_ar
    ));
    v_tr_total := ROUND(v_tr_total + v_line_dr, 3);
  END LOOP;

  -- 4. Opening Fixed Assets (IAS 16)
  IF jsonb_array_length(p_ppe_assets) > 0 THEN
    SELECT id INTO v_accum_gl FROM public.chart_of_accounts
    WHERE restaurant_id = p_restaurant_id AND system_key = 'ACCUM_DEPRECIATION' AND is_active = true LIMIT 1;
    SELECT id INTO v_depr_gl FROM public.chart_of_accounts
    WHERE restaurant_id = p_restaurant_id AND system_key = 'OPEX_DEPRECIATION' AND is_active = true LIMIT 1;

    FOR v_elem IN SELECT * FROM jsonb_array_elements(p_ppe_assets)
    LOOP
      v_fa_cost    := ROUND(COALESCE((v_elem->>'acquisition_cost')::NUMERIC, 0), 3);
      v_fa_accum   := ROUND(COALESCE((v_elem->>'accumulated_depreciation')::NUMERIC, 0), 3);
      v_fa_salvage := ROUND(COALESCE((v_elem->>'salvage_value')::NUMERIC, 0), 3);
      v_fa_life    := COALESCE((v_elem->>'useful_life_months')::INTEGER, 60);
      v_fa_cat     := LOWER(btrim(COALESCE(v_elem->>'category', 'equipment')));

      IF v_fa_cost <= 0 OR v_fa_accum < 0 OR v_fa_accum > (v_fa_cost - v_fa_salvage) THEN
        RAISE EXCEPTION 'INVALID_OPENING_PPE: بيانات الأصل الثابت الافتتاحي غير صالحة';
      END IF;

      SELECT id INTO v_fa_gl
      FROM public.chart_of_accounts
      WHERE restaurant_id = p_restaurant_id
        AND system_key = CASE v_fa_cat
          WHEN 'furniture' THEN 'PPE_FURNITURE'
          WHEN 'leasehold' THEN 'PPE_LEASEHOLD'
          ELSE 'PPE_EQUIPMENT'
        END
        AND is_active = true
      LIMIT 1;

      v_fa_id   := gen_random_uuid();
      v_fa_code := public.next_accounting_number(p_restaurant_id, 'FA', EXTRACT(YEAR FROM p_posting_date)::INTEGER);

      INSERT INTO public.fixed_assets (
        id, restaurant_id, asset_code, name_ar, name_en, category,
        asset_gl_account_id, accum_depr_gl_account_id, depr_expense_gl_account_id,
        acquisition_date, in_service_date, acquisition_cost, salvage_value,
        useful_life_months, depreciation_method, accumulated_depreciation, net_book_value,
        status, payment_method, notes, created_by
      )
      VALUES (
        v_fa_id, p_restaurant_id, v_fa_code,
        COALESCE(NULLIF(btrim(v_elem->>'name_ar'), ''), 'أصل ثابت افتتاحي'),
        COALESCE(btrim(v_elem->>'name_en'), ''), v_fa_cat,
        v_fa_gl, v_accum_gl, v_depr_gl,
        COALESCE((v_elem->>'acquisition_date')::DATE, p_posting_date),
        COALESCE((v_elem->>'acquisition_date')::DATE, p_posting_date),
        v_fa_cost, v_fa_salvage, v_fa_life, 'straight_line',
        v_fa_accum, ROUND(v_fa_cost - v_fa_accum, 3),
        CASE WHEN v_fa_accum >= (v_fa_cost - v_fa_salvage) THEN 'fully_depreciated' ELSE 'active' END,
        'opening', 'أصل ثابت افتتاحي', (SELECT auth.uid())
      );

      v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
        'account_id', v_fa_gl, 'debit', v_fa_cost, 'credit', 0,
        'memo', 'رصيد افتتاحي أصل ثابت — ' || v_fa_code
      ));
      IF v_fa_accum > 0 THEN
        v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
          'account_id', v_accum_gl, 'debit', 0, 'credit', v_fa_accum,
          'memo', 'رصيد افتتاحي مجمع إهلاك — ' || v_fa_code
        ));
      END IF;

      v_ppe_cost_tot  := ROUND(v_ppe_cost_tot + v_fa_cost, 3);
      v_ppe_accum_tot := ROUND(v_ppe_accum_tot + v_fa_accum, 3);
      v_ppe_count     := v_ppe_count + 1;
      v_ppe_ids       := array_append(v_ppe_ids, v_fa_id);
    END LOOP;
  END IF;

  -- 5. Extra Opening GL Lines (e.g. AR 1140, AP 2110, Accrued 2130, Retained Earnings 3200)
  FOR v_elem IN SELECT * FROM jsonb_array_elements(p_extra_lines)
  LOOP
    v_line_dr := ROUND(COALESCE((v_elem->>'debit')::NUMERIC, 0), 3);
    v_line_cr := ROUND(COALESCE((v_elem->>'credit')::NUMERIC, 0), 3);
    IF v_line_dr < 0 OR v_line_cr < 0 OR (v_line_dr = 0 AND v_line_cr = 0) OR (v_line_dr > 0 AND v_line_cr > 0) THEN
      RAISE EXCEPTION 'INVALID_EXTRA_LINE: سطر افتتاحي إضافي غير صالح';
    END IF;
    v_je_lines     := v_je_lines || jsonb_build_array(v_elem);
    v_extra_dr_tot := ROUND(v_extra_dr_tot + v_line_dr, 3);
    v_extra_cr_tot := ROUND(v_extra_cr_tot + v_line_cr, 3);
  END LOOP;

  v_total_dr    := ROUND(v_cash + v_bank + v_inv_total + v_tr_total + v_ppe_cost_tot + v_extra_dr_tot, 3);
  v_total_cr    := ROUND(v_ppe_accum_tot + v_extra_cr_tot, 3);
  v_equity_plug := ROUND(v_total_dr - v_total_cr, 3);

  IF v_total_dr <= 0 AND v_total_cr <= 0 THEN
    RAISE EXCEPTION 'EMPTY_OPENING_BALANCE: يجب إدخال رصيد افتتاحي موجب واحد على الأقل';
  END IF;

  IF v_equity_plug > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'OWNER_CAPITAL', 'debit', 0, 'credit', v_equity_plug,
      'memo', 'مقابل الأرصدة الافتتاحية — رأس المال'
    ));
  ELSIF v_equity_plug < 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'RETAINED_EARNINGS', 'debit', ABS(v_equity_plug), 'credit', 0,
      'memo', 'صافي عجز افتتاحي مرحّل — الأرباح المحتجزة'
    ));
  END IF;

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    p_posting_date,
    'opening',
    COALESCE(NULLIF(btrim(p_description), ''), 'قيد الأرصدة الافتتاحية وبضاعة أول المدة'),
    v_je_lines,
    'opening_balances',
    NULL,
    p_idempotency_key
  );

  -- Stamp acquisition_journal_entry_id on opening PPE rows
  IF array_length(v_ppe_ids, 1) IS NOT NULL THEN
    UPDATE public.fixed_assets
    SET acquisition_journal_entry_id = (v_je_res->>'journal_entry_id')::UUID
    WHERE id = ANY(v_ppe_ids) AND acquisition_journal_entry_id IS NULL;
  END IF;

  RETURN jsonb_build_object(
    'ok', true,
    'journal_entry_id', (v_je_res->>'journal_entry_id')::UUID,
    'entry_number', v_je_res->>'entry_number',
    'cash_amount', v_cash,
    'bank_amount', v_bank,
    'treasuries_total', v_tr_total,
    'inventory_total', v_inv_total,
    'items_count', v_items_count,
    'ppe_count', v_ppe_count,
    'ppe_net_total', ROUND(v_ppe_cost_tot - v_ppe_accum_tot, 3),
    'total_capital', GREATEST(0, v_equity_plug)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.post_opening_balances(UUID, DATE, NUMERIC, NUMERIC, JSONB, TEXT, TEXT, JSONB, JSONB, JSONB) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_opening_balances(UUID, DATE, NUMERIC, NUMERIC, JSONB, TEXT, TEXT, JSONB, JSONB, JSONB) TO authenticated;

-- 2. Upgrade post_owner_equity_transaction (100% backwards compatible + dynamic treasuries + 2210 current account)
DROP FUNCTION IF EXISTS public.post_owner_equity_transaction(UUID, TEXT, NUMERIC, TEXT, DATE, TEXT, TEXT);

CREATE OR REPLACE FUNCTION public.post_owner_equity_transaction(
  p_restaurant_id         UUID,
  p_type                  TEXT, -- 'drawing' | 'capital' | 'current_in' | 'current_out'
  p_amount                NUMERIC,
  p_treasury_account_code TEXT DEFAULT '1110',
  p_tx_date               DATE DEFAULT NULL,
  p_note                  TEXT DEFAULT '',
  p_idempotency_key       TEXT DEFAULT NULL,
  p_treasury_id           UUID DEFAULT NULL,
  p_payment_method_id     UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_amt        NUMERIC(15,3) := ROUND(COALESCE(p_amount, 0), 3);
  v_date       DATE := COALESCE(p_tx_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_t_code     TEXT := COALESCE(NULLIF(btrim(p_treasury_account_code), ''), '1110');
  v_t_gl_id    UUID;
  v_ch         RECORD;
  v_lines      JSONB;
  v_desc       TEXT;
  v_je_res     JSONB;
BEGIN
  IF (SELECT auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner']) THEN
    RAISE EXCEPTION 'FORBIDDEN: مسحوبات المالك وضخ رأس المال وجاري المالك مقتصرة على المالك فقط';
  END IF;

  IF p_type NOT IN ('drawing', 'capital', 'current_in', 'current_out') THEN
    RAISE EXCEPTION 'INVALID_TYPE: النوع يجب أن يكون drawing أو capital أو current_in أو current_out';
  END IF;

  IF v_amt <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: المبلغ يجب أن يكون أكبر من صفر';
  END IF;

  PERFORM public.seed_libyan_bank_accounts(p_restaurant_id);

  -- Dynamic treasury/payment_method takes precedence when provided; otherwise validate legacy treasury account code
  IF p_treasury_id IS NOT NULL OR p_payment_method_id IS NOT NULL THEN
    SELECT * INTO v_ch
    FROM public._resolve_purchase_payment_channel(
      p_restaurant_id, NULL, p_payment_method_id, p_treasury_id
    );
    IF v_ch.method_type = 'credit' OR v_ch.gl_account_id IS NULL THEN
      RAISE EXCEPTION 'INVALID_TREASURY: الخزينة/وسيلة الدفع المحددة غير صالحة لحركات حقوق الملكية';
    END IF;
    v_t_gl_id := v_ch.gl_account_id;
    SELECT code INTO v_t_code FROM public.chart_of_accounts WHERE id = v_t_gl_id;
  ELSE
    SELECT id INTO v_t_gl_id
    FROM public.chart_of_accounts
    WHERE restaurant_id = p_restaurant_id
      AND code = v_t_code
      AND is_active = true
      AND is_group = false
      AND (code IN ('1110', '1111') OR code LIKE '112%')
    LIMIT 1;

    IF v_t_gl_id IS NULL THEN
      RAISE EXCEPTION 'INVALID_TREASURY: حساب الخزينة/المصرف (%) غير صالح أو ليس حساب نقدية/مصرف نشطاً (1110/1111 أو 112x)', v_t_code;
    END IF;
  END IF;

  IF p_type = 'drawing' THEN
    v_desc := 'مسحوبات شخصية للمالك' || COALESCE(' — ' || NULLIF(btrim(p_note), ''), '');
    v_lines := jsonb_build_array(
      jsonb_build_object('system_key', 'OWNER_DRAWINGS', 'debit', v_amt, 'credit', 0, 'memo', v_desc),
      jsonb_build_object('account_id', v_t_gl_id, 'debit', 0, 'credit', v_amt, 'memo', 'صرف مسحوبات مالك من الحساب ' || v_t_code)
    );
  ELSIF p_type = 'capital' THEN
    v_desc := 'ضخ رأس مال إضافي من المالك' || COALESCE(' — ' || NULLIF(btrim(p_note), ''), '');
    v_lines := jsonb_build_array(
      jsonb_build_object('account_id', v_t_gl_id, 'debit', v_amt, 'credit', 0, 'memo', 'توريد رأس مال إلى الحساب ' || v_t_code),
      jsonb_build_object('system_key', 'OWNER_CAPITAL', 'debit', 0, 'credit', v_amt, 'memo', v_desc)
    );
  ELSIF p_type = 'current_in' THEN
    v_desc := 'تمويل جاري المالك' || COALESCE(' — ' || NULLIF(btrim(p_note), ''), '');
    v_lines := jsonb_build_array(
      jsonb_build_object('account_id', v_t_gl_id, 'debit', v_amt, 'credit', 0, 'memo', 'إيداع جاري مالك إلى الحساب ' || v_t_code),
      jsonb_build_object('system_key', 'OWNER_CURRENT_ACCOUNT', 'debit', 0, 'credit', v_amt, 'memo', v_desc)
    );
  ELSE
    v_desc := 'سداد من جاري المالك' || COALESCE(' — ' || NULLIF(btrim(p_note), ''), '');
    v_lines := jsonb_build_array(
      jsonb_build_object('system_key', 'OWNER_CURRENT_ACCOUNT', 'debit', v_amt, 'credit', 0, 'memo', v_desc),
      jsonb_build_object('account_id', v_t_gl_id, 'debit', 0, 'credit', v_amt, 'memo', 'صرف جاري مالك من الحساب ' || v_t_code)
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
    'treasury_id', p_treasury_id,
    'journal_entry_id', v_je_res->>'journal_entry_id',
    'entry_number', v_je_res->>'entry_number',
    'idempotent_replay', COALESCE((v_je_res->>'idempotent_replay')::boolean, false)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.post_owner_equity_transaction(UUID, TEXT, NUMERIC, TEXT, DATE, TEXT, TEXT, UUID, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_owner_equity_transaction(UUID, TEXT, NUMERIC, TEXT, DATE, TEXT, TEXT, UUID, UUID) TO authenticated;

-- ----------------------------------------------------------------------------
-- PART G: Index Hygiene (Guarantee 0 Unindexed Foreign Keys across public)
-- ----------------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS idx_sadv_supplier_id_fk
  ON public.supplier_advances (supplier_id);
