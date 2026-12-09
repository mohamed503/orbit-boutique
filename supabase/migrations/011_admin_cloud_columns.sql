-- ============================================================================
-- Migration 011: Admin Cloud Columns for Storefront Theme & Receipt Metadata
-- ============================================================================
-- Adds theme_config, phone, and address to public.restaurants so the Admin
-- Appearance tab persists directly to Supabase and 80mm/A4 print templates
-- display authoritative store metadata.
-- ============================================================================

ALTER TABLE public.restaurants
  ADD COLUMN IF NOT EXISTS theme_config JSONB NOT NULL DEFAULT '{}'::jsonb,
  ADD COLUMN IF NOT EXISTS phone TEXT NOT NULL DEFAULT '',
  ADD COLUMN IF NOT EXISTS address TEXT NOT NULL DEFAULT '';

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_policies
    WHERE schemaname = 'public'
      AND tablename = 'restaurants'
      AND policyname = 'staff_manager_update_restaurants'
  ) THEN
    CREATE POLICY "staff_manager_update_restaurants" ON public.restaurants
      FOR UPDATE
      USING (public.has_restaurant_role(id, ARRAY['owner', 'manager']))
      WITH CHECK (public.has_restaurant_role(id, ARRAY['owner', 'manager']));
  END IF;
END $$;
