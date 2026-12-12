#!/usr/bin/env bash
set -euo pipefail
export PGTZ=Africa/Tripoli

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

PG_BIN="${PG_BIN:-/usr/lib/postgresql/15/bin}"
PGDATA="/tmp/pgdata_orbit_v75_$$"
PGPORT=$((5640 + ($$ % 400)))

cleanup() {
  if [ -d "$PGDATA" ]; then
    "$PG_BIN/pg_ctl" -D "$PGDATA" -m immediate stop >/dev/null 2>&1 || true
    rm -rf "$PGDATA"
  fi
}
trap cleanup EXIT

"$PG_BIN/initdb" -D "$PGDATA" -U postgres --auth=trust --encoding=UTF8 --locale=C.UTF-8 >/dev/null
"$PG_BIN/pg_ctl" -D "$PGDATA" -l "/tmp/pg_orbit_v75_$$.log" -o "-k /tmp -p $PGPORT -c listen_addresses=''" start >/dev/null

PSQL="$PG_BIN/psql -h /tmp -p $PGPORT -U postgres -v ON_ERROR_STOP=1 -t -A"
$PSQL -c "CREATE DATABASE orbit_v75;" >/dev/null

$PSQL -d orbit_v75 <<'SQL' >/dev/null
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
CREATE OR REPLACE FUNCTION auth.role() RETURNS TEXT LANGUAGE sql STABLE AS $$
  SELECT COALESCE(NULLIF(current_setting('request.jwt.claim.role', true), ''), current_user::text);
$$;
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
GRANT USAGE ON SCHEMA auth TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON SEQUENCES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon, authenticated, service_role;

CREATE SCHEMA IF NOT EXISTS storage;
CREATE TABLE IF NOT EXISTS storage.buckets (id TEXT PRIMARY KEY, name TEXT NOT NULL, public BOOLEAN DEFAULT false, file_size_limit BIGINT, allowed_mime_types TEXT[]);
CREATE TABLE IF NOT EXISTS storage.objects (id UUID PRIMARY KEY DEFAULT gen_random_uuid(), bucket_id TEXT NOT NULL REFERENCES storage.buckets(id), name TEXT NOT NULL, owner UUID, metadata JSONB DEFAULT '{}'::jsonb);
CREATE OR REPLACE FUNCTION storage.foldername(name TEXT) RETURNS TEXT[] LANGUAGE sql IMMUTABLE AS $$
  SELECT string_to_array(name, '/');
$$;
GRANT USAGE ON SCHEMA storage TO anon, authenticated, service_role;
CREATE EXTENSION IF NOT EXISTS pgcrypto;
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
SQL

mapfile -t MIGRATIONS < <(python3 -c '
import json
with open("PROGRESS.json", "r", encoding="utf-8") as f:
    for p in json.load(f)["sql_migration_order"]:
        print(p)
' | tr -d '\r')

for m in "${MIGRATIONS[@]}"; do
  $PSQL -d orbit_v75 -f "$m" >/dev/null
  # Snapshot the schema as it was when 032_v75_p2_integrity_and_cleanup.sql was the latest migration.
  # The idempotency re-run below happens on this copy: re-running an old migration on the
  # final schema would recreate superseded function signatures (e.g. post_purchase_invoice,
  # post_order_sale_accounting) next to the current ones and make later calls ambiguous.
  if [ "$m" = "supabase/migrations/032_v75_p2_integrity_and_cleanup.sql" ]; then
    $PSQL -c "CREATE DATABASE orbit_v75_idem TEMPLATE orbit_v75;" >/dev/null
  fi
done

# Verify idempotent re-run of 030, 031, 032 (on the 032-era snapshot)
for m in supabase/migrations/030_v75_p0_guards_and_cod.sql supabase/migrations/031_v75_p1_rls_and_ratelimit.sql supabase/migrations/032_v75_p2_integrity_and_cleanup.sql; do
  $PSQL -d orbit_v75_idem -f "$m" >/dev/null
done
echo "  [PASS] Migrations 030..032 idempotent re-run"

$PSQL -d orbit_v75 <<'SQL'
DO $$
DECLARE
  v_owner_id     UUID := gen_random_uuid();
  v_cashier_id   UUID := gen_random_uuid();
  v_stranger_id  UUID := gen_random_uuid();
  v_rest_id      UUID := gen_random_uuid();
  v_rest_inact   UUID := gen_random_uuid();
  v_cat_id       UUID := gen_random_uuid();
  v_cat_inact    UUID := gen_random_uuid();
  v_prod_id      UUID := gen_random_uuid();
  v_var_stock    UUID := gen_random_uuid();
  v_var_dyn      UUID := gen_random_uuid();
  v_sup_id       UUID := gen_random_uuid();
  v_courier_id   UUID := gen_random_uuid();
  v_order_id     UUID := gen_random_uuid();
  v_order_fail   UUID := gen_random_uuid();
  v_res          JSONB;
  v_err          TEXT;
  v_cnt          INT;
  v_assign_st    TEXT;
BEGIN
  INSERT INTO auth.users (id, email) VALUES
    (v_owner_id, 'owner75@test.ly'),
    (v_cashier_id, 'cashier75@test.ly'),
    (v_stranger_id, 'stranger75@test.ly');

  INSERT INTO public.restaurants (id, name, slug, owner_id, is_active) VALUES
    (v_rest_id, 'Orbit V75 Store', 'orbit-v75', v_owner_id, true),
    (v_rest_inact, 'Orbit V75 Inactive', 'orbit-v75-off', v_owner_id, false);

  PERFORM public.seed_default_coa(v_rest_id);

  INSERT INTO public.restaurant_staff (restaurant_id, user_id, role, is_active) VALUES
    (v_rest_id, v_cashier_id, 'cashier', true);

  INSERT INTO public.categories (id, restaurant_id, name, is_active) VALUES
    (v_cat_id, v_rest_id, 'Dresses', true),
    (v_cat_inact, v_rest_inact, 'Inactive Dresses', true);

  INSERT INTO public.products (id, restaurant_id, category_id, name, base_price, is_active)
  VALUES (v_prod_id, v_rest_id, v_cat_id, 'Abaya Silk', 120.000, true);

  INSERT INTO public.product_variants (id, restaurant_id, product_id, sku, price, stock_qty, moving_avg_cost, cost_price, is_dynamic, is_active) VALUES
    (v_var_stock, v_rest_id, v_prod_id, 'ABY-S-BLK', 120.000, 10, 60.0000, 60.000, false, true),
    (v_var_dyn,   v_rest_id, v_prod_id, 'ABY-DYN',   120.000,  0,  0.0000,  0.000, true,  true);

  INSERT INTO public.suppliers (id, restaurant_id, code, name, is_active)
  VALUES (v_sup_id, v_rest_id, 'SUP-01', 'Tripoli Textile Co', true);

  INSERT INTO public.couriers (id, restaurant_id, full_name, phone, pin_hash, is_active)
  VALUES (v_courier_id, v_rest_id, 'Mansour', '0915555555', crypt('5678', gen_salt('bf')), true);

  INSERT INTO public.orders (id, restaurant_id, display_number, tracking_code, order_type, status, customer_name, customer_phone, subtotal_amount, delivery_fee, total_amount, deposit_paid, returned_amount, cod_receivable_adjustment, payment_method, payment_status) VALUES
    (v_order_id,   v_rest_id, 7501, 'TRK-7501', 'store_delivery', 'accepted', 'Nadia', '0921111111', 120.000, 10.000, 130.000, 20.000, 30.000, -30.000, 'cash', 'cod_pending'),
    (v_order_fail, v_rest_id, 7502, 'TRK-7502', 'store_delivery', 'accepted', 'Salma', '0922222222', 120.000, 10.000, 130.000,  0.000,  0.000,   0.000, 'cash', 'cod_pending');

  INSERT INTO public.order_items (order_id, restaurant_id, variant_id, dish_name, quantity, unit_price, unit_cost_snapshot) VALUES
    (v_order_fail, v_rest_id, v_var_stock, 'Abaya Silk', 1, 120.000, 60.000);

  -- AUD-01: direct stock & order writes blocked even for owner under authenticated role
  PERFORM set_config('request.jwt.claim.sub', v_owner_id::text, true);
  BEGIN
    SET LOCAL ROLE authenticated;
    UPDATE public.product_variants SET stock_qty = 999 WHERE id = v_var_stock;
    RAISE EXCEPTION 'AUD-01 FAIL: direct stock_qty update succeeded';
  EXCEPTION WHEN OTHERS THEN
    RESET ROLE;
    v_err := SQLERRM;
    IF position('DIRECT_STOCK_UPDATE_FORBIDDEN' in v_err) = 0 AND position('permission denied' in lower(v_err)) = 0 THEN
      RAISE EXCEPTION 'AUD-01 stock unexpected: %', v_err;
    END IF;
  END;

  BEGIN
    SET LOCAL ROLE authenticated;
    UPDATE public.orders SET total_amount = 1 WHERE id = v_order_id;
    RAISE EXCEPTION 'AUD-01 FAIL: direct orders total update succeeded';
  EXCEPTION WHEN OTHERS THEN
    RESET ROLE;
    v_err := SQLERRM;
    IF position('DIRECT_ORDER_FINANCIAL_UPDATE_FORBIDDEN' in v_err) = 0 AND position('permission denied' in lower(v_err)) = 0 THEN
      RAISE EXCEPTION 'AUD-01 order unexpected: %', v_err;
    END IF;
  END;

  -- AUD-02: track_order_public cod_due = 130 - 20 + (-30) = 80.000 (not 130-20-30-30=50)
  v_res := public.track_order_public(v_rest_id, 'TRK-7501', NULL);  -- 053 dropped the 2-arg overload (it passed NULL phone_last4)
  IF NOT (v_res->>'ok')::boolean OR ((v_res->'order'->>'cod_due')::numeric <> 80.000) THEN
    RAISE EXCEPTION 'AUD-02 FAIL track_order_public cod_due: %', v_res;
  END IF;

  -- AUD-07: cashier can assign and unassign (NULL) courier
  PERFORM set_config('request.jwt.claim.sub', v_cashier_id::text, true);
  v_res := public.assign_courier(v_order_fail, v_courier_id);
  IF NOT (v_res->>'ok')::boolean THEN
    RAISE EXCEPTION 'AUD-07 FAIL assign: %', v_res;
  END IF;
  v_res := public.assign_courier(v_order_fail, NULL);
  IF NOT (v_res->>'ok')::boolean THEN
    RAISE EXCEPTION 'AUD-07 FAIL unassign: %', v_res;
  END IF;

  -- Re-assign before failed delivery test (AUD-13)
  v_res := public.assign_courier(v_order_fail, v_courier_id);
  IF NOT (v_res->>'ok')::boolean THEN
    RAISE EXCEPTION 'AUD-13 setup assign failed: %', v_res;
  END IF;

  -- AUD-13: record_failed_delivery_accounting updates delivery_assignments.status = 'delivery_failed'
  v_res := public.record_failed_delivery_accounting(v_rest_id, v_order_fail, 'store', CURRENT_DATE, 'No answer', 'fd-7502');
  IF NOT (v_res->>'ok')::boolean THEN
    RAISE EXCEPTION 'AUD-13 FAIL rpc: %', v_res;
  END IF;
  SELECT count(*) INTO v_cnt FROM public.delivery_assignments WHERE order_id = v_order_fail AND status = 'delivery_failed';
  IF v_cnt <> 1 THEN
    RAISE EXCEPTION 'AUD-13 FAIL expected 1 delivery_failed assignment, got %', v_cnt;
  END IF;
  SELECT count(*) INTO v_cnt FROM public.delivery_assignments WHERE order_id = v_order_fail AND status IN ('assigned', 'out_for_delivery');
  IF v_cnt <> 0 THEN
    RAISE EXCEPTION 'AUD-13 FAIL active assignments remain: %', v_cnt;
  END IF;

  -- AUD-09a: authenticated cannot SELECT owner_id; resolve_my_restaurant_role works
  BEGIN
    SET LOCAL ROLE authenticated;
    EXECUTE 'SELECT owner_id FROM public.restaurants LIMIT 1';
    RAISE EXCEPTION 'AUD-09a FAIL: owner_id selectable by authenticated';
  EXCEPTION WHEN OTHERS THEN
    RESET ROLE;
    IF position('permission denied' in lower(SQLERRM)) = 0 THEN
      RAISE EXCEPTION 'AUD-09a unexpected: %', SQLERRM;
    END IF;
  END;

  PERFORM set_config('request.jwt.claim.sub', v_owner_id::text, true);
  v_res := public.resolve_my_restaurant_role('orbit-v75');
  IF NOT (v_res->>'ok')::boolean OR NOT (v_res->>'is_owner')::boolean THEN
    RAISE EXCEPTION 'AUD-09a FAIL owner role: %', v_res;
  END IF;

  -- AUD-09b: inactive restaurant categories hidden from public
  PERFORM set_config('request.jwt.claim.sub', v_stranger_id::text, true);
  SET LOCAL ROLE authenticated;
  SELECT count(*) INTO v_cnt FROM public.categories WHERE id = v_cat_inact;
  RESET ROLE;
  IF v_cnt <> 0 THEN
    RAISE EXCEPTION 'AUD-09b FAIL inactive category visible';
  END IF;

  -- AUD-09c: bad slug returns STORE_NOT_FOUND
  v_res := public.get_storefront_bundle('missing-store-75');
  IF (v_res->>'ok')::boolean OR (v_res->>'error') <> 'STORE_NOT_FOUND' THEN
    RAISE EXCEPTION 'AUD-09c FAIL: %', v_res;
  END IF;

  -- AUD-09d: NULL-IP rate limit fingerprint isolation
  IF public._rate_limit_client_fp('A') = public._rate_limit_client_fp('B') THEN
    RAISE EXCEPTION 'AUD-09d FAIL: fingerprint collision';
  END IF;

  -- AUD-14: post_purchase_invoice rejects is_dynamic = true variants
  PERFORM set_config('request.jwt.claim.sub', v_owner_id::text, true);
  BEGIN
    PERFORM public.post_purchase_invoice(
      v_rest_id,
      v_sup_id,
      CURRENT_DATE,
      'cash',
      jsonb_build_array(jsonb_build_object('variant_id', v_var_dyn, 'qty', 2, 'unit_cost', 50)),
      0, 0, 0,
      'SUP-7501', NULL, '', 'pur-dyn-75', 'LYD', 1.0
    );
    RAISE EXCEPTION 'AUD-14 FAIL: dynamic variant purchase succeeded';
  EXCEPTION WHEN OTHERS THEN
    IF position('DYNAMIC_VARIANT_NOT_STOCKED' in SQLERRM) = 0 THEN
      RAISE EXCEPTION 'AUD-14 FAIL unexpected: %', SQLERRM;
    END IF;
  END;

  RAISE NOTICE 'PASS: AUD-01..14 PG15 assertions verified!';
END $$;
SQL
echo "  [PASS] PG15 AUD-01..14 adversarial assertions"

python3 - << 'EOF'
with open('js/boutique-core.js', 'r', encoding='utf-8') as f:
    core = f.read()
assert 'free_threshold:' in core and 'min_order:' in core, "AUD-04 core zones missing"

with open('js/storefront-app.js', 'r', encoding='utf-8') as f:
    sf = f.read()
assert 'free_threshold' in sf, "AUD-04 storefront missing"
assert 'stock_qty' in sf, "AUD-05 storefront stock cap missing"
assert 'computeOrderFingerprint' in sf, "AUD-08 fingerprint missing"

with open('supabase/functions/telegram-notify/index.ts', 'r', encoding='utf-8') as f:
    tg = f.read()
assert 'payload.total < 0' in tg, "AUD-06 telegram-notify total < 0 missing"

with open('js/admin-app.js', 'r', encoding='utf-8') as f:
    adm = f.read()
assert "res === 'archived'" in adm, "AUD-10 archived string check missing"
# v8.4.0-P2 moved the hero-style picker into the White-Label Theme Studio module
with open('js/admin-theme-studio.js', 'r', encoding='utf-8') as f:
    studio = f.read()
assert "c.heroStyle === s.id ? 'active-hero'" in studio, "AUD-11 active-hero missing (admin-theme-studio.js)"
assert 'Supabase.assignCourier(o.id, courierId || null)' in adm, "AUD-07 assignCourier NULL missing"

with open('js/admin-reports.js', 'r', encoding='utf-8') as f:
    rep = f.read()
assert 'deposit_paid' in rep and 'inventoryAdjustments' in rep and 'cod_receivable_adjustment' in rep, "AUD-12 local ledger alignment missing"

with open('js/admin-erp-ops.js', 'r', encoding='utf-8') as f:
    erp = f.read()
assert 'posting_date: pDate' in erp and 'posting_date: openDate' not in erp, "AUD-03 pDate fix missing"

print("  [PASS] Frontend & Edge static checks (AUD-01..14)")
EOF

echo "=== v7.5 Red-Team Regression Suite: ALL PASS ==="
