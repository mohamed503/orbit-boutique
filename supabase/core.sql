-- ============================================================================
-- Dish Orbit Pro — 1/3 CORE SCHEMA (supabase/core.sql)
-- Shared multi-tenant core: restaurants (with business_type), RBAC, categories,
-- delivery zones, couriers, orders, daily rollups, OpEx, shifts & loyalty.
-- Execute order on a fresh project: core.sql -> menu.sql -> store.sql
-- ============================================================================

-- ============================================================================
-- Dish Orbit Pro v2.0 — Production PostgreSQL Schema (Supabase & Neon Ready)
-- Includes P0-B (Data Contract + Staff RBAC) & P2 (Delivery, Couriers & COD):
--   • Multi-restaurant SaaS ready (restaurants, restaurant_staff RBAC, menu, tables)
--   • Atomic Circular Queue (1..50 / 1..100 / 1..999 / open) with row-level locking
--   • Zero-API POS Companion: counter receipt tracking + conflict guard + auto-archive
--   • Full Delivery Engine: delivery_zones, couriers, courier_sessions (Pure-SQL PIN),
--     delivery_assignments, courier_settlements (COD), & server-side quote validation
--   • Partial indexes for sub-millisecond rush-hour KDS, Queue TV & Driver queries
--   • RLS with (select auth.uid()) caching + safe SECURITY DEFINER RPCs
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- ----------------------------------------------------------------------------
-- 1. RESTAURANTS & STAFF RBAC (owner, cashier, kitchen, courier)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.restaurants (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  owner_id            uuid NOT NULL,
  slug                text NOT NULL UNIQUE,
  name                text NOT NULL,
  currency_code       text NOT NULL DEFAULT 'LYD',
  whatsapp_phone      text,
  dispatch_mode       text NOT NULL DEFAULT 'direct_kds'
                      CHECK (dispatch_mode IN ('direct_kds', 'hybrid_whatsapp')),
  queue_cycle_max     smallint DEFAULT 100
                      CHECK (queue_cycle_max IS NULL OR queue_cycle_max BETWEEN 10 AND 9999),
  auto_archive_mins   smallint NOT NULL DEFAULT 20
                      CHECK (auto_archive_mins BETWEEN 5 AND 240),
  conflict_guard_mins smallint NOT NULL DEFAULT 10
                      CHECK (conflict_guard_mins BETWEEN 1 AND 60),
  timezone            text NOT NULL DEFAULT 'Africa/Tripoli',
  is_active           boolean NOT NULL DEFAULT true,
  business_type       text CHECK (business_type IN ('restaurant', 'store')) DEFAULT 'restaurant',
  created_at          timestamptz NOT NULL DEFAULT now(),
  updated_at          timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_restaurants_owner_id
  ON public.restaurants (owner_id);

CREATE TABLE IF NOT EXISTS public.restaurant_staff (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id uuid NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  user_id       uuid NOT NULL,
  role          text NOT NULL CHECK (role IN ('owner', 'manager', 'cashier', 'kitchen', 'courier')),
  display_name  text NOT NULL DEFAULT '',
  is_active             boolean NOT NULL DEFAULT true,
  failed_login_attempts smallint NOT NULL DEFAULT 0 CHECK (failed_login_attempts >= 0),
  locked_until          timestamptz,
  created_at            timestamptz NOT NULL DEFAULT now(),
  UNIQUE (restaurant_id, user_id)
);

CREATE INDEX IF NOT EXISTS idx_restaurant_staff_user
  ON public.restaurant_staff (user_id, restaurant_id)
  WHERE is_active = true;

-- Helper: check if current authenticated user is owner or has an allowed staff role
CREATE OR REPLACE FUNCTION public.has_restaurant_role(
  p_restaurant_id uuid,
  p_roles         text[] DEFAULT ARRAY['owner','cashier','kitchen']
)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.restaurants r
    WHERE r.id = p_restaurant_id AND r.owner_id = (select auth.uid())
  ) OR EXISTS (
    SELECT 1 FROM public.restaurant_staff s
    WHERE s.restaurant_id = p_restaurant_id
      AND s.user_id = (select auth.uid())
      AND s.is_active = true
      AND s.role = ANY(p_roles)
  );
$$;

-- ----------------------------------------------------------------------------
-- 2. MENU CATALOG: CATEGORIES, DISHES, ADD-ON GROUPS & OPTIONS
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.categories (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id uuid NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  name          text NOT NULL,
  sort_order    smallint NOT NULL DEFAULT 0,
  backdrop_key  text DEFAULT 'cream',
  is_active     boolean NOT NULL DEFAULT true,
  created_at    timestamptz NOT NULL DEFAULT now(),
  UNIQUE (restaurant_id, name)
);

CREATE INDEX IF NOT EXISTS idx_categories_restaurant_sort
  ON public.categories (restaurant_id, sort_order, id)
  WHERE is_active = true;


CREATE TABLE IF NOT EXISTS public.delivery_zones (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id  uuid NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  name           text NOT NULL,
  fee            numeric(10,2) NOT NULL DEFAULT 10 CHECK (fee >= 0),
  free_threshold numeric(10,2) CHECK (free_threshold IS NULL OR free_threshold >= 0),
  min_order      numeric(10,2) NOT NULL DEFAULT 0 CHECK (min_order >= 0),
  eta_mins       smallint NOT NULL DEFAULT 35 CHECK (eta_mins BETWEEN 5 AND 240),
  is_active      boolean NOT NULL DEFAULT true,
  sort_order     smallint NOT NULL DEFAULT 0,
  created_at     timestamptz NOT NULL DEFAULT now(),
  UNIQUE (restaurant_id, name)
);

CREATE INDEX IF NOT EXISTS idx_delivery_zones_active
  ON public.delivery_zones (restaurant_id, sort_order, id)
  WHERE is_active = true;

CREATE TABLE IF NOT EXISTS public.couriers (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id uuid NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  full_name     text NOT NULL,
  phone         text NOT NULL,
  vehicle_type  text NOT NULL DEFAULT 'bike' CHECK (vehicle_type IN ('bike', 'car', 'van')),
  pin_hash      text NOT NULL,
  is_available  boolean NOT NULL DEFAULT true,
  is_active     boolean NOT NULL DEFAULT true,
  created_at    timestamptz NOT NULL DEFAULT now(),
  updated_at    timestamptz NOT NULL DEFAULT now(),
  UNIQUE (restaurant_id, phone)
);

CREATE INDEX IF NOT EXISTS idx_couriers_restaurant_active
  ON public.couriers (restaurant_id, is_available)
  WHERE is_active = true;

CREATE TABLE IF NOT EXISTS public.courier_sessions (
  token         text PRIMARY KEY,
  restaurant_id uuid NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  courier_id    uuid NOT NULL REFERENCES public.couriers(id) ON DELETE CASCADE,
  expires_at    timestamptz NOT NULL DEFAULT (now() + interval '24 hours'),
  created_at    timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_courier_sessions_courier
  ON public.courier_sessions (courier_id, expires_at DESC);

-- ----------------------------------------------------------------------------
-- 4. ATOMIC DAILY CIRCULAR QUEUE COUNTERS
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.restaurant_daily_counters (
  restaurant_id uuid NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  service_date  date NOT NULL,
  last_number   integer NOT NULL DEFAULT 0,
  cycle_count   smallint NOT NULL DEFAULT 1,
  updated_at    timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (restaurant_id, service_date)
);

-- ----------------------------------------------------------------------------

-- 5. ORDERS, LINE ITEMS, ITEM ADD-ONS, ASSIGNMENTS, COD SETTLEMENTS & EVENTS
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.orders (
  id                   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id        uuid NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  service_date         date NOT NULL DEFAULT ((now() AT TIME ZONE 'Africa/Tripoli')::date),
  display_number       integer NOT NULL CHECK (display_number >= 1),
  cycle_number         smallint NOT NULL DEFAULT 1,
  tracking_code        text NOT NULL,
  order_type           text NOT NULL
                       CHECK (order_type IN ('dine_in', 'takeaway_mobile', 'takeaway_counter', 'store_delivery')),
  source_channel       text NOT NULL DEFAULT 'qr_menu'
                       CHECK (source_channel IN ('qr_menu', 'cashier_companion', 'storefront')),
  table_id             uuid,
  table_label          text,
  pos_receipt_number   text,
  customer_name        text,
  customer_phone       text,
  general_notes        text NOT NULL DEFAULT '',
  -- Delivery & COD fields
  delivery_zone_id     uuid REFERENCES public.delivery_zones(id) ON DELETE SET NULL,
  delivery_zone_name   text,
  delivery_address     text,
  delivery_lat         numeric(9,6),
  delivery_lng         numeric(9,6),
  delivery_fee         numeric(10,2) NOT NULL DEFAULT 0 CHECK (delivery_fee >= 0),
  payment_method       text NOT NULL DEFAULT 'cash',
  payment_status       text NOT NULL DEFAULT 'unpaid'
                       CHECK (payment_status IN ('unpaid', 'cod_pending', 'cod_collected', 'paid')),
  courier_id           uuid REFERENCES public.couriers(id) ON DELETE SET NULL,
  assigned_at          timestamptz,
  picked_up_at         timestamptz,
  delivered_at         timestamptz,
  delivery_fail_reason text,
  -- Status & amounts
  status               text NOT NULL DEFAULT 'pending'
                       CHECK (status IN (
                         'pending', 'accepted', 'preparing', 'ready',
                         'assigned', 'out_for_delivery', 'delivered', 'delivery_failed',
                         'completed', 'cancelled'
                       )),
  cancel_reason        text,
  estimated_minutes    smallint CHECK (estimated_minutes IS NULL OR estimated_minutes BETWEEN 1 AND 240),
  subtotal_amount      numeric(10,2) NOT NULL DEFAULT 0 CHECK (subtotal_amount >= 0),
  total_amount         numeric(10,2) NOT NULL DEFAULT 0 CHECK (total_amount >= 0),
  items_json           jsonb NOT NULL DEFAULT '[]'::jsonb,
  is_active            boolean GENERATED ALWAYS AS (
                         status IN ('pending', 'accepted', 'preparing', 'ready', 'assigned', 'out_for_delivery')
                       ) STORED,
  created_at           timestamptz NOT NULL DEFAULT now(),
  accepted_at          timestamptz,
  preparing_at         timestamptz,
  ready_at             timestamptz,
  completed_at         timestamptz,
  updated_at           timestamptz NOT NULL DEFAULT now(),
  UNIQUE (restaurant_id, tracking_code)
);

CREATE INDEX IF NOT EXISTS idx_orders_active_feed
  ON public.orders (restaurant_id, created_at DESC)
  WHERE is_active = true;

CREATE INDEX IF NOT EXISTS idx_orders_kds_active
  ON public.orders (restaurant_id, service_date, status, created_at DESC, id DESC)
  WHERE is_active = true;

CREATE INDEX IF NOT EXISTS idx_orders_active_receipt_lookup
  ON public.orders (restaurant_id, service_date, display_number, created_at DESC)
  WHERE is_active = true;

CREATE INDEX IF NOT EXISTS idx_orders_courier_active
  ON public.orders (courier_id, status, created_at DESC)
  WHERE courier_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_orders_history_keyset
  ON public.orders (restaurant_id, created_at DESC, id DESC);

CREATE INDEX IF NOT EXISTS idx_orders_table_id
  ON public.orders (table_id)
  WHERE table_id IS NOT NULL;

CREATE TABLE IF NOT EXISTS public.order_items (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id  uuid NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  order_id       uuid NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  dish_id        uuid,
  dish_name      text NOT NULL,
  category_name  text NOT NULL DEFAULT '',
  unit_price     numeric(10,2) NOT NULL CHECK (unit_price >= 0),
  addons_total   numeric(10,2) NOT NULL DEFAULT 0 CHECK (addons_total >= 0),
  quantity       smallint NOT NULL CHECK (quantity >= 1),
  line_total     numeric(10,2) GENERATED ALWAYS AS ((unit_price + addons_total) * quantity) STORED,
  item_note      text NOT NULL DEFAULT '',
  created_at     timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_order_items_order_id
  ON public.order_items (order_id);

CREATE INDEX IF NOT EXISTS idx_order_items_restaurant_dish
  ON public.order_items (restaurant_id, dish_id);

CREATE TABLE IF NOT EXISTS public.order_item_addons (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id   uuid NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  order_item_id   uuid NOT NULL REFERENCES public.order_items(id) ON DELETE CASCADE,
  addon_option_id uuid,
  group_name      text NOT NULL,
  option_name     text NOT NULL,
  price_delta     numeric(10,2) NOT NULL DEFAULT 0 CHECK (price_delta >= 0)
);

CREATE INDEX IF NOT EXISTS idx_order_item_addons_item_id
  ON public.order_item_addons (order_item_id);

CREATE INDEX IF NOT EXISTS idx_order_item_addons_restaurant_id
  ON public.order_item_addons (restaurant_id);


CREATE TABLE IF NOT EXISTS public.delivery_assignments (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id uuid NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  order_id      uuid NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  courier_id    uuid NOT NULL REFERENCES public.couriers(id) ON DELETE RESTRICT,
  status        text NOT NULL DEFAULT 'assigned'
                CHECK (status IN ('assigned', 'out_for_delivery', 'delivered', 'delivery_failed', 'reassigned')),
  cod_expected  numeric(10,2) NOT NULL DEFAULT 0 CHECK (cod_expected >= 0),
  cod_collected numeric(10,2) NOT NULL DEFAULT 0 CHECK (cod_collected >= 0),
  failed_reason text,
  assigned_at   timestamptz NOT NULL DEFAULT now(),
  picked_up_at  timestamptz,
  delivered_at  timestamptz
);

CREATE INDEX IF NOT EXISTS idx_delivery_assignments_order
  ON public.delivery_assignments (order_id, assigned_at DESC);

CREATE INDEX IF NOT EXISTS idx_delivery_assignments_courier
  ON public.delivery_assignments (courier_id, status, assigned_at DESC);

CREATE TABLE IF NOT EXISTS public.courier_settlements (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id    uuid NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  courier_id       uuid NOT NULL REFERENCES public.couriers(id) ON DELETE RESTRICT,
  settled_by       uuid,
  orders_count     integer NOT NULL DEFAULT 0 CHECK (orders_count >= 0),
  total_cod_amount numeric(10,2) NOT NULL DEFAULT 0 CHECK (total_cod_amount >= 0),
  notes            text NOT NULL DEFAULT '',
  settled_at       timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_courier_settlements_restaurant
  ON public.courier_settlements (restaurant_id, settled_at DESC);

CREATE TABLE IF NOT EXISTS public.order_status_events (
  id            bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  restaurant_id uuid NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  order_id      uuid NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  from_status   text,
  to_status     text NOT NULL,
  actor_role    text NOT NULL DEFAULT 'cashier'
                CHECK (actor_role IN ('customer', 'cashier', 'kitchen', 'courier', 'system')),
  created_at    timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_order_status_events_order_id
  ON public.order_status_events (order_id, created_at DESC);

-- Speed Engineer (Phase 5.1): Foreign-Key & Operational Lookup Indexes (Tier S -> M)
CREATE INDEX IF NOT EXISTS idx_orders_delivery_zone_id
  ON public.orders (delivery_zone_id)
  WHERE delivery_zone_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_courier_settlements_courier_settled
  ON public.courier_settlements (courier_id, settled_at DESC);

CREATE INDEX IF NOT EXISTS idx_delivery_assignments_restaurant_assigned
  ON public.delivery_assignments (restaurant_id, assigned_at DESC);

CREATE INDEX IF NOT EXISTS idx_order_status_events_restaurant_created
  ON public.order_status_events (restaurant_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_restaurant_staff_restaurant_id
  ON public.restaurant_staff (restaurant_id);

CREATE INDEX IF NOT EXISTS idx_courier_sessions_restaurant_id
  ON public.courier_sessions (restaurant_id);

CREATE INDEX IF NOT EXISTS idx_order_items_dish_id
  ON public.order_items (dish_id)
  WHERE dish_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_order_item_addons_option_id
  ON public.order_item_addons (addon_option_id)
  WHERE addon_option_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_orders_restaurant_service_date
  ON public.orders (restaurant_id, service_date DESC);

CREATE INDEX IF NOT EXISTS idx_orders_courier_cod_collected
  ON public.orders (courier_id)
  WHERE payment_status = 'cod_collected' AND courier_id IS NOT NULL;

-- ----------------------------------------------------------------------------

-- 6. ATOMIC RPC FUNCTIONS (QUEUE, ORDERS, DELIVERY, COURIERS, COD & TRACKING)
-- ----------------------------------------------------------------------------

-- 6A. Atomic next circular queue number
CREATE OR REPLACE FUNCTION public.next_queue_number(
  p_restaurant_id uuid,
  p_service_date  date DEFAULT ((now() AT TIME ZONE 'Africa/Tripoli')::date)
)
RETURNS TABLE(display_number integer, cycle_number smallint)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_cycle_max smallint;
  v_last      integer;
  v_cycle     smallint;
BEGIN
  SELECT r.queue_cycle_max INTO v_cycle_max
  FROM public.restaurants r
  WHERE r.id = p_restaurant_id;

  INSERT INTO public.restaurant_daily_counters (restaurant_id, service_date, last_number, cycle_count)
  VALUES (p_restaurant_id, p_service_date, 1, 1)
  ON CONFLICT (restaurant_id, service_date)
  DO UPDATE SET
    last_number = CASE
      WHEN v_cycle_max IS NOT NULL AND restaurant_daily_counters.last_number >= v_cycle_max THEN 1
      ELSE restaurant_daily_counters.last_number + 1
    END,
    cycle_count = CASE
      WHEN v_cycle_max IS NOT NULL AND restaurant_daily_counters.last_number >= v_cycle_max
        THEN restaurant_daily_counters.cycle_count + 1
      ELSE restaurant_daily_counters.cycle_count
    END,
    updated_at = now()
  RETURNING restaurant_daily_counters.last_number, restaurant_daily_counters.cycle_count
  INTO v_last, v_cycle;

  RETURN QUERY SELECT v_last, v_cycle;
END;
$$;

-- 6B. Server-side delivery fee & free-threshold quote
CREATE OR REPLACE FUNCTION public.get_delivery_quote(
  p_restaurant_id uuid,
  p_zone_id       uuid,
  p_subtotal      numeric
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_zone    record;
  v_sub     numeric(10,2) := GREATEST(0, COALESCE(p_subtotal, 0));
  v_is_free boolean := false;
  v_fee     numeric(10,2) := 0;
BEGIN
  SELECT * INTO v_zone
  FROM public.delivery_zones
  WHERE id = p_zone_id AND restaurant_id = p_restaurant_id AND is_active = true;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'منطقة التوصيل غير متاحة');
  END IF;

  v_is_free := (v_zone.free_threshold IS NOT NULL AND v_sub >= v_zone.free_threshold);
  v_fee := CASE WHEN v_is_free THEN 0 ELSE v_zone.fee END;

  RETURN jsonb_build_object(
    'ok', true,
    'zone_id', v_zone.id,
    'zone_name', v_zone.name,
    'fee', v_fee,
    'base_fee', v_zone.fee,
    'free_threshold', v_zone.free_threshold,
    'is_free', v_is_free,
    'min_order', v_zone.min_order,
    'meets_min', (v_sub >= v_zone.min_order),
    'eta_mins', v_zone.eta_mins,
    'total', v_sub + v_fee
  );
END;
$$;

-- 6C. Unified atomic order creation RPC (dine_in / takeaway_mobile / store_delivery)

CREATE OR REPLACE FUNCTION public.assign_courier(
  p_order_id   uuid,
  p_courier_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_order   record;
  v_courier record;
  v_cod     numeric(10,2) := 0;
BEGIN
  SELECT * INTO v_order FROM public.orders WHERE id = p_order_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'الطلب غير موجود');
  END IF;

  IF NOT public.has_restaurant_role(v_order.restaurant_id, ARRAY['owner','cashier']) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'غير مصرّح بتعيين مندوب');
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


-- ============================================================================
-- Task 3.2: Internal DB-level RPC Rate Limiting (Zero external dependencies)
-- ============================================================================
CREATE TABLE IF NOT EXISTS public.rpc_rate_limits (
  bucket       TEXT PRIMARY KEY,
  window_start TIMESTAMPTZ NOT NULL DEFAULT now(),
  call_count   INTEGER NOT NULL DEFAULT 1
);

ALTER TABLE public.rpc_rate_limits ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.rpc_rate_limits FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.enforce_rpc_rate_limit(
  p_bucket         TEXT,
  p_max_calls      INTEGER,
  p_window_seconds INTEGER
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_count INTEGER;
BEGIN
  IF p_bucket IS NULL OR char_length(p_bucket) = 0 OR p_max_calls < 1 OR p_window_seconds < 1 THEN
    RETURN true;
  END IF;

  INSERT INTO public.rpc_rate_limits (bucket, window_start, call_count)
  VALUES (left(p_bucket, 180), now(), 1)
  ON CONFLICT (bucket) DO UPDATE
  SET
    window_start = CASE
      WHEN public.rpc_rate_limits.window_start + make_interval(secs => p_window_seconds) <= now()
        THEN now()
      ELSE public.rpc_rate_limits.window_start
    END,
    call_count = CASE
      WHEN public.rpc_rate_limits.window_start + make_interval(secs => p_window_seconds) <= now()
        THEN 1
      ELSE public.rpc_rate_limits.call_count + 1
    END
  RETURNING call_count INTO v_count;

  RETURN v_count <= p_max_calls;
END;
$$;

REVOKE ALL ON FUNCTION public.enforce_rpc_rate_limit(TEXT, INTEGER, INTEGER) FROM PUBLIC, anon, authenticated;

-- 6G. Pure-SQL Courier PIN Login (Zero Edge Functions)
CREATE OR REPLACE FUNCTION public.courier_login(
  p_slug  text,
  p_phone text,
  p_pin   text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_rest    record;
  v_courier record;
  v_token   text;
BEGIN
  IF char_length(COALESCE(p_slug, '')) > 80
     OR char_length(COALESCE(p_phone, '')) NOT BETWEEN 6 AND 30
     OR char_length(COALESCE(p_pin, '')) NOT BETWEEN 4 AND 16 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'بيانات الدخول غير صالحة');
  END IF;

  IF NOT public.enforce_rpc_rate_limit(
    'courier_login:' || lower(trim(p_slug)) || ':' || regexp_replace(p_phone, '[^0-9]', '', 'g'),
    10,
    900
  ) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'تم تجاوز عدد محاولات الدخول المسموح بها — حاول لاحقاً');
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
  LIMIT 1;

  IF NOT FOUND OR v_courier.pin_hash <> crypt(p_pin, v_courier.pin_hash) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'رقم الهاتف أو الرمز السري غلط');
  END IF;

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

-- 6H. Courier Active Orders & COD Summary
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
  v_cod    numeric(10,2);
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

  SELECT COALESCE(SUM(total_amount), 0) INTO v_cod
  FROM public.orders
  WHERE courier_id = v_sess.courier_id AND payment_status = 'cod_collected';

  RETURN jsonb_build_object(
    'ok', true,
    'courier_name', v_sess.full_name,
    'unsettled_cod', v_cod,
    'orders', v_orders
  );
END;
$$;

-- 6I. Courier Status Transition (Merged Picked-Up/Out-For-Delivery -> Delivered / Failed)
CREATE OR REPLACE FUNCTION public.courier_update_status(
  p_token       text,
  p_order_id    uuid,
  p_action      text,
  p_fail_reason text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_sess  record;
  v_order record;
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

  UPDATE public.orders
  SET
    status = p_action,
    picked_up_at = CASE WHEN p_action = 'out_for_delivery' THEN COALESCE(picked_up_at, now()) ELSE picked_up_at END,
    delivered_at = CASE WHEN p_action = 'delivered' THEN now() ELSE delivered_at END,
    completed_at = CASE WHEN p_action = 'delivered' THEN now() ELSE completed_at END,
    payment_status = CASE WHEN p_action = 'delivered' AND payment_status = 'cod_pending' THEN 'cod_collected' ELSE payment_status END,
    delivery_fail_reason = CASE WHEN p_action = 'delivery_failed' THEN COALESCE(p_fail_reason, 'تعذّر التسليم') ELSE delivery_fail_reason END,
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

-- 6J. Settle Courier COD Cash Balance
CREATE OR REPLACE FUNCTION public.settle_courier_cod(
  p_restaurant_id uuid,
  p_courier_id    uuid,
  p_notes         text DEFAULT ''
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_count  integer;
  v_amount numeric(10,2);
  v_id     uuid;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','cashier']) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'غير مصرّح بتصفية العهدة');
  END IF;

  SELECT COUNT(*), COALESCE(SUM(total_amount), 0)
  INTO v_count, v_amount
  FROM public.orders
  WHERE restaurant_id = p_restaurant_id
    AND courier_id = p_courier_id
    AND payment_status = 'cod_collected';

  IF v_count = 0 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'لا توجد مبالغ نقدية معلّقة لهذا المندوب');
  END IF;

  UPDATE public.orders
  SET payment_status = 'paid', updated_at = now()
  WHERE restaurant_id = p_restaurant_id
    AND courier_id = p_courier_id
    AND payment_status = 'cod_collected';

  INSERT INTO public.courier_settlements (restaurant_id, courier_id, settled_by, orders_count, total_cod_amount, notes)
  VALUES (p_restaurant_id, p_courier_id, (select auth.uid()), v_count, v_amount, COALESCE(p_notes, ''))
  RETURNING id INTO v_id;

  RETURN jsonb_build_object('ok', true, 'settlement_id', v_id, 'orders_count', v_count, 'total_cod_amount', v_amount);
END;
$$;

-- 6K. Auto-Archive Stale Ready Orders (pg_cron every 5 mins)
CREATE OR REPLACE FUNCTION public.auto_archive_stale_ready_orders()
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_archived integer;
BEGIN
  UPDATE public.orders o
  SET status = 'completed', completed_at = now(), updated_at = now()
  FROM public.restaurants r
  WHERE o.restaurant_id = r.id
    AND o.order_type <> 'store_delivery'
    AND o.status = 'ready'
    AND o.ready_at IS NOT NULL
    AND o.ready_at < now() - make_interval(mins => r.auto_archive_mins);

  GET DIAGNOSTICS v_archived = ROW_COUNT;
  RETURN v_archived;
END;
$$;

-- 6L. Secure Public Customer Tracking RPC (by tracking_code OR today's active display_number)
CREATE OR REPLACE FUNCTION public.track_order(
  p_restaurant_slug text,
  p_tracking_code   text DEFAULT NULL,
  p_display_number  integer DEFAULT NULL
)
RETURNS TABLE(
  order_id           uuid,
  display_number     integer,
  tracking_code      text,
  order_type         text,
  table_label        text,
  status             text,
  estimated_minutes  smallint,
  delivery_zone_name text,
  delivery_fee       numeric,
  total_amount       numeric,
  courier_name       text,
  courier_phone      text,
  created_at         timestamptz,
  accepted_at        timestamptz,
  preparing_at       timestamptz,
  ready_at           timestamptz,
  assigned_at        timestamptz,
  picked_up_at       timestamptz,
  delivered_at       timestamptz
)
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF p_restaurant_slug IS NULL OR char_length(trim(p_restaurant_slug)) NOT BETWEEN 1 AND 80 THEN
    RETURN;
  END IF;
  IF p_tracking_code IS NOT NULL AND char_length(trim(p_tracking_code)) > 40 THEN
    RETURN;
  END IF;
  IF p_display_number IS NOT NULL AND (p_display_number < 1 OR p_display_number > 999999) THEN
    RETURN;
  END IF;

  IF NOT public.enforce_rpc_rate_limit('track_order:' || lower(trim(p_restaurant_slug)), 120, 60) THEN
    RAISE EXCEPTION 'RATE_LIMIT_EXCEEDED' USING ERRCODE = 'P0001';
  END IF;

  RETURN QUERY
  SELECT
    o.id, o.display_number, o.tracking_code, o.order_type, o.table_label,
    o.status, o.estimated_minutes, o.delivery_zone_name, o.delivery_fee, o.total_amount,
    c.full_name AS courier_name,
    CASE WHEN o.status IN ('assigned','out_for_delivery') THEN c.phone ELSE NULL END AS courier_phone,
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
END;
$$;

-- Backward-compatible alias for legacy callers
CREATE OR REPLACE FUNCTION public.track_active_order_by_number(
  p_restaurant_slug text,
  p_display_number  integer
)
RETURNS TABLE(
  order_id          uuid,
  display_number    integer,
  tracking_code     text,
  order_type        text,
  table_label       text,
  status            text,
  estimated_minutes smallint,
  created_at        timestamptz,
  ready_at          timestamptz
)
LANGUAGE sql
VOLATILE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT order_id, display_number, tracking_code, order_type, table_label, status, estimated_minutes, created_at, ready_at
  FROM public.track_order(p_restaurant_slug, NULL, p_display_number);
$$;



-- CORE RLS
ALTER TABLE public.restaurants          ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.restaurant_staff     ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.categories           ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.delivery_zones       ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.couriers             ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.courier_sessions     ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.orders               ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.order_items          ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.order_item_addons    ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.delivery_assignments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.courier_settlements  ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.order_status_events  ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.restaurant_daily_counters ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "public_read_active_restaurants" ON public.restaurants;
CREATE POLICY "public_read_active_restaurants" ON public.restaurants
  FOR SELECT USING (is_active = true);
DROP POLICY IF EXISTS "owner_manage_restaurants" ON public.restaurants;
CREATE POLICY "owner_manage_restaurants" ON public.restaurants
  FOR ALL USING (owner_id = (select auth.uid())) WITH CHECK (owner_id = (select auth.uid()));

DROP POLICY IF EXISTS "owner_manage_staff" ON public.restaurant_staff;
CREATE POLICY "owner_manage_staff" ON public.restaurant_staff
  FOR ALL USING (public.has_restaurant_role(restaurant_id, ARRAY['owner'])) WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner']));

DROP POLICY IF EXISTS "public_read_categories" ON public.categories;
CREATE POLICY "public_read_categories" ON public.categories
  FOR SELECT USING (is_active = true);
DROP POLICY IF EXISTS "staff_manage_categories" ON public.categories;
CREATE POLICY "staff_manage_categories" ON public.categories
  FOR ALL USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager'])) WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']));


DROP POLICY IF EXISTS "public_read_active_delivery_zones" ON public.delivery_zones;
CREATE POLICY "public_read_active_delivery_zones" ON public.delivery_zones
  FOR SELECT USING (is_active = true);
DROP POLICY IF EXISTS "staff_manage_delivery_zones" ON public.delivery_zones;
CREATE POLICY "staff_manage_delivery_zones" ON public.delivery_zones
  FOR ALL USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier'])) WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier']));

DROP POLICY IF EXISTS "staff_manage_couriers" ON public.couriers;
CREATE POLICY "staff_manage_couriers" ON public.couriers
  FOR ALL USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier'])) WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier']));

DROP POLICY IF EXISTS "staff_manage_orders" ON public.orders;
CREATE POLICY "staff_manage_orders" ON public.orders
  FOR ALL
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier']))
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier']));

DROP POLICY IF EXISTS "kitchen_read_orders" ON public.orders;
CREATE POLICY "kitchen_read_orders" ON public.orders
  FOR SELECT
  USING (public.has_restaurant_role(restaurant_id, ARRAY['kitchen']));

DROP POLICY IF EXISTS "staff_read_order_items" ON public.order_items;
CREATE POLICY "staff_read_order_items" ON public.order_items
  FOR SELECT USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','cashier','kitchen']));

DROP POLICY IF EXISTS "staff_manage_assignments" ON public.delivery_assignments;
CREATE POLICY "staff_manage_assignments" ON public.delivery_assignments
  FOR ALL USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier'])) WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier']));

DROP POLICY IF EXISTS "staff_manage_settlements" ON public.courier_settlements;
CREATE POLICY "staff_manage_settlements" ON public.courier_settlements
  FOR ALL USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier'])) WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier']));

DROP POLICY IF EXISTS "staff_read_status_events" ON public.order_status_events;
CREATE POLICY "staff_read_status_events" ON public.order_status_events
  FOR SELECT USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','cashier','kitchen']));

DROP POLICY IF EXISTS "staff_read_order_item_addons" ON public.order_item_addons;
CREATE POLICY "staff_read_order_item_addons" ON public.order_item_addons
  FOR SELECT USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','cashier','kitchen']));

DROP POLICY IF EXISTS "staff_manage_daily_counters" ON public.restaurant_daily_counters;
CREATE POLICY "staff_manage_daily_counters" ON public.restaurant_daily_counters
  FOR ALL USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier'])) WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier']));

-- Note: public.courier_sessions has RLS enabled with no direct client policies intentionally;
-- all access is mediated through SECURITY DEFINER RPCs (courier_login, courier_my_orders, courier_update_status).



-- 8. MULTI-BRANCH SLUG RESOLVER & SERVER-SIDE PERIOD ANALYTICS RPCs
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_restaurant_by_slug(p_slug TEXT)
RETURNS TABLE (
  id                  UUID,
  slug                TEXT,
  name                TEXT,
  queue_cycle_max     INT,
  auto_archive_mins   INT,
  conflict_guard_mins INT,
  dispatch_mode       TEXT
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT r.id, r.slug, r.name, r.queue_cycle_max::int, r.auto_archive_mins::int, r.conflict_guard_mins::int, r.dispatch_mode
  FROM public.restaurants r
  WHERE r.slug = lower(trim(p_slug))
    AND r.is_active = true
  LIMIT 1;
$$;

CREATE OR REPLACE FUNCTION public.get_period_analytics(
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
  v_days    INT := GREATEST(1, LEAST(COALESCE(p_days, 30), 365));
  v_since   DATE := (CURRENT_DATE - (v_days - 1));
  v_summary JSONB;
  v_by_type JSONB;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','cashier']) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'غير مصرّح بعرض التقارير');
  END IF;

  SELECT jsonb_build_object(
    'days', v_days,
    'since_date', v_since,
    'total_orders', COUNT(*) FILTER (WHERE status NOT IN ('cancelled','delivery_failed')),
    'cancelled_orders', COUNT(*) FILTER (WHERE status IN ('cancelled','delivery_failed')),
    'priced_orders', COUNT(*) FILTER (WHERE status NOT IN ('cancelled','delivery_failed') AND total_amount > 0),
    'total_revenue', COALESCE(ROUND(SUM(total_amount) FILTER (WHERE status NOT IN ('cancelled','delivery_failed')), 2), 0),
    'delivery_revenue', COALESCE(ROUND(SUM(delivery_fee) FILTER (WHERE status NOT IN ('cancelled','delivery_failed') AND order_type = 'store_delivery'), 2), 0),
    'avg_invoice', COALESCE(ROUND(AVG(total_amount) FILTER (WHERE status NOT IN ('cancelled','delivery_failed') AND total_amount > 0), 2), 0)
  )
  INTO v_summary
  FROM public.orders
  WHERE restaurant_id = p_restaurant_id
    AND service_date >= v_since;

  SELECT COALESCE(jsonb_object_agg(order_type, jsonb_build_object('count', cnt, 'revenue', rev)), '{}'::jsonb)
  INTO v_by_type
  FROM (
    SELECT order_type,
           COUNT(*) AS cnt,
           COALESCE(ROUND(SUM(total_amount), 2), 0) AS rev
    FROM public.orders
    WHERE restaurant_id = p_restaurant_id
      AND service_date >= v_since
      AND status NOT IN ('cancelled','delivery_failed')
    GROUP BY order_type
  ) t;

  RETURN v_summary || jsonb_build_object('by_type', v_by_type);
END;
$$;

REVOKE ALL ON FUNCTION public.has_restaurant_role(UUID, TEXT[]) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.next_queue_number(UUID, DATE) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.auto_archive_stale_ready_orders() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.get_restaurant_by_slug(TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.get_delivery_quote(UUID, UUID, NUMERIC) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.track_order(TEXT, TEXT, INTEGER) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.track_active_order_by_number(TEXT, INTEGER) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.courier_login(TEXT, TEXT, TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.courier_my_orders(TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.courier_update_status(TEXT, UUID, TEXT, TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.assign_courier(UUID, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.settle_courier_cod(UUID, UUID, TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.get_period_analytics(UUID, INT) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.has_restaurant_role(UUID, TEXT[]) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_restaurant_by_slug(TEXT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_delivery_quote(UUID, UUID, NUMERIC) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.track_order(TEXT, TEXT, INTEGER) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.track_active_order_by_number(TEXT, INTEGER) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.courier_login(TEXT, TEXT, TEXT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.courier_my_orders(TEXT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.courier_update_status(TEXT, UUID, TEXT, TEXT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.assign_courier(UUID, UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION public.settle_courier_cod(UUID, UUID, TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_period_analytics(UUID, INT) TO authenticated;

-- ----------------------------------------------------------------------------
-- 9. SPEED ENGINEER TIER M (FREE-TIER SUPABASE): COVERING INDEXES, REALTIME & KEEP-ALIVE
-- ----------------------------------------------------------------------------
-- Index-only scan covering index for get_period_analytics()
DROP INDEX IF EXISTS public.idx_orders_analytics_non_cancelled;
CREATE INDEX IF NOT EXISTS idx_orders_analytics_non_cancelled
  ON public.orders (restaurant_id, service_date DESC, order_type)
  INCLUDE (total_amount, delivery_fee)
  WHERE status NOT IN ('cancelled', 'delivery_failed');

-- Partial keyset pagination index for archived/completed order history
CREATE INDEX IF NOT EXISTS idx_orders_history_inactive_keyset
  ON public.orders (restaurant_id, created_at DESC, id DESC)
  WHERE is_active = false;

-- Safe idempotent Realtime publication enrollment for public.orders
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime')
     AND NOT EXISTS (
       SELECT 1 FROM pg_publication_tables
       WHERE pubname = 'supabase_realtime'
         AND schemaname = 'public'
         AND tablename = 'orders'
     ) THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.orders;
  END IF;
END $$;

-- Ultra-lightweight Keep-Alive RPC (prevents Supabase Free Tier 7-day inactivity pause)
CREATE OR REPLACE FUNCTION public.health_ping()
RETURNS smallint
LANGUAGE sql
IMMUTABLE
SECURITY INVOKER
SET search_path = public
AS $$
  SELECT 1::smallint;
$$;

GRANT EXECUTE ON FUNCTION public.health_ping() TO anon, authenticated;

-- ----------------------------------------------------------------------------

-- 10.5 Compact Permanent Daily Sales Summary (Keeps 500 MB Free Tier Safe for Years)
CREATE TABLE IF NOT EXISTS public.daily_sales_summary (
  restaurant_id    UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  service_date     DATE NOT NULL,
  total_orders     INTEGER NOT NULL DEFAULT 0,
  cancelled_orders INTEGER NOT NULL DEFAULT 0,
  net_sales        NUMERIC(12,2) NOT NULL DEFAULT 0,
  delivery_fees    NUMERIC(12,2) NOT NULL DEFAULT 0,
  gross_revenue    NUMERIC(12,2) NOT NULL DEFAULT 0,
  drawer_cash      NUMERIC(12,2) NOT NULL DEFAULT 0,
  cod_custody      NUMERIC(12,2) NOT NULL DEFAULT 0,
  card_transfer    NUMERIC(12,2) NOT NULL DEFAULT 0,
  wallet_pay       NUMERIC(12,2) NOT NULL DEFAULT 0,
  total_cogs       NUMERIC(12,2) NOT NULL DEFAULT 0,
  waste_loss       NUMERIC(12,2) NOT NULL DEFAULT 0,
  by_type_json     JSONB NOT NULL DEFAULT '{}'::jsonb,
  archived_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (restaurant_id, service_date)
);


ALTER TABLE public.daily_sales_summary ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS daily_sales_summary_staff_read ON public.daily_sales_summary;
CREATE POLICY daily_sales_summary_staff_read ON public.daily_sales_summary
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','cashier']));


-- 11.5 Operating Expenses Table (Rent, Salaries, Ads, Utilities)
CREATE TABLE IF NOT EXISTS public.operating_expenses (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  category TEXT NOT NULL,
  amount NUMERIC(12,2) NOT NULL CHECK (amount > 0),
  note TEXT,
  expense_date DATE NOT NULL DEFAULT CURRENT_DATE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_opex_rest_date ON public.operating_expenses (restaurant_id, expense_date DESC);

-- 11.6 Cashier Shift Handover Table
CREATE TABLE IF NOT EXISTS public.cashier_shifts (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  cashier_name TEXT NOT NULL,
  opening_float NUMERIC(12,2) NOT NULL DEFAULT 0 CHECK (opening_float >= 0),
  expected_cash NUMERIC(12,2) NOT NULL DEFAULT 0,
  counted_cash NUMERIC(12,2),
  variance NUMERIC(12,2),
  opened_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  closed_at TIMESTAMPTZ
);
CREATE INDEX IF NOT EXISTS idx_shifts_rest_opened ON public.cashier_shifts (restaurant_id, opened_at DESC);


ALTER TABLE public.operating_expenses ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cashier_shifts ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS opex_staff_all ON public.operating_expenses;
CREATE POLICY opex_staff_all ON public.operating_expenses
  FOR ALL USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']))
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']));

DROP POLICY IF EXISTS shifts_staff_all ON public.cashier_shifts;
CREATE POLICY shifts_staff_all ON public.cashier_shifts
  FOR ALL USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier']))
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier']));


-- 12.4 Axis 6: Server-Side Loyalty Ledger Table & Balance RPC
CREATE TABLE IF NOT EXISTS public.loyalty_ledger (
  id             UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id  UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  customer_phone TEXT NOT NULL,
  order_id       UUID REFERENCES public.orders(id) ON DELETE SET NULL,
  points_delta   INTEGER NOT NULL,
  reason         TEXT NOT NULL DEFAULT 'order_earn',
  created_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_loyalty_rest_phone
  ON public.loyalty_ledger (restaurant_id, customer_phone, created_at DESC);

ALTER TABLE public.loyalty_ledger ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS loyalty_staff_read ON public.loyalty_ledger;
CREATE POLICY loyalty_staff_read ON public.loyalty_ledger
  FOR SELECT USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier']));

CREATE OR REPLACE FUNCTION public.get_loyalty_status(
  p_restaurant_id  UUID,
  p_customer_phone TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_phone TEXT := regexp_replace(COALESCE(p_customer_phone, ''), '[^0-9]', '', 'g');
  v_pts   INTEGER := 0;
BEGIN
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


