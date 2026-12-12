#!/usr/bin/env bash
set -euo pipefail
export PGTZ=Africa/Tripoli

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

PG_BIN="${PG_BIN:-/usr/lib/postgresql/15/bin}"
PGDATA="/tmp/pgdata_orbit_v74_$$"
PGPORT=$((5540 + ($$ % 400)))

cleanup() {
  if [ -d "$PGDATA" ]; then
    "$PG_BIN/pg_ctl" -D "$PGDATA" -m immediate stop >/dev/null 2>&1 || true
    rm -rf "$PGDATA"
  fi
}
trap cleanup EXIT

"$PG_BIN/initdb" -D "$PGDATA" -U postgres --auth=trust --encoding=UTF8 --locale=C.UTF-8 >/dev/null
"$PG_BIN/pg_ctl" -D "$PGDATA" -l "/tmp/pg_orbit_v74_$$.log" -o "-k /tmp -p $PGPORT -c listen_addresses=''" start >/dev/null

PSQL="$PG_BIN/psql -h /tmp -p $PGPORT -U postgres -v ON_ERROR_STOP=1 -t -A"
$PSQL -c "CREATE DATABASE orbit_v74;" >/dev/null

$PSQL -d orbit_v74 <<'SQL' >/dev/null
CREATE SCHEMA IF NOT EXISTS auth;
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN CREATE ROLE anon NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN CREATE ROLE service_role NOLOGIN; END IF;
END $$;
CREATE TABLE IF NOT EXISTS auth.users (id UUID PRIMARY KEY DEFAULT gen_random_uuid(), email TEXT UNIQUE);
CREATE OR REPLACE FUNCTION auth.uid() RETURNS UUID LANGUAGE sql STABLE AS $$
  SELECT NULLIF(current_setting('request.jwt.claim.sub', true), '')::UUID;
$$;
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
GRANT USAGE ON SCHEMA auth TO authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON SEQUENCES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon, authenticated, service_role;

CREATE SCHEMA IF NOT EXISTS storage;
CREATE TABLE IF NOT EXISTS storage.buckets (id TEXT PRIMARY KEY, name TEXT NOT NULL, public BOOLEAN DEFAULT false, file_size_limit BIGINT, allowed_mime_types TEXT[]);
CREATE TABLE IF NOT EXISTS storage.objects (id UUID PRIMARY KEY DEFAULT gen_random_uuid(), bucket_id TEXT NOT NULL REFERENCES storage.buckets(id), name TEXT NOT NULL, owner UUID, metadata JSONB DEFAULT '{}'::jsonb);
CREATE OR REPLACE FUNCTION storage.foldername(name TEXT) RETURNS TEXT[] LANGUAGE sql IMMUTABLE AS $$
  SELECT (string_to_array(name, '/'))[1:GREATEST(array_length(string_to_array(name, '/'), 1) - 1, 0)];
$$;
GRANT USAGE ON SCHEMA storage TO anon, authenticated, service_role;
GRANT SELECT ON storage.buckets TO anon, authenticated, service_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON storage.objects TO anon, authenticated, service_role;
SQL

# After 029 is applied, snapshot the schema as it was then. The idempotency re-run below
# happens on that copy: re-running 029 on the final schema would recreate its superseded
# 14-argument create_odoo_store_order next to the current one, and the order checks
# further down would then silently exercise the stale function.
apply_migration() {
  $PSQL -d orbit_v74 -f "$1" >/dev/null
  if [ "$1" = "supabase/migrations/029_v74_audit_remediation.sql" ]; then
    $PSQL -d postgres -c "CREATE DATABASE orbit_v74_idem TEMPLATE orbit_v74;" >/dev/null
  fi
}
python3 - <<'PY' | tr -d '\r' | while read -r f; do apply_migration "$f"; done
import json
from pathlib import Path
for rel in json.loads(Path("PROGRESS.json").read_text(encoding="utf-8"))["sql_migration_order"]:
    print(rel)
PY

# Verify 029 idempotency (re-apply cleanly)
$PSQL -d orbit_v74_idem -f supabase/migrations/029_v74_audit_remediation.sql >/dev/null  # 029-era snapshot
echo "  [PASS] Migration 029 idempotent re-run"

# Run PG15 checks for AUD-01..AUD-07
$PSQL -d orbit_v74 <<'SQL'
DO $$
DECLARE
  v_owner_id UUID := '11111111-1111-1111-1111-111111111111';
  v_rest_id  UUID := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
  v_zone_id  UUID := 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb';
  v_prod_id  UUID := 'cccccccc-cccc-cccc-cccc-cccccccccccc';
  v_var_phys UUID := 'dddddddd-dddd-dddd-dddd-dddddddddddd';
  v_var_dyn  UUID := 'eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee';
  v_courier_id UUID;
  v_login_res  JSONB;
  v_token      TEXT;
  v_ord1       JSONB;
  v_ord1_id    UUID;
  v_ord1_rep   JSONB;
  v_assign_res JSONB;
  v_upd_res    JSONB;
  v_rec_res    JSONB;
  v_err        TEXT;
  v_i          INT;
  v_trk_res    JSONB;
BEGIN
  INSERT INTO auth.users (id, email) VALUES (v_owner_id, 'owner@orbit.test');
  INSERT INTO public.restaurants (id, name, slug, owner_id, is_active)
  VALUES (v_rest_id, 'Orbit Test', 'orbit-test', v_owner_id, true);
  INSERT INTO public.restaurant_staff (restaurant_id, user_id, display_name, email, role, is_active)
  VALUES (v_rest_id, v_owner_id, 'Owner', 'owner@orbit.test', 'owner', true);

  INSERT INTO public.delivery_zones (id, restaurant_id, name, fee, is_active)
  VALUES (v_zone_id, v_rest_id, 'Tripoli Center', 10.000, true);

  INSERT INTO public.products (id, restaurant_id, name, base_price, is_active)
  VALUES (v_prod_id, v_rest_id, 'Abaya Silk', 100.000, true);

  INSERT INTO public.product_variants (id, restaurant_id, product_id, sku, size, color, price, cost_price, moving_avg_cost, stock_qty, is_active, is_dynamic)
  VALUES
    (v_var_phys, v_rest_id, v_prod_id, 'ABY-PHYS', 'M', 'Black', 100.000, 60.000, 60.000, 10, true, false),
    -- The dynamic variant carries real value (999 x 45.000 = 44,955.000) so that the
    -- AUD-05 reconciliation check below fails if it is ever counted.
    (v_var_dyn,  v_rest_id, v_prod_id, 'ABY-DYN',  'L', 'Black', 100.000, 45.000, 45.000, 999, true, true);

  PERFORM set_config('request.jwt.claim.sub', v_owner_id::text, true);
  PERFORM public.seed_default_coa(v_rest_id);

  -- AUD-01: create_courier + courier_login
  v_login_res := public.create_courier(v_rest_id, 'Ali Courier', '0911111111', '1234', 'car');
  ASSERT (v_login_res->>'ok')::boolean = true, 'create_courier failed';
  v_courier_id := (v_login_res->>'id')::UUID;

  v_login_res := public.courier_login('orbit-test', '0911111111', '1234');
  ASSERT (v_login_res->>'ok')::boolean = true, 'courier_login failed';
  v_token := v_login_res->>'token';

  -- AUD-07: create_odoo_store_order idempotency_key replay
  v_ord1 := public.create_odoo_store_order(
    v_rest_id, 'Sara', '0922222222', '0922222222', 'Tripoli', NULL, NULL,
    10.000, 0, 'note',
    jsonb_build_array(jsonb_build_object('product_id', v_prod_id, 'variant_id', v_var_phys, 'qty', 1)),
    v_zone_id, NULL, 'idem-v74-001', NULL, NULL, NULL, NULL, NULL, NULL
  );
  v_ord1_id := (v_ord1->>'order_id')::UUID;

  v_ord1_rep := public.create_odoo_store_order(
    v_rest_id, 'Sara', '0922222222', '0922222222', 'Tripoli', NULL, NULL,
    10.000, 0, 'note',
    jsonb_build_array(jsonb_build_object('product_id', v_prod_id, 'variant_id', v_var_phys, 'qty', 1)),
    v_zone_id, NULL, 'idem-v74-001', NULL, NULL, NULL, NULL, NULL, NULL
  );
  ASSERT (v_ord1_rep->>'idempotent_replay')::boolean = true AND (v_ord1_rep->>'order_id')::UUID = v_ord1_id,
    'create_odoo_store_order idempotency replay failed';

  -- AUD-01: assign_courier sets assigned + courier_id
  v_assign_res := public.assign_courier(v_ord1_id, v_courier_id);
  ASSERT (v_assign_res->>'ok')::boolean = true, 'assign_courier failed';

  -- AUD-02: deactivate courier -> courier_update_status MUST reject
  UPDATE public.couriers SET is_active = false WHERE id = v_courier_id;
  v_upd_res := public.courier_update_status(v_token, v_ord1_id, 'delivered', NULL);
  ASSERT (v_upd_res->>'ok')::boolean = false, 'AUD-02 failed: deactivated courier mutated order!';
  UPDATE public.couriers SET is_active = true WHERE id = v_courier_id;

  -- AUD-05: post_inventory_adjustment rejects is_dynamic = true
  BEGIN
    PERFORM public.post_inventory_adjustment(v_rest_id, v_var_dyn, 5, NULL, 'test', 'adj-dyn-1');
    RAISE EXCEPTION 'AUD-05 failed: is_dynamic adjustment was allowed!';
  EXCEPTION WHEN OTHERS THEN
    v_err := SQLERRM;
    ASSERT v_err LIKE '%DYNAMIC_VARIANT_FORBIDDEN%', 'Unexpected error for dynamic adjustment: ' || v_err;
  END;

  -- AUD-05: get_reconciliation_report excludes is_dynamic = true.
  -- Since v8.5.0 AUD-01 the IAS 2 subledger = stock on hand + unposted order lines:
  -- 9 on hand (10 - 1 for v_ord1) + 1 pending on v_ord1 = 10 * 60.000 = 600.000.
  -- Including the dynamic variant would add 999 x 45.000 = 44,955.000 (45,555.000).
  ASSERT (SELECT stock_qty * moving_avg_cost FROM public.product_variants WHERE id = v_var_dyn) = 44955.000,
    'AUD-05 test setup: dynamic variant must carry non-zero stock value, otherwise excluding it proves nothing';
  v_rec_res := public.get_reconciliation_report(v_rest_id, NULL);
  ASSERT ((v_rec_res->'inventory'->>'subledger_valuation')::numeric) = 600.000,
    'AUD-05 failed: reconciliation included is_dynamic or wrong valuation: ' || v_rec_res::text;

  -- AUD-03: track_order_public ignores spoofed cf-connecting-ip when x-real-ip is fixed
  PERFORM set_config('request.headers', '{"x-real-ip":"203.0.113.99","cf-connecting-ip":"198.51.100.1"}', true);
  FOR v_i IN 1..30 LOOP
    PERFORM set_config('request.headers', json_build_object('x-real-ip', '203.0.113.99', 'cf-connecting-ip', '198.51.100.' || v_i)::text, true);
    v_trk_res := public.track_order_public(v_rest_id, 'NOPE' || v_i, NULL);
  END LOOP;
  PERFORM set_config('request.headers', '{"x-real-ip":"203.0.113.99","cf-connecting-ip":"198.51.100.250"}', true);
  v_trk_res := public.track_order_public(v_rest_id, 'NOPE31', NULL);  -- 053 dropped the 2-arg overload
  ASSERT (v_trk_res->>'ok')::boolean = false AND (v_trk_res->>'error') LIKE '%محاولات كثيرة%',
    'AUD-03 failed: spoofed cf-connecting-ip bypassed track_order_public rate limit!';

  RAISE NOTICE 'PASS: AUD-01..07 PG15 assertions verified!';
END $$;
SQL
echo "  [PASS] PG15 AUD-01..07 adversarial assertions"

# JS/TS checks for AUD-01, AUD-04, AUD-06, AUD-09
if grep -q "insertStaffRow('couriers'" js/admin-app.js; then
  echo "  [FAIL] AUD-01: insertStaffRow('couriers') still present in admin-app.js"
  exit 1
fi
if grep -q "o.status = 'failed_delivery'" js/admin-app.js; then
  echo "  [FAIL] AUD-04: failed_delivery write still present in admin-app.js"
  exit 1
fi
grep -q "delivery_failed:" js/storefront-app.js
grep -q "Supabase.refreshSession" js/admin-reports.js
grep -q "status: 503" supabase/functions/telegram-notify/index.ts
echo "  [PASS] Frontend & Edge static checks (AUD-01, AUD-04, AUD-06, AUD-09)"
echo "=== v7.4 Red-Team Regression Suite: ALL PASS ==="
