-- ============================================================================
-- Migration 037: v7.7.0 Phase 2 (P1) — RLS Hardening, Lock Order, COD & Legacy RPCs
-- Fixes:
--   AUD-04 (P1): Drop direct manager INSERT/UPDATE/DELETE policies on public.returns
--                and public.courier_settlements (all mutations strictly via audited
--                SECURITY DEFINER RPCs); filter v_already_reversed_disc by
--                r.journal_entry_id IS NOT NULL.
--   AUD-05 (P1): Enforce payment_method = 'cod', posted COD_RECEIVABLE debit line
--                on sales JE, and remaining COD receivable >= refund amount when
--                p_refund_method = 'cod' in post_return_or_exchange_accounting().
--   AUD-06 (P1): Restrict p_treasury_account_code to active non-group cash/bank
--                accounts (1110 or 112%) in post_owner_equity_transaction(),
--                record_customer_deposit_accounting(), and
--                refund_customer_deposit_accounting().
--   AUD-07 (P1): Enforce canonical lock order (orders -> product_variants ->
--                order_items) in post_return_or_exchange_accounting() to eliminate
--                deadlocks, and add transaction-scoped advisory lock on
--                p_idempotency_key in create_odoo_store_order() to eliminate TOCTOU.
--   AUD-08 (P1): Exclude 'failed_delivery' + 3dp LYD rounding in
--                get_period_analytics(); replace shared 'unknown' IP bucket with
--                per-phone + global cap in get_loyalty_status(); enforce active
--                product/store + 3dp precision in calculate_combination_price().
-- Fully idempotent & backward-compatible with migrations 001..036.
-- ============================================================================

BEGIN;

-- ============================================================================
-- PART A (AUD-04 / P1): Lock Down Direct PostgREST Writes on returns &
--                       courier_settlements (RPC-only mutations)
-- ============================================================================

DROP POLICY IF EXISTS "managers_insert_returns" ON public.returns;
DROP POLICY IF EXISTS "managers_update_returns" ON public.returns;
DROP POLICY IF EXISTS "managers_delete_returns" ON public.returns;
DROP POLICY IF EXISTS "staff_manage_returns"    ON public.returns;

DROP POLICY IF EXISTS "staff_read_returns" ON public.returns;
CREATE POLICY "staff_read_returns" ON public.returns
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager', 'cashier']));

DROP POLICY IF EXISTS "managers_insert_settlements" ON public.courier_settlements;
DROP POLICY IF EXISTS "managers_update_settlements" ON public.courier_settlements;
DROP POLICY IF EXISTS "managers_delete_settlements" ON public.courier_settlements;
DROP POLICY IF EXISTS "staff_manage_settlements"    ON public.courier_settlements;

DROP POLICY IF EXISTS "staff_read_settlements" ON public.courier_settlements;
CREATE POLICY "staff_read_settlements" ON public.courier_settlements
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager', 'cashier']));


-- ============================================================================
-- PART B (AUD-04, AUD-05, AUD-07 / P1): Hardened post_return_or_exchange_accounting
--   - Canonical lock order: orders -> product_variants (UUID ASC) -> order_items
--   - Idempotency check serialized under orders row lock
--   - COD refund guard: payment_method='cod' + posted COD_RECEIVABLE + cap check
--   - v_already_reversed_disc requires r.journal_entry_id IS NOT NULL
-- ============================================================================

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
  v_lookup                RECORD;
  v_existing              RECORD;
  v_oi                    RECORD;
  v_ord                   RECORD;
  v_ret_var               RECORD;
  v_exc_var               RECORD;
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

  -- AUD-07 (P1): Unlocked lookup to resolve order_id & variant_id before locking
  -- in canonical global order: orders -> product_variants (UUID ASC) -> order_items.
  SELECT oi.order_id, oi.variant_id, o.restaurant_id AS ord_rest_id
  INTO v_lookup
  FROM public.order_items oi
  JOIN public.orders o ON o.id = oi.order_id
  WHERE oi.id = p_order_item_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ORDER_ITEM_NOT_FOUND: سطر الطلب غير موجود';
  END IF;

  IF NOT public.has_restaurant_role(v_lookup.ord_rest_id, ARRAY['owner', 'manager', 'cashier']) THEN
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
    SELECT id, credit_note_number, journal_entry_id, refund_amount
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
        'refund_amount', v_existing.refund_amount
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

  v_post_date := COALESCE(p_posting_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);

  IF LOWER(COALESCE(p_refund_method, 'cash')) = 'bank' THEN
    v_settle_key := 'BANK';
  ELSIF LOWER(COALESCE(p_refund_method, 'cash')) = 'cod' THEN
    IF COALESCE(v_ord.cod_settled, false) IS TRUE THEN
      RAISE EXCEPTION 'COD_ALREADY_SETTLED: تمت تسوية عهدة المندوب لهذا الطلب مسبقاً؛ يرجى اختيار طريقة رد أخرى (cash أو bank أو ar)';
    END IF;
    -- AUD-05 (P1): Require COD payment method and an actual posted COD_RECEIVABLE debit on sales JE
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

    -- AUD-04 (P1) defense-in-depth: only count returns backed by a posted journal entry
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

  -- AUD-05 (P1): Ensure COD credit does not exceed remaining COD receivable on this order
  IF v_settle_key = 'COD_RECEIVABLE' AND p_mode = 'return' AND v_ret_price > v_cod_remaining THEN
    RAISE EXCEPTION 'COD_REFUND_EXCEEDS_RECEIVABLE: قيمة المرتجع (% د.ل) تتجاوز المتبقي من عهدة المندوب (% د.ل)؛ استخدم cash أو bank أو ar', v_ret_price, v_cod_remaining;
  END IF;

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

    v_price_diff := ROUND(v_exc_price - v_ret_price, 3);

    -- AUD-05 (P1): Ensure negative exchange diff on COD does not exceed remaining COD receivable
    IF v_settle_key = 'COD_RECEIVABLE' AND v_price_diff < 0 AND ABS(v_price_diff) > v_cod_remaining THEN
      RAISE EXCEPTION 'COD_REFUND_EXCEEDS_RECEIVABLE: فرق رد الاستبدال (% د.ل) يتجاوز المتبقي من عهدة المندوب (% د.ل)؛ استخدم cash أو bank أو ar', ABS(v_price_diff), v_cod_remaining;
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
-- PART C (AUD-06 / P1): Restrict p_treasury_account_code to Cash/Bank (1110, 112%)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.post_owner_equity_transaction(
  p_restaurant_id         UUID,
  p_type                  TEXT, -- 'drawing' | 'capital'
  p_amount                NUMERIC,
  p_treasury_account_code TEXT DEFAULT '1110',
  p_tx_date               DATE DEFAULT NULL,
  p_note                  TEXT DEFAULT '',
  p_idempotency_key       TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_amt    NUMERIC(15,3) := ROUND(COALESCE(p_amount, 0), 3);
  v_date   DATE := COALESCE(p_tx_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_t_code TEXT := COALESCE(NULLIF(btrim(p_treasury_account_code), ''), '1110');
  v_lines  JSONB;
  v_desc   TEXT;
  v_je_res JSONB;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner']) THEN
    RAISE EXCEPTION 'FORBIDDEN: مسحوبات المالك وضخ رأس المال مقتصرة على المالك فقط';
  END IF;

  IF p_type NOT IN ('drawing', 'capital') THEN
    RAISE EXCEPTION 'INVALID_TYPE: النوع يجب أن يكون drawing أو capital';
  END IF;

  IF v_amt <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: المبلغ يجب أن يكون أكبر من صفر';
  END IF;

  PERFORM public.seed_libyan_bank_accounts(p_restaurant_id);

  -- AUD-06 (P1): Strictly require an active non-group Cash (1110) or Bank (112x) account
  IF NOT EXISTS (
    SELECT 1 FROM public.chart_of_accounts
    WHERE restaurant_id = p_restaurant_id
      AND code = v_t_code
      AND is_active = true
      AND is_group = false
      AND (code = '1110' OR code LIKE '112%')
  ) THEN
    RAISE EXCEPTION 'INVALID_TREASURY: حساب الخزينة/المصرف (%) غير صالح أو ليس حساب نقدية/مصرف نشطاً (1110 أو 112x)', v_t_code;
  END IF;

  IF p_type = 'drawing' THEN
    v_desc := 'مسحوبات شخصية للمالك' || COALESCE(' — ' || NULLIF(btrim(p_note), ''), '');
    v_lines := jsonb_build_array(
      jsonb_build_object('system_key', 'OWNER_DRAWINGS', 'debit', v_amt, 'credit', 0, 'memo', v_desc),
      jsonb_build_object('account_code', v_t_code, 'debit', 0, 'credit', v_amt, 'memo', 'صرف مسحوبات مالك من الحساب ' || v_t_code)
    );
  ELSE
    v_desc := 'ضخ رأس مال إضافي من المالك' || COALESCE(' — ' || NULLIF(btrim(p_note), ''), '');
    v_lines := jsonb_build_array(
      jsonb_build_object('account_code', v_t_code, 'debit', v_amt, 'credit', 0, 'memo', 'توريد رأس مال إلى الحساب ' || v_t_code),
      jsonb_build_object('system_key', 'OWNER_CAPITAL', 'debit', 0, 'credit', v_amt, 'memo', v_desc)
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
    'journal_entry_id', v_je_res->>'journal_entry_id',
    'entry_number', v_je_res->>'entry_number'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.post_owner_equity_transaction(UUID, TEXT, NUMERIC, TEXT, DATE, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_owner_equity_transaction(UUID, TEXT, NUMERIC, TEXT, DATE, TEXT, TEXT) TO authenticated;


CREATE OR REPLACE FUNCTION public.record_customer_deposit_accounting(
  p_restaurant_id         UUID,
  p_order_id              UUID,
  p_amount                NUMERIC,
  p_treasury_account_code TEXT DEFAULT '1110',
  p_deposit_date          DATE DEFAULT NULL,
  p_note                  TEXT DEFAULT '',
  p_idempotency_key       TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ord         public.orders%ROWTYPE;
  v_amt         NUMERIC(15,3) := ROUND(COALESCE(p_amount, 0), 3);
  v_date        DATE := COALESCE(p_deposit_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_t_code      TEXT := COALESCE(NULLIF(btrim(p_treasury_account_code), ''), '1110');
  v_idem_key    TEXT;
  v_existing_je RECORD;
  v_je_res      JSONB;
  v_item        RECORD;
  v_reserve_now BOOLEAN := false;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager','cashier']) THEN
    RAISE EXCEPTION 'FORBIDDEN: صلاحيتك لا تسمح بتسجيل عربون زبون';
  END IF;

  IF v_amt <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: يجب أن يكون مبلغ العربون أكبر من صفر';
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
    'DEP:' || v_ord.id::text || ':' || v_amt::text || ':' || v_date::text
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
      'deposit_added', 0,
      'deposit_paid_total', ROUND(COALESCE(v_ord.deposit_paid, 0), 3),
      'journal_entry_id', v_existing_je.id,
      'entry_number', v_existing_je.entry_number
    );
  END IF;

  IF v_ord.status IN ('cancelled', 'delivery_failed', 'failed_delivery', 'delivered', 'completed') THEN
    RAISE EXCEPTION 'ORDER_CLOSED: لا يمكن تسجيل عربون لطلب ملغى أو مكتمل';
  END IF;

  IF v_ord.sales_journal_entry_id IS NOT NULL THEN
    RAISE EXCEPTION 'ORDER_ALREADY_POSTED: الطلب مرحّل محاسبياً بالفعل — استخدم تسوية المبيعات';
  END IF;

  IF ROUND(COALESCE(v_ord.deposit_paid, 0) + v_amt, 3) > ROUND(COALESCE(v_ord.total_amount, 0), 3) THEN
    RAISE EXCEPTION 'DEPOSIT_EXCEEDS_TOTAL: إجمالي العربون يتجاوز قيمة الطلب (% د.ل)', v_ord.total_amount;
  END IF;

  -- AUD-06 (P1): Strictly require an active non-group Cash (1110) or Bank (112x) account
  IF NOT EXISTS (
    SELECT 1 FROM public.chart_of_accounts
    WHERE restaurant_id = p_restaurant_id
      AND code = v_t_code
      AND is_active = true
      AND is_group = false
      AND (code = '1110' OR code LIKE '112%')
  ) THEN
    RAISE EXCEPTION 'INVALID_TREASURY: حساب الخزينة/المصرف (%) غير صالح أو ليس حساب نقدية/مصرف نشطاً (1110 أو 112x)', v_t_code;
  END IF;

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    v_date,
    'payment',
    'استلام عربون حجز للطلب #' || COALESCE(v_ord.display_number::text, '') || COALESCE(' — ' || NULLIF(btrim(p_note), ''), ''),
    jsonb_build_array(
      jsonb_build_object(
        'account_code', v_t_code, 'debit', v_amt, 'credit', 0,
        'memo', 'قبض عربون زبون — ' || COALESCE(v_ord.customer_name, '')
      ),
      jsonb_build_object(
        'system_key', 'CUSTOMER_DEPOSITS', 'debit', 0, 'credit', v_amt,
        'memo', 'التزام عربون حجز (2120) — طلب #' || COALESCE(v_ord.display_number::text, '')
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
      'deposit_added', 0,
      'deposit_paid_total', ROUND(COALESCE(v_ord.deposit_paid, 0), 3),
      'journal_entry_id', v_je_res->>'journal_entry_id',
      'entry_number', v_je_res->>'entry_number'
    );
  END IF;

  IF NOT COALESCE(v_ord.deposit_stock_reserved, false) THEN
    v_reserve_now := true;
    FOR v_item IN
      SELECT oi.variant_id,
             SUM(GREATEST(0, oi.quantity - COALESCE(oi.returned_qty, 0)))::int AS qty
      FROM public.order_items oi
      WHERE oi.order_id = v_ord.id AND oi.variant_id IS NOT NULL
      GROUP BY oi.variant_id
      HAVING SUM(GREATEST(0, oi.quantity - COALESCE(oi.returned_qty, 0))) > 0
      ORDER BY oi.variant_id ASC
    LOOP
      UPDATE public.product_variants
      SET reserved_qty = reserved_qty + v_item.qty, updated_at = now()
      WHERE id = v_item.variant_id AND restaurant_id = p_restaurant_id AND is_dynamic = false;
    END LOOP;
  END IF;

  UPDATE public.orders
  SET deposit_paid             = ROUND(COALESCE(deposit_paid, 0) + v_amt, 3),
      deposit_journal_entry_id = COALESCE(deposit_journal_entry_id, (v_je_res->>'journal_entry_id')::uuid),
      deposit_stock_reserved   = CASE WHEN v_reserve_now THEN true ELSE deposit_stock_reserved END,
      updated_at               = now()
  WHERE id = v_ord.id;

  RETURN jsonb_build_object(
    'ok', true,
    'idempotent_replay', false,
    'order_id', v_ord.id,
    'deposit_added', v_amt,
    'deposit_paid_total', ROUND(COALESCE(v_ord.deposit_paid, 0) + v_amt, 3),
    'journal_entry_id', v_je_res->>'journal_entry_id',
    'entry_number', v_je_res->>'entry_number'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.record_customer_deposit_accounting(UUID, UUID, NUMERIC, TEXT, DATE, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_customer_deposit_accounting(UUID, UUID, NUMERIC, TEXT, DATE, TEXT, TEXT) TO authenticated;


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

  -- AUD-06 (P1): Strictly require an active non-group Cash (1110) or Bank (112x) account
  IF NOT EXISTS (
    SELECT 1 FROM public.chart_of_accounts
    WHERE restaurant_id = p_restaurant_id
      AND code = v_t_code
      AND is_active = true
      AND is_group = false
      AND (code = '1110' OR code LIKE '112%')
  ) THEN
    RAISE EXCEPTION 'INVALID_TREASURY: حساب الخزينة/المصرف (%) غير صالح أو ليس حساب نقدية/مصرف نشطاً (1110 أو 112x)', v_t_code;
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


-- ============================================================================
-- PART D (AUD-07 / P1): Idempotency Advisory Lock in create_odoo_store_order
-- ============================================================================

CREATE OR REPLACE FUNCTION public.create_odoo_store_order(
  p_restaurant_id     UUID,
  p_customer_name     TEXT,
  p_customer_phone    TEXT,
  p_customer_whatsapp TEXT DEFAULT '',
  p_delivery_address  TEXT DEFAULT '',
  p_gps_lat           DOUBLE PRECISION DEFAULT NULL,
  p_gps_lng           DOUBLE PRECISION DEFAULT NULL,
  p_delivery_fee      NUMERIC(15,3) DEFAULT 0,
  p_deposit_paid      NUMERIC(15,3) DEFAULT 0,
  p_order_note        TEXT DEFAULT '',
  p_items             JSONB DEFAULT '[]'::jsonb,
  p_delivery_zone_id  UUID DEFAULT NULL,
  p_promo_code        TEXT DEFAULT NULL,
  p_idempotency_key   TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_tz               TEXT;
  v_today            DATE;
  v_display_number   INTEGER;
  v_cycle_number     SMALLINT;
  v_tracking_code    TEXT;
  v_is_staff         BOOLEAN := false;
  v_fp               TEXT;
  v_idem_key         TEXT := NULLIF(left(btrim(COALESCE(p_idempotency_key, '')), 120), '');
  v_existing_ord     public.orders%ROWTYPE;
  v_order_id         UUID;
  v_item             JSONB;
  v_prod_id          UUID;
  v_var_id           UUID;
  v_explicit_var     BOOLEAN;
  v_ptav_ids         UUID[];
  v_no_var_ids       UUID[];
  v_no_var_extra     NUMERIC(15,3) := 0;
  v_custom_vals      JSONB;
  v_qty              INTEGER;
  v_var              RECORD;
  v_unit_price       NUMERIC(15,3);
  v_subtotal         NUMERIC(15,3) := 0;
  v_delivery_fee     NUMERIC(15,3) := 0;
  v_discount_amount  NUMERIC(15,3) := 0;
  v_promo_code_clean TEXT := NULLIF(upper(btrim(COALESCE(p_promo_code, ''))), '');
  v_promo            public.promo_codes%ROWTYPE;
  v_free_delivery    BOOLEAN := false;
  v_zone_name        TEXT := NULL;
  v_quote            JSONB;
  v_deposit_paid     NUMERIC(15,3) := 0;
  v_total            NUMERIC(15,3);
  v_new_balance      INTEGER;
  v_variant_label    TEXT;
  v_items_json       JSONB := '[]'::jsonb;
  v_resolved_items   JSONB := '[]'::jsonb;
  v_lock_var_ids     UUID[] := '{}';
  v_ord_idx          INTEGER := 0;
BEGIN
  v_is_staff := public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager','cashier']);

  IF v_idem_key IS NOT NULL THEN
    -- AUD-07 (P1): Serialize concurrent retries with the same idempotency_key
    -- so the second caller receives idempotent_replay=true instead of 23505.
    PERFORM pg_advisory_xact_lock(
      hashtext('ord_idem:' || p_restaurant_id::text || ':' || v_idem_key)
    );

    SELECT * INTO v_existing_ord
    FROM public.orders
    WHERE restaurant_id = p_restaurant_id
      AND idempotency_key = v_idem_key
    LIMIT 1;

    IF FOUND THEN
      RETURN jsonb_build_object(
        'idempotent_replay', true,
        'order_id', v_existing_ord.id,
        'display_number', v_existing_ord.display_number,
        'tracking_code', v_existing_ord.tracking_code,
        'subtotal', v_existing_ord.subtotal_amount,
        'promo_code', v_existing_ord.promo_code,
        'discount_amount', COALESCE(v_existing_ord.discount_amount, 0),
        'delivery_fee', COALESCE(v_existing_ord.delivery_fee, 0),
        'total', v_existing_ord.total_amount,
        'deposit_paid', COALESCE(v_existing_ord.deposit_paid, 0),
        'cod_due', GREATEST(0, ROUND(v_existing_ord.total_amount - COALESCE(v_existing_ord.deposit_paid, 0), 3))
      );
    END IF;
  END IF;

  v_fp := public._rate_limit_client_fp('');

  IF NOT public.enforce_rpc_rate_limit(
       'create_odoo_store_order:' || p_restaurant_id::text || ':' || v_fp,
       CASE WHEN v_is_staff THEN 60 ELSE 10 END,
       60
     ) THEN
    RAISE EXCEPTION 'RATE_LIMIT_EXCEEDED: تم تجاوز الحد المسموح للطلبات من هذا الاتصال — يرجى المحاولة بعد دقيقة';
  END IF;

  IF v_fp LIKE 'fp:%' THEN
    IF NOT public.enforce_rpc_rate_limit(
         'create_odoo_store_order:' || p_restaurant_id::text || ':null_ip_store',
         CASE WHEN v_is_staff THEN 60 ELSE 30 END,
         60
       ) THEN
      RAISE EXCEPTION 'RATE_LIMIT_EXCEEDED: الضغط مرتفع حالياً على المتجر — يرجى المحاولة بعد دقيقة';
    END IF;
  END IF;

  IF NOT public.enforce_rpc_rate_limit(
       'create_odoo_store_order:' || p_restaurant_id::text || ':client:' || md5(COALESCE(NULLIF(regexp_replace(COALESCE(p_customer_phone, ''), '\D', '', 'g'), ''), 'anon')),
       5, 60
     ) THEN
    RAISE EXCEPTION 'RATE_LIMIT_EXCEEDED: تم تجاوز الحد المسموح لطلباتك — يرجى المحاولة بعد دقيقة';
  END IF;
  IF NOT public.enforce_rpc_rate_limit('create_odoo_store_order:' || p_restaurant_id::text || ':global', 120, 60) THEN
    RAISE EXCEPTION 'RATE_LIMIT_EXCEEDED: الضغط مرتفع حالياً على المتجر — يرجى المحاولة بعد دقيقة';
  END IF;

  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'Order must contain at least one item';
  END IF;
  IF jsonb_array_length(p_items) > 50 THEN
    RAISE EXCEPTION 'Order cannot exceed 50 items';
  END IF;

  SELECT timezone INTO v_tz
  FROM public.restaurants
  WHERE id = p_restaurant_id AND is_active = true;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'STORE_NOT_FOUND: المتجر غير موجود أو غير نشط';
  END IF;

  IF NOT v_is_staff
     AND p_delivery_zone_id IS NULL
     AND EXISTS (
       SELECT 1 FROM public.delivery_zones dz
       WHERE dz.restaurant_id = p_restaurant_id AND dz.is_active = true
     ) THEN
    RAISE EXCEPTION 'DELIVERY_ZONE_REQUIRED: يجب اختيار منطقة التوصيل لإتمام الطلب';
  END IF;

  v_today := (now() AT TIME ZONE COALESCE(v_tz, 'Africa/Tripoli'))::date;
  v_deposit_paid := 0;

  SELECT nq.display_number, nq.cycle_number
  INTO v_display_number, v_cycle_number
  FROM public.next_queue_number(p_restaurant_id, v_today) AS nq;

  v_tracking_code := 'OB-' || upper(substr(md5(gen_random_uuid()::text), 1, 8));

  INSERT INTO public.orders (
    restaurant_id, service_date, display_number, cycle_number, tracking_code,
    order_type, source_channel,
    customer_name, customer_phone, customer_whatsapp,
    delivery_zone_id, delivery_address, delivery_lat, delivery_lng, gps_lat, gps_lng,
    delivery_fee, deposit_paid, general_notes,
    payment_method, payment_status, status,
    subtotal_amount, discount_amount, total_amount, idempotency_key
  )
  VALUES (
    p_restaurant_id, v_today, v_display_number, v_cycle_number, v_tracking_code,
    'store_delivery', 'storefront',
    left(btrim(COALESCE(p_customer_name, '')), 120),
    left(btrim(COALESCE(p_customer_phone, '')), 30),
    left(btrim(COALESCE(NULLIF(p_customer_whatsapp, ''), p_customer_phone, '')), 30),
    p_delivery_zone_id,
    left(btrim(COALESCE(p_delivery_address, '')), 300),
    CASE WHEN p_gps_lat IS NOT NULL THEN round(p_gps_lat::numeric, 6) ELSE NULL END,
    CASE WHEN p_gps_lng IS NOT NULL THEN round(p_gps_lng::numeric, 6) ELSE NULL END,
    p_gps_lat, p_gps_lng,
    0, v_deposit_paid,
    left(COALESCE(p_order_note, ''), 500),
    'cod', 'cod_pending', 'pending',
    0, 0, 0, v_idem_key
  )
  RETURNING id INTO v_order_id;

  FOR v_item IN
    SELECT elem AS value
    FROM jsonb_array_elements(p_items) WITH ORDINALITY AS t(elem, ord)
    ORDER BY ord ASC
  LOOP
    v_ord_idx := v_ord_idx + 1;
    v_prod_id := NULLIF(v_item->>'product_id', '')::uuid;
    v_qty := COALESCE((v_item->>'qty')::integer, 1);
    IF v_qty < 1 OR v_qty > 100 THEN
      RAISE EXCEPTION 'INVALID_QTY: الكمية لكل صنف يجب أن تكون بين 1 و 100 (المُدخل: %)', v_qty;
    END IF;

    SELECT COALESCE(array_agg(x::uuid), '{}') INTO v_ptav_ids
    FROM jsonb_array_elements_text(COALESCE(v_item->'selected_ptav_ids', '[]'::jsonb)) AS x;

    IF NULLIF(v_item->>'variant_id', '') IS NOT NULL THEN
      v_explicit_var := true;
      v_var_id := (v_item->>'variant_id')::uuid;
    ELSE
      v_explicit_var := false;
      v_var_id := public.resolve_or_create_dynamic_variant(v_prod_id, v_ptav_ids);
    END IF;

    v_lock_var_ids := array_append(v_lock_var_ids, v_var_id);
    v_resolved_items := v_resolved_items || jsonb_build_array(jsonb_build_object(
      'ord', v_ord_idx,
      'variant_id', v_var_id,
      'explicit_var', v_explicit_var,
      'qty', v_qty,
      'selected_ptav_ids', COALESCE(v_item->'selected_ptav_ids', '[]'::jsonb),
      'no_variant_ptav_ids', COALESCE(v_item->'no_variant_ptav_ids', '[]'::jsonb),
      'custom_values', COALESCE(v_item->'custom_values', '{}'::jsonb),
      'variant_label', COALESCE(v_item->>'variant_label', ''),
      'item_note', COALESCE(v_item->>'item_note', '')
    ));
  END LOOP;

  PERFORM pv.id
  FROM public.product_variants pv
  WHERE pv.id = ANY(v_lock_var_ids)
    AND pv.restaurant_id = p_restaurant_id
  ORDER BY pv.id ASC
  FOR UPDATE OF pv;

  FOR v_item IN
    SELECT elem AS value
    FROM jsonb_array_elements(v_resolved_items) AS t(elem)
    ORDER BY (elem->>'variant_id')::uuid ASC, (elem->>'ord')::integer ASC
  LOOP
    v_var_id := (v_item->>'variant_id')::uuid;
    v_explicit_var := COALESCE((v_item->>'explicit_var')::boolean, false);
    v_qty := (v_item->>'qty')::integer;
    v_custom_vals := COALESCE(v_item->'custom_values', '{}'::jsonb);

    SELECT COALESCE(array_agg(x::uuid), '{}') INTO v_ptav_ids
    FROM jsonb_array_elements_text(COALESCE(v_item->'selected_ptav_ids', '[]'::jsonb)) AS x;

    SELECT COALESCE(array_agg(x::uuid), '{}') INTO v_no_var_ids
    FROM jsonb_array_elements_text(COALESCE(v_item->'no_variant_ptav_ids', '[]'::jsonb)) AS x;

    SELECT pv.id, pv.product_id, pv.sku, pv.size, pv.color, pv.price, pv.cost_price,
           pv.moving_avg_cost, pv.stock_qty, pv.is_dynamic, p.name AS product_name
    INTO v_var
    FROM public.product_variants pv
    JOIN public.products p ON p.id = pv.product_id
    WHERE pv.id = v_var_id
      AND pv.restaurant_id = p_restaurant_id
      AND pv.is_active = true
      AND p.is_active = true
    FOR UPDATE OF pv;

    IF v_var.id IS NULL THEN
      RAISE EXCEPTION 'Active variant not found: %', v_var_id;
    END IF;

    IF NOT v_var.is_dynamic AND v_var.stock_qty < v_qty THEN
      RAISE EXCEPTION 'Insufficient stock for SKU % (available: %, requested: %)', v_var.sku, v_var.stock_qty, v_qty;
    END IF;

    SELECT COALESCE(SUM(GREATEST(0, COALESCE(ptav.price_extra, 0))), 0)
    INTO v_no_var_extra
    FROM public.product_template_attribute_values ptav
    JOIN public.product_attributes pa ON pa.id = ptav.attribute_id
    WHERE ptav.id = ANY(v_no_var_ids)
      AND ptav.product_id = v_var.product_id
      AND ptav.restaurant_id = p_restaurant_id
      AND ptav.ptav_active = true
      AND pa.create_variant = 'no_variant';

    IF v_explicit_var THEN
      v_unit_price := ROUND(GREATEST(0, COALESCE(v_var.price, 0)) + v_no_var_extra, 3);
    ELSIF cardinality(v_ptav_ids) > 0 THEN
      v_unit_price := ROUND(GREATEST(0, public.calculate_combination_price(v_var.product_id, v_ptav_ids)) + v_no_var_extra, 3);
    ELSE
      v_unit_price := ROUND(GREATEST(0, COALESCE(v_var.price, 0)) + v_no_var_extra, 3);
    END IF;

    IF NOT v_var.is_dynamic THEN
      v_new_balance := v_var.stock_qty - v_qty;
      UPDATE public.product_variants
      SET stock_qty = v_new_balance, updated_at = now()
      WHERE id = v_var.id;

      INSERT INTO public.stock_movements (
        restaurant_id, variant_id, movement_type, qty_delta, balance_after, ref_order_id, note
      )
      VALUES (
        p_restaurant_id, v_var.id, 'SALE', -v_qty, v_new_balance, v_order_id, 'بيع طلب متجر'
      );
    END IF;

    v_variant_label := COALESCE(
      NULLIF(btrim(COALESCE(v_item->>'variant_label', '')), ''),
      NULLIF(btrim(concat_ws(' / ', NULLIF(v_var.color, ''), NULLIF(v_var.size, ''))), ''),
      v_var.sku
    );

    INSERT INTO public.order_items (
      restaurant_id, order_id, dish_id, variant_id, sku, variant_label,
      dish_name, unit_price, unit_cost_snapshot, quantity,
      no_variant_ptav_ids, custom_values, item_note
    )
    VALUES (
      p_restaurant_id, v_order_id, v_var.product_id, v_var.id, v_var.sku, v_variant_label,
      v_var.product_name || ' [' || v_var.sku || ']',
      v_unit_price, COALESCE(NULLIF(v_var.moving_avg_cost, 0), v_var.cost_price, 0), v_qty,
      v_no_var_ids, v_custom_vals,
      COALESCE(v_item->>'item_note', '')
    );

    v_items_json := v_items_json || jsonb_build_array(jsonb_build_object(
      'product_id', v_var.product_id,
      'variant_id', v_var.id,
      'sku', v_var.sku,
      'name', v_var.product_name,
      'variant_label', v_variant_label,
      'qty', v_qty,
      'unit_price', v_unit_price,
      'line_total', ROUND(v_unit_price * v_qty, 3)
    ));

    v_subtotal := ROUND(v_subtotal + ROUND(v_unit_price * v_qty, 3), 3);
  END LOOP;

  IF v_promo_code_clean IS NOT NULL THEN
    SELECT * INTO v_promo
    FROM public.promo_codes
    WHERE restaurant_id = p_restaurant_id
      AND upper(code) = v_promo_code_clean
      AND is_active = true
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'INVALID_PROMO_CODE: كود الخصم (%) غير صالح أو غير نشط', v_promo_code_clean;
    END IF;
    IF v_promo.expires_at IS NOT NULL AND v_promo.expires_at < v_today THEN
      RAISE EXCEPTION 'PROMO_EXPIRED: انتهت صلاحية كود الخصم (%)', v_promo_code_clean;
    END IF;
    IF v_promo.max_uses IS NOT NULL AND v_promo.used_count >= v_promo.max_uses THEN
      RAISE EXCEPTION 'PROMO_LIMIT_REACHED: تم استنفاد الحد الأقصى لاستخدام الكوبون (%)', v_promo_code_clean;
    END IF;
    IF v_subtotal < COALESCE(v_promo.min_order_amount, 0) THEN
      RAISE EXCEPTION 'PROMO_MIN_ORDER: الحد الأدنى للطلب لهذا الكوبون هو % د.ل', v_promo.min_order_amount;
    END IF;

    IF v_promo.discount_type = 'percent' THEN
      v_discount_amount := LEAST(v_subtotal, ROUND(v_subtotal * (v_promo.discount_value / 100.0), 3));
    ELSIF v_promo.discount_type = 'fixed' THEN
      v_discount_amount := LEAST(v_subtotal, ROUND(v_promo.discount_value, 3));
    ELSIF v_promo.discount_type = 'free_delivery' THEN
      v_free_delivery := true;
    END IF;

    UPDATE public.promo_codes
    SET used_count = used_count + 1
    WHERE id = v_promo.id;
  END IF;

  IF p_delivery_zone_id IS NOT NULL THEN
    v_quote := public.get_delivery_quote(p_restaurant_id, p_delivery_zone_id, v_subtotal);
    IF COALESCE((v_quote->>'ok')::boolean, false) IS NOT TRUE THEN
      RAISE EXCEPTION 'INVALID_DELIVERY_ZONE: %', COALESCE(v_quote->>'error', 'منطقة التوصيل غير صالحة');
    END IF;
    v_delivery_fee := ROUND(COALESCE((v_quote->>'fee')::numeric, 0), 3);
    v_zone_name := v_quote->>'zone_name';
  ELSIF v_is_staff THEN
    v_delivery_fee := GREATEST(0, ROUND(COALESCE(p_delivery_fee, 0), 3));
  ELSE
    v_delivery_fee := 0;
  END IF;

  IF v_free_delivery THEN
    v_delivery_fee := 0;
  END IF;

  v_total := GREATEST(0, ROUND(v_subtotal - v_discount_amount + v_delivery_fee, 3));

  UPDATE public.orders
  SET subtotal_amount    = v_subtotal,
      promo_code         = v_promo_code_clean,
      discount_amount    = v_discount_amount,
      delivery_fee       = v_delivery_fee,
      delivery_zone_name = v_zone_name,
      deposit_paid       = v_deposit_paid,
      total_amount       = v_total,
      items_json         = v_items_json,
      updated_at         = now()
  WHERE id = v_order_id;

  RETURN jsonb_build_object(
    'order_id', v_order_id,
    'display_number', v_display_number,
    'tracking_code', v_tracking_code,
    'subtotal', v_subtotal,
    'promo_code', v_promo_code_clean,
    'discount_amount', v_discount_amount,
    'delivery_fee', v_delivery_fee,
    'total', v_total,
    'deposit_paid', v_deposit_paid,
    'cod_due', GREATEST(0, ROUND(v_total - v_deposit_paid, 3))
  );
END;
$$;

REVOKE ALL ON FUNCTION public.create_odoo_store_order(UUID, TEXT, TEXT, TEXT, TEXT, DOUBLE PRECISION, DOUBLE PRECISION, NUMERIC, NUMERIC, TEXT, JSONB, UUID, TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.create_odoo_store_order(UUID, TEXT, TEXT, TEXT, TEXT, DOUBLE PRECISION, DOUBLE PRECISION, NUMERIC, NUMERIC, TEXT, JSONB, UUID, TEXT, TEXT) TO anon, authenticated;


-- ============================================================================
-- PART E (AUD-08 / P1): Legacy RPC Hardening
--   - get_period_analytics: exclude 'failed_delivery' + 3dp LYD rounding
--   - get_loyalty_status: per-phone bucket + null-IP global cap (no shared DoS)
--   - calculate_combination_price: require active product & store + 3dp LYD
-- ============================================================================

CREATE OR REPLACE FUNCTION public.get_period_analytics(
  p_restaurant_id UUID,
  p_days          INT DEFAULT 30
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_days    INT := GREATEST(1, LEAST(COALESCE(p_days, 30), 365));
  v_since   DATE := (CURRENT_DATE - (v_days - 1));
  v_summary JSONB;
  v_by_type JSONB;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager']) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'غير مصرّح بعرض التقارير');
  END IF;

  SELECT jsonb_build_object(
    'days', v_days,
    'since_date', v_since,
    'total_orders', COUNT(*) FILTER (WHERE status NOT IN ('cancelled','delivery_failed','failed_delivery')),
    'cancelled_orders', COUNT(*) FILTER (WHERE status IN ('cancelled','delivery_failed','failed_delivery')),
    'priced_orders', COUNT(*) FILTER (WHERE status NOT IN ('cancelled','delivery_failed','failed_delivery') AND total_amount > 0),
    'total_revenue', COALESCE(ROUND(SUM(total_amount) FILTER (WHERE status NOT IN ('cancelled','delivery_failed','failed_delivery')), 3), 0),
    'delivery_revenue', COALESCE(ROUND(SUM(delivery_fee) FILTER (WHERE status NOT IN ('cancelled','delivery_failed','failed_delivery') AND order_type = 'store_delivery'), 3), 0),
    'avg_invoice', COALESCE(ROUND(AVG(total_amount) FILTER (WHERE status NOT IN ('cancelled','delivery_failed','failed_delivery') AND total_amount > 0), 3), 0)
  )
  INTO v_summary
  FROM public.orders
  WHERE restaurant_id = p_restaurant_id
    AND service_date >= v_since;

  SELECT COALESCE(jsonb_object_agg(order_type, cnt), '{}'::jsonb)
  INTO v_by_type
  FROM (
    SELECT order_type, COUNT(*) AS cnt
    FROM public.orders
    WHERE restaurant_id = p_restaurant_id
      AND service_date >= v_since
      AND status NOT IN ('cancelled','delivery_failed','failed_delivery')
    GROUP BY order_type
  ) t;

  RETURN jsonb_build_object('ok', true, 'summary', v_summary, 'by_type', v_by_type);
END;
$$;

REVOKE ALL ON FUNCTION public.get_period_analytics(UUID, INT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_period_analytics(UUID, INT) TO authenticated;


CREATE OR REPLACE FUNCTION public.get_loyalty_status(
  p_restaurant_id  UUID,
  p_customer_phone TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_phone     TEXT := regexp_replace(COALESCE(p_customer_phone, ''), '[^0-9]', '', 'g');
  v_pts       INTEGER := 0;
  v_client_ip TEXT := NULLIF(btrim(COALESCE(public._extract_trusted_client_ip(), '')), '');
  v_phone_key TEXT := substr(md5(COALESCE(NULLIF(v_phone, ''), 'short')), 1, 16);
BEGIN
  -- AUD-08 (P1): Per-phone rate limit prevents enumeration without shared 'unknown' IP DoS
  IF NOT public.enforce_rpc_rate_limit(
    'get_loyalty_status:' || COALESCE(p_restaurant_id::text, 'none') || ':ph:' || v_phone_key,
    10,
    60
  ) THEN
    RETURN jsonb_build_object(
      'ok', false,
      'error', 'تم تجاوز الحد المسموح للاستعلام عن نقاط الولاء لهذا الرقم. يرجى المحاولة بعد دقيقة.'
    );
  END IF;

  IF v_client_ip IS NOT NULL AND v_client_ip <> 'unknown' THEN
    IF NOT public.enforce_rpc_rate_limit(
      'get_loyalty_status:' || COALESCE(p_restaurant_id::text, 'none') || ':ip:' || substr(md5(v_client_ip), 1, 16),
      20,
      60
    ) THEN
      RETURN jsonb_build_object(
        'ok', false,
        'error', 'تم تجاوز الحد المسموح للاستعلام عن نقاط الولاء. يرجى المحاولة بعد دقيقة.'
      );
    END IF;
  ELSE
    -- High per-store safety cap when trusted client IP header is unavailable
    IF NOT public.enforce_rpc_rate_limit(
      'get_loyalty_status:' || COALESCE(p_restaurant_id::text, 'none') || ':null_ip_global',
      120,
      60
    ) THEN
      RETURN jsonb_build_object(
        'ok', false,
        'error', 'الضغط مرتفع حالياً على استعلام نقاط الولاء. يرجى المحاولة بعد دقيقة.'
      );
    END IF;
  END IF;

  IF length(v_phone) < 6 THEN
    RETURN jsonb_build_object('ok', true, 'points', 0, 'reward_unlocked', false, 'threshold', 3);
  END IF;

  SELECT COALESCE(SUM(points_delta), 0) INTO v_pts
  FROM public.loyalty_ledger
  WHERE restaurant_id = p_restaurant_id AND customer_phone = v_phone;

  RETURN jsonb_build_object(
    'ok', true,
    'points', GREATEST(0, v_pts),
    'reward_unlocked', (v_pts >= 3),
    'threshold', 3,
    'discount_percent', CASE WHEN v_pts >= 3 THEN 10 ELSE 0 END
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_loyalty_status(UUID, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_loyalty_status(UUID, TEXT) TO anon, authenticated;


ALTER TABLE public.products
  ALTER COLUMN base_price TYPE NUMERIC(15,3);
ALTER TABLE public.product_template_attribute_values
  ALTER COLUMN price_extra TYPE NUMERIC(15,3);

CREATE OR REPLACE FUNCTION public.calculate_combination_price(
  p_product_id UUID,
  p_ptav_ids   UUID[]
)
RETURNS NUMERIC(15,3)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_base  NUMERIC(15,3);
  v_extra NUMERIC(15,3);
BEGIN
  -- AUD-08 (P1): Require both product and restaurant to be active; preserve 3dp LYD
  SELECT p.base_price INTO v_base
  FROM public.products p
  JOIN public.restaurants r ON r.id = p.restaurant_id
  WHERE p.id = p_product_id
    AND p.is_active = true
    AND r.is_active = true;

  IF v_base IS NULL THEN
    RAISE EXCEPTION 'Product not found or inactive: %', p_product_id;
  END IF;

  SELECT COALESCE(SUM(price_extra), 0) INTO v_extra
  FROM public.product_template_attribute_values
  WHERE product_id = p_product_id
    AND ptav_active = true
    AND id = ANY(p_ptav_ids);

  RETURN ROUND(GREATEST(0, v_base + v_extra), 3);
END;
$$;

REVOKE ALL ON FUNCTION public.calculate_combination_price(UUID, UUID[]) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.calculate_combination_price(UUID, UUID[]) TO anon, authenticated;

COMMIT;
