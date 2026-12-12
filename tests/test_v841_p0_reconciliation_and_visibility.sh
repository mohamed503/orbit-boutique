#!/usr/bin/env bash
# ============================================================================
# Orbit Boutique v8.4.1-P0 Verification Gate
# Tests DEF-01 (0.000 LYD IAS 2 3-store 365-day reconciliation),
#       DEF-02 (anon blocked from ordering show_in_storefront=false),
#       DEF-03 (Meta Catalog, llms-txt, RLS hide show_in_storefront=false),
#       DEF-08 (0 legacy duplicate RPC overloads).
# ============================================================================
set -euo pipefail
export PGTZ=Africa/Tripoli

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

PG_BIN="${PG_BIN:-/usr/lib/postgresql/15/bin}"
PGDATA="/tmp/pgdata_v841_p0_$$"
PGPORT="5441"

cleanup() {
  if [ -d "$PGDATA" ]; then
    "$PG_BIN/pg_ctl" -D "$PGDATA" -m immediate stop >/dev/null 2>&1 || true
    rm -rf "$PGDATA"
  fi
}
trap cleanup EXIT

"$PG_BIN/initdb" -D "$PGDATA" -U postgres --auth=trust --encoding=UTF8 --locale=C.UTF-8 >/dev/null 2>&1
"$PG_BIN/pg_ctl" -D "$PGDATA" -l "/tmp/pg_v841_p0_$$.log" -o "-k /tmp -p $PGPORT -c listen_addresses=127.0.0.1" start >/dev/null

PSQL="$PG_BIN/psql -h 127.0.0.1 -p $PGPORT -U postgres -v ON_ERROR_STOP=1"
$PSQL -c "CREATE DATABASE orbit_v841_p0;" >/dev/null
$PSQL -d orbit_v841_p0 -c "ALTER DATABASE orbit_v841_p0 SET timezone TO 'Africa/Tripoli';" >/dev/null

$PSQL -d orbit_v841_p0 <<'SQL' >/dev/null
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
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT USAGE, SELECT ON SEQUENCES TO authenticated, service_role;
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

echo "[1/4] Applying core.sql -> store.sql -> 001..053 (+ idempotent re-run of 053)..."
$PSQL -d orbit_v841_p0 -f supabase/core.sql >/dev/null 2>&1
$PSQL -d orbit_v841_p0 -f supabase/store.sql >/dev/null 2>&1
for f in supabase/migrations/[0-9]*.sql; do
  $PSQL -d orbit_v841_p0 -f "$f" >/dev/null 2>&1
done
$PSQL -d orbit_v841_p0 -f supabase/migrations/053_v841_reconciliation_and_visibility_hardening.sql >/dev/null 2>&1
echo "  PASS: All migrations 001..053 applied cleanly + 053 idempotent."

echo "[2/4] Verifying DEF-08 (0 legacy duplicate RPC overloads)..."
OVERLOADS="$($PSQL -d orbit_v841_p0 -Atq -c "
SELECT count(*) FROM (
  SELECT p.proname FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND p.proname IN ('create_odoo_store_order','post_return_or_exchange_accounting','track_order_public')
  GROUP BY p.proname HAVING count(*) > 1
) t;")"
if [ "$OVERLOADS" != "0" ]; then
  echo "  FAIL: Found $OVERLOADS duplicated RPC overloads!"; exit 1
fi
echo "  PASS: 0 legacy duplicate RPC overloads."

echo "[3/4] Running 3-store 365-day IFRS/IAS 2 simulation + DEF-01/DEF-02/DEF-03 assertions..."
python3 - << PYEOF
import subprocess, json, sys

PSQL = ["$PG_BIN/psql", "-h", "127.0.0.1", "-p", "$PGPORT", "-U", "postgres", "-d", "orbit_v841_p0", "-v", "ON_ERROR_STOP=1", "-Atq"]
def run_sql(sql, expect_err=False):
    p = subprocess.run(PSQL, input=sql, text=True, capture_output=True)
    if expect_err:
        return p.returncode != 0, (p.stdout + p.stderr).strip()
    if p.returncode != 0:
        raise RuntimeError(p.stderr)
    return True, p.stdout.strip()

def run_as(role, uid, sql, expect_err=False):
    pre = f"BEGIN; SET LOCAL ROLE {role}; DO \$\$ BEGIN PERFORM set_config('request.jwt.claim.sub', '{uid or ''}', true); END \$\$;\n"
    return run_sql(pre + sql + "\nCOMMIT;", expect_err=expect_err)

STORES = [
    ("women", "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1", "11111111-1111-1111-1111-111111111101", 450.0, 180.0, 320.0, 130.0, 120.0, 12000.0),
    ("men", "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbb2", "22222222-2222-2222-2222-222222222201", 680.0, 290.0, 145.0, 55.0, 240.0, 18000.0),
    ("electronics", "cccccccc-cccc-cccc-cccc-ccccccccccc3", "33333333-3333-3333-3333-333333333301", 4850.0, 3600.0, 3900.0, 2850.0, 1450.0, 24000.0),
]

for key, rid, own, p1p, p1c, p2p, p2c, lc, ppe in STORES:
    run_sql(f"""
    INSERT INTO auth.users (id, email) VALUES ('{own}', '{key}@orbit.ly') ON CONFLICT DO NOTHING;
    INSERT INTO public.restaurants (id, slug, name, phone, address, currency_code, timezone, owner_id, is_active)
    VALUES ('{rid}', 'store-{key}', 'متجر {key}', '0910000001', 'طرابلس', 'LYD', 'Africa/Tripoli', '{own}', true);
    INSERT INTO public.restaurant_staff (restaurant_id, user_id, role, is_active) VALUES ('{rid}', '{own}', 'owner', true);
    SELECT public.seed_default_coa('{rid}');
    SELECT public.seed_default_treasuries_and_payment_methods('{rid}');
    """)

    run_as("authenticated", own, f"""
    DO \$\$
    DECLARE
      v_p1 UUID; v_p2 UUID; v_ph UUID; v_v1 UUID; v_v2 UUID; v_vh UUID;
      v_z UUID; v_c UUID; v_s UUID; v_res JSONB;
    BEGIN
      INSERT INTO public.products (restaurant_id, name, base_price, is_active, show_in_storefront)
      VALUES ('{rid}', 'صنف 1 {key}', {p1p}, true, true) RETURNING id INTO v_p1;
      INSERT INTO public.products (restaurant_id, name, base_price, is_active, show_in_storefront)
      VALUES ('{rid}', 'صنف 2 {key}', {p2p}, true, true) RETURNING id INTO v_p2;
      INSERT INTO public.products (restaurant_id, name, base_price, is_active, show_in_storefront)
      VALUES ('{rid}', 'صنف مخفي VIP {key}', 890.000, true, false) RETURNING id INTO v_ph;

      INSERT INTO public.product_variants (restaurant_id, product_id, size, sku, price, cost_price, moving_avg_cost, stock_qty, is_active)
      VALUES ('{rid}', v_p1, 'M', 'SKU-{key}-1', {p1p}, {p1c}, {p1c}, 0, true) RETURNING id INTO v_v1;
      INSERT INTO public.product_variants (restaurant_id, product_id, size, sku, price, cost_price, moving_avg_cost, stock_qty, is_active)
      VALUES ('{rid}', v_p2, 'L', 'SKU-{key}-2', {p2p}, {p2c}, {p2c}, 0, true) RETURNING id INTO v_v2;
      INSERT INTO public.product_variants (restaurant_id, product_id, size, sku, price, cost_price, moving_avg_cost, stock_qty, is_active)
      VALUES ('{rid}', v_ph, 'VIP', 'SKU-{key}-HID', 890.000, 410.000, 410.000, 0, true) RETURNING id INTO v_vh;

      INSERT INTO public.delivery_zones (restaurant_id, name, fee, is_active) VALUES ('{rid}', 'طرابلس', 15.000, true) RETURNING id INTO v_z;
      v_res := public.create_courier('{rid}', 'مندوب {key}', '0919991111', '1234', 'car');
      INSERT INTO public.suppliers (restaurant_id, code, name, phone, is_active) VALUES ('{rid}', 'SUP-{key}', 'مورد {key}', '0928881111', true) RETURNING id INTO v_s;
      PERFORM public.save_meta_capi_settings('{rid}', '123456789012345', 'EAAG_TEST', 'TEST1', true, true, 'https://store-{key}.pages.dev');
      PERFORM public.upsert_store_policies_and_seo('{rid}', 'متجر {key}', 'وصف', 'طرابلس', 'https://store-{key}.pages.dev', '0910000000', 'توصيل', 'استبدال', 'خصوصية', 'نقدا', 'ملاحظات', true, true);
    END \$\$;
    """)

    _, ids_txt = run_sql(f"""
    SELECT json_build_object(
      'v1', (SELECT id FROM public.product_variants WHERE sku='SKU-{key}-1'),
      'v2', (SELECT id FROM public.product_variants WHERE sku='SKU-{key}-2'),
      'vh', (SELECT id FROM public.product_variants WHERE sku='SKU-{key}-HID'),
      'z',  (SELECT id FROM public.delivery_zones WHERE restaurant_id='{rid}' LIMIT 1),
      'c',  (SELECT id FROM public.couriers WHERE restaurant_id='{rid}' LIMIT 1),
      's',  (SELECT id FROM public.suppliers WHERE restaurant_id='{rid}' LIMIT 1),
      'cash_tr', (SELECT id FROM public.treasuries WHERE restaurant_id='{rid}' AND treasury_type='cash_drawer' LIMIT 1),
      'bank_tr', (SELECT id FROM public.treasuries WHERE restaurant_id='{rid}' AND treasury_type='bank' LIMIT 1),
      'pm_cash', (SELECT id FROM public.payment_methods WHERE restaurant_id='{rid}' AND method_type='cash' LIMIT 1),
      'pm_bank', (SELECT id FROM public.payment_methods WHERE restaurant_id='{rid}' AND method_type='bank' LIMIT 1),
      'pm_cred', (SELECT id FROM public.payment_methods WHERE restaurant_id='{rid}' AND method_type='credit' LIMIT 1)
    )::text;
    """)
    ids = json.loads(ids_txt)

    # Full 12-month simulation with Landed Costs, 24 sales, returns, NRV, depreciation, + 1 unposted pending order!
    run_as("authenticated", own, f"""
    DO \$\$
    DECLARE
      v_res JSONB; v_pinv UUID; v_sh UUID; v_ord UUID; v_asset UUID; v_m INT; v_d DATE;
    BEGIN
      PERFORM public.post_opening_balances('{rid}', '2026-01-01', 25000.000, 75000.000,
        jsonb_build_array(
          jsonb_build_object('variant_id', '{ids["v1"]}', 'qty', 20, 'unit_cost', {p1c}),
          jsonb_build_object('variant_id', '{ids["v2"]}', 'qty', 25, 'unit_cost', {p2c}),
          jsonb_build_object('variant_id', '{ids["vh"]}', 'qty', 5, 'unit_cost', 410.000)
        ), 'افتتاحي 2026', 'op-{key}', '[]'::jsonb, '[]'::jsonb, '[]'::jsonb);

      v_res := public.register_fixed_asset('{rid}', 'أصل {key}', 'equipment', {ppe}, 0.000, 24,
        '2026-01-05', 'bank', '{ids["pm_bank"]}', '{ids["bank_tr"]}', NULL, NULL, NULL, 'PPE', 'ppe-{key}');
      v_asset := COALESCE((v_res->>'fixed_asset_id')::uuid, (v_res->>'asset_id')::uuid, (v_res->>'id')::uuid);

      v_res := public.post_purchase_invoice('{rid}', '{ids["s"]}', '2026-01-20', 'credit',
        jsonb_build_array(
          jsonb_build_object('variant_id', '{ids["v1"]}', 'qty', 30, 'unit_cost', {round(p1c*1.05, 3)}),
          jsonb_build_object('variant_id', '{ids["v2"]}', 'qty', 30, 'unit_cost', {round(p2c*1.04, 3)})
        ), 0, 0, 0, 'INV-Q1', '2026-02-20', 'شراء', 'pi-{key}', 'LYD', 1.0, NULL, NULL, NULL, 0);
      v_pinv := COALESCE((v_res->>'purchase_invoice_id')::uuid, (v_res->>'invoice_id')::uuid, (v_res->>'id')::uuid);

      PERFORM public.post_purchase_landed_cost('{rid}', v_pinv, '2026-01-22', {lc}, 'bank', 'customs', 'value',
        NULL, '{ids["pm_bank"]}', '{ids["bank_tr"]}', 'LC-1', 'شحن وجمرك', 'lc-{key}');

      FOR v_m IN 1..12 LOOP
        v_d := make_date(2026, v_m, 15);
        v_res := public.open_cashier_shift('{rid}', 'كاشير', 500.000, '{ids["cash_tr"]}', 'ش ' || v_m, 'sho-{key}-' || v_m);
        v_sh := COALESCE((v_res->>'shift_id')::uuid, (v_res->>'id')::uuid);

        v_res := public.create_odoo_store_order('{rid}', 'عميل POS', '09110000' || lpad(v_m::text,2,'0'), '09110000' || lpad(v_m::text,2,'0'),
          'محل', NULL, NULL, 0, 0, 'pos', jsonb_build_array(
            jsonb_build_object('variant_id', '{ids["v1"]}', 'qty', 1),
            jsonb_build_object('variant_id', '{ids["v2"]}', 'qty', 1)
          ), NULL, NULL, 'pos-{key}-' || v_m, NULL, NULL, NULL, NULL, NULL, NULL);
        v_ord := COALESCE((v_res->>'order_id')::uuid, (v_res->>'id')::uuid);
        PERFORM public.post_order_sale_accounting(v_ord, v_d, 'pos_direct',
          jsonb_build_array(
            jsonb_build_object('payment_method_id', '{ids["pm_cash"]}', 'treasury_id', '{ids["cash_tr"]}', 'amount', {p1p}),
            jsonb_build_object('payment_method_id', '{ids["pm_bank"]}', 'treasury_id', '{ids["bank_tr"]}', 'amount', {p2p})
          ), 'store_revenue', 0, v_sh, NULL);
        PERFORM public.close_cashier_shift(v_sh, 500.000 + {p1p}, 200.000, '{ids["bank_tr"]}', v_d, 'مدير', 'إغلاق', 'shc-{key}-' || v_m);

        v_res := public.create_odoo_store_order('{rid}', 'عميل COD', '09220000' || lpad(v_m::text,2,'0'), '09220000' || lpad(v_m::text,2,'0'),
          'طرابلس', NULL, NULL, 15.000, 0, 'cod', jsonb_build_array(jsonb_build_object('variant_id', '{ids["v1"]}', 'qty', 1)),
          '{ids["z"]}', NULL, 'cod-{key}-' || v_m, NULL, NULL, NULL, NULL, NULL, NULL);
        v_ord := COALESCE((v_res->>'order_id')::uuid, (v_res->>'id')::uuid);
        PERFORM public.assign_courier(v_ord, '{ids["c"]}');
        PERFORM public.set_order_status(v_ord, 'delivered', NULL, 'owner');
        PERFORM public.post_order_sale_accounting(v_ord, v_d, 'courier_cod', NULL, 'store_revenue', 10.000, NULL, NULL);
        PERFORM public.settle_courier_cod_accounting('{rid}', '{ids["c"]}', ARRAY[v_ord], 'cash', v_d, 'تسوية', 'cs-{key}-' || v_m, '{ids["pm_cash"]}', '{ids["cash_tr"]}', true);

        PERFORM public.post_monthly_depreciation('{rid}', 2026, v_m, make_date(2026, v_m, 28), v_asset, 'dep-{key}-' || v_m);
      END LOOP;

      -- Also leave 1 unposted pending online order to verify unposted-order GL 1200 parity!
      PERFORM public.create_odoo_store_order('{rid}', 'طلب معلق', '0917770001', '0917770001', 'طرابلس',
        NULL, NULL, 15.000, 0, 'pending', jsonb_build_array(jsonb_build_object('variant_id', '{ids["v1"]}', 'qty', 1)),
        '{ids["z"]}', NULL, 'pend-{key}-1', NULL, NULL, NULL, NULL, NULL, NULL);
    END \$\$;
    """)

    # DEF-01: Assert 12/12 reconciliation passed with EXACT 0.000 LYD inventory variance!
    _, rec_txt = run_as("authenticated", own, f"SELECT (public.run_exact_reconciliation_audit('{rid}', '2026-12-31'))::text;")
    rec = json.loads(rec_txt)
    inv_var = rec["reconciliation"]["inventory"]["variance"]
    passed = rec["passed"]
    checks_passed = rec["reconciliation"]["summary"]["checks_passed"]
    checks_total = rec["reconciliation"]["summary"]["checks_total"]
    print(f"  Store [{key}]: reconciliation passed={passed} ({checks_passed}/{checks_total}), inventory_variance={inv_var}")
    assert passed is True and checks_passed == checks_total and float(inv_var) == 0.0, f"FAIL {key}: {rec['reconciliation']['inventory']}"

    # DEF-02 & DEF-03 on women store
    if key == "women":
        run_sql("TRUNCATE public.rpc_rate_limits;")
        ok_block, msg = run_as("anon", None, f"""
          SELECT public.create_odoo_store_order('{rid}', 'مخترق', '0915551234', '0915551234', 'طرابلس',
            NULL, NULL, 15.000, 0, 'hack', jsonb_build_array(jsonb_build_object('variant_id', '{ids["vh"]}', 'qty', 1)),
            '{ids["z"]}', NULL, 'hack-hid', NULL, NULL, NULL, NULL, NULL, NULL);
        """, expect_err=True)
        assert ok_block and "PRODUCT_HIDDEN" in msg, f"DEF-02 FAIL: {msg}"

        _, meta = run_as("anon", None, f"SELECT (public.get_meta_catalog_feed_rows('{rid}', 'https://store-women.pages.dev'))::text;")
        assert "SKU-women-HID" not in meta, "DEF-03 FAIL: hidden SKU leaked in Meta Catalog Feed!"

        _, llms = run_as("anon", None, f"SELECT (public.get_llms_txt_payload('{rid}', 'https://store-women.pages.dev'))::text;")
        assert "صنف مخفي VIP" not in llms, "DEF-03 FAIL: hidden product leaked in llms-txt!"

        _, pv_cnt = run_as("anon", None, "SELECT count(*) FROM public.product_variants WHERE sku='SKU-women-HID';")
        assert pv_cnt == "0", f"DEF-03 FAIL: hidden variant visible via RLS ({pv_cnt})!"
        print("  PASS: DEF-02 (PRODUCT_HIDDEN blocked) & DEF-03 (Meta Catalog, llms-txt, RLS hide hidden items).")

print("[4/4] ALL STAGE 1 P0 GATES PASSED 100%!")
PYEOF
