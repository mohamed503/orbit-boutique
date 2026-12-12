#!/usr/bin/env bash
# ============================================================================
# Orbit Boutique Women — v8.2.1-P0 Red-Team Remediation Regression Suite
# Proves real fixes for:
#   RT-01: run_ai_readonly_report kernel-level role isolation (ai_readonly_executor)
#   RT-02: ai-copilot/executor.ts atomic pre-execution claim (pending -> executing)
#   RT-03: meta-capi-dispatch/index.ts real resolve_my_restaurant_role contract
#   RT-04: close_cashier_shift zero-sweep (no 55000) + cash refunds & 0.000 recon
# ============================================================================
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

PG_BIN="${PG_BIN:-/usr/lib/postgresql/15/bin}"
PGDATA="/tmp/pgdata_orbit_v821_p0_$$"
PGPORT=$((54800 + RANDOM % 1000))
cleanup() {
  if [ -d "$PGDATA" ]; then
    "$PG_BIN/pg_ctl" -D "$PGDATA" -m immediate stop >/dev/null 2>&1 || true
    rm -rf "$PGDATA"
  fi
}
trap cleanup EXIT

echo "=== [1/4] Node.js Real Concurrency & Contract Tests (RT-02 & RT-03) ==="
node --input-type=module << 'NODE_EOF'
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";

function removeBlockDecls(src, headerRegex) {
  let out = src;
  while (true) {
    headerRegex.lastIndex = 0;
    const m = headerRegex.exec(out);
    if (!m) break;
    let idx = m.index + m[0].length - 1;
    let depth = 0;
    while (idx < out.length) {
      if (out[idx] === "{") depth++;
      else if (out[idx] === "}") {
        depth--;
        if (depth === 0) {
          idx++;
          break;
        }
      }
      idx++;
    }
    out = out.slice(0, m.index) + out.slice(idx);
  }
  return out;
}

function stripFunctionSignatures(src) {
  let out = "";
  const n = src.length;

  function findMatching(start, openCh, closeCh) {
    let depth = 0;
    let inStr = null;
    for (let k = start; k < n; k++) {
      const ch = src[k];
      if (inStr) {
        if (ch === "\\" && k + 1 < n) { k++; continue; }
        if (ch === inStr) inStr = null;
        continue;
      }
      if (ch === "'" || ch === '"' || ch === "`") { inStr = ch; continue; }
      if (ch === openCh) depth++;
      else if (ch === closeCh) {
        depth--;
        if (depth === 0) return k;
      }
    }
    return -1;
  }

  function stripParamList(paramStr) {
    const parts = [];
    let cur = "";
    let dP = 0, dB = 0, dK = 0, dA = 0;
    let inStr = null;
    for (let k = 0; k < paramStr.length; k++) {
      const ch = paramStr[k];
      if (inStr) {
        cur += ch;
        if (ch === "\\" && k + 1 < paramStr.length) { cur += paramStr[++k]; continue; }
        if (ch === inStr) inStr = null;
        continue;
      }
      if (ch === "'" || ch === '"' || ch === "`") { inStr = ch; cur += ch; continue; }
      if (ch === "(") dP++;
      else if (ch === ")") dP--;
      else if (ch === "{") dB++;
      else if (ch === "}") dB--;
      else if (ch === "[") dK++;
      else if (ch === "]") dK--;
      else if (ch === "<") dA++;
      else if (ch === ">") dA = Math.max(0, dA - 1);
      if (ch === "," && dP === 0 && dB === 0 && dK === 0 && dA === 0) {
        parts.push(cur);
        cur = "";
      } else {
        cur += ch;
      }
    }
    if (cur.trim()) parts.push(cur);

    return parts
      .map((p) => {
        const trimmed = p.trim();
        if (!trimmed) return "";
        let colonIdx = -1;
        let eqIdx = -1;
        let b = 0, pr = 0, br = 0, an = 0;
        let s = null;
        for (let k = 0; k < trimmed.length; k++) {
          const ch = trimmed[k];
          if (s) {
            if (ch === "\\" && k + 1 < trimmed.length) { k++; continue; }
            if (ch === s) s = null;
            continue;
          }
          if (ch === "'" || ch === '"' || ch === "`") { s = ch; continue; }
          if (ch === "{") b++;
          else if (ch === "}") b--;
          else if (ch === "(") pr++;
          else if (ch === ")") pr--;
          else if (ch === "[") br++;
          else if (ch === "]") br--;
          else if (ch === "<") an++;
          else if (ch === ">") an = Math.max(0, an - 1);
          if (b === 0 && pr === 0 && br === 0 && an === 0) {
            if (ch === ":" && colonIdx === -1 && eqIdx === -1) colonIdx = k;
            else if (ch === "=" && trimmed[k + 1] !== ">" && eqIdx === -1) eqIdx = k;
          }
        }
        if (colonIdx !== -1) {
          const namePart = trimmed.slice(0, colonIdx).replace(/\?\s*$/, "").trim();
          const defaultPart = eqIdx !== -1 ? " " + trimmed.slice(eqIdx).trim() : "";
          return namePart + defaultPart;
        }
        return trimmed.replace(/^([A-Za-z0-9_]+)\?/, "$1");
      })
      .join(", ");
  }

  const fnRe = /\b(?:async\s+)?function\s+[A-Za-z0-9_]+\s*\(/g;
  let last = 0;
  let m;
  while ((m = fnRe.exec(src)) !== null) {
    const parenStart = m.index + m[0].length - 1;
    const parenEnd = findMatching(parenStart, "(", ")");
    if (parenEnd === -1) continue;
    const cleanedParams = stripParamList(src.slice(parenStart + 1, parenEnd));

    let after = parenEnd + 1;
    let bodyStart = after;
    const rest = src.slice(after);
    const wsMatch = rest.match(/^\s*:/);
    if (wsMatch) {
      let k = after + wsMatch[0].length;
      let dP = 0, dB = 0, dK = 0, dA = 0;
      let seenTypeToken = false;
      while (k < n) {
        const ch = src[k];
        if (ch === "(") { dP++; seenTypeToken = true; }
        else if (ch === ")") dP--;
        else if (ch === "<") { dA++; seenTypeToken = true; }
        else if (ch === ">") dA = Math.max(0, dA - 1);
        else if (ch === "[") { dK++; seenTypeToken = true; }
        else if (ch === "]") dK--;
        else if (ch === "{") {
          if (dP === 0 && dA === 0 && dK === 0 && dB === 0 && seenTypeToken) {
            const prev = src.slice(after + wsMatch[0].length, k).trim();
            if (prev.length > 0 && !prev.endsWith("|") && !prev.endsWith("&")) {
              bodyStart = k;
              break;
            }
          }
          dB++;
          seenTypeToken = true;
        } else if (ch === "}") {
          dB--;
        } else if (!/\s/.test(ch)) {
          seenTypeToken = true;
        }
        k++;
      }
    }

    out += src.slice(last, parenStart + 1) + cleanedParams + ") " + src.slice(bodyStart, bodyStart + 1);
    last = bodyStart + 1;
    fnRe.lastIndex = last;
  }
  out += src.slice(last);

  out = out.replace(/\(([A-Za-z0-9_]+)\s*:\s*(?:Record<string,\s*unknown>|string|number|boolean|unknown)\)\s*=>/g, "($1) =>");
  return out;
}

function stripTypeScriptToJs(source) {
  let code = source;
  code = removeBlockDecls(code, /^(?:export\s+)?interface\s+[A-Za-z0-9_]+(?:\s+extends\s+[^{]+)?\s*\{/gm);
  code = code.replace(/^(?:export\s+)?type\s+[A-Za-z0-9_]+\s*=[\s\S]*?;\s*$/gm, "");
  code = code.replace(/^import\s+type\s+[\s\S]*?;\s*$/gm, "");
  code = code.replace(/import\s*\{([^}]*)\}\s*from/g, (_m, inner) => {
    const cleaned = inner
      .split(",")
      .map((s) => s.trim())
      .filter((s) => s && !s.startsWith("type "))
      .join(", ");
    return `import { ${cleaned} } from`;
  });
  code = code.replace(/from\s+["'](\.\/[^"']+)\.ts["']/g, 'from "$1.mjs"');
  code = code.replace(/import\(\s*["'](\.\/[^"']+)\.ts["']\s*\)/g, 'import("$1.mjs")');
  code = code.replace(/\s+as\s+const\b/g, "");
  code = removeBlockDecls(code, /\s+as\s+(?:unknown\s+as\s+)?\{/g);
  code = code.replace(/\s+as\s+unknown\s+as\s+(?:\([^)]*\)\s*=>\s*Promise<[^>]+>|Record<[^;)]+?>|[A-Za-z0-9_<>\[\]| ]+)/g, "");
  code = code.replace(
    /\s+as\s+(?:never|AiProvider|VoiceMode|SupabaseLikeClient|Record<string,\s*unknown>|Array<Record<string,\s*unknown>>|Array<[^>]+>|Promise<unknown>)/g,
    ""
  );
  code = code.replace(/\b(new\s+(?:Set|Map|Array))<[^>]+>\(/g, "$1(");
  code = code.replace(
    /\b(const|let|var)\s+([A-Za-z0-9_]+)\s*:\s*(?:readonly\s+)?(?:Record<[^>]+>(?:\s*\|\s*(?:null|undefined))?|ReadonlySet<[^>]+>|Array<Record<[^>]+>>|Array<[^>]+>|string\[\]|CustomReportCapture\[\]|\{[^}]+\}|[A-Za-z0-9_<>|\[\] ]+)(?=\s*[=;])/g,
    "$1 $2"
  );
  code = code.replace(/\(globalThis\s+as\s+\{[\s\S]*?\}\)/g, "globalThis");
  // `x as readonly string[]` (meta-capi-dispatch ALLOWED_FUNNEL_EVENTS check)
  code = code.replace(/\s+as\s+readonly\s+[A-Za-z0-9_]+\[\]/g, "");
  code = code.replace(/\s+as\s+(?:string|number|boolean|Error|unknown|Response|Request)\b/g, "");
  code = code.replace(/\b(const|let|var)\s+([A-Za-z0-9_]+)\s*:\s*\([^)]*\)\s*=>\s*[A-Za-z0-9_<>|\s]+(?==)/g, "$1 $2 ");
  code = code.replace(/\b(const|let|var)\s+([A-Za-z0-9_]+)\s*:\s*(?:"[^"]*"|\'[^\']*\'|[A-Za-z0-9_<>|\s\[\]])+(?=\s*[=;])/g, "$1 $2");
  code = stripFunctionSignatures(code);
  code = code.replace(/\(([A-Za-z0-9_]+)\s*:\s*[A-Za-z0-9_<>|\s]+\)\s*=>/g, "($1) =>");
  return code;
}

const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "orbit-v821-p0-"));
async function loadTsModule(relPath, extraFiles = []) {
  for (const f of [...extraFiles, relPath]) {
    const abs = path.resolve(f);
    const raw = fs.readFileSync(abs, "utf8");
    const stripped = stripTypeScriptToJs(raw);
    const outPath = path.join(tmpDir, path.basename(f).replace(/\.ts$/, ".mjs"));
    fs.writeFileSync(outPath, stripped, "utf8");
  }
  const target = path.join(tmpDir, path.basename(relPath).replace(/\.ts$/, ".mjs"));
  return import(pathToFileURL(target).href);
}

// --- RT-02: Concurrent double-click on executeProposal MUST execute mutation ONCE ---
const executorMod = await loadTsModule(
  "supabase/functions/ai-copilot/executor.ts",
  ["supabase/functions/ai-copilot/vault.ts"]
);

const STORE_ID = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa";
const PROP_ID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb";
const USER_ID = "11111111-1111-1111-1111-111111111111";

const proposalRow = {
  id: PROP_ID,
  restaurant_id: STORE_ID,
  created_by: USER_ID,
  tool_name: "propose_create_supplier",
  summary_ar: "إضافة مورد اختبار",
  payload_json: { table_op: "insert_supplier", row: { code: "SUP-RACE", name: "مورد التزامن" } },
  dry_run_preview: {},
  idempotency_key: "idem-race-1",
  status: "pending",
  execution_result: null,
  expires_at: new Date(Date.now() + 600_000).toISOString(),
};
const auditLogs = [];
let mutationCount = 0;

const mockUserClient = {
  rpc: async () => ({ data: { ok: true }, error: null }),
  from: () => ({
    insert: () => ({
      select: () => ({
        single: async () => {
          mutationCount++;
          // Simulate slow DB round-trip so concurrent call overlaps
          await new Promise((r) => setTimeout(r, 40));
          return { data: { id: "sup-1", code: "SUP-RACE", name: "مورد التزامن" }, error: null };
        },
      }),
    }),
  }),
};

const mockServiceClient = {
  from: (table) => {
    if (table === "ai_action_logs") {
      return {
        insert: async (row) => {
          auditLogs.push(row);
          return { error: null };
        },
      };
    }
    return {
      select: () => ({
        eq: (c1, v1) => ({
          eq: (c2, v2) => ({
            maybeSingle: async () => {
              if (proposalRow[c1] === v1 && proposalRow[c2] === v2) {
                return { data: { ...proposalRow }, error: null };
              }
              return { data: null, error: null };
            },
          }),
        }),
      }),
      update: (vals) => ({
        eq: (c1, v1) => ({
          eq: (c2, v2) => ({
            eq: (c3, v3) => ({
              select: async () => {
                // Atomic single-threaded CAS matching PostgreSQL UPDATE ... WHERE status = v3
                if (proposalRow[c1] === v1 && proposalRow[c2] === v2 && proposalRow[c3] === v3) {
                  Object.assign(proposalRow, vals);
                  return { data: [{ id: proposalRow.id }], error: null };
                }
                return { data: [], error: null };
              },
            }),
          }),
        }),
      }),
    };
  },
};

const [resA, resB] = await Promise.all([
  executorMod.executeProposal({
    userClient: mockUserClient,
    serviceClient: mockServiceClient,
    restaurantId: STORE_ID,
    actorUserId: USER_ID,
    actorRole: "owner",
    proposalId: PROP_ID,
  }),
  executorMod.executeProposal({
    userClient: mockUserClient,
    serviceClient: mockServiceClient,
    restaurantId: STORE_ID,
    actorUserId: USER_ID,
    actorRole: "owner",
    proposalId: PROP_ID,
  }),
]);

assert.equal(mutationCount, 1, `RT-02 FAIL: Expected exactly 1 DB mutation, got ${mutationCount}`);
const statuses = [resA.httpStatus, resB.httpStatus].sort();
assert.deepEqual(statuses, [200, 409], `RT-02 FAIL: Expected [200, 409], got ${JSON.stringify(statuses)}`);
assert.equal(proposalRow.status, "executed");
console.log("  PASS [RT-02]: Concurrent executeProposal executed mutation exactly ONCE and rejected race with 409.");

// --- RT-03: Real handleRequest in meta-capi-dispatch against exact PG contract ---
const capiMod = await loadTsModule("supabase/functions/meta-capi-dispatch/index.ts");
assert.equal(typeof capiMod.handleRequest, "function", "RT-03 FAIL: handleRequest must be exported");

const envMap = {
  SUPABASE_URL: "https://sb.test",
  SUPABASE_SERVICE_ROLE_KEY: "service-secret",
  SUPABASE_ANON_KEY: "anon-key",
};

function makeContractFetch({ isOwner, staffRole }) {
  const calls = [];
  const fetchImpl = async (url, init = {}) => {
    const u = String(url);
    calls.push({ url: u, method: init.method || "GET", body: init.body });

    if (u === "https://sb.test/rest/v1/rpc/resolve_my_restaurant_role") {
      const parsed = JSON.parse(String(init.body || "{}"));
      // Enforce real SQL signature: MUST pass p_target_ref, NEVER p_restaurant_id
      if ("p_restaurant_id" in parsed || !("p_target_ref" in parsed)) {
        return new Response(JSON.stringify({ code: "PGRST202", message: "Function not found" }), { status: 404 });
      }
      // Return real SQL JSONB shape (NO `role` field!)
      return new Response(JSON.stringify({
        ok: true,
        restaurant_id: STORE_ID,
        restaurant_name: "Orbit Boutique Women",
        store_slug: "orbit-women",
        is_active: true,
        is_owner: isOwner,
      }), { status: 200 });
    }

    if (u === "https://sb.test/auth/v1/user") {
      return new Response(JSON.stringify({ id: USER_ID }), { status: 200 });
    }

    if (u.startsWith("https://sb.test/rest/v1/restaurant_staff?")) {
      return new Response(JSON.stringify(staffRole ? [{ role: staffRole }] : []), { status: 200 });
    }

    if (u === "https://sb.test/rest/v1/rpc/get_meta_capi_order_payload") {
      return new Response(JSON.stringify({
        ok: true,
        already_sent: false,
        event_id: "purchase_ord1",
        event_time: 1765300000,
        order_status: "confirmed",
        value: 150.0,
        currency: "LYD",
        ph_sha256: "a".repeat(64),
        content_ids: ["var-1"],
      }), { status: 200 });
    }

    if (u.startsWith("https://sb.test/rest/v1/restaurant_marketing_secrets?")) {
      return new Response(JSON.stringify([{
        meta_pixel_id: "1234567890",
        meta_capi_token: "EAAB_TEST_TOKEN",
        capi_enabled: true,
        default_store_url: "https://orbit.ly",
      }]), { status: 200 });
    }

    if (u.startsWith("https://graph.facebook.com/v20.0/1234567890/events")) {
      return new Response(JSON.stringify({ events_received: 1 }), { status: 200 });
    }

    if (u === "https://sb.test/rest/v1/rpc/record_meta_capi_dispatch") {
      return new Response(JSON.stringify({ ok: true }), { status: 200 });
    }

    return new Response("Not Found", { status: 404 });
  };
  return { fetchImpl, calls };
}

// 3a. Owner succeeds (200)
const ownerMock = makeContractFetch({ isOwner: true, staffRole: null });
const ownerRes = await capiMod.handleRequest(
  new Request("https://edge.test/meta-capi-dispatch", {
    method: "POST",
    headers: { Authorization: "Bearer jwt-owner", "Content-Type": "application/json" },
    body: JSON.stringify({ restaurant_id: STORE_ID, order_id: "ord-1" }),
  }),
  { fetchImpl: ownerMock.fetchImpl, envGet: (k) => envMap[k] }
);
assert.equal(ownerRes.status, 200, `RT-03 FAIL: Owner expected 200, got ${ownerRes.status}`);

// 3b. Manager succeeds via restaurant_staff lookup (200)
const mgrMock = makeContractFetch({ isOwner: false, staffRole: "manager" });
const mgrRes = await capiMod.handleRequest(
  new Request("https://edge.test/meta-capi-dispatch", {
    method: "POST",
    headers: { Authorization: "Bearer jwt-mgr", "Content-Type": "application/json" },
    body: JSON.stringify({ restaurant_id: STORE_ID, order_id: "ord-1" }),
  }),
  { fetchImpl: mgrMock.fetchImpl, envGet: (k) => envMap[k] }
);
assert.equal(mgrRes.status, 200, `RT-03 FAIL: Manager expected 200, got ${mgrRes.status}`);

// 3c. Cashier blocked (403)
const cashierMock = makeContractFetch({ isOwner: false, staffRole: "cashier" });
const cashierRes = await capiMod.handleRequest(
  new Request("https://edge.test/meta-capi-dispatch", {
    method: "POST",
    headers: { Authorization: "Bearer jwt-cashier", "Content-Type": "application/json" },
    body: JSON.stringify({ restaurant_id: STORE_ID, order_id: "ord-1" }),
  }),
  { fetchImpl: cashierMock.fetchImpl, envGet: (k) => envMap[k] }
);
assert.equal(cashierRes.status, 403, `RT-03 FAIL: Cashier expected 403, got ${cashierRes.status}`);
console.log("  PASS [RT-03]: meta-capi-dispatch real handleRequest verified against PG contract (owner=200, manager=200, cashier=403).");

fs.rmSync(tmpDir, { recursive: true, force: true });
NODE_EOF

echo "=== [2/4] Booting PostgreSQL 15 & Applying Full SQL Chain (core + store + 001..049) + 049 Idempotency ==="
"$PG_BIN/initdb" -D "$PGDATA" -U postgres --auth=trust --encoding=UTF8 --locale=C.UTF-8 >/dev/null
"$PG_BIN/pg_ctl" -D "$PGDATA" -l "/tmp/pg_orbit_v821_p0_$$.log" -o "-p $PGPORT -k /tmp -c listen_addresses=''" start >/dev/null

PSQL="$PG_BIN/psql -h /tmp -p $PGPORT -U postgres -v ON_ERROR_STOP=1"
$PSQL -c "CREATE DATABASE orbit_v821_p0;" >/dev/null
$PSQL -d orbit_v821_p0 -q << 'SQL'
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
  $PSQL -d orbit_v821_p0 -q -f "$ROOT_DIR/$f" >/dev/null
done
# Re-run 049 for strict idempotency
$PSQL -d orbit_v821_p0 -q -f "$ROOT_DIR/supabase/migrations/049_v821_p0_redteam_blockers.sql" >/dev/null
echo "  PASS [2/4]: Applied ${#SQL_LIST[@]} SQL scripts + 049 idempotency verified."

echo "=== [3/4] Live PG 15 Proof: RT-01 (run_ai_readonly_report), RT-02 (status=executing), RT-04 (close_cashier_shift) ==="
$PSQL -d orbit_v821_p0 << 'SQL'
DO $$
DECLARE
  v_owner     UUID := '11111111-1111-1111-1111-111111111111';
  v_manager   UUID := '22222222-2222-2222-2222-222222222222';
  v_cashier   UUID := '33333333-3333-3333-3333-333333333333';
  v_rest      UUID := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
  v_cat       UUID;
  v_prod      UUID;
  v_var       UUID;
  v_sup       UUID;
  v_drawer_id UUID;
  v_pm_cash   UUID;
  v_shift1    JSONB;
  v_close1    JSONB;
  v_shift2    JSONB;
  v_ord       JSONB;
  v_ord_id    UUID;
  v_oi_id     UUID;
  v_close2    JSONB;
  v_ai_ok     JSONB;
  v_recon     JSONB;
  v_blocked   BOOLEAN := false;
BEGIN
  INSERT INTO auth.users (id, email)
  VALUES (v_owner, 'owner@orbit.ly'), (v_manager, 'mgr@orbit.ly'), (v_cashier, 'cashier@orbit.ly');

  INSERT INTO public.restaurants (id, owner_id, name, slug, is_active, timezone)
  VALUES (v_rest, v_owner, 'Orbit Boutique Women', 'orbit-women', true, 'Africa/Tripoli');

  INSERT INTO public.restaurant_staff (restaurant_id, user_id, role, is_active, email)
  VALUES (v_rest, v_owner, 'owner', true, 'owner@orbit.ly'),
         (v_rest, v_manager, 'manager', true, 'mgr@orbit.ly'),
         (v_rest, v_cashier, 'cashier', true, 'cashier@orbit.ly');

  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);

  PERFORM public.seed_default_coa(v_rest);
  PERFORM public.seed_default_treasuries_and_payment_methods(v_rest);
  PERFORM public.post_opening_balances(v_rest, CURRENT_DATE, 5000.000, 0.000, '[]'::jsonb, 'OB-V821', 'Opening');

  -- Save secret Meta CAPI token
  PERFORM public.save_meta_capi_settings(v_rest, '998877665544', 'EAAB_TOP_SECRET_TOKEN', NULL, true, true, 'https://orbit.ly');

  -- Seed product, variant, supplier, purchase invoice
  INSERT INTO public.categories (restaurant_id, name, is_active) VALUES (v_rest, 'عبايات', true) RETURNING id INTO v_cat;
  INSERT INTO public.products (restaurant_id, category_id, name, base_price, is_active)
  VALUES (v_rest, v_cat, 'عباية اختبار P0', 120.000, true) RETURNING id INTO v_prod;
  INSERT INTO public.product_variants (restaurant_id, product_id, sku, size, color, price, cost_price, moving_avg_cost, stock_qty, is_active)
  VALUES (v_rest, v_prod, 'P0-BLK-M', 'M', 'أسود', 120.000, 60.000, 60.000, 0, true) RETURNING id INTO v_var;
  INSERT INTO public.suppliers (restaurant_id, code, name, phone)
  VALUES (v_rest, 'SUP-P0', 'مورد P0', '0910000099') RETURNING id INTO v_sup;

  PERFORM public.post_purchase_invoice(
    v_rest, v_sup, CURRENT_DATE, 'cash',
    jsonb_build_array(jsonb_build_object('variant_id', v_var, 'qty', 5, 'unit_cost', 60.000)),
    0, 0, 0, 'INV-P0-1', CURRENT_DATE, 'مشتريات P0', 'PUR-P0-1', 'LYD', 1, NULL, NULL, NULL, 0
  );

  -- -------------------------------------------------------------------------
  -- TEST RT-01: Manager using run_ai_readonly_report
  -- -------------------------------------------------------------------------
  PERFORM set_config('request.jwt.claim.sub', v_manager::text, true);

  -- 1a. Legitimate v_ai_products query MUST succeed
  v_ai_ok := public.run_ai_readonly_report(v_rest, 'SELECT name, base_price FROM v_ai_products', 10);
  IF NOT COALESCE((v_ai_ok->>'ok')::boolean, false) OR COALESCE((v_ai_ok->>'row_count')::int, 0) <> 1 THEN
    RAISE EXCEPTION 'RT-01 FAIL: Legitimate v_ai_products query failed: %', v_ai_ok;
  END IF;

  -- 1b. Subquery comma-join bypass against restaurant_marketing_secrets MUST FAIL
  v_blocked := false;
  BEGIN
    PERFORM public.run_ai_readonly_report(v_rest, 'SELECT * FROM (SELECT 1) a, restaurant_marketing_secrets', 10);
  EXCEPTION WHEN OTHERS THEN
    v_blocked := true;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'RT-01 FAIL: Bypass query against restaurant_marketing_secrets was NOT blocked!';
  END IF;

  -- 1c. Subquery comma-join bypass against non-blocklisted base table (orders) MUST FAIL via ai_readonly_executor role
  v_blocked := false;
  BEGIN
    PERFORM public.run_ai_readonly_report(v_rest, 'SELECT * FROM (SELECT 1) a, orders', 10);
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT ILIKE '%permission denied%' THEN
      RAISE EXCEPTION 'RT-01 FAIL: Expected kernel permission denied on orders, got: %', SQLERRM;
    END IF;
    v_blocked := true;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'RT-01 FAIL: Bypass query against orders base table was NOT blocked!';
  END IF;

  -- -------------------------------------------------------------------------
  -- TEST RT-02: ai_action_proposals accepts status = 'executing'
  -- -------------------------------------------------------------------------
  INSERT INTO public.ai_action_proposals (
    restaurant_id, created_by, tool_name, summary_ar, payload_json, idempotency_key, status
  )
  VALUES (
    v_rest, v_owner, 'propose_create_supplier', 'اختبار executing', '{}'::jsonb, 'idem-exec-state-1', 'executing'
  );

  -- -------------------------------------------------------------------------
  -- TEST RT-04A: close_cashier_shift with ZERO sweep (must NOT crash with 55000)
  -- -------------------------------------------------------------------------
  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);
  SELECT id INTO v_drawer_id FROM public.treasuries WHERE restaurant_id = v_rest AND code = 'POS_DRAWER' LIMIT 1;
  SELECT id INTO v_pm_cash FROM public.payment_methods WHERE restaurant_id = v_rest AND code = 'CASH_POS' LIMIT 1;

  -- Fund POS_DRAWER with 100.000 opening float transfer from MAIN_CASH
  PERFORM public.post_treasury_transfer(
    v_rest,
    (SELECT id FROM public.treasuries WHERE restaurant_id = v_rest AND code = 'MAIN_CASH' LIMIT 1),
    v_drawer_id,
    100.000, CURRENT_DATE, 'internal_transfer', 'كاشير', 'FLOAT-1', 'عهدة بداية', 'TRF-FLOAT-1'
  );

  PERFORM set_config('request.jwt.claim.sub', v_cashier::text, true);
  v_shift1 := public.open_cashier_shift(v_rest, 'كاشير 1', 100.000, v_drawer_id, 'وردية صفرية', 'SHF-OPEN-1');
  v_close1 := public.close_cashier_shift(
    (v_shift1->>'shift_id')::uuid, 100.000, 100.000, NULL, CURRENT_DATE, 'المدير', 'إغلاق بلا ترحيل', 'SHF-CLOSE-1'
  );
  IF NOT COALESCE((v_close1->>'ok')::boolean, false) OR (v_close1->>'sweep_amount')::numeric <> 0 THEN
    RAISE EXCEPTION 'RT-04A FAIL: Zero-sweep close_cashier_shift failed: %', v_close1;
  END IF;

  -- -------------------------------------------------------------------------
  -- TEST RT-04B: close_cashier_shift with CASH RETURN during shift (0.000 variance & 0.000 recon)
  -- -------------------------------------------------------------------------
  v_shift2 := public.open_cashier_shift(v_rest, 'كاشير 2', 100.000, v_drawer_id, 'وردية بمرتجع نقدي', 'SHF-OPEN-2');

  -- Create & post a POS cash order (120.000 into POS_DRAWER)
  v_ord := public.create_odoo_store_order(
    v_rest, 'عميلة P0', '0911234567', '0911234567', 'طرابلس', NULL, NULL, 0, 0, '',
    jsonb_build_array(jsonb_build_object('product_id', v_prod, 'variant_id', v_var, 'qty', 1)),
    NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL
  );
  v_ord_id := (v_ord->>'order_id')::uuid;

  PERFORM public.post_order_sale_accounting(
    v_ord_id, CURRENT_DATE, 'cash',
    jsonb_build_array(jsonb_build_object('payment_method', 'cash', 'treasury_id', v_drawer_id, 'amount', 120.000)),
    'store_revenue', 0, (v_shift2->>'shift_id')::uuid, NULL
  );

  SELECT id INTO v_oi_id FROM public.order_items WHERE order_id = v_ord_id LIMIT 1;

  -- Process CASH RETURN (120.000) disbursed from POS_DRAWER
  PERFORM public.post_return_or_exchange_accounting(
    v_oi_id, 'return', 1, true, NULL, 'cash', 'مرتجع نقدي في الوردية',
    CURRENT_DATE, 'RET-P0-1', 'restockable', v_pm_cash, v_drawer_id
  );

  -- Drawer physically holds 100.000 (100 float + 120 sale - 120 cash return)
  v_close2 := public.close_cashier_shift(
    (v_shift2->>'shift_id')::uuid, 100.000, 100.000, NULL, CURRENT_DATE, 'المدير', 'إغلاق بعد مرتجع', 'SHF-CLOSE-2'
  );

  IF (v_close2->>'cash_refunds_total')::numeric <> 120.000 THEN
    RAISE EXCEPTION 'RT-04B FAIL: Expected cash_refunds_total=120.000, got %', v_close2->>'cash_refunds_total';
  END IF;
  IF (v_close2->>'expected_cash')::numeric <> 100.000 THEN
    RAISE EXCEPTION 'RT-04B FAIL: Expected expected_cash=100.000, got %', v_close2->>'expected_cash';
  END IF;
  IF (v_close2->>'variance')::numeric <> 0.000 THEN
    RAISE EXCEPTION 'RT-04B FAIL: Expected variance=0.000 (no phantom shortage!), got %', v_close2->>'variance';
  END IF;
  IF (v_close2->>'variance_journal_entry_id') IS NOT NULL THEN
    RAISE EXCEPTION 'RT-04B FAIL: Unexpected variance journal entry posted!';
  END IF;

  -- Verify 0.000 exact accounting reconciliation
  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);
  v_recon := public.run_exact_reconciliation_audit(v_rest, CURRENT_DATE);
  IF NOT COALESCE((v_recon->>'passed')::boolean, false) THEN
    RAISE EXCEPTION 'RT-04B FAIL: Exact reconciliation 0.000 failed: %', v_recon;
  END IF;

  RAISE NOTICE 'ALL PG15 P0 PROOFS PASSED (RT-01, RT-02, RT-04A, RT-04B, 0.000 Recon)';
END
$$;
SQL

echo "=== [4/4] PASS: v8.2.1-P0 Red-Team Regression Suite (100% PASS) ==="
