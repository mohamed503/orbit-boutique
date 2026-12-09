-- ============================================================================
-- Orbit Suite — Migration 006 (S05):
-- Opening Balances, Suppliers, Purchase Invoices, Purchase Returns,
-- Supplier Payments & IAS 2 Moving Weighted Average Cost Engine
--
-- Execution Order:
--   core.sql -> store.sql -> 001 -> 002 -> 003 -> 004 -> 005 -> 006
--
-- Standards Enforced:
--   1. IAS 2 (Inventories):
--      - Perpetual Moving Weighted Average Cost (4-decimal precision)
--      - Capitalization of directly attributable freight/handling (IAS 2.11)
--      - Deduction of trade discounts before capitalization
--      - Exact Sub-Ledger Inventory Valuation == General Ledger 1200 (INVENTORY)
--   2. IFRS Double-Entry Integration:
--      - All inventory/supplier financial events post atomically via
--        public.post_journal_entry (Migration 005)
--      - Party sub-ledger tracking (party_type = 'supplier', party_id)
--   3. Concurrency & Security:
--      - Deterministic row locking (FOR UPDATE ORDER BY variant_id)
--      - Strict idempotency_key support on all posting RPCs
--      - Zero anon privileges; owner/manager RBAC; multi-tenant RLS
-- ============================================================================

BEGIN;

-- ============================================================================
-- 1. IAS 2 EXTENSIONS ON product_variants & stock_movements
-- ============================================================================

-- High-precision moving average cost (never granted to anon; 004 uses column-level grants)
ALTER TABLE public.product_variants
  ADD COLUMN IF NOT EXISTS moving_avg_cost NUMERIC(12,4) NOT NULL DEFAULT 0
    CHECK (moving_avg_cost >= 0);

-- Backfill existing variants where cost_price was already set
UPDATE public.product_variants
SET moving_avg_cost = cost_price
WHERE moving_avg_cost = 0 AND cost_price > 0;

-- Expand stock_movements for IAS 2 valuation & non-order references
ALTER TABLE public.stock_movements
  ADD COLUMN IF NOT EXISTS unit_cost      NUMERIC(12,4) NOT NULL DEFAULT 0 CHECK (unit_cost >= 0),
  ADD COLUMN IF NOT EXISTS total_cost     NUMERIC(14,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS avg_cost_after NUMERIC(12,4) NOT NULL DEFAULT 0 CHECK (avg_cost_after >= 0),
  ADD COLUMN IF NOT EXISTS ref_table      TEXT,
  ADD COLUMN IF NOT EXISTS ref_id         UUID;

-- Safely replace movement_type CHECK to include OPENING_BALANCE & PURCHASE_RETURN
DO $$
DECLARE
  v_con RECORD;
BEGIN
  FOR v_con IN
    SELECT con.conname
    FROM pg_constraint con
    JOIN pg_class rel ON rel.oid = con.conrelid
    JOIN pg_namespace nsp ON nsp.oid = rel.relnamespace
    WHERE nsp.nspname = 'public'
      AND rel.relname = 'stock_movements'
      AND con.contype = 'c'
      AND pg_get_constraintdef(con.oid) LIKE '%movement_type%'
  LOOP
    EXECUTE format('ALTER TABLE public.stock_movements DROP CONSTRAINT %I', v_con.conname);
  END LOOP;
END $$;

ALTER TABLE public.stock_movements
  ADD CONSTRAINT chk_stock_movements_type
  CHECK (movement_type IN (
    'OPENING_BALANCE', 'SALE', 'RETURN_RESTOCK', 'EXCHANGE_IN', 'EXCHANGE_OUT',
    'PURCHASE_IN', 'PURCHASE_RETURN', 'ADJUSTMENT', 'WASTE', 'TRANSFER_IN', 'TRANSFER_OUT'
  ));

CREATE INDEX IF NOT EXISTS idx_stock_movements_ref
  ON public.stock_movements (restaurant_id, ref_table, ref_id)
  WHERE ref_id IS NOT NULL;

-- ============================================================================
-- 2. SUPPLIERS MASTER TABLE (الموردون)
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.suppliers (
  id                 UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id      UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  code               TEXT NOT NULL CHECK (char_length(btrim(code)) BETWEEN 1 AND 32),
  name               TEXT NOT NULL CHECK (char_length(btrim(name)) BETWEEN 1 AND 160),
  phone              TEXT NOT NULL DEFAULT '',
  email              TEXT NOT NULL DEFAULT '',
  city               TEXT NOT NULL DEFAULT '',
  address            TEXT NOT NULL DEFAULT '',
  tax_no             TEXT NOT NULL DEFAULT '',
  payment_terms_days SMALLINT NOT NULL DEFAULT 0 CHECK (payment_terms_days >= 0),
  notes              TEXT NOT NULL DEFAULT '',
  is_active          BOOLEAN NOT NULL DEFAULT true,
  created_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT uq_suppliers_restaurant_code UNIQUE (restaurant_id, code)
);

CREATE INDEX IF NOT EXISTS idx_suppliers_restaurant_active
  ON public.suppliers (restaurant_id, is_active, name);

-- ============================================================================
-- 3. PURCHASE INVOICES & LINES (فواتير ومردودات المشتريات)
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.purchase_invoices (
  id                  UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id       UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  invoice_number      TEXT NOT NULL,
  invoice_type        TEXT NOT NULL DEFAULT 'purchase'
                        CHECK (invoice_type IN ('purchase', 'purchase_return')),
  supplier_id         UUID NOT NULL REFERENCES public.suppliers(id) ON DELETE RESTRICT,
  supplier_invoice_no TEXT NOT NULL DEFAULT '',
  invoice_date        DATE NOT NULL,
  due_date            DATE,
  status              TEXT NOT NULL DEFAULT 'posted'
                        CHECK (status IN ('draft', 'posted', 'reversed')),
  payment_method      TEXT NOT NULL DEFAULT 'credit'
                        CHECK (payment_method IN ('credit', 'cash', 'bank')),
  subtotal            NUMERIC(14,2) NOT NULL DEFAULT 0 CHECK (subtotal >= 0),
  freight_cost        NUMERIC(14,2) NOT NULL DEFAULT 0 CHECK (freight_cost >= 0),
  discount_amount     NUMERIC(14,2) NOT NULL DEFAULT 0 CHECK (discount_amount >= 0),
  total_amount        NUMERIC(14,2) NOT NULL DEFAULT 0 CHECK (total_amount > 0),
  paid_amount         NUMERIC(14,2) NOT NULL DEFAULT 0 CHECK (paid_amount >= 0),
  balance_due         NUMERIC(14,2) NOT NULL DEFAULT 0 CHECK (balance_due >= 0),
  original_invoice_id UUID REFERENCES public.purchase_invoices(id) ON DELETE RESTRICT,
  journal_entry_id    UUID REFERENCES public.journal_entries(id) ON DELETE RESTRICT,
  idempotency_key     TEXT,
  notes               TEXT NOT NULL DEFAULT '',
  created_by          UUID DEFAULT auth.uid(),
  posted_at           TIMESTAMPTZ NOT NULL DEFAULT now(),
  created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT uq_purchase_invoices_number UNIQUE (restaurant_id, invoice_number),
  CONSTRAINT chk_purchase_amounts_consistent CHECK (paid_amount + balance_due = total_amount),
  CONSTRAINT chk_purchase_not_self_original CHECK (original_invoice_id IS NULL OR original_invoice_id <> id)
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_purchase_invoices_idempotency
  ON public.purchase_invoices (restaurant_id, idempotency_key)
  WHERE idempotency_key IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_purchase_invoices_rest_date
  ON public.purchase_invoices (restaurant_id, invoice_date DESC, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_purchase_invoices_supplier
  ON public.purchase_invoices (restaurant_id, supplier_id, invoice_date DESC);

CREATE TABLE IF NOT EXISTS public.purchase_invoice_lines (
  id                  UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id       UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  purchase_invoice_id UUID NOT NULL REFERENCES public.purchase_invoices(id) ON DELETE RESTRICT,
  line_no             SMALLINT NOT NULL CHECK (line_no >= 1),
  variant_id          UUID NOT NULL REFERENCES public.product_variants(id) ON DELETE RESTRICT,
  qty                 INTEGER NOT NULL CHECK (qty > 0),
  unit_cost           NUMERIC(12,4) NOT NULL CHECK (unit_cost >= 0),
  allocated_freight   NUMERIC(12,4) NOT NULL DEFAULT 0,
  effective_unit_cost NUMERIC(12,4) NOT NULL CHECK (effective_unit_cost >= 0),
  line_total          NUMERIC(14,2) NOT NULL CHECK (line_total >= 0),
  avg_cost_before     NUMERIC(12,4) NOT NULL DEFAULT 0 CHECK (avg_cost_before >= 0),
  avg_cost_after      NUMERIC(12,4) NOT NULL DEFAULT 0 CHECK (avg_cost_after >= 0),
  created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT uq_purchase_lines_no UNIQUE (purchase_invoice_id, line_no)
);

CREATE INDEX IF NOT EXISTS idx_purchase_lines_invoice
  ON public.purchase_invoice_lines (purchase_invoice_id, line_no);

CREATE INDEX IF NOT EXISTS idx_purchase_lines_variant
  ON public.purchase_invoice_lines (restaurant_id, variant_id, created_at DESC);

-- Immutability guards for purchase_invoices & purchase_invoice_lines
CREATE OR REPLACE FUNCTION public.guard_purchase_invoice_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF OLD.status IN ('posted', 'reversed') THEN
      RAISE EXCEPTION 'IMMUTABLE_PURCHASE_INVOICE: لا يمكن حذف فاتورة شراء مرحّلة (%)', OLD.invoice_number;
    END IF;
    RETURN OLD;
  END IF;

  IF TG_OP = 'UPDATE' AND OLD.status IN ('posted', 'reversed') THEN
    -- Allow ONLY payment settlement updates (paid_amount / balance_due) or status -> reversed
    IF NEW.restaurant_id        IS DISTINCT FROM OLD.restaurant_id
       OR NEW.invoice_number    IS DISTINCT FROM OLD.invoice_number
       OR NEW.invoice_type      IS DISTINCT FROM OLD.invoice_type
       OR NEW.supplier_id       IS DISTINCT FROM OLD.supplier_id
       OR NEW.invoice_date      IS DISTINCT FROM OLD.invoice_date
       OR NEW.payment_method    IS DISTINCT FROM OLD.payment_method
       OR NEW.subtotal          IS DISTINCT FROM OLD.subtotal
       OR NEW.freight_cost      IS DISTINCT FROM OLD.freight_cost
       OR NEW.discount_amount   IS DISTINCT FROM OLD.discount_amount
       OR NEW.total_amount      IS DISTINCT FROM OLD.total_amount
       OR NEW.journal_entry_id  IS DISTINCT FROM OLD.journal_entry_id
    THEN
      RAISE EXCEPTION 'IMMUTABLE_PURCHASE_INVOICE: لا يمكن تعديل بيانات فاتورة شراء مرحّلة (%) — استخدم مردود مشتريات', OLD.invoice_number;
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_purchase_invoices_guard ON public.purchase_invoices;
CREATE TRIGGER trg_purchase_invoices_guard
  BEFORE UPDATE OR DELETE ON public.purchase_invoices
  FOR EACH ROW EXECUTE FUNCTION public.guard_purchase_invoice_mutation();

CREATE OR REPLACE FUNCTION public.guard_purchase_line_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
  v_inv RECORD;
BEGIN
  SELECT status, invoice_number INTO v_inv
  FROM public.purchase_invoices
  WHERE id = COALESCE(NEW.purchase_invoice_id, OLD.purchase_invoice_id);

  IF TG_OP IN ('UPDATE', 'DELETE') AND v_inv.status IN ('posted', 'reversed') THEN
    RAISE EXCEPTION 'IMMUTABLE_PURCHASE_LINE: لا يمكن تعديل أو حذف سطور فاتورة شراء مرحّلة (%)', v_inv.invoice_number;
  END IF;

  RETURN COALESCE(NEW, OLD);
END;
$$;

DROP TRIGGER IF EXISTS trg_purchase_lines_guard ON public.purchase_invoice_lines;
CREATE TRIGGER trg_purchase_lines_guard
  BEFORE UPDATE OR DELETE ON public.purchase_invoice_lines
  FOR EACH ROW EXECUTE FUNCTION public.guard_purchase_line_mutation();

-- ============================================================================
-- 4. SUPPLIER PAYMENTS (سداد الموردين)
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.supplier_payments (
  id                  UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id       UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  payment_number      TEXT NOT NULL,
  supplier_id         UUID NOT NULL REFERENCES public.suppliers(id) ON DELETE RESTRICT,
  purchase_invoice_id UUID REFERENCES public.purchase_invoices(id) ON DELETE RESTRICT,
  payment_date        DATE NOT NULL,
  payment_method      TEXT NOT NULL CHECK (payment_method IN ('cash', 'bank')),
  amount              NUMERIC(14,2) NOT NULL CHECK (amount > 0),
  journal_entry_id    UUID NOT NULL REFERENCES public.journal_entries(id) ON DELETE RESTRICT,
  idempotency_key     TEXT,
  reference_no        TEXT NOT NULL DEFAULT '',
  notes               TEXT NOT NULL DEFAULT '',
  created_by          UUID DEFAULT auth.uid(),
  created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT uq_supplier_payments_number UNIQUE (restaurant_id, payment_number)
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_supplier_payments_idempotency
  ON public.supplier_payments (restaurant_id, idempotency_key)
  WHERE idempotency_key IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_supplier_payments_rest_supplier
  ON public.supplier_payments (restaurant_id, supplier_id, payment_date DESC);

CREATE OR REPLACE FUNCTION public.guard_supplier_payment_immutable()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
  RAISE EXCEPTION 'IMMUTABLE_SUPPLIER_PAYMENT: لا يمكن تعديل أو حذف سند صرف مورد مرحّل (%) — استخدم قيداً عكسياً', OLD.payment_number;
END;
$$;

DROP TRIGGER IF EXISTS trg_supplier_payments_immutable ON public.supplier_payments;
CREATE TRIGGER trg_supplier_payments_immutable
  BEFORE UPDATE OR DELETE ON public.supplier_payments
  FOR EACH ROW EXECUTE FUNCTION public.guard_supplier_payment_immutable();

-- ============================================================================
-- 5. RPC A: POST OPENING BALANCES (بضاعة أول المدة والأرصدة الافتتاحية — IAS 2)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.post_opening_balances(
  p_restaurant_id   UUID,
  p_posting_date    DATE,
  p_cash_amount     NUMERIC DEFAULT 0,
  p_bank_amount     NUMERIC DEFAULT 0,
  p_inventory_lines JSONB DEFAULT '[]'::jsonb,
  p_description     TEXT DEFAULT 'قيد الأرصدة الافتتاحية وبضاعة أول المدة',
  p_idempotency_key TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_cash           NUMERIC(14,2) := ROUND(COALESCE(p_cash_amount, 0), 2);
  v_bank           NUMERIC(14,2) := ROUND(COALESCE(p_bank_amount, 0), 2);
  v_inv_total      NUMERIC(14,2) := 0;
  v_total_equity   NUMERIC(14,2) := 0;
  v_existing_je    RECORD;
  v_rec            RECORD;
  v_var            RECORD;
  v_new_qty        INTEGER;
  v_new_avg        NUMERIC(12,4);
  v_line_val       NUMERIC(14,2);
  v_je_lines       JSONB := '[]'::jsonb;
  v_je_res         JSONB;
  v_items_count    INTEGER := 0;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: ترحيل الأرصدة الافتتاحية يتطلب صلاحية المالك أو المدير';
  END IF;

  IF v_cash < 0 OR v_bank < 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: لا يمكن أن يكون الرصيد الافتتاحي للنقدية أو المصرف سالباً';
  END IF;

  IF p_inventory_lines IS NULL OR jsonb_typeof(p_inventory_lines) <> 'array' THEN
    RAISE EXCEPTION 'INVALID_LINES: يجب تمرير سطور المخزون الافتتاحي كمصفوفة JSON';
  END IF;

  -- Idempotency replay check before mutating stock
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

  -- Ensure COA is seeded for this store
  PERFORM public.seed_default_coa(p_restaurant_id);

  -- Process inventory lines in deterministic variant_id order (prevents deadlocks)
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

    v_line_val := ROUND(v_rec.qty * v_rec.unit_cost, 2);
    v_new_qty  := v_var.stock_qty + v_rec.qty;
    v_new_avg  := ROUND(((v_var.stock_qty * v_var.moving_avg_cost) + v_line_val) / v_new_qty, 4);

    UPDATE public.product_variants
    SET stock_qty       = v_new_qty,
        moving_avg_cost = v_new_avg,
        cost_price      = ROUND(v_new_avg, 2),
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

    v_inv_total   := v_inv_total + v_line_val;
    v_items_count := v_items_count + 1;
  END LOOP;

  v_total_equity := v_cash + v_bank + v_inv_total;
  IF v_total_equity <= 0 THEN
    RAISE EXCEPTION 'EMPTY_OPENING_BALANCE: يجب إدخال رصيد افتتاحي موجب واحد على الأقل (صندوق أو مصرف أو مخزون)';
  END IF;

  -- Assemble balanced opening journal entry lines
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

  v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
    'system_key', 'OWNER_CAPITAL', 'debit', 0, 'credit', v_total_equity, 'memo', 'مقابل الأرصدة الافتتاحية — رأس المال'
  ));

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

  RETURN jsonb_build_object(
    'ok', true,
    'journal_entry_id', (v_je_res->>'journal_entry_id')::UUID,
    'entry_number', v_je_res->>'entry_number',
    'cash_amount', v_cash,
    'bank_amount', v_bank,
    'inventory_total', v_inv_total,
    'items_count', v_items_count,
    'total_capital', v_total_equity
  );
END;
$$;

-- ============================================================================
-- 6. RPC B: POST PURCHASE INVOICE (فاتورة شراء + رسملة الشحن + المتوسط المتحرك IAS 2)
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
  p_idempotency_key     TEXT DEFAULT NULL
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
  v_freight         NUMERIC(14,2) := ROUND(COALESCE(p_freight_cost, 0), 2);
  v_discount        NUMERIC(14,2) := ROUND(COALESCE(p_discount_amount, 0), 2);
  v_subtotal        NUMERIC(14,2) := 0;
  v_total_amount    NUMERIC(14,2) := 0;
  v_paid_amount     NUMERIC(14,2) := 0;
  v_balance_due     NUMERIC(14,2) := 0;
  v_net_adj         NUMERIC(14,2) := 0;
  v_alloc_running   NUMERIC(14,2) := 0;
  v_line_count      INTEGER := 0;
  v_line_idx        INTEGER := 0;
  v_rec             RECORD;
  v_var             RECORD;
  v_line_base       NUMERIC(14,2);
  v_line_adj        NUMERIC(14,2);
  v_line_cap_total  NUMERIC(14,2);
  v_eff_unit_cost   NUMERIC(12,4);
  v_alloc_freight_u NUMERIC(12,4);
  v_new_qty         INTEGER;
  v_new_avg         NUMERIC(12,4);
  v_je_lines        JSONB := '[]'::jsonb;
  v_je_res          JSONB;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: ترحيل فواتير المشتريات يتطلب صلاحية المالك أو المدير';
  END IF;

  IF p_payment_method NOT IN ('credit', 'cash', 'bank') THEN
    RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: طريقة الدفع يجب أن تكون credit أو cash أو bank';
  END IF;

  IF v_freight < 0 OR v_discount < 0 OR COALESCE(p_paid_now, 0) < 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: لا يمكن إدخال مبالغ سالبة في فاتورة الشراء';
  END IF;

  IF p_lines IS NULL OR jsonb_typeof(p_lines) <> 'array' OR jsonb_array_length(p_lines) < 1 THEN
    RAISE EXCEPTION 'EMPTY_PURCHASE_LINES: يجب أن تحتوي فاتورة الشراء على صنف واحد على الأقل';
  END IF;

  -- Idempotency check
  IF p_idempotency_key IS NOT NULL THEN
    SELECT id, invoice_number, journal_entry_id, total_amount, balance_due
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

  -- Pre-validate lines and calculate subtotal
  SELECT COUNT(*), COALESCE(SUM(ROUND((elem->>'qty')::INTEGER * (elem->>'unit_cost')::NUMERIC, 2)), 0)
  INTO v_line_count, v_subtotal
  FROM jsonb_array_elements(p_lines) AS elem;

  IF v_subtotal <= 0 THEN
    RAISE EXCEPTION 'INVALID_SUBTOTAL: إجمالي أصناف الفاتورة يجب أن يكون أكبر من صفر';
  END IF;
  IF v_discount > v_subtotal THEN
    RAISE EXCEPTION 'INVALID_DISCOUNT: الخصم (%) أكبر من إجمالي الأصناف (%)', v_discount, v_subtotal;
  END IF;

  v_total_amount := ROUND(v_subtotal - v_discount + v_freight, 2);
  IF v_total_amount <= 0 THEN
    RAISE EXCEPTION 'INVALID_TOTAL: صافي فاتورة الشراء يجب أن يكون أكبر من صفر';
  END IF;

  -- Determine paid_amount & balance_due
  IF p_payment_method IN ('cash', 'bank') THEN
    v_paid_amount := v_total_amount;
    v_balance_due := 0;
  ELSE
    v_paid_amount := ROUND(COALESCE(p_paid_now, 0), 2);
    IF v_paid_amount > v_total_amount THEN
      RAISE EXCEPTION 'OVERPAYMENT_NOT_ALLOWED: الدفعة المقدمة (%) تتجاوز إجمالي الفاتورة (%)', v_paid_amount, v_total_amount;
    END IF;
    v_balance_due := ROUND(v_total_amount - v_paid_amount, 2);
  END IF;

  -- Ensure COA seeded & generate invoice number
  PERFORM public.seed_default_coa(p_restaurant_id);
  v_inv_number := public.next_accounting_number(
    p_restaurant_id, 'PUR', EXTRACT(YEAR FROM p_invoice_date)::INTEGER
  );

  -- Build balanced double-entry journal lines (IAS 2: DR Inventory = total capitalized cost)
  v_je_lines := jsonb_build_array(jsonb_build_object(
    'system_key', 'INVENTORY',
    'debit', v_total_amount,
    'credit', 0,
    'memo', 'إدخال مشتريات للمخزون (IAS 2) — ' || v_inv_number
  ));

  IF p_payment_method = 'cash' THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'CASH', 'debit', 0, 'credit', v_total_amount,
      'party_type', 'supplier', 'party_id', p_supplier_id,
      'memo', 'سداد نقدي لفاتورة شراء — ' || v_sup.name
    ));
  ELSIF p_payment_method = 'bank' THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'BANK', 'debit', 0, 'credit', v_total_amount,
      'party_type', 'supplier', 'party_id', p_supplier_id,
      'memo', 'تحويل مصرفي لفاتورة شراء — ' || v_sup.name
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
        'memo', 'استحقاق ذمة مورد — ' || v_sup.name
      ));
    END IF;
  END IF;

  -- Post journal entry first (validates open fiscal period & balance)
  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    p_invoice_date,
    'purchase',
    'فاتورة شراء رقم ' || v_inv_number || ' — المورد: ' || v_sup.name,
    v_je_lines,
    'purchase_invoices',
    v_inv_id,
    CASE WHEN p_idempotency_key IS NOT NULL THEN 'JE:' || p_idempotency_key ELSE NULL END
  );

  -- Insert invoice header
  INSERT INTO public.purchase_invoices (
    id, restaurant_id, invoice_number, invoice_type, supplier_id,
    supplier_invoice_no, invoice_date, due_date, status, payment_method,
    subtotal, freight_cost, discount_amount, total_amount, paid_amount, balance_due,
    journal_entry_id, idempotency_key, notes
  )
  VALUES (
    v_inv_id, p_restaurant_id, v_inv_number, 'purchase', p_supplier_id,
    COALESCE(btrim(p_supplier_invoice_no), ''), p_invoice_date,
    COALESCE(p_due_date, p_invoice_date + v_sup.payment_terms_days),
    'posted', p_payment_method,
    v_subtotal, v_freight, v_discount, v_total_amount, v_paid_amount, v_balance_due,
    (v_je_res->>'journal_entry_id')::UUID, p_idempotency_key, COALESCE(btrim(p_notes), '')
  );

  -- Net adjustment to allocate proportionally (freight - discount) per IAS 2.11
  v_net_adj := ROUND(v_freight - v_discount, 2);

  -- Process lines in deterministic variant_id order (prevents deadlocks)
  FOR v_rec IN
    SELECT
      (elem->>'variant_id')::UUID AS variant_id,
      (elem->>'qty')::INTEGER AS qty,
      ROUND((elem->>'unit_cost')::NUMERIC, 4) AS unit_cost
    FROM jsonb_array_elements(p_lines) AS elem
    ORDER BY (elem->>'variant_id')::UUID
  LOOP
    v_line_idx := v_line_idx + 1;

    IF v_rec.variant_id IS NULL OR v_rec.qty IS NULL OR v_rec.qty <= 0 OR v_rec.unit_cost IS NULL OR v_rec.unit_cost < 0 THEN
      RAISE EXCEPTION 'INVALID_PURCHASE_LINE: سطر فاتورة شراء غير صالح في السطر %', v_line_idx;
    END IF;

    SELECT id, stock_qty, moving_avg_cost, cost_price
    INTO v_var
    FROM public.product_variants
    WHERE id = v_rec.variant_id AND restaurant_id = p_restaurant_id
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'VARIANT_NOT_FOUND: الصنف/المتغير (%) غير موجود في هذا المتجر', v_rec.variant_id;
    END IF;

    v_line_base := ROUND(v_rec.qty * v_rec.unit_cost, 2);

    -- Allocate (freight - discount) proportionally; assign rounding remainder to final line
    IF v_line_idx = v_line_count THEN
      v_line_adj := ROUND(v_net_adj - v_alloc_running, 2);
    ELSE
      v_line_adj := ROUND(v_net_adj * (v_line_base / v_subtotal), 2);
      v_alloc_running := v_alloc_running + v_line_adj;
    END IF;

    v_line_cap_total  := ROUND(v_line_base + v_line_adj, 2);
    IF v_line_cap_total < 0 THEN
      RAISE EXCEPTION 'INVALID_ALLOCATION: التكلفة المرسملة للسطر % أصبحت سالبة', v_line_idx;
    END IF;

    v_eff_unit_cost   := ROUND(v_line_cap_total / v_rec.qty, 4);
    v_alloc_freight_u := ROUND(v_line_adj / v_rec.qty, 4);

    -- IAS 2 Moving Weighted Average Cost Formula
    v_new_qty := v_var.stock_qty + v_rec.qty;
    v_new_avg := ROUND(((v_var.stock_qty * v_var.moving_avg_cost) + v_line_cap_total) / v_new_qty, 4);

    UPDATE public.product_variants
    SET stock_qty       = v_new_qty,
        moving_avg_cost = v_new_avg,
        cost_price      = ROUND(v_new_avg, 2),
        updated_at      = now()
    WHERE id = v_var.id;

    INSERT INTO public.purchase_invoice_lines (
      restaurant_id, purchase_invoice_id, line_no, variant_id, qty,
      unit_cost, allocated_freight, effective_unit_cost, line_total,
      avg_cost_before, avg_cost_after
    )
    VALUES (
      p_restaurant_id, v_inv_id, v_line_idx, v_var.id, v_rec.qty,
      v_rec.unit_cost, v_alloc_freight_u, v_eff_unit_cost, v_line_cap_total,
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
      'فاتورة شراء ' || v_inv_number || ' — ' || v_sup.name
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
      'total_amount', v_total_amount,
      'balance_due', v_balance_due,
      'journal_entry_id', v_je_res->>'journal_entry_id'
    ),
    'ترحيل فاتورة مشتريات (IAS 2)'
  );

  RETURN jsonb_build_object(
    'ok', true,
    'purchase_invoice_id', v_inv_id,
    'invoice_number', v_inv_number,
    'journal_entry_id', (v_je_res->>'journal_entry_id')::UUID,
    'entry_number', v_je_res->>'entry_number',
    'subtotal', v_subtotal,
    'freight_cost', v_freight,
    'discount_amount', v_discount,
    'total_amount', v_total_amount,
    'paid_amount', v_paid_amount,
    'balance_due', v_balance_due
  );
END;
$$;

-- ============================================================================
-- 7. RPC C: POST PURCHASE RETURN (مردودات المشتريات + تسوية المتوسط المتحرك IAS 2)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.post_purchase_return(
  p_restaurant_id       UUID,
  p_supplier_id         UUID,
  p_return_date         DATE,
  p_refund_method       TEXT,
  p_lines               JSONB,
  p_original_invoice_id UUID DEFAULT NULL,
  p_reason              TEXT DEFAULT '',
  p_idempotency_key     TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_existing         RECORD;
  v_sup              RECORD;
  v_orig_inv         RECORD;
  v_ret_id           UUID := gen_random_uuid();
  v_ret_number       TEXT;
  v_return_total     NUMERIC(14,2) := 0;
  v_inv_credit_total NUMERIC(14,2) := 0;
  v_variance         NUMERIC(14,2) := 0;
  v_line_idx         INTEGER := 0;
  v_rec              RECORD;
  v_var              RECORD;
  v_old_val          NUMERIC(14,2);
  v_line_ret_val     NUMERIC(14,2);
  v_new_qty          INTEGER;
  v_new_val          NUMERIC(14,2);
  v_new_avg          NUMERIC(12,4);
  v_line_inv_red     NUMERIC(14,2);
  v_je_lines         JSONB := '[]'::jsonb;
  v_je_res           JSONB;
  v_apply_credit     NUMERIC(14,2);
  v_debit_key        TEXT;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: ترحيل مردودات المشتريات يتطلب صلاحية المالك أو المدير';
  END IF;

  IF p_refund_method NOT IN ('credit', 'cash', 'bank') THEN
    RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: طريقة الاسترداد يجب أن تكون credit أو cash أو bank';
  END IF;

  IF p_lines IS NULL OR jsonb_typeof(p_lines) <> 'array' OR jsonb_array_length(p_lines) < 1 THEN
    RAISE EXCEPTION 'EMPTY_RETURN_LINES: يجب أن يحتوي مردود المشتريات على صنف واحد على الأقل';
  END IF;

  IF p_idempotency_key IS NOT NULL THEN
    SELECT id, invoice_number, journal_entry_id, total_amount
    INTO v_existing
    FROM public.purchase_invoices
    WHERE restaurant_id = p_restaurant_id
      AND idempotency_key = p_idempotency_key
    LIMIT 1;

    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'return_invoice_id', v_existing.id,
        'return_number', v_existing.invoice_number,
        'journal_entry_id', v_existing.journal_entry_id,
        'total_amount', v_existing.total_amount
      );
    END IF;
  END IF;

  SELECT id, name INTO v_sup
  FROM public.suppliers
  WHERE id = p_supplier_id AND restaurant_id = p_restaurant_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'SUPPLIER_NOT_FOUND: المورد غير موجود في هذا المتجر';
  END IF;

  IF p_original_invoice_id IS NOT NULL THEN
    SELECT * INTO v_orig_inv
    FROM public.purchase_invoices
    WHERE id = p_original_invoice_id
      AND restaurant_id = p_restaurant_id
      AND supplier_id = p_supplier_id
      AND invoice_type = 'purchase'
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'ORIGINAL_INVOICE_NOT_FOUND: الفاتورة الأصلية غير موجودة لهذا المورد';
    END IF;
  END IF;

  PERFORM public.seed_default_coa(p_restaurant_id);
  v_ret_number := public.next_accounting_number(
    p_restaurant_id, 'PRET', EXTRACT(YEAR FROM p_return_date)::INTEGER
  );

  -- Insert temporary header after computing totals? No: compute totals & update stock inside transaction,
  -- post journal entry, then insert purchase_invoices + purchase_invoice_lines cleanly.
  -- First, lock variants & compute line-by-line IAS 2 impact using a temp table per transaction.
  CREATE TEMP TABLE IF NOT EXISTS _tmp_pret_lines (
    line_no         SMALLINT,
    variant_id      UUID,
    qty             INTEGER,
    unit_cost       NUMERIC(12,4),
    line_total      NUMERIC(14,2),
    inv_reduction   NUMERIC(14,2),
    avg_cost_before NUMERIC(12,4),
    avg_cost_after  NUMERIC(12,4),
    balance_after   INTEGER
  ) ON COMMIT DROP;
  DELETE FROM _tmp_pret_lines;

  FOR v_rec IN
    SELECT
      (elem->>'variant_id')::UUID AS variant_id,
      (elem->>'qty')::INTEGER AS qty,
      ROUND((elem->>'unit_cost')::NUMERIC, 4) AS unit_cost
    FROM jsonb_array_elements(p_lines) AS elem
    ORDER BY (elem->>'variant_id')::UUID
  LOOP
    v_line_idx := v_line_idx + 1;

    IF v_rec.variant_id IS NULL OR v_rec.qty IS NULL OR v_rec.qty <= 0 OR v_rec.unit_cost IS NULL OR v_rec.unit_cost < 0 THEN
      RAISE EXCEPTION 'INVALID_RETURN_LINE: سطر مردود مشتريات غير صالح في السطر %', v_line_idx;
    END IF;

    SELECT id, stock_qty, moving_avg_cost
    INTO v_var
    FROM public.product_variants
    WHERE id = v_rec.variant_id AND restaurant_id = p_restaurant_id
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'VARIANT_NOT_FOUND: الصنف/المتغير (%) غير موجود في هذا المتجر', v_rec.variant_id;
    END IF;

    IF v_var.stock_qty < v_rec.qty THEN
      RAISE EXCEPTION 'INSUFFICIENT_STOCK: الرصيد المتوفر (%) أقل من الكمية المرتجعة للمورد (%)', v_var.stock_qty, v_rec.qty;
    END IF;

    v_old_val      := ROUND(v_var.stock_qty * v_var.moving_avg_cost, 2);
    v_line_ret_val := ROUND(v_rec.qty * v_rec.unit_cost, 2);
    v_new_qty      := v_var.stock_qty - v_rec.qty;

    IF v_new_qty = 0 THEN
      -- All remaining stock returned: inventory balance goes to exact 0
      v_line_inv_red := v_old_val;
      v_new_avg      := v_var.moving_avg_cost;
    ELSE
      -- Reduce inventory at moving average cost to preserve IAS 2 consistency,
      -- and book any supplier-price difference to INVENTORY_ADJUSTMENT (5110)
      v_line_inv_red := ROUND(v_rec.qty * v_var.moving_avg_cost, 2);
      v_new_val      := GREATEST(0, ROUND(v_old_val - v_line_inv_red, 2));
      v_new_avg      := ROUND(v_new_val / v_new_qty, 4);
    END IF;

    UPDATE public.product_variants
    SET stock_qty       = v_new_qty,
        moving_avg_cost = v_new_avg,
        cost_price      = ROUND(v_new_avg, 2),
        updated_at      = now()
    WHERE id = v_var.id;

    INSERT INTO _tmp_pret_lines VALUES (
      v_line_idx, v_var.id, v_rec.qty, v_rec.unit_cost, v_line_ret_val,
      v_line_inv_red, v_var.moving_avg_cost, v_new_avg, v_new_qty
    );

    v_return_total     := v_return_total + v_line_ret_val;
    v_inv_credit_total := v_inv_credit_total + v_line_inv_red;
  END LOOP;

  IF v_return_total <= 0 THEN
    RAISE EXCEPTION 'INVALID_TOTAL: إجمالي مردود المشتريات يجب أن يكون أكبر من صفر';
  END IF;

  v_debit_key := CASE p_refund_method
    WHEN 'cash' THEN 'CASH'
    WHEN 'bank' THEN 'BANK'
    ELSE 'AP_SUPPLIERS'
  END;

  v_je_lines := jsonb_build_array(
    jsonb_build_object(
      'system_key', v_debit_key,
      'debit', v_return_total,
      'credit', 0,
      'party_type', 'supplier',
      'party_id', p_supplier_id,
      'memo', 'مردود مشتريات — ' || v_sup.name || ' (' || v_ret_number || ')'
    ),
    jsonb_build_object(
      'system_key', 'INVENTORY',
      'debit', 0,
      'credit', v_inv_credit_total,
      'memo', 'تخفيض المخزون بمردود المشتريات (IAS 2) — ' || v_ret_number
    )
  );

  -- Book any variance between supplier credit and IAS 2 inventory reduction
  v_variance := ROUND(v_return_total - v_inv_credit_total, 2);
  IF v_variance > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'INVENTORY_ADJUSTMENT', 'debit', 0, 'credit', v_variance,
      'memo', 'فارق تكلفة مردود مشتريات (دائن)'
    ));
  ELSIF v_variance < 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'INVENTORY_ADJUSTMENT', 'debit', ABS(v_variance), 'credit', 0,
      'memo', 'فارق تكلفة مردود مشتريات (مدين)'
    ));
  END IF;

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    p_return_date,
    'purchase_return',
    'مردود مشتريات رقم ' || v_ret_number || ' — المورد: ' || v_sup.name,
    v_je_lines,
    'purchase_invoices',
    v_ret_id,
    CASE WHEN p_idempotency_key IS NOT NULL THEN 'JE:' || p_idempotency_key ELSE NULL END
  );

  INSERT INTO public.purchase_invoices (
    id, restaurant_id, invoice_number, invoice_type, supplier_id,
    invoice_date, status, payment_method,
    subtotal, freight_cost, discount_amount, total_amount, paid_amount, balance_due,
    original_invoice_id, journal_entry_id, idempotency_key, notes
  )
  VALUES (
    v_ret_id, p_restaurant_id, v_ret_number, 'purchase_return', p_supplier_id,
    p_return_date, 'posted', p_refund_method,
    v_return_total, 0, 0, v_return_total, v_return_total, 0,
    p_original_invoice_id, (v_je_res->>'journal_entry_id')::UUID, p_idempotency_key,
    COALESCE(btrim(p_reason), '')
  );

  INSERT INTO public.purchase_invoice_lines (
    restaurant_id, purchase_invoice_id, line_no, variant_id, qty,
    unit_cost, allocated_freight, effective_unit_cost, line_total,
    avg_cost_before, avg_cost_after
  )
  SELECT
    p_restaurant_id, v_ret_id, line_no, variant_id, qty,
    unit_cost, 0, unit_cost, line_total,
    avg_cost_before, avg_cost_after
  FROM _tmp_pret_lines
  ORDER BY line_no;

  INSERT INTO public.stock_movements (
    restaurant_id, variant_id, movement_type, qty_delta, balance_after,
    unit_cost, total_cost, avg_cost_after, ref_table, ref_id, note
  )
  SELECT
    p_restaurant_id, variant_id, 'PURCHASE_RETURN', -qty, balance_after,
    avg_cost_before, -inv_reduction, avg_cost_after,
    'purchase_invoices', v_ret_id,
    'مردود مشتريات ' || v_ret_number || ' — ' || v_sup.name
  FROM _tmp_pret_lines
  ORDER BY line_no;

  -- If credit return against an original credit invoice, reduce its balance_due
  IF p_original_invoice_id IS NOT NULL AND p_refund_method = 'credit' AND v_orig_inv.balance_due > 0 THEN
    v_apply_credit := LEAST(v_orig_inv.balance_due, v_return_total);
    UPDATE public.purchase_invoices
    SET paid_amount = paid_amount + v_apply_credit,
        balance_due = balance_due - v_apply_credit
    WHERE id = p_original_invoice_id;
  END IF;

  INSERT INTO public.audit_logs (
    restaurant_id, entity_table, entity_id, action, new_data, reason
  )
  VALUES (
    p_restaurant_id, 'purchase_invoices', v_ret_id, 'RETURN',
    jsonb_build_object(
      'return_number', v_ret_number,
      'supplier_id', p_supplier_id,
      'return_total', v_return_total,
      'inventory_reduction', v_inv_credit_total,
      'variance', v_variance
    ),
    COALESCE(NULLIF(btrim(p_reason), ''), 'ترحيل مردود مشتريات')
  );

  RETURN jsonb_build_object(
    'ok', true,
    'return_invoice_id', v_ret_id,
    'return_number', v_ret_number,
    'journal_entry_id', (v_je_res->>'journal_entry_id')::UUID,
    'entry_number', v_je_res->>'entry_number',
    'total_amount', v_return_total,
    'inventory_reduction', v_inv_credit_total,
    'variance', v_variance
  );
END;
$$;

-- ============================================================================
-- 8. RPC D: RECORD SUPPLIER PAYMENT (سند صرف / سداد ذمم موردين)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.record_supplier_payment(
  p_restaurant_id       UUID,
  p_supplier_id         UUID,
  p_payment_date        DATE,
  p_payment_method      TEXT,
  p_amount              NUMERIC,
  p_purchase_invoice_id UUID DEFAULT NULL,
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
  v_existing   RECORD;
  v_sup        RECORD;
  v_inv        RECORD;
  v_pay_id     UUID := gen_random_uuid();
  v_pay_number TEXT;
  v_amt        NUMERIC(14,2) := ROUND(COALESCE(p_amount, 0), 2);
  v_credit_key TEXT;
  v_je_res     JSONB;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تسجيل سندات سداد الموردين يتطلب صلاحية المالك أو المدير';
  END IF;

  IF p_payment_method NOT IN ('cash', 'bank') THEN
    RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: طريقة السداد يجب أن تكون cash أو bank';
  END IF;

  IF v_amt <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: مبلغ السداد يجب أن يكون أكبر من صفر';
  END IF;

  IF p_idempotency_key IS NOT NULL THEN
    SELECT id, payment_number, journal_entry_id, amount
    INTO v_existing
    FROM public.supplier_payments
    WHERE restaurant_id = p_restaurant_id
      AND idempotency_key = p_idempotency_key
    LIMIT 1;

    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'payment_id', v_existing.id,
        'payment_number', v_existing.payment_number,
        'journal_entry_id', v_existing.journal_entry_id,
        'amount', v_existing.amount
      );
    END IF;
  END IF;

  SELECT id, name INTO v_sup
  FROM public.suppliers
  WHERE id = p_supplier_id AND restaurant_id = p_restaurant_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'SUPPLIER_NOT_FOUND: المورد غير موجود في هذا المتجر';
  END IF;

  IF p_purchase_invoice_id IS NOT NULL THEN
    SELECT * INTO v_inv
    FROM public.purchase_invoices
    WHERE id = p_purchase_invoice_id
      AND restaurant_id = p_restaurant_id
      AND supplier_id = p_supplier_id
      AND invoice_type = 'purchase'
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'PURCHASE_INVOICE_NOT_FOUND: فاتورة الشراء غير موجودة لهذا المورد';
    END IF;

    IF v_amt > v_inv.balance_due THEN
      RAISE EXCEPTION 'OVERPAYMENT_NOT_ALLOWED: مبلغ السداد (%) يتجاوز المتبقي على الفاتورة (%)', v_amt, v_inv.balance_due;
    END IF;

    UPDATE public.purchase_invoices
    SET paid_amount = paid_amount + v_amt,
        balance_due = balance_due - v_amt
    WHERE id = p_purchase_invoice_id;
  END IF;

  PERFORM public.seed_default_coa(p_restaurant_id);
  v_pay_number := public.next_accounting_number(
    p_restaurant_id, 'SPAY', EXTRACT(YEAR FROM p_payment_date)::INTEGER
  );

  v_credit_key := CASE p_payment_method WHEN 'bank' THEN 'BANK' ELSE 'CASH' END;

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    p_payment_date,
    'payment',
    'سند سداد مورد رقم ' || v_pay_number || ' — ' || v_sup.name,
    jsonb_build_array(
      jsonb_build_object(
        'system_key', 'AP_SUPPLIERS', 'debit', v_amt, 'credit', 0,
        'party_type', 'supplier', 'party_id', p_supplier_id,
        'memo', 'سداد ذمة المورد — ' || v_sup.name
      ),
      jsonb_build_object(
        'system_key', v_credit_key, 'debit', 0, 'credit', v_amt,
        'party_type', 'supplier', 'party_id', p_supplier_id,
        'memo', 'صرف سداد مورد — ' || v_pay_number
      )
    ),
    'supplier_payments',
    v_pay_id,
    CASE WHEN p_idempotency_key IS NOT NULL THEN 'JE:' || p_idempotency_key ELSE NULL END
  );

  INSERT INTO public.supplier_payments (
    id, restaurant_id, payment_number, supplier_id, purchase_invoice_id,
    payment_date, payment_method, amount, journal_entry_id,
    idempotency_key, reference_no, notes
  )
  VALUES (
    v_pay_id, p_restaurant_id, v_pay_number, p_supplier_id, p_purchase_invoice_id,
    p_payment_date, p_payment_method, v_amt, (v_je_res->>'journal_entry_id')::UUID,
    p_idempotency_key, COALESCE(btrim(p_reference_no), ''), COALESCE(btrim(p_notes), '')
  );

  INSERT INTO public.audit_logs (
    restaurant_id, entity_table, entity_id, action, new_data, reason
  )
  VALUES (
    p_restaurant_id, 'supplier_payments', v_pay_id, 'INSERT',
    jsonb_build_object(
      'payment_number', v_pay_number,
      'supplier_id', p_supplier_id,
      'purchase_invoice_id', p_purchase_invoice_id,
      'amount', v_amt,
      'payment_method', p_payment_method
    ),
    'سداد ذمم مورد'
  );

  RETURN jsonb_build_object(
    'ok', true,
    'payment_id', v_pay_id,
    'payment_number', v_pay_number,
    'journal_entry_id', (v_je_res->>'journal_entry_id')::UUID,
    'entry_number', v_je_res->>'entry_number',
    'amount', v_amt,
    'invoice_balance_after', CASE WHEN p_purchase_invoice_id IS NOT NULL THEN v_inv.balance_due - v_amt ELSE NULL END
  );
END;
$$;

-- ============================================================================
-- 9. ROW LEVEL SECURITY & STRICT LEAST-PRIVILEGE GRANTS
-- ============================================================================

ALTER TABLE public.suppliers              ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchase_invoices      ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchase_invoice_lines ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.supplier_payments      ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS suppliers_staff_select ON public.suppliers;
CREATE POLICY suppliers_staff_select ON public.suppliers
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier']));

DROP POLICY IF EXISTS suppliers_manager_write ON public.suppliers;
CREATE POLICY suppliers_manager_write ON public.suppliers
  FOR ALL TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']))
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']));

DROP POLICY IF EXISTS purchase_invoices_staff_select ON public.purchase_invoices;
CREATE POLICY purchase_invoices_staff_select ON public.purchase_invoices
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier']));

DROP POLICY IF EXISTS purchase_lines_staff_select ON public.purchase_invoice_lines;
CREATE POLICY purchase_lines_staff_select ON public.purchase_invoice_lines
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier']));

DROP POLICY IF EXISTS supplier_payments_staff_select ON public.supplier_payments;
CREATE POLICY supplier_payments_staff_select ON public.supplier_payments
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier']));

-- Zero anon privileges on all purchasing & supplier tables
REVOKE ALL ON public.suppliers              FROM PUBLIC, anon;
REVOKE ALL ON public.purchase_invoices      FROM PUBLIC, anon;
REVOKE ALL ON public.purchase_invoice_lines FROM PUBLIC, anon;
REVOKE ALL ON public.supplier_payments      FROM PUBLIC, anon;

-- Authenticated privileges: direct writes ONLY on suppliers; ledger/invoices ONLY via RPCs
GRANT SELECT, INSERT, UPDATE, DELETE ON public.suppliers TO authenticated;

REVOKE ALL ON public.purchase_invoices      FROM authenticated;
REVOKE ALL ON public.purchase_invoice_lines FROM authenticated;
REVOKE ALL ON public.supplier_payments      FROM authenticated;

GRANT SELECT ON public.purchase_invoices      TO authenticated;
GRANT SELECT ON public.purchase_invoice_lines TO authenticated;
GRANT SELECT ON public.supplier_payments      TO authenticated;

-- Zero anon EXECUTE on all S05 RPCs
REVOKE ALL ON FUNCTION public.post_opening_balances(UUID, DATE, NUMERIC, NUMERIC, JSONB, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_opening_balances(UUID, DATE, NUMERIC, NUMERIC, JSONB, TEXT, TEXT) TO authenticated;

REVOKE ALL ON FUNCTION public.post_purchase_invoice(UUID, UUID, DATE, TEXT, JSONB, NUMERIC, NUMERIC, NUMERIC, TEXT, DATE, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_purchase_invoice(UUID, UUID, DATE, TEXT, JSONB, NUMERIC, NUMERIC, NUMERIC, TEXT, DATE, TEXT, TEXT) TO authenticated;

REVOKE ALL ON FUNCTION public.post_purchase_return(UUID, UUID, DATE, TEXT, JSONB, UUID, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_purchase_return(UUID, UUID, DATE, TEXT, JSONB, UUID, TEXT, TEXT) TO authenticated;

REVOKE ALL ON FUNCTION public.record_supplier_payment(UUID, UUID, DATE, TEXT, NUMERIC, UUID, TEXT, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_supplier_payment(UUID, UUID, DATE, TEXT, NUMERIC, UUID, TEXT, TEXT, TEXT) TO authenticated;

COMMIT;
