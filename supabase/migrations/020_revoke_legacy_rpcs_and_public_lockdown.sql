-- ============================================================================
-- Migration 020 — V6 Phase 1 (P0-1 & P1-6): Revoke Legacy Anon RPCs, Lock Down
--                 PUBLIC Execute Grants, and Align restaurant_staff Email Column
-- ============================================================================
-- Idempotent & Zero-Regression:
--   1) Revokes PUBLIC / anon / authenticated EXECUTE on legacy non-hardened RPCs:
--      - create_order(UUID, JSONB)
--      - create_store_order(UUID, JSONB)
--      - track_order(TEXT, TEXT, INTEGER)
--      - track_active_order_by_number(TEXT, INTEGER)
--      - resolve_or_create_dynamic_variant(UUID, UUID[])
--      (Internal SECURITY DEFINER callers like create_odoo_store_order continue
--       to invoke resolve_or_create_dynamic_variant safely.)
--   2) Revokes default PUBLIC / anon EXECUTE on staff-only SECURITY DEFINER RPCs:
--      - set_order_status(UUID, TEXT, TEXT, TEXT)
--      - get_general_ledger_paginated(UUID, TEXT, DATE, DATE, INTEGER, INTEGER)
--      - get_executive_analytics(UUID, INT)
--   3) Adds non-breaking `email` column to public.restaurant_staff so the Admin
--      Staff RBAC UI operates directly against the real restaurant_staff table.
-- ============================================================================

BEGIN;

-- 1. Revoke legacy & exploitable RPCs from PUBLIC, anon, and authenticated
DO $$
BEGIN
  IF to_regprocedure('public.create_order(uuid,jsonb)') IS NOT NULL THEN
    REVOKE ALL ON FUNCTION public.create_order(UUID, JSONB) FROM PUBLIC, anon, authenticated;
  END IF;

  IF to_regprocedure('public.create_store_order(uuid,jsonb)') IS NOT NULL THEN
    REVOKE ALL ON FUNCTION public.create_store_order(UUID, JSONB) FROM PUBLIC, anon, authenticated;
  END IF;

  IF to_regprocedure('public.track_order(text,text,integer)') IS NOT NULL THEN
    REVOKE ALL ON FUNCTION public.track_order(TEXT, TEXT, INTEGER) FROM PUBLIC, anon, authenticated;
  END IF;

  IF to_regprocedure('public.track_active_order_by_number(text,integer)') IS NOT NULL THEN
    REVOKE ALL ON FUNCTION public.track_active_order_by_number(TEXT, INTEGER) FROM PUBLIC, anon, authenticated;
  END IF;

  IF to_regprocedure('public.resolve_or_create_dynamic_variant(uuid,uuid[])') IS NOT NULL THEN
    REVOKE ALL ON FUNCTION public.resolve_or_create_dynamic_variant(UUID, UUID[]) FROM PUBLIC, anon, authenticated;
  END IF;
END $$;

-- 2. Defense-in-depth: revoke PUBLIC & anon from staff-only SECURITY DEFINER RPCs
DO $$
BEGIN
  IF to_regprocedure('public.set_order_status(uuid,text,text,text)') IS NOT NULL THEN
    REVOKE ALL ON FUNCTION public.set_order_status(UUID, TEXT, TEXT, TEXT) FROM PUBLIC, anon;
    GRANT EXECUTE ON FUNCTION public.set_order_status(UUID, TEXT, TEXT, TEXT) TO authenticated;
  END IF;

  IF to_regprocedure('public.get_general_ledger_paginated(uuid,text,date,date,integer,integer)') IS NOT NULL THEN
    REVOKE ALL ON FUNCTION public.get_general_ledger_paginated(UUID, TEXT, DATE, DATE, INTEGER, INTEGER) FROM PUBLIC, anon;
    GRANT EXECUTE ON FUNCTION public.get_general_ledger_paginated(UUID, TEXT, DATE, DATE, INTEGER, INTEGER) TO authenticated;
  END IF;

  IF to_regprocedure('public.get_executive_analytics(uuid,integer)') IS NOT NULL THEN
    REVOKE ALL ON FUNCTION public.get_executive_analytics(UUID, INT) FROM PUBLIC, anon;
    GRANT EXECUTE ON FUNCTION public.get_executive_analytics(UUID, INT) TO authenticated;
  END IF;
END $$;

-- 3. Align public.restaurant_staff with Admin RBAC UI (non-breaking email metadata)
ALTER TABLE public.restaurant_staff
  ADD COLUMN IF NOT EXISTS email TEXT NOT NULL DEFAULT '';

COMMIT;
