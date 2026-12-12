#!/usr/bin/env bash
set -euo pipefail
export PGTZ=Africa/Tripoli

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

PG_BIN="${PG_BIN:-/usr/lib/postgresql/15/bin}"
PGDATA="/tmp/pgdata_orbit_v80_p2_$$"

cleanup() {
  if [ -d "$PGDATA" ]; then
    "$PG_BIN/pg_ctl" -D "$PGDATA" -m immediate stop >/dev/null 2>&1 || true
    rm -rf "$PGDATA"
  fi
}
trap cleanup EXIT

"$PG_BIN/initdb" -D "$PGDATA" -U postgres --auth=trust --encoding=UTF8 --locale=C.UTF-8 >/dev/null
"$PG_BIN/pg_ctl" -D "$PGDATA" -l "/tmp/pg_orbit_v80_p2_$$.log" -o "-k /tmp -c listen_addresses=''" start >/dev/null

PSQL="$PG_BIN/psql -h /tmp -U postgres -v ON_ERROR_STOP=1"
$PSQL -c "CREATE DATABASE orbit_v80_p2;" >/dev/null

$PSQL -d orbit_v80_p2 <<'SQL' >/dev/null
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
  $PSQL -d orbit_v80_p2 -f "$f" >/dev/null
done

# Idempotency check: re-run migration 041
$PSQL -d orbit_v80_p2 -f supabase/migrations/041_v80_p2_landed_costs_and_supplier_advances.sql >/dev/null
echo "[v8.0.0 P2] Schema + 001..041 loaded & 041 idempotency verified."

$PSQL -d orbit_v80_p2 <<'SQL'
DO $$
DECLARE
  v_owner   UUID := '11111111-1111-1111-1111-111111111111';
  v_cashier UUID := '22222222-2222-2222-2222-222222222222';
  v_rest    UUID := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
  v_cat     UUID;
  v_prod    UUID;
  v_var_a   UUID;
  v_var_c   UUID;
  v_var_d   UUID;
  v_var_e   UUID;
  v_sup1    UUID;
  v_sup_sh  UUID;
  v_assets  UUID;
  v_1124_id UUID;
  v_mobi_t  JSONB;
  v_res     JSONB;
  v_rep     JSONB;
  v_inv1    UUID;
  v_inv2    UUID;
  v_inv3    UUID;
  v_ord1    UUID;
  v_ord2    UUID;
  v_adv1    UUID;
  v_lc1     UUID;
  v_lc1_je  UUID;
  v_adv1_je UUID;
  v_avg_a   NUMERIC(12,4);
  v_avg_c   NUMERIC(12,4);
  v_avg_d   NUMERIC(12,4);
  v_qty_c   INTEGER;
  v_tb_diff NUMERIC(15,3);
  v_gl_1200 NUMERIC(15,3);
  v_sub_inv NUMERIC(15,3);
  v_gl_1150 NUMERIC(15,3);
  v_sub_adv NUMERIC(15,3);
  v_gl_2110 NUMERIC(15,3);
  v_sub_ap  NUMERIC(15,3);
  v_gl_4300 NUMERIC(15,3);
  v_gl_5100 NUMERIC(15,3);
  v_gl_1124 NUMERIC(15,3);
  v_pip_cnt INTEGER;
  v_lc_mv   INTEGER;
  v_priv    BOOLEAN;
  v_blocked BOOLEAN := false;
BEGIN
  -- 0. Verify PUBLIC & anon privileges are revoked on all P2 RPCs
  FOR v_priv IN
    SELECT has_function_privilege('anon', fn, 'EXECUTE')
        OR has_function_privilege('public', fn, 'EXECUTE')
    FROM unnest(ARRAY[
      'public.post_purchase_invoice(uuid,uuid,date,text,jsonb,numeric,numeric,numeric,text,date,text,text,text,numeric,uuid,uuid,jsonb,numeric)',
      'public.record_supplier_payment(uuid,uuid,date,text,numeric,uuid,text,text,text,numeric,uuid,uuid,jsonb)',
      'public.record_supplier_advance(uuid,uuid,date,text,numeric,uuid,uuid,text,text,text)',
      'public.apply_supplier_advance(uuid,uuid,uuid,numeric,date,text,text)',
      'public.post_purchase_landed_cost(uuid,uuid,date,numeric,text,text,text,uuid,uuid,uuid,text,text,text)',
      'public._resolve_purchase_payment_channel(uuid,text,uuid,uuid)'
    ]) AS fn
  LOOP
    IF v_priv THEN
      RAISE EXCEPTION 'PRIVILEGE_LEAK: PUBLIC or anon has EXECUTE on a P2 accounting RPC!';
    END IF;
  END LOOP;

  IF has_function_privilege('authenticated', 'public._resolve_purchase_payment_channel(uuid,text,uuid,uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'PRIVILEGE_LEAK: authenticated should not execute internal _resolve_purchase_payment_channel!';
  END IF;

  -- Setup tenant, staff, COA, treasuries, dynamic MobiCash, products & suppliers
  INSERT INTO auth.users (id, email) VALUES (v_owner, 'owner@orbit.ly'), (v_cashier, 'cashier@orbit.ly');
  INSERT INTO public.restaurants (id, name, slug, business_type, owner_id, currency_code)
  VALUES (v_rest, 'Orbit Boutique P2', 'orbit-p2', 'store', v_owner, 'LYD');
  INSERT INTO public.restaurant_staff (restaurant_id, user_id, role, is_active, email)
  VALUES (v_rest, v_owner, 'owner', true, 'owner@orbit.ly'),
         (v_rest, v_cashier, 'cashier', true, 'cashier@orbit.ly');

  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);

  PERFORM public.seed_default_coa(v_rest);
  PERFORM public.seed_default_treasuries_and_payment_methods(v_rest);

  SELECT id INTO v_assets FROM public.chart_of_accounts WHERE restaurant_id = v_rest AND code = '1000';
  INSERT INTO public.chart_of_accounts (restaurant_id, code, name_ar, name_en, account_type, normal_balance, parent_id, is_group, is_system)
  VALUES (v_rest, '1124', 'محفظة موبي كاش', 'MobiCash Wallet', 'asset', 'debit', v_assets, false, false)
  RETURNING id INTO v_1124_id;

  v_mobi_t := public.upsert_treasury(v_rest, 'MOBICASH_W', 'محفظة موبي كاش', 'MobiCash', 'wallet', v_1124_id, false, true);
  PERFORM public.upsert_payment_method(
    v_rest, 'mobicash', 'موبي كاش', 'MobiCash', 'wallet', (v_mobi_t->>'treasury_id')::uuid,
    false, NULL, 0, 0, NULL, true, true, true, true, true, true, 35, true
  );

  -- Opening Liquidity: 1110 Cash = 5000, 1120 Bank = 5000, 1124 MobiCash = 5000
  PERFORM public.post_journal_entry(
    v_rest, '2026-12-01', 'opening', 'رأس مال افتتاحي للاختبار',
    jsonb_build_array(
      jsonb_build_object('account_code', '1110', 'debit', 5000.000, 'credit', 0),
      jsonb_build_object('account_code', '1120', 'debit', 5000.000, 'credit', 0),
      jsonb_build_object('account_code', '1124', 'debit', 5000.000, 'credit', 0),
      jsonb_build_object('system_key', 'OWNER_CAPITAL', 'debit', 0, 'credit', 15000.000)
    ), 'opening_balances', NULL, 'OPEN-P2-CAP'
  );

  INSERT INTO public.categories (restaurant_id, name, sort_order) VALUES (v_rest, 'عبايات', 1) RETURNING id INTO v_cat;
  INSERT INTO public.products (restaurant_id, category_id, name, base_price, is_active)
  VALUES (v_rest, v_cat, 'عباية أوربت فاخرة', 180.000, true) RETURNING id INTO v_prod;

  INSERT INTO public.product_variants (restaurant_id, product_id, sku, size, color, price, cost_price, moving_avg_cost, stock_qty, is_dynamic)
  VALUES
    (v_rest, v_prod, 'SKU-A', 'M', 'أسود', 180.000, 0, 0, 0, false) RETURNING id INTO v_var_a;
  INSERT INTO public.product_variants (restaurant_id, product_id, sku, size, color, price, cost_price, moving_avg_cost, stock_qty, is_dynamic)
  VALUES
    (v_rest, v_prod, 'SKU-C', 'L', 'كحلي', 180.000, 0, 0, 0, false) RETURNING id INTO v_var_c;
  INSERT INTO public.product_variants (restaurant_id, product_id, sku, size, color, price, cost_price, moving_avg_cost, stock_qty, is_dynamic)
  VALUES
    (v_rest, v_prod, 'SKU-D', 'XL', 'بيج', 120.000, 0, 0, 0, false) RETURNING id INTO v_var_d;
  INSERT INTO public.product_variants (restaurant_id, product_id, sku, size, color, price, cost_price, moving_avg_cost, stock_qty, is_dynamic)
  VALUES
    (v_rest, v_prod, 'SKU-E', 'S', 'رمادي', 190.000, 0, 0, 0, false) RETURNING id INTO v_var_e;

  INSERT INTO public.suppliers (restaurant_id, code, name, payment_terms_days)
  VALUES (v_rest, 'SUP-01', 'مصنع إسطنبول للأزياء', 30) RETURNING id INTO v_sup1;
  INSERT INTO public.suppliers (restaurant_id, code, name, payment_terms_days)
  VALUES (v_rest, 'SHP-01', 'شركة المتوسط للشحن والتخليص', 15) RETURNING id INTO v_sup_sh;

  -- ==========================================================================
  -- SCENARIO 1: Trade Discount (IAS 2.11) vs. Cash Settlement Discount (4300)
  -- ==========================================================================
  v_res := public.post_purchase_invoice(
    v_rest, v_sup1, '2026-12-02', 'credit',
    jsonb_build_array(jsonb_build_object('variant_id', v_var_a, 'qty', 10, 'unit_cost', 110.0000)),
    0, 100.000, 0, 'SUP-INV-1', NULL, 'خصم تجاري 100 د.ل', 'PI-P2-1'
  );
  v_inv1 := (v_res->>'purchase_invoice_id')::UUID;

  SELECT moving_avg_cost INTO v_avg_a FROM public.product_variants WHERE id = v_var_a;
  IF (v_res->>'total_amount')::NUMERIC <> 1000.000 OR v_avg_a <> 100.0000 THEN
    RAISE EXCEPTION 'Scenario 1 Trade Discount failed! total=%, avg_a=%', v_res->>'total_amount', v_avg_a;
  END IF;

  -- Early settlement via dynamic MobiCash (950.000) + Cash Discount (50.000 -> CR 4300)
  v_res := public.record_supplier_payment(
    v_rest, v_sup1, '2026-12-03', 'mobicash', 950.000, v_inv1,
    'MOBI-001', 'سداد مبكر مع خصم نقدي 50 د.ل', 'SPAY-P2-1', 50.000
  );
  IF (v_res->>'invoice_balance_after')::NUMERIC <> 0.000 OR (v_res->>'cash_discount')::NUMERIC <> 50.000 THEN
    RAISE EXCEPTION 'Scenario 1 Cash Discount failed! res=%', v_res;
  END IF;

  -- Verify inventory avg cost was NOT altered by cash settlement discount
  SELECT moving_avg_cost INTO v_avg_a FROM public.product_variants WHERE id = v_var_a;
  IF v_avg_a <> 100.0000 THEN
    RAISE EXCEPTION 'Cash discount improperly modified moving_avg_cost! avg_a=%', v_avg_a;
  END IF;
  RAISE NOTICE '[PASS] Scenario 1: Trade Discount (1200=1000, avg=100.0000) vs Cash Discount (4300=50.000, MobiCash=950.000)';

  -- ==========================================================================
  -- SCENARIO 2: Post-Invoice Landed Cost with Partial Sale Before Arrival (IAS 2.11)
  -- ==========================================================================
  v_res := public.post_purchase_invoice(
    v_rest, v_sup1, '2026-12-04', 'bank',
    jsonb_build_array(
      jsonb_build_object('variant_id', v_var_c, 'qty', 10, 'unit_cost', 100.0000),
      jsonb_build_object('variant_id', v_var_d, 'qty', 20, 'unit_cost', 50.0000)
    ),
    0, 0, 0, 'SUP-INV-2', NULL, 'فاتورة قبل وصول الشحن', 'PI-P2-2'
  );
  v_inv2 := (v_res->>'purchase_invoice_id')::UUID;

  -- Sell 4 units of Variant C BEFORE landed cost arrives!
  v_res := public.create_odoo_store_order(
    v_rest, 'عميلة أ', '0911111111', '', 'طرابلس', NULL, NULL, 0, 0, 'بيع جزئي قبل الإنزال',
    jsonb_build_array(jsonb_build_object('product_id', v_prod, 'variant_id', v_var_c, 'qty', 4)),
    NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL
  );
  v_ord1 := (v_res->>'order_id')::UUID;
  PERFORM public.post_order_sale_accounting(v_ord1, '2026-12-05', 'cash');

  -- Post 300.000 LYD freight landed cost allocated by VALUE, paid via MobiCash
  -- Variant C: 150 alloc -> 6 remaining (90 cap to 1200) + 4 sold (60 to 5100 COGS) => new avg = 115.0000
  -- Variant D: 150 alloc -> 20 remaining (150 cap to 1200) + 0 sold => new avg = 57.5000
  v_res := public.post_purchase_landed_cost(
    v_rest, v_inv2, '2026-12-06', 300.000, 'mobicash',
    'freight', 'value', v_sup_sh, NULL, NULL, 'AWB-771', 'شحن بحري وتخليص', 'LC-P2-1'
  );
  v_lc1    := (v_res->>'landed_cost_id')::UUID;
  v_lc1_je := (v_res->>'journal_entry_id')::UUID;

  IF (v_res->>'capitalized_total')::NUMERIC <> 240.000 OR (v_res->>'cogs_expensed_total')::NUMERIC <> 60.000 THEN
    RAISE EXCEPTION 'Scenario 2 Partial-Sale Landed Cost split mismatch! res=%', v_res;
  END IF;

  -- Idempotency replay check on landed cost
  v_rep := public.post_purchase_landed_cost(
    v_rest, v_inv2, '2026-12-06', 300.000, 'mobicash',
    'freight', 'value', v_sup_sh, NULL, NULL, 'AWB-771', 'شحن بحري وتخليص', 'LC-P2-1'
  );
  IF NOT COALESCE((v_rep->>'idempotent_replay')::BOOLEAN, false) THEN
    RAISE EXCEPTION 'Expected idempotent_replay=true on duplicate landed cost!';
  END IF;

  SELECT moving_avg_cost, stock_qty INTO v_avg_c, v_qty_c FROM public.product_variants WHERE id = v_var_c;
  SELECT moving_avg_cost INTO v_avg_d FROM public.product_variants WHERE id = v_var_d;
  IF v_avg_c <> 115.0000 OR v_qty_c <> 6 OR v_avg_d <> 57.5000 THEN
    RAISE EXCEPTION 'Scenario 2 Moving Avg mismatch! C=(qty %, avg %), D=(avg %)', v_qty_c, v_avg_c, v_avg_d;
  END IF;

  SELECT COUNT(*) INTO v_lc_mv FROM public.stock_movements
  WHERE restaurant_id = v_rest AND movement_type = 'LANDED_COST_ADJ' AND ref_id = v_lc1;
  IF v_lc_mv <> 2 THEN
    RAISE EXCEPTION 'Expected 2 LANDED_COST_ADJ stock_movements, got %', v_lc_mv;
  END IF;

  -- Edge case: Sell ALL remaining 6 units of Variant C (stock_qty -> 0), then post 60.000 credit customs by QUANTITY
  -- Qty split: C=10/30 (20.000 -> 100% COGS since stock=0), D=20/30 (40.000 -> 100% Inventory since stock=20)
  v_res := public.create_odoo_store_order(
    v_rest, 'عميلة ب', '0922222222', '', 'طرابلس', NULL, NULL, 0, 0, 'بيع كامل المتبقي',
    jsonb_build_array(jsonb_build_object('product_id', v_prod, 'variant_id', v_var_c, 'qty', 6)),
    NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL
  );
  v_ord2 := (v_res->>'order_id')::UUID;
  PERFORM public.post_order_sale_accounting(v_ord2, '2026-12-06', 'cash');

  v_res := public.post_purchase_landed_cost(
    v_rest, v_inv2, '2026-12-07', 60.000, 'credit',
    'customs', 'quantity', v_sup_sh, NULL, NULL, 'CUST-02', 'جمارك بالآجل بعد نفاد C', 'LC-P2-2'
  );
  IF (v_res->>'capitalized_total')::NUMERIC <> 40.000 OR (v_res->>'cogs_expensed_total')::NUMERIC <> 20.000 THEN
    RAISE EXCEPTION 'Scenario 2b 100%%-sold Landed Cost mismatch! res=%', v_res;
  END IF;

  SELECT moving_avg_cost INTO v_avg_d FROM public.product_variants WHERE id = v_var_d;
  IF v_avg_d <> 59.5000 THEN
    RAISE EXCEPTION 'Expected Variant D avg=59.5000 after 40/20=+2.000, got %', v_avg_d;
  END IF;
  RAISE NOTICE '[PASS] Scenario 2: IAS 2.11 Partial-Sale (cap=240, cogs=60, C=115.0000, D=57.5000) & 100%%-Sold (cap=40, cogs=20, D=59.5000)';

  -- ==========================================================================
  -- SCENARIO 3: Supplier Advances (1150) & Mixed Payments (Splits)
  -- ==========================================================================
  v_res := public.record_supplier_advance(
    v_rest, v_sup1, '2026-12-07', 'bank', 600.000, NULL, NULL, 'ADV-BNK-1', 'دفعة مقدمة على طلبية شتاء', 'SADV-P2-1'
  );
  v_adv1    := (v_res->>'supplier_advance_id')::UUID;
  v_adv1_je := (v_res->>'journal_entry_id')::UUID;

  -- Idempotency replay on supplier advance
  v_rep := public.record_supplier_advance(
    v_rest, v_sup1, '2026-12-07', 'bank', 600.000, NULL, NULL, 'ADV-BNK-1', 'دفعة مقدمة على طلبية شتاء', 'SADV-P2-1'
  );
  IF NOT COALESCE((v_rep->>'idempotent_replay')::BOOLEAN, false) THEN
    RAISE EXCEPTION 'Expected idempotent_replay=true on duplicate supplier advance!';
  END IF;

  -- Purchase Invoice 3 (1000.000) with MIXED PAYMENT (main_cash=200, mobicash=150, credit=250) + AUTO-APPLY ADVANCE (400.000)
  v_res := public.post_purchase_invoice(
    v_rest, v_sup1, '2026-12-08', 'mixed',
    jsonb_build_array(jsonb_build_object('variant_id', v_var_e, 'qty', 10, 'unit_cost', 100.0000)),
    0, 0, 0, 'SUP-INV-3', NULL, 'دفع مختلط + تسوية دفعة مقدمة', 'PI-P2-3',
    'LYD', 1, NULL, NULL,
    jsonb_build_array(
      jsonb_build_object('payment_method', 'main_cash', 'amount', 200.000, 'reference_no', 'CSH-1'),
      jsonb_build_object('payment_method', 'mobicash',  'amount', 150.000, 'reference_no', 'MOB-2'),
      jsonb_build_object('payment_method', 'credit',    'amount', 250.000)
    ),
    400.000
  );
  v_inv3 := (v_res->>'purchase_invoice_id')::UUID;

  IF (v_res->>'paid_amount')::NUMERIC <> 750.000
     OR (v_res->>'applied_advance_amount')::NUMERIC <> 400.000
     OR (v_res->>'balance_due')::NUMERIC <> 250.000 THEN
    RAISE EXCEPTION 'Scenario 3 Mixed+Advance purchase mismatch! res=%', v_res;
  END IF;

  SELECT COUNT(*) INTO v_pip_cnt FROM public.purchase_invoice_payments WHERE purchase_invoice_id = v_inv3;
  IF v_pip_cnt <> 2 THEN
    RAISE EXCEPTION 'Expected 2 purchase_invoice_payments rows for PI3, got %', v_pip_cnt;
  END IF;

  -- Apply remaining 200.000 of supplier advance explicitly against PI3 (balance_due 250 -> 50)
  v_res := public.apply_supplier_advance(
    v_rest, v_adv1, v_inv3, 200.000, '2026-12-08', 'تسوية باقي الدفعة المقدمة', 'SAPP-P2-1'
  );
  IF (v_res->>'advance_remaining_after')::NUMERIC <> 0.000 OR (v_res->>'invoice_balance_after')::NUMERIC <> 50.000 THEN
    RAISE EXCEPTION 'Scenario 3 apply_supplier_advance mismatch! res=%', v_res;
  END IF;

  -- Pay remaining 50.000 of PI3 using mixed splits (cash=30, mobicash=20)
  v_res := public.record_supplier_payment(
    v_rest, v_sup1, '2026-12-09', 'mixed', 50.000, v_inv3,
    'MIX-FINAL', 'سداد نهائي مختلط', 'SPAY-P2-2', 0, NULL, NULL,
    jsonb_build_array(
      jsonb_build_object('payment_method', 'cash',     'amount', 30.000),
      jsonb_build_object('payment_method', 'mobicash', 'amount', 20.000)
    )
  );
  IF (v_res->>'invoice_balance_after')::NUMERIC <> 0.000 THEN
    RAISE EXCEPTION 'Scenario 3 final mixed payment mismatch! res=%', v_res;
  END IF;
  RAISE NOTICE '[PASS] Scenario 3: Supplier Advance (600 -> 400 auto + 200 manual = 0.000) & Mixed Payments verified';

  -- ==========================================================================
  -- SCENARIO 4: Immutability, Subledger Reversal Guard & Cashier RBAC
  -- ==========================================================================
  v_blocked := false;
  BEGIN
    DELETE FROM public.purchase_landed_costs WHERE id = v_lc1;
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%IMMUTABLE_LANDED_COST%' THEN v_blocked := true; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'purchase_landed_costs DELETE was not blocked!'; END IF;

  v_blocked := false;
  BEGIN
    UPDATE public.supplier_advances SET amount = 999.000 WHERE id = v_adv1;
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%IMMUTABLE_SUPPLIER_ADVANCE%' THEN v_blocked := true; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'supplier_advances amount UPDATE was not blocked!'; END IF;

  v_blocked := false;
  BEGIN
    PERFORM public.reverse_journal_entry(v_lc1_je, '2026-12-09', 'محاولة عكس قيد تكلفة إنزال مباشرة');
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%SUBLEDGER_REVERSAL_FORBIDDEN%' THEN v_blocked := true; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'reverse_journal_entry did not block landed_cost JE!'; END IF;

  v_blocked := false;
  BEGIN
    PERFORM public.reverse_journal_entry(v_adv1_je, '2026-12-09', 'محاولة عكس قيد دفعة مقدمة مباشرة');
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%SUBLEDGER_REVERSAL_FORBIDDEN%' THEN v_blocked := true; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'reverse_journal_entry did not block supplier_advances JE!'; END IF;

  -- Cashier RBAC denial
  PERFORM set_config('request.jwt.claim.sub', v_cashier::text, true);
  v_blocked := false;
  BEGIN
    PERFORM public.post_purchase_landed_cost(v_rest, v_inv2, '2026-12-09', 10.000, 'cash');
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%FORBIDDEN%' THEN v_blocked := true; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'Cashier was NOT blocked from post_purchase_landed_cost!'; END IF;

  v_blocked := false;
  BEGIN
    PERFORM public.record_supplier_advance(v_rest, v_sup1, '2026-12-09', 'cash', 10.000);
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%FORBIDDEN%' THEN v_blocked := true; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'Cashier was NOT blocked from record_supplier_advance!'; END IF;
  RAISE NOTICE '[PASS] Scenario 4: Immutability, Subledger Reversal Guards & Cashier RBAC verified';

  -- ==========================================================================
  -- SCENARIO 5: EXACT 0.000 RECONCILIATION (Trial Balance + All Subledgers)
  -- ==========================================================================
  SELECT COALESCE(SUM(debit) - SUM(credit), 0) INTO v_tb_diff
  FROM public.journal_lines WHERE restaurant_id = v_rest;

  SELECT COALESCE(SUM(jl.debit - jl.credit), 0) INTO v_gl_1200
  FROM public.journal_lines jl JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE jl.restaurant_id = v_rest AND a.code = '1200';

  SELECT COALESCE(SUM(ROUND(stock_qty * moving_avg_cost, 3)), 0) INTO v_sub_inv
  FROM public.product_variants WHERE restaurant_id = v_rest AND is_dynamic = false;

  SELECT COALESCE(SUM(jl.debit - jl.credit), 0) INTO v_gl_1150
  FROM public.journal_lines jl JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE jl.restaurant_id = v_rest AND a.code = '1150';

  SELECT COALESCE(SUM(remaining_amount), 0) INTO v_sub_adv
  FROM public.supplier_advances WHERE restaurant_id = v_rest;

  SELECT COALESCE(SUM(jl.credit - jl.debit), 0) INTO v_gl_2110
  FROM public.journal_lines jl JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE jl.restaurant_id = v_rest AND a.code = '2110';

  SELECT (
    COALESCE((SELECT SUM(balance_due) FROM public.purchase_invoices WHERE restaurant_id = v_rest AND invoice_type = 'purchase' AND status = 'posted'), 0)
    + COALESCE((SELECT SUM(balance_due) FROM public.purchase_landed_costs WHERE restaurant_id = v_rest), 0)
  ) INTO v_sub_ap;

  SELECT COALESCE(SUM(jl.credit - jl.debit), 0) INTO v_gl_4300
  FROM public.journal_lines jl JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE jl.restaurant_id = v_rest AND a.code = '4300';

  SELECT COALESCE(SUM(jl.debit - jl.credit), 0) INTO v_gl_5100
  FROM public.journal_lines jl JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE jl.restaurant_id = v_rest AND a.code = '5100';

  SELECT COALESCE(SUM(jl.debit - jl.credit), 0) INTO v_gl_1124
  FROM public.journal_lines jl JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE jl.restaurant_id = v_rest AND a.code = '1124';

  -- Exact expected figures:
  -- Inventory 1200 = VarA(10*100=1000) + VarC(0) + VarD(20*59.5=1190) + VarE(10*100=1000) = 3190.000
  -- COGS 5100      = Sale1(4*100=400) + LC1_C(60) + Sale2(6*115=690) + LC2_C(20) = 1170.000
  -- AP 2110        = LC2 credit (60.000)
  -- Advances 1150  = 0.000
  -- Cash Disc 4300 = 50.000
  -- MobiCash 1124  = 5000 - 950 - 300 - 150 - 20 = 3580.000
  IF v_tb_diff <> 0.000
     OR v_gl_1200 <> 3190.000 OR v_sub_inv <> 3190.000
     OR v_gl_1150 <> 0.000    OR v_sub_adv <> 0.000
     OR v_gl_2110 <> 60.000   OR v_sub_ap  <> 60.000
     OR v_gl_4300 <> 50.000
     OR v_gl_5100 <> 1170.000
     OR v_gl_1124 <> 3580.000 THEN
    RAISE EXCEPTION 'RECONCILIATION MISMATCH! TB=%, Inv=(GL %, Sub %), Adv=(GL %, Sub %), AP=(GL %, Sub %), 4300=%, 5100=%, 1124=%',
      v_tb_diff, v_gl_1200, v_sub_inv, v_gl_1150, v_sub_adv, v_gl_2110, v_sub_ap, v_gl_4300, v_gl_5100, v_gl_1124;
  END IF;

  RAISE NOTICE '[PASS] ALL P2 CHECKS PASSED: TB_diff=0.000, Inv=3190.000 (diff 0.000), Adv=0.000 (diff 0.000), AP=60.000 (diff 0.000), 4300=50.000, 5100=1170.000, 1124=3580.000';
END $$;
SQL

echo "=== [v8.0.0 P2] ALL PURCHASES, IAS 2.11 LANDED COSTS & SUPPLIER ADVANCES TESTS PASSED ==="
