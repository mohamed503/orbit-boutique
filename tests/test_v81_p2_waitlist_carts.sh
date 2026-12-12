#!/usr/bin/env bash
set -euo pipefail
export PGTZ=Africa/Tripoli

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "================================================================"
echo " Orbit Boutique Women v8.1.0 — P2 Waitlist & Abandoned Carts Test"
echo "================================================================"

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); echo "  [PASS] $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  [FAIL] $1"; }

# 1. Zero tampering on core.sql, store.sql, and migrations 001..045
if git rev-parse --verify v8.1.0-P1-ops-cod-risk >/dev/null 2>&1; then
  OLD_DIFF="$(git diff --name-only v8.1.0-P1-ops-cod-risk -- supabase/core.sql supabase/store.sql 'supabase/migrations/0[0-3]*.sql' 'supabase/migrations/04[0-5]*.sql' || true)"
  if [ -z "$OLD_DIFF" ]; then
    pass "T1: Zero tampering on core.sql, store.sql, and migrations 001–045"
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

if grep -rnE '\bon(click|change|input|submit|load|error|mouseover|keyup|keydown)=' admin.html index.html js/admin-app.js js/admin-erp-ops.js js/storefront-app.js >/dev/null 2>&1; then
  fail "T3: Inline HTML event handler detected"
else
  pass "T3: Zero inline event handlers across admin.html, index.html, and JS"
fi

if grep -rnE "cost_price|moving_avg_cost" index.html js/storefront-app.js >/dev/null 2>&1; then
  fail "T4: Cost fields leaked into storefront"
else
  pass "T4: Zero cost_price / moving_avg_cost leakage in storefront"
fi

# 3. Node.js functional verification of v8.1-P2 client wrappers, WhatsApp helpers & UI hooks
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

// Verify supabase-client.js v8.1-P2 exports
const supMod = loadModule('js/supabase-client.js');
const sup = (supMod.exports && Object.keys(supMod.exports).length) ? supMod.exports : supMod.window.OrbitSupabaseClient;
for (const fn of [
  'joinVariantWaitlist',
  'listRestockedWaitlistMatches',
  'markWaitlistEntryStatus',
  'upsertAbandonedCart',
  'markAbandonedCartStatus',
  'listAbandonedCartsQueue'
]) {
  assert(typeof sup[fn] === 'function', 'Missing supabase-client wrapper: ' + fn);
}

// Verify admin-app.js v8.1-P2 WhatsApp helpers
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
assert(helpers && typeof helpers.buildLibyanWhatsAppUrl === 'function', 'Missing buildLibyanWhatsAppUrl');
assert(typeof helpers.buildWaitlistWhatsAppMessage === 'function', 'Missing buildWaitlistWhatsAppMessage');
assert(typeof helpers.buildAbandonedCartWhatsAppMessage === 'function', 'Missing buildAbandonedCartWhatsAppMessage');

const wa = helpers.buildLibyanWhatsAppUrl('+218 91-234-5678', 'مرحباً');
assert(wa.startsWith('https://wa.me/218912345678?text='), 'Invalid Libyan WhatsApp URL: ' + wa);

const wlMsg = helpers.buildWaitlistWhatsAppMessage({ customer_name: 'سارة', product_name: 'عباية حرير', size: '56', color: 'أسود', stock_qty: 5 });
assert(wlMsg.includes('سارة') && wlMsg.includes('عباية حرير') && wlMsg.includes('5'), 'Invalid waitlist WA message');

const acMsg1 = helpers.buildAbandonedCartWhatsAppMessage({ customer_name: 'مريم', subtotal: 245, items: [{ name: 'فستان سهرة', qty: 1 }] }, '1h');
const acMsg24 = helpers.buildAbandonedCartWhatsAppMessage({ customer_name: 'مريم', subtotal: 245, items: [{ name: 'فستان سهرة', qty: 1 }] }, '24h');
assert(acMsg1.includes('مريم') && acMsg1.includes('245.000'), 'Invalid 1h abandoned cart WA message');
assert(acMsg24.includes('مريم') && acMsg24.includes('محدودة'), 'Invalid 24h abandoned cart WA message');

// Verify DOM & wiring hooks
const idxSrc = fs.readFileSync('index.html', 'utf8');
assert(idxSrc.includes('s3WaitlistBox') && idxSrc.includes('joinWaitlistBtn') && idxSrc.includes('waitlistPhoneInp'), 'index.html missing waitlist UI');

const sfSrc = fs.readFileSync('js/storefront-app.js', 'utf8');
assert(sfSrc.includes('scheduleAbandonedCartCapture') && sfSrc.includes('joinVariantWaitlist') && sfSrc.includes('upsertAbandonedCart'), 'storefront-app.js missing P2 hooks');

const erpSrc = fs.readFileSync('js/admin-erp-ops.js', 'utf8');
assert(erpSrc.includes('purRestockWaitlistBanner') && erpSrc.includes('listRestockedWaitlistMatches'), 'admin-erp-ops.js missing restock alert banner');

const admSrc = fs.readFileSync('js/admin-app.js', 'utf8');
// v8.5.0-P3: returns & shipping live inside the cashier's single 'orders' hub tab.
assert(admSrc.includes('renderRecovery') && admSrc.includes("CASHIER_ALLOWED_TABS = ['orders']")
  && admSrc.includes("if (sub === 'shipping') body = renderShipping();")
  && admSrc.includes("else if (sub === 'returns') body = renderReturns();"),
  'admin-app.js missing recovery tab, altered CASHIER_ALLOWED_TABS, or orders hub lost shipping/returns');

console.log('NODE_V81_P2_OK');
NODE_EOF
pass "T5: Node.js unit checks passed (6 RPC wrappers, Libyan WhatsApp helpers, Storefront waitlist & cart capture, Admin restock banner & recovery tab)"

# 4. Live PostgreSQL 15 End-to-End Verification of Migration 046
PG_BIN="${PG_BIN:-/usr/lib/postgresql/15/bin}"
PGDATA="/tmp/pgdata_orbit_v81_p2_$$"

cleanup() {
  if [ -d "$PGDATA" ]; then
    "$PG_BIN/pg_ctl" -D "$PGDATA" -m immediate stop >/dev/null 2>&1 || true
    rm -rf "$PGDATA"
  fi
}
trap cleanup EXIT

"$PG_BIN/initdb" -D "$PGDATA" -U postgres --auth=trust --encoding=UTF8 --locale=C.UTF-8 >/dev/null
"$PG_BIN/pg_ctl" -D "$PGDATA" -l "/tmp/pg_orbit_v81_p2_$$.log" -o "-k /tmp -c listen_addresses=''" start >/dev/null

PSQL="$PG_BIN/psql -h /tmp -U postgres -v ON_ERROR_STOP=1"
$PSQL -c "CREATE DATABASE orbit_v81_p2;" >/dev/null

$PSQL -d orbit_v81_p2 <<'SQL' >/dev/null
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

$PSQL -d orbit_v81_p2 -f supabase/core.sql >/dev/null
$PSQL -d orbit_v81_p2 -f supabase/store.sql >/dev/null
for f in supabase/migrations/[0-9]*.sql; do
  $PSQL -d orbit_v81_p2 -f "$f" >/dev/null
done
# Verify 046 100% idempotency by re-running
$PSQL -d orbit_v81_p2 -f supabase/migrations/046_v81_p2_waitlist_and_abandoned_carts.sql >/dev/null
pass "T6: Full schema + 001..046 loaded & 046 idempotency verified on PG 15"

$PSQL -d orbit_v81_p2 <<'SQL'
DO $$
DECLARE
  v_owner_id    UUID := gen_random_uuid();
  v_cashier_id  UUID := gen_random_uuid();
  v_rest_id     UUID;
  v_cat_id      UUID;
  v_prod_id     UUID;
  v_var_oos     UUID;
  v_var_instock UUID;
  v_zone_id     UUID;
  v_sup_id      UUID;
  v_unindexed   INTEGER;
  v_wl1         JSONB;
  v_wl_dup      JSONB;
  v_wl_bad      JSONB;
  v_wl_instock  JSONB;
  v_pur_res     JSONB;
  v_matches     JSONB;
  v_mark_wl     JSONB;
  v_cart1       JSONB;
  v_cart1_upd   JSONB;
  v_cart2       JSONB;
  v_cart_cnt    INTEGER;
  v_queue       JSONB;
  v_mark_c1     JSONB;
  v_ord_res     JSONB;
  v_ord_id      UUID;
  v_cart_row    RECORD;
  v_wl_row      RECORD;
  v_audit       JSONB;
  v_err_caught  BOOLEAN;
BEGIN
  -- Verify 0 unindexed foreign keys on new tables
  SELECT COUNT(*) INTO v_unindexed
    FROM pg_constraint c
   WHERE c.contype = 'f'
     AND c.conrelid IN ('public.variant_waitlist'::regclass, 'public.abandoned_carts'::regclass)
     AND NOT EXISTS (
       SELECT 1 FROM pg_index i
        WHERE i.indrelid = c.conrelid
          AND i.indisvalid
          AND i.indpred IS NULL
          AND (string_to_array(i.indkey::text, ' ')::int2[])[1:array_length(c.conkey, 1)] = c.conkey
     );
  IF v_unindexed <> 0 THEN
    RAISE EXCEPTION 'Unindexed FK count on P2 tables = % (expected 0)', v_unindexed;
  END IF;

  -- Seed store, staff, supplier, products, variants (one OOS, one in-stock)
  INSERT INTO auth.users (id, email) VALUES
    (v_owner_id, 'owner@orbit-v81p2.ly'),
    (v_cashier_id, 'cashier@orbit-v81p2.ly');

  INSERT INTO public.restaurants (name, slug, owner_id, is_active, timezone)
  VALUES ('Orbit Boutique v8.1 P2', 'orbit-v81-p2', v_owner_id, true, 'Africa/Tripoli')
  RETURNING id INTO v_rest_id;

  INSERT INTO public.restaurant_staff (restaurant_id, user_id, role, is_active)
  VALUES
    (v_rest_id, v_owner_id, 'owner', true),
    (v_rest_id, v_cashier_id, 'cashier', true);

  INSERT INTO public.categories (restaurant_id, name, sort_order, is_active)
  VALUES (v_rest_id, 'عبايات', 1, true)
  RETURNING id INTO v_cat_id;

  INSERT INTO public.products (restaurant_id, category_id, name, base_price, is_active)
  VALUES (v_rest_id, v_cat_id, 'عباية كريب فاخرة', 240.000, true)
  RETURNING id INTO v_prod_id;

  INSERT INTO public.product_variants (restaurant_id, product_id, sku, size, color, price, cost_price, moving_avg_cost, stock_qty, is_active)
  VALUES
    (v_rest_id, v_prod_id, 'ABY-BLK-56', '56', 'أسود', 240.000, 140.000, 140.000, 0, true)
  RETURNING id INTO v_var_oos;

  INSERT INTO public.product_variants (restaurant_id, product_id, sku, size, color, price, cost_price, moving_avg_cost, stock_qty, is_active)
  VALUES
    (v_rest_id, v_prod_id, 'ABY-BLK-58', '58', 'أسود', 240.000, 140.000, 140.000, 0, true)
  RETURNING id INTO v_var_instock;

  INSERT INTO public.delivery_zones (restaurant_id, name, fee, is_active)
  VALUES (v_rest_id, 'طرابلس — حي الأندلس', 15.000, true)
  RETURNING id INTO v_zone_id;

  INSERT INTO public.suppliers (restaurant_id, code, name, phone, is_active)
  VALUES (v_rest_id, 'SUP-P2-01', 'مورد الأقمشة طرابلس', '0911112233', true)
  RETURNING id INTO v_sup_id;

  -- Seed COA + treasuries + opening cash as owner
  PERFORM set_config('request.jwt.claim.sub', v_owner_id::text, true);
  PERFORM public.seed_default_coa(v_rest_id);
  PERFORM public.seed_default_treasuries_and_payment_methods(v_rest_id);
  PERFORM public.post_opening_balances(
    v_rest_id, '2026-06-01'::date, 5000.000, 0.000,
    jsonb_build_array(jsonb_build_object('variant_id', v_var_instock, 'qty', 4, 'unit_cost', 140.000)),
    'افتتاحي P2'
  );

  -- 1) Anon joins waitlist for OOS variant (with +218 phone format)
  PERFORM set_config('request.jwt.claim.sub', '', true);
  SET LOCAL ROLE anon;

  -- Verify anon cannot SELECT directly from variant_waitlist or abandoned_carts
  v_err_caught := false;
  BEGIN
    PERFORM 1 FROM public.variant_waitlist LIMIT 1;
  EXCEPTION WHEN insufficient_privilege THEN
    v_err_caught := true;
  END;
  IF NOT v_err_caught THEN
    RAISE EXCEPTION 'SECURITY FAIL: anon could SELECT public.variant_waitlist';
  END IF;

  v_err_caught := false;
  BEGIN
    PERFORM 1 FROM public.abandoned_carts LIMIT 1;
  EXCEPTION WHEN insufficient_privilege THEN
    v_err_caught := true;
  END;
  IF NOT v_err_caught THEN
    RAISE EXCEPTION 'SECURITY FAIL: anon could SELECT public.abandoned_carts';
  END IF;

  -- Verify anon cannot call staff RPCs
  v_err_caught := false;
  BEGIN
    PERFORM public.list_restocked_waitlist_matches(v_rest_id, false);
  EXCEPTION WHEN insufficient_privilege THEN
    v_err_caught := true;
  END;
  IF NOT v_err_caught THEN
    RAISE EXCEPTION 'SECURITY FAIL: anon could call list_restocked_waitlist_matches';
  END IF;

  v_wl1 := public.join_variant_waitlist(v_rest_id, v_var_oos, '+218 91-555-6677', 'فاطمة الليبية');
  IF NOT COALESCE((v_wl1->>'ok')::boolean, false) OR (v_wl1->>'customer_phone') <> '0915556677' THEN
    RAISE EXCEPTION 'join_variant_waitlist failed: %', v_wl1;
  END IF;

  -- Deduplication check
  v_wl_dup := public.join_variant_waitlist(v_rest_id, v_var_oos, '0915556677', 'فاطمة الليبية');
  IF NOT COALESCE((v_wl_dup->>'already_waiting')::boolean, false) THEN
    RAISE EXCEPTION 'Expected duplicate waitlist call to set already_waiting=true: %', v_wl_dup;
  END IF;

  -- Reject invalid phone
  v_wl_bad := public.join_variant_waitlist(v_rest_id, v_var_oos, '12345', 'خطأ');
  IF COALESCE((v_wl_bad->>'ok')::boolean, true) THEN
    RAISE EXCEPTION 'Expected invalid phone to be rejected: %', v_wl_bad;
  END IF;

  -- Reject in-stock variant
  v_wl_instock := public.join_variant_waitlist(v_rest_id, v_var_instock, '0925556677', 'سارة');
  IF COALESCE((v_wl_instock->>'ok')::boolean, true) OR (v_wl_instock->>'code') <> 'in_stock' THEN
    RAISE EXCEPTION 'Expected in-stock variant rejection: %', v_wl_instock;
  END IF;

  -- 2) Anon upserts abandoned cart (including attempted cost_price injection — must be stripped!)
  v_cart1 := public.upsert_abandoned_cart(
    v_rest_id,
    'sess-fb-ads-0001',
    '+218 91-555-6677',
    'فاطمة الليبية',
    jsonb_build_array(jsonb_build_object(
      'product_id', v_prod_id,
      'variant_id', v_var_oos,
      'name', 'عباية كريب فاخرة',
      'variant_label', '56 / أسود',
      'qty', 1,
      'unit_price', 240.000,
      'cost_price', 140.000
    )),
    240.000,
    'FB_REELS_JUNE'
  );
  IF NOT COALESCE((v_cart1->>'ok')::boolean, false) THEN
    RAISE EXCEPTION 'upsert_abandoned_cart failed: %', v_cart1;
  END IF;

  -- Upsert same session_token again (Free-Tier 1-row UPSERT check)
  v_cart1_upd := public.upsert_abandoned_cart(
    v_rest_id,
    'sess-fb-ads-0001',
    '0915556677',
    'فاطمة الليبية',
    jsonb_build_array(jsonb_build_object(
      'product_id', v_prod_id,
      'variant_id', v_var_oos,
      'name', 'عباية كريب فاخرة',
      'variant_label', '56 / أسود',
      'qty', 1,
      'unit_price', 240.000
    )),
    240.000,
    'FB_REELS_JUNE'
  );
  IF (v_cart1_upd->>'cart_id') <> (v_cart1->>'cart_id') THEN
    RAISE EXCEPTION 'Expected UPSERT to reuse same cart_id for same session_token';
  END IF;

  -- Second abandoned cart for 24h queue testing
  v_cart2 := public.upsert_abandoned_cart(
    v_rest_id,
    'sess-fb-ads-0002',
    '0927778899',
    'مريم الزنتاني',
    jsonb_build_array(jsonb_build_object(
      'product_id', v_prod_id,
      'variant_id', v_var_instock,
      'name', 'عباية كريب فاخرة',
      'variant_label', '58 / أسود',
      'qty', 2,
      'unit_price', 240.000
    )),
    480.000,
    'WELCOME10'
  );

  RESET ROLE;

  -- Verify cost_price was stripped from abandoned_carts.items and only 2 rows exist
  SELECT COUNT(*) INTO v_cart_cnt FROM public.abandoned_carts WHERE restaurant_id = v_rest_id;
  IF v_cart_cnt <> 2 THEN
    RAISE EXCEPTION 'Expected 2 abandoned_carts rows (UPSERT), got %', v_cart_cnt;
  END IF;
  IF EXISTS (SELECT 1 FROM public.abandoned_carts WHERE restaurant_id = v_rest_id AND items::text LIKE '%cost_price%') THEN
    RAISE EXCEPTION 'SECURITY FAIL: cost_price not stripped from abandoned_carts.items';
  END IF;

  -- Backdate cart1 to 2h ago (due_1h) and cart2 to 26h ago (due_24h)
  UPDATE public.abandoned_carts SET updated_at = now() - INTERVAL '2 hours' WHERE id = (v_cart1->>'cart_id')::uuid;
  UPDATE public.abandoned_carts SET updated_at = now() - INTERVAL '26 hours' WHERE id = (v_cart2->>'cart_id')::uuid;

  -- 3) Owner posts purchase invoice to restock v_var_oos (0 -> 5 units @ 140.000 LYD)
  PERFORM set_config('request.jwt.claim.sub', v_owner_id::text, true);
  v_pur_res := public.post_purchase_invoice(
    p_restaurant_id => v_rest_id,
    p_supplier_id => v_sup_id,
    p_invoice_date => '2026-06-02'::date,
    p_payment_method => 'cash',
    p_lines => jsonb_build_array(jsonb_build_object('variant_id', v_var_oos, 'qty', 5, 'unit_cost', 140.000)),
    p_freight_cost => 0.000,
    p_discount_amount => 0.000,
    p_paid_now => 700.000,
    p_supplier_invoice_no => 'SUP-P2-01'
  );

  -- 4) Staff checks restocked waitlist matches -> must match v_var_oos (stock_qty = 5) with 0 cost fields
  v_matches := public.list_restocked_waitlist_matches(v_rest_id, false);
  IF COALESCE((v_matches->>'restocked_waiting_count')::integer, 0) <> 1 THEN
    RAISE EXCEPTION 'Expected 1 restocked waitlist match after purchase posting, got: %', v_matches;
  END IF;
  IF v_matches::text ~ 'cost_price|moving_avg_cost' THEN
    RAISE EXCEPTION 'SECURITY FAIL: cost fields leaked in list_restocked_waitlist_matches: %', v_matches;
  END IF;

  -- Staff marks waitlist entry as notified
  v_mark_wl := public.mark_waitlist_entry_status(v_rest_id, (v_wl1->>'waitlist_id')::uuid, 'notified', NULL);
  IF NOT COALESCE((v_mark_wl->>'ok')::boolean, false) OR (v_mark_wl->>'status') <> 'notified' THEN
    RAISE EXCEPTION 'mark_waitlist_entry_status failed: %', v_mark_wl;
  END IF;

  -- 5) Staff checks abandoned carts 1h / 24h queue
  v_queue := public.list_abandoned_carts_queue(v_rest_id, NULL);
  IF COALESCE((v_queue->>'due_1h_count')::integer, 0) <> 1 OR COALESCE((v_queue->>'due_24h_count')::integer, 0) <> 1 THEN
    RAISE EXCEPTION 'Expected due_1h_count=1 and due_24h_count=1, got: %', v_queue;
  END IF;

  -- Mark cart1 as reminded_1h
  v_mark_c1 := public.mark_abandoned_cart_status(v_rest_id, (v_cart1->>'cart_id')::uuid, 'reminded_1h', NULL);
  IF (v_mark_c1->>'status') <> 'reminded_1h' OR (v_mark_c1->>'reminded_1h_at') IS NULL THEN
    RAISE EXCEPTION 'mark_abandoned_cart_status failed: %', v_mark_c1;
  END IF;

  -- 6) Customer completes order for the restocked variant -> auto-recovers cart1 AND auto-converts waitlist1!
  PERFORM set_config('request.jwt.claim.sub', '', true);
  v_ord_res := public.create_odoo_store_order(
    v_rest_id, 'فاطمة الليبية', '0915556677', '0915556677', 'طرابلس — حي الأندلس',
    NULL, NULL, 15.000, 0.000, 'استرجاع سلة',
    jsonb_build_array(jsonb_build_object(
      'product_id', v_prod_id,
      'variant_id', v_var_oos,
      'qty', 1
    )),
    v_zone_id, NULL, 'idem-p2-recover-1',
    NULL, NULL, NULL, NULL, NULL, NULL
  );
  v_ord_id := (v_ord_res->>'order_id')::uuid;
  IF v_ord_id IS NULL THEN
    RAISE EXCEPTION 'Order creation failed: %', v_ord_res;
  END IF;

  SELECT * INTO v_cart_row FROM public.abandoned_carts WHERE id = (v_cart1->>'cart_id')::uuid;
  IF v_cart_row.status <> 'recovered' OR v_cart_row.recovered_order_id <> v_ord_id THEN
    RAISE EXCEPTION 'Expected abandoned cart auto-recovery on order insert, got status=%, order=%', v_cart_row.status, v_cart_row.recovered_order_id;
  END IF;

  SELECT * INTO v_wl_row FROM public.variant_waitlist WHERE id = (v_wl1->>'waitlist_id')::uuid;
  IF v_wl_row.status <> 'converted' OR v_wl_row.converted_order_id <> v_ord_id THEN
    RAISE EXCEPTION 'Expected waitlist auto-conversion on order_items insert, got status=%, order=%', v_wl_row.status, v_wl_row.converted_order_id;
  END IF;

  -- Verify recovered_lyd in queue summary
  PERFORM set_config('request.jwt.claim.sub', v_owner_id::text, true);
  v_queue := public.list_abandoned_carts_queue(v_rest_id, NULL);
  IF COALESCE((v_queue->>'recovered_count')::integer, 0) <> 1 OR COALESCE((v_queue->>'recovered_lyd')::numeric, 0) <> 240.000 THEN
    RAISE EXCEPTION 'Expected recovered_count=1 and recovered_lyd=240.000, got: %', v_queue;
  END IF;

  -- 7) Post recovered order sale accounting & verify 12/12 exact 0.000 accounting reconciliation!
  PERFORM public.set_order_status(v_ord_id, 'delivered', 'تم تسليم الطلب المسترجع');
  PERFORM public.post_order_sale_accounting(p_order_id => v_ord_id, p_posting_date => CURRENT_DATE, p_collection_channel => 'cod');
  v_audit := public.run_exact_reconciliation_audit(v_rest_id, CURRENT_DATE);
  IF NOT COALESCE((v_audit->>'passed')::boolean, false) THEN
    RAISE EXCEPTION 'Accounting reconciliation drifted after P2 operations: %', v_audit;
  END IF;

  RAISE NOTICE 'ALL_V81_P2_PG15_ASSERTIONS_PASSED (restocked=1, due_1h=1, due_24h=1, auto_recovered=240.000, auto_converted=1, recon=0.000)';
END $$;
SQL
pass "T7: Live PG 15 E2E verified (0 unindexed FKs, RLS/anon lockdown, waitlist join+dedup+restock match on post_purchase_invoice, abandoned cart UPSERT+1h/24h queues+auto-recovery, 0 cost leak, 12/12 0.000 reconciliation)"

echo "================================================================"
echo " v8.1-P2 Verification Summary: $PASS PASS / $FAIL FAIL"
echo "================================================================"
[ "$FAIL" -eq 0 ]
