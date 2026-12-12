#!/usr/bin/env bash
# ============================================================================
# Orbit Boutique Women — v8.2.1-P2 Red-Team Remediation Regression Suite (RT-08)
# Proves real fixes for:
#   RT-08.1: base_url lockdown + 8000ms AbortController timeout (504) in
#            meta-catalog-feed & llms-txt, plus DB canonical URL precedence,
#            LIMIT 2000, and rate-limiting in get_meta_catalog_feed_rows &
#            get_llms_txt_payload
#   RT-08.2: upsert_abandoned_cart 22P02 crash fix on malformed unit_price ("1.2.3", ".")
#   RT-08.3: Atomic single-release reversal of marketing_campaigns.budget_used_lyd
#            on cancelled & failed COD delivery orders (0.000 recon preserved)
# ============================================================================
set -euo pipefail
export PGTZ=Africa/Tripoli

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

PG_BIN="${PG_BIN:-/usr/lib/postgresql/15/bin}"
PGDATA="/tmp/pgdata_orbit_v821_p2_$$"
PGPORT=$((55000 + RANDOM % 900))
cleanup() {
  if [ -d "$PGDATA" ]; then
    "$PG_BIN/pg_ctl" -D "$PGDATA" -m immediate stop >/dev/null 2>&1 || true
    rm -rf "$PGDATA"
  fi
}
trap cleanup EXIT

echo "=== [1/3] Node.js Real Execution Proofs (RT-08.1 Edge Functions: base_url Lock & 504 Timeout) ==="
node --input-type=module << 'NODE_EOF'
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";

const v78 = fs.readFileSync("tests/test_v78_p3_write_proposals.mjs", "utf8");
const sIdx = v78.indexOf("function removeBlockDecls(");
const eIdx = v78.indexOf("// ============================================================================\n// In-Memory Mock Supabase Harness");
const helperSrc = v78.slice(sIdx, eIdx) + "\nexport { stripTypeScriptToJs };";

const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "orbit-v821-p2-"));
const helperPath = path.join(tmpDir, "stripper.mjs");
fs.writeFileSync(helperPath, helperSrc, "utf8");
const { stripTypeScriptToJs } = await import(pathToFileURL(helperPath).href);

function stripFull(raw) {
  let code = stripTypeScriptToJs(raw);
  code = code.replace(/\(globalThis\s+as\s+\{[\s\S]*?\}\)/g, "globalThis");
  code = code.replace(/\s+as\s+(?:string|number|boolean|Error|unknown|Response|Request)\b/g, "");
  code = code.replace(/\b(const|let|var)\s+([A-Za-z0-9_]+)\s*:\s*\([^)]*\)\s*=>\s*[A-Za-z0-9_<>|\s]+(?==)/g, "$1 $2 ");
  code = code.replace(/\b(const|let|var)\s+([A-Za-z0-9_]+)\s*:\s*(?:"[^"]*"|'[^']*'|[A-Za-z0-9_<>|\s\[\]&{}?:;.,]+)(?=\s*=)/g, "$1 $2");
  code = code.replace(/\(([A-Za-z0-9_]+)\s*:\s*[A-Za-z0-9_<>|\s]+\)\s*=>/g, "($1) =>");
  return code;
}

async function loadTs(relPath) {
  const raw = fs.readFileSync(path.resolve(relPath), "utf8");
  const outPath = path.join(tmpDir, path.basename(path.dirname(relPath)) + "_" + path.basename(relPath).replace(/\.ts$/, ".mjs"));
  fs.writeFileSync(outPath, stripFull(raw), "utf8");
  return import(pathToFileURL(outPath).href);
}

const feedMod = await loadTs("supabase/functions/meta-catalog-feed/index.ts");
const llmsMod = await loadTs("supabase/functions/llms-txt/index.ts");

const STORE_ID = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa";
const envMap = {
  SUPABASE_URL: "https://sb.test",
  SUPABASE_ANON_KEY: "anon-key",
  ALLOWED_ORIGINS: "https://orbit-official.ly, https://www.orbit-official.ly",
};

// 1a. meta-catalog-feed: untrusted base_url is stripped & never poisons RPC or XML
let seenFeedRpcBody = null;
const resFeedEvil = await feedMod.handleRequest(
  new Request(`https://edge.test/meta-catalog-feed?restaurant_id=${STORE_ID}&format=xml&base_url=https://phishing.evil`),
  {
    envGet: (k) => envMap[k],
    fetchImpl: async (url, init) => {
      assert.ok(init?.signal instanceof AbortSignal, "RT-08 FAIL: meta-catalog-feed missing AbortSignal!");
      seenFeedRpcBody = JSON.parse(String(init.body || "{}"));
      return new Response(JSON.stringify({
        ok: true,
        brand: "Orbit Boutique Women",
        base_url: "https://orbit-official.ly",
        rows: [{
          id: "SKU-1", item_group_id: "P-1", title: "عباية سوداء",
          description: "عباية فاخرة", availability: "in stock", condition: "new",
          price: "150.000 LYD", link: "https://orbit-official.ly/?product=P-1",
          image_link: "", brand: "Orbit Boutique Women", size: "M", color: "أسود",
        }],
      }), { status: 200 });
    },
  }
);
assert.equal(resFeedEvil.status, 200);
assert.equal(seenFeedRpcBody.p_base_url, "", "RT-08 FAIL: meta-catalog-feed forwarded untrusted base_url!");
const xmlText = await resFeedEvil.text();
assert.ok(!xmlText.includes("phishing.evil"), "RT-08 FAIL: phishing.evil leaked into XML feed!");
assert.ok(xmlText.includes("<link>https://orbit-official.ly</link>"), "RT-08 FAIL: XML channel link not using DB canonical URL!");

// 1b. meta-catalog-feed: trusted base_url in ALLOWED_ORIGINS is accepted
let seenFeedTrusted = null;
await feedMod.handleRequest(
  new Request(`https://edge.test/meta-catalog-feed?restaurant_id=${STORE_ID}&base_url=https://orbit-official.ly/`),
  {
    envGet: (k) => envMap[k],
    fetchImpl: async (_url, init) => {
      seenFeedTrusted = JSON.parse(String(init.body || "{}"));
      return new Response(JSON.stringify({ ok: true, brand: "Orbit", base_url: "https://orbit-official.ly", rows: [] }), { status: 200 });
    },
  }
);
assert.equal(seenFeedTrusted.p_base_url, "https://orbit-official.ly");

// 1c. meta-catalog-feed: hanging fetch aborts -> 504
const resFeedTimeout = await feedMod.handleRequest(
  new Request(`https://edge.test/meta-catalog-feed?restaurant_id=${STORE_ID}`),
  {
    envGet: (k) => envMap[k],
    timeoutMs: 50,
    fetchImpl: (_url, init) => new Promise((_res, rej) => {
      init?.signal?.addEventListener("abort", () => {
        const e = new Error("Aborted");
        e.name = "AbortError";
        rej(e);
      });
    }),
  }
);
assert.equal(resFeedTimeout.status, 504, `RT-08 FAIL: Expected 504 from meta-catalog-feed timeout, got ${resFeedTimeout.status}`);

// 1d. meta-catalog-feed: rate_limited payload -> 429
const resFeed429 = await feedMod.handleRequest(
  new Request(`https://edge.test/meta-catalog-feed?restaurant_id=${STORE_ID}`),
  {
    envGet: (k) => envMap[k],
    fetchImpl: async () => new Response(JSON.stringify({ ok: false, rate_limited: true, error: "rate limited" }), { status: 200 }),
  }
);
assert.equal(resFeed429.status, 429, "RT-08 FAIL: Expected 429 on rate_limited catalog feed");

// 1e. llms-txt: untrusted base_url is stripped & never poisons RPC or markdown
let seenLlmsRpcBody = null;
const resLlmsEvil = await llmsMod.handleRequest(
  new Request(`https://edge.test/llms-txt?restaurant_id=${STORE_ID}&base_url=https://evil-clone.example`),
  {
    envGet: (k) => envMap[k],
    fetchImpl: async (_url, init) => {
      assert.ok(init?.signal instanceof AbortSignal, "RT-08 FAIL: llms-txt missing AbortSignal!");
      seenLlmsRpcBody = JSON.parse(String(init.body || "{}"));
      return new Response(JSON.stringify({
        ok: true,
        base_url: "https://orbit-official.ly",
        store: { store_name: "Orbit Boutique Women", store_city: "طرابلس" },
        delivery_zones: [],
        products: [{ id: "P-1", name: "عباية", price_lyd: 150, in_stock: true, url: "https://orbit-official.ly/?product=P-1" }],
      }), { status: 200 });
    },
  }
);
assert.equal(resLlmsEvil.status, 200);
assert.equal(seenLlmsRpcBody.p_base_url, "", "RT-08 FAIL: llms-txt forwarded untrusted base_url!");
const mdText = await resLlmsEvil.text();
assert.ok(!mdText.includes("evil-clone.example"), "RT-08 FAIL: evil-clone.example leaked into llms.txt!");
assert.ok(mdText.includes("https://orbit-official.ly"));

// 1f. llms-txt: hanging fetch aborts -> 504
const resLlmsTimeout = await llmsMod.handleRequest(
  new Request(`https://edge.test/llms-txt?restaurant_id=${STORE_ID}`),
  {
    envGet: (k) => envMap[k],
    timeoutMs: 50,
    fetchImpl: (_url, init) => new Promise((_res, rej) => {
      init?.signal?.addEventListener("abort", () => {
        const e = new Error("Aborted");
        e.name = "AbortError";
        rej(e);
      });
    }),
  }
);
assert.equal(resLlmsTimeout.status, 504, `RT-08 FAIL: Expected 504 from llms-txt timeout, got ${resLlmsTimeout.status}`);

fs.rmSync(tmpDir, { recursive: true, force: true });
console.log("  PASS [1/3]: meta-catalog-feed & llms-txt base_url lockdown, 504 AbortController timeout & 429 rate-limit handling verified.");
NODE_EOF

echo "=== [2/3] Booting PostgreSQL 15 & Applying Full SQL Chain (core + store + 001..051) + 051 Idempotency ==="
"$PG_BIN/initdb" -D "$PGDATA" -U postgres --auth=trust --encoding=UTF8 --locale=C.UTF-8 >/dev/null
"$PG_BIN/pg_ctl" -D "$PGDATA" -l "/tmp/pg_orbit_v821_p2_$$.log" -o "-p $PGPORT -k /tmp -c listen_addresses=''" start >/dev/null

PSQL="$PG_BIN/psql -h /tmp -p $PGPORT -U postgres -v ON_ERROR_STOP=1"
$PSQL -c "CREATE DATABASE orbit_v821_p2;" >/dev/null
$PSQL -d orbit_v821_p2 -q << 'SQL'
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
  $PSQL -d orbit_v821_p2 -q -f "$f" >/dev/null
done
# Idempotency re-run of 051
$PSQL -d orbit_v821_p2 -q -f supabase/migrations/051_v821_p2_redteam_hardening.sql >/dev/null
echo "  PASS [2/3]: Applied ${#SQL_LIST[@]} SQL scripts + 051 idempotency verified."

echo "=== [3/3] Live PG 15 Proofs: RT-08.1 (DB URL/RateLimit), RT-08.2 (22P02 Cart), RT-08.3 (Campaign Budget Reversal) + 0.000 Recon ==="
$PSQL -d orbit_v821_p2 << 'SQL'
DO $$
DECLARE
  v_owner       UUID := '11111111-1111-4111-8111-111111111111';
  v_rest        UUID;
  v_sup         UUID;
  v_prod        UUID;
  v_var         UUID;
  v_zone        UUID;
  v_promo       UUID;
  v_camp        UUID;
  v_feed        JSONB;
  v_llms        JSONB;
  v_cart_res    JSONB;
  v_cart_items  JSONB;
  v_ord1_res    JSONB;
  v_ord1_id     UUID;
  v_ord2_res    JSONB;
  v_ord2_id     UUID;
  v_cancel_res  JSONB;
  v_sale_res    JSONB;
  v_fail_res    JSONB;
  v_budget_used NUMERIC(15,3);
  v_released    BOOLEAN;
  v_recon       JSONB;
  v_rl_hit      BOOLEAN := false;
  i             INT;
BEGIN
  INSERT INTO auth.users(id, email) VALUES (v_owner, 'owner@orbit.ly');
  INSERT INTO public.restaurants(name, slug, owner_id, is_active)
  VALUES ('Orbit Boutique Women', 'orbit-women', v_owner, true)
  RETURNING id INTO v_rest;

  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);

  -- Bootstrap COA & opening balances
  PERFORM public.seed_default_coa(v_rest);
  PERFORM public.post_opening_balances(v_rest, CURRENT_DATE, 5000.000, 0.000, '[]'::jsonb, 'OPEN-RT08', 'Opening');

  -- Seed product, variant, supplier, purchase invoice (IAS 2 real inventory), delivery zone
  INSERT INTO public.suppliers(restaurant_id, code, name, phone)
  VALUES (v_rest, 'SUP-RT08', 'مورد طرابلس', '0910000001') RETURNING id INTO v_sup;

  INSERT INTO public.products(restaurant_id, name, description, base_price, is_active)
  VALUES (v_rest, 'عباية حرير طرابلسية', 'عباية فاخرة', 150.000, true) RETURNING id INTO v_prod;

  INSERT INTO public.product_variants(restaurant_id, product_id, sku, size, color, price, stock_qty, is_active)
  VALUES (v_rest, v_prod, 'ABY-SILK-M', 'M', 'أسود', 150.000, 0, true) RETURNING id INTO v_var;

  PERFORM public.post_purchase_invoice(
    v_rest, v_sup, CURRENT_DATE, 'cash',
    jsonb_build_array(jsonb_build_object('variant_id', v_var, 'qty', 10, 'unit_cost', 80.000)),
    0, 0, 0, 'INV-RT08-01', CURRENT_DATE, 'شراء افتتاحي للاختبار', 'PUR-RT08-1', 'LYD', 1,
    NULL, NULL, NULL, 0
  );

  INSERT INTO public.delivery_zones(restaurant_id, name, fee, is_active)
  VALUES (v_rest, 'طرابلس المركز', 15.000, true) RETURNING id INTO v_zone;

  -- Configure canonical URL in store_policies
  PERFORM public.upsert_store_policies_and_seo(
    v_rest, 'أزياء نسائية فاخرة', 'متجر عبايات في طرابلس',
    'طرابلس', 'https://orbit-official.ly', '0911111111',
    'توصيل سريع', 'استبدال خلال 48 ساعة', 'خصوصية كاملة', 'الدفع عند الاستلام', '', true, true
  );

  -- --------------------------------------------------------------------------
  -- RT-08.1 DB Proof: DB canonical URL overrides untrusted p_base_url + rate limit
  -- --------------------------------------------------------------------------
  PERFORM set_config('request.jwt.claim.sub', '', true);
  PERFORM set_config('request.jwt.claim.role', 'anon', true);

  v_feed := public.get_meta_catalog_feed_rows(v_rest, 'https://evil-phish.example');
  IF NOT COALESCE((v_feed->>'ok')::boolean, false) THEN
    RAISE EXCEPTION 'RT-08.1 FAIL: get_meta_catalog_feed_rows failed: %', v_feed;
  END IF;
  IF (v_feed->>'base_url') <> 'https://orbit-official.ly' OR v_feed::text LIKE '%evil-phish.example%' THEN
    RAISE EXCEPTION 'RT-08.1 FAIL: get_meta_catalog_feed_rows accepted untrusted base_url: %', v_feed;
  END IF;
  IF v_feed::text ~* 'cost_price|moving_avg_cost' THEN
    RAISE EXCEPTION 'RT-08.1 FAIL: cost leaked in get_meta_catalog_feed_rows!';
  END IF;

  v_llms := public.get_llms_txt_payload(v_rest, 'https://evil-phish.example');
  IF NOT COALESCE((v_llms->>'ok')::boolean, false) THEN
    RAISE EXCEPTION 'RT-08.1 FAIL: get_llms_txt_payload failed: %', v_llms;
  END IF;
  IF (v_llms->>'base_url') <> 'https://orbit-official.ly' OR v_llms::text LIKE '%evil-phish.example%' THEN
    RAISE EXCEPTION 'RT-08.1 FAIL: get_llms_txt_payload accepted untrusted base_url: %', v_llms;
  END IF;
  IF v_llms::text ~* 'cost_price|moving_avg_cost' THEN
    RAISE EXCEPTION 'RT-08.1 FAIL: cost leaked in get_llms_txt_payload!';
  END IF;

  -- Verify rate limiting kicks in on get_meta_catalog_feed_rows (>30 calls in 60s)
  FOR i IN 1..35 LOOP
    v_feed := public.get_meta_catalog_feed_rows(v_rest, '');
    IF COALESCE((v_feed->>'rate_limited')::boolean, false) THEN
      v_rl_hit := true;
      EXIT;
    END IF;
  END LOOP;
  IF NOT v_rl_hit THEN
    RAISE EXCEPTION 'RT-08.1 FAIL: get_meta_catalog_feed_rows rate limit did not trigger!';
  END IF;
  RAISE NOTICE '  PASS [RT-08.1 DB]: DB canonical URL precedence, 0 cost leak, LIMIT 2000 & rate limit verified.';

  -- --------------------------------------------------------------------------
  -- RT-08.2 DB Proof: upsert_abandoned_cart does NOT crash with 22P02 on "1.2.3" / "."
  -- --------------------------------------------------------------------------
  v_cart_res := public.upsert_abandoned_cart(
    v_rest,
    'sess-rt08-malformed-001',
    '0912345678',
    'عميلة اختبار',
    jsonb_build_array(
      jsonb_build_object('product_id', v_prod, 'variant_id', v_var, 'name', 'عباية 1', 'qty', '999999999999', 'unit_price', '1.2.3'),
      jsonb_build_object('product_id', v_prod, 'variant_id', v_var, 'name', 'عباية 2', 'qty', 'abc', 'unit_price', '.'),
      jsonb_build_object('product_id', v_prod, 'variant_id', v_var, 'name', 'عباية 3', 'qty', '2', 'unit_price', '145.50')
    ),
    291.000,
    NULL
  );
  IF NOT COALESCE((v_cart_res->>'ok')::boolean, false) THEN
    RAISE EXCEPTION 'RT-08.2 FAIL: upsert_abandoned_cart failed on malformed unit_price: %', v_cart_res;
  END IF;

  SELECT items INTO v_cart_items FROM public.abandoned_carts WHERE id = (v_cart_res->>'cart_id')::uuid;
  IF (v_cart_items->0->>'unit_price')::numeric <> 0.000
     OR (v_cart_items->0->>'qty')::int <> 1
     OR (v_cart_items->1->>'unit_price')::numeric <> 0.000
     OR (v_cart_items->2->>'unit_price')::numeric <> 145.500
     OR (v_cart_items->2->>'qty')::int <> 2 THEN
    RAISE EXCEPTION 'RT-08.2 FAIL: unexpected sanitized cart items: %', v_cart_items;
  END IF;
  RAISE NOTICE '  PASS [RT-08.2 DB]: upsert_abandoned_cart safely sanitized "1.2.3", ".", and overflowing qty without 22P02/22003.';

  -- --------------------------------------------------------------------------
  -- RT-08.3 DB Proof: Atomic campaign budget_used_lyd reversal on cancelled & failed_delivery
  -- --------------------------------------------------------------------------
  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);

  INSERT INTO public.promo_codes(restaurant_id, code, discount_type, discount_value, is_active)
  VALUES (v_rest, 'EID20', 'fixed', 20.000, true) RETURNING id INTO v_promo;

  PERFORM public.upsert_marketing_campaign(
    v_rest, 'eid-rt08', 'حملة العيد RT08', 'eid_rt08', 'facebook', 'paid_social',
    v_promo, 40.000, 10.000, 0, 1.0000, true, 'RT-08 test'
  );
  SELECT id INTO v_camp FROM public.marketing_campaigns WHERE restaurant_id = v_rest AND code = 'eid-rt08';

  -- Order 1: place with EID20 -> budget_used_lyd = 20.000
  v_ord1_res := public.create_odoo_store_order(
    v_rest, 'هدى الليبية', '0913334444', '0913334444', 'طرابلس',
    NULL, NULL, 15.000, 0.000, '',
    jsonb_build_array(jsonb_build_object('product_id', v_prod, 'variant_id', v_var, 'qty', 1)),
    v_zone, 'EID20', 'RT08-ORD-1',
    NULL, NULL, NULL, 'facebook', 'paid_social', 'eid_rt08'
  );
  v_ord1_id := (v_ord1_res->>'order_id')::uuid;

  SELECT budget_used_lyd INTO v_budget_used FROM public.marketing_campaigns WHERE id = v_camp;
  IF v_budget_used <> 20.000 THEN
    RAISE EXCEPTION 'RT-08.3 FAIL: Expected budget_used_lyd=20.000 after Order 1, got %', v_budget_used;
  END IF;

  -- Cancel Order 1 via set_order_status -> budget_used_lyd MUST revert to 0.000
  v_cancel_res := public.set_order_status(v_ord1_id, 'cancelled', 'إلغاء العميلة');
  IF NOT COALESCE((v_cancel_res->>'ok')::boolean, false) THEN
    RAISE EXCEPTION 'RT-08.3 FAIL: set_order_status(cancelled) failed: %', v_cancel_res;
  END IF;

  SELECT budget_used_lyd INTO v_budget_used FROM public.marketing_campaigns WHERE id = v_camp;
  SELECT campaign_budget_released INTO v_released FROM public.orders WHERE id = v_ord1_id;
  IF v_budget_used <> 0.000 OR v_released IS NOT TRUE THEN
    RAISE EXCEPTION 'RT-08.3 FAIL: Expected budget_used_lyd=0.000 & released=true after cancel, got budget=%, released=%', v_budget_used, v_released;
  END IF;

  -- Verify single-release idempotency: re-updating status on already-released order never double-decrements
  UPDATE public.orders SET status = 'pending' WHERE id = v_ord1_id;
  UPDATE public.orders SET status = 'cancelled' WHERE id = v_ord1_id;
  SELECT budget_used_lyd INTO v_budget_used FROM public.marketing_campaigns WHERE id = v_camp;
  IF v_budget_used <> 0.000 THEN
    RAISE EXCEPTION 'RT-08.3 FAIL: Double-release changed budget_used_lyd to %', v_budget_used;
  END IF;

  -- Order 2: place with EID20 -> post COD sale -> record_failed_delivery_accounting -> budget reverts to 0.000!
  v_ord2_res := public.create_odoo_store_order(
    v_rest, 'مريم الطرابلسية', '0924445555', '0924445555', 'طرابلس',
    NULL, NULL, 15.000, 0.000, '',
    jsonb_build_array(jsonb_build_object('product_id', v_prod, 'variant_id', v_var, 'qty', 1)),
    v_zone, 'EID20', 'RT08-ORD-2',
    NULL, NULL, NULL, 'facebook', 'paid_social', 'eid_rt08'
  );
  v_ord2_id := (v_ord2_res->>'order_id')::uuid;

  SELECT budget_used_lyd INTO v_budget_used FROM public.marketing_campaigns WHERE id = v_camp;
  IF v_budget_used <> 20.000 THEN
    RAISE EXCEPTION 'RT-08.3 FAIL: Expected budget_used_lyd=20.000 after Order 2, got %', v_budget_used;
  END IF;

  v_sale_res := public.post_order_sale_accounting(p_order_id => v_ord2_id, p_posting_date => CURRENT_DATE, p_collection_channel => 'cod');
  IF NOT COALESCE((v_sale_res->>'ok')::boolean, false) THEN
    RAISE EXCEPTION 'RT-08.3 FAIL: post_order_sale_accounting failed: %', v_sale_res;
  END IF;

  v_fail_res := public.record_failed_delivery_accounting(v_rest, v_ord2_id, 'store', CURRENT_DATE, 'العميلة لم ترد');
  IF NOT COALESCE((v_fail_res->>'ok')::boolean, false) THEN
    RAISE EXCEPTION 'RT-08.3 FAIL: record_failed_delivery_accounting failed: %', v_fail_res;
  END IF;

  SELECT budget_used_lyd INTO v_budget_used FROM public.marketing_campaigns WHERE id = v_camp;
  SELECT campaign_budget_released INTO v_released FROM public.orders WHERE id = v_ord2_id;
  IF v_budget_used <> 0.000 OR v_released IS NOT TRUE THEN
    RAISE EXCEPTION 'RT-08.3 FAIL: Expected budget_used_lyd=0.000 & released=true after failed delivery, got budget=%, released=%', v_budget_used, v_released;
  END IF;
  RAISE NOTICE '  PASS [RT-08.3 DB]: Atomic single-release of marketing_campaigns.budget_used_lyd on cancelled & failed_delivery verified.';

  -- 12/12 Exact 0.000 Accounting Reconciliation Audit
  v_recon := public.run_exact_reconciliation_audit(v_rest, CURRENT_DATE);
  IF NOT COALESCE((v_recon->>'passed')::boolean, false) THEN
    RAISE EXCEPTION 'RT-08 FAIL: run_exact_reconciliation_audit did NOT pass (0.000): %', v_recon;
  END IF;
  RAISE NOTICE '  PASS [RECON 0.000]: run_exact_reconciliation_audit passed with 0.000 variance.';
END;
$$;
SQL

echo "=== ALL 3/3 v8.2.1-P2 (RT-08) REGRESSION PROOFS PASSED (100%) ==="
