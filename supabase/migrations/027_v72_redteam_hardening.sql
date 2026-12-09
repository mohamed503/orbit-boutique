-- ============================================================================
-- Migration 027: v7.2.0 Red-Team Hardening (Forward-Only, Idempotent)
-- ============================================================================
BEGIN;

-- ============================================================================
-- PART A (AUD-01 / P0): Allow authenticated staff to read their own membership
-- ============================================================================
DROP POLICY IF EXISTS staff_read_own_membership ON public.restaurant_staff;
CREATE POLICY staff_read_own_membership ON public.restaurant_staff
  FOR SELECT TO authenticated
  USING (user_id = (select auth.uid()));

-- ============================================================================
-- PART B (AUD-03 / P0): Allow refunding remaining GL 2120 deposit on failed deliveries
-- ============================================================================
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

  -- Early idempotency guard: if this exact refund key already posted, return cleanly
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



-- ============================================================================
-- PART C (AUD-02 / P0): Prevent double restock/refund on delivery_failed orders
-- ============================================================================
CREATE OR REPLACE FUNCTION public.record_failed_delivery_accounting(
  p_restaurant_id       UUID,
  p_order_id            UUID,
  p_delivery_fee_bearer TEXT DEFAULT 'store', -- 'store' | 'customer_deposit' | 'customer' | 'none'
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

  -- Restock remaining physical items in deterministic variant_id order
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

      -- Note: deposit reserved_qty release is handled idempotently by trg_orders_release_deposit_reservation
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

  -- 1) If order was posted to GL, reverse actual collection account + cleared deposit + COGS
  IF v_ord.sales_journal_entry_id IS NOT NULL THEN
    -- Resolve actual collection account from original posted sales journal entry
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

    -- Fallback to payment_method mapping if net_due was 0 (e.g., 100% covered by deposit)
    IF v_orig_collection_key IS NULL THEN
      v_orig_collection_key := CASE
        WHEN LOWER(COALESCE(v_ord.payment_method, 'cod')) IN ('cash', 'pos_cash') THEN 'CASH'
        WHEN LOWER(COALESCE(v_ord.payment_method, 'cod')) IN ('bank', 'card', 'transfer', 'lypay', 'sadad', 'moamalat') THEN 'BANK'
        WHEN LOWER(COALESCE(v_ord.payment_method, 'cod')) IN ('ar', 'credit') THEN 'AR_CUSTOMERS'
        ELSE 'COD_RECEIVABLE'
      END;
    END IF;

    -- Resolve any customer deposit (GL 2120) that was cleared when the sale was posted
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

    -- Restore cleared deposit back to GL 2120 (CUSTOMER_DEPOSITS) so liability stays accurate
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

  -- 2) Delivery fee handling — ALWAYS evaluated (both posted and unposted orders)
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
    -- Only debit GL 2120 up to posted deposit balance; absorb any uncovered remainder
    v_avail_deposit := CASE
      WHEN v_ord.deposit_journal_entry_id IS NOT NULL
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

  -- 3) Post balanced journal entry if any accounting lines were generated
  IF jsonb_array_length(v_je_lines) >= 2 THEN
    v_je_type := CASE
      WHEN v_ord.sales_journal_entry_id IS NOT NULL THEN 'sales_return'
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
      cod_settled   = CASE WHEN sales_journal_entry_id IS NOT NULL THEN true ELSE cod_settled END,
      deposit_paid  = CASE
                        WHEN v_deposit_forfeit > 0
                          THEN ROUND(GREATEST(0, COALESCE(deposit_paid, 0) - v_deposit_forfeit), 3)
                        ELSE deposit_paid
                      END,
      updated_at    = now()
  WHERE id = v_ord.id;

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

  -- Lock parent order to serialize concurrent partial returns/exchanges on the same order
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

  -- Proportional coupon discount allocation with last-item residual cap (LYD 3dp)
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

  -- V7-2.3 (P0-10): Guard NOT v_ret_var.is_dynamic so dynamic (made-to-order) variants are never restocked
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
    -- Equal-price size/color exchange preserves original coupon discount (zero overcharge)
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



-- ----------------------------------------------------------------------------
-- PART D (AUD-04): Block settle_courier_cod_accounting on Non-COD / Cash-Posted Orders
-- ----------------------------------------------------------------------------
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
  v_ord_net     NUMERIC(15,3);
  v_total_cod   NUMERIC(15,3) := 0;
  v_order_count INTEGER := 0;
  v_set_date    DATE := COALESCE(p_settlement_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_set_id      UUID := gen_random_uuid();
  v_set_number  TEXT;
  v_debit_key   TEXT;
  v_je_res      JSONB;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager', 'cashier']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تصفية عهدة المناديب تتطلب صلاحية موظف مخوّل';
  END IF;

  IF p_payment_method NOT IN ('cash', 'bank') THEN
    RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: طريقة التوريد يجب أن تكون cash أو bank';
  END IF;

  IF p_order_ids IS NULL OR array_length(p_order_ids, 1) IS NULL THEN
    RAISE EXCEPTION 'NO_ORDERS: يجب تحديد طلب واحد على الأقل للتصفية';
  END IF;

  IF p_idempotency_key IS NOT NULL THEN
    SELECT id, settlement_number, total_cod_amount, orders_count, journal_entry_id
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

  FOR v_ord IN
    SELECT * FROM public.orders
    WHERE id = ANY(p_order_ids) AND restaurant_id = p_restaurant_id
    ORDER BY id
    FOR UPDATE
  LOOP
    IF v_ord.courier_id IS DISTINCT FROM p_courier_id THEN
      RAISE EXCEPTION 'COURIER_MISMATCH: الطلب #% غير مسند لهذا المندوب', v_ord.display_number;
    END IF;
    IF v_ord.sales_journal_entry_id IS NULL THEN
      RAISE EXCEPTION 'ORDER_NOT_POSTED: الطلب #% لم يتم ترحيل فاتورته محاسبياً بعد', v_ord.display_number;
    END IF;
    IF COALESCE(LOWER(v_ord.payment_method), '') <> 'cod' THEN
      RAISE EXCEPTION 'NOT_COD_ORDER: الطلب #% ليس طلب دفع عند الاستلام (COD)', v_ord.display_number;
    END IF;
    IF NOT EXISTS (
      SELECT 1
      FROM public.journal_lines jl
      JOIN public.chart_of_accounts a ON a.id = jl.account_id
      WHERE jl.journal_entry_id = v_ord.sales_journal_entry_id
        AND a.restaurant_id = p_restaurant_id
        AND a.system_key = 'COD_RECEIVABLE'
        AND jl.debit > 0
    ) THEN
      RAISE EXCEPTION 'NOT_COD_POSTED: الطلب #% لم يُرحّل على ذمة المناديب (COD_RECEIVABLE)', v_ord.display_number;
    END IF;
    IF v_ord.cod_settled THEN
      RAISE EXCEPTION 'ORDER_ALREADY_SETTLED: عهدة الطلب #% تمت تصفيتها مسبقاً', v_ord.display_number;
    END IF;

    v_ord_net := GREATEST(0, ROUND(
      COALESCE(v_ord.subtotal_amount, 0)
      + COALESCE(v_ord.delivery_fee, 0)
      - COALESCE(v_ord.discount_amount, 0)
      - COALESCE(v_ord.deposit_paid, 0)
      + COALESCE(v_ord.cod_receivable_adjustment, 0),
      3
    ));

    v_total_cod   := ROUND(v_total_cod + v_ord_net, 3);
    v_order_count := v_order_count + 1;
  END LOOP;

  IF v_order_count <> array_length(p_order_ids, 1) THEN
    RAISE EXCEPTION 'ORDER_NOT_FOUND: بعض الطلبات المحددة غير موجودة في هذا المتجر';
  END IF;
  IF v_total_cod <= 0 THEN
    RAISE EXCEPTION 'ZERO_COD_AMOUNT: إجمالي العهدة القابل للتصفية يساوي صفراً';
  END IF;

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

  RETURN jsonb_build_object(
    'ok', true,
    'settlement_id', v_set_id,
    'settlement_number', v_set_number,
    'orders_count', v_order_count,
    'total_cod_amount', v_total_cod,
    'journal_entry_id', v_je_res->>'journal_entry_id',
    'entry_number', v_je_res->>'entry_number'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.settle_courier_cod_accounting(UUID, UUID, UUID[], TEXT, DATE, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.settle_courier_cod_accounting(UUID, UUID, UUID[], TEXT, DATE, TEXT, TEXT) TO authenticated, service_role;

-- ----------------------------------------------------------------------------
-- PART E (AUD-05): Revoke Cashier Cost Leaks (order_items, stock_movements, inventory_adjustments)
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_oi_cols TEXT;
BEGIN
  SELECT string_agg(quote_ident(column_name), ', ' ORDER BY ordinal_position)
  INTO v_oi_cols
  FROM information_schema.columns
  WHERE table_schema = 'public'
    AND table_name = 'order_items'
    AND column_name <> 'unit_cost_snapshot';

  IF v_oi_cols IS NOT NULL THEN
    EXECUTE 'REVOKE SELECT ON public.order_items FROM PUBLIC, anon, authenticated';
    EXECUTE format('GRANT SELECT (%s) ON public.order_items TO authenticated', v_oi_cols);
  END IF;
END $$;

DROP POLICY IF EXISTS stock_movements_staff_read ON public.stock_movements;
CREATE POLICY stock_movements_staff_read ON public.stock_movements
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

DROP POLICY IF EXISTS inv_adj_staff_select ON public.inventory_adjustments;
CREATE POLICY inv_adj_staff_select ON public.inventory_adjustments
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

-- ----------------------------------------------------------------------------
-- PART F (AUD-06): Lock Direct stock_qty / Cost UPDATE & Direct operating_expenses INSERT
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_pv_upd_cols TEXT;
BEGIN
  SELECT string_agg(quote_ident(column_name), ', ' ORDER BY ordinal_position)
  INTO v_pv_upd_cols
  FROM information_schema.columns
  WHERE table_schema = 'public'
    AND table_name = 'product_variants'
    AND column_name NOT IN ('stock_qty', 'reserved_qty', 'moving_avg_cost', 'cost_price');

  IF v_pv_upd_cols IS NOT NULL THEN
    EXECUTE 'REVOKE UPDATE ON public.product_variants FROM PUBLIC, anon, authenticated';
    EXECUTE format('GRANT UPDATE (%s) ON public.product_variants TO authenticated', v_pv_upd_cols);
  END IF;
END $$;

DROP POLICY IF EXISTS managers_insert_variants ON public.product_variants;
CREATE POLICY managers_insert_variants ON public.product_variants
  FOR INSERT TO authenticated
  WITH CHECK (
    public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager'])
    AND COALESCE(stock_qty, 0) = 0
    AND COALESCE(reserved_qty, 0) = 0
  );

DROP POLICY IF EXISTS opex_staff_all ON public.operating_expenses;
DROP POLICY IF EXISTS opex_staff_select ON public.operating_expenses;
CREATE POLICY opex_staff_select ON public.operating_expenses
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

-- ----------------------------------------------------------------------------
-- PART G (AUD-09): Non-Retroactive Z-Report Returns Attribution (returns.created_at)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_daily_executive_summary(
  p_restaurant_id UUID,
  p_date          DATE DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_can_see_costs       BOOLEAN := false;
  v_target_date         DATE;
  v_prev_date           DATE;
  v_day_start           TIMESTAMPTZ;
  v_day_end             TIMESTAMPTZ;
  v_prev_start          TIMESTAMPTZ;
  v_prev_end            TIMESTAMPTZ;

  v_today_orders        INTEGER := 0;
  v_today_gross_sales   NUMERIC(15,3) := 0;
  v_today_returns_total NUMERIC(15,3) := 0;
  v_today_returned_qty  INTEGER := 0;
  v_today_net_sales     NUMERIC(15,3) := 0;
  v_today_exc_rev       NUMERIC(15,3) := 0;
  v_today_expenses      NUMERIC(15,3) := 0;
  v_today_cogs          NUMERIC(15,3) := 0;
  v_today_exc_cogs      NUMERIC(15,3) := 0;
  v_today_ret_cogs      NUMERIC(15,3) := 0;
  v_today_net_profit    NUMERIC(15,3) := 0;

  v_prev_orders         INTEGER := 0;
  v_prev_gross_sales    NUMERIC(15,3) := 0;
  v_prev_returns_total  NUMERIC(15,3) := 0;
  v_prev_returned_qty   INTEGER := 0;
  v_prev_net_sales      NUMERIC(15,3) := 0;
  v_prev_exc_rev        NUMERIC(15,3) := 0;
  v_prev_expenses       NUMERIC(15,3) := 0;
  v_prev_cogs           NUMERIC(15,3) := 0;
  v_prev_exc_cogs       NUMERIC(15,3) := 0;
  v_prev_ret_cogs       NUMERIC(15,3) := 0;
  v_prev_net_profit     NUMERIC(15,3) := 0;

  v_open_cod_custody    NUMERIC(15,3) := 0;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager', 'cashier']) THEN
    RAISE EXCEPTION 'UNAUTHORIZED_STAFF: صلاحية غير كافية لعرض ملخص إغلاق اليوم';
  END IF;

  v_can_see_costs := public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']);
  v_target_date   := COALESCE(p_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_prev_date     := v_target_date - 1;

  -- Sargable Africa/Tripoli day boundaries (enables B-tree index range scans)
  v_day_start  := (v_target_date::TIMESTAMP AT TIME ZONE 'Africa/Tripoli');
  v_day_end    := ((v_target_date + 1)::TIMESTAMP AT TIME ZONE 'Africa/Tripoli');
  v_prev_start := (v_prev_date::TIMESTAMP AT TIME ZONE 'Africa/Tripoli');
  v_prev_end   := v_day_start;

  -- Today's orders count & gross sales (never retroactively reduced by later-day returns)
  SELECT
    COUNT(*)::INTEGER,
    ROUND(COALESCE(SUM(GREATEST(0, COALESCE(total_amount, 0))), 0), 3)
  INTO v_today_orders, v_today_gross_sales
  FROM public.orders
  WHERE restaurant_id = p_restaurant_id
    AND created_at >= v_day_start
    AND created_at <  v_day_end
    AND status NOT IN ('cancelled', 'failed_delivery', 'delivery_failed');

  -- Today's returns & downgrade refunds attributed to returns.created_at
  SELECT ROUND(COALESCE(SUM(COALESCE(r.refund_amount, 0)), 0), 3)
  INTO v_today_returns_total
  FROM public.returns r
  WHERE r.restaurant_id = p_restaurant_id
    AND r.status = 'completed'
    AND r.created_at >= v_day_start
    AND r.created_at <  v_day_end;

  SELECT COALESCE(SUM(COALESCE((elem->>'qty')::INTEGER, 0)), 0)::INTEGER
  INTO v_today_returned_qty
  FROM public.returns r,
       LATERAL jsonb_array_elements(COALESCE(r.items, '[]'::jsonb)) AS elem
  WHERE r.restaurant_id = p_restaurant_id
    AND r.status = 'completed'
    AND r.return_mode = 'return'
    AND r.created_at >= v_day_start
    AND r.created_at <  v_day_end;

  -- Positive exchange upgrade revenue (price_diff > 0) for today
  SELECT ROUND(COALESCE(SUM(GREATEST(0, COALESCE((elem->>'price_diff')::NUMERIC, 0))), 0), 3)
  INTO v_today_exc_rev
  FROM public.returns r,
       LATERAL jsonb_array_elements(COALESCE(r.items, '[]'::jsonb)) AS elem
  WHERE r.restaurant_id = p_restaurant_id
    AND r.status = 'completed'
    AND r.return_mode = 'exchange'
    AND r.created_at >= v_day_start
    AND r.created_at <  v_day_end;

  v_today_net_sales := ROUND(v_today_gross_sales + v_today_exc_rev - v_today_returns_total, 3);

  -- Yesterday's orders count & gross sales
  SELECT
    COUNT(*)::INTEGER,
    ROUND(COALESCE(SUM(GREATEST(0, COALESCE(total_amount, 0))), 0), 3)
  INTO v_prev_orders, v_prev_gross_sales
  FROM public.orders
  WHERE restaurant_id = p_restaurant_id
    AND created_at >= v_prev_start
    AND created_at <  v_prev_end
    AND status NOT IN ('cancelled', 'failed_delivery', 'delivery_failed');

  -- Yesterday's returns & downgrade refunds attributed to returns.created_at
  SELECT ROUND(COALESCE(SUM(COALESCE(r.refund_amount, 0)), 0), 3)
  INTO v_prev_returns_total
  FROM public.returns r
  WHERE r.restaurant_id = p_restaurant_id
    AND r.status = 'completed'
    AND r.created_at >= v_prev_start
    AND r.created_at <  v_prev_end;

  SELECT COALESCE(SUM(COALESCE((elem->>'qty')::INTEGER, 0)), 0)::INTEGER
  INTO v_prev_returned_qty
  FROM public.returns r,
       LATERAL jsonb_array_elements(COALESCE(r.items, '[]'::jsonb)) AS elem
  WHERE r.restaurant_id = p_restaurant_id
    AND r.status = 'completed'
    AND r.return_mode = 'return'
    AND r.created_at >= v_prev_start
    AND r.created_at <  v_prev_end;

  -- Positive exchange upgrade revenue (price_diff > 0) for yesterday
  SELECT ROUND(COALESCE(SUM(GREATEST(0, COALESCE((elem->>'price_diff')::NUMERIC, 0))), 0), 3)
  INTO v_prev_exc_rev
  FROM public.returns r,
       LATERAL jsonb_array_elements(COALESCE(r.items, '[]'::jsonb)) AS elem
  WHERE r.restaurant_id = p_restaurant_id
    AND r.status = 'completed'
    AND r.return_mode = 'exchange'
    AND r.created_at >= v_prev_start
    AND r.created_at <  v_prev_end;

  v_prev_net_sales := ROUND(v_prev_gross_sales + v_prev_exc_rev - v_prev_returns_total, 3);

  -- Today's & yesterday's operating expenses
  SELECT ROUND(COALESCE(SUM(amount), 0), 3)
  INTO v_today_expenses
  FROM public.operating_expenses
  WHERE restaurant_id = p_restaurant_id
    AND expense_date = v_target_date;

  SELECT ROUND(COALESCE(SUM(amount), 0), 3)
  INTO v_prev_expenses
  FROM public.operating_expenses
  WHERE restaurant_id = p_restaurant_id
    AND expense_date = v_prev_date;

  -- Today's & yesterday's COGS (owner/manager only):
  -- Gross order COGS + EXCHANGE_OUT COGS - RETURN_RESTOCK/EXCHANGE_IN COGS reversals on that date
  IF v_can_see_costs THEN
    SELECT ROUND(COALESCE(SUM(
      COALESCE(oi.quantity, 0) * COALESCE(oi.unit_cost_snapshot, 0)
    ), 0), 3)
    INTO v_today_cogs
    FROM public.order_items oi
    JOIN public.orders o ON o.id = oi.order_id
    WHERE o.restaurant_id = p_restaurant_id
      AND o.created_at >= v_day_start
      AND o.created_at <  v_day_end
      AND o.status NOT IN ('cancelled', 'failed_delivery', 'delivery_failed');

    SELECT ROUND(COALESCE(SUM(ABS(COALESCE(sm.total_cost, 0))), 0), 3)
    INTO v_today_exc_cogs
    FROM public.stock_movements sm
    WHERE sm.restaurant_id = p_restaurant_id
      AND sm.movement_type = 'EXCHANGE_OUT'
      AND sm.created_at >= v_day_start
      AND sm.created_at <  v_day_end;

    SELECT ROUND(COALESCE(SUM(ABS(COALESCE(sm.total_cost, 0))), 0), 3)
    INTO v_today_ret_cogs
    FROM public.stock_movements sm
    WHERE sm.restaurant_id = p_restaurant_id
      AND sm.movement_type IN ('RETURN_RESTOCK', 'EXCHANGE_IN')
      AND sm.ref_table = 'returns'
      AND sm.created_at >= v_day_start
      AND sm.created_at <  v_day_end;

    v_today_cogs := ROUND(v_today_cogs + v_today_exc_cogs - v_today_ret_cogs, 3);

    SELECT ROUND(COALESCE(SUM(
      COALESCE(oi.quantity, 0) * COALESCE(oi.unit_cost_snapshot, 0)
    ), 0), 3)
    INTO v_prev_cogs
    FROM public.order_items oi
    JOIN public.orders o ON o.id = oi.order_id
    WHERE o.restaurant_id = p_restaurant_id
      AND o.created_at >= v_prev_start
      AND o.created_at <  v_prev_end
      AND o.status NOT IN ('cancelled', 'failed_delivery', 'delivery_failed');

    SELECT ROUND(COALESCE(SUM(ABS(COALESCE(sm.total_cost, 0))), 0), 3)
    INTO v_prev_exc_cogs
    FROM public.stock_movements sm
    WHERE sm.restaurant_id = p_restaurant_id
      AND sm.movement_type = 'EXCHANGE_OUT'
      AND sm.created_at >= v_prev_start
      AND sm.created_at <  v_prev_end;

    SELECT ROUND(COALESCE(SUM(ABS(COALESCE(sm.total_cost, 0))), 0), 3)
    INTO v_prev_ret_cogs
    FROM public.stock_movements sm
    WHERE sm.restaurant_id = p_restaurant_id
      AND sm.movement_type IN ('RETURN_RESTOCK', 'EXCHANGE_IN')
      AND sm.ref_table = 'returns'
      AND sm.created_at >= v_prev_start
      AND sm.created_at <  v_prev_end;

    v_prev_cogs := ROUND(v_prev_cogs + v_prev_exc_cogs - v_prev_ret_cogs, 3);

    v_today_net_profit := ROUND(v_today_net_sales - v_today_cogs - v_today_expenses, 3);
    v_prev_net_profit  := ROUND(v_prev_net_sales - v_prev_cogs - v_prev_expenses, 3);
  END IF;

  -- Open courier COD custody strictly for posted COD orders (matches GL 1130 & settle_courier_cod_accounting)
  SELECT ROUND(COALESCE(SUM(GREATEST(0, ROUND(
    COALESCE(subtotal_amount, 0)
    + COALESCE(delivery_fee, 0)
    - COALESCE(discount_amount, 0)
    - COALESCE(deposit_paid, 0)
    + COALESCE(cod_receivable_adjustment, 0),
    3
  ))), 0), 3)
  INTO v_open_cod_custody
  FROM public.orders
  WHERE restaurant_id = p_restaurant_id
    AND payment_method = 'cod'
    AND sales_journal_entry_id IS NOT NULL
    AND COALESCE(cod_settled, false) = false
    AND COALESCE(payment_status, '') <> 'paid'
    AND status NOT IN ('cancelled', 'failed_delivery', 'delivery_failed');

  RETURN jsonb_build_object(
    'ok', true,
    'timezone', 'Africa/Tripoli',
    'report_date', v_target_date,
    'previous_date', v_prev_date,
    'today_orders_count', v_today_orders,
    'today_gross_sales', v_today_gross_sales,
    'today_returns_total', v_today_returns_total,
    'today_returned_qty', v_today_returned_qty,
    'today_net_sales', v_today_net_sales,
    'today_expenses', v_today_expenses,
    'today_cogs', CASE WHEN v_can_see_costs THEN v_today_cogs ELSE NULL END,
    'today_net_profit', CASE WHEN v_can_see_costs THEN v_today_net_profit ELSE NULL END,
    'open_cod_custody', v_open_cod_custody,
    'yesterday', jsonb_build_object(
      'orders_count', v_prev_orders,
      'gross_sales', v_prev_gross_sales,
      'returns_total', v_prev_returns_total,
      'returned_qty', v_prev_returned_qty,
      'net_sales', v_prev_net_sales,
      'expenses', v_prev_expenses,
      'cogs', CASE WHEN v_can_see_costs THEN v_prev_cogs ELSE NULL END,
      'net_profit', CASE WHEN v_can_see_costs THEN v_prev_net_profit ELSE NULL END
    ),
    'deltas', jsonb_build_object(
      'orders_count', v_today_orders - v_prev_orders,
      'net_sales', ROUND(v_today_net_sales - v_prev_net_sales, 3),
      'expenses', ROUND(v_today_expenses - v_prev_expenses, 3),
      'cogs', CASE WHEN v_can_see_costs THEN ROUND(v_today_cogs - v_prev_cogs, 3) ELSE NULL END,
      'net_profit', CASE WHEN v_can_see_costs THEN ROUND(v_today_net_profit - v_prev_net_profit, 3) ELSE NULL END
    )
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_daily_executive_summary(UUID, DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_daily_executive_summary(UUID, DATE) TO authenticated, service_role;

COMMIT;
