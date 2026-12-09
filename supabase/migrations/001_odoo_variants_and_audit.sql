-- ============================================================================
-- Orbit Suite — Phase 1 Migration: Odoo 18 Product Variants Engine + Audit Log
-- Compatible with: supabase/core.sql + supabase/store.sql (Supabase / Postgres 15+)
-- Reference Architecture: odoo/odoo (18.0) addons/product/models/*
-- ============================================================================

BEGIN;

-- ----------------------------------------------------------------------------
-- 1. PRODUCT ATTRIBUTES (Odoo: product.attribute)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.product_attributes (
  id             UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id  UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  name           TEXT NOT NULL,
  create_variant TEXT NOT NULL DEFAULT 'always'
                 CHECK (create_variant IN ('always', 'dynamic', 'no_variant')),
  display_type   TEXT NOT NULL DEFAULT 'pills'
                 CHECK (display_type IN ('radio', 'pills', 'select', 'color', 'multi')),
  sequence       SMALLINT NOT NULL DEFAULT 20,
  is_active      BOOLEAN NOT NULL DEFAULT true,
  created_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
  -- Odoo 18 SQL constraint: multi-checkbox cannot create SKU variants
  CONSTRAINT check_multi_checkbox_no_variant
    CHECK (display_type <> 'multi' OR create_variant = 'no_variant'),
  UNIQUE (restaurant_id, name)
);

CREATE INDEX IF NOT EXISTS idx_product_attributes_restaurant
  ON public.product_attributes (restaurant_id, sequence)
  WHERE is_active = true;

-- ----------------------------------------------------------------------------
-- 2. PRODUCT ATTRIBUTE VALUES (Odoo: product.attribute.value)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.product_attribute_values (
  id                  UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id       UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  attribute_id        UUID NOT NULL REFERENCES public.product_attributes(id) ON DELETE CASCADE,
  name                TEXT NOT NULL,
  html_color          TEXT NOT NULL DEFAULT '',
  image_url           TEXT NOT NULL DEFAULT '',
  default_extra_price NUMERIC(10,2) NOT NULL DEFAULT 0,
  is_custom           BOOLEAN NOT NULL DEFAULT false,
  sequence            SMALLINT NOT NULL DEFAULT 10,
  is_active           BOOLEAN NOT NULL DEFAULT true,
  created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (attribute_id, name)
);

CREATE INDEX IF NOT EXISTS idx_product_attr_values_attr
  ON public.product_attribute_values (attribute_id, sequence)
  WHERE is_active = true;

CREATE INDEX IF NOT EXISTS idx_product_attr_values_restaurant
  ON public.product_attribute_values (restaurant_id);

-- ----------------------------------------------------------------------------
-- 3. PRODUCT TEMPLATE ATTRIBUTE LINES (Odoo: product.template.attribute.line)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.product_template_attribute_lines (
  id            UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  product_id    UUID NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  attribute_id  UUID NOT NULL REFERENCES public.product_attributes(id) ON DELETE RESTRICT,
  sequence      SMALLINT NOT NULL DEFAULT 10,
  is_active     BOOLEAN NOT NULL DEFAULT true,
  created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (product_id, attribute_id)
);

CREATE INDEX IF NOT EXISTS idx_ptal_product
  ON public.product_template_attribute_lines (product_id, sequence)
  WHERE is_active = true;

CREATE INDEX IF NOT EXISTS idx_ptal_attribute
  ON public.product_template_attribute_lines (attribute_id);

CREATE INDEX IF NOT EXISTS idx_ptal_restaurant
  ON public.product_template_attribute_lines (restaurant_id);

-- ----------------------------------------------------------------------------
-- 4. PRODUCT TEMPLATE ATTRIBUTE VALUES — PTAV (Odoo: product.template.attribute.value)
--    Holds per-product price_extra and ptav_active archival flag
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.product_template_attribute_values (
  id                 UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id      UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  product_id         UUID NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  attribute_line_id  UUID NOT NULL REFERENCES public.product_template_attribute_lines(id) ON DELETE CASCADE,
  attribute_id       UUID NOT NULL REFERENCES public.product_attributes(id) ON DELETE RESTRICT,
  attribute_value_id UUID NOT NULL REFERENCES public.product_attribute_values(id) ON DELETE RESTRICT,
  price_extra        NUMERIC(10,2) NOT NULL DEFAULT 0,
  ptav_active        BOOLEAN NOT NULL DEFAULT true,
  created_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
  -- Odoo 18 constraint: each value defined only once per attribute line
  CONSTRAINT attribute_value_unique UNIQUE (attribute_line_id, attribute_value_id)
);

CREATE INDEX IF NOT EXISTS idx_ptav_product_active
  ON public.product_template_attribute_values (product_id, attribute_id)
  WHERE ptav_active = true;

CREATE INDEX IF NOT EXISTS idx_ptav_line
  ON public.product_template_attribute_values (attribute_line_id);

CREATE INDEX IF NOT EXISTS idx_ptav_attr_val
  ON public.product_template_attribute_values (attribute_value_id);

CREATE INDEX IF NOT EXISTS idx_ptav_restaurant
  ON public.product_template_attribute_values (restaurant_id);

-- ----------------------------------------------------------------------------
-- 5. PRODUCT ATTRIBUTE EXCLUSIONS (Odoo: product.template.attribute.exclusion)
--    Forbids impossible combinations (e.g. Gold + XXL)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.product_attribute_exclusions (
  id                UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id     UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  product_id        UUID NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  ptav_id           UUID NOT NULL REFERENCES public.product_template_attribute_values(id) ON DELETE CASCADE,
  excluded_ptav_ids UUID[] NOT NULL DEFAULT '{}',
  created_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT check_exclusions_non_empty CHECK (cardinality(excluded_ptav_ids) > 0)
);

CREATE INDEX IF NOT EXISTS idx_pae_product
  ON public.product_attribute_exclusions (product_id);

CREATE INDEX IF NOT EXISTS idx_pae_ptav
  ON public.product_attribute_exclusions (ptav_id);

CREATE INDEX IF NOT EXISTS idx_pae_restaurant
  ON public.product_attribute_exclusions (restaurant_id);

-- ----------------------------------------------------------------------------
-- 6. EXTEND product_variants (Odoo: product.product) + M2M PTAV Relation
-- ----------------------------------------------------------------------------
ALTER TABLE public.product_variants
  ADD COLUMN IF NOT EXISTS barcode             TEXT,
  ADD COLUMN IF NOT EXISTS combination_indices TEXT NOT NULL DEFAULT '',
  ADD COLUMN IF NOT EXISTS price_extra         NUMERIC(10,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS image_url           TEXT NOT NULL DEFAULT '',
  ADD COLUMN IF NOT EXISTS reorder_level       INTEGER NOT NULL DEFAULT 5 CHECK (reorder_level >= 0),
  ADD COLUMN IF NOT EXISTS is_dynamic          BOOLEAN NOT NULL DEFAULT false;

-- O(1) unique lookup by (product_id, combination_indices) for Odoo combinations
CREATE UNIQUE INDEX IF NOT EXISTS uq_product_variants_combination
  ON public.product_variants (product_id, combination_indices)
  WHERE combination_indices <> '';

-- Unique barcode per store when provided
CREATE UNIQUE INDEX IF NOT EXISTS uq_product_variants_barcode
  ON public.product_variants (restaurant_id, barcode)
  WHERE barcode IS NOT NULL AND barcode <> '';

CREATE TABLE IF NOT EXISTS public.product_variant_ptav_rel (
  variant_id UUID NOT NULL REFERENCES public.product_variants(id) ON DELETE CASCADE,
  ptav_id    UUID NOT NULL REFERENCES public.product_template_attribute_values(id) ON DELETE RESTRICT,
  PRIMARY KEY (variant_id, ptav_id)
);

CREATE INDEX IF NOT EXISTS idx_pv_ptav_rel_ptav
  ON public.product_variant_ptav_rel (ptav_id);

-- ----------------------------------------------------------------------------
-- 7. EXTEND order_items for Variant SKU + no_variant + is_custom values
-- ----------------------------------------------------------------------------
ALTER TABLE public.order_items
  ADD COLUMN IF NOT EXISTS variant_id          UUID REFERENCES public.product_variants(id) ON DELETE RESTRICT,
  ADD COLUMN IF NOT EXISTS no_variant_ptav_ids UUID[] NOT NULL DEFAULT '{}',
  ADD COLUMN IF NOT EXISTS custom_values       JSONB NOT NULL DEFAULT '{}'::jsonb;

CREATE INDEX IF NOT EXISTS idx_order_items_variant
  ON public.order_items (variant_id)
  WHERE variant_id IS NOT NULL;

-- ----------------------------------------------------------------------------
-- 8. IMMUTABLE AUDIT LOGS (Who changed price / canceled order / settled COD)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.audit_logs (
  id            UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  actor_user_id UUID DEFAULT auth.uid(),
  entity_table  TEXT NOT NULL,
  entity_id     UUID,
  action        TEXT NOT NULL CHECK (action IN ('INSERT', 'UPDATE', 'DELETE', 'ARCHIVE', 'SETTLE_COD', 'RETURN')),
  old_data      JSONB,
  new_data      JSONB,
  reason        TEXT NOT NULL DEFAULT '',
  created_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_audit_logs_restaurant_created
  ON public.audit_logs (restaurant_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_audit_logs_entity
  ON public.audit_logs (entity_table, entity_id);

-- Immutability guard: prevent UPDATE or DELETE on audit_logs
CREATE OR REPLACE FUNCTION public.prevent_audit_log_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  RAISE EXCEPTION 'audit_logs is append-only and cannot be modified or deleted';
END;
$$;

DROP TRIGGER IF EXISTS trg_audit_logs_immutable ON public.audit_logs;
CREATE TRIGGER trg_audit_logs_immutable
  BEFORE UPDATE OR DELETE ON public.audit_logs
  FOR EACH ROW EXECUTE FUNCTION public.prevent_audit_log_mutation();

-- Automatic audit trigger for sensitive price/stock mutations on product_variants
CREATE OR REPLACE FUNCTION public.audit_variant_changes()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF TG_OP = 'UPDATE' AND (
    OLD.price IS DISTINCT FROM NEW.price OR
    OLD.cost_price IS DISTINCT FROM NEW.cost_price OR
    OLD.is_active IS DISTINCT FROM NEW.is_active
  ) THEN
    INSERT INTO public.audit_logs (restaurant_id, actor_user_id, entity_table, entity_id, action, old_data, new_data)
    VALUES (
      NEW.restaurant_id,
      auth.uid(),
      'product_variants',
      NEW.id,
      CASE WHEN OLD.is_active = true AND NEW.is_active = false THEN 'ARCHIVE' ELSE 'UPDATE' END,
      jsonb_build_object('price', OLD.price, 'cost_price', OLD.cost_price, 'is_active', OLD.is_active, 'sku', OLD.sku),
      jsonb_build_object('price', NEW.price, 'cost_price', NEW.cost_price, 'is_active', NEW.is_active, 'sku', NEW.sku)
    );
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_audit_product_variants ON public.product_variants;
CREATE TRIGGER trg_audit_product_variants
  AFTER UPDATE ON public.product_variants
  FOR EACH ROW EXECUTE FUNCTION public.audit_variant_changes();

-- ----------------------------------------------------------------------------
-- 9. ROW-LEVEL SECURITY (RLS) — Public read for storefront, RBAC write for ops
-- ----------------------------------------------------------------------------
ALTER TABLE public.product_attributes               ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.product_attribute_values         ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.product_template_attribute_lines ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.product_template_attribute_values ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.product_attribute_exclusions     ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.product_variant_ptav_rel         ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.audit_logs                       ENABLE ROW LEVEL SECURITY;

-- Storefront read policies (active rows only)
DROP POLICY IF EXISTS pa_public_read ON public.product_attributes;
CREATE POLICY pa_public_read ON public.product_attributes
  FOR SELECT USING (is_active = true OR public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']));

DROP POLICY IF EXISTS pa_staff_write ON public.product_attributes;
CREATE POLICY pa_staff_write ON public.product_attributes
  FOR ALL USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']))
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']));

DROP POLICY IF EXISTS pav_public_read ON public.product_attribute_values;
CREATE POLICY pav_public_read ON public.product_attribute_values
  FOR SELECT USING (is_active = true OR public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']));

DROP POLICY IF EXISTS pav_staff_write ON public.product_attribute_values;
CREATE POLICY pav_staff_write ON public.product_attribute_values
  FOR ALL USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']))
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']));

DROP POLICY IF EXISTS ptal_public_read ON public.product_template_attribute_lines;
CREATE POLICY ptal_public_read ON public.product_template_attribute_lines
  FOR SELECT USING (is_active = true OR public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']));

DROP POLICY IF EXISTS ptal_staff_write ON public.product_template_attribute_lines;
CREATE POLICY ptal_staff_write ON public.product_template_attribute_lines
  FOR ALL USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']))
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']));

DROP POLICY IF EXISTS ptav_public_read ON public.product_template_attribute_values;
CREATE POLICY ptav_public_read ON public.product_template_attribute_values
  FOR SELECT USING (ptav_active = true OR public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']));

DROP POLICY IF EXISTS ptav_staff_write ON public.product_template_attribute_values;
CREATE POLICY ptav_staff_write ON public.product_template_attribute_values
  FOR ALL USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']))
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']));

DROP POLICY IF EXISTS pae_public_read ON public.product_attribute_exclusions;
CREATE POLICY pae_public_read ON public.product_attribute_exclusions
  FOR SELECT USING (true);

DROP POLICY IF EXISTS pae_staff_write ON public.product_attribute_exclusions;
CREATE POLICY pae_staff_write ON public.product_attribute_exclusions
  FOR ALL USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']))
  WITH CHECK (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']));

DROP POLICY IF EXISTS pv_ptav_rel_read ON public.product_variant_ptav_rel;
CREATE POLICY pv_ptav_rel_read ON public.product_variant_ptav_rel
  FOR SELECT USING (true);

DROP POLICY IF EXISTS pv_ptav_rel_staff_write ON public.product_variant_ptav_rel;
CREATE POLICY pv_ptav_rel_staff_write ON public.product_variant_ptav_rel
  FOR ALL USING (
    EXISTS (
      SELECT 1 FROM public.product_variants pv
      WHERE pv.id = variant_id
        AND public.has_restaurant_role(pv.restaurant_id, ARRAY['owner','manager'])
    )
  );

-- Audit logs: strictly owner/manager read-only; inserts only via SECURITY DEFINER / triggers
DROP POLICY IF EXISTS audit_logs_owner_read ON public.audit_logs;
CREATE POLICY audit_logs_owner_read ON public.audit_logs
  FOR SELECT USING (public.has_restaurant_role(restaurant_id, ARRAY['owner','manager']));

-- ----------------------------------------------------------------------------
-- 10. ODOO-STYLE VARIANT ENGINE RPCs
-- ----------------------------------------------------------------------------

-- Helper: canonical sorted combination_indices string from UUID[]
CREATE OR REPLACE FUNCTION public.build_combination_indices(p_ptav_ids UUID[])
RETURNS TEXT
LANGUAGE sql
IMMUTABLE
SET search_path = public
AS $$
  SELECT COALESCE(
    (SELECT string_agg(x::text, ',' ORDER BY x::text) FROM unnest(p_ptav_ids) AS x),
    ''
  );
$$;

-- Helper: check if a PTAV combination violates any exclusion rule on a product
CREATE OR REPLACE FUNCTION public.is_combination_excluded(
  p_product_id UUID,
  p_ptav_ids   UUID[]
)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.product_attribute_exclusions e
    WHERE e.product_id = p_product_id
      AND e.ptav_id = ANY(p_ptav_ids)
      AND e.excluded_ptav_ids && p_ptav_ids
  );
$$;

-- RPC 1: Authoritative server-side price calculation (base_price + sum of PTAV price_extra)
CREATE OR REPLACE FUNCTION public.calculate_combination_price(
  p_product_id UUID,
  p_ptav_ids   UUID[]
)
RETURNS NUMERIC(10,2)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_base  NUMERIC(10,2);
  v_extra NUMERIC(10,2);
BEGIN
  SELECT base_price INTO v_base
  FROM public.products
  WHERE id = p_product_id;

  IF v_base IS NULL THEN
    RAISE EXCEPTION 'Product not found: %', p_product_id;
  END IF;

  SELECT COALESCE(SUM(price_extra), 0) INTO v_extra
  FROM public.product_template_attribute_values
  WHERE product_id = p_product_id
    AND ptav_active = true
    AND id = ANY(p_ptav_ids);

  RETURN GREATEST(0, v_base + v_extra);
END;
$$;

-- RPC 2: Sync / Generate Variants for all 'always' attributes (Odoo: _create_variant_ids)
CREATE OR REPLACE FUNCTION public.sync_product_variants(p_product_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_prod         RECORD;
  v_line         RECORD;
  v_combos       JSONB := '[[]]'::jsonb;
  v_next_combos  JSONB;
  v_combo        JSONB;
  v_ptav         RECORD;
  v_ptav_arr     UUID[];
  v_indices      TEXT;
  v_active_keys  TEXT[] := '{}';
  v_price_extra  NUMERIC(10,2);
  v_sku_suffix   TEXT;
  v_variant_id   UUID;
  v_created      INTEGER := 0;
  v_reactivated  INTEGER := 0;
  v_archived     INTEGER := 0;
BEGIN
  SELECT id, restaurant_id, base_price, COALESCE(NULLIF(slug, ''), left(id::text, 8)) AS code_prefix
  INTO v_prod
  FROM public.products
  WHERE id = p_product_id
  FOR UPDATE;

  IF v_prod.id IS NULL THEN
    RAISE EXCEPTION 'Product not found';
  END IF;

  IF NOT public.has_restaurant_role(v_prod.restaurant_id, ARRAY['owner','manager']) THEN
    RAISE EXCEPTION 'Forbidden: owner or manager role required';
  END IF;

  -- Build Cartesian product across active 'always' attribute lines
  FOR v_line IN
    SELECT ptal.id AS line_id
    FROM public.product_template_attribute_lines ptal
    JOIN public.product_attributes pa ON pa.id = ptal.attribute_id
    WHERE ptal.product_id = p_product_id
      AND ptal.is_active = true
      AND pa.is_active = true
      AND pa.create_variant = 'always'
    ORDER BY ptal.sequence, ptal.id
  LOOP
    v_next_combos := '[]'::jsonb;
    FOR v_combo IN SELECT value FROM jsonb_array_elements(v_combos)
    LOOP
      FOR v_ptav IN
        SELECT ptav.id
        FROM public.product_template_attribute_values ptav
        JOIN public.product_attribute_values pav ON pav.id = ptav.attribute_value_id
        WHERE ptav.attribute_line_id = v_line.line_id
          AND ptav.ptav_active = true
          AND pav.is_active = true
        ORDER BY pav.sequence, ptav.id
      LOOP
        v_next_combos := v_next_combos || jsonb_build_array(v_combo || to_jsonb(v_ptav.id::text));
      END LOOP;
    END LOOP;
    v_combos := v_next_combos;
  END LOOP;

  -- Upsert each non-excluded combination
  FOR v_combo IN SELECT value FROM jsonb_array_elements(v_combos)
  LOOP
    SELECT array_agg(elem::uuid) INTO v_ptav_arr
    FROM jsonb_array_elements_text(v_combo) AS elem;

    IF v_ptav_arr IS NULL OR cardinality(v_ptav_arr) = 0 THEN
      CONTINUE;
    END IF;

    IF public.is_combination_excluded(p_product_id, v_ptav_arr) THEN
      CONTINUE;
    END IF;

    v_indices := public.build_combination_indices(v_ptav_arr);
    v_active_keys := array_append(v_active_keys, v_indices);

    SELECT COALESCE(SUM(price_extra), 0) INTO v_price_extra
    FROM public.product_template_attribute_values
    WHERE id = ANY(v_ptav_arr);

    SELECT id INTO v_variant_id
    FROM public.product_variants
    WHERE product_id = p_product_id AND combination_indices = v_indices;

    IF v_variant_id IS NULL THEN
      v_sku_suffix := upper(substr(md5(v_indices), 1, 6));
      INSERT INTO public.product_variants (
        product_id, restaurant_id, sku, combination_indices,
        price_extra, price, stock_qty, is_active, is_dynamic
      )
      VALUES (
        p_product_id, v_prod.restaurant_id,
        upper(v_prod.code_prefix) || '-' || v_sku_suffix,
        v_indices, v_price_extra, GREATEST(0, v_prod.base_price + v_price_extra),
        0, true, false
      )
      RETURNING id INTO v_variant_id;

      INSERT INTO public.product_variant_ptav_rel (variant_id, ptav_id)
      SELECT v_variant_id, x FROM unnest(v_ptav_arr) AS x
      ON CONFLICT DO NOTHING;

      v_created := v_created + 1;
    ELSE
      UPDATE public.product_variants
      SET is_active = true,
          price_extra = v_price_extra,
          price = GREATEST(0, v_prod.base_price + v_price_extra),
          updated_at = now()
      WHERE id = v_variant_id;
      v_reactivated := v_reactivated + 1;
    END IF;
  END LOOP;

  -- Safely archive non-matching 'always' variants (never break historical orders)
  UPDATE public.product_variants
  SET is_active = false, updated_at = now()
  WHERE product_id = p_product_id
    AND is_dynamic = false
    AND combination_indices <> ''
    AND NOT (combination_indices = ANY(v_active_keys))
    AND is_active = true;

  GET DIAGNOSTICS v_archived = ROW_COUNT;

  RETURN jsonb_build_object(
    'product_id', p_product_id,
    'created', v_created,
    'reactivated', v_reactivated,
    'archived', v_archived
  );
END;
$$;

-- RPC 3: Lazy creation for 'dynamic' variants on first order (Odoo: _create_product_variant)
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
  IF p_ptav_ids IS NULL OR cardinality(p_ptav_ids) = 0 THEN
    RAISE EXCEPTION 'Attribute values are required';
  END IF;

  IF public.is_combination_excluded(p_product_id, p_ptav_ids) THEN
    RAISE EXCEPTION 'Selected attribute combination is excluded for this product';
  END IF;

  SELECT id, restaurant_id, base_price, COALESCE(NULLIF(slug, ''), left(id::text, 8)) AS code_prefix
  INTO v_prod
  FROM public.products
  WHERE id = p_product_id AND is_active = true
  FOR UPDATE;

  IF v_prod.id IS NULL THEN
    RAISE EXCEPTION 'Active product not found';
  END IF;

  -- Keep only PTAVs whose attribute creates variants ('always' or 'dynamic'), excluding 'no_variant'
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

-- RPC 4: Safe delete or archive (Odoo guard: archive if referenced by order_items)
CREATE OR REPLACE FUNCTION public.safe_delete_or_archive_variant(
  p_variant_id UUID,
  p_reason     TEXT DEFAULT ''
)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_var      RECORD;
  v_has_refs BOOLEAN;
BEGIN
  SELECT id, restaurant_id, sku INTO v_var
  FROM public.product_variants
  WHERE id = p_variant_id
  FOR UPDATE;

  IF v_var.id IS NULL THEN
    RAISE EXCEPTION 'Variant not found';
  END IF;

  IF NOT public.has_restaurant_role(v_var.restaurant_id, ARRAY['owner','manager']) THEN
    RAISE EXCEPTION 'Forbidden';
  END IF;

  SELECT EXISTS (
    SELECT 1 FROM public.order_items WHERE variant_id = p_variant_id
  ) INTO v_has_refs;

  IF v_has_refs THEN
    UPDATE public.product_variants SET is_active = false, updated_at = now() WHERE id = p_variant_id;
    RETURN 'archived';
  ELSE
    DELETE FROM public.product_variants WHERE id = p_variant_id;
    INSERT INTO public.audit_logs (restaurant_id, actor_user_id, entity_table, entity_id, action, old_data, reason)
    VALUES (v_var.restaurant_id, auth.uid(), 'product_variants', v_var.id, 'DELETE', jsonb_build_object('sku', v_var.sku), p_reason);
    RETURN 'deleted';
  END IF;
END;
$$;

COMMIT;
