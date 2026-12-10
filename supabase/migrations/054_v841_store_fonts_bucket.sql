-- ============================================================================
-- Migration 054: v8.4.1-P1 Supabase Storage Bucket `store-fonts` (DEF-04)
-- ============================================================================
-- Idempotent migration (safe to run multiple times).
-- 1) Configures public read bucket `store-fonts` (2MB server cap; woff2/woff/ttf/otf)
--    so custom fonts uploaded in White-Label Theme Studio persist across sessions
--    and hydrate on storefront `index.html` without violating the Base64 DB guard.
-- 2) Enforces strict tenant-scoped RLS on `storage.objects`:
--    - Public/anon & authenticated SELECT on `store-fonts`.
--    - INSERT / UPDATE / DELETE restricted strictly to `owner` and `manager`
--      of the tenant UUID in the first path segment (`<restaurant_id>/...`).
--    - Cashiers, anon, and cross-tenant managers are blocked from writing/deleting.
-- ============================================================================

BEGIN;

DO $$
BEGIN
  IF to_regclass('storage.buckets') IS NOT NULL
     AND to_regclass('storage.objects') IS NOT NULL THEN

    INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
    VALUES (
      'store-fonts',
      'store-fonts',
      TRUE,
      2097152,
      ARRAY[
        'font/woff2',
        'font/woff',
        'font/ttf',
        'font/otf',
        'application/font-woff2',
        'application/font-woff',
        'application/x-font-ttf',
        'application/x-font-opentype',
        'application/octet-stream'
      ]
    )
    ON CONFLICT (id) DO UPDATE
      SET public = TRUE,
          file_size_limit = 2097152,
          allowed_mime_types = ARRAY[
            'font/woff2',
            'font/woff',
            'font/ttf',
            'font/otf',
            'application/font-woff2',
            'application/font-woff',
            'application/x-font-ttf',
            'application/x-font-opentype',
            'application/octet-stream'
          ];

    ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY;

    EXECUTE 'DROP POLICY IF EXISTS store_fonts_public_read ON storage.objects';
    EXECUTE 'DROP POLICY IF EXISTS store_fonts_manager_insert ON storage.objects';
    EXECUTE 'DROP POLICY IF EXISTS store_fonts_manager_update ON storage.objects';
    EXECUTE 'DROP POLICY IF EXISTS store_fonts_manager_delete ON storage.objects';

    EXECUTE $pol$
      CREATE POLICY store_fonts_public_read ON storage.objects
        FOR SELECT TO anon, authenticated
        USING (bucket_id = 'store-fonts')
    $pol$;

    EXECUTE $pol$
      CREATE POLICY store_fonts_manager_insert ON storage.objects
        FOR INSERT TO authenticated
        WITH CHECK (
          bucket_id = 'store-fonts'
          AND COALESCE((storage.foldername(name))[1], '') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
          AND public.has_restaurant_role(((storage.foldername(name))[1])::UUID, ARRAY['owner', 'manager'])
        )
    $pol$;

    EXECUTE $pol$
      CREATE POLICY store_fonts_manager_update ON storage.objects
        FOR UPDATE TO authenticated
        USING (
          bucket_id = 'store-fonts'
          AND COALESCE((storage.foldername(name))[1], '') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
          AND public.has_restaurant_role(((storage.foldername(name))[1])::UUID, ARRAY['owner', 'manager'])
        )
        WITH CHECK (
          bucket_id = 'store-fonts'
          AND COALESCE((storage.foldername(name))[1], '') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
          AND public.has_restaurant_role(((storage.foldername(name))[1])::UUID, ARRAY['owner', 'manager'])
        )
    $pol$;

    EXECUTE $pol$
      CREATE POLICY store_fonts_manager_delete ON storage.objects
        FOR DELETE TO authenticated
        USING (
          bucket_id = 'store-fonts'
          AND COALESCE((storage.foldername(name))[1], '') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
          AND public.has_restaurant_role(((storage.foldername(name))[1])::UUID, ARRAY['owner', 'manager'])
        )
    $pol$;
  END IF;
END $$;

COMMIT;
