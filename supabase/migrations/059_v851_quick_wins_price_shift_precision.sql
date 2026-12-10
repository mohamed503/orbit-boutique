-- ============================================================================
-- Migration 059: v8.5.1 Quick Wins (post-v8.5.0 audit)
--   F-05: create_draft_order — catalogue price is authoritative for variant
--         lines; a different unit_price needs owner/manager (or a trusted
--         server call with auth.uid() IS NULL) and is written to audit_logs
--         (action DRAFT_CREATE, reason marks the override).
--   F-04: order_payments / customer_payments — take FOR SHARE on the cashier
--         shift row before linking a payment, and reject closed shifts.
--         close_cashier_shift() takes FOR UPDATE on the same row, so a sale
--         can no longer commit into a shift whose totals were already summed.
--   F-09: product_variants.price_extra NUMERIC(10,2) -> NUMERIC(15,3), and
--         resolve_or_create_dynamic_variant() keeps 3 dp (was NUMERIC(10,2)).
--         Recreates v_ai_variants (depends on the column) and restores the
--         ai_readonly_executor grant that 053 dropped when it recreated it.
-- Idempotent: safe to re-apply.
-- ============================================================================

BEGIN;

-- ----------------------------------------------------------------------------
-- F-09 (part 1): widen product_variants.price_extra to LYD 3 dp
-- ----------------------------------------------------------------------------
DROP VIEW IF EXISTS public.v_ai_variants;

ALTER TABLE public.product_variants
  ALTER COLUMN price_extra TYPE NUMERIC(15,3);

CREATE OR REPLACE VIEW public.v_ai_variants AS
SELECT pv.id,
    pv.restaurant_id,
    pv.product_id,
    pv.sku,
    pv.barcode,
    pv.size,
    pv.color,
    pv.color_hex,
    pv.price,
    pv.price_extra,
    pv.cost_price,
    pv.moving_avg_cost,
    pv.stock_qty,
    pv.reserved_qty,
    GREATEST(pv.stock_qty - COALESCE(pv.reserved_qty, 0), 0) AS available_qty,
    pv.reorder_level,
    pv.is_active,
    pv.is_dynamic,
    pv.created_at,
    pv.updated_at
   FROM public.product_variants pv
  WHERE pv.restaurant_id = NULLIF(current_setting('app.ai_restaurant_id'::text, true), ''::text)::uuid;

REVOKE ALL ON public.v_ai_variants FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.v_ai_variants TO service_role;

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'ai_readonly_executor') THEN
    EXECUTE 'GRANT SELECT ON public.v_ai_variants TO ai_readonly_executor';
  END IF;
END;
$$;

-- ----------------------------------------------------------------------------
-- F-09 (part 2): resolve_or_create_dynamic_variant keeps 3 dp price_extra
-- (body identical to 028 except v_price_extra NUMERIC(15,3))
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.resolve_or_create_dynamic_variant(
  p_product_id UUID,
  p_ptav_ids   UUID[]
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_prod           RECORD;
  v_expected_lines INTEGER := 0;
  v_dynamic_lines  INTEGER := 0;
  v_matched_lines  INTEGER := 0;
  v_variant_ids    UUID[];
  v_indices        TEXT;
  v_variant_id     UUID;
  v_price_extra    NUMERIC(15,3);
BEGIN
  IF p_product_id IS NULL OR p_ptav_ids IS NULL OR cardinality(p_ptav_ids) = 0 THEN
    RAISE EXCEPTION 'Attribute values are required';
  END IF;

  IF NOT public.enforce_rpc_rate_limit('resolve_dynamic_var:' || p_product_id::text, 30, 60) THEN
    RAISE EXCEPTION 'RATE_LIMIT_EXCEEDED: يرجى الانتظار قليلاً قبل المحاولة مجدداً';
  END IF;

  IF public.is_combination_excluded(p_product_id, p_ptav_ids) THEN
    RAISE EXCEPTION 'Selected attribute combination is excluded for this product';
  END IF;

  SELECT p.id, p.restaurant_id, p.base_price, COALESCE(NULLIF(p.slug, ''), left(p.id::text, 8)) AS code_prefix
  INTO v_prod
  FROM public.products p
  JOIN public.restaurants r ON r.id = p.restaurant_id
  WHERE p.id = p_product_id AND p.is_active = true AND r.is_active = true
  FOR UPDATE OF p;

  IF v_prod.id IS NULL THEN
    RAISE EXCEPTION 'Active product not found';
  END IF;

  SELECT
    COUNT(*)::INTEGER,
    COUNT(*) FILTER (WHERE pa.create_variant = 'dynamic')::INTEGER
  INTO v_expected_lines, v_dynamic_lines
  FROM public.product_template_attribute_lines ptal
  JOIN public.product_attributes pa ON pa.id = ptal.attribute_id
  WHERE ptal.product_id = p_product_id
    AND ptal.is_active = true
    AND pa.is_active = true
    AND pa.create_variant IN ('always', 'dynamic');

  IF v_expected_lines = 0 THEN
    RAISE EXCEPTION 'INVALID_VARIANT_COMBINATION: هذا المنتج لا يدعم التركيبات الديناميكية';
  END IF;

  SELECT
    array_agg(ptav.id ORDER BY ptav.id),
    COUNT(DISTINCT ptav.attribute_line_id)::INTEGER
  INTO v_variant_ids, v_matched_lines
  FROM public.product_template_attribute_values ptav
  JOIN public.product_template_attribute_lines ptal ON ptal.id = ptav.attribute_line_id
  JOIN public.product_attributes pa ON pa.id = ptal.attribute_id
  WHERE ptav.product_id = p_product_id
    AND ptav.ptav_active = true
    AND ptal.is_active = true
    AND pa.is_active = true
    AND ptav.id = ANY(p_ptav_ids)
    AND pa.create_variant IN ('always', 'dynamic');

  IF v_variant_ids IS NULL
     OR v_matched_lines <> v_expected_lines
     OR cardinality(v_variant_ids) <> v_expected_lines THEN
    RAISE EXCEPTION 'INVALID_VARIANT_COMBINATION: يجب تحديد كافة خصائص المنتج الصالحة';
  END IF;

  v_indices := public.build_combination_indices(v_variant_ids);

  SELECT id INTO v_variant_id
  FROM public.product_variants
  WHERE product_id = p_product_id AND combination_indices = v_indices;

  IF v_variant_id IS NOT NULL THEN
    RETURN v_variant_id;
  END IF;

  IF v_dynamic_lines = 0 THEN
    RAISE EXCEPTION 'VARIANT_NOT_FOUND: التركيبة المحددة غير متوفرة لهذا المنتج';
  END IF;

  SELECT COALESCE(SUM(price_extra), 0) INTO v_price_extra
  FROM public.product_template_attribute_values
  WHERE id = ANY(v_variant_ids);

  INSERT INTO public.product_variants (
    product_id, restaurant_id, sku, combination_indices,
    price_extra, price, stock_qty, is_active, is_dynamic
  )
  VALUES (
    p_product_id, v_prod.restaurant_id,
    upper(v_prod.code_prefix) || '-DYN-' || upper(substr(md5(v_indices), 1, 6)),
    v_indices, v_price_extra, GREATEST(0, v_prod.base_price + v_price_extra),
    999, true, true
  )
  RETURNING id INTO v_variant_id;

  INSERT INTO public.product_variant_ptav_rel (variant_id, ptav_id)
  SELECT v_variant_id, x FROM unnest(v_variant_ids) AS x
  ON CONFLICT DO NOTHING;

  RETURN v_variant_id;
END;
$$;
REVOKE ALL ON FUNCTION public.resolve_or_create_dynamic_variant(UUID, UUID[]) FROM PUBLIC, anon, authenticated;

-- ----------------------------------------------------------------------------
-- F-04: serialize payment-to-shift linking against close_cashier_shift()
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.guard_payment_shift_open()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_status TEXT;
BEGIN
  IF NEW.shift_id IS NULL THEN
    RETURN NEW;
  END IF;
  IF TG_OP = 'UPDATE' AND NEW.shift_id IS NOT DISTINCT FROM OLD.shift_id THEN
    RETURN NEW;
  END IF;

  -- FOR SHARE blocks while close_cashier_shift() holds FOR UPDATE, then
  -- re-reads the committed status; close in turn waits for this txn.
  SELECT cs.status INTO v_status
  FROM public.cashier_shifts cs
  WHERE cs.id = NEW.shift_id
    AND cs.restaurant_id = NEW.restaurant_id
  FOR SHARE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'SHIFT_NOT_FOUND: الوردية المحددة غير موجودة في هذا المتجر';
  END IF;
  IF v_status <> 'open' THEN
    RAISE EXCEPTION 'SHIFT_NOT_OPEN: لا يمكن ربط مبيعات أو تحصيلات بوردية كاشير مغلقة';
  END IF;

  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.guard_payment_shift_open() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_order_payments_shift_open ON public.order_payments;
CREATE TRIGGER trg_order_payments_shift_open
  BEFORE INSERT OR UPDATE OF shift_id ON public.order_payments
  FOR EACH ROW EXECUTE FUNCTION public.guard_payment_shift_open();

DROP TRIGGER IF EXISTS trg_customer_payments_shift_open ON public.customer_payments;
CREATE TRIGGER trg_customer_payments_shift_open
  BEFORE INSERT OR UPDATE OF shift_id ON public.customer_payments
  FOR EACH ROW EXECUTE FUNCTION public.guard_payment_shift_open();

-- ----------------------------------------------------------------------------
-- F-05: create_draft_order — catalogue price is authoritative
-- (body identical to 057 except the price resolution and the audit entry)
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

  -- Trusted server calls (auth.uid() IS NULL) and owner/manager may override price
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
      v_unit_price := ROUND(COALESCE((v_item->>'unit_price')::NUMERIC, 0), 3);
      v_prod_name  := COALESCE(NULLIF(btrim(COALESCE(v_item->>'dish_name', '')), ''), 'صنف');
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

  -- Every price override or discount on a draft is traceable
  -- (action must stay inside audit_logs_action_check from 057)
  IF jsonb_array_length(v_overrides) > 0 OR v_discount > 0 THEN
    PERFORM public._write_audit_log(
      p_restaurant_id,
      'orders',
      v_order_id,
      'DRAFT_CREATE',
      NULL,
      jsonb_build_object(
        'price_overrides', v_overrides,
        'discount_amount', v_discount,
        'subtotal_amount', v_subtotal
      ),
      'Draft order created with manual price override or discount (F-05)'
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
