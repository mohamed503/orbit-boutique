#!/usr/bin/env bash
# ============================================================================
# Orbit Boutique v8.4.1-P1 Verification Gate (Stage 3)
# Tests:
#   DEF-06: meta-capi-dispatch multi-event support (ViewContent, AddToCart,
#           InitiateCheckout) with shared event_id deduplication & token safety
#   055:    CGNAT-safe _rate_limit_client_fp + bounded rpc_rate_limits pruning
# ============================================================================
set -euo pipefail
export PGTZ=Africa/Tripoli

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR"

echo "[1/3] Testing DEF-06 (meta-capi-dispatch ViewContent/AddToCart/InitiateCheckout + Purchase RBAC)..."
node - << 'NODEEOF'
const fs = require('fs');
const tsSrc = fs.readFileSync('supabase/functions/meta-capi-dispatch/index.ts', 'utf8');

// Verify required exports and security invariants statically
for (const token of [
  'ALLOWED_FUNNEL_EVENTS',
  'buildMetaCapiFunnelRequestBody',
  'ViewContent',
  'AddToCart',
  'InitiateCheckout',
  'event_id is required for funnel deduplication',
  'redactToken'
]) {
  if (!tsSrc.includes(token)) throw new Error(`DEF-06 FAIL: missing ${token} in meta-capi-dispatch/index.ts`);
}

// Execute real handleRequest via cleanly stripped JS module in temp .mjs
let jsSrc = tsSrc
  .replace(/export interface [\s\S]*?\n\}\n/g, '')
  .replace(/export type [^\n]+\n/g, '')
  .replace(/export const ALLOWED_FUNNEL_EVENTS = \[([^\]]+)\] as const;/g, 'export const ALLOWED_FUNNEL_EVENTS = [$1];')
  .replace(/\(ALLOWED_FUNNEL_EVENTS as readonly string\[\]\)/g, 'ALLOWED_FUNNEL_EVENTS')
  .replace(/export function normalizeLibyanPhoneE164\([^)]+\): string/g, 'export function normalizeLibyanPhoneE164(raw)')
  .replace(/export async function sha256Hex\([^)]+\): Promise<string>/g, 'export async function sha256Hex(input)')
  .replace(/export function isOrderEligibleForCapi\([^)]+\): boolean/g, 'export function isOrderEligibleForCapi(status)')
  .replace(/export function authorizeCapiRole\([^)]+\): \{[\s\S]*?\}/g, 'export function authorizeCapiRole(role)')
  .replace(/export function isAllowedFunnelEvent\([^)]+\): name is MetaCapiFunnelEventName/g, 'export function isAllowedFunnelEvent(name)')
  .replace(/export function buildMetaCapiFunnelRequestBody\([^)]+\): Record<string, unknown>/g, 'export function buildMetaCapiFunnelRequestBody(input)')
  .replace(/export function buildMetaCapiRequestBody\([^)]+\): Record<string, unknown>/g, 'export function buildMetaCapiRequestBody(input)')
  .replace(/export function buildCorsHeaders\([^)]+\): Record<string, string>/g, 'export function buildCorsHeaders(req, allowedOriginsRaw)')
  .replace(/async function fetchWithTimeout\([\s\S]*?\): Promise<Response>/g, 'async function fetchWithTimeout(fetchFn, url, init, timeoutMs = 8000)')
  .replace(/function redactToken\([^)]+\): string/g, 'function redactToken(text, token)')
  .replace(/export async function handleRequest\([^)]+\): Promise<Response>/g, 'export async function handleRequest(req, deps)')
  .replace(/const userData: Record<string, unknown> = \{\};/g, 'const userData = {};')
  .replace(/const customData: Record<string, unknown> = \{/g, 'const customData = {')
  .replace(/const eventObj: Record<string, unknown> = \{/g, 'const eventObj = {')
  .replace(/const body: Record<string, unknown> = \{/g, 'const body = {')
  .replace(/const headers: Record<string, string> = \{/g, 'const headers = {')
  .replace(/let body: \{[\s\S]*?\} = \{\};/g, 'let body = {};')
  .replace(/let dispatchStatus: "sent" \| "failed" = "failed";/g, 'let dispatchStatus = "failed";')
  .replace(/let responseSummary: Record<string, unknown> = \{\};/g, 'let responseSummary = {};')
  .replace(/let roleRes: Response;/g, 'let roleRes;')
  .replace(/const roleJson = \(await roleRes\.json\(\)\) as \{[\s\S]*?\};/g, 'const roleJson = await roleRes.json();')
  .replace(/const userObj = \(await userRes\.json\(\)\) as \{[^}]+\};/g, 'const userObj = await userRes.json();')
  .replace(/\(staffRows\[0\] as \{[^}]+\}\)/g, 'staffRows[0]')
  .replace(/\(err as Error\)/g, 'err')
  .replace(/\(k: string\)/g, '(k)')
  .replace(/\(globalThis as \{ Deno\?: \{ env\?: \{ get\(key: string\): string \| undefined \} \} \}\)/g, 'globalThis')
  .replace(/\(globalThis as \{ Deno\?: \{ serve\?: \(fn: \(req: Request\) => Promise<Response>\) => void \} \}\)/g, 'globalThis');

const tmpMjs = '/tmp/meta_capi_test_' + process.pid + '.mjs';
fs.writeFileSync(tmpMjs, jsSrc);

(async () => {
  try {
    const mod = await import('file://' + tmpMjs);
    const SECRET_TOKEN = 'EAAG_SUPER_SECRET_TOKEN_999';
    const captured = [];

    const mockFetch = async (url, init) => {
      if (String(url).includes('/rest/v1/restaurant_marketing_secrets')) {
        return new Response(JSON.stringify([{
          meta_pixel_id: '123456789012345',
          meta_capi_token: SECRET_TOKEN,
          meta_test_event_code: 'TEST_V841',
          capi_enabled: true,
          default_store_url: 'https://orbit-boutique.pages.dev'
        }]), { status: 200, headers: { 'Content-Type': 'application/json' } });
      }
      if (String(url).startsWith('https://graph.facebook.com/v20.0/123456789012345/events')) {
        captured.push({ url, headers: init.headers, body: JSON.parse(init.body) });
        return new Response(JSON.stringify({ events_received: 1, fbtrace_id: 'trace_ok' }), {
          status: 200,
          headers: { 'Content-Type': 'application/json' }
        });
      }
      return new Response(JSON.stringify({ error: 'unexpected url ' + url }), { status: 500 });
    };

    const envMap = {
      SUPABASE_URL: 'https://demo.supabase.co',
      SUPABASE_SERVICE_ROLE_KEY: 'svc_key',
      SUPABASE_ANON_KEY: 'anon_key'
    };
    const deps = { fetchImpl: mockFetch, envGet: (k) => envMap[k], timeoutMs: 3000 };
    const restId = '11111111-1111-4111-8111-111111111111';

    // 1. Test ViewContent, AddToCart, InitiateCheckout
    for (const ev of ['ViewContent', 'AddToCart', 'InitiateCheckout']) {
      const evId = `dedup_${ev}_2026`;
      const req = new Request('https://demo.supabase.co/functions/v1/meta-capi-dispatch', {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          'x-real-ip': '102.213.45.10',
          'user-agent': 'Mozilla/5.0 iPhone'
        },
        body: JSON.stringify({
          restaurant_id: restId,
          event_name: ev,
          event_id: evId,
          value: 245.5,
          currency: 'LYD',
          content_ids: ['SKU-ABAYA-01'],
          content_name: 'عباية حرير',
          num_items: 1,
          fbp: 'fb.1.1700000000.12345'
        })
      });
      const res = await mod.handleRequest(req, deps);
      const txt = await res.text();
      if (txt.includes(SECRET_TOKEN)) throw new Error('SECURITY FAIL: CAPI token leaked in response!');
      const json = JSON.parse(txt);
      if (res.status !== 200 || !json.ok || json.event_name !== ev || json.event_id !== evId) {
        throw new Error(`DEF-06 FAIL on ${ev}: status=${res.status} body=${txt}`);
      }
    }

    if (captured.length !== 3) throw new Error(`Expected 3 Meta Graph API calls, got ${captured.length}`);
    for (let i = 0; i < 3; i++) {
      const c = captured[i];
      if (c.headers.Authorization !== `Bearer ${SECRET_TOKEN}`) throw new Error('Token must be in Authorization header');
      const d = c.body.data[0];
      if (d.custom_data.currency !== 'LYD' || d.custom_data.value !== 245.5) throw new Error('Invalid LYD value');
      if (d.user_data.client_ip_address !== '102.213.45.10') throw new Error('Missing client_ip_address');
      if (c.body.test_event_code !== 'TEST_V841') throw new Error('Missing test_event_code');
    }

    // 2. Missing event_id rejected (400)
    const badReq = new Request('https://demo.supabase.co/functions/v1/meta-capi-dispatch', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ restaurant_id: restId, event_name: 'AddToCart' })
    });
    const badRes = await mod.handleRequest(badReq, deps);
    if (badRes.status !== 400) throw new Error(`Expected 400 for missing event_id, got ${badRes.status}`);

    // 3. Purchase without JWT still rejected (401)
    const purchReq = new Request('https://demo.supabase.co/functions/v1/meta-capi-dispatch', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ restaurant_id: restId, order_id: '22222222-2222-4222-8222-222222222222' })
    });
    const purchRes = await mod.handleRequest(purchReq, deps);
    if (purchRes.status !== 401) throw new Error(`Expected 401 for unauthenticated Purchase, got ${purchRes.status}`);

    console.log('  PASS: DEF-06 verified ViewContent, AddToCart, InitiateCheckout (shared event_id, Bearer auth, 0 token leak) + Purchase 401 RBAC.');
  } finally {
    try { fs.unlinkSync(tmpMjs); } catch (_) {}
  }
})().catch((e) => { console.error(e); process.exit(1); });
NODEEOF

echo "[2/3] Testing Migration 055 (PG15 CGNAT-safe rate-limit fingerprint & bounded pruning)..."
PG_BIN="/usr/lib/postgresql/15/bin"
PGDATA="$(mktemp -d /tmp/pg_v841_s3_XXXXXX)"
PGPORT=5448
cleanup() {
  "$PG_BIN/pg_ctl" -D "$PGDATA" -m immediate stop >/dev/null 2>&1 || true
  rm -rf "$PGDATA"
}
trap cleanup EXIT

"$PG_BIN/initdb" -D "$PGDATA" -U postgres --auth=trust --encoding=UTF8 --locale=C.UTF-8 >/dev/null
"$PG_BIN/pg_ctl" -D "$PGDATA" -o "-p $PGPORT -k /tmp -c listen_addresses=127.0.0.1" -l "$PGDATA/pg.log" start >/dev/null

psql -h 127.0.0.1 -p "$PGPORT" -U postgres -v ON_ERROR_STOP=1 -q << 'SQL'
CREATE DATABASE orbit_s3;
\c orbit_s3
CREATE ROLE anon NOLOGIN NOINHERIT;
CREATE ROLE authenticated NOLOGIN NOINHERIT;
CREATE ROLE service_role NOLOGIN NOINHERIT BYPASSRLS;
CREATE SCHEMA IF NOT EXISTS auth;
CREATE SCHEMA IF NOT EXISTS storage;
CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$
  SELECT NULLIF(current_setting('request.jwt.claim.sub', true), '')::uuid;
$$;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $$
  SELECT COALESCE(NULLIF(current_setting('request.jwt.claim.role', true), ''), current_user);
$$;
CREATE TABLE IF NOT EXISTS auth.users (id uuid PRIMARY KEY, email text);
CREATE TABLE IF NOT EXISTS storage.buckets (id text PRIMARY KEY, name text, public boolean DEFAULT false, file_size_limit bigint, allowed_mime_types text[]);
CREATE TABLE IF NOT EXISTS storage.objects (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), bucket_id text REFERENCES storage.buckets(id), name text NOT NULL);
CREATE OR REPLACE FUNCTION storage.foldername(name text) RETURNS text[] LANGUAGE sql IMMUTABLE AS $$ SELECT string_to_array(name, '/'); $$;
GRANT USAGE ON SCHEMA public, auth, storage TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO anon, authenticated, service_role;
SQL

psql -h 127.0.0.1 -p "$PGPORT" -U postgres -d orbit_s3 -v ON_ERROR_STOP=1 -q -f supabase/core.sql
psql -h 127.0.0.1 -p "$PGPORT" -U postgres -d orbit_s3 -v ON_ERROR_STOP=1 -q -f supabase/store.sql
for f in supabase/migrations/[0-9][0-9][0-9]_*.sql; do
  psql -h 127.0.0.1 -p "$PGPORT" -U postgres -d orbit_s3 -v ON_ERROR_STOP=1 -q -f "$f"
done
# Idempotent re-run of 055
psql -h 127.0.0.1 -p "$PGPORT" -U postgres -d orbit_s3 -v ON_ERROR_STOP=1 -q -f supabase/migrations/055_v841_cgnat_ratelimit_and_pruning.sql

psql -h 127.0.0.1 -p "$PGPORT" -U postgres -d orbit_s3 -v ON_ERROR_STOP=1 -q << 'SQL'
DO $$
DECLARE
  v_fp_u1 TEXT;
  v_fp_u2 TEXT;
  v_fp_spoof1 TEXT;
  v_fp_spoof2 TEXT;
  v_deleted INT;
BEGIN
  -- Two Libyan shoppers behind same CGNAT IPv4 (102.213.45.10) with different devices/UAs
  PERFORM set_config('request.headers', '{"x-real-ip":"102.213.45.10","user-agent":"Mozilla/5.0 (iPhone; CPU iPhone OS 17_0)"}', true);
  v_fp_u1 := public._rate_limit_client_fp('order');

  PERFORM set_config('request.headers', '{"x-real-ip":"102.213.45.10","user-agent":"Mozilla/5.0 (Linux; Android 14; SM-S918B)"}', true);
  v_fp_u2 := public._rate_limit_client_fp('order');

  IF v_fp_u1 = v_fp_u2 OR v_fp_u1 NOT LIKE 'cgnat:%' OR v_fp_u2 NOT LIKE 'cgnat:%' THEN
    RAISE EXCEPTION '055 FAIL: CGNAT users collided or bad prefix: u1=%, u2=%', v_fp_u1, v_fp_u2;
  END IF;

  -- Attacker rotating cf-connecting-ip on same x-real-ip + UA MUST get identical bucket
  PERFORM set_config('request.headers', '{"x-real-ip":"102.213.45.99","cf-connecting-ip":"1.1.1.1","user-agent":"Bot/1.0"}', true);
  v_fp_spoof1 := public._rate_limit_client_fp('order');
  PERFORM set_config('request.headers', '{"x-real-ip":"102.213.45.99","cf-connecting-ip":"2.2.2.2","user-agent":"Bot/1.0"}', true);
  v_fp_spoof2 := public._rate_limit_client_fp('order');
  IF v_fp_spoof1 <> v_fp_spoof2 THEN
    RAISE EXCEPTION '055 FAIL: cf-connecting-ip rotation bypassed x-real-ip lock!';
  END IF;

  -- Verify stale rate-limit pruning
  INSERT INTO public.rpc_rate_limits (bucket, window_start, call_count)
  VALUES ('stale_bucket_test', now() - interval '2 hours', 5);
  v_deleted := public.prune_expired_rpc_rate_limits(interval '1 hour');
  IF v_deleted < 1 THEN
    RAISE EXCEPTION '055 FAIL: prune_expired_rpc_rate_limits did not delete stale row';
  END IF;
END $$;
SQL
echo "  PASS: Migration 055 CGNAT isolation, x-real-ip anti-spoofing & stale bucket pruning verified."
echo "[3/3] ALL STAGE 3 P1 GATES PASSED 100%!"
