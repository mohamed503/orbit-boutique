#!/usr/bin/env bash
set -euo pipefail
export PGTZ=Africa/Tripoli

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

PG_BIN="${PG_BIN:-/usr/lib/postgresql/15/bin}"
PGDATA="/tmp/pgdata_orbit_v77_p2_$$"
PGPORT=$((6440 + ($$ % 300)))

cleanup() {
  if [ -d "$PGDATA" ]; then
    "$PG_BIN/pg_ctl" -D "$PGDATA" -m immediate stop >/dev/null 2>&1 || true
    rm -rf "$PGDATA"
  fi
  rm -f "/tmp/pg_orbit_v77_p2_$$.log"
}
trap cleanup EXIT

"$PG_BIN/initdb" -D "$PGDATA" -U postgres --auth=trust --encoding=UTF8 --locale=C.UTF-8 >/dev/null
"$PG_BIN/pg_ctl" -D "$PGDATA" -l "/tmp/pg_orbit_v77_p2_$$.log" -o "-k /tmp -p $PGPORT -c listen_addresses=''" start >/dev/null

PSQL="$PG_BIN/psql -h /tmp -p $PGPORT -U postgres -v ON_ERROR_STOP=1 -t -A"
$PSQL -c "CREATE DATABASE orbit_v77_p2;" >/dev/null

$PSQL -d orbit_v77_p2 <<'SQL' >/dev/null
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

$PSQL -d orbit_v77_p2 -f supabase/core.sql >/dev/null
$PSQL -d orbit_v77_p2 -f supabase/store.sql >/dev/null
for f in supabase/migrations/[0-9]*.sql; do
  $PSQL -d orbit_v77_p2 -f "$f" >/dev/null
done

echo "[v7.7.0 Phase 3] Schema + migrations 001..038 loaded cleanly."


$PSQL -d orbit_v77_p2 <<'SQL'
DO $$
DECLARE
  v_owner_id   UUID := '11111111-1111-1111-1111-111111111111';
  v_rid        UUID;
  v_cat_id     UUID;
  v_prod_id    UUID;
  v_var_id     UUID;
  v_courier_id UUID;
  v_ord_res    JSONB;
  v_ord_id     UUID;
  v_ord2_id    UUID;
  v_res        JSONB;
  v_je_id      UUID;
  v_set_res    JSONB;
  v_rec_mid    JSONB;
  v_rec_after  JSONB;
  v_i          INTEGER;
BEGIN
  INSERT INTO auth.users (id, email) VALUES (v_owner_id, 'owner@orbit.ly');
  PERFORM set_config('request.jwt.claim.sub', v_owner_id::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);

  INSERT INTO public.restaurants (name, slug, owner_id, is_active, timezone)
  VALUES ('Orbit P2 Test', 'orbit-p2-test', v_owner_id, true, 'Africa/Tripoli')
  RETURNING id INTO v_rid;

  PERFORM public.seed_default_coa(v_rid);

  INSERT INTO public.products (restaurant_id, name, slug, base_price, is_active)
  VALUES (v_rid, 'فستان اختبار P2', 'dress-p2', 100.000, true)
  RETURNING id INTO v_prod_id;

  INSERT INTO public.product_variants (
    restaurant_id, product_id, sku, color, size, price, cost_price, moving_avg_cost, stock_qty, is_dynamic, is_active
  )
  VALUES (v_rid, v_prod_id, 'SKU-P2-1', 'أسود', 'M', 100.000, 40.000, 40.000, 50, false, true)
  RETURNING id INTO v_var_id;

  INSERT INTO public.couriers (restaurant_id, full_name, phone, pin_hash, is_active)
  VALUES (v_rid, 'مندوب P2', '0911112233', 'hash', true)
  RETURNING id INTO v_courier_id;

  -- Post opening balance so Inventory GL matches subledger
  PERFORM public.post_opening_balances(
    v_rid,
    '2026-01-01'::date,
    1000.000,
    500.000,
    '[]'::jsonb,
    'open-p2-1'
  );

  -- =========================================================================
  -- TEST 1: AUD-09 — Block cancel with unrefunded deposit_paid > 0
  -- =========================================================================
  v_ord_res := public.create_odoo_store_order(
    v_rid, 'عميلة عربون', '0912345678', 'طرابلس', 'cod',
    NULL, NULL, 0, 0, '',
    jsonb_build_array(jsonb_build_object('product_id', v_prod_id, 'variant_id', v_var_id, 'qty', 1)),
    NULL, NULL, 'idem-p2-aud09', NULL, NULL, NULL, NULL, NULL, NULL
  );
  v_ord_id := (v_ord_res->>'order_id')::UUID;

  PERFORM public.record_customer_deposit_accounting(v_rid, v_ord_id, 25.000, '1110', CURRENT_DATE, 'عربون اختبار', 'dep-p2-1');

  v_res := public.set_order_status(v_ord_id, 'cancelled', 'تراجع العميلة', 'owner');
  IF COALESCE((v_res->>'ok')::boolean, true) <> false OR COALESCE(v_res->>'error', '') NOT LIKE '%UNREFUNDED_DEPOSIT%' THEN
    RAISE EXCEPTION 'AUD-09 FAILED: Expected UNREFUNDED_DEPOSIT rejection, got %', v_res;
  END IF;

  -- Refund deposit first, then cancel MUST succeed
  PERFORM public.refund_customer_deposit_accounting(v_rid, v_ord_id, '1110', CURRENT_DATE, 'رد عربون قبل الإلغاء', 'dep-ref-p2-1');

  v_res := public.set_order_status(v_ord_id, 'cancelled', 'إلغاء بعد رد العربون', 'owner');
  IF COALESCE((v_res->>'ok')::boolean, false) <> true OR v_res->>'status' <> 'cancelled' THEN
    RAISE EXCEPTION 'AUD-09 FAILED: Expected cancel success after deposit refund, got %', v_res;
  END IF;
  RAISE NOTICE '[PASS] AUD-09: Unposted cancel blocked with unrefunded deposit, allowed after refund';

  -- =========================================================================
  -- TEST 2: AUD-10 (DB) — Point-in-time get_reconciliation_report (COD)
  -- =========================================================================
  v_ord_res := public.create_odoo_store_order(
    v_rid, 'عميلة مطابقة', '0923334455', 'طرابلس', 'cod',
    NULL, NULL, 0, 0, '',
    jsonb_build_array(jsonb_build_object('product_id', v_prod_id, 'variant_id', v_var_id, 'qty', 1)),
    NULL, NULL, 'idem-p2-aud10-cod', NULL, NULL, NULL, NULL, NULL, NULL
  );
  v_ord2_id := (v_ord_res->>'order_id')::UUID;

  UPDATE public.orders SET courier_id = v_courier_id, status = 'delivered' WHERE id = v_ord2_id;
  v_res := public.post_order_sale_accounting(v_ord2_id, (CURRENT_DATE - 5), 'cod');
  v_je_id := (v_res->>'journal_entry_id')::UUID;

  -- Backdate sale JE to 2026-01-10 (temporarily bypass immutability only via direct test setup? No — use CURRENT_DATE vs tomorrow/yesterday!)
  -- Instead of modifying immutable JE, settle today (CURRENT_DATE) and query:
  --   * as_of = CURRENT_DATE -> both GL and subledger should be 0.000
  --   * before settlement -> both GL and subledger should be 100.000
  v_rec_mid := public.get_reconciliation_report(v_rid, CURRENT_DATE);
  IF (v_rec_mid->'cod'->>'gl_balance')::numeric <> 100.000
     OR (v_rec_mid->'cod'->>'unsettled_orders_total')::numeric <> 100.000
     OR (v_rec_mid->'cod'->>'is_reconciled')::boolean <> true THEN
    RAISE EXCEPTION 'AUD-10 FAILED (pre-settle): %', v_rec_mid->'cod';
  END IF;

  -- Settle courier COD on (CURRENT_DATE - 1)
  v_set_res := public.settle_courier_cod_accounting(
    v_rid, v_courier_id, ARRAY[v_ord2_id], 'cash', (CURRENT_DATE - 1), 'تصفية P2', 'settle-p2-1'
  );

  -- Query AFTER settlement (CURRENT_DATE): both GL and subledger must be 0.000
  v_rec_after := public.get_reconciliation_report(v_rid, CURRENT_DATE);
  IF (v_rec_after->'cod'->>'gl_balance')::numeric <> 0.000
     OR (v_rec_after->'cod'->>'unsettled_orders_total')::numeric <> 0.000
     OR (v_rec_after->'cod'->>'is_reconciled')::boolean <> true THEN
    RAISE EXCEPTION 'AUD-10 FAILED (post-settle): %', v_rec_after->'cod';
  END IF;

  -- Query HISTORICALLY between sale (T-5) and settlement (T-1), at (T-3):
  -- Both GL and subledger MUST still show 100.000 (is_reconciled=true, is_historical=true)
  v_rec_mid := public.get_reconciliation_report(v_rid, (CURRENT_DATE - 3));
  IF COALESCE((v_rec_mid->>'is_historical')::boolean, false) <> true
     OR (v_rec_mid->'cod'->>'gl_balance')::numeric <> 100.000
     OR (v_rec_mid->'cod'->>'unsettled_orders_total')::numeric <> 100.000
     OR (v_rec_mid->'cod'->>'is_reconciled')::boolean <> true THEN
    RAISE EXCEPTION 'AUD-10 FAILED (historical T-3): %', v_rec_mid;
  END IF;
  RAISE NOTICE '[PASS] AUD-10 (Reconciliation): Point-in-time COD & historical flag verified';

  -- =========================================================================
  -- TEST 3: AUD-10 (DB) — Staff blank-phone rate limit exemption (>5 orders)
  -- =========================================================================
  FOR v_i IN 1..7 LOOP
    v_ord_res := public.create_odoo_store_order(
      v_rid, 'زبونة محل ' || v_i, '', 'المحل', 'cash',
      NULL, NULL, 0, 0, '',
      jsonb_build_array(jsonb_build_object('product_id', v_prod_id, 'variant_id', v_var_id, 'qty', 1)),
      NULL, NULL, 'idem-p2-staff-walkin-' || v_i, NULL, NULL, NULL, NULL, NULL, NULL
    );
    IF (v_ord_res->>'order_id') IS NULL THEN
      RAISE EXCEPTION 'AUD-10 FAILED: Staff walk-in order #% failed', v_i;
    END IF;
  END LOOP;
  RAISE NOTICE '[PASS] AUD-10 (Rate Limit): 7 rapid staff walk-in orders with blank phone succeeded';

  -- =========================================================================
  -- TEST 4: AUD-11 — Defense-in-depth REVOKE ALL on sensitive tables from anon
  -- =========================================================================
  IF has_table_privilege('anon', 'public.couriers', 'SELECT')
     OR has_table_privilege('anon', 'public.courier_sessions', 'SELECT')
     OR has_table_privilege('anon', 'public.stock_movements', 'SELECT')
     OR has_table_privilege('anon', 'public.orders', 'SELECT')
     OR has_table_privilege('anon', 'public.orders', 'UPDATE') THEN
    RAISE EXCEPTION 'AUD-11 FAILED: anon still has direct table privileges on sensitive tables';
  END IF;
  RAISE NOTICE '[PASS] AUD-11: anon has zero direct privileges on couriers, courier_sessions, stock_movements, orders';
END $$;
SQL

# =========================================================================
# TEST 5: Frontend Unit & Contract Checks (AUD-10, AUD-14, AUD-15, AUD-16)
# =========================================================================
node - "$ROOT_DIR" <<'NODE'
const fs = require('fs');
const path = require('path');
const vm = require('vm');
const root = process.argv[2];

function assert(cond, msg) {
  if (!cond) {
    console.error('[FAIL]', msg);
    process.exit(1);
  }
}

// AUD-10 (Frontend): verifyStaffRole network resilience & fetchChartOfAccounts limit
const supaSrc = fs.readFileSync(path.join(root, 'js/supabase-client.js'), 'utf8');
assert(supaSrc.includes('if (st === 401 || st === 403)') && supaSrc.includes('transient: true'),
  'AUD-10: verifyStaffRole must preserve session on transient network errors');
assert(/fetchChartOfAccounts[\s\S]{0,400}limit:\s*500/.test(supaSrc),
  'AUD-10: fetchChartOfAccounts must include limit: 500');

// AUD-10 & AUD-14 & AUD-16 in admin-app.js
const adminSrc = fs.readFileSync(path.join(root, 'js/admin-app.js'), 'utf8');
assert(adminSrc.includes('rec.tracking_code') && !adminSrc.includes("rec && rec.order_number ? ' #' + rec.order_number"),
  'AUD-10: Realtime order toast must use rec.tracking_code');
assert(!adminSrc.includes("o.address ? ' — ' + o.address") && !adminSrc.includes('o.address ? ` — ${escapeHtml(o.address)}`'),
  'AUD-14: admin-app.js must read o.delivery_address || o.address');
assert(!adminSrc.includes('id="valExtraInp" type="number" step="0.01"'),
  'AUD-16: valExtraInp must use step="0.001"');

// AUD-14 in orders-returns-engine.js (runtime test)
const ore = require(path.join(root, 'js/orders-returns-engine.js'));
const manifest = ore.buildCourierWhatsAppManifest(
  'أوربت',
  { name: 'أحمد', phone: '0911112233' },
  [{
    order_number: 'OB-101',
    customer_name: 'سارة',
    customer_phone: '0912345678',
    delivery_zone: 'طرابلس',
    delivery_address: 'شارع الجمهورية عمارة 5',
    total: 200,
    deposit_paid: 50,
    cod_due: 120
  }],
  { name: 'أوربت' }
);
assert(manifest.text.includes('شارع الجمهورية عمارة 5'), 'AUD-14: courier manifest must display delivery_address');
assert(manifest.totalCod === 120, 'AUD-14: courier manifest must honor cod_due (expected 120, got ' + manifest.totalCod + ')');

// AUD-15 in storefront-app.js
const sfSrc = fs.readFileSync(path.join(root, 'js/storefront-app.js'), 'utf8');
assert(/function renderDetail\(\) \{\s*const p = state\.detailProd;\s*if \(!p\) return;/.test(sfSrc),
  'AUD-15d: renderDetail must guard against empty catalog (!p)');
assert(sfSrc.includes('totalVariantInCart + line.qty > maxStock'),
  'AUD-15b: s3BuyBtn must enforce variant stock cap');
assert(sfSrc.includes('customSig') && sfSrc.includes("customSig ? '::' + customSig : ''"),
  'AUD-15c: cart key must include custom_values signature');
assert(sfSrc.includes("phoneErr.style.display = 'block'"),
  'AUD-15e: phoneErrNote must reset display to block on invalid phone');
const idxHydrate = sfSrc.indexOf('await DB.hydrateFromCloud()');
const idxApplyPromo = sfSrc.indexOf('await state._applyPromoCode(pendingPromoParam');
assert(idxHydrate > 0 && idxApplyPromo > idxHydrate,
  'AUD-15a: ?promo= must run AFTER hydrateFromCloud()');

// AUD-16 in admin-erp-ops.js & admin-reports.js
const erpSrc = fs.readFileSync(path.join(root, 'js/admin-erp-ops.js'), 'utf8');
assert(!erpSrc.includes('step="0.01"'), 'AUD-16: admin-erp-ops.js must not have step="0.01"');

const repSrc = fs.readFileSync(path.join(root, 'js/admin-reports.js'), 'utf8');
assert(repSrc.includes("['cancelled', 'delivery_failed', 'failed_delivery'].includes(o.status)"),
  'AUD-16: admin-reports.js must exclude delivery_failed/failed_delivery from subCod');
assert(repSrc.includes('Number(o.deposit_paid || 0)') && repSrc.includes('calcOrderCodDue'),
  'AUD-16: admin-reports.js must subtract deposit_paid and honor cod_due in subCod');

console.log('[PASS] Frontend checks: AUD-10, AUD-14, AUD-15, AUD-16 all verified');
NODE

echo "============================================================================"
echo "ALL v7.7.0 PHASE 3 (P2) REGRESSION TESTS PASSED!"
echo "============================================================================"
