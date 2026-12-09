-- ============================================================================
-- Migration 052: v8.4.0-P1 Fashion Merchandising Schema, Hierarchical Categories,
--                Brands, Storefront Visibility & Cloud Bundle Sync
-- ============================================================================
-- Idempotent migration (safe to run multiple times).
-- Implements ADR-01 (Brands), ADR-02 (2-Level Category Tree),
-- ADR-03 (Visibility & Merchandising Flags), ADR-05 (Fashion Product Metadata),
-- and upgrades public.get_storefront_bundle() to return categories, brands,
-- and visibility-filtered products/variants without exposing any cost columns.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. ADR-01: BRANDS TABLE (public.brands)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.brands (
  id            UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  name          TEXT NOT NULL,
  slug          TEXT NOT NULL,
  logo_url      TEXT,
  description   TEXT,
  is_own_brand  BOOLEAN NOT NULL DEFAULT false,
  sort_order    INTEGER NOT NULL DEFAULT 0,
  is_active     BOOLEAN NOT NULL DEFAULT true,
  created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (restaurant_id, slug)
);

CREATE UNIQUE INDEX IF NOT EXISTS idx_brands_restaurant_name_ci
  ON public.brands (restaurant_id, lower(btrim(name)));

CREATE INDEX IF NOT EXISTS idx_brands_restaurant_active_sort
  ON public.brands (restaurant_id, sort_order, name)
  WHERE is_active = true;

ALTER TABLE public.brands ENABLE ROW LEVEL SECURITY;

GRANT SELECT ON public.brands TO anon, authenticated;
GRANT INSERT, UPDATE, DELETE ON public.brands TO authenticated;

DROP POLICY IF EXISTS public_read_brands ON public.brands;
CREATE POLICY public_read_brands ON public.brands
  FOR SELECT
  USING (
    is_active = true
    AND EXISTS (
      SELECT 1 FROM public.restaurants r
      WHERE r.id = restaurant_id AND r.is_active = true
    )
  );

DROP POLICY IF EXISTS staff_read_brands ON public.brands;
CREATE POLICY staff_read_brands ON public.brands
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager', 'cashier']));

DROP POLICY IF EXISTS managers_insert_brands ON public.brands;
CREATE POLICY managers_insert_brands ON public.brands
  FOR INSERT TO authenticated
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

DROP POLICY IF EXISTS managers_update_brands ON public.brands;
CREATE POLICY managers_update_brands ON public.brands
  FOR UPDATE TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']))
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

DROP POLICY IF EXISTS managers_delete_brands ON public.brands;
CREATE POLICY managers_delete_brands ON public.brands
  FOR DELETE TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

-- ----------------------------------------------------------------------------
-- 2. ADR-02: HIERARCHICAL CATEGORIES (2-LEVEL TREE WITH CYCLE & DEPTH GUARD)
-- ----------------------------------------------------------------------------
ALTER TABLE public.categories
  ADD COLUMN IF NOT EXISTS parent_id   UUID REFERENCES public.categories(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS level       SMALLINT NOT NULL DEFAULT 1,
  ADD COLUMN IF NOT EXISTS slug        TEXT,
  ADD COLUMN IF NOT EXISTS image_url   TEXT,
  ADD COLUMN IF NOT EXISTS icon_key    TEXT,
  ADD COLUMN IF NOT EXISTS show_in_nav BOOLEAN NOT NULL DEFAULT true;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.categories'::regclass
      AND conname = 'categories_level_check'
  ) THEN
    ALTER TABLE public.categories
      ADD CONSTRAINT categories_level_check CHECK (level IN (1, 2));
  END IF;
END $$;

-- Backfill slug for any existing rows
UPDATE public.categories
   SET slug = lower(regexp_replace(btrim(name), '\s+', '-', 'g')) || '-' || substr(id::text, 1, 6)
 WHERE slug IS NULL OR btrim(slug) = '';

-- Allow same sub-category name under different parent categories
ALTER TABLE public.categories
  DROP CONSTRAINT IF EXISTS categories_restaurant_id_name_key;

CREATE UNIQUE INDEX IF NOT EXISTS idx_categories_restaurant_parent_name_ci
  ON public.categories (
    restaurant_id,
    COALESCE(parent_id, '00000000-0000-0000-0000-000000000000'::uuid),
    lower(btrim(name))
  );

CREATE INDEX IF NOT EXISTS idx_categories_restaurant_parent_sort
  ON public.categories (restaurant_id, parent_id, sort_order, id)
  WHERE is_active = true;

-- Hierarchy guard trigger: max 2 levels, same tenant, no cycles
CREATE OR REPLACE FUNCTION public._guard_category_hierarchy()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_parent public.categories%ROWTYPE;
BEGIN
  IF NEW.slug IS NULL OR btrim(NEW.slug) = '' THEN
    NEW.slug := lower(regexp_replace(btrim(COALESCE(NEW.name, 'cat')), '\s+', '-', 'g'))
                || '-' || substr(COALESCE(NEW.id, gen_random_uuid())::text, 1, 6);
  END IF;

  IF NEW.parent_id IS NULL THEN
    NEW.level := 1;
    RETURN NEW;
  END IF;

  IF NEW.id IS NOT NULL AND NEW.parent_id = NEW.id THEN
    RAISE EXCEPTION 'INVALID_CATEGORY_HIERARCHY: لا يمكن ربط القسم بنفسه كقسم أب';
  END IF;

  SELECT * INTO v_parent
    FROM public.categories
   WHERE id = NEW.parent_id
   LIMIT 1;

  IF v_parent.id IS NULL THEN
    RAISE EXCEPTION 'INVALID_CATEGORY_HIERARCHY: القسم الأب غير موجود';
  END IF;

  IF v_parent.restaurant_id <> NEW.restaurant_id THEN
    RAISE EXCEPTION 'INVALID_CATEGORY_HIERARCHY: القسم الأب لا ينتمي لنفس المتجر';
  END IF;

  IF v_parent.parent_id IS NOT NULL OR v_parent.level >= 2 THEN
    RAISE EXCEPTION 'INVALID_CATEGORY_HIERARCHY: العمق الأقصى المسموح للأقسام هو مستويان فقط (رئيسي ← فرعي)';
  END IF;

  -- Prevent turning a level-1 category that already has children into a level-2 child
  IF TG_OP = 'UPDATE' AND EXISTS (
    SELECT 1 FROM public.categories c WHERE c.parent_id = NEW.id
  ) THEN
    RAISE EXCEPTION 'INVALID_CATEGORY_HIERARCHY: لا يمكن تحويل قسم رئيسي يحتوي على أقسام فرعية إلى قسم فرعي';
  END IF;

  NEW.level := 2;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_categories_hierarchy_guard ON public.categories;
CREATE TRIGGER trg_categories_hierarchy_guard
  BEFORE INSERT OR UPDATE OF parent_id, level, restaurant_id, slug
  ON public.categories
  FOR EACH ROW
  EXECUTE FUNCTION public._guard_category_hierarchy();

-- Tighten categories RLS: cashier read-only, owner/manager write
DROP POLICY IF EXISTS "staff_manage_categories" ON public.categories;
DROP POLICY IF EXISTS staff_read_categories ON public.categories;
DROP POLICY IF EXISTS managers_insert_categories ON public.categories;
DROP POLICY IF EXISTS managers_update_categories ON public.categories;
DROP POLICY IF EXISTS managers_delete_categories ON public.categories;

CREATE POLICY staff_read_categories ON public.categories
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager', 'cashier']));

CREATE POLICY managers_insert_categories ON public.categories
  FOR INSERT TO authenticated
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

CREATE POLICY managers_update_categories ON public.categories
  FOR UPDATE TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']))
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

CREATE POLICY managers_delete_categories ON public.categories
  FOR DELETE TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

-- ----------------------------------------------------------------------------
-- 3. ADR-03 & ADR-05: PRODUCTS VISIBILITY, MERCHANDISING FLAGS & FASHION META
-- ----------------------------------------------------------------------------
ALTER TABLE public.products
  ADD COLUMN IF NOT EXISTS brand_id           UUID REFERENCES public.brands(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS show_in_storefront BOOLEAN NOT NULL DEFAULT true,
  ADD COLUMN IF NOT EXISTS is_featured        BOOLEAN NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS is_new             BOOLEAN NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS is_on_sale         BOOLEAN NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS short_description  TEXT,
  ADD COLUMN IF NOT EXISTS fabric_type        TEXT,
  ADD COLUMN IF NOT EXISTS care_instructions  TEXT,
  ADD COLUMN IF NOT EXISTS display_mode       TEXT NOT NULL DEFAULT 'portrait';

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.products'::regclass
      AND conname = 'products_display_mode_check'
  ) THEN
    ALTER TABLE public.products
      ADD CONSTRAINT products_display_mode_check
      CHECK (display_mode IN ('portrait', 'cutout', 'editorial'));
  END IF;
END $$;

CREATE INDEX IF NOT EXISTS idx_products_brand_id
  ON public.products (brand_id);

CREATE INDEX IF NOT EXISTS idx_products_storefront_visible
  ON public.products (restaurant_id, sort_order, created_at)
  WHERE is_active = true AND show_in_storefront = true;

-- Enforce show_in_storefront = true for anon/public storefront reads
DROP POLICY IF EXISTS public_read_active_products ON public.products;
CREATE POLICY public_read_active_products ON public.products
  FOR SELECT
  USING (
    is_active = true
    AND show_in_storefront = true
    AND EXISTS (
      SELECT 1 FROM public.restaurants r
      WHERE r.id = restaurant_id AND r.is_active = true
    )
  );

-- Re-grant non-cost column SELECT on public.products to anon & authenticated
-- (protects against column-level REVOKE from migration 016 if cost_price exists)
DO $$
DECLARE
  v_p_cols TEXT;
BEGIN
  SELECT string_agg(quote_ident(column_name), ', ' ORDER BY ordinal_position)
    INTO v_p_cols
    FROM information_schema.columns
   WHERE table_schema = 'public'
     AND table_name = 'products'
     AND column_name NOT IN ('cost_price', 'moving_avg_cost');

  IF v_p_cols IS NOT NULL THEN
    EXECUTE 'REVOKE SELECT ON public.products FROM anon, authenticated';
    EXECUTE format('GRANT SELECT (%s) ON public.products TO anon, authenticated', v_p_cols);
  END IF;
END $$;

-- ----------------------------------------------------------------------------
-- 4. UPGRADE public.get_storefront_bundle() WITH CATEGORIES, BRANDS & FLAGS
-- ----------------------------------------------------------------------------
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
    'categories', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'id', c.id,
        'restaurant_id', c.restaurant_id,
        'parent_id', c.parent_id,
        'level', c.level,
        'name', c.name,
        'slug', c.slug,
        'image_url', c.image_url,
        'icon_key', c.icon_key,
        'backdrop_key', c.backdrop_key,
        'show_in_nav', c.show_in_nav,
        'sort_order', c.sort_order,
        'is_active', c.is_active
      ) ORDER BY c.level ASC, c.sort_order ASC, c.id ASC)
      FROM (
        SELECT id, restaurant_id, parent_id, level, name, slug,
               image_url, icon_key, backdrop_key, show_in_nav, sort_order, is_active
        FROM public.categories
        WHERE restaurant_id = v_rid AND is_active = true
        ORDER BY level ASC, sort_order ASC, id ASC
        LIMIT 200
      ) c
    ), '[]'::jsonb),
    'brands', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'id', b.id,
        'restaurant_id', b.restaurant_id,
        'name', b.name,
        'slug', b.slug,
        'logo_url', b.logo_url,
        'description', b.description,
        'is_own_brand', b.is_own_brand,
        'sort_order', b.sort_order,
        'is_active', b.is_active
      ) ORDER BY b.sort_order ASC, b.name ASC)
      FROM (
        SELECT id, restaurant_id, name, slug, logo_url, description,
               is_own_brand, sort_order, is_active
        FROM public.brands
        WHERE restaurant_id = v_rid AND is_active = true
        ORDER BY sort_order ASC, name ASC
        LIMIT 200
      ) b
    ), '[]'::jsonb),
    'products', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'id', p.id, 'restaurant_id', p.restaurant_id,
        'category_id', p.category_id, 'brand_id', p.brand_id,
        'name', p.name, 'slug', p.slug,
        'description', p.description, 'short_description', p.short_description,
        'fabric_type', p.fabric_type, 'care_instructions', p.care_instructions,
        'display_mode', p.display_mode,
        'images', p.images, 'size_guide', p.size_guide,
        'base_price', p.base_price, 'compare_at_price', p.compare_at_price,
        'show_in_storefront', p.show_in_storefront,
        'is_featured', p.is_featured, 'is_new', p.is_new, 'is_on_sale', p.is_on_sale,
        'is_active', p.is_active, 'sort_order', p.sort_order
      ) ORDER BY p.sort_order ASC, p.created_at ASC)
      FROM (
        SELECT id, restaurant_id, category_id, brand_id, name, slug,
               description, short_description, fabric_type, care_instructions, display_mode,
               images, size_guide, base_price, compare_at_price,
               show_in_storefront, is_featured, is_new, is_on_sale,
               is_active, sort_order, created_at
        FROM public.products
        WHERE restaurant_id = v_rid
          AND is_active = true
          AND show_in_storefront = true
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
        SELECT pv.id, pv.product_id, pv.restaurant_id, pv.sku, pv.barcode,
               pv.size, pv.color, pv.color_hex, pv.combination_indices,
               pv.price, pv.stock_qty, pv.is_active, pv.sort_order
        FROM public.product_variants pv
        INNER JOIN public.products pr ON pr.id = pv.product_id
        WHERE pv.restaurant_id = v_rid
          AND pv.is_active = true
          AND pr.is_active = true
          AND pr.show_in_storefront = true
        ORDER BY pv.sort_order ASC, pv.id ASC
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

-- ----------------------------------------------------------------------------
-- 5. ADMIN ATOMIC RPCs FOR CATEGORIES & BRANDS (OWNER / MANAGER RBAC)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.upsert_store_category(
  p_restaurant_id UUID,
  p_category_id   UUID DEFAULT NULL,
  p_parent_id     UUID DEFAULT NULL,
  p_name          TEXT DEFAULT NULL,
  p_slug          TEXT DEFAULT NULL,
  p_image_url     TEXT DEFAULT NULL,
  p_icon_key      TEXT DEFAULT NULL,
  p_backdrop_key  TEXT DEFAULT 'cream',
  p_show_in_nav   BOOLEAN DEFAULT true,
  p_sort_order    INTEGER DEFAULT 0,
  p_is_active     BOOLEAN DEFAULT true
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_name TEXT := btrim(COALESCE(p_name, ''));
  v_row  public.categories%ROWTYPE;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: إدارة الأقسام متاحة للمالك والمدير فقط';
  END IF;

  IF v_name = '' THEN
    RAISE EXCEPTION 'INVALID_INPUT: اسم القسم مطلوب';
  END IF;

  IF p_image_url IS NOT NULL AND p_image_url ~* '^data:image/' THEN
    RAISE EXCEPTION 'INVALID_IMAGE: يُمنع حفظ صور Base64 في قاعدة البيانات';
  END IF;

  IF p_category_id IS NOT NULL THEN
    UPDATE public.categories
       SET parent_id    = p_parent_id,
           name         = v_name,
           slug         = COALESCE(NULLIF(btrim(p_slug), ''), slug),
           image_url    = p_image_url,
           icon_key     = p_icon_key,
           backdrop_key = COALESCE(NULLIF(btrim(p_backdrop_key), ''), backdrop_key),
           show_in_nav  = COALESCE(p_show_in_nav, true),
           sort_order   = LEAST(GREATEST(COALESCE(p_sort_order, 0), -32768), 32767)::smallint,
           is_active    = COALESCE(p_is_active, true)
     WHERE id = p_category_id
       AND restaurant_id = p_restaurant_id
     RETURNING * INTO v_row;

    IF v_row.id IS NULL THEN
      RAISE EXCEPTION 'NOT_FOUND: القسم المطلوب تعديله غير موجود';
    END IF;
  ELSE
    INSERT INTO public.categories (
      restaurant_id, parent_id, name, slug, image_url, icon_key,
      backdrop_key, show_in_nav, sort_order, is_active
    )
    VALUES (
      p_restaurant_id, p_parent_id, v_name, NULLIF(btrim(COALESCE(p_slug, '')), ''),
      p_image_url, p_icon_key, COALESCE(NULLIF(btrim(p_backdrop_key), ''), 'cream'),
      COALESCE(p_show_in_nav, true), LEAST(GREATEST(COALESCE(p_sort_order, 0), -32768), 32767)::smallint, COALESCE(p_is_active, true)
    )
    RETURNING * INTO v_row;
  END IF;

  RETURN jsonb_build_object(
    'ok', true,
    'category', jsonb_build_object(
      'id', v_row.id,
      'restaurant_id', v_row.restaurant_id,
      'parent_id', v_row.parent_id,
      'level', v_row.level,
      'name', v_row.name,
      'slug', v_row.slug,
      'image_url', v_row.image_url,
      'icon_key', v_row.icon_key,
      'backdrop_key', v_row.backdrop_key,
      'show_in_nav', v_row.show_in_nav,
      'sort_order', v_row.sort_order,
      'is_active', v_row.is_active
    )
  );
END;
$$;

REVOKE ALL ON FUNCTION public.upsert_store_category(UUID, UUID, UUID, TEXT, TEXT, TEXT, TEXT, TEXT, BOOLEAN, INTEGER, BOOLEAN) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.upsert_store_category(UUID, UUID, UUID, TEXT, TEXT, TEXT, TEXT, TEXT, BOOLEAN, INTEGER, BOOLEAN) TO authenticated;

CREATE OR REPLACE FUNCTION public.upsert_store_brand(
  p_restaurant_id UUID,
  p_brand_id      UUID DEFAULT NULL,
  p_name          TEXT DEFAULT NULL,
  p_slug          TEXT DEFAULT NULL,
  p_logo_url      TEXT DEFAULT NULL,
  p_description   TEXT DEFAULT NULL,
  p_is_own_brand  BOOLEAN DEFAULT false,
  p_sort_order    INTEGER DEFAULT 0,
  p_is_active     BOOLEAN DEFAULT true
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_name TEXT := btrim(COALESCE(p_name, ''));
  v_slug TEXT := btrim(COALESCE(p_slug, ''));
  v_row  public.brands%ROWTYPE;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: إدارة البراندات متاحة للمالك والمدير فقط';
  END IF;

  IF v_name = '' THEN
    RAISE EXCEPTION 'INVALID_INPUT: اسم البراند مطلوب';
  END IF;

  IF p_logo_url IS NOT NULL AND p_logo_url ~* '^data:image/' THEN
    RAISE EXCEPTION 'INVALID_IMAGE: يُمنع حفظ صور Base64 في قاعدة البيانات';
  END IF;

  IF v_slug = '' THEN
    v_slug := lower(regexp_replace(v_name, '\s+', '-', 'g')) || '-' || substr(gen_random_uuid()::text, 1, 6);
  END IF;

  IF p_brand_id IS NOT NULL THEN
    UPDATE public.brands
       SET name         = v_name,
           slug         = COALESCE(NULLIF(btrim(p_slug), ''), slug),
           logo_url     = p_logo_url,
           description  = p_description,
           is_own_brand = COALESCE(p_is_own_brand, false),
           sort_order   = LEAST(GREATEST(COALESCE(p_sort_order, 0), -32768), 32767)::smallint,
           is_active    = COALESCE(p_is_active, true),
           updated_at   = now()
     WHERE id = p_brand_id
       AND restaurant_id = p_restaurant_id
     RETURNING * INTO v_row;

    IF v_row.id IS NULL THEN
      RAISE EXCEPTION 'NOT_FOUND: البراند المطلوب تعديله غير موجود';
    END IF;
  ELSE
    INSERT INTO public.brands (
      restaurant_id, name, slug, logo_url, description,
      is_own_brand, sort_order, is_active
    )
    VALUES (
      p_restaurant_id, v_name, v_slug, p_logo_url, p_description,
      COALESCE(p_is_own_brand, false), COALESCE(p_sort_order, 0), COALESCE(p_is_active, true)
    )
    RETURNING * INTO v_row;
  END IF;

  RETURN jsonb_build_object(
    'ok', true,
    'brand', jsonb_build_object(
      'id', v_row.id,
      'restaurant_id', v_row.restaurant_id,
      'name', v_row.name,
      'slug', v_row.slug,
      'logo_url', v_row.logo_url,
      'description', v_row.description,
      'is_own_brand', v_row.is_own_brand,
      'sort_order', v_row.sort_order,
      'is_active', v_row.is_active
    )
  );
END;
$$;

REVOKE ALL ON FUNCTION public.upsert_store_brand(UUID, UUID, TEXT, TEXT, TEXT, TEXT, BOOLEAN, INTEGER, BOOLEAN) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.upsert_store_brand(UUID, UUID, TEXT, TEXT, TEXT, TEXT, BOOLEAN, INTEGER, BOOLEAN) TO authenticated;
