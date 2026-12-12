#!/usr/bin/env bash
set -euo pipefail
export PGTZ=Africa/Tripoli

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

PG_BIN="${PG_BIN:-/usr/lib/postgresql/15/bin}"
PGDATA="/tmp/pgdata_orbit_v80_p5_$$"

cleanup() {
  if [ -d "$PGDATA" ]; then
    "$PG_BIN/pg_ctl" -D "$PGDATA" -m immediate stop >/dev/null 2>&1 || true
    rm -rf "$PGDATA"
  fi
}
trap cleanup EXIT

"$PG_BIN/initdb" -D "$PGDATA" -U postgres --auth=trust --encoding=UTF8 --locale=C.UTF-8 >/dev/null
"$PG_BIN/pg_ctl" -D "$PGDATA" -l "/tmp/pg_orbit_v80_p5_$$.log" -o "-k /tmp -c listen_addresses=''" start >/dev/null

PSQL="$PG_BIN/psql -h /tmp -U postgres -v ON_ERROR_STOP=1"
$PSQL -c "CREATE DATABASE orbit_v80_p5;" >/dev/null

$PSQL -d orbit_v80_p5 <<'SQL' >/dev/null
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

$PSQL -d orbit_v80_p5 -f supabase/core.sql >/dev/null
$PSQL -d orbit_v80_p5 -f supabase/store.sql >/dev/null
for f in supabase/migrations/[0-9]*.sql; do
  $PSQL -d orbit_v80_p5 -f "$f" >/dev/null
done
# Verify 044 100% idempotency by re-running it
$PSQL -d orbit_v80_p5 -f supabase/migrations/044_v80_p5_exact_reconciliation_000.sql >/dev/null

echo "[v8.0.0 P5] Schema + 001..044 loaded & 044 idempotency verified."

$PSQL -d orbit_v80_p5 <<'SQL'
DO $$
DECLARE
  v_owner       UUID := '11111111-1111-1111-1111-111111111111';
  v_cashier     UUID := '33333333-3333-3333-3333-333333333333';
  v_rest        UUID := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
  v_assets_grp  UUID;
  v_gl_1124_id  UUID;
  v_tr_main     UUID;
  v_tr_drawer   UUID;
  v_tr_bank     UUID;
  v_tr_custom   UUID;
  v_pm_yusr     UUID;
  v_cat         UUID;
  v_prod        UUID;
  v_var         UUID;
  v_sup         UUID;
  v_courier     UUID;
  v_pi_id       UUID;
  v_shift1      UUID;
  v_ord_split   UUID;
  v_oi_split    UUID;
  v_ord_dep     UUID;
  v_ord_cod1    UUID;
  v_ord_cod2    UUID;
  v_ord_cod3    UUID;
  v_exp_accr    UUID;
  v_asset2      UUID;
  v_res         JSONB;
  v_audit       JSONB;
  v_rec         JSONB;
  v_hist        JSONB;
  v_pl          JSONB;
  v_unidx_cnt   INT;
  v_blocked     BOOLEAN;
BEGIN
  -- --------------------------------------------------------------------------
  -- 1. Zero unindexed FKs & Strict RBAC check
  -- --------------------------------------------------------------------------
  SELECT COUNT(*) INTO v_unidx_cnt
  FROM pg_constraint c
  JOIN pg_class tbl ON tbl.oid = c.conrelid
  JOIN pg_namespace ns ON ns.oid = tbl.relnamespace
  WHERE c.contype = 'f'
    AND ns.nspname = 'public'
    AND NOT EXISTS (
      SELECT 1 FROM pg_index i
      WHERE i.indrelid = c.conrelid
        AND i.indisvalid
        AND (i.indkey::int2[])[0:(array_length(c.conkey,1)-1)] = c.conkey::int2[]
    );
  IF v_unidx_cnt <> 0 THEN
    RAISE EXCEPTION 'FAIL: Found % unindexed FK(s) in public schema!', v_unidx_cnt;
  END IF;

  IF has_function_privilege('anon', 'public.get_income_statement(uuid,date,date)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.get_reconciliation_report(uuid,date)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.run_exact_reconciliation_audit(uuid,date)', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL RBAC: anon has EXECUTE on P5 reconciliation/report RPCs';
  END IF;

  -- --------------------------------------------------------------------------
  -- 2. Bootstrap Store, COA, Dynamic Treasuries, Payment Methods & Catalog
  -- --------------------------------------------------------------------------
  INSERT INTO auth.users (id, email) VALUES
    (v_owner, 'owner@orbit-p5.ly'),
    (v_cashier, 'cashier@orbit-p5.ly');

  INSERT INTO public.restaurants (id, name, slug, owner_id, currency_code)
  VALUES (v_rest, 'Orbit Boutique P5 Compound', 'orbit-p5', v_owner, 'LYD');

  INSERT INTO public.restaurant_staff (restaurant_id, user_id, role, email) VALUES
    (v_rest, v_owner, 'owner', 'owner@orbit-p5.ly'),
    (v_rest, v_cashier, 'cashier', 'cashier@orbit-p5.ly');

  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);
  PERFORM public.seed_default_coa(v_rest);
  PERFORM public.seed_default_treasuries_and_payment_methods(v_rest);

  -- Cashier must be blocked from run_exact_reconciliation_audit
  PERFORM set_config('request.jwt.claim.sub', v_cashier::text, true);
  v_blocked := false;
  BEGIN
    PERFORM public.run_exact_reconciliation_audit(v_rest, DATE '2026-05-31');
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%FORBIDDEN%' THEN v_blocked := true; END IF;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'FAIL RBAC: cashier was not blocked from run_exact_reconciliation_audit';
  END IF;
  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);

  SELECT id INTO v_assets_grp FROM public.chart_of_accounts WHERE restaurant_id = v_rest AND code = '1100';
  INSERT INTO public.chart_of_accounts (
    restaurant_id, code, name_ar, name_en, account_type, normal_balance, parent_id, is_group, is_system
  ) VALUES (
    v_rest, '1124', 'مصرف الصحاري', 'Sahara Bank', 'asset', 'debit', v_assets_grp, false, false
  ) RETURNING id INTO v_gl_1124_id;

  v_res := public.upsert_treasury(v_rest, 'SAHARA_BANK', 'مصرف الصحاري', 'Sahara Bank', 'bank', v_gl_1124_id, false, true, NULL);
  v_tr_custom := (v_res->>'treasury_id')::UUID;

  SELECT id INTO v_tr_main   FROM public.treasuries WHERE restaurant_id = v_rest AND code = 'MAIN_CASH';
  SELECT id INTO v_tr_drawer FROM public.treasuries WHERE restaurant_id = v_rest AND code = 'POS_DRAWER';
  SELECT id INTO v_tr_bank   FROM public.treasuries WHERE restaurant_id = v_rest AND code = 'MAIN_BANK';

  v_res := public.upsert_payment_method(
    v_rest, 'yusrpay', 'يسر باي', 'YusrPay', 'card', v_tr_bank,
    true, NULL, 2.0, 1.000, 10.000, true, true, false, false, false, true, 50, true, NULL
  );
  v_pm_yusr := (v_res->>'payment_method_id')::UUID;

  INSERT INTO public.categories (restaurant_id, name, sort_order) VALUES (v_rest, 'عباءات فاخرة', 1) RETURNING id INTO v_cat;
  INSERT INTO public.products (restaurant_id, category_id, name, base_price) VALUES (v_rest, v_cat, 'عباءة حرير ملكي', 150.000) RETURNING id INTO v_prod;
  INSERT INTO public.product_variants (restaurant_id, product_id, sku, size, color, price, stock_qty)
  VALUES (v_rest, v_prod, 'ABY-P5-01', 'M', 'أسود', 150.000, 0) RETURNING id INTO v_var;

  INSERT INTO public.suppliers (restaurant_id, code, name, phone) VALUES (v_rest, 'SUP-P5-01', 'مورد الحرير الإماراتي', '0919998877') RETURNING id INTO v_sup;
  INSERT INTO public.couriers (restaurant_id, full_name, phone, pin_hash) VALUES (v_rest, 'شركة التوصيل السريع', '0928887766', 'hash') RETURNING id INTO v_courier;

  -- --------------------------------------------------------------------------
  -- 3. P4 Comprehensive Opening Voucher (2026-04-01)
  --    1110=5000, 1124=10000, 1200=1000 (20 @ 50), 1510=6000, 1590=1000, 2130=500 -> 3100=20500
  -- --------------------------------------------------------------------------
  PERFORM public.post_opening_balances(
    v_rest, DATE '2026-04-01', 5000.000, 0,
    jsonb_build_array(jsonb_build_object('variant_id', v_var, 'qty', 20, 'unit_cost', 50.0000)),
    'قيد افتتاحي مركب P5', 'P5-OPEN-01',
    jsonb_build_array(jsonb_build_object('treasury_id', v_tr_custom, 'amount', 10000.000)),
    jsonb_build_array(jsonb_build_object('system_key', 'ACCRUED_EXPENSES', 'debit', 0, 'credit', 500.000, 'memo', 'إيجار مستحق افتتاحي')),
    jsonb_build_array(jsonb_build_object(
      'name_ar', 'تجهيزات وديكور البوتيك',
      'category', 'furniture',
      'acquisition_cost', 6000.000,
      'accumulated_depreciation', 1000.000,
      'salvage_value', 0,
      'useful_life_months', 60,
      'acquisition_date', '2025-06-01'
    ))
  );

  -- Float transfer 1110 -> 1111 = 100.000 (2026-04-02)
  PERFORM public.post_treasury_transfer(
    v_rest, v_tr_main, v_tr_drawer, 100.000, DATE '2026-04-02',
    'internal_transfer', 'الكاشير', 'P5-FLT-1', 'عهدة الدرج', 'P5-FLT-1'
  );

  -- --------------------------------------------------------------------------
  -- 4. P2 Purchases, Supplier Advance (1150), Trade & Cash Discounts, IAS 2.11 Landed Cost
  -- --------------------------------------------------------------------------
  -- Advance 600.000 to supplier from 1124 (2026-04-02)
  PERFORM public.record_supplier_advance(
    v_rest, v_sup, DATE '2026-04-02', 'bank', 600.000, NULL, v_tr_custom, 'REF-ADV-1', 'دفعة مقدمة', 'P5-SADV-1'
  );

  -- Purchase 10 pcs @ 80.000 = 800.000, trade discount 100.000 => net 700.000
  -- Auto-applies 200.000 from advance? Wait: FIFO applies up to min(600, 700)=600? Let's pass p_auto_apply_advances=false and apply 200 manually so 400 remains open in 1150!
  v_res := public.post_purchase_invoice(
    v_rest, v_sup, DATE '2026-04-03', 'credit',
    jsonb_build_array(jsonb_build_object('variant_id', v_var, 'qty', 10, 'unit_cost', 80.0000)),
    0, 100.000, 0, 'INV-P5-01', DATE '2026-05-03', 'فاتورة مشتريات', 'P5-PI-1', 'LYD', 1,
    NULL, NULL, NULL, 0
  );
  v_pi_id := (v_res->>'purchase_invoice_id')::UUID;
  -- Stock now: 20@50 + 10@70 = 30 pcs @ 56.6667 => 1700.000 total

  -- Apply 200.000 of the 600.000 supplier advance -> 1150 = 400.000, 2110 = 500.000 (2026-04-04)
  PERFORM public.apply_supplier_advance(
    v_rest,
    (SELECT id FROM public.supplier_advances WHERE restaurant_id = v_rest LIMIT 1),
    v_pi_id, 200.000, DATE '2026-04-04', 'تخصيص جزء من السلفة', 'P5-SAPP-1'
  );

  -- Post-invoice Landed Cost 300.000 (100% still in stock -> DR 1200 +300 -> 30 pcs = 2000.000, avg = 66.6667? Wait: let's keep exact 3dp: 300/30 = +10/unit => let's do 300.000 on 10 pcs -> 1700+300=2000 => 2000/30=66.6667! Wait: 30 * 66.6667 = 2000.001! Let's check exact 3dp: buy 10 pcs @ 70 => 1700, landed cost 100 => 1800 / 30 = 60.0000 EXACT!)
  PERFORM public.post_purchase_landed_cost(
    v_rest, v_pi_id, DATE '2026-04-04', 100.000, 'bank', 'freight', 'value',
    NULL, NULL, v_tr_custom, 'LC-REF-1', 'شحن جوي IAS 2.11', 'P5-LC-1'
  );
  -- Inventory now: 30 pcs @ 60.0000 = 1800.000 EXACT!

  -- Supplier Payment on 2026-04-10: pay 250.000 from 1124 + 50.000 early cash discount (CR 4300) => AP 2110: 500 -> 200.000
  PERFORM public.record_supplier_payment(
    v_rest, v_sup, DATE '2026-04-10', 'bank', 250.000, v_pi_id, 'SPAY-1', 'سداد جزئي مع خصم تعجيل', 'P5-SPAY-1',
    50.000, NULL, v_tr_custom, NULL
  );

  -- --------------------------------------------------------------------------
  -- 5. P3 POS Split + Deposit (2120) + 3 Delivery Modes + AR (1140) + Cashier Shift
  -- --------------------------------------------------------------------------
  PERFORM set_config('request.jwt.claim.sub', v_cashier::text, true);
  v_res := public.open_cashier_shift(v_rest, 'سارة', 100.000, v_tr_drawer, 'وردية P5', 'P5-SHF-1');
  v_shift1 := (v_res->>'shift_id')::UUID;

  -- Split POS Order (4 pcs @ 150 = 600.000): 200 Cash (1111) + 200 YusrPay (1129=196, 5250=4) + 200 AR (1140) on 2026-04-05
  v_res := public.create_odoo_store_order(
    v_rest, 'هدى الليبية', '0911112233', '', 'طرابلس', NULL, NULL, 0, 0, 'Split POS',
    jsonb_build_array(jsonb_build_object('variant_id', v_var, 'qty', 4)), NULL, NULL, 'P5-ORD-SPLIT', NULL, NULL, NULL, NULL, NULL, NULL
  );
  v_ord_split := (v_res->>'order_id')::UUID;
  SELECT id INTO v_oi_split FROM public.order_items WHERE order_id = v_ord_split LIMIT 1;

  PERFORM public.post_order_sale_accounting(
    v_ord_split, DATE '2026-04-05', NULL,
    jsonb_build_array(
      jsonb_build_object('payment_method', 'cash', 'treasury_id', v_tr_drawer, 'amount', 200.000),
      jsonb_build_object('payment_method_id', v_pm_yusr, 'amount', 200.000),
      jsonb_build_object('payment_method', 'credit', 'amount', 200.000)
    ),
    'store_revenue', NULL, v_shift1, DATE '2026-05-05'
  );

  -- Close Cashier Shift with 5.000 shortage (expected 300, counted 295, leave float 50 -> sweep 245 to 1110) on 2026-04-05
  PERFORM public.close_cashier_shift(v_shift1, 295.000, 50.000, v_tr_main, DATE '2026-04-05', 'المدير', 'إغلاق وردية P5', 'P5-SHF-CLOSE-1');

  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);

  -- Open Deposit Order (unposted -> stays in 2120 = 75.000) on 2026-04-05
  v_res := public.create_odoo_store_order(
    v_rest, 'نور العربون', '0912223344', '', 'طرابلس', NULL, NULL, 0, 0, 'Deposit order',
    jsonb_build_array(jsonb_build_object('variant_id', v_var, 'qty', 1)), NULL, NULL, 'P5-ORD-DEP', NULL, NULL, NULL, NULL, NULL, NULL
  );
  v_ord_dep := (v_res->>'order_id')::UUID;
  PERFORM public.record_customer_deposit_accounting(v_rest, v_ord_dep, 75.000, '1110', DATE '2026-04-05', 'عربون فستان', 'P5-DEP-1');

  -- COD Order #1 (store_revenue 15.000, total 165.000) on 2026-04-05
  v_res := public.create_odoo_store_order(
    v_rest, 'أمل COD1', '0913334455', '', 'طرابلس', NULL, NULL, 15.000, 0, 'COD1',
    jsonb_build_array(jsonb_build_object('variant_id', v_var, 'qty', 1)), NULL, NULL, 'P5-ORD-COD1', NULL, NULL, NULL, NULL, NULL, NULL
  );
  v_ord_cod1 := (v_res->>'order_id')::UUID;
  UPDATE public.orders SET courier_id = v_courier, payment_method = 'cod' WHERE id = v_ord_cod1;
  PERFORM public.post_order_sale_accounting(v_ord_cod1, DATE '2026-04-05', 'cod', NULL, 'store_revenue', NULL, NULL, NULL);

  -- COD Order #2 (third_party_courier 20.000, total 170.000 -> CR 2140 = 20) on 2026-04-05
  v_res := public.create_odoo_store_order(
    v_rest, 'ليلى COD2', '0914445566', '', 'تاجوراء', NULL, NULL, 20.000, 0, 'COD2',
    jsonb_build_array(jsonb_build_object('variant_id', v_var, 'qty', 1)), NULL, NULL, 'P5-ORD-COD2', NULL, NULL, NULL, NULL, NULL, NULL
  );
  v_ord_cod2 := (v_res->>'order_id')::UUID;
  UPDATE public.orders SET courier_id = v_courier, payment_method = 'cod' WHERE id = v_ord_cod2;
  PERFORM public.post_order_sale_accounting(v_ord_cod2, DATE '2026-04-05', 'cod', NULL, 'third_party_courier', NULL, NULL, NULL);

  -- COD Order #3 (third_party_courier 25.000, total 175.000 -> remains UNSETTLED to verify non-zero 1130 & 2140!) on 2026-04-12
  v_res := public.create_odoo_store_order(
    v_rest, 'ريم COD3', '0915556677', '', 'جنزور', NULL, NULL, 25.000, 0, 'COD3',
    jsonb_build_array(jsonb_build_object('variant_id', v_var, 'qty', 1)), NULL, NULL, 'P5-ORD-COD3', NULL, NULL, NULL, NULL, NULL, NULL
  );
  v_ord_cod3 := (v_res->>'order_id')::UUID;
  UPDATE public.orders SET courier_id = v_courier, payment_method = 'cod' WHERE id = v_ord_cod3;
  PERFORM public.post_order_sale_accounting(v_ord_cod3, DATE '2026-04-12', 'cod', NULL, 'third_party_courier', NULL, NULL, NULL);

  -- Settle COD Order #1 & #2 on 2026-04-12 with courier payable netting (335 - 20 = 315 to 1124)
  PERFORM public.settle_courier_cod_accounting(
    v_rest, v_courier, ARRAY[v_ord_cod1, v_ord_cod2], 'bank', DATE '2026-04-12',
    'تسوية مندوب P5', 'P5-CSET-1', NULL, v_tr_custom, true
  );

  -- Partial Customer AR Payment 50.000 on 2026-04-12 (AR 200 -> 150)
  PERFORM public.record_customer_ar_payment(
    v_rest, v_ord_split, 50.000, 'bank', DATE '2026-04-12', NULL, v_tr_custom, NULL, 'AR-1', 'دفعة ذمة', 'P5-AR-PAY-1'
  );

  -- --------------------------------------------------------------------------
  -- 6. P4 Returns (Restockable + Damaged -> Wallet 2125), NRV, OpEx/Accrued, PPE, Equity
  -- --------------------------------------------------------------------------
  -- Restockable return 1 pc -> Wallet (2125 +150) on 2026-04-13
  PERFORM public.post_return_or_exchange_accounting(
    v_oi_split, 'return', 1, true, NULL, 'wallet', 'مرتجع سليم', DATE '2026-04-13', 'P5-RET-1', 'restockable', NULL, NULL
  );
  -- Damaged return 1 pc -> Wallet (2125 +150 => 300, DR 5110 = 60) on 2026-04-13
  PERFORM public.post_return_or_exchange_accounting(
    v_oi_split, 'return', 1, false, NULL, 'wallet', 'مرتجع تالف', DATE '2026-04-13', 'P5-RET-2', 'damaged', NULL, NULL
  );
  -- Redeem 80.000 from Wallet against AR order (AR 150 -> 70, Wallet 300 -> 220) on 2026-04-14
  PERFORM public.redeem_or_refund_customer_wallet(
    v_rest, '0911112233', 'order_redemption', 80.000, v_ord_split,
    'cash', NULL, NULL, DATE '2026-04-14', 'استخدام محفظة', 'P5-WLT-1'
  );

  -- NRV Write-Down (IAS 2.9): 24 pcs in stock @ 60.000 -> write down to 50.000 => 24 * 10 = 240.000 (1200: 1440 -> 1200) on 2026-04-15
  PERFORM public.post_inventory_nrv_writedown(
    v_rest, v_var, 50.0000, DATE '2026-04-15', 'تقييم نهاية موسم IAS 2.9', 'P5-NRV-1'
  );

  -- Dynamic Paid OpEx 120.000 from 1124 + Accrued OpEx 400.000 + partial settle 150.000 (2130 = 500 + 400 - 150 = 750)
  PERFORM public.record_operating_expense_accounting(
    v_rest, 'إعلان سوشيال', 120.000, 'bank', DATE '2026-04-15', 'OPEX_MARKETING',
    'حملة ربيع', 'P5-OPEX-1', NULL, v_tr_custom, false, NULL, NULL, 'وكالة ميديا'
  );
  v_res := public.record_operating_expense_accounting(
    v_rest, 'إيجار أبريل', 400.000, 'accrued', DATE '2026-04-15', 'OPEX_GENERAL',
    'إيجار مستحق', 'P5-OPEX-2', NULL, NULL, true, NULL, DATE '2026-05-01', 'المؤجر'
  );
  v_exp_accr := (v_res->>'expense_id')::UUID;
  PERFORM public.settle_accrued_expense(
    v_rest, v_exp_accr, 150.000, 'bank', NULL, v_tr_custom, DATE '2026-04-20', 'سداد جزء من الإيجار', 'P5-OPEX-SET-1'
  );

  -- PPE IAS 16: Register 3600 equipment (36m, salvage 0 => 100/mo), depreciate 2 months, dispose at 4000 (Gain 4310 = 600)
  v_res := public.register_fixed_asset(
    v_rest, 'مكيف مركزي', 'equipment', 3600.000, 0, 36,
    DATE '2026-04-15', 'bank', NULL, v_tr_custom, NULL, NULL, 'AC Unit', 'شراء مكيف', 'P5-PPE-REG-1'
  );
  v_asset2 := (v_res->>'fixed_asset_id')::UUID;

  PERFORM public.post_monthly_depreciation(v_rest, 2026, 4, DATE '2026-04-30', v_asset2, 'P5-DEPR-1');
  PERFORM public.post_monthly_depreciation(v_rest, 2026, 5, DATE '2026-05-31', v_asset2, 'P5-DEPR-2');

  PERFORM public.dispose_fixed_asset(
    v_rest, v_asset2, DATE '2026-05-31', 4000.000, 'bank', NULL, v_tr_custom, 'بيع بربح', 'P5-PPE-DISP-1'
  );

  -- Owner Equity & Drawings
  PERFORM public.post_owner_equity_transaction(v_rest, 'capital', 2000.000, '1124', DATE '2026-04-20', 'زيادة رأس مال', 'P5-EQ-1', v_tr_custom, NULL);
  PERFORM public.post_owner_equity_transaction(v_rest, 'drawing',     500.000, '1110', DATE '2026-04-20', 'مسحوبات مالك',  'P5-EQ-2', v_tr_main, NULL);
  PERFORM public.post_owner_equity_transaction(v_rest, 'current_in',  300.000, '1124', DATE '2026-04-20', 'جاري مالك دائن', 'P5-EQ-3', v_tr_custom, NULL);

  -- Clearing settlement 1129 -> 1120 = 196.000 on 2026-04-22
  PERFORM public.settle_clearing_account(
    v_rest,
    (SELECT id FROM public.chart_of_accounts WHERE restaurant_id = v_rest AND code = '1129'),
    v_tr_bank, 196.000, DATE '2026-04-22', 'CLR-1', 'تسوية مقاصة يسر باي', 'P5-CLR-1'
  );

  -- --------------------------------------------------------------------------
  -- 7. P5 MASTER EXACT 0.000 AUDIT (run_exact_reconciliation_audit as of 2026-05-31)
  -- --------------------------------------------------------------------------
  v_audit := public.run_exact_reconciliation_audit(v_rest, DATE '2026-05-31');
  v_rec   := v_audit->'reconciliation';

  IF COALESCE((v_audit->>'passed')::BOOLEAN, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL P5 MASTER AUDIT: %', jsonb_pretty(v_audit);
  END IF;

  IF (v_rec->'summary'->>'checks_passed')::INT <> 12
     OR (v_rec->'summary'->>'checks_total')::INT <> 12
     OR COALESCE((v_rec->>'all_reconciled')::BOOLEAN, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL P5: Not all 12 checks reconciled: %', v_rec->'summary';
  END IF;

  IF (v_audit->>'pl_vs_bs_net_income_variance')::NUMERIC <> 0
     OR (v_audit->>'unbalanced_journal_entries_count')::INT <> 0
     OR (v_audit->>'negative_stock_variants_count')::INT <> 0 THEN
    RAISE EXCEPTION 'FAIL P5: P&L vs BS or integrity mismatch: %', v_audit;
  END IF;

  -- Verify non-zero subledgers were genuinely exercised & matched to 0.000
  IF (v_rec->'inventory'->>'gl_balance')::NUMERIC <> 1200.000
     OR (v_rec->'cod'->>'gl_balance')::NUMERIC <> 175.000
     OR (v_rec->'customers_ar'->>'gl_balance')::NUMERIC <> 70.000
     OR (v_rec->'suppliers_ap'->>'gl_balance')::NUMERIC <> 200.000
     OR (v_rec->'supplier_advances'->>'gl_balance')::NUMERIC <> 400.000
     OR (v_rec->'customer_deposits'->>'gl_balance')::NUMERIC <> 75.000
     OR (v_rec->'customer_wallets'->>'gl_balance')::NUMERIC <> 220.000
     OR (v_rec->'accrued_expenses'->>'gl_balance')::NUMERIC <> 750.000
     OR (v_rec->'courier_payable'->>'gl_balance')::NUMERIC <> 25.000
     OR (v_rec->'fixed_assets_ppe'->>'cost_gl')::NUMERIC <> 6000.000
     OR (v_rec->'fixed_assets_ppe'->>'accum_depr_gl')::NUMERIC <> 1000.000 THEN
    RAISE EXCEPTION 'FAIL P5: Unexpected non-zero subledger balances: %', jsonb_pretty(v_rec);
  END IF;

  -- Verify get_income_statement includes 4300 (50) + 4310 (600) = 650 other_revenue
  v_pl := public.get_income_statement(v_rest, DATE '2026-04-01', DATE '2026-05-31');
  IF (v_pl->>'other_revenue')::NUMERIC <> 650.000
     OR (v_pl->>'purchase_cash_discount')::NUMERIC <> 50.000
     OR (v_pl->>'gain_on_disposal')::NUMERIC <> 600.000
     OR (v_pl->>'gateway_fees')::NUMERIC <> 4.000
     OR (v_pl->>'cash_short_over')::NUMERIC <> 5.000
     OR (v_pl->>'depreciation_expense')::NUMERIC <> 200.000 THEN
    RAISE EXCEPTION 'FAIL P5 P&L breakdown mismatch: %', jsonb_pretty(v_pl);
  END IF;

  -- --------------------------------------------------------------------------
  -- 8. Point-in-Time Historical Reconciliation (as of 2026-04-06, BEFORE later settlements/payments/disposals)
  -- --------------------------------------------------------------------------
  v_hist := public.get_reconciliation_report(v_rest, DATE '2026-04-06');
  IF NOT (v_hist->'trial_balance'->>'is_reconciled')::BOOLEAN
     OR NOT (v_hist->'balance_sheet'->>'is_reconciled')::BOOLEAN
     OR NOT (v_hist->'cod'->>'is_reconciled')::BOOLEAN
     OR NOT (v_hist->'customers_ar'->>'is_reconciled')::BOOLEAN
     OR NOT (v_hist->'suppliers_ap'->>'is_reconciled')::BOOLEAN
     OR NOT (v_hist->'supplier_advances'->>'is_reconciled')::BOOLEAN
     OR NOT (v_hist->'customer_deposits'->>'is_reconciled')::BOOLEAN
     OR NOT (v_hist->'customer_wallets'->>'is_reconciled')::BOOLEAN
     OR NOT (v_hist->'accrued_expenses'->>'is_reconciled')::BOOLEAN
     OR NOT (v_hist->'courier_payable'->>'is_reconciled')::BOOLEAN
     OR NOT (v_hist->'fixed_assets_ppe'->>'is_reconciled')::BOOLEAN THEN
    RAISE EXCEPTION 'FAIL P5 HISTORICAL (2026-04-06): %', jsonb_pretty(v_hist);
  END IF;

  -- Verify historical values as of 2026-04-06: COD=335, AR=200, AP=500, Adv=400, Dep=75, Wallet=0, Accr=500, CPay=20
  IF (v_hist->'cod'->>'unsettled_orders_total')::NUMERIC <> 335.000
     OR (v_hist->'customers_ar'->>'subledger_total')::NUMERIC <> 200.000
     OR (v_hist->'suppliers_ap'->>'open_invoices_total')::NUMERIC <> 500.000
     OR (v_hist->'courier_payable'->>'subledger_total')::NUMERIC <> 20.000 THEN
    RAISE EXCEPTION 'FAIL P5 HISTORICAL VALUES (2026-04-06): %', jsonb_pretty(v_hist);
  END IF;

  RAISE NOTICE '✅ [v8.0.0 P5] PASS — 12/12 Exact 0.000 Subledger-to-GL Reconciliation + P&L/BS Parity + Historical Point-in-Time Audit Verified!';
END $$;
SQL

echo "✅ [v8.0.0 P5] PASS — 12/12 Exact 0.000 Subledger-to-GL Reconciliation + P&L/BS Parity + Historical Point-in-Time Audit Verified!"
