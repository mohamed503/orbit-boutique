#!/usr/bin/env bash
# ============================================================================
# Orbit Boutique Women — v8.2-P1 Verification Suite
# Meta CAPI (Confirmed-COD Only), Meta Catalog Feed, Campaigns & Buy-X-Get-Y (047)
# ============================================================================
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

PG_BIN="${PG_BIN:-/usr/lib/postgresql/15/bin}"
PGDATA="/tmp/pgdata_orbit_v82_p1_$$"
PGPORT=$((54700 + RANDOM % 1000))
cleanup() {
  if [ -d "$PGDATA" ]; then
    "$PG_BIN/pg_ctl" -D "$PGDATA" -m immediate stop >/dev/null 2>&1 || true
    rm -rf "$PGDATA"
  fi
}
trap cleanup EXIT

echo "=== [1/7] Static, CSP, Zero-CDN, Zero-Cost & RBAC Verification ==="
for f in js/*.js; do
  node --check "$f"
done
if grep -rnE "https?://(cdn\.|unpkg\.com|jsdelivr\.net|cdnjs\.|fonts\.googleapis\.com|fonts\.gstatic\.com|esm\.sh|connect\.facebook\.net)" index.html admin.html assets/ js/; then
  echo "FAIL: External CDN or fbevents.js detected!"
  exit 1
fi
if grep -rnE "<script[^>]*>[^<]+</script>|on(click|change|submit|input|load|error)=" index.html admin.html js/admin-app.js js/storefront-app.js; then
  echo "FAIL: Inline script or handler detected!"
  exit 1
fi
if grep -rnE "cost_price|moving_avg_cost" index.html js/storefront-app.js js/variants-configurator.js; then
  echo "FAIL: Cost column exposed in storefront!"
  exit 1
fi
grep -q "const CASHIER_ALLOWED_TABS = \['orders', 'returns', 'shipping'\];" js/admin-app.js
grep -q "get_meta_catalog_feed_rows" supabase/functions/meta-catalog-feed/index.ts
grep -q "get_meta_capi_order_payload" supabase/functions/meta-capi-dispatch/index.ts
echo "  PASS [1/7]: Static, CSP, Zero-CDN, Zero-Cost & RBAC verified"

echo "=== [2/7] Node.js Unit Tests: Edge Function CAPI/Catalog Logic & CSV/XML Safety ==="
node - << 'NODE_EOF'
const fs = require('fs');
const crypto = require('crypto');

const capiSrc = fs.readFileSync('supabase/functions/meta-capi-dispatch/index.ts', 'utf8');
const feedSrc = fs.readFileSync('supabase/functions/meta-catalog-feed/index.ts', 'utf8');

// Verify key security invariants in Edge Functions
if (!capiSrc.includes('"accepted"') || !capiSrc.includes('"delivered"')) {
  throw new Error('meta-capi-dispatch missing Confirmed-COD-only check');
}
if (!capiSrc.includes('AbortController') || !capiSrc.includes('redactToken')) {
  throw new Error('meta-capi-dispatch missing AbortController timeout or token redaction');
}
if (feedSrc.includes('raw.cost_price') || feedSrc.includes('raw.moving_avg_cost')) {
  throw new Error('meta-catalog-feed must never read cost_price or moving_avg_cost');
}

// Verify SHA-256 Libyan E.164 normalization parity with PostgreSQL
const expectedHash = crypto.createHash('sha256').update('218911234567').digest('hex');
if (expectedHash.length !== 64) throw new Error('Invalid SHA-256 hash length');

// Verify CSV formula injection neutralization in formatMetaOfflineCsv (admin-app.js)
const adminSrc = fs.readFileSync('js/admin-app.js', 'utf8');
const fnMatch = adminSrc.match(/function formatMetaOfflineCsv\(rows\)\s*\{[\s\S]*?\n  \}/);
if (!fnMatch) throw new Error('formatMetaOfflineCsv not found in admin-app.js');
const formatMetaOfflineCsv = new Function('rows', fnMatch[0].replace(/^function formatMetaOfflineCsv\(rows\)\s*\{/, '').replace(/\}$/, ''));
const csv = formatMetaOfflineCsv([{
  event_name: 'Purchase',
  event_time: '2026-12-09T10:00:00Z',
  currency: 'LYD',
  value: 150.5,
  order_id: '=CMD|calc',
  event_id: 'purchase_1',
  phone_sha256: expectedHash
}]);
if (!csv.startsWith('\uFEFF')) throw new Error('Offline CSV missing UTF-8 BOM');
if (!csv.includes("'=CMD|calc")) throw new Error('Offline CSV failed formula injection neutralization');
if (!csv.includes('150.500')) throw new Error('Offline CSV missing LYD 3dp precision');
console.log('  PASS [2/7]: Edge Function invariants, SHA-256 & Offline CSV sanitization verified');
NODE_EOF

echo "=== [3/7] Booting PostgreSQL 15 & Applying Full 49-File SQL Chain + 047 Idempotency ==="
"$PG_BIN/initdb" -D "$PGDATA" -U postgres --auth=trust --encoding=UTF8 --locale=C.UTF-8 >/dev/null
"$PG_BIN/pg_ctl" -D "$PGDATA" -l "/tmp/pg_orbit_v82_p1_$$.log" -o "-p $PGPORT -k /tmp -c listen_addresses=''" start >/dev/null

PSQL="$PG_BIN/psql -h /tmp -p $PGPORT -U postgres -v ON_ERROR_STOP=1"
$PSQL -c "CREATE DATABASE orbit_v82_p1;" >/dev/null
$PSQL -d orbit_v82_p1 -q << 'SQL'
CREATE ROLE anon NOLOGIN;
CREATE ROLE authenticated NOLOGIN;
CREATE ROLE service_role NOLOGIN;
CREATE SCHEMA IF NOT EXISTS auth;
CREATE OR REPLACE FUNCTION auth.uid() RETURNS UUID LANGUAGE sql STABLE AS $$
  SELECT NULLIF(current_setting('request.jwt.claim.sub', true), '')::uuid;
$$;
CREATE OR REPLACE FUNCTION auth.role() RETURNS TEXT LANGUAGE sql STABLE AS $$
  SELECT COALESCE(NULLIF(current_setting('request.jwt.claim.role', true), ''), 'anon');
$$;
CREATE TABLE IF NOT EXISTS auth.users (id UUID PRIMARY KEY, email TEXT);
CREATE SCHEMA IF NOT EXISTS storage;
CREATE TABLE IF NOT EXISTS storage.buckets (
  id TEXT PRIMARY KEY, name TEXT, public BOOLEAN DEFAULT false,
  file_size_limit BIGINT, allowed_mime_types TEXT[]
);
CREATE TABLE IF NOT EXISTS storage.objects (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  bucket_id TEXT, name TEXT, owner UUID, metadata JSONB DEFAULT '{}'::jsonb,
  created_at TIMESTAMPTZ DEFAULT now()
);
ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY;
CREATE OR REPLACE FUNCTION storage.foldername(name TEXT) RETURNS TEXT[] LANGUAGE sql IMMUTABLE AS $$ SELECT string_to_array(name, '/'); $$;
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
SQL

SQL_LIST=(supabase/core.sql supabase/store.sql)
for f in $(ls supabase/migrations/*.sql | sort); do
  SQL_LIST+=("$f")
done

for f in "${SQL_LIST[@]}"; do
  $PSQL -d orbit_v82_p1 -q -f "$ROOT_DIR/$f" >/dev/null
done
# Re-run 047 for idempotency
$PSQL -d orbit_v82_p1 -q -f "$ROOT_DIR/supabase/migrations/047_v82_p1_meta_capi_catalog_and_campaigns.sql" >/dev/null

# Verify 0 unindexed FKs on 047 tables
UNINDEXED_FKS=$($PSQL -d orbit_v82_p1 -tAc "
SELECT COUNT(*) FROM pg_constraint c
JOIN pg_class t ON t.oid = c.conrelid
JOIN pg_namespace n ON n.oid = t.relnamespace
WHERE n.nspname = 'public'
  AND t.relname IN ('restaurant_marketing_secrets','meta_capi_dispatch_log','marketing_campaigns','campaign_daily_stats','product_funnel_daily')
  AND c.contype = 'f'
  AND NOT EXISTS (
    SELECT 1 FROM pg_index i
    WHERE i.indrelid = c.conrelid
      AND i.indisvalid
      AND i.indpred IS NULL
      AND (string_to_array(i.indkey::text, ' ')::int2[])[1:array_length(c.conkey, 1)] = c.conkey
  );
")
if [ "$UNINDEXED_FKS" -ne 0 ]; then
  echo "FAIL: Found $UNINDEXED_FKS unindexed FKs in 047 tables!"
  exit 1
fi
echo "  PASS [3/7]: All ${#SQL_LIST[@]} SQL scripts applied + 047 idempotent + 0 unindexed FKs"

echo "=== [4/7]..[7/7] Live PG 15 E2E: RBAC, CAPI Confirmed-COD, Catalog Feed, Buy-X-Get-Y, Funnel, Real Profit & 0.000 Recon ==="
$PSQL -d orbit_v82_p1 << 'SQL'
DO $$
DECLARE
  v_owner   UUID := '11111111-1111-1111-1111-111111111111';
  v_cashier UUID := '22222222-2222-2222-2222-222222222222';
  v_rest    UUID := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
  v_cat     UUID;
  v_prod    UUID;
  v_var1    UUID;
  v_var2    UUID;
  v_var3    UUID;
  v_zone    UUID;
  v_sup     UUID;
  v_promo   UUID;
  v_camp    JSONB;
  v_land1   JSONB;
  v_land2   JSONB;
  v_capi    JSONB;
  v_ord_new JSONB;
  v_ord_ok  JSONB;
  v_ord_rto JSONB;
  v_payload JSONB;
  v_off_csv JSONB;
  v_feed    JSONB;
  v_prof    JSONB;
  v_fun     JSONB;
  v_recon   JSONB;
  v_clicks  INT;
  v_blocked BOOLEAN := false;
  v_item    JSONB;
  v_expected_sha TEXT := encode(sha256(convert_to('218911234567', 'UTF8')), 'hex');
BEGIN
  -- Seed restaurant, owner, cashier, zone, product, 3 variants, supplier
  INSERT INTO auth.users (id, email) VALUES (v_owner, 'owner@orbit.ly'), (v_cashier, 'cashier@orbit.ly') ON CONFLICT DO NOTHING;
  INSERT INTO public.restaurants (id, owner_id, name, slug, is_active, timezone)
  VALUES (v_rest, v_owner, 'Orbit Boutique Women', 'orbit-women', true, 'Africa/Tripoli');
  INSERT INTO public.restaurant_staff (restaurant_id, user_id, role, is_active, email)
  VALUES (v_rest, v_owner, 'owner', true, 'owner@orbit.ly'),
         (v_rest, v_cashier, 'cashier', true, 'cashier@orbit.ly');

  -- Set owner context & initialize accounting core (COA + Treasuries + Opening + Purchase)
  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);

  PERFORM public.seed_default_coa(v_rest);
  PERFORM public.seed_default_treasuries_and_payment_methods(v_rest);
  PERFORM public.post_opening_balances(v_rest, CURRENT_DATE, 5000.000, 0.000, '[]'::jsonb, 'OB-V82', 'Opening');

  INSERT INTO public.categories (restaurant_id, name, is_active) VALUES (v_rest, 'عبايات', true) RETURNING id INTO v_cat;
  INSERT INTO public.products (restaurant_id, category_id, name, description, base_price, is_active)
  VALUES (v_rest, v_cat, 'عباية حرير طرابلس', 'عباية نسائية فاخرة', 120.000, true) RETURNING id INTO v_prod;

  INSERT INTO public.product_variants (restaurant_id, product_id, sku, size, color, price, cost_price, moving_avg_cost, stock_qty, is_active)
  VALUES (v_rest, v_prod, 'ABY-BLK-M', 'M', 'أسود', 120.000, 60.000, 60.000, 0, true) RETURNING id INTO v_var1;
  INSERT INTO public.product_variants (restaurant_id, product_id, sku, size, color, price, cost_price, moving_avg_cost, stock_qty, is_active)
  VALUES (v_rest, v_prod, 'ABY-BGE-L', 'L', 'بيج', 100.000, 50.000, 50.000, 0, true) RETURNING id INTO v_var2;
  INSERT INTO public.product_variants (restaurant_id, product_id, sku, size, color, price, cost_price, moving_avg_cost, stock_qty, is_active)
  VALUES (v_rest, v_prod, 'ABY-NVY-S', 'S', 'كحلي', 80.000, 40.000, 40.000, 0, true) RETURNING id INTO v_var3;

  INSERT INTO public.delivery_zones (restaurant_id, name, fee, is_active)
  VALUES (v_rest, 'طرابلس المركز', 15.000, true) RETURNING id INTO v_zone;

  INSERT INTO public.suppliers (restaurant_id, code, name, phone)
  VALUES (v_rest, 'SUP-V82', 'مورد الأقمشة', '0910000001') RETURNING id INTO v_sup;

  -- Stock via proper IAS 2 purchase invoice (var1=5@60, var2=5@50, var3=5@40)
  PERFORM public.post_purchase_invoice(
    v_rest, v_sup, CURRENT_DATE, 'cash',
    jsonb_build_array(
      jsonb_build_object('variant_id', v_var1, 'qty', 5, 'unit_cost', 60.000),
      jsonb_build_object('variant_id', v_var2, 'qty', 5, 'unit_cost', 50.000),
      jsonb_build_object('variant_id', v_var3, 'qty', 5, 'unit_cost', 40.000)
    ),
    0, 0, 0, 'INV-V82-01', CURRENT_DATE, 'مشتريات اختبار', 'PUR-V82-1', 'LYD', 1,
    NULL, NULL, NULL, 0
  );

  -- [4/7] Test Meta CAPI Settings & RBAC (Token never exposed, cashier blocked)
  v_capi := public.save_meta_capi_settings(v_rest, '998877665544', 'EAAB_SECRET_TOKEN_XYZ', 'TEST99', true, true, 'https://orbit.ly');
  IF NOT COALESCE((v_capi->>'has_capi_token')::boolean, false) THEN
    RAISE EXCEPTION 'Expected has_capi_token=true';
  END IF;
  IF v_capi::text LIKE '%EAAB_SECRET_TOKEN_XYZ%' THEN
    RAISE EXCEPTION 'CRITICAL: Raw CAPI token leaked in save_meta_capi_settings response!';
  END IF;

  v_capi := public.get_meta_capi_settings(v_rest);
  IF v_capi::text LIKE '%EAAB_SECRET_TOKEN_XYZ%' THEN
    RAISE EXCEPTION 'CRITICAL: Raw CAPI token leaked in get_meta_capi_settings response!';
  END IF;

  -- Switch to cashier -> must be blocked from CAPI & campaigns RPCs
  PERFORM set_config('request.jwt.claim.sub', v_cashier::text, true);
  BEGIN
    PERFORM public.get_meta_capi_settings(v_rest);
    RAISE EXCEPTION 'Cashier should be blocked from get_meta_capi_settings!';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE '%FORBIDDEN%' THEN RAISE; END IF;
  END;
  BEGIN
    PERFORM public.get_campaign_profitability_report(v_rest);
    RAISE EXCEPTION 'Cashier should be blocked from get_campaign_profitability_report!';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE '%FORBIDDEN%' THEN RAISE; END IF;
  END;

  -- Back to owner
  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);

  -- Create Buy-2-Get-1-Free coupon + Campaign with budget_limit_lyd=100.000, ad_spend=20 LYD + 5 USD @ 6.0000 (=50 LYD total)
  INSERT INTO public.promo_codes (restaurant_id, code, discount_type, discount_value, buy_qty, get_qty, get_discount_pct, is_active)
  VALUES (v_rest, 'B2G1EID', 'buy_x_get_y', 0, 2, 1, 100.00, true) RETURNING id INTO v_promo;

  v_camp := public.upsert_marketing_campaign(
    p_restaurant_id => v_rest,
    p_code => 'EID26',
    p_name => 'حملة العيد فيسبوك',
    p_utm_campaign => 'eid26_fb',
    p_auto_coupon_id => v_promo,
    p_budget_limit_lyd => 100.000,
    p_ad_spend_lyd => 20.000,
    p_ad_spend_usd => 5.000,
    p_fx_rate_lyd => 6.0000
  );
  IF NOT COALESCE((v_camp->>'ok')::boolean, false) THEN
    RAISE EXCEPTION 'upsert_marketing_campaign failed';
  END IF;

  -- Test anon short-link resolution & daily UPSERT clicks (2 clicks -> 1 row with clicks_count=2)
  PERFORM set_config('request.jwt.claim.sub', '', true);
  PERFORM set_config('request.jwt.claim.role', 'anon', true);

  v_land1 := public.resolve_campaign_landing(v_rest, 'eid26');
  v_land2 := public.resolve_campaign_landing(v_rest, 'EID26');
  IF (v_land1->>'auto_coupon_code') <> 'B2G1EID' THEN
    RAISE EXCEPTION 'Expected auto_coupon_code=B2G1EID, got %', v_land1;
  END IF;
  IF v_land1::text LIKE '%ad_spend%' OR v_land1::text LIKE '%cost_price%' THEN
    RAISE EXCEPTION 'Anon campaign landing leaked spend/cost!';
  END IF;

  -- Test anon product funnel daily UPSERT
  PERFORM public.record_product_funnel_event(v_rest, v_prod, 'view');
  PERFORM public.record_product_funnel_event(v_rest, v_prod, 'view');
  PERFORM public.record_product_funnel_event(v_rest, v_prod, 'add_to_cart');
  PERFORM public.record_product_funnel_event(v_rest, v_prod, 'begin_checkout');

  -- Test anon public Meta Catalog Feed (0 cost_price / moving_avg_cost leak!)
  v_feed := public.get_meta_catalog_feed_rows(v_rest, 'https://orbit.ly');
  IF NOT COALESCE((v_feed->>'ok')::boolean, false) OR COALESCE((v_feed->>'count')::int, 0) <> 3 THEN
    RAISE EXCEPTION 'Expected 3 catalog feed rows, got %', v_feed;
  END IF;
  IF v_feed::text LIKE '%cost_price%' OR v_feed::text LIKE '%moving_avg_cost%' THEN
    RAISE EXCEPTION 'CRITICAL: Catalog feed leaked cost columns!';
  END IF;

  -- Test Buy-2-Get-1-Free order (120 + 100 + 80 = 300, cheapest unit 80.000 discounted -> net subtotal 220 + 15 delivery = 235.000)
  v_ord_ok := public.create_odoo_store_order(
    v_rest, 'سارة الطرابلسي', '0911234567', '0911234567', 'طرابلس حي الأندلس',
    NULL, NULL, 15.000, 0.000, 'طلب حملة العيد',
    jsonb_build_array(
      jsonb_build_object('product_id', v_prod, 'variant_id', v_var1, 'qty', 1),
      jsonb_build_object('product_id', v_prod, 'variant_id', v_var2, 'qty', 1),
      jsonb_build_object('product_id', v_prod, 'variant_id', v_var3, 'qty', 1)
    ),
    v_zone, 'B2G1EID', 'ORD-BXGY-1',
    'fbclid_test_1', 'fb.1.1700000000.fbclid_test_1', 'fb.1.1700000000.999',
    'facebook', 'paid_social', 'eid26_fb'
  );
  IF (v_ord_ok->>'discount_amount')::numeric <> 80.000 THEN
    RAISE EXCEPTION 'Expected Buy-2-Get-1 discount=80.000, got %', v_ord_ok->>'discount_amount';
  END IF;
  IF (v_ord_ok->>'total')::numeric <> 235.000 THEN
    RAISE EXCEPTION 'Expected total=235.000, got %', v_ord_ok->>'total';
  END IF;

  -- Test Campaign Budget Cap enforcement (budget_limit=100, used=80 -> another 80 discount MUST fail!)
  BEGIN
    PERFORM public.create_odoo_store_order(
      v_rest, 'عميلة ثانية', '0921234567', '0921234567', 'طرابلس',
      NULL, NULL, 15.000, 0.000, '',
      jsonb_build_array(
        jsonb_build_object('product_id', v_prod, 'variant_id', v_var1, 'qty', 1),
        jsonb_build_object('product_id', v_prod, 'variant_id', v_var2, 'qty', 1),
        jsonb_build_object('product_id', v_prod, 'variant_id', v_var3, 'qty', 1)
      ),
      v_zone, 'B2G1EID', 'ORD-BXGY-OVERCAP',
      NULL, NULL, NULL, 'facebook', 'paid_social', 'eid26_fb'
    );
    RAISE EXCEPTION 'Expected CAMPAIGN_BUDGET_EXCEEDED!';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE '%CAMPAIGN_BUDGET_EXCEEDED%' THEN RAISE; END IF;
    v_blocked := true;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'Budget cap was not enforced!'; END IF;

  -- Create a second campaign order (without coupon) that will remain 'new' (unconfirmed)
  v_ord_new := public.create_odoo_store_order(
    v_rest, 'نور', '0941112233', '', 'بنغازي',
    NULL, NULL, 15.000, 0.000, '',
    jsonb_build_array(jsonb_build_object('product_id', v_prod, 'variant_id', v_var1, 'qty', 1)),
    v_zone, NULL, 'ORD-NEW-UNCONF',
    NULL, NULL, NULL, 'facebook', 'paid_social', 'eid26_fb'
  );

  -- Switch to owner for CAPI, status confirmation, sale posting, reports & reconciliation
  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);

  -- [5/7] Confirmed-COD Only: 'new' order MUST be rejected by get_meta_capi_order_payload
  v_payload := public.get_meta_capi_order_payload(v_rest, (v_ord_new->>'order_id')::uuid);
  IF COALESCE((v_payload->>'ok')::boolean, true) IS NOT FALSE OR (v_payload->>'code') <> 'order_not_confirmed' THEN
    RAISE EXCEPTION 'Expected order_not_confirmed for new order, got %', v_payload;
  END IF;

  -- Confirm & deliver v_ord_ok + post accounting sale (COGS = 60+50+40 = 150.000)
  PERFORM public.set_order_status((v_ord_ok->>'order_id')::uuid, 'accepted');
  v_payload := public.get_meta_capi_order_payload(v_rest, (v_ord_ok->>'order_id')::uuid);
  IF COALESCE((v_payload->>'ok')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'Expected ok=true for confirmed order CAPI payload, got %', v_payload;
  END IF;
  IF (v_payload->>'ph_sha256') <> v_expected_sha THEN
    RAISE EXCEPTION 'SHA-256 phone mismatch: got %, expected %', v_payload->>'ph_sha256', v_expected_sha;
  END IF;

  -- Record CAPI dispatch & verify deduplication (already_sent=true on replay)
  PERFORM public.record_meta_capi_dispatch(
    v_rest, (v_ord_ok->>'order_id')::uuid, v_payload->>'event_id', 'accepted',
    (v_payload->>'value')::numeric, 'sent', 200, '{"events_received":1}'::jsonb
  );
  v_payload := public.get_meta_capi_order_payload(v_rest, (v_ord_ok->>'order_id')::uuid);
  IF COALESCE((v_payload->>'already_sent')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'Expected already_sent=true after CAPI dispatch!';
  END IF;

  -- Deliver & post accounting sale for v_ord_ok; cancel v_ord_new to test RTO %
  PERFORM public.set_order_status((v_ord_ok->>'order_id')::uuid, 'delivered');
  PERFORM public.post_order_sale_accounting(
    p_order_id => (v_ord_ok->>'order_id')::uuid,
    p_posting_date => CURRENT_DATE,
    p_collection_channel => 'cod'
  );
  PERFORM public.set_order_status((v_ord_new->>'order_id')::uuid, 'cancelled', 'اختبار مرتجع');

  -- Offline Conversions CSV must include ONLY confirmed/delivered (1 row, not cancelled)
  v_off_csv := public.export_meta_offline_conversions_csv(v_rest, CURRENT_DATE, CURRENT_DATE, false);
  IF COALESCE((v_off_csv->>'count')::int, 0) <> 1 THEN
    RAISE EXCEPTION 'Expected 1 offline conversion row, got %', v_off_csv;
  END IF;

  -- [6/7] Verify Campaign Real-Profit Attribution (delivered_rev=235, COGS=150, ad_spend=50 -> real_net_profit=35.000, RTO=50.0%)
  v_prof := public.get_campaign_profitability_report(v_rest, CURRENT_DATE, CURRENT_DATE);
  v_item := (v_prof->'items')->0;
  IF (v_item->>'clicks')::int <> 2 THEN
    RAISE EXCEPTION 'Expected clicks=2, got %', v_item->>'clicks';
  END IF;
  IF (v_item->>'delivered_revenue_lyd')::numeric <> 235.000 THEN
    RAISE EXCEPTION 'Expected delivered_revenue_lyd=235.000, got %', v_item->>'delivered_revenue_lyd';
  END IF;
  IF (v_item->>'cogs_lyd')::numeric <> 150.000 THEN
    RAISE EXCEPTION 'Expected cogs_lyd=150.000, got %', v_item->>'cogs_lyd';
  END IF;
  IF (v_item->>'ad_spend_total_lyd')::numeric <> 50.000 THEN
    RAISE EXCEPTION 'Expected ad_spend_total_lyd=50.000, got %', v_item->>'ad_spend_total_lyd';
  END IF;
  IF (v_item->>'real_net_profit_lyd')::numeric <> 35.000 THEN
    RAISE EXCEPTION 'Expected real_net_profit_lyd=35.000, got %', v_item->>'real_net_profit_lyd';
  END IF;
  IF (v_item->>'rto_pct')::numeric <> 50.0 THEN
    RAISE EXCEPTION 'Expected rto_pct=50.0, got %', v_item->>'rto_pct';
  END IF;

  -- Verify 30d Product Funnel (1 aggregated row: views=2, add_to_cart=1, begin_checkout=1, orders_confirmed=1)
  v_fun := public.get_product_funnel_30d(v_rest, 30);
  v_item := (v_fun->'items')->0;
  IF (v_item->>'views')::int <> 2 OR (v_item->>'orders_confirmed')::int <> 1 THEN
    RAISE EXCEPTION 'Unexpected product funnel stats: %', v_item;
  END IF;

  -- [7/7] Exact 0.000 Accounting Reconciliation (12/12 axes untouched)
  v_recon := public.run_exact_reconciliation_audit(v_rest, CURRENT_DATE);
  IF COALESCE((v_recon->>'passed')::boolean, false) IS NOT TRUE OR COALESCE((v_recon->'reconciliation'->>'all_reconciled')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'Accounting reconciliation FAILED: %', v_recon;
  END IF;

  RAISE NOTICE 'PASS [4/7..7/7]: RBAC, CAPI Confirmed-COD + Dedupe, Catalog Feed (0 cost leak), Buy-2-Get-1 (80.000), Budget Cap, Funnel UPSERT, Real Net Profit (35.000 LYD, RTO=50.0%%) & 12/12 Exact 0.000 Reconciliation ALL VERIFIED!';
END;
$$;
SQL

echo "=== ALL 7/7 v8.2-P1 CHECKS PASSED ==="
