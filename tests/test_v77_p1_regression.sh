#!/usr/bin/env bash
set -euo pipefail
export PGTZ=Africa/Tripoli

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

PG_BIN="${PG_BIN:-/usr/lib/postgresql/15/bin}"
PGDATA="/tmp/pgdata_orbit_v77_p1_$$"
PGPORT=$((6140 + ($$ % 300)))

cleanup() {
  if [ -d "$PGDATA" ]; then
    "$PG_BIN/pg_ctl" -D "$PGDATA" -m immediate stop >/dev/null 2>&1 || true
    rm -rf "$PGDATA"
  fi
  rm -f "/tmp/pg_orbit_v77_p1_$$.log"
}
trap cleanup EXIT

"$PG_BIN/initdb" -D "$PGDATA" -U postgres --auth=trust --encoding=UTF8 --locale=C.UTF-8 >/dev/null
"$PG_BIN/pg_ctl" -D "$PGDATA" -l "/tmp/pg_orbit_v77_p1_$$.log" -o "-k /tmp -p $PGPORT -c listen_addresses=''" start >/dev/null

PSQL="$PG_BIN/psql -h /tmp -p $PGPORT -U postgres -v ON_ERROR_STOP=1 -t -A"
$PSQL -c "CREATE DATABASE orbit_v77_p1;" >/dev/null

$PSQL -d orbit_v77_p1 <<'SQL' >/dev/null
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
SQL

$PSQL -d orbit_v77_p1 -f supabase/core.sql >/dev/null
$PSQL -d orbit_v77_p1 -f supabase/store.sql >/dev/null
for f in supabase/migrations/[0-9]*.sql; do
  $PSQL -d orbit_v77_p1 -f "$f" >/dev/null
done

echo "[v7.7.0 Phase 2] Schema + migrations 001..037 loaded cleanly."

$PSQL -d orbit_v77_p1 <<'SQL'
DO $$
DECLARE
  v_owner_id    UUID := '11111111-1111-1111-1111-111111111111';
  v_mgr_id      UUID := '22222222-2222-2222-2222-222222222222';
  v_rest_id     UUID;
  v_prod_id     UUID;
  v_var_id      UUID;
  v_zone_id     UUID;
  v_courier_id  UUID;
  v_ord_cash    UUID;
  v_oi_cash     UUID;
  v_ord_cod     UUID;
  v_oi_cod      UUID;
  v_ord_dep     UUID;
  v_ord_idem1   JSONB;
  v_ord_idem2   JSONB;
  v_res         JSONB;
  v_price       NUMERIC;
  v_analytics   JSONB;
  v_loy         JSONB;
  v_fn_def      TEXT;
  v_pos_ord     INT;
  v_pos_var     INT;
  v_pos_oi      INT;
  v_caught      BOOLEAN;
  i             INT;
BEGIN
  INSERT INTO auth.users(id, email) VALUES (v_owner_id, 'owner@p1.ly'), (v_mgr_id, 'mgr@p1.ly');
  INSERT INTO public.restaurants(name, slug, owner_id, is_active, timezone)
  VALUES ('Orbit P1 Boutique', 'orbit-p1', v_owner_id, true, 'Africa/Tripoli')
  RETURNING id INTO v_rest_id;

  INSERT INTO public.restaurant_staff(restaurant_id, user_id, role, is_active)
  VALUES (v_rest_id, v_mgr_id, 'manager', true);

  PERFORM set_config('request.jwt.claim.sub', v_owner_id::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);

  PERFORM public.seed_default_coa(v_rest_id);
  PERFORM public.seed_libyan_bank_accounts(v_rest_id);

  INSERT INTO public.delivery_zones(restaurant_id, name, fee, is_active)
  VALUES (v_rest_id, 'طرابلس المركز', 10.000, true)
  RETURNING id INTO v_zone_id;

  INSERT INTO public.couriers(restaurant_id, full_name, phone, pin_hash, is_active)
  VALUES (v_rest_id, 'مندوب اختبار', '0911111111', 'test-hash', true)
  RETURNING id INTO v_courier_id;

  INSERT INTO public.products(restaurant_id, name, slug, base_price, is_active)
  VALUES (v_rest_id, 'فستان اختبار P1', 'dress-p1', 125.375, true)
  RETURNING id INTO v_prod_id;

  INSERT INTO public.product_variants(restaurant_id, product_id, sku, size, color, price, cost_price, moving_avg_cost, stock_qty, is_active)
  VALUES (v_rest_id, v_prod_id, 'P1-SKU-01', 'M', 'أسود', 50.000, 20.000, 20.000, 20, true)
  RETURNING id INTO v_var_id;

  -- ==========================================================================
  -- TEST 1 (AUD-05): COD refund rejected on non-COD orders and capped by COD remaining
  -- ==========================================================================
  -- 1a) Non-COD (cash) order
  v_res := public.create_odoo_store_order(
    v_rest_id, 'زبونة كاش', '0912000001', '0912000001', 'طرابلس',
    NULL, NULL, 0, 0, '',
    jsonb_build_array(jsonb_build_object('product_id', v_prod_id, 'variant_id', v_var_id, 'qty', 2)),
    NULL, NULL, 'idem-cash-order', NULL, NULL, NULL, NULL, NULL, NULL
  );
  v_ord_cash := (v_res->>'order_id')::UUID;
  UPDATE public.orders SET payment_method = 'cash' WHERE id = v_ord_cash;
  PERFORM public.post_order_sale_accounting(v_ord_cash, CURRENT_DATE, 'cash');
  SELECT id INTO v_oi_cash FROM public.order_items WHERE order_id = v_ord_cash LIMIT 1;

  v_caught := false;
  BEGIN
    PERFORM public.post_return_or_exchange_accounting(v_oi_cash, 'return', 1, true, NULL, 'cod', 'تزوير COD على كاش', CURRENT_DATE, 'ret-cash-cod', 'restockable', NULL, NULL);
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%COD_NOT_APPLICABLE%' THEN v_caught := true; ELSE RAISE; END IF;
  END;
  IF NOT v_caught THEN
    RAISE EXCEPTION 'AUD-05 FAIL: expected COD_NOT_APPLICABLE on cash order';
  END IF;

  -- 1b) COD order of 100.000 with 60.000 deposit => remaining COD receivable = 40.000
  v_res := public.create_odoo_store_order(
    v_rest_id, 'زبونة COD', '0912000002', '0912000002', 'طرابلس',
    NULL, NULL, 0, 0, '',
    jsonb_build_array(jsonb_build_object('product_id', v_prod_id, 'variant_id', v_var_id, 'qty', 2)),
    NULL, NULL, 'idem-cod-order', NULL, NULL, NULL, NULL, NULL, NULL
  );
  v_ord_cod := (v_res->>'order_id')::UUID;
  UPDATE public.orders SET courier_id = v_courier_id WHERE id = v_ord_cod;
  PERFORM public.record_customer_deposit_accounting(v_rest_id, v_ord_cod, 60.000, '1110', CURRENT_DATE, 'عربون', 'dep-cod-60');
  PERFORM public.post_order_sale_accounting(v_ord_cod, CURRENT_DATE, 'cod');
  SELECT id INTO v_oi_cod FROM public.order_items WHERE order_id = v_ord_cod LIMIT 1;

  -- Returning 1 unit = 50.000 > remaining COD 40.000 => MUST fail with COD_REFUND_EXCEEDS_RECEIVABLE
  v_caught := false;
  BEGIN
    PERFORM public.post_return_or_exchange_accounting(v_oi_cod, 'return', 1, true, NULL, 'cod', 'تجاوز عهدة المندوب', CURRENT_DATE, 'ret-cod-over', 'restockable', NULL, NULL);
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%COD_REFUND_EXCEEDS_RECEIVABLE%' THEN v_caught := true; ELSE RAISE; END IF;
  END;
  IF NOT v_caught THEN
    RAISE EXCEPTION 'AUD-05 FAIL: expected COD_REFUND_EXCEEDS_RECEIVABLE when 50.000 > 40.000';
  END IF;
  RAISE NOTICE 'PASS AUD-05: COD_NOT_APPLICABLE and COD_REFUND_EXCEEDS_RECEIVABLE enforced';

  -- ==========================================================================
  -- TEST 2 (AUD-06): Reject non-treasury COA codes in equity & deposit RPCs
  -- ==========================================================================
  v_caught := false;
  BEGIN
    PERFORM public.post_owner_equity_transaction(v_rest_id, 'capital', 100.000, '4100', CURRENT_DATE, 'حساب إيراد غير صالح', 'eq-bad-4100');
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%INVALID_TREASURY%' THEN v_caught := true; ELSE RAISE; END IF;
  END;
  IF NOT v_caught THEN
    RAISE EXCEPTION 'AUD-06 FAIL: post_owner_equity_transaction accepted 4100';
  END IF;

  -- Valid treasury 1110 succeeds
  PERFORM public.post_owner_equity_transaction(v_rest_id, 'capital', 100.000, '1110', CURRENT_DATE, 'رأس مال صحيح', 'eq-ok-1110');

  v_res := public.create_odoo_store_order(
    v_rest_id, 'زبونة عربون', '0912000003', '0912000003', 'طرابلس',
    NULL, NULL, 0, 0, '',
    jsonb_build_array(jsonb_build_object('product_id', v_prod_id, 'variant_id', v_var_id, 'qty', 1)),
    NULL, NULL, 'idem-dep-order', NULL, NULL, NULL, NULL, NULL, NULL
  );
  v_ord_dep := (v_res->>'order_id')::UUID;

  v_caught := false;
  BEGIN
    PERFORM public.record_customer_deposit_accounting(v_rest_id, v_ord_dep, 20.000, '5100', CURRENT_DATE, 'حساب تكلفة غير صالح', 'dep-bad-5100');
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%INVALID_TREASURY%' THEN v_caught := true; ELSE RAISE; END IF;
  END;
  IF NOT v_caught THEN
    RAISE EXCEPTION 'AUD-06 FAIL: record_customer_deposit_accounting accepted 5100';
  END IF;

  PERFORM public.record_customer_deposit_accounting(v_rest_id, v_ord_dep, 20.000, '1110', CURRENT_DATE, 'عربون سليم', 'dep-ok-1110');

  v_caught := false;
  BEGIN
    PERFORM public.refund_customer_deposit_accounting(v_rest_id, v_ord_dep, '4100', CURRENT_DATE, 'حساب إيراد غير صالح', 'ref-bad-4100');
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%INVALID_TREASURY%' THEN v_caught := true; ELSE RAISE; END IF;
  END;
  IF NOT v_caught THEN
    RAISE EXCEPTION 'AUD-06 FAIL: refund_customer_deposit_accounting accepted 4100';
  END IF;

  PERFORM public.refund_customer_deposit_accounting(v_rest_id, v_ord_dep, '1110', CURRENT_DATE, 'رد عربون سليم', 'ref-ok-1110');
  RAISE NOTICE 'PASS AUD-06: Non-treasury COA codes rejected across equity & deposit RPCs';

  -- ==========================================================================
  -- TEST 3 (AUD-07): Canonical lock order + create_odoo_store_order advisory lock
  -- ==========================================================================
  SELECT pg_get_functiondef('public.post_return_or_exchange_accounting(uuid,text,integer,boolean,uuid,text,text,date,text,text,uuid,uuid)'::regprocedure) INTO v_fn_def;
  v_pos_ord := position('FROM public.orders' IN v_fn_def);
  v_pos_var := position('FROM public.product_variants WHERE id =' IN v_fn_def);
  v_pos_oi  := position('FOR UPDATE OF oi' IN v_fn_def);
  IF NOT (v_pos_ord > 0 AND v_pos_var > v_pos_ord AND v_pos_oi > v_pos_var) THEN
    RAISE EXCEPTION 'AUD-07 FAIL: lock order violated (ord=%, var=%, oi=%)', v_pos_ord, v_pos_var, v_pos_oi;
  END IF;

  SELECT pg_get_functiondef('public.create_odoo_store_order(uuid,text,text,text,text,double precision,double precision,numeric,numeric,text,jsonb,uuid,text,text,text,text,text,text,text,text)'::regprocedure) INTO v_fn_def;
  IF position('pg_advisory_xact_lock' IN v_fn_def) = 0 THEN
    RAISE EXCEPTION 'AUD-07 FAIL: create_odoo_store_order missing pg_advisory_xact_lock';
  END IF;

  v_ord_idem1 := public.create_odoo_store_order(
    v_rest_id, 'زبونة تكرار', '0912000004', '0912000004', 'طرابلس',
    NULL, NULL, 0, 0, '',
    jsonb_build_array(jsonb_build_object('product_id', v_prod_id, 'variant_id', v_var_id, 'qty', 1)),
    NULL, NULL, 'idem-lock-test-key', NULL, NULL, NULL, NULL, NULL, NULL
  );
  v_ord_idem2 := public.create_odoo_store_order(
    v_rest_id, 'زبونة تكرار', '0912000004', '0912000004', 'طرابلس',
    NULL, NULL, 0, 0, '',
    jsonb_build_array(jsonb_build_object('product_id', v_prod_id, 'variant_id', v_var_id, 'qty', 1)),
    NULL, NULL, 'idem-lock-test-key', NULL, NULL, NULL, NULL, NULL, NULL
  );
  IF COALESCE((v_ord_idem2->>'idempotent_replay')::boolean, false) IS NOT TRUE
     OR (v_ord_idem1->>'order_id') <> (v_ord_idem2->>'order_id') THEN
    RAISE EXCEPTION 'AUD-07 FAIL: idempotent replay mismatch';
  END IF;
  RAISE NOTICE 'PASS AUD-07: Canonical lock order & advisory-locked idempotency verified';

  -- ==========================================================================
  -- TEST 4 (AUD-08): get_period_analytics, get_loyalty_status, calculate_combination_price
  -- ==========================================================================
  -- 4a) failed_delivery excluded from total_orders & total_revenue, 3dp precision preserved
  UPDATE public.orders SET status = 'delivery_failed', total_amount = 77.777 WHERE id = v_ord_dep;
  UPDATE public.orders SET total_amount = 50.125 WHERE id = (v_ord_idem1->>'order_id')::UUID;

  v_analytics := public.get_period_analytics(v_rest_id, 30);
  IF (v_analytics->'summary'->>'cancelled_orders')::int < 1 THEN
    RAISE EXCEPTION 'AUD-08 FAIL: failed_delivery not counted in cancelled_orders: %', v_analytics;
  END IF;
  IF (v_analytics->'summary'->>'total_revenue')::numeric <> ROUND(100.125 + 100.000 + 50.000, 3) THEN
    RAISE EXCEPTION 'AUD-08 FAIL: total_revenue expected 250.125, got %', v_analytics->'summary'->>'total_revenue';
  END IF;

  -- 4b) get_loyalty_status: spamming phone A under null IP does NOT block phone B
  FOR i IN 1..10 LOOP
    v_loy := public.get_loyalty_status(v_rest_id, '0919990001');
    IF COALESCE((v_loy->>'ok')::boolean, false) IS NOT TRUE THEN
      RAISE EXCEPTION 'AUD-08 FAIL: phone A blocked early at attempt %', i;
    END IF;
  END LOOP;
  v_loy := public.get_loyalty_status(v_rest_id, '0919990001');
  IF COALESCE((v_loy->>'ok')::boolean, true) IS NOT FALSE THEN
    RAISE EXCEPTION 'AUD-08 FAIL: phone A not rate-limited on attempt 11';
  END IF;
  v_loy := public.get_loyalty_status(v_rest_id, '0919990002');
  IF COALESCE((v_loy->>'ok')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'AUD-08 FAIL: phone B was DoS-blocked by phone A under null IP: %', v_loy;
  END IF;

  -- 4c) calculate_combination_price: 3dp LYD + rejects inactive product
  v_price := public.calculate_combination_price(v_prod_id, '{}'::uuid[]);
  IF v_price <> 125.375 THEN
    RAISE EXCEPTION 'AUD-08 FAIL: expected 125.375, got %', v_price;
  END IF;
  UPDATE public.products SET is_active = false WHERE id = v_prod_id;
  v_caught := false;
  BEGIN
    PERFORM public.calculate_combination_price(v_prod_id, '{}'::uuid[]);
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%Product not found or inactive%' THEN v_caught := true; ELSE RAISE; END IF;
  END;
  IF NOT v_caught THEN
    RAISE EXCEPTION 'AUD-08 FAIL: calculate_combination_price allowed inactive product';
  END IF;
  RAISE NOTICE 'PASS AUD-08: Legacy RPCs hardened (analytics, loyalty, combination price)';
END $$;

-- ============================================================================
-- TEST 5 (AUD-04): RLS blocks direct manager INSERT on returns & courier_settlements
-- ============================================================================
BEGIN;
  SET LOCAL ROLE authenticated;
  SELECT set_config('request.jwt.claim.sub', '22222222-2222-2222-2222-222222222222', true);
  SELECT set_config('request.jwt.claim.role', 'authenticated', true);

  DO $$
  DECLARE
    v_rest_id UUID;
    v_ord_id  UUID;
    v_cour_id UUID;
    v_cnt     INT;
    v_blocked BOOLEAN;
  BEGIN
    SELECT id INTO v_rest_id FROM public.restaurants WHERE slug = 'orbit-p1';
    SELECT id INTO v_ord_id  FROM public.orders WHERE restaurant_id = v_rest_id LIMIT 1;
    SELECT id INTO v_cour_id FROM public.couriers WHERE restaurant_id = v_rest_id LIMIT 1;

    -- SELECT still allowed for staff
    SELECT COUNT(*) INTO v_cnt FROM public.returns WHERE restaurant_id = v_rest_id;
    SELECT COUNT(*) INTO v_cnt FROM public.courier_settlements WHERE restaurant_id = v_rest_id;

    -- Direct INSERT into returns MUST be blocked by RLS
    v_blocked := false;
    BEGIN
      INSERT INTO public.returns(restaurant_id, order_id, status, refund_amount, reason)
      VALUES (v_rest_id, v_ord_id, 'completed', 50.000, 'forged direct insert');
    EXCEPTION WHEN insufficient_privilege THEN
      v_blocked := true;
    END;
    IF NOT v_blocked THEN
      RAISE EXCEPTION 'AUD-04 FAIL: manager was allowed direct INSERT into public.returns';
    END IF;

    -- Direct INSERT into courier_settlements MUST be blocked by RLS
    v_blocked := false;
    BEGIN
      INSERT INTO public.courier_settlements(restaurant_id, courier_id, total_cod_amount)
      VALUES (v_rest_id, v_cour_id, 100.000);
    EXCEPTION WHEN insufficient_privilege THEN
      v_blocked := true;
    END;
    IF NOT v_blocked THEN
      RAISE EXCEPTION 'AUD-04 FAIL: manager was allowed direct INSERT into public.courier_settlements';
    END IF;

    RAISE NOTICE 'PASS AUD-04: Direct manager writes to returns & courier_settlements blocked by RLS';
  END $$;
COMMIT;
SQL

# ============================================================================
# TEST 6 (AUD-12 & AUD-13): Frontend state machine + cloud UUID & lock guards
# ============================================================================
node - <<'NODE'
const fs = require('fs');
const vm = require('vm');
const assert = require('assert');

const adminApp = fs.readFileSync('js/admin-app.js', 'utf8');
const erpOps = fs.readFileSync('js/admin-erp-ops.js', 'utf8');

// Extract STATUS_FLOW, normalizeCloudOrderStatus, getNextOrderStatus and execute in sandbox
const m = adminApp.match(/const STATUS_FLOW = \[[\s\S]*?function getNextOrderStatus[\s\S]*?\n  \}/);
assert(m, 'AUD-12 FAIL: could not locate STATUS_FLOW / getNextOrderStatus in js/admin-app.js');

const ctx = {};
vm.runInNewContext(m[0] + '\nthis.normalizeCloudOrderStatus = normalizeCloudOrderStatus; this.getNextOrderStatus = getNextOrderStatus;', ctx);

assert.strictEqual(ctx.normalizeCloudOrderStatus('accepted'), 'confirmed');
assert.strictEqual(ctx.normalizeCloudOrderStatus('out_for_delivery'), 'shipped');
assert.strictEqual(ctx.normalizeCloudOrderStatus('ready'), 'preparing');
assert.strictEqual(ctx.normalizeCloudOrderStatus('assigned'), 'assigned');

assert.strictEqual(ctx.getNextOrderStatus('pending'), 'confirmed');
assert.strictEqual(ctx.getNextOrderStatus('accepted'), 'preparing');
assert.strictEqual(ctx.getNextOrderStatus('confirmed'), 'preparing');
assert.strictEqual(ctx.getNextOrderStatus('preparing'), 'shipped');
assert.strictEqual(ctx.getNextOrderStatus('assigned'), 'shipped');
assert.strictEqual(ctx.getNextOrderStatus('out_for_delivery'), 'delivered');
assert.strictEqual(ctx.getNextOrderStatus('shipped'), 'delivered');
assert.strictEqual(ctx.getNextOrderStatus('delivered'), null);
assert.strictEqual(ctx.getNextOrderStatus('cancelled'), null);
assert.strictEqual(ctx.getNextOrderStatus('failed_delivery'), null);
assert.strictEqual(ctx.getNextOrderStatus('unknown_xyz'), null);

// AUD-13 checks: no silent cloud fallbacks and withButtonLock on creation buttons
assert(erpOps.includes("if (invLines.some((l) => !isUuid(l.variant_id)))"), 'AUD-13 FAIL: postOpeningBtn missing non-UUID guard');
assert(!erpOps.includes("invLines.filter((l) => isUuid(l.variant_id))"), 'AUD-13 FAIL: postOpeningBtn still silently filters non-UUIDs');
assert(erpOps.includes("if (addSupBtn) addSupBtn.addEventListener('click', () => _guard().withButtonLock(addSupBtn, async () => {"), 'AUD-13 FAIL: addSupplierBtn missing withButtonLock');
for (const btn of ['addProdBtn', 'addValBtn', 'addAttrBtn', 'az', 'ac', 'addStaffBtn']) {
  assert(adminApp.includes(`_guard().withButtonLock(${btn}, async () =>`), `AUD-13 FAIL: ${btn} missing withButtonLock`);
}
console.log('PASS AUD-12 & AUD-13: Frontend state machine & cloud UUID/lock guards verified');
NODE

echo "============================================================================"
echo "ALL v7.7.0 PHASE 2 (P1) REGRESSION TESTS PASSED (AUD-04..AUD-08, AUD-12, AUD-13)"
echo "============================================================================"
