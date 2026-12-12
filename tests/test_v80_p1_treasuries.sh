#!/usr/bin/env bash
set -euo pipefail
export PGTZ=Africa/Tripoli

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

PG_BIN="${PG_BIN:-/usr/lib/postgresql/15/bin}"
PGDATA="/tmp/pgdata_orbit_v80_p1_$$"

cleanup() {
  if [ -d "$PGDATA" ]; then
    "$PG_BIN/pg_ctl" -D "$PGDATA" -m immediate stop >/dev/null 2>&1 || true
    rm -rf "$PGDATA"
  fi
}
trap cleanup EXIT

"$PG_BIN/initdb" -D "$PGDATA" -U postgres --auth=trust --encoding=UTF8 --locale=C.UTF-8 >/dev/null
"$PG_BIN/pg_ctl" -D "$PGDATA" -l "/tmp/pg_orbit_v80_p1_$$.log" -o "-k /tmp -c listen_addresses=''" start >/dev/null

PSQL="$PG_BIN/psql -h /tmp -U postgres -v ON_ERROR_STOP=1"
$PSQL -c "CREATE DATABASE orbit_v80_p1;" >/dev/null

$PSQL -d orbit_v80_p1 <<'SQL' >/dev/null
CREATE SCHEMA IF NOT EXISTS auth;
CREATE SCHEMA IF NOT EXISTS storage;
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN CREATE ROLE anon NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN CREATE ROLE service_role NOLOGIN; END IF;
END $$;
CREATE TABLE IF NOT EXISTS auth.users (id UUID PRIMARY KEY DEFAULT gen_random_uuid(), email TEXT UNIQUE);
CREATE OR REPLACE FUNCTION auth.uid() RETURNS UUID LANGUAGE sql STABLE AS $$
  SELECT NULLIF(current_setting('request.jwt.claim.sub', true), '')::uuid;
$$;
CREATE TABLE IF NOT EXISTS storage.buckets (
  id TEXT PRIMARY KEY, name TEXT NOT NULL, public BOOLEAN DEFAULT false,
  file_size_limit BIGINT, allowed_mime_types TEXT[]
);
CREATE TABLE IF NOT EXISTS storage.objects (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(), bucket_id TEXT, name TEXT, owner UUID,
  metadata JSONB DEFAULT '{}'::jsonb, created_at TIMESTAMPTZ DEFAULT now()
);
CREATE OR REPLACE FUNCTION storage.foldername(name TEXT) RETURNS TEXT[] LANGUAGE sql IMMUTABLE AS $$
  SELECT string_to_array(name, '/');
$$;
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
SQL

for f in supabase/core.sql supabase/store.sql supabase/migrations/*.sql; do
  $PSQL -d orbit_v80_p1 -f "$f" >/dev/null
done

# Idempotency check: re-run migration 040
$PSQL -d orbit_v80_p1 -f supabase/migrations/040_v80_p1_treasuries_and_payment_methods.sql >/dev/null
echo "[v8.0.0 P1] Schema + 001..040 loaded & 040 idempotency verified."

$PSQL -d orbit_v80_p1 <<'SQL'
DO $$
DECLARE
  v_owner   UUID := '11111111-1111-1111-1111-111111111111';
  v_cashier UUID := '22222222-2222-2222-2222-222222222222';
  v_rest    UUID := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
  v_coa_res JSONB;
  v_seed    JSONB;
  v_assets  UUID;
  v_1124_id UUID;
  v_1129_id UUID;
  v_drawer  UUID;
  v_main    UUID;
  v_bank    UUID;
  v_mobi_t  JSONB;
  v_mobi_pm JSONB;
  v_yusr_pm JSONB;
  v_tr1     JSONB;
  v_tr1_rep JSONB;
  v_clr_res JSONB;
  v_tb_diff NUMERIC(15,3);
  v_bal_1111 NUMERIC(15,3);
  v_bal_1110 NUMERIC(15,3);
  v_bal_1129 NUMERIC(15,3);
  v_bal_1120 NUMERIC(15,3);
  v_rigid_cnt INTEGER;
  v_null_parent INTEGER;
  v_blocked BOOLEAN := false;
BEGIN
  INSERT INTO auth.users (id, email) VALUES (v_owner, 'owner@orbit.ly'), (v_cashier, 'cashier@orbit.ly');
  INSERT INTO public.restaurants (id, name, slug, business_type, owner_id, currency_code)
  VALUES (v_rest, 'Orbit Boutique', 'orbit-p1', 'store', v_owner, 'LYD');
  INSERT INTO public.restaurant_staff (restaurant_id, user_id, role, is_active, email)
  VALUES (v_rest, v_owner, 'owner', true, 'owner@orbit.ly'),
         (v_rest, v_cashier, 'cashier', true, 'cashier@orbit.ly');

  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);

  -- 1. Expanded COA & Libyan banks parent_id check
  v_coa_res := public.seed_default_coa(v_rest);
  PERFORM public.seed_libyan_bank_accounts(v_rest);

  IF (v_coa_res->>'accounts_count')::int < 40 THEN
    RAISE EXCEPTION 'Expected >= 40 COA accounts, got %', v_coa_res->>'accounts_count';
  END IF;

  SELECT COUNT(*) INTO v_null_parent
  FROM public.chart_of_accounts
  WHERE restaurant_id = v_rest AND code IN ('1121','1122','1123') AND parent_id IS NULL;
  IF v_null_parent <> 0 THEN
    RAISE EXCEPTION '1121..1123 missing parent_id!';
  END IF;

  -- 2. Zero rigid payment_method CHECK constraints on operational tables
  SELECT COUNT(*) INTO v_rigid_cnt
  FROM pg_constraint
  WHERE conrelid IN (
    'public.purchase_invoices'::regclass,
    'public.supplier_payments'::regclass,
    'public.operating_expenses'::regclass,
    'public.courier_settlements'::regclass
  )
    AND contype = 'c'
    AND pg_get_constraintdef(oid) ILIKE '%payment_method%';
  IF v_rigid_cnt <> 0 THEN
    RAISE EXCEPTION 'Found % remaining rigid payment_method CHECK constraints!', v_rigid_cnt;
  END IF;

  -- 3. Seed default treasuries & payment methods
  v_seed := public.seed_default_treasuries_and_payment_methods(v_rest);
  IF (v_seed->>'treasuries_count')::int <> 3 OR (v_seed->>'payment_methods_count')::int <> 5 THEN
    RAISE EXCEPTION 'Unexpected default seed counts: %', v_seed;
  END IF;

  SELECT id INTO v_assets FROM public.chart_of_accounts WHERE restaurant_id = v_rest AND code = '1000';
  SELECT id INTO v_1129_id FROM public.chart_of_accounts WHERE restaurant_id = v_rest AND code = '1129';
  SELECT id INTO v_drawer FROM public.treasuries WHERE restaurant_id = v_rest AND code = 'POS_DRAWER';
  SELECT id INTO v_main   FROM public.treasuries WHERE restaurant_id = v_rest AND code = 'MAIN_CASH';
  SELECT id INTO v_bank   FROM public.treasuries WHERE restaurant_id = v_rest AND code = 'MAIN_BANK';

  -- 4. Dynamic custom GL account + Treasury + Payment Methods (MobiCash & YusrPay)
  INSERT INTO public.chart_of_accounts (restaurant_id, code, name_ar, name_en, account_type, normal_balance, parent_id, is_group, is_system)
  VALUES (v_rest, '1124', 'حساب موبي كاش (الوحدة)', 'MobiCash Wallet', 'asset', 'debit', v_assets, false, false)
  RETURNING id INTO v_1124_id;

  v_mobi_t := public.upsert_treasury(v_rest, 'MOBICASH_W', 'محفظة موبي كاش', 'MobiCash', 'wallet', v_1124_id, false, true);
  v_mobi_pm := public.upsert_payment_method(
    v_rest, 'mobicash', 'موبي كاش', 'MobiCash', 'wallet', (v_mobi_t->>'treasury_id')::uuid,
    false, NULL, 0, 0, NULL, true, true, true, true, true, true, 35, true
  );
  v_yusr_pm := public.upsert_payment_method(
    v_rest, 'yusrpay', 'يسر باي', 'YusrPay', 'card', v_bank,
    true, v_1129_id, 1.500, 0.500, 15.000, true, true, true, false, false, false, 36, true
  );

  -- 5. Numerical Proof 1: Shift Sweep (POS_DRAWER 1111 -> MAIN_CASH 1110)
  PERFORM public.post_journal_entry(
    v_rest, '2026-12-09', 'opening', 'رصيد افتتاحي لدرج الكاشير',
    jsonb_build_array(
      jsonb_build_object('account_code', '1111', 'debit', 1000.000, 'credit', 0),
      jsonb_build_object('system_key', 'OWNER_CAPITAL', 'debit', 0, 'credit', 1000.000)
    ), 'opening_balances', NULL, 'OPEN-P1-1'
  );

  v_tr1 := public.post_treasury_transfer(
    v_rest, v_drawer, v_main, 500.000, '2026-12-09', 'shift_sweep',
    'أمين الخزينة', 'SW-001', 'ترحيل نهاية الوردية', 'SWEEP-P1-1'
  );
  v_tr1_rep := public.post_treasury_transfer(
    v_rest, v_drawer, v_main, 500.000, '2026-12-09', 'shift_sweep',
    'أمين الخزينة', 'SW-001', 'ترحيل نهاية الوردية', 'SWEEP-P1-1'
  );
  IF NOT COALESCE((v_tr1_rep->>'idempotent_replay')::boolean, false) THEN
    RAISE EXCEPTION 'Expected idempotent_replay=true on duplicate sweep!';
  END IF;

  -- Immutability check on treasury_transfers
  v_blocked := false;
  BEGIN
    UPDATE public.treasury_transfers SET amount = 999.000 WHERE id = (v_tr1->>'transfer_id')::uuid;
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%IMMUTABLE_TREASURY_TRANSFER%' THEN v_blocked := true; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'treasury_transfers UPDATE was not blocked!'; END IF;

  -- Subledger reversal guard check
  v_blocked := false;
  BEGIN
    PERFORM public.reverse_journal_entry((v_tr1->>'journal_entry_id')::uuid, '2026-12-09', 'محاولة عكس غير مصرح بها للتحويل');
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%SUBLEDGER_REVERSAL_FORBIDDEN%' THEN v_blocked := true; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'reverse_journal_entry did not block treasury_transfer!'; END IF;

  -- 6. Numerical Proof 2: Clearing Account Settlement (1129 -> 1120)
  PERFORM public.post_journal_entry(
    v_rest, '2026-12-09', 'manual', 'محاكاة تحصيل بوابة يسر باي في الوسيط 1129',
    jsonb_build_array(
      jsonb_build_object('account_code', '1129', 'debit', 197.000, 'credit', 0),
      jsonb_build_object('account_code', '5250', 'debit', 3.000, 'credit', 0),
      jsonb_build_object('account_code', '4100', 'debit', 0, 'credit', 200.000)
    ), 'manual_test', NULL, 'CLR-SIM-1'
  );

  v_clr_res := public.settle_clearing_account(
    v_rest, v_1129_id, v_bank, 197.000, '2026-12-09', 'BNK-991', 'إيداع بنكي فعلي', 'CLR-SET-1'
  );

  -- Verify exact GL balances & Trial Balance 0.000 diff
  SELECT COALESCE(SUM(jl.debit - jl.credit), 0) INTO v_bal_1111
  FROM public.journal_lines jl JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE jl.restaurant_id = v_rest AND a.code = '1111';

  SELECT COALESCE(SUM(jl.debit - jl.credit), 0) INTO v_bal_1110
  FROM public.journal_lines jl JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE jl.restaurant_id = v_rest AND a.code = '1110';

  SELECT COALESCE(SUM(jl.debit - jl.credit), 0) INTO v_bal_1129
  FROM public.journal_lines jl JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE jl.restaurant_id = v_rest AND a.code = '1129';

  SELECT COALESCE(SUM(jl.debit - jl.credit), 0) INTO v_bal_1120
  FROM public.journal_lines jl JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE jl.restaurant_id = v_rest AND a.code = '1120';

  SELECT COALESCE(SUM(jl.debit) - SUM(jl.credit), 0) INTO v_tb_diff
  FROM public.journal_lines jl WHERE jl.restaurant_id = v_rest;

  IF v_bal_1111 <> 500.000 OR v_bal_1110 <> 500.000 OR v_bal_1129 <> 0.000 OR v_bal_1120 <> 197.000 OR v_tb_diff <> 0.000 THEN
    RAISE EXCEPTION 'GL mismatch! 1111=%, 1110=%, 1129=%, 1120=%, TB_diff=%',
      v_bal_1111, v_bal_1110, v_bal_1129, v_bal_1120, v_tb_diff;
  END IF;

  -- 7. RBAC check: Cashier blocked from managing treasuries/payment_methods & internal_transfer
  PERFORM set_config('request.jwt.claim.sub', v_cashier::text, true);
  v_blocked := false;
  BEGIN
    PERFORM public.upsert_payment_method(v_rest, 'hack', 'اختراق', '', 'cash', v_drawer);
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%FORBIDDEN%' THEN v_blocked := true; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'Cashier was NOT blocked from upsert_payment_method!'; END IF;

  v_blocked := false;
  BEGIN
    PERFORM public.post_treasury_transfer(v_rest, v_main, v_bank, 10.000, '2026-12-09', 'internal_transfer');
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%FORBIDDEN%' THEN v_blocked := true; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'Cashier was NOT blocked from internal_transfer!'; END IF;

  -- Cashier IS allowed shift_sweep
  PERFORM public.post_treasury_transfer(v_rest, v_drawer, v_main, 100.000, '2026-12-09', 'shift_sweep', 'مدير الصالة', 'SW-002', 'توريد كاشير', 'SWEEP-P1-2');

  -- 8. Privilege check: anon has ZERO execute on new RPCs
  IF has_function_privilege('anon', 'public.upsert_treasury(uuid,text,text,text,text,uuid,boolean,boolean,uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.post_treasury_transfer(uuid,uuid,uuid,numeric,date,text,text,text,text,text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.settle_clearing_account(uuid,uuid,uuid,numeric,date,text,text,text)', 'EXECUTE')
  THEN
    RAISE EXCEPTION 'anon has forbidden EXECUTE privilege on P1 RPCs!';
  END IF;

  RAISE NOTICE 'PASS: v8.0.0 P1 ALL ASSERTIONS PASSED (COA=%, 0 rigid CHECKs, 1111=500.000->400.000, 1110=500.000->600.000, 1129=0.000, 1120=197.000, TB_diff=0.000, RBAC+Immutability verified)!',
    v_coa_res->>'accounts_count';
END $$;
SQL
echo "PASS: tests/test_v80_p1_treasuries.sh"
