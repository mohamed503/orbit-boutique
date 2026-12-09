-- ============================================================================
-- Orbit Suite — Phase 4 Migration: Variant-Linked Orders, Stock Movements,
-- Per-Item Partial Returns & Size Exchange (Odoo-Style Atomic Engine)
-- Hardened in S01: Aligned 100% with core.sql/store.sql orders & order_items
-- columns, server-side delivery quote, deposit protection, unit_cost_snapshot,
-- rate limiting, and explicit REVOKE/GRANT permissions.
-- ============================================================================

BEGIN;

-- ----------------------------------------------------------------------------
-- 1. EXTEND orders FOR DEPOSIT, CANCEL REASON, GPS & CUSTOMER WHATSAPP
-- ----------------------------------------------------------------------------
ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS deposit_paid      NUMERIC(10,2) NOT NULL DEFAULT 0 CHECK (deposit_paid >= 0),
  ADD COLUMN IF NOT EXISTS cancel_reason     TEXT NOT NULL DEFAULT '',
  ADD COLUMN IF NOT EXISTS gps_lat           DOUBLE PRECISION,
  ADD COLUMN IF NOT EXISTS gps_lng           DOUBLE PRECISION,
  ADD COLUMN IF NOT EXISTS customer_whatsapp TEXT NOT NULL DEFAULT '';

-- Track returned quantity per individual order_item to prevent over-returns
ALTER TABLE public.order_items
  ADD COLUMN IF NOT EXISTS returned_qty SMALLINT NOT NULL DEFAULT 0 CHECK (returned_qty >= 0);

-- ----------------------------------------------------------------------------
-- 2. STOCK MOVEMENTS LEDGER (Every sale, return, exchange, waste, transfer)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.stock_movements (
  id            UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  variant_id    UUID NOT NULL REFERENCES public.product_variants(id) ON DELETE RESTRICT,
  movement_type TEXT NOT NULL CHECK (movement_type IN (
                  'SALE', 'RETURN_RESTOCK', 'EXCHANGE_IN', 'EXCHANGE_OUT',
                  'PURCHASE_IN', 'ADJUSTMENT', 'WASTE', 'TRANSFER_IN', 'TRANSFER_OUT'
                )),
  qty_delta     INTEGER NOT NULL CHECK (qty_delta <> 0),
  balance_after INTEGER NOT NULL CHECK (balance_after >= 0),
  ref_order_id  UUID REFERENCES public.orders(id) ON DELETE SET NULL,
  actor_user_id UUID DEFAULT auth.uid(),
  note          TEXT NOT NULL DEFAULT '',
  created_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_stock_movements_restaurant_date
  ON public.stock_movements (restaurant_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_stock_movements_variant
  ON public.stock_movements (variant_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_stock_movements_order
  ON public.stock_movements (ref_order_id)
  WHERE ref_order_id IS NOT NULL;

ALTER TABLE public.stock_movements ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS stock_movements_staff_read ON public.stock_movements;
CREATE POLICY stock_movements_staff_read ON public.stock_movements
  FOR SELECT USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager','cashier']));

-- ----------------------------------------------------------------------------
-- 3. RPC: ATOMIC VARIANT ORDER CREATION (Supports always + dynamic + no_variant + custom_values)
-- ----------------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.create_odoo_store_order(UUID, TEXT, TEXT, TEXT, TEXT, DOUBLE PRECISION, DOUBLE PRECISION, NUMERIC, NUMERIC, TEXT, JSONB);

CREATE OR REPLACE FUNCTION public.create_odoo_store_order(
  p_restaurant_id     UUID,
  p_customer_name     TEXT,
  p_customer_phone    TEXT,
  p_customer_whatsapp TEXT DEFAULT '',
  p_delivery_address  TEXT DEFAULT '',
  p_gps_lat           DOUBLE PRECISION DEFAULT NULL,
  p_gps_lng           DOUBLE PRECISION DEFAULT NULL,
  p_delivery_fee      NUMERIC(10,2) DEFAULT 0,
  p_deposit_paid      NUMERIC(10,2) DEFAULT 0,
  p_order_note        TEXT DEFAULT '',
  p_items             JSONB DEFAULT '[]'::jsonb,
  p_delivery_zone_id  UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_tz             TEXT;
  v_today          DATE;
  v_display_number INTEGER;
  v_cycle_number   SMALLINT;
  v_tracking_code  TEXT;
  v_is_staff       BOOLEAN := false;
  v_order_id       UUID;
  v_item           JSONB;
  v_prod_id        UUID;
  v_var_id         UUID;
  v_ptav_ids       UUID[];
  v_no_var_ids     UUID[];
  v_custom_vals    JSONB;
  v_qty            INTEGER;
  v_var            RECORD;
  v_unit_price     NUMERIC(10,2);
  v_subtotal       NUMERIC(10,2) := 0;
  v_delivery_fee   NUMERIC(10,2) := 0;
  v_zone_name      TEXT := NULL;
  v_quote          JSONB;
  v_deposit_paid   NUMERIC(10,2) := 0;
  v_total          NUMERIC(10,2);
  v_new_balance    INTEGER;
  v_variant_label  TEXT;
BEGIN
  -- 1. Rate limiting & payload bounds
  IF NOT public.enforce_rpc_rate_limit('create_odoo_store_order:' || p_restaurant_id::text, 25, 60) THEN
    RAISE EXCEPTION 'RATE_LIMIT_EXCEEDED: تم تجاوز الحد المسموح للطلبات — حاول بعد دقيقة';
  END IF;

  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'Order must contain at least one item';
  END IF;

  IF jsonb_array_length(p_items) > 50 THEN
    RAISE EXCEPTION 'Order cannot exceed 50 items';
  END IF;

  -- 2. Verify active store & derive local Tripoli/store date
  SELECT timezone INTO v_tz
  FROM public.restaurants
  WHERE id = p_restaurant_id AND is_active = true;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'STORE_NOT_FOUND: المتجر غير موجود أو غير نشط';
  END IF;

  v_today := (now() AT TIME ZONE COALESCE(v_tz, 'Africa/Tripoli'))::date;
  v_is_staff := public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager','cashier']);

  -- Only authenticated store staff may record a pre-verified deposit_paid > 0
  IF v_is_staff THEN
    v_deposit_paid := GREATEST(0, COALESCE(p_deposit_paid, 0));
  ELSE
    v_deposit_paid := 0;
  END IF;

  -- 3. Generate atomic queue display_number & unique tracking_code (required NOT NULL in core.sql)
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
    subtotal_amount, total_amount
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
    0, 0
  )
  RETURNING id INTO v_order_id;

  -- 4. Lock & deduct each variant atomically + capture historical unit_cost_snapshot
  FOR v_item IN SELECT value FROM jsonb_array_elements(p_items)
  LOOP
    v_prod_id := (v_item->>'product_id')::uuid;
    v_qty := GREATEST(1, COALESCE((v_item->>'qty')::integer, 1));
    v_custom_vals := COALESCE(v_item->'custom_values', '{}'::jsonb);

    SELECT COALESCE(array_agg(x::uuid), '{}') INTO v_ptav_ids
    FROM jsonb_array_elements_text(COALESCE(v_item->'selected_ptav_ids', '[]'::jsonb)) AS x;

    SELECT COALESCE(array_agg(x::uuid), '{}') INTO v_no_var_ids
    FROM jsonb_array_elements_text(COALESCE(v_item->'no_variant_ptav_ids', '[]'::jsonb)) AS x;

    IF NULLIF(v_item->>'variant_id', '') IS NOT NULL THEN
      v_var_id := (v_item->>'variant_id')::uuid;
    ELSE
      -- Dynamic variant resolution on first order
      v_var_id := public.resolve_or_create_dynamic_variant(v_prod_id, v_ptav_ids);
    END IF;

    -- Lock variant row atomically to prevent overselling
    SELECT pv.id, pv.product_id, pv.sku, pv.size, pv.color, pv.price, pv.cost_price,
           pv.stock_qty, pv.is_dynamic, p.name AS product_name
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

    -- Authoritative server-side price (base + variant PTAVs + no_variant PTAVs)
    IF cardinality(v_ptav_ids) > 0 THEN
      v_unit_price := public.calculate_combination_price(v_var.product_id, v_ptav_ids || v_no_var_ids);
    ELSE
      v_unit_price := v_var.price + COALESCE((
        SELECT SUM(price_extra) FROM public.product_template_attribute_values
        WHERE id = ANY(v_no_var_ids) AND ptav_active = true
      ), 0);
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
      v_unit_price, COALESCE(v_var.cost_price, 0), v_qty,
      v_no_var_ids, v_custom_vals,
      COALESCE(v_item->>'item_note', '')
    );

    v_subtotal := v_subtotal + (v_unit_price * v_qty);
  END LOOP;

  -- 5. Authoritative server-side delivery fee calculation
  IF p_delivery_zone_id IS NOT NULL THEN
    v_quote := public.get_delivery_quote(p_restaurant_id, p_delivery_zone_id, v_subtotal);
    IF COALESCE((v_quote->>'ok')::boolean, false) IS NOT TRUE THEN
      RAISE EXCEPTION 'INVALID_DELIVERY_ZONE: %', COALESCE(v_quote->>'error', 'منطقة التوصيل غير صالحة');
    END IF;
    v_delivery_fee := COALESCE((v_quote->>'fee')::numeric, 0);
    v_zone_name := v_quote->>'zone_name';
  ELSIF v_is_staff THEN
    v_delivery_fee := GREATEST(0, COALESCE(p_delivery_fee, 0));
  ELSE
    v_delivery_fee := 0;
  END IF;

  v_total := v_subtotal + v_delivery_fee;
  v_deposit_paid := LEAST(v_total, v_deposit_paid);

  UPDATE public.orders
  SET subtotal_amount    = v_subtotal,
      delivery_fee       = v_delivery_fee,
      delivery_zone_name = v_zone_name,
      deposit_paid       = v_deposit_paid,
      total_amount       = v_total,
      updated_at         = now()
  WHERE id = v_order_id;

  RETURN jsonb_build_object(
    'order_id', v_order_id,
    'display_number', v_display_number,
    'tracking_code', v_tracking_code,
    'subtotal', v_subtotal,
    'delivery_fee', v_delivery_fee,
    'total', v_total,
    'deposit_paid', v_deposit_paid,
    'cod_due', GREATEST(0, v_total - v_deposit_paid)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.create_odoo_store_order(
  UUID, TEXT, TEXT, TEXT, TEXT, DOUBLE PRECISION, DOUBLE PRECISION, NUMERIC, NUMERIC, TEXT, JSONB, UUID
) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.create_odoo_store_order(
  UUID, TEXT, TEXT, TEXT, TEXT, DOUBLE PRECISION, DOUBLE PRECISION, NUMERIC, NUMERIC, TEXT, JSONB, UUID
) TO anon, authenticated;

-- ----------------------------------------------------------------------------
-- 4. RPC: PER-ITEM PARTIAL RETURN OR SIZE EXCHANGE (Deadlock-Safe Locking)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.process_item_return_or_exchange(
  p_order_item_id       UUID,
  p_mode                TEXT,        -- 'return' | 'exchange'
  p_qty                 INTEGER,
  p_restock             BOOLEAN DEFAULT true,
  p_exchange_variant_id UUID DEFAULT NULL,
  p_reason              TEXT DEFAULT ''
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_oi           RECORD;
  v_ret_var      RECORD;
  v_exc_var      RECORD;
  v_remaining    INTEGER;
  v_refund_amt   NUMERIC(10,2) := 0;
  v_price_diff   NUMERIC(10,2) := 0;
  v_first_lock   UUID;
  v_second_lock  UUID;
  v_bal          INTEGER;
BEGIN
  IF p_mode NOT IN ('return', 'exchange') THEN
    RAISE EXCEPTION 'Invalid mode: %', p_mode;
  END IF;
  IF p_qty IS NULL OR p_qty < 1 THEN
    RAISE EXCEPTION 'Return/exchange quantity must be >= 1';
  END IF;

  SELECT oi.*, o.restaurant_id AS ord_restaurant_id
  INTO v_oi
  FROM public.order_items oi
  JOIN public.orders o ON o.id = oi.order_id
  WHERE oi.id = p_order_item_id
  FOR UPDATE OF oi;

  IF v_oi.id IS NULL THEN
    RAISE EXCEPTION 'Order item not found';
  END IF;

  IF NOT public.has_restaurant_role(v_oi.ord_restaurant_id, ARRAY['owner','manager']) THEN
    RAISE EXCEPTION 'Forbidden: owner or manager role required';
  END IF;

  v_remaining := v_oi.quantity - v_oi.returned_qty;
  IF p_qty > v_remaining THEN
    RAISE EXCEPTION 'Cannot return % units; only % remaining on this item', p_qty, v_remaining;
  END IF;

  IF p_mode = 'exchange' THEN
    IF p_exchange_variant_id IS NULL OR p_exchange_variant_id = v_oi.variant_id THEN
      RAISE EXCEPTION 'A different target variant is required for exchange';
    END IF;

    -- Lock both variant rows in deterministic UUID order to prevent deadlocks
    IF v_oi.variant_id < p_exchange_variant_id THEN
      v_first_lock := v_oi.variant_id; v_second_lock := p_exchange_variant_id;
    ELSE
      v_first_lock := p_exchange_variant_id; v_second_lock := v_oi.variant_id;
    END IF;
    PERFORM 1 FROM public.product_variants WHERE id = v_first_lock FOR UPDATE;
    PERFORM 1 FROM public.product_variants WHERE id = v_second_lock FOR UPDATE;

    SELECT * INTO v_ret_var FROM public.product_variants WHERE id = v_oi.variant_id;
    SELECT * INTO v_exc_var FROM public.product_variants WHERE id = p_exchange_variant_id AND is_active = true;

    IF v_exc_var.id IS NULL THEN
      RAISE EXCEPTION 'Exchange target variant is not active';
    END IF;
    IF NOT v_exc_var.is_dynamic AND v_exc_var.stock_qty < p_qty THEN
      RAISE EXCEPTION 'Insufficient stock for exchange variant %', v_exc_var.sku;
    END IF;

    IF p_restock AND NOT v_ret_var.is_dynamic THEN
      v_bal := v_ret_var.stock_qty + p_qty;
      UPDATE public.product_variants SET stock_qty = v_bal, updated_at = now() WHERE id = v_ret_var.id;
      INSERT INTO public.stock_movements (restaurant_id, variant_id, movement_type, qty_delta, balance_after, ref_order_id, note)
      VALUES (v_oi.ord_restaurant_id, v_ret_var.id, 'EXCHANGE_IN', p_qty, v_bal, v_oi.order_id, COALESCE(p_reason, 'استبدال مقاس — وارد'));
    END IF;

    IF NOT v_exc_var.is_dynamic THEN
      v_bal := v_exc_var.stock_qty - p_qty;
      UPDATE public.product_variants SET stock_qty = v_bal, updated_at = now() WHERE id = v_exc_var.id;
      INSERT INTO public.stock_movements (restaurant_id, variant_id, movement_type, qty_delta, balance_after, ref_order_id, note)
      VALUES (v_oi.ord_restaurant_id, v_exc_var.id, 'EXCHANGE_OUT', -p_qty, v_bal, v_oi.order_id, COALESCE(p_reason, 'استبدال مقاس — صادر'));
    END IF;

    v_price_diff := (v_exc_var.price - v_oi.unit_price) * p_qty;
  ELSE
    -- Monetary return for this specific order item
    SELECT * INTO v_ret_var FROM public.product_variants WHERE id = v_oi.variant_id FOR UPDATE;
    IF p_restock AND v_ret_var.id IS NOT NULL AND NOT v_ret_var.is_dynamic THEN
      v_bal := v_ret_var.stock_qty + p_qty;
      UPDATE public.product_variants SET stock_qty = v_bal, updated_at = now() WHERE id = v_ret_var.id;
      INSERT INTO public.stock_movements (restaurant_id, variant_id, movement_type, qty_delta, balance_after, ref_order_id, note)
      VALUES (v_oi.ord_restaurant_id, v_ret_var.id, 'RETURN_RESTOCK', p_qty, v_bal, v_oi.order_id, COALESCE(p_reason, 'مرتجع عميل'));
    END IF;
    v_refund_amt := v_oi.unit_price * p_qty;
  END IF;

  UPDATE public.order_items
  SET returned_qty = returned_qty + p_qty
  WHERE id = v_oi.id;

  INSERT INTO public.audit_logs (restaurant_id, actor_user_id, entity_table, entity_id, action, old_data, new_data, reason)
  VALUES (
    v_oi.ord_restaurant_id, auth.uid(), 'order_items', v_oi.id, 'RETURN',
    jsonb_build_object('returned_qty', v_oi.returned_qty, 'variant_id', v_oi.variant_id),
    jsonb_build_object('mode', p_mode, 'qty', p_qty, 'restock', p_restock, 'refund_amount', v_refund_amt, 'price_diff', v_price_diff, 'exchange_variant_id', p_exchange_variant_id),
    COALESCE(p_reason, '')
  );

  RETURN jsonb_build_object(
    'order_item_id', v_oi.id,
    'mode', p_mode,
    'qty', p_qty,
    'restocked', p_restock,
    'refund_amount', v_refund_amt,
    'price_diff', v_price_diff
  );
END;
$$;

REVOKE ALL ON FUNCTION public.process_item_return_or_exchange(UUID, TEXT, INTEGER, BOOLEAN, UUID, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.process_item_return_or_exchange(UUID, TEXT, INTEGER, BOOLEAN, UUID, TEXT) TO authenticated;

COMMIT;
