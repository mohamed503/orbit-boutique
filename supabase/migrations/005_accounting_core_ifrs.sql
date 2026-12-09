-- ============================================================================
-- Orbit Suite — Migration 005 (S04): IFRS Double-Entry Accounting Core
-- Implements:
--   1) Hierarchical Chart of Accounts (chart_of_accounts) with Libyan Retail COA seed
--   2) Fiscal Periods & Period Locking (fiscal_periods) with non-overlap guard
--   3) Sequential Entry Numbering (accounting_sequences)
--   4) Immutable Balanced Double-Entry Ledger (journal_entries + journal_lines)
--      with DEFERRABLE INITIALLY DEFERRED balance constraint triggers
--   5) Authoritative RPCs: seed_default_coa, ensure_fiscal_period,
--      close_fiscal_period, post_journal_entry, reverse_journal_entry
--   6) Strict RLS + Zero anon access + Immutable audit trail
-- Requires: core.sql -> store.sql -> migrations/001..004
-- ============================================================================

BEGIN;

-- ----------------------------------------------------------------------------
-- 1. HIERARCHICAL CHART OF ACCOUNTS (دليل الحسابات الشجري)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.chart_of_accounts (
  id             UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id  UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  code           TEXT NOT NULL CHECK (char_length(btrim(code)) BETWEEN 1 AND 30),
  name_ar        TEXT NOT NULL CHECK (char_length(btrim(name_ar)) BETWEEN 1 AND 160),
  name_en        TEXT NOT NULL DEFAULT '',
  account_type   TEXT NOT NULL CHECK (account_type IN ('asset', 'liability', 'equity', 'revenue', 'expense')),
  normal_balance TEXT NOT NULL CHECK (normal_balance IN ('debit', 'credit')),
  is_contra      BOOLEAN NOT NULL DEFAULT false,
  parent_id      UUID REFERENCES public.chart_of_accounts(id) ON DELETE RESTRICT,
  is_group       BOOLEAN NOT NULL DEFAULT false,
  is_system      BOOLEAN NOT NULL DEFAULT false,
  system_key     TEXT,
  is_active      BOOLEAN NOT NULL DEFAULT true,
  created_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT uq_coa_restaurant_code UNIQUE (restaurant_id, code),
  CONSTRAINT chk_coa_normal_balance CHECK (
    is_contra = true
    OR (account_type IN ('asset', 'expense') AND normal_balance = 'debit')
    OR (account_type IN ('liability', 'equity', 'revenue') AND normal_balance = 'credit')
  ),
  CONSTRAINT chk_coa_not_self_parent CHECK (parent_id IS NULL OR parent_id <> id)
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_coa_restaurant_system_key
  ON public.chart_of_accounts (restaurant_id, system_key)
  WHERE system_key IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_coa_restaurant_type
  ON public.chart_of_accounts (restaurant_id, account_type, code);

CREATE INDEX IF NOT EXISTS idx_coa_parent_id
  ON public.chart_of_accounts (parent_id)
  WHERE parent_id IS NOT NULL;

-- Guard: parent account must belong to the same restaurant and be a group account
CREATE OR REPLACE FUNCTION public.validate_coa_hierarchy()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_parent RECORD;
BEGIN
  IF NEW.parent_id IS NOT NULL THEN
    SELECT id, restaurant_id, is_group INTO v_parent
    FROM public.chart_of_accounts
    WHERE id = NEW.parent_id;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'COA_PARENT_NOT_FOUND: الحساب الأب غير موجود';
    END IF;
    IF v_parent.restaurant_id <> NEW.restaurant_id THEN
      RAISE EXCEPTION 'COA_CROSS_TENANT_PARENT: لا يمكن ربط حساب بأب من متجر آخر';
    END IF;
    IF NOT v_parent.is_group THEN
      RAISE EXCEPTION 'COA_PARENT_NOT_GROUP: يجب أن يكون الحساب الأب حساباً تجميعياً';
    END IF;
  END IF;
  NEW.updated_at := now();
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_coa_validate_hierarchy ON public.chart_of_accounts;
CREATE TRIGGER trg_coa_validate_hierarchy
  BEFORE INSERT OR UPDATE ON public.chart_of_accounts
  FOR EACH ROW EXECUTE FUNCTION public.validate_coa_hierarchy();

CREATE OR REPLACE FUNCTION public.prevent_system_coa_delete()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF OLD.is_system THEN
    RAISE EXCEPTION 'COA_SYSTEM_ACCOUNT_PROTECTED: لا يمكن حذف حساب نظام أساسي (% — %)', OLD.code, OLD.name_ar;
  END IF;
  RETURN OLD;
END;
$$;

DROP TRIGGER IF EXISTS trg_coa_prevent_system_delete ON public.chart_of_accounts;
CREATE TRIGGER trg_coa_prevent_system_delete
  BEFORE DELETE ON public.chart_of_accounts
  FOR EACH ROW EXECUTE FUNCTION public.prevent_system_coa_delete();

-- ----------------------------------------------------------------------------
-- 2. FISCAL PERIODS (الفترات المالية وأقفال الفترات)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.fiscal_periods (
  id            UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  name          TEXT NOT NULL CHECK (char_length(btrim(name)) BETWEEN 1 AND 120),
  period_type   TEXT NOT NULL DEFAULT 'standard' CHECK (period_type IN ('standard', 'adjustment')),
  start_date    DATE NOT NULL,
  end_date      DATE NOT NULL,
  status        TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'closed', 'locked')),
  closed_at     TIMESTAMPTZ,
  closed_by     UUID,
  created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT chk_fiscal_period_dates CHECK (end_date >= start_date),
  CONSTRAINT uq_fiscal_period_range UNIQUE (restaurant_id, start_date, end_date, period_type)
);

CREATE INDEX IF NOT EXISTS idx_fiscal_periods_rest_dates
  ON public.fiscal_periods (restaurant_id, start_date, end_date);

-- Prevent overlapping 'standard' fiscal periods per restaurant & block reopening 'locked' periods
CREATE OR REPLACE FUNCTION public.validate_fiscal_period()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF TG_OP = 'UPDATE' AND OLD.status = 'locked' THEN
    RAISE EXCEPTION 'FISCAL_PERIOD_LOCKED: الفترة المالية مقفلة نهائياً ولا يمكن تعديلها';
  END IF;

  IF NEW.period_type = 'standard' THEN
    IF EXISTS (
      SELECT 1
      FROM public.fiscal_periods fp
      WHERE fp.restaurant_id = NEW.restaurant_id
        AND fp.period_type = 'standard'
        AND fp.id <> NEW.id
        AND fp.start_date <= NEW.end_date
        AND fp.end_date >= NEW.start_date
    ) THEN
      RAISE EXCEPTION 'FISCAL_PERIOD_OVERLAP: لا يمكن تداخل فترتين ماليتين قياسيتين لنفس المتجر';
    END IF;
  END IF;

  NEW.updated_at := now();
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_fiscal_periods_validate ON public.fiscal_periods;
CREATE TRIGGER trg_fiscal_periods_validate
  BEFORE INSERT OR UPDATE ON public.fiscal_periods
  FOR EACH ROW EXECUTE FUNCTION public.validate_fiscal_period();

-- ----------------------------------------------------------------------------
-- 3. ATOMIC ACCOUNTING SEQUENCES (ترقيم قيود متسلسل لكل متجر وسنة)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.accounting_sequences (
  restaurant_id UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  seq_key       TEXT NOT NULL,
  last_value    BIGINT NOT NULL DEFAULT 0 CHECK (last_value >= 0),
  updated_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (restaurant_id, seq_key)
);

CREATE OR REPLACE FUNCTION public.next_accounting_number(
  p_restaurant_id UUID,
  p_prefix        TEXT,
  p_year          INTEGER
)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_seq_key TEXT := upper(btrim(p_prefix)) || '-' || p_year::text;
  v_val     BIGINT;
BEGIN
  INSERT INTO public.accounting_sequences (restaurant_id, seq_key, last_value)
  VALUES (p_restaurant_id, v_seq_key, 1)
  ON CONFLICT (restaurant_id, seq_key)
  DO UPDATE SET
    last_value = public.accounting_sequences.last_value + 1,
    updated_at = now()
  RETURNING last_value INTO v_val;

  RETURN v_seq_key || '-' || lpad(v_val::text, 6, '0');
END;
$$;

REVOKE ALL ON FUNCTION public.next_accounting_number(UUID, TEXT, INTEGER) FROM PUBLIC, anon, authenticated;

-- ----------------------------------------------------------------------------
-- 4. IMMUTABLE DOUBLE-ENTRY LEDGER (journal_entries + journal_lines)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.journal_entries (
  id                UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id     UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  entry_number      TEXT NOT NULL,
  fiscal_period_id  UUID NOT NULL REFERENCES public.fiscal_periods(id) ON DELETE RESTRICT,
  posting_date      DATE NOT NULL,
  entry_type        TEXT NOT NULL DEFAULT 'manual' CHECK (entry_type IN (
                      'manual', 'opening', 'sale', 'sales_return', 'exchange',
                      'purchase', 'purchase_return', 'cod_settlement', 'expense',
                      'inventory_adjustment', 'payment', 'closing', 'reversal'
                    )),
  status            TEXT NOT NULL DEFAULT 'posted' CHECK (status IN ('draft', 'posted', 'reversed')),
  description       TEXT NOT NULL DEFAULT '',
  reference_table   TEXT,
  reference_id      UUID,
  idempotency_key   TEXT,
  reversed_entry_id UUID REFERENCES public.journal_entries(id) ON DELETE RESTRICT,
  reversal_entry_id UUID REFERENCES public.journal_entries(id) ON DELETE RESTRICT,
  currency_code     TEXT NOT NULL DEFAULT 'LYD',
  created_by        UUID DEFAULT auth.uid(),
  posted_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
  created_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT uq_journal_entries_number UNIQUE (restaurant_id, entry_number),
  CONSTRAINT chk_journal_reversal_not_self CHECK (
    (reversed_entry_id IS NULL OR reversed_entry_id <> id)
    AND (reversal_entry_id IS NULL OR reversal_entry_id <> id)
  )
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_journal_entries_idempotency
  ON public.journal_entries (restaurant_id, idempotency_key)
  WHERE idempotency_key IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_journal_entries_rest_date
  ON public.journal_entries (restaurant_id, posting_date DESC, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_journal_entries_period
  ON public.journal_entries (fiscal_period_id);

CREATE INDEX IF NOT EXISTS idx_journal_entries_reference
  ON public.journal_entries (restaurant_id, reference_table, reference_id)
  WHERE reference_id IS NOT NULL;

CREATE TABLE IF NOT EXISTS public.journal_lines (
  id               UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id    UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  journal_entry_id UUID NOT NULL REFERENCES public.journal_entries(id) ON DELETE RESTRICT,
  line_no          SMALLINT NOT NULL CHECK (line_no >= 1),
  account_id       UUID NOT NULL REFERENCES public.chart_of_accounts(id) ON DELETE RESTRICT,
  debit            NUMERIC(14,2) NOT NULL DEFAULT 0 CHECK (debit >= 0),
  credit           NUMERIC(14,2) NOT NULL DEFAULT 0 CHECK (credit >= 0),
  party_type       TEXT CHECK (party_type IS NULL OR party_type IN ('customer', 'supplier', 'courier', 'owner', 'other')),
  party_id         UUID,
  memo             TEXT NOT NULL DEFAULT '',
  created_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT uq_journal_lines_entry_no UNIQUE (journal_entry_id, line_no),
  CONSTRAINT chk_journal_line_single_sided CHECK (
    (debit > 0 AND credit = 0) OR (credit > 0 AND debit = 0)
  )
);

CREATE INDEX IF NOT EXISTS idx_journal_lines_entry
  ON public.journal_lines (journal_entry_id, line_no);

CREATE INDEX IF NOT EXISTS idx_journal_lines_rest_account
  ON public.journal_lines (restaurant_id, account_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_journal_lines_party
  ON public.journal_lines (restaurant_id, party_type, party_id)
  WHERE party_id IS NOT NULL;

-- ----------------------------------------------------------------------------
-- 5. IRONCLAD LEDGER TRIGGERS (PERIOD LOCK + IMMUTABILITY + STRICT BALANCE)
-- ----------------------------------------------------------------------------

-- 5A. Validate fiscal period & enforce immutability on journal_entries
CREATE OR REPLACE FUNCTION public.guard_journal_entry_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_period RECORD;
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF OLD.status IN ('posted', 'reversed') THEN
      RAISE EXCEPTION 'IMMUTABLE_JOURNAL_ENTRY: لا يمكن حذف قيد مرحّل أو معكوس (%)', OLD.entry_number;
    END IF;
    RETURN OLD;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    IF OLD.status = 'reversed' THEN
      RAISE EXCEPTION 'IMMUTABLE_JOURNAL_ENTRY: القيد المعكوس (%) غير قابل للتعديل نهائياً', OLD.entry_number;
    END IF;

    IF OLD.status = 'posted' THEN
      -- Only allow the single controlled transition: posted -> reversed with reversal_entry_id set
      IF NEW.status = 'reversed'
         AND OLD.reversal_entry_id IS NULL
         AND NEW.reversal_entry_id IS NOT NULL
         AND NEW.restaurant_id = OLD.restaurant_id
         AND NEW.entry_number = OLD.entry_number
         AND NEW.fiscal_period_id = OLD.fiscal_period_id
         AND NEW.posting_date = OLD.posting_date
         AND NEW.entry_type = OLD.entry_type
         AND NEW.description = OLD.description
         AND NEW.reference_table IS NOT DISTINCT FROM OLD.reference_table
         AND NEW.reference_id IS NOT DISTINCT FROM OLD.reference_id
         AND NEW.currency_code = OLD.currency_code
      THEN
        RETURN NEW;
      END IF;
      RAISE EXCEPTION 'IMMUTABLE_JOURNAL_ENTRY: لا يمكن تعديل قيد مرحّل (%) — استخدم قيداً عكسياً', OLD.entry_number;
    END IF;
  END IF;

  -- INSERT or draft UPDATE: verify fiscal period belongs to store, covers posting_date, and is open
  SELECT id, restaurant_id, start_date, end_date, status
  INTO v_period
  FROM public.fiscal_periods
  WHERE id = NEW.fiscal_period_id;

  IF NOT FOUND OR v_period.restaurant_id <> NEW.restaurant_id THEN
    RAISE EXCEPTION 'INVALID_FISCAL_PERIOD: الفترة المالية غير موجودة لهذا المتجر';
  END IF;

  IF NEW.posting_date < v_period.start_date OR NEW.posting_date > v_period.end_date THEN
    RAISE EXCEPTION 'POSTING_DATE_OUT_OF_PERIOD: تاريخ القيد (%) خارج نطاق الفترة المالية (% إلى %)',
      NEW.posting_date, v_period.start_date, v_period.end_date;
  END IF;

  IF v_period.status <> 'open' THEN
    RAISE EXCEPTION 'FISCAL_PERIOD_CLOSED: لا يمكن الترحيل في فترة مالية مغلقة أو مقفلة (%)', v_period.status;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_journal_entries_guard ON public.journal_entries;
CREATE TRIGGER trg_journal_entries_guard
  BEFORE INSERT OR UPDATE OR DELETE ON public.journal_entries
  FOR EACH ROW EXECUTE FUNCTION public.guard_journal_entry_mutation();

-- 5B. Validate journal_lines account & enforce immutability for posted/reversed entries
CREATE OR REPLACE FUNCTION public.guard_journal_line_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_entry   RECORD;
  v_account RECORD;
BEGIN
  IF TG_OP = 'DELETE' THEN
    SELECT status, entry_number INTO v_entry
    FROM public.journal_entries WHERE id = OLD.journal_entry_id;
    IF v_entry.status IN ('posted', 'reversed') THEN
      RAISE EXCEPTION 'IMMUTABLE_JOURNAL_LINE: لا يمكن حذف سطور قيد مرحّل (%)', v_entry.entry_number;
    END IF;
    RETURN OLD;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    SELECT status, entry_number INTO v_entry
    FROM public.journal_entries WHERE id = OLD.journal_entry_id;
    IF v_entry.status IN ('posted', 'reversed') THEN
      RAISE EXCEPTION 'IMMUTABLE_JOURNAL_LINE: لا يمكن تعديل سطور قيد مرحّل (%)', v_entry.entry_number;
    END IF;
  END IF;

  SELECT id, restaurant_id, status, entry_number INTO v_entry
  FROM public.journal_entries WHERE id = NEW.journal_entry_id;
  IF NOT FOUND OR v_entry.restaurant_id <> NEW.restaurant_id THEN
    RAISE EXCEPTION 'INVALID_JOURNAL_ENTRY: رأس القيد غير صالح أو لا يتبع نفس المتجر';
  END IF;
  IF v_entry.status = 'reversed' THEN
    RAISE EXCEPTION 'IMMUTABLE_JOURNAL_LINE: لا يمكن إضافة سطور لقيد معكوس (%)', v_entry.entry_number;
  END IF;

  SELECT id, restaurant_id, is_group, is_active, code, name_ar INTO v_account
  FROM public.chart_of_accounts WHERE id = NEW.account_id;
  IF NOT FOUND OR v_account.restaurant_id <> NEW.restaurant_id THEN
    RAISE EXCEPTION 'INVALID_ACCOUNT: الحساب غير موجود في دليل حسابات هذا المتجر';
  END IF;
  IF NOT v_account.is_active THEN
    RAISE EXCEPTION 'INACTIVE_ACCOUNT: الحساب (% — %) غير نشط', v_account.code, v_account.name_ar;
  END IF;
  IF v_account.is_group THEN
    RAISE EXCEPTION 'GROUP_ACCOUNT_POSTING_FORBIDDEN: لا يمكن الترحيل مباشرةً على حساب تجميعي (% — %)', v_account.code, v_account.name_ar;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_journal_lines_guard ON public.journal_lines;
CREATE TRIGGER trg_journal_lines_guard
  BEFORE INSERT OR UPDATE OR DELETE ON public.journal_lines
  FOR EACH ROW EXECUTE FUNCTION public.guard_journal_line_mutation();

-- 5C. Strict Balance Enforcement (DEFERRABLE INITIALLY DEFERRED Constraint Triggers)
CREATE OR REPLACE FUNCTION public.enforce_journal_entry_balance()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_entry_id UUID;
  v_entry    RECORD;
  v_cnt      INTEGER;
  v_debit    NUMERIC(14,2);
  v_credit   NUMERIC(14,2);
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

DROP TRIGGER IF EXISTS trg_journal_entries_balanced ON public.journal_entries;
CREATE CONSTRAINT TRIGGER trg_journal_entries_balanced
  AFTER INSERT OR UPDATE ON public.journal_entries
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW EXECUTE FUNCTION public.enforce_journal_entry_balance();

DROP TRIGGER IF EXISTS trg_journal_lines_balanced ON public.journal_lines;
CREATE CONSTRAINT TRIGGER trg_journal_lines_balanced
  AFTER INSERT OR UPDATE OR DELETE ON public.journal_lines
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW EXECUTE FUNCTION public.enforce_journal_entry_balance();

-- ----------------------------------------------------------------------------
-- 6. AUTHORITATIVE RPCs: COA SEED, FISCAL PERIODS, POST & REVERSE
-- ----------------------------------------------------------------------------

-- 6A. Idempotent Libyan Retail IFRS Chart of Accounts Seed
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
    (p_restaurant_id, '1000', 'الأصول',           'Assets',      'asset',     'debit',  true, true, 'GRP_ASSETS'),
    (p_restaurant_id, '2000', 'الالتزامات',       'Liabilities', 'liability', 'credit', true, true, 'GRP_LIABILITIES'),
    (p_restaurant_id, '3000', 'حقوق الملكية',     'Equity',      'equity',    'credit', true, true, 'GRP_EQUITY'),
    (p_restaurant_id, '4000', 'الإيرادات',        'Revenue',     'revenue',   'credit', true, true, 'GRP_REVENUE'),
    (p_restaurant_id, '5000', 'التكاليف والمصاريف', 'Expenses',  'expense',   'debit',  true, true, 'GRP_EXPENSES')
  ON CONFLICT (restaurant_id, code) DO NOTHING;

  SELECT id INTO v_assets_id FROM public.chart_of_accounts WHERE restaurant_id = p_restaurant_id AND code = '1000';
  SELECT id INTO v_liab_id   FROM public.chart_of_accounts WHERE restaurant_id = p_restaurant_id AND code = '2000';
  SELECT id INTO v_equity_id FROM public.chart_of_accounts WHERE restaurant_id = p_restaurant_id AND code = '3000';
  SELECT id INTO v_rev_id    FROM public.chart_of_accounts WHERE restaurant_id = p_restaurant_id AND code = '4000';
  SELECT id INTO v_exp_id    FROM public.chart_of_accounts WHERE restaurant_id = p_restaurant_id AND code = '5000';

  -- Leaf Posting Accounts (Level 2 — IFRS / IAS 2 Libyan Retail Standard)
  INSERT INTO public.chart_of_accounts (
    restaurant_id, code, name_ar, name_en, account_type, normal_balance,
    is_contra, parent_id, is_group, is_system, system_key
  )
  VALUES
    -- Assets
    (p_restaurant_id, '1110', 'الصندوق الرئيسي (كاش)',            'Cash on Hand',               'asset',     'debit',  false, v_assets_id, false, true, 'CASH'),
    (p_restaurant_id, '1120', 'المصرف / التحويلات البنكية',       'Bank Account',               'asset',     'debit',  false, v_assets_id, false, true, 'BANK'),
    (p_restaurant_id, '1130', 'عهدة المناديب (تحصيل COD)',        'Courier COD Receivable',     'asset',     'debit',  false, v_assets_id, false, true, 'COD_RECEIVABLE'),
    (p_restaurant_id, '1140', 'ذمم العملاء',                      'Accounts Receivable',        'asset',     'debit',  false, v_assets_id, false, true, 'AR_CUSTOMERS'),
    (p_restaurant_id, '1200', 'المخزون السلعي (IAS 2)',           'Merchandise Inventory',      'asset',     'debit',  false, v_assets_id, false, true, 'INVENTORY'),
    -- Liabilities
    (p_restaurant_id, '2110', 'ذمم الموردين',                     'Accounts Payable',           'liability', 'credit', false, v_liab_id,   false, true, 'AP_SUPPLIERS'),
    (p_restaurant_id, '2120', 'عربون ودفعات مقدمة من الزبائن',    'Customer Deposits',          'liability', 'credit', false, v_liab_id,   false, true, 'CUSTOMER_DEPOSITS'),
    (p_restaurant_id, '2130', 'مصاريف مستحقة الدفع',              'Accrued Expenses',           'liability', 'credit', false, v_liab_id,   false, true, 'ACCRUED_EXPENSES'),
    -- Equity
    (p_restaurant_id, '3100', 'رأس المال',                        'Owner Capital',              'equity',    'credit', false, v_equity_id, false, true, 'OWNER_CAPITAL'),
    (p_restaurant_id, '3200', 'الأرباح المحتجزة',                 'Retained Earnings',          'equity',    'credit', false, v_equity_id, false, true, 'RETAINED_EARNINGS'),
    (p_restaurant_id, '3300', 'مسحوبات المالك',                   'Owner Drawings',             'equity',    'debit',  true,  v_equity_id, false, true, 'OWNER_DRAWINGS'),
    -- Revenue
    (p_restaurant_id, '4100', 'إيراد المبيعات',                   'Sales Revenue',              'revenue',   'credit', false, v_rev_id,    false, true, 'SALES_REVENUE'),
    (p_restaurant_id, '4110', 'مردودات ومسموحات المبيعات',        'Sales Returns & Allowances', 'revenue',   'debit',  true,  v_rev_id,    false, true, 'SALES_RETURNS'),
    (p_restaurant_id, '4120', 'خصومات المبيعات والكوبونات',       'Sales Discounts',            'revenue',   'debit',  true,  v_rev_id,    false, true, 'SALES_DISCOUNTS'),
    (p_restaurant_id, '4200', 'إيراد خدمات التوصيل والشحن',       'Delivery Revenue',           'revenue',   'credit', false, v_rev_id,    false, true, 'DELIVERY_REVENUE'),
    -- Expenses & COGS
    (p_restaurant_id, '5100', 'تكلفة البضاعة المباعة (COGS)',     'Cost of Goods Sold',         'expense',   'debit',  false, v_exp_id,    false, true, 'COGS'),
    (p_restaurant_id, '5110', 'فروقات الجرد والعجز والتالف',      'Inventory Shrinkage & Adj.', 'expense',   'debit',  false, v_exp_id,    false, true, 'INVENTORY_ADJUSTMENT'),
    (p_restaurant_id, '5210', 'مصاريف التغليف والشحن',            'Packaging & Shipping OpEx',  'expense',   'debit',  false, v_exp_id,    false, true, 'OPEX_PACKAGING'),
    (p_restaurant_id, '5220', 'مصاريف التسويق والإعلانات',        'Marketing & Ads OpEx',       'expense',   'debit',  false, v_exp_id,    false, true, 'OPEX_MARKETING'),
    (p_restaurant_id, '5290', 'مصاريف تشغيلية وإدارية عامة',      'General Operating Expenses', 'expense',   'debit',  false, v_exp_id,    false, true, 'OPEX_GENERAL')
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

-- 6B. Ensure/Resolve Monthly Fiscal Period for a Posting Date
CREATE OR REPLACE FUNCTION public.ensure_fiscal_period(
  p_restaurant_id UUID,
  p_posting_date  DATE
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_period     RECORD;
  v_month_start DATE := date_trunc('month', p_posting_date)::date;
  v_month_end   DATE := (date_trunc('month', p_posting_date) + interval '1 month - 1 day')::date;
  v_period_id  UUID;
BEGIN
  SELECT id, status INTO v_period
  FROM public.fiscal_periods
  WHERE restaurant_id = p_restaurant_id
    AND period_type = 'standard'
    AND p_posting_date BETWEEN start_date AND end_date
  LIMIT 1;

  IF FOUND THEN
    IF v_period.status <> 'open' THEN
      RAISE EXCEPTION 'FISCAL_PERIOD_CLOSED: الفترة المالية لتاريخ % مغلقة أو مقفلة', p_posting_date;
    END IF;
    RETURN v_period.id;
  END IF;

  INSERT INTO public.fiscal_periods (restaurant_id, name, period_type, start_date, end_date, status)
  VALUES (
    p_restaurant_id,
    to_char(v_month_start, 'YYYY-MM'),
    'standard',
    v_month_start,
    v_month_end,
    'open'
  )
  ON CONFLICT (restaurant_id, start_date, end_date, period_type) DO NOTHING
  RETURNING id INTO v_period_id;

  IF v_period_id IS NULL THEN
    SELECT id INTO v_period_id
    FROM public.fiscal_periods
    WHERE restaurant_id = p_restaurant_id
      AND period_type = 'standard'
      AND start_date = v_month_start
      AND end_date = v_month_end;
  END IF;

  RETURN v_period_id;
END;
$$;

-- 6C. Close or Lock a Fiscal Period (Owner / Manager Only)
CREATE OR REPLACE FUNCTION public.close_fiscal_period(
  p_period_id UUID,
  p_lock      BOOLEAN DEFAULT false
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_period     RECORD;
  v_new_status TEXT := CASE WHEN p_lock THEN 'locked' ELSE 'closed' END;
BEGIN
  SELECT * INTO v_period FROM public.fiscal_periods WHERE id = p_period_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'FISCAL_PERIOD_NOT_FOUND: الفترة المالية غير موجودة';
  END IF;

  IF (select auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(v_period.restaurant_id, ARRAY['owner','manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: إقفال الفترة المالية يتطلب صلاحية المالك أو المدير';
  END IF;

  IF v_period.status = 'locked' THEN
    RAISE EXCEPTION 'FISCAL_PERIOD_LOCKED: الفترة المالية مقفلة نهائياً بالفعل';
  END IF;

  UPDATE public.fiscal_periods
  SET status = v_new_status,
      closed_at = now(),
      closed_by = (select auth.uid()),
      updated_at = now()
  WHERE id = p_period_id;

  INSERT INTO public.audit_logs (restaurant_id, actor_user_id, entity_table, entity_id, action, old_data, new_data, reason)
  VALUES (
    v_period.restaurant_id, (select auth.uid()), 'fiscal_periods', p_period_id, 'UPDATE',
    jsonb_build_object('status', v_period.status),
    jsonb_build_object('status', v_new_status),
    CASE WHEN p_lock THEN 'قفل نهائي للفترة المالية' ELSE 'إغلاق الفترة المالية' END
  );

  RETURN jsonb_build_object('ok', true, 'period_id', p_period_id, 'status', v_new_status);
END;
$$;

-- 6D. Post Balanced Double-Entry Journal Entry (Atomic + Idempotent)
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
  v_debit         NUMERIC(14,2);
  v_credit        NUMERIC(14,2);
  v_total_debit   NUMERIC(14,2) := 0;
  v_total_credit  NUMERIC(14,2) := 0;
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

  -- Idempotency check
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

    v_debit := ROUND(COALESCE((v_line->>'debit')::numeric, 0), 2);
    v_credit := ROUND(COALESCE((v_line->>'credit')::numeric, 0), 2);
    v_total_debit := v_total_debit + v_debit;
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

  -- Immediate balance check (in addition to DEFERRABLE constraint trigger at commit)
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

-- 6E. Safe Reversal of a Posted Journal Entry (Owner / Manager Only)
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
  v_orig          RECORD;
  v_rev_date      DATE;
  v_period_id     UUID;
  v_rev_number    TEXT;
  v_rev_id        UUID;
  v_total         NUMERIC(14,2);
BEGIN
  SELECT * INTO v_orig
  FROM public.journal_entries
  WHERE id = p_journal_entry_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'JOURNAL_ENTRY_NOT_FOUND: القيد غير موجود';
  END IF;

  IF (select auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(v_orig.restaurant_id, ARRAY['owner','manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: عكس القيود يتطلب صلاحية المالك أو المدير';
  END IF;

  IF v_orig.status <> 'posted' OR v_orig.reversal_entry_id IS NOT NULL THEN
    RAISE EXCEPTION 'ALREADY_REVERSED: القيد (%) معكوس مسبقاً أو غير مرحّل', v_orig.entry_number;
  END IF;

  v_rev_date := COALESCE(p_reversal_date, GREATEST(v_orig.posting_date, (now() AT TIME ZONE 'Africa/Tripoli')::date));
  v_period_id := public.ensure_fiscal_period(v_orig.restaurant_id, v_rev_date);
  v_rev_number := public.next_accounting_number(v_orig.restaurant_id, 'REV', EXTRACT(YEAR FROM v_rev_date)::integer);

  INSERT INTO public.journal_entries (
    restaurant_id, entry_number, fiscal_period_id, posting_date,
    entry_type, status, description, reference_table, reference_id,
    reversed_entry_id, currency_code, created_by
  )
  VALUES (
    v_orig.restaurant_id, v_rev_number, v_period_id, v_rev_date,
    'reversal', 'posted',
    'عكس القيد ' || v_orig.entry_number || CASE WHEN btrim(COALESCE(p_reason, '')) <> '' THEN ' — ' || btrim(p_reason) ELSE '' END,
    'journal_entries', v_orig.id,
    v_orig.id, v_orig.currency_code, (select auth.uid())
  )
  RETURNING id INTO v_rev_id;

  -- Swap debit and credit line-for-line
  INSERT INTO public.journal_lines (
    restaurant_id, journal_entry_id, line_no, account_id,
    debit, credit, party_type, party_id, memo
  )
  SELECT
    l.restaurant_id, v_rev_id, l.line_no, l.account_id,
    l.credit, l.debit, l.party_type, l.party_id,
    'عكس: ' || COALESCE(l.memo, '')
  FROM public.journal_lines l
  WHERE l.journal_entry_id = v_orig.id
  ORDER BY l.line_no;

  SELECT COALESCE(SUM(debit), 0) INTO v_total
  FROM public.journal_lines WHERE journal_entry_id = v_rev_id;

  UPDATE public.journal_entries
  SET status = 'reversed', reversal_entry_id = v_rev_id
  WHERE id = v_orig.id;

  INSERT INTO public.audit_logs (restaurant_id, actor_user_id, entity_table, entity_id, action, old_data, new_data, reason)
  VALUES (
    v_orig.restaurant_id, (select auth.uid()), 'journal_entries', v_orig.id, 'UPDATE',
    jsonb_build_object('status', 'posted'),
    jsonb_build_object('status', 'reversed', 'reversal_entry_id', v_rev_id, 'reversal_number', v_rev_number),
    COALESCE(p_reason, 'عكس قيد محاسبي')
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
-- 7. ROW-LEVEL SECURITY & LEAST-PRIVILEGE GRANTS (ZERO anon ACCESS)
-- ----------------------------------------------------------------------------
ALTER TABLE public.chart_of_accounts    ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.fiscal_periods       ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.accounting_sequences ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.journal_entries      ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.journal_lines        ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.chart_of_accounts    FROM PUBLIC, anon;
REVOKE ALL ON public.fiscal_periods       FROM PUBLIC, anon;
REVOKE ALL ON public.accounting_sequences FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.journal_entries      FROM PUBLIC, anon;
REVOKE ALL ON public.journal_lines        FROM PUBLIC, anon;

-- Staff read-only on ledger tables; mutations MUST go through SECURITY DEFINER RPCs
GRANT SELECT, INSERT, UPDATE ON public.chart_of_accounts TO authenticated;
GRANT SELECT ON public.fiscal_periods  TO authenticated;
GRANT SELECT ON public.journal_entries TO authenticated;
GRANT SELECT ON public.journal_lines   TO authenticated;

DROP POLICY IF EXISTS coa_staff_select ON public.chart_of_accounts;
CREATE POLICY coa_staff_select ON public.chart_of_accounts
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier']));

DROP POLICY IF EXISTS coa_manager_write ON public.chart_of_accounts;
CREATE POLICY coa_manager_write ON public.chart_of_accounts
  FOR ALL TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']))
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']));

DROP POLICY IF EXISTS fiscal_periods_staff_select ON public.fiscal_periods;
CREATE POLICY fiscal_periods_staff_select ON public.fiscal_periods
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier']));

DROP POLICY IF EXISTS journal_entries_staff_select ON public.journal_entries;
CREATE POLICY journal_entries_staff_select ON public.journal_entries
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier']));

DROP POLICY IF EXISTS journal_lines_staff_select ON public.journal_lines;
CREATE POLICY journal_lines_staff_select ON public.journal_lines
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier']));

-- Function EXECUTE grants (authenticated only, ZERO anon)
REVOKE ALL ON FUNCTION public.seed_default_coa(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.seed_default_coa(UUID) TO authenticated;

REVOKE ALL ON FUNCTION public.ensure_fiscal_period(UUID, DATE) FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.close_fiscal_period(UUID, BOOLEAN) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.close_fiscal_period(UUID, BOOLEAN) TO authenticated;

REVOKE ALL ON FUNCTION public.post_journal_entry(UUID, DATE, TEXT, TEXT, JSONB, TEXT, UUID, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_journal_entry(UUID, DATE, TEXT, TEXT, JSONB, TEXT, UUID, TEXT) TO authenticated;

REVOKE ALL ON FUNCTION public.reverse_journal_entry(UUID, DATE, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reverse_journal_entry(UUID, DATE, TEXT) TO authenticated;

COMMIT;
