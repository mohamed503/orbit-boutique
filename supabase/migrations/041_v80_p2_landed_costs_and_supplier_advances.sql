-- ============================================================================
-- Migration 041: v8.0.0 Phase 2 (P2) — Post-Invoice Landed Costs (IAS 2.11),
-- Supplier Advances (1150), Cash vs. Trade Discounts (4300), & Mixed Payments
-- ============================================================================
-- Strictly Append-Only & 100% Idempotent (PostgreSQL 15 / Supabase).
-- Currency: LYD NUMERIC(15,3) | Zero Hardcoding via treasuries/payment_methods.
-- 100% backwards compatible with all v7.x RPC calls and regression suites.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- PART A: Stock Movements Type Expansion & Subledger Reversal Protection
-- ----------------------------------------------------------------------------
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
    EXECUTE format('ALTER TABLE public.stock_movements DROP CONSTRAINT IF EXISTS %I', v_con.conname);
  END LOOP;

  ALTER TABLE public.stock_movements
    ADD CONSTRAINT chk_stock_movements_type
    CHECK (movement_type IN (
      'OPENING_BALANCE', 'SALE', 'RETURN_RESTOCK', 'EXCHANGE_IN', 'EXCHANGE_OUT',
      'PURCHASE_IN', 'PURCHASE_RETURN', 'LANDED_COST_ADJ', 'NRV_WRITEDOWN',
      'ADJUSTMENT', 'WASTE', 'TRANSFER_IN', 'TRANSFER_OUT'
    ));

  -- Allow qty_delta = 0 exclusively for valuation-only movements (LANDED_COST_ADJ, NRV_WRITEDOWN)
  FOR v_con IN
    SELECT con.conname
    FROM pg_constraint con
    JOIN pg_class rel ON rel.oid = con.conrelid
    JOIN pg_namespace nsp ON nsp.oid = rel.relnamespace
    WHERE nsp.nspname = 'public'
      AND rel.relname = 'stock_movements'
      AND con.contype = 'c'
      AND pg_get_constraintdef(con.oid) LIKE '%qty_delta%'
  LOOP
    EXECUTE format('ALTER TABLE public.stock_movements DROP CONSTRAINT IF EXISTS %I', v_con.conname);
  END LOOP;

  ALTER TABLE public.stock_movements
    ADD CONSTRAINT chk_stock_movements_qty_delta
    CHECK (qty_delta <> 0 OR movement_type IN ('LANDED_COST_ADJ', 'NRV_WRITEDOWN'));
END $$;

-- Extend reverse_journal_entry to also protect supplier_advances & supplier_advance_applications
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
       'depreciation', 'ar_payment'
     )
     OR COALESCE(LOWER(v_orig.reference_table), '') IN (
       'orders', 'returns', 'courier_settlements',
       'purchase_invoices', 'purchase_landed_costs',
       'inventory_adjustments', 'supplier_payments',
       'supplier_advances', 'supplier_advance_applications',
       'treasury_transfers', 'customer_payments', 'fixed_assets'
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
-- PART B: Schema — Mixed Purchase Payments, Cash Discounts, Supplier Advances
--         & Post-Invoice Landed Costs (IAS 2.11)
-- ----------------------------------------------------------------------------

-- 1. Add cash_discount to supplier_payments (Cash/Early Settlement Discount -> CR 4300)
ALTER TABLE public.supplier_payments
  ADD COLUMN IF NOT EXISTS cash_discount NUMERIC(15,3) NOT NULL DEFAULT 0 CHECK (cash_discount >= 0);

-- 2. Normalized Split/Mixed Payment Lines on Purchase Invoices
CREATE TABLE IF NOT EXISTS public.purchase_invoice_payments (
  id                  UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id       UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  purchase_invoice_id UUID NOT NULL REFERENCES public.purchase_invoices(id) ON DELETE RESTRICT,
  line_no             SMALLINT NOT NULL CHECK (line_no >= 1),
  payment_method      TEXT NOT NULL,
  payment_method_id   UUID REFERENCES public.payment_methods(id) ON DELETE RESTRICT,
  treasury_id         UUID REFERENCES public.treasuries(id) ON DELETE RESTRICT,
  gl_account_id       UUID NOT NULL REFERENCES public.chart_of_accounts(id) ON DELETE RESTRICT,
  amount              NUMERIC(15,3) NOT NULL CHECK (amount > 0),
  reference_no        TEXT NOT NULL DEFAULT '',
  created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT uq_purchase_inv_payments_line UNIQUE (purchase_invoice_id, line_no)
);

CREATE INDEX IF NOT EXISTS idx_pip_restaurant_id ON public.purchase_invoice_payments(restaurant_id);
CREATE INDEX IF NOT EXISTS idx_pip_invoice_id    ON public.purchase_invoice_payments(purchase_invoice_id);
CREATE INDEX IF NOT EXISTS idx_pip_pm_id         ON public.purchase_invoice_payments(payment_method_id);
CREATE INDEX IF NOT EXISTS idx_pip_treasury_id   ON public.purchase_invoice_payments(treasury_id);
CREATE INDEX IF NOT EXISTS idx_pip_gl_account_id ON public.purchase_invoice_payments(gl_account_id);

CREATE OR REPLACE FUNCTION public.guard_purchase_invoice_payment_immutable()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  RAISE EXCEPTION 'IMMUTABLE_PURCHASE_PAYMENT: لا يمكن تعديل أو حذف تفاصيل سداد فاتورة شراء مرحّلة';
END;
$$;

DROP TRIGGER IF EXISTS trg_purchase_invoice_payments_immutable ON public.purchase_invoice_payments;
CREATE TRIGGER trg_purchase_invoice_payments_immutable
  BEFORE UPDATE OR DELETE ON public.purchase_invoice_payments
  FOR EACH ROW EXECUTE FUNCTION public.guard_purchase_invoice_payment_immutable();

-- 3. Supplier Advances Subledger (GL 1150 SUPPLIER_ADVANCES)
CREATE TABLE IF NOT EXISTS public.supplier_advances (
  id                UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id     UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  advance_number    TEXT NOT NULL,
  supplier_id       UUID NOT NULL REFERENCES public.suppliers(id) ON DELETE RESTRICT,
  advance_date      DATE NOT NULL,
  payment_method    TEXT NOT NULL,
  payment_method_id UUID REFERENCES public.payment_methods(id) ON DELETE RESTRICT,
  treasury_id       UUID REFERENCES public.treasuries(id) ON DELETE RESTRICT,
  gl_account_id     UUID NOT NULL REFERENCES public.chart_of_accounts(id) ON DELETE RESTRICT,
  amount            NUMERIC(15,3) NOT NULL CHECK (amount > 0),
  applied_amount    NUMERIC(15,3) NOT NULL DEFAULT 0 CHECK (applied_amount >= 0),
  remaining_amount  NUMERIC(15,3) NOT NULL CHECK (remaining_amount >= 0),
  status            TEXT NOT NULL DEFAULT 'open'
                    CHECK (status IN ('open', 'partially_applied', 'applied', 'refunded')),
  journal_entry_id  UUID NOT NULL REFERENCES public.journal_entries(id) ON DELETE RESTRICT,
  idempotency_key   TEXT,
  reference_no      TEXT NOT NULL DEFAULT '',
  notes             TEXT NOT NULL DEFAULT '',
  created_by        UUID DEFAULT auth.uid(),
  created_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT uq_supplier_advances_number UNIQUE (restaurant_id, advance_number),
  CONSTRAINT chk_supplier_advances_balance CHECK (applied_amount + remaining_amount = amount)
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_supplier_advances_idem
  ON public.supplier_advances(restaurant_id, idempotency_key)
  WHERE idempotency_key IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_sadv_restaurant_id  ON public.supplier_advances(restaurant_id);
CREATE INDEX IF NOT EXISTS idx_sadv_supplier_id    ON public.supplier_advances(restaurant_id, supplier_id, status);
CREATE INDEX IF NOT EXISTS idx_sadv_pm_id          ON public.supplier_advances(payment_method_id);
CREATE INDEX IF NOT EXISTS idx_sadv_treasury_id    ON public.supplier_advances(treasury_id);
CREATE INDEX IF NOT EXISTS idx_sadv_gl_account_id  ON public.supplier_advances(gl_account_id);
CREATE INDEX IF NOT EXISTS idx_sadv_je_id          ON public.supplier_advances(journal_entry_id);

CREATE OR REPLACE FUNCTION public.guard_supplier_advance_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'IMMUTABLE_SUPPLIER_ADVANCE: لا يمكن حذف دفعة مقدمة لمورد مرحّلة (%)', OLD.advance_number;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    IF NEW.restaurant_id       IS DISTINCT FROM OLD.restaurant_id
       OR NEW.advance_number   IS DISTINCT FROM OLD.advance_number
       OR NEW.supplier_id      IS DISTINCT FROM OLD.supplier_id
       OR NEW.advance_date     IS DISTINCT FROM OLD.advance_date
       OR NEW.payment_method   IS DISTINCT FROM OLD.payment_method
       OR NEW.amount           IS DISTINCT FROM OLD.amount
       OR NEW.journal_entry_id IS DISTINCT FROM OLD.journal_entry_id
    THEN
      RAISE EXCEPTION 'IMMUTABLE_SUPPLIER_ADVANCE: لا يمكن تعديل البيانات المالية الأساسية لدفعة المورد المقدمة (%)', OLD.advance_number;
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_supplier_advances_guard ON public.supplier_advances;
CREATE TRIGGER trg_supplier_advances_guard
  BEFORE UPDATE OR DELETE ON public.supplier_advances
  FOR EACH ROW EXECUTE FUNCTION public.guard_supplier_advance_mutation();

-- 4. Supplier Advance Applications (Settlement of 1150 against 2110 AP)
CREATE TABLE IF NOT EXISTS public.supplier_advance_applications (
  id                  UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id       UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  application_number  TEXT NOT NULL,
  supplier_advance_id UUID NOT NULL REFERENCES public.supplier_advances(id) ON DELETE RESTRICT,
  supplier_id         UUID NOT NULL REFERENCES public.suppliers(id) ON DELETE RESTRICT,
  purchase_invoice_id UUID NOT NULL REFERENCES public.purchase_invoices(id) ON DELETE RESTRICT,
  application_date    DATE NOT NULL,
  amount              NUMERIC(15,3) NOT NULL CHECK (amount > 0),
  journal_entry_id    UUID NOT NULL REFERENCES public.journal_entries(id) ON DELETE RESTRICT,
  idempotency_key     TEXT,
  notes               TEXT NOT NULL DEFAULT '',
  created_by          UUID DEFAULT auth.uid(),
  created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT uq_supplier_adv_app_number UNIQUE (restaurant_id, application_number)
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_supplier_adv_app_idem
  ON public.supplier_advance_applications(restaurant_id, idempotency_key)
  WHERE idempotency_key IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_sapp_restaurant_id ON public.supplier_advance_applications(restaurant_id);
CREATE INDEX IF NOT EXISTS idx_sapp_advance_id    ON public.supplier_advance_applications(supplier_advance_id);
CREATE INDEX IF NOT EXISTS idx_sapp_supplier_id   ON public.supplier_advance_applications(supplier_id);
CREATE INDEX IF NOT EXISTS idx_sapp_invoice_id    ON public.supplier_advance_applications(purchase_invoice_id);
CREATE INDEX IF NOT EXISTS idx_sapp_je_id         ON public.supplier_advance_applications(journal_entry_id);

CREATE OR REPLACE FUNCTION public.guard_supplier_advance_app_immutable()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  RAISE EXCEPTION 'IMMUTABLE_SUPPLIER_ADVANCE_APP: لا يمكن تعديل أو حذف تسوية دفعة مقدمة مرحّلة (%)', OLD.application_number;
END;
$$;

DROP TRIGGER IF EXISTS trg_supplier_adv_app_immutable ON public.supplier_advance_applications;
CREATE TRIGGER trg_supplier_adv_app_immutable
  BEFORE UPDATE OR DELETE ON public.supplier_advance_applications
  FOR EACH ROW EXECUTE FUNCTION public.guard_supplier_advance_app_immutable();

-- 5. Post-Invoice Landed Costs (IAS 2.11 / IAS 2.34)
CREATE TABLE IF NOT EXISTS public.purchase_landed_costs (
  id                   UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id        UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  landed_cost_number   TEXT NOT NULL,
  purchase_invoice_id  UUID NOT NULL REFERENCES public.purchase_invoices(id) ON DELETE RESTRICT,
  cost_date            DATE NOT NULL,
  cost_category        TEXT NOT NULL DEFAULT 'freight'
                       CHECK (cost_category IN ('freight', 'customs', 'insurance', 'handling', 'clearance', 'other')),
  allocation_method    TEXT NOT NULL DEFAULT 'value'
                       CHECK (allocation_method IN ('value', 'quantity')),
  vendor_supplier_id   UUID REFERENCES public.suppliers(id) ON DELETE RESTRICT,
  payment_method       TEXT NOT NULL,
  payment_method_id    UUID REFERENCES public.payment_methods(id) ON DELETE RESTRICT,
  treasury_id          UUID REFERENCES public.treasuries(id) ON DELETE RESTRICT,
  gl_credit_account_id UUID NOT NULL REFERENCES public.chart_of_accounts(id) ON DELETE RESTRICT,
  total_cost           NUMERIC(15,3) NOT NULL CHECK (total_cost > 0),
  capitalized_total    NUMERIC(15,3) NOT NULL DEFAULT 0 CHECK (capitalized_total >= 0),
  cogs_expensed_total  NUMERIC(15,3) NOT NULL DEFAULT 0 CHECK (cogs_expensed_total >= 0),
  paid_amount          NUMERIC(15,3) NOT NULL DEFAULT 0 CHECK (paid_amount >= 0),
  balance_due          NUMERIC(15,3) NOT NULL DEFAULT 0 CHECK (balance_due >= 0),
  journal_entry_id     UUID NOT NULL REFERENCES public.journal_entries(id) ON DELETE RESTRICT,
  idempotency_key      TEXT,
  reference_no         TEXT NOT NULL DEFAULT '',
  notes                TEXT NOT NULL DEFAULT '',
  created_by           UUID DEFAULT auth.uid(),
  created_at           TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT uq_purchase_landed_costs_number UNIQUE (restaurant_id, landed_cost_number),
  CONSTRAINT chk_landed_cost_split_exact CHECK (capitalized_total + cogs_expensed_total = total_cost),
  CONSTRAINT chk_landed_cost_pay_exact   CHECK (paid_amount + balance_due = total_cost)
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_purchase_landed_costs_idem
  ON public.purchase_landed_costs(restaurant_id, idempotency_key)
  WHERE idempotency_key IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_plc_restaurant_id  ON public.purchase_landed_costs(restaurant_id);
CREATE INDEX IF NOT EXISTS idx_plc_invoice_id     ON public.purchase_landed_costs(purchase_invoice_id);
CREATE INDEX IF NOT EXISTS idx_plc_vendor_id      ON public.purchase_landed_costs(vendor_supplier_id);
CREATE INDEX IF NOT EXISTS idx_plc_pm_id          ON public.purchase_landed_costs(payment_method_id);
CREATE INDEX IF NOT EXISTS idx_plc_treasury_id    ON public.purchase_landed_costs(treasury_id);
CREATE INDEX IF NOT EXISTS idx_plc_gl_credit_id   ON public.purchase_landed_costs(gl_credit_account_id);
CREATE INDEX IF NOT EXISTS idx_plc_je_id          ON public.purchase_landed_costs(journal_entry_id);

CREATE TABLE IF NOT EXISTS public.purchase_landed_cost_lines (
  id                       UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id            UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  landed_cost_id           UUID NOT NULL REFERENCES public.purchase_landed_costs(id) ON DELETE RESTRICT,
  purchase_invoice_line_id UUID NOT NULL REFERENCES public.purchase_invoice_lines(id) ON DELETE RESTRICT,
  variant_id               UUID NOT NULL REFERENCES public.product_variants(id) ON DELETE RESTRICT,
  purchased_qty            INTEGER NOT NULL CHECK (purchased_qty > 0),
  on_hand_qty_before       INTEGER NOT NULL CHECK (on_hand_qty_before >= 0),
  remaining_batch_qty      INTEGER NOT NULL CHECK (remaining_batch_qty >= 0),
  sold_batch_qty           INTEGER NOT NULL CHECK (sold_batch_qty >= 0),
  allocated_amount         NUMERIC(15,3) NOT NULL CHECK (allocated_amount >= 0),
  capitalized_amount       NUMERIC(15,3) NOT NULL CHECK (capitalized_amount >= 0),
  cogs_expensed_amount     NUMERIC(15,3) NOT NULL CHECK (cogs_expensed_amount >= 0),
  avg_cost_before          NUMERIC(12,4) NOT NULL DEFAULT 0 CHECK (avg_cost_before >= 0),
  avg_cost_after           NUMERIC(12,4) NOT NULL DEFAULT 0 CHECK (avg_cost_after >= 0),
  created_at               TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT chk_plcl_qty_exact CHECK (remaining_batch_qty + sold_batch_qty = purchased_qty),
  CONSTRAINT chk_plcl_amt_exact CHECK (capitalized_amount + cogs_expensed_amount = allocated_amount)
);

CREATE INDEX IF NOT EXISTS idx_plcl_restaurant_id  ON public.purchase_landed_cost_lines(restaurant_id);
CREATE INDEX IF NOT EXISTS idx_plcl_landed_cost_id ON public.purchase_landed_cost_lines(landed_cost_id);
CREATE INDEX IF NOT EXISTS idx_plcl_inv_line_id    ON public.purchase_landed_cost_lines(purchase_invoice_line_id);
CREATE INDEX IF NOT EXISTS idx_plcl_variant_id     ON public.purchase_landed_cost_lines(variant_id);

CREATE OR REPLACE FUNCTION public.guard_landed_cost_immutable()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF TG_TABLE_NAME = 'purchase_landed_costs' AND TG_OP = 'UPDATE' THEN
    -- Allow ONLY AP settlement updates (paid_amount / balance_due) on credit landed costs
    IF NEW.restaurant_id            IS DISTINCT FROM OLD.restaurant_id
       OR NEW.landed_cost_number    IS DISTINCT FROM OLD.landed_cost_number
       OR NEW.purchase_invoice_id   IS DISTINCT FROM OLD.purchase_invoice_id
       OR NEW.cost_date             IS DISTINCT FROM OLD.cost_date
       OR NEW.total_cost            IS DISTINCT FROM OLD.total_cost
       OR NEW.capitalized_total     IS DISTINCT FROM OLD.capitalized_total
       OR NEW.cogs_expensed_total   IS DISTINCT FROM OLD.cogs_expensed_total
       OR NEW.journal_entry_id      IS DISTINCT FROM OLD.journal_entry_id
    THEN
      RAISE EXCEPTION 'IMMUTABLE_LANDED_COST: لا يمكن تعديل تكلفة إنزال مرحّلة (%)', OLD.landed_cost_number;
    END IF;
    RETURN NEW;
  END IF;

  RAISE EXCEPTION 'IMMUTABLE_LANDED_COST: لا يمكن تعديل أو حذف سجلات تكاليف الشحن والإنزال المرحّلة';
END;
$$;

DROP TRIGGER IF EXISTS trg_purchase_landed_costs_immutable ON public.purchase_landed_costs;
CREATE TRIGGER trg_purchase_landed_costs_immutable
  BEFORE UPDATE OR DELETE ON public.purchase_landed_costs
  FOR EACH ROW EXECUTE FUNCTION public.guard_landed_cost_immutable();

DROP TRIGGER IF EXISTS trg_purchase_landed_cost_lines_immutable ON public.purchase_landed_cost_lines;
CREATE TRIGGER trg_purchase_landed_cost_lines_immutable
  BEFORE UPDATE OR DELETE ON public.purchase_landed_cost_lines
  FOR EACH ROW EXECUTE FUNCTION public.guard_landed_cost_immutable();

-- RLS on all new P2 tables (Owner/Manager SELECT only; writes exclusively via SECURITY DEFINER RPCs)
ALTER TABLE public.purchase_invoice_payments     ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.supplier_advances             ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.supplier_advance_applications ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchase_landed_costs         ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchase_landed_cost_lines    ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS pip_mgr_select ON public.purchase_invoice_payments;
CREATE POLICY pip_mgr_select ON public.purchase_invoice_payments
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']));

DROP POLICY IF EXISTS sadv_mgr_select ON public.supplier_advances;
CREATE POLICY sadv_mgr_select ON public.supplier_advances
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']));

DROP POLICY IF EXISTS sapp_mgr_select ON public.supplier_advance_applications;
CREATE POLICY sapp_mgr_select ON public.supplier_advance_applications
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']));

DROP POLICY IF EXISTS plc_mgr_select ON public.purchase_landed_costs;
CREATE POLICY plc_mgr_select ON public.purchase_landed_costs
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']));

DROP POLICY IF EXISTS plcl_mgr_select ON public.purchase_landed_cost_lines;
CREATE POLICY plcl_mgr_select ON public.purchase_landed_cost_lines
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']));

-- ----------------------------------------------------------------------------
-- PART C: Internal Zero-Hardcoding Payment Channel Resolver
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._resolve_purchase_payment_channel(
  p_restaurant_id     UUID,
  p_payment_method    TEXT DEFAULT NULL,
  p_payment_method_id UUID DEFAULT NULL,
  p_treasury_id       UUID DEFAULT NULL
)
RETURNS TABLE (
  resolved_code     TEXT,
  method_type       TEXT,
  payment_method_id UUID,
  treasury_id       UUID,
  gl_account_id     UUID
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_code  TEXT := LOWER(btrim(COALESCE(p_payment_method, '')));
  v_pm    RECORD;
  v_tr    RECORD;
  v_gl_id UUID;
BEGIN
  -- 1. Explicit treasury_id takes precedence when specified
  IF p_treasury_id IS NOT NULL THEN
    SELECT t.id, t.code, t.treasury_type, t.gl_account_id
    INTO v_tr
    FROM public.treasuries t
    JOIN public.chart_of_accounts a ON a.id = t.gl_account_id
    WHERE t.id = p_treasury_id
      AND t.restaurant_id = p_restaurant_id
      AND t.is_active = true
      AND a.is_active = true
      AND NOT a.is_group;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'INVALID_TREASURY: الخزينة أو الحساب البنكي المحدد غير موجود أو غير نشط';
    END IF;

    IF p_payment_method_id IS NOT NULL THEN
      SELECT id, code, pm.method_type INTO v_pm
      FROM public.payment_methods pm
      WHERE pm.id = p_payment_method_id AND pm.restaurant_id = p_restaurant_id AND pm.is_active = true;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: وسيلة الدفع المحددة غير صالحة أو غير نشطة';
      END IF;
      RETURN QUERY SELECT v_pm.code, v_pm.method_type, v_pm.id, v_tr.id, v_tr.gl_account_id;
      RETURN;
    END IF;

    RETURN QUERY SELECT
      COALESCE(NULLIF(v_code, ''), LOWER(v_tr.code)),
      CASE v_tr.treasury_type WHEN 'main_cash' THEN 'cash' WHEN 'cash_drawer' THEN 'cash' ELSE v_tr.treasury_type END,
      NULL::UUID,
      v_tr.id,
      v_tr.gl_account_id;
    RETURN;
  END IF;

  -- 2. Explicit payment_method_id
  IF p_payment_method_id IS NOT NULL THEN
    SELECT pm.id, pm.code, pm.method_type, pm.treasury_id
    INTO v_pm
    FROM public.payment_methods pm
    WHERE pm.id = p_payment_method_id
      AND pm.restaurant_id = p_restaurant_id
      AND pm.is_active = true;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: وسيلة الدفع المحددة غير صالحة أو غير نشطة';
    END IF;

    IF v_pm.method_type = 'credit' THEN
      SELECT id INTO v_gl_id
      FROM public.chart_of_accounts
      WHERE restaurant_id = p_restaurant_id AND system_key = 'AP_SUPPLIERS' AND is_active = true
      LIMIT 1;
      RETURN QUERY SELECT v_pm.code, 'credit'::TEXT, v_pm.id, NULL::UUID, v_gl_id;
      RETURN;
    END IF;

    SELECT t.id, t.gl_account_id INTO v_tr
    FROM public.treasuries t
    WHERE t.id = v_pm.treasury_id AND t.restaurant_id = p_restaurant_id AND t.is_active = true;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'INVALID_TREASURY: وسيلة الدفع (%) غير مرتبطة بخزينة نشطة', v_pm.code;
    END IF;

    RETURN QUERY SELECT v_pm.code, v_pm.method_type, v_pm.id, v_tr.id, v_tr.gl_account_id;
    RETURN;
  END IF;

  -- 3. Resolve by payment_method code (Dynamic payment_methods first, with 100% legacy fallback)
  IF v_code = '' THEN
    RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: يجب تحديد وسيلة الدفع';
  END IF;

  IF v_code = 'credit' THEN
    SELECT pm.id INTO v_pm
    FROM public.payment_methods pm
    WHERE pm.restaurant_id = p_restaurant_id AND pm.code = 'credit' AND pm.is_active = true
    LIMIT 1;

    SELECT id INTO v_gl_id
    FROM public.chart_of_accounts
    WHERE restaurant_id = p_restaurant_id AND system_key = 'AP_SUPPLIERS' AND is_active = true
    LIMIT 1;

    RETURN QUERY SELECT 'credit'::TEXT, 'credit'::TEXT, v_pm.id, NULL::UUID, v_gl_id;
    RETURN;
  END IF;

  -- Legacy 'cash' in purchase/supplier operations maps to 'main_cash' (GL 1110) for 100% v7.x compatibility
  IF v_code = 'cash' THEN
    SELECT pm.id, pm.code, pm.method_type, t.id AS tid, t.gl_account_id
    INTO v_pm
    FROM public.payment_methods pm
    JOIN public.treasuries t ON t.id = pm.treasury_id AND t.is_active = true
    WHERE pm.restaurant_id = p_restaurant_id
      AND pm.code = 'main_cash'
      AND pm.is_active = true
    LIMIT 1;

    IF FOUND THEN
      RETURN QUERY SELECT 'cash'::TEXT, 'cash'::TEXT, v_pm.id, v_pm.tid, v_pm.gl_account_id;
      RETURN;
    END IF;

    SELECT id INTO v_gl_id
    FROM public.chart_of_accounts
    WHERE restaurant_id = p_restaurant_id AND system_key = 'CASH' AND is_active = true
    LIMIT 1;

    IF v_gl_id IS NULL THEN
      RAISE EXCEPTION 'ACCOUNT_NOT_FOUND: حساب الصندوق الرئيسي (1110) غير موجود';
    END IF;
    RETURN QUERY SELECT 'cash'::TEXT, 'cash'::TEXT, NULL::UUID, NULL::UUID, v_gl_id;
    RETURN;
  END IF;

  IF v_code = 'bank' THEN
    SELECT pm.id, pm.code, pm.method_type, t.id AS tid, t.gl_account_id
    INTO v_pm
    FROM public.payment_methods pm
    JOIN public.treasuries t ON t.id = pm.treasury_id AND t.is_active = true
    WHERE pm.restaurant_id = p_restaurant_id
      AND pm.code = 'bank'
      AND pm.is_active = true
    LIMIT 1;

    IF FOUND THEN
      RETURN QUERY SELECT 'bank'::TEXT, 'bank'::TEXT, v_pm.id, v_pm.tid, v_pm.gl_account_id;
      RETURN;
    END IF;

    SELECT id INTO v_gl_id
    FROM public.chart_of_accounts
    WHERE restaurant_id = p_restaurant_id AND system_key = 'BANK' AND is_active = true
    LIMIT 1;

    IF v_gl_id IS NULL THEN
      RAISE EXCEPTION 'ACCOUNT_NOT_FOUND: حساب المصرف (1120) غير موجود';
    END IF;
    RETURN QUERY SELECT 'bank'::TEXT, 'bank'::TEXT, NULL::UUID, NULL::UUID, v_gl_id;
    RETURN;
  END IF;

  -- Dynamic payment method lookup (e.g. 'main_cash', 'mobicash', 'yusrpay', 'tadawul', etc.)
  SELECT pm.id, pm.code, pm.method_type, t.id AS tid, t.gl_account_id
  INTO v_pm
  FROM public.payment_methods pm
  LEFT JOIN public.treasuries t ON t.id = pm.treasury_id AND t.is_active = true
  WHERE pm.restaurant_id = p_restaurant_id
    AND pm.code = v_code
    AND pm.is_active = true
  LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: وسيلة الدفع (%) غير معرفة أو غير نشطة في إعدادات المتجر', p_payment_method;
  END IF;

  IF v_pm.method_type = 'credit' THEN
    SELECT id INTO v_gl_id
    FROM public.chart_of_accounts
    WHERE restaurant_id = p_restaurant_id AND system_key = 'AP_SUPPLIERS' AND is_active = true
    LIMIT 1;
    RETURN QUERY SELECT v_pm.code, 'credit'::TEXT, v_pm.id, NULL::UUID, v_gl_id;
    RETURN;
  END IF;

  IF v_pm.tid IS NULL OR v_pm.gl_account_id IS NULL THEN
    RAISE EXCEPTION 'INVALID_TREASURY: وسيلة الدفع (%) غير مرتبطة بخزينة نشطة', v_pm.code;
  END IF;

  RETURN QUERY SELECT v_pm.code, v_pm.method_type, v_pm.id, v_pm.tid, v_pm.gl_account_id;
END;
$$;

REVOKE ALL ON FUNCTION public._resolve_purchase_payment_channel(UUID, TEXT, UUID, UUID) FROM PUBLIC, anon, authenticated;

-- ----------------------------------------------------------------------------
-- PART D: Upgrade post_purchase_invoice (Dynamic Treasuries, Mixed Payments,
--         Trade Discount IAS 2.11, Optional Auto-Apply Supplier Advances)
-- ----------------------------------------------------------------------------
-- Drop legacy 14-arg signature to prevent PostgREST PGRST203 overload ambiguity
DROP FUNCTION IF EXISTS public.post_purchase_invoice(
  UUID, UUID, DATE, TEXT, JSONB, NUMERIC, NUMERIC, NUMERIC, TEXT, DATE, TEXT, TEXT, TEXT, NUMERIC
);

CREATE OR REPLACE FUNCTION public.post_purchase_invoice(
  p_restaurant_id        UUID,
  p_supplier_id          UUID,
  p_invoice_date         DATE,
  p_payment_method       TEXT,
  p_lines                JSONB,
  p_freight_cost         NUMERIC DEFAULT 0,
  p_discount_amount      NUMERIC DEFAULT 0,
  p_paid_now             NUMERIC DEFAULT 0,
  p_supplier_invoice_no  TEXT DEFAULT '',
  p_due_date             DATE DEFAULT NULL,
  p_notes                TEXT DEFAULT '',
  p_idempotency_key      TEXT DEFAULT NULL,
  p_currency_code        TEXT DEFAULT 'LYD',
  p_exchange_rate        NUMERIC DEFAULT 1,
  p_payment_method_id    UUID DEFAULT NULL,
  p_treasury_id          UUID DEFAULT NULL,
  p_payment_splits       JSONB DEFAULT NULL,
  p_apply_advance_amount NUMERIC DEFAULT 0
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
  v_apply_adv_req   NUMERIC(15,3) := ROUND(COALESCE(p_apply_advance_amount, 0), 3);
  v_applied_adv_tot NUMERIC(15,3) := 0;
  v_adv_need        NUMERIC(15,3) := 0;
  v_adv_take        NUMERIC(15,3) := 0;
  v_adv_rec         RECORD;
  v_app_num         TEXT;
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
  v_chan            RECORD;
  v_split           JSONB;
  v_split_idx       INTEGER := 0;
  v_split_amt       NUMERIC(15,3);
  v_split_paid_sum  NUMERIC(15,3) := 0;
  v_split_credit    NUMERIC(15,3) := 0;
  v_hdr_pm          TEXT := LOWER(btrim(COALESCE(p_payment_method, '')));
  v_hdr_pm_id       UUID := NULL;
  v_hdr_treasury_id UUID := NULL;
  v_has_splits      BOOLEAN := (p_payment_splits IS NOT NULL AND jsonb_typeof(p_payment_splits) = 'array' AND jsonb_array_length(p_payment_splits) > 0);
  v_pip_rows        JSONB := '[]'::jsonb;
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

  IF v_foreign_freight < 0 OR v_foreign_disc < 0 OR COALESCE(p_paid_now, 0) < 0 OR v_apply_adv_req < 0 THEN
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

  -- Ensure COA seeded before resolving payment channels
  PERFORM public.seed_default_coa(p_restaurant_id);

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
    RAISE EXCEPTION 'INVALID_DISCOUNT: الخصم التجاري (%) أكبر من إجمالي الأصناف (%)', v_foreign_disc, v_foreign_sub;
  END IF;

  -- IAS 2.11: Trade discount is deducted before capitalizing inventory; freight is added
  v_foreign_total := ROUND(v_foreign_sub - v_foreign_disc + v_foreign_freight, 3);
  v_freight       := ROUND(v_foreign_freight * v_fx_rate, 3);
  v_discount      := ROUND(v_foreign_disc * v_fx_rate, 3);
  v_total_amount  := ROUND(v_subtotal - v_discount + v_freight, 3);

  IF v_total_amount <= 0 THEN
    RAISE EXCEPTION 'INVALID_TOTAL: صافي فاتورة الشراء يجب أن يكون أكبر من صفر';
  END IF;

  v_inv_number := public.next_accounting_number(
    p_restaurant_id, 'PUR', EXTRACT(YEAR FROM p_invoice_date)::INTEGER
  );

  -- Build balanced double-entry journal lines (IAS 2: DR Inventory = net capitalized cost in LYD)
  v_je_lines := jsonb_build_array(jsonb_build_object(
    'system_key', 'INVENTORY',
    'debit', v_total_amount,
    'credit', 0,
    'memo', 'إدخال مشتريات للمخزون (IAS 2) — ' || v_inv_number || v_fx_note
  ));

  -- Optional automatic FIFO application of open Supplier Advances (GL 1150)
  IF v_apply_adv_req > 0 THEN
    IF v_apply_adv_req > v_total_amount THEN
      RAISE EXCEPTION 'OVERPAYMENT_NOT_ALLOWED: مبلغ تسوية الدفعة المقدمة (%) يتجاوز إجمالي الفاتورة (%)', v_apply_adv_req, v_total_amount;
    END IF;
    v_adv_need := v_apply_adv_req;
    FOR v_adv_rec IN
      SELECT id, remaining_amount
      FROM public.supplier_advances
      WHERE restaurant_id = p_restaurant_id
        AND supplier_id = p_supplier_id
        AND status IN ('open', 'partially_applied')
        AND remaining_amount > 0
      ORDER BY advance_date ASC, created_at ASC, id ASC
      FOR UPDATE
    LOOP
      EXIT WHEN v_adv_need <= 0;
      v_adv_take := LEAST(v_adv_rec.remaining_amount, v_adv_need);
      v_applied_adv_tot := ROUND(v_applied_adv_tot + v_adv_take, 3);
      v_adv_need := ROUND(v_adv_need - v_adv_take, 3);
    END LOOP;

    IF v_applied_adv_tot < v_apply_adv_req THEN
      RAISE EXCEPTION 'INSUFFICIENT_SUPPLIER_ADVANCE: رصيد الدفعات المقدمة المتاح للمورد (%) أقل من المطلوب (%)', v_applied_adv_tot, v_apply_adv_req;
    END IF;

    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'SUPPLIER_ADVANCES',
      'debit', 0,
      'credit', v_applied_adv_tot,
      'party_type', 'supplier',
      'party_id', p_supplier_id,
      'memo', 'تسوية دفعة مقدمة للمورد (1150) — ' || v_sup.name || ' — ' || v_inv_number
    ));
  END IF;

  -- Payment resolution: Mixed splits OR single dynamic/legacy payment method
  IF v_has_splits THEN
    v_hdr_pm := 'mixed';
    FOR v_split IN SELECT value FROM jsonb_array_elements(p_payment_splits)
    LOOP
      v_split_idx := v_split_idx + 1;
      v_split_amt := ROUND(COALESCE((v_split->>'amount')::NUMERIC, 0), 3);
      IF v_split_amt <= 0 THEN
        RAISE EXCEPTION 'INVALID_SPLIT_AMOUNT: مبلغ سطر الدفع رقم % يجب أن يكون أكبر من صفر', v_split_idx;
      END IF;

      SELECT * INTO v_chan
      FROM public._resolve_purchase_payment_channel(
        p_restaurant_id,
        NULLIF(v_split->>'payment_method', ''),
        CASE WHEN NULLIF(v_split->>'payment_method_id', '') IS NOT NULL THEN (v_split->>'payment_method_id')::UUID ELSE NULL END,
        CASE WHEN NULLIF(v_split->>'treasury_id', '') IS NOT NULL THEN (v_split->>'treasury_id')::UUID ELSE NULL END
      );

      IF v_chan.method_type = 'credit' THEN
        v_split_credit := ROUND(v_split_credit + v_split_amt, 3);
      ELSE
        v_split_paid_sum := ROUND(v_split_paid_sum + v_split_amt, 3);
        v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
          'account_id', v_chan.gl_account_id,
          'debit', 0,
          'credit', v_split_amt,
          'party_type', 'supplier',
          'party_id', p_supplier_id,
          'memo', 'سداد مشتريات (' || v_chan.resolved_code || ') — ' || v_sup.name || v_fx_note
        ));
        v_pip_rows := v_pip_rows || jsonb_build_array(jsonb_build_object(
          'line_no', jsonb_array_length(v_pip_rows) + 1,
          'payment_method', v_chan.resolved_code,
          'payment_method_id', v_chan.payment_method_id,
          'treasury_id', v_chan.treasury_id,
          'gl_account_id', v_chan.gl_account_id,
          'amount', v_split_amt,
          'reference_no', COALESCE(btrim(v_split->>'reference_no'), '')
        ));
      END IF;
    END LOOP;

    v_paid_amount := ROUND(v_split_paid_sum + v_applied_adv_tot, 3);
    IF v_paid_amount > v_total_amount THEN
      RAISE EXCEPTION 'OVERPAYMENT_NOT_ALLOWED: مجموع الدفعات (%) يتجاوز إجمالي الفاتورة (%)', v_paid_amount, v_total_amount;
    END IF;
    v_balance_due := ROUND(v_total_amount - v_paid_amount, 3);
    IF v_split_credit > 0 AND v_split_credit <> v_balance_due THEN
      RAISE EXCEPTION 'SPLIT_MISMATCH: مجموع الدفعات + الآجل لا يطابق إجمالي الفاتورة (%)', v_total_amount;
    END IF;

    IF v_balance_due > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
        'system_key', 'AP_SUPPLIERS',
        'debit', 0,
        'credit', v_balance_due,
        'party_type', 'supplier',
        'party_id', p_supplier_id,
        'memo', 'استحقاق ذمة مورد — ' || v_sup.name || v_fx_note
      ));
    END IF;
  ELSE
    SELECT * INTO v_chan
    FROM public._resolve_purchase_payment_channel(
      p_restaurant_id,
      p_payment_method,
      p_payment_method_id,
      p_treasury_id
    );

    v_hdr_pm          := v_chan.resolved_code;
    v_hdr_pm_id       := v_chan.payment_method_id;
    v_hdr_treasury_id := v_chan.treasury_id;

    IF v_chan.method_type <> 'credit' THEN
      -- Immediate full settlement via resolved dynamic treasury (minus any applied advance)
      v_paid_amount := v_total_amount;
      v_balance_due := 0;
      IF ROUND(v_total_amount - v_applied_adv_tot, 3) > 0 THEN
        v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
          'account_id', v_chan.gl_account_id,
          'debit', 0,
          'credit', ROUND(v_total_amount - v_applied_adv_tot, 3),
          'party_type', 'supplier',
          'party_id', p_supplier_id,
          'memo', 'سداد فاتورة شراء (' || v_chan.resolved_code || ') — ' || v_sup.name || v_fx_note
        ));
        v_pip_rows := jsonb_build_array(jsonb_build_object(
          'line_no', 1,
          'payment_method', v_chan.resolved_code,
          'payment_method_id', v_chan.payment_method_id,
          'treasury_id', v_chan.treasury_id,
          'gl_account_id', v_chan.gl_account_id,
          'amount', ROUND(v_total_amount - v_applied_adv_tot, 3),
          'reference_no', ''
        ));
      END IF;
    ELSE
      -- Credit purchase with optional immediate down payment (p_paid_now) and/or applied advance
      v_split_amt := ROUND(COALESCE(p_paid_now, 0), 3);
      v_paid_amount := ROUND(v_split_amt + v_applied_adv_tot, 3);
      IF v_paid_amount > v_total_amount THEN
        RAISE EXCEPTION 'OVERPAYMENT_NOT_ALLOWED: الدفعة المقدمة (%) تتجاوز إجمالي الفاتورة (%)', v_paid_amount, v_total_amount;
      END IF;
      v_balance_due := ROUND(v_total_amount - v_paid_amount, 3);

      IF v_split_amt > 0 THEN
        -- Down payment on credit invoice uses explicit treasury if provided, else main cash (1110)
        SELECT * INTO v_chan
        FROM public._resolve_purchase_payment_channel(
          p_restaurant_id, 'cash', NULL, p_treasury_id
        );
        v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
          'account_id', v_chan.gl_account_id,
          'debit', 0,
          'credit', v_split_amt,
          'party_type', 'supplier',
          'party_id', p_supplier_id,
          'memo', 'دفعة نقدية فورية للمورد — ' || v_sup.name
        ));
        v_pip_rows := jsonb_build_array(jsonb_build_object(
          'line_no', 1,
          'payment_method', v_chan.resolved_code,
          'payment_method_id', v_chan.payment_method_id,
          'treasury_id', v_chan.treasury_id,
          'gl_account_id', v_chan.gl_account_id,
          'amount', v_split_amt,
          'reference_no', ''
        ));
      END IF;

      IF v_balance_due > 0 THEN
        v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
          'system_key', 'AP_SUPPLIERS',
          'debit', 0,
          'credit', v_balance_due,
          'party_type', 'supplier',
          'party_id', p_supplier_id,
          'memo', 'استحقاق ذمة مورد — ' || v_sup.name || v_fx_note
        ));
      END IF;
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

  -- Insert invoice header
  INSERT INTO public.purchase_invoices (
    id, restaurant_id, invoice_number, invoice_type, supplier_id,
    supplier_invoice_no, invoice_date, due_date, status,
    payment_method, payment_method_id, treasury_id,
    currency_code, exchange_rate, foreign_total,
    subtotal, freight_cost, discount_amount, total_amount, paid_amount, balance_due,
    journal_entry_id, idempotency_key, notes
  )
  VALUES (
    v_inv_id, p_restaurant_id, v_inv_number, 'purchase', p_supplier_id,
    COALESCE(btrim(p_supplier_invoice_no), ''), p_invoice_date,
    COALESCE(p_due_date, p_invoice_date + v_sup.payment_terms_days),
    'posted',
    v_hdr_pm, v_hdr_pm_id, v_hdr_treasury_id,
    v_currency, v_fx_rate, v_foreign_total,
    v_subtotal, v_freight, v_discount, v_total_amount, v_paid_amount, v_balance_due,
    (v_je_res->>'journal_entry_id')::UUID, p_idempotency_key, COALESCE(btrim(p_notes), '')
  );

  -- Persist normalized payment splits
  FOR v_split IN SELECT value FROM jsonb_array_elements(v_pip_rows)
  LOOP
    INSERT INTO public.purchase_invoice_payments (
      restaurant_id, purchase_invoice_id, line_no,
      payment_method, payment_method_id, treasury_id, gl_account_id,
      amount, reference_no
    )
    VALUES (
      p_restaurant_id, v_inv_id, (v_split->>'line_no')::SMALLINT,
      v_split->>'payment_method',
      CASE WHEN NULLIF(v_split->>'payment_method_id', '') IS NOT NULL THEN (v_split->>'payment_method_id')::UUID ELSE NULL END,
      CASE WHEN NULLIF(v_split->>'treasury_id', '') IS NOT NULL THEN (v_split->>'treasury_id')::UUID ELSE NULL END,
      (v_split->>'gl_account_id')::UUID,
      (v_split->>'amount')::NUMERIC(15,3),
      COALESCE(v_split->>'reference_no', '')
    );
  END LOOP;

  -- Record FIFO supplier advance applications if applied on invoice
  IF v_applied_adv_tot > 0 THEN
    v_adv_need := v_applied_adv_tot;
    FOR v_adv_rec IN
      SELECT id, applied_amount, remaining_amount
      FROM public.supplier_advances
      WHERE restaurant_id = p_restaurant_id
        AND supplier_id = p_supplier_id
        AND status IN ('open', 'partially_applied')
        AND remaining_amount > 0
      ORDER BY advance_date ASC, created_at ASC, id ASC
      FOR UPDATE
    LOOP
      EXIT WHEN v_adv_need <= 0;
      v_adv_take := LEAST(v_adv_rec.remaining_amount, v_adv_need);

      UPDATE public.supplier_advances
      SET applied_amount   = ROUND(applied_amount + v_adv_take, 3),
          remaining_amount = ROUND(remaining_amount - v_adv_take, 3),
          status           = CASE WHEN ROUND(remaining_amount - v_adv_take, 3) = 0 THEN 'applied' ELSE 'partially_applied' END
      WHERE id = v_adv_rec.id;

      v_app_num := public.next_accounting_number(
        p_restaurant_id, 'SAPP', EXTRACT(YEAR FROM p_invoice_date)::INTEGER
      );

      INSERT INTO public.supplier_advance_applications (
        restaurant_id, application_number, supplier_advance_id, supplier_id,
        purchase_invoice_id, application_date, amount, journal_entry_id, notes
      )
      VALUES (
        p_restaurant_id, v_app_num, v_adv_rec.id, p_supplier_id,
        v_inv_id, p_invoice_date, v_adv_take, (v_je_res->>'journal_entry_id')::UUID,
        'تسوية تلقائية مع فاتورة شراء ' || v_inv_number
      );

      v_adv_need := ROUND(v_adv_need - v_adv_take, 3);
    END LOOP;
  END IF;

  -- Net LYD adjustment to allocate proportionally (freight - trade discount) per IAS 2.11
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

    IF COALESCE(v_var.is_dynamic, false) THEN
      RAISE EXCEPTION 'DYNAMIC_VARIANT_NOT_STOCKED: لا يمكن إدخال فاتورة شراء لصنف ديناميكي بدون مخزون (%)', v_rec.variant_id;
    END IF;

    v_unit_cost_lyd := ROUND(v_rec.unit_cost_fx * v_fx_rate, 4);
    v_line_base     := ROUND(v_rec.qty * v_rec.unit_cost_fx * v_fx_rate, 3);

    IF v_line_idx = v_line_count THEN
      v_line_adj := ROUND(v_net_adj - v_alloc_running, 3);
    ELSE
      v_line_adj := ROUND(v_net_adj * (v_line_base / v_subtotal), 3);
      v_alloc_running := v_alloc_running + v_line_adj;
    END IF;

    v_line_cap_total := ROUND(v_line_base + v_line_adj, 3);
    IF v_line_cap_total < 0 THEN
      RAISE EXCEPTION 'INVALID_ALLOCATION: التكلفة المرسملة للسطر % أصبحت سالبة', v_line_idx;
    END IF;

    v_eff_unit_cost   := ROUND(v_line_cap_total / v_rec.qty, 4);
    v_alloc_freight_u := ROUND(v_line_adj / v_rec.qty, 4);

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
      'payment_method', v_hdr_pm,
      'currency_code', v_currency,
      'exchange_rate', v_fx_rate,
      'foreign_total', v_foreign_total,
      'total_amount', v_total_amount,
      'paid_amount', v_paid_amount,
      'applied_advance', v_applied_adv_tot,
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
    'applied_advance_amount', v_applied_adv_tot,
    'balance_due', v_balance_due
  );
END;
$$;

REVOKE ALL ON FUNCTION public.post_purchase_invoice(
  UUID, UUID, DATE, TEXT, JSONB, NUMERIC, NUMERIC, NUMERIC, TEXT, DATE, TEXT, TEXT, TEXT, NUMERIC, UUID, UUID, JSONB, NUMERIC
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_purchase_invoice(
  UUID, UUID, DATE, TEXT, JSONB, NUMERIC, NUMERIC, NUMERIC, TEXT, DATE, TEXT, TEXT, TEXT, NUMERIC, UUID, UUID, JSONB, NUMERIC
) TO authenticated;

-- ----------------------------------------------------------------------------
-- PART E: Upgrade record_supplier_payment (Dynamic Treasuries, Cash Settlement
--         Discount -> CR 4300, Mixed Payment Splits)
-- ----------------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.record_supplier_payment(
  UUID, UUID, DATE, TEXT, NUMERIC, UUID, TEXT, TEXT, TEXT
);

CREATE OR REPLACE FUNCTION public.record_supplier_payment(
  p_restaurant_id       UUID,
  p_supplier_id         UUID,
  p_payment_date        DATE,
  p_payment_method      TEXT,
  p_amount              NUMERIC,
  p_purchase_invoice_id UUID DEFAULT NULL,
  p_reference_no        TEXT DEFAULT '',
  p_notes               TEXT DEFAULT '',
  p_idempotency_key     TEXT DEFAULT NULL,
  p_cash_discount       NUMERIC DEFAULT 0,
  p_payment_method_id   UUID DEFAULT NULL,
  p_treasury_id         UUID DEFAULT NULL,
  p_payment_splits      JSONB DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_existing      RECORD;
  v_sup           RECORD;
  v_inv           RECORD;
  v_chan          RECORD;
  v_pay_id        UUID := gen_random_uuid();
  v_pay_number    TEXT;
  v_amt           NUMERIC(15,3) := ROUND(COALESCE(p_amount, 0), 3);
  v_cash_disc     NUMERIC(15,3) := ROUND(COALESCE(p_cash_discount, 0), 3);
  v_total_settled NUMERIC(15,3);
  v_je_lines      JSONB := '[]'::jsonb;
  v_je_res        JSONB;
  v_has_splits    BOOLEAN := (p_payment_splits IS NOT NULL AND jsonb_typeof(p_payment_splits) = 'array' AND jsonb_array_length(p_payment_splits) > 0);
  v_split         JSONB;
  v_split_amt     NUMERIC(15,3);
  v_split_sum     NUMERIC(15,3) := 0;
  v_hdr_pm        TEXT := LOWER(btrim(COALESCE(p_payment_method, '')));
  v_hdr_pm_id     UUID := NULL;
  v_hdr_tid       UUID := NULL;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تسجيل سندات سداد الموردين يتطلب صلاحية المالك أو المدير';
  END IF;

  IF v_amt <= 0 OR v_cash_disc < 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: مبلغ السداد يجب أن يكون أكبر من صفر والخصم النقدي غير سالب';
  END IF;

  v_total_settled := ROUND(v_amt + v_cash_disc, 3);

  IF p_idempotency_key IS NOT NULL THEN
    SELECT id, payment_number, journal_entry_id, amount, cash_discount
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
        'amount', v_existing.amount,
        'cash_discount', v_existing.cash_discount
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

    IF v_total_settled > v_inv.balance_due THEN
      RAISE EXCEPTION 'OVERPAYMENT_NOT_ALLOWED: إجمالي السداد والخصم (%) يتجاوز المتبقي على الفاتورة (%)', v_total_settled, v_inv.balance_due;
    END IF;

    UPDATE public.purchase_invoices
    SET paid_amount = ROUND(paid_amount + v_total_settled, 3),
        balance_due = ROUND(balance_due - v_total_settled, 3)
    WHERE id = p_purchase_invoice_id;
  END IF;

  PERFORM public.seed_default_coa(p_restaurant_id);
  v_pay_number := public.next_accounting_number(
    p_restaurant_id, 'SPAY', EXTRACT(YEAR FROM p_payment_date)::INTEGER
  );

  -- DR 2110 AP_SUPPLIERS = cash/bank paid + early settlement cash discount
  v_je_lines := jsonb_build_array(jsonb_build_object(
    'system_key', 'AP_SUPPLIERS',
    'debit', v_total_settled,
    'credit', 0,
    'party_type', 'supplier',
    'party_id', p_supplier_id,
    'memo', 'سداد ذمة المورد — ' || v_sup.name
  ));

  IF v_has_splits THEN
    v_hdr_pm := 'mixed';
    FOR v_split IN SELECT value FROM jsonb_array_elements(p_payment_splits)
    LOOP
      v_split_amt := ROUND(COALESCE((v_split->>'amount')::NUMERIC, 0), 3);
      IF v_split_amt <= 0 THEN
        RAISE EXCEPTION 'INVALID_SPLIT_AMOUNT: مبلغ الدفعة الجزئية يجب أن يكون أكبر من صفر';
      END IF;
      SELECT * INTO v_chan
      FROM public._resolve_purchase_payment_channel(
        p_restaurant_id,
        NULLIF(v_split->>'payment_method', ''),
        CASE WHEN NULLIF(v_split->>'payment_method_id', '') IS NOT NULL THEN (v_split->>'payment_method_id')::UUID ELSE NULL END,
        CASE WHEN NULLIF(v_split->>'treasury_id', '') IS NOT NULL THEN (v_split->>'treasury_id')::UUID ELSE NULL END
      );
      IF v_chan.method_type = 'credit' THEN
        RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: لا يمكن سداد ذمة مورد بوسيلة آجل (credit)';
      END IF;
      v_split_sum := ROUND(v_split_sum + v_split_amt, 3);
      v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
        'account_id', v_chan.gl_account_id,
        'debit', 0,
        'credit', v_split_amt,
        'party_type', 'supplier',
        'party_id', p_supplier_id,
        'memo', 'صرف سداد مورد (' || v_chan.resolved_code || ') — ' || v_pay_number
      ));
    END LOOP;

    IF v_split_sum <> v_amt THEN
      RAISE EXCEPTION 'SPLIT_MISMATCH: مجموع الدفعات الجزئية (%) لا يساوي مبلغ السداد (%)', v_split_sum, v_amt;
    END IF;
  ELSE
    SELECT * INTO v_chan
    FROM public._resolve_purchase_payment_channel(
      p_restaurant_id, p_payment_method, p_payment_method_id, p_treasury_id
    );
    IF v_chan.method_type = 'credit' THEN
      RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: لا يمكن سداد ذمة مورد بوسيلة آجل (credit)';
    END IF;
    v_hdr_pm    := v_chan.resolved_code;
    v_hdr_pm_id := v_chan.payment_method_id;
    v_hdr_tid   := v_chan.treasury_id;

    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'account_id', v_chan.gl_account_id,
      'debit', 0,
      'credit', v_amt,
      'party_type', 'supplier',
      'party_id', p_supplier_id,
      'memo', 'صرف سداد مورد (' || v_chan.resolved_code || ') — ' || v_pay_number
    ));
  END IF;

  -- Cash / Early Settlement Discount -> CR 4300 PURCHASE_CASH_DISCOUNT (does NOT alter inventory cost)
  IF v_cash_disc > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'PURCHASE_CASH_DISCOUNT',
      'debit', 0,
      'credit', v_cash_disc,
      'party_type', 'supplier',
      'party_id', p_supplier_id,
      'memo', 'خصم نقدي مكتسب لتعجيل السداد — ' || v_pay_number
    ));
  END IF;

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    p_payment_date,
    'payment',
    'سند سداد مورد رقم ' || v_pay_number || ' — ' || v_sup.name,
    v_je_lines,
    'supplier_payments',
    v_pay_id,
    CASE WHEN p_idempotency_key IS NOT NULL THEN 'JE:' || p_idempotency_key ELSE NULL END
  );

  INSERT INTO public.supplier_payments (
    id, restaurant_id, payment_number, supplier_id, purchase_invoice_id,
    payment_date, payment_method, payment_method_id, treasury_id,
    amount, cash_discount, journal_entry_id,
    idempotency_key, reference_no, notes
  )
  VALUES (
    v_pay_id, p_restaurant_id, v_pay_number, p_supplier_id, p_purchase_invoice_id,
    p_payment_date, v_hdr_pm, v_hdr_pm_id, v_hdr_tid,
    v_amt, v_cash_disc, (v_je_res->>'journal_entry_id')::UUID,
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
      'cash_discount', v_cash_disc,
      'total_settled', v_total_settled,
      'payment_method', v_hdr_pm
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
    'cash_discount', v_cash_disc,
    'total_settled', v_total_settled,
    'invoice_balance_after', CASE WHEN p_purchase_invoice_id IS NOT NULL THEN ROUND(v_inv.balance_due - v_total_settled, 3) ELSE NULL END
  );
END;
$$;

REVOKE ALL ON FUNCTION public.record_supplier_payment(
  UUID, UUID, DATE, TEXT, NUMERIC, UUID, TEXT, TEXT, TEXT, NUMERIC, UUID, UUID, JSONB
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_supplier_payment(
  UUID, UUID, DATE, TEXT, NUMERIC, UUID, TEXT, TEXT, TEXT, NUMERIC, UUID, UUID, JSONB
) TO authenticated;

-- ----------------------------------------------------------------------------
-- PART F: Supplier Advances RPCs (GL 1150 SUPPLIER_ADVANCES)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.record_supplier_advance(
  p_restaurant_id     UUID,
  p_supplier_id       UUID,
  p_advance_date      DATE,
  p_payment_method    TEXT,
  p_amount            NUMERIC,
  p_payment_method_id UUID DEFAULT NULL,
  p_treasury_id       UUID DEFAULT NULL,
  p_reference_no      TEXT DEFAULT '',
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
  v_sup      RECORD;
  v_chan     RECORD;
  v_adv_id   UUID := gen_random_uuid();
  v_adv_num  TEXT;
  v_amt      NUMERIC(15,3) := ROUND(COALESCE(p_amount, 0), 3);
  v_idem     TEXT := NULLIF(btrim(COALESCE(p_idempotency_key, '')), '');
  v_je_res   JSONB;
BEGIN
  IF (select auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تسجيل دفعة مقدمة لمورد يتطلب صلاحية المالك أو المدير';
  END IF;

  IF v_amt <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: مبلغ الدفعة المقدمة يجب أن يكون أكبر من صفر';
  END IF;

  IF v_idem IS NOT NULL THEN
    SELECT id, advance_number, journal_entry_id, amount, remaining_amount
    INTO v_existing
    FROM public.supplier_advances
    WHERE restaurant_id = p_restaurant_id AND idempotency_key = v_idem
    LIMIT 1;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'supplier_advance_id', v_existing.id,
        'advance_number', v_existing.advance_number,
        'journal_entry_id', v_existing.journal_entry_id,
        'amount', v_existing.amount,
        'remaining_amount', v_existing.remaining_amount
      );
    END IF;
  END IF;

  SELECT id, name, is_active INTO v_sup
  FROM public.suppliers
  WHERE id = p_supplier_id AND restaurant_id = p_restaurant_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'SUPPLIER_NOT_FOUND: المورد غير موجود في هذا المتجر';
  END IF;
  IF NOT v_sup.is_active THEN
    RAISE EXCEPTION 'SUPPLIER_INACTIVE: المورد (%) غير نشط', v_sup.name;
  END IF;

  PERFORM public.seed_default_coa(p_restaurant_id);

  SELECT * INTO v_chan
  FROM public._resolve_purchase_payment_channel(
    p_restaurant_id, p_payment_method, p_payment_method_id, p_treasury_id
  );
  IF v_chan.method_type = 'credit' THEN
    RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: الدفعة المقدمة للمورد يجب أن تُصرف من خزينة أو وسيلة دفع نقدية/بنكية';
  END IF;

  v_adv_num := public.next_accounting_number(
    p_restaurant_id, 'SADV', EXTRACT(YEAR FROM p_advance_date)::INTEGER
  );

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    p_advance_date,
    'payment',
    'دفعة مقدمة للمورد ' || v_sup.name || ' — ' || v_adv_num,
    jsonb_build_array(
      jsonb_build_object(
        'system_key', 'SUPPLIER_ADVANCES', 'debit', v_amt, 'credit', 0,
        'party_type', 'supplier', 'party_id', p_supplier_id,
        'memo', 'إثبات دفعة مقدمة للمورد (1150) — ' || v_adv_num
      ),
      jsonb_build_object(
        'account_id', v_chan.gl_account_id, 'debit', 0, 'credit', v_amt,
        'party_type', 'supplier', 'party_id', p_supplier_id,
        'memo', 'صرف دفعة مقدمة للمورد (' || v_chan.resolved_code || ') — ' || v_adv_num
      )
    ),
    'supplier_advances',
    v_adv_id,
    CASE WHEN v_idem IS NOT NULL THEN 'JE:' || v_idem ELSE NULL END
  );

  INSERT INTO public.supplier_advances (
    id, restaurant_id, advance_number, supplier_id, advance_date,
    payment_method, payment_method_id, treasury_id, gl_account_id,
    amount, applied_amount, remaining_amount, status,
    journal_entry_id, idempotency_key, reference_no, notes
  )
  VALUES (
    v_adv_id, p_restaurant_id, v_adv_num, p_supplier_id, p_advance_date,
    v_chan.resolved_code, v_chan.payment_method_id, v_chan.treasury_id, v_chan.gl_account_id,
    v_amt, 0, v_amt, 'open',
    (v_je_res->>'journal_entry_id')::UUID, v_idem,
    COALESCE(btrim(p_reference_no), ''), COALESCE(btrim(p_notes), '')
  );

  RETURN jsonb_build_object(
    'ok', true,
    'supplier_advance_id', v_adv_id,
    'advance_number', v_adv_num,
    'journal_entry_id', (v_je_res->>'journal_entry_id')::UUID,
    'entry_number', v_je_res->>'entry_number',
    'amount', v_amt,
    'remaining_amount', v_amt
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.apply_supplier_advance(
  p_restaurant_id       UUID,
  p_supplier_advance_id UUID,
  p_purchase_invoice_id UUID,
  p_amount              NUMERIC,
  p_application_date    DATE DEFAULT NULL,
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
  v_adv      RECORD;
  v_inv      RECORD;
  v_app_id   UUID := gen_random_uuid();
  v_app_num  TEXT;
  v_amt      NUMERIC(15,3) := ROUND(COALESCE(p_amount, 0), 3);
  v_date     DATE := COALESCE(p_application_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_idem     TEXT := NULLIF(btrim(COALESCE(p_idempotency_key, '')), '');
  v_je_res   JSONB;
  v_new_rem  NUMERIC(15,3);
BEGIN
  IF (select auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تسوية الدفعات المقدمة للموردين تتطلب صلاحية المالك أو المدير';
  END IF;

  IF v_amt <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: مبلغ تسوية الدفعة المقدمة يجب أن يكون أكبر من صفر';
  END IF;

  IF v_idem IS NOT NULL THEN
    SELECT id, application_number, journal_entry_id, amount
    INTO v_existing
    FROM public.supplier_advance_applications
    WHERE restaurant_id = p_restaurant_id AND idempotency_key = v_idem
    LIMIT 1;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'application_id', v_existing.id,
        'application_number', v_existing.application_number,
        'journal_entry_id', v_existing.journal_entry_id,
        'amount', v_existing.amount
      );
    END IF;
  END IF;

  SELECT * INTO v_adv
  FROM public.supplier_advances
  WHERE id = p_supplier_advance_id AND restaurant_id = p_restaurant_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'SUPPLIER_ADVANCE_NOT_FOUND: الدفعة المقدمة غير موجودة في هذا المتجر';
  END IF;

  IF v_adv.status NOT IN ('open', 'partially_applied') OR v_adv.remaining_amount <= 0 THEN
    RAISE EXCEPTION 'ADVANCE_ALREADY_APPLIED: الدفعة المقدمة (%) مسوّاة بالكامل أو مغلقة', v_adv.advance_number;
  END IF;

  IF v_amt > v_adv.remaining_amount THEN
    RAISE EXCEPTION 'INSUFFICIENT_SUPPLIER_ADVANCE: مبلغ التسوية (%) يتجاوز المتبقي من الدفعة المقدمة (%)', v_amt, v_adv.remaining_amount;
  END IF;

  SELECT * INTO v_inv
  FROM public.purchase_invoices
  WHERE id = p_purchase_invoice_id
    AND restaurant_id = p_restaurant_id
    AND supplier_id = v_adv.supplier_id
    AND invoice_type = 'purchase'
    AND status = 'posted'
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'PURCHASE_INVOICE_NOT_FOUND: فاتورة الشراء غير موجودة لهذا المورد أو غير مرحّلة';
  END IF;

  IF v_amt > v_inv.balance_due THEN
    RAISE EXCEPTION 'OVERPAYMENT_NOT_ALLOWED: مبلغ التسوية (%) يتجاوز الرصيد المتبقي على الفاتورة (%)', v_amt, v_inv.balance_due;
  END IF;

  PERFORM public.seed_default_coa(p_restaurant_id);
  v_app_num := public.next_accounting_number(
    p_restaurant_id, 'SAPP', EXTRACT(YEAR FROM v_date)::INTEGER
  );

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    v_date,
    'payment',
    'تسوية دفعة مورد مقدمة ' || v_adv.advance_number || ' مقابل فاتورة ' || v_inv.invoice_number,
    jsonb_build_array(
      jsonb_build_object(
        'system_key', 'AP_SUPPLIERS', 'debit', v_amt, 'credit', 0,
        'party_type', 'supplier', 'party_id', v_adv.supplier_id,
        'memo', 'تخفيض ذمة المورد بتسوية دفعة مقدمة — ' || v_inv.invoice_number
      ),
      jsonb_build_object(
        'system_key', 'SUPPLIER_ADVANCES', 'debit', 0, 'credit', v_amt,
        'party_type', 'supplier', 'party_id', v_adv.supplier_id,
        'memo', 'إقفال/تسوية دفعة مقدمة (1150) — ' || v_adv.advance_number
      )
    ),
    'supplier_advance_applications',
    v_app_id,
    CASE WHEN v_idem IS NOT NULL THEN 'JE:' || v_idem ELSE NULL END
  );

  v_new_rem := ROUND(v_adv.remaining_amount - v_amt, 3);

  UPDATE public.supplier_advances
  SET applied_amount   = ROUND(applied_amount + v_amt, 3),
      remaining_amount = v_new_rem,
      status           = CASE WHEN v_new_rem = 0 THEN 'applied' ELSE 'partially_applied' END
  WHERE id = v_adv.id;

  UPDATE public.purchase_invoices
  SET paid_amount = ROUND(paid_amount + v_amt, 3),
      balance_due = ROUND(balance_due - v_amt, 3)
  WHERE id = v_inv.id;

  INSERT INTO public.supplier_advance_applications (
    id, restaurant_id, application_number, supplier_advance_id, supplier_id,
    purchase_invoice_id, application_date, amount, journal_entry_id,
    idempotency_key, notes
  )
  VALUES (
    v_app_id, p_restaurant_id, v_app_num, v_adv.id, v_adv.supplier_id,
    v_inv.id, v_date, v_amt, (v_je_res->>'journal_entry_id')::UUID,
    v_idem, COALESCE(btrim(p_notes), '')
  );

  RETURN jsonb_build_object(
    'ok', true,
    'application_id', v_app_id,
    'application_number', v_app_num,
    'journal_entry_id', (v_je_res->>'journal_entry_id')::UUID,
    'entry_number', v_je_res->>'entry_number',
    'amount', v_amt,
    'advance_remaining_after', v_new_rem,
    'invoice_balance_after', ROUND(v_inv.balance_due - v_amt, 3)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.record_supplier_advance(UUID, UUID, DATE, TEXT, NUMERIC, UUID, UUID, TEXT, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_supplier_advance(UUID, UUID, DATE, TEXT, NUMERIC, UUID, UUID, TEXT, TEXT, TEXT) TO authenticated;

REVOKE ALL ON FUNCTION public.apply_supplier_advance(UUID, UUID, UUID, NUMERIC, DATE, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.apply_supplier_advance(UUID, UUID, UUID, NUMERIC, DATE, TEXT, TEXT) TO authenticated;

-- ----------------------------------------------------------------------------
-- PART G: Post-Invoice Landed Costs RPC (IAS 2.11 / IAS 2.34 Partial-Sale Split)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.post_purchase_landed_cost(
  p_restaurant_id       UUID,
  p_purchase_invoice_id UUID,
  p_cost_date           DATE,
  p_total_cost          NUMERIC,
  p_payment_method      TEXT,
  p_cost_category       TEXT DEFAULT 'freight',
  p_allocation_method   TEXT DEFAULT 'value',
  p_vendor_supplier_id  UUID DEFAULT NULL,
  p_payment_method_id   UUID DEFAULT NULL,
  p_treasury_id         UUID DEFAULT NULL,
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
  v_existing      RECORD;
  v_inv           RECORD;
  v_vendor        RECORD;
  v_chan          RECORD;
  v_lc_id         UUID := gen_random_uuid();
  v_lc_num        TEXT;
  v_total_cost    NUMERIC(15,3) := ROUND(COALESCE(p_total_cost, 0), 3);
  v_idem          TEXT := NULLIF(btrim(COALESCE(p_idempotency_key, '')), '');
  v_base_sum      NUMERIC(15,3) := 0;
  v_line_count    INTEGER := 0;
  v_line_idx      INTEGER := 0;
  v_alloc_running NUMERIC(15,3) := 0;
  v_cap_total     NUMERIC(15,3) := 0;
  v_cogs_total    NUMERIC(15,3) := 0;
  v_rec           RECORD;
  v_var           RECORD;
  v_line_alloc    NUMERIC(15,3);
  v_on_hand       INTEGER;
  v_rem_qty       INTEGER;
  v_sold_qty      INTEGER;
  v_cap_amt       NUMERIC(15,3);
  v_cogs_amt      NUMERIC(15,3);
  v_new_avg       NUMERIC(12,4);
  v_je_lines      JSONB := '[]'::jsonb;
  v_je_res        JSONB;
  v_paid_amt      NUMERIC(15,3);
  v_bal_due       NUMERIC(15,3);
  v_lines_buf     JSONB := '[]'::jsonb;
  v_buf_elem      JSONB;
BEGIN
  IF (select auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: ترحيل مصاريف الشحن والإنزال (IAS 2.11) يتطلب صلاحية المالك أو المدير';
  END IF;

  IF v_total_cost <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: مبلغ مصروف الشحن/الإنزال يجب أن يكون أكبر من صفر';
  END IF;

  IF p_cost_category NOT IN ('freight', 'customs', 'insurance', 'handling', 'clearance', 'other') THEN
    RAISE EXCEPTION 'INVALID_COST_CATEGORY: تصنيف تكلفة الإنزال غير صالح (%)', p_cost_category;
  END IF;

  IF p_allocation_method NOT IN ('value', 'quantity') THEN
    RAISE EXCEPTION 'INVALID_ALLOCATION_METHOD: طريقة التوزيع يجب أن تكون value أو quantity';
  END IF;

  IF v_idem IS NOT NULL THEN
    SELECT id, landed_cost_number, journal_entry_id, total_cost, capitalized_total, cogs_expensed_total
    INTO v_existing
    FROM public.purchase_landed_costs
    WHERE restaurant_id = p_restaurant_id AND idempotency_key = v_idem
    LIMIT 1;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'landed_cost_id', v_existing.id,
        'landed_cost_number', v_existing.landed_cost_number,
        'journal_entry_id', v_existing.journal_entry_id,
        'total_cost', v_existing.total_cost,
        'capitalized_total', v_existing.capitalized_total,
        'cogs_expensed_total', v_existing.cogs_expensed_total
      );
    END IF;
  END IF;

  SELECT * INTO v_inv
  FROM public.purchase_invoices
  WHERE id = p_purchase_invoice_id
    AND restaurant_id = p_restaurant_id
    AND invoice_type = 'purchase'
    AND status = 'posted'
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'PURCHASE_INVOICE_NOT_FOUND: فاتورة الشراء غير موجودة أو غير مرحّلة';
  END IF;

  PERFORM public.seed_default_coa(p_restaurant_id);

  SELECT * INTO v_chan
  FROM public._resolve_purchase_payment_channel(
    p_restaurant_id, p_payment_method, p_payment_method_id, p_treasury_id
  );

  IF v_chan.method_type = 'credit' THEN
    IF p_vendor_supplier_id IS NULL THEN
      RAISE EXCEPTION 'VENDOR_REQUIRED_FOR_CREDIT: يجب تحديد المورد/شركة الشحن عند تسجيل تكلفة الإنزال بالآجل';
    END IF;
    v_paid_amt := 0;
    v_bal_due  := v_total_cost;
  ELSE
    v_paid_amt := v_total_cost;
    v_bal_due  := 0;
  END IF;

  IF p_vendor_supplier_id IS NOT NULL THEN
    SELECT id, name, is_active INTO v_vendor
    FROM public.suppliers
    WHERE id = p_vendor_supplier_id AND restaurant_id = p_restaurant_id;
    IF NOT FOUND OR NOT v_vendor.is_active THEN
      RAISE EXCEPTION 'VENDOR_NOT_FOUND: مورد الشحن/التخليص غير موجود أو غير نشط';
    END IF;
  END IF;

  SELECT
    COUNT(*),
    CASE WHEN p_allocation_method = 'quantity'
         THEN COALESCE(SUM(qty), 0)::NUMERIC(15,3)
         ELSE COALESCE(SUM(line_total), 0)::NUMERIC(15,3)
    END
  INTO v_line_count, v_base_sum
  FROM public.purchase_invoice_lines
  WHERE purchase_invoice_id = p_purchase_invoice_id
    AND restaurant_id = p_restaurant_id;

  IF v_line_count < 1 OR v_base_sum <= 0 THEN
    RAISE EXCEPTION 'EMPTY_PURCHASE_LINES: لا توجد سطور صالحة للتوزيع في فاتورة الشراء';
  END IF;

  v_lc_num := public.next_accounting_number(
    p_restaurant_id, 'LC', EXTRACT(YEAR FROM p_cost_date)::INTEGER
  );

  -- Allocate across purchase lines in deterministic variant_id order (prevents deadlocks)
  FOR v_rec IN
    SELECT pil.id AS line_id, pil.variant_id, pil.qty, pil.line_total
    FROM public.purchase_invoice_lines pil
    WHERE pil.purchase_invoice_id = p_purchase_invoice_id
      AND pil.restaurant_id = p_restaurant_id
    ORDER BY pil.variant_id ASC, pil.line_no ASC
  LOOP
    v_line_idx := v_line_idx + 1;

    SELECT id, stock_qty, moving_avg_cost, cost_price
    INTO v_var
    FROM public.product_variants
    WHERE id = v_rec.variant_id AND restaurant_id = p_restaurant_id
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'VARIANT_NOT_FOUND: الصنف (%) غير موجود', v_rec.variant_id;
    END IF;

    IF v_line_idx = v_line_count THEN
      v_line_alloc := ROUND(v_total_cost - v_alloc_running, 3);
    ELSE
      IF p_allocation_method = 'quantity' THEN
        v_line_alloc := ROUND(v_total_cost * (v_rec.qty::NUMERIC / v_base_sum), 3);
      ELSE
        v_line_alloc := ROUND(v_total_cost * (v_rec.line_total / v_base_sum), 3);
      END IF;
      v_alloc_running := ROUND(v_alloc_running + v_line_alloc, 3);
    END IF;

    -- IAS 2.11 & IAS 2.34: Partial Sale Before Landed Cost Split
    -- Only units still on hand capitalize into 1200 Inventory; already-sold units expense immediately to 5100 COGS
    v_on_hand  := GREATEST(0, COALESCE(v_var.stock_qty, 0));
    v_rem_qty  := LEAST(v_on_hand, v_rec.qty);
    v_sold_qty := v_rec.qty - v_rem_qty;

    IF v_rem_qty > 0 THEN
      v_cap_amt := ROUND(v_line_alloc * (v_rem_qty::NUMERIC / v_rec.qty::NUMERIC), 3);
    ELSE
      v_cap_amt := 0;
    END IF;
    v_cogs_amt := ROUND(v_line_alloc - v_cap_amt, 3);

    IF v_on_hand > 0 AND v_cap_amt > 0 THEN
      v_new_avg := ROUND(((v_on_hand * v_var.moving_avg_cost) + v_cap_amt) / v_on_hand, 4);
      UPDATE public.product_variants
      SET moving_avg_cost = v_new_avg,
          cost_price      = ROUND(v_new_avg, 3),
          updated_at      = now()
      WHERE id = v_var.id;
    ELSE
      v_new_avg := v_var.moving_avg_cost;
    END IF;

    v_cap_total  := ROUND(v_cap_total + v_cap_amt, 3);
    v_cogs_total := ROUND(v_cogs_total + v_cogs_amt, 3);

    v_lines_buf := v_lines_buf || jsonb_build_array(jsonb_build_object(
      'line_id', v_rec.line_id,
      'variant_id', v_var.id,
      'purchased_qty', v_rec.qty,
      'on_hand_qty_before', v_on_hand,
      'remaining_batch_qty', v_rem_qty,
      'sold_batch_qty', v_sold_qty,
      'allocated_amount', v_line_alloc,
      'capitalized_amount', v_cap_amt,
      'cogs_expensed_amount', v_cogs_amt,
      'avg_cost_before', v_var.moving_avg_cost,
      'avg_cost_after', v_new_avg
    ));
  END LOOP;

  -- Build balanced IAS 2.11 double-entry Journal Entry
  IF v_cap_total > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'INVENTORY',
      'debit', v_cap_total,
      'credit', 0,
      'memo', 'رسملة تكاليف شحن وإنزال (IAS 2.11) — ' || v_lc_num || ' للفاتورة ' || v_inv.invoice_number
    ));
  END IF;

  IF v_cogs_total > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'COGS',
      'debit', v_cogs_total,
      'credit', 0,
      'memo', 'نصيب الوحدات المباعة مسبقاً من تكاليف الإنزال (IAS 2.34) — ' || v_lc_num
    ));
  END IF;

  v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
    'account_id', v_chan.gl_account_id,
    'debit', 0,
    'credit', v_total_cost,
    'party_type', CASE WHEN p_vendor_supplier_id IS NOT NULL THEN 'supplier' ELSE NULL END,
    'party_id', p_vendor_supplier_id,
    'memo', 'سداد/استحقاق تكلفة إنزال (' || p_cost_category || ' / ' || v_chan.resolved_code || ') — ' || v_lc_num
  ));

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    p_cost_date,
    'landed_cost',
    'تكلفة شحن/إنزال ' || v_lc_num || ' (' || p_cost_category || ') للفاتورة ' || v_inv.invoice_number,
    v_je_lines,
    'purchase_landed_costs',
    v_lc_id,
    CASE WHEN v_idem IS NOT NULL THEN 'JE:' || v_idem ELSE NULL END
  );

  INSERT INTO public.purchase_landed_costs (
    id, restaurant_id, landed_cost_number, purchase_invoice_id, cost_date,
    cost_category, allocation_method, vendor_supplier_id,
    payment_method, payment_method_id, treasury_id, gl_credit_account_id,
    total_cost, capitalized_total, cogs_expensed_total,
    paid_amount, balance_due, journal_entry_id,
    idempotency_key, reference_no, notes
  )
  VALUES (
    v_lc_id, p_restaurant_id, v_lc_num, p_purchase_invoice_id, p_cost_date,
    p_cost_category, p_allocation_method, p_vendor_supplier_id,
    v_chan.resolved_code, v_chan.payment_method_id, v_chan.treasury_id, v_chan.gl_account_id,
    v_total_cost, v_cap_total, v_cogs_total,
    v_paid_amt, v_bal_due, (v_je_res->>'journal_entry_id')::UUID,
    v_idem, COALESCE(btrim(p_reference_no), ''), COALESCE(btrim(p_notes), '')
  );

  FOR v_buf_elem IN SELECT value FROM jsonb_array_elements(v_lines_buf)
  LOOP
    INSERT INTO public.purchase_landed_cost_lines (
      restaurant_id, landed_cost_id, purchase_invoice_line_id, variant_id,
      purchased_qty, on_hand_qty_before, remaining_batch_qty, sold_batch_qty,
      allocated_amount, capitalized_amount, cogs_expensed_amount,
      avg_cost_before, avg_cost_after
    )
    VALUES (
      p_restaurant_id, v_lc_id,
      (v_buf_elem->>'line_id')::UUID,
      (v_buf_elem->>'variant_id')::UUID,
      (v_buf_elem->>'purchased_qty')::INTEGER,
      (v_buf_elem->>'on_hand_qty_before')::INTEGER,
      (v_buf_elem->>'remaining_batch_qty')::INTEGER,
      (v_buf_elem->>'sold_batch_qty')::INTEGER,
      (v_buf_elem->>'allocated_amount')::NUMERIC(15,3),
      (v_buf_elem->>'capitalized_amount')::NUMERIC(15,3),
      (v_buf_elem->>'cogs_expensed_amount')::NUMERIC(15,3),
      (v_buf_elem->>'avg_cost_before')::NUMERIC(12,4),
      (v_buf_elem->>'avg_cost_after')::NUMERIC(12,4)
    );

    -- Record zero-qty valuation adjustment movement for audit trail when capitalized > 0
    IF (v_buf_elem->>'capitalized_amount')::NUMERIC > 0 THEN
      INSERT INTO public.stock_movements (
        restaurant_id, variant_id, movement_type, qty_delta, balance_after,
        unit_cost, total_cost, avg_cost_after, ref_table, ref_id, note
      )
      VALUES (
        p_restaurant_id,
        (v_buf_elem->>'variant_id')::UUID,
        'LANDED_COST_ADJ',
        0,
        (v_buf_elem->>'on_hand_qty_before')::INTEGER,
        ROUND((v_buf_elem->>'capitalized_amount')::NUMERIC / GREATEST(1, (v_buf_elem->>'remaining_batch_qty')::INTEGER), 4),
        (v_buf_elem->>'capitalized_amount')::NUMERIC(15,3),
        (v_buf_elem->>'avg_cost_after')::NUMERIC(12,4),
        'purchase_landed_costs',
        v_lc_id,
        'تعديل تكلفة إنزال ' || v_lc_num || ' (' || p_cost_category || ') للفاتورة ' || v_inv.invoice_number
      );
    END IF;
  END LOOP;

  RETURN jsonb_build_object(
    'ok', true,
    'landed_cost_id', v_lc_id,
    'landed_cost_number', v_lc_num,
    'journal_entry_id', (v_je_res->>'journal_entry_id')::UUID,
    'entry_number', v_je_res->>'entry_number',
    'total_cost', v_total_cost,
    'capitalized_total', v_cap_total,
    'cogs_expensed_total', v_cogs_total,
    'lines_count', v_line_count
  );
END;
$$;

REVOKE ALL ON FUNCTION public.post_purchase_landed_cost(
  UUID, UUID, DATE, NUMERIC, TEXT, TEXT, TEXT, UUID, UUID, UUID, TEXT, TEXT, TEXT
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_purchase_landed_cost(
  UUID, UUID, DATE, NUMERIC, TEXT, TEXT, TEXT, UUID, UUID, UUID, TEXT, TEXT, TEXT
) TO authenticated;
