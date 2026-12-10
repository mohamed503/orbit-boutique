#!/usr/bin/env bash
set -euo pipefail
export PGTZ=Africa/Tripoli

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

PG_BIN="${PG_BIN:-/usr/lib/postgresql/15/bin}"
PGDATA="/tmp/pgdata_v85_p1_$$"

cleanup() {
  if [ -d "$PGDATA" ]; then
    "$PG_BIN/pg_ctl" -D "$PGDATA" -m immediate stop >/dev/null 2>&1 || true
    rm -rf "$PGDATA"
  fi
}
trap cleanup EXIT

"$PG_BIN/initdb" -D "$PGDATA" -U postgres --auth=trust --encoding=UTF8 --locale=C.UTF-8 >/dev/null
"$PG_BIN/pg_ctl" -D "$PGDATA" -l "/tmp/pg_v85_p1_$$.log" -o "-k /tmp -c listen_addresses=''" start >/dev/null

PSQL="$PG_BIN/psql -h /tmp -U postgres -v ON_ERROR_STOP=1"
$PSQL -c "CREATE DATABASE orbit_v85_p1;" >/dev/null

$PSQL -d orbit_v85_p1 <<'SQL' >/dev/null
CREATE SCHEMA IF NOT EXISTS auth;
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN CREATE ROLE anon NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN CREATE ROLE service_role NOLOGIN; END IF;
END $$;
CREATE TABLE IF NOT EXISTS auth.users (id UUID PRIMARY KEY DEFAULT gen_random_uuid(), email TEXT UNIQUE);
CREATE OR REPLACE FUNCTION auth.uid() RETURNS UUID LANGUAGE sql STABLE AS $$
  SELECT NULLIF(current_setting('request.jwt.claim.sub', true), '')::UUID;
$$;
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
GRANT USAGE ON SCHEMA auth TO authenticated, service_role;
CREATE SCHEMA IF NOT EXISTS storage;
CREATE TABLE IF NOT EXISTS storage.buckets (id TEXT PRIMARY KEY, name TEXT NOT NULL, public BOOLEAN DEFAULT false, file_size_limit BIGINT, allowed_mime_types TEXT[]);
CREATE TABLE IF NOT EXISTS storage.objects (id UUID PRIMARY KEY DEFAULT gen_random_uuid(), bucket_id TEXT NOT NULL REFERENCES storage.buckets(id), name TEXT NOT NULL, owner UUID, metadata JSONB DEFAULT '{}'::jsonb);
CREATE OR REPLACE FUNCTION storage.foldername(name TEXT) RETURNS TEXT[] LANGUAGE sql IMMUTABLE AS $$
  SELECT (string_to_array(name, '/'))[1:GREATEST(array_length(string_to_array(name, '/'), 1) - 1, 0)];
$$;
GRANT USAGE ON SCHEMA storage TO anon, authenticated, service_role;
GRANT SELECT ON storage.buckets TO anon, authenticated, service_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON storage.objects TO anon, authenticated, service_role;
SQL

echo "=== [1/4] Applying full SQL chain (core -> store -> 001..056) + 056 idempotency ==="
$PSQL -d orbit_v85_p1 -f supabase/core.sql >/dev/null
$PSQL -d orbit_v85_p1 -f supabase/store.sql >/dev/null
for f in supabase/migrations/[0-9]*.sql; do
  $PSQL -d orbit_v85_p1 -f "$f" >/dev/null
done
$PSQL -d orbit_v85_p1 -f supabase/migrations/056_v85_p1_ias2_recon_and_cashflow.sql >/dev/null
echo "  PASS: All 56 migrations applied cleanly + 056 idempotent re-run"

echo "=== [2/4] Proving AUD-01, AUD-02 (Hike & Drop), AUD-06 (IAS 7 Cash Flow), AUD-11 ==="
$PSQL -d orbit_v85_p1 <<'SQL'
DO $$
DECLARE
  v_owner_id   UUID := '11111111-1111-1111-1111-111111111111';
  v_cashier_id UUID := '11111111-1111-1111-1111-111111111112';
  v_rest_id    UUID := '22222222-2222-2222-2222-222222222222';
  v_cat_id     UUID := '33333333-3333-3333-3333-333333333333';
  v_prod_id    UUID := '44444444-4444-4444-4444-444444444444';
  v_var_id     UUID := '55555555-5555-5555-5555-555555555555';
  v_supp_id    UUID := '66666666-6666-6666-6666-666666666666';
  v_ord1       UUID;
  v_ord2       UUID;
  v_ord3       UUID;
  v_ord4       UUID;
  v_res        JSONB;
  v_recon      JSONB;
  v_cf         JSONB;
  v_inv_var    NUMERIC;
  v_liq_gl     NUMERIC;
BEGIN
  INSERT INTO auth.users(id, email) VALUES (v_owner_id, 'owner@v85.ly'), (v_cashier_id, 'cashier@v85.ly');
  INSERT INTO public.restaurants(id, owner_id, slug, name, is_active) VALUES (v_rest_id, v_owner_id, 'v85-boutique', 'V85 Boutique', true);
  INSERT INTO public.restaurant_staff(restaurant_id, user_id, role, is_active, email) VALUES
    (v_rest_id, v_owner_id, 'owner', true, 'owner@v85.ly'),
    (v_rest_id, v_cashier_id, 'cashier', true, 'cashier@v85.ly');

  PERFORM set_config('request.jwt.claim.sub', v_owner_id::text, true);
  PERFORM public.seed_default_coa(v_rest_id);
  PERFORM public.seed_default_treasuries_and_payment_methods(v_rest_id);
  INSERT INTO public.fiscal_periods(restaurant_id, name, start_date, end_date, status)
  VALUES (v_rest_id, 'FY2026', '2026-01-01', '2026-12-31', 'open');

  INSERT INTO public.categories(id, restaurant_id, name, is_active) VALUES (v_cat_id, v_rest_id, 'Abayas', true);
  INSERT INTO public.products(id, restaurant_id, category_id, name, base_price, is_active) VALUES (v_prod_id, v_rest_id, v_cat_id, 'Abaya X', 180.000, true);
  INSERT INTO public.product_variants(id, restaurant_id, product_id, sku, price, cost_price, moving_avg_cost, stock_qty, reserved_qty, is_active)
  VALUES (v_var_id, v_rest_id, v_prod_id, 'SKU-V85-X', 180.000, 0, 0, 0, 0, true);
  INSERT INTO public.suppliers(id, restaurant_id, code, name, phone, is_active) VALUES (v_supp_id, v_rest_id, 'SUP-1', 'Supplier 1', '0910000001', true);

  -- Opening cash 10,000 LYD
  PERFORM public.post_opening_balances(v_rest_id, '2026-01-01', 10000.000, 0, '[]'::jsonb, 'Opening', 'v85-open-1');

  -- Baseline purchase: 10 units @ 100.000
  PERFORM public.post_purchase_invoice(
    p_restaurant_id => v_rest_id, p_supplier_id => v_supp_id, p_invoice_date => '2026-02-01',
    p_payment_method => 'cash',
    p_lines => jsonb_build_array(jsonb_build_object('variant_id', v_var_id, 'qty', 10, 'unit_cost', 100.000)),
    p_paid_now => 1000.000, p_idempotency_key => 'v85-pur-1'
  );

  -- TEST 1 (AUD-01): Pending order WITH deposit (50.000 LYD -> reserved_qty = 1)
  v_res := public.create_odoo_store_order(
    v_rest_id, 'Deposit Cust', '0911111111', '0911111111', 'Tripoli', NULL, NULL, 0, 0, 'AUD-01',
    jsonb_build_array(jsonb_build_object('variant_id', v_var_id, 'qty', 1)),
    NULL, NULL, 'v85-ord-1', NULL, NULL, NULL, NULL, NULL, NULL
  );
  v_ord1 := (v_res->>'order_id')::UUID;
  PERFORM public.record_customer_deposit_accounting(v_rest_id, v_ord1, 50.000, '1110', '2026-02-02', 'Deposit 50', 'v85-dep-1');

  v_recon := public.run_exact_reconciliation_audit(v_rest_id, '2026-12-31');
  v_inv_var := (v_recon->'reconciliation'->'inventory'->>'variance')::NUMERIC;
  IF NOT (v_recon->>'passed')::BOOLEAN OR v_inv_var <> 0 THEN
    RAISE EXCEPTION 'FAIL AUD-01: Deposited pending order broke reconciliation! variance=% recon=%', v_inv_var, v_recon;
  END IF;
  RAISE NOTICE 'PASS AUD-01: Pending order with deposit reconciled 0.000 (GL 1200 == Subledger)';

  -- Deliver & post Order 1
  PERFORM public.set_order_status(v_ord1, 'delivered', '', 'owner');
  PERFORM public.post_order_sale_accounting(v_ord1, '2026-02-03', 'cash');

  -- TEST 2 (AUD-02 Price Hike + Cancel): Pending order (2 units @ 100) -> Buy 4 @ 250 -> Cancel pending
  v_res := public.create_odoo_store_order(
    v_rest_id, 'Hike Cust', '0912222222', '0912222222', 'Tripoli', NULL, NULL, 0, 0, 'AUD-02-hike',
    jsonb_build_array(jsonb_build_object('variant_id', v_var_id, 'qty', 2)),
    NULL, NULL, 'v85-ord-2', NULL, NULL, NULL, NULL, NULL, NULL
  );
  v_ord2 := (v_res->>'order_id')::UUID;

  PERFORM public.post_purchase_invoice(
    p_restaurant_id => v_rest_id, p_supplier_id => v_supp_id, p_invoice_date => '2026-02-04',
    p_payment_method => 'cash',
    p_lines => jsonb_build_array(jsonb_build_object('variant_id', v_var_id, 'qty', 4, 'unit_cost', 250.000)),
    p_paid_now => 1000.000, p_idempotency_key => 'v85-pur-2'
  );

  -- Even BEFORE cancelling Order 2, reconciliation must be 0.000!
  v_recon := public.run_exact_reconciliation_audit(v_rest_id, '2026-12-31');
  IF NOT (v_recon->>'passed')::BOOLEAN OR (v_recon->'reconciliation'->'inventory'->>'variance')::NUMERIC <> 0 THEN
    RAISE EXCEPTION 'FAIL AUD-02 (pre-cancel): variance=%', v_recon->'reconciliation'->'inventory';
  END IF;

  -- Cancel Order 2 -> MAC re-blends accurately
  PERFORM public.set_order_status(v_ord2, 'cancelled', 'Price hike cancel', 'owner');
  v_recon := public.run_exact_reconciliation_audit(v_rest_id, '2026-12-31');
  IF NOT (v_recon->>'passed')::BOOLEAN OR (v_recon->'reconciliation'->'inventory'->>'variance')::NUMERIC <> 0 THEN
    RAISE EXCEPTION 'FAIL AUD-02 (post-hike cancel): variance=%', v_recon->'reconciliation'->'inventory';
  END IF;
  RAISE NOTICE 'PASS AUD-02a: Pending order cancelled after price HIKE reconciled 0.000';

  -- TEST 3 (AUD-02 Price Drop + Cancel): Pending order (2 units) -> Buy 5 @ 60 -> Cancel pending
  v_res := public.create_odoo_store_order(
    v_rest_id, 'Drop Cust', '0913333333', '0913333333', 'Tripoli', NULL, NULL, 0, 0, 'AUD-02-drop',
    jsonb_build_array(jsonb_build_object('variant_id', v_var_id, 'qty', 2)),
    NULL, NULL, 'v85-ord-3', NULL, NULL, NULL, NULL, NULL, NULL
  );
  v_ord3 := (v_res->>'order_id')::UUID;

  PERFORM public.post_purchase_invoice(
    p_restaurant_id => v_rest_id, p_supplier_id => v_supp_id, p_invoice_date => '2026-02-05',
    p_payment_method => 'cash',
    p_lines => jsonb_build_array(jsonb_build_object('variant_id', v_var_id, 'qty', 5, 'unit_cost', 60.000)),
    p_paid_now => 300.000, p_idempotency_key => 'v85-pur-3'
  );

  PERFORM public.set_order_status(v_ord3, 'cancelled', 'Price drop cancel', 'owner');
  v_recon := public.run_exact_reconciliation_audit(v_rest_id, '2026-12-31');
  IF NOT (v_recon->>'passed')::BOOLEAN OR (v_recon->'reconciliation'->'inventory'->>'variance')::NUMERIC <> 0 THEN
    RAISE EXCEPTION 'FAIL AUD-02 (post-drop cancel): variance=%', v_recon->'reconciliation'->'inventory';
  END IF;
  RAISE NOTICE 'PASS AUD-02b: Pending order cancelled after price DROP reconciled 0.000 (zero phantom profit)';

  -- TEST 4 (AUD-06 IAS 7 Cash Flow Statement + Exact Liquidity Parity)
  v_cf := public.get_cash_flow_statement(v_rest_id, '2026-01-01', '2026-12-31');
  v_liq_gl := (v_recon->'reconciliation'->'liquidity'->>'all_treasuries_gl')::NUMERIC;
  IF NOT (v_cf->>'is_reconciled')::BOOLEAN OR (v_cf->>'reconciliation_variance')::NUMERIC <> 0 THEN
    RAISE EXCEPTION 'FAIL AUD-06: Cash Flow Statement not reconciled: %', v_cf;
  END IF;
  IF (v_cf->>'closing_cash_balance')::NUMERIC <> v_liq_gl THEN
    RAISE EXCEPTION 'FAIL AUD-06: Cash Flow closing (%) != Liquidity GL (%)', v_cf->>'closing_cash_balance', v_liq_gl;
  END IF;
  RAISE NOTICE 'PASS AUD-06: IAS 7 Cash Flow Statement reconciled 0.000 (closing=% == GL %)', v_cf->>'closing_cash_balance', v_liq_gl;

  -- TEST 5 (AUD-06 RBAC): Cashier must be forbidden from get_cash_flow_statement
  PERFORM set_config('request.jwt.claim.sub', v_cashier_id::text, true);
  BEGIN
    PERFORM public.get_cash_flow_statement(v_rest_id, '2026-01-01', '2026-12-31');
    RAISE EXCEPTION 'FAIL AUD-06 RBAC: Cashier was allowed to read Cash Flow Statement!';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE 'FORBIDDEN%' THEN RAISE; END IF;
    RAISE NOTICE 'PASS AUD-06 RBAC: Cashier blocked from get_cash_flow_statement';
  END;

  -- TEST 6 (AUD-11): Verify cost_price column privilege & trigger guard
  IF has_column_privilege('authenticated', 'public.product_variants', 'cost_price', 'UPDATE') THEN
    RAISE EXCEPTION 'FAIL AUD-11: authenticated can UPDATE product_variants.cost_price!';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_proc
    WHERE proname = 'guard_variant_stock_direct_write'
      AND prosrc LIKE '%NEW.cost_price%IS DISTINCT FROM%OLD.cost_price%'
  ) THEN
    RAISE EXCEPTION 'FAIL AUD-11: guard_variant_stock_direct_write missing cost_price guard!';
  END IF;
  RAISE NOTICE 'PASS AUD-11: product_variants.cost_price guarded by privilege + trigger';
END $$;
SQL

echo "=== [3/4] Running static & syntax audit ==="
bash tests/audit_static_and_syntax.sh

echo "=== [4/4] ALL v8.5.0 PHASE 1 ACCEPTANCE TESTS PASSED 100% ==="
