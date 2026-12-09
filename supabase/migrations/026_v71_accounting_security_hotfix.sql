-- ============================================================================
-- Migration 026 — V7.1 Hotfix Release
--   Part A (Phase 1 — V7.1-1.4 / P0-2): Idempotent Replay Guard for Customer
--     Deposit Accounting (record_customer_deposit_accounting &
--     refund_customer_deposit_accounting).
--   Part B (Phase 2 — V7.1-2.1 / P1-2): Harden record_failed_delivery_accounting:
--     - Move delivery fee bearer ('store' / 'customer_deposit') OUTSIDE
--       sales_journal_entry_id IS NOT NULL so unposted failed deliveries still
--       record courier expense or deposit forfeiture.
--     - Resolve actual original collection account (CASH/BANK/AR_CUSTOMERS/
--       COD_RECEIVABLE) from original sales journal_lines / payment_method
--       instead of hardcoding COD_RECEIVABLE; restore cleared GL 2120 deposits.
--     - Implement 'customer_deposit' bearer (DR 2120 CUSTOMER_DEPOSITS up to
--       LEAST(deposit_paid, delivery_fee) / CR DELIVERY_REVENUE, with any
--       uncovered remainder absorbed via DR OPEX_DELIVERY / CR CASH).
--   Part C (Phase 2 — V7.1-2.2 / P1-3): Guard is_dynamic variants inside
--     public.post_order_sale_accounting so made-to-order / dynamic variants
--     never generate COGS / GL 1200 (INVENTORY) credits or stamp stock_movements.
--   Part D (Phase 2 — V7.1-2.3 / P1-1): Add internal SECURITY DEFINER helper
--     public._extract_trusted_client_ip() (ignores spoofable cf-connecting-ip,
--     extracts x-real-ip or rightmost proxy-appended x-forwarded-for IP) and
--     wire create_odoo_store_order, validate_promo_code, get_loyalty_status,
--     and courier_login to use it.
--   Part E (Phase 2 — V7.1-2.4 / P1-5): Lock down cashier direct writes via RLS
--     on public.delivery_assignments, public.restaurant_daily_counters, and
--     public.cashier_shifts (replacing FOR ALL policies with least-privilege
--     per-command policies).
-- ============================================================================
-- Idempotent & Zero-Regression. Timezone: Africa/Tripoli. Currency: LYD (3dp).
-- ============================================================================

BEGIN;

-- ============================================================================
-- PART A (V7.1-1.4 / P0-2): IDEMPOTENT DEPOSIT RECORD & REFUND GUARDS
-- ============================================================================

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

  -- Early idempotency guard: if this exact deposit key already posted, return cleanly
  -- without triggering DEPOSIT_EXCEEDS_TOTAL or mutating orders.deposit_paid / reserved_qty.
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

  -- Belt-and-suspenders guard in case post_journal_entry reports an idempotent replay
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

  -- Mark informational deposit reservation once per open order (stock_qty already deducted on order creation)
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

  IF v_ord.sales_journal_entry_id IS NOT NULL THEN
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
-- PART B (V7.1-2.1 / P1-2): HARDEN record_failed_delivery_accounting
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

-- ============================================================================
-- PART C (V7.1-2.2 / P1-3): GUARD is_dynamic VARIANTS IN post_order_sale_accounting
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
  v_net_due     NUMERIC(15,3);
  v_item_cost   NUMERIC(12,4);
  v_item_cogs   NUMERIC(15,3);
  v_total_cogs  NUMERIC(15,3) := 0;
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

  IF NOT (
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

  -- V7-2.1 (P0-8): Block posting sales accounting for cancelled or failed-delivery orders
  IF v_ord.status = 'cancelled' THEN
    RAISE EXCEPTION 'CANNOT_POST_CANCELLED_ORDER: لا يمكن ترحيل فاتورة لطلب ملغى';
  END IF;

  IF v_ord.status IN ('delivery_failed', 'failed_delivery') THEN
    RAISE EXCEPTION 'CANNOT_POST_FAILED_DELIVERY_ORDER: لا يمكن ترحيل فاتورة لطلب فشل توصيله (%)', v_ord.status;
  END IF;

  -- V7-2.1 (P0-9): Require valid posted deposit_journal_entry_id before debiting GL 2120 (CUSTOMER_DEPOSITS)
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

  -- Calculate net receivable/collected = subtotal + delivery - discount - deposit
  v_net_due := ROUND(
    COALESCE(v_ord.subtotal_amount, 0)
    + COALESCE(v_ord.delivery_fee, 0)
    - COALESCE(v_ord.discount_amount, 0)
    - COALESCE(v_ord.deposit_paid, 0),
    3
  );

  IF v_net_due < 0 THEN
    RAISE EXCEPTION 'INVALID_ORDER_AMOUNTS: صافي المستحق على الطلب سالب (%)', v_net_due;
  END IF;

  v_inv_number := public.next_accounting_number(
    v_ord.restaurant_id, 'INV', EXTRACT(YEAR FROM v_post_date)::INTEGER
  );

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

  IF COALESCE(v_ord.deposit_paid, 0) > 0 AND v_ord.deposit_journal_entry_id IS NOT NULL THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'CUSTOMER_DEPOSITS',
      'debit', ROUND(v_ord.deposit_paid, 3),
      'credit', 0,
      'memo', 'تسوية عربون زبون لفاتورة ' || v_inv_number
    ));
  END IF;

  IF COALESCE(v_ord.discount_amount, 0) > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'SALES_DISCOUNTS',
      'debit', ROUND(v_ord.discount_amount, 3),
      'credit', 0,
      'memo', 'خصم مبيعات / كوبون لفاتورة ' || v_inv_number
    ));
  END IF;

  IF COALESCE(v_ord.subtotal_amount, 0) > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'SALES_REVENUE',
      'debit', 0,
      'credit', ROUND(v_ord.subtotal_amount, 3),
      'memo', 'إيراد مبيعات فاتورة ' || v_inv_number
    ));
  END IF;

  IF COALESCE(v_ord.delivery_fee, 0) > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'DELIVERY_REVENUE',
      'debit', 0,
      'credit', ROUND(v_ord.delivery_fee, 3),
      'memo', 'إيراد توصيل فاتورة ' || v_inv_number
    ));
  END IF;

  -- IAS 2 Perpetual COGS Calculation from order_items + moving_avg_cost snapshot
  -- V7.1-2.2 (P1-3): Skip COGS & stock_movements cost-stamping for is_dynamic = true variants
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
      -- Prefer moving_avg_cost snapshot if unit_cost_snapshot was 0 or rounded from old cost_price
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

REVOKE ALL ON FUNCTION public.post_order_sale_accounting(UUID, DATE, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_order_sale_accounting(UUID, DATE, TEXT) TO authenticated;

-- ============================================================================
-- PART D (V7.1-2.3 / P1-1): TRUSTED CLIENT IP EXTRACTION FOR RATE-LIMITING
-- ============================================================================

CREATE OR REPLACE FUNCTION public._extract_trusted_client_ip()
RETURNS TEXT
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_headers   JSONB := '{}'::jsonb;
  v_ip        TEXT := NULL;
  v_xff       TEXT := NULL;
  v_xff_parts TEXT[];
  v_candidate TEXT;
  v_idx       INTEGER;
BEGIN
  BEGIN
    v_headers := COALESCE(NULLIF(current_setting('request.headers', true), '')::jsonb, '{}'::jsonb);
  EXCEPTION WHEN OTHERS THEN
    v_headers := '{}'::jsonb;
  END;

  -- Ignore spoofable client-supplied cf-connecting-ip on direct Supabase API calls.
  -- Prefer proxy-set x-real-ip, otherwise take the rightmost proxy-appended entry in x-forwarded-for.
  v_ip := NULLIF(btrim(COALESCE(v_headers->>'x-real-ip', '')), '');

  IF v_ip IS NULL THEN
    v_xff := NULLIF(btrim(COALESCE(v_headers->>'x-forwarded-for', '')), '');
    IF v_xff IS NOT NULL THEN
      v_xff_parts := string_to_array(v_xff, ',');
      IF array_length(v_xff_parts, 1) IS NOT NULL THEN
        FOR v_idx IN REVERSE array_upper(v_xff_parts, 1) .. array_lower(v_xff_parts, 1) LOOP
          v_candidate := NULLIF(btrim(v_xff_parts[v_idx]), '');
          IF v_candidate IS NOT NULL THEN
            v_ip := v_candidate;
            EXIT;
          END IF;
        END LOOP;
      END IF;
    END IF;
  END IF;

  IF v_ip IS NOT NULL THEN
    v_ip := left(v_ip, 128);
  END IF;

  RETURN v_ip;
END;
$$;

REVOKE ALL ON FUNCTION public._extract_trusted_client_ip() FROM PUBLIC, anon, authenticated;


-- D.1 create_odoo_store_order — wired to public._extract_trusted_client_ip()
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
  p_promo_code        TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_tz              TEXT;
  v_today           DATE;
  v_display_number  INTEGER;
  v_cycle_number    SMALLINT;
  v_tracking_code   TEXT;
  v_is_staff        BOOLEAN := false;
  v_client_ip       TEXT := NULL;
  v_order_id        UUID;
  v_item            JSONB;
  v_prod_id         UUID;
  v_var_id          UUID;
  v_explicit_var    BOOLEAN;
  v_ptav_ids        UUID[];
  v_no_var_ids      UUID[];
  v_no_var_extra    NUMERIC(15,3) := 0;
  v_custom_vals     JSONB;
  v_qty             INTEGER;
  v_var             RECORD;
  v_unit_price      NUMERIC(15,3);
  v_subtotal        NUMERIC(15,3) := 0;
  v_delivery_fee    NUMERIC(15,3) := 0;
  v_discount_amount NUMERIC(15,3) := 0;
  v_promo_code_clean TEXT := NULLIF(upper(btrim(COALESCE(p_promo_code, ''))), '');
  v_promo           public.promo_codes%ROWTYPE;
  v_free_delivery   BOOLEAN := false;
  v_zone_name       TEXT := NULL;
  v_quote           JSONB;
  v_deposit_paid    NUMERIC(15,3) := 0;
  v_total           NUMERIC(15,3);
  v_new_balance     INTEGER;
  v_variant_label   TEXT;
  v_items_json      JSONB := '[]'::jsonb;
  v_resolved_items  JSONB := '[]'::jsonb;
  v_lock_var_ids    UUID[] := '{}';
  v_ord_idx         INTEGER := 0;
BEGIN
  v_is_staff := public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager','cashier']);

  -- V7.1-2.3 (P1-1): Extract trusted client IP (ignores spoofable cf-connecting-ip)
  v_client_ip := public._extract_trusted_client_ip();

  IF v_client_ip IS NOT NULL THEN
    IF NOT public.enforce_rpc_rate_limit(
         'create_odoo_store_order:' || p_restaurant_id::text || ':ip:' || substr(md5(v_client_ip), 1, 16),
         CASE WHEN v_is_staff THEN 60 ELSE 10 END,
         60
       ) THEN
      RAISE EXCEPTION 'RATE_LIMIT_EXCEEDED: تم تجاوز الحد المسموح للطلبات من هذا الاتصال — يرجى المحاولة بعد دقيقة';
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

  -- V7-1.1 (P0-1): Anon storefront orders must choose an active delivery zone when zones exist
  IF NOT v_is_staff
     AND p_delivery_zone_id IS NULL
     AND EXISTS (
       SELECT 1 FROM public.delivery_zones dz
       WHERE dz.restaurant_id = p_restaurant_id AND dz.is_active = true
     ) THEN
    RAISE EXCEPTION 'DELIVERY_ZONE_REQUIRED: يجب اختيار منطقة التوصيل لإتمام الطلب';
  END IF;

  v_today := (now() AT TIME ZONE COALESCE(v_tz, 'Africa/Tripoli'))::date;

  -- V7-1.1 (P0-9): Deposits MUST be recorded via record_customer_deposit_accounting (GL 2120)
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
    subtotal_amount, discount_amount, total_amount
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
    0, 0, 0
  )
  RETURNING id INTO v_order_id;

  -- V7.1-3.2 (P2-2): Phase 1 — Resolve all variant IDs first (explicit + dynamic) without locking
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

  -- V7.1-3.2 (P2-2): Phase 2 — Lock all resolved product_variants in deterministic pv.id ASC order
  PERFORM pv.id
  FROM public.product_variants pv
  WHERE pv.id = ANY(v_lock_var_ids)
    AND pv.restaurant_id = p_restaurant_id
  ORDER BY pv.id ASC
  FOR UPDATE OF pv;

  -- V7.1-3.2 (P2-2): Phase 3 — Process locked variants in deterministic variant_id ASC order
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
    WHERE pv.id = v_var_id AND pv.restaurant_id = p_restaurant_id AND pv.is_active = true
    FOR UPDATE OF pv;

    IF v_var.id IS NULL THEN
      RAISE EXCEPTION 'Active variant not found: %', v_var_id;
    END IF;

    IF NOT v_var.is_dynamic AND v_var.stock_qty < v_qty THEN
      RAISE EXCEPTION 'Insufficient stock for SKU % (available: %, requested: %)', v_var.sku, v_var.stock_qty, v_qty;
    END IF;

    -- V7-1.1 (P0-1): Strictly scope no_variant extras to the exact product, tenant, attribute mode & non-negative price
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

  -- Server-side authoritative promo code validation & atomic usage increment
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

REVOKE ALL ON FUNCTION public.create_odoo_store_order(UUID, TEXT, TEXT, TEXT, TEXT, DOUBLE PRECISION, DOUBLE PRECISION, NUMERIC, NUMERIC, TEXT, JSONB, UUID, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.create_odoo_store_order(UUID, TEXT, TEXT, TEXT, TEXT, DOUBLE PRECISION, DOUBLE PRECISION, NUMERIC, NUMERIC, TEXT, JSONB, UUID, TEXT) TO anon, authenticated;


-- D.2 validate_promo_code — wired to public._extract_trusted_client_ip()
CREATE OR REPLACE FUNCTION public.validate_promo_code(
  p_restaurant_id UUID,
  p_code          TEXT,
  p_subtotal      NUMERIC
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_code       TEXT := upper(btrim(COALESCE(p_code, '')));
  v_promo      public.promo_codes%ROWTYPE;
  v_discount   NUMERIC(15,3) := 0;
  v_client_ip  TEXT := 'unknown';
  v_today      DATE := (now() AT TIME ZONE 'Africa/Tripoli')::date;
BEGIN
  v_client_ip := COALESCE(public._extract_trusted_client_ip(), 'unknown');

  IF NOT public.enforce_rpc_rate_limit(
    'validate_promo_code:' || COALESCE(p_restaurant_id::text, 'none') || ':ip:' || substr(md5(v_client_ip), 1, 16),
    20,
    60
  ) THEN
    RETURN jsonb_build_object(
      'ok', false,
      'error', 'تم تجاوز الحد المسموح للتحقق من أكواد الخصم. يرجى المحاولة بعد دقيقة.'
    );
  END IF;

  IF v_code = '' THEN
    RETURN jsonb_build_object('ok', false, 'error', 'يرجى إدخال كود الخصم');
  END IF;

  SELECT * INTO v_promo
  FROM public.promo_codes
  WHERE restaurant_id = p_restaurant_id
    AND upper(code) = v_code
    AND is_active = true
  LIMIT 1;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'كود الخصم غير صالح أو غير نشط');
  END IF;

  IF v_promo.expires_at IS NOT NULL AND v_promo.expires_at < v_today THEN
    RETURN jsonb_build_object('ok', false, 'error', 'انتهت صلاحية كود الخصم');
  END IF;

  IF v_promo.max_uses IS NOT NULL AND v_promo.used_count >= v_promo.max_uses THEN
    RETURN jsonb_build_object('ok', false, 'error', 'تم استنفاد الحد الأقصى لاستخدام هذا الكوبون');
  END IF;

  IF COALESCE(p_subtotal, 0) < COALESCE(v_promo.min_order_amount, 0) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'الحد الأدنى للطلب لهذا الكوبون هو ' || v_promo.min_order_amount || ' د.ل');
  END IF;

  IF v_promo.discount_type = 'percent' THEN
    v_discount := LEAST(COALESCE(p_subtotal, 0), ROUND(COALESCE(p_subtotal, 0) * (v_promo.discount_value / 100.0), 3));
  ELSIF v_promo.discount_type = 'fixed' THEN
    v_discount := LEAST(COALESCE(p_subtotal, 0), ROUND(v_promo.discount_value, 3));
  END IF;

  RETURN jsonb_build_object(
    'ok', true,
    'promo_id', v_promo.id,
    'code', v_promo.code,
    'discount_type', v_promo.discount_type,
    'discount_value', v_promo.discount_value,
    'discount_amount', v_discount,
    'free_delivery', (v_promo.discount_type = 'free_delivery')
  );
END;
$$;

REVOKE ALL ON FUNCTION public.validate_promo_code(UUID, TEXT, NUMERIC) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.validate_promo_code(UUID, TEXT, NUMERIC) TO anon, authenticated;


-- D.3 get_loyalty_status — wired to public._extract_trusted_client_ip() (VOLATILE)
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
  v_client_ip TEXT := 'unknown';
BEGIN
  v_client_ip := COALESCE(public._extract_trusted_client_ip(), 'unknown');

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


-- D.4 courier_login — wired to public._extract_trusted_client_ip()
CREATE OR REPLACE FUNCTION public.courier_login(
  p_slug  TEXT,
  p_phone TEXT,
  p_pin   TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_rest      RECORD;
  v_courier   RECORD;
  v_token     TEXT;
  v_client_ip TEXT := 'unknown';
BEGIN
  v_client_ip := COALESCE(public._extract_trusted_client_ip(), 'unknown');

  IF NOT public.enforce_rpc_rate_limit(
    'courier_login:ip:' || substr(md5(v_client_ip), 1, 16),
    15,
    60
  ) THEN
    RETURN jsonb_build_object(
      'ok', false,
      'error', 'محاولات تسجيل دخول كثيرة من نفس الشبكة. يرجى المحاولة بعد دقيقة.'
    );
  END IF;

  SELECT id, slug, name INTO v_rest FROM public.restaurants
  WHERE slug = lower(trim(p_slug)) AND is_active = true LIMIT 1;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'رمز الفرع غير صحيح');
  END IF;

  SELECT * INTO v_courier FROM public.couriers
  WHERE restaurant_id = v_rest.id
    AND regexp_replace(phone, '[^0-9]', '', 'g') = regexp_replace(p_phone, '[^0-9]', '', 'g')
    AND is_active = true
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'رقم الهاتف أو الرمز السري غلط');
  END IF;

  IF v_courier.locked_until IS NOT NULL AND v_courier.locked_until > now() THEN
    RETURN jsonb_build_object('ok', false, 'error', 'تم قفل الحساب مؤقتاً لعدة محاولات خاطئة — حاول بعد 15 دقيقة');
  END IF;

  IF v_courier.pin_hash <> crypt(p_pin, v_courier.pin_hash) THEN
    UPDATE public.couriers
    SET failed_login_attempts = failed_login_attempts + 1,
        locked_until = CASE WHEN failed_login_attempts + 1 >= 5 THEN now() + interval '15 minutes' ELSE locked_until END,
        updated_at = now()
    WHERE id = v_courier.id;
    RETURN jsonb_build_object('ok', false, 'error', 'رقم الهاتف أو الرمز السري غلط');
  END IF;

  UPDATE public.couriers
  SET failed_login_attempts = 0, locked_until = NULL, updated_at = now()
  WHERE id = v_courier.id;

  v_token := encode(gen_random_bytes(24), 'hex');
  INSERT INTO public.courier_sessions (token, restaurant_id, courier_id, expires_at)
  VALUES (v_token, v_rest.id, v_courier.id, now() + interval '24 hours');

  RETURN jsonb_build_object(
    'ok', true,
    'token', v_token,
    'courier', jsonb_build_object('id', v_courier.id, 'full_name', v_courier.full_name, 'phone', v_courier.phone, 'vehicle_type', v_courier.vehicle_type),
    'restaurant', jsonb_build_object('id', v_rest.id, 'slug', v_rest.slug, 'name', v_rest.name)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.courier_login(TEXT, TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.courier_login(TEXT, TEXT, TEXT) TO anon, authenticated;

-- ============================================================================
-- PART E (V7.1-2.4 / P1-5): LOCK DOWN CASHIER DIRECT WRITES VIA RLS
-- ============================================================================

-- E.1 public.delivery_assignments: SELECT for owner/manager/cashier; writes for owner/manager only
DROP POLICY IF EXISTS "staff_manage_assignments" ON public.delivery_assignments;
DROP POLICY IF EXISTS "staff_read_assignments" ON public.delivery_assignments;
DROP POLICY IF EXISTS "managers_insert_assignments" ON public.delivery_assignments;
DROP POLICY IF EXISTS "managers_update_assignments" ON public.delivery_assignments;
DROP POLICY IF EXISTS "managers_delete_assignments" ON public.delivery_assignments;

CREATE POLICY "staff_read_assignments" ON public.delivery_assignments
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier']));

CREATE POLICY "managers_insert_assignments" ON public.delivery_assignments
  FOR INSERT TO authenticated
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']));

CREATE POLICY "managers_update_assignments" ON public.delivery_assignments
  FOR UPDATE TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']))
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']));

CREATE POLICY "managers_delete_assignments" ON public.delivery_assignments
  FOR DELETE TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']));


-- E.2 public.restaurant_daily_counters: SELECT for owner/manager/cashier; writes for owner/manager only
DROP POLICY IF EXISTS "staff_manage_daily_counters" ON public.restaurant_daily_counters;
DROP POLICY IF EXISTS "staff_read_daily_counters" ON public.restaurant_daily_counters;
DROP POLICY IF EXISTS "managers_insert_daily_counters" ON public.restaurant_daily_counters;
DROP POLICY IF EXISTS "managers_update_daily_counters" ON public.restaurant_daily_counters;
DROP POLICY IF EXISTS "managers_delete_daily_counters" ON public.restaurant_daily_counters;

CREATE POLICY "staff_read_daily_counters" ON public.restaurant_daily_counters
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier']));

CREATE POLICY "managers_insert_daily_counters" ON public.restaurant_daily_counters
  FOR INSERT TO authenticated
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']));

CREATE POLICY "managers_update_daily_counters" ON public.restaurant_daily_counters
  FOR UPDATE TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']))
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']));

CREATE POLICY "managers_delete_daily_counters" ON public.restaurant_daily_counters
  FOR DELETE TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']));


-- E.3 public.cashier_shifts: track opened_by, SELECT for owner/manager/cashier,
--     cashier INSERT/UPDATE scoped strictly to own open shift (opened_by = auth.uid()),
--     DELETE restricted strictly to owner/manager.
ALTER TABLE public.cashier_shifts
  ADD COLUMN IF NOT EXISTS opened_by UUID DEFAULT auth.uid();

DROP POLICY IF EXISTS shifts_staff_all ON public.cashier_shifts;
DROP POLICY IF EXISTS shifts_staff_select ON public.cashier_shifts;
DROP POLICY IF EXISTS shifts_staff_insert ON public.cashier_shifts;
DROP POLICY IF EXISTS shifts_staff_update ON public.cashier_shifts;
DROP POLICY IF EXISTS shifts_managers_delete ON public.cashier_shifts;

CREATE POLICY shifts_staff_select ON public.cashier_shifts
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier']));

CREATE POLICY shifts_staff_insert ON public.cashier_shifts
  FOR INSERT TO authenticated
  WITH CHECK (
    public.has_restaurant_role(restaurant_id, ARRAY['owner','manager'])
    OR (
      public.has_restaurant_role(restaurant_id, ARRAY['cashier'])
      AND opened_by = auth.uid()
      AND closed_at IS NULL
    )
  );

CREATE POLICY shifts_staff_update ON public.cashier_shifts
  FOR UPDATE TO authenticated
  USING (
    public.has_restaurant_role(restaurant_id, ARRAY['owner','manager'])
    OR (
      public.has_restaurant_role(restaurant_id, ARRAY['cashier'])
      AND opened_by = auth.uid()
      AND closed_at IS NULL
    )
  )
  WITH CHECK (
    public.has_restaurant_role(restaurant_id, ARRAY['owner','manager'])
    OR (
      public.has_restaurant_role(restaurant_id, ARRAY['cashier'])
      AND opened_by = auth.uid()
    )
  );

CREATE POLICY shifts_managers_delete ON public.cashier_shifts
  FOR DELETE TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']));


-- ============================================================================
-- PART F (V7.1-3.2 / P2-2): Revoke PUBLIC on track_order_public & Deterministic
--                           Mixed-Variant Lock Order (applied in Part D.1)
-- ============================================================================

REVOKE ALL ON FUNCTION public.track_order_public(UUID, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.track_order_public(UUID, TEXT) TO anon, authenticated;

COMMIT;
