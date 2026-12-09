#!/usr/bin/env bash
# ============================================================================
# Orbit Boutique Women — v8.2-P2 Verification Suite
# RFM Customer Intelligence, Market Basket Analysis & SEO/GEO Readiness (048)
# ============================================================================
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

PG_BIN="${PG_BIN:-/usr/lib/postgresql/15/bin}"
PGDATA="/tmp/pgdata_orbit_v82_p2_$$"
PGPORT=$((54800 + RANDOM % 1000))
cleanup() {
  if [ -d "$PGDATA" ]; then
    "$PG_BIN/pg_ctl" -D "$PGDATA" -m immediate stop >/dev/null 2>&1 || true
    rm -rf "$PGDATA"
  fi
}
trap cleanup EXIT

echo "=== [1/7] Static, CSP, Zero-CDN, Zero-Cost, RBAC & Immutable SQL Verification ==="
for f in js/*.js; do
  node --check "$f"
done
if grep -rnE "https?://(cdn\.|unpkg\.com|jsdelivr\.net|cdnjs\.|fonts\.googleapis\.com|fonts\.gstatic\.com|esm\.sh|connect\.facebook\.net)" index.html admin.html assets/ js/; then
  echo "FAIL: External CDN or fbevents.js detected!"
  exit 1
fi
if grep -rnE "<script[^>]*>[^<]+</script>|on(click|change|submit|input|load|error)=" index.html admin.html js/admin-app.js js/storefront-app.js; then
  echo "FAIL: Inline script or inline event handler detected!"
  exit 1
fi
if grep -rnE "cost_price|moving_avg_cost" index.html llms.txt js/storefront-app.js js/variants-configurator.js; then
  echo "FAIL: cost_price or moving_avg_cost exposed in storefront or llms.txt!"
  exit 1
fi
grep -q "const CASHIER_ALLOWED_TABS = \['orders', 'returns', 'shipping'\];" js/admin-app.js
grep -q "get_llms_txt_payload" supabase/functions/llms-txt/index.ts
test -f llms.txt
# Verify 0 edits to immutable SQL baseline (core.sql, store.sql, 001..047) since v8.2.0-P1-meta-capi-catalog
if git rev-parse --verify v8.2.0-P1-meta-capi-catalog >/dev/null 2>&1; then
  IMMUTABLE_DIFF=$(git diff --name-only v8.2.0-P1-meta-capi-catalog -- supabase/core.sql supabase/store.sql supabase/migrations/00* supabase/migrations/01* supabase/migrations/02* supabase/migrations/03* supabase/migrations/04[0-7]*)
  if [ -n "$IMMUTABLE_DIFF" ]; then
    echo "FAIL: Immutable SQL baseline modified: $IMMUTABLE_DIFF"
    exit 1
  fi
fi
echo "  PASS [1/7]: Static, CSP, Zero-CDN, Zero-Cost, RBAC & 0-Touch SQL baseline verified"

echo "=== [2/7] Node.js Unit Tests: JSON-LD, /llms.txt Formatter & RFM Meta CSV Safety ==="
node - << 'NODE_EOF'
const fs = require('fs');
const crypto = require('crypto');

// 1. Verify llms-txt Edge Function formatter
const llmsSrc = fs.readFileSync('supabase/functions/llms-txt/index.ts', 'utf8');
if (/raw\.cost_price|raw\.moving_avg_cost|p\.cost_price|p\.moving_avg_cost/.test(llmsSrc)) {
  throw new Error('llms-txt Edge Function must never reference cost_price or moving_avg_cost');
}
if (!llmsSrc.includes('get_llms_txt_payload') || !llmsSrc.includes('text/markdown; charset=utf-8')) {
  throw new Error('llms-txt missing RPC binding or text/markdown Content-Type');
}

// 2. Verify formatRfmAudienceCsv in js/admin-app.js
const adminSrc = fs.readFileSync('js/admin-app.js', 'utf8');
const fnMatch = adminSrc.match(/function formatRfmAudienceCsv\(rows\)\s*\{[\s\S]*?\n  \}/);
if (!fnMatch) throw new Error('formatRfmAudienceCsv not found in js/admin-app.js');
const formatRfmAudienceCsv = new Function('rows', fnMatch[0].replace(/^function formatRfmAudienceCsv\(rows\)\s*\{/, '').replace(/\}$/, ''));
const hash = crypto.createHash('sha256').update('218911234567').digest('hex');
const csv = formatRfmAudienceCsv([{
  phone_sha256: hash,
  country: 'LY',
  segment: '=HYPERLINK("bad")',
  rfm_code: '555',
  value_lyd: 890.5,
  orders_count: 4,
  recency_days: 3
}]);
if (!csv.startsWith('\uFEFF')) throw new Error('RFM CSV missing UTF-8 BOM');
if (!csv.includes("'=HYPERLINK")) throw new Error('RFM CSV failed formula injection neutralization');
if (!csv.includes('890.500')) throw new Error('RFM CSV missing LYD 3dp formatting');
if (!csv.includes(hash)) throw new Error('RFM CSV missing SHA-256 phone hash');

// 3. Verify schema.org JSON-LD builders in js/storefront-app.js
const sfSrc = fs.readFileSync('js/storefront-app.js', 'utf8');
const prodMatch = sfSrc.match(/function buildProductJsonLd\([\s\S]*?\n  \}/);
if (!prodMatch) throw new Error('buildProductJsonLd not found in js/storefront-app.js');
const buildProductJsonLd = new Function('product', 'odooCfg', 'storeMeta', 'baseUrl',
  prodMatch[0].replace(/^function buildProductJsonLd\([^)]*\)\s*\{/, '').replace(/\}$/, ''));
const jsonLd = buildProductJsonLd(
  { id: 'prod-1', sku: 'ABY-01', name: 'عباية كريب', desc: 'عباية فاخرة', price: 320, variants: [{ img: 'https://example.com/a.webp' }] },
  { variants: [{ price: 320, stock_qty: 5 }] },
  { name: 'أوربت بوتيك النسائي' },
  'https://orbit.example'
);
const rawJson = JSON.stringify(jsonLd);
if (jsonLd['@type'] !== 'Product' || jsonLd.offers.priceCurrency !== 'LYD' || jsonLd.offers.price !== '320.000') {
  throw new Error('Invalid Product JSON-LD structure: ' + rawJson);
}
if (jsonLd.offers.availability !== 'https://schema.org/InStock') {
  throw new Error('Expected InStock availability in Product JSON-LD');
}
if (/cost_price|moving_avg_cost/i.test(rawJson)) {
  throw new Error('Cost field leaked into Product JSON-LD');
}
console.log('  PASS [2/7]: llms-txt, schema.org JSON-LD & RFM Meta Audience CSV verified');
NODE_EOF

echo "=== [3/7] Booting PostgreSQL 15 & Applying Full 50-File SQL Chain + 048 Idempotency ==="
"$PG_BIN/initdb" -D "$PGDATA" -U postgres --auth=trust --encoding=UTF8 --locale=C.UTF-8 >/dev/null
"$PG_BIN/pg_ctl" -D "$PGDATA" -l "/tmp/pg_orbit_v82_p2_$$.log" -o "-p $PGPORT -k /tmp -c listen_addresses=''" start >/dev/null

PSQL="$PG_BIN/psql -h /tmp -p $PGPORT -U postgres -v ON_ERROR_STOP=1"
$PSQL -c "CREATE DATABASE orbit_v82_p2;" >/dev/null
$PSQL -d orbit_v82_p2 -q << 'SQL'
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

if [ "${#SQL_LIST[@]}" -lt 50 ]; then
  echo "FAIL: Expected at least 50 SQL files in full chain, got ${#SQL_LIST[@]}"
  exit 1
fi

for f in "${SQL_LIST[@]}"; do
  $PSQL -d orbit_v82_p2 -q -f "$ROOT_DIR/$f" >/dev/null
done
# Re-run 048 for idempotency
$PSQL -d orbit_v82_p2 -q -f "$ROOT_DIR/supabase/migrations/048_v82_p2_rfm_basket_and_seo_geo.sql" >/dev/null

# Verify 0 unindexed FKs across ENTIRE public schema
UNINDEXED_FKS=$($PSQL -d orbit_v82_p2 -tAc "
SELECT COUNT(*) FROM pg_constraint c
JOIN pg_class t ON t.oid = c.conrelid
JOIN pg_namespace n ON n.oid = t.relnamespace
WHERE n.nspname = 'public'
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
  echo "FAIL: Found $UNINDEXED_FKS unindexed FKs in public schema!"
  exit 1
fi
echo "  PASS [3/7]: All ${#SQL_LIST[@]} SQL files applied + 048 idempotent + 0 unindexed FKs across public"

echo "=== [4/7]..[7/7] Live PG 15 E2E: RBAC, RFM NTILE(5) + AR/Wallet, Market Basket, SEO/GEO & 0.000 Recon ==="
$PSQL -d orbit_v82_p2 << 'SQL'
DO $$
DECLARE
  v_owner   UUID := '11111111-1111-1111-1111-111111111111';
  v_cashier UUID := '22222222-2222-2222-2222-222222222222';
  v_rest    UUID := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
  v_cat     UUID;
  v_prod_a  UUID;
  v_prod_b  UUID;
  v_prod_c  UUID;
  v_var_a   UUID;
  v_var_b   UUID;
  v_var_c   UUID;
  v_zone    UUID;
  v_sup     UUID;
  v_ord_id  UUID;
  v_res     JSONB;
  v_rfm     JSONB;
  v_aud     JSONB;
  v_basket  JSONB;
  v_pol     JSONB;
  v_llms    JSONB;
  v_recon   JSONB;
  v_blocked BOOLEAN := false;
  v_champ   JSONB;
  v_pair    JSONB;
  v_expected_sha TEXT := encode(sha256(convert_to('218911111111', 'UTF8')), 'hex');
BEGIN
  -- Seed store, owner, cashier, zone, 3 products, 3 variants, supplier
  INSERT INTO auth.users (id, email) VALUES (v_owner, 'owner@orbit.ly'), (v_cashier, 'cashier@orbit.ly') ON CONFLICT DO NOTHING;
  INSERT INTO public.restaurants (id, owner_id, name, slug, is_active, timezone)
  VALUES (v_rest, v_owner, 'Orbit Boutique Women', 'orbit-women', true, 'Africa/Tripoli');
  INSERT INTO public.restaurant_staff (restaurant_id, user_id, role, is_active, email)
  VALUES (v_rest, v_owner, 'owner', true, 'owner@orbit.ly'),
         (v_rest, v_cashier, 'cashier', true, 'cashier@orbit.ly');

  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);

  PERFORM public.seed_default_coa(v_rest);
  PERFORM public.seed_default_treasuries_and_payment_methods(v_rest);
  PERFORM public.post_opening_balances(v_rest, CURRENT_DATE, 10000.000, 0.000, '[]'::jsonb, 'OB-V82P2', 'Opening');

  INSERT INTO public.delivery_zones (restaurant_id, name, fee, is_active, delivery_fee_mode, courier_cost)
  VALUES (v_rest, 'طرابلس المركز', 15.000, true, 'store_revenue', 0.000) RETURNING id INTO v_zone;

  INSERT INTO public.categories (restaurant_id, name, is_active)
  VALUES (v_rest, 'عبايات وإكسسوارات', true) RETURNING id INTO v_cat;

  INSERT INTO public.products (restaurant_id, category_id, name, description, base_price, is_active)
  VALUES (v_rest, v_cat, 'عباية حرير ملكي', 'عباية فاخرة', 300.000, true) RETURNING id INTO v_prod_a;
  INSERT INTO public.products (restaurant_id, category_id, name, description, base_price, is_active)
  VALUES (v_rest, v_cat, 'شال شيفون متناسق', 'شال ناعم', 50.000, true) RETURNING id INTO v_prod_b;
  INSERT INTO public.products (restaurant_id, category_id, name, description, base_price, is_active)
  VALUES (v_rest, v_cat, 'حقيبة سهرة لؤلؤية', 'حقيبة أنيقة', 150.000, true) RETURNING id INTO v_prod_c;

  INSERT INTO public.product_variants (restaurant_id, product_id, sku, size, color, price, stock_qty, reserved_qty, is_active)
  VALUES (v_rest, v_prod_a, 'ABY-M-BLK', '56', 'أسود', 300.000, 0, 0, true) RETURNING id INTO v_var_a;
  INSERT INTO public.product_variants (restaurant_id, product_id, sku, size, color, price, stock_qty, reserved_qty, is_active)
  VALUES (v_rest, v_prod_b, 'SHL-ONE-BLK', 'ONE', 'أسود', 50.000, 0, 0, true) RETURNING id INTO v_var_b;
  INSERT INTO public.product_variants (restaurant_id, product_id, sku, size, color, price, stock_qty, reserved_qty, is_active)
  VALUES (v_rest, v_prod_c, 'BAG-ONE-GLD', 'ONE', 'ذهبي', 150.000, 0, 0, true) RETURNING id INTO v_var_c;

  INSERT INTO public.suppliers (restaurant_id, code, name, phone)
  VALUES (v_rest, 'SUP-V82P2', 'مورد طرابلس', '0919999999') RETURNING id INTO v_sup;

  PERFORM public.post_purchase_invoice(
    v_rest, v_sup, CURRENT_DATE, 'cash',
    jsonb_build_array(
      jsonb_build_object('variant_id', v_var_a, 'qty', 30, 'unit_cost', 120.000),
      jsonb_build_object('variant_id', v_var_b, 'qty', 30, 'unit_cost', 20.000),
      jsonb_build_object('variant_id', v_var_c, 'qty', 30, 'unit_cost', 60.000)
    ),
    0, 0, 0, 'INV-V82P2-01', CURRENT_DATE, 'Initial Stock', 'pur-v82p2-init', 'LYD', 1,
    NULL, NULL, NULL, 0
  );

  -- [4/7] RBAC Lockdown: Cashier MUST be blocked from RFM, Meta Audience, Market Basket & Policy Upsert
  PERFORM set_config('request.jwt.claim.sub', v_cashier::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);

  v_blocked := false;
  BEGIN
    PERFORM public.get_customer_rfm_segments(v_rest, 365, 50);
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%FORBIDDEN%' THEN v_blocked := true; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: Cashier was allowed to call get_customer_rfm_segments!'; END IF;

  v_blocked := false;
  BEGIN
    PERFORM public.export_rfm_meta_audience_csv(v_rest, 'all', 365);
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%FORBIDDEN%' THEN v_blocked := true; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: Cashier was allowed to call export_rfm_meta_audience_csv!'; END IF;

  v_blocked := false;
  BEGIN
    PERFORM public.get_market_basket_pairs(v_rest, 180, 1, 10);
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%FORBIDDEN%' THEN v_blocked := true; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: Cashier was allowed to call get_market_basket_pairs!'; END IF;

  v_blocked := false;
  BEGIN
    PERFORM public.upsert_store_policies_and_seo(v_rest, 'hacked');
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%FORBIDDEN%' THEN v_blocked := true; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: Cashier was allowed to call upsert_store_policies_and_seo!'; END IF;

  -- Switch back to owner
  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);

  -- [5/7] Seed 6 Libyan customers across 9 delivered & posted orders for RFM + Market Basket + AR/Wallet
  -- Customer 1 (Champion: 0911111111): 3 recent high-value orders (A+B twice, A+C once)
  FOR i IN 1..2 LOOP
    v_res := public.create_odoo_store_order(
      v_rest, 'أمل طرابلس', '0911111111', '0911111111', 'طرابلس - حي الأندلس',
      NULL, NULL, 15.000, 0.000, 'طلب 1',
      jsonb_build_array(
        jsonb_build_object('product_id', v_prod_a, 'variant_id', v_var_a, 'qty', 1),
        jsonb_build_object('product_id', v_prod_b, 'variant_id', v_var_b, 'qty', 1)
      ),
      v_zone, NULL, 'ord-c1-ab-' || i
    );
    v_ord_id := (v_res->>'order_id')::UUID;
    PERFORM public.set_order_status(v_ord_id, 'delivered');
    PERFORM public.post_order_sale_accounting(v_ord_id, NULL, 'cash');
  END LOOP;

  v_res := public.create_odoo_store_order(
    v_rest, 'أمل طرابلس', '0911111111', '0911111111', 'طرابلس - حي الأندلس',
    NULL, NULL, 15.000, 0.000, 'طلب 3',
    jsonb_build_array(
      jsonb_build_object('product_id', v_prod_a, 'variant_id', v_var_a, 'qty', 1),
      jsonb_build_object('product_id', v_prod_c, 'variant_id', v_var_c, 'qty', 1)
    ),
    v_zone, NULL, 'ord-c1-ac-3'
  );
  v_ord_id := (v_res->>'order_id')::UUID;
  PERFORM public.set_order_status(v_ord_id, 'delivered');
  PERFORM public.post_order_sale_accounting(v_ord_id, NULL, 'cash');

  -- Customer 2 (Loyal: 0922222222): 2 orders (A+B)
  FOR i IN 1..2 LOOP
    v_res := public.create_odoo_store_order(
      v_rest, 'سارة بنغازي', '0922222222', '0922222222', 'بنغازي',
      NULL, NULL, 15.000, 0.000, 'طلب 2',
      jsonb_build_array(
        jsonb_build_object('product_id', v_prod_a, 'variant_id', v_var_a, 'qty', 1),
        jsonb_build_object('product_id', v_prod_b, 'variant_id', v_var_b, 'qty', 1)
      ),
      v_zone, NULL, 'ord-c2-ab-' || i
    );
    v_ord_id := (v_res->>'order_id')::UUID;
    PERFORM public.set_order_status(v_ord_id, 'delivered');
    PERFORM public.post_order_sale_accounting(v_ord_id, NULL, 'cash');
  END LOOP;

  -- Customers 3, 4, 5, 6 (single orders to ensure >= 5 customers for NTILE(5) window scoring)
  v_res := public.create_odoo_store_order(v_rest, 'نور مصراتة', '0943333333', '0943333333', 'مصراتة',
    NULL, NULL, 15.000, 0.000, 'طلب 3',
    jsonb_build_array(jsonb_build_object('product_id', v_prod_b, 'variant_id', v_var_b, 'qty', 1)), v_zone, NULL, 'ord-c3');
  v_ord_id := (v_res->>'order_id')::UUID;
  PERFORM public.set_order_status(v_ord_id, 'delivered');
  PERFORM public.post_order_sale_accounting(v_ord_id, NULL, 'cash');

  v_res := public.create_odoo_store_order(v_rest, 'هند الزاوية', '0914444444', '0914444444', 'الزاوية',
    NULL, NULL, 15.000, 0.000, 'طلب 4',
    jsonb_build_array(jsonb_build_object('product_id', v_prod_c, 'variant_id', v_var_c, 'qty', 1)), v_zone, NULL, 'ord-c4');
  v_ord_id := (v_res->>'order_id')::UUID;
  PERFORM public.set_order_status(v_ord_id, 'delivered');
  PERFORM public.post_order_sale_accounting(v_ord_id, NULL, 'cash');

  v_res := public.create_odoo_store_order(v_rest, 'مريم سبها', '0925555555', '0925555555', 'سبها',
    NULL, NULL, 15.000, 0.000, 'طلب 5',
    jsonb_build_array(jsonb_build_object('product_id', v_prod_a, 'variant_id', v_var_a, 'qty', 1)), v_zone, NULL, 'ord-c5');
  v_ord_id := (v_res->>'order_id')::UUID;
  PERFORM public.set_order_status(v_ord_id, 'delivered');
  PERFORM public.post_order_sale_accounting(v_ord_id, NULL, 'cash');

  v_res := public.create_odoo_store_order(v_rest, 'دعاء زليتن', '0946666666', '0946666666', 'زليتن',
    NULL, NULL, 15.000, 0.000, 'طلب 6',
    jsonb_build_array(jsonb_build_object('product_id', v_prod_b, 'variant_id', v_var_b, 'qty', 1)), v_zone, NULL, 'ord-c6');
  v_ord_id := (v_res->>'order_id')::UUID;
  PERFORM public.set_order_status(v_ord_id, 'delivered');
  PERFORM public.post_order_sale_accounting(v_ord_id, NULL, 'cash');

  -- Test RFM RPC
  v_rfm := public.get_customer_rfm_segments(v_rest, 365, 50);
  IF NOT COALESCE((v_rfm->>'ok')::boolean, false) THEN
    RAISE EXCEPTION 'FAIL: get_customer_rfm_segments returned ok=false: %', v_rfm;
  END IF;
  IF COALESCE((v_rfm->>'total_customers')::int, 0) <> 6 THEN
    RAISE EXCEPTION 'FAIL: Expected 6 RFM customers, got %', v_rfm->>'total_customers';
  END IF;

  SELECT elem INTO v_champ
  FROM jsonb_array_elements(v_rfm->'customers') elem
  WHERE elem->>'phone' = '0911111111';

  IF v_champ IS NULL THEN RAISE EXCEPTION 'FAIL: Customer 0911111111 missing from RFM'; END IF;
  IF (v_champ->>'frequency')::int <> 3 THEN
    RAISE EXCEPTION 'FAIL: Expected frequency=3 for 0911111111, got %', v_champ->>'frequency';
  END IF;
  IF (v_champ->>'phone_sha256') <> v_expected_sha THEN
    RAISE EXCEPTION 'FAIL: SHA-256 mismatch! Expected %, got %', v_expected_sha, v_champ->>'phone_sha256';
  END IF;
  IF (v_champ->>'segment') NOT IN ('champions', 'loyal') THEN
    RAISE EXCEPTION 'FAIL: Expected top customer to be champions/loyal, got %', v_champ->>'segment';
  END IF;
  IF v_rfm::text ~* 'cost_price|moving_avg_cost' THEN
    RAISE EXCEPTION 'FAIL: Cost field leaked in RFM payload!';
  END IF;

  -- Test Meta Custom Audience Export
  v_aud := public.export_rfm_meta_audience_csv(v_rest, 'all', 365);
  IF COALESCE((v_aud->>'count')::int, 0) <> 6 THEN
    RAISE EXCEPTION 'FAIL: Expected 6 hashed audience rows, got %', v_aud->>'count';
  END IF;
  IF v_aud::text LIKE '%0911111111%' THEN
    RAISE EXCEPTION 'FAIL: Raw phone number leaked in hashed Meta Audience export!';
  END IF;

  -- [6/7] Test Market Basket Analysis (Product A + Product B co-occurred 4 times across 9 orders)
  v_basket := public.get_market_basket_pairs(v_rest, 180, 2, 10);
  IF NOT COALESCE((v_basket->>'ok')::boolean, false) THEN
    RAISE EXCEPTION 'FAIL: get_market_basket_pairs returned ok=false';
  END IF;
  IF COALESCE((v_basket->>'total_orders')::int, 0) <> 9 THEN
    RAISE EXCEPTION 'FAIL: Expected 9 total orders in Market Basket, got %', v_basket->>'total_orders';
  END IF;
  IF jsonb_array_length(v_basket->'pairs') < 1 THEN
    RAISE EXCEPTION 'FAIL: Expected at least 1 Market Basket pair with co_occurrences >= 2';
  END IF;
  v_pair := v_basket->'pairs'->0;
  IF (v_pair->>'co_occurrences')::int <> 4 THEN
    RAISE EXCEPTION 'FAIL: Expected top pair co_occurrences=4 (A+B), got %', v_pair->>'co_occurrences';
  END IF;
  IF ROUND((v_pair->>'suggested_bundle_price_lyd')::numeric, 3) <> 315.000 THEN
    RAISE EXCEPTION 'FAIL: Expected suggested_bundle_price_lyd=315.000 (90%% of 350), got %', v_pair->>'suggested_bundle_price_lyd';
  END IF;
  IF v_basket::text ~* 'cost_price|moving_avg_cost' THEN
    RAISE EXCEPTION 'FAIL: Cost field leaked in Market Basket payload!';
  END IF;

  -- [7/7] Test Store Policies, Public SEO/GEO & /llms.txt Payload (as anon) + 12/12 Exact 0.000 Recon
  PERFORM public.upsert_store_policies_and_seo(
    v_rest,
    'بوتيك أوربت — أناقة ليبيا',
    'أرقى العبايات والأزياء النسائية في طرابلس وليبيا',
    'طرابلس',
    'https://orbit-women.pages.dev',
    '0910000001',
    'توصيل خلال 24 ساعة داخل طرابلس',
    'استبدال خلال 48 ساعة مجاناً',
    'بياناتكِ محمية ولا تُشارك',
    'الدفع عند الاستلام نقداً',
    'متجر نسائي ليبي متخصص',
    true,
    true
  );

  -- Switch to anon and verify public read-only SEO/GEO RPCs have ZERO cost leak
  PERFORM set_config('request.jwt.claim.sub', '', true);
  PERFORM set_config('request.jwt.claim.role', 'anon', true);

  v_pol := public.get_public_store_seo_and_policies(v_rest);
  IF NOT COALESCE((v_pol->>'ok')::boolean, false) OR (v_pol->>'store_city') <> 'طرابلس' THEN
    RAISE EXCEPTION 'FAIL: get_public_store_seo_and_policies failed for anon: %', v_pol;
  END IF;
  IF v_pol::text ~* 'cost_price|moving_avg_cost' THEN
    RAISE EXCEPTION 'FAIL: Cost field leaked in get_public_store_seo_and_policies!';
  END IF;

  v_llms := public.get_llms_txt_payload(v_rest, 'https://orbit-women.pages.dev');
  IF NOT COALESCE((v_llms->>'ok')::boolean, false) OR jsonb_array_length(v_llms->'products') <> 3 THEN
    RAISE EXCEPTION 'FAIL: get_llms_txt_payload failed for anon: %', v_llms;
  END IF;
  IF v_llms::text ~* 'cost_price|moving_avg_cost' THEN
    RAISE EXCEPTION 'FAIL: Cost field leaked in get_llms_txt_payload!';
  END IF;

  -- Switch back to owner and run 12/12 exact 0.000 accounting reconciliation
  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);

  v_recon := public.run_exact_reconciliation_audit(v_rest, CURRENT_DATE);
  IF NOT COALESCE((v_recon->>'passed')::boolean, false) THEN
    RAISE EXCEPTION 'FAIL: Accounting 0.000 reconciliation broken! Details: %', v_recon;
  END IF;

  RAISE NOTICE 'PASS [4/7..7/7]: RBAC locked, RFM 6/6 NTILE(5) + SHA-256 verified, Market Basket (co=4, bundle=315.000 LYD), SEO/GEO + llms.txt 0 cost leak, 12/12 exact 0.000 reconciliation PASS!';
END;
$$;
SQL

echo "=== ALL 7/7 v8.2-P2 VERIFICATION GATES PASSED (100%) ==="
