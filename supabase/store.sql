-- ============================================================================
-- Dish Orbit Pro — 3/3 STORE SCHEMA (supabase/store.sql)
-- E-Commerce Store extensions: promo codes, storefront order/delivery columns,
-- and V3.1 hardened atomic RPCs & column-level security.
-- Requires: supabase/core.sql (standalone; compatible with supabase/menu.sql too)
-- ============================================================================

-- ============================================================================
-- 11) PHASE 6 — DUAL-MODE (RESTAURANT + E-COMMERCE), PROMOS, OPEX & SHIFTS
--     100% Idempotent & Supabase Free Tier (Tier M) Compliant
-- ============================================================================

-- 11.1 Business Mode on restaurants (Orbit Showcase remains active in all modes)
ALTER TABLE public.restaurants
  ADD COLUMN IF NOT EXISTS business_mode TEXT NOT NULL DEFAULT 'restaurant'
  CHECK (business_mode IN ('restaurant', 'ecommerce', 'hybrid'));

-- 11.2 Removed legacy dishes.variants_json / dishes.stock_qty from store path (replaced by Section 13 products & product_variants)

-- 11.3 Pre-Order, Gift Mode, Promo Discount, GPS Link & Partial Return on orders
ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS scheduled_for TEXT,
  ADD COLUMN IF NOT EXISTS gift_info JSONB,
  ADD COLUMN IF NOT EXISTS promo_code TEXT,
  ADD COLUMN IF NOT EXISTS discount_amount NUMERIC(10,2) NOT NULL DEFAULT 0 CHECK (discount_amount >= 0),
  ADD COLUMN IF NOT EXISTS gps_url TEXT,
  ADD COLUMN IF NOT EXISTS returned_amount NUMERIC(10,2) NOT NULL DEFAULT 0 CHECK (returned_amount >= 0);

-- 11.4 Promo Codes Table
CREATE TABLE IF NOT EXISTS public.promo_codes (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  code TEXT NOT NULL,
  discount_type TEXT NOT NULL DEFAULT 'percent' CHECK (discount_type IN ('percent', 'fixed', 'free_delivery')),
  discount_value NUMERIC(10,2) NOT NULL DEFAULT 0 CHECK (discount_value >= 0),
  min_order_amount NUMERIC(10,2) NOT NULL DEFAULT 0 CHECK (min_order_amount >= 0),
  expires_at DATE,
  is_active BOOLEAN NOT NULL DEFAULT true,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (restaurant_id, code)
);
CREATE INDEX IF NOT EXISTS idx_promo_codes_rest_active ON public.promo_codes (restaurant_id, is_active);


ALTER TABLE public.promo_codes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.promo_codes FROM anon;
DROP POLICY IF EXISTS promo_codes_staff_all ON public.promo_codes;
CREATE POLICY promo_codes_staff_all ON public.promo_codes
  FOR ALL USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier']))
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']));


-- 11.8 Safe Promo Code Validation RPC (for storefront checkout)
CREATE OR REPLACE FUNCTION public.validate_promo_code(
  p_restaurant_id UUID,
  p_code TEXT,
  p_subtotal NUMERIC
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_promo public.promo_codes%ROWTYPE;
  v_discount NUMERIC(10,2) := 0;
BEGIN
  IF p_restaurant_id IS NULL OR char_length(trim(COALESCE(p_code, ''))) NOT BETWEEN 1 AND 40 OR COALESCE(p_subtotal, -1) < 0 THEN
    RETURN jsonb_build_object('valid', false, 'reason', 'invalid_input');
  END IF;
  IF NOT public.enforce_rpc_rate_limit('validate_promo:' || p_restaurant_id::text, 20, 300) THEN
    RETURN jsonb_build_object('valid', false, 'reason', 'rate_limited');
  END IF;

  SELECT * INTO v_promo
  FROM public.promo_codes
  WHERE restaurant_id = p_restaurant_id
    AND upper(code) = upper(trim(p_code))
    AND is_active = true
  LIMIT 1;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('valid', false, 'reason', 'not_found');
  END IF;

  IF v_promo.expires_at IS NOT NULL AND v_promo.expires_at < CURRENT_DATE THEN
    RETURN jsonb_build_object('valid', false, 'reason', 'expired');
  END IF;

  IF COALESCE(p_subtotal, 0) < v_promo.min_order_amount THEN
    RETURN jsonb_build_object('valid', false, 'reason', 'min_order', 'min_order', v_promo.min_order_amount);
  END IF;

  IF v_promo.discount_type = 'percent' THEN
    v_discount := LEAST(p_subtotal, ROUND(p_subtotal * (v_promo.discount_value / 100.0), 2));
  ELSIF v_promo.discount_type = 'fixed' THEN
    v_discount := LEAST(p_subtotal, v_promo.discount_value);
  END IF;

  RETURN jsonb_build_object(
    'valid', true,
    'code', v_promo.code,
    'discount_type', v_promo.discount_type,
    'discount_amount', v_discount,
    'free_delivery', (v_promo.discount_type = 'free_delivery')
  );
END;
$$;

REVOKE ALL ON FUNCTION public.validate_promo_code(UUID, TEXT, NUMERIC) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.validate_promo_code(UUID, TEXT, NUMERIC) TO anon, authenticated;


-- ============================================================================
-- 12. V3.1 SECURITY, STATE-MACHINE, ATOMICITY & DOMAIN BENCHMARK HARDENING
--     Fixes: F-01, F-02, F-03, F-04, F-05, F-06, F-07, F-08, F-17, F-18
--     Upgrades: Reservations, Loyalty Ledger, Returns RPC, Courier CRUD RPC, OpEx Analytics
-- ============================================================================

-- 12.1 Additional Columns for Idempotency, Shift Linkage, POD, Promo Usage Limits & Courier Lockout
ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS idempotency_key TEXT,
  ADD COLUMN IF NOT EXISTS shift_id UUID REFERENCES public.cashier_shifts(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS pod_note TEXT,
  ADD COLUMN IF NOT EXISTS pod_photo_url TEXT;

CREATE UNIQUE INDEX IF NOT EXISTS idx_orders_idempotency
  ON public.orders (restaurant_id, idempotency_key)
  WHERE idempotency_key IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_orders_shift_id
  ON public.orders (shift_id)
  WHERE shift_id IS NOT NULL;

ALTER TABLE public.promo_codes
  ADD COLUMN IF NOT EXISTS max_uses INTEGER CHECK (max_uses IS NULL OR max_uses > 0),
  ADD COLUMN IF NOT EXISTS used_count INTEGER NOT NULL DEFAULT 0 CHECK (used_count >= 0);

ALTER TABLE public.couriers
  ADD COLUMN IF NOT EXISTS failed_login_attempts SMALLINT NOT NULL DEFAULT 0 CHECK (failed_login_attempts >= 0),
  ADD COLUMN IF NOT EXISTS locked_until TIMESTAMPTZ;

-- 12.2 dishes CLS moved to supabase/menu.sql; store product_variants CLS enforced in Section 13 below.


-- 12.5 Hardened Promo Validation (Enforces max_uses)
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
  v_promo    public.promo_codes%ROWTYPE;
  v_discount NUMERIC(10,2) := 0;
BEGIN
  IF p_restaurant_id IS NULL OR char_length(trim(COALESCE(p_code, ''))) NOT BETWEEN 1 AND 40 OR COALESCE(p_subtotal, -1) < 0 THEN
    RETURN jsonb_build_object('valid', false, 'reason', 'invalid_input');
  END IF;
  IF NOT public.enforce_rpc_rate_limit('validate_promo:' || p_restaurant_id::text, 20, 300) THEN
    RETURN jsonb_build_object('valid', false, 'reason', 'rate_limited');
  END IF;

  SELECT * INTO v_promo
  FROM public.promo_codes
  WHERE restaurant_id = p_restaurant_id
    AND upper(code) = upper(trim(p_code))
    AND is_active = true
  LIMIT 1;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('valid', false, 'reason', 'not_found');
  END IF;
  IF v_promo.expires_at IS NOT NULL AND v_promo.expires_at < CURRENT_DATE THEN
    RETURN jsonb_build_object('valid', false, 'reason', 'expired');
  END IF;
  IF v_promo.max_uses IS NOT NULL AND v_promo.used_count >= v_promo.max_uses THEN
    RETURN jsonb_build_object('valid', false, 'reason', 'exhausted');
  END IF;
  IF COALESCE(p_subtotal, 0) < v_promo.min_order_amount THEN
    RETURN jsonb_build_object('valid', false, 'reason', 'min_order', 'min_order', v_promo.min_order_amount);
  END IF;

  IF v_promo.discount_type = 'percent' THEN
    v_discount := LEAST(p_subtotal, ROUND(p_subtotal * (v_promo.discount_value / 100.0), 2));
  ELSIF v_promo.discount_type = 'fixed' THEN
    v_discount := LEAST(p_subtotal, v_promo.discount_value);
  END IF;

  RETURN jsonb_build_object(
    'valid', true,
    'id', v_promo.id,
    'code', v_promo.code,
    'discount_type', v_promo.discount_type,
    'discount_amount', v_discount,
    'free_delivery', (v_promo.discount_type = 'free_delivery')
  );
END;
$$;

-- 12.6 F-01 + F-02 + F-03: Hardened Atomic create_order (Server-Side Pricing, Addons, Stock Lock, Idempotency, Discount Return)
CREATE OR REPLACE FUNCTION public.create_order(
  p_restaurant_id UUID,
  p_payload       JSONB
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_tz            TEXT;
  v_today         DATE;
  v_num           INTEGER;
  v_cycle         SMALLINT;
  v_tracking_code TEXT;
  v_order_type    TEXT := COALESCE(p_payload->>'order_type', 'dine_in');
  v_idem_key      TEXT := NULLIF(trim(COALESCE(p_payload->>'idempotency_key', '')), '');
  v_existing      RECORD;
  v_subtotal      NUMERIC(10,2) := 0;
  v_delivery_fee  NUMERIC(10,2) := 0;
  v_discount      NUMERIC(10,2) := 0;
  v_final_total   NUMERIC(10,2) := 0;
  v_promo_code    TEXT := NULLIF(upper(trim(COALESCE(p_payload->>'promo_code', ''))), '');
  v_promo_res     JSONB;
  v_zone_id       UUID := NULLIF(p_payload->>'delivery_zone_id', '')::uuid;
  v_zone_name     TEXT := NULLIF(p_payload->>'delivery_zone_name', '');
  v_eta_mins      SMALLINT := NULLIF(p_payload->>'estimated_minutes', '')::smallint;
  v_quote         JSONB;
  v_pay_method    TEXT := COALESCE(NULLIF(p_payload->>'payment_method', ''), 'cash');
  v_pay_status    TEXT := 'unpaid';
  v_order_id      UUID;
  v_items         JSONB := COALESCE(p_payload->'items', '[]'::jsonb);
  v_item          JSONB;
  v_item_dish_id  UUID;
  v_dish_rec      RECORD;
  v_unit_price    NUMERIC(10,2);
  v_unit_cost     NUMERIC(10,2);
  v_addons_total  NUMERIC(10,2);
  v_addon_el      JSONB;
  v_addon_price   NUMERIC(10,2);
  v_qty           SMALLINT;
  v_calc_subtotal NUMERIC(10,2) := 0;
  v_has_catalog   BOOLEAN := false;
  v_phone_clean   TEXT := regexp_replace(COALESCE(p_payload->>'customer_phone', ''), '[^0-9]', '', 'g');
  v_loyalty_pts   INTEGER := 0;
  v_sched_raw     TEXT := NULLIF(trim(COALESCE(p_payload->>'scheduled_for', '')), '');
  v_shift_id      UUID := CASE
    WHEN COALESCE(p_payload->>'shift_id', '') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
      THEN (p_payload->>'shift_id')::uuid
    ELSE NULL
  END;
BEGIN
  SELECT timezone INTO v_tz FROM public.restaurants WHERE id = p_restaurant_id AND is_active = true;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'الفرع غير موجود');
  END IF;

  -- Idempotency guard (prevents double-submit duplicates)
  IF v_idem_key IS NOT NULL THEN
    SELECT id, display_number, cycle_number, tracking_code, delivery_fee, total_amount, estimated_minutes
    INTO v_existing
    FROM public.orders
    WHERE restaurant_id = p_restaurant_id AND idempotency_key = v_idem_key
    LIMIT 1;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true, 'idempotent_replay', true,
        'id', v_existing.id, 'display_number', v_existing.display_number,
        'cycle_number', v_existing.cycle_number, 'tracking_code', v_existing.tracking_code,
        'delivery_fee', v_existing.delivery_fee, 'total_amount', v_existing.total_amount,
        'estimated_minutes', v_existing.estimated_minutes
      );
    END IF;
  END IF;

  IF jsonb_typeof(v_items) <> 'array' OR jsonb_array_length(v_items) = 0 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'السلة فارغة — أضف صنفاً واحداً على الأقل');
  END IF;

  -- Validate scheduled_for if ISO timestamp
  IF v_sched_raw IS NOT NULL AND v_sched_raw ~ '^\d{4}-\d{2}-\d{2}' THEN
    BEGIN
      IF v_sched_raw::timestamptz < (now() - interval '5 minutes') THEN
        RETURN jsonb_build_object('ok', false, 'error', 'موعد الجدولة المختار في الماضي');
      END IF;
    EXCEPTION WHEN others THEN
      NULL;
    END;
  END IF;

  SELECT EXISTS (SELECT 1 FROM public.dishes WHERE restaurant_id = p_restaurant_id) INTO v_has_catalog;

  IF v_order_type = 'store_delivery' AND (v_pay_method ILIKE '%كاش%' OR v_pay_method = 'cash') THEN
    v_pay_status := 'cod_pending';
  END IF;

  v_today := (now() AT TIME ZONE COALESCE(v_tz, 'Africa/Tripoli'))::date;
  SELECT n.display_number, n.cycle_number INTO v_num, v_cycle
  FROM public.next_queue_number(p_restaurant_id, v_today) n;

  -- High-entropy unguessable tracking code (48-bit random suffix)
  v_tracking_code := 'DO-' || to_char(v_today, 'MMDD') || '-' || lpad(v_num::text, 3, '0') || '-' || upper(encode(gen_random_bytes(6), 'hex'));

  INSERT INTO public.orders (
    restaurant_id, service_date, display_number, cycle_number, tracking_code, idempotency_key,
    order_type, source_channel, table_label, customer_name, customer_phone,
    general_notes, delivery_zone_id, delivery_zone_name, delivery_address,
    delivery_lat, delivery_lng, delivery_fee, payment_method, payment_status,
    status, estimated_minutes, subtotal_amount, total_amount, items_json, shift_id
  )
  VALUES (
    p_restaurant_id, v_today, v_num, v_cycle, v_tracking_code, v_idem_key,
    v_order_type,
    CASE WHEN v_order_type = 'store_delivery' THEN 'storefront' ELSE 'qr_menu' END,
    NULLIF(p_payload->>'table_label', ''),
    NULLIF(p_payload->>'customer_name', ''),
    NULLIF(p_payload->>'customer_phone', ''),
    COALESCE(p_payload->>'general_notes', ''),
    v_zone_id, v_zone_name, NULLIF(p_payload->>'delivery_address', ''),
    NULLIF(p_payload->>'delivery_lat', '')::numeric,
    NULLIF(p_payload->>'delivery_lng', '')::numeric,
    0, v_pay_method, v_pay_status,
    'pending', v_eta_mins, 0, 0, v_items, v_shift_id
  )
  RETURNING id INTO v_order_id;

  FOR v_item IN SELECT * FROM jsonb_array_elements(v_items)
  LOOP
    v_qty := GREATEST(1, LEAST(COALESCE((v_item->>'qty')::smallint, 1), 99));
    v_item_dish_id := CASE
      WHEN COALESCE(v_item->>'dishId', v_item->>'dish_id', '') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
        THEN COALESCE(v_item->>'dishId', v_item->>'dish_id')::uuid
      ELSE NULL
    END;

    -- F-01 + F-03: Server-side price, availability & FOR UPDATE stock lock
    IF v_item_dish_id IS NOT NULL THEN
      SELECT d.price, COALESCE(d.cost_price, 0) AS cost_price, d.is_available, d.stock_qty, d.name
      INTO v_dish_rec
      FROM public.dishes d
      WHERE d.id = v_item_dish_id AND d.restaurant_id = p_restaurant_id
      FOR UPDATE;

      IF NOT FOUND THEN
        RAISE EXCEPTION 'صنف غير موجود في قائمة هذا الفرع';
      END IF;
      IF NOT v_dish_rec.is_available THEN
        RAISE EXCEPTION 'الصنف «%» غير متوفر حالياً', v_dish_rec.name;
      END IF;
      IF v_dish_rec.stock_qty IS NOT NULL AND v_dish_rec.stock_qty < v_qty THEN
        RAISE EXCEPTION 'الكمية المطلوبة من «%» غير متوفرة (المتبقي: %)', v_dish_rec.name, v_dish_rec.stock_qty;
      END IF;

      v_unit_price := v_dish_rec.price;
      v_unit_cost  := v_dish_rec.cost_price;

      IF v_dish_rec.stock_qty IS NOT NULL THEN
        UPDATE public.dishes
        SET stock_qty = stock_qty - v_qty,
            is_available = CASE WHEN (stock_qty - v_qty) <= 0 THEN false ELSE is_available END,
            updated_at = now()
        WHERE id = v_item_dish_id;
      END IF;
    ELSE
      IF v_has_catalog THEN
        RAISE EXCEPTION 'يجب اختيار أصناف معتمدة من القائمة فقط';
      END IF;
      v_unit_price := GREATEST(0, COALESCE((v_item->>'price')::numeric, 0));
      v_unit_cost  := GREATEST(0, COALESCE((v_item->>'costPrice')::numeric, (v_item->>'cost_price')::numeric, 0));
    END IF;

    -- F-01: Server-side add-ons price computation from public.addon_options (never trust client addonsTotal)
    v_addons_total := 0;
    IF jsonb_typeof(v_item->'addons') = 'array' AND jsonb_array_length(v_item->'addons') > 0 THEN
      FOR v_addon_el IN SELECT * FROM jsonb_array_elements(v_item->'addons')
      LOOP
        v_addon_price := NULL;
        IF COALESCE(v_addon_el->>'id', '') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
          SELECT ao.price_delta INTO v_addon_price
          FROM public.addon_options ao
          WHERE ao.id = (v_addon_el->>'id')::uuid AND ao.restaurant_id = p_restaurant_id;
        END IF;
        IF v_addon_price IS NULL AND NULLIF(v_addon_el->>'name', '') IS NOT NULL THEN
          SELECT ao.price_delta INTO v_addon_price
          FROM public.addon_options ao
          WHERE ao.restaurant_id = p_restaurant_id AND ao.name = (v_addon_el->>'name')
          LIMIT 1;
        END IF;
        v_addons_total := v_addons_total + GREATEST(0, COALESCE(v_addon_price, 0));
      END LOOP;
    END IF;

    v_calc_subtotal := v_calc_subtotal + ((v_unit_price + v_addons_total) * v_qty);

    INSERT INTO public.order_items (
      restaurant_id, order_id, dish_id, dish_name, category_name, unit_price, unit_cost_snapshot, addons_total, quantity, item_note
    )
    VALUES (
      p_restaurant_id, v_order_id, v_item_dish_id,
      COALESCE(v_dish_rec.name, v_item->>'name', 'صنف'),
      COALESCE(v_item->>'category', ''),
      v_unit_price, v_unit_cost, v_addons_total, v_qty,
      COALESCE(v_item->>'itemNote', '')
    );
  END LOOP;

  v_subtotal := ROUND(v_calc_subtotal, 2);

  -- Server-side delivery quote check
  IF v_order_type = 'store_delivery' AND v_zone_id IS NOT NULL THEN
    v_quote := public.get_delivery_quote(p_restaurant_id, v_zone_id, v_subtotal);
    IF COALESCE((v_quote->>'ok')::boolean, false) THEN
      IF NOT COALESCE((v_quote->>'meets_min')::boolean, true) THEN
        RAISE EXCEPTION 'قيمة الطلب أقل من الحد الأدنى لهذه المنطقة';
      END IF;
      v_delivery_fee := (v_quote->>'fee')::numeric;
      v_zone_name := v_quote->>'zone_name';
      v_eta_mins := COALESCE(v_eta_mins, (v_quote->>'eta_mins')::smallint);
    END IF;
  END IF;

  -- Server-side promo or loyalty redemption (atomic usage increment)
  IF v_promo_code = 'LOYALTY10' AND length(v_phone_clean) >= 6 THEN
    SELECT COALESCE(SUM(points_delta), 0) INTO v_loyalty_pts
    FROM public.loyalty_ledger
    WHERE restaurant_id = p_restaurant_id AND customer_phone = v_phone_clean;
    IF v_loyalty_pts >= 3 THEN
      v_discount := ROUND(v_subtotal * 0.10, 2);
      INSERT INTO public.loyalty_ledger (restaurant_id, customer_phone, order_id, points_delta, reason)
      VALUES (p_restaurant_id, v_phone_clean, v_order_id, -3, 'loyalty_redeem_10pct');
    ELSE
      v_promo_code := NULL;
    END IF;
  ELSIF v_promo_code IS NOT NULL THEN
    v_promo_res := public.validate_promo_code(p_restaurant_id, v_promo_code, v_subtotal);
    IF COALESCE((v_promo_res->>'valid')::boolean, false) THEN
      UPDATE public.promo_codes
      SET used_count = used_count + 1
      WHERE id = (v_promo_res->>'id')::uuid
        AND (max_uses IS NULL OR used_count < max_uses);
      IF FOUND THEN
        v_discount := COALESCE((v_promo_res->>'discount_amount')::numeric, 0);
        IF COALESCE((v_promo_res->>'free_delivery')::boolean, false) THEN
          v_delivery_fee := 0;
        END IF;
      ELSE
        v_promo_code := NULL;
      END IF;
    ELSE
      v_promo_code := NULL;
    END IF;
  END IF;

  -- Earn 1 loyalty point for valid phone orders
  IF length(v_phone_clean) >= 6 THEN
    INSERT INTO public.loyalty_ledger (restaurant_id, customer_phone, order_id, points_delta, reason)
    VALUES (p_restaurant_id, v_phone_clean, v_order_id, 1, 'order_earn');
  END IF;

  v_final_total := GREATEST(0, ROUND(v_subtotal + v_delivery_fee - v_discount, 2));

  UPDATE public.orders
  SET subtotal_amount = v_subtotal,
      delivery_fee    = v_delivery_fee,
      delivery_zone_name = v_zone_name,
      estimated_minutes = v_eta_mins,
      promo_code      = v_promo_code,
      discount_amount = v_discount,
      scheduled_for   = v_sched_raw,
      gift_info       = CASE WHEN jsonb_typeof(p_payload->'gift_info') = 'object' THEN p_payload->'gift_info' ELSE NULL END,
      gps_url         = NULLIF(p_payload->>'gps_url', ''),
      total_amount    = v_final_total
  WHERE id = v_order_id;

  INSERT INTO public.order_status_events (restaurant_id, order_id, from_status, to_status, actor_role)
  VALUES (p_restaurant_id, v_order_id, NULL, 'pending', 'customer');

  RETURN jsonb_build_object(
    'ok', true,
    'id', v_order_id,
    'display_number', v_num,
    'cycle_number', v_cycle,
    'tracking_code', v_tracking_code,
    'subtotal_amount', v_subtotal,
    'delivery_fee', v_delivery_fee,
    'discount_amount', v_discount,
    'total_amount', v_final_total,
    'estimated_minutes', v_eta_mins
  );
EXCEPTION WHEN OTHERS THEN
  RETURN jsonb_build_object('ok', false, 'error', SQLERRM);
END;
$$;

-- 12.7 F-03 + F-04: Hardened set_order_status (Strict State Machine + Atomic Stock Restoration on Cancel)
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
BEGIN
  SELECT * INTO v_order FROM public.orders WHERE id = p_order_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'الطلب غير موجود');
  END IF;

  IF EXISTS (SELECT 1 FROM public.restaurants r WHERE r.id = v_order.restaurant_id AND r.owner_id = (select auth.uid())) THEN
    v_actual_role := 'cashier';
  ELSE
    SELECT s.role INTO v_actual_role
    FROM public.restaurant_staff s
    WHERE s.restaurant_id = v_order.restaurant_id
      AND s.user_id = (select auth.uid())
      AND s.is_active = true
      AND s.role IN ('owner', 'manager', 'cashier', 'kitchen')
    LIMIT 1;
    IF v_actual_role IN ('owner', 'manager') THEN v_actual_role := 'cashier'; END IF;
  END IF;

  IF v_actual_role IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'غير مصرّح بتعديل هذا الطلب');
  END IF;

  IF v_actual_role = 'kitchen' AND p_status NOT IN ('accepted', 'preparing', 'ready') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'صلاحية المطبخ تقتصر على حالات التحضير والجاهزية فقط');
  END IF;

  -- F-04: Strict Terminal State Guard
  IF v_order.status IN ('delivered', 'completed', 'cancelled') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'لا يمكن تعديل طلب منتهٍ أو ملغى (' || v_order.status || ')');
  END IF;

  IF v_order.status = p_status THEN
    RETURN jsonb_build_object('ok', true, 'id', p_order_id, 'status', p_status, 'unchanged', true);
  END IF;

  -- F-03: Atomic Stock Restoration on first cancellation
  IF p_status = 'cancelled' THEN
    UPDATE public.dishes d
    SET stock_qty = d.stock_qty + sub.restored_qty,
        is_available = CASE WHEN (d.stock_qty + sub.restored_qty) > 0 THEN true ELSE d.is_available END,
        updated_at = now()
    FROM (
      SELECT oi.dish_id, SUM(oi.quantity)::int AS restored_qty
      FROM public.order_items oi
      WHERE oi.order_id = p_order_id AND oi.dish_id IS NOT NULL
      GROUP BY oi.dish_id
    ) sub
    WHERE d.id = sub.dish_id
      AND d.restaurant_id = v_order.restaurant_id
      AND d.stock_qty IS NOT NULL;
  END IF;

  UPDATE public.orders
  SET
    status = p_status,
    cancel_reason = COALESCE(p_cancel_reason, cancel_reason),
    accepted_at = CASE WHEN p_status IN ('accepted','preparing') AND accepted_at IS NULL THEN now() ELSE accepted_at END,
    preparing_at = CASE WHEN p_status = 'preparing' AND preparing_at IS NULL THEN now() ELSE preparing_at END,
    ready_at = CASE WHEN p_status = 'ready' THEN now() ELSE ready_at END,
    delivered_at = CASE WHEN p_status = 'delivered' AND delivered_at IS NULL THEN now() ELSE delivered_at END,
    completed_at = CASE WHEN p_status IN ('completed','delivered') THEN now() ELSE completed_at END,
    updated_at = now()
  WHERE id = p_order_id;

  INSERT INTO public.order_status_events (restaurant_id, order_id, from_status, to_status, actor_role)
  VALUES (v_order.restaurant_id, p_order_id, v_order.status, p_status, v_actual_role);

  RETURN jsonb_build_object('ok', true, 'id', p_order_id, 'status', p_status);
END;
$$;

-- 12.8 F-04: Hardened assign_courier (Blocks Terminal States)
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
  v_cod     NUMERIC(10,2) := 0;
BEGIN
  SELECT * INTO v_order FROM public.orders WHERE id = p_order_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'الطلب غير موجود');
  END IF;
  IF NOT public.has_restaurant_role(v_order.restaurant_id, ARRAY['owner','manager','cashier']) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'غير مصرّح بتعيين مندوب');
  END IF;
  IF v_order.status IN ('delivered', 'completed', 'cancelled') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'لا يمكن إسناد مندوب لطلب منتهٍ أو ملغى');
  END IF;

  SELECT * INTO v_courier FROM public.couriers
  WHERE id = p_courier_id AND restaurant_id = v_order.restaurant_id AND is_active = true;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'المندوب غير موجود أو غير نشط');
  END IF;

  UPDATE public.delivery_assignments
  SET status = 'reassigned'
  WHERE order_id = p_order_id AND status IN ('assigned', 'out_for_delivery');

  v_cod := CASE WHEN v_order.payment_status IN ('cod_pending', 'unpaid') AND (v_order.payment_method ILIKE '%كاش%' OR v_order.payment_method = 'cash')
                THEN v_order.total_amount ELSE 0 END;

  INSERT INTO public.delivery_assignments (restaurant_id, order_id, courier_id, status, cod_expected)
  VALUES (v_order.restaurant_id, p_order_id, p_courier_id, 'assigned', v_cod);

  UPDATE public.orders
  SET courier_id = p_courier_id, status = 'assigned', assigned_at = now(), updated_at = now()
  WHERE id = p_order_id;

  INSERT INTO public.order_status_events (restaurant_id, order_id, from_status, to_status, actor_role)
  VALUES (v_order.restaurant_id, p_order_id, v_order.status, 'assigned', 'cashier');

  RETURN jsonb_build_object('ok', true, 'order_id', p_order_id, 'courier_id', p_courier_id, 'courier_name', v_courier.full_name);
END;
$$;

-- 12.9 F-08: Hardened courier_login with Brute-Force Lockout (5 fails -> 15 min lock)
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
  v_rest    RECORD;
  v_courier RECORD;
  v_token   TEXT;
BEGIN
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

-- 12.10 F-04 + Axis 6: Hardened courier_update_status (State Machine + POD)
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
  v_sess  RECORD;
  v_order RECORD;
BEGIN
  SELECT * INTO v_sess FROM public.courier_sessions
  WHERE token = p_token AND expires_at > now();
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'جلسة المندوب غير صالحة');
  END IF;

  SELECT * INTO v_order FROM public.orders
  WHERE id = p_order_id AND courier_id = v_sess.courier_id FOR UPDATE;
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

  UPDATE public.orders
  SET
    status = p_action,
    picked_up_at = CASE WHEN p_action = 'out_for_delivery' THEN COALESCE(picked_up_at, now()) ELSE picked_up_at END,
    delivered_at = CASE WHEN p_action = 'delivered' THEN now() ELSE delivered_at END,
    completed_at = CASE WHEN p_action = 'delivered' THEN now() ELSE completed_at END,
    payment_status = CASE WHEN p_action = 'delivered' AND payment_status = 'cod_pending' THEN 'cod_collected' ELSE payment_status END,
    delivery_fail_reason = CASE WHEN p_action = 'delivery_failed' THEN COALESCE(p_fail_reason, 'تعذّر التسليم') ELSE delivery_fail_reason END,
    pod_note = CASE WHEN p_action = 'delivered' AND p_fail_reason IS NOT NULL THEN p_fail_reason ELSE pod_note END,
    updated_at = now()
  WHERE id = p_order_id;

  UPDATE public.delivery_assignments
  SET
    status = p_action,
    picked_up_at = CASE WHEN p_action = 'out_for_delivery' THEN COALESCE(picked_up_at, now()) ELSE picked_up_at END,
    delivered_at = CASE WHEN p_action = 'delivered' THEN now() ELSE delivered_at END,
    cod_collected = CASE WHEN p_action = 'delivered' THEN cod_expected ELSE cod_collected END,
    failed_reason = CASE WHEN p_action = 'delivery_failed' THEN p_fail_reason ELSE failed_reason END
  WHERE order_id = p_order_id AND courier_id = v_sess.courier_id AND status IN ('assigned', 'out_for_delivery');

  INSERT INTO public.order_status_events (restaurant_id, order_id, from_status, to_status, actor_role)
  VALUES (v_order.restaurant_id, p_order_id, v_order.status, p_action, 'courier');

  RETURN jsonb_build_object('ok', true, 'order_id', p_order_id, 'status', p_action);
END;
$$;

-- 12.11 F-05: Atomic settle_courier_cod (Eliminates TOCTOU Race)
CREATE OR REPLACE FUNCTION public.settle_courier_cod(
  p_restaurant_id UUID,
  p_courier_id    UUID,
  p_notes         TEXT DEFAULT ''
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_count  INTEGER := 0;
  v_amount NUMERIC(10,2) := 0;
  v_id     UUID;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager','cashier']) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'غير مصرّح بتصفية العهدة');
  END IF;

  WITH locked AS (
    SELECT id FROM public.orders
    WHERE restaurant_id = p_restaurant_id
      AND courier_id = p_courier_id
      AND payment_status = 'cod_collected'
    FOR UPDATE SKIP LOCKED
  ),
  settled AS (
    UPDATE public.orders o
    SET payment_status = 'paid', updated_at = now()
    FROM locked l
    WHERE o.id = l.id
    RETURNING o.total_amount
  )
  SELECT COUNT(*)::int, COALESCE(SUM(total_amount), 0)
  INTO v_count, v_amount
  FROM settled;

  IF v_count = 0 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'لا توجد مبالغ نقدية معلّقة لهذا المندوب');
  END IF;

  INSERT INTO public.courier_settlements (restaurant_id, courier_id, settled_by, orders_count, total_cod_amount, notes)
  VALUES (p_restaurant_id, p_courier_id, (select auth.uid()), v_count, v_amount, COALESCE(p_notes, ''))
  RETURNING id INTO v_id;

  RETURN jsonb_build_object('ok', true, 'settlement_id', v_id, 'orders_count', v_count, 'total_cod_amount', v_amount);
END;
$$;

-- 12.12 F-07: Hardened track_order (Redacts PII & Courier Phone on Sequential display_number Lookup)
CREATE OR REPLACE FUNCTION public.track_order(
  p_restaurant_slug TEXT,
  p_tracking_code   TEXT DEFAULT NULL,
  p_display_number  INTEGER DEFAULT NULL
)
RETURNS TABLE(
  order_id           UUID,
  display_number     INTEGER,
  tracking_code      TEXT,
  order_type         TEXT,
  table_label        TEXT,
  status             TEXT,
  estimated_minutes  SMALLINT,
  delivery_zone_name TEXT,
  delivery_fee       NUMERIC,
  total_amount       NUMERIC,
  courier_name       TEXT,
  courier_phone      TEXT,
  created_at         TIMESTAMPTZ,
  accepted_at        TIMESTAMPTZ,
  preparing_at       TIMESTAMPTZ,
  ready_at           TIMESTAMPTZ,
  assigned_at        TIMESTAMPTZ,
  picked_up_at       TIMESTAMPTZ,
  delivered_at       TIMESTAMPTZ
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT
    o.id,
    o.display_number,
    CASE WHEN p_tracking_code IS NOT NULL THEN o.tracking_code ELSE NULL END AS tracking_code,
    o.order_type,
    o.table_label,
    o.status,
    o.estimated_minutes,
    CASE WHEN p_tracking_code IS NOT NULL THEN o.delivery_zone_name ELSE NULL END AS delivery_zone_name,
    CASE WHEN p_tracking_code IS NOT NULL THEN o.delivery_fee ELSE NULL END AS delivery_fee,
    CASE WHEN p_tracking_code IS NOT NULL THEN o.total_amount ELSE NULL END AS total_amount,
    CASE WHEN p_tracking_code IS NOT NULL THEN c.full_name ELSE NULL END AS courier_name,
    CASE WHEN p_tracking_code IS NOT NULL AND o.status IN ('assigned','out_for_delivery') THEN c.phone ELSE NULL END AS courier_phone,
    o.created_at, o.accepted_at, o.preparing_at, o.ready_at, o.assigned_at, o.picked_up_at, o.delivered_at
  FROM public.orders o
  JOIN public.restaurants r ON r.id = o.restaurant_id
  LEFT JOIN public.couriers c ON c.id = o.courier_id
  WHERE r.slug = lower(trim(p_restaurant_slug))
    AND (
      (p_tracking_code IS NOT NULL AND o.tracking_code = upper(trim(p_tracking_code)))
      OR (
        p_tracking_code IS NULL
        AND p_display_number IS NOT NULL
        AND o.service_date = (now() AT TIME ZONE r.timezone)::date
        AND o.display_number = p_display_number
        AND o.is_active = true
      )
    )
  ORDER BY o.created_at DESC
  LIMIT 1;
$$;

-- 12.13 Axis 6: Server-Side Courier Creation RPC (Bcrypt Hashed PIN, Never Exposes Plaintext PIN)
CREATE OR REPLACE FUNCTION public.create_courier(
  p_restaurant_id UUID,
  p_full_name     TEXT,
  p_phone         TEXT,
  p_pin           TEXT,
  p_vehicle_type  TEXT DEFAULT 'bike'
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_id UUID;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager','cashier']) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'غير مصرّح بإضافة مندوب');
  END IF;
  IF length(trim(COALESCE(p_pin, ''))) < 4 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'الرمز السري (PIN) يجب أن لا يقل عن 4 أرقام');
  END IF;

  INSERT INTO public.couriers (restaurant_id, full_name, phone, vehicle_type, pin_hash)
  VALUES (
    p_restaurant_id,
    trim(p_full_name),
    trim(p_phone),
    CASE WHEN p_vehicle_type IN ('bike','car','van') THEN p_vehicle_type ELSE 'bike' END,
    crypt(trim(p_pin), gen_salt('bf'))
  )
  RETURNING id INTO v_id;

  RETURN jsonb_build_object('ok', true, 'id', v_id, 'full_name', trim(p_full_name), 'phone', trim(p_phone));
EXCEPTION WHEN unique_violation THEN
  RETURN jsonb_build_object('ok', false, 'error', 'رقم الهاتف مسجّل مسبقاً لمندوب آخر');
END;
$$;
REVOKE ALL ON FUNCTION public.create_courier(UUID, TEXT, TEXT, TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.create_courier(UUID, TEXT, TEXT, TEXT, TEXT) TO authenticated;

-- 12.14 Axis 6: Atomic Order Return / Refund RPC
CREATE OR REPLACE FUNCTION public.process_order_return(
  p_order_id      UUID,
  p_return_amount NUMERIC,
  p_reason        TEXT DEFAULT ''
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_order RECORD;
  v_amt   NUMERIC(10,2) := ROUND(COALESCE(p_return_amount, 0), 2);
BEGIN
  SELECT * INTO v_order FROM public.orders WHERE id = p_order_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'الطلب غير موجود');
  END IF;
  IF NOT public.has_restaurant_role(v_order.restaurant_id, ARRAY['owner','manager','cashier']) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'غير مصرّح بتسجيل مرتجع');
  END IF;
  IF v_amt <= 0 OR (v_order.returned_amount + v_amt) > v_order.total_amount THEN
    RETURN jsonb_build_object('ok', false, 'error', 'مبلغ المرتجع يتجاوز إجمالي الطلب المتاح');
  END IF;

  UPDATE public.orders
  SET returned_amount = ROUND(returned_amount + v_amt, 2),
      updated_at = now()
  WHERE id = p_order_id;

  INSERT INTO public.order_status_events (restaurant_id, order_id, from_status, to_status, actor_role)
  VALUES (v_order.restaurant_id, p_order_id, v_order.status, 'return:' || v_amt::text, 'cashier');

  RETURN jsonb_build_object('ok', true, 'order_id', p_order_id, 'returned_amount', ROUND(v_order.returned_amount + v_amt, 2));
END;
$$;
REVOKE ALL ON FUNCTION public.process_order_return(UUID, NUMERIC, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.process_order_return(UUID, NUMERIC, TEXT) TO authenticated;

-- 12.15 Axis 6: Upgrade get_executive_analytics to include OpEx, Returns & True Net Profit
CREATE OR REPLACE FUNCTION public.get_executive_analytics(
  p_restaurant_id UUID,
  p_days          INT DEFAULT 30
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_days       INT := GREATEST(1, LEAST(COALESCE(p_days, 30), 3650));
  v_tz         TEXT;
  v_today      DATE;
  v_since      DATE;
  v_live       RECORD;
  v_arch       RECORD;
  v_live_cogs  NUMERIC(12,2) := 0;
  v_waste      NUMERIC(12,2) := 0;
  v_opex       NUMERIC(12,2) := 0;
  v_by_type    JSONB := '{}'::jsonb;
  v_gross      NUMERIC(12,2) := 0;
  v_deliv      NUMERIC(12,2) := 0;
  v_returns    NUMERIC(12,2) := 0;
  v_cogs       NUMERIC(12,2) := 0;
  v_net_sales  NUMERIC(12,2) := 0;
  v_net_profit NUMERIC(12,2) := 0;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager','cashier']) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'غير مصرّح بعرض التقارير التنفيذية');
  END IF;

  SELECT COALESCE(r.timezone, 'Africa/Tripoli') INTO v_tz FROM public.restaurants r WHERE r.id = p_restaurant_id;
  v_today := (now() AT TIME ZONE COALESCE(v_tz, 'Africa/Tripoli'))::date;
  v_since := (v_today - (v_days - 1));

  SELECT
    COUNT(*) FILTER (WHERE status NOT IN ('cancelled','delivery_failed')) AS total_orders,
    COUNT(*) FILTER (WHERE status IN ('cancelled','delivery_failed'))     AS cancelled_orders,
    COALESCE(SUM(total_amount) FILTER (WHERE status NOT IN ('cancelled','delivery_failed')), 0) AS gross_revenue,
    COALESCE(SUM(returned_amount) FILTER (WHERE status NOT IN ('cancelled','delivery_failed')), 0) AS returned_total,
    COALESCE(SUM(delivery_fee) FILTER (WHERE status NOT IN ('cancelled','delivery_failed') AND order_type = 'store_delivery'), 0) AS delivery_fees,
    COALESCE(SUM(total_amount) FILTER (
      WHERE status NOT IN ('cancelled','delivery_failed')
        AND order_type = 'store_delivery'
        AND NOT (COALESCE(payment_method,'') ~* '(wallet|lypay|sadad|edfali|tadawul|محفظة|سداد|تداول|ادفع|card|bank|transfer|visa|master|بطاقة|تحويل|بنك|مصرف)')
        AND (COALESCE(payment_method,'') = '' OR COALESCE(payment_method,'') ~* '(cash|cod|cash_on_delivery|كاش|نقد|استلام)')
    ), 0) AS cod_custody
  INTO v_live
  FROM public.orders
  WHERE restaurant_id = p_restaurant_id AND service_date >= v_since;

  SELECT COALESCE(ROUND(SUM(oi.unit_cost_snapshot * oi.quantity), 2), 0)
  INTO v_live_cogs
  FROM public.order_items oi
  JOIN public.orders o ON o.id = oi.order_id
  WHERE o.restaurant_id = p_restaurant_id AND o.service_date >= v_since AND o.status NOT IN ('cancelled', 'delivery_failed');

  SELECT
    COALESCE(SUM(total_orders), 0)     AS total_orders,
    COALESCE(SUM(cancelled_orders), 0) AS cancelled_orders,
    COALESCE(SUM(gross_revenue), 0)    AS gross_revenue,
    COALESCE(SUM(delivery_fees), 0)    AS delivery_fees,
    COALESCE(SUM(cod_custody), 0)      AS cod_custody,
    COALESCE(SUM(total_cogs), 0)       AS total_cogs
  INTO v_arch
  FROM public.daily_sales_summary
  WHERE restaurant_id = p_restaurant_id AND summary_date >= v_since;

  SELECT COALESCE(ROUND(SUM(loss_amount), 2), 0) INTO v_waste
  FROM public.waste_logs WHERE restaurant_id = p_restaurant_id AND service_date >= v_since;

  SELECT COALESCE(ROUND(SUM(amount), 2), 0) INTO v_opex
  FROM public.operating_expenses WHERE restaurant_id = p_restaurant_id AND expense_date >= v_since;

  v_gross     := ROUND(COALESCE(v_live.gross_revenue, 0) + COALESCE(v_arch.gross_revenue, 0), 2);
  v_deliv     := ROUND(COALESCE(v_live.delivery_fees, 0) + COALESCE(v_arch.delivery_fees, 0), 2);
  v_returns   := ROUND(COALESCE(v_live.returned_total, 0), 2);
  v_cogs      := ROUND(COALESCE(v_live_cogs, 0) + COALESCE(v_arch.total_cogs, 0), 2);
  v_net_sales := GREATEST(0, ROUND(v_gross - v_deliv - v_returns, 2));
  v_net_profit := ROUND(v_net_sales - v_cogs - v_waste - v_opex, 2);

  RETURN jsonb_build_object(
    'ok', true,
    'days', v_days,
    'since_date', v_since,
    'total_orders', COALESCE(v_live.total_orders, 0) + COALESCE(v_arch.total_orders, 0),
    'cancelled_orders', COALESCE(v_live.cancelled_orders, 0) + COALESCE(v_arch.cancelled_orders, 0),
    'total_revenue', v_gross,
    'gross_revenue', v_gross,
    'delivery_revenue', v_deliv,
    'delivery_fees', v_deliv,
    'returned_total', v_returns,
    'net_sales', v_net_sales,
    'cod_custody', ROUND(COALESCE(v_live.cod_custody, 0) + COALESCE(v_arch.cod_custody, 0), 2),
    'total_cogs', v_cogs,
    'waste_loss', v_waste,
    'operating_expenses', v_opex,
    'net_profit', v_net_profit,
    'avg_invoice', CASE
      WHEN (COALESCE(v_live.total_orders, 0) + COALESCE(v_arch.total_orders, 0)) > 0
        THEN ROUND(v_gross / (COALESCE(v_live.total_orders, 0) + COALESCE(v_arch.total_orders, 0)), 2)
      ELSE 0
    END,
    'by_type', v_by_type
  );
END;
$$;


-- ============================================================================
-- 13. TASK 2.2 — REAL E-COMMERCE STORE TABLES, RLS & ATOMIC SKU RPCs
--     Tables: products, product_variants, shipments, returns
--     RPCs:   create_store_order, process_store_return, update_shipment_status
-- ============================================================================

-- 13.1 Products Catalog
CREATE TABLE IF NOT EXISTS public.products (
  id               UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id    UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  category_id      UUID REFERENCES public.categories(id) ON DELETE SET NULL,
  name             TEXT NOT NULL,
  slug             TEXT,
  description      TEXT NOT NULL DEFAULT '',
  images           JSONB NOT NULL DEFAULT '[]'::jsonb,
  size_guide       JSONB NOT NULL DEFAULT '{}'::jsonb,
  base_price       NUMERIC(10,2) NOT NULL DEFAULT 0 CHECK (base_price >= 0),
  compare_at_price NUMERIC(10,2) CHECK (compare_at_price IS NULL OR compare_at_price >= 0),
  is_active        BOOLEAN NOT NULL DEFAULT true,
  sort_order       SMALLINT NOT NULL DEFAULT 0,
  created_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at       TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS idx_products_rest_slug
  ON public.products (restaurant_id, slug)
  WHERE slug IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_products_rest_active_sort
  ON public.products (restaurant_id, category_id, sort_order, created_at DESC)
  WHERE is_active = true;

CREATE INDEX IF NOT EXISTS idx_products_category_id
  ON public.products (category_id)
  WHERE category_id IS NOT NULL;

-- 13.2 Product Variants (SKU-level pricing, cost & atomic stock)
CREATE TABLE IF NOT EXISTS public.product_variants (
  id            UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  product_id    UUID NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  restaurant_id UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  sku           TEXT NOT NULL,
  size          TEXT NOT NULL DEFAULT '',
  color         TEXT NOT NULL DEFAULT '',
  color_hex     TEXT NOT NULL DEFAULT '',
  price         NUMERIC(10,2) NOT NULL CHECK (price >= 0),
  cost_price    NUMERIC(10,2) NOT NULL DEFAULT 0 CHECK (cost_price >= 0),
  stock_qty     INTEGER NOT NULL DEFAULT 0 CHECK (stock_qty >= 0),
  is_active     BOOLEAN NOT NULL DEFAULT true,
  sort_order    SMALLINT NOT NULL DEFAULT 0,
  created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (restaurant_id, sku)
);

CREATE INDEX IF NOT EXISTS idx_product_variants_product_id
  ON public.product_variants (product_id, sort_order);

CREATE INDEX IF NOT EXISTS idx_product_variants_rest_active
  ON public.product_variants (restaurant_id, product_id)
  WHERE is_active = true;

-- 13.3 Link order_items to product_variants (for store orders)
ALTER TABLE public.order_items
  ADD COLUMN IF NOT EXISTS variant_id UUID REFERENCES public.product_variants(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS sku TEXT,
  ADD COLUMN IF NOT EXISTS variant_label TEXT,
  ADD COLUMN IF NOT EXISTS unit_cost_snapshot NUMERIC(10,2) NOT NULL DEFAULT 0 CHECK (unit_cost_snapshot >= 0);

CREATE INDEX IF NOT EXISTS idx_order_items_variant_id
  ON public.order_items (variant_id)
  WHERE variant_id IS NOT NULL;

-- 13.4 Shipments (packing, dispatch, courier & COD tracking)
CREATE TABLE IF NOT EXISTS public.shipments (
  id               UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id    UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  order_id         UUID NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  courier_id       UUID REFERENCES public.couriers(id) ON DELETE SET NULL,
  status           TEXT NOT NULL DEFAULT 'pending'
                   CHECK (status IN ('pending', 'packed', 'shipped', 'out_for_delivery', 'delivered', 'failed', 'returned', 'cancelled')),
  tracking_code    TEXT NOT NULL,
  shipping_fee     NUMERIC(10,2) NOT NULL DEFAULT 0 CHECK (shipping_fee >= 0),
  cod_amount       NUMERIC(10,2) NOT NULL DEFAULT 0 CHECK (cod_amount >= 0),
  delivery_address TEXT,
  gps_url          TEXT,
  pod_note         TEXT,
  pod_photo_url    TEXT,
  shipped_at       TIMESTAMPTZ,
  delivered_at     TIMESTAMPTZ,
  created_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (restaurant_id, tracking_code)
);

CREATE INDEX IF NOT EXISTS idx_shipments_order_id
  ON public.shipments (order_id);

CREATE INDEX IF NOT EXISTS idx_shipments_rest_status
  ON public.shipments (restaurant_id, status, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_shipments_courier_active
  ON public.shipments (courier_id, status)
  WHERE courier_id IS NOT NULL;

-- 13.5 Returns (partial/full returns with optional atomic restock)
CREATE TABLE IF NOT EXISTS public.returns (
  id            UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  order_id      UUID NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  status        TEXT NOT NULL DEFAULT 'requested'
                CHECK (status IN ('requested', 'approved', 'completed', 'rejected')),
  reason        TEXT NOT NULL DEFAULT '',
  refund_amount NUMERIC(10,2) NOT NULL DEFAULT 0 CHECK (refund_amount >= 0),
  restocked     BOOLEAN NOT NULL DEFAULT false,
  items         JSONB NOT NULL DEFAULT '[]'::jsonb,
  processed_by  UUID,
  created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_returns_order_id
  ON public.returns (order_id);

CREATE INDEX IF NOT EXISTS idx_returns_rest_status
  ON public.returns (restaurant_id, status, created_at DESC);

-- 13.6 Row-Level Security & Column-Level Security for Store Tables
ALTER TABLE public.products         ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.product_variants ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.shipments        ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.returns          ENABLE ROW LEVEL SECURITY;

-- Ensure anon/authenticated can evaluate public_read_active_restaurants RLS
GRANT SELECT ON public.restaurants TO anon, authenticated;

-- Products: public read active products of active stores only; staff manage
GRANT SELECT ON public.products TO anon, authenticated;
GRANT INSERT, UPDATE, DELETE ON public.products TO authenticated;

DROP POLICY IF EXISTS public_read_active_products ON public.products;
CREATE POLICY public_read_active_products ON public.products
  FOR SELECT TO anon, authenticated
  USING (
    is_active = true
    AND EXISTS (
      SELECT 1 FROM public.restaurants r
      WHERE r.id = products.restaurant_id AND r.is_active = true
    )
  );

DROP POLICY IF EXISTS staff_manage_products ON public.products;
CREATE POLICY staff_manage_products ON public.products
  FOR ALL TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager', 'cashier']))
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

-- Product Variants: public read active variants of active products ONLY, hiding cost_price from anon
REVOKE ALL ON public.product_variants FROM anon;
GRANT SELECT (
  id, product_id, restaurant_id, sku, size, color, color_hex,
  price, stock_qty, is_active, sort_order, created_at, updated_at
) ON public.product_variants TO anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.product_variants TO authenticated;

DROP POLICY IF EXISTS public_read_active_variants ON public.product_variants;
CREATE POLICY public_read_active_variants ON public.product_variants
  FOR SELECT TO anon, authenticated
  USING (
    is_active = true
    AND EXISTS (
      SELECT 1
      FROM public.products p
      JOIN public.restaurants r ON r.id = p.restaurant_id
      WHERE p.id = product_variants.product_id
        AND p.restaurant_id = product_variants.restaurant_id
        AND p.is_active = true
        AND r.is_active = true
    )
  );

DROP POLICY IF EXISTS staff_manage_variants ON public.product_variants;
CREATE POLICY staff_manage_variants ON public.product_variants
  FOR ALL TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager', 'cashier']))
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

-- Shipments: strictly staff-only (no direct anon table access)
REVOKE ALL ON public.shipments FROM anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.shipments TO authenticated;

DROP POLICY IF EXISTS staff_manage_shipments ON public.shipments;
CREATE POLICY staff_manage_shipments ON public.shipments
  FOR ALL TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager', 'cashier']))
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager', 'cashier']));

-- Returns: strictly staff-only (no direct anon table access)
REVOKE ALL ON public.returns FROM anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.returns TO authenticated;

DROP POLICY IF EXISTS staff_manage_returns ON public.returns;
CREATE POLICY staff_manage_returns ON public.returns
  FOR ALL TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager', 'cashier']))
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

-- 13.7 Atomic Store Order RPC (SKU-level stock deduction, deadlock-safe, idempotent)
CREATE OR REPLACE FUNCTION public.create_store_order(
  p_restaurant_id UUID,
  p_payload       JSONB
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_tz              TEXT;
  v_today           DATE;
  v_num             INTEGER;
  v_cycle           SMALLINT;
  v_tracking_code   TEXT;
  v_idem_key        TEXT := NULLIF(trim(COALESCE(p_payload->>'idempotency_key', '')), '');
  v_existing        RECORD;
  v_items           JSONB := COALESCE(p_payload->'items', '[]'::jsonb);
  v_pay_method      TEXT := COALESCE(NULLIF(trim(p_payload->>'payment_method'), ''), 'cod');
  v_pay_status      TEXT := 'cod_pending';
  v_zone_id         UUID := CASE
    WHEN COALESCE(p_payload->>'delivery_zone_id', '') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
      THEN (p_payload->>'delivery_zone_id')::uuid
    ELSE NULL
  END;
  v_zone_name       TEXT := NULLIF(p_payload->>'delivery_zone_name', '');
  v_delivery_fee    NUMERIC(10,2) := 0;
  v_eta_mins        SMALLINT := NULL;
  v_quote           JSONB;
  v_promo_code      TEXT := NULLIF(upper(trim(COALESCE(p_payload->>'promo_code', ''))), '');
  v_promo_res       JSONB;
  v_discount        NUMERIC(10,2) := 0;
  v_subtotal        NUMERIC(10,2) := 0;
  v_final_total     NUMERIC(10,2) := 0;
  v_order_id        UUID;
  v_shipment_id     UUID;
  v_line            RECORD;
  v_variant         RECORD;
  v_variant_label   TEXT;
  v_items_snapshot  JSONB := '[]'::jsonb;
  v_phone_clean     TEXT := regexp_replace(COALESCE(p_payload->>'customer_phone', ''), '[^0-9]', '', 'g');
  v_address         TEXT := NULLIF(trim(COALESCE(p_payload->>'delivery_address', '')), '');
  v_gps_url         TEXT := NULLIF(trim(COALESCE(p_payload->>'gps_url', '')), '');
  v_gift_info       JSONB := CASE WHEN jsonb_typeof(p_payload->'gift_info') = 'object' THEN p_payload->'gift_info' ELSE NULL END;
BEGIN
  -- Task 3.2: Input validation & DB-level rate limiting
  IF p_payload IS NULL OR jsonb_typeof(p_payload) <> 'object' THEN
    RETURN jsonb_build_object('ok', false, 'error', 'بيانات الطلب غير صالحة');
  END IF;
  IF char_length(COALESCE(p_payload->>'customer_name', '')) > 120
     OR char_length(COALESCE(p_payload->>'customer_phone', '')) > 30
     OR char_length(COALESCE(p_payload->>'delivery_address', '')) > 300
     OR char_length(COALESCE(p_payload->>'notes', '')) > 500 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'أحد حقول الطلب يتجاوز الطول المسموح');
  END IF;
  IF jsonb_typeof(v_items) = 'array' AND jsonb_array_length(v_items) > 50 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'الحد الأقصى 50 صنفاً في الطلب الواحد');
  END IF;
  IF NOT public.enforce_rpc_rate_limit('create_store_order:' || p_restaurant_id::text, 25, 60) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'تم تجاوز الحد المسموح للطلبات — حاول بعد دقيقة');
  END IF;

  -- Verify active store
  SELECT timezone INTO v_tz
  FROM public.restaurants
  WHERE id = p_restaurant_id AND is_active = true;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'STORE_NOT_FOUND: المتجر غير موجود أو غير نشط';
  END IF;

  -- Idempotency replay guard (never double-deducts SKU stock)
  IF v_idem_key IS NOT NULL THEN
    SELECT o.id, o.display_number, o.cycle_number, o.tracking_code,
           o.subtotal_amount, o.delivery_fee, o.discount_amount, o.total_amount,
           s.id AS shipment_id
    INTO v_existing
    FROM public.orders o
    LEFT JOIN public.shipments s ON s.order_id = o.id
    WHERE o.restaurant_id = p_restaurant_id AND o.idempotency_key = v_idem_key
    LIMIT 1;

    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'id', v_existing.id,
        'shipment_id', v_existing.shipment_id,
        'display_number', v_existing.display_number,
        'cycle_number', v_existing.cycle_number,
        'tracking_code', v_existing.tracking_code,
        'subtotal_amount', v_existing.subtotal_amount,
        'delivery_fee', v_existing.delivery_fee,
        'discount_amount', v_existing.discount_amount,
        'total_amount', v_existing.total_amount
      );
    END IF;
  END IF;

  IF jsonb_typeof(v_items) <> 'array' OR jsonb_array_length(v_items) = 0 THEN
    RAISE EXCEPTION 'EMPTY_CART: السلة فارغة — أضف منتجاً واحداً على الأقل';
  END IF;

  IF v_pay_method IN ('wallet', 'card', 'bank_transfer', 'paid') THEN
    v_pay_status := 'unpaid';
  ELSE
    v_pay_status := 'cod_pending';
  END IF;

  v_today := (now() AT TIME ZONE COALESCE(v_tz, 'Africa/Tripoli'))::date;
  SELECT n.display_number, n.cycle_number INTO v_num, v_cycle
  FROM public.next_queue_number(p_restaurant_id, v_today) n;

  v_tracking_code := 'ST-' || to_char(v_today, 'MMDD') || '-' || lpad(v_num::text, 3, '0') || '-' || upper(encode(gen_random_bytes(6), 'hex'));

  INSERT INTO public.orders (
    restaurant_id, service_date, display_number, cycle_number, tracking_code, idempotency_key,
    order_type, source_channel, customer_name, customer_phone, general_notes,
    delivery_zone_id, delivery_zone_name, delivery_address, gps_url,
    delivery_fee, payment_method, payment_status, status,
    subtotal_amount, total_amount, gift_info, items_json
  )
  VALUES (
    p_restaurant_id, v_today, v_num, v_cycle, v_tracking_code, v_idem_key,
    'store_delivery', 'storefront',
    NULLIF(trim(COALESCE(p_payload->>'customer_name', '')), ''),
    NULLIF(trim(COALESCE(p_payload->>'customer_phone', '')), ''),
    COALESCE(p_payload->>'general_notes', ''),
    v_zone_id, v_zone_name, v_address, v_gps_url,
    0, v_pay_method, v_pay_status, 'pending',
    0, 0, v_gift_info, '[]'::jsonb
  )
  RETURNING id INTO v_order_id;

  -- Resolve, aggregate duplicate SKUs, and lock in deterministic variant_id order (prevents deadlocks)
  FOR v_line IN
    WITH raw_items AS (
      SELECT
        CASE
          WHEN COALESCE(el->>'variant_id', '') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
            THEN (el->>'variant_id')::uuid
          ELSE (
            SELECT pv2.id
            FROM public.product_variants pv2
            WHERE pv2.restaurant_id = p_restaurant_id
              AND upper(pv2.sku) = upper(trim(COALESCE(el->>'sku', '')))
            LIMIT 1
          )
        END AS resolved_variant_id,
        COALESCE(el->>'sku', el->>'variant_id', 'unknown') AS raw_ref,
        GREATEST(1, LEAST(COALESCE((el->>'qty')::integer, (el->>'quantity')::integer, 1), 99)) AS qty,
        COALESCE(el->>'item_note', el->>'itemNote', '') AS item_note
      FROM jsonb_array_elements(v_items) AS el
    )
    SELECT
      resolved_variant_id,
      min(raw_ref) AS raw_ref,
      SUM(qty)::integer AS total_qty,
      string_agg(NULLIF(item_note, ''), ' | ') AS merged_note
    FROM raw_items
    GROUP BY resolved_variant_id
    ORDER BY resolved_variant_id NULLS FIRST
  LOOP
    IF v_line.resolved_variant_id IS NULL THEN
      RAISE EXCEPTION 'VARIANT_NOT_FOUND: المتغير (%) غير موجود في المتجر', v_line.raw_ref;
    END IF;

    -- Atomic conditional stock deduction
    UPDATE public.product_variants pv
    SET stock_qty  = pv.stock_qty - v_line.total_qty,
        updated_at = now()
    FROM public.products p
    LEFT JOIN public.categories c ON c.id = p.category_id
    WHERE pv.id = v_line.resolved_variant_id
      AND pv.product_id = p.id
      AND pv.restaurant_id = p_restaurant_id
      AND pv.is_active = true
      AND p.is_active = true
      AND pv.stock_qty >= v_line.total_qty
    RETURNING
      pv.id, pv.sku, pv.size, pv.color, pv.price, pv.cost_price, pv.stock_qty,
      p.name AS product_name, COALESCE(c.name, '') AS category_name
    INTO v_variant;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'INSUFFICIENT_STOCK: الكمية المطلوبة غير متوفرة أو المتغير غير نشط (%)' , v_line.raw_ref;
    END IF;

    v_variant_label := trim(both ' / ' from concat_ws(' / ', NULLIF(v_variant.size, ''), NULLIF(v_variant.color, '')));
    v_subtotal := v_subtotal + (v_variant.price * v_line.total_qty);

    INSERT INTO public.order_items (
      restaurant_id, order_id, dish_id, variant_id, sku, variant_label,
      dish_name, category_name, unit_price, unit_cost_snapshot, addons_total, quantity, item_note
    )
    VALUES (
      p_restaurant_id, v_order_id, NULL, v_variant.id, v_variant.sku, v_variant_label,
      CASE WHEN v_variant_label <> '' THEN v_variant.product_name || ' (' || v_variant_label || ')' ELSE v_variant.product_name END,
      v_variant.category_name, v_variant.price, v_variant.cost_price, 0, v_line.total_qty,
      COALESCE(v_line.merged_note, '')
    );

    v_items_snapshot := v_items_snapshot || jsonb_build_array(jsonb_build_object(
      'variant_id', v_variant.id,
      'sku', v_variant.sku,
      'name', v_variant.product_name,
      'size', v_variant.size,
      'color', v_variant.color,
      'unit_price', v_variant.price,
      'qty', v_line.total_qty
    ));
  END LOOP;

  v_subtotal := ROUND(v_subtotal, 2);

  -- Server-side shipping fee calculation from delivery_zones
  IF v_zone_id IS NOT NULL THEN
    v_quote := public.get_delivery_quote(p_restaurant_id, v_zone_id, v_subtotal);
    IF COALESCE((v_quote->>'ok')::boolean, false) THEN
      IF NOT COALESCE((v_quote->>'meets_min')::boolean, true) THEN
        RAISE EXCEPTION 'MIN_ORDER_NOT_MET: قيمة الطلب أقل من الحد الأدنى لمنطقة الشحن';
      END IF;
      v_delivery_fee := COALESCE((v_quote->>'fee')::numeric, 0);
      v_zone_name := COALESCE(v_quote->>'zone_name', v_zone_name);
      v_eta_mins := (v_quote->>'eta_mins')::smallint;
    END IF;
  END IF;

  -- Server-side promo validation & atomic usage increment
  IF v_promo_code IS NOT NULL THEN
    v_promo_res := public.validate_promo_code(p_restaurant_id, v_promo_code, v_subtotal);
    IF COALESCE((v_promo_res->>'valid')::boolean, false) THEN
      UPDATE public.promo_codes
      SET used_count = used_count + 1
      WHERE id = (v_promo_res->>'id')::uuid
        AND (max_uses IS NULL OR used_count < max_uses);
      IF FOUND THEN
        v_discount := COALESCE((v_promo_res->>'discount_amount')::numeric, 0);
        IF COALESCE((v_promo_res->>'free_delivery')::boolean, false) THEN
          v_delivery_fee := 0;
        END IF;
      ELSE
        v_promo_code := NULL;
      END IF;
    ELSE
      v_promo_code := NULL;
    END IF;
  END IF;

  v_final_total := GREATEST(0, ROUND(v_subtotal + v_delivery_fee - v_discount, 2));

  UPDATE public.orders
  SET subtotal_amount    = v_subtotal,
      delivery_fee       = v_delivery_fee,
      delivery_zone_name = v_zone_name,
      estimated_minutes  = v_eta_mins,
      promo_code         = v_promo_code,
      discount_amount    = v_discount,
      total_amount       = v_final_total,
      items_json         = v_items_snapshot,
      updated_at         = now()
  WHERE id = v_order_id;

  -- Create shipment record automatically
  INSERT INTO public.shipments (
    restaurant_id, order_id, status, tracking_code, shipping_fee, cod_amount, delivery_address, gps_url
  )
  VALUES (
    p_restaurant_id, v_order_id, 'pending', v_tracking_code, v_delivery_fee,
    CASE WHEN v_pay_status = 'cod_pending' THEN v_final_total ELSE 0 END,
    v_address, v_gps_url
  )
  RETURNING id INTO v_shipment_id;

  -- Earn loyalty point if valid phone
  IF length(v_phone_clean) >= 6 THEN
    INSERT INTO public.loyalty_ledger (restaurant_id, customer_phone, order_id, points_delta, reason)
    VALUES (p_restaurant_id, v_phone_clean, v_order_id, 1, 'store_order_earn');
  END IF;

  INSERT INTO public.order_status_events (restaurant_id, order_id, from_status, to_status, actor_role)
  VALUES (p_restaurant_id, v_order_id, NULL, 'pending', 'customer');

  RETURN jsonb_build_object(
    'ok', true,
    'id', v_order_id,
    'shipment_id', v_shipment_id,
    'display_number', v_num,
    'cycle_number', v_cycle,
    'tracking_code', v_tracking_code,
    'subtotal_amount', v_subtotal,
    'delivery_fee', v_delivery_fee,
    'discount_amount', v_discount,
    'total_amount', v_final_total
  );
END;
$$;

REVOKE ALL ON FUNCTION public.create_store_order(UUID, JSONB) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.create_store_order(UUID, JSONB) TO anon, authenticated;

-- 13.8 Atomic Store Return & Restock RPC (Owner/Manager only)
CREATE OR REPLACE FUNCTION public.process_store_return(
  p_order_id UUID,
  p_reason   TEXT,
  p_items    JSONB DEFAULT NULL,
  p_restock  BOOLEAN DEFAULT true
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_order              public.orders%ROWTYPE;
  v_return_id          UUID;
  v_line               RECORD;
  v_ordered_qty        INTEGER;
  v_prev_returned_qty  INTEGER;
  v_unit_price         NUMERIC(10,2);
  v_sku                TEXT;
  v_refund_total       NUMERIC(10,2) := 0;
  v_norm_items         JSONB := '[]'::jsonb;
  v_items_count        INTEGER := 0;
  v_effective_items    JSONB;
  v_new_returned_amt   NUMERIC(10,2);
BEGIN
  SELECT * INTO v_order
  FROM public.orders
  WHERE id = p_order_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ORDER_NOT_FOUND: الطلب غير موجود';
  END IF;

  IF NOT public.has_restaurant_role(v_order.restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'UNAUTHORIZED: غير مصرح لك بمعالجة مرتجعات المتجر';
  END IF;

  IF v_order.status = 'cancelled' THEN
    RAISE EXCEPTION 'ORDER_CANCELLED: لا يمكن إرجاع طلب ملغى';
  END IF;

  -- If p_items is omitted/empty, default to returning all variant items on the order
  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
    SELECT COALESCE(jsonb_agg(jsonb_build_object('variant_id', oi.variant_id, 'qty', oi.quantity)), '[]'::jsonb)
    INTO v_effective_items
    FROM public.order_items oi
    WHERE oi.order_id = p_order_id AND oi.variant_id IS NOT NULL;
  ELSE
    v_effective_items := p_items;
  END IF;

  IF jsonb_array_length(v_effective_items) = 0 THEN
    RAISE EXCEPTION 'NO_RETURN_ITEMS: لا توجد عناصر متجر صالحة للإرجاع';
  END IF;

  -- Aggregate & process in deterministic variant_id order (deadlock-safe)
  FOR v_line IN
    WITH raw_ret AS (
      SELECT
        CASE
          WHEN COALESCE(el->>'variant_id', '') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
            THEN (el->>'variant_id')::uuid
          ELSE (
            SELECT oi2.variant_id
            FROM public.order_items oi2
            WHERE oi2.order_id = p_order_id
              AND upper(COALESCE(oi2.sku, '')) = upper(trim(COALESCE(el->>'sku', '')))
            LIMIT 1
          )
        END AS resolved_variant_id,
        COALESCE(el->>'sku', el->>'variant_id', 'unknown') AS raw_ref,
        GREATEST(1, COALESCE((el->>'qty')::integer, (el->>'quantity')::integer, 1)) AS qty
      FROM jsonb_array_elements(v_effective_items) AS el
    )
    SELECT resolved_variant_id, min(raw_ref) AS raw_ref, SUM(qty)::integer AS ret_qty
    FROM raw_ret
    GROUP BY resolved_variant_id
    ORDER BY resolved_variant_id NULLS FIRST
  LOOP
    IF v_line.resolved_variant_id IS NULL THEN
      RAISE EXCEPTION 'RETURN_ITEM_NOT_IN_ORDER: العنصر (%) غير موجود في هذا الطلب', v_line.raw_ref;
    END IF;

    SELECT COALESCE(SUM(oi.quantity), 0)::integer, MAX(oi.unit_price), MAX(oi.sku)
    INTO v_ordered_qty, v_unit_price, v_sku
    FROM public.order_items oi
    WHERE oi.order_id = p_order_id AND oi.variant_id = v_line.resolved_variant_id;

    IF v_ordered_qty <= 0 THEN
      RAISE EXCEPTION 'RETURN_ITEM_NOT_IN_ORDER: المتغير (%) غير موجود في بنود الطلب', v_line.raw_ref;
    END IF;

    SELECT COALESCE(SUM((ri->>'qty')::integer), 0)::integer
    INTO v_prev_returned_qty
    FROM public.returns r,
         LATERAL jsonb_array_elements(r.items) AS ri
    WHERE r.order_id = p_order_id
      AND r.status IN ('approved', 'completed')
      AND (ri->>'variant_id')::uuid = v_line.resolved_variant_id;

    IF (v_prev_returned_qty + v_line.ret_qty) > v_ordered_qty THEN
      RAISE EXCEPTION 'RETURN_QTY_EXCEEDED: كمية الإرجاع تتجاوز الكمية المشتراة للمتغير (%)', COALESCE(v_sku, v_line.raw_ref);
    END IF;

    IF p_restock THEN
      UPDATE public.product_variants
      SET stock_qty  = stock_qty + v_line.ret_qty,
          updated_at = now()
      WHERE id = v_line.resolved_variant_id
        AND restaurant_id = v_order.restaurant_id;
    END IF;

    v_refund_total := v_refund_total + (COALESCE(v_unit_price, 0) * v_line.ret_qty);
    v_items_count := v_items_count + v_line.ret_qty;
    v_norm_items := v_norm_items || jsonb_build_array(jsonb_build_object(
      'variant_id', v_line.resolved_variant_id,
      'sku', v_sku,
      'qty', v_line.ret_qty,
      'unit_price', COALESCE(v_unit_price, 0)
    ));
  END LOOP;

  -- Cap refund to remaining refundable order amount
  v_refund_total := LEAST(
    ROUND(v_refund_total, 2),
    GREATEST(0, ROUND(v_order.total_amount - COALESCE(v_order.returned_amount, 0), 2))
  );
  v_new_returned_amt := ROUND(COALESCE(v_order.returned_amount, 0) + v_refund_total, 2);

  INSERT INTO public.returns (
    restaurant_id, order_id, status, reason, refund_amount, restocked, items, processed_by
  )
  VALUES (
    v_order.restaurant_id, p_order_id, 'completed',
    COALESCE(NULLIF(trim(p_reason), ''), 'مرتجع متجر'),
    v_refund_total, p_restock, v_norm_items, auth.uid()
  )
  RETURNING id INTO v_return_id;

  UPDATE public.orders
  SET returned_amount = v_new_returned_amt,
      updated_at      = now()
  WHERE id = p_order_id;

  IF v_new_returned_amt >= v_order.total_amount THEN
    UPDATE public.shipments
    SET status = 'returned', updated_at = now()
    WHERE order_id = p_order_id AND status <> 'returned';
  END IF;

  INSERT INTO public.order_status_events (restaurant_id, order_id, from_status, to_status, actor_role)
  VALUES (v_order.restaurant_id, p_order_id, v_order.status, v_order.status, 'cashier');

  RETURN jsonb_build_object(
    'ok', true,
    'return_id', v_return_id,
    'order_id', p_order_id,
    'refund_amount', v_refund_total,
    'total_returned_amount', v_new_returned_amt,
    'restocked', p_restock,
    'items_count', v_items_count
  );
END;
$$;

REVOKE ALL ON FUNCTION public.process_store_return(UUID, TEXT, JSONB, BOOLEAN) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.process_store_return(UUID, TEXT, JSONB, BOOLEAN) TO authenticated;

-- 13.9 Shipment Status Update RPC (Owner/Manager/Cashier)
CREATE OR REPLACE FUNCTION public.update_shipment_status(
  p_shipment_id   UUID,
  p_status        TEXT,
  p_courier_id    UUID DEFAULT NULL,
  p_pod_note      TEXT DEFAULT NULL,
  p_pod_photo_url TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ship public.shipments%ROWTYPE;
BEGIN
  SELECT * INTO v_ship FROM public.shipments WHERE id = p_shipment_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'SHIPMENT_NOT_FOUND: الشحنة غير موجودة';
  END IF;

  IF NOT public.has_restaurant_role(v_ship.restaurant_id, ARRAY['owner', 'manager', 'cashier']) THEN
    RAISE EXCEPTION 'UNAUTHORIZED: غير مصرح لك بتحديث حالة الشحنة';
  END IF;

  UPDATE public.shipments
  SET status        = p_status,
      courier_id    = COALESCE(p_courier_id, courier_id),
      pod_note      = COALESCE(p_pod_note, pod_note),
      pod_photo_url = COALESCE(p_pod_photo_url, pod_photo_url),
      shipped_at    = CASE WHEN p_status IN ('shipped', 'out_for_delivery') AND shipped_at IS NULL THEN now() ELSE shipped_at END,
      delivered_at  = CASE WHEN p_status = 'delivered' AND delivered_at IS NULL THEN now() ELSE delivered_at END,
      updated_at    = now()
  WHERE id = p_shipment_id;

  -- Sync core order status & COD collection
  UPDATE public.orders
  SET status         = CASE p_status
                         WHEN 'packed' THEN 'ready'
                         WHEN 'shipped' THEN 'assigned'
                         WHEN 'out_for_delivery' THEN 'out_for_delivery'
                         WHEN 'delivered' THEN 'delivered'
                         WHEN 'failed' THEN 'delivery_failed'
                         WHEN 'cancelled' THEN 'cancelled'
                         ELSE status
                       END,
      courier_id     = COALESCE(p_courier_id, courier_id),
      payment_status = CASE WHEN p_status = 'delivered' AND payment_status = 'cod_pending' THEN 'cod_collected' ELSE payment_status END,
      delivered_at   = CASE WHEN p_status = 'delivered' AND delivered_at IS NULL THEN now() ELSE delivered_at END,
      updated_at     = now()
  WHERE id = v_ship.order_id;

  RETURN jsonb_build_object('ok', true, 'shipment_id', p_shipment_id, 'status', p_status);
END;
$$;

REVOKE ALL ON FUNCTION public.update_shipment_status(UUID, TEXT, UUID, TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.update_shipment_status(UUID, TEXT, UUID, TEXT, TEXT) TO authenticated;
