-- ============================================================================
-- Orbit Suite — Migration 004 (S01): Security Hardening & Constraint Fixes
-- 1) Column-level SELECT grant for anon on new public product_variants columns
--    (keeps cost_price & reorder_level strictly hidden from anon).
-- 2) Enforces ON DELETE RESTRICT on order_items.variant_id (replaces SET NULL).
-- 3) Adds rate limiting & explicit REVOKE/GRANT on Migration 001 RPCs.
-- 4) Restores rate limiting on public.track_order while keeping PII redaction.
-- ============================================================================

BEGIN;

-- ----------------------------------------------------------------------------
-- 1. COLUMN-LEVEL SECURITY ON product_variants (Hide cost_price & reorder_level)
-- ----------------------------------------------------------------------------
REVOKE ALL ON public.product_variants FROM anon;
GRANT SELECT (
  id, product_id, restaurant_id, sku, barcode, combination_indices,
  size, color, color_hex, price, price_extra, image_url,
  stock_qty, is_active, is_dynamic, sort_order, created_at, updated_at
) ON public.product_variants TO anon;

-- ----------------------------------------------------------------------------
-- 2. ENFORCE ON DELETE RESTRICT ON order_items.variant_id
--    (store.sql:1140 created ON DELETE SET NULL, causing 001:171 IF NOT EXISTS to skip)
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_con RECORD;
BEGIN
  FOR v_con IN
    SELECT con.conname
    FROM pg_constraint con
    JOIN pg_attribute att
      ON att.attrelid = con.conrelid
     AND att.attnum = ANY(con.conkey)
    WHERE con.conrelid = 'public.order_items'::regclass
      AND con.contype = 'f'
      AND att.attname = 'variant_id'
  LOOP
    EXECUTE format('ALTER TABLE public.order_items DROP CONSTRAINT %I', v_con.conname);
  END LOOP;
END $$;

ALTER TABLE public.order_items
  ADD CONSTRAINT fk_order_items_variant_restrict
  FOREIGN KEY (variant_id) REFERENCES public.product_variants(id) ON DELETE RESTRICT;

-- ----------------------------------------------------------------------------
-- 3. HARDEN resolve_or_create_dynamic_variant WITH RATE LIMIT & ACTIVE STORE CHECK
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
  v_prod        RECORD;
  v_variant_ids UUID[];
  v_indices     TEXT;
  v_variant_id  UUID;
  v_price_extra NUMERIC(10,2);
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

  SELECT array_agg(ptav.id) INTO v_variant_ids
  FROM public.product_template_attribute_values ptav
  JOIN public.product_attributes pa ON pa.id = ptav.attribute_id
  WHERE ptav.product_id = p_product_id
    AND ptav.ptav_active = true
    AND ptav.id = ANY(p_ptav_ids)
    AND pa.create_variant IN ('always', 'dynamic');

  v_indices := public.build_combination_indices(v_variant_ids);

  SELECT id INTO v_variant_id
  FROM public.product_variants
  WHERE product_id = p_product_id AND combination_indices = v_indices;

  IF v_variant_id IS NOT NULL THEN
    RETURN v_variant_id;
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

-- Explicit least-privilege EXECUTE grants for Migration 001 RPCs
REVOKE ALL ON FUNCTION public.calculate_combination_price(UUID, UUID[]) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.calculate_combination_price(UUID, UUID[]) TO anon, authenticated;

REVOKE ALL ON FUNCTION public.resolve_or_create_dynamic_variant(UUID, UUID[]) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.resolve_or_create_dynamic_variant(UUID, UUID[]) TO anon, authenticated;

REVOKE ALL ON FUNCTION public.sync_product_variants(UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.sync_product_variants(UUID) TO authenticated;

REVOKE ALL ON FUNCTION public.safe_delete_or_archive_variant(UUID, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.safe_delete_or_archive_variant(UUID, TEXT) TO authenticated;

-- ----------------------------------------------------------------------------
-- 4. RESTORE RATE LIMITING IN track_order WHILE KEEPING PII REDACTION
--    (store.sql:821 accidentally dropped enforce_rpc_rate_limit from core.sql:865)
-- ----------------------------------------------------------------------------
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

  IF NOT public.enforce_rpc_rate_limit('track_order:' || lower(trim(p_restaurant_slug)), 60, 60) THEN
    RAISE EXCEPTION 'RATE_LIMIT_EXCEEDED' USING ERRCODE = 'P0001';
  END IF;

  RETURN QUERY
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
END;
$$;

REVOKE ALL ON FUNCTION public.track_order(TEXT, TEXT, INTEGER) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.track_order(TEXT, TEXT, INTEGER) TO anon, authenticated;

COMMIT;
