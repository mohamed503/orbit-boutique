-- ============================================================================
-- Migration 031: v7.5.0 Batch 3 (P1) — Courier Unassign RPC, Tenant/Column RLS & Rate-Limit Isolation
-- Fixes: AUD-07 (assign_courier supports NULL unassign for cashier/manager/owner)
--        AUD-01 (lock orders.courier_id from direct PostgREST writes)
--        AUD-09 (revoke authenticated SELECT on restaurants.owner_id, scope public_read_*
--                policies to active restaurants, stop get_storefront_bundle cross-tenant
--                fallback, and isolate NULL-IP rate-limit buckets)
-- ============================================================================
BEGIN;

-- 1. AUD-07: Allow assign_courier(p_order_id, NULL) to unassign courier safely for owner/manager/cashier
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
    RETURN jsonb_build_object('ok', false, 'error', 'لا يمكن إسناد أو إلغاء مندوب لطلب منتهٍ أو ملغى');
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

  v_cod := CASE WHEN v_order.payment_status IN ('cod_pending', 'unpaid') AND (v_order.payment_method ILIKE '%كاش%' OR v_order.payment_method = 'cash' OR v_order.payment_method = 'cod')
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

REVOKE ALL ON FUNCTION public.assign_courier(UUID, UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.assign_courier(UUID, UUID) TO authenticated;

-- 2. AUD-01 completion: Now that admin-app uses assign_courier RPC, lock courier_id on direct PostgREST UPDATE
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
       OR NEW.courier_id                IS DISTINCT FROM OLD.courier_id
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
      RAISE EXCEPTION 'DIRECT_ORDER_FINANCIAL_UPDATE_FORBIDDEN: لا يمكن تعديل الحالة أو المبالغ المالية أو المندوب مباشرة — استخدم دوال النظام المعتمدة';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

-- 3. AUD-09a: Revoke authenticated SELECT on restaurants.owner_id (matching anon restriction)
DO $$
DECLARE
  v_cols TEXT;
BEGIN
  SELECT string_agg(quote_ident(column_name), ', ' ORDER BY ordinal_position)
  INTO v_cols
  FROM information_schema.columns
  WHERE table_schema = 'public'
    AND table_name = 'restaurants'
    AND column_name <> 'owner_id';

  IF v_cols IS NOT NULL THEN
    REVOKE SELECT ON public.restaurants FROM PUBLIC, anon, authenticated;
    EXECUTE format('GRANT SELECT (%s) ON public.restaurants TO anon, authenticated', v_cols);
  END IF;
END $$;

-- 4. AUD-09b: Scope public_read_* policies to active restaurants only
DROP POLICY IF EXISTS "public_read_categories" ON public.categories;
CREATE POLICY "public_read_categories" ON public.categories
  FOR SELECT USING (
    is_active = true
    AND EXISTS (SELECT 1 FROM public.restaurants r WHERE r.id = restaurant_id AND r.is_active = true)
  );

DROP POLICY IF EXISTS "public_read_active_delivery_zones" ON public.delivery_zones;
CREATE POLICY "public_read_active_delivery_zones" ON public.delivery_zones
  FOR SELECT USING (
    is_active = true
    AND EXISTS (SELECT 1 FROM public.restaurants r WHERE r.id = restaurant_id AND r.is_active = true)
  );

DROP POLICY IF EXISTS pa_public_read ON public.product_attributes;
CREATE POLICY pa_public_read ON public.product_attributes
  FOR SELECT USING (
    is_active = true
    AND EXISTS (SELECT 1 FROM public.restaurants r WHERE r.id = restaurant_id AND r.is_active = true)
  );

DROP POLICY IF EXISTS pav_public_read ON public.product_attribute_values;
CREATE POLICY pav_public_read ON public.product_attribute_values
  FOR SELECT USING (
    is_active = true
    AND EXISTS (SELECT 1 FROM public.restaurants r WHERE r.id = restaurant_id AND r.is_active = true)
  );

DROP POLICY IF EXISTS ptal_public_read ON public.product_template_attribute_lines;
CREATE POLICY ptal_public_read ON public.product_template_attribute_lines
  FOR SELECT USING (
    is_active = true
    AND EXISTS (SELECT 1 FROM public.restaurants r WHERE r.id = restaurant_id AND r.is_active = true)
  );

DROP POLICY IF EXISTS ptav_public_read ON public.product_template_attribute_values;
CREATE POLICY ptav_public_read ON public.product_template_attribute_values
  FOR SELECT USING (
    ptav_active = true
    AND EXISTS (SELECT 1 FROM public.restaurants r WHERE r.id = restaurant_id AND r.is_active = true)
  );

-- 5. AUD-09c: Fix get_storefront_bundle fallback (only fallback when p_restaurant_ref is empty)
CREATE OR REPLACE FUNCTION public.get_storefront_bundle(
  p_restaurant_ref TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ref TEXT := btrim(COALESCE(p_restaurant_ref, ''));
  v_rest public.restaurants%ROWTYPE;
  v_rid UUID;
BEGIN
  IF v_ref ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    SELECT *
      INTO v_rest
      FROM public.restaurants
     WHERE id = v_ref::uuid AND is_active = true
     LIMIT 1;
  END IF;

  IF v_rest.id IS NULL AND v_ref <> '' THEN
    SELECT *
      INTO v_rest
      FROM public.restaurants
     WHERE lower(slug) = lower(v_ref) AND is_active = true
     LIMIT 1;
  END IF;

  IF v_rest.id IS NULL AND v_ref = '' THEN
    SELECT *
      INTO v_rest
      FROM public.restaurants
     WHERE is_active = true
     ORDER BY created_at ASC
     LIMIT 1;
  END IF;

  IF v_rest.id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'STORE_NOT_FOUND');
  END IF;

  v_rid := v_rest.id;

  RETURN jsonb_build_object(
    'ok', true,
    'restaurant', jsonb_build_object(
      'id', v_rest.id,
      'slug', v_rest.slug,
      'name', v_rest.name,
      'phone', v_rest.phone,
      'address', v_rest.address,
      'currency_code', COALESCE(v_rest.currency_code, 'LYD'),
      'whatsapp_phone', v_rest.whatsapp_phone,
      'theme_config', COALESCE(v_rest.theme_config, '{}'::jsonb),
      'is_active', v_rest.is_active
    ),
    'products', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'id', p.id, 'restaurant_id', p.restaurant_id, 'category_id', p.category_id,
        'name', p.name, 'slug', p.slug, 'description', p.description,
        'images', p.images, 'size_guide', p.size_guide,
        'base_price', p.base_price, 'compare_at_price', p.compare_at_price,
        'is_active', p.is_active, 'sort_order', p.sort_order
      ) ORDER BY p.sort_order ASC, p.created_at ASC)
      FROM (
        SELECT id, restaurant_id, category_id, name, slug, description,
               images, size_guide, base_price, compare_at_price,
               is_active, sort_order, created_at
        FROM public.products
        WHERE restaurant_id = v_rid AND is_active = true
        ORDER BY sort_order ASC, created_at ASC
        LIMIT 200
      ) p
    ), '[]'::jsonb),
    'attributes', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'id', a.id, 'restaurant_id', a.restaurant_id, 'name', a.name,
        'create_variant', a.create_variant, 'display_type', a.display_type,
        'sequence', a.sequence, 'is_active', a.is_active
      ) ORDER BY a.sequence ASC, a.id ASC)
      FROM (
        SELECT id, restaurant_id, name, create_variant, display_type, sequence, is_active
        FROM public.product_attributes
        WHERE restaurant_id = v_rid AND is_active = true
        ORDER BY sequence ASC, id ASC
        LIMIT 50
      ) a
    ), '[]'::jsonb),
    'values', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'id', av.id, 'restaurant_id', av.restaurant_id, 'attribute_id', av.attribute_id,
        'name', av.name, 'html_color', av.html_color, 'image_url', av.image_url,
        'default_extra_price', av.default_extra_price, 'is_custom', av.is_custom,
        'sequence', av.sequence, 'is_active', av.is_active
      ) ORDER BY av.sequence ASC, av.id ASC)
      FROM (
        SELECT id, restaurant_id, attribute_id, name, html_color, image_url,
               default_extra_price, is_custom, sequence, is_active
        FROM public.product_attribute_values
        WHERE restaurant_id = v_rid AND is_active = true
        ORDER BY sequence ASC, id ASC
        LIMIT 500
      ) av
    ), '[]'::jsonb),
    'lines', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'id', l.id, 'restaurant_id', l.restaurant_id, 'product_id', l.product_id,
        'attribute_id', l.attribute_id, 'sequence', l.sequence, 'is_active', l.is_active
      ) ORDER BY l.sequence ASC, l.id ASC)
      FROM (
        SELECT id, restaurant_id, product_id, attribute_id, sequence, is_active
        FROM public.product_template_attribute_lines
        WHERE restaurant_id = v_rid AND is_active = true
        ORDER BY sequence ASC, id ASC
        LIMIT 1000
      ) l
    ), '[]'::jsonb),
    'ptavs', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'id', pt.id, 'restaurant_id', pt.restaurant_id, 'product_id', pt.product_id,
        'attribute_line_id', pt.attribute_line_id, 'attribute_id', pt.attribute_id,
        'attribute_value_id', pt.attribute_value_id, 'price_extra', pt.price_extra,
        'ptav_active', pt.ptav_active
      ))
      FROM (
        SELECT id, restaurant_id, product_id, attribute_line_id, attribute_id,
               attribute_value_id, price_extra, ptav_active
        FROM public.product_template_attribute_values
        WHERE restaurant_id = v_rid AND ptav_active = true
        ORDER BY id ASC
        LIMIT 2000
      ) pt
    ), '[]'::jsonb),
    'exclusions', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'id', ex.id, 'restaurant_id', ex.restaurant_id, 'product_id', ex.product_id,
        'ptav_id', ex.ptav_id, 'excluded_ptav_ids', ex.excluded_ptav_ids
      ))
      FROM (
        SELECT id, restaurant_id, product_id, ptav_id, excluded_ptav_ids
        FROM public.product_attribute_exclusions
        WHERE restaurant_id = v_rid
        ORDER BY id ASC
        LIMIT 500
      ) ex
    ), '[]'::jsonb),
    'variants', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'id', v.id, 'product_id', v.product_id, 'restaurant_id', v.restaurant_id,
        'sku', v.sku, 'barcode', v.barcode, 'size', v.size, 'color', v.color,
        'color_hex', v.color_hex, 'combination_indices', v.combination_indices,
        'price', v.price, 'stock_qty', GREATEST(0, v.stock_qty),
        'is_active', v.is_active, 'sort_order', v.sort_order
      ) ORDER BY v.sort_order ASC, v.id ASC)
      FROM (
        SELECT id, product_id, restaurant_id, sku, barcode, size, color,
               color_hex, combination_indices, price, stock_qty, is_active, sort_order
        FROM public.product_variants
        WHERE restaurant_id = v_rid AND is_active = true
        ORDER BY sort_order ASC, id ASC
        LIMIT 1000
      ) v
    ), '[]'::jsonb),
    'zones', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'id', z.id, 'restaurant_id', z.restaurant_id, 'name', z.name,
        'fee', z.fee, 'free_threshold', z.free_threshold, 'min_order', z.min_order,
        'eta_mins', z.eta_mins, 'is_active', z.is_active, 'sort_order', z.sort_order
      ) ORDER BY z.sort_order ASC, z.name ASC)
      FROM (
        SELECT id, restaurant_id, name, fee, free_threshold, min_order,
               eta_mins, is_active, sort_order
        FROM public.delivery_zones
        WHERE restaurant_id = v_rid AND is_active = true
        ORDER BY sort_order ASC, name ASC
        LIMIT 100
      ) z
    ), '[]'::jsonb)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_storefront_bundle(TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_storefront_bundle(TEXT) TO anon, authenticated;

-- 6. AUD-09d: Prevent global DoS bucket when _extract_trusted_client_ip() is NULL
CREATE OR REPLACE FUNCTION public._rate_limit_client_fp(p_scope TEXT DEFAULT '')
RETURNS TEXT
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ip  TEXT;
  v_hdr JSONB := '{}'::jsonb;
  v_ua  TEXT := '';
BEGIN
  v_ip := public._extract_trusted_client_ip();
  IF v_ip IS NOT NULL AND btrim(v_ip) <> '' THEN
    RETURN 'ip:' || substr(md5(v_ip), 1, 16);
  END IF;

  BEGIN
    v_hdr := COALESCE(NULLIF(current_setting('request.headers', true), '')::jsonb, '{}'::jsonb);
  EXCEPTION WHEN OTHERS THEN
    v_hdr := '{}'::jsonb;
  END;
  v_ua := COALESCE(v_hdr->>'user-agent', '');
  RETURN 'fp:' || substr(md5(v_ua || '|' || COALESCE(p_scope, '')), 1, 16);
END;
$$;

REVOKE ALL ON FUNCTION public._rate_limit_client_fp(TEXT) FROM PUBLIC;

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
  v_code   TEXT := upper(btrim(COALESCE(p_tracking_code, '')));
  v_rl_key TEXT;
  v_ord    RECORD;
  v_items  JSONB;
BEGIN
  IF p_restaurant_id IS NULL OR char_length(v_code) < 4 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'يرجى إدخال كود تتبع صحيح');
  END IF;

  v_rl_key := 'track_order:' || p_restaurant_id::text || ':' || public._rate_limit_client_fp(v_code);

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
  v_rest      RECORD;
  v_courier   RECORD;
  v_token     TEXT;
  v_fp        TEXT;
BEGIN
  v_fp := public._rate_limit_client_fp(lower(trim(COALESCE(p_slug, ''))) || '|' || regexp_replace(COALESCE(p_phone, ''), '[^0-9]', '', 'g'));

  IF NOT public.enforce_rpc_rate_limit(
    'courier_login:' || v_fp,
    15,
    60
  ) THEN
    RETURN jsonb_build_object(
      'ok', false,
      'error', 'محاولات تسجيل دخول كثيرة من نفس الشبكة. يرجى المحاولة بعد دقيقة.'
    );
  END IF;

  IF NOT public.enforce_rpc_rate_limit(
    'courier_login:store:' || substr(md5(lower(trim(COALESCE(p_slug, '')))), 1, 16),
    60,
    60
  ) THEN
    RETURN jsonb_build_object(
      'ok', false,
      'error', 'محاولات تسجيل دخول كثيرة على هذا الفرع. يرجى المحاولة بعد دقيقة.'
    );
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

REVOKE ALL ON FUNCTION public.courier_login(TEXT, TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.courier_login(TEXT, TEXT, TEXT) TO anon, authenticated;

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
  v_code       TEXT := upper(btrim(COALESCE(p_code, '')));
  v_promo      public.promo_codes%ROWTYPE;
  v_discount   NUMERIC(15,3) := 0;
  v_fp         TEXT;
  v_today      DATE := (now() AT TIME ZONE 'Africa/Tripoli')::date;
BEGIN
  v_fp := public._rate_limit_client_fp(v_code);

  IF NOT public.enforce_rpc_rate_limit(
    'validate_promo_code:' || COALESCE(p_restaurant_id::text, 'none') || ':' || v_fp,
    20,
    60
  ) THEN
    RETURN jsonb_build_object(
      'ok', false,
      'error', 'تم تجاوز الحد المسموح للتحقق من أكواد الخصم. يرجى المحاولة بعد دقيقة.'
    );
  END IF;

  IF v_code = '' THEN
    RETURN jsonb_build_object('ok', false, 'error', 'يرجى إدخال كود الخصم');
  END IF;

  SELECT * INTO v_promo
  FROM public.promo_codes
  WHERE restaurant_id = p_restaurant_id
    AND upper(code) = v_code
    AND is_active = true
  LIMIT 1;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'كود الخصم غير صالح أو غير نشط');
  END IF;

  IF v_promo.expires_at IS NOT NULL AND v_promo.expires_at < v_today THEN
    RETURN jsonb_build_object('ok', false, 'error', 'انتهت صلاحية كود الخصم');
  END IF;

  IF v_promo.max_uses IS NOT NULL AND v_promo.used_count >= v_promo.max_uses THEN
    RETURN jsonb_build_object('ok', false, 'error', 'تم استنفاد الحد الأقصى لاستخدام هذا الكوبون');
  END IF;

  IF COALESCE(p_subtotal, 0) < COALESCE(v_promo.min_order_amount, 0) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'الحد الأدنى للطلب لهذا الكوبون هو ' || v_promo.min_order_amount || ' د.ل');
  END IF;

  IF v_promo.discount_type = 'percent' THEN
    v_discount := LEAST(COALESCE(p_subtotal, 0), ROUND(COALESCE(p_subtotal, 0) * (v_promo.discount_value / 100.0), 3));
  ELSIF v_promo.discount_type = 'fixed' THEN
    v_discount := LEAST(COALESCE(p_subtotal, 0), ROUND(v_promo.discount_value, 3));
  END IF;

  RETURN jsonb_build_object(
    'ok', true,
    'promo_id', v_promo.id,
    'code', v_promo.code,
    'discount_type', v_promo.discount_type,
    'discount_value', v_promo.discount_value,
    'discount_amount', v_discount,
    'free_delivery', (v_promo.discount_type = 'free_delivery')
  );
END;
$$;

REVOKE ALL ON FUNCTION public.validate_promo_code(UUID, TEXT, NUMERIC) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.validate_promo_code(UUID, TEXT, NUMERIC) TO anon, authenticated;


-- 3b. AUD-09a helper: Resolve authenticated user's ownership without exposing restaurants.owner_id
CREATE OR REPLACE FUNCTION public.resolve_my_restaurant_role(
  p_target_ref TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid  UUID := auth.uid();
  v_ref  TEXT := btrim(COALESCE(p_target_ref, ''));
  v_rest public.restaurants%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'is_owner', false);
  END IF;

  IF v_ref ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    SELECT *
      INTO v_rest
      FROM public.restaurants
     WHERE id = v_ref::uuid
     LIMIT 1;
  ELSIF v_ref <> '' THEN
    SELECT *
      INTO v_rest
      FROM public.restaurants
     WHERE lower(slug) = lower(v_ref)
     LIMIT 1;
  END IF;

  IF v_rest.id IS NULL AND v_ref = '' THEN
    SELECT *
      INTO v_rest
      FROM public.restaurants
     WHERE owner_id = v_uid
     ORDER BY created_at ASC
     LIMIT 1;
  END IF;

  IF v_rest.id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'is_owner', false);
  END IF;

  RETURN jsonb_build_object(
    'ok', true,
    'restaurant_id', v_rest.id,
    'restaurant_name', v_rest.name,
    'store_slug', v_rest.slug,
    'is_active', v_rest.is_active,
    'is_owner', (v_rest.owner_id = v_uid)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.resolve_my_restaurant_role(TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.resolve_my_restaurant_role(TEXT) TO authenticated;

COMMIT;
