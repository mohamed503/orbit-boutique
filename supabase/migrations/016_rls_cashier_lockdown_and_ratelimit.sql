-- ============================================================================
-- Migration 016 — P1.4: Lock Down Cashier RLS, Protect Wholesale Cost Columns
--                        & Harden track_order_public Rate-Limit Key
-- ============================================================================
-- Fixes:
--   1) Restricts direct INSERT/UPDATE/DELETE on promo_codes, delivery_zones,
--      couriers, courier_settlements, and orders to ARRAY['owner','manager']
--      while preserving SELECT for cashier (cashier mutates orders/settlements
--      strictly through audited SECURITY DEFINER RPCs).
--   2) Revokes direct SELECT on cost_price & moving_avg_cost on product_variants
--      (and cost_price on products if present) from authenticated so cashier
--      cannot dump wholesale margins via PostgREST; provides role-gated RPC
--      public.get_admin_product_variants() that returns costs only to owner/manager.
--   3) Fixes track_order_public rate-limit key to bucket per restaurant + client
--      IP header (cf-connecting-ip / x-forwarded-for, falling back to per-restaurant
--      bucket) at 30 req / 60s so brute-forcing distinct codes is blocked.
-- ============================================================================

BEGIN;

-- ----------------------------------------------------------------------------
-- 1. LOCK DOWN CASHIER WRITE POLICIES (promo_codes, delivery_zones, couriers,
--    courier_settlements, orders)
-- ----------------------------------------------------------------------------

-- 1a. public.promo_codes
DROP POLICY IF EXISTS promo_codes_staff_all ON public.promo_codes;
DROP POLICY IF EXISTS promo_codes_staff_select ON public.promo_codes;
DROP POLICY IF EXISTS promo_codes_manager_insert ON public.promo_codes;
DROP POLICY IF EXISTS promo_codes_manager_update ON public.promo_codes;
DROP POLICY IF EXISTS promo_codes_manager_delete ON public.promo_codes;

CREATE POLICY promo_codes_staff_select ON public.promo_codes
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager', 'cashier']));

CREATE POLICY promo_codes_manager_insert ON public.promo_codes
  FOR INSERT TO authenticated
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

CREATE POLICY promo_codes_manager_update ON public.promo_codes
  FOR UPDATE TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']))
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

CREATE POLICY promo_codes_manager_delete ON public.promo_codes
  FOR DELETE TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

-- 1b. public.delivery_zones
DROP POLICY IF EXISTS "staff_manage_delivery_zones" ON public.delivery_zones;
DROP POLICY IF EXISTS "staff_read_delivery_zones" ON public.delivery_zones;
DROP POLICY IF EXISTS "managers_insert_delivery_zones" ON public.delivery_zones;
DROP POLICY IF EXISTS "managers_update_delivery_zones" ON public.delivery_zones;
DROP POLICY IF EXISTS "managers_delete_delivery_zones" ON public.delivery_zones;

CREATE POLICY "staff_read_delivery_zones" ON public.delivery_zones
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager', 'cashier']));

CREATE POLICY "managers_insert_delivery_zones" ON public.delivery_zones
  FOR INSERT TO authenticated
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

CREATE POLICY "managers_update_delivery_zones" ON public.delivery_zones
  FOR UPDATE TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']))
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

CREATE POLICY "managers_delete_delivery_zones" ON public.delivery_zones
  FOR DELETE TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

-- 1c. public.couriers
DROP POLICY IF EXISTS "staff_manage_couriers" ON public.couriers;
DROP POLICY IF EXISTS "staff_read_couriers" ON public.couriers;
DROP POLICY IF EXISTS "managers_insert_couriers" ON public.couriers;
DROP POLICY IF EXISTS "managers_update_couriers" ON public.couriers;
DROP POLICY IF EXISTS "managers_delete_couriers" ON public.couriers;

CREATE POLICY "staff_read_couriers" ON public.couriers
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager', 'cashier']));

CREATE POLICY "managers_insert_couriers" ON public.couriers
  FOR INSERT TO authenticated
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

CREATE POLICY "managers_update_couriers" ON public.couriers
  FOR UPDATE TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']))
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

CREATE POLICY "managers_delete_couriers" ON public.couriers
  FOR DELETE TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

-- 1d. public.courier_settlements
DROP POLICY IF EXISTS "staff_manage_settlements" ON public.courier_settlements;
DROP POLICY IF EXISTS "staff_read_settlements" ON public.courier_settlements;
DROP POLICY IF EXISTS "managers_insert_settlements" ON public.courier_settlements;
DROP POLICY IF EXISTS "managers_update_settlements" ON public.courier_settlements;
DROP POLICY IF EXISTS "managers_delete_settlements" ON public.courier_settlements;

CREATE POLICY "staff_read_settlements" ON public.courier_settlements
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager', 'cashier']));

CREATE POLICY "managers_insert_settlements" ON public.courier_settlements
  FOR INSERT TO authenticated
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

CREATE POLICY "managers_update_settlements" ON public.courier_settlements
  FOR UPDATE TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']))
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

CREATE POLICY "managers_delete_settlements" ON public.courier_settlements
  FOR DELETE TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

-- 1e. public.orders (cashier reads via SELECT; mutates strictly via SECURITY DEFINER RPCs)
DROP POLICY IF EXISTS "staff_manage_orders" ON public.orders;
DROP POLICY IF EXISTS "staff_read_orders" ON public.orders;
DROP POLICY IF EXISTS "managers_insert_orders" ON public.orders;
DROP POLICY IF EXISTS "managers_update_orders" ON public.orders;
DROP POLICY IF EXISTS "managers_delete_orders" ON public.orders;

CREATE POLICY "staff_read_orders" ON public.orders
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager', 'cashier']));

CREATE POLICY "managers_insert_orders" ON public.orders
  FOR INSERT TO authenticated
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

CREATE POLICY "managers_update_orders" ON public.orders
  FOR UPDATE TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']))
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

CREATE POLICY "managers_delete_orders" ON public.orders
  FOR DELETE TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

-- ----------------------------------------------------------------------------
-- 2. COLUMN-LEVEL COST PROTECTION FOR authenticated + ROLE-GATED VARIANT RPC
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_pv_cols TEXT;
  v_p_cols  TEXT;
BEGIN
  -- product_variants: revoke table-level SELECT from authenticated, re-grant all non-cost columns
  SELECT string_agg(quote_ident(column_name), ', ' ORDER BY ordinal_position)
  INTO v_pv_cols
  FROM information_schema.columns
  WHERE table_schema = 'public'
    AND table_name = 'product_variants'
    AND column_name NOT IN ('cost_price', 'moving_avg_cost');

  IF v_pv_cols IS NOT NULL THEN
    EXECUTE 'REVOKE SELECT ON public.product_variants FROM authenticated';
    EXECUTE format('GRANT SELECT (%s) ON public.product_variants TO authenticated', v_pv_cols);
  END IF;

  -- products: if a cost_price column exists, revoke direct SELECT on it from authenticated
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'products' AND column_name = 'cost_price'
  ) THEN
    SELECT string_agg(quote_ident(column_name), ', ' ORDER BY ordinal_position)
    INTO v_p_cols
    FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name = 'products'
      AND column_name <> 'cost_price';

    IF v_p_cols IS NOT NULL THEN
      EXECUTE 'REVOKE SELECT ON public.products FROM authenticated';
      EXECUTE format('GRANT SELECT (%s) ON public.products TO authenticated', v_p_cols);
    END IF;
  END IF;
END $$;

-- Role-gated RPC for Admin UI hydration: returns cost_price & moving_avg_cost ONLY to owner/manager
CREATE OR REPLACE FUNCTION public.get_admin_product_variants(
  p_restaurant_id UUID,
  p_limit         INTEGER DEFAULT 500
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_can_see_cost BOOLEAN;
  v_lim          INTEGER := LEAST(GREATEST(COALESCE(p_limit, 500), 1), 1000);
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager', 'cashier']) THEN
    RAISE EXCEPTION 'FORBIDDEN: استعراض المتغيرات يتطلب صلاحية موظف مخوّل';
  END IF;

  v_can_see_cost := public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']);

  RETURN COALESCE((
    SELECT jsonb_agg(row_obj ORDER BY sort_order ASC, created_at ASC)
    FROM (
      SELECT
        v.sort_order,
        v.created_at,
        jsonb_build_object(
          'id', v.id,
          'product_id', v.product_id,
          'restaurant_id', v.restaurant_id,
          'sku', v.sku,
          'barcode', v.barcode,
          'combination_indices', v.combination_indices,
          'size', v.size,
          'color', v.color,
          'color_hex', v.color_hex,
          'price', v.price,
          'price_extra', v.price_extra,
          'cost_price', CASE WHEN v_can_see_cost THEN v.cost_price ELSE NULL END,
          'moving_avg_cost', CASE WHEN v_can_see_cost THEN v.moving_avg_cost ELSE NULL END,
          'image_url', v.image_url,
          'stock_qty', v.stock_qty,
          'reserved_qty', v.reserved_qty,
          'reorder_level', v.reorder_level,
          'is_active', v.is_active,
          'is_dynamic', v.is_dynamic,
          'sort_order', v.sort_order,
          'created_at', v.created_at,
          'updated_at', v.updated_at
        ) AS row_obj
      FROM public.product_variants v
      WHERE v.restaurant_id = p_restaurant_id
      ORDER BY v.sort_order ASC, v.created_at ASC
      LIMIT v_lim
    ) sub
  ), '[]'::jsonb);
END;
$$;

REVOKE ALL ON FUNCTION public.get_admin_product_variants(UUID, INTEGER) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_admin_product_variants(UUID, INTEGER) TO authenticated, service_role;

-- ----------------------------------------------------------------------------
-- 3. HARDEN track_order_public RATE-LIMIT KEY (Per Restaurant + Client IP)
-- ----------------------------------------------------------------------------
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
  v_headers   JSONB := '{}'::jsonb;
  v_client_ip TEXT := NULL;
  v_rl_key    TEXT;
  v_ord       RECORD;
  v_items     JSONB;
BEGIN
  IF p_restaurant_id IS NULL OR char_length(v_code) < 4 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'يرجى إدخال كود تتبع صحيح');
  END IF;

  -- P1.4: Rate limit per restaurant + client IP (falls back to per-restaurant bucket)
  -- Prevents brute-forcing distinct tracking codes by rotating v_code.
  BEGIN
    v_headers := COALESCE(NULLIF(current_setting('request.headers', true), '')::jsonb, '{}'::jsonb);
  EXCEPTION WHEN OTHERS THEN
    v_headers := '{}'::jsonb;
  END;

  v_client_ip := NULLIF(btrim(COALESCE(
    v_headers->>'cf-connecting-ip',
    split_part(COALESCE(v_headers->>'x-forwarded-for', ''), ',', 1),
    v_headers->>'x-real-ip',
    ''
  )), '');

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

GRANT EXECUTE ON FUNCTION public.track_order_public(UUID, TEXT) TO anon, authenticated;

COMMIT;
