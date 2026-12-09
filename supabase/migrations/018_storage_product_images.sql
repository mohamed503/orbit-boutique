-- ============================================================================
-- Migration 018 — P3.1: Supabase Storage Bucket `product-images` & Base64 Guard
-- ============================================================================
-- 1) Configures public bucket `product-images` (200KB server cap; client WebP
--    compressor targets <120KB with Cache-Control: public, max-age=31536000, immutable).
-- 2) Enforces strict tenant-scoped RLS on `storage.objects`:
--    - Public/anon & authenticated SELECT on `product-images`.
--    - INSERT / UPDATE / DELETE restricted strictly to `owner` and `manager`
--      of the tenant UUID in the first path segment (`<restaurant_id>/...`).
--    - Cashiers, anon, and cross-tenant managers are blocked from writing/deleting.
-- 3) Prevents Base64 `data:image/` payloads from ever being persisted in
--    PostgreSQL (`products.images`, `product_variants.image_url`,
--    `product_attribute_values.image_url`) to protect the 500MB free-tier DB.
-- ============================================================================

BEGIN;

-- ----------------------------------------------------------------------------
-- 1. BASE64 STORAGE GUARD ON POSTGRESQL IMAGE COLUMNS (500MB Free-Tier Safety)
-- ----------------------------------------------------------------------------
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'chk_products_no_base64_images'
      AND conrelid = 'public.products'::regclass
  ) THEN
    ALTER TABLE public.products
      ADD CONSTRAINT chk_products_no_base64_images
      CHECK (NOT (images::TEXT ILIKE '%data:image/%'));
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'chk_product_variants_no_base64_image'
      AND conrelid = 'public.product_variants'::regclass
  ) THEN
    ALTER TABLE public.product_variants
      ADD CONSTRAINT chk_product_variants_no_base64_image
      CHECK (NOT (COALESCE(image_url, '') ILIKE 'data:image/%'));
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'chk_attr_values_no_base64_image'
      AND conrelid = 'public.product_attribute_values'::regclass
  ) THEN
    ALTER TABLE public.product_attribute_values
      ADD CONSTRAINT chk_attr_values_no_base64_image
      CHECK (NOT (COALESCE(image_url, '') ILIKE 'data:image/%'));
  END IF;
END $$;

-- ----------------------------------------------------------------------------
-- 2. SUPABASE STORAGE BUCKET & TENANT-SCOPED RLS (`product-images`)
-- ----------------------------------------------------------------------------
DO $$
BEGIN
  IF to_regclass('storage.buckets') IS NOT NULL
     AND to_regclass('storage.objects') IS NOT NULL THEN

    INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
    VALUES (
      'product-images',
      'product-images',
      TRUE,
      204800,
      ARRAY['image/webp', 'image/jpeg', 'image/png']
    )
    ON CONFLICT (id) DO UPDATE
      SET public = TRUE,
          file_size_limit = 204800,
          allowed_mime_types = ARRAY['image/webp', 'image/jpeg', 'image/png'];

    ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY;

    EXECUTE 'DROP POLICY IF EXISTS product_images_public_read ON storage.objects';
    EXECUTE 'DROP POLICY IF EXISTS product_images_manager_insert ON storage.objects';
    EXECUTE 'DROP POLICY IF EXISTS product_images_manager_update ON storage.objects';
    EXECUTE 'DROP POLICY IF EXISTS product_images_manager_delete ON storage.objects';

    EXECUTE $pol$
      CREATE POLICY product_images_public_read ON storage.objects
        FOR SELECT TO anon, authenticated
        USING (bucket_id = 'product-images')
    $pol$;

    EXECUTE $pol$
      CREATE POLICY product_images_manager_insert ON storage.objects
        FOR INSERT TO authenticated
        WITH CHECK (
          bucket_id = 'product-images'
          AND COALESCE((storage.foldername(name))[1], '') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
          AND public.has_restaurant_role(((storage.foldername(name))[1])::UUID, ARRAY['owner', 'manager'])
        )
    $pol$;

    EXECUTE $pol$
      CREATE POLICY product_images_manager_update ON storage.objects
        FOR UPDATE TO authenticated
        USING (
          bucket_id = 'product-images'
          AND COALESCE((storage.foldername(name))[1], '') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
          AND public.has_restaurant_role(((storage.foldername(name))[1])::UUID, ARRAY['owner', 'manager'])
        )
        WITH CHECK (
          bucket_id = 'product-images'
          AND COALESCE((storage.foldername(name))[1], '') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
          AND public.has_restaurant_role(((storage.foldername(name))[1])::UUID, ARRAY['owner', 'manager'])
        )
    $pol$;

    EXECUTE $pol$
      CREATE POLICY product_images_manager_delete ON storage.objects
        FOR DELETE TO authenticated
        USING (
          bucket_id = 'product-images'
          AND COALESCE((storage.foldername(name))[1], '') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
          AND public.has_restaurant_role(((storage.foldername(name))[1])::UUID, ARRAY['owner', 'manager'])
        )
    $pol$;
  END IF;
END $$;

COMMIT;
