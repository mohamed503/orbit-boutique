#!/usr/bin/env bash
set -euo pipefail
export PGTZ=Africa/Tripoli

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

PG_BIN="${PG_BIN:-/usr/lib/postgresql/15/bin}"
PGDATA="/tmp/pgdata_orbit_v80_p4_$$"

cleanup() {
  if [ -d "$PGDATA" ]; then
    "$PG_BIN/pg_ctl" -D "$PGDATA" -m immediate stop >/dev/null 2>&1 || true
    rm -rf "$PGDATA"
  fi
}
trap cleanup EXIT

"$PG_BIN/initdb" -D "$PGDATA" -U postgres --auth=trust --encoding=UTF8 --locale=C.UTF-8 >/dev/null
"$PG_BIN/pg_ctl" -D "$PGDATA" -l "/tmp/pg_orbit_v80_p4_$$.log" -o "-k /tmp -c listen_addresses=''" start >/dev/null

PSQL="$PG_BIN/psql -h /tmp -U postgres -v ON_ERROR_STOP=1"
$PSQL -c "CREATE DATABASE orbit_v80_p4;" >/dev/null

$PSQL -d orbit_v80_p4 <<'SQL' >/dev/null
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
  $PSQL -d orbit_v80_p4 -f "$f" >/dev/null
done

# 1. Idempotency check: re-run migration 043
$PSQL -d orbit_v80_p4 -f supabase/migrations/043_v80_p4_returns_nrv_ppe_expenses_equity.sql >/dev/null
echo "[v8.0.0 P4] Schema + 001..043 loaded & 043 idempotency verified."

$PSQL -d orbit_v80_p4 <<'SQL'
DO $$
DECLARE
  v_owner       UUID := '11111111-1111-1111-1111-111111111111';
  v_manager     UUID := '22222222-2222-2222-2222-222222222222';
  v_cashier     UUID := '33333333-3333-3333-3333-333333333333';
  v_rest        UUID := 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb';
  v_cat         UUID;
  v_prod        UUID;
  v_var         UUID;
  v_assets_grp  UUID;
  v_gl_1124_id  UUID;
  v_tr_main     UUID;
  v_tr_custom   UUID;
  v_ord_cash    UUID;
  v_oi_cash     UUID;
  v_ord_ar      UUID;
  v_res         JSONB;
  v_res2        JSONB;
  v_rec         JSONB;
  v_exp_accr_id UUID;
  v_fa_pos_id   UUID;
  v_nrv_je      UUID;
  v_wlt_je      UUID;
  v_fa_acq_je   UUID;
  v_fa_dep_je   UUID;
  v_fa_disp_je  UUID;
  v_unidx_fks   INTEGER;
  v_tb_diff     NUMERIC(15,3);
  v_inv_sub     NUMERIC(15,3);
  v_gl_1200     NUMERIC(15,3);
  v_gl_5100     NUMERIC(15,3);
  v_gl_5110     NUMERIC(15,3);
  v_gl_4110     NUMERIC(15,3);
  v_gl_2125     NUMERIC(15,3);
  v_gl_2130     NUMERIC(15,3);
  v_gl_1140     NUMERIC(15,3);
  v_sub_ar      NUMERIC(15,3);
  v_gl_ppe_cost NUMERIC(15,3);
  v_sub_ppe     NUMERIC(15,3);
  v_gl_1590     NUMERIC(15,3);
  v_sub_accum   NUMERIC(15,3);
  v_gl_5280     NUMERIC(15,3);
  v_gl_4310     NUMERIC(15,3);
  v_gl_3300     NUMERIC(15,3);
  v_gl_2210     NUMERIC(15,3);
  v_stock_qty   INTEGER;
  v_avg_cost    NUMERIC(14,4);
  v_nrv_mv_cnt  INTEGER;
  v_blocked     BOOLEAN;
BEGIN
  -- --------------------------------------------------------------------------
  -- CHECK 1: Zero unindexed FKs across public schema
  -- --------------------------------------------------------------------------
  SELECT COUNT(*) INTO v_unidx_fks
  FROM pg_constraint c
  JOIN pg_class rel ON rel.oid = c.conrelid
  JOIN pg_namespace nsp ON nsp.oid = rel.relnamespace
  WHERE nsp.nspname = 'public'
    AND c.contype = 'f'
    AND NOT EXISTS (
      SELECT 1 FROM pg_index i
      WHERE i.indrelid = c.conrelid
        AND i.indisvalid
        AND (i.indkey::int2[])[0:(array_length(c.conkey,1)-1)] = c.conkey::int2[]
    );
  IF v_unidx_fks <> 0 THEN
    RAISE EXCEPTION 'FAIL: Found % unindexed FK(s) in public schema!', v_unidx_fks;
  END IF;

  -- --------------------------------------------------------------------------
  -- CHECK 2: Privilege lockdown on all P4 RPCs & internal helpers
  -- --------------------------------------------------------------------------
  IF has_function_privilege('anon', 'public.post_return_or_exchange_accounting(uuid,text,integer,boolean,uuid,text,text,date,text,text,uuid,uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.redeem_or_refund_customer_wallet(uuid,text,text,numeric,uuid,text,uuid,uuid,date,text,text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.get_customer_wallet_reconciliation(uuid,date)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.post_inventory_nrv_writedown(uuid,uuid,numeric,date,text,text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.post_operating_expense(uuid,text,numeric,text,date,text,text,text,uuid,uuid,boolean,uuid,date,text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.record_operating_expense_accounting(uuid,text,numeric,text,date,text,text,text,uuid,uuid,boolean,uuid,date,text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.settle_accrued_expense(uuid,uuid,numeric,text,uuid,uuid,date,text,text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.register_fixed_asset(uuid,text,text,numeric,numeric,integer,date,text,uuid,uuid,uuid,uuid,text,text,text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.post_monthly_depreciation(uuid,integer,integer,date,uuid,text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.dispose_fixed_asset(uuid,uuid,date,numeric,text,uuid,uuid,text,text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.post_opening_balances(uuid,date,numeric,numeric,jsonb,text,text,jsonb,jsonb,jsonb)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.post_owner_equity_transaction(uuid,text,numeric,text,date,text,text,uuid,uuid)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public._resolve_purchase_payment_channel(uuid,text,uuid,uuid)', 'EXECUTE')
  THEN
    RAISE EXCEPTION 'FAIL: Privilege leak detected on P4 RPCs or internal helpers!';
  END IF;

  -- --------------------------------------------------------------------------
  -- SETUP: Store, Users (Owner/Manager/Cashier), COA, Dynamic Treasuries, Item
  -- --------------------------------------------------------------------------
  INSERT INTO auth.users (id, email) VALUES
    (v_owner, 'owner@p4.ly'),
    (v_manager, 'manager@p4.ly'),
    (v_cashier, 'cashier@p4.ly');

  INSERT INTO public.restaurants (id, name, slug, owner_id, currency_code)
  VALUES (v_rest, 'Orbit Boutique P4', 'orbit-p4', v_owner, 'LYD');

  INSERT INTO public.restaurant_staff (restaurant_id, user_id, role, is_active) VALUES
    (v_rest, v_manager, 'manager', true),
    (v_rest, v_cashier, 'cashier', true);

  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);
  PERFORM public.seed_default_coa(v_rest);
  PERFORM public.seed_default_treasuries_and_payment_methods(v_rest);

  -- Create custom dynamic Bank Treasury (1124 مصرف الصحاري)
  SELECT id INTO v_assets_grp FROM public.chart_of_accounts WHERE restaurant_id = v_rest AND code = '1000';
  INSERT INTO public.chart_of_accounts (
    restaurant_id, code, name_ar, name_en, account_type, normal_balance, parent_id, is_group, is_system
  ) VALUES (
    v_rest, '1124', 'مصرف الصحاري', 'Sahara Bank', 'asset', 'debit', v_assets_grp, false, false
  ) RETURNING id INTO v_gl_1124_id;

  v_res := public.upsert_treasury(v_rest, 'SAHARA_BANK', 'مصرف الصحاري', 'Sahara Bank', 'bank', v_gl_1124_id, false, true, NULL);
  v_tr_custom := (v_res->>'treasury_id')::UUID;

  SELECT id INTO v_tr_main FROM public.treasuries WHERE restaurant_id = v_rest AND code = 'MAIN_CASH';

  INSERT INTO public.categories (restaurant_id, name, sort_order) VALUES (v_rest, 'فساتين', 1) RETURNING id INTO v_cat;
  INSERT INTO public.products (restaurant_id, category_id, name, base_price) VALUES (v_rest, v_cat, 'فستان سهرة حرير', 150.000) RETURNING id INTO v_prod;
  INSERT INTO public.product_variants (restaurant_id, product_id, sku, size, color, price, stock_qty)
  VALUES (v_rest, v_prod, 'DRESS-P4-01', 'M', 'أحمر', 150.000, 0) RETURNING id INTO v_var;

  -- --------------------------------------------------------------------------
  -- SCENARIO 1: Comprehensive Opening Balance Voucher (Treasuries + Inv + PPE + Accrued)
  -- --------------------------------------------------------------------------
  v_res := public.post_opening_balances(
    v_rest,
    DATE '2026-04-01',
    5000.000, -- 1110 Main Cash
    0,
    jsonb_build_array(jsonb_build_object('variant_id', v_var, 'qty', 10, 'unit_cost', 80.0000)), -- 1200 Inv = 800.000
    'قيد افتتاحي شامل للمرحلة الرابعة',
    'P4-OPEN-01',
    jsonb_build_array(jsonb_build_object('treasury_id', v_tr_custom, 'amount', 10000.000)), -- 1124 Sahara Bank = 10000.000
    jsonb_build_array(jsonb_build_object('system_key', 'ACCRUED_EXPENSES', 'debit', 0, 'credit', 500.000, 'memo', 'إيجار مستحق افتتاحي')),
    jsonb_build_array(jsonb_build_object(
      'name_ar', 'أثاث وديكور صالة العرض',
      'category', 'furniture',
      'acquisition_cost', 6000.000,
      'accumulated_depreciation', 1000.000,
      'salvage_value', 0,
      'useful_life_months', 60,
      'acquisition_date', '2025-06-01'
    ))
  );
  IF (v_res->>'total_capital')::NUMERIC <> 20300.000 OR (v_res->>'ppe_count')::INT <> 1 THEN
    RAISE EXCEPTION 'FAIL S1: Unexpected opening voucher result: %', v_res;
  END IF;

  -- Idempotency replay
  v_res2 := public.post_opening_balances(
    v_rest, DATE '2026-04-01', 5000.000, 0,
    jsonb_build_array(jsonb_build_object('variant_id', v_var, 'qty', 10, 'unit_cost', 80.0000)),
    'قيد افتتاحي شامل للمرحلة الرابعة', 'P4-OPEN-01'
  );
  IF COALESCE((v_res2->>'idempotent_replay')::BOOLEAN, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL S1: Opening voucher idempotency replay failed';
  END IF;

  -- --------------------------------------------------------------------------
  -- SCENARIO 2: Restockable vs. Damaged Returns + Customer Wallet (2125)
  -- --------------------------------------------------------------------------
  -- Cash sale of 4 units @ 150.000 = 600.000 (COGS = 320.000, stock 10 -> 6)
  v_res := public.create_odoo_store_order(
    v_rest, 'سارة الليبية', '0911112233', '0911112233', 'طرابلس',
    NULL, NULL, 0, 0, '',
    jsonb_build_array(jsonb_build_object('product_id', v_prod, 'variant_id', v_var, 'qty', 4)),
    NULL, NULL, 'P4-ORD-CASH-1', NULL, NULL, NULL, NULL, NULL, NULL
  );
  v_ord_cash := (v_res->>'order_id')::UUID;
  SELECT id INTO v_oi_cash FROM public.order_items WHERE order_id = v_ord_cash LIMIT 1;
  PERFORM public.post_order_sale_accounting(v_ord_cash, DATE '2026-04-02', 'cash');

  -- Return #1: Restockable 1 unit -> Wallet (2125)
  v_res := public.post_return_or_exchange_accounting(
    v_oi_cash, 'return', 1, true, NULL, 'wallet', 'مرتجع سليم للمحفظة',
    DATE '2026-04-03', 'P4-RET-RESTOCK-1', 'restockable', NULL, NULL
  );
  IF (v_res->>'restocked')::BOOLEAN IS NOT TRUE OR (v_res->>'wallet_balance_after')::NUMERIC <> 150.000 THEN
    RAISE EXCEPTION 'FAIL S2.1: Restockable wallet return unexpected: %', v_res;
  END IF;

  -- Return #2: Damaged 1 unit -> Wallet (2125) [NO restock, DR 5110 / CR 5100]
  v_res := public.post_return_or_exchange_accounting(
    v_oi_cash, 'return', 1, false, NULL, 'wallet', 'مرتجع تالف للمحفظة',
    DATE '2026-04-03', 'P4-RET-DAMAGED-1', 'damaged', NULL, NULL
  );
  IF (v_res->>'restocked')::BOOLEAN IS TRUE OR (v_res->>'wallet_balance_after')::NUMERIC <> 300.000 THEN
    RAISE EXCEPTION 'FAIL S2.2: Damaged wallet return unexpected: %', v_res;
  END IF;

  -- Stock must be 7 (10 - 4 + 1 + 0)
  SELECT stock_qty INTO v_stock_qty FROM public.product_variants WHERE id = v_var;
  IF v_stock_qty <> 7 THEN
    RAISE EXCEPTION 'FAIL S2.3: Expected stock_qty=7 after 1 restockable + 1 damaged return, got %', v_stock_qty;
  END IF;

  -- Create AR order for 2 units @ 150 = 300.000 (stock 7 -> 5)
  v_res := public.create_odoo_store_order(
    v_rest, 'سارة الليبية', '0911112233', '0911112233', 'طرابلس',
    NULL, NULL, 0, 0, '',
    jsonb_build_array(jsonb_build_object('product_id', v_prod, 'variant_id', v_var, 'qty', 2)),
    NULL, NULL, 'P4-ORD-AR-1', NULL, NULL, NULL, NULL, NULL, NULL
  );
  v_ord_ar := (v_res->>'order_id')::UUID;
  PERFORM public.post_order_sale_accounting(v_ord_ar, DATE '2026-04-04', 'credit');

  -- Redeem 200.000 from customer wallet against AR order (AR 300 -> 100, Wallet 300 -> 100)
  v_res := public.redeem_or_refund_customer_wallet(
    v_rest, '0911112233', 'order_redemption', 200.000, v_ord_ar,
    'cash', NULL, NULL, DATE '2026-04-05', 'استخدام رصيد المحفظة', 'P4-WLT-REDEEM-1'
  );
  v_wlt_je := (v_res->>'journal_entry_id')::UUID;
  IF (v_res->>'balance_after')::NUMERIC <> 100.000 THEN
    RAISE EXCEPTION 'FAIL S2.4: Expected wallet balance 100.000 after redemption, got %', v_res;
  END IF;

  -- Cash refund remaining 100.000 from wallet via Main Cash (Wallet 100 -> 0)
  v_res := public.redeem_or_refund_customer_wallet(
    v_rest, '0911112233', 'cash_refund', 100.000, NULL,
    'cash', NULL, v_tr_main, DATE '2026-04-05', 'رد متبقي المحفظة نقداً', 'P4-WLT-REFUND-1'
  );
  IF (v_res->>'balance_after')::NUMERIC <> 0.000 THEN
    RAISE EXCEPTION 'FAIL S2.5: Expected wallet balance 0.000 after cash refund, got %', v_res;
  END IF;

  v_rec := public.get_customer_wallet_reconciliation(v_rest, DATE '2026-04-30');
  IF (v_rec->>'variance')::NUMERIC <> 0.000 OR (v_rec->>'gl_2125_balance')::NUMERIC <> 0.000 THEN
    RAISE EXCEPTION 'FAIL S2.6: Wallet reconciliation mismatch: %', v_rec;
  END IF;

  -- --------------------------------------------------------------------------
  -- SCENARIO 3: Inventory NRV Write-Down (IAS 2.9 — NRV_WRITEDOWN, qty_delta=0)
  -- --------------------------------------------------------------------------
  -- Reject NRV >= current cost (80.000)
  v_blocked := false;
  BEGIN
    PERFORM public.post_inventory_nrv_writedown(v_rest, v_var, 85.000, DATE '2026-04-10', 'محاولة رفع قيمة', 'P4-NRV-BAD');
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%NRV_NOT_LOWER_THAN_COST%' THEN v_blocked := true; ELSE RAISE; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL S3.1: IAS 2.9 allowed NRV write-up!'; END IF;

  -- Valid NRV write-down: 5 units * (80 -> 65) = 75.000
  v_res := public.post_inventory_nrv_writedown(v_rest, v_var, 65.000, DATE '2026-04-10', 'هبوط موسمي للفساتين', 'P4-NRV-01');
  v_nrv_je := (v_res->>'journal_entry_id')::UUID;
  IF (v_res->>'writedown_amount')::NUMERIC <> 75.000 THEN
    RAISE EXCEPTION 'FAIL S3.2: Expected NRV writedown 75.000, got %', v_res;
  END IF;

  SELECT stock_qty, moving_avg_cost INTO v_stock_qty, v_avg_cost FROM public.product_variants WHERE id = v_var;
  SELECT COUNT(*) INTO v_nrv_mv_cnt FROM public.stock_movements
  WHERE variant_id = v_var AND movement_type = 'NRV_WRITEDOWN' AND qty_delta = 0 AND total_cost = -75.000;
  IF v_stock_qty <> 5 OR v_avg_cost <> 65.0000 OR v_nrv_mv_cnt <> 1 THEN
    RAISE EXCEPTION 'FAIL S3.3: NRV stock/avg/movement mismatch (qty=%, avg=%, mv=%)', v_stock_qty, v_avg_cost, v_nrv_mv_cnt;
  END IF;

  -- --------------------------------------------------------------------------
  -- SCENARIO 4: Dynamic OpEx (record_operating_expense_accounting) & Accrued 2130
  -- --------------------------------------------------------------------------
  -- Paid OpEx via dynamic custom Sahara Bank treasury (1124)
  v_res := public.record_operating_expense_accounting(
    v_rest, 'إيجار أبريل', 1200.000, 'bank', DATE '2026-04-12',
    'OPEX_RENT', 'إيجار المحل', 'P4-OPEX-RENT-1', NULL, v_tr_custom, false, NULL, NULL, 'مالك العقار'
  );
  IF (v_res->>'payment_status') <> 'paid' OR (v_res->>'treasury_id')::UUID <> v_tr_custom THEN
    RAISE EXCEPTION 'FAIL S4.1: Dynamic OpEx failed: %', v_res;
  END IF;

  -- Accrued OpEx -> CR 2130 ACCRUED_EXPENSES
  v_res := public.record_operating_expense_accounting(
    v_rest, 'فاتورة كهرباء وإنترنت', 450.000, 'accrued', DATE '2026-04-15',
    'OPEX_UTILITIES', 'استحقاق كهرباء أبريل', 'P4-OPEX-ACCR-1', NULL, NULL, true, NULL, DATE '2026-04-30', 'شركة الكهرباء'
  );
  v_exp_accr_id := (v_res->>'expense_id')::UUID;
  IF (v_res->>'is_accrued')::BOOLEAN IS NOT TRUE OR (v_res->>'balance_due')::NUMERIC <> 450.000 THEN
    RAISE EXCEPTION 'FAIL S4.2: Accrued OpEx failed: %', v_res;
  END IF;

  -- Partial settlement 250.000 via Main Cash, then 200.000 via Sahara Bank
  v_res := public.settle_accrued_expense(v_rest, v_exp_accr_id, 250.000, 'cash', NULL, v_tr_main, DATE '2026-04-18', 'دفعة 1', 'P4-AES-1');
  IF (v_res->>'payment_status') <> 'partial' OR (v_res->>'balance_due_after')::NUMERIC <> 200.000 THEN
    RAISE EXCEPTION 'FAIL S4.3: Partial accrued settlement failed: %', v_res;
  END IF;

  v_res := public.settle_accrued_expense(v_rest, v_exp_accr_id, 200.000, 'bank', NULL, v_tr_custom, DATE '2026-04-20', 'دفعة 2', 'P4-AES-2');
  IF (v_res->>'payment_status') <> 'paid' OR (v_res->>'balance_due_after')::NUMERIC <> 0.000 THEN
    RAISE EXCEPTION 'FAIL S4.4: Final accrued settlement failed: %', v_res;
  END IF;

  -- --------------------------------------------------------------------------
  -- SCENARIO 5: Fixed Assets (IAS 16) — Acquisition, Monthly Depr & Disposal
  -- --------------------------------------------------------------------------
  v_res := public.register_fixed_asset(
    v_rest, 'جهاز نقطة بيع وطابعة باركود', 'equipment', 2400.000, 0, 24,
    DATE '2026-04-05', 'bank', NULL, v_tr_custom, NULL, NULL, 'POS Terminal', 'شراء جديد', 'P4-FA-POS-1'
  );
  v_fa_pos_id := (v_res->>'fixed_asset_id')::UUID;
  v_fa_acq_je := (v_res->>'journal_entry_id')::UUID;
  IF (v_res->>'monthly_depreciation')::NUMERIC <> 100.000 THEN
    RAISE EXCEPTION 'FAIL S5.1: Expected monthly depr 100.000, got %', v_res;
  END IF;

  -- Post monthly depreciation for 2026-04 (Furniture 100 + POS 100 = 200.000)
  v_res := public.post_monthly_depreciation(v_rest, 2026, 4, DATE '2026-04-30', NULL, 'P4-DEP-2026-04');
  IF (v_res->>'assets_depreciated')::INT <> 2 OR (v_res->>'total_depreciation')::NUMERIC <> 200.000 THEN
    RAISE EXCEPTION 'FAIL S5.2: Expected 2 assets depreciated totaling 200.000, got %', v_res;
  END IF;
  v_fa_dep_je := (v_res->'items'->0->>'journal_entry_id')::UUID;

  -- Re-run depreciation for same month -> must depreciate 0 assets (no double depr)
  v_res2 := public.post_monthly_depreciation(v_rest, 2026, 4, DATE '2026-04-30', NULL, 'P4-DEP-2026-04-RETRY');
  IF (v_res2->>'assets_depreciated')::INT <> 0 THEN
    RAISE EXCEPTION 'FAIL S5.3: Double depreciation occurred in same month: %', v_res2;
  END IF;

  -- Dispose POS Equipment (Cost 2400, Accum 100, NBV 2300) for Proceeds 2500 -> Gain 200.000
  v_res := public.dispose_fixed_asset(
    v_rest, v_fa_pos_id, DATE '2026-04-30', 2500.000, 'cash', NULL, v_tr_main, 'بيع جهاز POS', 'P4-DISP-POS-1'
  );
  v_fa_disp_je := (v_res->>'journal_entry_id')::UUID;
  IF (v_res->>'disposal_gain_loss')::NUMERIC <> 200.000 THEN
    RAISE EXCEPTION 'FAIL S5.4: Expected disposal gain 200.000, got %', v_res;
  END IF;

  -- --------------------------------------------------------------------------
  -- SCENARIO 6: Dynamic Owner Equity, Drawings & Owner Current Account (2210)
  -- --------------------------------------------------------------------------
  -- AUD-06: Non-treasury code '4100' must still be rejected
  v_blocked := false;
  BEGIN
    PERFORM public.post_owner_equity_transaction(v_rest, 'drawing', 100.000, '4100', DATE '2026-04-25', 'غير صالح', 'P4-EQ-BAD');
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%INVALID_TREASURY%' THEN v_blocked := true; ELSE RAISE; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL S6.1: AUD-06 violated in post_owner_equity_transaction!'; END IF;

  -- Owner drawing via dynamic custom treasury (1124 Sahara Bank)
  PERFORM public.post_owner_equity_transaction(v_rest, 'drawing', 300.000, '1110', DATE '2026-04-25', 'مسحوبات شخصية', 'P4-EQ-DRAW-1', v_tr_custom, NULL);
  -- Owner current account injection 1000 & repayment 400 -> net 600.000
  PERFORM public.post_owner_equity_transaction(v_rest, 'current_in', 1000.000, '1110', DATE '2026-04-26', 'تمويل جاري مالك', 'P4-EQ-CUR-IN', v_tr_main, NULL);
  PERFORM public.post_owner_equity_transaction(v_rest, 'current_out', 400.000, '1110', DATE '2026-04-27', 'سداد جاري مالك', 'P4-EQ-CUR-OUT', v_tr_custom, NULL);

  -- --------------------------------------------------------------------------
  -- CHECK 3: Subledger Immutability & Reversal Protection & RBAC
  -- --------------------------------------------------------------------------
  -- Block reverse_journal_entry on NRV, Wallet, PPE Acquisition, Depreciation, Disposal
  FOR v_fa_acq_je IN SELECT unnest(ARRAY[v_nrv_je, v_wlt_je, v_fa_acq_je, v_fa_dep_je, v_fa_disp_je]) LOOP
    v_blocked := false;
    BEGIN
      PERFORM public.reverse_journal_entry(v_fa_acq_je, DATE '2026-04-30', 'محاولة عكس قيد دفتر مساعد مباشرة');
    EXCEPTION WHEN OTHERS THEN
      IF SQLERRM LIKE '%SUBLEDGER_REVERSAL_FORBIDDEN%' THEN v_blocked := true; ELSE RAISE; END IF;
    END;
    IF NOT v_blocked THEN
      RAISE EXCEPTION 'FAIL RBAC/REV: reverse_journal_entry allowed reversing subledger JE %', v_fa_acq_je;
    END IF;
  END LOOP;

  -- Block direct DELETE on fixed_assets & inventory_nrv_writedowns & customer_wallet_transactions
  v_blocked := false;
  BEGIN DELETE FROM public.fixed_assets WHERE id = v_fa_pos_id; EXCEPTION WHEN OTHERS THEN v_blocked := true; END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL IMMUT: Allowed DELETE on fixed_assets!'; END IF;

  v_blocked := false;
  BEGIN DELETE FROM public.inventory_nrv_writedowns WHERE restaurant_id = v_rest; EXCEPTION WHEN OTHERS THEN v_blocked := true; END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL IMMUT: Allowed DELETE on inventory_nrv_writedowns!'; END IF;

  v_blocked := false;
  BEGIN DELETE FROM public.customer_wallet_transactions WHERE restaurant_id = v_rest; EXCEPTION WHEN OTHERS THEN v_blocked := true; END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL IMMUT: Allowed DELETE on customer_wallet_transactions!'; END IF;

  -- Cashier RBAC blocks on NRV / OpEx / PPE / Equity
  PERFORM set_config('request.jwt.claim.sub', v_cashier::text, true);
  v_blocked := false;
  BEGIN PERFORM public.post_inventory_nrv_writedown(v_rest, v_var, 50.000, DATE '2026-04-30', 'كاشير', 'P4-CSH-NRV'); EXCEPTION WHEN OTHERS THEN IF SQLERRM LIKE '%FORBIDDEN%' THEN v_blocked := true; END IF; END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL RBAC: Cashier allowed to run NRV writedown!'; END IF;

  v_blocked := false;
  BEGIN PERFORM public.register_fixed_asset(v_rest, 'أصل كاشير', 'equipment', 500.000, 0, 12, DATE '2026-04-30', 'cash'); EXCEPTION WHEN OTHERS THEN IF SQLERRM LIKE '%FORBIDDEN%' THEN v_blocked := true; END IF; END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL RBAC: Cashier allowed to register fixed asset!'; END IF;

  -- Manager RBAC block on Owner Equity
  PERFORM set_config('request.jwt.claim.sub', v_manager::text, true);
  v_blocked := false;
  BEGIN PERFORM public.post_owner_equity_transaction(v_rest, 'drawing', 50.000, '1110', DATE '2026-04-30', 'مدير', 'P4-MGR-EQ'); EXCEPTION WHEN OTHERS THEN IF SQLERRM LIKE '%FORBIDDEN%' THEN v_blocked := true; END IF; END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL RBAC: Manager allowed to post owner equity!'; END IF;

  -- --------------------------------------------------------------------------
  -- CHECK 4: Exact 0.000 Numerical Trial Balance & All Subledger Reconciliations
  -- --------------------------------------------------------------------------
  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);

  SELECT COALESCE(ROUND(SUM(jl.debit) - SUM(jl.credit), 3), 0) INTO v_tb_diff
  FROM public.journal_lines jl
  JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  WHERE je.restaurant_id = v_rest AND je.status = 'posted';

  SELECT COALESCE(ROUND(SUM(stock_qty * moving_avg_cost), 3), 0) INTO v_inv_sub
  FROM public.product_variants WHERE restaurant_id = v_rest AND NOT COALESCE(is_dynamic, false);

  SELECT COALESCE(ROUND(SUM(jl.debit - jl.credit), 3), 0) INTO v_gl_1200
  FROM public.journal_lines jl JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE je.restaurant_id = v_rest AND je.status = 'posted' AND a.code = '1200';

  SELECT COALESCE(ROUND(SUM(jl.debit - jl.credit), 3), 0) INTO v_gl_5100
  FROM public.journal_lines jl JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE je.restaurant_id = v_rest AND je.status = 'posted' AND a.code = '5100';

  SELECT COALESCE(ROUND(SUM(jl.debit - jl.credit), 3), 0) INTO v_gl_5110
  FROM public.journal_lines jl JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE je.restaurant_id = v_rest AND je.status = 'posted' AND a.code = '5110';

  SELECT COALESCE(ROUND(SUM(jl.debit - jl.credit), 3), 0) INTO v_gl_4110
  FROM public.journal_lines jl JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE je.restaurant_id = v_rest AND je.status = 'posted' AND a.code = '4110';

  SELECT COALESCE(ROUND(SUM(jl.credit - jl.debit), 3), 0) INTO v_gl_2125
  FROM public.journal_lines jl JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE je.restaurant_id = v_rest AND je.status = 'posted' AND a.code = '2125';

  SELECT COALESCE(ROUND(SUM(jl.credit - jl.debit), 3), 0) INTO v_gl_2130
  FROM public.journal_lines jl JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE je.restaurant_id = v_rest AND je.status = 'posted' AND a.code = '2130';

  SELECT COALESCE(ROUND(SUM(jl.debit - jl.credit), 3), 0) INTO v_gl_1140
  FROM public.journal_lines jl JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE je.restaurant_id = v_rest AND je.status = 'posted' AND a.code = '1140';

  SELECT COALESCE(ROUND(SUM(ar_balance_due), 3), 0) INTO v_sub_ar
  FROM public.orders WHERE restaurant_id = v_rest AND sales_journal_entry_id IS NOT NULL;

  SELECT COALESCE(ROUND(SUM(jl.debit - jl.credit), 3), 0) INTO v_gl_ppe_cost
  FROM public.journal_lines jl JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE je.restaurant_id = v_rest AND je.status = 'posted' AND a.code IN ('1510','1520','1530');

  SELECT COALESCE(ROUND(SUM(acquisition_cost), 3), 0), COALESCE(ROUND(SUM(accumulated_depreciation), 3), 0)
  INTO v_sub_ppe, v_sub_accum
  FROM public.fixed_assets WHERE restaurant_id = v_rest AND status <> 'disposed';

  SELECT COALESCE(ROUND(SUM(jl.credit - jl.debit), 3), 0) INTO v_gl_1590
  FROM public.journal_lines jl JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE je.restaurant_id = v_rest AND je.status = 'posted' AND a.code = '1590';

  SELECT COALESCE(ROUND(SUM(jl.debit - jl.credit), 3), 0) INTO v_gl_5280
  FROM public.journal_lines jl JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE je.restaurant_id = v_rest AND je.status = 'posted' AND a.code = '5280';

  SELECT COALESCE(ROUND(SUM(jl.credit - jl.debit), 3), 0) INTO v_gl_4310
  FROM public.journal_lines jl JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE je.restaurant_id = v_rest AND je.status = 'posted' AND a.code = '4310';

  SELECT COALESCE(ROUND(SUM(jl.debit - jl.credit), 3), 0) INTO v_gl_3300
  FROM public.journal_lines jl JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE je.restaurant_id = v_rest AND je.status = 'posted' AND a.code = '3300';

  SELECT COALESCE(ROUND(SUM(jl.credit - jl.debit), 3), 0) INTO v_gl_2210
  FROM public.journal_lines jl JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE je.restaurant_id = v_rest AND je.status = 'posted' AND a.code = '2210';

  IF v_tb_diff <> 0.000 THEN RAISE EXCEPTION 'FAIL TB: diff=%', v_tb_diff; END IF;
  IF v_inv_sub <> 325.000 OR v_gl_1200 <> 325.000 THEN RAISE EXCEPTION 'FAIL INV: sub=% gl=%', v_inv_sub, v_gl_1200; END IF;
  IF v_gl_5100 <> 320.000 THEN RAISE EXCEPTION 'FAIL COGS 5100: expected 320.000, got %', v_gl_5100; END IF;
  IF v_gl_5110 <> 155.000 THEN RAISE EXCEPTION 'FAIL 5110 (80 damaged + 75 NRV): expected 155.000, got %', v_gl_5110; END IF;
  IF v_gl_4110 <> 300.000 THEN RAISE EXCEPTION 'FAIL 4110 Returns: expected 300.000, got %', v_gl_4110; END IF;
  IF v_gl_2125 <> 0.000 THEN RAISE EXCEPTION 'FAIL 2125 Wallet: expected 0.000, got %', v_gl_2125; END IF;
  IF v_gl_2130 <> 500.000 THEN RAISE EXCEPTION 'FAIL 2130 Accrued: expected 500.000, got %', v_gl_2130; END IF;
  IF v_gl_1140 <> 100.000 OR v_sub_ar <> 100.000 THEN RAISE EXCEPTION 'FAIL AR 1140: sub=% gl=%', v_sub_ar, v_gl_1140; END IF;
  IF v_gl_ppe_cost <> 6000.000 OR v_sub_ppe <> 6000.000 THEN RAISE EXCEPTION 'FAIL PPE Cost: sub=% gl=%', v_sub_ppe, v_gl_ppe_cost; END IF;
  IF v_gl_1590 <> 1100.000 OR v_sub_accum <> 1100.000 THEN RAISE EXCEPTION 'FAIL PPE Accum 1590: sub=% gl=%', v_sub_accum, v_gl_1590; END IF;
  IF v_gl_5280 <> 200.000 THEN RAISE EXCEPTION 'FAIL Depr 5280: expected 200.000, got %', v_gl_5280; END IF;
  IF v_gl_4310 <> 200.000 THEN RAISE EXCEPTION 'FAIL Disposal Gain 4310: expected 200.000, got %', v_gl_4310; END IF;
  IF v_gl_3300 <> 300.000 THEN RAISE EXCEPTION 'FAIL Drawings 3300: expected 300.000, got %', v_gl_3300; END IF;
  IF v_gl_2210 <> 600.000 THEN RAISE EXCEPTION 'FAIL Owner Current 2210: expected 600.000, got %', v_gl_2210; END IF;

  RAISE NOTICE 'ALL v8.0.0 P4 CHECKS PASSED! TB_diff=0.000 | Inv=325.000 (diff 0.000) | 5110=155.000 (80 damaged + 75 NRV) | Wallet 2125=0.000 (var 0.000) | AR 1140=100.000 (var 0.000) | Accrued 2130=500.000 | PPE Cost=6000.000 / Accum 1590=1100.000 (var 0.000) | Depr 5280=200.000 | Gain 4310=200.000 | Drawings 3300=300.000 | Current 2210=600.000 | 0 Unindexed FKs.';
END $$;
SQL
echo "✅ [v8.0.0 P4] PASS — All Damaged Returns, Wallet 2125, NRV (IAS 2.9), Dynamic/Accrued OpEx, PPE (IAS 16), Opening Voucher & Equity proofs verified!"
