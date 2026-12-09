-- ============================================================================
-- Migration 038: v7.7.0 Phase 3 (P2) — Ops Integrity & Defense-in-Depth
-- Fixes:
--   AUD-09 (P2): Block cancelling unposted orders with deposit_paid > 0 in
--                set_order_status() until the customer deposit is refunded
--                through refund_customer_deposit_accounting().
--   AUD-10 (P2): Align get_reconciliation_report() COD & AP subledgers to
--                point-in-time posting_date <= v_as_of (including post-date
--                settlements & supplier payments), exclude failed_delivery &
--                cancelled, and exempt authenticated staff from the 5/60s
--                per-phone bucket in create_odoo_store_order().
--   AUD-11 (P2): Defense-in-depth REVOKE ALL on sensitive tables (couriers,
--                courier_sessions, stock_movements, orders) from anon.
-- ============================================================================

BEGIN;

-- ============================================================================
-- PART A: AUD-09 — Block cancel with unrefunded deposit_paid > 0
-- ============================================================================
CREATE OR REPLACE FUNCTION public.set_order_status(
  p_order_id      UUID,
  p_status        TEXT,
  p_cancel_reason TEXT DEFAULT NULL,
  p_actor_role    TEXT DEFAULT 'cashier'
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_order       RECORD;
  v_actual_role TEXT;
  v_item        RECORD;
  v_new_bal     INTEGER;
BEGIN
  SELECT * INTO v_order FROM public.orders WHERE id = p_order_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'الطلب غير موجود');
  END IF;

  IF EXISTS (SELECT 1 FROM public.restaurants r WHERE r.id = v_order.restaurant_id AND r.owner_id = (select auth.uid())) THEN
    v_actual_role := 'owner';
  ELSE
    SELECT s.role INTO v_actual_role
    FROM public.restaurant_staff s
    WHERE s.restaurant_id = v_order.restaurant_id
      AND s.user_id = (select auth.uid())
      AND s.is_active = true
      AND s.role IN ('owner', 'manager', 'cashier', 'kitchen')
    LIMIT 1;
  END IF;

  IF v_actual_role IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'غير مصرّح بتعديل هذا الطلب');
  END IF;

  IF v_actual_role = 'kitchen' AND p_status NOT IN ('accepted', 'preparing', 'ready') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'صلاحية المطبخ تقتصر على حالات التحضير والجاهزية فقط');
  END IF;

  -- V7-2.1 (P0-8): Strict Terminal State Guard
  IF v_order.status IN ('delivered', 'completed', 'cancelled', 'delivery_failed', 'failed_delivery') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'لا يمكن تعديل طلب منتهٍ أو ملغى أو فشل توصيله (' || v_order.status || ')');
  END IF;

  -- V7-2.1 (P0-8): Failed deliveries must go through record_failed_delivery_accounting
  IF p_status IN ('delivery_failed', 'failed_delivery') THEN
    RETURN jsonb_build_object(
      'ok', false,
      'error', 'لا يمكن تسجيل فشل التوصيل عبر set_order_status مباشرة — يرجى استخدام record_failed_delivery_accounting لإرجاع المخزون وعكس القيد'
    );
  END IF;

  IF v_order.status = p_status THEN
    RETURN jsonb_build_object('ok', true, 'id', p_order_id, 'status', p_status, 'unchanged', true);
  END IF;

  -- Guard: if sales accounting entry is already posted, cannot silently cancel
  IF p_status = 'cancelled' AND v_order.sales_journal_entry_id IS NOT NULL THEN
    RETURN jsonb_build_object(
      'ok', false,
      'error', 'الطلب مرحّل محاسبياً بالفعل — يرجى استخدام شاشة المرتجعات أو عكس القيد المحاسبي بدلاً من الإلغاء المباشر'
    );
  END IF;

  -- AUD-09 (P2): Block cancelling an unposted order that still holds an unrefunded customer deposit
  IF p_status = 'cancelled' AND COALESCE(v_order.deposit_paid, 0) > 0 THEN
    RETURN jsonb_build_object(
      'ok', false,
      'error', 'UNREFUNDED_DEPOSIT: الطلب يحتوي على عربون مدفوع (' || ROUND(v_order.deposit_paid, 3)::text || ' د.ل) — يرجى رد العربون محاسبياً أولاً قبل الإلغاء'
    );
  END IF;

  -- Atomic product_variants stock restoration in deterministic variant_id order
  IF p_status = 'cancelled' THEN
    FOR v_item IN
      SELECT oi.variant_id, SUM(GREATEST(0, oi.quantity - COALESCE(oi.returned_qty, 0)))::int AS restock_qty
      FROM public.order_items oi
      WHERE oi.order_id = p_order_id
        AND oi.variant_id IS NOT NULL
      GROUP BY oi.variant_id
      HAVING SUM(GREATEST(0, oi.quantity - COALESCE(oi.returned_qty, 0))) > 0
      ORDER BY oi.variant_id ASC
    LOOP
      UPDATE public.product_variants pv
      SET stock_qty  = pv.stock_qty + v_item.restock_qty,
          updated_at = now()
      WHERE pv.id = v_item.variant_id
        AND pv.restaurant_id = v_order.restaurant_id
        AND pv.is_dynamic = false
      RETURNING pv.stock_qty INTO v_new_bal;

      IF FOUND THEN
        INSERT INTO public.stock_movements (
          restaurant_id, variant_id, movement_type, qty_delta, balance_after, ref_order_id, note
        )
        VALUES (
          v_order.restaurant_id,
          v_item.variant_id,
          'RETURN_RESTOCK',
          v_item.restock_qty,
          v_new_bal,
          p_order_id,
          'إرجاع مخزون — إلغاء طلب' || COALESCE(': ' || NULLIF(btrim(p_cancel_reason), ''), '')
        );
      END IF;
    END LOOP;

    UPDATE public.order_items
    SET returned_qty = quantity
    WHERE order_id = p_order_id
      AND COALESCE(returned_qty, 0) < quantity;

    UPDATE public.delivery_assignments
    SET status        = 'cancelled',
        failed_reason = COALESCE(NULLIF(btrim(COALESCE(p_cancel_reason, '')), ''), failed_reason)
    WHERE order_id = p_order_id
      AND status IN ('assigned', 'out_for_delivery');
  END IF;

  UPDATE public.orders
  SET
    status        = p_status,
    cancel_reason = COALESCE(NULLIF(btrim(COALESCE(p_cancel_reason, '')), ''), cancel_reason),
    accepted_at   = CASE WHEN p_status IN ('accepted','preparing') AND accepted_at IS NULL THEN now() ELSE accepted_at END,
    preparing_at  = CASE WHEN p_status = 'preparing' AND preparing_at IS NULL THEN now() ELSE preparing_at END,
    ready_at      = CASE WHEN p_status = 'ready' THEN now() ELSE ready_at END,
    delivered_at  = CASE WHEN p_status = 'delivered' AND delivered_at IS NULL THEN now() ELSE delivered_at END,
    completed_at  = CASE WHEN p_status IN ('completed','delivered') THEN now() ELSE completed_at END,
    updated_at    = now()
  WHERE id = p_order_id;

  INSERT INTO public.order_status_events (restaurant_id, order_id, from_status, to_status, actor_role)
  VALUES (v_order.restaurant_id, p_order_id, v_order.status, p_status, CASE WHEN v_actual_role IN ('owner','manager') THEN 'cashier' ELSE v_actual_role END);

  RETURN jsonb_build_object('ok', true, 'id', p_order_id, 'status', p_status);
END;
$$;

REVOKE ALL ON FUNCTION public.set_order_status(UUID, TEXT, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_order_status(UUID, TEXT, TEXT, TEXT) TO authenticated;

-- ============================================================================
-- PART B: AUD-10 — Point-in-time get_reconciliation_report()
-- ============================================================================
CREATE OR REPLACE FUNCTION public.get_reconciliation_report(
  p_restaurant_id UUID,
  p_as_of_date    DATE DEFAULT CURRENT_DATE
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_as_of        DATE := COALESCE(p_as_of_date, CURRENT_DATE);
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

  -- AUD-10 (P2): Point-in-time COD subledger aligned with sales JE posting_date
  -- and courier settlement JE posting_date (orders settled AFTER v_as_of were
  -- still open as of v_as_of).
  SELECT COALESCE(SUM(GREATEST(0, ROUND(
    COALESCE(o.subtotal_amount, 0) + COALESCE(o.delivery_fee, 0)
    - COALESCE(o.discount_amount, 0) - COALESCE(o.deposit_paid, 0)
    + COALESCE(o.cod_receivable_adjustment, 0), 3
  ))), 0)::NUMERIC(15,3)
  INTO v_sub_cod
  FROM public.orders o
  JOIN public.journal_entries sje ON sje.id = o.sales_journal_entry_id
  LEFT JOIN public.courier_settlements cs ON cs.id = o.cod_settlement_id
  LEFT JOIN public.journal_entries csje ON csje.id = cs.journal_entry_id
  WHERE o.restaurant_id = p_restaurant_id
    AND o.sales_journal_entry_id IS NOT NULL
    AND sje.status IN ('posted', 'reversed')
    AND sje.posting_date <= v_as_of
    AND o.payment_method = 'cod'
    AND o.status NOT IN ('delivery_failed', 'failed_delivery', 'cancelled')
    AND (o.cod_settled = false OR csje.posting_date > v_as_of);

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
    LEFT JOIN (
      SELECT o.*
      FROM public.orders o
      JOIN public.journal_entries sje ON sje.id = o.sales_journal_entry_id
      LEFT JOIN public.courier_settlements cs ON cs.id = o.cod_settlement_id
      LEFT JOIN public.journal_entries csje ON csje.id = cs.journal_entry_id
      WHERE o.restaurant_id = p_restaurant_id
        AND o.sales_journal_entry_id IS NOT NULL
        AND sje.status IN ('posted', 'reversed')
        AND sje.posting_date <= v_as_of
        AND o.payment_method = 'cod'
        AND o.status NOT IN ('delivery_failed', 'failed_delivery', 'cancelled')
        AND (o.cod_settled = false OR csje.posting_date > v_as_of)
    ) o ON o.courier_id = c.id
    WHERE c.restaurant_id = p_restaurant_id
    GROUP BY c.id, c.full_name
    ORDER BY cod_pending DESC, c.full_name ASC
  )
  SELECT COALESCE(jsonb_agg(to_jsonb(cb)), '[]'::jsonb)
  INTO v_courier_rows
  FROM cb;

  -- AUD-10 (P2): Point-in-time Suppliers AP subledger (adds back payments posted after v_as_of)
  SELECT COALESCE(SUM(ROUND(
    pi.balance_due + COALESCE((
      SELECT SUM(sp.amount)
      FROM public.supplier_payments sp
      JOIN public.journal_entries spje ON spje.id = sp.journal_entry_id
      WHERE sp.purchase_invoice_id = pi.id
        AND spje.status = 'posted'
        AND spje.posting_date > v_as_of
    ), 0), 3
  )), 0)::NUMERIC(15,3)
  INTO v_sub_ap
  FROM public.purchase_invoices pi
  JOIN public.journal_entries pije ON pije.id = pi.journal_entry_id
  WHERE pi.restaurant_id = p_restaurant_id
    AND pi.invoice_type = 'purchase'
    AND pi.status = 'posted'
    AND pije.status IN ('posted', 'reversed')
    AND pije.posting_date <= v_as_of;

  RETURN jsonb_build_object(
    'ok', true,
    'as_of_date', v_as_of,
    'is_historical', (v_as_of < CURRENT_DATE),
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

REVOKE ALL ON FUNCTION public.get_reconciliation_report(UUID, DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_reconciliation_report(UUID, DATE) TO authenticated;

-- ============================================================================
-- PART C: AUD-10 — Staff blank-phone rate-limit exemption in create_odoo_store_order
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

  -- AUD-10 (P2): Exempt authenticated staff from the strict 5/60s per-client-phone
  -- bucket so rapid walk-in POS orders (including blank phone) are not throttled
  -- (staff remain capped at 60/60s per client fp and 120/60s globally).
  IF NOT v_is_staff THEN
    IF NOT public.enforce_rpc_rate_limit(
         'create_odoo_store_order:' || p_restaurant_id::text || ':client:' || md5(COALESCE(NULLIF(regexp_replace(COALESCE(p_customer_phone, ''), '\D', '', 'g'), ''), 'anon')),
         5, 60
       ) THEN
      RAISE EXCEPTION 'RATE_LIMIT_EXCEEDED: تم تجاوز الحد المسموح لطلباتك — يرجى المحاولة بعد دقيقة';
    END IF;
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
-- PART D: AUD-11 — Defense-in-depth REVOKE ALL on sensitive tables from anon
-- ============================================================================
REVOKE ALL ON TABLE public.couriers FROM anon;
REVOKE ALL ON TABLE public.courier_sessions FROM anon;
REVOKE ALL ON TABLE public.stock_movements FROM anon;
REVOKE ALL ON TABLE public.orders FROM anon;

COMMIT;
