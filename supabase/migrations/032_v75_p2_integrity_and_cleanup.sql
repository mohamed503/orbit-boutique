-- ============================================================================
-- Migration 032: v7.5.0 Batch 4 (P2) — Failed Delivery Assignment Sync & Dynamic Variant Purchase Guard
-- Fixes: AUD-13 (update delivery_assignments.status = 'delivery_failed' in record_failed_delivery_accounting)
--        AUD-14 (reject is_dynamic = true variants in post_purchase_invoice)
-- ============================================================================
BEGIN;

-- 1. AUD-13: Sync delivery_assignments on failed delivery accounting
CREATE OR REPLACE FUNCTION public.record_failed_delivery_accounting(
  p_restaurant_id       UUID,
  p_order_id            UUID,
  p_delivery_fee_bearer TEXT DEFAULT 'store',
  p_post_date           DATE DEFAULT NULL,
  p_note                TEXT DEFAULT '',
  p_idempotency_key     TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ord                   public.orders%ROWTYPE;
  v_date                  DATE := COALESCE(p_post_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_bearer                TEXT := LOWER(COALESCE(NULLIF(btrim(p_delivery_fee_bearer), ''), 'store'));
  v_item                  RECORD;
  v_var                   RECORD;
  v_new_qty               INTEGER;
  v_new_avg               NUMERIC(14,4);
  v_line_cost             NUMERIC(15,3);
  v_total_cost            NUMERIC(15,3) := 0;
  v_has_posted_sale_je    BOOLEAN := false;
  v_orig_collection_key   TEXT := NULL;
  v_orig_collection_amt   NUMERIC(15,3) := NULL;
  v_orig_deposit_debited  NUMERIC(15,3) := 0;
  v_collection_rev        NUMERIC(15,3) := 0;
  v_cod_due               NUMERIC(15,3) := 0;
  v_deliv_fee             NUMERIC(15,3) := 0;
  v_avail_deposit         NUMERIC(15,3) := 0;
  v_deposit_forfeit       NUMERIC(15,3) := 0;
  v_store_fee_absorbed    NUMERIC(15,3) := 0;
  v_je_lines              JSONB := '[]'::jsonb;
  v_je_type               TEXT := 'sales_return';
  v_je_res                JSONB;
  v_exp_key               TEXT := 'OPEX_DELIVERY';
BEGIN
  IF NOT (
    public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager','cashier'])
    OR current_setting('app.courier_rpc_order_id', true) = p_order_id::text
  ) THEN
    RAISE EXCEPTION 'FORBIDDEN: تسجيل فشل التوصيل يتطلب صلاحية موظف مخوّل';
  END IF;

  IF v_bearer = 'customer' THEN
    v_bearer := 'customer_deposit';
  END IF;

  IF v_bearer NOT IN ('store', 'customer_deposit', 'none') THEN
    RAISE EXCEPTION 'INVALID_BEARER: قيمة متحمل رسوم التوصيل غير صالحة (%)', p_delivery_fee_bearer;
  END IF;

  SELECT * INTO v_ord
  FROM public.orders
  WHERE id = p_order_id AND restaurant_id = p_restaurant_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ORDER_NOT_FOUND: الطلب غير موجود';
  END IF;

  IF v_ord.status IN ('cancelled', 'delivery_failed', 'failed_delivery') THEN
    RAISE EXCEPTION 'ALREADY_CLOSED: الطلب ملغى أو مسجّل كفشل توصيل مسبقاً';
  END IF;

  IF v_ord.cod_settled THEN
    RAISE EXCEPTION 'COD_ALREADY_SETTLED: تمت تصفية عهدة هذا الطلب مسبقاً — استخدم شاشة المرتجعات';
  END IF;

  FOR v_item IN
    SELECT oi.id, oi.variant_id, GREATEST(0, oi.quantity - COALESCE(oi.returned_qty, 0))::int AS rem_qty,
           oi.unit_cost_snapshot
    FROM public.order_items oi
    WHERE oi.order_id = v_ord.id AND oi.variant_id IS NOT NULL
    ORDER BY oi.variant_id ASC
  LOOP
    IF v_item.rem_qty <= 0 THEN CONTINUE; END IF;

    SELECT * INTO v_var
    FROM public.product_variants
    WHERE id = v_item.variant_id AND restaurant_id = p_restaurant_id
    FOR UPDATE;

    IF FOUND AND NOT v_var.is_dynamic THEN
      v_line_cost := ROUND(v_item.rem_qty * COALESCE(NULLIF(v_item.unit_cost_snapshot, 0), v_var.moving_avg_cost, 0), 3);
      v_total_cost := ROUND(v_total_cost + v_line_cost, 3);
      v_new_qty := v_var.stock_qty + v_item.rem_qty;
      v_new_avg := CASE WHEN v_new_qty > 0
        THEN ROUND(((v_var.stock_qty * v_var.moving_avg_cost) + v_line_cost) / v_new_qty, 4)
        ELSE v_var.moving_avg_cost END;

      UPDATE public.product_variants
      SET stock_qty       = v_new_qty,
          moving_avg_cost = v_new_avg,
          cost_price      = ROUND(v_new_avg, 3),
          updated_at      = now()
      WHERE id = v_var.id;

      INSERT INTO public.stock_movements (
        restaurant_id, variant_id, movement_type, qty_delta, balance_after,
        unit_cost, total_cost, avg_cost_after, ref_order_id, note
      )
      VALUES (
        p_restaurant_id, v_var.id, 'RETURN_RESTOCK', v_item.rem_qty, v_new_qty,
        COALESCE(NULLIF(v_item.unit_cost_snapshot, 0), v_var.moving_avg_cost, 0),
        v_line_cost, v_new_avg, v_ord.id,
        'إرجاع مخزون — فشل توصيل' || COALESCE(': ' || NULLIF(btrim(p_note), ''), '')
      );
    END IF;
  END LOOP;

  v_deliv_fee := ROUND(COALESCE(v_ord.delivery_fee, 0), 3);

  IF NOT EXISTS (
    SELECT 1 FROM public.chart_of_accounts
    WHERE restaurant_id = p_restaurant_id AND system_key = 'OPEX_DELIVERY'
  ) THEN
    v_exp_key := 'OPEX_GENERAL';
  END IF;

  v_has_posted_sale_je := (
    v_ord.sales_journal_entry_id IS NOT NULL
    AND EXISTS (
      SELECT 1 FROM public.journal_entries je
      WHERE je.id = v_ord.sales_journal_entry_id
        AND je.restaurant_id = p_restaurant_id
        AND je.status = 'posted'
    )
  );

  IF v_has_posted_sale_je THEN
    SELECT a.system_key, ROUND(SUM(jl.debit), 3)
    INTO v_orig_collection_key, v_orig_collection_amt
    FROM public.journal_lines jl
    JOIN public.chart_of_accounts a ON a.id = jl.account_id
    WHERE jl.journal_entry_id = v_ord.sales_journal_entry_id
      AND a.system_key IN ('CASH', 'BANK', 'AR_CUSTOMERS', 'COD_RECEIVABLE')
      AND jl.debit > 0
    GROUP BY a.system_key
    ORDER BY SUM(jl.debit) DESC
    LIMIT 1;

    IF v_orig_collection_key IS NULL THEN
      v_orig_collection_key := CASE
        WHEN LOWER(COALESCE(v_ord.payment_method, 'cod')) IN ('cash', 'pos_cash') THEN 'CASH'
        WHEN LOWER(COALESCE(v_ord.payment_method, 'cod')) IN ('bank', 'card', 'transfer', 'lypay', 'sadad', 'moamalat') THEN 'BANK'
        WHEN LOWER(COALESCE(v_ord.payment_method, 'cod')) IN ('ar', 'credit') THEN 'AR_CUSTOMERS'
        ELSE 'COD_RECEIVABLE'
      END;
    END IF;

    SELECT COALESCE(ROUND(SUM(jl.debit), 3), 0)
    INTO v_orig_deposit_debited
    FROM public.journal_lines jl
    JOIN public.chart_of_accounts a ON a.id = jl.account_id
    WHERE jl.journal_entry_id = v_ord.sales_journal_entry_id
      AND a.system_key = 'CUSTOMER_DEPOSITS'
      AND jl.debit > 0;

    IF v_orig_collection_key = 'COD_RECEIVABLE' THEN
      v_collection_rev := GREATEST(0, ROUND(
        COALESCE(v_ord.subtotal_amount, 0) + COALESCE(v_ord.delivery_fee, 0)
        - COALESCE(v_ord.discount_amount, 0) - COALESCE(v_ord.deposit_paid, 0)
        + COALESCE(v_ord.cod_receivable_adjustment, 0),
        3
      ));
      v_cod_due := v_collection_rev;
    ELSE
      v_collection_rev := GREATEST(0, COALESCE(
        v_orig_collection_amt,
        ROUND(
          COALESCE(v_ord.subtotal_amount, 0) + COALESCE(v_ord.delivery_fee, 0)
          - COALESCE(v_ord.discount_amount, 0) - COALESCE(v_ord.deposit_paid, 0),
          3
        )
      ));
      v_cod_due := 0;
    END IF;

    IF v_collection_rev > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(
        jsonb_build_object(
          'system_key', 'SALES_RETURNS',
          'debit', v_collection_rev,
          'credit', 0,
          'memo', 'إلغاء مبيعات — فشل توصيل طلب #' || COALESCE(v_ord.display_number::text, '')
        ),
        jsonb_build_object(
          'system_key', v_orig_collection_key,
          'debit', 0,
          'credit', v_collection_rev,
          'party_type', CASE WHEN v_orig_collection_key = 'COD_RECEIVABLE' AND v_ord.courier_id IS NOT NULL THEN 'courier' ELSE NULL END,
          'party_id', CASE WHEN v_orig_collection_key = 'COD_RECEIVABLE' THEN v_ord.courier_id ELSE NULL END,
          'memo', CASE WHEN v_orig_collection_key = 'COD_RECEIVABLE'
                       THEN 'إقفال عهدة COD لفشل التوصيل'
                       ELSE 'عكس تحصيل مبيعات لفشل التوصيل (' || v_orig_collection_key || ')' END
        )
      );
    END IF;

    IF v_orig_deposit_debited > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(
        jsonb_build_object(
          'system_key', 'SALES_RETURNS',
          'debit', v_orig_deposit_debited,
          'credit', 0,
          'memo', 'إلغاء مبيعات (جزء العربون) — فشل توصيل طلب #' || COALESCE(v_ord.display_number::text, '')
        ),
        jsonb_build_object(
          'system_key', 'CUSTOMER_DEPOSITS',
          'debit', 0,
          'credit', v_orig_deposit_debited,
          'memo', 'استعادة التزام عربون زبون (2120) لفشل التوصيل'
        )
      );
    END IF;

    IF v_total_cost > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(
        jsonb_build_object('system_key', 'INVENTORY', 'debit', v_total_cost, 'credit', 0, 'memo', 'إعادة مخزون فشل التوصيل'),
        jsonb_build_object('system_key', 'COGS', 'debit', 0, 'credit', v_total_cost, 'memo', 'عكس تكلفة البضاعة لفشل التوصيل')
      );
    END IF;
  END IF;

  IF v_bearer = 'store' AND v_deliv_fee > 0 THEN
    v_store_fee_absorbed := v_deliv_fee;
    v_je_lines := v_je_lines || jsonb_build_array(
      jsonb_build_object(
        'system_key', v_exp_key,
        'debit', v_deliv_fee,
        'credit', 0,
        'memo', 'تحمل المتجر رسوم توصيل فاشل #' || COALESCE(v_ord.display_number::text, '')
      ),
      jsonb_build_object(
        'system_key', 'CASH',
        'debit', 0,
        'credit', v_deliv_fee,
        'memo', 'سداد أجرة مندوب لتوصيل فاشل'
      )
    );
  ELSIF v_bearer = 'customer_deposit' AND v_deliv_fee > 0 THEN
    v_avail_deposit := CASE
      WHEN v_ord.deposit_journal_entry_id IS NOT NULL
       AND EXISTS (
         SELECT 1 FROM public.journal_entries je
         WHERE je.id = v_ord.deposit_journal_entry_id
           AND je.restaurant_id = p_restaurant_id
           AND je.status = 'posted'
       )
        THEN GREATEST(0, ROUND(COALESCE(v_ord.deposit_paid, 0), 3))
      ELSE 0
    END;
    v_deposit_forfeit := LEAST(v_avail_deposit, v_deliv_fee);
    v_store_fee_absorbed := ROUND(v_deliv_fee - v_deposit_forfeit, 3);

    IF v_deposit_forfeit > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(
        jsonb_build_object(
          'system_key', 'CUSTOMER_DEPOSITS',
          'debit', v_deposit_forfeit,
          'credit', 0,
          'memo', 'خصم رسوم توصيل فاشل من عربون الزبون (2120) — طلب #' || COALESCE(v_ord.display_number::text, '')
        ),
        jsonb_build_object(
          'system_key', 'DELIVERY_REVENUE',
          'debit', 0,
          'credit', v_deposit_forfeit,
          'memo', 'إيراد توصيل مستقطع من عربون فشل التوصيل #' || COALESCE(v_ord.display_number::text, '')
        )
      );
    END IF;

    IF v_store_fee_absorbed > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(
        jsonb_build_object(
          'system_key', v_exp_key,
          'debit', v_store_fee_absorbed,
          'credit', 0,
          'memo', 'تحمل المتجر متبقي رسوم توصيل فاشل #' || COALESCE(v_ord.display_number::text, '')
        ),
        jsonb_build_object(
          'system_key', 'CASH',
          'debit', 0,
          'credit', v_store_fee_absorbed,
          'memo', 'سداد متبقي أجرة مندوب لتوصيل فاشل'
        )
      );
    END IF;
  END IF;

  IF jsonb_array_length(v_je_lines) >= 2 THEN
    v_je_type := CASE
      WHEN v_has_posted_sale_je THEN 'sales_return'
      WHEN v_bearer = 'store' THEN 'expense'
      ELSE 'sales_return'
    END;

    v_je_res := public.post_journal_entry(
      p_restaurant_id,
      v_date,
      v_je_type,
      'قيد فشل توصيل طلب #' || COALESCE(v_ord.display_number::text, '') || COALESCE(' — ' || NULLIF(btrim(p_note), ''), ''),
      v_je_lines,
      'orders',
      v_ord.id,
      COALESCE(NULLIF(btrim(p_idempotency_key), ''), 'FAILED_DELIV:' || v_ord.id::text)
    );
  END IF;

  UPDATE public.order_items
  SET returned_qty = quantity
  WHERE order_id = v_ord.id
    AND quantity > COALESCE(returned_qty, 0);

  UPDATE public.orders
  SET status        = 'delivery_failed',
      cancel_reason = COALESCE(NULLIF(btrim(p_note), ''), 'فشل التوصيل — رفض الاستلام'),
      cod_settled   = CASE WHEN v_has_posted_sale_je THEN true ELSE cod_settled END,
      deposit_paid  = CASE
                        WHEN v_deposit_forfeit > 0
                          THEN ROUND(GREATEST(0, COALESCE(deposit_paid, 0) - v_deposit_forfeit), 3)
                        ELSE deposit_paid
                      END,
      updated_at    = now()
  WHERE id = v_ord.id;

  -- AUD-13: Sync delivery_assignments status with failed delivery
  UPDATE public.delivery_assignments
  SET status        = 'delivery_failed',
      failed_reason = COALESCE(NULLIF(btrim(p_note), ''), failed_reason)
  WHERE order_id = v_ord.id
    AND status IN ('assigned', 'out_for_delivery');

  RETURN jsonb_build_object(
    'ok', true,
    'order_id', v_ord.id,
    'status', 'delivery_failed',
    'restocked_cost', v_total_cost,
    'cod_cleared', v_cod_due,
    'collection_account_reversed', v_orig_collection_key,
    'collection_reversed', v_collection_rev,
    'deposit_restored', v_orig_deposit_debited,
    'deposit_forfeited', v_deposit_forfeit,
    'store_fee_absorbed', v_store_fee_absorbed,
    'delivery_fee_bearer', v_bearer,
    'journal_entry_id', CASE WHEN v_je_res IS NOT NULL THEN v_je_res->>'journal_entry_id' ELSE NULL END
  );
END;
$$;

REVOKE ALL ON FUNCTION public.record_failed_delivery_accounting(UUID, UUID, TEXT, DATE, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_failed_delivery_accounting(UUID, UUID, TEXT, DATE, TEXT, TEXT) TO authenticated;

-- 2. AUD-14: Reject is_dynamic variants in post_purchase_invoice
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
  p_idempotency_key     TEXT DEFAULT NULL,
  p_currency_code       TEXT DEFAULT 'LYD',
  p_exchange_rate       NUMERIC DEFAULT 1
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

  IF p_payment_method NOT IN ('credit', 'cash', 'bank') THEN
    RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: طريقة الدفع يجب أن تكون credit أو cash أو bank';
  END IF;

  IF v_foreign_freight < 0 OR v_foreign_disc < 0 OR COALESCE(p_paid_now, 0) < 0 THEN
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

  -- Pre-validate lines and compute foreign & LYD subtotals
  SELECT
    COUNT(*),
    COALESCE(SUM(ROUND((elem->>'qty')::INTEGER * (elem->>'unit_cost')::NUMERIC, 3)), 0),
    COALESCE(SUM(ROUND((elem->>'qty')::INTEGER * (elem->>'unit_cost')::NUMERIC * v_fx_rate, 3)), 0)
  INTO v_line_count, v_foreign_sub, v_subtotal
  FROM jsonb_array_elements(p_lines) AS elem;

  IF v_foreign_sub <= 0 OR v_subtotal <= 0 THEN
    RAISE EXCEPTION 'INVALID_SUBTOTAL: إجمالي أصناف الفاتورة يجب أن يكون أكبر من صفر';
  END IF;
  IF v_foreign_disc > v_foreign_sub THEN
    RAISE EXCEPTION 'INVALID_DISCOUNT: الخصم (%) أكبر من إجمالي الأصناف (%)', v_foreign_disc, v_foreign_sub;
  END IF;

  v_foreign_total := ROUND(v_foreign_sub - v_foreign_disc + v_foreign_freight, 3);
  v_freight       := ROUND(v_foreign_freight * v_fx_rate, 3);
  v_discount      := ROUND(v_foreign_disc * v_fx_rate, 3);
  v_total_amount  := ROUND(v_subtotal - v_discount + v_freight, 3);

  IF v_total_amount <= 0 THEN
    RAISE EXCEPTION 'INVALID_TOTAL: صافي فاتورة الشراء يجب أن يكون أكبر من صفر';
  END IF;

  -- Determine paid_amount & balance_due (in LYD functional currency)
  IF p_payment_method IN ('cash', 'bank') THEN
    v_paid_amount := v_total_amount;
    v_balance_due := 0;
  ELSE
    v_paid_amount := ROUND(COALESCE(p_paid_now, 0), 3);
    IF v_paid_amount > v_total_amount THEN
      RAISE EXCEPTION 'OVERPAYMENT_NOT_ALLOWED: الدفعة المقدمة (%) تتجاوز إجمالي الفاتورة (%)', v_paid_amount, v_total_amount;
    END IF;
    v_balance_due := ROUND(v_total_amount - v_paid_amount, 3);
  END IF;

  -- Ensure COA seeded & generate invoice number
  PERFORM public.seed_default_coa(p_restaurant_id);
  v_inv_number := public.next_accounting_number(
    p_restaurant_id, 'PUR', EXTRACT(YEAR FROM p_invoice_date)::INTEGER
  );

  -- Build balanced double-entry journal lines (IAS 2: DR Inventory = total LYD capitalized cost)
  v_je_lines := jsonb_build_array(jsonb_build_object(
    'system_key', 'INVENTORY',
    'debit', v_total_amount,
    'credit', 0,
    'memo', 'إدخال مشتريات للمخزون (IAS 2) — ' || v_inv_number || v_fx_note
  ));

  IF p_payment_method = 'cash' THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'CASH', 'debit', 0, 'credit', v_total_amount,
      'party_type', 'supplier', 'party_id', p_supplier_id,
      'memo', 'سداد نقدي لفاتورة شراء — ' || v_sup.name || v_fx_note
    ));
  ELSIF p_payment_method = 'bank' THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'BANK', 'debit', 0, 'credit', v_total_amount,
      'party_type', 'supplier', 'party_id', p_supplier_id,
      'memo', 'تحويل مصرفي لفاتورة شراء — ' || v_sup.name || v_fx_note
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
        'memo', 'استحقاق ذمة مورد — ' || v_sup.name || v_fx_note
      ));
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

  -- Insert invoice header with FX metadata
  INSERT INTO public.purchase_invoices (
    id, restaurant_id, invoice_number, invoice_type, supplier_id,
    supplier_invoice_no, invoice_date, due_date, status, payment_method,
    currency_code, exchange_rate, foreign_total,
    subtotal, freight_cost, discount_amount, total_amount, paid_amount, balance_due,
    journal_entry_id, idempotency_key, notes
  )
  VALUES (
    v_inv_id, p_restaurant_id, v_inv_number, 'purchase', p_supplier_id,
    COALESCE(btrim(p_supplier_invoice_no), ''), p_invoice_date,
    COALESCE(p_due_date, p_invoice_date + v_sup.payment_terms_days),
    'posted', p_payment_method,
    v_currency, v_fx_rate, v_foreign_total,
    v_subtotal, v_freight, v_discount, v_total_amount, v_paid_amount, v_balance_due,
    (v_je_res->>'journal_entry_id')::UUID, p_idempotency_key, COALESCE(btrim(p_notes), '')
  );

  -- Net LYD adjustment to allocate proportionally (freight - discount) per IAS 2.11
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

    -- AUD-14: Reject dynamic/non-stocked variants in purchase invoices
    IF COALESCE(v_var.is_dynamic, false) THEN
      RAISE EXCEPTION 'DYNAMIC_VARIANT_NOT_STOCKED: لا يمكن إدخال فاتورة شراء لصنف ديناميكي بدون مخزون (%)', v_rec.variant_id;
    END IF;

    v_unit_cost_lyd := ROUND(v_rec.unit_cost_fx * v_fx_rate, 4);
    v_line_base     := ROUND(v_rec.qty * v_rec.unit_cost_fx * v_fx_rate, 3);

    -- Allocate (freight - discount) proportionally; assign rounding remainder to final line
    IF v_line_idx = v_line_count THEN
      v_line_adj := ROUND(v_net_adj - v_alloc_running, 3);
    ELSE
      v_line_adj := ROUND(v_net_adj * (v_line_base / v_subtotal), 3);
      v_alloc_running := v_alloc_running + v_line_adj;
    END IF;

    v_line_cap_total  := ROUND(v_line_base + v_line_adj, 3);
    IF v_line_cap_total < 0 THEN
      RAISE EXCEPTION 'INVALID_ALLOCATION: التكلفة المرسملة للسطر % أصبحت سالبة', v_line_idx;
    END IF;

    v_eff_unit_cost   := ROUND(v_line_cap_total / v_rec.qty, 4);
    v_alloc_freight_u := ROUND(v_line_adj / v_rec.qty, 4);

    -- IAS 2 Moving Weighted Average Cost Formula (in LYD)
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
      'currency_code', v_currency,
      'exchange_rate', v_fx_rate,
      'foreign_total', v_foreign_total,
      'total_amount', v_total_amount,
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
    'balance_due', v_balance_due
  );
END;
$$;

REVOKE ALL ON FUNCTION public.post_purchase_invoice(
  UUID, UUID, DATE, TEXT, JSONB, NUMERIC, NUMERIC, NUMERIC, TEXT, DATE, TEXT, TEXT, TEXT, NUMERIC
) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.post_purchase_invoice(
  UUID, UUID, DATE, TEXT, JSONB, NUMERIC, NUMERIC, NUMERIC, TEXT, DATE, TEXT, TEXT, TEXT, NUMERIC
) TO authenticated;

COMMIT;
