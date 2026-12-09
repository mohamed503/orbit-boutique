-- ============================================================================
-- Migration 033: v7.6.0 Phase 1 (P0) — Ownership Lockdown, Legacy/Internal RPC Revocation & assign_courier Hardening
-- Fixes:
--   AUD-01: Revoke UPDATE on public.restaurants(id, owner_id, created_at) from anon/authenticated
--           + add BEFORE UPDATE defense-in-depth trigger blocking owner_id/id mutation.
--   AUD-02: Revoke legacy SECURITY DEFINER public.update_shipment_status(...) from PUBLIC, anon, authenticated.
--   AUD-03: Harden public.assign_courier(UUID, UUID) to reject delivery_failed/failed_delivery and posted orders
--           (sales_journal_entry_id IS NOT NULL), and compute 3dp net COD subtracting deposit_paid.
--   AUD-04: Explicitly revoke internal helpers from PUBLIC, anon, authenticated and staff-only RPCs from PUBLIC, anon
--           (closing Supabase ALTER DEFAULT PRIVILEGES exposure).
-- ============================================================================
BEGIN;

-- ============================================================================
-- 1. AUD-01: Lock public.restaurants.owner_id (and id, created_at) against UPDATE
-- ============================================================================
DO $$
DECLARE
  v_cols TEXT;
BEGIN
  SELECT string_agg(quote_ident(column_name), ', ' ORDER BY ordinal_position)
  INTO v_cols
  FROM information_schema.columns
  WHERE table_schema = 'public'
    AND table_name = 'restaurants'
    AND column_name NOT IN ('id', 'owner_id', 'created_at');

  IF v_cols IS NOT NULL THEN
    REVOKE UPDATE ON public.restaurants FROM PUBLIC, anon, authenticated;
    EXECUTE format('GRANT UPDATE (%s) ON public.restaurants TO authenticated', v_cols);
  END IF;
END $$;

CREATE OR REPLACE FUNCTION public.guard_restaurant_ownership_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
  IF current_user IN ('anon', 'authenticated') THEN
    IF NEW.owner_id IS DISTINCT FROM OLD.owner_id
       OR NEW.id IS DISTINCT FROM OLD.id
    THEN
      RAISE EXCEPTION 'RESTAURANT_OWNERSHIP_IMMUTABLE: لا يمكن تعديل مالك المتجر أو معرفه عبر واجهة العملاء';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_guard_restaurant_ownership_mutation ON public.restaurants;
CREATE TRIGGER trg_guard_restaurant_ownership_mutation
  BEFORE UPDATE ON public.restaurants
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_restaurant_ownership_mutation();

-- ============================================================================
-- 2. AUD-02: Revoke unused legacy SECURITY DEFINER update_shipment_status
-- ============================================================================
REVOKE ALL ON FUNCTION public.update_shipment_status(UUID, TEXT, UUID, TEXT, TEXT)
  FROM PUBLIC, anon, authenticated;

-- ============================================================================
-- 3. AUD-03: Harden assign_courier (block delivery_failed & posted orders; 3dp net COD)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.assign_courier(
  p_order_id   UUID,
  p_courier_id UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_order   RECORD;
  v_courier RECORD;
  v_cod     NUMERIC(15,3) := 0;
BEGIN
  SELECT * INTO v_order FROM public.orders WHERE id = p_order_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'الطلب غير موجود');
  END IF;
  IF NOT public.has_restaurant_role(v_order.restaurant_id, ARRAY['owner','manager','cashier']) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'غير مصرّح بتعيين مندوب');
  END IF;
  IF v_order.status IN ('delivered', 'completed', 'cancelled', 'delivery_failed', 'failed_delivery')
     OR v_order.sales_journal_entry_id IS NOT NULL
  THEN
    RETURN jsonb_build_object('ok', false, 'error', 'لا يمكن إسناد أو إلغاء مندوب لطلب منتهٍ أو فشل توصيله أو مرحّل محاسبياً');
  END IF;

  IF p_courier_id IS NULL THEN
    UPDATE public.delivery_assignments
    SET status = 'reassigned'
    WHERE order_id = p_order_id AND status IN ('assigned', 'out_for_delivery');

    UPDATE public.orders
    SET courier_id = NULL,
        status = CASE WHEN status = 'assigned' THEN 'accepted' ELSE status END,
        updated_at = now()
    WHERE id = p_order_id;

    IF v_order.status = 'assigned' THEN
      INSERT INTO public.order_status_events (restaurant_id, order_id, from_status, to_status, actor_role)
      VALUES (v_order.restaurant_id, p_order_id, v_order.status, 'accepted', 'cashier');
    END IF;

    RETURN jsonb_build_object('ok', true, 'order_id', p_order_id, 'courier_id', NULL, 'courier_name', NULL);
  END IF;

  SELECT * INTO v_courier FROM public.couriers
  WHERE id = p_courier_id AND restaurant_id = v_order.restaurant_id AND is_active = true;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'المندوب غير موجود أو غير نشط');
  END IF;

  UPDATE public.delivery_assignments
  SET status = 'reassigned'
  WHERE order_id = p_order_id AND status IN ('assigned', 'out_for_delivery');

  v_cod := CASE
    WHEN v_order.payment_status IN ('cod_pending', 'unpaid')
         AND (v_order.payment_method ILIKE '%كاش%' OR LOWER(COALESCE(v_order.payment_method, '')) IN ('cash', 'cod'))
      THEN GREATEST(0, ROUND(COALESCE(v_order.total_amount, 0) - COALESCE(v_order.deposit_paid, 0), 3))
    ELSE 0
  END;

  INSERT INTO public.delivery_assignments (restaurant_id, order_id, courier_id, status, cod_expected)
  VALUES (v_order.restaurant_id, p_order_id, p_courier_id, 'assigned', v_cod);

  UPDATE public.orders
  SET courier_id = p_courier_id, status = 'assigned', assigned_at = now(), updated_at = now()
  WHERE id = p_order_id;

  INSERT INTO public.order_status_events (restaurant_id, order_id, from_status, to_status, actor_role)
  VALUES (v_order.restaurant_id, p_order_id, v_order.status, 'assigned', 'cashier');

  RETURN jsonb_build_object(
    'ok', true,
    'order_id', p_order_id,
    'courier_id', p_courier_id,
    'courier_name', v_courier.full_name,
    'cod_expected', v_cod
  );
END;
$$;

-- ============================================================================
-- 4. AUD-04: Explicit REVOKE from PUBLIC, anon (+ authenticated for internal helpers)
-- ============================================================================
REVOKE ALL ON FUNCTION public.next_queue_number(UUID, DATE)           FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.auto_archive_stale_ready_orders()       FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._rate_limit_client_fp(TEXT)             FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.assign_courier(UUID, UUID)              FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.assign_courier(UUID, UUID)           TO authenticated;

REVOKE ALL ON FUNCTION public.create_courier(UUID, TEXT, TEXT, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_courier(UUID, TEXT, TEXT, TEXT, TEXT) TO authenticated;

REVOKE ALL ON FUNCTION public.get_period_analytics(UUID, INT)         FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_period_analytics(UUID, INT)      TO authenticated;

REVOKE ALL ON FUNCTION public.has_restaurant_role(UUID, TEXT[])       FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.has_restaurant_role(UUID, TEXT[])    TO authenticated;

REVOKE ALL ON FUNCTION public.safe_delete_or_archive_variant(UUID, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.safe_delete_or_archive_variant(UUID, TEXT) TO authenticated;

REVOKE ALL ON FUNCTION public.sync_product_variants(UUID)             FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.sync_product_variants(UUID)          TO authenticated;

COMMIT;
