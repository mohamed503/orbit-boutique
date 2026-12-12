-- =============================================================================
-- 062 v8.5.1 — Per-line COGS stamping on stock_movements (AUD-12 regression)
-- =============================================================================
-- Migration 035 (v7.6 AUD-12) stamped each SALE stock_movements row with its own
-- ABS(qty_delta) * cost. Migration 053 (v8.4.1 DEF-01, telescoping exact 3dp COGS)
-- rewrote post_order_sale_accounting and stamped, for every order line, ALL still
-- unstamped SALE rows of that variant with that line's COGS. For an order with two
-- lines of the same variant (1 + 2 pcs at 80.000) the first line processed stamped
-- both rows, e.g. -160 + -160 = -320 instead of -80 + -160 = -240.
--
-- Effect: journal entries (COGS / GL 1200) and the 12-axis reconciliation were
-- right (they use v_total_cogs and stock_qty * moving_avg_cost); stock_movements
-- costs, and any cost report built on them, were overstated.
--
-- This migration recreates post_order_sale_accounting exactly as in 053 except the
-- stamping block: each line now stamps only its own SALE row (matched by
-- qty_delta = -quantity, earliest first), adding to the row's total_cost so a
-- legacy merged row still sums correctly. Telescoping 3dp COGS is unchanged.
-- Same signature, so existing grants are kept. Idempotent.
-- =============================================================================

BEGIN;

CREATE OR REPLACE FUNCTION public.post_order_sale_accounting(p_order_id uuid, p_posting_date date DEFAULT NULL::date, p_collection_channel text DEFAULT NULL::text, p_payments jsonb DEFAULT NULL::jsonb, p_delivery_fee_mode text DEFAULT NULL::text, p_courier_delivery_cost numeric DEFAULT NULL::numeric, p_shift_id uuid DEFAULT NULL::uuid, p_ar_due_date date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_sm_id                 UUID;  -- 062: SALE movement row stamped for the current order line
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
  v_item_cost       NUMERIC(18,6) := 0;
  v_after_qty       INTEGER := 0;
  v_before_qty      INTEGER := 0;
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

      -- v8.4.1 DEF-01: Telescoping exact 3dp COGS eliminates cumulative rounding drift vs GL 1200
      SELECT COALESCE(pv.stock_qty, 0) + COALESCE(pv.reserved_qty, 0) + COALESCE((
        SELECT SUM(oi2.quantity)
        FROM public.order_items oi2
        JOIN public.orders o2 ON o2.id = oi2.order_id
        WHERE oi2.variant_id = v_oi.variant_id
          AND o2.restaurant_id = v_ord.restaurant_id
          AND o2.id <> p_order_id
          AND o2.sales_journal_entry_id IS NULL
          AND COALESCE(o2.status, '') NOT IN ('cancelled', 'delivery_failed')
      ), 0)
      INTO v_after_qty
      FROM public.product_variants pv
      WHERE pv.id = v_oi.variant_id;
      v_before_qty := v_after_qty + v_oi.quantity;
      v_item_cogs := GREATEST(0, ROUND(v_before_qty * v_item_cost, 3) - ROUND(v_after_qty * v_item_cost, 3));
      v_total_cogs := v_total_cogs + v_item_cogs;

      -- 062 (AUD-12 regression from 053): stamp only THIS line's SALE movement.
      -- Order creation writes one SALE row per order line (qty_delta = -quantity), so pick
      -- the earliest unstamped row with that quantity. The 053 version stamped every
      -- unstamped row of the variant with this line's COGS, so an order with two lines of
      -- the same variant overstated stock_movements (e.g. -320 instead of -240) while the
      -- GL was right. Telescoping 3dp COGS (DEF-01) is unchanged: SUM(total_cost) of the
      -- order's SALE rows = -v_total_cogs = the COGS posted to the GL.
      v_sm_id := NULL;
      SELECT sm.id INTO v_sm_id
      FROM public.stock_movements sm
      WHERE sm.ref_order_id  = p_order_id
        AND sm.variant_id    = v_oi.variant_id
        AND sm.movement_type = 'SALE'
        AND sm.total_cost    = 0
        AND sm.qty_delta     = -v_oi.quantity
      ORDER BY sm.created_at, sm.id
      LIMIT 1;

      IF v_sm_id IS NULL THEN
        -- No per-line row (e.g. legacy data with one merged row per variant): add this
        -- line's COGS to the earliest SALE row of the variant so the total still matches.
        SELECT sm.id INTO v_sm_id
        FROM public.stock_movements sm
        WHERE sm.ref_order_id  = p_order_id
          AND sm.variant_id    = v_oi.variant_id
          AND sm.movement_type = 'SALE'
        ORDER BY sm.created_at, sm.id
        LIMIT 1;
      END IF;

      IF v_sm_id IS NOT NULL THEN
        UPDATE public.stock_movements
        SET unit_cost      = v_item_cost,
            total_cost     = total_cost - v_item_cogs,
            avg_cost_after = v_item_cost,
            ref_table      = 'orders',
            ref_id         = p_order_id
        WHERE id = v_sm_id;
      END IF;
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
$function$;

COMMIT;
