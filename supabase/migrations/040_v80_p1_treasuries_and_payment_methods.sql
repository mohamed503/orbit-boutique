-- ============================================================================
-- Migration 040: v8.0.0 Phase 1 (P1) — Dynamic Treasuries, Payment Methods,
-- COA IFRS/IAS 2/IAS 16 Expansion & Zero-Hardcoding CHECK Removal
-- ============================================================================
-- Strictly Append-Only & 100% Idempotent (PostgreSQL 15 / Supabase).
-- Preserves all v7.8.0 RPC signatures, RLS locks, and LYD NUMERIC(15,3) rules.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- PART A: Expand seed_default_coa & fix seed_libyan_bank_accounts parent_id
-- ----------------------------------------------------------------------------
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
    (p_restaurant_id, '5290', 'مصاريف تشغيلية وإدارية عامة',         'General Operating Expenses',  'expense',   'debit',  false, v_exp_id,    false, true, 'OPEX_GENERAL')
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

CREATE OR REPLACE FUNCTION public.seed_libyan_bank_accounts(p_restaurant_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_assets_id UUID;
  v_added     INTEGER := 0;
BEGIN
  IF (select auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تهيئة حسابات المصارف تتطلب صلاحية المالك أو المدير';
  END IF;

  PERFORM public.seed_default_coa(p_restaurant_id);

  SELECT id INTO v_assets_id
  FROM public.chart_of_accounts
  WHERE restaurant_id = p_restaurant_id AND code = '1000'
  LIMIT 1;

  INSERT INTO public.chart_of_accounts (
    restaurant_id, code, name_ar, name_en, account_type, normal_balance,
    parent_id, is_group, is_system, system_key
  )
  VALUES
    (p_restaurant_id, '1121', 'بطاقة مصرفية / تداول',   'Card / Tadawul POS',     'asset', 'debit', v_assets_id, false, true, 'BANK_TADAWUL'),
    (p_restaurant_id, '1122', 'مصرف الجمهورية',          'Jumhouria Bank',         'asset', 'debit', v_assets_id, false, true, 'BANK_JUMHOURIA'),
    (p_restaurant_id, '1123', 'مصرف التجارة والتنمية',    'Bank of Commerce & Dev', 'asset', 'debit', v_assets_id, false, true, 'BANK_BCD')
  ON CONFLICT (restaurant_id, code) DO NOTHING;

  GET DIAGNOSTICS v_added = ROW_COUNT;

  -- Backfill missing parent_id on legacy seeded 1121..1123 rows
  IF v_assets_id IS NOT NULL THEN
    UPDATE public.chart_of_accounts
    SET parent_id = v_assets_id
    WHERE restaurant_id = p_restaurant_id
      AND code IN ('1121', '1122', '1123')
      AND parent_id IS NULL;
  END IF;

  RETURN jsonb_build_object('ok', true, 'added_accounts', v_added);
END;
$$;

-- ----------------------------------------------------------------------------
-- PART B: Expand journal_entries.entry_type & update role/reversal guards
-- ----------------------------------------------------------------------------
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
      'depreciation', 'accrual', 'equity_drawing', 'closing', 'reversal'
    ));
END $$;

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
    'landed_cost', 'depreciation', 'accrual', 'equity_drawing', 'nrv_writedown'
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

  -- Protect operational subledger entries from direct raw GL reversal
  IF COALESCE(LOWER(v_orig.entry_type), '') IN (
       'sale', 'sales', 'sales_return', 'return', 'exchange',
       'cod_settlement', 'purchase', 'purchase_return', 'landed_cost',
       'inventory_adj', 'inventory_adjustment', 'nrv_writedown',
       'opening', 'failed_delivery', 'treasury_transfer', 'clearing_settlement',
       'depreciation', 'ar_payment'
     )
     OR COALESCE(LOWER(v_orig.reference_table), '') IN (
       'orders', 'returns', 'courier_settlements',
       'purchase_invoices', 'purchase_landed_costs',
       'inventory_adjustments', 'supplier_payments', 'treasury_transfers',
       'customer_payments', 'fixed_assets'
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
-- PART C: Decoupled Treasuries, Dynamic Payment Methods & Treasury Transfers
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.treasuries (
  id             UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id  UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  code           TEXT NOT NULL CHECK (char_length(btrim(code)) BETWEEN 1 AND 40),
  name_ar        TEXT NOT NULL CHECK (char_length(btrim(name_ar)) BETWEEN 1 AND 120),
  name_en        TEXT NOT NULL DEFAULT '',
  treasury_type  TEXT NOT NULL DEFAULT 'main_cash'
                 CHECK (treasury_type IN ('main_cash', 'cash_drawer', 'bank', 'wallet', 'other')),
  gl_account_id  UUID NOT NULL REFERENCES public.chart_of_accounts(id) ON DELETE RESTRICT,
  is_default     BOOLEAN NOT NULL DEFAULT false,
  is_active      BOOLEAN NOT NULL DEFAULT true,
  created_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT uq_treasuries_rest_code UNIQUE (restaurant_id, code)
);

CREATE INDEX IF NOT EXISTS idx_treasuries_restaurant_id ON public.treasuries(restaurant_id);
CREATE INDEX IF NOT EXISTS idx_treasuries_gl_account_id ON public.treasuries(gl_account_id);

CREATE TABLE IF NOT EXISTS public.payment_methods (
  id                   UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id        UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  code                 TEXT NOT NULL CHECK (char_length(btrim(code)) BETWEEN 1 AND 40),
  name_ar              TEXT NOT NULL CHECK (char_length(btrim(name_ar)) BETWEEN 1 AND 120),
  name_en              TEXT NOT NULL DEFAULT '',
  method_type          TEXT NOT NULL DEFAULT 'cash'
                       CHECK (method_type IN ('cash', 'bank', 'card', 'wallet', 'credit', 'voucher', 'cod')),
  treasury_id          UUID REFERENCES public.treasuries(id) ON DELETE RESTRICT,
  use_clearing_account BOOLEAN NOT NULL DEFAULT false,
  clearing_account_id  UUID REFERENCES public.chart_of_accounts(id) ON DELETE RESTRICT,
  fee_percent          NUMERIC(6,3) NOT NULL DEFAULT 0 CHECK (fee_percent >= 0 AND fee_percent <= 100),
  fee_min              NUMERIC(15,3) NOT NULL DEFAULT 0 CHECK (fee_min >= 0),
  fee_max              NUMERIC(15,3) CHECK (fee_max IS NULL OR fee_max >= fee_min),
  requires_reference   BOOLEAN NOT NULL DEFAULT false,
  show_in_pos          BOOLEAN NOT NULL DEFAULT true,
  show_in_storefront   BOOLEAN NOT NULL DEFAULT false,
  show_in_purchases    BOOLEAN NOT NULL DEFAULT true,
  show_in_expenses     BOOLEAN NOT NULL DEFAULT true,
  show_in_settlements  BOOLEAN NOT NULL DEFAULT true,
  sort_order           INTEGER NOT NULL DEFAULT 100,
  is_active            BOOLEAN NOT NULL DEFAULT true,
  created_at           TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at           TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT uq_payment_methods_rest_code UNIQUE (restaurant_id, code),
  CONSTRAINT chk_pm_clearing_consistent CHECK (
    NOT use_clearing_account OR clearing_account_id IS NOT NULL
  ),
  CONSTRAINT chk_pm_treasury_required_for_liquid CHECK (
    method_type IN ('credit', 'cod', 'voucher') OR treasury_id IS NOT NULL
  )
);

CREATE INDEX IF NOT EXISTS idx_payment_methods_restaurant_id ON public.payment_methods(restaurant_id);
CREATE INDEX IF NOT EXISTS idx_payment_methods_treasury_id ON public.payment_methods(treasury_id);
CREATE INDEX IF NOT EXISTS idx_payment_methods_clearing_account_id ON public.payment_methods(clearing_account_id);

CREATE TABLE IF NOT EXISTS public.treasury_transfers (
  id                 UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id      UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  transfer_number    TEXT NOT NULL,
  transfer_date      DATE NOT NULL,
  from_treasury_id   UUID REFERENCES public.treasuries(id) ON DELETE RESTRICT,
  to_treasury_id     UUID NOT NULL REFERENCES public.treasuries(id) ON DELETE RESTRICT,
  from_gl_account_id UUID NOT NULL REFERENCES public.chart_of_accounts(id) ON DELETE RESTRICT,
  to_gl_account_id   UUID NOT NULL REFERENCES public.chart_of_accounts(id) ON DELETE RESTRICT,
  amount             NUMERIC(15,3) NOT NULL CHECK (amount > 0),
  transfer_type      TEXT NOT NULL DEFAULT 'internal_transfer'
                     CHECK (transfer_type IN ('internal_transfer', 'shift_sweep', 'clearing_settlement')),
  received_by_name   TEXT NOT NULL DEFAULT '',
  reference_no       TEXT NOT NULL DEFAULT '',
  notes              TEXT NOT NULL DEFAULT '',
  journal_entry_id   UUID NOT NULL REFERENCES public.journal_entries(id) ON DELETE RESTRICT,
  idempotency_key    TEXT,
  created_by         UUID DEFAULT auth.uid(),
  created_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT uq_treasury_transfers_number UNIQUE (restaurant_id, transfer_number),
  CONSTRAINT chk_treasury_transfer_diff_gl CHECK (from_gl_account_id <> to_gl_account_id)
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_treasury_transfers_idem
  ON public.treasury_transfers(restaurant_id, idempotency_key)
  WHERE idempotency_key IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_treasury_transfers_restaurant_id ON public.treasury_transfers(restaurant_id);
CREATE INDEX IF NOT EXISTS idx_treasury_transfers_from_treasury_id ON public.treasury_transfers(from_treasury_id);
CREATE INDEX IF NOT EXISTS idx_treasury_transfers_to_treasury_id ON public.treasury_transfers(to_treasury_id);
CREATE INDEX IF NOT EXISTS idx_treasury_transfers_from_gl ON public.treasury_transfers(from_gl_account_id);
CREATE INDEX IF NOT EXISTS idx_treasury_transfers_to_gl ON public.treasury_transfers(to_gl_account_id);
CREATE INDEX IF NOT EXISTS idx_treasury_transfers_journal_entry_id ON public.treasury_transfers(journal_entry_id);

-- Immutability trigger on treasury_transfers
CREATE OR REPLACE FUNCTION public.guard_treasury_transfer_immutable()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  RAISE EXCEPTION 'IMMUTABLE_TREASURY_TRANSFER: لا يمكن تعديل أو حذف تحويل خزينة مرحّل (%) — أنشئ تحويلاً عكسياً', OLD.transfer_number;
END;
$$;

DROP TRIGGER IF EXISTS trg_treasury_transfers_immutable ON public.treasury_transfers;
CREATE TRIGGER trg_treasury_transfers_immutable
  BEFORE UPDATE OR DELETE ON public.treasury_transfers
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_treasury_transfer_immutable();

-- RLS on treasuries, payment_methods, treasury_transfers
ALTER TABLE public.treasuries ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.payment_methods ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.treasury_transfers ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS treasuries_staff_select ON public.treasuries;
CREATE POLICY treasuries_staff_select ON public.treasuries
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier']));

DROP POLICY IF EXISTS payment_methods_staff_select ON public.payment_methods;
CREATE POLICY payment_methods_staff_select ON public.payment_methods
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier']));

DROP POLICY IF EXISTS payment_methods_public_storefront_select ON public.payment_methods;
CREATE POLICY payment_methods_public_storefront_select ON public.payment_methods
  FOR SELECT TO anon
  USING (is_active = true AND show_in_storefront = true);

DROP POLICY IF EXISTS treasury_transfers_staff_select ON public.treasury_transfers;
CREATE POLICY treasury_transfers_staff_select ON public.treasury_transfers
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier']));

-- ----------------------------------------------------------------------------
-- PART D: Drop Rigid payment_method CHECK Constraints (Zero Hardcoding!)
--         & Add Dynamic payment_method_id / treasury_id Foreign Keys
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_tbl TEXT;
  v_con RECORD;
BEGIN
  FOREACH v_tbl IN ARRAY ARRAY[
    'purchase_invoices',
    'supplier_payments',
    'operating_expenses',
    'courier_settlements'
  ]
  LOOP
    FOR v_con IN
      SELECT conname
      FROM pg_constraint
      WHERE conrelid = format('public.%I', v_tbl)::regclass
        AND contype = 'c'
        AND pg_get_constraintdef(oid) ILIKE '%payment_method%'
    LOOP
      EXECUTE format('ALTER TABLE public.%I DROP CONSTRAINT IF EXISTS %I', v_tbl, v_con.conname);
    END LOOP;
  END LOOP;
END $$;

ALTER TABLE public.purchase_invoices
  ADD COLUMN IF NOT EXISTS payment_method_id UUID REFERENCES public.payment_methods(id) ON DELETE RESTRICT,
  ADD COLUMN IF NOT EXISTS treasury_id       UUID REFERENCES public.treasuries(id) ON DELETE RESTRICT;

ALTER TABLE public.supplier_payments
  ADD COLUMN IF NOT EXISTS payment_method_id UUID REFERENCES public.payment_methods(id) ON DELETE RESTRICT,
  ADD COLUMN IF NOT EXISTS treasury_id       UUID REFERENCES public.treasuries(id) ON DELETE RESTRICT;

ALTER TABLE public.operating_expenses
  ADD COLUMN IF NOT EXISTS payment_method_id UUID REFERENCES public.payment_methods(id) ON DELETE RESTRICT,
  ADD COLUMN IF NOT EXISTS treasury_id       UUID REFERENCES public.treasuries(id) ON DELETE RESTRICT;

ALTER TABLE public.courier_settlements
  ADD COLUMN IF NOT EXISTS payment_method_id UUID REFERENCES public.payment_methods(id) ON DELETE RESTRICT,
  ADD COLUMN IF NOT EXISTS treasury_id       UUID REFERENCES public.treasuries(id) ON DELETE RESTRICT;

ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS payment_method_id UUID REFERENCES public.payment_methods(id) ON DELETE RESTRICT;

ALTER TABLE public.returns
  ADD COLUMN IF NOT EXISTS refund_payment_method_id UUID REFERENCES public.payment_methods(id) ON DELETE RESTRICT;

-- Index every new FK (zero unindexed FKs)
CREATE INDEX IF NOT EXISTS idx_purchase_invoices_pm_id ON public.purchase_invoices(payment_method_id);
CREATE INDEX IF NOT EXISTS idx_purchase_invoices_treasury_id ON public.purchase_invoices(treasury_id);
CREATE INDEX IF NOT EXISTS idx_supplier_payments_pm_id ON public.supplier_payments(payment_method_id);
CREATE INDEX IF NOT EXISTS idx_supplier_payments_treasury_id ON public.supplier_payments(treasury_id);
CREATE INDEX IF NOT EXISTS idx_operating_expenses_pm_id ON public.operating_expenses(payment_method_id);
CREATE INDEX IF NOT EXISTS idx_operating_expenses_treasury_id ON public.operating_expenses(treasury_id);
CREATE INDEX IF NOT EXISTS idx_courier_settlements_pm_id ON public.courier_settlements(payment_method_id);
CREATE INDEX IF NOT EXISTS idx_courier_settlements_treasury_id ON public.courier_settlements(treasury_id);
CREATE INDEX IF NOT EXISTS idx_orders_pm_id ON public.orders(payment_method_id);
CREATE INDEX IF NOT EXISTS idx_returns_refund_pm_id ON public.returns(refund_payment_method_id);

-- ----------------------------------------------------------------------------
-- PART E: Dynamic Treasuries, Payment Methods & Transfer RPCs
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.seed_default_treasuries_and_payment_methods(
  p_restaurant_id UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_cash_gl        UUID;
  v_drawer_gl      UUID;
  v_bank_gl        UUID;
  v_main_cash_tid  UUID;
  v_drawer_tid     UUID;
  v_bank_tid       UUID;
  v_t_count        INTEGER := 0;
  v_pm_count       INTEGER := 0;
BEGIN
  IF (select auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تهيئة الخزائن ووسائل الدفع تتطلب صلاحية المالك أو المدير';
  END IF;

  PERFORM public.seed_default_coa(p_restaurant_id);

  SELECT id INTO v_cash_gl   FROM public.chart_of_accounts WHERE restaurant_id = p_restaurant_id AND code = '1110' LIMIT 1;
  SELECT id INTO v_drawer_gl FROM public.chart_of_accounts WHERE restaurant_id = p_restaurant_id AND code = '1111' LIMIT 1;
  SELECT id INTO v_bank_gl   FROM public.chart_of_accounts WHERE restaurant_id = p_restaurant_id AND code = '1120' LIMIT 1;

  INSERT INTO public.treasuries (restaurant_id, code, name_ar, name_en, treasury_type, gl_account_id, is_default, is_active)
  VALUES
    (p_restaurant_id, 'MAIN_CASH',  'الخزينة الرئيسية (كاش)',     'Main Cash Treasury', 'main_cash',   v_cash_gl,   true,  true),
    (p_restaurant_id, 'POS_DRAWER', 'درج الكاشير (نقطة البيع)',   'POS Cash Drawer',    'cash_drawer', v_drawer_gl, false, true),
    (p_restaurant_id, 'MAIN_BANK',  'المصرف / التحويلات البنكية', 'Main Bank Account',  'bank',        v_bank_gl,   false, true)
  ON CONFLICT (restaurant_id, code) DO NOTHING;

  SELECT id INTO v_main_cash_tid FROM public.treasuries WHERE restaurant_id = p_restaurant_id AND code = 'MAIN_CASH' LIMIT 1;
  SELECT id INTO v_drawer_tid    FROM public.treasuries WHERE restaurant_id = p_restaurant_id AND code = 'POS_DRAWER' LIMIT 1;
  SELECT id INTO v_bank_tid      FROM public.treasuries WHERE restaurant_id = p_restaurant_id AND code = 'MAIN_BANK' LIMIT 1;

  INSERT INTO public.payment_methods (
    restaurant_id, code, name_ar, name_en, method_type, treasury_id,
    requires_reference, show_in_pos, show_in_storefront, show_in_purchases, show_in_expenses, show_in_settlements, sort_order
  )
  VALUES
    (p_restaurant_id, 'cash',      'نقداً (درج الكاشير)',     'Cash (POS Drawer)',  'cash',   v_drawer_tid,    false, true,  false, false, false, false, 10),
    (p_restaurant_id, 'main_cash', 'نقداً (الخزينة الرئيسية)', 'Cash (Main Safe)',   'cash',   v_main_cash_tid, false, false, false, true,  true,  true,  20),
    (p_restaurant_id, 'bank',      'تحويل مصرفي',             'Bank Transfer',      'bank',   v_bank_tid,      true,  true,  true,  true,  true,  true,  30),
    (p_restaurant_id, 'cod',       'الدفع عند الاستلام (COD)', 'Cash on Delivery',   'cod',    NULL,            false, false, true,  false, false, false, 40),
    (p_restaurant_id, 'credit',    'آجل / على الحساب',        'Credit / On Account','credit', NULL,            false, true,  false, true,  false, false, 50)
  ON CONFLICT (restaurant_id, code) DO NOTHING;

  SELECT COUNT(*) INTO v_t_count  FROM public.treasuries WHERE restaurant_id = p_restaurant_id;
  SELECT COUNT(*) INTO v_pm_count FROM public.payment_methods WHERE restaurant_id = p_restaurant_id;

  RETURN jsonb_build_object(
    'ok', true,
    'treasuries_count', v_t_count,
    'payment_methods_count', v_pm_count
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.upsert_treasury(
  p_restaurant_id  UUID,
  p_code           TEXT,
  p_name_ar        TEXT,
  p_name_en        TEXT DEFAULT '',
  p_treasury_type  TEXT DEFAULT 'bank',
  p_gl_account_id  UUID DEFAULT NULL,
  p_is_default     BOOLEAN DEFAULT false,
  p_is_active      BOOLEAN DEFAULT true,
  p_treasury_id    UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_code    TEXT := UPPER(btrim(COALESCE(p_code, '')));
  v_name_ar TEXT := btrim(COALESCE(p_name_ar, ''));
  v_gl      RECORD;
  v_id      UUID;
BEGIN
  IF (select auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: إدارة الخزائن والحسابات البنكية تتطلب صلاحية المالك أو المدير';
  END IF;

  IF char_length(v_code) < 1 OR char_length(v_name_ar) < 1 THEN
    RAISE EXCEPTION 'INVALID_TREASURY: رمز واسم الخزينة مطلوبان';
  END IF;

  IF p_treasury_type NOT IN ('main_cash', 'cash_drawer', 'bank', 'wallet', 'other') THEN
    RAISE EXCEPTION 'INVALID_TREASURY_TYPE: نوع الخزينة غير صالح (%)', p_treasury_type;
  END IF;

  SELECT id, account_type, is_group, is_active INTO v_gl
  FROM public.chart_of_accounts
  WHERE id = p_gl_account_id AND restaurant_id = p_restaurant_id;

  IF NOT FOUND OR v_gl.account_type <> 'asset' OR v_gl.is_group OR NOT v_gl.is_active THEN
    RAISE EXCEPTION 'INVALID_GL_ACCOUNT: يجب ربط الخزينة بحساب أصل تحليلي نشط في دليل الحسابات';
  END IF;

  IF p_treasury_id IS NOT NULL THEN
    UPDATE public.treasuries
    SET code          = v_code,
        name_ar       = v_name_ar,
        name_en       = btrim(COALESCE(p_name_en, '')),
        treasury_type = p_treasury_type,
        gl_account_id = p_gl_account_id,
        is_default    = COALESCE(p_is_default, false),
        is_active     = COALESCE(p_is_active, true),
        updated_at    = now()
    WHERE id = p_treasury_id AND restaurant_id = p_restaurant_id
    RETURNING id INTO v_id;

    IF v_id IS NULL THEN
      RAISE EXCEPTION 'TREASURY_NOT_FOUND: الخزينة غير موجودة في هذا المتجر';
    END IF;
  ELSE
    INSERT INTO public.treasuries (
      restaurant_id, code, name_ar, name_en, treasury_type, gl_account_id, is_default, is_active
    )
    VALUES (
      p_restaurant_id, v_code, v_name_ar, btrim(COALESCE(p_name_en, '')),
      p_treasury_type, p_gl_account_id, COALESCE(p_is_default, false), COALESCE(p_is_active, true)
    )
    ON CONFLICT (restaurant_id, code) DO UPDATE
    SET name_ar       = EXCLUDED.name_ar,
        name_en       = EXCLUDED.name_en,
        treasury_type = EXCLUDED.treasury_type,
        gl_account_id = EXCLUDED.gl_account_id,
        is_default    = EXCLUDED.is_default,
        is_active     = EXCLUDED.is_active,
        updated_at    = now()
    RETURNING id INTO v_id;
  END IF;

  RETURN jsonb_build_object('ok', true, 'treasury_id', v_id, 'code', v_code);
END;
$$;

CREATE OR REPLACE FUNCTION public.upsert_payment_method(
  p_restaurant_id        UUID,
  p_code                 TEXT,
  p_name_ar              TEXT,
  p_name_en              TEXT DEFAULT '',
  p_method_type          TEXT DEFAULT 'wallet',
  p_treasury_id          UUID DEFAULT NULL,
  p_use_clearing_account BOOLEAN DEFAULT false,
  p_clearing_account_id  UUID DEFAULT NULL,
  p_fee_percent          NUMERIC DEFAULT 0,
  p_fee_min              NUMERIC DEFAULT 0,
  p_fee_max              NUMERIC DEFAULT NULL,
  p_requires_reference   BOOLEAN DEFAULT false,
  p_show_in_pos          BOOLEAN DEFAULT true,
  p_show_in_storefront   BOOLEAN DEFAULT false,
  p_show_in_purchases    BOOLEAN DEFAULT true,
  p_show_in_expenses     BOOLEAN DEFAULT true,
  p_show_in_settlements  BOOLEAN DEFAULT true,
  p_sort_order           INTEGER DEFAULT 100,
  p_is_active            BOOLEAN DEFAULT true,
  p_payment_method_id    UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_code       TEXT := LOWER(btrim(COALESCE(p_code, '')));
  v_name_ar    TEXT := btrim(COALESCE(p_name_ar, ''));
  v_clearing   UUID := p_clearing_account_id;
  v_fee_pct    NUMERIC(6,3) := ROUND(COALESCE(p_fee_percent, 0), 3);
  v_fee_min    NUMERIC(15,3) := ROUND(COALESCE(p_fee_min, 0), 3);
  v_fee_max    NUMERIC(15,3) := CASE WHEN p_fee_max IS NOT NULL THEN ROUND(p_fee_max, 3) ELSE NULL END;
  v_id         UUID;
BEGIN
  IF (select auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: إدارة وسائل الدفع تتطلب صلاحية المالك أو المدير';
  END IF;

  IF char_length(v_code) < 1 OR char_length(v_name_ar) < 1 THEN
    RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: رمز واسم وسيلة الدفع مطلوبان';
  END IF;

  IF p_method_type NOT IN ('cash', 'bank', 'card', 'wallet', 'credit', 'voucher', 'cod') THEN
    RAISE EXCEPTION 'INVALID_METHOD_TYPE: نوع وسيلة الدفع غير صالح (%)', p_method_type;
  END IF;

  IF p_method_type NOT IN ('credit', 'cod', 'voucher') THEN
    IF p_treasury_id IS NULL OR NOT EXISTS (
      SELECT 1 FROM public.treasuries WHERE id = p_treasury_id AND restaurant_id = p_restaurant_id
    ) THEN
      RAISE EXCEPTION 'INVALID_TREASURY: يجب ربط وسيلة الدفع بخزينة أو حساب مصرفي صالح لهذا المتجر';
    END IF;
  END IF;

  IF COALESCE(p_use_clearing_account, false) THEN
    IF v_clearing IS NULL THEN
      SELECT id INTO v_clearing
      FROM public.chart_of_accounts
      WHERE restaurant_id = p_restaurant_id AND system_key = 'PAYMENT_CLEARING' AND is_active = true
      LIMIT 1;
    END IF;
    IF v_clearing IS NULL OR NOT EXISTS (
      SELECT 1 FROM public.chart_of_accounts
      WHERE id = v_clearing AND restaurant_id = p_restaurant_id AND account_type = 'asset' AND NOT is_group AND is_active
    ) THEN
      RAISE EXCEPTION 'INVALID_CLEARING_ACCOUNT: حساب التسوية الوسيط غير صالح أو غير نشط';
    END IF;
  ELSE
    v_clearing := NULL;
  END IF;

  IF v_fee_pct < 0 OR v_fee_pct > 100 OR v_fee_min < 0 OR (v_fee_max IS NOT NULL AND v_fee_max < v_fee_min) THEN
    RAISE EXCEPTION 'INVALID_FEE_CONFIG: إعدادات نسبة أو حدود العمولة غير صالحة';
  END IF;

  IF p_payment_method_id IS NOT NULL THEN
    UPDATE public.payment_methods
    SET code                 = v_code,
        name_ar              = v_name_ar,
        name_en              = btrim(COALESCE(p_name_en, '')),
        method_type          = p_method_type,
        treasury_id          = p_treasury_id,
        use_clearing_account = COALESCE(p_use_clearing_account, false),
        clearing_account_id  = v_clearing,
        fee_percent          = v_fee_pct,
        fee_min              = v_fee_min,
        fee_max              = v_fee_max,
        requires_reference   = COALESCE(p_requires_reference, false),
        show_in_pos          = COALESCE(p_show_in_pos, true),
        show_in_storefront   = COALESCE(p_show_in_storefront, false),
        show_in_purchases    = COALESCE(p_show_in_purchases, true),
        show_in_expenses     = COALESCE(p_show_in_expenses, true),
        show_in_settlements  = COALESCE(p_show_in_settlements, true),
        sort_order           = COALESCE(p_sort_order, 100),
        is_active            = COALESCE(p_is_active, true),
        updated_at           = now()
    WHERE id = p_payment_method_id AND restaurant_id = p_restaurant_id
    RETURNING id INTO v_id;

    IF v_id IS NULL THEN
      RAISE EXCEPTION 'PAYMENT_METHOD_NOT_FOUND: وسيلة الدفع غير موجودة في هذا المتجر';
    END IF;
  ELSE
    INSERT INTO public.payment_methods (
      restaurant_id, code, name_ar, name_en, method_type, treasury_id,
      use_clearing_account, clearing_account_id, fee_percent, fee_min, fee_max,
      requires_reference, show_in_pos, show_in_storefront, show_in_purchases,
      show_in_expenses, show_in_settlements, sort_order, is_active
    )
    VALUES (
      p_restaurant_id, v_code, v_name_ar, btrim(COALESCE(p_name_en, '')),
      p_method_type, p_treasury_id,
      COALESCE(p_use_clearing_account, false), v_clearing, v_fee_pct, v_fee_min, v_fee_max,
      COALESCE(p_requires_reference, false),
      COALESCE(p_show_in_pos, true), COALESCE(p_show_in_storefront, false),
      COALESCE(p_show_in_purchases, true), COALESCE(p_show_in_expenses, true),
      COALESCE(p_show_in_settlements, true), COALESCE(p_sort_order, 100), COALESCE(p_is_active, true)
    )
    ON CONFLICT (restaurant_id, code) DO UPDATE
    SET name_ar              = EXCLUDED.name_ar,
        name_en              = EXCLUDED.name_en,
        method_type          = EXCLUDED.method_type,
        treasury_id          = EXCLUDED.treasury_id,
        use_clearing_account = EXCLUDED.use_clearing_account,
        clearing_account_id  = EXCLUDED.clearing_account_id,
        fee_percent          = EXCLUDED.fee_percent,
        fee_min              = EXCLUDED.fee_min,
        fee_max              = EXCLUDED.fee_max,
        requires_reference   = EXCLUDED.requires_reference,
        show_in_pos          = EXCLUDED.show_in_pos,
        show_in_storefront   = EXCLUDED.show_in_storefront,
        show_in_purchases    = EXCLUDED.show_in_purchases,
        show_in_expenses     = EXCLUDED.show_in_expenses,
        show_in_settlements  = EXCLUDED.show_in_settlements,
        sort_order           = EXCLUDED.sort_order,
        is_active            = EXCLUDED.is_active,
        updated_at           = now()
    RETURNING id INTO v_id;
  END IF;

  RETURN jsonb_build_object('ok', true, 'payment_method_id', v_id, 'code', v_code);
END;
$$;

CREATE OR REPLACE FUNCTION public.post_treasury_transfer(
  p_restaurant_id    UUID,
  p_from_treasury_id UUID,
  p_to_treasury_id   UUID,
  p_amount           NUMERIC,
  p_transfer_date    DATE DEFAULT NULL,
  p_transfer_type    TEXT DEFAULT 'internal_transfer',
  p_received_by_name TEXT DEFAULT '',
  p_reference_no     TEXT DEFAULT '',
  p_notes            TEXT DEFAULT '',
  p_idempotency_key  TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_existing RECORD;
  v_from     RECORD;
  v_to       RECORD;
  v_amt      NUMERIC(15,3) := ROUND(COALESCE(p_amount, 0), 3);
  v_date     DATE := COALESCE(p_transfer_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_tr_id    UUID := gen_random_uuid();
  v_tr_num   TEXT;
  v_je_res   JSONB;
  v_idem     TEXT := NULLIF(btrim(COALESCE(p_idempotency_key, '')), '');
BEGIN
  IF (select auth.uid()) IS NOT NULL THEN
    IF p_transfer_type = 'shift_sweep' THEN
      IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager','cashier']) THEN
        RAISE EXCEPTION 'FORBIDDEN: ترحيل درج الكاشير يتطلب صلاحية موظف مخوّل';
      END IF;
    ELSIF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager']) THEN
      RAISE EXCEPTION 'FORBIDDEN: التحويلات الداخلية بين الخزائن تتطلب صلاحية المالك أو المدير';
    END IF;
  END IF;

  IF p_transfer_type NOT IN ('internal_transfer', 'shift_sweep') THEN
    RAISE EXCEPTION 'INVALID_TRANSFER_TYPE: نوع التحويل يجب أن يكون internal_transfer أو shift_sweep';
  END IF;

  IF v_amt <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: مبلغ التحويل يجب أن يكون أكبر من صفر';
  END IF;

  IF v_idem IS NOT NULL THEN
    SELECT id, transfer_number, journal_entry_id, amount INTO v_existing
    FROM public.treasury_transfers
    WHERE restaurant_id = p_restaurant_id AND idempotency_key = v_idem
    LIMIT 1;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true, 'idempotent_replay', true,
        'transfer_id', v_existing.id,
        'transfer_number', v_existing.transfer_number,
        'journal_entry_id', v_existing.journal_entry_id,
        'amount', v_existing.amount
      );
    END IF;
  END IF;

  SELECT * INTO v_from FROM public.treasuries WHERE id = p_from_treasury_id AND restaurant_id = p_restaurant_id AND is_active = true;
  IF NOT FOUND THEN RAISE EXCEPTION 'FROM_TREASURY_NOT_FOUND: الخزينة المحوّل منها غير موجودة أو غير نشطة'; END IF;

  SELECT * INTO v_to FROM public.treasuries WHERE id = p_to_treasury_id AND restaurant_id = p_restaurant_id AND is_active = true;
  IF NOT FOUND THEN RAISE EXCEPTION 'TO_TREASURY_NOT_FOUND: الخزينة المحوّل إليها غير موجودة أو غير نشطة'; END IF;

  IF v_from.gl_account_id = v_to.gl_account_id THEN
    RAISE EXCEPTION 'SAME_TREASURY_ACCOUNT: لا يمكن التحويل بين خزينتين مرتبطتين بنفس حساب الأستاذ العام';
  END IF;

  v_tr_num := public.next_accounting_number(p_restaurant_id, 'TRF', EXTRACT(YEAR FROM v_date)::INTEGER);

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    v_date,
    'treasury_transfer',
    'تحويل خزينة ' || v_tr_num || ' من (' || v_from.name_ar || ') إلى (' || v_to.name_ar || ')',
    jsonb_build_array(
      jsonb_build_object('account_id', v_to.gl_account_id,   'debit', v_amt, 'credit', 0,     'memo', 'استلام تحويل خزينة — ' || v_tr_num),
      jsonb_build_object('account_id', v_from.gl_account_id, 'debit', 0,     'credit', v_amt, 'memo', 'صرف تحويل خزينة — ' || v_tr_num)
    ),
    'treasury_transfers',
    v_tr_id,
    CASE WHEN v_idem IS NOT NULL THEN 'JE:' || v_idem ELSE NULL END
  );

  INSERT INTO public.treasury_transfers (
    id, restaurant_id, transfer_number, transfer_date,
    from_treasury_id, to_treasury_id, from_gl_account_id, to_gl_account_id,
    amount, transfer_type, received_by_name, reference_no, notes,
    journal_entry_id, idempotency_key
  )
  VALUES (
    v_tr_id, p_restaurant_id, v_tr_num, v_date,
    v_from.id, v_to.id, v_from.gl_account_id, v_to.gl_account_id,
    v_amt, p_transfer_type, COALESCE(btrim(p_received_by_name), ''),
    COALESCE(btrim(p_reference_no), ''), COALESCE(btrim(p_notes), ''),
    (v_je_res->>'journal_entry_id')::UUID, v_idem
  );

  RETURN jsonb_build_object(
    'ok', true,
    'transfer_id', v_tr_id,
    'transfer_number', v_tr_num,
    'journal_entry_id', (v_je_res->>'journal_entry_id')::UUID,
    'entry_number', v_je_res->>'entry_number',
    'amount', v_amt
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.settle_clearing_account(
  p_restaurant_id       UUID,
  p_clearing_account_id UUID,
  p_target_treasury_id  UUID,
  p_amount              NUMERIC,
  p_settlement_date     DATE DEFAULT NULL,
  p_reference_no        TEXT DEFAULT '',
  p_notes               TEXT DEFAULT '',
  p_idempotency_key     TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_existing RECORD;
  v_clear    RECORD;
  v_to       RECORD;
  v_amt      NUMERIC(15,3) := ROUND(COALESCE(p_amount, 0), 3);
  v_date     DATE := COALESCE(p_settlement_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_tr_id    UUID := gen_random_uuid();
  v_tr_num   TEXT;
  v_je_res   JSONB;
  v_idem     TEXT := NULLIF(btrim(COALESCE(p_idempotency_key, '')), '');
BEGIN
  IF (select auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تسوية الحسابات الوسيطة تتطلب صلاحية المالك أو المدير';
  END IF;

  IF v_amt <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: مبلغ التسوية يجب أن يكون أكبر من صفر';
  END IF;

  IF v_idem IS NOT NULL THEN
    SELECT id, transfer_number, journal_entry_id, amount INTO v_existing
    FROM public.treasury_transfers
    WHERE restaurant_id = p_restaurant_id AND idempotency_key = v_idem
    LIMIT 1;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true, 'idempotent_replay', true,
        'transfer_id', v_existing.id,
        'transfer_number', v_existing.transfer_number,
        'journal_entry_id', v_existing.journal_entry_id,
        'amount', v_existing.amount
      );
    END IF;
  END IF;

  SELECT id, name_ar, account_type, is_group, is_active INTO v_clear
  FROM public.chart_of_accounts
  WHERE id = p_clearing_account_id AND restaurant_id = p_restaurant_id;

  IF NOT FOUND OR v_clear.account_type <> 'asset' OR v_clear.is_group OR NOT v_clear.is_active THEN
    RAISE EXCEPTION 'INVALID_CLEARING_ACCOUNT: حساب التسوية الوسيط غير صالح';
  END IF;

  SELECT * INTO v_to
  FROM public.treasuries
  WHERE id = p_target_treasury_id AND restaurant_id = p_restaurant_id AND is_active = true;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'TARGET_TREASURY_NOT_FOUND: الخزينة أو المصرف المستلم غير موجود';
  END IF;

  IF v_clear.id = v_to.gl_account_id THEN
    RAISE EXCEPTION 'SAME_ACCOUNT: الحساب الوسيط لا يمكن أن يطابق حساب الخزينة المستلمة';
  END IF;

  v_tr_num := public.next_accounting_number(p_restaurant_id, 'CLR', EXTRACT(YEAR FROM v_date)::INTEGER);

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    v_date,
    'clearing_settlement',
    'تسوية حساب وسيط ' || v_tr_num || ' — إيداع في ' || v_to.name_ar,
    jsonb_build_array(
      jsonb_build_object('account_id', v_to.gl_account_id, 'debit', v_amt, 'credit', 0,     'memo', 'تأكيد إيداع بنكي/خزينة — ' || v_tr_num),
      jsonb_build_object('account_id', v_clear.id,         'debit', 0,     'credit', v_amt, 'memo', 'إقفال رصيد الحساب الوسيط — ' || v_tr_num)
    ),
    'treasury_transfers',
    v_tr_id,
    CASE WHEN v_idem IS NOT NULL THEN 'JE:' || v_idem ELSE NULL END
  );

  INSERT INTO public.treasury_transfers (
    id, restaurant_id, transfer_number, transfer_date,
    from_treasury_id, to_treasury_id, from_gl_account_id, to_gl_account_id,
    amount, transfer_type, reference_no, notes,
    journal_entry_id, idempotency_key
  )
  VALUES (
    v_tr_id, p_restaurant_id, v_tr_num, v_date,
    NULL, v_to.id, v_clear.id, v_to.gl_account_id,
    v_amt, 'clearing_settlement', COALESCE(btrim(p_reference_no), ''), COALESCE(btrim(p_notes), ''),
    (v_je_res->>'journal_entry_id')::UUID, v_idem
  );

  RETURN jsonb_build_object(
    'ok', true,
    'transfer_id', v_tr_id,
    'transfer_number', v_tr_num,
    'journal_entry_id', (v_je_res->>'journal_entry_id')::UUID,
    'entry_number', v_je_res->>'entry_number',
    'amount', v_amt
  );
END;
$$;

-- Lock down EXECUTE privileges on all new RPCs
REVOKE ALL ON FUNCTION public.seed_default_treasuries_and_payment_methods(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.seed_default_treasuries_and_payment_methods(UUID) TO authenticated;

REVOKE ALL ON FUNCTION public.upsert_treasury(UUID, TEXT, TEXT, TEXT, TEXT, UUID, BOOLEAN, BOOLEAN, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.upsert_treasury(UUID, TEXT, TEXT, TEXT, TEXT, UUID, BOOLEAN, BOOLEAN, UUID) TO authenticated;

REVOKE ALL ON FUNCTION public.upsert_payment_method(UUID, TEXT, TEXT, TEXT, TEXT, UUID, BOOLEAN, UUID, NUMERIC, NUMERIC, NUMERIC, BOOLEAN, BOOLEAN, BOOLEAN, BOOLEAN, BOOLEAN, BOOLEAN, INTEGER, BOOLEAN, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.upsert_payment_method(UUID, TEXT, TEXT, TEXT, TEXT, UUID, BOOLEAN, UUID, NUMERIC, NUMERIC, NUMERIC, BOOLEAN, BOOLEAN, BOOLEAN, BOOLEAN, BOOLEAN, BOOLEAN, INTEGER, BOOLEAN, UUID) TO authenticated;

REVOKE ALL ON FUNCTION public.post_treasury_transfer(UUID, UUID, UUID, NUMERIC, DATE, TEXT, TEXT, TEXT, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_treasury_transfer(UUID, UUID, UUID, NUMERIC, DATE, TEXT, TEXT, TEXT, TEXT, TEXT) TO authenticated;

REVOKE ALL ON FUNCTION public.settle_clearing_account(UUID, UUID, UUID, NUMERIC, DATE, TEXT, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.settle_clearing_account(UUID, UUID, UUID, NUMERIC, DATE, TEXT, TEXT, TEXT) TO authenticated;
