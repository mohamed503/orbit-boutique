-- ============================================================================
-- Orbit Suite — Migration 007 (S06):
-- Automated IFRS / IAS 2 Posting for Sales, COGS, Returns, Exchanges,
-- Courier COD Settlements, Operating Expenses & Physical Inventory Adjustments
--
-- Execution Order:
--   core.sql -> store.sql -> 001 -> 002 -> 003 -> 004 -> 005 -> 006 -> 007
--
-- Guarantees:
--   1. Non-deletable sequential numbering:
--        INV-YYYY-000001 (Sales Invoices)
--        CN-YYYY-000001  (Credit Notes / Returns & Exchanges)
--        CODS-YYYY-000001 (Courier COD Settlements)
--        EXP-YYYY-000001 (Operating Expenses)
--        ADJ-YYYY-000001 (Inventory Physical Count Adjustments)
--   2. Exact Perpetual IAS 2 Inventory Valuation == General Ledger 1200
--      across sales, restocked returns, damaged returns, exchanges, and counts.
--   3. Strict idempotency, immutability after posting, zero anon access,
--      RBAC enforcement, and multi-tenant RLS isolation.
-- ============================================================================

BEGIN;

-- ============================================================================
-- 1. SCHEMA EXTENSIONS & IMMUTABILITY GUARDS ON OPERATIONAL DOCUMENTS
-- ============================================================================

-- 1A. orders: sequential invoice number + sales JE link + COD settlement tracking
ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS invoice_number         TEXT,
  ADD COLUMN IF NOT EXISTS sales_journal_entry_id UUID REFERENCES public.journal_entries(id) ON DELETE RESTRICT,
  ADD COLUMN IF NOT EXISTS cod_settled            BOOLEAN NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS cod_settlement_id      UUID REFERENCES public.courier_settlements(id) ON DELETE RESTRICT;

CREATE UNIQUE INDEX IF NOT EXISTS uq_orders_restaurant_invoice_number
  ON public.orders (restaurant_id, invoice_number)
  WHERE invoice_number IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_orders_cod_unsettled
  ON public.orders (restaurant_id, courier_id, cod_settled)
  WHERE sales_journal_entry_id IS NOT NULL AND cod_settled = false;

CREATE OR REPLACE FUNCTION public.guard_posted_order_invoice()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF OLD.sales_journal_entry_id IS NOT NULL OR OLD.invoice_number IS NOT NULL THEN
      RAISE EXCEPTION 'IMMUTABLE_POSTED_INVOICE: لا يمكن حذف فاتورة مبيعات مرحّلة (%)', COALESCE(OLD.invoice_number, OLD.id::TEXT);
    END IF;
    RETURN OLD;
  END IF;

  IF TG_OP = 'UPDATE' AND OLD.sales_journal_entry_id IS NOT NULL THEN
    IF NEW.invoice_number         IS DISTINCT FROM OLD.invoice_number
       OR NEW.sales_journal_entry_id IS DISTINCT FROM OLD.sales_journal_entry_id
       OR NEW.subtotal_amount     IS DISTINCT FROM OLD.subtotal_amount
       OR NEW.delivery_fee        IS DISTINCT FROM OLD.delivery_fee
       OR NEW.discount_amount     IS DISTINCT FROM OLD.discount_amount
       OR NEW.total_amount        IS DISTINCT FROM OLD.total_amount
    THEN
      RAISE EXCEPTION 'IMMUTABLE_POSTED_INVOICE: لا يمكن تعديل مبالغ أو رقم فاتورة مبيعات مرحّلة (%) — استخدم إشعاراً دائناً', OLD.invoice_number;
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_orders_posted_invoice_guard ON public.orders;
CREATE TRIGGER trg_orders_posted_invoice_guard
  BEFORE UPDATE OR DELETE ON public.orders
  FOR EACH ROW EXECUTE FUNCTION public.guard_posted_order_invoice();

-- 1B. returns: sequential credit note number + JE link + mode
ALTER TABLE public.returns
  ADD COLUMN IF NOT EXISTS credit_note_number TEXT,
  ADD COLUMN IF NOT EXISTS return_mode        TEXT NOT NULL DEFAULT 'return'
    CHECK (return_mode IN ('return', 'exchange')),
  ADD COLUMN IF NOT EXISTS journal_entry_id   UUID REFERENCES public.journal_entries(id) ON DELETE RESTRICT,
  ADD COLUMN IF NOT EXISTS idempotency_key    TEXT;

CREATE UNIQUE INDEX IF NOT EXISTS uq_returns_credit_note_number
  ON public.returns (restaurant_id, credit_note_number)
  WHERE credit_note_number IS NOT NULL;

CREATE UNIQUE INDEX IF NOT EXISTS uq_returns_idempotency
  ON public.returns (restaurant_id, idempotency_key)
  WHERE idempotency_key IS NOT NULL;

CREATE OR REPLACE FUNCTION public.guard_posted_credit_note()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
  IF OLD.journal_entry_id IS NOT NULL THEN
    RAISE EXCEPTION 'IMMUTABLE_CREDIT_NOTE: لا يمكن تعديل أو حذف إشعار دائن مرحّل (%)', COALESCE(OLD.credit_note_number, OLD.id::TEXT);
  END IF;
  RETURN COALESCE(NEW, OLD);
END;
$$;

DROP TRIGGER IF EXISTS trg_returns_credit_note_guard ON public.returns;
CREATE TRIGGER trg_returns_credit_note_guard
  BEFORE UPDATE OR DELETE ON public.returns
  FOR EACH ROW EXECUTE FUNCTION public.guard_posted_credit_note();

-- 1C. courier_settlements: settlement number + method + JE link + idempotency
ALTER TABLE public.courier_settlements
  ADD COLUMN IF NOT EXISTS settlement_number TEXT,
  ADD COLUMN IF NOT EXISTS payment_method    TEXT NOT NULL DEFAULT 'cash'
    CHECK (payment_method IN ('cash', 'bank')),
  ADD COLUMN IF NOT EXISTS journal_entry_id  UUID REFERENCES public.journal_entries(id) ON DELETE RESTRICT,
  ADD COLUMN IF NOT EXISTS idempotency_key   TEXT;

CREATE UNIQUE INDEX IF NOT EXISTS uq_courier_settlements_number
  ON public.courier_settlements (restaurant_id, settlement_number)
  WHERE settlement_number IS NOT NULL;

CREATE UNIQUE INDEX IF NOT EXISTS uq_courier_settlements_idempotency
  ON public.courier_settlements (restaurant_id, idempotency_key)
  WHERE idempotency_key IS NOT NULL;

CREATE OR REPLACE FUNCTION public.guard_posted_cod_settlement()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
  IF OLD.journal_entry_id IS NOT NULL THEN
    RAISE EXCEPTION 'IMMUTABLE_COD_SETTLEMENT: لا يمكن تعديل أو حذف تصفية عهدة مندوب مرحّلة (%)', COALESCE(OLD.settlement_number, OLD.id::TEXT);
  END IF;
  RETURN COALESCE(NEW, OLD);
END;
$$;

DROP TRIGGER IF EXISTS trg_courier_settlements_guard ON public.courier_settlements;
CREATE TRIGGER trg_courier_settlements_guard
  BEFORE UPDATE OR DELETE ON public.courier_settlements
  FOR EACH ROW EXECUTE FUNCTION public.guard_posted_cod_settlement();

-- 1D. operating_expenses: expense number + payment method + COA key + JE link
ALTER TABLE public.operating_expenses
  ADD COLUMN IF NOT EXISTS expense_number     TEXT,
  ADD COLUMN IF NOT EXISTS payment_method     TEXT NOT NULL DEFAULT 'cash'
    CHECK (payment_method IN ('cash', 'bank')),
  ADD COLUMN IF NOT EXISTS account_system_key TEXT NOT NULL DEFAULT 'OPEX_GENERAL',
  ADD COLUMN IF NOT EXISTS journal_entry_id   UUID REFERENCES public.journal_entries(id) ON DELETE RESTRICT,
  ADD COLUMN IF NOT EXISTS idempotency_key    TEXT;

CREATE UNIQUE INDEX IF NOT EXISTS uq_operating_expenses_number
  ON public.operating_expenses (restaurant_id, expense_number)
  WHERE expense_number IS NOT NULL;

CREATE UNIQUE INDEX IF NOT EXISTS uq_operating_expenses_idempotency
  ON public.operating_expenses (restaurant_id, idempotency_key)
  WHERE idempotency_key IS NOT NULL;

CREATE OR REPLACE FUNCTION public.guard_posted_expense()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
  IF OLD.journal_entry_id IS NOT NULL THEN
    RAISE EXCEPTION 'IMMUTABLE_EXPENSE: لا يمكن تعديل أو حذف مصروف تشغيلي مرحّل (%)', COALESCE(OLD.expense_number, OLD.id::TEXT);
  END IF;
  RETURN COALESCE(NEW, OLD);
END;
$$;

DROP TRIGGER IF EXISTS trg_operating_expenses_guard ON public.operating_expenses;
CREATE TRIGGER trg_operating_expenses_guard
  BEFORE UPDATE OR DELETE ON public.operating_expenses
  FOR EACH ROW EXECUTE FUNCTION public.guard_posted_expense();

-- 1E. inventory_adjustments: physical count variances & shrinkage/surplus (IAS 2)
CREATE TABLE IF NOT EXISTS public.inventory_adjustments (
  id                UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id     UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  adjustment_number TEXT NOT NULL,
  adjustment_date   DATE NOT NULL,
  variant_id        UUID NOT NULL REFERENCES public.product_variants(id) ON DELETE RESTRICT,
  system_qty        INTEGER NOT NULL CHECK (system_qty >= 0),
  counted_qty       INTEGER NOT NULL CHECK (counted_qty >= 0),
  qty_delta         INTEGER NOT NULL CHECK (qty_delta <> 0),
  unit_cost         NUMERIC(12,4) NOT NULL CHECK (unit_cost >= 0),
  total_cost        NUMERIC(14,2) NOT NULL CHECK (total_cost >= 0),
  reason            TEXT NOT NULL DEFAULT '',
  journal_entry_id  UUID REFERENCES public.journal_entries(id) ON DELETE RESTRICT,
  idempotency_key   TEXT,
  created_by        UUID DEFAULT auth.uid(),
  created_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT uq_inv_adj_number UNIQUE (restaurant_id, adjustment_number)
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_inv_adj_idempotency
  ON public.inventory_adjustments (restaurant_id, idempotency_key)
  WHERE idempotency_key IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_inv_adj_rest_date
  ON public.inventory_adjustments (restaurant_id, adjustment_date DESC, created_at DESC);

CREATE OR REPLACE FUNCTION public.guard_inv_adjustment_immutable()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
  RAISE EXCEPTION 'IMMUTABLE_INVENTORY_ADJUSTMENT: لا يمكن تعديل أو حذف تسوية جرد مرحّلة (%)', OLD.adjustment_number;
END;
$$;

DROP TRIGGER IF EXISTS trg_inv_adjustments_immutable ON public.inventory_adjustments;
CREATE TRIGGER trg_inv_adjustments_immutable
  BEFORE UPDATE OR DELETE ON public.inventory_adjustments
  FOR EACH ROW EXECUTE FUNCTION public.guard_inv_adjustment_immutable();

-- ============================================================================
-- 2. RPC A: POST ORDER SALE ACCOUNTING (المبيعات + COGS + INV-YYYY-000001)
-- ============================================================================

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
  v_net_due     NUMERIC(14,2);
  v_item_cost   NUMERIC(12,4);
  v_item_cogs   NUMERIC(14,2);
  v_total_cogs  NUMERIC(14,2) := 0;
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

  IF NOT public.has_restaurant_role(v_ord.restaurant_id, ARRAY['owner', 'manager', 'cashier']) THEN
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
  v_inv_number := public.next_accounting_number(
    v_ord.restaurant_id, 'INV', EXTRACT(YEAR FROM v_post_date)::INTEGER
  );

  -- Calculate net receivable/collected = subtotal + delivery - discount - deposit
  v_net_due := ROUND(
    COALESCE(v_ord.subtotal_amount, 0)
    + COALESCE(v_ord.delivery_fee, 0)
    - COALESCE(v_ord.discount_amount, 0)
    - COALESCE(v_ord.deposit_paid, 0),
    2
  );

  IF v_net_due < 0 THEN
    RAISE EXCEPTION 'INVALID_ORDER_AMOUNTS: صافي المستحق على الطلب سالب (%)', v_net_due;
  END IF;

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

  IF COALESCE(v_ord.deposit_paid, 0) > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'CUSTOMER_DEPOSITS',
      'debit', ROUND(v_ord.deposit_paid, 2),
      'credit', 0,
      'memo', 'تسوية عربون زبون لفاتورة ' || v_inv_number
    ));
  END IF;

  IF COALESCE(v_ord.discount_amount, 0) > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'SALES_DISCOUNTS',
      'debit', ROUND(v_ord.discount_amount, 2),
      'credit', 0,
      'memo', 'خصم مبيعات / كوبون لفاتورة ' || v_inv_number
    ));
  END IF;

  IF COALESCE(v_ord.subtotal_amount, 0) > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'SALES_REVENUE',
      'debit', 0,
      'credit', ROUND(v_ord.subtotal_amount, 2),
      'memo', 'إيراد مبيعات فاتورة ' || v_inv_number
    ));
  END IF;

  IF COALESCE(v_ord.delivery_fee, 0) > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'DELIVERY_REVENUE',
      'debit', 0,
      'credit', ROUND(v_ord.delivery_fee, 2),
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
        WHEN COALESCE(v_oi.current_avg_cost, 0) > 0 AND ABS(v_oi.current_avg_cost - v_oi.unit_cost_snapshot) < 0.01
          THEN v_oi.current_avg_cost
        ELSE COALESCE(v_oi.unit_cost_snapshot, 0)
      END;

      IF v_oi.unit_cost_snapshot IS DISTINCT FROM ROUND(v_item_cost, 2) THEN
        UPDATE public.order_items
        SET unit_cost_snapshot = ROUND(v_item_cost, 2)
        WHERE id = v_oi.id;
      END IF;

      v_item_cogs := ROUND(v_oi.quantity * v_item_cost, 2);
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

-- ============================================================================
-- 3. RPC B: POST RETURN OR EXCHANGE ACCOUNTING (مرتجعات واستبدال + CN-YYYY-000001)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.post_return_or_exchange_accounting(
  p_order_item_id       UUID,
  p_mode                TEXT,        -- 'return' | 'exchange'
  p_qty                 INTEGER,
  p_restock             BOOLEAN DEFAULT true,
  p_exchange_variant_id UUID DEFAULT NULL,
  p_refund_method       TEXT DEFAULT 'cash', -- 'cash' | 'bank' | 'cod' | 'ar'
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
  v_existing      RECORD;
  v_oi            RECORD;
  v_ord           RECORD;
  v_ret_var       RECORD;
  v_exc_var       RECORD;
  v_remaining     INTEGER;
  v_first_lock    UUID;
  v_second_lock   UUID;
  v_post_date     DATE;
  v_cn_number     TEXT;
  v_return_id     UUID := gen_random_uuid();
  v_ret_price     NUMERIC(14,2) := 0;
  v_ret_cost      NUMERIC(14,2) := 0;
  v_exc_price     NUMERIC(14,2) := 0;
  v_exc_cost      NUMERIC(14,2) := 0;
  v_price_diff    NUMERIC(14,2) := 0;
  v_new_qty       INTEGER;
  v_new_avg       NUMERIC(12,4);
  v_exc_new_qty   INTEGER;
  v_settle_key    TEXT;
  v_party_type    TEXT := NULL;
  v_party_id      UUID := NULL;
  v_je_lines      JSONB := '[]'::jsonb;
  v_je_res        JSONB;
  v_entry_type    TEXT;
  v_ret_unit_cost NUMERIC(12,4);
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

  -- Deterministic lock order on variants to prevent deadlocks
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

  v_post_date := COALESCE(p_posting_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);

  -- Settlement account resolution
  IF LOWER(COALESCE(p_refund_method, 'cash')) = 'bank' THEN
    v_settle_key := 'BANK';
  ELSIF LOWER(COALESCE(p_refund_method, 'cash')) = 'cod' THEN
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

  v_ret_price     := ROUND(p_qty * v_oi.unit_price, 2);
  v_ret_unit_cost := COALESCE(NULLIF(v_oi.unit_cost_snapshot, 0), v_ret_var.moving_avg_cost, 0);
  v_ret_cost      := ROUND(p_qty * v_ret_unit_cost, 2);

  -- Restock returned variant (if salable) using IAS 2 moving average
  IF p_restock AND v_ret_var.id IS NOT NULL THEN
    v_new_qty := v_ret_var.stock_qty + p_qty;
    v_new_avg := ROUND(((v_ret_var.stock_qty * v_ret_var.moving_avg_cost) + v_ret_cost) / v_new_qty, 4);

    UPDATE public.product_variants
    SET stock_qty       = v_new_qty,
        moving_avg_cost = v_new_avg,
        cost_price      = ROUND(v_new_avg, 2),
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

    IF v_ret_cost > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(
        jsonb_build_object(
          'system_key', 'INVENTORY', 'debit', v_ret_cost, 'credit', 0,
          'memo', 'إعادة بضاعة للمخزون بالتكلفة التاريخية (IAS 2) — ' || v_cn_number
        ),
        jsonb_build_object(
          'system_key', 'COGS', 'debit', 0, 'credit', v_ret_cost,
          'memo', 'عكس تكلفة البضاعة المرتجعة — ' || v_cn_number
        )
      );
    END IF;
  END IF;

  IF p_mode = 'return' THEN
    v_entry_type := 'sales_return';
    v_je_lines := v_je_lines || jsonb_build_array(
      jsonb_build_object(
        'system_key', 'SALES_RETURNS', 'debit', v_ret_price, 'credit', 0,
        'memo', 'مردودات مبيعات — إشعار دائن ' || v_cn_number
      ),
      jsonb_build_object(
        'system_key', v_settle_key, 'debit', 0, 'credit', v_ret_price,
        'party_type', v_party_type, 'party_id', v_party_id,
        'memo', 'رد قيمة المرتجع للزبون — ' || v_cn_number
      )
    );
  ELSE
    -- EXCHANGE MODE: deduct replacement variant + book COGS + book price difference
    v_entry_type := 'exchange';

    SELECT * INTO v_exc_var
    FROM public.product_variants
    WHERE id = p_exchange_variant_id AND restaurant_id = v_ord.restaurant_id;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'EXCHANGE_VARIANT_NOT_FOUND: الصنف البديل غير موجود في هذا المتجر';
    END IF;
    IF v_exc_var.stock_qty < p_qty THEN
      RAISE EXCEPTION 'INSUFFICIENT_STOCK: الرصيد المتوفر للصنف البديل (%) أقل من الكمية المطلوبة (%)', v_exc_var.stock_qty, p_qty;
    END IF;

    v_exc_price   := ROUND(p_qty * v_exc_var.price, 2);
    v_exc_cost    := ROUND(p_qty * v_exc_var.moving_avg_cost, 2);
    v_exc_new_qty := v_exc_var.stock_qty - p_qty;

    UPDATE public.product_variants
    SET stock_qty  = v_exc_new_qty,
        updated_at = now()
    WHERE id = v_exc_var.id;

    INSERT INTO public.stock_movements (
      restaurant_id, variant_id, movement_type, qty_delta, balance_after,
      unit_cost, total_cost, avg_cost_after, ref_order_id, ref_table, ref_id, note
    )
    VALUES (
      v_ord.restaurant_id, v_exc_var.id, 'EXCHANGE_OUT', -p_qty, v_exc_new_qty,
      v_exc_var.moving_avg_cost, -v_exc_cost, v_exc_var.moving_avg_cost,
      v_ord.id, 'returns', v_return_id,
      'صرف بديل استبدال ' || v_cn_number
    );

    IF v_exc_cost > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(
        jsonb_build_object(
          'system_key', 'COGS', 'debit', v_exc_cost, 'credit', 0,
          'memo', 'تكلفة الصنف البديل في الاستبدال (IAS 2) — ' || v_cn_number
        ),
        jsonb_build_object(
          'system_key', 'INVENTORY', 'debit', 0, 'credit', v_exc_cost,
          'memo', 'صرف الصنف البديل من المخزون — ' || v_cn_number
        )
      );
    END IF;

    v_price_diff := ROUND(v_exc_price - v_ret_price, 2);
    IF v_price_diff > 0 THEN
      -- Customer pays upgrade difference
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
    ELSIF v_price_diff < 0 THEN
      -- Refund downgrade difference to customer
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
    END IF;
  END IF;

  -- Post journal entry if there is any financial impact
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

  -- Record return/exchange header
  INSERT INTO public.returns (
    id, restaurant_id, order_id, status, reason, refund_amount, restocked,
    items, processed_by, credit_note_number, return_mode, journal_entry_id, idempotency_key
  )
  VALUES (
    v_return_id, v_ord.restaurant_id, v_ord.id, 'completed',
    COALESCE(btrim(p_reason), ''),
    CASE WHEN p_mode = 'return' THEN v_ret_price ELSE GREATEST(0, -v_price_diff) END,
    p_restock,
    jsonb_build_array(jsonb_build_object(
      'order_item_id', p_order_item_id,
      'variant_id', v_oi.variant_id,
      'qty', p_qty,
      'exchange_variant_id', p_exchange_variant_id,
      'price_diff', v_price_diff
    )),
    auth.uid(), v_cn_number, p_mode,
    CASE WHEN v_je_res IS NOT NULL THEN (v_je_res->>'journal_entry_id')::UUID ELSE NULL END,
    p_idempotency_key
  );

  -- Update order_items.returned_qty & orders.returned_amount
  UPDATE public.order_items
  SET returned_qty = COALESCE(returned_qty, 0) + p_qty
  WHERE id = p_order_item_id;

  IF p_mode = 'return' THEN
    UPDATE public.orders
    SET returned_amount = COALESCE(returned_amount, 0) + v_ret_price
    WHERE id = v_ord.id;
  ELSIF v_price_diff < 0 THEN
    UPDATE public.orders
    SET returned_amount = COALESCE(returned_amount, 0) + ABS(v_price_diff)
    WHERE id = v_ord.id;
  END IF;

  INSERT INTO public.audit_logs (
    restaurant_id, entity_table, entity_id, action, new_data, reason
  )
  VALUES (
    v_ord.restaurant_id, 'returns', v_return_id, 'RETURN',
    jsonb_build_object(
      'credit_note_number', v_cn_number,
      'mode', p_mode,
      'qty', p_qty,
      'restock', p_restock,
      'price_diff', v_price_diff,
      'ret_cost', v_ret_cost,
      'exc_cost', v_exc_cost
    ),
    COALESCE(NULLIF(btrim(p_reason), ''), 'ترحيل مرتجع/استبدال')
  );

  RETURN jsonb_build_object(
    'ok', true,
    'return_id', v_return_id,
    'credit_note_number', v_cn_number,
    'mode', p_mode,
    'journal_entry_id', CASE WHEN v_je_res IS NOT NULL THEN (v_je_res->>'journal_entry_id')::UUID ELSE NULL END,
    'entry_number', CASE WHEN v_je_res IS NOT NULL THEN v_je_res->>'entry_number' ELSE NULL END,
    'refund_amount', CASE WHEN p_mode = 'return' THEN v_ret_price ELSE GREATEST(0, -v_price_diff) END,
    'price_diff', v_price_diff,
    'returned_cost', v_ret_cost,
    'exchange_cost', v_exc_cost
  );
END;
$$;

-- ============================================================================
-- 4. RPC C: SETTLE COURIER COD ACCOUNTING (تصفية عهدة المندوب CODS-YYYY-000001)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.settle_courier_cod_accounting(
  p_restaurant_id   UUID,
  p_courier_id      UUID,
  p_order_ids       UUID[],
  p_payment_method  TEXT DEFAULT 'cash',
  p_settlement_date DATE DEFAULT NULL,
  p_notes           TEXT DEFAULT '',
  p_idempotency_key TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_existing    RECORD;
  v_courier     RECORD;
  v_ord         RECORD;
  v_set_id      UUID := gen_random_uuid();
  v_set_number  TEXT;
  v_set_date    DATE := COALESCE(p_settlement_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_total_cod   NUMERIC(14,2) := 0;
  v_order_count INTEGER := 0;
  v_debit_key   TEXT;
  v_je_res      JSONB;
  v_ord_net     NUMERIC(14,2);
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تصفية عهدة المناديب تتطلب صلاحية المالك أو المدير';
  END IF;

  IF p_payment_method NOT IN ('cash', 'bank') THEN
    RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: طريقة التوريد يجب أن تكون cash أو bank';
  END IF;

  IF p_order_ids IS NULL OR array_length(p_order_ids, 1) IS NULL THEN
    RAISE EXCEPTION 'EMPTY_ORDER_LIST: يجب تحديد طلب واحد على الأقل لتصفية العهدة';
  END IF;

  IF p_idempotency_key IS NOT NULL THEN
    SELECT id, settlement_number, journal_entry_id, total_cod_amount, orders_count
    INTO v_existing
    FROM public.courier_settlements
    WHERE restaurant_id = p_restaurant_id
      AND idempotency_key = p_idempotency_key
    LIMIT 1;

    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'settlement_id', v_existing.id,
        'settlement_number', v_existing.settlement_number,
        'journal_entry_id', v_existing.journal_entry_id,
        'total_cod_amount', v_existing.total_cod_amount,
        'orders_count', v_existing.orders_count
      );
    END IF;
  END IF;

  SELECT id, full_name AS name INTO v_courier
  FROM public.couriers
  WHERE id = p_courier_id AND restaurant_id = p_restaurant_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'COURIER_NOT_FOUND: المندوب غير موجود في هذا المتجر';
  END IF;

  -- Lock & validate all target orders deterministically
  FOR v_ord IN
    SELECT *
    FROM public.orders
    WHERE id = ANY(p_order_ids)
      AND restaurant_id = p_restaurant_id
    ORDER BY id
    FOR UPDATE
  LOOP
    IF v_ord.courier_id IS DISTINCT FROM p_courier_id THEN
      RAISE EXCEPTION 'COURIER_MISMATCH: الطلب #% غير مسند لهذا المندوب', v_ord.display_number;
    END IF;
    IF v_ord.sales_journal_entry_id IS NULL THEN
      RAISE EXCEPTION 'ORDER_NOT_POSTED: الطلب #% لم يتم ترحيل فاتورته محاسبياً بعد', v_ord.display_number;
    END IF;
    IF v_ord.cod_settled THEN
      RAISE EXCEPTION 'ORDER_ALREADY_SETTLED: عهدة الطلب #% تمت تصفيتها مسبقاً', v_ord.display_number;
    END IF;

    v_ord_net := GREATEST(0, ROUND(
      COALESCE(v_ord.subtotal_amount, 0)
      + COALESCE(v_ord.delivery_fee, 0)
      - COALESCE(v_ord.discount_amount, 0)
      - COALESCE(v_ord.deposit_paid, 0)
      - COALESCE(v_ord.returned_amount, 0),
      2
    ));

    v_total_cod   := v_total_cod + v_ord_net;
    v_order_count := v_order_count + 1;
  END LOOP;

  IF v_order_count <> array_length(p_order_ids, 1) THEN
    RAISE EXCEPTION 'ORDER_NOT_FOUND: بعض الطلبات المحددة غير موجودة في هذا المتجر';
  END IF;
  IF v_total_cod <= 0 THEN
    RAISE EXCEPTION 'ZERO_COD_AMOUNT: إجمالي العهدة القابل للتصفية يساوي صفراً';
  END IF;

  PERFORM public.seed_default_coa(p_restaurant_id);
  v_set_number := public.next_accounting_number(
    p_restaurant_id, 'CODS', EXTRACT(YEAR FROM v_set_date)::INTEGER
  );
  v_debit_key := CASE p_payment_method WHEN 'bank' THEN 'BANK' ELSE 'CASH' END;

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    v_set_date,
    'cod_settlement',
    'تصفية عهدة مندوب ' || v_set_number || ' — ' || v_courier.name || ' (' || v_order_count || ' طلبات)',
    jsonb_build_array(
      jsonb_build_object(
        'system_key', v_debit_key, 'debit', v_total_cod, 'credit', 0,
        'party_type', 'courier', 'party_id', p_courier_id,
        'memo', 'توريد عهدة المندوب — ' || v_courier.name
      ),
      jsonb_build_object(
        'system_key', 'COD_RECEIVABLE', 'debit', 0, 'credit', v_total_cod,
        'party_type', 'courier', 'party_id', p_courier_id,
        'memo', 'إقفال عهدة تحصيل COD — ' || v_set_number
      )
    ),
    'courier_settlements',
    v_set_id,
    CASE WHEN p_idempotency_key IS NOT NULL THEN 'JE:' || p_idempotency_key ELSE NULL END
  );

  INSERT INTO public.courier_settlements (
    id, restaurant_id, courier_id, settled_by, orders_count, total_cod_amount,
    notes, settlement_number, payment_method, journal_entry_id, idempotency_key
  )
  VALUES (
    v_set_id, p_restaurant_id, p_courier_id, auth.uid(), v_order_count, v_total_cod,
    COALESCE(btrim(p_notes), ''), v_set_number, p_payment_method,
    (v_je_res->>'journal_entry_id')::UUID, p_idempotency_key
  );

  UPDATE public.orders
  SET cod_settled       = true,
      cod_settlement_id = v_set_id,
      payment_status    = 'paid'
  WHERE id = ANY(p_order_ids) AND restaurant_id = p_restaurant_id;

  INSERT INTO public.audit_logs (
    restaurant_id, entity_table, entity_id, action, new_data, reason
  )
  VALUES (
    p_restaurant_id, 'courier_settlements', v_set_id, 'SETTLE_COD',
    jsonb_build_object(
      'settlement_number', v_set_number,
      'courier_id', p_courier_id,
      'orders_count', v_order_count,
      'total_cod_amount', v_total_cod,
      'payment_method', p_payment_method
    ),
    'تصفية عهدة مندوب توصيل'
  );

  RETURN jsonb_build_object(
    'ok', true,
    'settlement_id', v_set_id,
    'settlement_number', v_set_number,
    'journal_entry_id', (v_je_res->>'journal_entry_id')::UUID,
    'entry_number', v_je_res->>'entry_number',
    'orders_count', v_order_count,
    'total_cod_amount', v_total_cod
  );
END;
$$;

-- ============================================================================
-- 5. RPC D: POST OPERATING EXPENSE (المصاريف التشغيلية EXP-YYYY-000001)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.post_operating_expense(
  p_restaurant_id      UUID,
  p_category           TEXT,
  p_amount             NUMERIC,
  p_payment_method     TEXT DEFAULT 'cash',
  p_expense_date       DATE DEFAULT NULL,
  p_account_system_key TEXT DEFAULT 'OPEX_GENERAL',
  p_note               TEXT DEFAULT '',
  p_idempotency_key    TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_existing   RECORD;
  v_exp_id     UUID := gen_random_uuid();
  v_exp_number TEXT;
  v_exp_date   DATE := COALESCE(p_expense_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_amt        NUMERIC(14,2) := ROUND(COALESCE(p_amount, 0), 2);
  v_credit_key TEXT;
  v_je_res     JSONB;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: ترحيل المصاريف التشغيلية يتطلب صلاحية المالك أو المدير';
  END IF;

  IF p_payment_method NOT IN ('cash', 'bank') THEN
    RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: طريقة الصرف يجب أن تكون cash أو bank';
  END IF;

  IF v_amt <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: مبلغ المصروف يجب أن يكون أكبر من صفر';
  END IF;

  IF p_account_system_key NOT IN ('OPEX_PACKAGING', 'OPEX_MARKETING', 'OPEX_GENERAL') THEN
    RAISE EXCEPTION 'INVALID_EXPENSE_ACCOUNT: حساب المصروف يجب أن يكون OPEX_PACKAGING أو OPEX_MARKETING أو OPEX_GENERAL';
  END IF;

  IF p_idempotency_key IS NOT NULL THEN
    SELECT id, expense_number, journal_entry_id, amount
    INTO v_existing
    FROM public.operating_expenses
    WHERE restaurant_id = p_restaurant_id
      AND idempotency_key = p_idempotency_key
    LIMIT 1;

    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'expense_id', v_existing.id,
        'expense_number', v_existing.expense_number,
        'journal_entry_id', v_existing.journal_entry_id,
        'amount', v_existing.amount
      );
    END IF;
  END IF;

  PERFORM public.seed_default_coa(p_restaurant_id);
  v_exp_number := public.next_accounting_number(
    p_restaurant_id, 'EXP', EXTRACT(YEAR FROM v_exp_date)::INTEGER
  );
  v_credit_key := CASE p_payment_method WHEN 'bank' THEN 'BANK' ELSE 'CASH' END;

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    v_exp_date,
    'expense',
    'مصروف تشغيلي ' || v_exp_number || ' — ' || COALESCE(NULLIF(btrim(p_category), ''), 'مصروف عام'),
    jsonb_build_array(
      jsonb_build_object(
        'system_key', p_account_system_key, 'debit', v_amt, 'credit', 0,
        'memo', COALESCE(NULLIF(btrim(p_note), ''), btrim(p_category))
      ),
      jsonb_build_object(
        'system_key', v_credit_key, 'debit', 0, 'credit', v_amt,
        'memo', 'صرف مصروف ' || v_exp_number
      )
    ),
    'operating_expenses',
    v_exp_id,
    CASE WHEN p_idempotency_key IS NOT NULL THEN 'JE:' || p_idempotency_key ELSE NULL END
  );

  INSERT INTO public.operating_expenses (
    id, restaurant_id, category, amount, note, expense_date,
    expense_number, payment_method, account_system_key, journal_entry_id, idempotency_key
  )
  VALUES (
    v_exp_id, p_restaurant_id, COALESCE(NULLIF(btrim(p_category), ''), 'عام'),
    v_amt, COALESCE(btrim(p_note), ''), v_exp_date,
    v_exp_number, p_payment_method, p_account_system_key,
    (v_je_res->>'journal_entry_id')::UUID, p_idempotency_key
  );

  INSERT INTO public.audit_logs (
    restaurant_id, entity_table, entity_id, action, new_data, reason
  )
  VALUES (
    p_restaurant_id, 'operating_expenses', v_exp_id, 'INSERT',
    jsonb_build_object('expense_number', v_exp_number, 'category', p_category, 'amount', v_amt, 'account', p_account_system_key),
    'ترحيل مصروف تشغيلي'
  );

  RETURN jsonb_build_object(
    'ok', true,
    'expense_id', v_exp_id,
    'expense_number', v_exp_number,
    'journal_entry_id', (v_je_res->>'journal_entry_id')::UUID,
    'entry_number', v_je_res->>'entry_number',
    'amount', v_amt
  );
END;
$$;

-- ============================================================================
-- 6. RPC E: POST PHYSICAL INVENTORY ADJUSTMENT (تسوية الجرد الفعلي ADJ-YYYY-000001)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.post_inventory_adjustment(
  p_restaurant_id   UUID,
  p_variant_id      UUID,
  p_counted_qty     INTEGER,
  p_adjustment_date DATE DEFAULT NULL,
  p_reason          TEXT DEFAULT '',
  p_idempotency_key TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_existing   RECORD;
  v_var        RECORD;
  v_adj_id     UUID := gen_random_uuid();
  v_adj_number TEXT;
  v_adj_date   DATE := COALESCE(p_adjustment_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_delta      INTEGER;
  v_abs_cost   NUMERIC(14,2);
  v_je_lines   JSONB;
  v_je_res     JSONB;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: ترحيل تسويات الجرد يتطلب صلاحية المالك أو المدير';
  END IF;

  IF p_counted_qty IS NULL OR p_counted_qty < 0 THEN
    RAISE EXCEPTION 'INVALID_QTY: الكمية المجرودة يجب أن تكون صفراً أو أكبر';
  END IF;

  IF p_idempotency_key IS NOT NULL THEN
    SELECT id, adjustment_number, journal_entry_id, qty_delta, total_cost
    INTO v_existing
    FROM public.inventory_adjustments
    WHERE restaurant_id = p_restaurant_id
      AND idempotency_key = p_idempotency_key
    LIMIT 1;

    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'adjustment_id', v_existing.id,
        'adjustment_number', v_existing.adjustment_number,
        'journal_entry_id', v_existing.journal_entry_id,
        'qty_delta', v_existing.qty_delta,
        'total_cost', v_existing.total_cost
      );
    END IF;
  END IF;

  SELECT * INTO v_var
  FROM public.product_variants
  WHERE id = p_variant_id AND restaurant_id = p_restaurant_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'VARIANT_NOT_FOUND: الصنف/المتغير غير موجود في هذا المتجر';
  END IF;

  v_delta := p_counted_qty - v_var.stock_qty;
  IF v_delta = 0 THEN
    RAISE EXCEPTION 'NO_VARIANCE: لا يوجد فرق بين الرصيد الدفتري والجرد الفعلي';
  END IF;

  v_abs_cost := ROUND(ABS(v_delta) * v_var.moving_avg_cost, 2);

  PERFORM public.seed_default_coa(p_restaurant_id);
  v_adj_number := public.next_accounting_number(
    p_restaurant_id, 'ADJ', EXTRACT(YEAR FROM v_adj_date)::INTEGER
  );

  IF v_abs_cost > 0 THEN
    IF v_delta < 0 THEN
      -- Shortage / Shrinkage
      v_je_lines := jsonb_build_array(
        jsonb_build_object('system_key', 'INVENTORY_ADJUSTMENT', 'debit', v_abs_cost, 'credit', 0, 'memo', 'عجز/تالف جرد فعلي — ' || v_var.sku),
        jsonb_build_object('system_key', 'INVENTORY', 'debit', 0, 'credit', v_abs_cost, 'memo', 'تخفيض المخزون بتسوية الجرد — ' || v_adj_number)
      );
    ELSE
      -- Surplus
      v_je_lines := jsonb_build_array(
        jsonb_build_object('system_key', 'INVENTORY', 'debit', v_abs_cost, 'credit', 0, 'memo', 'زيادة جرد فعلي — ' || v_var.sku),
        jsonb_build_object('system_key', 'INVENTORY_ADJUSTMENT', 'debit', 0, 'credit', v_abs_cost, 'memo', 'فائض جرد فعلي — ' || v_adj_number)
      );
    END IF;

    v_je_res := public.post_journal_entry(
      p_restaurant_id,
      v_adj_date,
      'inventory_adjustment',
      'تسوية جرد فعلي ' || v_adj_number || ' — ' || v_var.sku,
      v_je_lines,
      'inventory_adjustments',
      v_adj_id,
      CASE WHEN p_idempotency_key IS NOT NULL THEN 'JE:' || p_idempotency_key ELSE NULL END
    );
  END IF;

  UPDATE public.product_variants
  SET stock_qty  = p_counted_qty,
      updated_at = now()
  WHERE id = v_var.id;

  INSERT INTO public.stock_movements (
    restaurant_id, variant_id, movement_type, qty_delta, balance_after,
    unit_cost, total_cost, avg_cost_after, ref_table, ref_id, note
  )
  VALUES (
    p_restaurant_id, v_var.id, 'ADJUSTMENT', v_delta, p_counted_qty,
    v_var.moving_avg_cost,
    CASE WHEN v_delta < 0 THEN -v_abs_cost ELSE v_abs_cost END,
    v_var.moving_avg_cost,
    'inventory_adjustments', v_adj_id,
    'تسوية جرد ' || v_adj_number || COALESCE(' — ' || NULLIF(btrim(p_reason), ''), '')
  );

  INSERT INTO public.inventory_adjustments (
    id, restaurant_id, adjustment_number, adjustment_date, variant_id,
    system_qty, counted_qty, qty_delta, unit_cost, total_cost,
    reason, journal_entry_id, idempotency_key
  )
  VALUES (
    v_adj_id, p_restaurant_id, v_adj_number, v_adj_date, v_var.id,
    v_var.stock_qty, p_counted_qty, v_delta, v_var.moving_avg_cost, v_abs_cost,
    COALESCE(btrim(p_reason), ''),
    CASE WHEN v_je_res IS NOT NULL THEN (v_je_res->>'journal_entry_id')::UUID ELSE NULL END,
    p_idempotency_key
  );

  INSERT INTO public.audit_logs (
    restaurant_id, entity_table, entity_id, action, new_data, reason
  )
  VALUES (
    p_restaurant_id, 'inventory_adjustments', v_adj_id, 'INSERT',
    jsonb_build_object(
      'adjustment_number', v_adj_number,
      'variant_id', v_var.id,
      'system_qty', v_var.stock_qty,
      'counted_qty', p_counted_qty,
      'qty_delta', v_delta,
      'total_cost', v_abs_cost
    ),
    COALESCE(NULLIF(btrim(p_reason), ''), 'تسوية جرد فعلي')
  );

  RETURN jsonb_build_object(
    'ok', true,
    'adjustment_id', v_adj_id,
    'adjustment_number', v_adj_number,
    'journal_entry_id', CASE WHEN v_je_res IS NOT NULL THEN (v_je_res->>'journal_entry_id')::UUID ELSE NULL END,
    'entry_number', CASE WHEN v_je_res IS NOT NULL THEN v_je_res->>'entry_number' ELSE NULL END,
    'qty_delta', v_delta,
    'total_cost', v_abs_cost
  );
END;
$$;

-- ============================================================================
-- 7. ROW LEVEL SECURITY & STRICT LEAST-PRIVILEGE GRANTS
-- ============================================================================

ALTER TABLE public.inventory_adjustments ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS inv_adj_staff_select ON public.inventory_adjustments;
CREATE POLICY inv_adj_staff_select ON public.inventory_adjustments
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier']));

REVOKE ALL ON public.inventory_adjustments FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.inventory_adjustments TO authenticated;

-- Zero anon EXECUTE on all S06 RPCs
REVOKE ALL ON FUNCTION public.post_order_sale_accounting(UUID, DATE, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_order_sale_accounting(UUID, DATE, TEXT) TO authenticated;

REVOKE ALL ON FUNCTION public.post_return_or_exchange_accounting(UUID, TEXT, INTEGER, BOOLEAN, UUID, TEXT, TEXT, DATE, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_return_or_exchange_accounting(UUID, TEXT, INTEGER, BOOLEAN, UUID, TEXT, TEXT, DATE, TEXT) TO authenticated;

REVOKE ALL ON FUNCTION public.settle_courier_cod_accounting(UUID, UUID, UUID[], TEXT, DATE, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.settle_courier_cod_accounting(UUID, UUID, UUID[], TEXT, DATE, TEXT, TEXT) TO authenticated;

REVOKE ALL ON FUNCTION public.post_operating_expense(UUID, TEXT, NUMERIC, TEXT, DATE, TEXT, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_operating_expense(UUID, TEXT, NUMERIC, TEXT, DATE, TEXT, TEXT, TEXT) TO authenticated;

REVOKE ALL ON FUNCTION public.post_inventory_adjustment(UUID, UUID, INTEGER, DATE, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_inventory_adjustment(UUID, UUID, INTEGER, DATE, TEXT, TEXT) TO authenticated;

COMMIT;
