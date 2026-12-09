-- ============================================================================
-- Migration 042: v8.0.0 Phase 3 (P3) — POS Split Payments, Gateway Fees &
-- Clearing, Flexible Delivery Fees (3 Modes), Tax-Ready Schema, Customers AR
-- Subledger & Aging (1140), and Cashier Shifts & Z-Report Close (1111 -> 1110)
-- ============================================================================
-- Strictly Append-Only & 100% Idempotent (PostgreSQL 15 / Supabase).
-- Currency: LYD NUMERIC(15,3) | Zero Hardcoding via treasuries/payment_methods.
-- 100% backwards compatible with all v7.x & v8.0 P1/P2 RPC calls and tests.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- PART A: Schema Expansion, Precision Upgrade (NUMERIC(15,3)), Immutability &
--         Subledger Reversal Protection
-- ----------------------------------------------------------------------------

-- 1. Expand journal_entries.entry_type CHECK to include 'shift_variance'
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
      'shift_variance', 'depreciation', 'accrual', 'equity_drawing',
      'closing', 'reversal'
    ));
END $$;

-- 2. Extend reverse_journal_entry to also protect shift_variance / order_payments / cashier_shifts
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
       'shift_variance', 'depreciation', 'ar_payment'
     )
     OR COALESCE(LOWER(v_orig.reference_table), '') IN (
       'orders', 'order_payments', 'returns', 'courier_settlements',
       'purchase_invoices', 'purchase_landed_costs',
       'inventory_adjustments', 'supplier_payments',
       'supplier_advances', 'supplier_advance_applications',
       'treasury_transfers', 'customer_payments', 'cashier_shifts', 'fixed_assets'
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

-- 3. Expand delivery_zones with flexible delivery fee mode & courier cost
ALTER TABLE public.delivery_zones
  ADD COLUMN IF NOT EXISTS delivery_fee_mode TEXT NOT NULL DEFAULT 'store_revenue'
    CHECK (delivery_fee_mode IN ('store_revenue', 'third_party_courier', 'store_absorbed')),
  ADD COLUMN IF NOT EXISTS courier_cost NUMERIC(15,3) NOT NULL DEFAULT 0
    CHECK (courier_cost >= 0);

-- 4. Upgrade cashier_shifts to NUMERIC(15,3) + full shift accounting & Z-Report columns
ALTER TABLE public.cashier_shifts
  ALTER COLUMN opening_float TYPE NUMERIC(15,3) USING ROUND(COALESCE(opening_float, 0), 3),
  ALTER COLUMN expected_cash TYPE NUMERIC(15,3) USING ROUND(COALESCE(expected_cash, 0), 3),
  ALTER COLUMN counted_cash  TYPE NUMERIC(15,3) USING CASE WHEN counted_cash IS NULL THEN NULL ELSE ROUND(counted_cash, 3) END,
  ALTER COLUMN variance      TYPE NUMERIC(15,3) USING CASE WHEN variance IS NULL THEN NULL ELSE ROUND(variance, 3) END;

ALTER TABLE public.cashier_shifts
  ADD COLUMN IF NOT EXISTS shift_number              TEXT,
  ADD COLUMN IF NOT EXISTS status                    TEXT NOT NULL DEFAULT 'open'
    CHECK (status IN ('open', 'closed')),
  ADD COLUMN IF NOT EXISTS opened_by                 UUID,
  ADD COLUMN IF NOT EXISTS closed_by                 UUID,
  ADD COLUMN IF NOT EXISTS drawer_treasury_id        UUID REFERENCES public.treasuries(id) ON DELETE RESTRICT,
  ADD COLUMN IF NOT EXISTS sweep_treasury_id         UUID REFERENCES public.treasuries(id) ON DELETE RESTRICT,
  ADD COLUMN IF NOT EXISTS cash_sales_total          NUMERIC(15,3) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS non_cash_sales_total      NUMERIC(15,3) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS ar_cash_collections       NUMERIC(15,3) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS cash_refunds_total        NUMERIC(15,3) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS sweep_amount              NUMERIC(15,3) NOT NULL DEFAULT 0 CHECK (sweep_amount >= 0),
  ADD COLUMN IF NOT EXISTS closing_float_retained    NUMERIC(15,3) NOT NULL DEFAULT 0 CHECK (closing_float_retained >= 0),
  ADD COLUMN IF NOT EXISTS variance_journal_entry_id UUID REFERENCES public.journal_entries(id) ON DELETE RESTRICT,
  ADD COLUMN IF NOT EXISTS sweep_transfer_id         UUID REFERENCES public.treasury_transfers(id) ON DELETE RESTRICT,
  ADD COLUMN IF NOT EXISTS notes                     TEXT NOT NULL DEFAULT '',
  ADD COLUMN IF NOT EXISTS open_idempotency_key      TEXT,
  ADD COLUMN IF NOT EXISTS close_idempotency_key     TEXT;

CREATE INDEX IF NOT EXISTS idx_shifts_drawer_treasury ON public.cashier_shifts (drawer_treasury_id);
CREATE INDEX IF NOT EXISTS idx_shifts_sweep_treasury  ON public.cashier_shifts (sweep_treasury_id);
CREATE INDEX IF NOT EXISTS idx_shifts_variance_je     ON public.cashier_shifts (variance_journal_entry_id);
CREATE INDEX IF NOT EXISTS idx_shifts_sweep_transfer  ON public.cashier_shifts (sweep_transfer_id);

CREATE UNIQUE INDEX IF NOT EXISTS uq_cashier_shifts_number
  ON public.cashier_shifts (restaurant_id, shift_number)
  WHERE shift_number IS NOT NULL;

CREATE UNIQUE INDEX IF NOT EXISTS uq_cashier_shifts_open_idem
  ON public.cashier_shifts (restaurant_id, open_idempotency_key)
  WHERE open_idempotency_key IS NOT NULL;

CREATE UNIQUE INDEX IF NOT EXISTS uq_cashier_shifts_close_idem
  ON public.cashier_shifts (restaurant_id, close_idempotency_key)
  WHERE close_idempotency_key IS NOT NULL;

CREATE UNIQUE INDEX IF NOT EXISTS uq_cashier_shifts_one_open_per_drawer
  ON public.cashier_shifts (restaurant_id, drawer_treasury_id)
  WHERE status = 'open' AND drawer_treasury_id IS NOT NULL;

-- Immutability guard on closed cashier_shifts (no UPDATE after close, no DELETE ever)
CREATE OR REPLACE FUNCTION public.guard_cashier_shifts_immutable()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'IMMUTABLE_SHIFT: لا يمكن حذف سجل وردية الكاشير للحفاظ على سجل الرقابة المالية (Z-Report)';
  END IF;
  IF TG_OP = 'UPDATE' AND OLD.status = 'closed' THEN
    RAISE EXCEPTION 'IMMUTABLE_CLOSED_SHIFT: لا يمكن تعديل وردية كاشير بعد إغلاقها وترحيلها محاسبياً (%)', COALESCE(OLD.shift_number, OLD.id::text);
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_cashier_shifts_immutable ON public.cashier_shifts;
CREATE TRIGGER trg_cashier_shifts_immutable
  BEFORE UPDATE OR DELETE ON public.cashier_shifts
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_cashier_shifts_immutable();

-- 5. Expand orders with delivery_fee_mode, tax-ready fields, AR tracking, shift_id, and 'partial' payment_status
DO $$
DECLARE
  v_con RECORD;
BEGIN
  FOR v_con IN
    SELECT conname
    FROM pg_constraint
    WHERE conrelid = 'public.orders'::regclass
      AND contype = 'c'
      AND pg_get_constraintdef(oid) ILIKE '%payment_status%'
  LOOP
    EXECUTE format('ALTER TABLE public.orders DROP CONSTRAINT IF EXISTS %I', v_con.conname);
  END LOOP;

  ALTER TABLE public.orders
    ADD CONSTRAINT chk_orders_payment_status
    CHECK (payment_status IN ('unpaid', 'partial', 'cod_pending', 'cod_collected', 'paid'));
END $$;

ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS delivery_fee_mode     TEXT NOT NULL DEFAULT 'store_revenue'
    CHECK (delivery_fee_mode IN ('store_revenue', 'third_party_courier', 'store_absorbed')),
  ADD COLUMN IF NOT EXISTS courier_delivery_cost NUMERIC(15,3) NOT NULL DEFAULT 0 CHECK (courier_delivery_cost >= 0),
  ADD COLUMN IF NOT EXISTS tax_rate              NUMERIC(6,3)  NOT NULL DEFAULT 0 CHECK (tax_rate >= 0 AND tax_rate <= 100),
  ADD COLUMN IF NOT EXISTS tax_amount            NUMERIC(15,3) NOT NULL DEFAULT 0 CHECK (tax_amount >= 0),
  ADD COLUMN IF NOT EXISTS ar_due_date           DATE,
  ADD COLUMN IF NOT EXISTS ar_paid_amount        NUMERIC(15,3) NOT NULL DEFAULT 0 CHECK (ar_paid_amount >= 0),
  ADD COLUMN IF NOT EXISTS ar_balance_due        NUMERIC(15,3) NOT NULL DEFAULT 0 CHECK (ar_balance_due >= 0),
  ADD COLUMN IF NOT EXISTS shift_id              UUID REFERENCES public.cashier_shifts(id) ON DELETE SET NULL;

CREATE INDEX IF NOT EXISTS idx_orders_shift_id ON public.orders (shift_id);
CREATE INDEX IF NOT EXISTS idx_orders_open_ar
  ON public.orders (restaurant_id, ar_due_date)
  WHERE ar_balance_due > 0;

-- 6. Expand courier_settlements with dynamic treasury/payment_method & courier payable netting
ALTER TABLE public.courier_settlements
  ADD COLUMN IF NOT EXISTS treasury_id          UUID REFERENCES public.treasuries(id) ON DELETE RESTRICT,
  ADD COLUMN IF NOT EXISTS payment_method_id    UUID REFERENCES public.payment_methods(id) ON DELETE RESTRICT,
  ADD COLUMN IF NOT EXISTS courier_fee_deducted NUMERIC(15,3) NOT NULL DEFAULT 0 CHECK (courier_fee_deducted >= 0),
  ADD COLUMN IF NOT EXISTS net_received         NUMERIC(15,3);

CREATE INDEX IF NOT EXISTS idx_courier_settlements_treasury ON public.courier_settlements (treasury_id);
CREATE INDEX IF NOT EXISTS idx_courier_settlements_pm       ON public.courier_settlements (payment_method_id);

-- 7. Normalized POS & Order Split Payments Table (order_payments)
CREATE TABLE IF NOT EXISTS public.order_payments (
  id                UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id     UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  order_id          UUID NOT NULL REFERENCES public.orders(id) ON DELETE RESTRICT,
  shift_id          UUID REFERENCES public.cashier_shifts(id) ON DELETE SET NULL,
  line_no           SMALLINT NOT NULL CHECK (line_no >= 1),
  payment_method    TEXT NOT NULL,
  payment_method_id UUID REFERENCES public.payment_methods(id) ON DELETE RESTRICT,
  treasury_id       UUID REFERENCES public.treasuries(id) ON DELETE RESTRICT,
  gl_account_id     UUID NOT NULL REFERENCES public.chart_of_accounts(id) ON DELETE RESTRICT,
  gross_amount      NUMERIC(15,3) NOT NULL CHECK (gross_amount > 0),
  gateway_fee       NUMERIC(15,3) NOT NULL DEFAULT 0 CHECK (gateway_fee >= 0),
  net_amount        NUMERIC(15,3) NOT NULL CHECK (net_amount >= 0),
  is_clearing       BOOLEAN NOT NULL DEFAULT false,
  reference_no      TEXT NOT NULL DEFAULT '',
  created_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT uq_order_payments_line UNIQUE (order_id, line_no),
  CONSTRAINT chk_order_payments_math CHECK (ROUND(net_amount + gateway_fee, 3) = gross_amount)
);

CREATE INDEX IF NOT EXISTS idx_op_restaurant_id ON public.order_payments (restaurant_id);
CREATE INDEX IF NOT EXISTS idx_op_order_id      ON public.order_payments (order_id);
CREATE INDEX IF NOT EXISTS idx_op_shift_id      ON public.order_payments (shift_id);
CREATE INDEX IF NOT EXISTS idx_op_pm_id         ON public.order_payments (payment_method_id);
CREATE INDEX IF NOT EXISTS idx_op_treasury_id   ON public.order_payments (treasury_id);
CREATE INDEX IF NOT EXISTS idx_op_gl_account_id ON public.order_payments (gl_account_id);

CREATE OR REPLACE FUNCTION public.guard_order_payments_immutable()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  RAISE EXCEPTION 'IMMUTABLE_ORDER_PAYMENT: سطور دفع الفواتير غير قابلة للتعديل أو الحذف بعد الترحيل';
END;
$$;

DROP TRIGGER IF EXISTS trg_order_payments_immutable ON public.order_payments;
CREATE TRIGGER trg_order_payments_immutable
  BEFORE UPDATE OR DELETE ON public.order_payments
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_order_payments_immutable();

ALTER TABLE public.order_payments ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS order_payments_staff_select ON public.order_payments;
CREATE POLICY order_payments_staff_select ON public.order_payments
  FOR SELECT USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier']));

-- 8. Customers AR Subledger Payments Table (customer_payments -> GL 1140)
CREATE TABLE IF NOT EXISTS public.customer_payments (
  id                UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id     UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  receipt_number    TEXT NOT NULL,
  order_id          UUID NOT NULL REFERENCES public.orders(id) ON DELETE RESTRICT,
  customer_name     TEXT NOT NULL DEFAULT '',
  customer_phone    TEXT NOT NULL DEFAULT '',
  shift_id          UUID REFERENCES public.cashier_shifts(id) ON DELETE SET NULL,
  payment_date      DATE NOT NULL,
  payment_method    TEXT NOT NULL,
  payment_method_id UUID REFERENCES public.payment_methods(id) ON DELETE RESTRICT,
  treasury_id       UUID REFERENCES public.treasuries(id) ON DELETE RESTRICT,
  gl_account_id     UUID NOT NULL REFERENCES public.chart_of_accounts(id) ON DELETE RESTRICT,
  amount            NUMERIC(15,3) NOT NULL CHECK (amount > 0),
  gateway_fee       NUMERIC(15,3) NOT NULL DEFAULT 0 CHECK (gateway_fee >= 0),
  net_amount        NUMERIC(15,3) NOT NULL CHECK (net_amount >= 0),
  is_clearing       BOOLEAN NOT NULL DEFAULT false,
  reference_no      TEXT NOT NULL DEFAULT '',
  notes             TEXT NOT NULL DEFAULT '',
  journal_entry_id  UUID NOT NULL REFERENCES public.journal_entries(id) ON DELETE RESTRICT,
  idempotency_key   TEXT,
  created_by        UUID,
  created_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT uq_customer_payments_receipt UNIQUE (restaurant_id, receipt_number),
  CONSTRAINT uq_customer_payments_idem    UNIQUE (restaurant_id, idempotency_key),
  CONSTRAINT chk_customer_payments_math   CHECK (ROUND(net_amount + gateway_fee, 3) = amount)
);

CREATE INDEX IF NOT EXISTS idx_cp_restaurant_id ON public.customer_payments (restaurant_id);
CREATE INDEX IF NOT EXISTS idx_cp_order_id      ON public.customer_payments (order_id);
CREATE INDEX IF NOT EXISTS idx_cp_shift_id      ON public.customer_payments (shift_id);
CREATE INDEX IF NOT EXISTS idx_cp_pm_id         ON public.customer_payments (payment_method_id);
CREATE INDEX IF NOT EXISTS idx_cp_treasury_id   ON public.customer_payments (treasury_id);
CREATE INDEX IF NOT EXISTS idx_cp_gl_account_id ON public.customer_payments (gl_account_id);
CREATE INDEX IF NOT EXISTS idx_cp_je_id         ON public.customer_payments (journal_entry_id);

CREATE OR REPLACE FUNCTION public.guard_customer_payments_immutable()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  RAISE EXCEPTION 'IMMUTABLE_CUSTOMER_PAYMENT: سندات قبض الذمم المدينة غير قابلة للتعديل أو الحذف بعد الترحيل';
END;
$$;

DROP TRIGGER IF EXISTS trg_customer_payments_immutable ON public.customer_payments;
CREATE TRIGGER trg_customer_payments_immutable
  BEFORE UPDATE OR DELETE ON public.customer_payments
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_customer_payments_immutable();

ALTER TABLE public.customer_payments ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS customer_payments_staff_select ON public.customer_payments;
CREATE POLICY customer_payments_staff_select ON public.customer_payments
  FOR SELECT USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier']));


-- ----------------------------------------------------------------------------
-- PART B: Internal Sales Payment Channel Resolver (Zero Hardcoding + Fees/Clearing)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._resolve_sales_payment_channel(
  p_restaurant_id     UUID,
  p_payment_method_id UUID    DEFAULT NULL,
  p_treasury_id       UUID    DEFAULT NULL,
  p_payment_method    TEXT    DEFAULT NULL,
  p_gross_amount      NUMERIC DEFAULT 0,
  p_courier_id        UUID    DEFAULT NULL
)
RETURNS TABLE (
  payment_method_code TEXT,
  payment_method_id   UUID,
  treasury_id         UUID,
  gl_account_id       UUID,
  system_key          TEXT,
  is_clearing         BOOLEAN,
  gateway_fee         NUMERIC(15,3),
  net_amount          NUMERIC(15,3),
  is_ar               BOOLEAN,
  is_cod              BOOLEAN,
  party_type          TEXT,
  party_id            UUID
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_pm      RECORD;
  v_tr      RECORD;
  v_coa     RECORD;
  v_code    TEXT := LOWER(btrim(COALESCE(p_payment_method, '')));
  v_gross   NUMERIC(15,3) := ROUND(COALESCE(p_gross_amount, 0), 3);
  v_fee     NUMERIC(15,3) := 0;
  v_net     NUMERIC(15,3) := v_gross;
  v_gl_id   UUID;
  v_sys_key TEXT;
BEGIN
  -- 1. Explicit payment_method_id
  IF p_payment_method_id IS NOT NULL THEN
    SELECT pm.*, t.gl_account_id AS tr_gl_account_id, t.is_active AS tr_is_active
    INTO v_pm
    FROM public.payment_methods pm
    LEFT JOIN public.treasuries t ON t.id = pm.treasury_id
    WHERE pm.id = p_payment_method_id
      AND pm.restaurant_id = p_restaurant_id
      AND pm.is_active = true;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'PAYMENT_METHOD_NOT_FOUND: وسيلة الدفع غير موجودة أو غير نشطة في هذا المتجر';
    END IF;
  -- 2. Explicit treasury_id
  ELSIF p_treasury_id IS NOT NULL THEN
    SELECT t.*, a.system_key AS coa_sys_key
    INTO v_tr
    FROM public.treasuries t
    JOIN public.chart_of_accounts a ON a.id = t.gl_account_id
    WHERE t.id = p_treasury_id
      AND t.restaurant_id = p_restaurant_id
      AND t.is_active = true;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'TREASURY_NOT_FOUND: الخزينة/الحساب المصرفي غير موجود أو غير نشط في هذا المتجر';
    END IF;

    RETURN QUERY SELECT
      COALESCE(NULLIF(v_code, ''), LOWER(v_tr.code)),
      NULL::UUID,
      v_tr.id,
      v_tr.gl_account_id,
      COALESCE(v_tr.coa_sys_key, 'TREASURY'),
      false,
      0::NUMERIC(15,3),
      v_gross,
      false,
      false,
      NULL::TEXT,
      NULL::UUID;
    RETURN;
  ELSE
    -- 3. Resolve by normalized payment_method code
    IF v_code IN ('', 'cod') THEN
      v_code := 'cod';
    ELSIF v_code IN ('pos_cash') THEN
      v_code := 'cash';
    ELSIF v_code IN ('ar') THEN
      v_code := 'credit';
    END IF;

    SELECT pm.*, t.gl_account_id AS tr_gl_account_id, t.is_active AS tr_is_active
    INTO v_pm
    FROM public.payment_methods pm
    LEFT JOIN public.treasuries t ON t.id = pm.treasury_id
    WHERE pm.restaurant_id = p_restaurant_id
      AND LOWER(pm.code) = v_code
      AND pm.is_active = true
    LIMIT 1;

    -- Map legacy bank aliases ('card','transfer','lypay','sadad','moamalat') to 'bank' if no dedicated code exists
    IF NOT FOUND AND v_code IN ('card', 'transfer', 'lypay', 'sadad', 'moamalat') THEN
      SELECT pm.*, t.gl_account_id AS tr_gl_account_id, t.is_active AS tr_is_active
      INTO v_pm
      FROM public.payment_methods pm
      LEFT JOIN public.treasuries t ON t.id = pm.treasury_id
      WHERE pm.restaurant_id = p_restaurant_id
        AND LOWER(pm.code) = 'bank'
        AND pm.is_active = true
      LIMIT 1;
    END IF;
  END IF;

  -- If matched a dynamic payment_methods record
  IF v_pm.id IS NOT NULL THEN
    -- Credit / AR
    IF v_pm.method_type = 'credit' OR LOWER(v_pm.code) IN ('credit', 'ar') THEN
      SELECT coa.id, coa.system_key INTO v_coa
      FROM public.chart_of_accounts coa
      WHERE coa.restaurant_id = p_restaurant_id AND coa.system_key = 'AR_CUSTOMERS' AND is_active = true
      LIMIT 1;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'ACCOUNT_NOT_FOUND: حساب الذمم المدينة (1140 AR_CUSTOMERS) غير موجود';
      END IF;
      RETURN QUERY SELECT
        v_pm.code, v_pm.id, NULL::UUID, v_coa.id, v_coa.system_key,
        false, 0::NUMERIC(15,3), v_gross, true, false, NULL::TEXT, NULL::UUID;
      RETURN;
    END IF;

    -- COD
    IF v_pm.method_type = 'cod' OR LOWER(v_pm.code) = 'cod' THEN
      SELECT coa.id, coa.system_key INTO v_coa
      FROM public.chart_of_accounts coa
      WHERE coa.restaurant_id = p_restaurant_id AND coa.system_key = 'COD_RECEIVABLE' AND is_active = true
      LIMIT 1;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'ACCOUNT_NOT_FOUND: حساب ذمم المناديب (1130 COD_RECEIVABLE) غير موجود';
      END IF;
      RETURN QUERY SELECT
        v_pm.code, v_pm.id, NULL::UUID, v_coa.id, v_coa.system_key,
        false, 0::NUMERIC(15,3), v_gross, false, true,
        CASE WHEN p_courier_id IS NOT NULL THEN 'courier' ELSE NULL END,
        p_courier_id;
      RETURN;
    END IF;

    -- Treasury-backed payment method (cash, bank, card, wallet)
    IF v_gross > 0 AND (COALESCE(v_pm.fee_percent, 0) > 0 OR COALESCE(v_pm.fee_min, 0) > 0) THEN
      v_fee := ROUND(v_gross * COALESCE(v_pm.fee_percent, 0) / 100.0, 3);
      IF COALESCE(v_pm.fee_min, 0) > 0 AND v_fee < v_pm.fee_min THEN
        v_fee := ROUND(v_pm.fee_min, 3);
      END IF;
      IF v_pm.fee_max IS NOT NULL AND v_fee > v_pm.fee_max THEN
        v_fee := ROUND(v_pm.fee_max, 3);
      END IF;
      IF v_fee > v_gross THEN
        RAISE EXCEPTION 'GATEWAY_FEE_EXCEEDS_AMOUNT: عمولة بوابة الدفع (%) تتجاوز مبلغ الدفعة (%)', v_fee, v_gross;
      END IF;
      v_net := ROUND(v_gross - v_fee, 3);
    END IF;

    IF COALESCE(v_pm.use_clearing_account, false) AND v_pm.clearing_account_id IS NOT NULL THEN
      SELECT coa.id, coa.system_key INTO v_coa
      FROM public.chart_of_accounts coa
      WHERE coa.id = v_pm.clearing_account_id AND coa.restaurant_id = p_restaurant_id AND coa.is_active = true;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'CLEARING_ACCOUNT_NOT_FOUND: حساب التسوية الوسيط المرتبط بوسيلة الدفع غير نشط';
      END IF;
      RETURN QUERY SELECT
        v_pm.code, v_pm.id, v_pm.treasury_id, v_coa.id, COALESCE(v_coa.system_key, 'PAYMENT_CLEARING'),
        true, v_fee, v_net, false, false, NULL::TEXT, NULL::UUID;
      RETURN;
    END IF;

    IF v_pm.treasury_id IS NULL OR NOT COALESCE(v_pm.tr_is_active, false) THEN
      RAISE EXCEPTION 'INVALID_TREASURY: الخزينة المرتبطة بوسيلة الدفع (%) غير موجودة أو غير نشطة', v_pm.code;
    END IF;

    SELECT coa.id, coa.system_key INTO v_coa
    FROM public.chart_of_accounts coa
    WHERE coa.id = v_pm.tr_gl_account_id AND coa.restaurant_id = p_restaurant_id AND coa.is_active = true;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'ACCOUNT_NOT_FOUND: حساب الأستاذ العام المرتبط بالخزينة غير نشط';
    END IF;

    RETURN QUERY SELECT
      v_pm.code, v_pm.id, v_pm.treasury_id, v_coa.id, COALESCE(v_coa.system_key, 'TREASURY'),
      false, v_fee, v_net, false, false, NULL::TEXT, NULL::UUID;
    RETURN;
  END IF;

  -- 4. Legacy fallback when payment_methods table is not yet seeded for this store
  IF v_code IN ('cash', 'pos_cash') THEN
    v_sys_key := 'CASH';
  ELSIF v_code IN ('bank', 'card', 'transfer', 'lypay', 'sadad', 'moamalat') THEN
    v_sys_key := 'BANK';
  ELSIF v_code IN ('ar', 'credit') THEN
    v_sys_key := 'AR_CUSTOMERS';
  ELSE
    v_sys_key := 'COD_RECEIVABLE';
  END IF;

  SELECT coa.id INTO v_gl_id
  FROM public.chart_of_accounts coa
  WHERE coa.restaurant_id = p_restaurant_id AND coa.system_key = v_sys_key AND is_active = true
  LIMIT 1;

  IF v_gl_id IS NULL THEN
    RAISE EXCEPTION 'ACCOUNT_NOT_FOUND: تعذر إيجاد حساب الأستاذ العام لوسيلة الدفع (%)', v_code;
  END IF;

  RETURN QUERY SELECT
    COALESCE(NULLIF(v_code, ''), 'cod'),
    NULL::UUID,
    NULL::UUID,
    v_gl_id,
    v_sys_key,
    false,
    0::NUMERIC(15,3),
    v_gross,
    (v_sys_key = 'AR_CUSTOMERS'),
    (v_sys_key = 'COD_RECEIVABLE'),
    CASE WHEN v_sys_key = 'COD_RECEIVABLE' AND p_courier_id IS NOT NULL THEN 'courier' ELSE NULL END,
    CASE WHEN v_sys_key = 'COD_RECEIVABLE' THEN p_courier_id ELSE NULL END;
END;
$$;

REVOKE ALL ON FUNCTION public._resolve_sales_payment_channel(UUID, UUID, UUID, TEXT, NUMERIC, UUID) FROM PUBLIC, anon, authenticated;


-- ----------------------------------------------------------------------------
-- PART C: Upgraded post_order_sale_accounting
--         (POS Split Payments, Gateway Fees DR 5250, Clearing DR 1129,
--          3 Delivery Fee Modes, Tax-Ready 2160, AR 1140 & Shift Linking)
-- ----------------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.post_order_sale_accounting(UUID, DATE, TEXT);

CREATE OR REPLACE FUNCTION public.post_order_sale_accounting(
  p_order_id              UUID,
  p_posting_date          DATE    DEFAULT NULL,
  p_collection_channel    TEXT    DEFAULT NULL,
  p_payments              JSONB   DEFAULT NULL,
  p_delivery_fee_mode     TEXT    DEFAULT NULL,
  p_courier_delivery_cost NUMERIC DEFAULT NULL,
  p_shift_id              UUID    DEFAULT NULL,
  p_ar_due_date           DATE    DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ord           RECORD;
  v_zone_mode     TEXT := NULL;
  v_zone_cost     NUMERIC(15,3) := NULL;
  v_oi            RECORD;
  v_shift         RECORD;
  v_post_date     DATE;
  v_inv_number    TEXT;
  v_del_mode      TEXT;
  v_courier_cost  NUMERIC(15,3) := 0;
  v_subtotal      NUMERIC(15,3);
  v_delivery_fee  NUMERIC(15,3);
  v_discount      NUMERIC(15,3);
  v_tax           NUMERIC(15,3);
  v_deposit       NUMERIC(15,3);
  v_net_due       NUMERIC(15,3);
  v_item_cost     NUMERIC(12,4);
  v_item_cogs     NUMERIC(15,3);
  v_total_cogs    NUMERIC(15,3) := 0;
  v_je_lines      JSONB := '[]'::jsonb;
  v_je_res        JSONB;
  v_je_id         UUID;
  v_elem          JSONB;
  v_pay_line_no   SMALLINT := 0;
  v_pay_amt       NUMERIC(15,3);
  v_pay_sum       NUMERIC(15,3) := 0;
  v_total_gw_fee  NUMERIC(15,3) := 0;
  v_ar_total      NUMERIC(15,3) := 0;
  v_cod_total     NUMERIC(15,3) := 0;
  v_paid_now      NUMERIC(15,3) := 0;
  v_ch            RECORD;
  v_first_key     TEXT := NULL;
  v_pay_rows      JSONB := '[]'::jsonb;
  v_pr            JSONB;
  v_channel_str   TEXT;
  v_new_pay_stat  TEXT;
BEGIN
  SELECT * INTO v_ord
  FROM public.orders
  WHERE id = p_order_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ORDER_NOT_FOUND: الطلب غير موجود';
  END IF;

  IF (SELECT auth.uid()) IS NOT NULL AND NOT (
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

  IF v_ord.status = 'cancelled' THEN
    RAISE EXCEPTION 'CANNOT_POST_CANCELLED_ORDER: لا يمكن ترحيل فاتورة لطلب ملغى';
  END IF;

  IF v_ord.status IN ('delivery_failed', 'failed_delivery') THEN
    RAISE EXCEPTION 'CANNOT_POST_FAILED_DELIVERY_ORDER: لا يمكن ترحيل فاتورة لطلب فشل توصيله (%)', v_ord.status;
  END IF;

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

  IF NOT EXISTS (SELECT 1 FROM public.chart_of_accounts WHERE restaurant_id = v_ord.restaurant_id LIMIT 1) THEN
    RAISE EXCEPTION 'COA_NOT_INITIALIZED: يرجى تهيئة دليل الحسابات أولاً بصلاحية المالك أو المدير';
  END IF;

  -- Validate optional cashier shift (must belong to same store & be open)
  IF p_shift_id IS NOT NULL THEN
    SELECT id, status INTO v_shift
    FROM public.cashier_shifts
    WHERE id = p_shift_id AND restaurant_id = v_ord.restaurant_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'SHIFT_NOT_FOUND: الوردية المحددة غير موجودة في هذا المتجر';
    END IF;
    IF v_shift.status <> 'open' THEN
      RAISE EXCEPTION 'SHIFT_NOT_OPEN: لا يمكن ربط مبيعات بوردية كاشير مغلقة';
    END IF;
  END IF;

  v_post_date    := COALESCE(p_posting_date, v_ord.service_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_subtotal     := ROUND(COALESCE(v_ord.subtotal_amount, 0), 3);
  v_delivery_fee := ROUND(COALESCE(v_ord.delivery_fee, 0), 3);
  v_discount     := ROUND(COALESCE(v_ord.discount_amount, 0), 3);
  v_tax          := ROUND(COALESCE(v_ord.tax_amount, 0), 3);
  v_deposit      := ROUND(COALESCE(v_ord.deposit_paid, 0), 3);

  -- Resolve delivery_fee_mode (explicit arg > delivery_zone > order > default 'store_revenue')
  IF v_ord.delivery_zone_id IS NOT NULL THEN
    SELECT delivery_fee_mode, courier_cost INTO v_zone_mode, v_zone_cost
    FROM public.delivery_zones
    WHERE id = v_ord.delivery_zone_id AND restaurant_id = v_ord.restaurant_id;
  END IF;

  v_del_mode := COALESCE(
    NULLIF(btrim(p_delivery_fee_mode), ''),
    CASE WHEN v_ord.delivery_fee_mode <> 'store_revenue' THEN v_ord.delivery_fee_mode ELSE NULL END,
    v_zone_mode,
    'store_revenue'
  );

  IF v_del_mode NOT IN ('store_revenue', 'third_party_courier', 'store_absorbed') THEN
    RAISE EXCEPTION 'INVALID_DELIVERY_FEE_MODE: وضع رسوم التوصيل غير صالح (%) — المسموح: store_revenue, third_party_courier, store_absorbed', v_del_mode;
  END IF;

  IF v_del_mode = 'store_absorbed' THEN
    IF v_delivery_fee > 0 THEN
      RAISE EXCEPTION 'INVALID_ABSORBED_DELIVERY_FEE: وضع التوصيل المجاني على حساب المتجر (store_absorbed) يتطلب أن تكون رسوم التوصيل على الزبون صفراً (الحالي: %)', v_delivery_fee;
    END IF;
    v_courier_cost := ROUND(COALESCE(p_courier_delivery_cost, NULLIF(v_ord.courier_delivery_cost, 0), v_zone_cost, 0), 3);
    IF v_courier_cost < 0 THEN
      RAISE EXCEPTION 'INVALID_COURIER_COST: تكلفة المندوب لا يمكن أن تكون سالبة';
    END IF;
  ELSIF v_del_mode = 'third_party_courier' THEN
    v_courier_cost := v_delivery_fee;
  ELSE
    v_courier_cost := 0;
  END IF;

  -- Calculate net receivable/collected = subtotal + delivery + tax - discount - deposit
  v_net_due := ROUND(v_subtotal + v_delivery_fee + v_tax - v_discount - v_deposit, 3);
  IF v_net_due < 0 THEN
    RAISE EXCEPTION 'INVALID_ORDER_AMOUNTS: صافي المستحق على الطلب سالب (%)', v_net_due;
  END IF;

  v_inv_number := public.next_accounting_number(
    v_ord.restaurant_id, 'INV', EXTRACT(YEAR FROM v_post_date)::INTEGER
  );

  -- 1. Build Debit lines for Payments / Receivables (Split or Single Channel)
  IF p_payments IS NOT NULL AND jsonb_typeof(p_payments) = 'array' AND jsonb_array_length(p_payments) > 0 THEN
    FOR v_elem IN SELECT value FROM jsonb_array_elements(p_payments)
    LOOP
      v_pay_line_no := v_pay_line_no + 1;
      v_pay_amt := ROUND(COALESCE((v_elem->>'amount')::NUMERIC, 0), 3);
      IF v_pay_amt <= 0 THEN
        RAISE EXCEPTION 'INVALID_PAYMENT_LINE: مبلغ سطر الدفع رقم % يجب أن يكون أكبر من صفر', v_pay_line_no;
      END IF;

      SELECT * INTO v_ch
      FROM public._resolve_sales_payment_channel(
        v_ord.restaurant_id,
        NULLIF(v_elem->>'payment_method_id', '')::UUID,
        NULLIF(v_elem->>'treasury_id', '')::UUID,
        v_elem->>'payment_method',
        v_pay_amt,
        v_ord.courier_id
      );

      v_pay_sum      := ROUND(v_pay_sum + v_pay_amt, 3);
      v_total_gw_fee := ROUND(v_total_gw_fee + v_ch.gateway_fee, 3);
      IF v_first_key IS NULL THEN v_first_key := v_ch.system_key; END IF;

      IF v_ch.is_ar THEN
        v_ar_total := ROUND(v_ar_total + v_pay_amt, 3);
      ELSIF v_ch.is_cod THEN
        v_cod_total := ROUND(v_cod_total + v_pay_amt, 3);
      ELSE
        v_paid_now := ROUND(v_paid_now + v_pay_amt, 3);
      END IF;

      IF v_ch.net_amount > 0 THEN
        v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
          'account_id', v_ch.gl_account_id,
          'debit', v_ch.net_amount,
          'credit', 0,
          'party_type', v_ch.party_type,
          'party_id', v_ch.party_id,
          'memo', 'تحصيل/استحقاق (' || v_ch.payment_method_code || ') — فاتورة ' || v_inv_number
        ));
      END IF;

      IF v_ch.gateway_fee > 0 THEN
        v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
          'system_key', 'OPEX_BANK_FEES',
          'debit', v_ch.gateway_fee,
          'credit', 0,
          'memo', 'عمولة بوابة دفع (' || v_ch.payment_method_code || ') — فاتورة ' || v_inv_number
        ));
      END IF;

      v_pay_rows := v_pay_rows || jsonb_build_array(jsonb_build_object(
        'line_no', v_pay_line_no,
        'payment_method', v_ch.payment_method_code,
        'payment_method_id', v_ch.payment_method_id,
        'treasury_id', v_ch.treasury_id,
        'gl_account_id', v_ch.gl_account_id,
        'gross_amount', v_pay_amt,
        'gateway_fee', v_ch.gateway_fee,
        'net_amount', v_ch.net_amount,
        'is_clearing', v_ch.is_clearing,
        'reference_no', btrim(COALESCE(v_elem->>'reference_no', ''))
      ));
    END LOOP;

    IF v_pay_sum <> v_net_due THEN
      RAISE EXCEPTION 'PAYMENT_SPLIT_MISMATCH: مجموع الدفعات المجزأة (%) لا يطابق صافي المستحق على الفاتورة (%)', v_pay_sum, v_net_due;
    END IF;
  ELSE
    -- Single-channel path (100% backwards compatible)
    v_channel_str := LOWER(COALESCE(NULLIF(btrim(p_collection_channel), ''), v_ord.payment_method, 'cod'));
    IF v_net_due > 0 THEN
      SELECT * INTO v_ch
      FROM public._resolve_sales_payment_channel(
        v_ord.restaurant_id, NULL, NULL, v_channel_str, v_net_due, v_ord.courier_id
      );

      v_first_key    := v_ch.system_key;
      v_total_gw_fee := v_ch.gateway_fee;

      IF v_ch.is_ar THEN
        v_ar_total := v_net_due;
      ELSIF v_ch.is_cod THEN
        v_cod_total := v_net_due;
      ELSE
        v_paid_now := v_net_due;
      END IF;

      IF v_ch.net_amount > 0 THEN
        v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
          'account_id', v_ch.gl_account_id,
          'debit', v_ch.net_amount,
          'credit', 0,
          'party_type', v_ch.party_type,
          'party_id', v_ch.party_id,
          'memo', 'تحصيل/استحقاق فاتورة مبيعات ' || v_inv_number
        ));
      END IF;

      IF v_ch.gateway_fee > 0 THEN
        v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
          'system_key', 'OPEX_BANK_FEES',
          'debit', v_ch.gateway_fee,
          'credit', 0,
          'memo', 'عمولة بوابة دفع (' || v_ch.payment_method_code || ') — فاتورة ' || v_inv_number
        ));
      END IF;

      v_pay_rows := v_pay_rows || jsonb_build_array(jsonb_build_object(
        'line_no', 1,
        'payment_method', v_ch.payment_method_code,
        'payment_method_id', v_ch.payment_method_id,
        'treasury_id', v_ch.treasury_id,
        'gl_account_id', v_ch.gl_account_id,
        'gross_amount', v_net_due,
        'gateway_fee', v_ch.gateway_fee,
        'net_amount', v_ch.net_amount,
        'is_clearing', v_ch.is_clearing,
        'reference_no', ''
      ));
    END IF;
  END IF;

  -- 2. Deposit & Sales Discount Debits
  IF v_deposit > 0 AND v_ord.deposit_journal_entry_id IS NOT NULL THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'CUSTOMER_DEPOSITS',
      'debit', v_deposit,
      'credit', 0,
      'memo', 'تسوية عربون زبون لفاتورة ' || v_inv_number
    ));
  END IF;

  IF v_discount > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'SALES_DISCOUNTS',
      'debit', v_discount,
      'credit', 0,
      'memo', 'خصم مبيعات / كوبون لفاتورة ' || v_inv_number
    ));
  END IF;

  -- 3. Gross Sales Revenue Credit (4100 — never reduced by gateway fees!)
  IF v_subtotal > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'SALES_REVENUE',
      'debit', 0,
      'credit', v_subtotal,
      'memo', 'إيراد مبيعات فاتورة ' || v_inv_number
    ));
  END IF;

  -- 4. Flexible Delivery Fee Accounting (3 Approved Modes)
  IF v_del_mode = 'store_revenue' AND v_delivery_fee > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'DELIVERY_REVENUE',
      'debit', 0,
      'credit', v_delivery_fee,
      'memo', 'إيراد توصيل فاتورة ' || v_inv_number
    ));
  ELSIF v_del_mode = 'third_party_courier' AND v_delivery_fee > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'COURIER_PAYABLE',
      'debit', 0,
      'credit', v_delivery_fee,
      'party_type', CASE WHEN v_ord.courier_id IS NOT NULL THEN 'courier' ELSE NULL END,
      'party_id', v_ord.courier_id,
      'memo', 'رسوم توصيل مستحقة للمندوب (شركة توصيل خارجية) — ' || v_inv_number
    ));
  ELSIF v_del_mode = 'store_absorbed' AND v_courier_cost > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(
      jsonb_build_object(
        'system_key', 'OPEX_PACKAGING',
        'debit', v_courier_cost,
        'credit', 0,
        'memo', 'مصروف توصيل مجاني على حساب المتجر — ' || v_inv_number
      ),
      jsonb_build_object(
        'system_key', 'COURIER_PAYABLE',
        'debit', 0,
        'credit', v_courier_cost,
        'party_type', CASE WHEN v_ord.courier_id IS NOT NULL THEN 'courier' ELSE NULL END,
        'party_id', v_ord.courier_id,
        'memo', 'استحقاق أجرة توصيل للمندوب (توصيل مجاني) — ' || v_inv_number
      )
    );
  END IF;

  -- 5. Tax-Ready Line (Libya 0% exempt by default; posts to 2160 if tax_amount > 0)
  IF v_tax > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'SALES_TAX_PAYABLE',
      'debit', 0,
      'credit', v_tax,
      'memo', 'ضريبة مبيعات مستحقة — فاتورة ' || v_inv_number
    ));
  END IF;

  -- 6. IAS 2 Perpetual COGS Calculation (skip is_dynamic variants, stamp per-row total_cost)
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

  -- 7. Post Balanced Double-Entry Journal Entry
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
  v_je_id := (v_je_res->>'journal_entry_id')::UUID;

  -- 8. Persist Normalized order_payments Rows
  FOR v_pr IN SELECT value FROM jsonb_array_elements(v_pay_rows)
  LOOP
    INSERT INTO public.order_payments (
      restaurant_id, order_id, shift_id, line_no,
      payment_method, payment_method_id, treasury_id, gl_account_id,
      gross_amount, gateway_fee, net_amount, is_clearing, reference_no
    )
    VALUES (
      v_ord.restaurant_id, v_ord.id, p_shift_id, (v_pr->>'line_no')::SMALLINT,
      v_pr->>'payment_method',
      NULLIF(v_pr->>'payment_method_id', '')::UUID,
      NULLIF(v_pr->>'treasury_id', '')::UUID,
      (v_pr->>'gl_account_id')::UUID,
      (v_pr->>'gross_amount')::NUMERIC(15,3),
      (v_pr->>'gateway_fee')::NUMERIC(15,3),
      (v_pr->>'net_amount')::NUMERIC(15,3),
      COALESCE((v_pr->>'is_clearing')::BOOLEAN, false),
      COALESCE(v_pr->>'reference_no', '')
    );
  END LOOP;

  -- Determine payment_status
  IF v_ar_total = 0 AND v_cod_total = 0 THEN
    v_new_pay_stat := 'paid';
  ELSIF v_paid_now > 0 THEN
    v_new_pay_stat := 'partial';
  ELSE
    v_new_pay_stat := v_ord.payment_status;
  END IF;

  -- 9. Lock invoice_number, JE, delivery_fee_mode, AR & shift_id onto orders
  UPDATE public.orders
  SET invoice_number         = v_inv_number,
      sales_journal_entry_id = v_je_id,
      delivery_fee_mode      = v_del_mode,
      courier_delivery_cost  = v_courier_cost,
      shift_id               = COALESCE(p_shift_id, shift_id),
      ar_paid_amount         = 0,
      ar_balance_due         = v_ar_total,
      ar_due_date            = CASE WHEN v_ar_total > 0 THEN COALESCE(p_ar_due_date, v_post_date + 30) ELSE NULL END,
      payment_status         = v_new_pay_stat
  WHERE id = v_ord.id;

  RETURN jsonb_build_object(
    'ok', true,
    'order_id', v_ord.id,
    'invoice_number', v_inv_number,
    'journal_entry_id', v_je_id,
    'entry_number', v_je_res->>'entry_number',
    'revenue_subtotal', v_subtotal,
    'delivery_fee', v_delivery_fee,
    'delivery_fee_mode', v_del_mode,
    'courier_delivery_cost', v_courier_cost,
    'discount_amount', v_discount,
    'tax_amount', v_tax,
    'net_due', v_net_due,
    'gateway_fees_total', v_total_gw_fee,
    'ar_balance_due', v_ar_total,
    'cod_amount', v_cod_total,
    'cogs_total', v_total_cogs,
    'debit_account', v_first_key,
    'payments_count', jsonb_array_length(v_pay_rows)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.post_order_sale_accounting(UUID, DATE, TEXT, JSONB, TEXT, NUMERIC, UUID, DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_order_sale_accounting(UUID, DATE, TEXT, JSONB, TEXT, NUMERIC, UUID, DATE) TO authenticated;


-- ----------------------------------------------------------------------------
-- PART D: Upgraded settle_courier_cod_accounting
--         (Dynamic Treasuries + Netting GL 2140 COURIER_PAYABLE)
-- ----------------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.settle_courier_cod_accounting(UUID, UUID, UUID[], TEXT, DATE, TEXT, TEXT);

CREATE OR REPLACE FUNCTION public.settle_courier_cod_accounting(
  p_restaurant_id          UUID,
  p_courier_id             UUID,
  p_order_ids              UUID[],
  p_payment_method         TEXT    DEFAULT 'cash',
  p_settlement_date        DATE    DEFAULT NULL,
  p_notes                  TEXT    DEFAULT '',
  p_idempotency_key        TEXT    DEFAULT NULL,
  p_payment_method_id      UUID    DEFAULT NULL,
  p_treasury_id            UUID    DEFAULT NULL,
  p_deduct_courier_payable BOOLEAN DEFAULT false
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_existing        RECORD;
  v_courier         RECORD;
  v_ord             RECORD;
  v_ch              RECORD;
  v_ord_cod_je      NUMERIC(15,3);
  v_ord_net         NUMERIC(15,3);
  v_ord_cp          NUMERIC(15,3);
  v_total_cod       NUMERIC(15,3) := 0;
  v_total_cp_deduct NUMERIC(15,3) := 0;
  v_net_received    NUMERIC(15,3) := 0;
  v_order_count     INTEGER := 0;
  v_set_date        DATE := COALESCE(p_settlement_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_set_id          UUID := gen_random_uuid();
  v_set_number      TEXT;
  v_je_lines        JSONB := '[]'::jsonb;
  v_je_res          JSONB;
BEGIN
  IF (SELECT auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager', 'cashier']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تصفية عهدة المناديب تتطلب صلاحية موظف مخوّل';
  END IF;

  IF p_order_ids IS NULL OR array_length(p_order_ids, 1) IS NULL THEN
    RAISE EXCEPTION 'NO_ORDERS: يجب تحديد طلب واحد على الأقل للتصفية';
  END IF;

  IF p_idempotency_key IS NOT NULL THEN
    SELECT id, settlement_number, total_cod_amount, courier_fee_deducted, net_received, orders_count, journal_entry_id
    INTO v_existing
    FROM public.courier_settlements
    WHERE restaurant_id = p_restaurant_id AND idempotency_key = p_idempotency_key
    LIMIT 1;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'settlement_id', v_existing.id,
        'settlement_number', v_existing.settlement_number,
        'total_cod_amount', v_existing.total_cod_amount,
        'courier_fee_deducted', COALESCE(v_existing.courier_fee_deducted, 0),
        'net_received', COALESCE(v_existing.net_received, v_existing.total_cod_amount),
        'orders_count', v_existing.orders_count,
        'journal_entry_id', v_existing.journal_entry_id
      );
    END IF;
  END IF;

  SELECT id, full_name AS name INTO v_courier
  FROM public.couriers
  WHERE id = p_courier_id AND restaurant_id = p_restaurant_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'COURIER_NOT_FOUND: المندوب غير موجود';
  END IF;

  -- Lock & validate all target orders
  FOR v_ord IN
    SELECT * FROM public.orders
    WHERE id = ANY(p_order_ids) AND restaurant_id = p_restaurant_id
    ORDER BY id
    FOR UPDATE
  LOOP
    IF v_ord.courier_id IS DISTINCT FROM p_courier_id THEN
      RAISE EXCEPTION 'COURIER_MISMATCH: الطلب #% غير مسند لهذا المندوب', v_ord.display_number;
    END IF;
    IF v_ord.status IN ('cancelled', 'delivery_failed', 'failed_delivery') THEN
      RAISE EXCEPTION 'ORDER_CLOSED_FOR_SETTLEMENT: لا يمكن تصفية عهدة طلب ملغى أو فاشل التوصيل (#%)', v_ord.display_number;
    END IF;
    IF v_ord.sales_journal_entry_id IS NULL THEN
      RAISE EXCEPTION 'ORDER_NOT_POSTED: الطلب #% لم يتم ترحيل فاتورته محاسبياً بعد', v_ord.display_number;
    END IF;
    IF v_ord.cod_settled THEN
      RAISE EXCEPTION 'ORDER_ALREADY_SETTLED: عهدة الطلب #% تمت تصفيتها مسبقاً', v_ord.display_number;
    END IF;

    -- Authoritative COD_RECEIVABLE debit on the posted sales JE
    SELECT COALESCE(SUM(jl.debit), 0) INTO v_ord_cod_je
    FROM public.journal_lines jl
    JOIN public.journal_entries je ON je.id = jl.journal_entry_id
    JOIN public.chart_of_accounts a ON a.id = jl.account_id
    WHERE jl.journal_entry_id = v_ord.sales_journal_entry_id
      AND je.restaurant_id = p_restaurant_id
      AND je.status = 'posted'
      AND a.restaurant_id = p_restaurant_id
      AND a.system_key = 'COD_RECEIVABLE'
      AND jl.debit > 0;

    IF v_ord_cod_je <= 0 THEN
      RAISE EXCEPTION 'NOT_COD_POSTED: الطلب #% لم يُرحّل على ذمة المناديب (COD_RECEIVABLE) أو تم عكس قيده', v_ord.display_number;
    END IF;

    v_ord_net := GREATEST(0, ROUND(v_ord_cod_je + COALESCE(v_ord.cod_receivable_adjustment, 0), 3));
    v_total_cod := ROUND(v_total_cod + v_ord_net, 3);

    -- Optional: deduct COURIER_PAYABLE (2140) accrued on these orders (third_party_courier / store_absorbed)
    IF COALESCE(p_deduct_courier_payable, false) THEN
      SELECT COALESCE(SUM(jl.credit), 0) INTO v_ord_cp
      FROM public.journal_lines jl
      JOIN public.journal_entries je ON je.id = jl.journal_entry_id
      JOIN public.chart_of_accounts a ON a.id = jl.account_id
      WHERE jl.journal_entry_id = v_ord.sales_journal_entry_id
        AND je.restaurant_id = p_restaurant_id
        AND je.status = 'posted'
        AND a.restaurant_id = p_restaurant_id
        AND a.system_key = 'COURIER_PAYABLE'
        AND jl.credit > 0;

      v_total_cp_deduct := ROUND(v_total_cp_deduct + v_ord_cp, 3);
    END IF;

    v_order_count := v_order_count + 1;
  END LOOP;

  IF v_order_count <> array_length(p_order_ids, 1) THEN
    RAISE EXCEPTION 'ORDER_NOT_FOUND: بعض الطلبات المحددة غير موجودة في هذا المتجر';
  END IF;
  IF v_total_cod <= 0 THEN
    RAISE EXCEPTION 'ZERO_COD_AMOUNT: إجمالي العهدة القابل للتصفية يساوي صفراً';
  END IF;

  v_net_received := ROUND(v_total_cod - v_total_cp_deduct, 3);
  IF v_net_received < 0 THEN
    RAISE EXCEPTION 'COURIER_PAYABLE_EXCEEDS_COD: مستحقات التوصيل للمندوب (%) تتجاوز إجمالي العهدة (%)', v_total_cp_deduct, v_total_cod;
  END IF;

  -- Resolve destination treasury dynamically (zero hardcoding; legacy 'cash' defaults to MAIN_CASH for courier settlement if no treasury specified)
  IF p_treasury_id IS NULL AND p_payment_method_id IS NULL AND LOWER(COALESCE(p_payment_method, 'cash')) = 'cash' THEN
    SELECT id INTO p_treasury_id
    FROM public.treasuries
    WHERE restaurant_id = p_restaurant_id AND code = 'MAIN_CASH' AND is_active = true
    LIMIT 1;
  END IF;

  SELECT * INTO v_ch
  FROM public._resolve_sales_payment_channel(
    p_restaurant_id,
    p_payment_method_id,
    p_treasury_id,
    COALESCE(NULLIF(btrim(p_payment_method), ''), 'cash'),
    v_net_received,
    p_courier_id
  );

  IF v_ch.is_ar OR v_ch.is_cod THEN
    RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: لا يمكن تصفية عهدة المندوب على حساب ذمم أو COD';
  END IF;

  v_set_number := public.next_accounting_number(
    p_restaurant_id, 'CODS', EXTRACT(YEAR FROM v_set_date)::INTEGER
  );

  -- Build balanced settlement JE
  IF v_net_received > 0 THEN
    IF v_ch.net_amount > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
        'account_id', v_ch.gl_account_id,
        'debit', v_ch.net_amount,
        'credit', 0,
        'party_type', 'courier',
        'party_id', p_courier_id,
        'memo', 'توريد صافي عهدة المندوب — ' || v_courier.name
      ));
    END IF;
    IF v_ch.gateway_fee > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
        'system_key', 'OPEX_BANK_FEES',
        'debit', v_ch.gateway_fee,
        'credit', 0,
        'memo', 'عمولة توريد إلكتروني لعهدة المندوب — ' || v_set_number
      ));
    END IF;
  END IF;

  IF v_total_cp_deduct > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'COURIER_PAYABLE',
      'debit', v_total_cp_deduct,
      'credit', 0,
      'party_type', 'courier',
      'party_id', p_courier_id,
      'memo', 'خصم مستحقات توصيل المندوب (2140) — ' || v_set_number
    ));
  END IF;

  v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
    'system_key', 'COD_RECEIVABLE',
    'debit', 0,
    'credit', v_total_cod,
    'party_type', 'courier',
    'party_id', p_courier_id,
    'memo', 'إقفال عهدة تحصيل COD — ' || v_set_number
  ));

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    v_set_date,
    'cod_settlement',
    'تصفية عهدة مندوب ' || v_set_number || ' — ' || v_courier.name || ' (' || v_order_count || ' طلبات)',
    v_je_lines,
    'courier_settlements',
    v_set_id,
    CASE WHEN p_idempotency_key IS NOT NULL THEN 'JE:' || p_idempotency_key ELSE NULL END
  );

  INSERT INTO public.courier_settlements (
    id, restaurant_id, courier_id, settled_by, orders_count,
    total_cod_amount, courier_fee_deducted, net_received,
    notes, settlement_number, payment_method, payment_method_id, treasury_id,
    journal_entry_id, idempotency_key
  )
  VALUES (
    v_set_id, p_restaurant_id, p_courier_id, (SELECT auth.uid()), v_order_count,
    v_total_cod, v_total_cp_deduct, v_net_received,
    COALESCE(btrim(p_notes), ''), v_set_number, v_ch.payment_method_code,
    v_ch.payment_method_id, v_ch.treasury_id,
    (v_je_res->>'journal_entry_id')::UUID, p_idempotency_key
  );

  UPDATE public.orders
  SET cod_settled       = true,
      cod_settlement_id = v_set_id,
      payment_status    = CASE WHEN COALESCE(ar_balance_due, 0) > 0 THEN 'partial' ELSE 'paid' END
  WHERE id = ANY(p_order_ids) AND restaurant_id = p_restaurant_id;

  RETURN jsonb_build_object(
    'ok', true,
    'settlement_id', v_set_id,
    'settlement_number', v_set_number,
    'orders_count', v_order_count,
    'total_cod_amount', v_total_cod,
    'courier_fee_deducted', v_total_cp_deduct,
    'net_received', v_net_received,
    'treasury_id', v_ch.treasury_id,
    'journal_entry_id', v_je_res->>'journal_entry_id',
    'entry_number', v_je_res->>'entry_number'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.settle_courier_cod_accounting(UUID, UUID, UUID[], TEXT, DATE, TEXT, TEXT, UUID, UUID, BOOLEAN) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.settle_courier_cod_accounting(UUID, UUID, UUID[], TEXT, DATE, TEXT, TEXT, UUID, UUID, BOOLEAN) TO authenticated, service_role;


-- ----------------------------------------------------------------------------
-- PART E: Customers AR Subledger & AR Aging (1140 AR_CUSTOMERS)
-- ----------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.record_customer_ar_payment(
  p_restaurant_id     UUID,
  p_order_id          UUID,
  p_amount            NUMERIC,
  p_payment_method    TEXT    DEFAULT 'cash',
  p_payment_date      DATE    DEFAULT NULL,
  p_payment_method_id UUID    DEFAULT NULL,
  p_treasury_id       UUID    DEFAULT NULL,
  p_shift_id          UUID    DEFAULT NULL,
  p_reference_no      TEXT    DEFAULT '',
  p_notes             TEXT    DEFAULT '',
  p_idempotency_key   TEXT    DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_existing   RECORD;
  v_ord        RECORD;
  v_shift      RECORD;
  v_ch         RECORD;
  v_amt        NUMERIC(15,3) := ROUND(COALESCE(p_amount, 0), 3);
  v_date       DATE := COALESCE(p_payment_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_idem       TEXT := NULLIF(btrim(COALESCE(p_idempotency_key, '')), '');
  v_pay_id     UUID := gen_random_uuid();
  v_rcp_num    TEXT;
  v_je_lines   JSONB := '[]'::jsonb;
  v_je_res     JSONB;
  v_new_paid   NUMERIC(15,3);
  v_new_bal    NUMERIC(15,3);
BEGIN
  IF (SELECT auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager','cashier']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تحصيل ذمم الزبائن يتطلب صلاحية موظف مخوّل';
  END IF;

  IF v_amt <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: مبلغ التحصيل يجب أن يكون أكبر من صفر';
  END IF;

  IF v_idem IS NOT NULL THEN
    SELECT id, receipt_number, amount, journal_entry_id
    INTO v_existing
    FROM public.customer_payments
    WHERE restaurant_id = p_restaurant_id AND idempotency_key = v_idem
    LIMIT 1;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'payment_id', v_existing.id,
        'receipt_number', v_existing.receipt_number,
        'amount', v_existing.amount,
        'journal_entry_id', v_existing.journal_entry_id
      );
    END IF;
  END IF;

  SELECT * INTO v_ord
  FROM public.orders
  WHERE id = p_order_id AND restaurant_id = p_restaurant_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ORDER_NOT_FOUND: الفاتورة/الطلب غير موجود في هذا المتجر';
  END IF;

  IF v_ord.sales_journal_entry_id IS NULL THEN
    RAISE EXCEPTION 'ORDER_NOT_POSTED: يجب ترحيل الفاتورة محاسبياً قبل تسجيل تحصيل ذمم عليها';
  END IF;

  IF COALESCE(v_ord.ar_balance_due, 0) <= 0 THEN
    RAISE EXCEPTION 'NO_AR_BALANCE: لا يوجد رصيد ذمم مدينة مفتوح على هذه الفاتورة';
  END IF;

  IF v_amt > v_ord.ar_balance_due THEN
    RAISE EXCEPTION 'PAYMENT_EXCEEDS_AR: مبلغ التحصيل (%) يتجاوز رصيد الذمم المتبقي على الفاتورة (%)', v_amt, v_ord.ar_balance_due;
  END IF;

  IF p_shift_id IS NOT NULL THEN
    SELECT id, status INTO v_shift
    FROM public.cashier_shifts
    WHERE id = p_shift_id AND restaurant_id = p_restaurant_id;
    IF NOT FOUND OR v_shift.status <> 'open' THEN
      RAISE EXCEPTION 'SHIFT_NOT_OPEN: الوردية المحددة غير موجودة أو مغلقة';
    END IF;
  END IF;

  SELECT * INTO v_ch
  FROM public._resolve_sales_payment_channel(
    p_restaurant_id,
    p_payment_method_id,
    p_treasury_id,
    COALESCE(NULLIF(btrim(p_payment_method), ''), 'cash'),
    v_amt,
    NULL
  );

  IF v_ch.is_ar OR v_ch.is_cod THEN
    RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: لا يمكن سداد ذمم مدينة بوسيلة دفع آجل أو COD';
  END IF;

  v_rcp_num := public.next_accounting_number(p_restaurant_id, 'RCP', EXTRACT(YEAR FROM v_date)::INTEGER);

  IF v_ch.net_amount > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'account_id', v_ch.gl_account_id,
      'debit', v_ch.net_amount,
      'credit', 0,
      'memo', 'تحصيل ذمم زبون (' || v_ch.payment_method_code || ') — سند ' || v_rcp_num
    ));
  END IF;

  IF v_ch.gateway_fee > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'OPEX_BANK_FEES',
      'debit', v_ch.gateway_fee,
      'credit', 0,
      'memo', 'عمولة بوابة دفع تحصيل ذمم — ' || v_rcp_num
    ));
  END IF;

  v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
    'system_key', 'AR_CUSTOMERS',
    'debit', 0,
    'credit', v_amt,
    'party_type', 'customer',
    'memo', 'تسوية ذمم مدينة فاتورة ' || COALESCE(v_ord.invoice_number, v_ord.display_number::text) || ' — ' || v_rcp_num
  ));

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    v_date,
    'ar_payment',
    'سند قبض ذمم مدينة ' || v_rcp_num || ' — ' || COALESCE(v_ord.customer_name, 'زبون') || ' (فاتورة ' || COALESCE(v_ord.invoice_number, '#' || v_ord.display_number) || ')',
    v_je_lines,
    'customer_payments',
    v_pay_id,
    CASE WHEN v_idem IS NOT NULL THEN 'ARP:' || v_idem ELSE 'ARP:' || v_pay_id::text END
  );

  INSERT INTO public.customer_payments (
    id, restaurant_id, receipt_number, order_id,
    customer_name, customer_phone, shift_id, payment_date,
    payment_method, payment_method_id, treasury_id, gl_account_id,
    amount, gateway_fee, net_amount, is_clearing,
    reference_no, notes, journal_entry_id, idempotency_key, created_by
  )
  VALUES (
    v_pay_id, p_restaurant_id, v_rcp_num, v_ord.id,
    COALESCE(v_ord.customer_name, ''), COALESCE(v_ord.customer_phone, ''), p_shift_id, v_date,
    v_ch.payment_method_code, v_ch.payment_method_id, v_ch.treasury_id, v_ch.gl_account_id,
    v_amt, v_ch.gateway_fee, v_ch.net_amount, v_ch.is_clearing,
    btrim(COALESCE(p_reference_no, '')), btrim(COALESCE(p_notes, '')),
    (v_je_res->>'journal_entry_id')::UUID, v_idem, (SELECT auth.uid())
  );

  v_new_paid := ROUND(COALESCE(v_ord.ar_paid_amount, 0) + v_amt, 3);
  v_new_bal  := ROUND(v_ord.ar_balance_due - v_amt, 3);

  UPDATE public.orders
  SET ar_paid_amount = v_new_paid,
      ar_balance_due = v_new_bal,
      payment_status = CASE
                         WHEN v_new_bal = 0 AND (COALESCE(cod_settled, false) OR LOWER(COALESCE(payment_method, '')) <> 'cod') THEN 'paid'
                         ELSE 'partial'
                       END
  WHERE id = v_ord.id;

  RETURN jsonb_build_object(
    'ok', true,
    'payment_id', v_pay_id,
    'receipt_number', v_rcp_num,
    'order_id', v_ord.id,
    'amount', v_amt,
    'gateway_fee', v_ch.gateway_fee,
    'net_amount', v_ch.net_amount,
    'remaining_ar_balance', v_new_bal,
    'journal_entry_id', v_je_res->>'journal_entry_id',
    'entry_number', v_je_res->>'entry_number'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.record_customer_ar_payment(UUID, UUID, NUMERIC, TEXT, DATE, UUID, UUID, UUID, TEXT, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_customer_ar_payment(UUID, UUID, NUMERIC, TEXT, DATE, UUID, UUID, UUID, TEXT, TEXT, TEXT) TO authenticated;

-- AR Aging Report (0-30, 31-60, 61-90, 90+ days + exact GL 1140 reconciliation)
CREATE OR REPLACE FUNCTION public.get_ar_aging_report(
  p_restaurant_id UUID,
  p_as_of_date    DATE DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_as_of       DATE := COALESCE(p_as_of_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_b_0_30      NUMERIC(15,3) := 0;
  v_b_31_60     NUMERIC(15,3) := 0;
  v_b_61_90     NUMERIC(15,3) := 0;
  v_b_90_plus   NUMERIC(15,3) := 0;
  v_overdue     NUMERIC(15,3) := 0;
  v_sub_total   NUMERIC(15,3) := 0;
  v_gl_balance  NUMERIC(15,3) := 0;
  v_items       JSONB := '[]'::jsonb;
  v_row         RECORD;
BEGIN
  IF (SELECT auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager','cashier']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تقرير أعمار الذمم المدينة يتطلب صلاحية موظف مخوّل';
  END IF;

  FOR v_row IN
    SELECT
      o.id AS order_id,
      o.invoice_number,
      o.display_number,
      o.customer_name,
      o.customer_phone,
      je.posting_date AS invoice_date,
      o.ar_due_date,
      o.ar_balance_due,
      GREATEST(0, (v_as_of - je.posting_date)) AS age_days,
      CASE WHEN o.ar_due_date IS NOT NULL AND v_as_of > o.ar_due_date
           THEN (v_as_of - o.ar_due_date) ELSE 0 END AS days_overdue
    FROM public.orders o
    JOIN public.journal_entries je ON je.id = o.sales_journal_entry_id
    WHERE o.restaurant_id = p_restaurant_id
      AND o.ar_balance_due > 0
      AND je.status = 'posted'
      AND je.posting_date <= v_as_of
    ORDER BY je.posting_date ASC, o.id ASC
  LOOP
    v_sub_total := ROUND(v_sub_total + v_row.ar_balance_due, 3);

    IF v_row.age_days <= 30 THEN
      v_b_0_30 := ROUND(v_b_0_30 + v_row.ar_balance_due, 3);
    ELSIF v_row.age_days <= 60 THEN
      v_b_31_60 := ROUND(v_b_31_60 + v_row.ar_balance_due, 3);
    ELSIF v_row.age_days <= 90 THEN
      v_b_61_90 := ROUND(v_b_61_90 + v_row.ar_balance_due, 3);
    ELSE
      v_b_90_plus := ROUND(v_b_90_plus + v_row.ar_balance_due, 3);
    END IF;

    IF v_row.days_overdue > 0 THEN
      v_overdue := ROUND(v_overdue + v_row.ar_balance_due, 3);
    END IF;

    v_items := v_items || jsonb_build_array(jsonb_build_object(
      'order_id', v_row.order_id,
      'invoice_number', v_row.invoice_number,
      'display_number', v_row.display_number,
      'customer_name', v_row.customer_name,
      'customer_phone', v_row.customer_phone,
      'invoice_date', v_row.invoice_date,
      'ar_due_date', v_row.ar_due_date,
      'ar_balance_due', v_row.ar_balance_due,
      'age_days', v_row.age_days,
      'days_overdue', v_row.days_overdue,
      'bucket', CASE
        WHEN v_row.age_days <= 30 THEN '0_30'
        WHEN v_row.age_days <= 60 THEN '31_60'
        WHEN v_row.age_days <= 90 THEN '61_90'
        ELSE '90_plus'
      END
    ));
  END LOOP;

  -- Reconcile against GL 1140 AR_CUSTOMERS as of v_as_of
  SELECT COALESCE(ROUND(SUM(jl.debit - jl.credit), 3), 0)
  INTO v_gl_balance
  FROM public.journal_lines jl
  JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE je.restaurant_id = p_restaurant_id
    AND je.status = 'posted'
    AND je.posting_date <= v_as_of
    AND a.restaurant_id = p_restaurant_id
    AND a.system_key = 'AR_CUSTOMERS';

  RETURN jsonb_build_object(
    'ok', true,
    'as_of_date', v_as_of,
    'buckets', jsonb_build_object(
      '0_30', v_b_0_30,
      '31_60', v_b_31_60,
      '61_90', v_b_61_90,
      '90_plus', v_b_90_plus
    ),
    'overdue_total', v_overdue,
    'subledger_total', v_sub_total,
    'gl_ar_balance', v_gl_balance,
    'variance', ROUND(v_sub_total - v_gl_balance, 3),
    'open_invoices_count', jsonb_array_length(v_items),
    'items', v_items
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_ar_aging_report(UUID, DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_ar_aging_report(UUID, DATE) TO authenticated;


-- ----------------------------------------------------------------------------
-- PART F: Cashier Shifts & Z-Report Close (1111 POS_DRAWER -> 1110 MAIN_CASH)
-- ----------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.open_cashier_shift(
  p_restaurant_id      UUID,
  p_cashier_name       TEXT    DEFAULT '',
  p_opening_float      NUMERIC DEFAULT 0,
  p_drawer_treasury_id UUID    DEFAULT NULL,
  p_notes              TEXT    DEFAULT '',
  p_idempotency_key    TEXT    DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_existing   RECORD;
  v_drawer     RECORD;
  v_float      NUMERIC(15,3) := ROUND(COALESCE(p_opening_float, 0), 3);
  v_idem       TEXT := NULLIF(btrim(COALESCE(p_idempotency_key, '')), '');
  v_name       TEXT := COALESCE(NULLIF(btrim(p_cashier_name), ''), 'كاشير');
  v_today      DATE := (now() AT TIME ZONE 'Africa/Tripoli')::DATE;
  v_shift_num  TEXT;
  v_shift_id   UUID;
BEGIN
  IF (SELECT auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager','cashier']) THEN
    RAISE EXCEPTION 'FORBIDDEN: فتح وردية الكاشير يتطلب صلاحية موظف مخوّل';
  END IF;

  IF v_float < 0 THEN
    RAISE EXCEPTION 'INVALID_OPENING_FLOAT: عهدة بداية الوردية لا يمكن أن تكون سالبة';
  END IF;

  IF v_idem IS NOT NULL THEN
    SELECT id, shift_number, opening_float, drawer_treasury_id, status
    INTO v_existing
    FROM public.cashier_shifts
    WHERE restaurant_id = p_restaurant_id AND open_idempotency_key = v_idem
    LIMIT 1;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'shift_id', v_existing.id,
        'shift_number', v_existing.shift_number,
        'opening_float', v_existing.opening_float,
        'drawer_treasury_id', v_existing.drawer_treasury_id,
        'status', v_existing.status
      );
    END IF;
  END IF;

  IF p_drawer_treasury_id IS NOT NULL THEN
    SELECT * INTO v_drawer
    FROM public.treasuries
    WHERE id = p_drawer_treasury_id AND restaurant_id = p_restaurant_id AND is_active = true;
  ELSE
    SELECT * INTO v_drawer
    FROM public.treasuries
    WHERE restaurant_id = p_restaurant_id
      AND is_active = true
      AND (code = 'POS_DRAWER' OR treasury_type = 'cash_drawer')
    ORDER BY CASE WHEN code = 'POS_DRAWER' THEN 0 ELSE 1 END, sort_order ASC
    LIMIT 1;
  END IF;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'DRAWER_TREASURY_NOT_FOUND: لم يتم العثور على خزينة درج الكاشير النشطة (POS_DRAWER)';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.cashier_shifts
    WHERE restaurant_id = p_restaurant_id
      AND drawer_treasury_id = v_drawer.id
      AND status = 'open'
  ) THEN
    RAISE EXCEPTION 'SHIFT_ALREADY_OPEN: توجد وردية مفتوحة حالياً على درج الكاشير (%) — يرجى إغلاقها أولاً', v_drawer.name_ar;
  END IF;

  v_shift_num := public.next_accounting_number(p_restaurant_id, 'SHF', EXTRACT(YEAR FROM v_today)::INTEGER);

  INSERT INTO public.cashier_shifts (
    restaurant_id, shift_number, status, cashier_name,
    opened_by, drawer_treasury_id, opening_float, expected_cash,
    notes, open_idempotency_key
  )
  VALUES (
    p_restaurant_id, v_shift_num, 'open', v_name,
    (SELECT auth.uid()), v_drawer.id, v_float, v_float,
    btrim(COALESCE(p_notes, '')), v_idem
  )
  RETURNING id INTO v_shift_id;

  RETURN jsonb_build_object(
    'ok', true,
    'shift_id', v_shift_id,
    'shift_number', v_shift_num,
    'drawer_treasury_id', v_drawer.id,
    'drawer_code', v_drawer.code,
    'opening_float', v_float,
    'status', 'open'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.open_cashier_shift(UUID, TEXT, NUMERIC, UUID, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.open_cashier_shift(UUID, TEXT, NUMERIC, UUID, TEXT, TEXT) TO authenticated;


CREATE OR REPLACE FUNCTION public.close_cashier_shift(
  p_shift_id               UUID,
  p_counted_cash           NUMERIC,
  p_closing_float_retained NUMERIC DEFAULT 0,
  p_sweep_treasury_id      UUID    DEFAULT NULL,
  p_closing_date           DATE    DEFAULT NULL,
  p_received_by_name       TEXT    DEFAULT '',
  p_notes                  TEXT    DEFAULT '',
  p_idempotency_key        TEXT    DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_shift          RECORD;
  v_drawer         RECORD;
  v_sweep_tr_rec   RECORD;
  v_sweep_tr_dest  UUID := NULL;
  v_counted        NUMERIC(15,3) := ROUND(COALESCE(p_counted_cash, -1), 3);
  v_retained       NUMERIC(15,3) := ROUND(COALESCE(p_closing_float_retained, 0), 3);
  v_close_date     DATE := COALESCE(p_closing_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_idem           TEXT := NULLIF(btrim(COALESCE(p_idempotency_key, '')), '');
  v_cash_sales     NUMERIC(15,3) := 0;
  v_non_cash_sales NUMERIC(15,3) := 0;
  v_ar_cash        NUMERIC(15,3) := 0;
  v_cash_refunds   NUMERIC(15,3) := 0;
  v_expected_cash  NUMERIC(15,3) := 0;
  v_variance       NUMERIC(15,3) := 0;
  v_abs_var        NUMERIC(15,3) := 0;
  v_sweep_amt      NUMERIC(15,3) := 0;
  v_var_je_id      UUID := NULL;
  v_var_je_res     JSONB := NULL;
  v_sweep_res      JSONB := NULL;
  v_sweep_tr_id    UUID := NULL;
  v_audit_id       UUID;
BEGIN
  SELECT * INTO v_shift
  FROM public.cashier_shifts
  WHERE id = p_shift_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'SHIFT_NOT_FOUND: الوردية غير موجودة';
  END IF;

  IF (SELECT auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(v_shift.restaurant_id, ARRAY['owner','manager','cashier']) THEN
    RAISE EXCEPTION 'FORBIDDEN: إغلاق وردية الكاشير يتطلب صلاحية موظف مخوّل';
  END IF;

  -- Idempotent replay if already closed with the same idempotency_key
  IF v_shift.status = 'closed' THEN
    IF v_idem IS NOT NULL AND v_shift.close_idempotency_key = v_idem THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'shift_id', v_shift.id,
        'shift_number', v_shift.shift_number,
        'expected_cash', v_shift.expected_cash,
        'counted_cash', v_shift.counted_cash,
        'variance', v_shift.variance,
        'sweep_amount', v_shift.sweep_amount,
        'variance_journal_entry_id', v_shift.variance_journal_entry_id,
        'sweep_transfer_id', v_shift.sweep_transfer_id
      );
    END IF;
    RAISE EXCEPTION 'SHIFT_ALREADY_CLOSED: الوردية (%) مغلقة مسبقاً', COALESCE(v_shift.shift_number, v_shift.id::text);
  END IF;

  IF v_counted < 0 THEN
    RAISE EXCEPTION 'INVALID_COUNTED_CASH: المبلغ المعدود في الدرج لا يمكن أن يكون سالباً';
  END IF;

  IF v_retained < 0 OR v_retained > v_counted THEN
    RAISE EXCEPTION 'INVALID_CLOSING_FLOAT: الرصيد المحتفظ به في الدرج (%) يجب أن يكون بين 0 والمبلغ المعدود (%)', v_retained, v_counted;
  END IF;

  SELECT * INTO v_drawer
  FROM public.treasuries
  WHERE id = v_shift.drawer_treasury_id AND restaurant_id = v_shift.restaurant_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'DRAWER_TREASURY_NOT_FOUND: خزينة درج الكاشير المرتبطة بالوردية غير موجودة';
  END IF;

  -- Authoritative server-side shift totals
  SELECT
    COALESCE(ROUND(SUM(CASE WHEN op.gl_account_id = v_drawer.gl_account_id THEN op.net_amount ELSE 0 END), 3), 0),
    COALESCE(ROUND(SUM(CASE WHEN op.gl_account_id <> v_drawer.gl_account_id THEN op.gross_amount ELSE 0 END), 3), 0)
  INTO v_cash_sales, v_non_cash_sales
  FROM public.order_payments op
  WHERE op.restaurant_id = v_shift.restaurant_id
    AND op.shift_id = v_shift.id;

  SELECT COALESCE(ROUND(SUM(cp.net_amount), 3), 0)
  INTO v_ar_cash
  FROM public.customer_payments cp
  WHERE cp.restaurant_id = v_shift.restaurant_id
    AND cp.shift_id = v_shift.id
    AND cp.gl_account_id = v_drawer.gl_account_id;

  v_expected_cash := ROUND(v_shift.opening_float + v_cash_sales + v_ar_cash - v_cash_refunds, 3);
  v_variance      := ROUND(v_counted - v_expected_cash, 3);

  -- 1. Post Cash Shortage / Overage Variance Journal Entry (5115 CASH_SHORT_OVER)
  IF v_variance <> 0 THEN
    v_abs_var := ABS(v_variance);
    IF v_variance < 0 THEN
      -- Shortage: DR 5115 CASH_SHORT_OVER / CR 1111 POS_DRAWER
      v_var_je_res := public.post_journal_entry(
        v_shift.restaurant_id,
        v_close_date,
        'shift_variance',
        'عجز صندوق وردية كاشير ' || COALESCE(v_shift.shift_number, '') || ' — ' || v_shift.cashier_name,
        jsonb_build_array(
          jsonb_build_object(
            'system_key', 'CASH_SHORT_OVER', 'debit', v_abs_var, 'credit', 0,
            'memo', 'عجز نقدية وردية ' || COALESCE(v_shift.shift_number, '')
          ),
          jsonb_build_object(
            'account_id', v_drawer.gl_account_id, 'debit', 0, 'credit', v_abs_var,
            'memo', 'تسوية عجز درج الكاشير — ' || COALESCE(v_shift.shift_number, '')
          )
        ),
        'cashier_shifts',
        v_shift.id,
        'SHIFT_VAR:' || v_shift.id::TEXT
      );
    ELSE
      -- Overage: DR 1111 POS_DRAWER / CR 5115 CASH_SHORT_OVER
      v_var_je_res := public.post_journal_entry(
        v_shift.restaurant_id,
        v_close_date,
        'shift_variance',
        'فائض صندوق وردية كاشير ' || COALESCE(v_shift.shift_number, '') || ' — ' || v_shift.cashier_name,
        jsonb_build_array(
          jsonb_build_object(
            'account_id', v_drawer.gl_account_id, 'debit', v_abs_var, 'credit', 0,
            'memo', 'إثبات فائض درج الكاشير — ' || COALESCE(v_shift.shift_number, '')
          ),
          jsonb_build_object(
            'system_key', 'CASH_SHORT_OVER', 'debit', 0, 'credit', v_abs_var,
            'memo', 'فائض نقدية وردية ' || COALESCE(v_shift.shift_number, '')
          )
        ),
        'cashier_shifts',
        v_shift.id,
        'SHIFT_VAR:' || v_shift.id::TEXT
      );
    END IF;
    v_var_je_id := (v_var_je_res->>'journal_entry_id')::UUID;
  END IF;

  -- 2. Automatic Shift Sweep (1111 POS_DRAWER -> 1110 MAIN_CASH or chosen treasury)
  v_sweep_amt := ROUND(v_counted - v_retained, 3);
  IF v_sweep_amt > 0 THEN
    IF p_sweep_treasury_id IS NOT NULL THEN
      SELECT * INTO v_sweep_tr_rec
      FROM public.treasuries
      WHERE id = p_sweep_treasury_id AND restaurant_id = v_shift.restaurant_id AND is_active = true;
    ELSE
      SELECT * INTO v_sweep_tr_rec
      FROM public.treasuries
      WHERE restaurant_id = v_shift.restaurant_id AND code = 'MAIN_CASH' AND is_active = true
      LIMIT 1;
    END IF;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'SWEEP_TREASURY_NOT_FOUND: الخزينة الرئيسية المستلمة لترحيل الوردية غير موجودة أو غير نشطة';
    END IF;

    v_sweep_res := public.post_treasury_transfer(
      v_shift.restaurant_id,
      v_drawer.id,
      v_sweep_tr_rec.id,
      v_sweep_amt,
      v_close_date,
      'shift_sweep',
      btrim(COALESCE(p_received_by_name, '')),
      COALESCE(v_shift.shift_number, ''),
      'ترحيل صافي وردية ' || COALESCE(v_shift.shift_number, '') || ' — ' || v_shift.cashier_name,
      'SHIFT_SWEEP:' || v_shift.id::TEXT
    );
    v_sweep_tr_dest := v_sweep_tr_rec.id;
    v_sweep_tr_id := (v_sweep_res->>'transfer_id')::UUID;
  END IF;

  -- 3. Lock shift row as closed (immutable after this UPDATE)
  UPDATE public.cashier_shifts
  SET status                    = 'closed',
      closed_at                 = now(),
      closed_by                 = (SELECT auth.uid()),
      cash_sales_total          = v_cash_sales,
      non_cash_sales_total      = v_non_cash_sales,
      ar_cash_collections       = v_ar_cash,
      cash_refunds_total        = v_cash_refunds,
      expected_cash             = v_expected_cash,
      counted_cash              = v_counted,
      variance                  = v_variance,
      closing_float_retained    = v_retained,
      sweep_amount              = v_sweep_amt,
      sweep_treasury_id         = v_sweep_tr_rec.id,
      variance_journal_entry_id = v_var_je_id,
      sweep_transfer_id         = v_sweep_tr_id,
      notes                     = CASE WHEN btrim(COALESCE(p_notes, '')) <> '' THEN btrim(p_notes) ELSE notes END,
      close_idempotency_key     = v_idem
  WHERE id = v_shift.id;

  -- 4. Write Immutable Z_REPORT_CLOSE Audit Snapshot
  INSERT INTO public.audit_logs (
    restaurant_id, actor_user_id, entity_table, entity_id, action, new_data, reason
  )
  VALUES (
    v_shift.restaurant_id,
    (SELECT auth.uid()),
    'cashier_shifts',
    v_shift.id,
    'INSERT',
    jsonb_build_object(
      'event', 'Z_REPORT_CLOSE',
      'shift_number', v_shift.shift_number,
      'cashier_name', v_shift.cashier_name,
      'closing_date', v_close_date,
      'opening_float', v_shift.opening_float,
      'cash_sales_total', v_cash_sales,
      'non_cash_sales_total', v_non_cash_sales,
      'ar_cash_collections', v_ar_cash,
      'expected_cash', v_expected_cash,
      'counted_cash', v_counted,
      'variance', v_variance,
      'closing_float_retained', v_retained,
      'sweep_amount', v_sweep_amt,
      'variance_journal_entry_id', v_var_je_id,
      'sweep_transfer_id', v_sweep_tr_id
    ),
    'إغلاق وردية ' || COALESCE(v_shift.shift_number, '') || ' — متوقع: ' || v_expected_cash || ' · معدود: ' || v_counted || ' · فرق: ' || v_variance || ' · ترحيل: ' || v_sweep_amt
  )
  RETURNING id INTO v_audit_id;

  RETURN jsonb_build_object(
    'ok', true,
    'shift_id', v_shift.id,
    'shift_number', v_shift.shift_number,
    'opening_float', v_shift.opening_float,
    'cash_sales_total', v_cash_sales,
    'non_cash_sales_total', v_non_cash_sales,
    'ar_cash_collections', v_ar_cash,
    'expected_cash', v_expected_cash,
    'counted_cash', v_counted,
    'variance', v_variance,
    'closing_float_retained', v_retained,
    'sweep_amount', v_sweep_amt,
    'variance_journal_entry_id', v_var_je_id,
    'sweep_transfer_id', v_sweep_tr_id,
    'sweep_journal_entry_id', CASE WHEN v_sweep_res IS NOT NULL THEN v_sweep_res->>'journal_entry_id' ELSE NULL END,
    'audit_log_id', v_audit_id
  );
END;
$$;

REVOKE ALL ON FUNCTION public.close_cashier_shift(UUID, NUMERIC, NUMERIC, UUID, DATE, TEXT, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.close_cashier_shift(UUID, NUMERIC, NUMERIC, UUID, DATE, TEXT, TEXT, TEXT) TO authenticated;
