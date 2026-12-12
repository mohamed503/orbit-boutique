#!/usr/bin/env bash
set -euo pipefail
export PGTZ=Africa/Tripoli

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

PG_BIN="${PG_BIN:-/usr/lib/postgresql/15/bin}"
PGDATA="/tmp/pgdata_orbit_v77_p0_$$"
PGPORT=$((5840 + ($$ % 300)))

cleanup() {
  if [ -d "$PGDATA" ]; then
    "$PG_BIN/pg_ctl" -D "$PGDATA" -m immediate stop >/dev/null 2>&1 || true
    rm -rf "$PGDATA"
  fi
  rm -f "/tmp/pg_orbit_v77_p0_$$.log"
}
trap cleanup EXIT

"$PG_BIN/initdb" -D "$PGDATA" -U postgres --auth=trust --encoding=UTF8 --locale=C.UTF-8 >/dev/null
"$PG_BIN/pg_ctl" -D "$PGDATA" -l "/tmp/pg_orbit_v77_p0_$$.log" -o "-k /tmp -p $PGPORT -c listen_addresses=''" start >/dev/null

PSQL="$PG_BIN/psql -h /tmp -p $PGPORT -U postgres -v ON_ERROR_STOP=1 -t -A"
$PSQL -c "CREATE DATABASE orbit_v77;" >/dev/null

$PSQL -d orbit_v77 <<'SQL' >/dev/null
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

$PSQL -d orbit_v77 -f supabase/core.sql >/dev/null
$PSQL -d orbit_v77 -f supabase/store.sql >/dev/null
for f in supabase/migrations/[0-9]*.sql; do
  $PSQL -d orbit_v77 -f "$f" >/dev/null
done

echo "[v7.7.0 Phase 1] Schema + migrations 001..036 loaded cleanly."

$PSQL -d orbit_v77 <<'SQL'
DO $$
DECLARE
  v_owner   UUID := '11111111-1111-1111-1111-111111111111';
  v_mgr     UUID := '22222222-2222-2222-2222-222222222222';
  v_rest    UUID := '33333333-3333-3333-3333-333333333333';
  v_cat     UUID := '33333333-3333-3333-3333-333333333334';
  v_prod    UUID := '44444444-4444-4444-4444-444444444444';
  v_var     UUID := '55555555-5555-5555-5555-555555555555';
  v_ord_res JSONB;
  v_ord_id  UUID;
  v_oi_id   UUID;
  v_dep_res JSONB;
  v_sale_res JSONB;
  v_eq_res  JSONB;
  v_rev_res JSONB;
  v_pl_pre  JSONB;
  v_pl_post JSONB;
  v_blocked BOOLEAN := false;
BEGIN
  INSERT INTO auth.users (id, email) VALUES (v_owner, 'owner@v77.test'), (v_mgr, 'mgr@v77.test');
  INSERT INTO public.restaurants (id, owner_id, slug, name, is_active) VALUES (v_rest, v_owner, 'v77-test', 'Orbit v77 Test', true);
  INSERT INTO public.restaurant_staff (restaurant_id, user_id, role, is_active) VALUES
    (v_rest, v_owner, 'owner', true),
    (v_rest, v_mgr,   'manager', true);

  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);

  PERFORM public.seed_default_coa(v_rest);

  INSERT INTO public.categories (id, restaurant_id, name, is_active)
  VALUES (v_cat, v_rest, 'عبايات', true);

  INSERT INTO public.products (id, restaurant_id, category_id, name, slug, base_price, is_active)
  VALUES (v_prod, v_rest, v_cat, 'عباية اختبار v77', 'abaya-v77', 200.000, true);

  INSERT INTO public.product_variants (id, restaurant_id, product_id, sku, price, cost_price, moving_avg_cost, stock_qty, is_active, is_dynamic)
  VALUES (v_var, v_rest, v_prod, 'SKU-V77-1', 200.000, 100.000, 100.0000, 10, true, false);

  -- Create order + deposit + post sale in 2025-12-15
  v_ord_res := public.create_odoo_store_order(
    v_rest, 'عميلة اختبار', '0911234567', '0911234567', 'طرابلس',
    NULL, NULL, 0, 0, 'test',
    jsonb_build_array(jsonb_build_object('product_id', v_prod, 'variant_id', v_var, 'qty', 2, 'variant_label', 'M')),
    NULL, NULL, 'v77-ord-1', NULL, NULL, NULL, NULL, NULL, NULL
  );
  v_ord_id := (v_ord_res->>'order_id')::uuid;
  SELECT id INTO v_oi_id FROM public.order_items WHERE order_id = v_ord_id LIMIT 1;

  v_dep_res := public.record_customer_deposit_accounting(v_rest, v_ord_id, 50.000, '1110', '2025-12-15'::date, 'عربون اختبار', 'v77-dep-1');
  v_sale_res := public.post_order_sale_accounting(v_ord_id, '2025-12-15'::date, 'cod');

  -- 1) AUD-01: reverse_journal_entry MUST block operational subledger entries (sales, deposit)
  v_blocked := false;
  BEGIN
    PERFORM public.reverse_journal_entry((v_sale_res->>'journal_entry_id')::uuid, '2025-12-16'::date, 'محاولة عكس قيد مبيعات تشغيلي مباشرة');
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%SUBLEDGER_REVERSAL_FORBIDDEN%' THEN v_blocked := true; ELSE RAISE; END IF;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'AUD-01 FAIL: reverse_journal_entry allowed direct reversal of sales JE';
  END IF;

  v_blocked := false;
  BEGIN
    PERFORM public.reverse_journal_entry((v_dep_res->>'journal_entry_id')::uuid, '2025-12-16'::date, 'محاولة عكس قيد عربون تشغيلي مباشرة');
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%SUBLEDGER_REVERSAL_FORBIDDEN%' THEN v_blocked := true; ELSE RAISE; END IF;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'AUD-01 FAIL: reverse_journal_entry allowed direct reversal of deposit JE';
  END IF;

  -- Verify non-subledger owner_equity JE is STILL reversible by owner
  v_eq_res := public.post_owner_equity_transaction(v_rest, 'drawing', 25.000, '1110', '2025-12-15'::date, 'سحب تجريبي', 'v77-eq-1');
  v_rev_res := public.reverse_journal_entry((v_eq_res->>'journal_entry_id')::uuid, '2025-12-16'::date, 'عكس قيد مسحوبات مالك مسموح به');
  IF COALESCE((v_rev_res->>'ok')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'AUD-01 FAIL: owner_equity reversal should remain allowed';
  END IF;

  -- 2) AUD-02: get_income_statement MUST preserve historical P&L after close_fiscal_year_to_retained_earnings
  v_pl_pre := public.get_income_statement(v_rest, '2025-01-01'::date, '2025-12-31'::date);
  IF (v_pl_pre->>'net_revenue')::numeric <> 400.000 OR (v_pl_pre->>'net_profit')::numeric <> 200.000 THEN
    RAISE EXCEPTION 'AUD-02 SETUP FAIL: unexpected pre-close P&L: %', v_pl_pre;
  END IF;

  PERFORM public.close_fiscal_year_to_retained_earnings(v_rest, 2025);

  v_pl_post := public.get_income_statement(v_rest, '2025-01-01'::date, '2025-12-31'::date);
  IF (v_pl_post->>'net_revenue')::numeric <> 400.000 OR (v_pl_post->>'net_profit')::numeric <> 200.000 THEN
    RAISE EXCEPTION 'AUD-02 FAIL: year-end closing corrupted historical P&L! pre=% post=%', v_pl_pre, v_pl_post;
  END IF;

  -- 3) AUD-03: System accounts in chart_of_accounts MUST be immutable (trigger + RLS)
  v_blocked := false;
  BEGIN
    UPDATE public.chart_of_accounts
    SET is_system = false
    WHERE restaurant_id = v_rest AND code = '1110';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%COA_SYSTEM_ACCOUNT_IMMUTABLE%' THEN v_blocked := true; ELSE RAISE; END IF;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'AUD-03 FAIL: trigger allowed flipping is_system=false on system account 1110';
  END IF;

  v_blocked := false;
  BEGIN
    UPDATE public.chart_of_accounts
    SET is_active = false
    WHERE restaurant_id = v_rest AND code = '4100';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%COA_SYSTEM_ACCOUNT_IMMUTABLE%' THEN v_blocked := true; ELSE RAISE; END IF;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'AUD-03 FAIL: trigger allowed deactivating system account 4100';
  END IF;

  RAISE NOTICE 'ALL v7.7.0 Phase 1 (P0) assertions PASSED (AUD-01, AUD-02, AUD-03).';
END $$;

-- Verify RLS as authenticated manager cannot UPDATE or INSERT fake system accounts
BEGIN;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '22222222-2222-2222-2222-222222222222', true);
SELECT set_config('request.jwt.claim.role', 'authenticated', true);

DO $$
DECLARE
  v_rows INTEGER;
  v_blocked BOOLEAN := false;
BEGIN
  UPDATE public.chart_of_accounts
  SET name_ar = 'حساب مخترق'
  WHERE restaurant_id = '33333333-3333-3333-3333-333333333333' AND code = '1110';
  GET DIAGNOSTICS v_rows = ROW_COUNT;
  IF v_rows <> 0 THEN
    RAISE EXCEPTION 'AUD-03 RLS FAIL: manager updated system account 1110 (rows=%)', v_rows;
  END IF;

  BEGIN
    INSERT INTO public.chart_of_accounts (restaurant_id, code, name_ar, account_type, normal_balance, is_system, system_key)
    VALUES ('33333333-3333-3333-3333-333333333333', '9999', 'حساب مزور', 'asset', 'debit', true, 'FAKE_SYS');
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := true;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'AUD-03 RLS FAIL: manager inserted fake is_system=true account';
  END IF;

  -- Legitimate non-system custom account insert by manager MUST still succeed
  INSERT INTO public.chart_of_accounts (restaurant_id, code, name_ar, account_type, normal_balance, is_system)
  VALUES ('33333333-3333-3333-3333-333333333333', '5299', 'مصروف مخصص اختبار', 'expense', 'debit', false);
END $$;
COMMIT;
SQL

echo "PASS: tests/test_v77_p0_regression.sh"
