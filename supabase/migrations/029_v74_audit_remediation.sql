-- ============================================================================
-- Migration 029: v7.4.0 Audit Remediation
-- ============================================================================
-- Batch 1:
--   - AUD-02: Enforce couriers.is_active = true inside courier_update_status
-- ============================================================================

-- AUD-02: Deactivated courier must not mutate order status even with an active 24h session token
CREATE OR REPLACE FUNCTION public.courier_update_status(
  p_token       TEXT,
  p_order_id    UUID,
  p_action      TEXT,
  p_fail_reason TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_sess     RECORD;
  v_order    RECORD;
  v_today    DATE := (now() AT TIME ZONE 'Africa/Tripoli')::DATE;
  v_prev_sub TEXT;
  v_acct_res JSONB := NULL;
BEGIN
  SELECT cs.* INTO v_sess
  FROM public.courier_sessions cs
  JOIN public.couriers c ON c.id = cs.courier_id
  WHERE cs.token = p_token
    AND cs.expires_at > now()
    AND c.is_active = true;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'جلسة المندوب غير صالحة أو الحساب معطّل');
  END IF;

  SELECT * INTO v_order
  FROM public.orders
  WHERE id = p_order_id
    AND courier_id = v_sess.courier_id
    AND restaurant_id = v_sess.restaurant_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'الطلب غير مسند إليك');
  END IF;

  IF p_action NOT IN ('out_for_delivery', 'delivered', 'delivery_failed') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'إجراء غير مدعوم');
  END IF;

  -- Strict State Machine
  IF v_order.status NOT IN ('assigned', 'out_for_delivery') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'لا يمكن تحديث حالة طلب منتهٍ (' || v_order.status || ')');
  END IF;

  IF v_order.status = 'out_for_delivery' AND p_action = 'out_for_delivery' THEN
    RETURN jsonb_build_object('ok', true, 'order_id', p_order_id, 'status', p_action, 'unchanged', true);
  END IF;

  IF p_action = 'out_for_delivery' THEN
    UPDATE public.orders
    SET
      status       = 'out_for_delivery',
      picked_up_at = COALESCE(picked_up_at, now()),
      updated_at   = now()
    WHERE id = p_order_id;

    UPDATE public.delivery_assignments
    SET
      status       = 'out_for_delivery',
      picked_up_at = COALESCE(picked_up_at, now())
    WHERE order_id = p_order_id
      AND courier_id = v_sess.courier_id
      AND status IN ('assigned', 'out_for_delivery');

    INSERT INTO public.order_status_events (restaurant_id, order_id, from_status, to_status, actor_role)
    VALUES (v_order.restaurant_id, p_order_id, v_order.status, 'out_for_delivery', 'courier');

    RETURN jsonb_build_object('ok', true, 'order_id', p_order_id, 'status', p_action);
  END IF;

  IF p_action = 'delivered' THEN
    UPDATE public.orders
    SET
      status         = 'delivered',
      delivered_at   = now(),
      completed_at   = now(),
      payment_status = CASE WHEN payment_status = 'cod_pending' THEN 'cod_collected' ELSE payment_status END,
      pod_note       = CASE WHEN p_fail_reason IS NOT NULL THEN p_fail_reason ELSE pod_note END,
      updated_at     = now()
    WHERE id = p_order_id;

    UPDATE public.delivery_assignments
    SET
      status        = 'delivered',
      delivered_at  = now(),
      cod_collected = cod_expected
    WHERE order_id = p_order_id
      AND courier_id = v_sess.courier_id
      AND status IN ('assigned', 'out_for_delivery');

    INSERT INTO public.order_status_events (restaurant_id, order_id, from_status, to_status, actor_role)
    VALUES (v_order.restaurant_id, p_order_id, v_order.status, 'delivered', 'courier');

    -- V7-2.2 (P0-3): Atomically post sales invoice & IAS 2 COGS/COD to General Ledger
    v_prev_sub := COALESCE(current_setting('request.jwt.claim.sub', true), '');
    PERFORM set_config('app.courier_rpc_order_id', p_order_id::text, true);
    PERFORM set_config('request.jwt.claim.sub', '', true);
    BEGIN
      v_acct_res := public.post_order_sale_accounting(p_order_id, v_today, NULL);
    EXCEPTION WHEN OTHERS THEN
      PERFORM set_config('app.courier_rpc_order_id', '', true);
      PERFORM set_config('request.jwt.claim.sub', v_prev_sub, true);
      RAISE;
    END;
    PERFORM set_config('app.courier_rpc_order_id', '', true);
    PERFORM set_config('request.jwt.claim.sub', v_prev_sub, true);

    RETURN jsonb_build_object(
      'ok', true,
      'order_id', p_order_id,
      'status', p_action,
      'accounting', v_acct_res
    );
  END IF;

  -- p_action = 'delivery_failed':
  v_prev_sub := COALESCE(current_setting('request.jwt.claim.sub', true), '');
  PERFORM set_config('app.courier_rpc_order_id', p_order_id::text, true);
  PERFORM set_config('request.jwt.claim.sub', '', true);
  BEGIN
    v_acct_res := public.record_failed_delivery_accounting(
      v_order.restaurant_id,
      p_order_id,
      'none',
      v_today,
      COALESCE(NULLIF(btrim(p_fail_reason), ''), 'تعذّر التسليم — المندوب'),
      'COURIER_FAIL:' || p_order_id::text
    );
  EXCEPTION WHEN OTHERS THEN
    PERFORM set_config('app.courier_rpc_order_id', '', true);
    PERFORM set_config('request.jwt.claim.sub', v_prev_sub, true);
    RAISE;
  END;
  PERFORM set_config('app.courier_rpc_order_id', '', true);
  PERFORM set_config('request.jwt.claim.sub', v_prev_sub, true);

  UPDATE public.orders
  SET
    delivery_fail_reason = COALESCE(NULLIF(btrim(p_fail_reason), ''), 'تعذّر التسليم'),
    updated_at           = now()
  WHERE id = p_order_id;

  UPDATE public.delivery_assignments
  SET
    status        = 'delivery_failed',
    failed_reason = p_fail_reason
  WHERE order_id = p_order_id
    AND courier_id = v_sess.courier_id
    AND status IN ('assigned', 'out_for_delivery');

  INSERT INTO public.order_status_events (restaurant_id, order_id, from_status, to_status, actor_role)
  VALUES (v_order.restaurant_id, p_order_id, v_order.status, 'delivery_failed', 'courier');

  RETURN jsonb_build_object(
    'ok', true,
    'order_id', p_order_id,
    'status', p_action,
    'accounting', v_acct_res
  );
END;
$$;

REVOKE ALL ON FUNCTION public.courier_update_status(TEXT, UUID, TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.courier_update_status(TEXT, UUID, TEXT, TEXT) TO anon, authenticated;


-- ============================================================================
-- Batch 2: AUD-03 & AUD-05
-- ============================================================================

-- AUD-03: track_order_public uses _extract_trusted_client_ip() instead of spoofable headers
CREATE OR REPLACE FUNCTION public.track_order_public(
  p_restaurant_id UUID,
  p_tracking_code TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_code      TEXT := upper(btrim(COALESCE(p_tracking_code, '')));
  v_client_ip TEXT := NULL;
  v_rl_key    TEXT;
  v_ord       RECORD;
  v_items     JSONB;
BEGIN
  IF p_restaurant_id IS NULL OR char_length(v_code) < 4 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'يرجى إدخال كود تتبع صحيح');
  END IF;

  v_client_ip := public._extract_trusted_client_ip();

  IF v_client_ip IS NOT NULL THEN
    v_rl_key := 'track_order:' || p_restaurant_id::text || ':ip:' || substr(md5(v_client_ip), 1, 16);
  ELSE
    v_rl_key := 'track_order:' || p_restaurant_id::text;
  END IF;

  IF NOT public.enforce_rpc_rate_limit(v_rl_key, 30, 60) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'محاولات كثيرة — يرجى الانتظار دقيقة');
  END IF;

  SELECT id, display_number, tracking_code, invoice_number, status,
         delivery_zone_name, subtotal_amount, discount_amount, delivery_fee,
         total_amount, deposit_paid, returned_amount, created_at, updated_at
    INTO v_ord
    FROM public.orders
   WHERE restaurant_id = p_restaurant_id
     AND upper(tracking_code) = v_code
   ORDER BY created_at DESC
   LIMIT 1;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'لم يتم العثور على طلب بهذا الكود');
  END IF;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'name', oi.dish_name,
    'variant_label', COALESCE(oi.variant_label, ''),
    'qty', oi.quantity,
    'returned_qty', COALESCE(oi.returned_qty, 0),
    'line_total', oi.line_total
  ) ORDER BY oi.created_at ASC), '[]'::jsonb)
    INTO v_items
    FROM public.order_items oi
   WHERE oi.order_id = v_ord.id;

  RETURN jsonb_build_object(
    'ok', true,
    'order', jsonb_build_object(
      'order_number', 'ORD-' || v_ord.display_number,
      'tracking_code', v_ord.tracking_code,
      'invoice_number', v_ord.invoice_number,
      'status', v_ord.status,
      'delivery_zone', COALESCE(v_ord.delivery_zone_name, ''),
      'subtotal', v_ord.subtotal_amount,
      'discount', COALESCE(v_ord.discount_amount, 0),
      'delivery_fee', COALESCE(v_ord.delivery_fee, 0),
      'total', v_ord.total_amount,
      'deposit_paid', COALESCE(v_ord.deposit_paid, 0),
      'cod_due', GREATEST(0, ROUND(v_ord.total_amount - COALESCE(v_ord.deposit_paid, 0) - COALESCE(v_ord.returned_amount, 0), 3)),
      'created_at', v_ord.created_at,
      'updated_at', v_ord.updated_at,
      'items', v_items
    )
  );
END;
$$;

REVOKE ALL ON FUNCTION public.track_order_public(UUID, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.track_order_public(UUID, TEXT) TO anon, authenticated;


-- AUD-05a: Reject inventory adjustments on dynamic (non-physical) variants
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
  v_abs_cost   NUMERIC(15,3);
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

  IF v_var.is_dynamic THEN
    RAISE EXCEPTION 'DYNAMIC_VARIANT_FORBIDDEN: لا يمكن إجراء تسوية جرد على صنف ديناميكي غير مخزني';
  END IF;

  v_delta := p_counted_qty - v_var.stock_qty;
  IF v_delta = 0 THEN
    RAISE EXCEPTION 'NO_VARIANCE: لا يوجد فرق بين الرصيد الدفتري والجرد الفعلي';
  END IF;

  v_abs_cost := ROUND(ABS(v_delta) * v_var.moving_avg_cost, 3);

  PERFORM public.seed_default_coa(p_restaurant_id);
  v_adj_number := public.next_accounting_number(
    p_restaurant_id, 'ADJ', EXTRACT(YEAR FROM v_adj_date)::INTEGER
  );

  IF v_abs_cost > 0 THEN
    IF v_delta < 0 THEN
      v_je_lines := jsonb_build_array(
        jsonb_build_object('system_key', 'INVENTORY_ADJUSTMENT', 'debit', v_abs_cost, 'credit', 0, 'memo', 'عجز/تالف جرد فعلي — ' || v_var.sku),
        jsonb_build_object('system_key', 'INVENTORY', 'debit', 0, 'credit', v_abs_cost, 'memo', 'تخفيض المخزون بتسوية الجرد — ' || v_adj_number)
      );
    ELSE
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


-- AUD-05b: Exclude is_dynamic = true from inventory subledger valuation
CREATE OR REPLACE FUNCTION public.get_reconciliation_report(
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
  v_as_of        DATE := COALESCE(p_as_of_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_gl_cash      NUMERIC(15,3) := 0;
  v_gl_bank      NUMERIC(15,3) := 0;
  v_gl_inv       NUMERIC(15,3) := 0;
  v_gl_cod       NUMERIC(15,3) := 0;
  v_gl_ap        NUMERIC(15,3) := 0;
  v_sub_inv      NUMERIC(15,3) := 0;
  v_sub_cod      NUMERIC(15,3) := 0;
  v_sub_ap       NUMERIC(15,3) := 0;
  v_courier_rows JSONB := '[]'::jsonb;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تقرير المطابقة مقتصر على المالك أو المدير فقط';
  END IF;

  SELECT
    COALESCE(SUM(CASE WHEN a.code = '1110' THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.code LIKE '112%' THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.system_key = 'INVENTORY' THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.system_key = 'COD_RECEIVABLE' THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.system_key = 'AP_SUPPLIERS' THEN jl.credit - jl.debit ELSE 0 END), 0)::NUMERIC(15,3)
  INTO v_gl_cash, v_gl_bank, v_gl_inv, v_gl_cod, v_gl_ap
  FROM public.journal_lines jl
  JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE jl.restaurant_id = p_restaurant_id
    AND je.status IN ('posted', 'reversed')
    AND je.posting_date <= v_as_of;

  SELECT COALESCE(SUM(ROUND(stock_qty * moving_avg_cost, 3)), 0)::NUMERIC(15,3)
  INTO v_sub_inv
  FROM public.product_variants
  WHERE restaurant_id = p_restaurant_id
    AND is_dynamic = false;

  SELECT COALESCE(SUM(GREATEST(0, ROUND(
    COALESCE(subtotal_amount, 0) + COALESCE(delivery_fee, 0)
    - COALESCE(discount_amount, 0) - COALESCE(deposit_paid, 0)
    + COALESCE(cod_receivable_adjustment, 0), 3
  ))), 0)::NUMERIC(15,3)
  INTO v_sub_cod
  FROM public.orders
  WHERE restaurant_id = p_restaurant_id
    AND sales_journal_entry_id IS NOT NULL
    AND cod_settled = false
    AND payment_method = 'cod'
    AND status <> 'delivery_failed'
    AND service_date <= v_as_of;

  WITH cb AS (
    SELECT
      c.id AS courier_id,
      c.full_name AS courier_name,
      COUNT(o.id)::INTEGER AS unsettled_orders,
      COALESCE(SUM(GREATEST(0, ROUND(
        COALESCE(o.subtotal_amount, 0) + COALESCE(o.delivery_fee, 0)
        - COALESCE(o.discount_amount, 0) - COALESCE(o.deposit_paid, 0)
        + COALESCE(o.cod_receivable_adjustment, 0), 3
      ))), 0)::NUMERIC(15,3) AS cod_pending
    FROM public.couriers c
    LEFT JOIN public.orders o
      ON o.courier_id = c.id
     AND o.restaurant_id = p_restaurant_id
     AND o.sales_journal_entry_id IS NOT NULL
     AND o.cod_settled = false
     AND o.payment_method = 'cod'
     AND o.status <> 'delivery_failed'
     AND o.service_date <= v_as_of
    WHERE c.restaurant_id = p_restaurant_id
    GROUP BY c.id, c.full_name
    ORDER BY cod_pending DESC, c.full_name ASC
  )
  SELECT COALESCE(jsonb_agg(to_jsonb(cb)), '[]'::jsonb)
  INTO v_courier_rows
  FROM cb;

  SELECT COALESCE(SUM(balance_due), 0)::NUMERIC(15,3)
  INTO v_sub_ap
  FROM public.purchase_invoices
  WHERE restaurant_id = p_restaurant_id
    AND invoice_type = 'purchase'
    AND status = 'posted'
    AND invoice_date <= v_as_of;

  RETURN jsonb_build_object(
    'ok', true,
    'as_of_date', v_as_of,
    'liquidity', jsonb_build_object(
      'cash_gl', v_gl_cash,
      'bank_gl', v_gl_bank,
      'total_liquidity', ROUND(v_gl_cash + v_gl_bank, 3)
    ),
    'inventory', jsonb_build_object(
      'gl_balance', v_gl_inv,
      'subledger_valuation', v_sub_inv,
      'variance', ROUND(v_gl_inv - v_sub_inv, 3),
      'is_reconciled', (ABS(v_gl_inv - v_sub_inv) <= 0.005)
    ),
    'cod', jsonb_build_object(
      'gl_balance', v_gl_cod,
      'unsettled_orders_total', v_sub_cod,
      'variance', ROUND(v_gl_cod - v_sub_cod, 3),
      'is_reconciled', (v_gl_cod = v_sub_cod),
      'couriers', v_courier_rows
    ),
    'suppliers_ap', jsonb_build_object(
      'gl_balance', v_gl_ap,
      'open_invoices_total', v_sub_ap,
      'variance', ROUND(v_gl_ap - v_sub_ap, 3),
      'is_reconciled', (v_gl_ap = v_sub_ap)
    ),
    'all_reconciled', (
      ABS(v_gl_inv - v_sub_inv) <= 0.005
      AND v_gl_cod = v_sub_cod
      AND v_gl_ap = v_sub_ap
    )
  );
END;
$$;


-- AUD-05c: Verify sales_journal_entry_id is still 'posted' before reversing in record_failed_delivery_accounting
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
-- Batch 3: AUD-07 (Order Idempotency + Accurate Courier COD Calculation)
-- ============================================================================

ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS idempotency_key TEXT;

CREATE UNIQUE INDEX IF NOT EXISTS uq_orders_restaurant_idempotency
  ON public.orders (restaurant_id, idempotency_key)
  WHERE idempotency_key IS NOT NULL;

DROP FUNCTION IF EXISTS public.create_odoo_store_order(
  UUID, TEXT, TEXT, TEXT, TEXT, DOUBLE PRECISION, DOUBLE PRECISION,
  NUMERIC, NUMERIC, TEXT, JSONB, UUID, TEXT
);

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
  v_client_ip        TEXT := NULL;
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


-- AUD-07b: Accurate courier_my_orders unsettled_cod calculation (net of deposit_paid, returned_amount, cod_receivable_adjustment, cod_settled)
CREATE OR REPLACE FUNCTION public.courier_my_orders(p_token text)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_sess   record;
  v_orders jsonb;
  v_cod    numeric(15,3);
BEGIN
  SELECT s.*, c.full_name, c.phone
  INTO v_sess
  FROM public.courier_sessions s
  JOIN public.couriers c ON c.id = s.courier_id
  WHERE s.token = p_token AND s.expires_at > now() AND c.is_active = true;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'انتهت الجلسة — سجّل دخولك من جديد');
  END IF;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'id', o.id,
    'display_number', o.display_number,
    'tracking_code', o.tracking_code,
    'status', o.status,
    'customer_name', o.customer_name,
    'customer_phone', o.customer_phone,
    'delivery_zone_name', o.delivery_zone_name,
    'delivery_address', o.delivery_address,
    'delivery_lat', o.delivery_lat,
    'delivery_lng', o.delivery_lng,
    'delivery_fee', o.delivery_fee,
    'total_amount', o.total_amount,
    'deposit_paid', o.deposit_paid,
    'returned_amount', o.returned_amount,
    'payment_method', o.payment_method,
    'payment_status', o.payment_status,
    'general_notes', o.general_notes,
    'items', o.items_json,
    'created_at', o.created_at,
    'assigned_at', o.assigned_at,
    'picked_up_at', o.picked_up_at,
    'delivered_at', o.delivered_at
  ) ORDER BY o.is_active DESC, o.created_at DESC, o.id DESC), '[]'::jsonb)
  INTO v_orders
  FROM (
    SELECT *
    FROM public.orders o
    WHERE o.courier_id = v_sess.courier_id
      AND (o.is_active = true OR o.service_date = (now() AT TIME ZONE 'Africa/Tripoli')::date)
    ORDER BY o.is_active DESC, o.created_at DESC, o.id DESC
    LIMIT 50
  ) o;

  SELECT COALESCE(SUM(GREATEST(0, ROUND(
    COALESCE(subtotal_amount, 0) + COALESCE(delivery_fee, 0)
    - COALESCE(discount_amount, 0) - COALESCE(deposit_paid, 0)
    - COALESCE(returned_amount, 0) + COALESCE(cod_receivable_adjustment, 0),
    3
  ))), 0)
  INTO v_cod
  FROM public.orders
  WHERE courier_id = v_sess.courier_id
    AND cod_settled = false
    AND payment_method = 'cod'
    AND status NOT IN ('cancelled', 'delivery_failed', 'failed_delivery')
    AND payment_status IN ('cod_collected', 'cod_pending');

  RETURN jsonb_build_object(
    'ok', true,
    'courier_name', v_sess.full_name,
    'unsettled_cod', v_cod,
    'orders', v_orders
  );
END;
$$;

REVOKE ALL ON FUNCTION public.courier_my_orders(TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.courier_my_orders(TEXT) TO anon, authenticated;
