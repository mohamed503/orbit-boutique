-- ============================================================================
-- Migration 030: v7.5.0 Batch 1 (P0) — Direct PostgREST Write Guards & COD Math
-- Fixes: AUD-01 (orders & product_variants direct mutation bypass)
--        AUD-02 (courier_my_orders double subtraction & track_order_public COD math)
-- ============================================================================
BEGIN;

-- 1. AUD-01a: Harden guard_posted_order_invoice() against direct PostgREST DELETE/UPDATE
--    When current_user IN ('anon', 'authenticated'), direct mutations outside
--    SECURITY DEFINER RPCs cannot delete orders or alter financial/status columns.
CREATE OR REPLACE FUNCTION public.guard_posted_order_invoice()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF OLD.sales_journal_entry_id IS NOT NULL OR OLD.invoice_number IS NOT NULL THEN
      RAISE EXCEPTION 'IMMUTABLE_POSTED_INVOICE: لا يمكن حذف فاتورة مبيعات مرحّلة (%)', COALESCE(OLD.invoice_number, OLD.id::TEXT);
    END IF;
    IF current_user IN ('anon', 'authenticated') THEN
      RAISE EXCEPTION 'DIRECT_ORDER_DELETE_FORBIDDEN: لا يمكن حذف الطلبات مباشرة — استخدم مسار الإلغاء المعتمد';
    END IF;
    RETURN OLD;
  END IF;

  IF TG_OP = 'UPDATE' AND OLD.sales_journal_entry_id IS NOT NULL THEN
    IF NEW.invoice_number            IS DISTINCT FROM OLD.invoice_number
       OR NEW.sales_journal_entry_id IS DISTINCT FROM OLD.sales_journal_entry_id
       OR NEW.subtotal_amount        IS DISTINCT FROM OLD.subtotal_amount
       OR NEW.delivery_fee           IS DISTINCT FROM OLD.delivery_fee
       OR NEW.discount_amount        IS DISTINCT FROM OLD.discount_amount
       OR NEW.total_amount           IS DISTINCT FROM OLD.total_amount
    THEN
      RAISE EXCEPTION 'IMMUTABLE_POSTED_INVOICE: لا يمكن تعديل مبالغ أو رقم فاتورة مبيعات مرحّلة (%) — استخدم إشعاراً دائناً', OLD.invoice_number;
    END IF;
  END IF;

  IF TG_OP = 'UPDATE' AND current_user IN ('anon', 'authenticated') THEN
    IF NEW.status                       IS DISTINCT FROM OLD.status
       OR NEW.subtotal_amount           IS DISTINCT FROM OLD.subtotal_amount
       OR NEW.delivery_fee              IS DISTINCT FROM OLD.delivery_fee
       OR NEW.discount_amount           IS DISTINCT FROM OLD.discount_amount
       OR NEW.total_amount              IS DISTINCT FROM OLD.total_amount
       OR NEW.deposit_paid              IS DISTINCT FROM OLD.deposit_paid
       OR NEW.returned_amount           IS DISTINCT FROM OLD.returned_amount
       OR NEW.cod_receivable_adjustment IS DISTINCT FROM OLD.cod_receivable_adjustment
       OR NEW.cod_settled               IS DISTINCT FROM OLD.cod_settled
       OR NEW.sales_journal_entry_id    IS DISTINCT FROM OLD.sales_journal_entry_id
       OR NEW.invoice_number            IS DISTINCT FROM OLD.invoice_number
    THEN
      RAISE EXCEPTION 'DIRECT_ORDER_FINANCIAL_UPDATE_FORBIDDEN: لا يمكن تعديل الحالة أو المبالغ المالية للطلب مباشرة — استخدم دوال النظام المعتمدة';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_orders_posted_invoice_guard ON public.orders;
CREATE TRIGGER trg_orders_posted_invoice_guard
  BEFORE UPDATE OR DELETE ON public.orders
  FOR EACH ROW EXECUTE FUNCTION public.guard_posted_order_invoice();

-- 2. AUD-01b: Guard product_variants stock_qty, moving_avg_cost, reserved_qty from direct PostgREST writes
CREATE OR REPLACE FUNCTION public.guard_variant_stock_direct_write()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
  IF current_user IN ('anon', 'authenticated') THEN
    IF TG_OP = 'DELETE' THEN
      IF COALESCE(OLD.stock_qty, 0) <> 0 OR COALESCE(OLD.reserved_qty, 0) <> 0 THEN
        RAISE EXCEPTION 'DIRECT_VARIANT_DELETE_FORBIDDEN: لا يمكن حذف صنف لديه مخزون أو حجز مباشر — استخدم safe_delete_or_archive_variant';
      END IF;
      RETURN OLD;
    END IF;

    IF TG_OP = 'UPDATE' THEN
      IF NEW.stock_qty          IS DISTINCT FROM OLD.stock_qty
         OR NEW.moving_avg_cost IS DISTINCT FROM OLD.moving_avg_cost
         OR NEW.reserved_qty    IS DISTINCT FROM OLD.reserved_qty
      THEN
        RAISE EXCEPTION 'DIRECT_VARIANT_STOCK_UPDATE_FORBIDDEN: لا يمكن تعديل المخزون أو متوسط التكلفة مباشرة — استخدم التسويات أو فواتير المشتريات المعتمدة';
      END IF;
    END IF;
  END IF;

  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_product_variants_stock_guard ON public.product_variants;
CREATE TRIGGER trg_product_variants_stock_guard
  BEFORE UPDATE OR DELETE ON public.product_variants
  FOR EACH ROW EXECUTE FUNCTION public.guard_variant_stock_direct_write();

-- 3. AUD-02a: Fix courier_my_orders unsettled_cod double subtraction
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
    'cod_receivable_adjustment', COALESCE(o.cod_receivable_adjustment, 0),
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
    + COALESCE(cod_receivable_adjustment, 0),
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

-- 4. AUD-02b: Fix track_order_public cod_due to use cod_receivable_adjustment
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
         total_amount, deposit_paid, returned_amount, cod_receivable_adjustment,
         created_at, updated_at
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
      'returned_amount', COALESCE(v_ord.returned_amount, 0),
      'cod_due', GREATEST(0, ROUND(v_ord.total_amount - COALESCE(v_ord.deposit_paid, 0) + COALESCE(v_ord.cod_receivable_adjustment, 0), 3)),
      'created_at', v_ord.created_at,
      'updated_at', v_ord.updated_at,
      'items', v_items
    )
  );
END;
$$;

REVOKE ALL ON FUNCTION public.track_order_public(UUID, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.track_order_public(UUID, TEXT) TO anon, authenticated;

COMMIT;
