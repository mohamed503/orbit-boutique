#!/usr/bin/env bash
set -euo pipefail
export PGTZ=Africa/Tripoli

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

PG_BIN="${PG_BIN:-/usr/lib/postgresql/15/bin}"
PGDATA="/tmp/pgdata_orbit_v76_$$"
PGPORT=$((5740 + ($$ % 400)))

cleanup() {
  if [ -d "$PGDATA" ]; then
    "$PG_BIN/pg_ctl" -D "$PGDATA" -m immediate stop >/dev/null 2>&1 || true
    rm -rf "$PGDATA"
  fi
  rm -f "/tmp/pg_orbit_v76_$$.log"
}
trap cleanup EXIT

"$PG_BIN/initdb" -D "$PGDATA" -U postgres --auth=trust --encoding=UTF8 --locale=C.UTF-8 >/dev/null
"$PG_BIN/pg_ctl" -D "$PGDATA" -l "/tmp/pg_orbit_v76_$$.log" -o "-k /tmp -p $PGPORT -c listen_addresses=''" start >/dev/null

PSQL="$PG_BIN/psql -h /tmp -p $PGPORT -U postgres -v ON_ERROR_STOP=1 -t -A"
$PSQL -c "CREATE DATABASE orbit_v76;" >/dev/null

# Bootstrap exact Supabase production roles + ALTER DEFAULT PRIVILEGES
$PSQL -d orbit_v76 <<'SQL' >/dev/null
CREATE SCHEMA IF NOT EXISTS auth;
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN CREATE ROLE anon NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN CREATE ROLE service_role NOLOGIN BYPASSRLS; END IF;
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
ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY;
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
  $PSQL -d orbit_v76 -f "$m" >/dev/null
  # Snapshot the schema as it was when 035_v76_p2_fk_indexes_and_precision.sql was the latest migration.
  # The idempotency re-run below happens on this copy: re-running an old migration on the
  # final schema would recreate superseded function signatures (e.g. post_purchase_invoice,
  # post_order_sale_accounting) next to the current ones and make later calls ambiguous.
  if [ "$m" = "supabase/migrations/035_v76_p2_fk_indexes_and_precision.sql" ]; then
    $PSQL -c "CREATE DATABASE orbit_v76_idem TEMPLATE orbit_v76;" >/dev/null
  fi
done

# Idempotent re-run check for v7.6 migrations present
for m in \
  supabase/migrations/033_v76_p0_ownership_and_rpc_lockdown.sql \
  supabase/migrations/034_v76_p1_orders_ratelimit_and_returns.sql \
  supabase/migrations/035_v76_p2_fk_indexes_and_precision.sql; do
  if [ -f "$m" ]; then
    $PSQL -d orbit_v76_idem -f "$m" >/dev/null  # 035-era snapshot
    echo "  [PASS] Idempotent re-run: $m"
  fi
done

$PSQL -d orbit_v76 <<'SQL'
DO $$
DECLARE
  v_owner_id    UUID := gen_random_uuid();
  v_manager_id  UUID := gen_random_uuid();
  v_cashier_id  UUID := gen_random_uuid();
  v_rest_id     UUID := gen_random_uuid();
  v_cat_id      UUID := gen_random_uuid();
  v_prod_id     UUID := gen_random_uuid();
  v_var_id      UUID := gen_random_uuid();
  v_courier_id  UUID := gen_random_uuid();
  v_order_fail  UUID := gen_random_uuid();
  v_order_dep   UUID := gen_random_uuid();
  v_order_ret   UUID := gen_random_uuid();
  v_res         JSONB;
  v_cod_exp     NUMERIC(15,3);
  v_blocked     BOOLEAN;
  v_i           INT;
BEGIN
  INSERT INTO auth.users (id, email) VALUES
    (v_owner_id,   'owner76@test.ly'),
    (v_manager_id, 'manager76@test.ly'),
    (v_cashier_id, 'cashier76@test.ly');

  INSERT INTO public.restaurants (id, slug, name, owner_id, is_active, timezone)
  VALUES (v_rest_id, 'orbit-v76', 'Orbit v76 Test', v_owner_id, true, 'Africa/Tripoli');

  INSERT INTO public.restaurant_staff (restaurant_id, user_id, role, display_name, is_active) VALUES
    (v_rest_id, v_manager_id, 'manager', 'Test Manager', true),
    (v_rest_id, v_cashier_id, 'cashier', 'Test Cashier', true);

  INSERT INTO public.categories (id, restaurant_id, name, is_active)
  VALUES (v_cat_id, v_rest_id, 'Dresses', true);

  INSERT INTO public.products (id, restaurant_id, category_id, name, slug, base_price, is_active)
  VALUES (v_prod_id, v_rest_id, v_cat_id, 'Abaya Silk', 'abaya-silk-76', 150.000, true);

  INSERT INTO public.product_variants (id, restaurant_id, product_id, sku, price, cost_price, moving_avg_cost, stock_qty, is_active)
  VALUES (v_var_id, v_rest_id, v_prod_id, 'SKU-V76-01', 150.000, 80.000, 80.000, 50, true);

  INSERT INTO public.couriers (id, restaurant_id, full_name, phone, pin_hash, is_active)
  VALUES (v_courier_id, v_rest_id, 'Courier 76', '0911111176', crypt('1234', gen_salt('bf')), true);

  INSERT INTO public.orders (
    id, restaurant_id, service_date, display_number, cycle_number, tracking_code,
    order_type, source_channel, customer_name, customer_phone,
    payment_method, payment_status, status, subtotal_amount, delivery_fee, total_amount, deposit_paid, returned_amount
  ) VALUES
    (v_order_fail, v_rest_id, current_date, 1, 1, 'OB-V76FAIL', 'store_delivery', 'storefront',
     'Sara', '0910000001', 'cod', 'cod_pending', 'delivery_failed', 150.000, 10.000, 160.000, 0, 0),
    (v_order_dep, v_rest_id, current_date, 2, 1, 'OB-V76DEP', 'store_delivery', 'storefront',
     'Mona', '0910000002', 'cod', 'cod_pending', 'accepted', 150.000, 10.000, 160.000, 30.500, 0),
    (v_order_ret, v_rest_id, current_date, 3, 1, 'OB-V76RET', 'store_delivery', 'storefront',
     'Huda', '0910000003', 'cod', 'cod_pending', 'delivered', 300.000, 10.000, 310.000, 0, 150.000);

  INSERT INTO public.order_items (
    restaurant_id, order_id, dish_id, variant_id, sku, dish_name, unit_price, unit_cost_snapshot, quantity, returned_qty
  ) VALUES (
    v_rest_id, v_order_ret, v_prod_id, v_var_id, 'SKU-V76-01', 'Abaya Silk', 150.000, 80.000, 2, 1
  );

  -- ==========================================================================
  -- PHASE 1: AUD-01..04
  -- ==========================================================================
  IF has_column_privilege('authenticated', 'public.restaurants', 'owner_id', 'UPDATE') THEN
    RAISE EXCEPTION 'FAIL AUD-01: authenticated still has UPDATE privilege on restaurants.owner_id';
  END IF;

  v_blocked := false;
  PERFORM set_config('request.jwt.claim.sub', v_manager_id::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
  SET LOCAL ROLE authenticated;
  BEGIN
    UPDATE public.restaurants SET owner_id = v_manager_id WHERE id = v_rest_id;
  EXCEPTION WHEN OTHERS THEN
    v_blocked := true;
  END;
  RESET ROLE;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'FAIL AUD-01: manager was able to hijack restaurants.owner_id!';
  END IF;

  PERFORM set_config('request.jwt.claim.sub', v_manager_id::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
  SET LOCAL ROLE authenticated;
  UPDATE public.restaurants SET phone = '0919999999' WHERE id = v_rest_id;
  RESET ROLE;
  RAISE NOTICE '  [PASS] AUD-01: restaurants.owner_id locked against manager hijack (safe columns still mutable)';

  IF has_function_privilege('authenticated', 'public.update_shipment_status(uuid, text, uuid, text, text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.update_shipment_status(uuid, text, uuid, text, text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL AUD-02: update_shipment_status is still executable by anon or authenticated';
  END IF;
  RAISE NOTICE '  [PASS] AUD-02: update_shipment_status revoked from PUBLIC, anon, authenticated';

  PERFORM set_config('request.jwt.claim.sub', v_cashier_id::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
  SET LOCAL ROLE authenticated;
  v_res := public.assign_courier(v_order_fail, v_courier_id);
  RESET ROLE;
  IF COALESCE((v_res->>'ok')::boolean, false) IS TRUE THEN
    RAISE EXCEPTION 'FAIL AUD-03: assign_courier resurrected a delivery_failed order: %', v_res;
  END IF;

  PERFORM set_config('request.jwt.claim.sub', v_cashier_id::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
  SET LOCAL ROLE authenticated;
  v_res := public.assign_courier(v_order_dep, v_courier_id);
  RESET ROLE;
  IF COALESCE((v_res->>'ok')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL AUD-03: assign_courier failed on valid accepted order: %', v_res;
  END IF;
  SELECT cod_expected INTO v_cod_exp FROM public.delivery_assignments WHERE order_id = v_order_dep ORDER BY assigned_at DESC LIMIT 1;
  IF v_cod_exp IS DISTINCT FROM 129.500 THEN
    RAISE EXCEPTION 'FAIL AUD-03: expected cod_expected=129.500 (160.000 - 30.500 deposit), got %', v_cod_exp;
  END IF;
  RAISE NOTICE '  [PASS] AUD-03: assign_courier blocks delivery_failed & computes 3dp net COD (129.500)';

  IF has_function_privilege('anon', 'public.next_queue_number(uuid, date)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.next_queue_number(uuid, date)', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL AUD-04: next_queue_number executable by anon or authenticated';
  END IF;
  IF has_function_privilege('anon', 'public.auto_archive_stale_ready_orders()', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.auto_archive_stale_ready_orders()', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL AUD-04: auto_archive_stale_ready_orders executable by anon or authenticated';
  END IF;
  IF has_function_privilege('anon', 'public._rate_limit_client_fp(text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public._rate_limit_client_fp(text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL AUD-04: _rate_limit_client_fp executable by anon or authenticated';
  END IF;
  IF has_function_privilege('anon', 'public.assign_courier(uuid, uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.create_courier(uuid, text, text, text, text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.has_restaurant_role(uuid, text[])', 'EXECUTE')
     OR has_function_privilege('anon', 'public.safe_delete_or_archive_variant(uuid, text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.sync_product_variants(uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.get_period_analytics(uuid, integer)', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL AUD-04: staff-only RPCs still executable by anon under Supabase default privileges';
  END IF;
  RAISE NOTICE '  [PASS] AUD-04: internal & staff-only RPCs revoked from anon/authenticated';

  -- ==========================================================================
  -- PHASE 2: AUD-05, AUD-06, AUD-07, AUD-08, AUD-10
  -- ==========================================================================

  -- AUD-05a: Direct INSERT into public.orders by authenticated manager MUST be blocked
  v_blocked := false;
  PERFORM set_config('request.jwt.claim.sub', v_manager_id::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
  SET LOCAL ROLE authenticated;
  BEGIN
    INSERT INTO public.orders (
      restaurant_id, service_date, display_number, cycle_number, tracking_code,
      order_type, source_channel, customer_name, customer_phone,
      payment_method, payment_status, status, subtotal_amount, delivery_fee, total_amount
    ) VALUES (
      v_rest_id, current_date, 99, 1, 'OB-FORGED', 'store_delivery', 'storefront',
      'Evil', '0910009999', 'cash', 'paid', 'delivered', 100.000, 0, 100.000
    );
  EXCEPTION WHEN OTHERS THEN
    v_blocked := true;
  END;
  RESET ROLE;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'FAIL AUD-05: authenticated manager was able to INSERT directly into public.orders!';
  END IF;

  -- AUD-05b: Direct UPDATE of payment_status / payment_method by authenticated manager MUST be blocked
  v_blocked := false;
  PERFORM set_config('request.jwt.claim.sub', v_manager_id::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
  SET LOCAL ROLE authenticated;
  BEGIN
    UPDATE public.orders SET payment_status = 'paid', payment_method = 'cash' WHERE id = v_order_dep;
  EXCEPTION WHEN OTHERS THEN
    v_blocked := true;
  END;
  RESET ROLE;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'FAIL AUD-05: authenticated manager was able to mutate payment_status/payment_method directly!';
  END IF;
  RAISE NOTICE '  [PASS] AUD-05: direct orders INSERT and payment_status/payment_method UPDATE blocked';

  -- AUD-06a: track_order_public with NULL IP and distinct guessed codes MUST rate-limit on 31st call
  PERFORM set_config('request.headers', '{"user-agent":"BruteBot/1.0"}', true);
  PERFORM set_config('request.jwt.claim.sub', '', true);
  PERFORM set_config('request.jwt.claim.role', 'anon', true);
  SET LOCAL ROLE anon;
  FOR v_i IN 1..30 LOOP
    v_res := public.track_order_public(v_rest_id, 'OB-GUESS' || lpad(v_i::text, 3, '0'), NULL);
  END LOOP;
  v_res := public.track_order_public(v_rest_id, 'OB-GUESS031', NULL);  -- 053 dropped the 2-arg overload
  RESET ROLE;
  IF COALESCE(v_res->>'error', '') NOT LIKE '%محاولات كثيرة%' THEN
    RAISE EXCEPTION 'FAIL AUD-06: track_order_public NULL-IP brute-force with distinct codes was NOT rate-limited: %', v_res;
  END IF;

  -- AUD-06b: validate_promo_code with NULL IP and distinct guessed codes MUST rate-limit on 21st call
  SET LOCAL ROLE anon;
  FOR v_i IN 1..20 LOOP
    v_res := public.validate_promo_code(v_rest_id, 'PROMO' || lpad(v_i::text, 3, '0'), 100.000);
  END LOOP;
  v_res := public.validate_promo_code(v_rest_id, 'PROMO021', 100.000);
  RESET ROLE;
  IF COALESCE(v_res->>'error', '') NOT LIKE '%تم تجاوز الحد المسموح%' THEN
    RAISE EXCEPTION 'FAIL AUD-06: validate_promo_code NULL-IP brute-force with distinct codes was NOT rate-limited: %', v_res;
  END IF;

  -- AUD-06c: create_odoo_store_order with NULL IP and rotating phones MUST rate-limit on 11th call
  v_blocked := false;
  SET LOCAL ROLE anon;
  FOR v_i IN 1..10 LOOP
    PERFORM public.create_odoo_store_order(
      v_rest_id, 'Guest ' || v_i, '09188800' || lpad(v_i::text, 2, '0'), '', 'Tripoli',
      NULL, NULL, 0, 0, '',
      jsonb_build_array(jsonb_build_object('variant_id', v_var_id, 'qty', 1)),
      NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL
    );
  END LOOP;
  BEGIN
    PERFORM public.create_odoo_store_order(
      v_rest_id, 'Guest 11', '0918880011', '', 'Tripoli',
      NULL, NULL, 0, 0, '',
      jsonb_build_array(jsonb_build_object('variant_id', v_var_id, 'qty', 1)),
      NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL
    );
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%RATE_LIMIT_EXCEEDED%' THEN
      v_blocked := true;
    END IF;
  END;
  RESET ROLE;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'FAIL AUD-06: create_odoo_store_order NULL-IP rotating-phone spam was NOT rate-limited on 11th call!';
  END IF;
  RAISE NOTICE '  [PASS] AUD-06: NULL-IP rate-limiting enforced across track_order_public, validate_promo_code & create_odoo_store_order';

  -- AUD-07: record_failed_delivery_accounting MUST reject orders with existing partial returns
  v_blocked := false;
  PERFORM set_config('request.jwt.claim.sub', v_manager_id::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
  SET LOCAL ROLE authenticated;
  BEGIN
    PERFORM public.record_failed_delivery_accounting(v_rest_id, v_order_ret, 'store', current_date, 'test partial return guard');
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%PARTIAL_RETURN_EXISTS%' THEN
      v_blocked := true;
    END IF;
  END;
  RESET ROLE;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'FAIL AUD-07: record_failed_delivery_accounting allowed failed delivery on order with partial return!';
  END IF;
  RAISE NOTICE '  [PASS] AUD-07: record_failed_delivery_accounting blocks orders with existing partial returns';

  -- AUD-08: create_courier MUST reject cashier role (owner/manager only)
  PERFORM set_config('request.jwt.claim.sub', v_cashier_id::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
  SET LOCAL ROLE authenticated;
  v_res := public.create_courier(v_rest_id, 'Rogue Courier', '0917777777', '9999', 'bike');
  RESET ROLE;
  IF COALESCE((v_res->>'ok')::boolean, false) IS TRUE THEN
    RAISE EXCEPTION 'FAIL AUD-08: cashier was able to call create_courier: %', v_res;
  END IF;

  PERFORM set_config('request.jwt.claim.sub', v_manager_id::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
  SET LOCAL ROLE authenticated;
  v_res := public.create_courier(v_rest_id, 'Legit Courier', '0917777778', '9999', 'bike');
  RESET ROLE;
  IF COALESCE((v_res->>'ok')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL AUD-08: manager was blocked from calling create_courier: %', v_res;
  END IF;
  RAISE NOTICE '  [PASS] AUD-08: create_courier restricted to owner/manager only';

  -- AUD-10: get_executive_analytics MUST NOT be executable by anon or authenticated
  IF has_function_privilege('anon', 'public.get_executive_analytics(uuid, integer)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.get_executive_analytics(uuid, integer)', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL AUD-10: get_executive_analytics is still executable by anon or authenticated';
  END IF;
  RAISE NOTICE '  [PASS] AUD-10: get_executive_analytics revoked from PUBLIC, anon, authenticated';

  -- ==========================================================================
  -- PHASE 4: AUD-09 (DB), AUD-11, AUD-12, AUD-14, AUD-15
  -- ==========================================================================
  DECLARE
    v_stranger_id  UUID := gen_random_uuid();
    v_sup_id       UUID := gen_random_uuid();
    v_order_can    UUID := gen_random_uuid();
    v_order_ml     UUID := gen_random_uuid();
    v_unidx_cnt    INT;
    v_cnt          INT;
    v_sm_sum       NUMERIC(15,3);
    v_inv_id       UUID;
    v_inv_sub      NUMERIC(15,3);
    v_lines_sum    NUMERIC(15,3);
  BEGIN
    INSERT INTO auth.users (id, email) VALUES (v_stranger_id, 'stranger76@test.ly');
    INSERT INTO public.suppliers (id, restaurant_id, code, name, phone, is_active)
    VALUES (v_sup_id, v_rest_id, 'SUP-76', 'Supplier 76', '0916666676', true);

    PERFORM public.seed_default_coa(v_rest_id);

    -- AUD-09 (DB): set_order_status('cancelled') syncs delivery_assignments='cancelled' & order_items.returned_qty=quantity
    INSERT INTO public.orders (
      id, restaurant_id, service_date, display_number, cycle_number, tracking_code,
      order_type, source_channel, customer_name, customer_phone,
      payment_method, payment_status, status, subtotal_amount, delivery_fee, total_amount, courier_id
    ) VALUES (
      v_order_can, v_rest_id, current_date, 4, 1, 'OB-V76CAN', 'store_delivery', 'storefront',
      'Nadia', '0910000004', 'cod', 'cod_pending', 'assigned', 150.000, 10.000, 160.000, v_courier_id
    );
    INSERT INTO public.order_items (
      restaurant_id, order_id, dish_id, variant_id, sku, dish_name, unit_price, unit_cost_snapshot, quantity, returned_qty
    ) VALUES (
      v_rest_id, v_order_can, v_prod_id, v_var_id, 'SKU-V76-01', 'Abaya Silk', 150.000, 80.000, 2, 0
    );
    INSERT INTO public.delivery_assignments (restaurant_id, order_id, courier_id, status, cod_expected)
    VALUES (v_rest_id, v_order_can, v_courier_id, 'assigned', 160.00);

    PERFORM set_config('request.jwt.claim.sub', v_manager_id::text, true);
    PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
    SET LOCAL ROLE authenticated;
    v_res := public.set_order_status(v_order_can, 'cancelled', 'customer cancelled');
    RESET ROLE;
    IF COALESCE((v_res->>'ok')::boolean, false) IS NOT TRUE THEN
      RAISE EXCEPTION 'FAIL AUD-09(DB): set_order_status cancelled failed: %', v_res;
    END IF;
    SELECT count(*) INTO v_cnt FROM public.delivery_assignments WHERE order_id = v_order_can AND status = 'cancelled';
    IF v_cnt <> 1 THEN
      RAISE EXCEPTION 'FAIL AUD-09(DB): delivery_assignments not synced to cancelled (count=%)', v_cnt;
    END IF;
    SELECT count(*) INTO v_cnt FROM public.order_items WHERE order_id = v_order_can AND returned_qty = quantity;
    IF v_cnt <> 1 THEN
      RAISE EXCEPTION 'FAIL AUD-09(DB): order_items.returned_qty not synced to quantity on cancel';
    END IF;
    RAISE NOTICE '  [PASS] AUD-09 (DB): set_order_status(cancelled) syncs delivery_assignments & order_items.returned_qty';

    -- AUD-11: Zero unindexed foreign keys remaining in public schema
    SELECT count(*) INTO v_unidx_cnt
    FROM pg_constraint c
    WHERE c.contype = 'f'
      AND c.connamespace = 'public'::regnamespace
      AND NOT EXISTS (
        SELECT 1 FROM pg_index i
        WHERE i.indrelid = c.conrelid
          AND i.indisvalid
          AND (string_to_array(i.indkey::text, ' ')::int2[])[1:array_length(c.conkey,1)] = c.conkey
      );
    IF v_unidx_cnt <> 0 THEN
      RAISE EXCEPTION 'FAIL AUD-11: % unindexed foreign keys still exist in public schema', v_unidx_cnt;
    END IF;
    RAISE NOTICE '  [PASS] AUD-11: 0 unindexed foreign keys in public schema (all 23 indexed)';

    -- AUD-12: Multi-line same-variant order stamps per-row ABS(qty_delta)*v_item_cost in stock_movements
    INSERT INTO public.orders (
      id, restaurant_id, service_date, display_number, cycle_number, tracking_code,
      order_type, source_channel, customer_name, customer_phone,
      payment_method, payment_status, status, subtotal_amount, delivery_fee, total_amount
    ) VALUES (
      v_order_ml, v_rest_id, current_date, 5, 1, 'OB-V76ML', 'store_delivery', 'storefront',
      'Laila', '0910000005', 'cash', 'unpaid', 'delivered', 450.000, 0, 450.000
    );
    INSERT INTO public.order_items (
      restaurant_id, order_id, dish_id, variant_id, sku, dish_name, unit_price, unit_cost_snapshot, quantity, returned_qty
    ) VALUES
      (v_rest_id, v_order_ml, v_prod_id, v_var_id, 'SKU-V76-01', 'Abaya Silk', 150.000, 80.000, 1, 0),
      (v_rest_id, v_order_ml, v_prod_id, v_var_id, 'SKU-V76-01', 'Abaya Silk', 150.000, 80.000, 2, 0);
    INSERT INTO public.stock_movements (
      restaurant_id, variant_id, movement_type, qty_delta, balance_after, unit_cost, total_cost, ref_order_id, note
    ) VALUES
      (v_rest_id, v_var_id, 'SALE', -1, 49, 0, 0, v_order_ml, 'line 1'),
      (v_rest_id, v_var_id, 'SALE', -2, 47, 0, 0, v_order_ml, 'line 2');

    PERFORM set_config('request.jwt.claim.sub', v_manager_id::text, true);
    PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
    SET LOCAL ROLE authenticated;
    v_res := public.post_order_sale_accounting(v_order_ml, current_date, 'cash');
    RESET ROLE;
    SELECT SUM(total_cost) INTO v_sm_sum FROM public.stock_movements WHERE ref_order_id = v_order_ml AND movement_type = 'SALE';
    IF v_sm_sum IS DISTINCT FROM -240.000 THEN
      RAISE EXCEPTION 'FAIL AUD-12: expected multi-line SALE stock_movements SUM(total_cost)=-240.000, got %', v_sm_sum;
    END IF;
    RAISE NOTICE '  [PASS] AUD-12: multi-line same-variant SALE stock_movements.total_cost stamped per row (-240.000)';

    -- AUD-14: resolve_my_restaurant_role denies unrelated authenticated user & reserved_qty revoked from authenticated
    PERFORM set_config('request.jwt.claim.sub', v_stranger_id::text, true);
    PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
    SET LOCAL ROLE authenticated;
    v_res := public.resolve_my_restaurant_role('orbit-v76');
    RESET ROLE;
    IF COALESCE((v_res->>'ok')::boolean, false) IS TRUE THEN
      RAISE EXCEPTION 'FAIL AUD-14: stranger authenticated user enumerated restaurant via resolve_my_restaurant_role: %', v_res;
    END IF;

    PERFORM set_config('request.jwt.claim.sub', v_manager_id::text, true);
    PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
    SET LOCAL ROLE authenticated;
    v_res := public.resolve_my_restaurant_role('orbit-v76');
    RESET ROLE;
    IF COALESCE((v_res->>'ok')::boolean, false) IS NOT TRUE THEN
      RAISE EXCEPTION 'FAIL AUD-14: legitimate active manager was blocked by resolve_my_restaurant_role: %', v_res;
    END IF;

    IF has_column_privilege('authenticated', 'public.product_variants', 'reserved_qty', 'SELECT') THEN
      RAISE EXCEPTION 'FAIL AUD-14: authenticated still has SELECT on product_variants.reserved_qty';
    END IF;
    RAISE NOTICE '  [PASS] AUD-14: resolve_my_restaurant_role restricted to owner/staff & reserved_qty revoked from authenticated';

    -- AUD-15: post_purchase_invoice rounds unit_cost to 4dp in pre-subtotal query to match loop line_total exactly
    PERFORM set_config('request.jwt.claim.sub', v_manager_id::text, true);
    PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
    SET LOCAL ROLE authenticated;
    v_res := public.post_purchase_invoice(
      v_rest_id, v_sup_id, current_date, 'cash',
      jsonb_build_array(jsonb_build_object('variant_id', v_var_id, 'qty', 100, 'unit_cost', 10.12346)),
      0, 0, 0, 'SUP-AUD15', NULL, 'precision test', 'AUD15-KEY-1', 'LYD', 1
    );
    RESET ROLE;
    v_inv_id := (v_res->>'purchase_invoice_id')::UUID;
    SELECT subtotal INTO v_inv_sub FROM public.purchase_invoices WHERE id = v_inv_id;
    SELECT SUM(line_total) INTO v_lines_sum FROM public.purchase_invoice_lines WHERE purchase_invoice_id = v_inv_id;
    IF v_inv_sub IS DISTINCT FROM v_lines_sum OR v_inv_sub IS DISTINCT FROM 1012.350 THEN
      RAISE EXCEPTION 'FAIL AUD-15: purchase subtotal (%) != SUM(line_total) (%) (expected 1012.350)', v_inv_sub, v_lines_sum;
    END IF;
    RAISE NOTICE '  [PASS] AUD-15: post_purchase_invoice 4dp unit_cost pre-subtotal matches loop line_total (1012.350)';
  END;
END $$;
SQL

# ==============================================================================
# PHASE 3: Node.js Frontend Idempotency (AUD-09) & Auth Resilience (AUD-13)
# ==============================================================================
node - <<'JS'
const fs = require('fs');
const assert = require('assert');

// --- AUD-09 (frontend): js/admin-app.js manual order idempotency & payment_method ---
const adminSrc = fs.readFileSync('js/admin-app.js', 'utf8');
const manualIdx = adminSrc.indexOf('Supabase.createOdooStoreOrder({');
assert(manualIdx !== -1, 'FAIL AUD-09: manual createOdooStoreOrder call not found in js/admin-app.js');
const manualSlice = adminSrc.slice(manualIdx - 150, manualIdx + 1000);
assert(
  /idempotency_key:\s*_guard\(\)\.getActionIdempotencyKey\(/.test(manualSlice),
  'FAIL AUD-09: manual createOdooStoreOrder missing idempotency_key from OrbitUiGuard'
);
assert(
  /_guard\(\)\.clearActionIdempotencyKey\(ordScope\)/.test(manualSlice),
  'FAIL AUD-09: manual createOdooStoreOrder missing clearActionIdempotencyKey after success'
);

assert(
  !adminSrc.includes("Supabase.postOrderSaleAccounting(ord.id, null, 'cod')"),
  'FAIL AUD-09: hardcoded cod still passed to postOrderSaleAccounting in js/admin-app.js'
);
assert(
  adminSrc.includes('Supabase.postOrderSaleAccounting(ord.id, null, ord.payment_method || null)'),
  'FAIL AUD-09: postOrderSaleAccounting does not pass ord.payment_method || null'
);

// Runtime check of OrbitUiGuard + OrbitSupabaseClient RPC payloads for AUD-09 & AUD-13
const store = { local: {}, session: {} };
const mkStorage = (b) => ({
  getItem: (k) => (k in b ? b[k] : null),
  setItem: (k, v) => { b[k] = String(v); },
  removeItem: (k) => { delete b[k]; }
});
global.localStorage = mkStorage(store.local);
global.sessionStorage = mkStorage(store.session);
global.ORBIT_SUPABASE_CONFIG = {
  url: 'https://demo.supabase.co',
  anonKey: 'anon-key-v76',
  restaurantId: 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
};

let rpcCalls = [];
let refreshBehavior = 'ok';

global.fetch = async (url, opts) => {
  const body = opts && opts.body ? JSON.parse(opts.body) : null;
  if (url.includes('/auth/v1/token?grant_type=refresh_token')) {
    if (refreshBehavior === 'timeout') {
      const e = new Error('The operation was aborted');
      e.name = 'AbortError';
      throw e;
    }
    if (refreshBehavior === '503') {
      return { ok: false, status: 503, text: async () => JSON.stringify({ message: 'Service Unavailable' }) };
    }
    if (refreshBehavior === '400' || refreshBehavior === '401' || refreshBehavior === '403') {
      return { ok: false, status: Number(refreshBehavior), text: async () => JSON.stringify({ error: 'invalid_grant' }) };
    }
    return {
      ok: true,
      status: 200,
      text: async () => JSON.stringify({
        access_token: 'jwt-fresh-' + Date.now(),
        refresh_token: 'rt-fresh-2',
        expires_in: 3600
      })
    };
  }
  if (url.includes('/rest/v1/rpc/')) {
    rpcCalls.push({ url, body });
    return { ok: true, status: 200, text: async () => JSON.stringify({ ok: true, order_id: '11111111-1111-1111-1111-111111111111' }) };
  }
  return { ok: true, status: 200, text: async () => '[]' };
};

require('./js/boutique-core.js');
const client = require('./js/supabase-client.js');

(async () => {
  // Seed valid staff session for AUD-09 runtime checks
  const validExp = Math.floor(Date.now() / 1000) + 3600;
  store.session['orbit_women_sb_session_v1'] = JSON.stringify({
    access_token: 'staff-jwt-1',
    refresh_token: 'rt-1',
    expires_at: validExp
  });

  // AUD-09 runtime: retry reuses same idempotency_key, clear generates fresh key
  const scope = 'pos-ord:0910000001:var-1:2:300';
  const k1 = global.OrbitUiGuard.getActionIdempotencyKey(scope, 'pos-ord');
  const k2 = global.OrbitUiGuard.getActionIdempotencyKey(scope, 'pos-ord');
  assert.strictEqual(k1, k2, 'FAIL AUD-09: retry must reuse identical idempotency key');

  await client.createOdooStoreOrder({
    restaurant_id: 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
    customer_name: 'Nora',
    customer_phone: '0910000001',
    delivery_address: 'Tripoli',
    delivery_fee: 10,
    idempotency_key: k1,
    items: [{ product_id: 'p1', variant_id: 'v1', qty: 2 }]
  }, { auth: 'staff' });
  global.OrbitUiGuard.clearActionIdempotencyKey(scope);
  const k3 = global.OrbitUiGuard.getActionIdempotencyKey(scope, 'pos-ord');
  assert.notStrictEqual(k1, k3, 'FAIL AUD-09: after clearActionIdempotencyKey a new order must get a fresh key');
  assert.strictEqual(rpcCalls[0].body.p_idempotency_key, k1, 'FAIL AUD-09: RPC payload did not forward p_idempotency_key');

  // AUD-09 runtime: postOrderSaleAccounting honors passed payment_method (cash / bank / null)
  rpcCalls = [];
  await client.postOrderSaleAccounting('11111111-1111-1111-1111-111111111111', null, 'cash');
  await client.postOrderSaleAccounting('11111111-1111-1111-1111-111111111111', null, 'bank');
  await client.postOrderSaleAccounting('11111111-1111-1111-1111-111111111111', null, null);
  assert.strictEqual(rpcCalls[0].body.p_collection_channel, 'cash', 'FAIL AUD-09: expected cash channel');
  assert.strictEqual(rpcCalls[1].body.p_collection_channel, 'bank', 'FAIL AUD-09: expected bank channel');
  assert.strictEqual(rpcCalls[2].body.p_collection_channel, null, 'FAIL AUD-09: expected null channel');
  console.log('  [PASS] AUD-09 (frontend): manual POS idempotency_key & dynamic ord.payment_method verified');

  // --- AUD-13: refreshSession() preserves refresh_token on NETWORK_TIMEOUT / OFFLINE / 5xx ---
  const seedExpired = () => {
    store.session['orbit_women_sb_session_v1'] = JSON.stringify({
      access_token: 'expired-jwt',
      refresh_token: 'rt-keep-me',
      expires_at: Math.floor(Date.now() / 1000) - 60
    });
  };
  const readRaw = () => {
    const s = store.session['orbit_women_sb_session_v1'];
    return s ? JSON.parse(s) : null;
  };

  // 1) NETWORK_TIMEOUT (AbortError) -> preserve refresh_token
  seedExpired();
  refreshBehavior = 'timeout';
  let out = await client.refreshSession();
  assert.strictEqual(out, null, 'FAIL AUD-13: timeout refresh should return null');
  assert.strictEqual(readRaw() && readRaw().refresh_token, 'rt-keep-me', 'FAIL AUD-13: NETWORK_TIMEOUT wiped refresh_token');

  // 2) OFFLINE (navigator.onLine === false) -> preserve refresh_token
  seedExpired();
  const prevNavDesc = Object.getOwnPropertyDescriptor(global, 'navigator');
  Object.defineProperty(global, 'navigator', { value: { onLine: false }, configurable: true });
  out = await client.refreshSession();
  if (prevNavDesc) Object.defineProperty(global, 'navigator', prevNavDesc);
  else delete global.navigator;
  assert.strictEqual(out, null, 'FAIL AUD-13: offline refresh should return null');
  assert.strictEqual(readRaw() && readRaw().refresh_token, 'rt-keep-me', 'FAIL AUD-13: OFFLINE wiped refresh_token');

  // 3) 503 Service Unavailable -> preserve refresh_token
  seedExpired();
  refreshBehavior = '503';
  out = await client.refreshSession();
  assert.strictEqual(out, null, 'FAIL AUD-13: 503 refresh should return null');
  assert.strictEqual(readRaw() && readRaw().refresh_token, 'rt-keep-me', 'FAIL AUD-13: 5xx wiped refresh_token');

  // 4) Recovery: once network returns, preserved refresh_token succeeds
  refreshBehavior = 'ok';
  out = await client.refreshSession();
  assert(out && out.access_token && out.refresh_token === 'rt-fresh-2', 'FAIL AUD-13: recovery refresh after transient error failed');

  // 5) Auth errors 400 / 401 / 403 -> MUST clearSession()
  for (const code of ['400', '401', '403']) {
    seedExpired();
    refreshBehavior = code;
    out = await client.refreshSession();
    assert.strictEqual(out, null, `FAIL AUD-13: HTTP ${code} should return null`);
    assert.strictEqual(readRaw(), null, `FAIL AUD-13: HTTP ${code} did NOT clearSession()`);
  }
  console.log('  [PASS] AUD-13: refreshSession preserves refresh_token on timeout/offline/5xx & clears on 400/401/403');
})().catch((err) => {
  console.error(err && err.stack ? err.stack : err);
  process.exit(1);
});
JS

echo "=== ALL v7.6 Phase 1+2+3+4 RED-TEAM REGRESSION CHECKS PASSED ==="
