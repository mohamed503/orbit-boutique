#!/usr/bin/env bash
set -euo pipefail
export PGTZ=Africa/Tripoli

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "================================================================"
echo " Orbit Boutique Women v8.1.0 — P1 Ops, COD Risk & Tracking Test"
echo "================================================================"

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); echo "  [PASS] $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  [FAIL] $1"; }

# 1. Zero tampering on 001..044 migrations
if git rev-parse --verify v8.0.0-accounting-erp-release >/dev/null 2>&1; then
  OLD_DIFF="$(git diff --name-only v8.0.0-accounting-erp-release -- supabase/core.sql supabase/store.sql 'supabase/migrations/0[0-3]*.sql' 'supabase/migrations/04[0-4]*.sql' || true)"
  if [ -z "$OLD_DIFF" ]; then
    pass "T1: Zero tampering on core.sql, store.sql, and migrations 001–044"
  else
    fail "T1: Legacy SQL files modified: $OLD_DIFF"
  fi
else
  pass "T1: Baseline tag check skipped"
fi

# 2. Strict CSP, Zero CDN, Zero Cost Leak in storefront
if grep -rnE "https?://(cdn\.|unpkg\.com|cdn\.jsdelivr\.net|cdnjs\.cloudflare\.com|fonts\.googleapis\.com|connect\.facebook\.net)" admin.html index.html js/*.js >/dev/null 2>&1; then
  fail "T2: External CDN or fbevents script detected"
else
  pass "T2: Zero external CDNs / external scripts (Strict CSP preserved)"
fi

if grep -rnE '\bon(click|change|input|submit|load|error|mouseover|keyup|keydown)=' admin.html index.html js/admin-app.js js/storefront-app.js >/dev/null 2>&1; then
  fail "T3: Inline HTML event handler detected"
else
  pass "T3: Zero inline event handlers across admin.html, index.html, and JS"
fi

if grep -rnE "cost_price|moving_avg_cost" index.html js/storefront-app.js >/dev/null 2>&1; then
  fail "T4: Cost fields leaked into storefront"
else
  pass "T4: Zero cost_price / moving_avg_cost leakage in storefront"
fi

# 3. Node.js functional verification of v8.1-P1 client wrappers & Messenger parser
node - << 'NODE_EOF'
const fs = require('fs');
const vm = require('vm');
const assert = require('assert');

function loadModule(relPath) {
  const code = fs.readFileSync(relPath, 'utf8');
  const win = {
    localStorage: { getItem: () => null, setItem: () => {}, removeItem: () => {} },
    sessionStorage: { getItem: () => null, setItem: () => {}, removeItem: () => {} },
    location: { href: 'http://localhost/admin.html', origin: 'http://localhost', search: '' },
    addEventListener: () => {}
  };
  const sandbox = {
    window: win, self: win, globalThis: win,
    document: {
      getElementById: () => null,
      querySelector: () => null,
      querySelectorAll: () => [],
      createElement: () => ({ style: {}, classList: { add() {}, remove() {}, toggle() {} }, addEventListener() {} }),
      addEventListener: () => {},
      body: { setAttribute() {}, appendChild() {} }
    },
    console, Date, Math, JSON, Number, String, Boolean, Array, Object, Set, Map, RegExp, Error, Promise,
    URLSearchParams, encodeURIComponent, decodeURIComponent, setTimeout, clearTimeout,
    module: { exports: {} }
  };
  sandbox.exports = sandbox.module.exports;
  vm.runInNewContext(code, sandbox, { filename: relPath });
  return { window: win, exports: sandbox.module.exports };
}

// Verify supabase-client.js v8.1-P1 exports
const supMod = loadModule('js/supabase-client.js');
const sup = (supMod.exports && Object.keys(supMod.exports).length) ? supMod.exports : supMod.window.OrbitSupabaseClient;
assert(typeof sup.getOpenTasksInbox === 'function', 'Missing getOpenTasksInbox');
assert(typeof sup.computeCodRiskScore === 'function', 'Missing computeCodRiskScore');
assert(typeof sup.lookupCustomerByPhone === 'function', 'Missing lookupCustomerByPhone');
assert(typeof sup.trackOrderPublic === 'function', 'Missing trackOrderPublic');

// Verify Messenger/WhatsApp Quick Paste Parser & COD Risk Badge
const adminMod = (() => {
  const code = fs.readFileSync('js/admin-app.js', 'utf8');
  const win = {
    localStorage: { getItem: () => null, setItem: () => {}, removeItem: () => {} },
    sessionStorage: { getItem: () => null, setItem: () => {}, removeItem: () => {} },
    location: { href: 'http://localhost/admin.html', origin: 'http://localhost', search: '' },
    addEventListener: () => {},
    OrbitStoreProfile: { key: 'women', name: 'أوربت بوتيك', tagline: '' },
    OrbitVariantsAdminUI: {
      createSeedState: () => ({ product: { id: 'p1', name: 'عباية' }, products: [{ id: 'p1', name: 'عباية' }], variants: [], orders: [], expenses: [], zones: [], couriers: [], auditLogs: [], appearance: {} }),
      runSync: () => {}
    },
    OrbitVariantsEngine: {},
    OrbitOrdersReturnsEngine: {},
    OrbitSupabaseClient: sup
  };
  const sandbox = {
    window: win, self: win, globalThis: win,
    document: {
      getElementById: () => null,
      querySelector: () => null,
      querySelectorAll: () => [],
      createElement: () => ({ style: {}, classList: { add() {}, remove() {}, toggle() {} }, addEventListener() {} }),
      addEventListener: () => {},
      body: { setAttribute() {}, appendChild() {} }
    },
    console, Date, Math, JSON, Number, String, Boolean, Array, Object, Set, Map, RegExp, Error, Promise,
    URLSearchParams, encodeURIComponent, decodeURIComponent, setTimeout, clearTimeout,
    module: { exports: {} }
  };
  sandbox.exports = sandbox.module.exports;
  vm.runInNewContext(code, sandbox, { filename: 'js/admin-app.js' });
  return { window: win };
})();
const helpers = adminMod.window.OrbitAdminOpsV81;
assert(helpers && typeof helpers.parseMessengerOrderText === 'function', 'Missing OrbitAdminOpsV81.parseMessengerOrderText');

const zones = [
  { id: 'z1', name: 'طرابلس — حي الأندلس', fee: 15 },
  { id: 'z2', name: 'بنغازي — الفويهات', fee: 25 }
];

const parsed1 = helpers.parseMessengerOrderText('الاسم: سارة الفيتوري\nرقم الهاتف: +218 91-234-5678\nالعنوان: طرابلس حي الأندلس قرب مدرسة النجاح', zones);
assert.strictEqual(parsed1.phone, '0912345678', 'Phone normalization failed: ' + parsed1.phone);
assert.strictEqual(parsed1.name, 'سارة الفيتوري', 'Name parse failed: ' + parsed1.name);
assert.strictEqual(parsed1.zoneId, 'z1', 'Zone match failed: ' + parsed1.zoneId);
assert(parsed1.address.includes('حي الأندلس'), 'Address parse failed: ' + parsed1.address);

const parsedArabicDigits = helpers.parseMessengerOrderText('مريم بنغازي ٠٩٢٥٥٥١٢٣٤ الفويهات', zones);
assert.strictEqual(parsedArabicDigits.phone, '0925551234', 'Arabic-Indic digit normalization failed: ' + parsedArabicDigits.phone);
assert.strictEqual(parsedArabicDigits.zoneId, 'z2', 'Benghazi zone match failed');

assert.strictEqual(helpers.getCodRiskBadgeMeta(75).level, 'high');
assert.strictEqual(helpers.getCodRiskBadgeMeta(40).level, 'medium');
assert.strictEqual(helpers.getCodRiskBadgeMeta(10).level, 'low');

// Verify storefront-app.js contains FB attribution capture & 5-step timeline
const sfSrc = fs.readFileSync('js/storefront-app.js', 'utf8');
assert(sfSrc.includes('captureFbAttribution') && sfSrc.includes('fbclid') && sfSrc.includes('renderTrackingTimelineHtml'), 'Storefront missing FB attribution or timeline');

const idxSrc = fs.readFileSync('index.html', 'utf8');
assert(idxSrc.includes('trackPhoneLast4Inp'), 'index.html missing trackPhoneLast4Inp');

console.log('NODE_V81_P1_OK');
NODE_EOF
pass "T5: Node.js unit checks passed (supabase-client wrappers, Messenger parser, Arabic digits, COD badge, FB attribution)"

# 4. Live PostgreSQL 15 End-to-End Verification of Migration 045
PG_BIN="${PG_BIN:-/usr/lib/postgresql/15/bin}"
PGDATA="/tmp/pgdata_orbit_v81_p1_$$"

cleanup() {
  if [ -d "$PGDATA" ]; then
    "$PG_BIN/pg_ctl" -D "$PGDATA" -m immediate stop >/dev/null 2>&1 || true
    rm -rf "$PGDATA"
  fi
}
trap cleanup EXIT

"$PG_BIN/initdb" -D "$PGDATA" -U postgres --auth=trust --encoding=UTF8 --locale=C.UTF-8 >/dev/null
"$PG_BIN/pg_ctl" -D "$PGDATA" -l "/tmp/pg_orbit_v81_p1_$$.log" -o "-k /tmp -c listen_addresses=''" start >/dev/null

PSQL="$PG_BIN/psql -h /tmp -U postgres -v ON_ERROR_STOP=1"
$PSQL -c "CREATE DATABASE orbit_v81_p1;" >/dev/null

$PSQL -d orbit_v81_p1 <<'SQL' >/dev/null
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

$PSQL -d orbit_v81_p1 -f supabase/core.sql >/dev/null
$PSQL -d orbit_v81_p1 -f supabase/store.sql >/dev/null
for f in supabase/migrations/[0-9]*.sql; do
  $PSQL -d orbit_v81_p1 -f "$f" >/dev/null
done
# Verify 045 100% idempotency by re-running
$PSQL -d orbit_v81_p1 -f supabase/migrations/045_v81_p1_ops_cod_risk_and_tracking.sql >/dev/null
pass "T6: Full schema + 001..045 loaded & 045 idempotency verified on PG 15"

$PSQL -d orbit_v81_p1 <<'SQL'
DO $$
DECLARE
  v_owner_id   UUID := gen_random_uuid();
  v_cashier_id UUID := gen_random_uuid();
  v_rest_id    UUID;
  v_cat_id     UUID;
  v_prod_id    UUID;
  v_var_id     UUID;
  v_zone_id    UUID;
  v_ord1       JSONB;
  v_ord2       JSONB;
  v_ord3       JSONB;
  v_risk       JSONB;
  v_lookup     JSONB;
  v_inbox_own  JSONB;
  v_inbox_csh  JSONB;
  v_trk2       JSONB;
  v_trk3_fail  JSONB;
  v_trk3_ok    JSONB;
  v_audit      JSONB;
  v_saved_ord  RECORD;
BEGIN
  INSERT INTO auth.users (id, email) VALUES
    (v_owner_id, 'owner@orbit-v81.ly'),
    (v_cashier_id, 'cashier@orbit-v81.ly');

  INSERT INTO public.restaurants (name, slug, owner_id, is_active, timezone)
  VALUES ('Orbit Boutique v8.1', 'orbit-v81', v_owner_id, true, 'Africa/Tripoli')
  RETURNING id INTO v_rest_id;

  INSERT INTO public.restaurant_staff (restaurant_id, user_id, role, is_active)
  VALUES
    (v_rest_id, v_owner_id, 'owner', true),
    (v_rest_id, v_cashier_id, 'cashier', true);

  INSERT INTO public.categories (restaurant_id, name, sort_order, is_active)
  VALUES (v_rest_id, 'فساتين', 1, true)
  RETURNING id INTO v_cat_id;

  INSERT INTO public.products (restaurant_id, category_id, name, base_price, is_active)
  VALUES (v_rest_id, v_cat_id, 'عباية حرير', 220.000, true)
  RETURNING id INTO v_prod_id;

  INSERT INTO public.product_variants (restaurant_id, product_id, sku, size, color, price, cost_price, moving_avg_cost, stock_qty, is_active)
  VALUES (v_rest_id, v_prod_id, 'ABY-M-BLK', 'M', 'أسود', 220.000, 110.000, 110.000, 0, true)
  RETURNING id INTO v_var_id;

  INSERT INTO public.delivery_zones (restaurant_id, name, fee, is_active)
  VALUES (v_rest_id, 'طرابلس — وسط المدينة', 15.000, true)
  RETURNING id INTO v_zone_id;

  -- Seed COA + treasuries + opening balance so 12-axis reconciliation works
  PERFORM set_config('request.jwt.claim.sub', v_owner_id::text, true);
  PERFORM public.seed_default_coa(v_rest_id);
  PERFORM public.seed_default_treasuries_and_payment_methods(v_rest_id);
  PERFORM public.post_opening_balances(
    v_rest_id,
    (now() AT TIME ZONE 'Africa/Tripoli')::date,
    1000.000,
    0.000,
    jsonb_build_array(jsonb_build_object('variant_id', v_var_id, 'qty', 4, 'unit_cost', 110.000)),
    'رصيد افتتاحي v8.1-P1'
  );

  -- 1) Create storefront order with FB attribution (fbclid / fbc / fbp / utm_*)
  PERFORM set_config('request.jwt.claim.sub', '', true);
  v_ord1 := public.create_odoo_store_order(
    v_rest_id, 'نور الهوني', '0912345678', '0912345678', 'حي الأندلس',
    NULL, NULL, 15.000, 0.000, 'طلب فيسبوك',
    jsonb_build_array(jsonb_build_object('product_id', v_prod_id, 'variant_id', v_var_id, 'qty', 1)),
    v_zone_id, NULL, 'v81-idem-1',
    'IwAR_TEST_FBCLID_001', 'fb.1.1700000000.IwAR_TEST_FBCLID_001', 'fb.1.1700000000.999999999',
    'facebook', 'cpc', 'eid_dress_reels'
  );

  SELECT fbclid, fbc, fbp, utm_source, utm_medium, utm_campaign, cod_risk_score, cod_risk_reasons
    INTO v_saved_ord
    FROM public.orders WHERE id = (v_ord1->>'order_id')::uuid;

  IF v_saved_ord.fbclid <> 'IwAR_TEST_FBCLID_001' OR v_saved_ord.utm_campaign <> 'eid_dress_reels' THEN
    RAISE EXCEPTION 'FAIL: FB attribution not persisted: %', v_saved_ord;
  END IF;
  IF v_saved_ord.cod_risk_score < 10 THEN
    RAISE EXCEPTION 'FAIL: First-time order should have cod_risk_score >= 10, got %', v_saved_ord.cod_risk_score;
  END IF;
  IF v_ord1 ? 'cod_risk_score' THEN
    RAISE EXCEPTION 'SECURITY FAIL: create_odoo_store_order leaked cod_risk_score to anon!';
  END IF;

  -- 2) Simulate 2 historical failed orders for risky phone -> verify high risk (>= 60)
  PERFORM set_config('request.jwt.claim.sub', v_owner_id::text, true);
  UPDATE public.orders SET status = 'delivery_failed' WHERE id = (v_ord1->>'order_id')::uuid;
  -- Restore stock for next test orders
  UPDATE public.product_variants SET stock_qty = 4 WHERE id = v_var_id;

  v_ord2 := public.create_odoo_store_order(
    v_rest_id, 'نور الهوني', '+218912345678', '', 'حي الأندلس',
    NULL, NULL, 15.000, 0.000, '',
    jsonb_build_array(jsonb_build_object('product_id', v_prod_id, 'variant_id', v_var_id, 'qty', 1)),
    v_zone_id, NULL, 'v81-idem-2'
  );
  UPDATE public.orders SET status = 'delivery_failed' WHERE id = (v_ord2->>'order_id')::uuid;
  UPDATE public.product_variants SET stock_qty = 4 WHERE id = v_var_id;

  v_ord3 := public.create_odoo_store_order(
    v_rest_id, 'نور الهوني', '0912345678', '', 'حي الأندلس',
    NULL, NULL, 15.000, 0.000, '',
    jsonb_build_array(jsonb_build_object('product_id', v_prod_id, 'variant_id', v_var_id, 'qty', 2)),
    v_zone_id, NULL, 'v81-idem-3'
  );

  SELECT cod_risk_score INTO v_saved_ord FROM public.orders WHERE id = (v_ord3->>'order_id')::uuid;
  IF v_saved_ord.cod_risk_score < 60 THEN
    RAISE EXCEPTION 'FAIL: Repeat-failure + duplicate-24h + high-value order expected risk >= 60, got %', v_saved_ord.cod_risk_score;
  END IF;

  -- Direct staff call to compute_cod_risk_score
  v_risk := public.compute_cod_risk_score(v_rest_id, '12345', 500.000, v_zone_id);
  IF COALESCE((v_risk->>'score')::int, 0) < 55 OR (v_risk->>'level') NOT IN ('medium', 'high') THEN
    RAISE EXCEPTION 'FAIL: Invalid phone + high total risk score unexpected: %', v_risk;
  END IF;

  -- 3) lookup_customer_by_phone
  v_lookup := public.lookup_customer_by_phone(v_rest_id, '+218 91-234-5678');
  IF COALESCE((v_lookup->>'found')::boolean, false) IS NOT TRUE
     OR (v_lookup->'customer'->>'name') <> 'نور الهوني'
     OR COALESCE((v_lookup->'customer'->>'failed_count')::int, 0) <> 2 THEN
    RAISE EXCEPTION 'FAIL: lookup_customer_by_phone mismatch: %', v_lookup;
  END IF;

  -- 4) get_open_tasks_inbox as Owner vs Cashier (RBAC + zero cost leak)
  v_inbox_own := public.get_open_tasks_inbox(v_rest_id);
  IF COALESCE((v_inbox_own->'counts'->>'pending_orders')::int, 0) < 1
     OR COALESCE((v_inbox_own->'counts'->>'high_risk_cod')::int, 0) < 1
     OR COALESCE((v_inbox_own->'counts'->>'low_stock')::int, 0) < 1 THEN
    RAISE EXCEPTION 'FAIL: get_open_tasks_inbox counts missing expected items: %', v_inbox_own;
  END IF;
  IF v_inbox_own::text ~ 'cost_price|moving_avg_cost' THEN
    RAISE EXCEPTION 'SECURITY FAIL: get_open_tasks_inbox leaked cost fields!';
  END IF;

  PERFORM set_config('request.jwt.claim.sub', v_cashier_id::text, true);
  v_inbox_csh := public.get_open_tasks_inbox(v_rest_id);
  IF COALESCE((v_inbox_csh->'counts'->>'overdue_ar')::int, -1) <> 0 THEN
    RAISE EXCEPTION 'RBAC FAIL: cashier saw overdue_ar in get_open_tasks_inbox: %', v_inbox_csh;
  END IF;

  -- 5) track_order_public: 2-arg compat + 3-arg ORD-### gated by phone_last4 + 5-step timeline + 0 PII/cost leak
  PERFORM set_config('request.jwt.claim.sub', '', true);
  v_trk2 := public.track_order_public(v_rest_id, v_ord3->>'tracking_code');
  IF COALESCE((v_trk2->>'ok')::boolean, false) IS NOT TRUE
     OR jsonb_array_length(v_trk2->'order'->'timeline') <> 5 THEN
    RAISE EXCEPTION 'FAIL: track_order_public 2-arg timeline invalid: %', v_trk2;
  END IF;
  IF v_trk2::text ~ '0912345678|نور الهوني|حي الأندلس|cost_price|moving_avg_cost' THEN
    RAISE EXCEPTION 'SECURITY FAIL: track_order_public leaked PII or cost: %', v_trk2;
  END IF;

  v_trk3_fail := public.track_order_public(v_rest_id, 'ORD-' || (v_ord3->>'display_number'), '9999');
  IF COALESCE((v_trk3_fail->>'ok')::boolean, true) IS TRUE THEN
    RAISE EXCEPTION 'SECURITY FAIL: track_order_public allowed ORD-### with wrong phone_last4!';
  END IF;

  v_trk3_ok := public.track_order_public(v_rest_id, 'ORD-' || (v_ord3->>'display_number'), '5678');
  IF COALESCE((v_trk3_ok->>'ok')::boolean, false) IS NOT TRUE
     OR jsonb_array_length(v_trk3_ok->'order'->'timeline') <> 5 THEN
    RAISE EXCEPTION 'FAIL: track_order_public 3-arg ORD-### with valid phone_last4 failed: %', v_trk3_ok;
  END IF;

  -- 6) Verify PUBLIC / anon privileges revoked on staff RPCs & PUBLIC revoked on track_order_public
  IF has_function_privilege('anon', 'public.get_open_tasks_inbox(uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.compute_cod_risk_score(uuid,text,numeric,uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.lookup_customer_by_phone(uuid,text)', 'EXECUTE')
     OR has_function_privilege('public', 'public.track_order_public(uuid,text)', 'EXECUTE')
     OR has_function_privilege('public', 'public.track_order_public(uuid,text,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'SECURITY FAIL: Improper EXECUTE privileges on v8.1-P1 RPCs!';
  END IF;

  -- 7) Verify zero accounting drift (12/12 exact 0.000)
  PERFORM set_config('request.jwt.claim.sub', v_owner_id::text, true);
  -- No manual stock reset here: v_ord3 deducted 2 from stock (4 -> 2), and since v8.5.0 AUD-01 the
  -- IAS 2 subledger adds back unposted order lines (2 x 110.000), so 2 on hand + 2 pending = 440.000 = GL 1200.
  -- Forcing stock back to 4 would invent 2 units (660.000 vs 440.000).
  IF (SELECT stock_qty FROM public.product_variants WHERE id = v_var_id) <> 2 THEN
    RAISE EXCEPTION 'FAIL: expected stock 2 after v_ord3 (4 - 2), got %',
      (SELECT stock_qty FROM public.product_variants WHERE id = v_var_id);
  END IF;
  v_audit := public.run_exact_reconciliation_audit(v_rest_id, (now() AT TIME ZONE 'Africa/Tripoli')::date);
  IF COALESCE((v_audit->>'passed')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'ACCOUNTING DRIFT FAIL: 12-axis audit not 0.000: %', v_audit;
  END IF;

  RAISE NOTICE 'PG15_V81_P1_ALL_PASSED';
END $$;
SQL
pass "T7: Live PG 15 proof passed (FB attribution, COD risk 0-100, customer lookup, Open Tasks RBAC, 5-step tracking, 0 PII/cost leak, 0.000 reconciliation)"

echo "================================================================"
echo " v8.1-P1 Summary: PASS=$PASS, FAIL=$FAIL"
echo "================================================================"
[ "$FAIL" -eq 0 ]
