-- ============================================================================
-- Migration 022: Safe Row LIMIT Caps on get_storefront_bundle (V6-3.2)
-- ============================================================================
-- Bounds every collection aggregated by public.get_storefront_bundle so the
-- storefront RPC can never return an unbounded payload as catalog/zones grow:
--   - products:   LIMIT 200
--   - variants:   LIMIT 1000
--   - zones:      LIMIT 100
--   - attributes: LIMIT 50
--   - values:     LIMIT 500
--   - lines:      LIMIT 1000
--   - ptavs:      LIMIT 2000
--   - exclusions: LIMIT 500
-- Preserves all returned JSONB keys, net stock_qty without double-deducting
-- reserved_qty (from 013), and strict zero-cost-leak projection.
-- ============================================================================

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
  v_rest RECORD;
  v_rid UUID;
BEGIN
  IF v_ref ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    SELECT id, slug, name, phone, address, currency_code, whatsapp_phone, theme_config, is_active
      INTO v_rest
      FROM public.restaurants
     WHERE id = v_ref::uuid AND is_active = true
     LIMIT 1;
  END IF;

  IF v_rest.id IS NULL AND v_ref <> '' THEN
    SELECT id, slug, name, phone, address, currency_code, whatsapp_phone, theme_config, is_active
      INTO v_rest
      FROM public.restaurants
     WHERE lower(slug) = lower(v_ref) AND is_active = true
     LIMIT 1;
  END IF;

  IF v_rest.id IS NULL THEN
    SELECT id, slug, name, phone, address, currency_code, whatsapp_phone, theme_config, is_active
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
