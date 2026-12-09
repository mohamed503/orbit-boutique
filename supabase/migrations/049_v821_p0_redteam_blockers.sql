-- ============================================================================
-- Migration 049: v8.2.1-P0 — Red-Team Blockers Remediation (RT-01, RT-02, RT-04)
-- ============================================================================
-- Guardrails:
--   1. Append-only & 100% idempotent (001..048 untouched).
--   2. RT-01: Replace regex-only SQL sandboxing in run_ai_readonly_report with
--      a dedicated restricted NOLOGIN role (`ai_readonly_executor`) granted
--      SELECT exclusively on public.v_ai_* views + blocklist defense-in-depth.
--   3. RT-02: Add 'executing' state to ai_action_proposals.status CHECK
--      constraint to support atomic pre-execution claiming (prevents TOCTOU).
--   4. RT-04: Fix close_cashier_shift SQLSTATE 55000 crash on zero sweep
--      (use v_sweep_tr_dest instead of unassigned v_sweep_tr_rec.id) and
--      compute v_cash_refunds from returns + customer_wallet_transactions.
-- ============================================================================

BEGIN;

-- ============================================================================
-- PART 1 (RT-01): Dedicated Restricted Role for AI Read-Only SQL Reports
-- ============================================================================
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'ai_readonly_executor') THEN
    CREATE ROLE ai_readonly_executor NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT;
  END IF;
END
$$;

-- Ensure current migration/function owner can SET LOCAL ROLE ai_readonly_executor
DO $$
BEGIN
  EXECUTE format('GRANT ai_readonly_executor TO %I', current_user);
EXCEPTION WHEN OTHERS THEN
  -- Ignore if already superuser or granted
  NULL;
END
$$;

REVOKE ALL ON SCHEMA public FROM ai_readonly_executor;
GRANT USAGE ON SCHEMA public TO ai_readonly_executor;
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM ai_readonly_executor;

GRANT SELECT ON
  public.v_ai_accounts,
  public.v_ai_journal_entries,
  public.v_ai_journal_lines,
  public.v_ai_orders,
  public.v_ai_order_items,
  public.v_ai_products,
  public.v_ai_variants,
  public.v_ai_suppliers,
  public.v_ai_purchases,
  public.v_ai_expenses,
  public.v_ai_returns,
  public.v_ai_couriers
TO ai_readonly_executor;

-- Dedicated inner executor owned by ai_readonly_executor (PostgreSQL forbids
-- SET LOCAL ROLE inside SECURITY DEFINER, so delegating EXECUTE to a
-- SECURITY DEFINER helper owned by ai_readonly_executor enforces kernel RBAC).
CREATE OR REPLACE FUNCTION public._exec_ai_readonly_sql(p_wrapped_sql TEXT)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_result JSONB;
BEGIN
  EXECUTE p_wrapped_sql INTO v_result;
  RETURN COALESCE(v_result, '[]'::jsonb);
END;
$$;

ALTER FUNCTION public._exec_ai_readonly_sql(TEXT) OWNER TO ai_readonly_executor;
REVOKE ALL ON FUNCTION public._exec_ai_readonly_sql(TEXT) FROM PUBLIC, anon, authenticated;
DO $$
BEGIN
  EXECUTE format('GRANT EXECUTE ON FUNCTION public._exec_ai_readonly_sql(TEXT) TO %I', current_user);
END
$$;

CREATE OR REPLACE FUNCTION public.run_ai_readonly_report(
  p_restaurant_id UUID,
  p_sql           TEXT,
  p_max_rows      INTEGER DEFAULT 200
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_limit         INTEGER;
  v_sql           TEXT;
  v_clean         TEXT;
  v_scan_from     TEXT;
  v_cte_names     TEXT[] := ARRAY[]::TEXT[];
  v_match         TEXT[];
  v_schema_name   TEXT;
  v_rel_name      TEXT;
  v_wrapped       TEXT;
  v_rows          JSONB := '[]'::jsonb;
  v_row_count     INTEGER := 0;
  v_truncated     BOOLEAN := false;
BEGIN
  IF p_restaurant_id IS NULL THEN
    RAISE EXCEPTION 'INVALID_RESTAURANT_ID: معرف المتجر مطلوب';
  END IF;

  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: صلاحية التقارير الذكية مقتصرة على المالك والمدير فقط';
  END IF;

  v_limit := LEAST(GREATEST(COALESCE(p_max_rows, 200), 1), 500);
  v_sql := btrim(COALESCE(p_sql, ''));

  IF char_length(v_sql) = 0 OR char_length(v_sql) > 8000 THEN
    RAISE EXCEPTION 'UNSAFE_SQL: استعلام فارغ أو يتجاوز الحد المسموح';
  END IF;

  IF NOT (v_sql ~* '^(select|with)\M') THEN
    RAISE EXCEPTION 'UNSAFE_SQL: يُسمح باستعلامات SELECT أو WITH فقط';
  END IF;

  IF v_sql ~ '(;|--|/\*|\*/|\\|\$)' THEN
    RAISE EXCEPTION 'UNSAFE_SQL: تم رفض رموز غير مسموح بها في الاستعلام';
  END IF;

  v_clean := regexp_replace(v_sql, '''([^'']|'''')*''', '''''', 'g');

  IF v_clean ~* '\m(insert|update|delete|drop|alter|truncate|grant|revoke|copy|create|replace|do|call|execute|set|reset|lock|vacuum|analyze|explain|listen|notify|prepare|deallocate|discard|security|definer|into|set_config|current_setting|pg_sleep|pg_read_file|pg_ls_dir|lo_import|lo_export|dblink)\M' THEN
    RAISE EXCEPTION 'UNSAFE_SQL_KEYWORD: تم رفض كلمة محظورة في استعلام القراءة فقط';
  END IF;

  IF v_clean ~* '\mfor\s+(update|share|no\s+key\s+update|key\s+share)\M' THEN
    RAISE EXCEPTION 'UNSAFE_SQL_LOCK: لا يُسمح بأقفال الصفوف في التقارير';
  END IF;

  -- Defense-in-depth blocklist (includes restaurant_marketing_secrets)
  IF v_clean ~* '\m(auth|pg_catalog|information_schema|storage|extensions|vault|realtime|supabase_functions)\s*\.'
     OR v_clean ~* '\mpg_[a-z0-9_]*'
     OR v_clean ~* '\m(ai_provider_settings|ai_action_proposals|ai_action_logs|restaurant_staff|courier_sessions|audit_logs|restaurant_marketing_secrets)\M' THEN
    RAISE EXCEPTION 'UNSAFE_SQL_SOURCE: الوصول إلى جداول النظام أو الجداول الحساسة محظور';
  END IF;

  IF replace(v_clean, '"', '') ~* '\mpublic\s*\.\s*(?!v_ai_)' THEN
    RAISE EXCEPTION 'UNSAFE_SQL_SOURCE: يُسمح بالاستعلام من عروض v_ai_* فقط';
  END IF;

  FOR v_match IN
    SELECT regexp_matches(
      replace(v_clean, '"', ''),
      '(?:with\s+(?:recursive\s+)?|,)\s*([a-z_][a-z0-9_]*)\s*(?:\([^)]*\))?\s*as\s*(?:(?:not\s+)?materialized\s+)?\(',
      'gi'
    )
  LOOP
    v_cte_names := array_append(v_cte_names, lower(v_match[1]));
  END LOOP;

  v_scan_from := replace(v_clean, '"', '');
  v_scan_from := regexp_replace(v_scan_from, '\m(extract|trim|substring)\s*\([^()]*\)', '\1()', 'gi');

  IF v_scan_from ~* '\mfrom\s+(?:public\s*\.\s*)?[a-z_][a-z0-9_]*(?:\s+(?:as\s+)?[a-z_][a-z0-9_]*)?\s*,' THEN
    RAISE EXCEPTION 'UNSAFE_SQL_JOIN: يُرجى استخدام JOIN الصريح مع عروض v_ai_* فقط';
  END IF;

  FOR v_match IN
    SELECT regexp_matches(
      v_scan_from,
      '\m(?:from|join)\s+(?:lateral\s+)?(?:([a-z_][a-z0-9_]*)\s*\.\s*)?([a-z_][a-z0-9_]*)',
      'gi'
    )
  LOOP
    v_schema_name := lower(COALESCE(v_match[1], ''));
    v_rel_name    := lower(COALESCE(v_match[2], ''));

    IF v_schema_name <> '' AND v_schema_name <> 'public' THEN
      RAISE EXCEPTION 'UNSAFE_SQL_SCHEMA: المخطط (%) غير مسموح به', v_schema_name;
    END IF;

    IF NOT (v_rel_name ~ '^v_ai_[a-z_]+$' OR (v_schema_name = '' AND v_rel_name = ANY(v_cte_names))) THEN
      RAISE EXCEPTION 'UNSAFE_SQL_RELATION: الجدول أو العرض (%) غير مسموح به — يُسمح بعروض v_ai_* فقط', v_rel_name;
    END IF;
  END LOOP;

  -- Enforce tenant isolation GUC, 3000ms statement timeout, read-only guard,
  -- AND kernel-level PostgreSQL RBAC via SET LOCAL ROLE ai_readonly_executor
  PERFORM set_config('app.ai_restaurant_id', p_restaurant_id::text, true);
  PERFORM set_config('statement_timeout', '3000ms', true);
  PERFORM set_config('default_transaction_read_only', 'on', true);
  IF pg_current_xact_id_if_assigned() IS NULL THEN
    PERFORM set_config('transaction_read_only', 'on', true);
  END IF;

  v_wrapped := format(
    'SELECT COALESCE(jsonb_agg(to_jsonb(q)), ''[]''::jsonb) FROM (SELECT * FROM (%s) _ai_sub LIMIT %s) q',
    v_sql,
    v_limit + 1
  );

  -- Execute dynamic SQL inside kernel-isolated ai_readonly_executor helper
  v_rows := public._exec_ai_readonly_sql(v_wrapped);

  v_rows := COALESCE(v_rows, '[]'::jsonb);

  IF jsonb_array_length(v_rows) > v_limit THEN
    v_truncated := true;
    SELECT COALESCE(jsonb_agg(elem ORDER BY ord), '[]'::jsonb)
    INTO v_rows
    FROM (
      SELECT elem, ord
      FROM jsonb_array_elements(v_rows) WITH ORDINALITY AS t(elem, ord)
      WHERE ord <= v_limit
    ) s;
  END IF;

  v_row_count := jsonb_array_length(v_rows);

  RETURN jsonb_build_object(
    'ok', true,
    'rows', v_rows,
    'row_count', v_row_count,
    'truncated', v_truncated
  );
END;
$$;

REVOKE ALL ON FUNCTION public.run_ai_readonly_report(UUID, TEXT, INTEGER) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.run_ai_readonly_report(UUID, TEXT, INTEGER) TO authenticated;

-- ============================================================================
-- PART 2 (RT-02): Allow 'executing' state on ai_action_proposals for Atomic Claim
-- ============================================================================
DO $$
DECLARE
  v_con_name TEXT;
BEGIN
  FOR v_con_name IN
    SELECT c.conname
    FROM pg_constraint c
    WHERE c.conrelid = 'public.ai_action_proposals'::regclass
      AND c.contype = 'c'
      AND pg_get_constraintdef(c.oid) ILIKE '%status%'
  LOOP
    EXECUTE format('ALTER TABLE public.ai_action_proposals DROP CONSTRAINT IF EXISTS %I', v_con_name);
  END LOOP;

  ALTER TABLE public.ai_action_proposals
    ADD CONSTRAINT chk_ai_action_proposals_status
    CHECK (status IN ('pending', 'executing', 'executed', 'cancelled', 'expired', 'failed'));
END
$$;

-- ============================================================================
-- PART 3 (RT-04): Fix close_cashier_shift (SQLSTATE 55000 + v_cash_refunds)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.close_cashier_shift(
  p_shift_id               UUID,
  p_counted_cash           NUMERIC,
  p_closing_float_retained NUMERIC DEFAULT 0,
  p_sweep_treasury_id      UUID    DEFAULT NULL,
  p_closing_date           DATE    DEFAULT NULL,
  p_received_by_name       TEXT    DEFAULT '',
  p_notes                  TEXT    DEFAULT '',
  p_idempotency_key        TEXT    DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_shift            RECORD;
  v_drawer           RECORD;
  v_sweep_tr_rec     RECORD;
  v_sweep_tr_dest    UUID := NULL;
  v_counted          NUMERIC(15,3) := ROUND(COALESCE(p_counted_cash, -1), 3);
  v_retained         NUMERIC(15,3) := ROUND(COALESCE(p_closing_float_retained, 0), 3);
  v_close_date       DATE := COALESCE(p_closing_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_idem             TEXT := NULLIF(btrim(COALESCE(p_idempotency_key, '')), '');
  v_cash_sales       NUMERIC(15,3) := 0;
  v_non_cash_sales   NUMERIC(15,3) := 0;
  v_ar_cash          NUMERIC(15,3) := 0;
  v_ret_cash_refunds NUMERIC(15,3) := 0;
  v_wlt_cash_refunds NUMERIC(15,3) := 0;
  v_cash_refunds     NUMERIC(15,3) := 0;
  v_expected_cash    NUMERIC(15,3) := 0;
  v_variance         NUMERIC(15,3) := 0;
  v_abs_var          NUMERIC(15,3) := 0;
  v_sweep_amt        NUMERIC(15,3) := 0;
  v_var_je_id        UUID := NULL;
  v_var_je_res       JSONB := NULL;
  v_sweep_res        JSONB := NULL;
  v_sweep_tr_id      UUID := NULL;
  v_audit_id         UUID;
BEGIN
  SELECT * INTO v_shift
  FROM public.cashier_shifts
  WHERE id = p_shift_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'SHIFT_NOT_FOUND: الوردية غير موجودة';
  END IF;

  IF (SELECT auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(v_shift.restaurant_id, ARRAY['owner','manager','cashier']) THEN
    RAISE EXCEPTION 'FORBIDDEN: إغلاق وردية الكاشير يتطلب صلاحية موظف مخوّل';
  END IF;

  IF v_shift.status = 'closed' THEN
    IF v_idem IS NOT NULL AND v_shift.close_idempotency_key = v_idem THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'shift_id', v_shift.id,
        'shift_number', v_shift.shift_number,
        'expected_cash', v_shift.expected_cash,
        'counted_cash', v_shift.counted_cash,
        'variance', v_shift.variance,
        'sweep_amount', v_shift.sweep_amount,
        'variance_journal_entry_id', v_shift.variance_journal_entry_id,
        'sweep_transfer_id', v_shift.sweep_transfer_id
      );
    END IF;
    RAISE EXCEPTION 'SHIFT_ALREADY_CLOSED: الوردية (%) مغلقة مسبقاً', COALESCE(v_shift.shift_number, v_shift.id::text);
  END IF;

  IF v_counted < 0 THEN
    RAISE EXCEPTION 'INVALID_COUNTED_CASH: المبلغ المعدود في الدرج لا يمكن أن يكون سالباً';
  END IF;

  IF v_retained < 0 OR v_retained > v_counted THEN
    RAISE EXCEPTION 'INVALID_CLOSING_FLOAT: الرصيد المحتفظ به في الدرج (%) يجب أن يكون بين 0 والمبلغ المعدود (%)', v_retained, v_counted;
  END IF;

  SELECT * INTO v_drawer
  FROM public.treasuries
  WHERE id = v_shift.drawer_treasury_id AND restaurant_id = v_shift.restaurant_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'DRAWER_TREASURY_NOT_FOUND: خزينة درج الكاشير المرتبطة بالوردية غير موجودة';
  END IF;

  -- Authoritative server-side shift totals
  SELECT
    COALESCE(ROUND(SUM(CASE WHEN op.gl_account_id = v_drawer.gl_account_id THEN op.net_amount ELSE 0 END), 3), 0),
    COALESCE(ROUND(SUM(CASE WHEN op.gl_account_id <> v_drawer.gl_account_id THEN op.gross_amount ELSE 0 END), 3), 0)
  INTO v_cash_sales, v_non_cash_sales
  FROM public.order_payments op
  WHERE op.restaurant_id = v_shift.restaurant_id
    AND op.shift_id = v_shift.id;

  SELECT COALESCE(ROUND(SUM(cp.net_amount), 3), 0)
  INTO v_ar_cash
  FROM public.customer_payments cp
  WHERE cp.restaurant_id = v_shift.restaurant_id
    AND cp.shift_id = v_shift.id
    AND cp.gl_account_id = v_drawer.gl_account_id;

  -- RT-04: Deduct actual cash refunds disbursed from this cash drawer during this shift
  SELECT COALESCE(ROUND(SUM(r.refund_amount), 3), 0)
  INTO v_ret_cash_refunds
  FROM public.returns r
  WHERE r.restaurant_id = v_shift.restaurant_id
    AND r.status = 'completed'
    AND r.refund_treasury_id = v_drawer.id
    AND r.created_at >= v_shift.opened_at;

  SELECT COALESCE(ROUND(SUM(cwt.amount), 3), 0)
  INTO v_wlt_cash_refunds
  FROM public.customer_wallet_transactions cwt
  WHERE cwt.restaurant_id = v_shift.restaurant_id
    AND cwt.tx_type = 'cash_refund'
    AND cwt.treasury_id = v_drawer.id
    AND cwt.created_at >= v_shift.opened_at;

  v_cash_refunds  := ROUND(v_ret_cash_refunds + v_wlt_cash_refunds, 3);
  v_expected_cash := ROUND(v_shift.opening_float + v_cash_sales + v_ar_cash - v_cash_refunds, 3);
  v_variance      := ROUND(v_counted - v_expected_cash, 3);

  -- 1. Post Cash Shortage / Overage Variance Journal Entry (5115 CASH_SHORT_OVER)
  IF v_variance <> 0 THEN
    v_abs_var := ABS(v_variance);
    IF v_variance < 0 THEN
      v_var_je_res := public.post_journal_entry(
        v_shift.restaurant_id,
        v_close_date,
        'shift_variance',
        'عجز صندوق وردية كاشير ' || COALESCE(v_shift.shift_number, '') || ' — ' || v_shift.cashier_name,
        jsonb_build_array(
          jsonb_build_object(
            'system_key', 'CASH_SHORT_OVER', 'debit', v_abs_var, 'credit', 0,
            'memo', 'عجز نقدية وردية ' || COALESCE(v_shift.shift_number, '')
          ),
          jsonb_build_object(
            'account_id', v_drawer.gl_account_id, 'debit', 0, 'credit', v_abs_var,
            'memo', 'تسوية عجز درج الكاشير — ' || COALESCE(v_shift.shift_number, '')
          )
        ),
        'cashier_shifts',
        v_shift.id,
        'SHIFT_VAR:' || v_shift.id::TEXT
      );
    ELSE
      v_var_je_res := public.post_journal_entry(
        v_shift.restaurant_id,
        v_close_date,
        'shift_variance',
        'فائض صندوق وردية كاشير ' || COALESCE(v_shift.shift_number, '') || ' — ' || v_shift.cashier_name,
        jsonb_build_array(
          jsonb_build_object(
            'account_id', v_drawer.gl_account_id, 'debit', v_abs_var, 'credit', 0,
            'memo', 'إثبات فائض درج الكاشير — ' || COALESCE(v_shift.shift_number, '')
          ),
          jsonb_build_object(
            'system_key', 'CASH_SHORT_OVER', 'debit', 0, 'credit', v_abs_var,
            'memo', 'فائض نقدية وردية ' || COALESCE(v_shift.shift_number, '')
          )
        ),
        'cashier_shifts',
        v_shift.id,
        'SHIFT_VAR:' || v_shift.id::TEXT
      );
    END IF;
    v_var_je_id := (v_var_je_res->>'journal_entry_id')::UUID;
  END IF;

  -- 2. Automatic Shift Sweep (1111 POS_DRAWER -> 1110 MAIN_CASH or chosen treasury)
  v_sweep_amt := ROUND(v_counted - v_retained, 3);
  IF v_sweep_amt > 0 THEN
    IF p_sweep_treasury_id IS NOT NULL THEN
      SELECT * INTO v_sweep_tr_rec
      FROM public.treasuries
      WHERE id = p_sweep_treasury_id AND restaurant_id = v_shift.restaurant_id AND is_active = true;
    ELSE
      SELECT * INTO v_sweep_tr_rec
      FROM public.treasuries
      WHERE restaurant_id = v_shift.restaurant_id AND code = 'MAIN_CASH' AND is_active = true
      LIMIT 1;
    END IF;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'SWEEP_TREASURY_NOT_FOUND: الخزينة الرئيسية المستلمة لترحيل الوردية غير موجودة أو غير نشطة';
    END IF;

    v_sweep_res := public.post_treasury_transfer(
      v_shift.restaurant_id,
      v_drawer.id,
      v_sweep_tr_rec.id,
      v_sweep_amt,
      v_close_date,
      'shift_sweep',
      btrim(COALESCE(p_received_by_name, '')),
      COALESCE(v_shift.shift_number, ''),
      'ترحيل صافي وردية ' || COALESCE(v_shift.shift_number, '') || ' — ' || v_shift.cashier_name,
      'SHIFT_SWEEP:' || v_shift.id::TEXT
    );
    v_sweep_tr_dest := v_sweep_tr_rec.id;
    v_sweep_tr_id := (v_sweep_res->>'transfer_id')::UUID;
  END IF;

  -- 3. Lock shift row as closed (RT-04: use initialized v_sweep_tr_dest, never unassigned v_sweep_tr_rec.id)
  UPDATE public.cashier_shifts
  SET status                    = 'closed',
      closed_at                 = now(),
      closed_by                 = (SELECT auth.uid()),
      cash_sales_total          = v_cash_sales,
      non_cash_sales_total      = v_non_cash_sales,
      ar_cash_collections       = v_ar_cash,
      cash_refunds_total        = v_cash_refunds,
      expected_cash             = v_expected_cash,
      counted_cash              = v_counted,
      variance                  = v_variance,
      closing_float_retained    = v_retained,
      sweep_amount              = v_sweep_amt,
      sweep_treasury_id         = v_sweep_tr_dest,
      variance_journal_entry_id = v_var_je_id,
      sweep_transfer_id         = v_sweep_tr_id,
      notes                     = CASE WHEN btrim(COALESCE(p_notes, '')) <> '' THEN btrim(p_notes) ELSE notes END,
      close_idempotency_key     = v_idem
  WHERE id = v_shift.id;

  -- 4. Write Immutable Z_REPORT_CLOSE Audit Snapshot
  INSERT INTO public.audit_logs (
    restaurant_id, actor_user_id, entity_table, entity_id, action, new_data, reason
  )
  VALUES (
    v_shift.restaurant_id,
    (SELECT auth.uid()),
    'cashier_shifts',
    v_shift.id,
    'INSERT',
    jsonb_build_object(
      'event', 'Z_REPORT_CLOSE',
      'shift_number', v_shift.shift_number,
      'cashier_name', v_shift.cashier_name,
      'closing_date', v_close_date,
      'opening_float', v_shift.opening_float,
      'cash_sales_total', v_cash_sales,
      'non_cash_sales_total', v_non_cash_sales,
      'ar_cash_collections', v_ar_cash,
      'cash_refunds_total', v_cash_refunds,
      'expected_cash', v_expected_cash,
      'counted_cash', v_counted,
      'variance', v_variance,
      'closing_float_retained', v_retained,
      'sweep_amount', v_sweep_amt,
      'variance_journal_entry_id', v_var_je_id,
      'sweep_transfer_id', v_sweep_tr_id
    ),
    'إغلاق وردية ' || COALESCE(v_shift.shift_number, '') || ' — متوقع: ' || v_expected_cash || ' · معدود: ' || v_counted || ' · فرق: ' || v_variance || ' · ترحيل: ' || v_sweep_amt
  )
  RETURNING id INTO v_audit_id;

  RETURN jsonb_build_object(
    'ok', true,
    'shift_id', v_shift.id,
    'shift_number', v_shift.shift_number,
    'opening_float', v_shift.opening_float,
    'cash_sales_total', v_cash_sales,
    'non_cash_sales_total', v_non_cash_sales,
    'ar_cash_collections', v_ar_cash,
    'cash_refunds_total', v_cash_refunds,
    'expected_cash', v_expected_cash,
    'counted_cash', v_counted,
    'variance', v_variance,
    'closing_float_retained', v_retained,
    'sweep_amount', v_sweep_amt,
    'variance_journal_entry_id', v_var_je_id,
    'sweep_transfer_id', v_sweep_tr_id,
    'sweep_journal_entry_id', CASE WHEN v_sweep_res IS NOT NULL THEN v_sweep_res->>'journal_entry_id' ELSE NULL END,
    'audit_log_id', v_audit_id
  );
END;
$$;

REVOKE ALL ON FUNCTION public.close_cashier_shift(UUID, NUMERIC, NUMERIC, UUID, DATE, TEXT, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.close_cashier_shift(UUID, NUMERIC, NUMERIC, UUID, DATE, TEXT, TEXT, TEXT) TO authenticated;

COMMIT;
