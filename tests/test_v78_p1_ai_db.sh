#!/usr/bin/env bash
set -euo pipefail
export PGTZ=Africa/Tripoli

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

PG_BIN="${PG_BIN:-/usr/lib/postgresql/15/bin}"
PGDATA="/tmp/pgdata_orbit_v78_p1_$$"
PGPORT=$((5860 + ($$ % 300)))

cleanup() {
  if [ -d "$PGDATA" ]; then
    "$PG_BIN/pg_ctl" -D "$PGDATA" -m immediate stop >/dev/null 2>&1 || true
    rm -rf "$PGDATA"
  fi
  rm -f "/tmp/pg_orbit_v78_p1_$$.log"
}
trap cleanup EXIT

"$PG_BIN/initdb" -D "$PGDATA" -U postgres --auth=trust --encoding=UTF8 --locale=C.UTF-8 >/dev/null
"$PG_BIN/pg_ctl" -D "$PGDATA" -l "/tmp/pg_orbit_v78_p1_$$.log" -o "-k /tmp -p $PGPORT -c listen_addresses=''" start >/dev/null

PSQL="$PG_BIN/psql -h /tmp -p $PGPORT -U postgres -v ON_ERROR_STOP=1 -t -A"
$PSQL -c "CREATE DATABASE orbit_v78;" >/dev/null

$PSQL -d orbit_v78 <<'SQL' >/dev/null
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

$PSQL -d orbit_v78 -f supabase/core.sql >/dev/null 2>&1
$PSQL -d orbit_v78 -f supabase/store.sql >/dev/null 2>&1
for f in supabase/migrations/[0-9]*.sql; do
  $PSQL -d orbit_v78 -f "$f" >/dev/null 2>&1
done

$PSQL -d orbit_v78 -f supabase/migrations/039_v78_ai_copilot_foundation.sql >/dev/null 2>&1
echo "[v7.8.0 Phase 1] Schema + migrations 001..039 loaded & 039 idempotent re-run verified."

# ---------------------------------------------------------------------------
# Seed Two Tenants (Restaurant A and Restaurant B) + Users + Sample Data
# ---------------------------------------------------------------------------
$PSQL -d orbit_v78 <<'SQL' >/dev/null
DO $$
DECLARE
  v_owner_a   UUID := '11111111-1111-1111-1111-111111111101';
  v_mgr_a     UUID := '11111111-1111-1111-1111-111111111102';
  v_cashier_a UUID := '11111111-1111-1111-1111-111111111103';
  v_kitchen_a UUID := '11111111-1111-1111-1111-111111111104';
  v_owner_b   UUID := '22222222-2222-2222-2222-222222222201';
  v_rest_a    UUID := 'aaaa0000-0000-0000-0000-000000000001';
  v_rest_b    UUID := 'bbbb0000-0000-0000-0000-000000000002';
  v_cat_a     UUID := 'aaaa0000-0000-0000-0000-000000000010';
  v_cat_b     UUID := 'bbbb0000-0000-0000-0000-000000000010';
  v_prod_a    UUID := 'aaaa0000-0000-0000-0000-000000000020';
  v_prod_b    UUID := 'bbbb0000-0000-0000-0000-000000000020';
  v_var_a     UUID := 'aaaa0000-0000-0000-0000-000000000030';
  v_var_b     UUID := 'bbbb0000-0000-0000-0000-000000000030';
  v_prop_a    UUID;
BEGIN
  INSERT INTO auth.users (id, email) VALUES
    (v_owner_a,   'owner_a@v78.test'),
    (v_mgr_a,     'mgr_a@v78.test'),
    (v_cashier_a, 'cashier_a@v78.test'),
    (v_kitchen_a, 'kitchen_a@v78.test'),
    (v_owner_b,   'owner_b@v78.test');

  INSERT INTO public.restaurants (id, owner_id, slug, name, is_active) VALUES
    (v_rest_a, v_owner_a, 'orbit-a', 'Orbit Store A', true),
    (v_rest_b, v_owner_b, 'orbit-b', 'Orbit Store B', true);

  INSERT INTO public.restaurant_staff (restaurant_id, user_id, role, is_active) VALUES
    (v_rest_a, v_owner_a,   'owner',   true),
    (v_rest_a, v_mgr_a,     'manager', true),
    (v_rest_a, v_cashier_a, 'cashier', true),
    (v_rest_a, v_kitchen_a, 'kitchen', true),
    (v_rest_b, v_owner_b,   'owner',   true);

  PERFORM set_config('request.jwt.claim.sub', v_owner_a::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
  PERFORM public.seed_default_coa(v_rest_a);

  PERFORM set_config('request.jwt.claim.sub', v_owner_b::text, true);
  PERFORM public.seed_default_coa(v_rest_b);

  INSERT INTO public.categories (id, restaurant_id, name, is_active) VALUES
    (v_cat_a, v_rest_a, 'عبايات A', true),
    (v_cat_b, v_rest_b, 'عبايات B', true);

  INSERT INTO public.products (id, restaurant_id, category_id, name, slug, base_price, is_active) VALUES
    (v_prod_a, v_rest_a, v_cat_a, 'عباية متجر A', 'abaya-a', 250.000, true),
    (v_prod_b, v_rest_b, v_cat_b, 'عباية متجر B السرية', 'abaya-b', 999.000, true);

  INSERT INTO public.product_variants (id, restaurant_id, product_id, sku, price, cost_price, moving_avg_cost, stock_qty, is_active, is_dynamic) VALUES
    (v_var_a, v_rest_a, v_prod_a, 'SKU-A-1', 250.000, 120.000, 120.0000, 15, true, false),
    (v_var_b, v_rest_b, v_prod_b, 'SKU-B-1', 999.000, 500.000, 500.0000, 99, true, false);

  INSERT INTO public.couriers (restaurant_id, full_name, phone, vehicle_type, pin_hash, is_available, is_active) VALUES
    (v_rest_a, 'مندوب A', '0910000001', 'car', '$2a$10$SECRET_HASH_A', true, true),
    (v_rest_b, 'مندوب B', '0910000002', 'car', '$2a$10$SECRET_HASH_B', true, true);

  -- Create orders for Tenant A (2 orders) and Tenant B (1 order)
  PERFORM set_config('request.jwt.claim.sub', v_owner_a::text, true);
  PERFORM public.create_odoo_store_order(
    v_rest_a, 'عميلة A1', '0911111111', '0911111111', 'طرابلس',
    NULL, NULL, 0, 0, 'test A1',
    jsonb_build_array(jsonb_build_object('product_id', v_prod_a, 'variant_id', v_var_a, 'qty', 1, 'variant_label', 'M')),
    NULL, NULL, 'v78-ord-a1', NULL, NULL, NULL, NULL, NULL, NULL
  );
  PERFORM public.create_odoo_store_order(
    v_rest_a, 'عميلة A2', '0911111112', '0911111112', 'طرابلس',
    NULL, NULL, 0, 0, 'test A2',
    jsonb_build_array(jsonb_build_object('product_id', v_prod_a, 'variant_id', v_var_a, 'qty', 2, 'variant_label', 'L')),
    NULL, NULL, 'v78-ord-a2', NULL, NULL, NULL, NULL, NULL, NULL
  );

  PERFORM set_config('request.jwt.claim.sub', v_owner_b::text, true);
  PERFORM public.create_odoo_store_order(
    v_rest_b, 'عميلة B سرية', '0922222222', '0922222222', 'بنغازي',
    NULL, NULL, 0, 0, 'test B1',
    jsonb_build_array(jsonb_build_object('product_id', v_prod_b, 'variant_id', v_var_b, 'qty', 1, 'variant_label', 'XL')),
    NULL, NULL, 'v78-ord-b1', NULL, NULL, NULL, NULL, NULL, NULL
  );

  -- Post operating expenses for Tenant A and Tenant B
  PERFORM set_config('request.jwt.claim.sub', v_owner_a::text, true);
  PERFORM public.post_operating_expense(v_rest_a, 'rent', 1500.000, 'cash', '2026-12-01'::date, 'OPEX_GENERAL', 'إيجار متجر A', 'v78-exp-a1');
  PERFORM set_config('request.jwt.claim.sub', v_owner_b::text, true);
  PERFORM public.post_operating_expense(v_rest_b, 'rent', 9900.000, 'cash', '2026-12-01'::date, 'OPEX_GENERAL', 'إيجار متجر B السري', 'v78-exp-b1');

  -- Seed AI provider settings, proposal, and log via postgres/service_role
  INSERT INTO public.ai_provider_settings (
    restaurant_id, provider, model, encrypted_api_key, key_iv, key_last4, voice_mode, is_enabled, updated_by
  ) VALUES
    (v_rest_a, 'gemini', 'gemini-2.5-flash', 'ENC_CIPHERTEXT_A', 'IV_BASE64_A', '9A8B', 'native_audio', true, v_owner_a),
    (v_rest_b, 'openai', 'gpt-4o-mini',      'ENC_CIPHERTEXT_B', 'IV_BASE64_B', '7C6D', 'whisper',      true, v_owner_b);

  INSERT INTO public.ai_action_proposals (
    restaurant_id, created_by, tool_name, summary_ar, payload_json, dry_run_preview, idempotency_key
  ) VALUES (
    v_rest_a, v_owner_a, 'propose_operating_expense', 'مصروف كهرباء 100.000 د.ل',
    '{"category":"utilities","amount":100.000}'::jsonb, '{"total_lyd":"100.000"}'::jsonb, 'prop-a-1'
  ) RETURNING id INTO v_prop_a;

  INSERT INTO public.ai_action_logs (
    restaurant_id, actor_user_id, actor_role, event_type, provider, model, tool_name, proposal_id, request_summary, status, latency_ms
  ) VALUES (
    v_rest_a, v_owner_a, 'owner', 'proposal_created', 'gemini', 'gemini-2.5-flash', 'propose_operating_expense', v_prop_a, 'سجل مصروف كهرباء', 'ok', 210
  );
END $$;
SQL

# ---------------------------------------------------------------------------
# TEST 1: anon CANNOT access AI tables, views, or RPCs
# ---------------------------------------------------------------------------
$PSQL -d orbit_v78 <<'SQL'
BEGIN;
SET LOCAL ROLE anon;
DO $$
DECLARE
  v_blocked BOOLEAN;
  v_cnt     INTEGER;
BEGIN
  -- ai_provider_settings
  v_blocked := false;
  BEGIN SELECT count(*) INTO v_cnt FROM public.ai_provider_settings; EXCEPTION WHEN insufficient_privilege THEN v_blocked := true; END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: anon could read ai_provider_settings'; END IF;

  -- ai_action_proposals
  v_blocked := false;
  BEGIN SELECT count(*) INTO v_cnt FROM public.ai_action_proposals; EXCEPTION WHEN insufficient_privilege THEN v_blocked := true; END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: anon could read ai_action_proposals'; END IF;

  -- ai_action_logs
  v_blocked := false;
  BEGIN SELECT count(*) INTO v_cnt FROM public.ai_action_logs; EXCEPTION WHEN insufficient_privilege THEN v_blocked := true; END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: anon could read ai_action_logs'; END IF;

  -- v_ai_orders direct select
  v_blocked := false;
  BEGIN SELECT count(*) INTO v_cnt FROM public.v_ai_orders; EXCEPTION WHEN insufficient_privilege THEN v_blocked := true; END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: anon could read v_ai_orders'; END IF;

  -- run_ai_readonly_report
  v_blocked := false;
  BEGIN PERFORM public.run_ai_readonly_report('aaaa0000-0000-0000-0000-000000000001'::uuid, 'SELECT * FROM v_ai_orders', 10); EXCEPTION WHEN insufficient_privilege THEN v_blocked := true; END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: anon could execute run_ai_readonly_report'; END IF;

  -- ai_create_chart_account
  v_blocked := false;
  BEGIN PERFORM public.ai_create_chart_account('aaaa0000-0000-0000-0000-000000000001'::uuid, '5299', 'حساب', 'expense'); EXCEPTION WHEN insufficient_privilege THEN v_blocked := true; END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: anon could execute ai_create_chart_account'; END IF;

  -- ai_post_manual_journal_entry
  v_blocked := false;
  BEGIN PERFORM public.ai_post_manual_journal_entry('aaaa0000-0000-0000-0000-000000000001'::uuid, '2026-12-01'::date, 'x', '[]'::jsonb, 'k1'); EXCEPTION WHEN insufficient_privilege THEN v_blocked := true; END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: anon could execute ai_post_manual_journal_entry'; END IF;

  RAISE NOTICE 'TEST 1 PASSED: anon blocked from all AI tables, views, and RPCs.';
END $$;
ROLLBACK;
SQL

# ---------------------------------------------------------------------------
# TEST 2: cashier & kitchen CANNOT read AI tables or call AI RPCs
# ---------------------------------------------------------------------------
$PSQL -d orbit_v78 <<'SQL'
BEGIN;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111103', true);
SELECT set_config('request.jwt.claim.role', 'authenticated', true);
DO $$
DECLARE
  v_cnt     INTEGER;
  v_blocked BOOLEAN;
BEGIN
  -- RLS returns 0 rows for cashier
  SELECT count(*) INTO v_cnt FROM public.ai_provider_settings;
  IF v_cnt <> 0 THEN RAISE EXCEPTION 'FAIL: cashier saw % rows in ai_provider_settings', v_cnt; END IF;

  SELECT count(*) INTO v_cnt FROM public.ai_action_proposals;
  IF v_cnt <> 0 THEN RAISE EXCEPTION 'FAIL: cashier saw % rows in ai_action_proposals', v_cnt; END IF;

  SELECT count(*) INTO v_cnt FROM public.ai_action_logs;
  IF v_cnt <> 0 THEN RAISE EXCEPTION 'FAIL: cashier saw % rows in ai_action_logs', v_cnt; END IF;

  -- Direct select on v_ai_orders must fail with insufficient_privilege
  v_blocked := false;
  BEGIN SELECT count(*) INTO v_cnt FROM public.v_ai_orders; EXCEPTION WHEN insufficient_privilege THEN v_blocked := true; END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: authenticated could directly query v_ai_orders'; END IF;

  -- RPCs must raise FORBIDDEN
  v_blocked := false;
  BEGIN PERFORM public.run_ai_readonly_report('aaaa0000-0000-0000-0000-000000000001'::uuid, 'SELECT * FROM v_ai_orders', 10); EXCEPTION WHEN OTHERS THEN IF SQLERRM LIKE '%FORBIDDEN%' THEN v_blocked := true; END IF; END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: cashier could call run_ai_readonly_report'; END IF;

  v_blocked := false;
  BEGIN PERFORM public.ai_create_chart_account('aaaa0000-0000-0000-0000-000000000001'::uuid, '5299', 'حساب كاشير', 'expense'); EXCEPTION WHEN OTHERS THEN IF SQLERRM LIKE '%FORBIDDEN%' THEN v_blocked := true; END IF; END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: cashier could call ai_create_chart_account'; END IF;

  v_blocked := false;
  BEGIN PERFORM public.ai_post_manual_journal_entry('aaaa0000-0000-0000-0000-000000000001'::uuid, '2026-12-01'::date, 'قيد كاشير', '[]'::jsonb, 'c1'); EXCEPTION WHEN OTHERS THEN IF SQLERRM LIKE '%FORBIDDEN%' THEN v_blocked := true; END IF; END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: cashier could call ai_post_manual_journal_entry'; END IF;

  -- Switch to kitchen and confirm also blocked
  PERFORM set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111104', true);
  v_blocked := false;
  BEGIN PERFORM public.run_ai_readonly_report('aaaa0000-0000-0000-0000-000000000001'::uuid, 'SELECT * FROM v_ai_orders', 10); EXCEPTION WHEN OTHERS THEN IF SQLERRM LIKE '%FORBIDDEN%' THEN v_blocked := true; END IF; END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: kitchen could call run_ai_readonly_report'; END IF;

  RAISE NOTICE 'TEST 2 PASSED: cashier & kitchen strictly blocked from AI tables, views, and RPCs.';
END $$;
ROLLBACK;
SQL

# ---------------------------------------------------------------------------
# TEST 3: owner column-level protection on ai_provider_settings & manager exclusion
# ---------------------------------------------------------------------------
$PSQL -d orbit_v78 <<'SQL'
BEGIN;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111101', true);
SELECT set_config('request.jwt.claim.role', 'authenticated', true);
DO $$
DECLARE
  v_blocked BOOLEAN;
  v_tmp     TEXT;
  v_row     RECORD;
  v_cnt     INTEGER;
BEGIN
  -- owner CANNOT select encrypted_api_key
  v_blocked := false;
  BEGIN SELECT encrypted_api_key INTO v_tmp FROM public.ai_provider_settings LIMIT 1; EXCEPTION WHEN insufficient_privilege THEN v_blocked := true; END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: owner could SELECT encrypted_api_key'; END IF;

  -- owner CANNOT select key_iv
  v_blocked := false;
  BEGIN SELECT key_iv INTO v_tmp FROM public.ai_provider_settings LIMIT 1; EXCEPTION WHEN insufficient_privilege THEN v_blocked := true; END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: owner could SELECT key_iv'; END IF;

  -- owner CANNOT direct-write to ai_provider_settings
  v_blocked := false;
  BEGIN UPDATE public.ai_provider_settings SET model = 'hacked'; EXCEPTION WHEN insufficient_privilege THEN v_blocked := true; END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: owner could UPDATE ai_provider_settings directly'; END IF;

  -- owner CAN select safe columns (and only sees Restaurant A, not B)
  SELECT count(*) INTO v_cnt FROM public.ai_provider_settings;
  IF v_cnt <> 1 THEN RAISE EXCEPTION 'FAIL: owner expected 1 row in ai_provider_settings, got %', v_cnt; END IF;

  SELECT provider, model, key_last4, voice_mode, is_enabled INTO v_row
  FROM public.ai_provider_settings
  WHERE restaurant_id = 'aaaa0000-0000-0000-0000-000000000001'::uuid;
  IF v_row.provider <> 'gemini' OR v_row.key_last4 <> '9A8B' THEN
    RAISE EXCEPTION 'FAIL: unexpected settings row for owner A: %', v_row;
  END IF;

  -- manager sees 0 rows in ai_provider_settings (owner-only policy)
  PERFORM set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111102', true);
  SELECT count(*) INTO v_cnt FROM public.ai_provider_settings;
  IF v_cnt <> 0 THEN RAISE EXCEPTION 'FAIL: manager saw % rows in ai_provider_settings', v_cnt; END IF;

  -- manager CAN read ai_action_proposals and ai_action_logs for Restaurant A
  SELECT count(*) INTO v_cnt FROM public.ai_action_proposals;
  IF v_cnt <> 1 THEN RAISE EXCEPTION 'FAIL: manager expected 1 proposal, got %', v_cnt; END IF;

  SELECT count(*) INTO v_cnt FROM public.ai_action_logs;
  IF v_cnt <> 1 THEN RAISE EXCEPTION 'FAIL: manager expected 1 log, got %', v_cnt; END IF;

  RAISE NOTICE 'TEST 3 PASSED: column-level vault protection and owner/manager RLS verified.';
END $$;
ROLLBACK;
SQL

# ---------------------------------------------------------------------------
# TEST 4: run_ai_readonly_report tenant isolation, truncation, CTEs & SQLi defense
# (Runs in a clean read-only transaction so transaction_read_only = on activates!)
# ---------------------------------------------------------------------------
$PSQL -d orbit_v78 <<'SQL'
BEGIN;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111101', true);
SELECT set_config('request.jwt.claim.role', 'authenticated', true);
DO $$
DECLARE
  v_rest_a  UUID := 'aaaa0000-0000-0000-0000-000000000001';
  v_rest_b  UUID := 'bbbb0000-0000-0000-0000-000000000002';
  v_res     JSONB;
  v_blocked BOOLEAN;
  v_bad_sql TEXT;
  v_attacks TEXT[] := ARRAY[
    'SELECT * FROM v_ai_orders; DROP TABLE public.orders',
    'DELETE FROM v_ai_orders',
    'UPDATE v_ai_orders SET status = ''cancelled''',
    'INSERT INTO ai_action_logs (restaurant_id, actor_user_id, actor_role, event_type) VALUES (''aaaa0000-0000-0000-0000-000000000001'', ''11111111-1111-1111-1111-111111111101'', ''owner'', ''chat_read'')',
    'SELECT * FROM auth.users',
    'SELECT * FROM ai_provider_settings',
    'SELECT * FROM public.orders',
    'SELECT * FROM orders',
    'SELECT * FROM v_ai_orders o, public.orders o2',
    'SELECT * FROM v_ai_orders o, orders o2',
    'SELECT * FROM "orders"',
    'SELECT * FROM pg_shadow',
    'SELECT * FROM information_schema.tables',
    'SELECT * FROM v_ai_orders -- comment',
    'SELECT * FROM v_ai_orders /* block comment */',
    'SELECT * FROM v_ai_orders FOR UPDATE',
    'SELECT set_config(''app.ai_restaurant_id'', ''bbbb0000-0000-0000-0000-000000000002'', true) FROM v_ai_orders'
  ];
BEGIN
  -- 4A: Tenant A query WITHOUT WHERE clause must ONLY return Tenant A's 2 orders (never Tenant B)
  v_res := public.run_ai_readonly_report(v_rest_a, 'SELECT customer_name, total_amount FROM v_ai_orders ORDER BY customer_name', 200);
  IF (v_res->>'ok')::boolean IS NOT TRUE OR (v_res->>'row_count')::int <> 2 OR (v_res->>'truncated')::boolean IS NOT FALSE THEN
    RAISE EXCEPTION 'FAIL: unexpected v_ai_orders result: %', v_res;
  END IF;
  IF v_res::text LIKE '%عميلة B%' THEN
    RAISE EXCEPTION 'FAIL: CROSS-TENANT LEAK in v_ai_orders: %', v_res;
  END IF;

  -- 4B: v_ai_expenses isolation
  v_res := public.run_ai_readonly_report(v_rest_a, 'SELECT category, amount, note FROM v_ai_expenses', 50);
  IF (v_res->>'row_count')::int <> 1 OR v_res::text LIKE '%9900%' THEN
    RAISE EXCEPTION 'FAIL: unexpected v_ai_expenses result: %', v_res;
  END IF;

  -- 4C: v_ai_couriers excludes pin_hash and isolates tenant
  v_res := public.run_ai_readonly_report(v_rest_a, 'SELECT * FROM v_ai_couriers', 50);
  IF (v_res->>'row_count')::int <> 1 OR v_res::text LIKE '%pin_hash%' OR v_res::text LIKE '%SECRET_HASH%' THEN
    RAISE EXCEPTION 'FAIL: v_ai_couriers leaked pin_hash or cross-tenant row: %', v_res;
  END IF;

  -- 4D: CTE + EXTRACT(... FROM ...) + JOIN across v_ai_* views works cleanly
  v_res := public.run_ai_readonly_report(
    v_rest_a,
    'WITH monthly AS (
       SELECT EXTRACT(MONTH FROM o.service_date)::int AS m, SUM(oi.line_total) AS rev
       FROM v_ai_orders o
       JOIN v_ai_order_items oi ON oi.order_id = o.id
       GROUP BY 1
     )
     SELECT m, rev FROM monthly',
    50
  );
  IF (v_res->>'ok')::boolean IS NOT TRUE OR (v_res->>'row_count')::int < 1 THEN
    RAISE EXCEPTION 'FAIL: CTE + EXTRACT query failed: %', v_res;
  END IF;

  -- 4E: Truncation test (2 orders with p_max_rows = 1 -> row_count = 1, truncated = true)
  v_res := public.run_ai_readonly_report(v_rest_a, 'SELECT id FROM v_ai_orders', 1);
  IF (v_res->>'row_count')::int <> 1 OR (v_res->>'truncated')::boolean IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL: truncation check failed: %', v_res;
  END IF;

  -- 4F: Cross-tenant call (Owner A calling for Restaurant B) must raise FORBIDDEN
  v_blocked := false;
  BEGIN
    PERFORM public.run_ai_readonly_report(v_rest_b, 'SELECT * FROM v_ai_orders', 10);
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%FORBIDDEN%' THEN v_blocked := true; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: Owner A could run report for Restaurant B'; END IF;

  -- 4G: All SQL injection / unauthorized relation attacks MUST be rejected
  FOREACH v_bad_sql IN ARRAY v_attacks
  LOOP
    v_blocked := false;
    BEGIN
      PERFORM public.run_ai_readonly_report(v_rest_a, v_bad_sql, 10);
    EXCEPTION WHEN OTHERS THEN
      IF SQLERRM LIKE '%UNSAFE_SQL%' THEN v_blocked := true; END IF;
    END;
    IF NOT v_blocked THEN
      RAISE EXCEPTION 'FAIL: Unsafe SQL was NOT blocked: %', v_bad_sql;
    END IF;
  END LOOP;

  RAISE NOTICE 'TEST 4 PASSED: run_ai_readonly_report isolation, CTEs, truncation, and % SQLi attacks verified.', array_length(v_attacks, 1);
END $$;
ROLLBACK;
SQL

# ---------------------------------------------------------------------------
# TEST 5: ai_action_logs immutability (UPDATE and DELETE must raise IMMUTABLE_AI_LOG)
# ---------------------------------------------------------------------------
$PSQL -d orbit_v78 <<'SQL'
DO $$
DECLARE
  v_blocked BOOLEAN;
BEGIN
  v_blocked := false;
  BEGIN
    UPDATE public.ai_action_logs SET status = 'tampered';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%IMMUTABLE_AI_LOG%' THEN v_blocked := true; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: UPDATE on ai_action_logs was NOT blocked'; END IF;

  v_blocked := false;
  BEGIN
    DELETE FROM public.ai_action_logs;
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%IMMUTABLE_AI_LOG%' THEN v_blocked := true; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: DELETE on ai_action_logs was NOT blocked'; END IF;

  RAISE NOTICE 'TEST 5 PASSED: ai_action_logs immutability trigger enforced (IMMUTABLE_AI_LOG).';
END $$;
SQL

# ---------------------------------------------------------------------------
# TEST 6: ai_create_chart_account & ai_post_manual_journal_entry validation
# ---------------------------------------------------------------------------
$PSQL -d orbit_v78 <<'SQL'
BEGIN;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111102', true); -- manager A
SELECT set_config('request.jwt.claim.role', 'authenticated', true);
DO $$
DECLARE
  v_rest_a  UUID := 'aaaa0000-0000-0000-0000-000000000001';
  v_res     JSONB;
  v_res2    JSONB;
  v_is_sys  BOOLEAN;
  v_blocked BOOLEAN;
BEGIN
  -- 6A: Create valid non-system expense account under parent group '5000'
  v_res := public.ai_create_chart_account(v_rest_a, '5288', 'مصروف تغليف فاخر', 'expense', '5000', false);
  IF (v_res->>'ok')::boolean IS NOT TRUE OR v_res->>'code' <> '5288' OR v_res->>'normal_balance' <> 'debit' THEN
    RAISE EXCEPTION 'FAIL: ai_create_chart_account returned unexpected result: %', v_res;
  END IF;

  SELECT is_system INTO v_is_sys FROM public.chart_of_accounts WHERE id = (v_res->>'account_id')::uuid;
  IF v_is_sys IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL: newly created AI COA account must have is_system = false';
  END IF;

  -- 6B: Duplicate code rejected
  v_blocked := false;
  BEGIN
    PERFORM public.ai_create_chart_account(v_rest_a, '5288', 'مكرر', 'expense', '5000', false);
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%DUPLICATE_ACCOUNT_CODE%' THEN v_blocked := true; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: duplicate account code was not rejected'; END IF;

  -- 6C: Invalid account type rejected
  v_blocked := false;
  BEGIN
    PERFORM public.ai_create_chart_account(v_rest_a, '5289', 'نوع خاطئ', 'crypto', NULL, false);
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%INVALID_ACCOUNT_TYPE%' THEN v_blocked := true; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: invalid account type was not rejected'; END IF;

  -- 6D: Non-group parent rejected
  v_blocked := false;
  BEGIN
    PERFORM public.ai_create_chart_account(v_rest_a, '5291', 'أب غير تجميعي', 'expense', '5288', false);
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%COA_PARENT_NOT_GROUP%' THEN v_blocked := true; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: non-group parent was not rejected'; END IF;

  -- 6E: ai_post_manual_journal_entry valid balanced 3dp LYD entry + idempotency
  v_res := public.ai_post_manual_journal_entry(
    v_rest_a,
    '2026-12-08'::date,
    'قيد يدوي مصروف تغليف',
    jsonb_build_array(
      jsonb_build_object('account_code', '5288', 'debit', 125.750, 'credit', 0, 'memo', 'تغليف'),
      jsonb_build_object('account_code', '1110', 'debit', 0, 'credit', 125.750, 'memo', 'نقدية')
    ),
    'ai-je-1'
  );
  IF (v_res->>'ok')::boolean IS NOT TRUE OR (v_res->>'total_debit')::numeric <> 125.750 THEN
    RAISE EXCEPTION 'FAIL: valid manual JE failed: %', v_res;
  END IF;

  v_res2 := public.ai_post_manual_journal_entry(
    v_rest_a,
    '2026-12-08'::date,
    'قيد يدوي مصروف تغليف',
    jsonb_build_array(
      jsonb_build_object('account_code', '5288', 'debit', 125.750, 'credit', 0),
      jsonb_build_object('account_code', '1110', 'debit', 0, 'credit', 125.750)
    ),
    'ai-je-1'
  );
  IF (v_res2->>'idempotent_replay')::boolean IS NOT TRUE OR v_res2->>'journal_entry_id' <> v_res->>'journal_entry_id' THEN
    RAISE EXCEPTION 'FAIL: manual JE idempotency replay failed: %', v_res2;
  END IF;

  -- 6F: Unbalanced manual JE rejected
  v_blocked := false;
  BEGIN
    PERFORM public.ai_post_manual_journal_entry(
      v_rest_a, '2026-12-08'::date, 'قيد غير متوازن',
      jsonb_build_array(
        jsonb_build_object('account_code', '5288', 'debit', 100.000, 'credit', 0),
        jsonb_build_object('account_code', '1110', 'debit', 0, 'credit', 99.000)
      ),
      'ai-je-unbal'
    );
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%UNBALANCED_JOURNAL_ENTRY%' THEN v_blocked := true; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: unbalanced manual JE was not rejected'; END IF;

  -- 6G: 4-decimal-place precision rejected
  v_blocked := false;
  BEGIN
    PERFORM public.ai_post_manual_journal_entry(
      v_rest_a, '2026-12-08'::date, 'دقة خاطئة',
      jsonb_build_array(
        jsonb_build_object('account_code', '5288', 'debit', 10.1234, 'credit', 0),
        jsonb_build_object('account_code', '1110', 'debit', 0, 'credit', 10.1234)
      ),
      'ai-je-4dp'
    );
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%INVALID_PRECISION%' THEN v_blocked := true; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: 4dp manual JE was not rejected'; END IF;

  -- 6H: Group account posting rejected
  v_blocked := false;
  BEGIN
    PERFORM public.ai_post_manual_journal_entry(
      v_rest_a, '2026-12-08'::date, 'حساب تجميعي',
      jsonb_build_array(
        jsonb_build_object('account_code', '5000', 'debit', 10.000, 'credit', 0),
        jsonb_build_object('account_code', '1110', 'debit', 0, 'credit', 10.000)
      ),
      'ai-je-grp'
    );
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%GROUP_ACCOUNT_POSTING_FORBIDDEN%' THEN v_blocked := true; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: group account manual JE was not rejected'; END IF;

  -- 6I: Protected inventory system control account rejected
  v_blocked := false;
  BEGIN
    PERFORM public.ai_post_manual_journal_entry(
      v_rest_a, '2026-12-08'::date, 'حساب مخزون محمي',
      jsonb_build_array(
        jsonb_build_object('account_code', '1200', 'debit', 10.000, 'credit', 0),
        jsonb_build_object('account_code', '1110', 'debit', 0, 'credit', 10.000)
      ),
      'ai-je-inv'
    );
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%SYSTEM_CONTROL_ACCOUNT_PROTECTED%' THEN v_blocked := true; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: protected inventory control account manual JE was not rejected'; END IF;

  RAISE NOTICE 'TEST 6 PASSED: ai_create_chart_account & ai_post_manual_journal_entry verified.';
END $$;
COMMIT;
SQL

echo "PASS: tests/test_v78_p1_ai_db.sh"
