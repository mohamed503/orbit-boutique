#!/usr/bin/env bash
set -euo pipefail
export PGTZ=Africa/Tripoli

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

PG_BIN="${PG_BIN:-/usr/lib/postgresql/15/bin}"
PGDATA="/tmp/pgdata_orbit_v80_p3_$$"

cleanup() {
  if [ -d "$PGDATA" ]; then
    "$PG_BIN/pg_ctl" -D "$PGDATA" -m immediate stop >/dev/null 2>&1 || true
    rm -rf "$PGDATA"
  fi
}
trap cleanup EXIT

"$PG_BIN/initdb" -D "$PGDATA" -U postgres --auth=trust --encoding=UTF8 --locale=C.UTF-8 >/dev/null
"$PG_BIN/pg_ctl" -D "$PGDATA" -l "/tmp/pg_orbit_v80_p3_$$.log" -o "-k /tmp -c listen_addresses=''" start >/dev/null

PSQL="$PG_BIN/psql -h /tmp -U postgres -v ON_ERROR_STOP=1"
$PSQL -c "CREATE DATABASE orbit_v80_p3;" >/dev/null

$PSQL -d orbit_v80_p3 <<'SQL' >/dev/null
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
  $PSQL -d orbit_v80_p3 -f "$f" >/dev/null
done

# 1. Idempotency check: re-run migration 042
$PSQL -d orbit_v80_p3 -f supabase/migrations/042_v80_p3_pos_split_delivery_ar_shifts.sql >/dev/null
echo "[v8.0.0 P3] Schema + 001..042 loaded & 042 idempotency verified."

$PSQL -d orbit_v80_p3 <<'SQL'
DO $$
DECLARE
  v_owner       UUID := '11111111-1111-1111-1111-111111111111';
  v_cashier     UUID := '22222222-2222-2222-2222-222222222222';
  v_rest        UUID := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
  v_cat         UUID;
  v_prod        UUID;
  v_var         UUID;
  v_courier     UUID;
  v_tr_main     UUID;
  v_tr_drawer   UUID;
  v_tr_bank     UUID;
  v_pm_yusr     UUID;
  v_shift1      UUID;
  v_shift2      UUID;
  v_ord1        UUID;
  v_ord2        UUID;
  v_ord3        UUID;
  v_ord4        UUID;
  v_ord5        UUID;
  v_res         JSONB;
  v_res2        JSONB;
  v_aging       JSONB;
  v_var_je      UUID;
  v_ar_je       UUID;
  v_unidx_fks   INTEGER;
  v_tb_diff     NUMERIC(15,3);
  v_gl_1110     NUMERIC(15,3);
  v_gl_1111     NUMERIC(15,3);
  v_gl_1120     NUMERIC(15,3);
  v_gl_1129     NUMERIC(15,3);
  v_gl_1130     NUMERIC(15,3);
  v_gl_1140     NUMERIC(15,3);
  v_gl_2140     NUMERIC(15,3);
  v_gl_4100     NUMERIC(15,3);
  v_gl_4200     NUMERIC(15,3);
  v_gl_5115     NUMERIC(15,3);
  v_gl_5210     NUMERIC(15,3);
  v_gl_5250     NUMERIC(15,3);
  v_sub_ar      NUMERIC(15,3);
  v_blocked     BOOLEAN;
  v_audit_cnt   INTEGER;
BEGIN
  -- -------------------------------------------------------------------------
  -- A. Zero Unindexed FKs on P3 tables & Privilege Lockdown
  -- -------------------------------------------------------------------------
  SELECT COUNT(*) INTO v_unidx_fks
  FROM pg_constraint c
  JOIN pg_class rel ON rel.oid = c.conrelid
  JOIN pg_namespace nsp ON nsp.oid = rel.relnamespace
  WHERE nsp.nspname = 'public'
    AND rel.relname IN ('order_payments', 'customer_payments', 'cashier_shifts', 'orders', 'courier_settlements')
    AND c.contype = 'f'
    AND NOT EXISTS (
      SELECT 1 FROM pg_index i
      WHERE i.indrelid = c.conrelid
        AND (string_to_array(i.indkey::text, ' ')::smallint[])[1:array_length(c.conkey, 1)] = c.conkey
    );
  IF v_unidx_fks <> 0 THEN
    RAISE EXCEPTION 'FAIL: Found % unindexed FK(s) on P3 tables', v_unidx_fks;
  END IF;

  -- Verify PUBLIC/anon cannot execute P3 RPCs & authenticated cannot execute internal helper
  IF has_function_privilege('anon', 'public.post_order_sale_accounting(uuid,date,text,jsonb,text,numeric,uuid,date)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.settle_courier_cod_accounting(uuid,uuid,uuid[],text,date,text,text,uuid,uuid,boolean)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.record_customer_ar_payment(uuid,uuid,numeric,text,date,uuid,uuid,uuid,text,text,text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.get_ar_aging_report(uuid,date)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.open_cashier_shift(uuid,text,numeric,uuid,text,text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.close_cashier_shift(uuid,numeric,numeric,uuid,date,text,text,text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public._resolve_sales_payment_channel(uuid,uuid,uuid,text,numeric,uuid)', 'EXECUTE')
  THEN
    RAISE EXCEPTION 'FAIL: Privilege lockdown violation on P3 functions';
  END IF;
  RAISE NOTICE '[PASS] 1. FK Indexes (0 unindexed) & Privilege Lockdown verified.';

  -- -------------------------------------------------------------------------
  -- B. Bootstrap Store, Owner, Cashier, COA, Opening Stock, Courier & YusrPay
  -- -------------------------------------------------------------------------
  INSERT INTO auth.users (id, email) VALUES (v_owner, 'owner@orbit.ly'), (v_cashier, 'cashier@orbit.ly');
  INSERT INTO public.restaurants (id, name, slug, owner_id, currency_code)
  VALUES (v_rest, 'أوربت بوتيك', 'orbit-p3', v_owner, 'LYD');
  INSERT INTO public.restaurant_staff (restaurant_id, user_id, role, email)
  VALUES (v_rest, v_owner, 'owner', 'owner@orbit.ly'),
         (v_rest, v_cashier, 'cashier', 'cashier@orbit.ly');

  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);
  PERFORM public.seed_default_coa(v_rest);
  PERFORM public.seed_default_treasuries_and_payment_methods(v_rest);

  SELECT id INTO v_tr_main   FROM public.treasuries WHERE restaurant_id = v_rest AND code = 'MAIN_CASH';
  SELECT id INTO v_tr_drawer FROM public.treasuries WHERE restaurant_id = v_rest AND code = 'POS_DRAWER';
  SELECT id INTO v_tr_bank   FROM public.treasuries WHERE restaurant_id = v_rest AND code = 'MAIN_BANK';

  -- Create Dynamic Payment Method: YusrPay (2% fee, min 1.000, max 10.000, clearing 1129)
  v_res := public.upsert_payment_method(
    v_rest, 'yusrpay', 'يسر باي', 'YusrPay', 'card', v_tr_bank,
    true, NULL, 2.0, 1.000, 10.000, true, true, false, false, false, true, 50, true, NULL
  );
  v_pm_yusr := (v_res->>'payment_method_id')::UUID;

  -- Create Catalog + Opening Balances (500.000 MAIN_CASH + 20 pcs @ 50.000 = 1000.000 Inventory)
  INSERT INTO public.categories (restaurant_id, name, sort_order) VALUES (v_rest, 'عباءات', 1) RETURNING id INTO v_cat;
  INSERT INTO public.products (restaurant_id, category_id, name, base_price) VALUES (v_rest, v_cat, 'عباءة فاخرة', 100.000) RETURNING id INTO v_prod;
  INSERT INTO public.product_variants (restaurant_id, product_id, sku, size, color, price, stock_qty)
  VALUES (v_rest, v_prod, 'ABY-P3-M', 'M', 'أسود', 100.000, 0) RETURNING id INTO v_var;

  PERFORM public.post_opening_balances(
    v_rest, DATE '2026-01-01', 500.000, 0,
    jsonb_build_array(jsonb_build_object('variant_id', v_var, 'qty', 20, 'unit_cost', 50.000)),
    'أرصدة افتتاحية ومخزون P3', 'OPEN-BAL-P3'
  );

  -- Transfer 100.000 opening float from MAIN_CASH (1110) to POS_DRAWER (1111)
  PERFORM public.post_treasury_transfer(
    v_rest, v_tr_main, v_tr_drawer, 100.000, DATE '2026-03-01',
    'internal_transfer', 'الكاشير', 'FLT-01', 'عهدة افتتاحية لدرج الكاشير', 'FLT-OPEN-01'
  );

  INSERT INTO public.couriers (restaurant_id, full_name, phone, pin_hash)
  VALUES (v_rest, 'مندوب طرابلس السريع', '0911111111', 'hash_dummy') RETURNING id INTO v_courier;

  -- -------------------------------------------------------------------------
  -- C. SCENARIO 1: Cashier Shift Open + POS Split Payment (Cash + YusrPay + AR)
  -- -------------------------------------------------------------------------
  PERFORM set_config('request.jwt.claim.sub', v_cashier::text, true);

  v_res := public.open_cashier_shift(v_rest, 'سارة الكاشير', 100.000, v_tr_drawer, 'وردية صباحية', 'OPEN-SHF-1');
  v_shift1 := (v_res->>'shift_id')::UUID;

  -- Idempotency replay on open_cashier_shift
  v_res2 := public.open_cashier_shift(v_rest, 'سارة الكاشير', 100.000, v_tr_drawer, 'وردية صباحية', 'OPEN-SHF-1');
  IF NOT COALESCE((v_res2->>'idempotent_replay')::BOOLEAN, false) OR (v_res2->>'shift_id')::UUID <> v_shift1 THEN
    RAISE EXCEPTION 'FAIL: open_cashier_shift idempotency failed';
  END IF;

  -- Block second concurrent open shift on same drawer
  v_blocked := false;
  BEGIN
    PERFORM public.open_cashier_shift(v_rest, 'كاشير آخر', 50.000, v_tr_drawer, '', 'OPEN-SHF-DUP');
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%SHIFT_ALREADY_OPEN%' THEN v_blocked := true; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: Concurrent open shift on same drawer was not blocked'; END IF;

  -- Create Order 1: 4 pcs @ 100.000 = 400.000
  v_res := public.create_odoo_store_order(
    v_rest, 'منى الزبونة', '0921111111', '', 'حي الأندلس', NULL, NULL, 0, 0, 'POS split order',
    jsonb_build_array(jsonb_build_object('variant_id', v_var, 'qty', 4)), NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL
  );
  v_ord1 := (v_res->>'order_id')::UUID;

  -- Reject mismatched split sum (390 != 400)
  v_blocked := false;
  BEGIN
    PERFORM public.post_order_sale_accounting(
      v_ord1, DATE '2026-03-01', NULL,
      jsonb_build_array(
        jsonb_build_object('payment_method', 'cash', 'amount', 200.000),
        jsonb_build_object('payment_method', 'credit', 'amount', 190.000)
      ),
      'store_revenue', NULL, v_shift1, DATE '2026-03-16'
    );
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%PAYMENT_SPLIT_MISMATCH%' THEN v_blocked := true; ELSE RAISE NOTICE 'Unexpected error: %', SQLERRM; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: Mismatched payment split was not rejected'; END IF;

  -- Post Order 1 with valid 3-way split: 150 Cash (1111) + 150 YusrPay (2%=3.000 fee, 147.000 clearing 1129) + 100 AR (1140)
  v_res := public.post_order_sale_accounting(
    v_ord1, DATE '2026-03-01', NULL,
    jsonb_build_array(
      jsonb_build_object('payment_method', 'cash', 'amount', 150.000),
      jsonb_build_object('payment_method_id', v_pm_yusr, 'amount', 150.000, 'reference_no', 'YP-9001'),
      jsonb_build_object('payment_method', 'credit', 'amount', 100.000)
    ),
    'store_revenue', NULL, v_shift1, DATE '2026-03-16'
  );
  IF (v_res->>'gateway_fees_total')::NUMERIC <> 3.000
     OR (v_res->>'ar_balance_due')::NUMERIC <> 100.000
     OR (v_res->>'payments_count')::INTEGER <> 3 THEN
    RAISE EXCEPTION 'FAIL: Order 1 split posting mismatch: %', v_res;
  END IF;

  -- Verify order_payments immutability
  v_blocked := false;
  BEGIN
    UPDATE public.order_payments SET gross_amount = 999 WHERE order_id = v_ord1;
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%IMMUTABLE_ORDER_PAYMENT%' THEN v_blocked := true; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: order_payments UPDATE was not blocked'; END IF;

  RAISE NOTICE '[PASS] 2. POS Split Payment (150 Cash + 150 YusrPay [3.000 fee, 147.000 clearing] + 100 AR) verified.';

  -- -------------------------------------------------------------------------
  -- D. SCENARIO 2: Flexible Delivery Fees (3 Modes) + Courier COD Netting (2140)
  -- -------------------------------------------------------------------------
  -- Order 2: store_revenue (100 + 15 delivery = 115 COD -> CR 4200 = 15)
  v_res := public.create_odoo_store_order(
    v_rest, 'أمل', '0922222222', '', 'بن عاشور', NULL, NULL, 15.000, 0, 'store_revenue mode',
    jsonb_build_array(jsonb_build_object('variant_id', v_var, 'qty', 1)), NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL
  );
  v_ord2 := (v_res->>'order_id')::UUID;
  UPDATE public.orders SET courier_id = v_courier, payment_method = 'cod' WHERE id = v_ord2;
  PERFORM public.post_order_sale_accounting(v_ord2, DATE '2026-03-01', 'cod', NULL, 'store_revenue', NULL, NULL, NULL);

  -- Order 3: third_party_courier (100 + 20 delivery = 120 COD -> CR 2140 = 20)
  v_res := public.create_odoo_store_order(
    v_rest, 'ليلى', '0923333333', '', 'تاجوراء', NULL, NULL, 20.000, 0, 'third_party_courier mode',
    jsonb_build_array(jsonb_build_object('variant_id', v_var, 'qty', 1)), NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL
  );
  v_ord3 := (v_res->>'order_id')::UUID;
  UPDATE public.orders SET courier_id = v_courier, payment_method = 'cod' WHERE id = v_ord3;
  PERFORM public.post_order_sale_accounting(v_ord3, DATE '2026-03-01', 'cod', NULL, 'third_party_courier', NULL, NULL, NULL);

  -- Order 4: store_absorbed (100, delivery_fee = 0, courier_cost = 12 -> DR 5210 = 12, CR 2140 = 12)
  v_res := public.create_odoo_store_order(
    v_rest, 'نور', '0924444444', '', 'قرقارش', NULL, NULL, 0, 0, 'store_absorbed free delivery',
    jsonb_build_array(jsonb_build_object('variant_id', v_var, 'qty', 1)), NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL
  );
  v_ord4 := (v_res->>'order_id')::UUID;
  UPDATE public.orders SET courier_id = v_courier, payment_method = 'cod' WHERE id = v_ord4;
  PERFORM public.post_order_sale_accounting(v_ord4, DATE '2026-03-01', 'cod', NULL, 'store_absorbed', 12.000, NULL, NULL);

  -- Settle Courier COD for Orders 2, 3, 4 into MAIN_BANK (1120) with p_deduct_courier_payable = true
  -- Gross COD = 115 + 120 + 100 = 335.000; Courier Payable = 20 + 12 = 32.000; Net Bank = 303.000
  v_res := public.settle_courier_cod_accounting(
    v_rest, v_courier, ARRAY[v_ord2, v_ord3, v_ord4],
    'bank', DATE '2026-03-02', 'تصفية مندوب مع خصم أجرة التوصيل', 'COD-SET-P3-1',
    NULL, v_tr_bank, true
  );
  IF (v_res->>'total_cod_amount')::NUMERIC <> 335.000
     OR (v_res->>'courier_fee_deducted')::NUMERIC <> 32.000
     OR (v_res->>'net_received')::NUMERIC <> 303.000 THEN
    RAISE EXCEPTION 'FAIL: Courier COD netting mismatch: %', v_res;
  END IF;

  RAISE NOTICE '[PASS] 3. Flexible Delivery Fees (3 modes) & Courier COD Netting (335 - 32 = 303) verified.';

  -- -------------------------------------------------------------------------
  -- E. SCENARIO 3: Customers AR Collection & AR Aging Report (0.000 variance)
  -- -------------------------------------------------------------------------
  -- Collect 40.000 cash into Shift 1 POS_DRAWER (1111) on Order 1 (AR 100 -> 60)
  v_res := public.record_customer_ar_payment(
    v_rest, v_ord1, 40.000, 'cash', DATE '2026-03-01',
    NULL, v_tr_drawer, v_shift1, 'RCP-REF-1', 'دفعة جزئية نقدية', 'AR-PAY-1'
  );
  v_ar_je := (v_res->>'journal_entry_id')::UUID;
  IF (v_res->>'remaining_ar_balance')::NUMERIC <> 60.000 THEN
    RAISE EXCEPTION 'FAIL: AR remaining balance mismatch: %', v_res;
  END IF;

  -- Idempotency replay on record_customer_ar_payment
  v_res2 := public.record_customer_ar_payment(
    v_rest, v_ord1, 40.000, 'cash', DATE '2026-03-01',
    NULL, v_tr_drawer, v_shift1, 'RCP-REF-1', 'دفعة جزئية نقدية', 'AR-PAY-1'
  );
  IF NOT COALESCE((v_res2->>'idempotent_replay')::BOOLEAN, false) THEN
    RAISE EXCEPTION 'FAIL: record_customer_ar_payment idempotency failed';
  END IF;

  -- Verify customer_payments immutability
  v_blocked := false;
  BEGIN
    DELETE FROM public.customer_payments WHERE order_id = v_ord1;
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%IMMUTABLE_CUSTOMER_PAYMENT%' THEN v_blocked := true; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: customer_payments DELETE was not blocked'; END IF;

  -- Create Order 5 (older AR invoice, posted 2026-01-15 -> 45 days old as of 2026-03-01, 100.000 AR, due 2026-02-14)
  v_res := public.create_odoo_store_order(
    v_rest, 'هند الآجلة', '0925555555', '', 'طرابلس', NULL, NULL, 0, 0, 'Aged AR order',
    jsonb_build_array(jsonb_build_object('variant_id', v_var, 'qty', 1)), NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL
  );
  v_ord5 := (v_res->>'order_id')::UUID;
  PERFORM public.post_order_sale_accounting(
    v_ord5, DATE '2026-01-15', 'credit', NULL, 'store_revenue', NULL, NULL, DATE '2026-02-14'
  );

  -- Check AR Aging Report as of 2026-03-01 (Order 1 = 60 in 0_30; Order 5 = 80 in 31_60 & overdue)
  v_aging := public.get_ar_aging_report(v_rest, DATE '2026-03-01');
  IF (v_aging->'buckets'->>'0_30')::NUMERIC <> 60.000
     OR (v_aging->'buckets'->>'31_60')::NUMERIC <> 100.000
     OR (v_aging->>'overdue_total')::NUMERIC <> 100.000
     OR (v_aging->>'subledger_total')::NUMERIC <> 160.000
     OR (v_aging->>'gl_ar_balance')::NUMERIC <> 160.000
     OR (v_aging->>'variance')::NUMERIC <> 0.000 THEN
    RAISE EXCEPTION 'FAIL: AR Aging Report mismatch: %', v_aging;
  END IF;

  RAISE NOTICE '[PASS] 4. Customers AR Collection & AR Aging (0_30=60, 31_60=100, GL1140=160, var=0.000) verified.';

  -- -------------------------------------------------------------------------
  -- F. SCENARIO 4: Cashier Shift Close (Shortage 5115 + Sweep 1111->1110 + Overage)
  -- -------------------------------------------------------------------------
  -- Expected cash in Shift 1 = 100 (float) + 150 (cash sale) + 40 (AR cash) = 290.000
  -- Counted cash = 285.000 (variance = -5.000 shortage), retained float = 50.000 -> sweep = 235.000
  v_res := public.close_cashier_shift(
    v_shift1, 285.000, 50.000, v_tr_main, DATE '2026-03-01', 'مدير الصندوق', 'إغلاق وردية 1 بعجز 5 د.ل', 'CLOSE-SHF-1'
  );
  v_var_je := (v_res->>'variance_journal_entry_id')::UUID;
  IF (v_res->>'expected_cash')::NUMERIC <> 290.000
     OR (v_res->>'variance')::NUMERIC <> -5.000
     OR (v_res->>'sweep_amount')::NUMERIC <> 235.000 THEN
    RAISE EXCEPTION 'FAIL: Shift 1 close math mismatch: %', v_res;
  END IF;

  -- Idempotency replay on close_cashier_shift
  v_res2 := public.close_cashier_shift(
    v_shift1, 285.000, 50.000, v_tr_main, DATE '2026-03-01', 'مدير الصندوق', 'إغلاق وردية 1 بعجز 5 د.ل', 'CLOSE-SHF-1'
  );
  IF NOT COALESCE((v_res2->>'idempotent_replay')::BOOLEAN, false) THEN
    RAISE EXCEPTION 'FAIL: close_cashier_shift idempotency failed';
  END IF;

  -- Verify closed shift immutability
  v_blocked := false;
  BEGIN
    UPDATE public.cashier_shifts SET counted_cash = 999 WHERE id = v_shift1;
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%IMMUTABLE_CLOSED_SHIFT%' THEN v_blocked := true; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: Closed cashier_shift UPDATE was not blocked'; END IF;

  -- Verify Z_REPORT_CLOSE audit log written
  SELECT COUNT(*) INTO v_audit_cnt
  FROM public.audit_logs
  WHERE restaurant_id = v_rest AND entity_table = 'cashier_shifts' AND entity_id = v_shift1
    AND new_data->>'event' = 'Z_REPORT_CLOSE';
  IF v_audit_cnt <> 1 THEN RAISE EXCEPTION 'FAIL: Z_REPORT_CLOSE audit log missing'; END IF;

  -- Shift 2: Test Overage (+3.500) on 50.000 opening float -> counted 53.500, retained 50.000 -> sweep 3.500
  v_res := public.open_cashier_shift(v_rest, 'سارة الكاشير', 50.000, v_tr_drawer, 'وردية مسائية', 'OPEN-SHF-2');
  v_shift2 := (v_res->>'shift_id')::UUID;
  v_res := public.close_cashier_shift(
    v_shift2, 53.500, 50.000, v_tr_main, DATE '2026-03-02', 'مدير الصندوق', 'إغلاق وردية 2 بفائض 3.500 د.ل', 'CLOSE-SHF-2'
  );
  IF (v_res->>'variance')::NUMERIC <> 3.500 OR (v_res->>'sweep_amount')::NUMERIC <> 3.500 THEN
    RAISE EXCEPTION 'FAIL: Shift 2 overage close mismatch: %', v_res;
  END IF;

  -- Verify Owner cannot reverse shift_variance or ar_payment directly via reverse_journal_entry
  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);
  v_blocked := false;
  BEGIN
    PERFORM public.reverse_journal_entry(v_var_je, DATE '2026-03-02', 'محاولة عكس قيد فرق وردية مباشرة');
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%SUBLEDGER_REVERSAL_FORBIDDEN%' THEN v_blocked := true; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: shift_variance direct reversal was not blocked'; END IF;

  v_blocked := false;
  BEGIN
    PERFORM public.reverse_journal_entry(v_ar_je, DATE '2026-03-02', 'محاولة عكس سند قبض ذمم مباشرة');
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%SUBLEDGER_REVERSAL_FORBIDDEN%' THEN v_blocked := true; END IF;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'FAIL: ar_payment direct reversal was not blocked'; END IF;

  RAISE NOTICE '[PASS] 5. Cashier Shifts (Shortage -5.000, Overage +3.500, Sweeps 1111->1110, Z-Report Audit & Guards) verified.';

  -- -------------------------------------------------------------------------
  -- G. EXACT 0.000 GL & TRIAL BALANCE RECONCILIATION
  -- -------------------------------------------------------------------------
  SELECT ROUND(ABS(SUM(jl.debit) - SUM(jl.credit)), 3) INTO v_tb_diff
  FROM public.journal_lines jl
  JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  WHERE je.restaurant_id = v_rest AND je.status = 'posted';

  SELECT COALESCE(ROUND(SUM(jl.debit - jl.credit), 3), 0) INTO v_gl_1110
  FROM public.journal_lines jl JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE je.restaurant_id = v_rest AND je.status = 'posted' AND a.code = '1110';

  SELECT COALESCE(ROUND(SUM(jl.debit - jl.credit), 3), 0) INTO v_gl_1111
  FROM public.journal_lines jl JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE je.restaurant_id = v_rest AND je.status = 'posted' AND a.code = '1111';

  SELECT COALESCE(ROUND(SUM(jl.debit - jl.credit), 3), 0) INTO v_gl_1120
  FROM public.journal_lines jl JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE je.restaurant_id = v_rest AND je.status = 'posted' AND a.code = '1120';

  SELECT COALESCE(ROUND(SUM(jl.debit - jl.credit), 3), 0) INTO v_gl_1129
  FROM public.journal_lines jl JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE je.restaurant_id = v_rest AND je.status = 'posted' AND a.code = '1129';

  SELECT COALESCE(ROUND(SUM(jl.debit - jl.credit), 3), 0) INTO v_gl_1130
  FROM public.journal_lines jl JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE je.restaurant_id = v_rest AND je.status = 'posted' AND a.code = '1130';

  SELECT COALESCE(ROUND(SUM(jl.debit - jl.credit), 3), 0) INTO v_gl_1140
  FROM public.journal_lines jl JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE je.restaurant_id = v_rest AND je.status = 'posted' AND a.code = '1140';

  SELECT COALESCE(ROUND(SUM(jl.credit - jl.debit), 3), 0) INTO v_gl_2140
  FROM public.journal_lines jl JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE je.restaurant_id = v_rest AND je.status = 'posted' AND a.code = '2140';

  SELECT COALESCE(ROUND(SUM(jl.credit - jl.debit), 3), 0) INTO v_gl_4100
  FROM public.journal_lines jl JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE je.restaurant_id = v_rest AND je.status = 'posted' AND a.code = '4100';

  SELECT COALESCE(ROUND(SUM(jl.credit - jl.debit), 3), 0) INTO v_gl_4200
  FROM public.journal_lines jl JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE je.restaurant_id = v_rest AND je.status = 'posted' AND a.code = '4200';

  SELECT COALESCE(ROUND(SUM(jl.debit - jl.credit), 3), 0) INTO v_gl_5115
  FROM public.journal_lines jl JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE je.restaurant_id = v_rest AND je.status = 'posted' AND a.code = '5115';

  SELECT COALESCE(ROUND(SUM(jl.debit - jl.credit), 3), 0) INTO v_gl_5210
  FROM public.journal_lines jl JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE je.restaurant_id = v_rest AND je.status = 'posted' AND a.code = '5210';

  SELECT COALESCE(ROUND(SUM(jl.debit - jl.credit), 3), 0) INTO v_gl_5250
  FROM public.journal_lines jl JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE je.restaurant_id = v_rest AND je.status = 'posted' AND a.code = '5250';

  SELECT COALESCE(ROUND(SUM(ar_balance_due), 3), 0) INTO v_sub_ar
  FROM public.orders WHERE restaurant_id = v_rest;

  IF v_tb_diff <> 0.000 THEN RAISE EXCEPTION 'FAIL: Trial Balance diff = %', v_tb_diff; END IF;
  IF v_gl_1110 <> 638.500 THEN RAISE EXCEPTION 'FAIL: GL 1110 expected 638.500, got %', v_gl_1110; END IF;
  IF v_gl_1111 <> 50.000  THEN RAISE EXCEPTION 'FAIL: GL 1111 expected 50.000, got %', v_gl_1111; END IF;
  IF v_gl_1120 <> 303.000 THEN RAISE EXCEPTION 'FAIL: GL 1120 expected 303.000, got %', v_gl_1120; END IF;
  IF v_gl_1129 <> 147.000 THEN RAISE EXCEPTION 'FAIL: GL 1129 expected 147.000, got %', v_gl_1129; END IF;
  IF v_gl_1130 <> 0.000   THEN RAISE EXCEPTION 'FAIL: GL 1130 expected 0.000, got %', v_gl_1130; END IF;
  IF v_gl_1140 <> 160.000 OR v_sub_ar <> 160.000 THEN RAISE EXCEPTION 'FAIL: GL 1140 (%) / Subledger AR (%) expected 160.000', v_gl_1140, v_sub_ar; END IF;
  IF v_gl_2140 <> 0.000   THEN RAISE EXCEPTION 'FAIL: GL 2140 expected 0.000, got %', v_gl_2140; END IF;
  IF v_gl_4100 <> 800.000 THEN RAISE EXCEPTION 'FAIL: GL 4100 expected 800.000, got %', v_gl_4100; END IF;
  IF v_gl_4200 <> 15.000  THEN RAISE EXCEPTION 'FAIL: GL 4200 expected 15.000, got %', v_gl_4200; END IF;
  IF v_gl_5115 <> 1.500   THEN RAISE EXCEPTION 'FAIL: GL 5115 expected 1.500, got %', v_gl_5115; END IF;
  IF v_gl_5210 <> 12.000  THEN RAISE EXCEPTION 'FAIL: GL 5210 expected 12.000, got %', v_gl_5210; END IF;
  IF v_gl_5250 <> 3.000   THEN RAISE EXCEPTION 'FAIL: GL 5250 expected 3.000, got %', v_gl_5250; END IF;

  RAISE NOTICE '[PASS] 6. Exact 0.000 Reconciliation: TB_diff=0.000, 1110=638.500, 1111=50.000, 1120=303.000, 1129=147.000, 1130=0.000, 1140=160.000 (AR_diff=0.000), 2140=0.000, 4100=800.000, 4200=15.000, 5115=1.500, 5210=12.000, 5250=3.000.';
END $$;
SQL

echo "=== [v8.0.0 P3] ALL POS SPLIT, DELIVERY MODES, AR AGING & SHIFTS TESTS PASSED (100%) ==="
