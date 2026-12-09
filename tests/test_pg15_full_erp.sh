#!/usr/bin/env bash
set -euo pipefail
export PGTZ=Africa/Tripoli

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

PG_BIN="${PG_BIN:-/usr/lib/postgresql/15/bin}"
PGDATA="/tmp/pgdata_orbit_s09_$$"

cleanup() {
  if [ -d "$PGDATA" ]; then
    "$PG_BIN/pg_ctl" -D "$PGDATA" -m immediate stop >/dev/null 2>&1 || true
    rm -rf "$PGDATA"
  fi
}
trap cleanup EXIT

"$PG_BIN/initdb" -D "$PGDATA" -U postgres --auth=trust --encoding=UTF8 --locale=C.UTF-8 >/dev/null
"$PG_BIN/pg_ctl" -D "$PGDATA" -l "/tmp/pg_orbit_s09_$$.log" -o "-k /tmp -c listen_addresses=''" start >/dev/null

PSQL="$PG_BIN/psql -h /tmp -U postgres -v ON_ERROR_STOP=1"
$PSQL -c "CREATE DATABASE orbit_s09;" >/dev/null

$PSQL -d orbit_s09 <<'SQL' >/dev/null
CREATE SCHEMA IF NOT EXISTS auth;
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN CREATE ROLE anon NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN CREATE ROLE service_role NOLOGIN; END IF;
END $$;
CREATE TABLE IF NOT EXISTS auth.users (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  email TEXT UNIQUE
);
CREATE OR REPLACE FUNCTION auth.uid() RETURNS UUID LANGUAGE sql STABLE AS $$
  SELECT NULLIF(current_setting('request.jwt.claim.sub', true), '')::UUID;
$$;
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
GRANT USAGE ON SCHEMA auth TO authenticated, service_role;
CREATE SCHEMA IF NOT EXISTS storage;
CREATE TABLE IF NOT EXISTS storage.buckets (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  public BOOLEAN DEFAULT false,
  file_size_limit BIGINT,
  allowed_mime_types TEXT[]
);
CREATE TABLE IF NOT EXISTS storage.objects (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  bucket_id TEXT NOT NULL REFERENCES storage.buckets(id),
  name TEXT NOT NULL,
  owner UUID,
  metadata JSONB DEFAULT '{}'::jsonb
);
CREATE OR REPLACE FUNCTION storage.foldername(name TEXT) RETURNS TEXT[] LANGUAGE sql IMMUTABLE AS $$
  SELECT (string_to_array(name, '/'))[1:GREATEST(array_length(string_to_array(name, '/'), 1) - 1, 0)];
$$;
GRANT USAGE ON SCHEMA storage TO anon, authenticated, service_role;
GRANT SELECT ON storage.buckets TO anon, authenticated, service_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON storage.objects TO anon, authenticated, service_role;
SQL

echo "=== [1/3] Applying full approved SQL chain (core -> store -> 001..035) ==="
for f in \
  supabase/core.sql \
  supabase/store.sql \
  supabase/migrations/001_odoo_variants_and_audit.sql \
  supabase/migrations/002_auto_ean13_barcode.sql \
  supabase/migrations/003_orders_stock_returns_odoo.sql \
  supabase/migrations/004_security_and_constraints_fix.sql \
  supabase/migrations/005_accounting_core_ifrs.sql \
  supabase/migrations/006_purchases_opening_ias2.sql \
  supabase/migrations/007_sales_returns_posting.sql \
  supabase/migrations/008_financial_reports.sql \
  supabase/migrations/009_security_and_cancel_hardening.sql \
  supabase/migrations/010_accounting_deposits_cod_fiscal.sql \
  supabase/migrations/011_admin_cloud_columns.sql \
  supabase/migrations/012_performance_indexes_and_bundle_rpc.sql \
  supabase/migrations/013_fix_reserved_qty_lifecycle.sql \
  supabase/migrations/014_unify_lyd_3dp_accounting.sql \
  supabase/migrations/015_fix_returns_exchange_and_cod_guard.sql \
  supabase/migrations/016_rls_cashier_lockdown_and_ratelimit.sql \
  supabase/migrations/017_daily_zreport_and_pagination_rpc.sql \
  supabase/migrations/018_storage_product_images.sql \
  supabase/migrations/019_fx_purchases_and_dead_stock.sql \
  supabase/migrations/020_revoke_legacy_rpcs_and_public_lockdown.sql \
  supabase/migrations/021_fk_indexes_and_ratelimit_pruning.sql \
  supabase/migrations/022_storefront_bundle_limits.sql \
  supabase/migrations/023_harden_store_order_pricing_ratelimit_and_rls.sql \
  supabase/migrations/024_accounting_and_inventory_integrity.sql \
  supabase/migrations/025_ratelimits_indexes_and_theme_guard.sql \
  supabase/migrations/026_v71_accounting_security_hotfix.sql \
  supabase/migrations/027_v72_redteam_hardening.sql \
  supabase/migrations/028_v73_redteam_remediation.sql \
  supabase/migrations/029_v74_audit_remediation.sql \
  supabase/migrations/030_v75_p0_guards_and_cod.sql \
  supabase/migrations/031_v75_p1_rls_and_ratelimit.sql \
  supabase/migrations/032_v75_p2_integrity_and_cleanup.sql \
  supabase/migrations/033_v76_p0_ownership_and_rpc_lockdown.sql \
  supabase/migrations/034_v76_p1_orders_ratelimit_and_returns.sql \
  supabase/migrations/035_v76_p2_fk_indexes_and_precision.sql; do
  $PSQL -d orbit_s09 -f "$f" >/dev/null
done
$PSQL -d orbit_s09 -f supabase/migrations/028_v73_redteam_remediation.sql >/dev/null
$PSQL -d orbit_s09 -f supabase/migrations/029_v74_audit_remediation.sql >/dev/null
$PSQL -d orbit_s09 -f supabase/migrations/030_v75_p0_guards_and_cod.sql >/dev/null
$PSQL -d orbit_s09 -f supabase/migrations/031_v75_p1_rls_and_ratelimit.sql >/dev/null
$PSQL -d orbit_s09 -f supabase/migrations/032_v75_p2_integrity_and_cleanup.sql >/dev/null
$PSQL -d orbit_s09 -f supabase/migrations/033_v76_p0_ownership_and_rpc_lockdown.sql >/dev/null
$PSQL -d orbit_s09 -f supabase/migrations/034_v76_p1_orders_ratelimit_and_returns.sql >/dev/null
$PSQL -d orbit_s09 -f supabase/migrations/035_v76_p2_fk_indexes_and_precision.sql >/dev/null
echo "  PASS: All 37 SQL scripts (core -> store -> 001..035) applied cleanly + 028..035 idempotent re-runs"

echo "=== [2/3] Verifying anon column-level cost hiding & zero-access accounting RPCs ==="
$PSQL -d orbit_s09 <<'SQL'
DO $$
DECLARE
  v_priv BOOLEAN;
  v_fn   TEXT;
BEGIN
  SELECT has_column_privilege('anon', 'public.product_variants', 'cost_price', 'SELECT') INTO v_priv;
  IF v_priv THEN RAISE EXCEPTION 'FAIL: anon can SELECT product_variants.cost_price!'; END IF;

  SELECT has_column_privilege('anon', 'public.product_variants', 'moving_avg_cost', 'SELECT') INTO v_priv;
  IF v_priv THEN RAISE EXCEPTION 'FAIL: anon can SELECT product_variants.moving_avg_cost!'; END IF;

  SELECT has_column_privilege('anon', 'public.product_variants', 'price', 'SELECT') INTO v_priv;
  IF NOT v_priv THEN RAISE EXCEPTION 'FAIL: anon cannot SELECT public product_variants.price!'; END IF;

  FOREACH v_fn IN ARRAY ARRAY[
    'public.post_journal_entry(uuid,date,text,text,jsonb,text,uuid,text)',
    'public.post_opening_balances(uuid,date,numeric,numeric,jsonb,text,text)',
    'public.post_purchase_invoice(uuid,uuid,date,text,jsonb,numeric,numeric,numeric,text,date,text,text,text,numeric)',
      'public.get_dead_stock_variants(uuid,integer,integer)',
    'public.post_order_sale_accounting(uuid,date,text)',
    'public.settle_courier_cod_accounting(uuid,uuid,uuid[],text,date,text,text)',
    'public.get_trial_balance(uuid,date,date)',
    'public.get_general_ledger(uuid,text,date,date)',
    'public.get_income_statement(uuid,date,date)',
    'public.get_balance_sheet(uuid,date)',
    'public.get_reconciliation_report(uuid,date)'
  ] LOOP
    SELECT has_function_privilege('anon', v_fn, 'EXECUTE') INTO v_priv;
    IF v_priv THEN RAISE EXCEPTION 'FAIL: anon has EXECUTE on %', v_fn; END IF;
  END LOOP;

  RAISE NOTICE 'PASS: anon column hiding (cost_price, moving_avg_cost) & zero accounting RPC access verified';
END $$;
SQL

echo "=== [3/3] End-to-End Full IFRS/IAS 2 Accounting Cycle & 3-Way Reconciliation ==="
$PSQL -d orbit_s09 <<'SQL'
DO $$
DECLARE
  v_owner_id   UUID := '11111111-1111-1111-1111-111111111111';
  v_rest_id    UUID;
  v_cat_id     UUID;
  v_prod_id    UUID;
  v_var_id     UUID;
  v_sup_id     UUID;
  v_courier_id UUID;
  v_ord_id     UUID;
  v_oi_id      UUID;
  v_pi_res     JSONB;
  v_pi_id      UUID;
  v_tb         JSONB;
  v_pl         JSONB;
  v_bs         JSONB;
  v_rec        JSONB;
BEGIN
  INSERT INTO auth.users (id, email) VALUES (v_owner_id, 'owner@orbit.ly');
  INSERT INTO public.restaurants (name, slug, owner_id) VALUES ('أوربت بوتيك', 'orbit-s09', v_owner_id) RETURNING id INTO v_rest_id;
  INSERT INTO public.restaurant_staff (restaurant_id, user_id, role, is_active) VALUES (v_rest_id, v_owner_id, 'owner', true);
  INSERT INTO public.categories (restaurant_id, name, sort_order) VALUES (v_rest_id, 'عبايات', 1) RETURNING id INTO v_cat_id;
  INSERT INTO public.products (restaurant_id, category_id, name, base_price, is_active) VALUES (v_rest_id, v_cat_id, 'عباية أوربت', 200.00, true) RETURNING id INTO v_prod_id;
  INSERT INTO public.product_variants (restaurant_id, product_id, sku, barcode, price, cost_price, moving_avg_cost, stock_qty)
  VALUES (v_rest_id, v_prod_id, 'ABY-S09-M', '2000000000091', 200.00, 0, 0, 0) RETURNING id INTO v_var_id;
  INSERT INTO public.suppliers (restaurant_id, code, name, phone) VALUES (v_rest_id, 'SUP-S09', 'مورد طرابلس', '0910000001') RETURNING id INTO v_sup_id;
  INSERT INTO public.couriers (restaurant_id, full_name, phone, pin_hash, is_active) VALUES (v_rest_id, 'مندوب 1', '0920000001', 'h', true) RETURNING id INTO v_courier_id;

  PERFORM set_config('request.jwt.claim.sub', v_owner_id::TEXT, true);

  PERFORM public.post_opening_balances(v_rest_id, '2026-01-01'::DATE, 4000, 1000, '[]'::JSONB, 'افتتاحي');
  v_pi_res := public.post_purchase_invoice(
    v_rest_id, v_sup_id, '2026-01-02'::DATE, 'credit',
    jsonb_build_array(jsonb_build_object('variant_id', v_var_id, 'qty', 10, 'unit_cost', 80)),
    200, 0, 0, 'INV-S09', NULL, 'شراء مع شحن'
  );
  v_pi_id := COALESCE(v_pi_res->>'purchase_invoice_id', v_pi_res->>'invoice_id')::UUID;
  PERFORM public.record_supplier_payment(v_rest_id, v_sup_id, '2026-01-03'::DATE, 'cash', 400, v_pi_id, '', 'دفعة');

  INSERT INTO public.orders (restaurant_id, display_number, tracking_code, order_type, source_channel, status, payment_method, courier_id, service_date, subtotal_amount, delivery_fee, discount_amount, deposit_paid, total_amount, cod_settled)
  VALUES (v_rest_id, 1, 'TRK-S09-1', 'store_delivery', 'storefront', 'delivered', 'cod', v_courier_id, '2026-01-04'::DATE, 600, 20, 0, 0, 620, false)
  RETURNING id INTO v_ord_id;
  INSERT INTO public.order_items (restaurant_id, order_id, variant_id, dish_name, quantity, unit_price)
  VALUES (v_rest_id, v_ord_id, v_var_id, 'عباية أوربت', 3, 200) RETURNING id INTO v_oi_id;
  UPDATE public.product_variants SET stock_qty = stock_qty - 3 WHERE id = v_var_id;

  PERFORM public.post_order_sale_accounting(v_ord_id, '2026-01-04'::DATE, 'cod');
  PERFORM public.post_return_or_exchange_accounting(v_oi_id, 'return', 1, true, NULL, 'cod', 'مرتجع', '2026-01-05'::DATE);
  PERFORM public.settle_courier_cod_accounting(v_rest_id, v_courier_id, ARRAY[v_ord_id], 'bank', '2026-01-06'::DATE, 'تسوية');
  PERFORM public.post_operating_expense(v_rest_id, 'تغليف', 50, 'cash', '2026-01-07'::DATE, 'OPEX_PACKAGING', 'أكياس');
  PERFORM public.post_inventory_adjustment(v_rest_id, v_var_id, 7, '2026-01-08'::DATE, 'عجز 1 قطعة');

  v_tb  := public.get_trial_balance(v_rest_id, NULL, '2026-01-31'::DATE);
  v_pl  := public.get_income_statement(v_rest_id, '2026-01-01'::DATE, '2026-01-31'::DATE);
  v_bs  := public.get_balance_sheet(v_rest_id, '2026-01-31'::DATE);
  v_rec := public.get_reconciliation_report(v_rest_id, '2026-01-31'::DATE);

  IF NOT (v_tb->>'is_balanced')::BOOLEAN THEN RAISE EXCEPTION 'FAIL: Trial Balance unbalanced'; END IF;
  IF NOT (v_bs->>'is_balanced')::BOOLEAN OR (v_bs->>'difference')::NUMERIC <> 0 THEN RAISE EXCEPTION 'FAIL: Balance Sheet unbalanced'; END IF;
  IF NOT (v_rec->'inventory'->>'is_reconciled')::BOOLEAN
     OR NOT (v_rec->'cod'->>'is_reconciled')::BOOLEAN
     OR NOT (v_rec->'suppliers_ap'->>'is_reconciled')::BOOLEAN THEN
    RAISE EXCEPTION 'FAIL: 3-Way Reconciliation mismatch: %', v_rec;
  END IF;

  RAISE NOTICE 'PASS: Full E2E IFRS Cycle verified (NetProfit=%, Assets=%, Inv=%, COD=%, AP=%)',
    v_pl->>'net_profit', v_bs->>'total_assets',
    v_rec->'inventory'->>'gl_balance', v_rec->'cod'->>'gl_balance', v_rec->'suppliers_ap'->>'gl_balance';
END $$;
SQL


echo "=== [4/4] Verifying R1.2: Cancel restock (product_variants), cashier RLS lockdown & legacy RPC revocation ==="
$PSQL -d orbit_s09 <<'SQL'
DO $$
DECLARE
  v_owner   UUID;
  v_cashier UUID := 'cccccccc-cccc-cccc-cccc-cccccccccccc';
  v_rest    UUID;
  v_var     UUID;
  v_prod    UUID;
  v_stock0  INT;
  v_stock1  INT;
  v_stock2  INT;
  v_ord     JSONB;
  v_ord_id  UUID;
  v_cancel  JSONB;
  v_items_j JSONB;
  v_cnt     INT;
  v_res     JSONB;
BEGIN
  SELECT id, owner_id INTO v_rest, v_owner FROM public.restaurants LIMIT 1;
  -- Add a cashier user
  INSERT INTO auth.users (id, email) VALUES (v_cashier, 'cashier@orbit.test') ON CONFLICT DO NOTHING;
  INSERT INTO public.restaurant_staff (restaurant_id, user_id, role, is_active)
  VALUES (v_rest, v_cashier, 'cashier', true)
  ON CONFLICT DO NOTHING;

  SELECT id, product_id, stock_qty INTO v_var, v_prod, v_stock0
  FROM public.product_variants WHERE restaurant_id = v_rest LIMIT 1;

  -- 1) Place order & verify items_json populated
  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);
  v_ord := public.create_odoo_store_order(
    v_rest, 'زبونة إلغاء', '0911112233', '', 'طرابلس', NULL, NULL, 0, 0, 'اختبار إلغاء',
    jsonb_build_array(jsonb_build_object('product_id', v_prod, 'variant_id', v_var, 'qty', 2)),
    NULL
  );
  v_ord_id := (v_ord->>'order_id')::uuid;
  SELECT stock_qty INTO v_stock1 FROM public.product_variants WHERE id = v_var;
  IF v_stock1 <> v_stock0 - 2 THEN
    RAISE EXCEPTION 'Expected stock % after order, got %', v_stock0 - 2, v_stock1;
  END IF;
  SELECT items_json INTO v_items_j FROM public.orders WHERE id = v_ord_id;
  IF jsonb_typeof(v_items_j) <> 'array' OR jsonb_array_length(v_items_j) <> 1 THEN
    RAISE EXCEPTION 'Expected items_json array len 1, got %', v_items_j;
  END IF;

  -- 2) Cancel order via set_order_status -> MUST restock product_variants (no public.dishes crash!)
  v_cancel := public.set_order_status(v_ord_id, 'cancelled', 'تراجعت الزبونة', 'owner');
  IF COALESCE((v_cancel->>'ok')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'Cancel failed: %', v_cancel;
  END IF;
  SELECT stock_qty INTO v_stock2 FROM public.product_variants WHERE id = v_var;
  IF v_stock2 <> v_stock0 THEN
    RAISE EXCEPTION 'Stock not restored on cancel: expected %, got %', v_stock0, v_stock2;
  END IF;

  -- 3) Verify revoked direct EXECUTE on post_journal_entry & legacy non-accounting RPCs for authenticated
  IF has_function_privilege('authenticated', 'public.post_journal_entry(uuid,date,text,text,jsonb,text,uuid,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'authenticated MUST NOT have direct EXECUTE on post_journal_entry';
  END IF;
  IF has_function_privilege('authenticated', 'public.settle_courier_cod(uuid,uuid,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'authenticated MUST NOT have EXECUTE on legacy settle_courier_cod';
  END IF;
  IF has_function_privilege('authenticated', 'public.process_order_return(uuid,numeric,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'authenticated MUST NOT have EXECUTE on legacy process_order_return';
  END IF;
  IF has_function_privilege('authenticated', 'public.process_store_return(uuid,text,jsonb,boolean)', 'EXECUTE') THEN
    RAISE EXCEPTION 'authenticated MUST NOT have EXECUTE on legacy process_store_return';
  END IF;
  IF has_function_privilege('authenticated', 'public.process_item_return_or_exchange(uuid,text,integer,boolean,uuid,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'authenticated MUST NOT have EXECUTE on legacy process_item_return_or_exchange';
  END IF;

  -- 4) Verify cashier blocked from analytics RPCs
  PERFORM set_config('request.jwt.claim.sub', v_cashier::text, true);
  v_res := public.get_period_analytics(v_rest, 30);
  IF COALESCE((v_res->>'ok')::boolean, false) IS TRUE THEN
    RAISE EXCEPTION 'cashier MUST NOT access get_period_analytics';
  END IF;
  v_res := public.get_executive_analytics(v_rest, 30);
  IF COALESCE((v_res->>'ok')::boolean, false) IS TRUE THEN
    RAISE EXCEPTION 'cashier MUST NOT access get_executive_analytics';
  END IF;
END $$;

-- 5) Test RLS as authenticated cashier role directly
BEGIN;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', 'cccccccc-cccc-cccc-cccc-cccccccccccc', true);
DO $$
DECLARE
  v_je_cnt  INT;
  v_jl_cnt  INT;
  v_updated INT;
BEGIN
  SELECT COUNT(*) INTO v_je_cnt FROM public.journal_entries;
  SELECT COUNT(*) INTO v_jl_cnt FROM public.journal_lines;
  IF v_je_cnt > 0 OR v_jl_cnt > 0 THEN
    RAISE EXCEPTION 'cashier leaked journal rows: entries=%, lines=%', v_je_cnt, v_jl_cnt;
  END IF;

  BEGIN
    UPDATE public.product_variants SET cost_price = 0 WHERE restaurant_id = (SELECT id FROM public.restaurants LIMIT 1);
    GET DIAGNOSTICS v_updated = ROW_COUNT;
    IF v_updated > 0 THEN
      RAISE EXCEPTION 'cashier tampered with product_variants.cost_price (% rows)!', v_updated;
    END IF;
  EXCEPTION WHEN insufficient_privilege THEN
    NULL; -- 027 AUD-06: column-level UPDATE on cost_price revoked from authenticated
  END;

  DELETE FROM public.product_variants WHERE restaurant_id = (SELECT id FROM public.restaurants LIMIT 1);
  GET DIAGNOSTICS v_updated = ROW_COUNT;
  IF v_updated > 0 THEN
    RAISE EXCEPTION 'cashier deleted product_variants (% rows)!', v_updated;
  END IF;
END $$;
COMMIT;
SQL
echo "  PASS: R1.2 cancel restock, items_json, cashier RLS lockdown & legacy RPC revocations verified!"


echo "=== [5/5] Verifying R1.4: Per-client rate limit isolates abusive client without blocking normal customer ==="
$PSQL -d orbit_s09 <<'SQL'
DO $$
DECLARE
  v_rest   UUID;
  v_var    UUID;
  v_prod   UUID;
  v_i      INT;
  v_blocked BOOLEAN := false;
  v_other  JSONB;
BEGIN
  SELECT id INTO v_rest FROM public.restaurants LIMIT 1;
  SELECT id, product_id INTO v_var, v_prod FROM public.product_variants WHERE restaurant_id = v_rest LIMIT 1;
  UPDATE public.product_variants SET stock_qty = 100 WHERE id = v_var;

  -- Customer A sends 5 orders (hits per-client limit of 5/min)
  FOR v_i IN 1..5 LOOP
    PERFORM public.create_odoo_store_order(
      v_rest, 'مهاجم', '0919999999', '', 'طرابلس', NULL, NULL, 0, 0, '',
      jsonb_build_array(jsonb_build_object('product_id', v_prod, 'variant_id', v_var, 'qty', 1)),
      NULL
    );
  END LOOP;

  -- 6th order from Customer A MUST fail with RATE_LIMIT_EXCEEDED
  BEGIN
    PERFORM public.create_odoo_store_order(
      v_rest, 'مهاجم', '0919999999', '', 'طرابلس', NULL, NULL, 0, 0, '',
      jsonb_build_array(jsonb_build_object('product_id', v_prod, 'variant_id', v_var, 'qty', 1)),
      NULL
    );
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%RATE_LIMIT_EXCEEDED%' THEN
      v_blocked := true;
    ELSE
      RAISE;
    END IF;
  END;

  IF NOT v_blocked THEN
    RAISE EXCEPTION 'Customer A was NOT blocked after 5 orders/min';
  END IF;

  -- Normal Customer B (different phone) MUST still succeed!
  v_other := public.create_odoo_store_order(
    v_rest, 'زبونة طبيعية', '0928887766', '', 'طرابلس', NULL, NULL, 0, 0, '',
    jsonb_build_array(jsonb_build_object('product_id', v_prod, 'variant_id', v_var, 'qty', 1)),
    NULL
  );
  IF v_other->>'order_id' IS NULL THEN
    RAISE EXCEPTION 'Normal Customer B was blocked by Customer A rate limit!';
  END IF;
END $$;
SQL
echo "  PASS: R1.4 per-client rate-limit isolation verified!"


echo "=== [6/6] Verifying R2.0-R2.4: LYD 3dp, Promo, Deposits (2120), Partial Return+Coupon, COD Exchange, Failed Delivery, Reversal, Equity & Year-End Closing ==="
$PSQL -d orbit_s09 <<'SQL'
DO $$
DECLARE
  v_rest     UUID;
  v_owner    UUID;
  v_mgr      UUID := 'dddddddd-dddd-dddd-dddd-dddddddddddd';
  v_prod     UUID;
  v_var1     UUID;
  v_var2     UUID;
  v_courier  UUID;
  v_ord1     JSONB;
  v_ord1_id  UUID;
  v_oi1_id   UUID;
  v_ord2     JSONB;
  v_ord2_id  UUID;
  v_dep      JSONB;
  v_sale     JSONB;
  v_ret      JSONB;
  v_exc      JSONB;
  v_fail     JSONB;
  v_rec      JSONB;
  v_eq       JSONB;
  v_rev      JSONB;
  v_je_list  JSONB;
  v_close    JSONB;
  v_tb       JSONB;
  v_denied   BOOLEAN;
BEGIN
  SELECT id, owner_id INTO v_rest, v_owner FROM public.restaurants LIMIT 1;
  SELECT id INTO v_courier FROM public.couriers WHERE restaurant_id = v_rest LIMIT 1;
  SELECT id, product_id INTO v_var1, v_prod FROM public.product_variants WHERE restaurant_id = v_rest ORDER BY id LIMIT 1;

  -- Create a second pricier variant for upgrade exchange testing
  INSERT INTO public.product_variants (restaurant_id, product_id, sku, size, color, price, cost_price, moving_avg_cost, stock_qty, is_active, is_dynamic)
  VALUES (v_rest, v_prod, 'SKU-UPGRADE-01', 'L', 'ذهبي', 75.500, 30.000, 30.0000, 20, true, false)
  RETURNING id INTO v_var2;

  -- Set var1 price to 45.250 LYD (3 decimal places)
  UPDATE public.product_variants SET price = 45.250, stock_qty = 50 WHERE id = v_var1;

  -- Add a manager user to test owner-only reversal enforcement
  INSERT INTO auth.users (id, email) VALUES (v_mgr, 'manager@orbit.test') ON CONFLICT DO NOTHING;
  INSERT INTO public.restaurant_staff (restaurant_id, user_id, role, is_active)
  VALUES (v_rest, v_mgr, 'manager', true) ON CONFLICT DO NOTHING;

  -- Authenticate as owner
  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);

  -- Seed Libyan bank accounts (1121, 1122, 1123)
  PERFORM public.seed_libyan_bank_accounts(v_rest);

  -- Create 10% promo code LYD10
  INSERT INTO public.promo_codes (restaurant_id, code, discount_type, discount_value, min_order_amount, is_active)
  VALUES (v_rest, 'LYD10', 'percent', 10.000, 50.000, true);

  -- 1) Place order with 2 x 45.250 = 90.500, 10% promo = 9.050, net = 81.450
  v_ord1 := public.create_odoo_store_order(
    v_rest, 'زبونة 3 خانات', '0915551122', '', 'طرابلس', NULL, NULL, 0, 0, '',
    jsonb_build_array(jsonb_build_object('product_id', v_prod, 'variant_id', v_var1, 'qty', 2)),
    NULL, 'LYD10'
  );
  v_ord1_id := (v_ord1->>'order_id')::uuid;
  IF (v_ord1->>'discount_amount')::numeric <> 9.050 OR (v_ord1->>'total')::numeric <> 81.450 THEN
    RAISE EXCEPTION 'R2.0/R2.1 LYD 3dp promo math failed: %', v_ord1;
  END IF;

  -- Assign courier
  UPDATE public.orders SET courier_id = v_courier WHERE id = v_ord1_id;

  -- 2) Record customer deposit 25.125 LYD via 1121 Tadawul Card -> Cr 2120
  v_dep := public.record_customer_deposit_accounting(v_rest, v_ord1_id, 25.125, '1121', CURRENT_DATE, 'عربون بطاقة تداول');
  IF COALESCE((v_dep->>'ok')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'R2.2 deposit failed: %', v_dep;
  END IF;

  -- Post sale (Dr 2120 25.125 + Dr 1130 56.325, Cr Sales 81.450)
  v_sale := public.post_order_sale_accounting(v_ord1_id, CURRENT_DATE, 'cod');
  IF COALESCE((v_sale->>'ok')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'Sale post failed: %', v_sale;
  END IF;

  -- Verify 3-way reconciliation after deposit + sale
  v_rec := public.get_reconciliation_report(v_rest, CURRENT_DATE);
  IF (v_rec->'cod'->>'variance')::numeric <> 0 THEN
    RAISE EXCEPTION 'COD variance after deposit+sale: %', v_rec->'cod';
  END IF;

  -- 3) Partial Return (1 qty) on COD -> proportional discount 4.525, net return = 40.725
  SELECT id INTO v_oi1_id FROM public.order_items WHERE order_id = v_ord1_id LIMIT 1;
  v_ret := public.post_return_or_exchange_accounting(v_oi1_id, 'return', 1, true, NULL, 'cod', 'مرتجع جزئي مع كوبون', CURRENT_DATE);
  IF (v_ret->>'refund_amount')::numeric <> 40.725 OR (v_ret->>'proportional_discount')::numeric <> 4.525 THEN
    RAISE EXCEPTION 'R2.3 partial return coupon math failed: %', v_ret;
  END IF;

  v_rec := public.get_reconciliation_report(v_rest, CURRENT_DATE);
  IF (v_rec->'cod'->>'variance')::numeric <> 0 THEN
    RAISE EXCEPTION 'COD variance after partial return+coupon: %', v_rec->'cod';
  END IF;

  -- 4) Upgrade Exchange (remaining 1 qty @ net 40.725 -> var2 @ 75.500, diff = +34.775) on COD
  v_exc := public.post_return_or_exchange_accounting(v_oi1_id, 'exchange', 1, true, v_var2, 'cod', 'استبدال بقطعة أغلى', CURRENT_DATE);
  IF (v_exc->>'price_diff')::numeric <> 34.775 THEN
    RAISE EXCEPTION 'R2.3 upgrade exchange diff wrong: %', v_exc;
  END IF;

  v_rec := public.get_reconciliation_report(v_rest, CURRENT_DATE);
  IF (v_rec->'cod'->>'variance')::numeric <> 0 THEN
    RAISE EXCEPTION 'COD variance after upgrade exchange: %', v_rec->'cod';
  END IF;

  -- 5) Failed Delivery (refused at door, store absorbs 15.000 delivery fee)
  v_ord2 := public.create_odoo_store_order(
    v_rest, 'زبونة رفضت الاستلام', '0927776655', '', 'طرابلس', NULL, NULL, 15.000, 0, '',
    jsonb_build_array(jsonb_build_object('product_id', v_prod, 'variant_id', v_var1, 'qty', 1)),
    NULL, NULL
  );
  v_ord2_id := (v_ord2->>'order_id')::uuid;
  UPDATE public.orders SET courier_id = v_courier WHERE id = v_ord2_id;
  PERFORM public.post_order_sale_accounting(v_ord2_id, CURRENT_DATE, 'cod');

  v_fail := public.record_failed_delivery_accounting(v_rest, v_ord2_id, 'store', CURRENT_DATE, 'الزبونة لم ترد على المندوب');
  IF COALESCE((v_fail->>'ok')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'R2.3 failed delivery RPC failed: %', v_fail;
  END IF;

  v_rec := public.get_reconciliation_report(v_rest, CURRENT_DATE);
  IF (v_rec->'cod'->>'variance')::numeric <> 0 THEN
    RAISE EXCEPTION 'COD variance after failed delivery: %', v_rec->'cod';
  END IF;

  -- 6) Owner equity drawing 100.250 from 1122 Jumhouria Bank
  v_eq := public.post_owner_equity_transaction(v_rest, 'drawing', 100.250, '1122', CURRENT_DATE, 'سحب شخصي للمالك');
  IF COALESCE((v_eq->>'ok')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'R2.4 owner drawing failed: %', v_eq;
  END IF;

  -- 7) Reversal enforcement: short reason MUST fail; manager MUST fail; owner with valid reason MUST pass
  v_denied := false;
  BEGIN
    PERFORM public.reverse_journal_entry((v_eq->>'journal_entry_id')::uuid, CURRENT_DATE, 'قصير');
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%REASON_REQUIRED%' THEN v_denied := true; END IF;
  END;
  IF NOT v_denied THEN RAISE EXCEPTION 'R2.4 short reversal reason was NOT rejected'; END IF;

  PERFORM set_config('request.jwt.claim.sub', v_mgr::text, true);
  v_denied := false;
  BEGIN
    PERFORM public.reverse_journal_entry((v_eq->>'journal_entry_id')::uuid, CURRENT_DATE, 'سبب عكس كافي من المدير');
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%FORBIDDEN%' THEN v_denied := true; END IF;
  END;
  IF NOT v_denied THEN RAISE EXCEPTION 'R2.4 manager was NOT blocked from reversing journal entry'; END IF;

  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);
  v_rev := public.reverse_journal_entry((v_eq->>'journal_entry_id')::uuid, CURRENT_DATE, 'عكس قيد مسحوبات مالك تجريبي للتحقق');
  IF COALESCE((v_rev->>'ok')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'R2.4 owner reversal failed: %', v_rev;
  END IF;

  -- 8) Paginated journal register
  v_je_list := public.get_journal_entries_paginated(v_rest, NULL, NULL, NULL, 10, 0);
  IF COALESCE((v_je_list->>'total_count')::int, 0) < 5 THEN
    RAISE EXCEPTION 'R2.4 journal register returned too few entries: %', v_je_list;
  END IF;

  -- 9) Year-end closing to 3200 RETAINED_EARNINGS + Trial Balance check
  v_close := public.close_fiscal_year_to_retained_earnings(v_rest, EXTRACT(YEAR FROM CURRENT_DATE)::int);
  IF COALESCE((v_close->>'ok')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'R2.4 year-end closing failed: %', v_close;
  END IF;

  v_tb := public.get_trial_balance(v_rest, NULL, NULL);
  IF COALESCE((v_tb->>'is_balanced')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'Trial Balance NOT balanced after full R2 cycle: %', v_tb;
  END IF;

  RAISE NOTICE 'PASS: Full R2.0-R2.4 LYD 3dp + Promo + Deposit(2120) + PartialReturn + CODExchange + FailedDelivery + Equity + Reversal + YearClose verified (COD variance=0.000, TB balanced=true)!';
END $$;
SQL


echo "=== [7/7] Verifying R4.1: Single-RPC storefront bundle (0 cost leak), track_order_public & GL pagination ==="
$PSQL -d orbit_s09 << 'SQL'
DO $$
DECLARE
  v_rest_id UUID;
  v_owner   UUID;
  v_bundle  JSONB;
  v_trk     TEXT;
  v_track   JSONB;
  v_gl      JSONB;
BEGIN
  SELECT id, owner_id INTO v_rest_id, v_owner FROM public.restaurants WHERE is_active = true ORDER BY created_at DESC LIMIT 1;
  -- 1) Single-RPC Storefront Bundle (anon safe, zero cost_price / moving_avg_cost)
  v_bundle := public.get_storefront_bundle(v_rest_id::text);
  IF COALESCE((v_bundle->>'ok')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'get_storefront_bundle failed: %', v_bundle;
  END IF;
  IF (v_bundle::text) LIKE '%cost_price%' OR (v_bundle::text) LIKE '%moving_avg_cost%' THEN
    RAISE EXCEPTION 'SECURITY FAIL: get_storefront_bundle leaked cost fields!';
  END IF;

  -- 2) Safe Public Order Tracking (no customer_phone or customer_name leaked)
  SELECT tracking_code INTO v_trk FROM public.orders WHERE restaurant_id = v_rest_id ORDER BY created_at DESC LIMIT 1;
  v_track := public.track_order_public(v_rest_id, v_trk);
  IF COALESCE((v_track->>'ok')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'track_order_public failed: %', v_track;
  END IF;
  IF (v_track->'order') ? 'customer_phone' OR (v_track->'order') ? 'customer_name' THEN
    RAISE EXCEPTION 'SECURITY FAIL: track_order_public leaked customer PII!';
  END IF;

  -- 3) Paginated General Ledger (as owner)
  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);
  v_gl := public.get_general_ledger_paginated(v_rest_id, '1110', NULL, NULL, 10, 0);
  IF COALESCE((v_gl->>'ok')::boolean, false) IS NOT TRUE OR (v_gl->>'total_count')::int < 1 THEN
    RAISE EXCEPTION 'get_general_ledger_paginated failed: %', v_gl;
  END IF;

  RAISE NOTICE 'PASS: R4.1 get_storefront_bundle (0 cost leak), track_order_public (0 PII leak) & get_general_ledger_paginated verified!';
END $$;
SQL


echo "=== [8/8] Verifying P1.1: reserved_qty zero double-deduction & release on sale posting ==="
$PSQL -d orbit_s09 << 'SQL'
DO $$
DECLARE
  v_rest_id   UUID;
  v_owner     UUID;
  v_var_id    UUID;
  v_prod_id   UUID;
  v_s0        INTEGER;
  v_r0        INTEGER;
  v_ord_res   JSONB;
  v_ord_id    UUID;
  v_s1        INTEGER;
  v_r1        INTEGER;
  v_bundle    JSONB;
  v_sf_qty    INTEGER;
  v_dep_res   JSONB;
  v_post_res  JSONB;
  v_r_after   INTEGER;
  v_flag      BOOLEAN;
BEGIN
  SELECT id, owner_id INTO v_rest_id, v_owner
  FROM public.restaurants WHERE is_active = true ORDER BY created_at DESC LIMIT 1;

  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);

  -- Pick an active non-dynamic variant with stock >= 2
  SELECT id, product_id, stock_qty, reserved_qty
  INTO v_var_id, v_prod_id, v_s0, v_r0
  FROM public.product_variants
  WHERE restaurant_id = v_rest_id AND is_active = true AND is_dynamic = false AND stock_qty >= 2
  ORDER BY sort_order ASC
  LIMIT 1;

  IF v_var_id IS NULL THEN
    RAISE EXCEPTION 'P1.1 setup failed: no active variant with stock >= 2';
  END IF;

  -- Use next year date since test [6/6] closed the current fiscal year

  -- 1) Create order for qty=1 (stock_qty decrements by 1)
  v_ord_res := public.create_odoo_store_order(
    p_restaurant_id    => v_rest_id,
    p_customer_name    => 'زبونة اختبار P1.1',
    p_customer_phone   => '0911112233',
    p_delivery_address => 'طرابلس',
    p_delivery_fee     => 0,
    p_deposit_paid     => 0,
    p_order_note       => 'اختبار P1.1',
    p_items            => jsonb_build_array(jsonb_build_object('product_id', v_prod_id, 'variant_id', v_var_id, 'qty', 1))
  );
  v_ord_id := (v_ord_res->>'order_id')::UUID;

  -- 2) Record customer deposit (50.000 LYD)
  v_dep_res := public.record_customer_deposit_accounting(
    v_rest_id, v_ord_id, 50.000, '1110', (CURRENT_DATE + INTERVAL '1 year')::DATE, 'عربون اختبار P1.1', 'P11-DEP-1'
  );

  SELECT stock_qty, reserved_qty INTO v_s1, v_r1
  FROM public.product_variants WHERE id = v_var_id;

  IF v_s1 <> v_s0 - 1 THEN
    RAISE EXCEPTION 'P1.1 FAIL: expected stock_qty=%, got %', v_s0 - 1, v_s1;
  END IF;
  IF v_r1 <> v_r0 + 1 THEN
    RAISE EXCEPTION 'P1.1 FAIL: expected reserved_qty=%, got %', v_r0 + 1, v_r1;
  END IF;

  -- 3) Verify get_storefront_bundle does NOT double-deduct reserved_qty
  v_bundle := public.get_storefront_bundle(v_rest_id::text);
  SELECT (elem->>'stock_qty')::int INTO v_sf_qty
  FROM jsonb_array_elements(v_bundle->'variants') elem
  WHERE (elem->>'id')::uuid = v_var_id;

  IF v_sf_qty <> v_s0 - 1 THEN
    RAISE EXCEPTION 'P1.1 DOUBLE-DEDUCTION FAIL: storefront stock_qty=%, expected % (no double subtract)', v_sf_qty, v_s0 - 1;
  END IF;

  -- 4) Post sale invoice -> trigger must automatically release reserved_qty back to v_r0
  v_post_res := public.post_order_sale_accounting(v_ord_id, (CURRENT_DATE + INTERVAL '1 year')::DATE, 'cod');

  SELECT reserved_qty INTO v_r_after FROM public.product_variants WHERE id = v_var_id;
  SELECT deposit_stock_reserved INTO v_flag FROM public.orders WHERE id = v_ord_id;

  IF v_r_after <> v_r0 THEN
    RAISE EXCEPTION 'P1.1 LEAK FAIL: reserved_qty after sale posting=%, expected %', v_r_after, v_r0;
  END IF;
  IF v_flag IS NOT FALSE THEN
    RAISE EXCEPTION 'P1.1 FLAG FAIL: deposit_stock_reserved should be false after posting';
  END IF;

  RAISE NOTICE 'PASS: P1.1 verified (initial=%, after_order+deposit=%, storefront=%, reserved_after_post=%)!', v_s0, v_s1, v_sf_qty, v_r_after;
END $$;
SQL


echo "=== [9/9] Verifying P1.2: LYD 3dp (0.001) exact precision across sale posting, 2120 deposit, expense & P&L ==="
$PSQL -d orbit_s09 << 'SQL'
DO $$
DECLARE
  v_rest_id   UUID;
  v_owner     UUID;
  v_var_id    UUID;
  v_prod_id   UUID;
  v_var_price NUMERIC(15,3);
  v_pdate     DATE := (CURRENT_DATE + INTERVAL '1 year' + INTERVAL '2 days')::DATE;
  v_ord_res   JSONB;
  v_ord_id    UUID;
  v_dep_res   JSONB;
  v_post_res  JSONB;
  v_exp_res   JSONB;
  v_tb        JSONB;
  v_pl        JSONB;
  v_2120_net  NUMERIC(15,3);
  v_expected_due NUMERIC(15,3);
BEGIN
  SELECT id, owner_id INTO v_rest_id, v_owner
  FROM public.restaurants WHERE is_active = true ORDER BY created_at DESC LIMIT 1;

  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);

  SELECT id, product_id, price INTO v_var_id, v_prod_id, v_var_price
  FROM public.product_variants
  WHERE restaurant_id = v_rest_id AND is_active = true AND is_dynamic = false AND stock_qty >= 2
  ORDER BY sort_order ASC LIMIT 1;

  -- Create a 3-decimal fixed promo code (12.345 LYD)
  INSERT INTO public.promo_codes (restaurant_id, code, discount_type, discount_value, min_order_amount, is_active)
  VALUES (v_rest_id, 'LYD3DP12345', 'fixed', 12.345, 0, true)
  ON CONFLICT (restaurant_id, code) DO UPDATE SET discount_value = 12.345, is_active = true;

  -- Create order with 3dp discount (12.345) and 3dp delivery (15.125)
  v_ord_res := public.create_odoo_store_order(
    p_restaurant_id    => v_rest_id,
    p_customer_name    => 'زبونة اختبار P1.2',
    p_customer_phone   => '0922223344',
    p_delivery_address => 'طرابلس',
    p_delivery_fee     => 15.125,
    p_deposit_paid     => 0,
    p_order_note       => 'اختبار P1.2 3dp',
    p_items            => jsonb_build_array(jsonb_build_object('product_id', v_prod_id, 'variant_id', v_var_id, 'qty', 1)),
    p_promo_code       => 'LYD3DP12345'
  );
  v_ord_id := (v_ord_res->>'order_id')::UUID;

  -- Record 3dp customer deposit (20.125 LYD)
  v_dep_res := public.record_customer_deposit_accounting(
    v_rest_id, v_ord_id, 20.125, '1110', v_pdate, 'عربون 3dp P1.2', 'P12-DEP-3DP'
  );

  -- Post sale invoice: previously crashed with UNBALANCED_JOURNAL_ENTRY due to ROUND(..., 2)!
  v_post_res := public.post_order_sale_accounting(v_ord_id, v_pdate, 'cod');
  v_expected_due := ROUND(v_var_price + 15.125 - 12.345 - 20.125, 3);

  IF ROUND((v_post_res->>'net_due')::numeric, 3) <> v_expected_due THEN
    RAISE EXCEPTION 'P1.2 FAIL: expected net_due=%, got %', v_expected_due, v_post_res->>'net_due';
  END IF;

  -- Verify 2120 (CUSTOMER_DEPOSITS) net balance on v_pdate is exactly 0.000
  SELECT COALESCE(SUM(jl.credit - jl.debit), 0) INTO v_2120_net
  FROM public.journal_lines jl
  JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts coa ON coa.id = jl.account_id
  WHERE je.restaurant_id = v_rest_id
    AND je.posting_date = v_pdate
    AND coa.system_key = 'CUSTOMER_DEPOSITS';

  IF v_2120_net <> 0.000 THEN
    RAISE EXCEPTION 'P1.2 DRIFT FAIL: account 2120 net balance on % is %, expected 0.000', v_pdate, v_2120_net;
  END IF;

  -- Post a 3-decimal operating expense (14.375 LYD) and check P&L preserves 0.001 precision
  v_exp_res := public.post_operating_expense(
    v_rest_id, 'تغليف اختبار 3dp', 14.375, 'cash', v_pdate, 'OPEX_PACKAGING', 'P12-EXP-3DP'
  );

  v_pl := public.get_income_statement(v_rest_id, v_pdate, v_pdate);
  IF ROUND((v_pl->>'sales_discounts')::numeric, 3) <> 12.345 THEN
    RAISE EXCEPTION 'P1.2 P&L FAIL: sales_discounts=%, expected 12.345', v_pl->>'sales_discounts';
  END IF;
  IF ROUND((v_pl->>'opex_packaging')::numeric, 3) <> 14.375 THEN
    RAISE EXCEPTION 'P1.2 P&L FAIL: opex_packaging=%, expected 14.375', v_pl->>'opex_packaging';
  END IF;

  v_tb := public.get_trial_balance(v_rest_id, v_pdate, v_pdate);
  IF COALESCE((v_tb->>'is_balanced')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'P1.2 TB FAIL: Trial Balance unbalanced: %', v_tb;
  END IF;

  RAISE NOTICE 'PASS: P1.2 LYD 3dp verified (net_due=%, 2120_net=0.000, disc=12.345, exp=14.375, TB balanced=true)!', v_expected_due;
END $$;
SQL


echo "=== [10/10] Verifying P1.3: 3-item coupon rounding cap (290.000), equal-price size exchange (0.000) & COD_ALREADY_SETTLED guard ==="
$PSQL -d orbit_s09 << 'SQL'
DO $$
DECLARE
  v_rest_id   UUID;
  v_owner     UUID;
  v_prod_id   UUID;
  v_courier   UUID;
  v_var_100   UUID;
  v_var_s54   UUID;
  v_var_s56   UUID;
  v_pdate     DATE := (CURRENT_DATE + INTERVAL '1 year' + INTERVAL '3 days')::DATE;
  v_ord_res   JSONB;
  v_ord_id    UUID;
  v_oi_id     UUID;
  v_r1        JSONB;
  v_r2        JSONB;
  v_r3        JSONB;
  v_sum_ref   NUMERIC(15,3);
  v_exc       JSONB;
  v_set_res   JSONB;
  v_blocked   BOOLEAN := false;
  v_cash_ret  JSONB;
  v_tb        JSONB;
BEGIN
  SELECT id, owner_id INTO v_rest_id, v_owner
  FROM public.restaurants WHERE is_active = true ORDER BY created_at DESC LIMIT 1;

  SELECT id INTO v_courier FROM public.couriers WHERE restaurant_id = v_rest_id LIMIT 1;
  SELECT product_id INTO v_prod_id FROM public.product_variants WHERE restaurant_id = v_rest_id LIMIT 1;

  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);

  -- Create test variants: 100 LYD item, plus Size 54 and Size 56 at 300 LYD each
  INSERT INTO public.product_variants (restaurant_id, product_id, sku, size, color, price, cost_price, moving_avg_cost, stock_qty, is_active, is_dynamic)
  VALUES (v_rest_id, v_prod_id, 'P13-ITEM-100', 'M', 'أسود', 100.000, 40.000, 40.0000, 20, true, false)
  RETURNING id INTO v_var_100;

  INSERT INTO public.product_variants (restaurant_id, product_id, sku, size, color, price, cost_price, moving_avg_cost, stock_qty, is_active, is_dynamic)
  VALUES (v_rest_id, v_prod_id, 'P13-ABY-54', '54', 'كحلي', 300.000, 120.000, 120.0000, 10, true, false)
  RETURNING id INTO v_var_s54;

  INSERT INTO public.product_variants (restaurant_id, product_id, sku, size, color, price, cost_price, moving_avg_cost, stock_qty, is_active, is_dynamic)
  VALUES (v_rest_id, v_prod_id, 'P13-ABY-56', '56', 'كحلي', 300.000, 120.000, 120.0000, 10, true, false)
  RETURNING id INTO v_var_s56;

  -- Promo 1: Fixed 10.000 LYD off
  INSERT INTO public.promo_codes (restaurant_id, code, discount_type, discount_value, min_order_amount, is_active)
  VALUES (v_rest_id, 'P13FIX10', 'fixed', 10.000, 0, true)
  ON CONFLICT (restaurant_id, code) DO UPDATE SET discount_value = 10.000, is_active = true;

  -- Promo 2: 10% off
  INSERT INTO public.promo_codes (restaurant_id, code, discount_type, discount_value, min_order_amount, is_active)
  VALUES (v_rest_id, 'P13PCT10', 'percent', 10.000, 0, true)
  ON CONFLICT (restaurant_id, code) DO UPDATE SET discount_value = 10.000, is_active = true;

  -- (1) 3 partial returns of 100.000 LYD items with 10.000 LYD coupon -> exact 290.000 total refund
  v_ord_res := public.create_odoo_store_order(
    p_restaurant_id    => v_rest_id,
    p_customer_name    => 'زبونة تقريب P1.3',
    p_customer_phone   => '0913334455',
    p_delivery_address => 'طرابلس',
    p_delivery_fee     => 0,
    p_deposit_paid     => 0,
    p_order_note       => 'اختبار 3 قطع بكوبون 10',
    p_items            => jsonb_build_array(jsonb_build_object('product_id', v_prod_id, 'variant_id', v_var_100, 'qty', 3)),
    p_promo_code       => 'P13FIX10'
  );
  v_ord_id := (v_ord_res->>'order_id')::UUID;
  PERFORM public.post_order_sale_accounting(v_ord_id, v_pdate, 'cash');
  SELECT id INTO v_oi_id FROM public.order_items WHERE order_id = v_ord_id LIMIT 1;

  v_r1 := public.post_return_or_exchange_accounting(v_oi_id, 'return', 1, true, NULL, 'cash', 'مرتجع 1/3', v_pdate, 'P13-RET-1');
  v_r2 := public.post_return_or_exchange_accounting(v_oi_id, 'return', 1, true, NULL, 'cash', 'مرتجع 2/3', v_pdate, 'P13-RET-2');
  v_r3 := public.post_return_or_exchange_accounting(v_oi_id, 'return', 1, true, NULL, 'cash', 'مرتجع 3/3', v_pdate, 'P13-RET-3');

  v_sum_ref := ROUND((v_r1->>'refund_amount')::numeric + (v_r2->>'refund_amount')::numeric + (v_r3->>'refund_amount')::numeric, 3);
  IF v_sum_ref <> 290.000 THEN
    RAISE EXCEPTION 'P1.3 ROUNDING FAIL: sum of 3 partial returns = %, expected 290.000 (r1=%, r2=%, r3=%)',
      v_sum_ref, v_r1->>'refund_amount', v_r2->>'refund_amount', v_r3->>'refund_amount';
  END IF;

  -- (2) Equal-price size exchange (Size 54 -> Size 56 @ 300 LYD with 10% coupon) -> price_diff = 0.000
  v_ord_res := public.create_odoo_store_order(
    p_restaurant_id    => v_rest_id,
    p_customer_name    => 'زبونة استبدال مقاس P1.3',
    p_customer_phone   => '0924445566',
    p_delivery_address => 'طرابلس',
    p_delivery_fee     => 0,
    p_deposit_paid     => 0,
    p_order_note       => 'اختبار استبدال مقاس مع كوبون',
    p_items            => jsonb_build_array(jsonb_build_object('product_id', v_prod_id, 'variant_id', v_var_s54, 'qty', 1)),
    p_promo_code       => 'P13PCT10'
  );
  v_ord_id := (v_ord_res->>'order_id')::UUID;
  PERFORM public.post_order_sale_accounting(v_ord_id, v_pdate, 'cash');
  SELECT id INTO v_oi_id FROM public.order_items WHERE order_id = v_ord_id LIMIT 1;

  v_exc := public.post_return_or_exchange_accounting(v_oi_id, 'exchange', 1, true, v_var_s56, 'cash', 'استبدال مقاس 54 إلى 56', v_pdate, 'P13-EXC-EQ');
  IF ROUND((v_exc->>'price_diff')::numeric, 3) <> 0.000 OR ROUND((v_exc->>'refund_amount')::numeric, 3) <> 0.000 THEN
    RAISE EXCEPTION 'P1.3 EXCHANGE OVERCHARGE FAIL: expected price_diff=0.000 & refund=0.000, got %', v_exc;
  END IF;

  -- (3) Settled-COD guard: settle COD order, then cod return MUST raise COD_ALREADY_SETTLED; cash return MUST succeed
  v_ord_res := public.create_odoo_store_order(
    p_restaurant_id    => v_rest_id,
    p_customer_name    => 'زبونة عهدة مسواة P1.3',
    p_customer_phone   => '0916667788',
    p_delivery_address => 'طرابلس',
    p_delivery_fee     => 0,
    p_deposit_paid     => 0,
    p_order_note       => 'اختبار عهدة مسواة',
    p_items            => jsonb_build_array(jsonb_build_object('product_id', v_prod_id, 'variant_id', v_var_100, 'qty', 1)),
    p_promo_code       => NULL
  );
  v_ord_id := (v_ord_res->>'order_id')::UUID;
  UPDATE public.orders SET courier_id = v_courier WHERE id = v_ord_id;
  PERFORM public.post_order_sale_accounting(v_ord_id, v_pdate, 'cod');
  v_set_res := public.settle_courier_cod_accounting(v_rest_id, v_courier, ARRAY[v_ord_id], 'cash', v_pdate, 'تصفية P1.3', 'P13-SETTLE');
  SELECT id INTO v_oi_id FROM public.order_items WHERE order_id = v_ord_id LIMIT 1;

  BEGIN
    PERFORM public.post_return_or_exchange_accounting(v_oi_id, 'return', 1, true, NULL, 'cod', 'محاولة مرتجع COD بعد التصفية', v_pdate, 'P13-COD-BLOCK');
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%COD_ALREADY_SETTLED%' THEN
      v_blocked := true;
    ELSE
      RAISE;
    END IF;
  END;

  IF NOT v_blocked THEN
    RAISE EXCEPTION 'P1.3 COD GUARD FAIL: cod return on settled order was NOT blocked!';
  END IF;

  v_cash_ret := public.post_return_or_exchange_accounting(v_oi_id, 'return', 1, true, NULL, 'cash', 'مرتجع نقدي بعد تصفية العهدة', v_pdate, 'P13-CASH-OK');
  IF COALESCE((v_cash_ret->>'ok')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'P1.3 CASH FALLBACK FAIL: %', v_cash_ret;
  END IF;

  v_tb := public.get_trial_balance(v_rest_id, v_pdate, v_pdate);
  IF COALESCE((v_tb->>'is_balanced')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'P1.3 TB FAIL: Trial Balance unbalanced: %', v_tb;
  END IF;

  RAISE NOTICE 'PASS: P1.3 verified (3-item sum=%, r1=%, r2=%, r3=%, size_exchange_diff=0.000, COD_ALREADY_SETTLED=blocked, TB=balanced)!',
    v_sum_ref, v_r1->>'refund_amount', v_r2->>'refund_amount', v_r3->>'refund_amount';
END $$;
SQL


echo "=== [11/11] Verifying P1.4: Cashier RLS lockdown, authenticated cost-column hiding & track_order_public brute-force rate limit ==="
$PSQL -d orbit_s09 << 'SQL'
DO $$
DECLARE
  v_priv       BOOLEAN;
  v_rest_id    UUID;
  v_owner      UUID;
  v_cashier    UUID := 'cccccccc-cccc-cccc-cccc-cccccccccccc';
  v_owner_vars JSONB;
  v_res        JSONB;
  v_i          INTEGER;
  v_blocked    BOOLEAN := false;
BEGIN
  -- 1) Column-level privilege check on authenticated
  SELECT has_column_privilege('authenticated', 'public.product_variants', 'cost_price', 'SELECT') INTO v_priv;
  IF v_priv THEN RAISE EXCEPTION 'P1.4 FAIL: authenticated still has SELECT on product_variants.cost_price!'; END IF;

  SELECT has_column_privilege('authenticated', 'public.product_variants', 'moving_avg_cost', 'SELECT') INTO v_priv;
  IF v_priv THEN RAISE EXCEPTION 'P1.4 FAIL: authenticated still has SELECT on product_variants.moving_avg_cost!'; END IF;

  SELECT has_column_privilege('authenticated', 'public.product_variants', 'price', 'SELECT') INTO v_priv;
  IF NOT v_priv THEN RAISE EXCEPTION 'P1.4 FAIL: authenticated lost SELECT on product_variants.price!'; END IF;

  SELECT id, owner_id INTO v_rest_id, v_owner
  FROM public.restaurants WHERE is_active = true ORDER BY created_at DESC LIMIT 1;

  -- Ensure cashier user exists for this restaurant
  INSERT INTO auth.users (id, email) VALUES (v_cashier, 'cashier_p14@orbit.test') ON CONFLICT DO NOTHING;
  INSERT INTO public.restaurant_staff (restaurant_id, user_id, role, is_active)
  VALUES (v_rest_id, v_cashier, 'cashier', true)
  ON CONFLICT (restaurant_id, user_id) DO UPDATE SET role = 'cashier', is_active = true;

  -- 2) Owner calling get_admin_product_variants sees non-null cost_price
  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);
  v_owner_vars := public.get_admin_product_variants(v_rest_id, 10);
  IF jsonb_array_length(v_owner_vars) = 0 OR (v_owner_vars->0->>'cost_price') IS NULL THEN
    RAISE EXCEPTION 'P1.4 FAIL: owner should see cost_price via get_admin_product_variants, got %', v_owner_vars->0;
  END IF;

  -- 3) track_order_public: 31 distinct tracking codes from same IP within 60s MUST be rate-limited on #31
  PERFORM set_config('request.headers', '{"x-real-ip":"198.51.100.77"}', true);
  FOR v_i IN 1..30 LOOP
    v_res := public.track_order_public(v_rest_id, 'BRUTE-' || lpad(v_i::text, 3, '0'));
    IF (v_res->>'error') LIKE '%محاولات كثيرة%' THEN
      RAISE EXCEPTION 'P1.4 FAIL: track_order_public rate-limited too early at attempt %: %', v_i, v_res;
    END IF;
  END LOOP;

  v_res := public.track_order_public(v_rest_id, 'BRUTE-031');
  IF COALESCE(v_res->>'error', '') NOT LIKE '%محاولات كثيرة%' THEN
    RAISE EXCEPTION 'P1.4 FAIL: 31st distinct track_order_public guess was NOT rate-limited: %', v_res;
  END IF;
END $$;

-- 4) Grant Supabase-equivalent table privileges to `authenticated` so RLS policies are genuinely exercised
GRANT SELECT, INSERT, UPDATE, DELETE ON public.orders, public.promo_codes, public.delivery_zones, public.couriers, public.courier_settlements TO authenticated;

BEGIN;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', 'cccccccc-cccc-cccc-cccc-cccccccccccc', true);
DO $$
DECLARE
  v_rest_id      UUID;
  v_cashier_vars JSONB;
  v_rows         INTEGER;
  v_denied       BOOLEAN;
BEGIN
  SELECT id INTO v_rest_id FROM public.restaurants WHERE is_active = true ORDER BY created_at DESC LIMIT 1;

  -- Cashier calling get_admin_product_variants gets NULL for cost_price & moving_avg_cost
  v_cashier_vars := public.get_admin_product_variants(v_rest_id, 10);
  IF jsonb_array_length(v_cashier_vars) = 0
     OR (v_cashier_vars->0->>'cost_price') IS NOT NULL
     OR (v_cashier_vars->0->>'moving_avg_cost') IS NOT NULL THEN
    RAISE EXCEPTION 'P1.4 COST LEAK FAIL: cashier received cost data in get_admin_product_variants: %', v_cashier_vars->0;
  END IF;

  -- Cashier direct UPDATE on orders must affect 0 rows
  UPDATE public.orders SET status = 'cancelled' WHERE restaurant_id = v_rest_id;
  GET DIAGNOSTICS v_rows = ROW_COUNT;
  IF v_rows > 0 THEN
    RAISE EXCEPTION 'P1.4 RLS FAIL: cashier directly updated % rows in public.orders!', v_rows;
  END IF;

  -- Cashier direct DELETE on orders must affect 0 rows
  DELETE FROM public.orders WHERE restaurant_id = v_rest_id;
  GET DIAGNOSTICS v_rows = ROW_COUNT;
  IF v_rows > 0 THEN
    RAISE EXCEPTION 'P1.4 RLS FAIL: cashier directly deleted % rows in public.orders!', v_rows;
  END IF;

  -- Cashier direct INSERT on promo_codes must raise RLS violation
  v_denied := false;
  BEGIN
    INSERT INTO public.promo_codes (restaurant_id, code, discount_type, discount_value, is_active)
    VALUES (v_rest_id, 'CASHIERHACK', 'percent', 99, true);
  EXCEPTION WHEN insufficient_privilege THEN
    v_denied := true;
  END;
  IF NOT v_denied THEN
    RAISE EXCEPTION 'P1.4 RLS FAIL: cashier was allowed to INSERT into promo_codes!';
  END IF;

  -- Cashier direct DELETE on promo_codes must affect 0 rows
  DELETE FROM public.promo_codes WHERE restaurant_id = v_rest_id;
  GET DIAGNOSTICS v_rows = ROW_COUNT;
  IF v_rows > 0 THEN
    RAISE EXCEPTION 'P1.4 RLS FAIL: cashier directly deleted % rows in promo_codes!', v_rows;
  END IF;

  -- Cashier direct INSERT on delivery_zones must raise RLS violation
  v_denied := false;
  BEGIN
    INSERT INTO public.delivery_zones (restaurant_id, name, fee, is_active)
    VALUES (v_rest_id, 'منطقة وهمية', 0, true);
  EXCEPTION WHEN insufficient_privilege THEN
    v_denied := true;
  END;
  IF NOT v_denied THEN
    RAISE EXCEPTION 'P1.4 RLS FAIL: cashier was allowed to INSERT into delivery_zones!';
  END IF;

  -- Cashier direct INSERT on couriers must raise RLS violation
  v_denied := false;
  BEGIN
    INSERT INTO public.couriers (restaurant_id, full_name, phone, pin_hash, is_active)
    VALUES (v_rest_id, 'مندوب وهمي', '0910009999', 'x', true);
  EXCEPTION WHEN insufficient_privilege THEN
    v_denied := true;
  END;
  IF NOT v_denied THEN
    RAISE EXCEPTION 'P1.4 RLS FAIL: cashier was allowed to INSERT into couriers!';
  END IF;

  RAISE NOTICE 'PASS: P1.4 verified (cashier RLS blocked on orders/promo_codes/zones/couriers, cost_price/moving_avg_cost hidden, 31st distinct track_order_public rate-limited)!';
END $$;
COMMIT;
SQL

echo "=== [P2.3] Verifying get_daily_executive_summary (Africa/Tripoli 3dp Z-Report & RBAC) ==="
$PSQL -d orbit_s09 <<'SQL'
BEGIN;
DO $$
DECLARE
  v_rest_id       UUID;
  v_owner_id      UUID;
  v_cashier_id    UUID;
  v_var_id        UUID;
  v_prod_id       UUID;
  v_ord_today_id  UUID;
  v_ord_prev_id   UUID;
  v_res_owner     JSONB;
  v_res_cashier   JSONB;
  v_anon_exec     BOOLEAN;
BEGIN
  -- 1. Verify anon cannot execute get_daily_executive_summary
  SELECT has_function_privilege('anon', 'public.get_daily_executive_summary(uuid,date)', 'EXECUTE') INTO v_anon_exec;
  IF v_anon_exec THEN
    RAISE EXCEPTION 'P2.3 SECURITY FAIL: anon has EXECUTE on get_daily_executive_summary!';
  END IF;

  SELECT id INTO v_rest_id FROM public.restaurants LIMIT 1;
  SELECT user_id INTO v_owner_id FROM public.restaurant_staff WHERE restaurant_id = v_rest_id AND role = 'owner' LIMIT 1;
  SELECT user_id INTO v_cashier_id FROM public.restaurant_staff WHERE restaurant_id = v_rest_id AND role = 'cashier' LIMIT 1;
  SELECT id, product_id INTO v_var_id, v_prod_id FROM public.product_variants WHERE restaurant_id = v_rest_id LIMIT 1;

  -- Seed a UTC 2026-06-14 22:30:00+00 order (= 2026-12-07 00:30:00 Africa/Tripoli!)
  INSERT INTO public.orders (
    restaurant_id, display_number, tracking_code, order_type, status, payment_method,
    customer_name, customer_phone, delivery_zone_name,
    subtotal_amount, discount_amount, delivery_fee, total_amount,
    deposit_paid, returned_amount, cod_receivable_adjustment, cod_settled, created_at
  ) VALUES (
    v_rest_id, 99101, 'TR-P23-TODAY', 'store_delivery', 'delivered', 'cod',
    'زبونة طرابلس اليوم', '0911112233', 'طرابلس',
    100.250, 0.000, 15.000, 115.250,
    0.000, 0.000, 0.000, false, '2026-06-14 22:30:00+00'::timestamptz
  ) RETURNING id INTO v_ord_today_id;

  INSERT INTO public.order_items (
    restaurant_id, order_id, dish_id, variant_id, sku, variant_label, dish_name,
    unit_price, unit_cost_snapshot, quantity, returned_qty
  ) VALUES (
    v_rest_id, v_ord_today_id, v_prod_id, v_var_id, 'SKU-P23-T', 'أسود/56', 'عباية اختبار',
    100.250, 60.125, 1, 0
  );

  -- Seed a UTC 2026-06-14 10:00:00+00 order (= 2026-12-06 12:00:00 Africa/Tripoli = yesterday)
  INSERT INTO public.orders (
    restaurant_id, display_number, tracking_code, order_type, status, payment_method,
    customer_name, customer_phone, delivery_zone_name,
    subtotal_amount, discount_amount, delivery_fee, total_amount,
    deposit_paid, returned_amount, cod_receivable_adjustment, cod_settled, created_at
  ) VALUES (
    v_rest_id, 99102, 'TR-P23-YEST', 'store_delivery', 'delivered', 'cash',
    'زبونة أمس', '0911112244', 'طرابلس',
    50.000, 0.000, 10.000, 60.000,
    0.000, 0.000, 0.000, true, '2026-06-14 10:00:00+00'::timestamptz
  ) RETURNING id INTO v_ord_prev_id;

  INSERT INTO public.order_items (
    restaurant_id, order_id, dish_id, variant_id, sku, variant_label, dish_name,
    unit_price, unit_cost_snapshot, quantity, returned_qty
  ) VALUES (
    v_rest_id, v_ord_prev_id, v_prod_id, v_var_id, 'SKU-P23-Y', 'أسود/54', 'عباية أمس',
    50.000, 30.000, 1, 0
  );

  -- Seed expenses for 2026-12-07 (20.125) and 2026-12-06 (10.000)
  INSERT INTO public.operating_expenses (restaurant_id, category, note, amount, expense_date)
  VALUES
    (v_rest_id, 'تغليف', 'أكياس شحن اليوم', 20.125, '2026-06-15'),
    (v_rest_id, 'تغليف', 'أكياس شحن أمس', 10.000, '2026-06-14');

  -- Call as owner for 2026-12-07 (Africa/Tripoli)
  PERFORM set_config('request.jwt.claim.sub', v_owner_id::TEXT, true);
  v_res_owner := public.get_daily_executive_summary(v_rest_id, '2026-06-15'::DATE);

  IF (v_res_owner->>'timezone') <> 'Africa/Tripoli' THEN
    RAISE EXCEPTION 'P2.3 FAIL: wrong timezone %', v_res_owner->>'timezone';
  END IF;
  IF (v_res_owner->>'today_orders_count')::INT <> 1 THEN
    RAISE EXCEPTION 'P2.3 FAIL: expected today_orders_count=1 (Tripoli UTC+2 boundary), got %', v_res_owner->>'today_orders_count';
  END IF;
  IF (v_res_owner->>'today_net_sales')::NUMERIC <> 115.250 THEN
    RAISE EXCEPTION 'P2.3 FAIL: expected today_net_sales=115.250, got %', v_res_owner->>'today_net_sales';
  END IF;
  IF (v_res_owner->>'today_expenses')::NUMERIC <> 20.125 THEN
    RAISE EXCEPTION 'P2.3 FAIL: expected today_expenses=20.125, got %', v_res_owner->>'today_expenses';
  END IF;
  IF (v_res_owner->>'today_cogs')::NUMERIC <> 60.125 THEN
    RAISE EXCEPTION 'P2.3 FAIL: expected today_cogs=60.125, got %', v_res_owner->>'today_cogs';
  END IF;
  IF (v_res_owner->>'today_net_profit')::NUMERIC <> 35.000 THEN
    RAISE EXCEPTION 'P2.3 FAIL: expected today_net_profit=35.000 (115.250 - 60.125 - 20.125), got %', v_res_owner->>'today_net_profit';
  END IF;
  IF (v_res_owner->'deltas'->>'net_sales')::NUMERIC <> 55.250 THEN
    RAISE EXCEPTION 'P2.3 FAIL: expected net_sales delta=55.250, got %', v_res_owner->'deltas'->>'net_sales';
  END IF;

  -- Call as cashier: must NOT receive COGS or net profit
  IF v_cashier_id IS NOT NULL THEN
    PERFORM set_config('request.jwt.claim.sub', v_cashier_id::TEXT, true);
    v_res_cashier := public.get_daily_executive_summary(v_rest_id, '2026-06-15'::DATE);
    IF (v_res_cashier->>'today_cogs') IS NOT NULL OR (v_res_cashier->>'today_net_profit') IS NOT NULL THEN
      RAISE EXCEPTION 'P2.3 RBAC FAIL: cashier saw COGS/net_profit in get_daily_executive_summary: %', v_res_cashier;
    END IF;
  END IF;

  RAISE NOTICE 'PASS: P2.3 verified (Africa/Tripoli UTC+2 boundary, 3dp Z-Report math, yesterday deltas & cashier COGS hiding)!';
END $$;
ROLLBACK;
SQL

echo "=== [P3.1] Verifying product-images Storage Bucket RLS & PostgreSQL Base64 Guard ==="
$PSQL -d orbit_s09 <<'SQL'
BEGIN;
DO $$
DECLARE
  v_owner_id   UUID := '11111111-1111-1111-1111-111111111111';
  v_cashier_id UUID;
  v_rest_id    UUID;
  v_prod_id    UUID;
  v_other_rest UUID := '99999999-9999-9999-9999-999999999999';
  v_bucket_ok  BOOLEAN;
  v_blocked    BOOLEAN := FALSE;
  v_cnt        INT;
BEGIN
  SELECT id INTO v_rest_id FROM public.restaurants LIMIT 1;
  SELECT id INTO v_prod_id FROM public.products WHERE restaurant_id = v_rest_id LIMIT 1;
  SELECT user_id INTO v_cashier_id FROM public.restaurant_staff WHERE restaurant_id = v_rest_id AND role = 'cashier' LIMIT 1;

  -- 1. Verify product-images bucket configuration
  SELECT EXISTS (
    SELECT 1 FROM storage.buckets
    WHERE id = 'product-images'
      AND public = TRUE
      AND file_size_limit = 204800
      AND 'image/webp' = ANY(allowed_mime_types)
  ) INTO v_bucket_ok;
  IF NOT v_bucket_ok THEN
    RAISE EXCEPTION 'P3.1 FAIL: product-images bucket not configured properly';
  END IF;

  -- 2. Verify PostgreSQL CHECK rejects Base64 data:image/ in products.images
  v_blocked := FALSE;
  BEGIN
    UPDATE public.products
    SET images = '["data:image/webp;base64,UklGRh4AAABXRUJQ"]'::jsonb
    WHERE id = v_prod_id;
  EXCEPTION WHEN check_violation THEN
    v_blocked := TRUE;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'P3.1 FAIL: products.images allowed Base64 data:image URI!';
  END IF;

  -- 3. Verify clean HTTPS Storage URL is accepted
  UPDATE public.products
  SET images = jsonb_build_array('https://demo.supabase.co/storage/v1/object/public/product-images/' || v_rest_id || '/products/p1.webp')
  WHERE id = v_prod_id;

  -- 4. Test storage.objects RLS: owner INSERT/DELETE allowed in own tenant folder
  PERFORM set_config('request.jwt.claim.sub', v_owner_id::TEXT, true);
  SET LOCAL ROLE authenticated;

  INSERT INTO storage.objects (bucket_id, name, owner)
  VALUES ('product-images', v_rest_id::TEXT || '/products/test-p31.webp', v_owner_id);

  -- Owner cross-tenant INSERT must be blocked
  v_blocked := FALSE;
  BEGIN
    INSERT INTO storage.objects (bucket_id, name, owner)
    VALUES ('product-images', v_other_rest::TEXT || '/products/hijack.webp', v_owner_id);
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := TRUE;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'P3.1 RLS FAIL: owner inserted into another tenant folder!';
  END IF;

  -- Cashier INSERT must be blocked
  IF v_cashier_id IS NOT NULL THEN
    PERFORM set_config('request.jwt.claim.sub', v_cashier_id::TEXT, true);
    v_blocked := FALSE;
    BEGIN
      INSERT INTO storage.objects (bucket_id, name, owner)
      VALUES ('product-images', v_rest_id::TEXT || '/products/cashier.webp', v_cashier_id);
    EXCEPTION WHEN insufficient_privilege THEN
      v_blocked := TRUE;
    END;
    IF NOT v_blocked THEN
      RAISE EXCEPTION 'P3.1 RLS FAIL: cashier was allowed to upload to product-images!';
    END IF;
  END IF;

  -- Public anon SELECT allowed, anon INSERT blocked
  RESET ROLE;
  SET LOCAL ROLE anon;
  SELECT count(*) INTO v_cnt FROM storage.objects WHERE bucket_id = 'product-images';
  IF v_cnt < 1 THEN
    RAISE EXCEPTION 'P3.1 RLS FAIL: anon could not read public product-images!';
  END IF;

  v_blocked := FALSE;
  BEGIN
    INSERT INTO storage.objects (bucket_id, name)
    VALUES ('product-images', v_rest_id::TEXT || '/products/anon.webp');
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := TRUE;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'P3.1 RLS FAIL: anon was allowed to upload to product-images!';
  END IF;

  RESET ROLE;
  RAISE NOTICE 'PASS: P3.1 verified (product-images bucket, tenant-scoped owner/manager RLS, cashier/anon write blocked, Base64 DB guard enforced)!';
END $$;
ROLLBACK;
SQL

echo "=== [P4.3] Testing Multi-Line FX Purchase (3-line USD + Air Freight IAS 2.11) & Dead-Stock RPC ==="
$PSQL -d orbit_s09 <<'SQL'
BEGIN;
DO $$
DECLARE
  v_rest_id   UUID;
  v_owner_id  UUID;
  v_sup_id    UUID;
  v_prod_id   UUID;
  v_v1        UUID;
  v_v2        UUID;
  v_v3        UUID;
  v_res       JSONB;
  v_inv_id    UUID;
  v_test_date DATE := (date_trunc('year', CURRENT_DATE) + INTERVAL '1 year + 15 days')::DATE;
  v_lines_sum NUMERIC(15,3);
  v_inv_tot   NUMERIC(15,3);
  v_tb_diff   NUMERIC(15,3);
  v_dead_cnt  INTEGER;
  v_dead_cap  NUMERIC(15,3);
BEGIN
  SELECT id INTO v_rest_id FROM public.restaurants LIMIT 1;
  SELECT user_id INTO v_owner_id FROM public.restaurant_staff WHERE restaurant_id = v_rest_id AND role = 'owner' LIMIT 1;
  SELECT id INTO v_sup_id FROM public.suppliers WHERE restaurant_id = v_rest_id LIMIT 1;
  SELECT id INTO v_prod_id FROM public.products WHERE restaurant_id = v_rest_id LIMIT 1;

  -- Create 3 clean variants for deterministic 3-line USD purchase test
  INSERT INTO public.product_variants (restaurant_id, product_id, sku, price, cost_price, moving_avg_cost, stock_qty, is_active, created_at)
  VALUES (v_rest_id, v_prod_id, 'FX-USD-01', 250.000, 0, 0, 0, TRUE, now() - INTERVAL '45 days')
  RETURNING id INTO v_v1;

  INSERT INTO public.product_variants (restaurant_id, product_id, sku, price, cost_price, moving_avg_cost, stock_qty, is_active)
  VALUES (v_rest_id, v_prod_id, 'FX-USD-02', 320.000, 0, 0, 0, TRUE)
  RETURNING id INTO v_v2;

  INSERT INTO public.product_variants (restaurant_id, product_id, sku, price, cost_price, moving_avg_cost, stock_qty, is_active)
  VALUES (v_rest_id, v_prod_id, 'FX-USD-03', 180.000, 0, 0, 0, TRUE)
  RETURNING id INTO v_v3;

  PERFORM set_config('request.jwt.claim.sub', v_owner_id::TEXT, true);

  -- 3-line USD purchase invoice @ 6.150 LYD/USD with $120 air freight & $20 discount:
  -- Line 1: 10 * $25 = $250
  -- Line 2: 5  * $40 = $200
  -- Line 3: 8  * $15 = $120
  -- Foreign subtotal = $570.000, discount = $20.000, air freight = $120.000 => foreign_total = $670.000
  -- LYD total = 670.000 * 6.150 = 4120.500 LYD
  v_res := public.post_purchase_invoice(
    v_rest_id,
    v_sup_id,
    v_test_date,
    'credit',
    jsonb_build_array(
      jsonb_build_object('variant_id', v_v1, 'qty', 10, 'unit_cost', 25),
      jsonb_build_object('variant_id', v_v2, 'qty', 5,  'unit_cost', 40),
      jsonb_build_object('variant_id', v_v3, 'qty', 8,  'unit_cost', 15)
    ),
    120,
    20,
    1000,
    'INV-USD-3LINE',
    NULL,
    '3-line USD air freight test',
    'test-p43-usd-3line',
    'USD',
    6.150
  );

  v_inv_id  := (v_res->>'purchase_invoice_id')::UUID;
  v_inv_tot := (v_res->>'total_amount')::NUMERIC(15,3);

  IF (v_res->>'currency_code') <> 'USD' OR (v_res->>'foreign_total')::NUMERIC(15,3) <> 670.000 THEN
    RAISE EXCEPTION 'P4.3 FAIL: unexpected FX metadata: %', v_res;
  END IF;

  IF v_inv_tot <> 4120.500 THEN
    RAISE EXCEPTION 'P4.3 FAIL: expected LYD total 4120.500, got %', v_inv_tot;
  END IF;

  -- Sum of capitalized line_total must match LYD invoice total to 0.000
  SELECT ROUND(SUM(line_total), 3) INTO v_lines_sum
  FROM public.purchase_invoice_lines
  WHERE purchase_invoice_id = v_inv_id;

  IF v_lines_sum <> v_inv_tot THEN
    RAISE EXCEPTION 'P4.3 FAIL: capitalized lines sum (%) != invoice total (%)', v_lines_sum, v_inv_tot;
  END IF;

  -- Trial Balance must be strictly balanced (0.000 diff)
  v_res := public.get_trial_balance(v_rest_id, NULL, v_test_date + 1);
  v_tb_diff := ROUND(COALESCE((v_res->>'total_debit')::NUMERIC, 0) - COALESCE((v_res->>'total_credit')::NUMERIC, 0), 3);

  IF COALESCE((v_res->>'is_balanced')::BOOLEAN, FALSE) IS NOT TRUE OR v_tb_diff <> 0.000 THEN
    RAISE EXCEPTION 'P4.3 FAIL: Trial Balance unbalanced (diff=%, tb=%)!', v_tb_diff, v_res;
  END IF;

  -- Verify get_dead_stock_variants detects v_v1 (created 45 days ago, stock=10, 0 sales)
  SELECT COUNT(*), COALESCE(SUM(locked_capital), 0)
  INTO v_dead_cnt, v_dead_cap
  FROM public.get_dead_stock_variants(v_rest_id, 30)
  WHERE variant_id = v_v1;

  IF v_dead_cnt <> 1 OR v_dead_cap <= 0 THEN
    RAISE EXCEPTION 'P4.3 FAIL: dead stock RPC missed 45-day unsold variant (cnt=%, cap=%)', v_dead_cnt, v_dead_cap;
  END IF;

  RAISE NOTICE 'PASS: P4.3 verified (3-line USD @ 6.150 = 4120.500 LYD capitalized across 3 variants, lines_sum=%, TB diff=%, dead_stock_cap=% LYD)!',
    v_lines_sum, v_tb_diff, v_dead_cap;
END $$;
ROLLBACK;
SQL

echo "=== [V6-1.1] Verifying Migration 020: Legacy Anon RPC Lockdown & restaurant_staff.email ==="
$PSQL -d orbit_s09 <<'SQL'
DO $$
DECLARE
  v_sig TEXT;
  v_revoked_all TEXT[] := ARRAY[
    'public.create_order(uuid,jsonb)',
    'public.create_store_order(uuid,jsonb)',
    'public.track_order(text,text,integer)',
    'public.track_active_order_by_number(text,integer)',
    'public.resolve_or_create_dynamic_variant(uuid,uuid[])',
    'public.get_executive_analytics(uuid,integer)'
  ];
  v_staff_only TEXT[] := ARRAY[
    'public.set_order_status(uuid,text,text,text)',
    'public.get_general_ledger_paginated(uuid,text,date,date,integer,integer)'
  ];
  v_has_email BOOLEAN;
BEGIN
  FOREACH v_sig IN ARRAY v_revoked_all LOOP
    IF has_function_privilege('anon', v_sig, 'EXECUTE') THEN
      RAISE EXCEPTION 'V6-1.1 FAIL: anon still has EXECUTE on %', v_sig;
    END IF;
    IF has_function_privilege('authenticated', v_sig, 'EXECUTE') THEN
      RAISE EXCEPTION 'V6-1.1 FAIL: authenticated still has EXECUTE on %', v_sig;
    END IF;
  END LOOP;

  FOREACH v_sig IN ARRAY v_staff_only LOOP
    IF has_function_privilege('anon', v_sig, 'EXECUTE') THEN
      RAISE EXCEPTION 'V6-1.1 FAIL: anon still has EXECUTE on staff-only %', v_sig;
    END IF;
    IF NOT has_function_privilege('authenticated', v_sig, 'EXECUTE') THEN
      RAISE EXCEPTION 'V6-1.1 FAIL: authenticated lost EXECUTE on %', v_sig;
    END IF;
  END LOOP;

  SELECT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'restaurant_staff' AND column_name = 'email'
  ) INTO v_has_email;
  IF NOT v_has_email THEN
    RAISE EXCEPTION 'V6-1.1 FAIL: restaurant_staff.email column missing';
  END IF;

  RAISE NOTICE 'PASS: V6-1.1 verified (5 legacy RPCs revoked from anon+authenticated, 3 staff RPCs locked from anon/PUBLIC, restaurant_staff.email present)!';
END $$;
SQL

echo "=== [V6-2.1] Verifying Migration 021: 10 FK Indexes, Stable Order Index & Rate-Limit Pruning ==="
$PSQL -d orbit_s09 <<'SQL'
DO $$
DECLARE
  v_idx TEXT;
  v_expected TEXT[] := ARRAY[
    'idx_purchase_invoices_supplier_id',
    'idx_purchase_invoices_journal_entry_id',
    'idx_purchase_invoice_lines_variant_id',
    'idx_supplier_payments_supplier_id',
    'idx_supplier_payments_invoice_id',
    'idx_inventory_adjustments_variant_id',
    'idx_journal_entries_reversed_entry_id',
    'idx_journal_entries_reversal_entry_id',
    'idx_orders_deposit_journal_entry_id',
    'idx_loyalty_ledger_order_id',
    'idx_orders_rest_created_id',
    'idx_rpc_rate_limits_window_start'
  ];
  v_deleted INTEGER;
BEGIN
  FOREACH v_idx IN ARRAY v_expected LOOP
    IF to_regclass('public.' || v_idx) IS NULL THEN
      RAISE EXCEPTION 'V6-2.1 FAIL: expected index public.% missing', v_idx;
    END IF;
  END LOOP;

  -- Verify stale rate-limit buckets are pruned cleanly
  INSERT INTO public.rpc_rate_limits (bucket, window_start, call_count)
  VALUES ('v6_stale_bucket_test', now() - interval '2 hours', 5)
  ON CONFLICT (bucket) DO UPDATE SET window_start = now() - interval '2 hours';

  v_deleted := public.prune_expired_rpc_rate_limits(interval '1 hour');
  IF v_deleted < 1 THEN
    RAISE EXCEPTION 'V6-2.1 FAIL: prune_expired_rpc_rate_limits did not delete stale row';
  END IF;

  IF has_function_privilege('anon', 'public.prune_expired_rpc_rate_limits(interval)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.prune_expired_rpc_rate_limits(interval)', 'EXECUTE') THEN
    RAISE EXCEPTION 'V6-2.1 FAIL: prune_expired_rpc_rate_limits must remain internal only';
  END IF;

  RAISE NOTICE 'PASS: V6-2.1 verified (12 indexes present & rpc_rate_limits pruning deleted % stale rows)!', v_deleted;
END $$;
SQL

echo "=== [V6-3.2] Verifying Migration 022: get_storefront_bundle Safe LIMIT Caps & Zero Cost Leak ==="
$PSQL -d orbit_s09 <<'SQL'
BEGIN;
DO $$
DECLARE
  v_rest_id UUID;
  v_prod_id UUID;
  v_bundle  JSONB;
  v_z_len   INT;
  v_p_len   INT;
  v_v_len   INT;
BEGIN
  SELECT id INTO v_rest_id FROM public.restaurants WHERE is_active = true ORDER BY created_at ASC LIMIT 1;
  SELECT id INTO v_prod_id FROM public.products WHERE restaurant_id = v_rest_id LIMIT 1;

  -- Seed > 100 active delivery zones, > 200 active products, and > 1000 active variants inside rolled-back tx
  INSERT INTO public.delivery_zones (restaurant_id, name, fee, is_active, sort_order)
  SELECT v_rest_id, 'V632-ZONE-' || g, 10.000, true, g
  FROM generate_series(1, 115) g;

  INSERT INTO public.products (restaurant_id, name, slug, base_price, is_active, sort_order)
  SELECT v_rest_id, 'V632-PROD-' || g, 'v632-prod-' || g, 150.000, true, g
  FROM generate_series(1, 210) g;

  INSERT INTO public.product_variants (restaurant_id, product_id, sku, size, color, price, cost_price, stock_qty, is_active, sort_order)
  SELECT v_rest_id, v_prod_id, 'V632-VAR-' || g, 'M', 'أسود', 200.000, 95.000, 5, true, g
  FROM generate_series(1, 1025) g;

  v_bundle := public.get_storefront_bundle(v_rest_id::text);
  IF COALESCE((v_bundle->>'ok')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'V6-3.2 FAIL: get_storefront_bundle returned ok=false: %', v_bundle;
  END IF;

  -- 1) Verify LIMIT caps
  v_p_len := jsonb_array_length(v_bundle->'products');
  v_v_len := jsonb_array_length(v_bundle->'variants');
  v_z_len := jsonb_array_length(v_bundle->'zones');

  IF v_p_len <> 200 THEN
    RAISE EXCEPTION 'V6-3.2 FAIL: products cap expected 200, got %', v_p_len;
  END IF;
  IF v_v_len <> 1000 THEN
    RAISE EXCEPTION 'V6-3.2 FAIL: variants cap expected 1000, got %', v_v_len;
  END IF;
  IF v_z_len <> 100 THEN
    RAISE EXCEPTION 'V6-3.2 FAIL: zones cap expected 100, got %', v_z_len;
  END IF;

  -- 2) Verify zero cost_price / moving_avg_cost leakage
  IF v_bundle::text ILIKE '%cost_price%' OR v_bundle::text ILIKE '%moving_avg_cost%' THEN
    RAISE EXCEPTION 'V6-3.2 SECURITY FAIL: get_storefront_bundle leaked cost fields!';
  END IF;

  -- 3) Verify required keys & anon/authenticated execute privilege
  IF NOT (v_bundle ? 'restaurant' AND v_bundle ? 'products' AND v_bundle ? 'attributes'
          AND v_bundle ? 'values' AND v_bundle ? 'lines' AND v_bundle ? 'ptavs'
          AND v_bundle ? 'exclusions' AND v_bundle ? 'variants' AND v_bundle ? 'zones') THEN
    RAISE EXCEPTION 'V6-3.2 FAIL: get_storefront_bundle missing required JSONB keys!';
  END IF;
  IF NOT has_function_privilege('anon', 'public.get_storefront_bundle(text)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.get_storefront_bundle(text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'V6-3.2 FAIL: anon/authenticated lost EXECUTE on get_storefront_bundle(text)';
  END IF;

  RAISE NOTICE 'PASS: V6-3.2 verified (products=%/200, variants=%/1000, zones=%/100, 0 cost leak, all keys & privileges intact)!',
    v_p_len, v_v_len, v_z_len;
END $$;
ROLLBACK;
SQL

echo "=== [V7.1-ADV-1..7] Embedding all 7 V7.0/V7.1 Adversarial Regression Tests ==="
$PSQL -d orbit_s09 <<'SQL'
-- [V7.1-ADV-1] (P0-1): anon live stock SELECT succeeds while cost_price, moving_avg_cost & reserved_qty remain denied
BEGIN;
DO $$
DECLARE
  v_cnt INT;
BEGIN
  IF has_column_privilege('anon', 'public.product_variants', 'reserved_qty', 'SELECT')
     OR has_column_privilege('anon', 'public.product_variants', 'cost_price', 'SELECT')
     OR has_column_privilege('anon', 'public.product_variants', 'moving_avg_cost', 'SELECT') THEN
    RAISE EXCEPTION 'V7.1-ADV-1 FAIL: anon has SELECT on restricted product_variants columns';
  END IF;
  EXECUTE 'SET LOCAL ROLE anon';
  SELECT COUNT(*) INTO v_cnt FROM (
    SELECT id, stock_qty, is_active, is_dynamic FROM public.product_variants LIMIT 1
  ) t;
  EXECUTE 'RESET ROLE';
  RAISE NOTICE 'PASS: V7.1-ADV-1 (P0-1) anon live stock SELECT succeeded (rows=%) & reserved_qty/cost_price/moving_avg_cost denied', v_cnt;
END $$;
ROLLBACK;

-- [V7.1-ADV-2] (P0-2): record/refund_customer_deposit_accounting idempotent replay guard & GL 2120 integrity
BEGIN;
DO $$
DECLARE
  v_uid   UUID := gen_random_uuid();
  v_rest  UUID;
  v_zone  UUID;
  v_prod  UUID;
  v_var   UUID;
  v_ord   UUID;
  v_r1    JSONB;
  v_r2    JSONB;
  v_rf1   JSONB;
  v_rf2   JSONB;
  v_dep   NUMERIC(15,3);
  v_tb    JSONB;
  v_diff  NUMERIC(15,3);
BEGIN
  INSERT INTO auth.users(id, email) VALUES (v_uid, 'adv2@orbit.ly');
  INSERT INTO public.restaurants(name, slug, owner_id, is_active) VALUES ('ADV2 Store', 'adv2-store', v_uid, true) RETURNING id INTO v_rest;
  INSERT INTO public.restaurant_staff(restaurant_id, user_id, display_name, email, role, is_active) VALUES (v_rest, v_uid, 'Owner', 'adv2@orbit.ly', 'owner', true);
  PERFORM set_config('request.jwt.claim.sub', v_uid::text, true);
  PERFORM public.seed_default_coa(v_rest);

  INSERT INTO public.delivery_zones(restaurant_id, name, fee, is_active) VALUES (v_rest, 'Z1', 10.000, true) RETURNING id INTO v_zone;
  INSERT INTO public.products(restaurant_id, name, base_price, is_active) VALUES (v_rest, 'Abaya ADV2', 200.000, true) RETURNING id INTO v_prod;
  INSERT INTO public.product_variants(restaurant_id, product_id, sku, size, color, price, cost_price, moving_avg_cost, stock_qty, is_active, is_dynamic)
  VALUES (v_rest, v_prod, 'ADV2-01', 'M', 'Black', 200.000, 100.000, 100.000, 5, true, false) RETURNING id INTO v_var;

  v_ord := (public.create_odoo_store_order(
    p_restaurant_id := v_rest, p_customer_name := 'Nora', p_customer_phone := '0912000001',
    p_delivery_address := 'Tripoli', p_delivery_zone_id := v_zone,
    p_items := jsonb_build_array(jsonb_build_object('product_id', v_prod, 'variant_id', v_var, 'qty', 1))
  )->>'order_id')::uuid;

  v_r1 := public.record_customer_deposit_accounting(v_rest, v_ord, 50.000, '1110', NULL, 'deposit', 'adv2-dep-key');
  v_r2 := public.record_customer_deposit_accounting(v_rest, v_ord, 50.000, '1110', NULL, 'deposit', 'adv2-dep-key');
  IF COALESCE((v_r2->>'idempotent_replay')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'V7.1-ADV-2 FAIL: deposit replay did not short-circuit: %', v_r2;
  END IF;
  SELECT deposit_paid INTO v_dep FROM public.orders WHERE id = v_ord;
  IF v_dep <> 50.000 THEN
    RAISE EXCEPTION 'V7.1-ADV-2 FAIL: deposit_paid corrupted on replay: %', v_dep;
  END IF;

  -- Also verify refund idempotent replay (refunds full deposit -> 0.000)
  v_rf1 := public.refund_customer_deposit_accounting(v_rest, v_ord, '1110', NULL, 'refund', 'adv2-ref-key');
  v_rf2 := public.refund_customer_deposit_accounting(v_rest, v_ord, '1110', NULL, 'refund', 'adv2-ref-key');
  IF COALESCE((v_rf2->>'idempotent_replay')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'V7.1-ADV-2 FAIL: refund replay did not short-circuit: %', v_rf2;
  END IF;
  SELECT deposit_paid INTO v_dep FROM public.orders WHERE id = v_ord;
  IF v_dep <> 0.000 THEN
    RAISE EXCEPTION 'V7.1-ADV-2 FAIL: deposit_paid after refund replay expected 0.000, got %', v_dep;
  END IF;

  PERFORM public.post_order_sale_accounting(v_ord);
  v_tb := public.get_trial_balance(v_rest, NULL, (CURRENT_TIMESTAMP AT TIME ZONE 'Africa/Tripoli')::date);
  v_diff := (v_tb->>'total_closing_debit')::numeric(15,3) - (v_tb->>'total_closing_credit')::numeric(15,3);
  IF NOT COALESCE((v_tb->>'is_balanced')::boolean, false) OR v_diff <> 0.000 THEN
    RAISE EXCEPTION 'V7.1-ADV-2 FAIL: Trial Balance unbalanced: %', v_tb;
  END IF;
  RAISE NOTICE 'PASS: V7.1-ADV-2 (P0-2) deposit & refund idempotent replay verified (deposit_after_refund=0.000, TB diff=%)', v_diff;
END $$;
ROLLBACK;

-- [V7.1-ADV-3] (P1-2): record_failed_delivery_accounting (unposted store fee, posted cash reversal, customer_deposit bearer)
BEGIN;
DO $$
DECLARE
  v_uid   UUID := gen_random_uuid();
  v_rest  UUID;
  v_zone  UUID;
  v_prod  UUID;
  v_var   UUID;
  v_o1    UUID;
  v_o2    UUID;
  v_res1  JSONB;
  v_res2  JSONB;
  v_tb    JSONB;
  v_diff  NUMERIC(15,3);
BEGIN
  INSERT INTO auth.users(id, email) VALUES (v_uid, 'adv3@orbit.ly');
  INSERT INTO public.restaurants(name, slug, owner_id, is_active) VALUES ('ADV3 Store', 'adv3-store', v_uid, true) RETURNING id INTO v_rest;
  INSERT INTO public.restaurant_staff(restaurant_id, user_id, display_name, email, role, is_active) VALUES (v_rest, v_uid, 'Owner', 'adv3@orbit.ly', 'owner', true);
  PERFORM set_config('request.jwt.claim.sub', v_uid::text, true);
  PERFORM public.seed_default_coa(v_rest);

  INSERT INTO public.delivery_zones(restaurant_id, name, fee, is_active) VALUES (v_rest, 'Z3', 20.000, true) RETURNING id INTO v_zone;
  INSERT INTO public.products(restaurant_id, name, base_price, is_active) VALUES (v_rest, 'Abaya ADV3', 150.000, true) RETURNING id INTO v_prod;
  INSERT INTO public.product_variants(restaurant_id, product_id, sku, size, color, price, cost_price, moving_avg_cost, stock_qty, is_active, is_dynamic)
  VALUES (v_rest, v_prod, 'ADV3-01', 'M', 'Black', 150.000, 80.000, 80.000, 10, true, false) RETURNING id INTO v_var;

  -- (a) Unposted order failed delivery with bearer='store' must still record delivery fee expense
  v_o1 := (public.create_odoo_store_order(
    p_restaurant_id := v_rest, p_customer_name := 'Hana', p_customer_phone := '0913000001',
    p_delivery_address := 'Tripoli', p_delivery_zone_id := v_zone,
    p_items := jsonb_build_array(jsonb_build_object('product_id', v_prod, 'variant_id', v_var, 'qty', 1))
  )->>'order_id')::uuid;

  v_res1 := public.record_failed_delivery_accounting(v_rest, v_o1, 'store', NULL, 'no answer', 'adv3-fail-1');
  IF COALESCE((v_res1->>'ok')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'V7.1-ADV-3 FAIL: unposted store-bearer failed delivery failed: %', v_res1;
  END IF;

  -- (b) Unposted order with deposit failed delivery with bearer='customer_deposit'
  v_o2 := (public.create_odoo_store_order(
    p_restaurant_id := v_rest, p_customer_name := 'Mona', p_customer_phone := '0913000002',
    p_delivery_address := 'Tripoli', p_delivery_zone_id := v_zone,
    p_items := jsonb_build_array(jsonb_build_object('product_id', v_prod, 'variant_id', v_var, 'qty', 1))
  )->>'order_id')::uuid;
  PERFORM public.record_customer_deposit_accounting(v_rest, v_o2, 20.000, '1110', NULL, 'dep2', 'adv3-dep-2');
  v_res2 := public.record_failed_delivery_accounting(v_rest, v_o2, 'customer_deposit', NULL, 'refused', 'adv3-fail-2');
  IF COALESCE((v_res2->>'ok')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'V7.1-ADV-3 FAIL: customer_deposit failed delivery failed: %', v_res2;
  END IF;

  v_tb := public.get_trial_balance(v_rest, NULL, (CURRENT_TIMESTAMP AT TIME ZONE 'Africa/Tripoli')::date);
  v_diff := (v_tb->>'total_closing_debit')::numeric(15,3) - (v_tb->>'total_closing_credit')::numeric(15,3);
  IF NOT COALESCE((v_tb->>'is_balanced')::boolean, false) OR v_diff <> 0.000 THEN
    RAISE EXCEPTION 'V7.1-ADV-3 FAIL: Trial Balance unbalanced: %', v_tb;
  END IF;
  RAISE NOTICE 'PASS: V7.1-ADV-3 (P1-2) failed delivery (store & customer_deposit) verified (TB diff=%)', v_diff;
END $$;
ROLLBACK;

-- [V7.1-ADV-4] (P1-3): is_dynamic variant skipped in post_order_sale_accounting COGS
BEGIN;
DO $$
DECLARE
  v_uid   UUID := gen_random_uuid();
  v_rest  UUID;
  v_zone  UUID;
  v_prod  UUID;
  v_var   UUID;
  v_ord   UUID;
  v_sale  JSONB;
BEGIN
  INSERT INTO auth.users(id, email) VALUES (v_uid, 'adv4@orbit.ly');
  INSERT INTO public.restaurants(name, slug, owner_id, is_active) VALUES ('ADV4 Store', 'adv4-store', v_uid, true) RETURNING id INTO v_rest;
  INSERT INTO public.restaurant_staff(restaurant_id, user_id, display_name, email, role, is_active) VALUES (v_rest, v_uid, 'Owner', 'adv4@orbit.ly', 'owner', true);
  PERFORM set_config('request.jwt.claim.sub', v_uid::text, true);
  PERFORM public.seed_default_coa(v_rest);

  INSERT INTO public.delivery_zones(restaurant_id, name, fee, is_active) VALUES (v_rest, 'Z4', 10.000, true) RETURNING id INTO v_zone;
  INSERT INTO public.products(restaurant_id, name, base_price, is_active) VALUES (v_rest, 'Custom Gown', 350.000, true) RETURNING id INTO v_prod;
  INSERT INTO public.product_variants(restaurant_id, product_id, sku, size, color, price, cost_price, moving_avg_cost, stock_qty, is_active, is_dynamic)
  VALUES (v_rest, v_prod, 'ADV4-DYN', 'Custom', 'Gold', 350.000, 120.000, 120.000, 0, true, true) RETURNING id INTO v_var;

  v_ord := (public.create_odoo_store_order(
    p_restaurant_id := v_rest, p_customer_name := 'Laila', p_customer_phone := '0914000001',
    p_delivery_address := 'Tripoli', p_delivery_zone_id := v_zone,
    p_items := jsonb_build_array(jsonb_build_object('product_id', v_prod, 'variant_id', v_var, 'qty', 1))
  )->>'order_id')::uuid;

  v_sale := public.post_order_sale_accounting(v_ord);
  IF COALESCE((v_sale->>'cogs_total')::numeric(15,3), -1) <> 0.000 THEN
    RAISE EXCEPTION 'V7.1-ADV-4 FAIL: dynamic variant incurred COGS=% (expected 0.000)', v_sale->>'cogs_total';
  END IF;
  RAISE NOTICE 'PASS: V7.1-ADV-4 (P1-3) is_dynamic variant skipped in COGS (cogs_total=0.000)';
END $$;
ROLLBACK;

-- [V7.1-ADV-5] (P1-1): _extract_trusted_client_ip ignores spoofed cf-connecting-ip and rate-limits on 11th call
BEGIN;
DO $$
DECLARE
  v_uid   UUID := gen_random_uuid();
  v_rest  UUID;
  v_zone  UUID;
  v_prod  UUID;
  v_var   UUID;
  i       INT;
  v_hit   BOOLEAN := false;
BEGIN
  IF has_function_privilege('public', 'public._extract_trusted_client_ip()', 'EXECUTE')
     OR has_function_privilege('anon', 'public._extract_trusted_client_ip()', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public._extract_trusted_client_ip()', 'EXECUTE') THEN
    RAISE EXCEPTION 'V7.1-ADV-5 FAIL: _extract_trusted_client_ip() must be internal only';
  END IF;

  INSERT INTO auth.users(id, email) VALUES (v_uid, 'adv5@orbit.ly');
  INSERT INTO public.restaurants(name, slug, owner_id, is_active) VALUES ('ADV5 Store', 'adv5-store', v_uid, true) RETURNING id INTO v_rest;
  INSERT INTO public.delivery_zones(restaurant_id, name, fee, is_active) VALUES (v_rest, 'Z5', 10.000, true) RETURNING id INTO v_zone;
  INSERT INTO public.products(restaurant_id, name, base_price, is_active) VALUES (v_rest, 'Scarf ADV5', 50.000, true) RETURNING id INTO v_prod;
  INSERT INTO public.product_variants(restaurant_id, product_id, sku, size, color, price, cost_price, stock_qty, is_active, is_dynamic)
  VALUES (v_rest, v_prod, 'ADV5-01', 'OS', 'White', 50.000, 20.000, 50, true, false) RETURNING id INTO v_var;

  PERFORM set_config('request.jwt.claim.sub', '', true);
  EXECUTE 'SET LOCAL ROLE anon';
  FOR i IN 1..11 LOOP
    -- Rotate spoofed cf-connecting-ip & phone on every request, keep real x-real-ip fixed
    PERFORM set_config('request.headers', jsonb_build_object(
      'cf-connecting-ip', '198.51.100.' || i,
      'x-real-ip', '203.0.113.99'
    )::text, true);
    BEGIN
      PERFORM public.create_odoo_store_order(
        p_restaurant_id := v_rest, p_customer_name := 'Bot ' || i, p_customer_phone := '09150000' || lpad(i::text, 2, '0'),
        p_delivery_address := 'Tripoli', p_delivery_zone_id := v_zone,
        p_items := jsonb_build_array(jsonb_build_object('product_id', v_prod, 'variant_id', v_var, 'qty', 1))
      );
    EXCEPTION WHEN OTHERS THEN
      IF SQLERRM LIKE '%RATE_LIMIT_EXCEEDED%' AND i = 11 THEN
        v_hit := true;
      ELSE
        RAISE;
      END IF;
    END;
  END LOOP;
  EXECUTE 'RESET ROLE';

  IF NOT v_hit THEN
    RAISE EXCEPTION 'V7.1-ADV-5 FAIL: rotating cf-connecting-ip bypassed 10/min IP rate limit!';
  END IF;
  RAISE NOTICE 'PASS: V7.1-ADV-5 (P1-1) rotating cf-connecting-ip blocked on 11th call via trusted x-real-ip';
END $$;
ROLLBACK;

-- [V7.1-ADV-6] (P1-5): Cashier RLS lockdown on delivery_assignments, restaurant_daily_counters, cashier_shifts
BEGIN;
DO $$
DECLARE
  v_owner   UUID := gen_random_uuid();
  v_cashier UUID := gen_random_uuid();
  v_rest    UUID;
  v_shift   UUID;
  v_blocked INT := 0;
  v_del_cnt INT;
BEGIN
  INSERT INTO auth.users(id, email) VALUES (v_owner, 'adv6o@orbit.ly'), (v_cashier, 'adv6c@orbit.ly');
  INSERT INTO public.restaurants(name, slug, owner_id, is_active) VALUES ('ADV6 Store', 'adv6-store', v_owner, true) RETURNING id INTO v_rest;
  INSERT INTO public.restaurant_staff(restaurant_id, user_id, display_name, email, role, is_active)
  VALUES (v_rest, v_owner, 'Owner', 'adv6o@orbit.ly', 'owner', true),
         (v_rest, v_cashier, 'Cashier', 'adv6c@orbit.ly', 'cashier', true);
  INSERT INTO public.cashier_shifts(restaurant_id, cashier_name, opened_by, opening_float)
  VALUES (v_rest, 'Cashier', v_cashier, 100.00) RETURNING id INTO v_shift;

  PERFORM set_config('request.jwt.claim.sub', v_cashier::text, true);
  EXECUTE 'SET LOCAL ROLE authenticated';

  BEGIN
    INSERT INTO public.restaurant_daily_counters(restaurant_id, service_date, last_number)
    VALUES (v_rest, current_date, 99);
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := v_blocked + 1;
  END;

  BEGIN
    INSERT INTO public.delivery_assignments(restaurant_id, order_id, courier_id, status)
    VALUES (v_rest, gen_random_uuid(), gen_random_uuid(), 'assigned');
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := v_blocked + 1;
  END;

  BEGIN
    DELETE FROM public.cashier_shifts WHERE id = v_shift;
    GET DIAGNOSTICS v_del_cnt = ROW_COUNT;
    IF v_del_cnt = 0 THEN
      v_blocked := v_blocked + 1;
    END IF;
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := v_blocked + 1;
  END;

  EXECUTE 'RESET ROLE';
  IF v_blocked <> 3 THEN
    RAISE EXCEPTION 'V7.1-ADV-6 FAIL: expected 3 cashier RLS blocks, got %', v_blocked;
  END IF;
  RAISE NOTICE 'PASS: V7.1-ADV-6 (P1-5) cashier RLS blocked writes on daily_counters, delivery_assignments & shifts DELETE (3/3)';
END $$;
ROLLBACK;

-- [V7.1-ADV-7] (P2-2): PUBLIC revoked on track_order_public & deterministic mixed-variant lock order
BEGIN;
DO $$
DECLARE
  v_uid      UUID := gen_random_uuid();
  v_rest     UUID;
  v_zone     UUID;
  v_prod     UUID;
  v_var_low  UUID := '11111111-2222-4111-8111-111111111111'::uuid;
  v_var_high UUID := 'ffffffff-eeee-4fff-8fff-ffffffffffff'::uuid;
  v_ord_id   UUID;
  v_ord_vars UUID[];
  v_sorted   UUID[];
BEGIN
  IF has_function_privilege('public', 'public.track_order_public(uuid,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'V7.1-ADV-7 FAIL: PUBLIC still has EXECUTE on track_order_public(uuid,text)';
  END IF;
  IF NOT has_function_privilege('anon', 'public.track_order_public(uuid,text)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.track_order_public(uuid,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'V7.1-ADV-7 FAIL: anon/authenticated missing EXECUTE on track_order_public(uuid,text)';
  END IF;

  INSERT INTO auth.users(id, email) VALUES (v_uid, 'adv7@orbit.ly');
  INSERT INTO public.restaurants(name, slug, owner_id, is_active) VALUES ('ADV7 Store', 'adv7-store', v_uid, true) RETURNING id INTO v_rest;
  INSERT INTO public.delivery_zones(restaurant_id, name, fee, is_active) VALUES (v_rest, 'Z7', 10.000, true) RETURNING id INTO v_zone;
  INSERT INTO public.products(restaurant_id, name, base_price, is_active) VALUES (v_rest, 'Abaya ADV7', 200.000, true) RETURNING id INTO v_prod;
  INSERT INTO public.product_variants(id, restaurant_id, product_id, sku, size, color, price, cost_price, stock_qty, is_active, is_dynamic)
  VALUES (v_var_low, v_rest, v_prod, 'ADV7-L', 'S', 'Black', 200.000, 100.000, 5, true, false),
         (v_var_high, v_rest, v_prod, 'ADV7-H', 'L', 'Black', 210.000, 105.000, 5, true, false);

  v_ord_id := (public.create_odoo_store_order(
    p_restaurant_id := v_rest, p_customer_name := 'Reem', p_customer_phone := '0917000001',
    p_delivery_address := 'Tripoli', p_delivery_zone_id := v_zone,
    p_items := jsonb_build_array(
      jsonb_build_object('product_id', v_prod, 'variant_id', v_var_high, 'qty', 1),
      jsonb_build_object('product_id', v_prod, 'variant_id', v_var_low,  'qty', 1)
    )
  )->>'order_id')::uuid;

  SELECT array_agg((elem->>'variant_id')::uuid ORDER BY ord) INTO v_ord_vars
  FROM public.orders o, LATERAL jsonb_array_elements(o.items_json) WITH ORDINALITY AS t(elem, ord)
  WHERE o.id = v_ord_id;
  SELECT array_agg(x ORDER BY x ASC) INTO v_sorted FROM unnest(v_ord_vars) AS x;
  IF v_ord_vars <> v_sorted THEN
    RAISE EXCEPTION 'V7.1-ADV-7 FAIL: variants not locked/processed in deterministic ASC order';
  END IF;

  RAISE NOTICE 'PASS: V7.1-ADV-7 (P2-2) track_order_public PUBLIC=false & deterministic variant lock order verified';
END $$;
ROLLBACK;
SQL
