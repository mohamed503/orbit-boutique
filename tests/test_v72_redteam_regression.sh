#!/usr/bin/env bash
set -euo pipefail
export PGTZ=Africa/Tripoli

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

TARGET_PHASE="${1:-all}"
PG_BIN="${PG_BIN:-/usr/lib/postgresql/15/bin}"
PGDATA="/tmp/pgdata_orbit_v72_$$"

cleanup() {
  if [ -d "$PGDATA" ]; then
    "$PG_BIN/pg_ctl" -D "$PGDATA" -m immediate stop >/dev/null 2>&1 || true
    rm -rf "$PGDATA"
  fi
}
trap cleanup EXIT

"$PG_BIN/initdb" -D "$PGDATA" -U postgres --auth=trust --encoding=UTF8 --locale=C.UTF-8 >/dev/null
"$PG_BIN/pg_ctl" -D "$PGDATA" -l "/tmp/pg_orbit_v72_$$.log" -o "-k /tmp -c listen_addresses=''" start >/dev/null

PSQL="$PG_BIN/psql -h /tmp -U postgres -v ON_ERROR_STOP=1 -t -A"
$PSQL -c "CREATE DATABASE orbit_v72;" >/dev/null

$PSQL -d orbit_v72 <<'SQL' >/dev/null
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
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON SEQUENCES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon, authenticated, service_role;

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
  supabase/migrations/026_v71_accounting_security_hotfix.sql; do
  $PSQL -d orbit_v72 -f "$f" >/dev/null 2>&1
done

if [ -f "supabase/migrations/027_v72_redteam_hardening.sql" ]; then
  $PSQL -d orbit_v72 -f "supabase/migrations/027_v72_redteam_hardening.sql" >/dev/null
  $PSQL -d orbit_v72 -f "supabase/migrations/027_v72_redteam_hardening.sql" >/dev/null
fi

# Seed baseline fixtures
$PSQL -d orbit_v72 <<'SQL' >/dev/null
INSERT INTO auth.users (id, email) VALUES
  ('11111111-1111-1111-1111-111111111111', 'owner@orbit.ly'),
  ('22222222-2222-2222-2222-222222222222', 'mgr@orbit.ly'),
  ('33333333-3333-3333-3333-333333333333', 'cashier@orbit.ly');

INSERT INTO public.restaurants (id, owner_id, slug, name, is_active, currency_code, timezone) VALUES
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '11111111-1111-1111-1111-111111111111', 'boutique-a', 'Boutique A', true, 'LYD', 'Africa/Tripoli');

INSERT INTO public.restaurant_staff (restaurant_id, user_id, role, display_name, email, is_active) VALUES
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '22222222-2222-2222-2222-222222222222', 'manager', 'Manager A', 'mgr@orbit.ly', true),
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '33333333-3333-3333-3333-333333333333', 'cashier', 'Cashier A', 'cashier@orbit.ly', true);

SELECT set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', false);
SELECT public.seed_default_coa('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa');
SELECT public.seed_libyan_bank_accounts('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa');

INSERT INTO public.products (id, restaurant_id, name, slug, base_price, is_active) VALUES
  ('a1000000-0000-0000-0000-000000000001', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'Abaya Classic', 'abaya-classic', 100.000, true);

INSERT INTO public.product_variants (id, restaurant_id, product_id, sku, size, color, price, cost_price, moving_avg_cost, stock_qty, is_active, is_dynamic) VALUES
  ('b1000000-0000-0000-0000-000000000001', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'a1000000-0000-0000-0000-000000000001', 'ABY-BLK-M', 'M', 'Black', 100.000, 0, 0, 0, true, false);

INSERT INTO public.delivery_zones (id, restaurant_id, name, fee, is_active) VALUES
  ('c1000000-0000-0000-0000-000000000001', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'Tripoli Center', 10.000, true);

SELECT public.create_courier('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'Ali Courier', '0911111111', '1234', 'car');
SELECT public.post_opening_balances(
  'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '2026-12-01'::date, 1000.000, 500.000,
  jsonb_build_array(jsonb_build_object('variant_id', 'b1000000-0000-0000-0000-000000000001', 'qty', 10, 'unit_cost', 60.000)),
  'Opening', 'OPEN-V72'
);
SQL

PASS=0
FAIL=0

run_check() {
  local id="$1"
  local desc="$2"
  local out="$3"
  if [[ "$out" == "PASS" ]]; then
    echo "  [PASS] $id: $desc"
    PASS=$((PASS + 1))
  else
    echo "  [FAIL] $id: $desc -> $out"
    FAIL=$((FAIL + 1))
  fi
}

echo "=== Running v7.2 Red-Team Regression Suite (target=$TARGET_PHASE) ==="

# AUD-01: manager & cashier can read own restaurant_staff row
OUT=$($PSQL -d orbit_v72 <<'SQL'
BEGIN;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '22222222-2222-2222-2222-222222222222', true);
WITH m AS (SELECT COUNT(*) c FROM public.restaurant_staff WHERE user_id='22222222-2222-2222-2222-222222222222' AND is_active=true)
SELECT CASE WHEN c = 1 THEN 'PASS' ELSE 'FAIL:manager_rows=' || c END FROM m;
ROLLBACK;
SQL
)
run_check "AUD-01" "Manager/Cashier self-read RLS on restaurant_staff" "$(echo "$OUT" | grep -E "^(PASS|FAIL)" | tail -n 1)"

# AUD-02: post_return_or_exchange_accounting blocked on delivery_failed order
OUT=$($PSQL -d orbit_v72 <<'SQL'
BEGIN;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true);
DO $$
DECLARE v_ord JSONB; v_oid UUID; v_oi UUID; v_res TEXT := 'FAIL:allowed';
BEGIN
  v_ord := public.create_odoo_store_order('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa','Huda','0923333333','0923333333','Tripoli',NULL,NULL,10.000,0,'',
    jsonb_build_array(jsonb_build_object('product_id','a1000000-0000-0000-0000-000000000001','variant_id','b1000000-0000-0000-0000-000000000001','qty',2)),
    'c1000000-0000-0000-0000-000000000001', NULL);
  v_oid := (v_ord->>'order_id')::uuid;
  SELECT id INTO v_oi FROM public.order_items WHERE order_id = v_oid LIMIT 1;
  PERFORM public.post_order_sale_accounting(v_oid, '2026-12-08'::date, 'cod');
  PERFORM public.record_failed_delivery_accounting('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', v_oid, 'none', '2026-12-08'::date, 'refused', 'FD-AUD02');
  BEGIN
    PERFORM public.post_return_or_exchange_accounting(v_oi, 'return', 2, true, NULL, 'cash', 'double', '2026-12-08'::date, 'RET-AUD02');
  EXCEPTION WHEN OTHERS THEN
    v_res := 'PASS';
  END;
  PERFORM set_config('audit.res', v_res, true);
END $$;
SELECT current_setting('audit.res');
ROLLBACK;
SQL
)
run_check "AUD-02" "Block return/exchange on delivery_failed order" "$(echo "$OUT" | grep -E "^(PASS|FAIL)" | tail -n 1)"

# AUD-03: refund_customer_deposit_accounting succeeds for remaining GL 2120 after failed delivery
OUT=$($PSQL -d orbit_v72 <<'SQL'
BEGIN;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true);
DO $$
DECLARE v_ord JSONB; v_oid UUID; v_res TEXT := 'PASS'; v_gl2120 NUMERIC;
BEGIN
  v_ord := public.create_odoo_store_order('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa','Salma','0922222222','0922222222','Tripoli',NULL,NULL,10.000,0,'',
    jsonb_build_array(jsonb_build_object('product_id','a1000000-0000-0000-0000-000000000001','variant_id','b1000000-0000-0000-0000-000000000001','qty',1)),
    'c1000000-0000-0000-0000-000000000001', NULL);
  v_oid := (v_ord->>'order_id')::uuid;
  PERFORM public.record_customer_deposit_accounting('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', v_oid, 30.000, '1110', '2026-12-08'::date, 'dep', 'DEP-AUD03');
  PERFORM public.post_order_sale_accounting(v_oid, '2026-12-08'::date, 'cod');
  PERFORM public.record_failed_delivery_accounting('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', v_oid, 'customer_deposit', '2026-12-08'::date, 'refused', 'FD-AUD03');
  BEGIN
    PERFORM public.refund_customer_deposit_accounting('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', v_oid, '1110', '2026-12-08'::date, 'refund 20', 'REF-AUD03');
    SELECT ROUND(COALESCE(SUM(jl.credit - jl.debit), 0), 3) INTO v_gl2120
    FROM public.journal_lines jl JOIN public.chart_of_accounts a ON a.id = jl.account_id
    WHERE a.restaurant_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' AND a.system_key = 'CUSTOMER_DEPOSITS';
    IF v_gl2120 <> 0 THEN v_res := 'FAIL:gl2120=' || v_gl2120; END IF;
  EXCEPTION WHEN OTHERS THEN
    v_res := 'FAIL:' || SQLERRM;
  END;
  PERFORM set_config('audit.res', v_res, true);
END $$;
SELECT current_setting('audit.res');
ROLLBACK;
SQL
)
run_check "AUD-03" "Refund remaining GL 2120 deposit after failed delivery" "$(echo "$OUT" | grep -E "^(PASS|FAIL)" | tail -n 1)"

# AUD-04: settle_courier_cod_accounting rejects cash-posted order
OUT=$($PSQL -d orbit_v72 <<'SQL'
BEGIN;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true);
DO $$
DECLARE v_ord JSONB; v_oid UUID; v_cid UUID; v_res TEXT := 'FAIL:allowed';
BEGIN
  SELECT id INTO v_cid FROM public.couriers WHERE restaurant_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' LIMIT 1;
  v_ord := public.create_odoo_store_order('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa','Mona','0924444444','0924444444','Tripoli',NULL,NULL,10.000,0,'',
    jsonb_build_array(jsonb_build_object('product_id','a1000000-0000-0000-0000-000000000001','variant_id','b1000000-0000-0000-0000-000000000001','qty',1)),
    'c1000000-0000-0000-0000-000000000001', NULL);
  v_oid := (v_ord->>'order_id')::uuid;
  PERFORM public.assign_courier(v_oid, v_cid);
  PERFORM public.post_order_sale_accounting(v_oid, '2026-12-08'::date, 'cash');
  BEGIN
    PERFORM public.settle_courier_cod_accounting('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', v_cid, ARRAY[v_oid], 'cash', '2026-12-08'::date, 'bad', 'COD-AUD04');
  EXCEPTION WHEN OTHERS THEN
    v_res := 'PASS';
  END;
  PERFORM set_config('audit.res', v_res, true);
END $$;
SELECT current_setting('audit.res');
ROLLBACK;
SQL
)
run_check "AUD-04" "Block COD settlement on cash-posted order" "$(echo "$OUT" | grep -E "^(PASS|FAIL)" | tail -n 1)"

# AUD-05: Cashier cannot read order_items.unit_cost_snapshot, stock_movements, or inventory_adjustments
OUT=$($PSQL -d orbit_v72 <<'SQL'
BEGIN;
SELECT CASE
  WHEN has_column_privilege('authenticated', 'public.order_items', 'unit_cost_snapshot', 'SELECT') THEN 'FAIL:order_items.unit_cost_snapshot'
  WHEN EXISTS (SELECT 1 FROM pg_policies WHERE schemaname='public' AND tablename='stock_movements' AND qual LIKE '%cashier%') THEN 'FAIL:stock_movements_cashier_rls'
  WHEN EXISTS (SELECT 1 FROM pg_policies WHERE schemaname='public' AND tablename='inventory_adjustments' AND qual LIKE '%cashier%') THEN 'FAIL:inv_adj_cashier_rls'
  ELSE 'PASS'
END;
ROLLBACK;
SQL
)
run_check "AUD-05" "Revoke cashier cost leaks (order_items/stock_movements/inv_adj)" "$(echo "$OUT" | grep -E "^(PASS|FAIL)" | tail -n 1)"

# AUD-06: Direct UPDATE on product_variants.stock_qty & direct INSERT on operating_expenses blocked
OUT=$($PSQL -d orbit_v72 <<'SQL'
BEGIN;
SELECT CASE
  WHEN has_column_privilege('authenticated', 'public.product_variants', 'stock_qty', 'UPDATE') THEN 'FAIL:product_variants.stock_qty_upd'
  WHEN has_column_privilege('authenticated', 'public.product_variants', 'moving_avg_cost', 'UPDATE') THEN 'FAIL:product_variants.avg_cost_upd'
  WHEN EXISTS (SELECT 1 FROM pg_policies WHERE schemaname='public' AND tablename='operating_expenses' AND cmd='ALL') THEN 'FAIL:opex_all_policy'
  ELSE 'PASS'
END;
ROLLBACK;
SQL
)
run_check "AUD-06" "Block direct stock_qty/cost UPDATE and direct opex INSERT" "$(echo "$OUT" | grep -E "^(PASS|FAIL)" | tail -n 1)"

# AUD-07 & AUD-08: Node.js client tests
OUT_NODE=$(node - << 'JS'
const store = { local: {}, session: {} };
const mkStorage = (b) => ({ getItem: (k) => (k in b ? b[k] : null), setItem: (k, v) => { b[k] = String(v); }, removeItem: (k) => { delete b[k]; } });
global.localStorage = mkStorage(store.local);
global.sessionStorage = mkStorage(store.session);
global.ORBIT_SUPABASE_CONFIG = { url: 'https://demo.supabase.co', anonKey: 'anon-key-123', restaurantId: 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' };

let refreshCount = 0;
let wsFrames = [];
global.fetch = async (url) => {
  if (url.includes('grant_type=refresh_token')) {
    refreshCount++;
    const n = refreshCount;
    await new Promise((r) => setTimeout(r, n === 1 ? 10 : 25));
    if (n === 1) return { ok: true, status: 200, text: async () => JSON.stringify({ access_token: 'jwt-2', refresh_token: 'rt-2', expires_in: 3600 }) };
    return { ok: false, status: 400, text: async () => JSON.stringify({ error: 'invalid_grant' }) };
  }
  return { ok: true, status: 200, text: async () => '[]' };
};
class MockWS {
  constructor() { this.readyState = 1; this.l = {}; setTimeout(() => (this.l.open || []).forEach((f) => f()), 5); }
  addEventListener(e, f) { (this.l[e] = this.l[e] || []).push(f); }
  send(d) { wsFrames.push(JSON.parse(d)); }
  close() { this.readyState = 3; }
}
global.WebSocket = MockWS;
const client = require('./js/supabase-client.js');

(async () => {
  store.session['orbit_women_sb_session_v1'] = JSON.stringify({ access_token: 'exp-1', refresh_token: 'rt-1', expires_at: Date.now() - 5000 });
  const r = await Promise.allSettled([
    client.select('products', { limit: 1 }, { auth: 'staff' }),
    client.select('orders', { limit: 1 }, { auth: 'staff' }),
    client.select('couriers', { limit: 1 }, { auth: 'staff' })
  ]);
  const aud07 = (refreshCount === 1 && r.every((x) => x.status === 'fulfilled') && client.getSession() !== null)
    ? 'PASS' : `FAIL:refreshCount=${refreshCount},sess=${client.getSession() ? 'ok' : 'null'}`;

  // Test AUD-08: expired + failing refresh must NOT join Realtime with anonKey
  store.session['orbit_women_sb_session_v1'] = JSON.stringify({ access_token: 'exp-1', refresh_token: 'rt-bad', expires_at: Date.now() - 5000 });
  wsFrames = [];
  const sub = client.subscribeNewOrders('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', () => {});
  await new Promise((res) => setTimeout(res, 80));
  sub.close();
  const joinedAnon = wsFrames.some((f) => f.event === 'phx_join' && f.payload && f.payload.access_token === 'anon-key-123');
  const aud08 = joinedAnon ? 'FAIL:joined_with_anonKey' : 'PASS';
  console.log(aud07 + '|' + aud08);
})();
JS
)
run_check "AUD-07" "Single-flight refreshSession lock" "${OUT_NODE%%|*}"
run_check "AUD-08" "Realtime never falls back to anonKey on auth failure" "${OUT_NODE##*|}"

# AUD-09: Z-Report daily returns attributed to return date, not retroactively to original order date
OUT=$($PSQL -d orbit_v72 <<'SQL'
BEGIN;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true);
DO $$
DECLARE v_ord JSONB; v_oid UUID; v_oi UUID; v_yest_before NUMERIC; v_yest_after NUMERIC;
BEGIN
  v_ord := public.create_odoo_store_order('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa','Nadia','0925555555','0925555555','Tripoli',NULL,NULL,10.000,0,'',
    jsonb_build_array(jsonb_build_object('product_id','a1000000-0000-0000-0000-000000000001','variant_id','b1000000-0000-0000-0000-000000000001','qty',1)),
    'c1000000-0000-0000-0000-000000000001', NULL);
  v_oid := (v_ord->>'order_id')::uuid;
  UPDATE public.orders SET created_at = '2026-12-07 12:00:00+02'::timestamptz, service_date = '2026-12-07'::date WHERE id = v_oid;
  PERFORM public.post_order_sale_accounting(v_oid, '2026-12-07'::date, 'cash');
  v_yest_before := ((public.get_daily_executive_summary('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '2026-12-07'::date))->>'today_net_sales')::numeric;

  SELECT id INTO v_oi FROM public.order_items WHERE order_id = v_oid LIMIT 1;
  PERFORM public.post_return_or_exchange_accounting(v_oi, 'return', 1, true, NULL, 'cash', 'next-day return', '2026-12-08'::date, 'RET-AUD09');

  v_yest_after := ((public.get_daily_executive_summary('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '2026-12-07'::date))->>'today_net_sales')::numeric;
  PERFORM set_config('audit.res', CASE WHEN v_yest_before = v_yest_after THEN 'PASS' ELSE 'FAIL:retroactive_change_' || v_yest_before || '->' || v_yest_after END, true);
END $$;
SELECT current_setting('audit.res');
ROLLBACK;
SQL
)
run_check "AUD-09" "Z-Report attributes returns to return date (non-retroactive)" "$(echo "$OUT" | grep -E "^(PASS|FAIL)" | tail -n 1)"

echo "=== Summary: PASS=$PASS, FAIL=$FAIL ==="
if [ "$TARGET_PHASE" = "0" ]; then
  echo "Phase 0 Baseline verified (expected failures recorded before fixes)."
  exit 0
fi
[ "$FAIL" -eq 0 ]
