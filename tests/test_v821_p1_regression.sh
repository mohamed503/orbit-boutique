#!/usr/bin/env bash
# ============================================================================
# Orbit Boutique Women — v8.2.1-P1 Red-Team Remediation Regression Suite
# Proves real fixes for:
#   RT-05: post_treasury_transfer cashier RBAC (blocks MAIN_CASH drain & closed-shift sweep)
#   RT-06: meta-capi-dispatch CORS allowlist, Bearer header (no URL token), AbortController timeouts, audit log failure surfacing
#   RT-07: ai-copilot generateText AbortSignal timeouts (chat + testProviderConnection) & 10MB native_audio cap
# ============================================================================
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

PG_BIN="${PG_BIN:-/usr/lib/postgresql/15/bin}"
PGDATA="/tmp/pgdata_orbit_v821_p1_$$"
PGPORT=$((54900 + RANDOM % 900))
cleanup() {
  if [ -d "$PGDATA" ]; then
    "$PG_BIN/pg_ctl" -D "$PGDATA" -m immediate stop >/dev/null 2>&1 || true
    rm -rf "$PGDATA"
  fi
}
trap cleanup EXIT

echo "=== [1/3] Node.js Real Execution Proofs (RT-06 & RT-07) ==="
node --input-type=module << 'NODE_EOF'
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";

// Reuse proven TS stripper from test_v78_p3_write_proposals.mjs
const v78 = fs.readFileSync("tests/test_v78_p3_write_proposals.mjs", "utf8");
const sIdx = v78.indexOf("function removeBlockDecls(");
const eIdx = v78.indexOf("// ============================================================================\n// In-Memory Mock Supabase Harness");
const helperSrc = v78.slice(sIdx, eIdx) + "\nexport { stripTypeScriptToJs };";

const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "orbit-v821-p1-"));
const helperPath = path.join(tmpDir, "stripper.mjs");
fs.writeFileSync(helperPath, helperSrc, "utf8");
const { stripTypeScriptToJs } = await import(pathToFileURL(helperPath).href);

function stripFull(raw) {
  let code = stripTypeScriptToJs(raw);
  code = code.replace(/\(globalThis\s+as\s+\{[\s\S]*?\}\)/g, "globalThis");
  // `x as readonly string[]` (meta-capi-dispatch ALLOWED_FUNNEL_EVENTS check)
  code = code.replace(/\s+as\s+readonly\s+[A-Za-z0-9_]+\[\]/g, "");
  code = code.replace(/\s+as\s+(?:string|number|boolean|Error|unknown|Response|Request)\b/g, "");
  code = code.replace(/\b(const|let|var)\s+([A-Za-z0-9_]+)\s*:\s*\([^)]*\)\s*=>\s*[A-Za-z0-9_<>|\s]+(?==)/g, "$1 $2 ");
  code = code.replace(/\b(const|let|var)\s+([A-Za-z0-9_]+)\s*:\s*(?:"[^"]*"|'[^']*'|[A-Za-z0-9_<>|\s\[\]])+(?=\s*[=;])/g, "$1 $2");
  code = code.replace(/\(([A-Za-z0-9_]+)\s*:\s*[A-Za-z0-9_<>|\s]+\)\s*=>/g, "($1) =>");
  return code;
}

async function loadTs(relPath, extra = []) {
  for (const f of [...extra, relPath]) {
    const raw = fs.readFileSync(path.resolve(f), "utf8");
    const outPath = path.join(tmpDir, path.basename(f).replace(/\.ts$/, ".mjs"));
    fs.writeFileSync(outPath, stripFull(raw), "utf8");
  }
  return import(pathToFileURL(path.join(tmpDir, path.basename(relPath).replace(/\.ts$/, ".mjs"))).href);
}

// --- RT-06: meta-capi-dispatch ---
const capiMod = await loadTs("supabase/functions/meta-capi-dispatch/index.ts");

// 6a. CORS allowlist & no arbitrary origin reflection
const evilReq = new Request("https://edge.test/meta-capi-dispatch", {
  method: "OPTIONS",
  headers: { Origin: "https://evil.example" },
});
const corsWithAllow = capiMod.buildCorsHeaders(evilReq, "https://orbit.ly, https://admin.orbit.ly");
assert.equal(corsWithAllow["Access-Control-Allow-Origin"], "https://orbit.ly", "RT-06 FAIL: Reflected untrusted Origin!");
assert.equal(corsWithAllow["Vary"], "Origin");

const corsNoEnv = capiMod.buildCorsHeaders(evilReq, "");
assert.equal(corsNoEnv["Access-Control-Allow-Origin"], undefined, "RT-06 FAIL: Reflected untrusted Origin when ALLOWED_ORIGINS empty!");

const goodReq = new Request("https://edge.test/meta-capi-dispatch", {
  method: "OPTIONS",
  headers: { Origin: "https://admin.orbit.ly" },
});
const corsGood = capiMod.buildCorsHeaders(goodReq, "https://orbit.ly, https://admin.orbit.ly");
assert.equal(corsGood["Access-Control-Allow-Origin"], "https://admin.orbit.ly");

// 6b. Graph API Bearer header (no ?access_token= in URL) + audit log failure surfacing
const STORE_ID = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa";
const envMap = {
  SUPABASE_URL: "https://sb.test",
  SUPABASE_SERVICE_ROLE_KEY: "srv-key",
  SUPABASE_ANON_KEY: "anon-key",
  ALLOWED_ORIGINS: "https://orbit.ly",
};

let seenGraphUrl = "";
let seenGraphAuth = "";
const resNormal = await capiMod.handleRequest(
  new Request("https://edge.test/meta-capi-dispatch", {
    method: "POST",
    headers: {
      Origin: "https://orbit.ly",
      Authorization: "Bearer jwt-owner",
      "Content-Type": "application/json",
    },
    body: JSON.stringify({ restaurant_id: STORE_ID, order_id: "ord-1" }),
  }),
  {
    envGet: (k) => envMap[k],
    fetchImpl: async (url, init) => {
      const u = String(url);
      assert.ok(init?.signal instanceof AbortSignal, `RT-06 FAIL: Missing AbortSignal on fetch to ${u}`);
      if (u.endsWith("/rpc/resolve_my_restaurant_role")) {
        return new Response(JSON.stringify({ ok: true, restaurant_id: STORE_ID, is_owner: true }), { status: 200 });
      }
      if (u.endsWith("/rpc/get_meta_capi_order_payload")) {
        return new Response(JSON.stringify({
          ok: true, event_id: "purchase_ord1", event_time: 1765300000,
          order_status: "confirmed", value: 150.0, currency: "LYD",
          ph_sha256: "a".repeat(64), content_ids: ["var-1"],
        }), { status: 200 });
      }
      if (u.includes("/rest/v1/restaurant_marketing_secrets")) {
        return new Response(JSON.stringify([{
          meta_pixel_id: "1234567890", meta_capi_token: "EAAB_SECRET_TOKEN",
          capi_enabled: true, default_store_url: "https://orbit.ly",
        }]), { status: 200 });
      }
      if (u.startsWith("https://graph.facebook.com/")) {
        seenGraphUrl = u;
        seenGraphAuth = (init?.headers)?.Authorization || "";
        return new Response(JSON.stringify({ events_received: 1 }), { status: 200 });
      }
      if (u.endsWith("/rpc/record_meta_capi_dispatch")) {
        // Simulate audit log failure (500)
        return new Response(JSON.stringify({ error: "db_error" }), { status: 500 });
      }
      return new Response("Not Found", { status: 404 });
    },
  }
);
const normalBody = await resNormal.json();
assert.equal(resNormal.status, 200);
assert.ok(!seenGraphUrl.includes("access_token"), `RT-06 FAIL: access_token leaked in URL: ${seenGraphUrl}`);
assert.equal(seenGraphAuth, "Bearer EAAB_SECRET_TOKEN", "RT-06 FAIL: Missing Authorization Bearer header on Graph API call");
assert.equal(normalBody.audit_log_recorded, false, "RT-06 FAIL: Failed record_meta_capi_dispatch was silently swallowed!");
assert.equal(normalBody.audit_log_status, 500);

// 6c. Hanging Supabase fetch aborts via AbortController -> 504 UPSTREAM_TIMEOUT
const resTimeout = await capiMod.handleRequest(
  new Request("https://edge.test/meta-capi-dispatch", {
    method: "POST",
    headers: { Authorization: "Bearer jwt-owner", "Content-Type": "application/json" },
    body: JSON.stringify({ restaurant_id: STORE_ID, order_id: "ord-1" }),
  }),
  {
    envGet: (k) => envMap[k],
    timeoutMs: 60,
    fetchImpl: (_url, init) => new Promise((_resolve, reject) => {
      init?.signal?.addEventListener("abort", () => {
        const err = new Error("Aborted");
        err.name = "AbortError";
        reject(err);
      });
    }),
  }
);
assert.equal(resTimeout.status, 504, `RT-06 FAIL: Expected 504 on hanging fetch, got ${resTimeout.status}`);
console.log("  PASS [RT-06]: CORS allowlist, Graph Bearer header, AbortController timeouts (504), and audit-log failure surfacing verified.");

// --- RT-07: ai-copilot/providers.ts & ai-copilot/index.ts ---
const provMod = await loadTs("supabase/functions/ai-copilot/providers.ts", ["supabase/functions/ai-copilot/vault.ts"]);
let seenSignal = null;
const connRes = await provMod.testProviderConnection(
  { provider: "gemini", model: "gemini-2.5-flash", apiKey: "AIzaSyTestKey123456" },
  {
    createGoogleGenerativeAI: () => () => ({ mockModel: true }),
    generateText: async (opts) => {
      seenSignal = opts.abortSignal;
      return { text: "OK" };
    },
  }
);
assert.equal(connRes.ok, true);
assert.ok(seenSignal instanceof AbortSignal, "RT-07 FAIL: testProviderConnection did not pass abortSignal to generateText!");

// Verify ai-copilot/index.ts source has 10MB audio cap BEFORE native_audio & abortSignal on generateText
const aiIdxSrc = fs.readFileSync("supabase/functions/ai-copilot/index.ts", "utf8");
const capPos = aiIdxSrc.indexOf("AUDIO_PAYLOAD_TOO_LARGE");
const nativePos = aiIdxSrc.indexOf("passNativeAudioToGemini = true");
assert.ok(capPos > 0 && capPos < nativePos, "RT-07 FAIL: 10MB audio cap must run BEFORE native_audio branch!");
assert.ok(aiIdxSrc.includes("abortSignal: genController.signal"), "RT-07 FAIL: generateText missing abortSignal!");
assert.ok(aiIdxSrc.includes("AI_PROVIDER_TIMEOUT"), "RT-07 FAIL: Missing 504 AI_PROVIDER_TIMEOUT handler!");
console.log("  PASS [RT-07]: ai-copilot generateText AbortSignal timeout (chat + testProviderConnection) & 10MB native_audio cap verified.");

fs.rmSync(tmpDir, { recursive: true, force: true });
NODE_EOF

echo "=== [2/3] Booting PostgreSQL 15 & Applying Full SQL Chain (core + store + 001..050) + 050 Idempotency ==="
"$PG_BIN/initdb" -D "$PGDATA" -U postgres --auth=trust --encoding=UTF8 --locale=C.UTF-8 >/dev/null
"$PG_BIN/pg_ctl" -D "$PGDATA" -l "/tmp/pg_orbit_v821_p1_$$.log" -o "-p $PGPORT -k /tmp -c listen_addresses=''" start >/dev/null

PSQL="$PG_BIN/psql -h /tmp -p $PGPORT -U postgres -v ON_ERROR_STOP=1"
$PSQL -c "CREATE DATABASE orbit_v821_p1;" >/dev/null
$PSQL -d orbit_v821_p1 -q << 'SQL'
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
  $PSQL -d orbit_v821_p1 -q -f "$f" >/dev/null
done
# Idempotency re-run of 050
$PSQL -d orbit_v821_p1 -q -f supabase/migrations/050_v821_p1_treasury_transfer_rbac.sql >/dev/null
echo "  PASS [2/3]: Applied ${#SQL_LIST[@]} SQL scripts + 050 idempotency verified."

echo "=== [3/3] Live PG 15 Proof: RT-05 (post_treasury_transfer Cashier Scope Lockdown) ==="
$PSQL -d orbit_v821_p1 << 'SQL'
DO $$
DECLARE
  v_owner     UUID := '11111111-1111-4111-8111-111111111111';
  v_cashier   UUID := '22222222-2222-4222-8222-222222222222';
  v_rest      UUID;
  v_main_cash UUID;
  v_main_bank UUID;
  v_drawer    UUID;
  v_blocked   BOOLEAN;
  v_shift     JSONB;
  v_close     JSONB;
  v_trf       JSONB;
  v_recon     JSONB;
BEGIN
  INSERT INTO auth.users (id, email) VALUES (v_owner, 'owner@orbit.ly'), (v_cashier, 'cashier@orbit.ly');
  INSERT INTO public.restaurants (name, slug, owner_id, is_active)
  VALUES ('Orbit P1 Test', 'orbit-p1-test', v_owner, true)
  RETURNING id INTO v_rest;

  INSERT INTO public.restaurant_staff (restaurant_id, user_id, role, is_active)
  VALUES (v_rest, v_cashier, 'cashier', true);

  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);

  PERFORM public.seed_default_coa(v_rest);
  PERFORM public.seed_default_treasuries_and_payment_methods(v_rest);
  PERFORM public.post_opening_balances(v_rest, CURRENT_DATE, 5000.000, 0.000, '[]'::jsonb, 'OPEN-P1', 'افتتاحي P1');

  SELECT id INTO v_main_cash FROM public.treasuries WHERE restaurant_id = v_rest AND code = 'MAIN_CASH' LIMIT 1;
  SELECT id INTO v_main_bank FROM public.treasuries WHERE restaurant_id = v_rest AND code = 'MAIN_BANK' LIMIT 1;
  SELECT id INTO v_drawer    FROM public.treasuries WHERE restaurant_id = v_rest AND code = 'POS_DRAWER' LIMIT 1;

  -- Fund POS_DRAWER with 200.000 from MAIN_CASH (owner)
  PERFORM public.post_treasury_transfer(
    v_rest, v_main_cash, v_drawer, 200.000, CURRENT_DATE, 'internal_transfer', 'كاشير', 'F1', 'عهدة', 'TRF-P1-FLOAT'
  );

  -- Switch to CASHIER
  PERFORM set_config('request.jwt.claim.sub', v_cashier::text, true);

  -- 1. Attack: Cashier tries to drain MAIN_CASH -> MAIN_BANK using transfer_type='shift_sweep'
  v_blocked := false;
  BEGIN
    PERFORM public.post_treasury_transfer(
      v_rest, v_main_cash, v_main_bank, 1000.000, CURRENT_DATE, 'shift_sweep', 'مهاجم', 'ATK-1', 'اختراق', 'TRF-ATK-1'
    );
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%FORBIDDEN_TREASURY_SOURCE%' THEN
      v_blocked := true;
    ELSE
      RAISE EXCEPTION 'RT-05 FAIL: Unexpected error on MAIN_CASH attack: %', SQLERRM;
    END IF;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'RT-05 FAIL: Cashier was allowed to drain MAIN_CASH via shift_sweep!';
  END IF;

  -- 2. Attack: Cashier tries to sweep POS_DRAWER when NO shift is open
  v_blocked := false;
  BEGIN
    PERFORM public.post_treasury_transfer(
      v_rest, v_drawer, v_main_cash, 50.000, CURRENT_DATE, 'shift_sweep', 'كاشير', 'ATK-2', 'بدون وردية', 'TRF-ATK-2'
    );
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%NO_OPEN_SHIFT_FOR_SWEEP%' THEN
      v_blocked := true;
    ELSE
      RAISE EXCEPTION 'RT-05 FAIL: Unexpected error on closed-shift sweep: %', SQLERRM;
    END IF;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'RT-05 FAIL: Cashier was allowed to sweep POS_DRAWER without an open shift!';
  END IF;

  -- 3. Legitimate flow: Cashier opens shift & closes shift with 150.000 sweep -> MUST SUCCEED
  v_shift := public.open_cashier_shift(v_rest, 'كاشير 1', 200.000, v_drawer, 'وردية نظامية', 'SHF-P1-OPEN');
  v_close := public.close_cashier_shift(
    (v_shift->>'shift_id')::uuid, 200.000, 50.000, v_main_cash, CURRENT_DATE, 'المدير', 'إغلاق نظامي', 'SHF-P1-CLOSE'
  );
  IF NOT COALESCE((v_close->>'ok')::boolean, false) OR (v_close->>'sweep_amount')::numeric <> 150.000 THEN
    RAISE EXCEPTION 'RT-05 FAIL: Legitimate cashier shift close sweep failed: %', v_close;
  END IF;

  -- 4. Owner legitimate internal transfer MAIN_CASH -> MAIN_BANK MUST SUCCEED
  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);
  v_trf := public.post_treasury_transfer(
    v_rest, v_main_cash, v_main_bank, 300.000, CURRENT_DATE, 'internal_transfer', 'المالك', 'OWN-1', 'إيداع مصرفي', 'TRF-OWN-1'
  );
  IF NOT COALESCE((v_trf->>'ok')::boolean, false) THEN
    RAISE EXCEPTION 'RT-05 FAIL: Owner internal transfer failed: %', v_trf;
  END IF;

  -- 5. Exact 0.000 reconciliation
  v_recon := public.run_exact_reconciliation_audit(v_rest, CURRENT_DATE);
  IF NOT COALESCE((v_recon->>'passed')::boolean, false) THEN
    RAISE EXCEPTION 'RT-05 FAIL: Exact 0.000 reconciliation failed: %', v_recon;
  END IF;

  RAISE NOTICE 'ALL PG15 P1 PROOFS PASSED (RT-05 + 0.000 Recon)';
END
$$;
SQL

echo "=== PASS: v8.2.1-P1 Red-Team Regression Suite (100% PASS) ==="
