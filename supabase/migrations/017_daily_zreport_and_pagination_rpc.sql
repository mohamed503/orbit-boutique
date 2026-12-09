-- ============================================================================
-- Migration 017 — P2.3: Server-Side Africa/Tripoli Daily Z-Report RPC
--                        (get_daily_executive_summary)
-- ============================================================================
-- Provides an authoritative, role-aware, LYD 3dp (0.001) executive daily
-- summary anchored strictly to Africa/Tripoli (UTC+2) calendar dates, with
-- yesterday comparison deltas and open courier COD custody reconciliation.
-- ============================================================================

BEGIN;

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

  v_today_orders        INTEGER := 0;
  v_today_net_sales     NUMERIC(15,3) := 0;
  v_today_expenses      NUMERIC(15,3) := 0;
  v_today_cogs          NUMERIC(15,3) := 0;
  v_today_net_profit    NUMERIC(15,3) := 0;

  v_prev_orders         INTEGER := 0;
  v_prev_net_sales      NUMERIC(15,3) := 0;
  v_prev_expenses       NUMERIC(15,3) := 0;
  v_prev_cogs           NUMERIC(15,3) := 0;
  v_prev_net_profit     NUMERIC(15,3) := 0;

  v_open_cod_custody    NUMERIC(15,3) := 0;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager', 'cashier']) THEN
    RAISE EXCEPTION 'UNAUTHORIZED_STAFF: صلاحية غير كافية لعرض ملخص إغلاق اليوم';
  END IF;

  v_can_see_costs := public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']);
  v_target_date   := COALESCE(p_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_prev_date     := v_target_date - 1;

  -- Today's orders count & net sales (Africa/Tripoli calendar day)
  SELECT
    COUNT(*)::INTEGER,
    ROUND(COALESCE(SUM(GREATEST(0, COALESCE(total_amount, 0) - COALESCE(returned_amount, 0))), 0), 3)
  INTO v_today_orders, v_today_net_sales
  FROM public.orders
  WHERE restaurant_id = p_restaurant_id
    AND (created_at AT TIME ZONE 'Africa/Tripoli')::DATE = v_target_date
    AND status NOT IN ('cancelled', 'failed_delivery', 'delivery_failed');

  -- Yesterday's orders count & net sales (Africa/Tripoli calendar day)
  SELECT
    COUNT(*)::INTEGER,
    ROUND(COALESCE(SUM(GREATEST(0, COALESCE(total_amount, 0) - COALESCE(returned_amount, 0))), 0), 3)
  INTO v_prev_orders, v_prev_net_sales
  FROM public.orders
  WHERE restaurant_id = p_restaurant_id
    AND (created_at AT TIME ZONE 'Africa/Tripoli')::DATE = v_prev_date
    AND status NOT IN ('cancelled', 'failed_delivery', 'delivery_failed');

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

  -- Today's & yesterday's COGS (owner/manager only)
  IF v_can_see_costs THEN
    SELECT ROUND(COALESCE(SUM(
      GREATEST(0, COALESCE(oi.quantity, 0) - COALESCE(oi.returned_qty, 0))
      * COALESCE(oi.unit_cost_snapshot, 0)
    ), 0), 3)
    INTO v_today_cogs
    FROM public.order_items oi
    JOIN public.orders o ON o.id = oi.order_id
    WHERE o.restaurant_id = p_restaurant_id
      AND (o.created_at AT TIME ZONE 'Africa/Tripoli')::DATE = v_target_date
      AND o.status NOT IN ('cancelled', 'failed_delivery', 'delivery_failed');

    SELECT ROUND(COALESCE(SUM(
      GREATEST(0, COALESCE(oi.quantity, 0) - COALESCE(oi.returned_qty, 0))
      * COALESCE(oi.unit_cost_snapshot, 0)
    ), 0), 3)
    INTO v_prev_cogs
    FROM public.order_items oi
    JOIN public.orders o ON o.id = oi.order_id
    WHERE o.restaurant_id = p_restaurant_id
      AND (o.created_at AT TIME ZONE 'Africa/Tripoli')::DATE = v_prev_date
      AND o.status NOT IN ('cancelled', 'failed_delivery', 'delivery_failed');

    v_today_net_profit := ROUND(v_today_net_sales - v_today_cogs - v_today_expenses, 3);
    v_prev_net_profit  := ROUND(v_prev_net_sales - v_prev_cogs - v_prev_expenses, 3);
  END IF;

  -- Open courier COD custody (matches settle_courier_cod_accounting & GL 1130)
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
    AND COALESCE(cod_settled, false) = false
    AND status NOT IN ('cancelled', 'failed_delivery', 'delivery_failed');

  RETURN jsonb_build_object(
    'ok', true,
    'timezone', 'Africa/Tripoli',
    'report_date', v_target_date,
    'previous_date', v_prev_date,
    'today_orders_count', v_today_orders,
    'today_net_sales', v_today_net_sales,
    'today_expenses', v_today_expenses,
    'today_cogs', CASE WHEN v_can_see_costs THEN v_today_cogs ELSE NULL END,
    'today_net_profit', CASE WHEN v_can_see_costs THEN v_today_net_profit ELSE NULL END,
    'open_cod_custody', v_open_cod_custody,
    'yesterday', jsonb_build_object(
      'orders_count', v_prev_orders,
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
