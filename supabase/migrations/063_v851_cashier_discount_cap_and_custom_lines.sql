-- ============================================================================
-- Migration 063: v8.5.1 Quick Wins — cashier discount cap & free-priced lines
--   F-14: restaurants.cashier_max_discount_pct NUMERIC(5,2) (0..100, default 0)
--         is the highest order-level discount a cashier may give, as a % of
--         the order subtotal. Only the store owner may change it
--         (set_cashier_discount_policy + a column guard trigger, so a manager
--         cannot raise it through a direct REST update either). Every change
--         is audited by the existing trg_v85_audit_restaurants (SETTINGS_UPDATE).
--   F-14: create_draft_order — a cashier discount above the cap is rejected
--         (DISCOUNT_LIMIT_EXCEEDED); owner/manager and trusted server calls
--         (auth.uid() IS NULL) are not capped. Discount auditing is unchanged.
--   F-15: create_draft_order — order lines without variant_id (free-priced
--         custom lines) need owner/manager or a trusted server call, same rule
--         as the F-05 price override; allowed ones are written to audit_logs.
--   create_odoo_store_order (storefront + manual/POS orders) takes no free
--   discount (only owner-configured promo codes) and requires a variant on
--   every line, so it needs no change.
-- Idempotent: safe to re-apply.
-- ============================================================================

BEGIN;

-- ----------------------------------------------------------------------------
-- F-14 (part 1): the owner's cap
-- ----------------------------------------------------------------------------
ALTER TABLE public.restaurants
  ADD COLUMN IF NOT EXISTS cashier_max_discount_pct NUMERIC(5,2) NOT NULL DEFAULT 0;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'restaurants_cashier_max_discount_pct_check'
      AND conrelid = 'public.restaurants'::regclass
  ) THEN
    ALTER TABLE public.restaurants
      ADD CONSTRAINT restaurants_cashier_max_discount_pct_check
      CHECK (cashier_max_discount_pct >= 0 AND cashier_max_discount_pct <= 100);
  END IF;
END;
$$;

COMMENT ON COLUMN public.restaurants.cashier_max_discount_pct IS
  'v8.5.1 F-14: max order-level discount a cashier may give, % of subtotal (owner only).';

-- restaurants uses column-level grants (031/033): staff may read the cap, the
-- storefront (anon) may not; there is no direct UPDATE grant on purpose, the
-- owner changes it through set_cashier_discount_policy().
GRANT SELECT (cashier_max_discount_pct) ON public.restaurants TO authenticated;

-- Owner-only column guard: managers may update other store settings directly
-- (staff_manager_update_restaurants), but not the cashier discount cap.
CREATE OR REPLACE FUNCTION public.guard_cashier_discount_policy()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.cashier_max_discount_pct IS DISTINCT FROM OLD.cashier_max_discount_pct
     AND (SELECT auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(NEW.id, ARRAY['owner']) THEN
    RAISE EXCEPTION 'DISCOUNT_POLICY_OWNER_ONLY: تعديل الحد الأقصى لخصم الكاشير متاح لمالك المتجر فقط';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.guard_cashier_discount_policy() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_restaurants_cashier_discount_policy ON public.restaurants;
CREATE TRIGGER trg_restaurants_cashier_discount_policy
  BEFORE UPDATE OF cashier_max_discount_pct ON public.restaurants
  FOR EACH ROW EXECUTE FUNCTION public.guard_cashier_discount_policy();

CREATE OR REPLACE FUNCTION public.set_cashier_discount_policy(
  p_restaurant_id    UUID,
  p_max_discount_pct NUMERIC
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_pct NUMERIC(5,2);
  v_old NUMERIC(5,2);
BEGIN
  IF (SELECT auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner']) THEN
    RAISE EXCEPTION 'DISCOUNT_POLICY_OWNER_ONLY: تعديل الحد الأقصى لخصم الكاشير متاح لمالك المتجر فقط';
  END IF;

  IF p_max_discount_pct IS NULL OR p_max_discount_pct < 0 OR p_max_discount_pct > 100 THEN
    RAISE EXCEPTION 'INVALID_DISCOUNT_PCT: نسبة الخصم القصوى يجب أن تكون بين 0 و 100';
  END IF;
  v_pct := ROUND(p_max_discount_pct, 2);

  SELECT cashier_max_discount_pct INTO v_old
  FROM public.restaurants
  WHERE id = p_restaurant_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'STORE_NOT_FOUND: المتجر غير موجود';
  END IF;

  -- trg_v85_audit_restaurants records the change as SETTINGS_UPDATE
  UPDATE public.restaurants
  SET cashier_max_discount_pct = v_pct
  WHERE id = p_restaurant_id
    AND cashier_max_discount_pct IS DISTINCT FROM v_pct;

  RETURN jsonb_build_object(
    'ok', true,
    'restaurant_id', p_restaurant_id,
    'previous_pct', v_old,
    'cashier_max_discount_pct', v_pct
  );
END;
$$;
REVOKE ALL ON FUNCTION public.set_cashier_discount_policy(UUID, NUMERIC) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_cashier_discount_policy(UUID, NUMERIC) TO authenticated, service_role;

-- ----------------------------------------------------------------------------
-- F-14 + F-15: create_draft_order
-- (body identical to 059 except the custom-line rule, the discount cap and the
--  extra audit fields)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.create_draft_order(
  p_restaurant_id   UUID,
  p_items           JSONB,
  p_customer_name   TEXT DEFAULT NULL,
  p_customer_phone  TEXT DEFAULT NULL,
  p_order_type      TEXT DEFAULT 'store_delivery',
  p_payment_method  TEXT DEFAULT 'cash',
  p_delivery_fee    NUMERIC DEFAULT 0,
  p_discount_amount NUMERIC DEFAULT 0,
  p_general_notes   TEXT DEFAULT ''
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_order_id      UUID := gen_random_uuid();
  v_tracking_code TEXT := 'DRAFT-' || UPPER(substr(replace(gen_random_uuid()::TEXT, '-', ''), 1, 8));
  v_item          JSONB;
  v_variant_id    UUID;
  v_var           RECORD;
  v_prod_name     TEXT;
  v_qty           INTEGER;
  v_unit_price    NUMERIC(12,3);
  v_catalog_price NUMERIC(12,3);
  v_can_override  BOOLEAN;
  v_overrides     JSONB := '[]'::jsonb;
  v_custom_lines  JSONB := '[]'::jsonb;
  v_max_pct       NUMERIC(5,2);
  v_max_discount  NUMERIC(15,3);
  v_subtotal      NUMERIC(15,3) := 0;
  v_delivery      NUMERIC(15,3) := GREATEST(0, ROUND(COALESCE(p_delivery_fee, 0), 3));
  v_discount      NUMERIC(15,3) := GREATEST(0, ROUND(COALESCE(p_discount_amount, 0), 3));
  v_total         NUMERIC(15,3) := 0;
  v_items_clean   JSONB := '[]'::jsonb;
  v_order_type    TEXT := COALESCE(NULLIF(btrim(p_order_type), ''), 'store_delivery');
BEGIN
  IF (SELECT auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager', 'cashier']) THEN
    RAISE EXCEPTION 'FORBIDDEN: إنشاء مسودة طلب يتطلب صلاحية موظف مخوّل';
  END IF;

  -- Trusted server calls (auth.uid() IS NULL) and owner/manager may override
  -- price, add free-priced custom lines and exceed the cashier discount cap
  v_can_override := (SELECT auth.uid()) IS NULL
                    OR public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']);

  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'DRAFT_ITEMS_REQUIRED: يجب إضافة صنف واحد على الأقل لإنشاء مسودة طلب';
  END IF;

  IF v_order_type NOT IN ('dine_in', 'takeaway_mobile', 'takeaway_counter', 'store_delivery') THEN
    RAISE EXCEPTION 'INVALID_ORDER_TYPE: نوع الطلب غير صالح (%)', v_order_type;
  END IF;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_items) LOOP
    v_qty := COALESCE((v_item->>'quantity')::INTEGER, 0);
    IF v_qty <= 0 THEN
      RAISE EXCEPTION 'INVALID_ITEM_QTY: كمية الصنف يجب أن تكون أكبر من صفر';
    END IF;

    v_variant_id := NULLIF(btrim(COALESCE(v_item->>'variant_id', '')), '')::UUID;
    IF v_variant_id IS NOT NULL THEN
      SELECT pv.*, p.name AS product_name
      INTO v_var
      FROM public.product_variants pv
      LEFT JOIN public.products p ON p.id = pv.product_id
      WHERE pv.id = v_variant_id
        AND pv.restaurant_id = p_restaurant_id;

      IF NOT FOUND THEN
        RAISE EXCEPTION 'VARIANT_NOT_FOUND: الصنف غير موجود في هذا المتجر (%)', v_variant_id;
      END IF;

      v_catalog_price := ROUND(COALESCE(v_var.price, 0), 3);
      IF NULLIF(btrim(COALESCE(v_item->>'unit_price', '')), '') IS NULL THEN
        v_unit_price := v_catalog_price;
      ELSE
        v_unit_price := ROUND((v_item->>'unit_price')::NUMERIC, 3);
        IF v_unit_price <> v_catalog_price THEN
          IF NOT v_can_override THEN
            RAISE EXCEPTION 'PRICE_OVERRIDE_FORBIDDEN: تعديل سعر الصنف (% بدلاً من % د.ل) يتطلب صلاحية المالك أو المدير',
              v_unit_price, v_catalog_price;
          END IF;
          v_overrides := v_overrides || jsonb_build_array(jsonb_build_object(
            'variant_id', v_variant_id,
            'catalog_price', v_catalog_price,
            'unit_price', v_unit_price,
            'quantity', v_qty
          ));
        END IF;
      END IF;
      v_prod_name  := COALESCE(NULLIF(btrim(COALESCE(v_item->>'dish_name', '')), ''), v_var.product_name, v_var.sku, 'صنف');
    ELSE
      -- F-15: a line without a catalogue variant has no authoritative price
      IF NOT v_can_override THEN
        RAISE EXCEPTION 'CUSTOM_LINE_FORBIDDEN: إضافة سطر حر بسعر يدوي (بدون صنف من الكتالوج) يتطلب صلاحية المالك أو المدير';
      END IF;
      v_unit_price := ROUND(COALESCE((v_item->>'unit_price')::NUMERIC, 0), 3);
      v_prod_name  := COALESCE(NULLIF(btrim(COALESCE(v_item->>'dish_name', '')), ''), 'صنف');
      v_custom_lines := v_custom_lines || jsonb_build_array(jsonb_build_object(
        'dish_name', v_prod_name,
        'unit_price', v_unit_price,
        'quantity', v_qty
      ));
    END IF;

    IF v_unit_price < 0 THEN
      RAISE EXCEPTION 'INVALID_UNIT_PRICE: سعر الوحدة لا يمكن أن يكون سالباً';
    END IF;

    v_subtotal := ROUND(v_subtotal + (v_unit_price * v_qty), 3);
    v_items_clean := v_items_clean || jsonb_build_array(jsonb_build_object(
      'variant_id', v_variant_id,
      'dish_name', v_prod_name,
      'unit_price', v_unit_price,
      'quantity', v_qty,
      'item_note', COALESCE(v_item->>'item_note', '')
    ));
  END LOOP;

  IF v_discount > v_subtotal THEN
    v_discount := v_subtotal;
  END IF;

  -- F-14: cashier discount cap (owner-set % of subtotal)
  SELECT COALESCE(r.cashier_max_discount_pct, 0) INTO v_max_pct
  FROM public.restaurants r
  WHERE r.id = p_restaurant_id;
  v_max_pct := COALESCE(v_max_pct, 0);

  IF v_discount > 0 AND NOT v_can_override THEN
    v_max_discount := ROUND(v_subtotal * v_max_pct / 100, 3);
    IF v_discount > v_max_discount THEN
      RAISE EXCEPTION 'DISCOUNT_LIMIT_EXCEEDED: الخصم المطلوب (% د.ل) يتجاوز الحد المسموح للكاشير (% من المجموع = % د.ل)، ويتطلب موافقة المالك أو المدير',
        v_discount, (trim_scale(v_max_pct)::TEXT || '%'), v_max_discount;
    END IF;
  END IF;

  v_total := ROUND(GREATEST(0, v_subtotal - v_discount + v_delivery), 3);

  INSERT INTO public.orders (
    id, restaurant_id, display_number, cycle_number, tracking_code,
    order_type, source_channel,
    customer_name, customer_phone, general_notes,
    delivery_fee, discount_amount, payment_method, payment_status,
    status, subtotal_amount, total_amount, items_json
  )
  VALUES (
    v_order_id, p_restaurant_id, NULL, 1, v_tracking_code,
    v_order_type, 'cashier_companion',
    NULLIF(btrim(COALESCE(p_customer_name, '')), ''),
    NULLIF(btrim(COALESCE(p_customer_phone, '')), ''),
    COALESCE(p_general_notes, ''),
    v_delivery, v_discount, COALESCE(NULLIF(btrim(p_payment_method), ''), 'cash'), 'unpaid',
    'draft', v_subtotal, v_total, v_items_clean
  );

  FOR v_item IN SELECT * FROM jsonb_array_elements(v_items_clean) LOOP
    INSERT INTO public.order_items (
      restaurant_id, order_id, variant_id, dish_name,
      unit_price, quantity, item_note, unit_cost_snapshot
    )
    VALUES (
      p_restaurant_id,
      v_order_id,
      NULLIF(v_item->>'variant_id', '')::UUID,
      v_item->>'dish_name',
      (v_item->>'unit_price')::NUMERIC,
      (v_item->>'quantity')::SMALLINT,
      COALESCE(v_item->>'item_note', ''),
      0
    );
  END LOOP;

  -- Every price override, free-priced line or discount on a draft is traceable
  -- (action must stay inside audit_logs_action_check from 057)
  IF jsonb_array_length(v_overrides) > 0
     OR jsonb_array_length(v_custom_lines) > 0
     OR v_discount > 0 THEN
    PERFORM public._write_audit_log(
      p_restaurant_id,
      'orders',
      v_order_id,
      'DRAFT_CREATE',
      NULL,
      jsonb_build_object(
        'price_overrides', v_overrides,
        'custom_lines', v_custom_lines,
        'discount_amount', v_discount,
        'subtotal_amount', v_subtotal,
        'cashier_max_discount_pct', v_max_pct,
        'discount_above_cashier_cap',
          v_discount > ROUND(v_subtotal * v_max_pct / 100, 3)
      ),
      'Draft order created with manual price override, custom line or discount (F-05/F-14/F-15)'
    );
  END IF;

  RETURN jsonb_build_object(
    'ok', true,
    'order_id', v_order_id,
    'status', 'draft',
    'display_number', NULL,
    'tracking_code', v_tracking_code,
    'subtotal_amount', v_subtotal,
    'discount_amount', v_discount,
    'delivery_fee', v_delivery,
    'total_amount', v_total
  );
END;
$$;

REVOKE ALL ON FUNCTION public.create_draft_order(UUID, JSONB, TEXT, TEXT, TEXT, TEXT, NUMERIC, NUMERIC, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_draft_order(UUID, JSONB, TEXT, TEXT, TEXT, TEXT, NUMERIC, NUMERIC, TEXT) TO authenticated, service_role;

COMMIT;
