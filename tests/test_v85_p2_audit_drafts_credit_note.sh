#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PG_BIN="/usr/lib/postgresql/15/bin"
PGDATA="$(mktemp -d /tmp/pg_v85_p2_XXXXXX)"
PGPORT=$((54320 + RANDOM % 1000))

cleanup() {
  if [ -d "$PGDATA" ]; then
    "$PG_BIN/pg_ctl" -D "$PGDATA" -m immediate stop >/dev/null 2>&1 || true
    rm -rf "$PGDATA"
  fi
}
trap cleanup EXIT

echo "=== [v8.5.0-P2] Booting isolated PostgreSQL 15 on port $PGPORT ==="
"$PG_BIN/initdb" -D "$PGDATA" --auth=trust --username=postgres --encoding=UTF8 --locale=C >/dev/null
"$PG_BIN/pg_ctl" -D "$PGDATA" -o "-p $PGPORT -k /tmp -c listen_addresses=127.0.0.1" -l "$PGDATA/pg.log" start >/dev/null

PSQL="$PG_BIN/psql -h 127.0.0.1 -p $PGPORT -U postgres -v ON_ERROR_STOP=1 -q"

# Create Supabase-compatible roles & minimal auth schema
$PSQL << 'SQL'
CREATE ROLE anon NOLOGIN;
CREATE ROLE authenticated NOLOGIN;
CREATE ROLE service_role NOLOGIN BYPASSRLS;
CREATE SCHEMA IF NOT EXISTS auth;
CREATE TABLE IF NOT EXISTS auth.users (id uuid PRIMARY KEY, email text);
CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$
  SELECT NULLIF(current_setting('request.jwt.claim.sub', true), '')::uuid;
$$;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $$
  SELECT COALESCE(NULLIF(current_setting('request.jwt.claim.role', true), ''), 'authenticated');
$$;
SQL

echo "=== Applying core.sql, store.sql, and migrations 001..057 ==="
$PSQL -f "$ROOT_DIR/supabase/core.sql" >/dev/null
$PSQL -f "$ROOT_DIR/supabase/store.sql" >/dev/null
for f in $(ls "$ROOT_DIR"/supabase/migrations/*.sql | sort); do
  $PSQL -f "$f" >/dev/null
done

echo "=== Verifying idempotency: re-applying 057_v85_p2_audit_drafts_credit_note.sql ==="
$PSQL -f "$ROOT_DIR/supabase/migrations/057_v85_p2_audit_drafts_credit_note.sql" >/dev/null
echo "[PASS] Migration 057 idempotency verified."

echo "=== Running Phase 2 Verification Suite (AUD-04, AUD-05, AUD-10) ==="
$PSQL -X -v ON_ERROR_STOP=1 << 'SQL'
DO $$
DECLARE
  v_rest_id     UUID := gen_random_uuid();
  v_owner_id    UUID := gen_random_uuid();
  v_cashier_id  UUID := gen_random_uuid();
  v_cat_id      UUID := gen_random_uuid();
  v_prod_id     UUID := gen_random_uuid();
  v_var1_id     UUID := gen_random_uuid();
  v_var2_id     UUID := gen_random_uuid();
  v_sup_id      UUID := gen_random_uuid();
  v_courier_id  UUID := gen_random_uuid();
  v_tr_cash     UUID;
  v_tr_bank     UUID;
  v_draft_a     JSONB;
  v_draft_b     JSONB;
  v_del_res     JSONB;
  v_conf_res    JSONB;
  v_sale_res    JSONB;
  v_cn_res      JSONB;
  v_recon       JSONB;
  v_cnt         INTEGER;
  v_stock1      INTEGER;
  v_stock2      INTEGER;
  v_err_caught  BOOLEAN;
  v_ua          TEXT;
  v_sess        TEXT;
BEGIN
  -- Simulate PostgREST request headers & owner session
  PERFORM set_config('request.jwt.claim.sub', v_owner_id::TEXT, true);
  PERFORM set_config('request.jwt.claims', jsonb_build_object('sub', v_owner_id, 'session_id', 'sess-v85-p2-test')::TEXT, true);
  PERFORM set_config('request.headers', jsonb_build_object('user-agent', 'OrbitTestAgent/8.5', 'x-request-id', 'req-v85-p2')::TEXT, true);

  INSERT INTO auth.users(id, email) VALUES (v_owner_id, 'owner@orbit.ly'), (v_cashier_id, 'cashier@orbit.ly');

  INSERT INTO public.restaurants (id, owner_id, name, slug, currency_code)
  VALUES (v_rest_id, v_owner_id, 'Orbit Boutique P2', 'orbit-p2-' || substr(v_rest_id::TEXT, 1, 6), 'LYD');

  INSERT INTO public.restaurant_staff (restaurant_id, user_id, role, display_name)
  VALUES
    (v_rest_id, v_owner_id, 'owner', 'المالك'),
    (v_rest_id, v_cashier_id, 'cashier', 'الكاشير');

  -- Init COA & Treasuries
  PERFORM public.seed_default_coa(v_rest_id);
  PERFORM public.seed_default_treasuries_and_payment_methods(v_rest_id);

  SELECT id INTO v_tr_cash FROM public.treasuries WHERE restaurant_id = v_rest_id AND is_active = true ORDER BY created_at ASC, id ASC LIMIT 1;
  SELECT id INTO v_tr_bank FROM public.treasuries WHERE restaurant_id = v_rest_id AND is_active = true AND id <> v_tr_cash ORDER BY created_at ASC, id ASC LIMIT 1;

  -- Seed Opening Capital (10,000 LYD cash)
  PERFORM public.post_opening_balances(v_rest_id, CURRENT_DATE, 10000.000, 0, '[]'::jsonb, 'رأس مال افتتاحي', 'v85-p2-open-1');

  -- Create Category, Product, 2 Variants, Supplier, Courier
  INSERT INTO public.categories (id, restaurant_id, name, sort_order)
  VALUES (v_cat_id, v_rest_id, 'فساتين', 1);

  INSERT INTO public.products (id, restaurant_id, category_id, name, base_price)
  VALUES (v_prod_id, v_rest_id, v_cat_id, 'فستان سهرة فاخر', 180.000);

  INSERT INTO public.product_variants (id, restaurant_id, product_id, sku, size, color, price, cost_price, moving_avg_cost, stock_qty, is_dynamic)
  VALUES
    (v_var1_id, v_rest_id, v_prod_id, 'DRS-P2-M', 'M', 'أسود', 180.000, 0, 0, 0, false),
    (v_var2_id, v_rest_id, v_prod_id, 'DRS-P2-L', 'L', 'كحلي', 220.000, 0, 0, 0, false);

  INSERT INTO public.suppliers (id, restaurant_id, code, name, phone, is_active)
  VALUES (v_sup_id, v_rest_id, 'SUP-P2', 'مورد طرابلس للأزياء', '0910000002', true);

  INSERT INTO public.couriers (id, restaurant_id, full_name, phone, pin_hash)
  VALUES (v_courier_id, v_rest_id, 'مندوب سريع', '0911111111', 'test-pin-hash');

  -- Purchase 10 units of var1 @ 100 LYD and 5 units of var2 @ 120 LYD
  PERFORM public.post_purchase_invoice(
    p_restaurant_id => v_rest_id,
    p_supplier_id => v_sup_id,
    p_invoice_date => CURRENT_DATE,
    p_payment_method => 'cash',
    p_lines => jsonb_build_array(
      jsonb_build_object('variant_id', v_var1_id, 'qty', 10, 'unit_cost', 100.000),
      jsonb_build_object('variant_id', v_var2_id, 'qty', 5, 'unit_cost', 120.000)
    ),
    p_paid_now => 1600.000,
    p_idempotency_key => 'v85-p2-pur-1'
  );

  -- ==========================================================================
  -- TEST 1 (AUD-05): Draft Creation, Zero Stock/Sequence/Reconciliation Impact,
  --                  Draft Deletion -> Zero Sequence Gap!
  -- ==========================================================================
  v_draft_a := public.create_draft_order(
    v_rest_id,
    jsonb_build_array(jsonb_build_object('variant_id', v_var1_id, 'quantity', 3, 'unit_price', 180.000)),
    'زبونة تجريبية أ', '0912222222', 'store_delivery', 'cash', 15.000, 0, 'مسودة اختبار'
  );

  IF (v_draft_a->>'status') <> 'draft' OR (v_draft_a->>'display_number') IS NOT NULL THEN
    RAISE EXCEPTION 'AUD-05 FAIL: Draft A should have status=draft and display_number=NULL, got %', v_draft_a;
  END IF;

  SELECT stock_qty INTO v_stock1 FROM public.product_variants WHERE id = v_var1_id;
  IF v_stock1 <> 10 THEN
    RAISE EXCEPTION 'AUD-05 FAIL: Draft A deducted stock! Expected 10, got %', v_stock1;
  END IF;

  -- Reconciliation MUST be 0.000 even while Draft A exists!
  v_recon := public.get_reconciliation_report(v_rest_id, CURRENT_DATE);
  IF ABS(COALESCE((v_recon->'inventory'->>'variance')::NUMERIC, 999)) > 0.000 THEN
    RAISE EXCEPTION 'AUD-05 FAIL: Open draft order caused inventory recon variance: %', v_recon->'inventory';
  END IF;

  -- Delete Draft A -> zero sequence gap
  v_del_res := public.delete_draft_order((v_draft_a->>'order_id')::UUID, 'إلغاء مسودة قبل الاعتماد');
  IF NOT COALESCE((v_del_res->>'ok')::BOOLEAN, false) THEN
    RAISE EXCEPTION 'AUD-05 FAIL: delete_draft_order failed: %', v_del_res;
  END IF;

  -- Create Draft B (2 items) and Confirm -> MUST receive display_number = 1 (ZERO GAP!)
  v_draft_b := public.create_draft_order(
    v_rest_id,
    jsonb_build_array(
      jsonb_build_object('variant_id', v_var1_id, 'quantity', 2, 'unit_price', 180.000),
      jsonb_build_object('variant_id', v_var2_id, 'quantity', 1, 'unit_price', 220.000)
    ),
    'زبونة معتمدة ب', '0913333333', 'store_delivery', 'cash', 0, 0, 'طلب معتمد من مسودة'
  );

  v_conf_res := public.confirm_draft_order((v_draft_b->>'order_id')::UUID);
  IF (v_conf_res->>'display_number')::INTEGER <> 1 THEN
    RAISE EXCEPTION 'AUD-05 FAIL: Sequence gap detected! Expected display_number=1 after deleting Draft A, got %', v_conf_res->>'display_number';
  END IF;

  SELECT stock_qty INTO v_stock1 FROM public.product_variants WHERE id = v_var1_id;
  SELECT stock_qty INTO v_stock2 FROM public.product_variants WHERE id = v_var2_id;
  IF v_stock1 <> 8 OR v_stock2 <> 4 THEN
    RAISE EXCEPTION 'AUD-05 FAIL: confirm_draft_order stock mismatch! Expected 8 & 4, got % & %', v_stock1, v_stock2;
  END IF;

  -- Unconditional DELETE block on confirmed (numbered) order even before posting
  v_err_caught := false;
  BEGIN
    DELETE FROM public.orders WHERE id = (v_draft_b->>'order_id')::UUID;
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM ILIKE '%IMMUTABLE_NUMBERED_ORDER%' THEN
      v_err_caught := true;
    END IF;
  END;
  IF NOT v_err_caught THEN
    RAISE EXCEPTION 'AUD-05 FAIL: DELETE on numbered order was NOT blocked!';
  END IF;

  RAISE NOTICE '[PASS] AUD-05: Draft lifecycle, 0.000 recon with open draft, gapless sequence (#1), and numbered-order DELETE guard verified.';

  -- ==========================================================================
  -- TEST 2 (AUD-10): Post Draft B -> RBAC Block Cashier -> Full Credit Note
  --                  -> Exact 0.000 Reconciliation
  -- ==========================================================================
  v_sale_res := public.post_order_sale_accounting(
    (v_draft_b->>'order_id')::UUID,
    CURRENT_DATE,
    'cash'
  );

  -- Verify Cashier is blocked from credit_note_full_order
  PERFORM set_config('request.jwt.claim.sub', v_cashier_id::TEXT, true);
  v_err_caught := false;
  BEGIN
    PERFORM public.credit_note_full_order((v_draft_b->>'order_id')::UUID, 'cash', 'محاولة كاشير');
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM ILIKE '%FORBIDDEN%' THEN
      v_err_caught := true;
    END IF;
  END;
  IF NOT v_err_caught THEN
    RAISE EXCEPTION 'AUD-10 FAIL: Cashier was NOT blocked from credit_note_full_order!';
  END IF;

  -- Switch back to Owner and issue one-click Full Credit Note
  PERFORM set_config('request.jwt.claim.sub', v_owner_id::TEXT, true);
  v_cn_res := public.credit_note_full_order(
    (v_draft_b->>'order_id')::UUID,
    'cash',
    'إشعار دائن كامل — اختبار المرحلة 2',
    CURRENT_DATE,
    'cn-full-p2-001'
  );

  IF (v_cn_res->>'items_credited')::INTEGER <> 2 OR (v_cn_res->>'total_refund_amount')::NUMERIC <> 580.000 THEN
    RAISE EXCEPTION 'AUD-10 FAIL: Unexpected full credit note result: %', v_cn_res;
  END IF;

  -- Stock must be 100% restored (10 & 5)
  SELECT stock_qty INTO v_stock1 FROM public.product_variants WHERE id = v_var1_id;
  SELECT stock_qty INTO v_stock2 FROM public.product_variants WHERE id = v_var2_id;
  IF v_stock1 <> 10 OR v_stock2 <> 5 THEN
    RAISE EXCEPTION 'AUD-10 FAIL: Stock not fully restored after full credit note! Got % & %', v_stock1, v_stock2;
  END IF;

  -- Second call must fail with ORDER_ALREADY_FULLY_CREDITED
  v_err_caught := false;
  BEGIN
    PERFORM public.credit_note_full_order((v_draft_b->>'order_id')::UUID, 'cash', 'تكرار');
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM ILIKE '%ORDER_ALREADY_FULLY_CREDITED%' THEN
      v_err_caught := true;
    END IF;
  END;
  IF NOT v_err_caught THEN
    RAISE EXCEPTION 'AUD-10 FAIL: Duplicate full credit note was NOT blocked!';
  END IF;

  -- Exact 0.000 Reconciliation check across ALL subledgers
  v_recon := public.get_reconciliation_report(v_rest_id, CURRENT_DATE);
  IF NOT COALESCE((v_recon->>'all_reconciled')::BOOLEAN, false) THEN
    RAISE EXCEPTION 'AUD-10 FAIL: Reconciliation mismatch after full credit note: %', v_recon;
  END IF;

  RAISE NOTICE '[PASS] AUD-10: Full-order Credit Note (2 items, 580.000 LYD), RBAC guard, stock restoration, and 0.000 reconciliation verified.';

  -- ==========================================================================
  -- TEST 3 (AUD-04): Trigger remaining audited tables & verify 100% coverage
  -- ==========================================================================
  -- 3a. Treasury transfer
  PERFORM public.post_treasury_transfer(
    p_restaurant_id => v_rest_id,
    p_from_treasury_id => v_tr_cash,
    p_to_treasury_id => v_tr_bank,
    p_amount => 250.000,
    p_transfer_date => CURRENT_DATE,
    p_notes => 'تحويل اختبار تدقيق',
    p_idempotency_key => 'v85-p2-tr-1'
  );
  -- 3b. Courier settlement
  INSERT INTO public.courier_settlements (restaurant_id, courier_id, settled_by, orders_count, total_cod_amount, notes)
  VALUES (v_rest_id, v_courier_id, v_owner_id, 1, 150.000, 'تسوية مندوب اختبار');
  -- 3c. Staff role change
  UPDATE public.restaurant_staff SET role = 'manager' WHERE restaurant_id = v_rest_id AND user_id = v_cashier_id;
  -- 3d. Restaurant settings update
  UPDATE public.restaurants SET name = 'Orbit Boutique P2 Updated' WHERE id = v_rest_id;
  -- 3e. Product update
  UPDATE public.products SET base_price = 195.000 WHERE id = v_prod_id;

  -- Verify all 7 tables + semantic actions exist in audit_logs
  FOR v_cnt IN
    SELECT count(DISTINCT entity_table)
    FROM public.audit_logs
    WHERE restaurant_id = v_rest_id
      AND entity_table IN (
        'orders', 'journal_entries', 'treasury_transfers',
        'courier_settlements', 'restaurant_staff', 'restaurants', 'products'
      )
  LOOP
    IF v_cnt <> 7 THEN
      RAISE EXCEPTION 'AUD-04 FAIL: Expected 7 audited tables in audit_logs, found %', v_cnt;
    END IF;
  END LOOP;

  -- Verify metadata capture (user_agent & session_id)
  SELECT user_agent, session_id INTO v_ua, v_sess
  FROM public.audit_logs
  WHERE restaurant_id = v_rest_id AND action = 'CREDIT_NOTE'
  ORDER BY created_at DESC LIMIT 1;

  IF v_ua <> 'OrbitTestAgent/8.5' OR v_sess <> 'sess-v85-p2-test' THEN
    RAISE EXCEPTION 'AUD-04 FAIL: Expected user_agent=OrbitTestAgent/8.5 & session_id=sess-v85-p2-test, got ua=% sess=%', v_ua, v_sess;
  END IF;

  -- Verify semantic actions recorded
  SELECT count(*) INTO v_cnt FROM public.audit_logs
  WHERE restaurant_id = v_rest_id
    AND action IN ('DRAFT_CREATE', 'DRAFT_DELETE', 'DRAFT_CONFIRM', 'POST', 'CREDIT_NOTE', 'TRANSFER', 'SETTLE_COD', 'ROLE_CHANGE', 'SETTINGS_UPDATE');
  IF v_cnt < 9 THEN
    RAISE EXCEPTION 'AUD-04 FAIL: Missing expected semantic audit actions (found % rows)', v_cnt;
  END IF;

  -- Verify append-only immutability of audit_logs
  v_err_caught := false;
  BEGIN
    DELETE FROM public.audit_logs WHERE restaurant_id = v_rest_id;
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM ILIKE '%append-only%' THEN
      v_err_caught := true;
    END IF;
  END;
  IF NOT v_err_caught THEN
    RAISE EXCEPTION 'AUD-04 FAIL: audit_logs DELETE was NOT blocked!';
  END IF;

  RAISE NOTICE '[PASS] AUD-04: 7/7 tables audited, semantic actions + user_agent + session_id captured, append-only guard verified.';
END;
$$;
SQL

echo "=== ALL PHASE 2 (v8.5.0-P2) TESTS PASSED ==="
