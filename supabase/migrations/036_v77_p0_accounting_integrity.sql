-- ============================================================================
-- Migration 036: v7.7.0 Phase 1 (P0) — Accounting & Chart of Accounts Integrity
-- Fixes:
--   AUD-01 (P0): Block direct GL reversal of operational subledger entries in
--                reverse_journal_entry() to prevent subledger/GL desync, and
--                require posted reference JEs in post_return_or_exchange_accounting()
--                and refund_customer_deposit_accounting().
--   AUD-02 (P0): Exclude year-end entry_type = 'closing' entries from
--                get_income_statement() (both totals and monthly_breakdown) so
--                closed fiscal years preserve historical P&L accuracy.
--   AUD-03 (P0): Protect system accounts (is_system = true) in chart_of_accounts
--                against UPDATE mutation via BEFORE UPDATE trigger and split the
--                permissive FOR ALL manager policy into non-system-only policies.
-- Fully idempotent & backward-compatible with migrations 001..035.
-- ============================================================================

BEGIN;

-- ============================================================================
-- PART A (AUD-01 / P0): Subledger-Safe reverse_journal_entry + Posted JE Guards
-- ============================================================================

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

  -- AUD-01 (P0): Prevent direct GL reversal of operational subledger entries
  -- that own inventory, order, return, deposit, COD settlement, or AP state.
  IF COALESCE(LOWER(v_orig.entry_type), '') IN (
       'sale', 'sales', 'sales_return', 'return', 'exchange',
       'cod_settlement', 'purchase', 'purchase_return',
       'inventory_adj', 'inventory_adjustment', 'opening', 'failed_delivery'
     )
     OR COALESCE(LOWER(v_orig.reference_table), '') IN (
       'orders', 'returns', 'courier_settlements',
       'purchase_invoices', 'inventory_adjustments', 'supplier_payments'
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

REVOKE ALL ON FUNCTION public.reverse_journal_entry(UUID, DATE, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reverse_journal_entry(UUID, DATE, TEXT) TO authenticated;

-- Defense-in-depth in refund_customer_deposit_accounting: verify deposit JE is posted
CREATE OR REPLACE FUNCTION public.refund_customer_deposit_accounting(
  p_restaurant_id         UUID,
  p_order_id              UUID,
  p_treasury_account_code TEXT DEFAULT '1110',
  p_refund_date           DATE DEFAULT NULL,
  p_reason                TEXT DEFAULT '',
  p_idempotency_key       TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ord         public.orders%ROWTYPE;
  v_amt         NUMERIC(15,3);
  v_date        DATE := COALESCE(p_refund_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_t_code      TEXT := COALESCE(NULLIF(btrim(p_treasury_account_code), ''), '1110');
  v_idem_key    TEXT;
  v_existing_je RECORD;
  v_je_res      JSONB;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: رد العربون مقتصر على المالك أو المدير فقط';
  END IF;

  SELECT * INTO v_ord
  FROM public.orders
  WHERE id = p_order_id AND restaurant_id = p_restaurant_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ORDER_NOT_FOUND: الطلب غير موجود';
  END IF;

  v_idem_key := COALESCE(
    NULLIF(btrim(p_idempotency_key), ''),
    'DEP_REFUND:' || v_ord.id::text
  );

  SELECT id, entry_number INTO v_existing_je
  FROM public.journal_entries
  WHERE restaurant_id = p_restaurant_id
    AND idempotency_key = v_idem_key
  LIMIT 1;

  IF FOUND THEN
    RETURN jsonb_build_object(
      'ok', true,
      'idempotent_replay', true,
      'order_id', v_ord.id,
      'refunded_amount', 0,
      'journal_entry_id', v_existing_je.id,
      'entry_number', v_existing_je.entry_number
    );
  END IF;

  IF v_ord.sales_journal_entry_id IS NOT NULL
     AND v_ord.status NOT IN ('delivery_failed', 'failed_delivery') THEN
    RAISE EXCEPTION 'ORDER_ALREADY_POSTED: الطلب مرحّل محاسبياً — استخدم شاشة المرتجعات';
  END IF;

  v_amt := ROUND(COALESCE(v_ord.deposit_paid, 0), 3);
  IF v_amt <= 0 THEN
    RAISE EXCEPTION 'NO_DEPOSIT: لا يوجد عربون مسجّل على هذا الطلب';
  END IF;

  -- AUD-01 (P0) defense-in-depth: ensure referenced deposit JE is still posted
  IF v_ord.deposit_journal_entry_id IS NOT NULL THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.journal_entries je
      WHERE je.id = v_ord.deposit_journal_entry_id
        AND je.restaurant_id = p_restaurant_id
        AND je.status = 'posted'
    ) THEN
      RAISE EXCEPTION 'DEPOSIT_JE_NOT_POSTED: قيد العربون المرتبط بالطلب غير مرحّل أو تم عكسه مسبقاً (%)', v_ord.deposit_journal_entry_id;
    END IF;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.chart_of_accounts
    WHERE restaurant_id = p_restaurant_id AND code = v_t_code
  ) THEN
    v_t_code := '1110';
  END IF;

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    v_date,
    'payment',
    'رد عربون حجز للطلب #' || COALESCE(v_ord.display_number::text, '') || COALESCE(' — ' || NULLIF(btrim(p_reason), ''), ''),
    jsonb_build_array(
      jsonb_build_object(
        'system_key', 'CUSTOMER_DEPOSITS', 'debit', v_amt, 'credit', 0,
        'memo', 'إقفال التزام عربون حجز (2120) — رد للزبون'
      ),
      jsonb_build_object(
        'account_code', v_t_code, 'debit', 0, 'credit', v_amt,
        'memo', 'صرف رد عربون للزبون — ' || COALESCE(v_ord.customer_name, '')
      )
    ),
    'orders',
    v_ord.id,
    v_idem_key
  );

  IF COALESCE((v_je_res->>'idempotent_replay')::boolean, false) THEN
    RETURN jsonb_build_object(
      'ok', true,
      'idempotent_replay', true,
      'order_id', v_ord.id,
      'refunded_amount', 0,
      'journal_entry_id', v_je_res->>'journal_entry_id',
      'entry_number', v_je_res->>'entry_number'
    );
  END IF;

  PERFORM public._release_order_deposit_reservation(v_ord.id);

  UPDATE public.orders
  SET deposit_paid = 0, updated_at = now()
  WHERE id = v_ord.id;

  RETURN jsonb_build_object(
    'ok', true,
    'idempotent_replay', false,
    'order_id', v_ord.id,
    'refunded_amount', v_amt,
    'journal_entry_id', v_je_res->>'journal_entry_id',
    'entry_number', v_je_res->>'entry_number'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.refund_customer_deposit_accounting(UUID, UUID, TEXT, DATE, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.refund_customer_deposit_accounting(UUID, UUID, TEXT, DATE, TEXT, TEXT) TO authenticated;

-- Defense-in-depth in post_return_or_exchange_accounting: verify sales JE is posted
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
  v_existing              RECORD;
  v_oi                    RECORD;
  v_ord                   RECORD;
  v_ret_var               RECORD;
  v_exc_var               RECORD;
  v_remaining             INTEGER;
  v_order_remaining_qty   INTEGER := 0;
  v_already_reversed_disc NUMERIC(15,3) := 0;
  v_remaining_disc        NUMERIC(15,3) := 0;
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
  v_settle_key            TEXT;
  v_party_type            TEXT := NULL;
  v_party_id              UUID := NULL;
  v_je_lines              JSONB := '[]'::jsonb;
  v_je_res                JSONB;
  v_entry_type            TEXT;
  v_ret_unit_cost         NUMERIC(14,4);
  v_ret_is_stocked        BOOLEAN := false;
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

  IF v_ord.status IN ('cancelled', 'delivery_failed', 'failed_delivery') THEN
    RAISE EXCEPTION 'ORDER_CLOSED_FOR_RETURNS: لا يمكن تنفيذ مرتجع أو استبدال على طلب ملغى أو فشل توصيله (%)', v_ord.status;
  END IF;

  IF v_ord.sales_journal_entry_id IS NULL THEN
    RAISE EXCEPTION 'ORDER_NOT_POSTED: يجب ترحيل فاتورة المبيعات أولاً قبل إصدار إشعار دائن أو استبدال';
  END IF;

  -- AUD-01 (P0) defense-in-depth: ensure referenced sales JE is still posted
  IF NOT EXISTS (
    SELECT 1 FROM public.journal_entries je
    WHERE je.id = v_ord.sales_journal_entry_id
      AND je.restaurant_id = v_ord.restaurant_id
      AND je.status = 'posted'
  ) THEN
    RAISE EXCEPTION 'ORDER_SALES_JE_NOT_POSTED: قيد مبيعات الطلب غير مرحّل أو تم عكسه مسبقاً (%)', v_ord.sales_journal_entry_id;
  END IF;

  v_remaining := v_oi.quantity - COALESCE(v_oi.returned_qty, 0);
  IF p_qty > v_remaining THEN
    RAISE EXCEPTION 'RETURN_QTY_EXCEEDS_SOLD: الكمية المطلوب إرجاعها (%) تتجاوز المتبقي من الصنف (%)', p_qty, v_remaining;
  END IF;

  IF p_mode = 'exchange' AND p_exchange_variant_id IS NULL THEN
    RAISE EXCEPTION 'EXCHANGE_VARIANT_REQUIRED: يجب تحديد الصنف البديل عند الاستبدال';
  END IF;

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

  v_ret_is_stocked := (v_ret_var.id IS NOT NULL AND NOT COALESCE(v_ret_var.is_dynamic, false));

  v_post_date := COALESCE(p_posting_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);

  IF LOWER(COALESCE(p_refund_method, 'cash')) = 'bank' THEN
    v_settle_key := 'BANK';
  ELSIF LOWER(COALESCE(p_refund_method, 'cash')) = 'cod' THEN
    IF COALESCE(v_ord.cod_settled, false) IS TRUE THEN
      RAISE EXCEPTION 'COD_ALREADY_SETTLED: تمت تسوية عهدة المندوب لهذا الطلب مسبقاً؛ يرجى اختيار طريقة رد أخرى (cash أو bank أو ar)';
    END IF;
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
      AND r.status = 'completed';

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

  v_ret_unit_cost := COALESCE(NULLIF(v_oi.unit_cost_snapshot, 0), v_ret_var.moving_avg_cost, 0);
  v_ret_cost      := ROUND(p_qty * v_ret_unit_cost, 3);

  IF p_restock AND v_ret_is_stocked THEN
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
    IF v_ret_price > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(
        jsonb_build_object(
          'system_key', 'SALES_RETURNS', 'debit', v_ret_price, 'credit', 0,
          'memo', 'مردودات مبيعات صافية بعد الخصم — ' || v_cn_number
        ),
        jsonb_build_object(
          'system_key', v_settle_key, 'debit', 0, 'credit', v_ret_price,
          'party_type', v_party_type, 'party_id', v_party_id,
          'memo', 'رد/تخفيض قيمة المرتجع — ' || v_cn_number
        )
      );
      IF v_settle_key = 'COD_RECEIVABLE' THEN
        v_cod_adj := -v_ret_price;
      END IF;
    END IF;

    IF p_restock AND v_ret_is_stocked AND v_ret_cost > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(
        jsonb_build_object(
          'system_key', 'INVENTORY', 'debit', v_ret_cost, 'credit', 0,
          'memo', 'إعادة المخزون بالتكلفة التاريخية — ' || v_cn_number
        ),
        jsonb_build_object(
          'system_key', 'COGS', 'debit', 0, 'credit', v_ret_cost,
          'memo', 'عكس تكلفة البضاعة المباعة — ' || v_cn_number
        )
      );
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

    IF p_restock AND v_ret_is_stocked AND v_ret_cost > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(
        jsonb_build_object('system_key', 'INVENTORY', 'debit', v_ret_cost, 'credit', 0, 'memo', 'إعادة الصنف المستبدل — ' || v_cn_number),
        jsonb_build_object('system_key', 'COGS', 'debit', 0, 'credit', v_ret_cost, 'memo', 'عكس تكلفة الصنف المستبدل — ' || v_cn_number)
      );
    END IF;

    IF NOT COALESCE(v_exc_var.is_dynamic, false) AND v_exc_cost > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(
        jsonb_build_object('system_key', 'COGS', 'debit', v_exc_cost, 'credit', 0, 'memo', 'تكلفة الصنف البديل — ' || v_cn_number),
        jsonb_build_object('system_key', 'INVENTORY', 'debit', 0, 'credit', v_exc_cost, 'memo', 'صرف الصنف البديل من المخزون — ' || v_cn_number)
      );
    END IF;

    v_price_diff := ROUND(v_exc_price - v_ret_price, 3);
    IF v_price_diff > 0 THEN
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
      IF v_settle_key = 'COD_RECEIVABLE' THEN
        v_cod_adj := v_price_diff;
      END IF;
    ELSIF v_price_diff < 0 THEN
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
      IF v_settle_key = 'COD_RECEIVABLE' THEN
        v_cod_adj := -ABS(v_price_diff);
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
    items, processed_by, credit_note_number, return_mode, journal_entry_id, idempotency_key
  )
  VALUES (
    v_return_id, v_ord.restaurant_id, v_ord.id, 'completed',
    COALESCE(btrim(p_reason), ''),
    CASE WHEN p_mode = 'return' THEN v_ret_price ELSE GREATEST(0, -v_price_diff) END,
    (p_restock AND v_ret_is_stocked),
    jsonb_build_array(jsonb_build_object(
      'order_item_id', p_order_item_id,
      'variant_id', v_oi.variant_id,
      'qty', p_qty,
      'proportional_discount', v_prop_disc,
      'net_return_value', v_ret_price,
      'exchange_variant_id', p_exchange_variant_id,
      'price_diff', v_price_diff,
      'cod_receivable_adjustment', v_cod_adj
    )),
    auth.uid(), v_cn_number, p_mode,
    CASE WHEN v_je_res IS NOT NULL THEN (v_je_res->>'journal_entry_id')::UUID ELSE NULL END,
    p_idempotency_key
  );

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
      updated_at = now()
  WHERE id = v_ord.id;

  INSERT INTO public.audit_logs (restaurant_id, entity_table, entity_id, action, new_data, reason)
  VALUES (
    v_ord.restaurant_id, 'returns', v_return_id, 'RETURN',
    jsonb_build_object(
      'credit_note_number', v_cn_number,
      'mode', p_mode,
      'qty', p_qty,
      'proportional_discount', v_prop_disc,
      'net_return_price', v_ret_price,
      'price_diff', v_price_diff,
      'cod_adj', v_cod_adj,
      'journal_entry_id', CASE WHEN v_je_res IS NOT NULL THEN v_je_res->>'journal_entry_id' ELSE NULL END
    ),
    COALESCE(btrim(p_reason), '')
  );

  RETURN jsonb_build_object(
    'ok', true,
    'return_id', v_return_id,
    'credit_note_number', v_cn_number,
    'mode', p_mode,
    'proportional_discount', v_prop_disc,
    'refund_amount', CASE WHEN p_mode = 'return' THEN v_ret_price ELSE GREATEST(0, -v_price_diff) END,
    'price_diff', v_price_diff,
    'cod_receivable_adjustment', v_cod_adj,
    'journal_entry_id', CASE WHEN v_je_res IS NOT NULL THEN v_je_res->>'journal_entry_id' ELSE NULL END,
    'entry_number', CASE WHEN v_je_res IS NOT NULL THEN v_je_res->>'entry_number' ELSE NULL END
  );
END;
$$;

REVOKE ALL ON FUNCTION public.post_return_or_exchange_accounting(UUID, TEXT, INTEGER, BOOLEAN, UUID, TEXT, TEXT, DATE, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_return_or_exchange_accounting(UUID, TEXT, INTEGER, BOOLEAN, UUID, TEXT, TEXT, DATE, TEXT) TO authenticated, service_role;


-- ============================================================================
-- PART B (AUD-02 / P0): Exclude entry_type = 'closing' from get_income_statement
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
  v_gross_sales    NUMERIC(15,3) := 0;
  v_delivery_rev   NUMERIC(15,3) := 0;
  v_sales_returns  NUMERIC(15,3) := 0;
  v_sales_disc     NUMERIC(15,3) := 0;
  v_net_revenue    NUMERIC(15,3) := 0;
  v_cogs           NUMERIC(15,3) := 0;
  v_gross_profit   NUMERIC(15,3) := 0;
  v_inv_adj        NUMERIC(15,3) := 0;
  v_opex_pack      NUMERIC(15,3) := 0;
  v_opex_mkt       NUMERIC(15,3) := 0;
  v_opex_gen       NUMERIC(15,3) := 0;
  v_other_exp      NUMERIC(15,3) := 0;
  v_total_opex     NUMERIC(15,3) := 0;
  v_net_profit     NUMERIC(15,3) := 0;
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
    AND je.entry_type <> 'closing'
    AND coa.account_type IN ('revenue', 'expense')
    AND (p_from_date IS NULL OR je.posting_date >= p_from_date)
    AND (p_to_date   IS NULL OR je.posting_date <= p_to_date);

  v_net_revenue  := ROUND(v_gross_sales + v_delivery_rev - v_sales_returns - v_sales_disc, 3);
  v_gross_profit := ROUND(v_net_revenue - v_cogs, 3);
  v_total_opex   := ROUND(v_opex_pack + v_opex_mkt + v_opex_gen + v_other_exp, 3);
  v_net_profit   := ROUND(v_gross_profit - v_inv_adj - v_total_opex, 3);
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

REVOKE ALL ON FUNCTION public.get_income_statement(UUID, DATE, DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_income_statement(UUID, DATE, DATE) TO authenticated;


-- ============================================================================
-- PART C (AUD-03 / P0): Immutable System Accounts Guard on chart_of_accounts
-- ============================================================================

CREATE OR REPLACE FUNCTION public.guard_system_coa_update()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF OLD.is_system THEN
    IF NEW.is_system      IS DISTINCT FROM OLD.is_system
       OR NEW.system_key     IS DISTINCT FROM OLD.system_key
       OR NEW.code           IS DISTINCT FROM OLD.code
       OR NEW.account_type   IS DISTINCT FROM OLD.account_type
       OR NEW.normal_balance IS DISTINCT FROM OLD.normal_balance
       OR NEW.is_group       IS DISTINCT FROM OLD.is_group
       OR NEW.is_active      IS DISTINCT FROM OLD.is_active
       OR NEW.restaurant_id  IS DISTINCT FROM OLD.restaurant_id
    THEN
      RAISE EXCEPTION 'COA_SYSTEM_ACCOUNT_IMMUTABLE: لا يمكن تعديل خصائص أو تعطيل حساب نظام أساسي (% — %)', OLD.code, OLD.name_ar;
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_coa_guard_system_update ON public.chart_of_accounts;
CREATE TRIGGER trg_coa_guard_system_update
  BEFORE UPDATE ON public.chart_of_accounts
  FOR EACH ROW EXECUTE FUNCTION public.guard_system_coa_update();

-- Replace overly broad FOR ALL policy with scoped non-system-only write policies
DROP POLICY IF EXISTS coa_manager_write  ON public.chart_of_accounts;
DROP POLICY IF EXISTS coa_manager_insert ON public.chart_of_accounts;
DROP POLICY IF EXISTS coa_manager_update ON public.chart_of_accounts;
DROP POLICY IF EXISTS coa_manager_delete ON public.chart_of_accounts;

CREATE POLICY coa_manager_insert ON public.chart_of_accounts
  FOR INSERT TO authenticated
  WITH CHECK (
    public.has_restaurant_role(restaurant_id, ARRAY['owner','manager'])
    AND COALESCE(is_system, false) = false
    AND system_key IS NULL
  );

CREATE POLICY coa_manager_update ON public.chart_of_accounts
  FOR UPDATE TO authenticated
  USING (
    public.has_restaurant_role(restaurant_id, ARRAY['owner','manager'])
    AND COALESCE(is_system, false) = false
  )
  WITH CHECK (
    public.has_restaurant_role(restaurant_id, ARRAY['owner','manager'])
    AND COALESCE(is_system, false) = false
    AND system_key IS NULL
  );

CREATE POLICY coa_manager_delete ON public.chart_of_accounts
  FOR DELETE TO authenticated
  USING (
    public.has_restaurant_role(restaurant_id, ARRAY['owner','manager'])
    AND COALESCE(is_system, false) = false
  );

COMMIT;
