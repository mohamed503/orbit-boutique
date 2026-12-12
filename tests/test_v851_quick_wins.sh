#!/usr/bin/env bash
# v8.5.1 Quick Wins regression suite (migrations 059, 061, 063)
#   F-05 cashier cannot override catalogue price on drafts; manager can (audited)
#   F-04 payment cannot be linked to a closed shift, including the race where
#        close_cashier_shift() commits while a sale is in flight
#   F-09 product_variants.price_extra is NUMERIC(15,3); v_ai_variants grant restored
#   F-14 (063) cashier order discount capped at an owner-set % (default 0); owner-only policy
#   F-15 (063) free-priced lines without variant_id need owner/manager; audited
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PG_BIN="${PG_BIN:-/usr/lib/postgresql/15/bin}"
PGDATA="$(mktemp -d /tmp/pg_v851_qw_XXXXXX)"
PGPORT=$((54320 + RANDOM % 1000))

cleanup() {
  if [ -d "$PGDATA" ]; then
    "$PG_BIN/pg_ctl" -D "$PGDATA" -m immediate stop >/dev/null 2>&1 || true
    rm -rf "$PGDATA"
  fi
}
trap cleanup EXIT

echo "=== [v8.5.1] Booting isolated PostgreSQL 15 on port $PGPORT ==="
"$PG_BIN/initdb" -D "$PGDATA" --auth=trust --username=postgres --encoding=UTF8 --locale=C >/dev/null
"$PG_BIN/pg_ctl" -D "$PGDATA" -o "-p $PGPORT -k /tmp -c listen_addresses=127.0.0.1" -l "$PGDATA/pg.log" start >/dev/null

PSQL="$PG_BIN/psql -h 127.0.0.1 -p $PGPORT -U postgres -v ON_ERROR_STOP=1 -q"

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

echo "=== Applying core.sql, store.sql, and all migrations ==="
$PSQL -f "$ROOT_DIR/supabase/core.sql" >/dev/null
$PSQL -f "$ROOT_DIR/supabase/store.sql" >/dev/null
for f in $(ls "$ROOT_DIR"/supabase/migrations/*.sql | sort); do
  $PSQL -f "$f" >/dev/null
done

echo "=== Verifying idempotency: re-applying 059 ==="
$PSQL -f "$ROOT_DIR/supabase/migrations/059_v851_quick_wins_price_shift_precision.sql" >/dev/null
echo "[PASS] Migration 059 idempotency verified."
$PSQL -f "$ROOT_DIR/supabase/migrations/061_v851_restore_orders_direct_write_guard.sql" >/dev/null
echo "[PASS] Migration 061 idempotency verified."
$PSQL -f "$ROOT_DIR/supabase/migrations/063_v851_cashier_discount_cap_and_custom_lines.sql" >/dev/null
echo "[PASS] Migration 063 idempotency verified."

echo "=== F-09: price_extra precision & AI view grant ==="
$PSQL -X << 'SQL'
DO $$
DECLARE
  v_type TEXT;
BEGIN
  SELECT format_type(a.atttypid, a.atttypmod) INTO v_type
  FROM pg_attribute a
  WHERE a.attrelid = 'public.product_variants'::regclass AND a.attname = 'price_extra';
  IF v_type <> 'numeric(15,3)' THEN
    RAISE EXCEPTION 'F-09 FAIL: product_variants.price_extra is %, expected numeric(15,3)', v_type;
  END IF;

  IF pg_get_functiondef('public.resolve_or_create_dynamic_variant(uuid,uuid[])'::regprocedure) ILIKE '%NUMERIC(10,2)%' THEN
    RAISE EXCEPTION 'F-09 FAIL: resolve_or_create_dynamic_variant still declares NUMERIC(10,2)';
  END IF;

  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'ai_readonly_executor')
     AND NOT has_table_privilege('ai_readonly_executor', 'public.v_ai_variants', 'SELECT') THEN
    RAISE EXCEPTION 'F-09 FAIL: ai_readonly_executor lost SELECT on v_ai_variants';
  END IF;

  IF has_table_privilege('authenticated', 'public.v_ai_variants', 'SELECT')
     OR has_table_privilege('anon', 'public.v_ai_variants', 'SELECT') THEN
    RAISE EXCEPTION 'F-09 FAIL: v_ai_variants exposed to anon/authenticated';
  END IF;

  RAISE NOTICE '[PASS] F-09: price_extra numeric(15,3), RPC 3dp, v_ai_variants grants correct.';
END;
$$;
SQL

echo "=== Seeding store, staff, catalogue, and shifts ==="
$PSQL -X << 'SQL'
CREATE TABLE public._qw_ids (k TEXT PRIMARY KEY, v UUID NOT NULL);

DO $$
DECLARE
  v_rest      UUID := gen_random_uuid();
  v_owner     UUID := gen_random_uuid();
  v_manager   UUID := gen_random_uuid();
  v_cashier   UUID := gen_random_uuid();
  v_cat       UUID;
  v_prod      UUID;
  v_var       UUID;
  v_tr_main   UUID;
  v_tr_drawer UUID;
  v_res       JSONB;
  v_draft     JSONB;
BEGIN
  INSERT INTO auth.users(id, email) VALUES
    (v_owner, 'owner@qw.ly'), (v_manager, 'manager@qw.ly'), (v_cashier, 'cashier@qw.ly');

  INSERT INTO public.restaurants (id, owner_id, name, slug, currency_code)
  VALUES (v_rest, v_owner, 'Orbit QW', 'orbit-qw-' || substr(v_rest::TEXT, 1, 6), 'LYD');

  INSERT INTO public.restaurant_staff (restaurant_id, user_id, role, display_name)
  VALUES (v_rest, v_owner, 'owner', 'المالك'),
         (v_rest, v_manager, 'manager', 'المدير'),
         (v_rest, v_cashier, 'cashier', 'الكاشير');

  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);
  PERFORM public.seed_default_coa(v_rest);
  PERFORM public.seed_default_treasuries_and_payment_methods(v_rest);
  SELECT id INTO v_tr_main   FROM public.treasuries WHERE restaurant_id = v_rest AND code = 'MAIN_CASH';
  SELECT id INTO v_tr_drawer FROM public.treasuries WHERE restaurant_id = v_rest AND code = 'POS_DRAWER';

  INSERT INTO public.categories (restaurant_id, name, sort_order) VALUES (v_rest, 'عباءات', 1) RETURNING id INTO v_cat;
  INSERT INTO public.products (restaurant_id, category_id, name, base_price) VALUES (v_rest, v_cat, 'عباءة', 100.000) RETURNING id INTO v_prod;
  INSERT INTO public.product_variants (restaurant_id, product_id, sku, size, color, price, stock_qty)
  VALUES (v_rest, v_prod, 'ABY-QW-M', 'M', 'أسود', 100.000, 0) RETURNING id INTO v_var;

  PERFORM public.post_opening_balances(
    v_rest, CURRENT_DATE, 500.000, 0,
    jsonb_build_array(jsonb_build_object('variant_id', v_var, 'qty', 20, 'unit_cost', 50.000)),
    'أرصدة افتتاحية QW', 'OPEN-BAL-QW'
  );

  -- A draft order whose id is reused as the FK target for raw payment inserts
  v_draft := public.create_draft_order(
    v_rest, jsonb_build_array(jsonb_build_object('variant_id', v_var, 'quantity', 1)),
    'زبونة', '0911111111', 'store_delivery', 'cash', 0, 0, ''
  );

  -- Shift 1: opened by cashier (will be closed sequentially)
  PERFORM set_config('request.jwt.claim.sub', v_cashier::text, true);
  v_res := public.open_cashier_shift(v_rest, 'كاشير', 0.000, v_tr_drawer, 'وردية 1', 'QW-OPEN-1');

  INSERT INTO public._qw_ids VALUES
    ('rest', v_rest), ('owner', v_owner), ('manager', v_manager), ('cashier', v_cashier),
    ('var', v_var), ('tr_main', v_tr_main), ('tr_drawer', v_tr_drawer),
    ('order', (v_draft->>'order_id')::UUID), ('shift1', (v_res->>'shift_id')::UUID);
END;
$$;
SQL

echo "=== F-05: catalogue price is authoritative on drafts ==="
$PSQL -X << 'SQL'
DO $$
DECLARE
  v_rest    UUID := (SELECT v FROM public._qw_ids WHERE k = 'rest');
  v_var     UUID := (SELECT v FROM public._qw_ids WHERE k = 'var');
  v_cashier UUID := (SELECT v FROM public._qw_ids WHERE k = 'cashier');
  v_manager UUID := (SELECT v FROM public._qw_ids WHERE k = 'manager');
  v_res     JSONB;
  v_caught  BOOLEAN := false;
  v_cnt     INTEGER;
BEGIN
  -- Cashier, price below catalogue -> rejected
  PERFORM set_config('request.jwt.claim.sub', v_cashier::text, true);
  BEGIN
    PERFORM public.create_draft_order(
      v_rest, jsonb_build_array(jsonb_build_object('variant_id', v_var, 'quantity', 1, 'unit_price', 0.001)),
      'زبونة', '0912222222', 'store_delivery', 'cash', 0, 0, '');
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM ILIKE '%PRICE_OVERRIDE_FORBIDDEN%' THEN v_caught := true; ELSE RAISE; END IF;
  END;
  IF NOT v_caught THEN
    RAISE EXCEPTION 'F-05 FAIL: cashier was allowed to sell at 0.001 instead of catalogue 100.000';
  END IF;

  -- Cashier, explicit catalogue price -> accepted
  v_res := public.create_draft_order(
    v_rest, jsonb_build_array(jsonb_build_object('variant_id', v_var, 'quantity', 2, 'unit_price', 100.000)),
    'زبونة', '0912222222', 'store_delivery', 'cash', 0, 0, '');
  IF (v_res->>'subtotal_amount')::NUMERIC <> 200.000 THEN
    RAISE EXCEPTION 'F-05 FAIL: cashier catalogue-price draft subtotal %, expected 200.000', v_res->>'subtotal_amount';
  END IF;

  -- Cashier, no unit_price -> catalogue price used
  v_res := public.create_draft_order(
    v_rest, jsonb_build_array(jsonb_build_object('variant_id', v_var, 'quantity', 1)),
    'زبونة', '0912222222', 'store_delivery', 'cash', 0, 0, '');
  IF (v_res->>'subtotal_amount')::NUMERIC <> 100.000 THEN
    RAISE EXCEPTION 'F-05 FAIL: missing unit_price did not fall back to catalogue (got %)', v_res->>'subtotal_amount';
  END IF;

  -- Manager override -> accepted and audited
  PERFORM set_config('request.jwt.claim.sub', v_manager::text, true);
  v_res := public.create_draft_order(
    v_rest, jsonb_build_array(jsonb_build_object('variant_id', v_var, 'quantity', 1, 'unit_price', 80.000)),
    'زبونة', '0913333333', 'store_delivery', 'cash', 0, 0, '');
  IF (v_res->>'subtotal_amount')::NUMERIC <> 80.000 THEN
    RAISE EXCEPTION 'F-05 FAIL: manager override not applied (got %)', v_res->>'subtotal_amount';
  END IF;

  SELECT count(*) INTO v_cnt
  FROM public.audit_logs
  WHERE restaurant_id = v_rest
    AND entity_id = (v_res->>'order_id')::UUID
    AND new_data ? 'price_overrides'
    AND jsonb_array_length(new_data->'price_overrides') = 1;
  IF v_cnt <> 1 THEN
    RAISE EXCEPTION 'F-05 FAIL: manager price override was not written to audit_logs (rows=%)', v_cnt;
  END IF;

  RAISE NOTICE '[PASS] F-05: cashier override blocked, catalogue fallback, manager override audited.';
END;
$$;
SQL

echo "=== [063] F-14: cashier discount cap (owner-set %) ==="
$PSQL -X << 'SQL'
DO $$
BEGIN
  IF has_column_privilege('authenticated', 'public.restaurants', 'cashier_max_discount_pct', 'UPDATE') THEN
    RAISE EXCEPTION 'F-14 FAIL: authenticated holds a direct UPDATE grant on cashier_max_discount_pct';
  END IF;
END;
$$;
-- Supabase may still grant table-wide privileges to "authenticated" (default
-- privileges); simulate that so the guard trigger itself is exercised below.
GRANT USAGE ON SCHEMA public TO authenticated;
GRANT SELECT, UPDATE ON public.restaurants TO authenticated;
DO $$
DECLARE
  v_rest    UUID := (SELECT v FROM public._qw_ids WHERE k = 'rest');
  v_var     UUID := (SELECT v FROM public._qw_ids WHERE k = 'var');
  v_owner   UUID := (SELECT v FROM public._qw_ids WHERE k = 'owner');
  v_cashier UUID := (SELECT v FROM public._qw_ids WHERE k = 'cashier');
  v_manager UUID := (SELECT v FROM public._qw_ids WHERE k = 'manager');
  v_items   JSONB := jsonb_build_array(jsonb_build_object('variant_id', v_var, 'quantity', 2));  -- subtotal 200.000
  v_res     JSONB;
  v_err     TEXT;
  v_rows    INTEGER;
  v_cnt     INTEGER;
BEGIN
  -- Column privileges: staff can read the cap, the storefront cannot; nobody gets a direct UPDATE grant
  IF NOT has_column_privilege('authenticated', 'public.restaurants', 'cashier_max_discount_pct', 'SELECT')
     OR has_column_privilege('anon', 'public.restaurants', 'cashier_max_discount_pct', 'SELECT') THEN
    RAISE EXCEPTION 'F-14 FAIL: cashier_max_discount_pct SELECT grants wrong (staff yes, anon no)';
  END IF;

  -- Default cap is 0 %: a cashier cannot give any discount
  IF (SELECT cashier_max_discount_pct FROM public.restaurants WHERE id = v_rest) <> 0 THEN
    RAISE EXCEPTION 'F-14 FAIL: default cashier_max_discount_pct is not 0';
  END IF;
  PERFORM set_config('request.jwt.claim.sub', v_cashier::text, true);
  v_err := '';
  BEGIN
    PERFORM public.create_draft_order(v_rest, v_items, 'زبونة', '0914444444', 'store_delivery', 'cash', 0, 0.001, '');
  EXCEPTION WHEN OTHERS THEN v_err := SQLERRM;
  END;
  IF v_err NOT LIKE 'DISCOUNT_LIMIT_EXCEEDED%' THEN
    RAISE EXCEPTION 'F-14 FAIL: cashier discount 0.001 with a 0%% cap was not rejected (err=%)', v_err;
  END IF;

  -- Cashier and manager cannot change the cap through the RPC
  FOREACH v_err IN ARRAY ARRAY[v_cashier::text, v_manager::text] LOOP
    PERFORM set_config('request.jwt.claim.sub', v_err, true);
    BEGIN
      PERFORM public.set_cashier_discount_policy(v_rest, 50);
      RAISE EXCEPTION 'F-14 FAIL: non-owner % changed the discount cap via RPC', v_err;
    EXCEPTION WHEN OTHERS THEN
      IF SQLERRM NOT LIKE 'DISCOUNT_POLICY_OWNER_ONLY%' THEN RAISE; END IF;
    END;
  END LOOP;

  -- Manager cannot raise it with a direct REST update either (RLS lets managers update restaurants)
  PERFORM set_config('request.jwt.claim.sub', v_manager::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
  v_err := '';
  BEGIN
    SET LOCAL ROLE authenticated;
    UPDATE public.restaurants SET cashier_max_discount_pct = 100 WHERE id = v_rest;
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    RESET ROLE;
    IF v_rows = 0 THEN
      RAISE EXCEPTION 'F-14 FAIL: test setup — manager could not see the store row (RLS), statement proved nothing';
    END IF;
  EXCEPTION WHEN OTHERS THEN v_err := SQLERRM; RESET ROLE;
  END;
  IF v_err NOT LIKE 'DISCOUNT_POLICY_OWNER_ONLY%' THEN
    RAISE EXCEPTION 'F-14 FAIL: manager raised the cap with a direct update (err=%)', v_err;
  END IF;
  -- ...while other store settings stay editable by the manager
  v_err := '';
  BEGIN
    SET LOCAL ROLE authenticated;
    UPDATE public.restaurants SET phone = '0910000000' WHERE id = v_rest;
    RESET ROLE;
  EXCEPTION WHEN OTHERS THEN v_err := SQLERRM; RESET ROLE;
  END;
  IF v_err <> '' THEN
    RAISE EXCEPTION 'F-14 FAIL: guard blocked an unrelated settings update by the manager (err=%)', v_err;
  END IF;

  -- Owner: out-of-range value rejected, 10 % accepted and audited
  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);
  BEGIN
    PERFORM public.set_cashier_discount_policy(v_rest, 150);
    RAISE EXCEPTION 'F-14 FAIL: cap of 150%% was accepted';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE 'INVALID_DISCOUNT_PCT%' THEN RAISE; END IF;
  END;
  v_res := public.set_cashier_discount_policy(v_rest, 10);
  IF (v_res->>'cashier_max_discount_pct')::NUMERIC <> 10 THEN
    RAISE EXCEPTION 'F-14 FAIL: owner could not set the cap (%)', v_res;
  END IF;
  SELECT count(*) INTO v_cnt
  FROM public.audit_logs
  WHERE restaurant_id = v_rest AND entity_table = 'restaurants' AND action = 'SETTINGS_UPDATE'
    AND (new_data->>'cashier_max_discount_pct')::NUMERIC = 10
    AND (old_data->>'cashier_max_discount_pct')::NUMERIC = 0;
  IF v_cnt <> 1 THEN
    RAISE EXCEPTION 'F-14 FAIL: cap change was not written to audit_logs (rows=%)', v_cnt;
  END IF;

  -- Cashier: exactly 10 % of 200.000 (20.000) is allowed and audited; 20.001 is not
  PERFORM set_config('request.jwt.claim.sub', v_cashier::text, true);
  v_res := public.create_draft_order(v_rest, v_items, 'زبونة', '0914444444', 'store_delivery', 'cash', 0, 20.000, '');
  IF (v_res->>'discount_amount')::NUMERIC <> 20.000 OR (v_res->>'total_amount')::NUMERIC <> 180.000 THEN
    RAISE EXCEPTION 'F-14 FAIL: in-cap cashier discount not applied (%)', v_res;
  END IF;
  SELECT count(*) INTO v_cnt
  FROM public.audit_logs
  WHERE entity_id = (v_res->>'order_id')::UUID AND action = 'DRAFT_CREATE'
    AND (new_data->>'discount_amount')::NUMERIC = 20.000
    AND (new_data->>'discount_above_cashier_cap')::BOOLEAN = false;
  IF v_cnt <> 1 THEN
    RAISE EXCEPTION 'F-14 FAIL: cashier discount was not audited (rows=%)', v_cnt;
  END IF;

  v_err := '';
  BEGIN
    PERFORM public.create_draft_order(v_rest, v_items, 'زبونة', '0914444444', 'store_delivery', 'cash', 0, 20.001, '');
  EXCEPTION WHEN OTHERS THEN v_err := SQLERRM;
  END;
  IF v_err NOT LIKE 'DISCOUNT_LIMIT_EXCEEDED%' OR v_err NOT LIKE '%10%' THEN
    RAISE EXCEPTION 'F-14 FAIL: cashier discount 20.001 over a 10%% cap was not rejected clearly (err=%)', v_err;
  END IF;

  -- A discount larger than the subtotal is clamped first, then still capped
  v_err := '';
  BEGIN
    PERFORM public.create_draft_order(v_rest, v_items, 'زبونة', '0914444444', 'store_delivery', 'cash', 0, 999999, '');
  EXCEPTION WHEN OTHERS THEN v_err := SQLERRM;
  END;
  IF v_err NOT LIKE 'DISCOUNT_LIMIT_EXCEEDED%' THEN
    RAISE EXCEPTION 'F-14 FAIL: oversized cashier discount was not rejected (err=%)', v_err;
  END IF;

  -- Manager may exceed the cap; it is audited as above-cap
  PERFORM set_config('request.jwt.claim.sub', v_manager::text, true);
  v_res := public.create_draft_order(v_rest, v_items, 'زبونة', '0914444444', 'store_delivery', 'cash', 0, 50.000, '');
  IF (v_res->>'discount_amount')::NUMERIC <> 50.000 THEN
    RAISE EXCEPTION 'F-14 FAIL: manager discount not applied (%)', v_res;
  END IF;
  SELECT count(*) INTO v_cnt
  FROM public.audit_logs
  WHERE entity_id = (v_res->>'order_id')::UUID AND action = 'DRAFT_CREATE'
    AND (new_data->>'discount_above_cashier_cap')::BOOLEAN = true;
  IF v_cnt <> 1 THEN
    RAISE EXCEPTION 'F-14 FAIL: manager above-cap discount not audited as such (rows=%)', v_cnt;
  END IF;

  -- Trusted server call (auth.uid() IS NULL) is not capped
  PERFORM set_config('request.jwt.claim.sub', '', true);
  v_res := public.create_draft_order(v_rest, v_items, 'زبونة', '0914444444', 'store_delivery', 'cash', 0, 100.000, '');
  IF (v_res->>'discount_amount')::NUMERIC <> 100.000 THEN
    RAISE EXCEPTION 'F-14 FAIL: server-side discount not applied (%)', v_res;
  END IF;

  RAISE NOTICE '[PASS] F-14: default 0%% cap, owner-only policy (RPC + direct update), in-cap allowed and audited, over-cap rejected, manager/server uncapped.';
END;
$$;
SQL

echo "=== [063] F-15: free-priced custom lines need owner/manager ==="
$PSQL -X << 'SQL'
DO $$
DECLARE
  v_rest    UUID := (SELECT v FROM public._qw_ids WHERE k = 'rest');
  v_var     UUID := (SELECT v FROM public._qw_ids WHERE k = 'var');
  v_cashier UUID := (SELECT v FROM public._qw_ids WHERE k = 'cashier');
  v_manager UUID := (SELECT v FROM public._qw_ids WHERE k = 'manager');
  v_custom  JSONB := jsonb_build_array(
    jsonb_build_object('variant_id', v_var, 'quantity', 1),
    jsonb_build_object('dish_name', 'تعديل مقاس', 'unit_price', 35.000, 'quantity', 1));
  v_res     JSONB;
  v_err     TEXT := '';
  v_cnt     INTEGER;
BEGIN
  -- Cashier: rejected, whatever the price (even 0)
  PERFORM set_config('request.jwt.claim.sub', v_cashier::text, true);
  BEGIN
    PERFORM public.create_draft_order(v_rest, v_custom, 'زبونة', '0915555555', 'store_delivery', 'cash', 0, 0, '');
  EXCEPTION WHEN OTHERS THEN v_err := SQLERRM;
  END;
  IF v_err NOT LIKE 'CUSTOM_LINE_FORBIDDEN%' THEN
    RAISE EXCEPTION 'F-15 FAIL: cashier added a free-priced custom line (err=%)', v_err;
  END IF;
  v_err := '';
  BEGIN
    PERFORM public.create_draft_order(v_rest,
      jsonb_build_array(jsonb_build_object('dish_name', 'هدية', 'unit_price', 0, 'quantity', 1)),
      'زبونة', '0915555555', 'store_delivery', 'cash', 0, 0, '');
  EXCEPTION WHEN OTHERS THEN v_err := SQLERRM;
  END;
  IF v_err NOT LIKE 'CUSTOM_LINE_FORBIDDEN%' THEN
    RAISE EXCEPTION 'F-15 FAIL: cashier added a zero-priced custom line (err=%)', v_err;
  END IF;
  IF EXISTS (SELECT 1 FROM public.orders WHERE restaurant_id = v_rest AND customer_phone = '0915555555') THEN
    RAISE EXCEPTION 'F-15 FAIL: rejected custom-line draft left an order row behind';
  END IF;

  -- Manager: accepted, priced as entered, audited
  PERFORM set_config('request.jwt.claim.sub', v_manager::text, true);
  v_res := public.create_draft_order(v_rest, v_custom, 'زبونة', '0915555555', 'store_delivery', 'cash', 0, 0, '');
  IF (v_res->>'subtotal_amount')::NUMERIC <> 135.000 THEN
    RAISE EXCEPTION 'F-15 FAIL: manager custom line subtotal %, expected 135.000', v_res->>'subtotal_amount';
  END IF;
  SELECT count(*) INTO v_cnt
  FROM public.audit_logs
  WHERE entity_id = (v_res->>'order_id')::UUID AND action = 'DRAFT_CREATE'
    AND jsonb_array_length(new_data->'custom_lines') = 1
    AND (new_data->'custom_lines'->0->>'unit_price')::NUMERIC = 35.000;
  IF v_cnt <> 1 THEN
    RAISE EXCEPTION 'F-15 FAIL: manager custom line was not audited (rows=%)', v_cnt;
  END IF;

  -- Trusted server call: accepted and audited
  PERFORM set_config('request.jwt.claim.sub', '', true);
  v_res := public.create_draft_order(v_rest, v_custom, 'زبونة', '0915555555', 'store_delivery', 'cash', 0, 0, '');
  SELECT count(*) INTO v_cnt
  FROM public.audit_logs
  WHERE entity_id = (v_res->>'order_id')::UUID AND action = 'DRAFT_CREATE'
    AND jsonb_array_length(new_data->'custom_lines') = 1;
  IF v_cnt <> 1 THEN
    RAISE EXCEPTION 'F-15 FAIL: server-side custom line was not audited (rows=%)', v_cnt;
  END IF;

  RAISE NOTICE '[PASS] F-15: cashier custom lines blocked (any price); manager and server calls allowed and audited.';
END;
$$;
SQL

echo "=== F-04 (sequential): payment into a closed shift is rejected ==="
$PSQL -X << 'SQL'
DO $$
DECLARE
  v_rest    UUID := (SELECT v FROM public._qw_ids WHERE k = 'rest');
  v_cashier UUID := (SELECT v FROM public._qw_ids WHERE k = 'cashier');
  v_shift   UUID := (SELECT v FROM public._qw_ids WHERE k = 'shift1');
  v_order   UUID := (SELECT v FROM public._qw_ids WHERE k = 'order');
  v_tr_main UUID := (SELECT v FROM public._qw_ids WHERE k = 'tr_main');
  v_gl      UUID;
  v_caught  BOOLEAN := false;
BEGIN
  SELECT gl_account_id INTO v_gl FROM public.treasuries WHERE id = (SELECT v FROM public._qw_ids WHERE k = 'tr_drawer');

  PERFORM set_config('request.jwt.claim.sub', v_cashier::text, true);
  PERFORM public.close_cashier_shift(v_shift, 0.000, 0.000, v_tr_main, CURRENT_DATE, 'مدير', 'إغلاق', 'QW-CLOSE-1');

  BEGIN
    INSERT INTO public.order_payments (restaurant_id, order_id, shift_id, line_no, payment_method, gl_account_id, gross_amount, net_amount)
    VALUES (v_rest, v_order, v_shift, 1, 'cash', v_gl, 10.000, 10.000);
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM ILIKE '%SHIFT_NOT_OPEN%' THEN v_caught := true; ELSE RAISE; END IF;
  END;
  IF NOT v_caught THEN
    RAISE EXCEPTION 'F-04 FAIL: order_payments row was linked to a closed shift';
  END IF;

  RAISE NOTICE '[PASS] F-04 (sequential): closed shift rejects payment linkage.';
END;
$$;
SQL

echo "=== F-04 (concurrent): sale racing close_cashier_shift ==="
# Open shift 2
$PSQL -X << 'SQL'
DO $$
DECLARE
  v_res JSONB;
BEGIN
  PERFORM set_config('request.jwt.claim.sub', (SELECT v FROM public._qw_ids WHERE k = 'cashier')::text, true);
  v_res := public.open_cashier_shift(
    (SELECT v FROM public._qw_ids WHERE k = 'rest'), 'كاشير', 0.000,
    (SELECT v FROM public._qw_ids WHERE k = 'tr_drawer'), 'وردية 2', 'QW-OPEN-2');
  INSERT INTO public._qw_ids VALUES ('shift2', (v_res->>'shift_id')::UUID);
END;
$$;
SQL

# Session A: close shift 2 and hold the transaction open for 3 s
$PSQL -X << 'SQL' &
BEGIN;
SELECT set_config('request.jwt.claim.sub', (SELECT v FROM public._qw_ids WHERE k = 'cashier')::text, true);
SELECT public.close_cashier_shift(
  (SELECT v FROM public._qw_ids WHERE k = 'shift2'), 0.000, 0.000,
  (SELECT v FROM public._qw_ids WHERE k = 'tr_main'), CURRENT_DATE, 'مدير', 'إغلاق متزامن', 'QW-CLOSE-2');
SELECT pg_sleep(3);
COMMIT;
SQL
CLOSE_PID=$!

sleep 1

# Session B: link a payment to shift 2 while A is still in flight -> must block, then fail
set +e
RACE_OUT=$($PSQL -X 2>&1 << 'SQL'
INSERT INTO public.order_payments (restaurant_id, order_id, shift_id, line_no, payment_method, gl_account_id, gross_amount, net_amount)
SELECT (SELECT v FROM public._qw_ids WHERE k = 'rest'),
       (SELECT v FROM public._qw_ids WHERE k = 'order'),
       (SELECT v FROM public._qw_ids WHERE k = 'shift2'),
       2, 'cash',
       (SELECT gl_account_id FROM public.treasuries WHERE id = (SELECT v FROM public._qw_ids WHERE k = 'tr_drawer')),
       25.000, 25.000;
SQL
)
RACE_RC=$?
set -e
wait "$CLOSE_PID"

if [ "$RACE_RC" -eq 0 ] || ! echo "$RACE_OUT" | grep -q "SHIFT_NOT_OPEN"; then
  echo "F-04 FAIL: concurrent payment was not rejected after shift close committed"
  echo "$RACE_OUT"
  exit 1
fi

$PSQL -X << 'SQL'
DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM public.order_payments
    WHERE shift_id = (SELECT v FROM public._qw_ids WHERE k = 'shift2')
  ) THEN
    RAISE EXCEPTION 'F-04 FAIL: a payment row exists on closed shift 2';
  END IF;
  RAISE NOTICE '[PASS] F-04 (concurrent): in-flight payment blocked until close committed, then rejected.';
END;
$$;
SQL

echo "=== [061] AUD-05 direct-write guard on public.orders (manager via REST role) ==="
$PSQL -X << 'SQL'
-- Supabase grants table privileges on public tables to "authenticated" by default
-- (RLS then decides). Mirror that here, otherwise the statements below would fail
-- with "permission denied" before ever reaching the trigger under test.
GRANT USAGE ON SCHEMA public TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.orders TO authenticated;
DO $$
DECLARE
  v_rest    UUID := (SELECT v FROM public._qw_ids WHERE k = 'rest');
  v_manager UUID := (SELECT v FROM public._qw_ids WHERE k = 'manager');
  v_order   UUID := (SELECT v FROM public._qw_ids WHERE k = 'order');
  v_err     TEXT;
  v_rows    INTEGER;

  -- Runs one statement as the PostgREST "authenticated" role with the manager's JWT
  -- and returns the error text ('' when it succeeded).
BEGIN
  IF (SELECT tgtype & 4 FROM pg_trigger WHERE tgname = 'trg_orders_posted_invoice_guard') = 0 THEN
    RAISE EXCEPTION '061 FAIL: trg_orders_posted_invoice_guard does not fire on INSERT';
  END IF;
  IF (SELECT prosecdef FROM pg_proc WHERE oid = 'public.guard_posted_order_invoice()'::regprocedure) THEN
    RAISE EXCEPTION '061 FAIL: guard_posted_order_invoice must be SECURITY INVOKER (it checks current_user)';
  END IF;

  PERFORM set_config('request.jwt.claim.sub', v_manager::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);

  -- 1. Forged "delivered + paid" order inserted directly
  v_err := '';
  BEGIN
    SET LOCAL ROLE authenticated;
    INSERT INTO public.orders (
      restaurant_id, service_date, display_number, cycle_number, tracking_code,
      order_type, source_channel, customer_name, customer_phone,
      payment_method, payment_status, status, subtotal_amount, delivery_fee, total_amount
    ) VALUES (
      v_rest, current_date, 9999, 1, 'QW-FORGED', 'store_delivery', 'storefront',
      'مزوّر', '0910009999', 'cash', 'paid', 'delivered', 0.001, 0, 0.001
    );
    RESET ROLE;
  EXCEPTION WHEN OTHERS THEN v_err := SQLERRM; RESET ROLE;
  END;
  IF v_err NOT LIKE 'DIRECT_ORDER_INSERT_FORBIDDEN%' THEN
    RAISE EXCEPTION '061 FAIL: direct INSERT into orders was not blocked (err=%)', v_err;
  END IF;

  -- 2. Restored (034) and new columns: each direct change must be rejected
  DECLARE
    v_stmt TEXT;
  BEGIN
    FOREACH v_stmt IN ARRAY ARRAY[
      'UPDATE public.orders SET payment_status = ''paid'' WHERE id = $1',
      'UPDATE public.orders SET payment_method = ''bank_transfer'' WHERE id = $1',
      'UPDATE public.orders SET courier_id = gen_random_uuid() WHERE id = $1',
      'UPDATE public.orders SET deposit_stock_reserved = NOT COALESCE(deposit_stock_reserved, false) WHERE id = $1',
      'UPDATE public.orders SET display_number = 4242 WHERE id = $1',
      'UPDATE public.orders SET ar_paid_amount = ar_paid_amount + 1 WHERE id = $1',
      'UPDATE public.orders SET ar_balance_due = ar_balance_due + 1 WHERE id = $1'
    ] LOOP
      v_err := '';
      BEGIN
        SET LOCAL ROLE authenticated;
        EXECUTE v_stmt USING v_order;
        GET DIAGNOSTICS v_rows = ROW_COUNT;
        RESET ROLE;
        IF v_rows = 0 THEN
          RAISE EXCEPTION '061 FAIL: test setup — manager could not see the order (RLS), statement proved nothing: %', v_stmt;
        END IF;
      EXCEPTION WHEN OTHERS THEN v_err := SQLERRM; RESET ROLE;
      END;
      IF v_err NOT LIKE 'DIRECT_ORDER_FINANCIAL_UPDATE_FORBIDDEN%' THEN
        RAISE EXCEPTION '061 FAIL: direct change was not blocked: % (err=%)', v_stmt, v_err;
      END IF;
    END LOOP;
  END;

  -- 3. A harmless column is still editable directly (guard is targeted, not a blanket ban)
  v_err := '';
  BEGIN
    SET LOCAL ROLE authenticated;
    UPDATE public.orders SET general_notes = 'ملاحظة داخلية' WHERE id = v_order;
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    RESET ROLE;
  EXCEPTION WHEN OTHERS THEN v_err := SQLERRM; RESET ROLE;
  END;
  IF v_err <> '' OR v_rows <> 1 THEN
    RAISE EXCEPTION '061 FAIL: harmless general_notes update was blocked (rows=%, err=%)', v_rows, v_err;
  END IF;

  RAISE NOTICE '[PASS] 061: direct INSERT and 7 direct payment/courier/sequence/AR changes blocked for managers; notes still editable.';
END;
$$;
SQL

$PSQL -X << 'SQL'
DROP TABLE public._qw_ids;
SQL

echo "=== [v8.5.1] Quick Wins suite: ALL PASS ==="
