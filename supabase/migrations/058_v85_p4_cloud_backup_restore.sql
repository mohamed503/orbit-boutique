-- ============================================================================
-- Migration 058: Phase 4 (v8.5.0-P4) — AUD-03 Cloud Backup & Atomic Restore
-- Idempotent, strict multi-tenant (restaurant_id) isolation, owner-only RBAC,
-- schema_version ('8.5.0'), SHA-256 integrity verification, Base64 rejection,
-- and automatic post-restore run_exact_reconciliation_audit().
-- ============================================================================

BEGIN;

-- 1. Cloud Backup Snapshots Metadata Table (Tenant-Isolated, Owner-Only RLS)
CREATE TABLE IF NOT EXISTS public.cloud_backup_snapshots (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id   UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  schema_version  TEXT NOT NULL DEFAULT '8.5.0',
  sha256_checksum TEXT NOT NULL,
  payload_bytes   INTEGER NOT NULL DEFAULT 0,
  record_counts   JSONB NOT NULL DEFAULT '{}'::jsonb,
  created_by      UUID,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_cloud_backup_snapshots_rest_created
  ON public.cloud_backup_snapshots (restaurant_id, created_at DESC);

ALTER TABLE public.cloud_backup_snapshots ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS cloud_backup_snapshots_owner_select ON public.cloud_backup_snapshots;
CREATE POLICY cloud_backup_snapshots_owner_select
  ON public.cloud_backup_snapshots
  FOR SELECT
  TO authenticated
  USING (
    EXISTS (
      SELECT 1
      FROM public.restaurant_staff rs
      WHERE rs.restaurant_id = cloud_backup_snapshots.restaurant_id
        AND rs.user_id = auth.uid()
        AND rs.role = 'owner'
        AND rs.is_active = true
    )
  );

REVOKE ALL ON TABLE public.cloud_backup_snapshots FROM PUBLIC, anon;
GRANT SELECT ON TABLE public.cloud_backup_snapshots TO authenticated;

-- 2. RPC: export_restaurant_cloud_backup (Owner-Only, SHA-256, Audit Logged)
CREATE OR REPLACE FUNCTION public.export_restaurant_cloud_backup(
  p_restaurant_id UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_is_owner    BOOLEAN := false;
  v_data        JSONB;
  v_counts      JSONB;
  v_sha256      TEXT;
  v_bytes       INTEGER;
  v_snapshot_id UUID;
  v_exported_at TIMESTAMPTZ := now();
BEGIN
  IF p_restaurant_id IS NULL THEN
    RAISE EXCEPTION 'INVALID_RESTAURANT_ID';
  END IF;

  SELECT EXISTS (
    SELECT 1
    FROM public.restaurant_staff rs
    WHERE rs.restaurant_id = p_restaurant_id
      AND rs.user_id = auth.uid()
      AND rs.role = 'owner'
      AND rs.is_active = true
  ) INTO v_is_owner;

  IF NOT v_is_owner THEN
    RAISE EXCEPTION 'FORBIDDEN_OWNER_ONLY: Cloud backup export requires owner role';
  END IF;

  v_data := jsonb_build_object(
    'restaurant', COALESCE((
      SELECT jsonb_build_object(
        'id', r.id,
        'name', r.name,
        'slug', r.slug,
        'whatsapp_phone', r.whatsapp_phone
      )
      FROM public.restaurants r
      WHERE r.id = p_restaurant_id
    ), '{}'::jsonb),
    'products', COALESCE((
      SELECT jsonb_agg(to_jsonb(p.*) ORDER BY p.created_at, p.id)
      FROM public.products p
      WHERE p.restaurant_id = p_restaurant_id
    ), '[]'::jsonb),
    'product_variants', COALESCE((
      SELECT jsonb_agg(to_jsonb(pv.*) ORDER BY pv.id)
      FROM public.product_variants pv
      WHERE pv.restaurant_id = p_restaurant_id
    ), '[]'::jsonb),
    'suppliers', COALESCE((
      SELECT jsonb_agg(to_jsonb(s.*) ORDER BY s.id)
      FROM public.suppliers s
      WHERE s.restaurant_id = p_restaurant_id
    ), '[]'::jsonb),
    'couriers', COALESCE((
      SELECT jsonb_agg(to_jsonb(c.*) ORDER BY c.id)
      FROM public.couriers c
      WHERE c.restaurant_id = p_restaurant_id
    ), '[]'::jsonb),
    'delivery_zones', COALESCE((
      SELECT jsonb_agg(to_jsonb(dz.*) ORDER BY dz.id)
      FROM public.delivery_zones dz
      WHERE dz.restaurant_id = p_restaurant_id
    ), '[]'::jsonb),
    'promo_codes', COALESCE((
      SELECT jsonb_agg(to_jsonb(pc.*) ORDER BY pc.id)
      FROM public.promo_codes pc
      WHERE pc.restaurant_id = p_restaurant_id
    ), '[]'::jsonb),
    'treasuries', COALESCE((
      SELECT jsonb_agg(to_jsonb(t.*) ORDER BY t.id)
      FROM public.treasuries t
      WHERE t.restaurant_id = p_restaurant_id
    ), '[]'::jsonb),
    'orders', COALESCE((
      SELECT jsonb_agg(to_jsonb(o.*) ORDER BY o.created_at, o.id)
      FROM public.orders o
      WHERE o.restaurant_id = p_restaurant_id
    ), '[]'::jsonb),
    'expenses', COALESCE((
      SELECT jsonb_agg(to_jsonb(e.*) ORDER BY e.created_at, e.id)
      FROM public.operating_expenses e
      WHERE e.restaurant_id = p_restaurant_id
    ), '[]'::jsonb),
    'journal_entries', COALESCE((
      SELECT jsonb_agg(to_jsonb(je.*) ORDER BY je.created_at, je.id)
      FROM public.journal_entries je
      WHERE je.restaurant_id = p_restaurant_id
    ), '[]'::jsonb)
  );

  v_counts := jsonb_build_object(
    'products', jsonb_array_length(v_data->'products'),
    'product_variants', jsonb_array_length(v_data->'product_variants'),
    'suppliers', jsonb_array_length(v_data->'suppliers'),
    'couriers', jsonb_array_length(v_data->'couriers'),
    'delivery_zones', jsonb_array_length(v_data->'delivery_zones'),
    'promo_codes', jsonb_array_length(v_data->'promo_codes'),
    'treasuries', jsonb_array_length(v_data->'treasuries'),
    'orders', jsonb_array_length(v_data->'orders'),
    'expenses', jsonb_array_length(v_data->'expenses'),
    'journal_entries', jsonb_array_length(v_data->'journal_entries')
  );

  v_sha256 := encode(sha256(convert_to(v_data::text, 'UTF8')), 'hex');
  v_bytes := octet_length(convert_to(v_data::text, 'UTF8'));

  INSERT INTO public.cloud_backup_snapshots (
    restaurant_id, schema_version, sha256_checksum, payload_bytes, record_counts, created_by
  )
  VALUES (
    p_restaurant_id, '8.5.0', v_sha256, v_bytes, v_counts, auth.uid()
  )
  RETURNING id INTO v_snapshot_id;

  PERFORM public._write_audit_log(
    p_restaurant_id,
    'cloud_backup_snapshots',
    v_snapshot_id,
    'BACKUP_EXPORT',
    NULL,
    jsonb_build_object(
      'schema_version', '8.5.0',
      'sha256_checksum', v_sha256,
      'payload_bytes', v_bytes,
      'counts', v_counts
    ),
    'Cloud backup snapshot exported (AUD-03)'
  );

  RETURN jsonb_build_object(
    'ok', true,
    'snapshot_id', v_snapshot_id,
    'schema_version', '8.5.0',
    'restaurant_id', p_restaurant_id,
    'exported_at', v_exported_at,
    'sha256_checksum', v_sha256,
    'payload_bytes', v_bytes,
    'counts', v_counts,
    'data', v_data
  );
END;
$$;

REVOKE ALL ON FUNCTION public.export_restaurant_cloud_backup(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.export_restaurant_cloud_backup(UUID) TO authenticated;

-- 3. RPC: restore_restaurant_cloud_backup (Atomic, SHA-256 Verified, Auto-Reconciliation)
CREATE OR REPLACE FUNCTION public.restore_restaurant_cloud_backup(
  p_restaurant_id   UUID,
  p_backup_payload  JSONB,
  p_expected_sha256 TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_is_owner        BOOLEAN := false;
  v_schema_ver      TEXT;
  v_payload_rest_id UUID;
  v_data            JSONB;
  v_expected_sha    TEXT;
  v_calc_sha        TEXT;
  v_raw_text        TEXT;
  v_rec             JSONB;
  v_cnt_zones       INTEGER := 0;
  v_cnt_couriers    INTEGER := 0;
  v_cnt_suppliers   INTEGER := 0;
  v_cnt_promos      INTEGER := 0;
  v_item            JSONB;
  v_today_tripoli   DATE := (now() AT TIME ZONE 'Africa/Tripoli')::date;
BEGIN
  IF p_restaurant_id IS NULL OR p_backup_payload IS NULL THEN
    RAISE EXCEPTION 'INVALID_BACKUP_PAYLOAD';
  END IF;

  SELECT EXISTS (
    SELECT 1
    FROM public.restaurant_staff rs
    WHERE rs.restaurant_id = p_restaurant_id
      AND rs.user_id = auth.uid()
      AND rs.role = 'owner'
      AND rs.is_active = true
  ) INTO v_is_owner;

  IF NOT v_is_owner THEN
    RAISE EXCEPTION 'FORBIDDEN_OWNER_ONLY: Cloud backup restore requires owner role';
  END IF;

  v_schema_ver := COALESCE(p_backup_payload->>'schema_version', '');
  IF v_schema_ver <> '8.5.0' THEN
    RAISE EXCEPTION 'INVALID_BACKUP_SCHEMA_VERSION: Expected 8.5.0, got %', v_schema_ver;
  END IF;

  BEGIN
    v_payload_rest_id := (p_backup_payload->>'restaurant_id')::uuid;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'INVALID_BACKUP_RESTAURANT_ID';
  END;

  IF v_payload_rest_id IS DISTINCT FROM p_restaurant_id THEN
    RAISE EXCEPTION 'CROSS_TENANT_BACKUP_FORBIDDEN: Backup belongs to another restaurant';
  END IF;

  v_data := p_backup_payload->'data';
  IF v_data IS NULL OR jsonb_typeof(v_data) <> 'object' THEN
    RAISE EXCEPTION 'INVALID_BACKUP_DATA_OBJECT';
  END IF;

  v_raw_text := v_data::text;
  IF v_raw_text ~* 'data:image/' THEN
    RAISE EXCEPTION 'BASE64_IMAGE_FORBIDDEN: Backups must not contain Base64 data:image/ URIs';
  END IF;

  v_expected_sha := lower(trim(COALESCE(NULLIF(p_expected_sha256, ''), p_backup_payload->>'sha256_checksum', '')));
  IF v_expected_sha = '' THEN
    RAISE EXCEPTION 'MISSING_BACKUP_SHA256';
  END IF;

  v_calc_sha := encode(sha256(convert_to(v_raw_text, 'UTF8')), 'hex');
  IF v_calc_sha <> v_expected_sha THEN
    RAISE EXCEPTION 'BACKUP_CHECKSUM_MISMATCH: Expected %, calculated %', v_expected_sha, v_calc_sha;
  END IF;

  -- Atomic tenant-scoped restore of safe master configuration tables
  IF jsonb_typeof(v_data->'restaurant') = 'object' THEN
    UPDATE public.restaurants
       SET name = COALESCE(NULLIF(v_data->'restaurant'->>'name', ''), name),
           whatsapp_phone = COALESCE(v_data->'restaurant'->>'whatsapp_phone', whatsapp_phone)
     WHERE id = p_restaurant_id;
  END IF;

  IF jsonb_typeof(v_data->'delivery_zones') = 'array' THEN
    FOR v_item IN SELECT * FROM jsonb_array_elements(v_data->'delivery_zones') LOOP
      IF NULLIF(v_item->>'id', '') IS NOT NULL AND NULLIF(v_item->>'name', '') IS NOT NULL THEN
        INSERT INTO public.delivery_zones (id, restaurant_id, name, fee, is_active)
        VALUES (
          (v_item->>'id')::uuid,
          p_restaurant_id,
          v_item->>'name',
          COALESCE((v_item->>'fee')::numeric, 0),
          COALESCE((v_item->>'is_active')::boolean, true)
        )
        ON CONFLICT (id) DO UPDATE
          SET name = EXCLUDED.name,
              fee = EXCLUDED.fee,
              is_active = EXCLUDED.is_active
        WHERE public.delivery_zones.restaurant_id = p_restaurant_id;
        v_cnt_zones := v_cnt_zones + 1;
      END IF;
    END LOOP;
  END IF;

  IF jsonb_typeof(v_data->'couriers') = 'array' THEN
    FOR v_item IN SELECT * FROM jsonb_array_elements(v_data->'couriers') LOOP
      IF NULLIF(v_item->>'id', '') IS NOT NULL AND NULLIF(v_item->>'full_name', '') IS NOT NULL THEN
        INSERT INTO public.couriers (id, restaurant_id, full_name, phone, vehicle_type, pin_hash, is_active)
        VALUES (
          (v_item->>'id')::uuid,
          p_restaurant_id,
          v_item->>'full_name',
          COALESCE(v_item->>'phone', ''),
          COALESCE(NULLIF(v_item->>'vehicle_type', ''), 'bike'),
          COALESCE(NULLIF(v_item->>'pin_hash', ''), 'restored_placeholder_hash'),
          COALESCE((v_item->>'is_active')::boolean, true)
        )
        ON CONFLICT (id) DO UPDATE
          SET full_name = EXCLUDED.full_name,
              phone = EXCLUDED.phone,
              vehicle_type = EXCLUDED.vehicle_type,
              is_active = EXCLUDED.is_active
        WHERE public.couriers.restaurant_id = p_restaurant_id;
        v_cnt_couriers := v_cnt_couriers + 1;
      END IF;
    END LOOP;
  END IF;

  IF jsonb_typeof(v_data->'suppliers') = 'array' THEN
    FOR v_item IN SELECT * FROM jsonb_array_elements(v_data->'suppliers') LOOP
      IF NULLIF(v_item->>'id', '') IS NOT NULL AND NULLIF(v_item->>'name', '') IS NOT NULL THEN
        INSERT INTO public.suppliers (id, restaurant_id, code, name, phone, is_active)
        VALUES (
          (v_item->>'id')::uuid,
          p_restaurant_id,
          COALESCE(NULLIF(v_item->>'code', ''), 'SUP-' || substr((v_item->>'id'), 1, 6)),
          v_item->>'name',
          COALESCE(v_item->>'phone', ''),
          COALESCE((v_item->>'is_active')::boolean, true)
        )
        ON CONFLICT (id) DO UPDATE
          SET name = EXCLUDED.name,
              phone = EXCLUDED.phone,
              is_active = EXCLUDED.is_active
        WHERE public.suppliers.restaurant_id = p_restaurant_id;
        v_cnt_suppliers := v_cnt_suppliers + 1;
      END IF;
    END LOOP;
  END IF;

  IF jsonb_typeof(v_data->'promo_codes') = 'array' THEN
    FOR v_item IN SELECT * FROM jsonb_array_elements(v_data->'promo_codes') LOOP
      IF NULLIF(v_item->>'id', '') IS NOT NULL AND NULLIF(v_item->>'code', '') IS NOT NULL THEN
        INSERT INTO public.promo_codes (id, restaurant_id, code, discount_type, discount_value, is_active)
        VALUES (
          (v_item->>'id')::uuid,
          p_restaurant_id,
          v_item->>'code',
          COALESCE(v_item->>'discount_type', 'percent'),
          COALESCE((v_item->>'discount_value')::numeric, 0),
          COALESCE((v_item->>'is_active')::boolean, true)
        )
        ON CONFLICT (id) DO UPDATE
          SET code = EXCLUDED.code,
              discount_type = EXCLUDED.discount_type,
              discount_value = EXCLUDED.discount_value,
              is_active = EXCLUDED.is_active
        WHERE public.promo_codes.restaurant_id = p_restaurant_id;
        v_cnt_promos := v_cnt_promos + 1;
      END IF;
    END LOOP;
  END IF;

  -- Mandatory post-restore exact reconciliation audit (0.000 LYD check)
  v_rec := public.run_exact_reconciliation_audit(p_restaurant_id, v_today_tripoli);

  PERFORM public._write_audit_log(
    p_restaurant_id,
    'cloud_backup_snapshots',
    p_restaurant_id,
    'BACKUP_RESTORE',
    NULL,
    jsonb_build_object(
      'schema_version', v_schema_ver,
      'verified_sha256', v_calc_sha,
      'restored_counts', jsonb_build_object(
        'delivery_zones', v_cnt_zones,
        'couriers', v_cnt_couriers,
        'suppliers', v_cnt_suppliers,
        'promo_codes', v_cnt_promos
      ),
      'reconciliation_ok', COALESCE((v_rec->>'ok')::boolean, false)
    ),
    'Cloud backup restored atomically with SHA-256 verification and reconciliation audit (AUD-03)'
  );

  RETURN jsonb_build_object(
    'ok', true,
    'restaurant_id', p_restaurant_id,
    'schema_version', v_schema_ver,
    'verified_sha256', v_calc_sha,
    'restored_counts', jsonb_build_object(
      'delivery_zones', v_cnt_zones,
      'couriers', v_cnt_couriers,
      'suppliers', v_cnt_suppliers,
      'promo_codes', v_cnt_promos
    ),
    'reconciliation', v_rec
  );
END;
$$;

REVOKE ALL ON FUNCTION public.restore_restaurant_cloud_backup(UUID, JSONB, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.restore_restaurant_cloud_backup(UUID, JSONB, TEXT) TO authenticated;

COMMIT;
