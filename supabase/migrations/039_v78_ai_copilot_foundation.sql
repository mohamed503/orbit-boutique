-- ============================================================================
-- Migration 039: v7.8.0 Phase 1 — Hybrid AI Copilot DB Foundation
-- Implements:
--   A. Security-hardened AI Copilot tables:
--      1) public.ai_provider_settings (BYOK AES-256-GCM vault, column-level SELECT)
--      2) public.ai_action_proposals  (Two-Phase HITL dry-run proposals, 10m TTL)
--      3) public.ai_action_logs       (Immutable append-only audit trail)
--   B. 12 Tenant-isolated Read-Only Analytics Views (public.v_ai_*)
--      enforcing app.ai_restaurant_id GUC and excluding all secrets/PINs.
--   C. Safe SECURITY DEFINER RPCs (owner/manager strictly):
--      1) public.run_ai_readonly_report(UUID, TEXT, INTEGER)
--      2) public.ai_create_chart_account(UUID, TEXT, TEXT, TEXT, TEXT, BOOLEAN)
--      3) public.ai_post_manual_journal_entry(UUID, DATE, TEXT, JSONB, TEXT)
-- Requires: core.sql -> store.sql -> migrations/001..038
-- ============================================================================

BEGIN;

-- ============================================================================
-- PART A: AI COPILOT TABLES, IMMUTABILITY & COLUMN-LEVEL RLS SECURITY
-- ============================================================================

-- 1. BYOK Provider Settings (Encrypted API Keys)
CREATE TABLE IF NOT EXISTS public.ai_provider_settings (
  restaurant_id     UUID PRIMARY KEY REFERENCES public.restaurants(id) ON DELETE CASCADE,
  provider          TEXT NOT NULL CHECK (provider IN ('gemini', 'openai', 'claude')),
  model             TEXT NOT NULL CHECK (char_length(btrim(model)) BETWEEN 1 AND 120),
  encrypted_api_key TEXT NOT NULL,
  key_iv            TEXT NOT NULL,
  key_last4         TEXT NOT NULL DEFAULT '',
  voice_mode        TEXT NOT NULL DEFAULT 'native_audio' CHECK (voice_mode IN ('native_audio', 'whisper', 'browser_stt')),
  is_enabled        BOOLEAN NOT NULL DEFAULT true,
  updated_by        UUID,
  updated_at        TIMESTAMPTZ NOT NULL DEFAULT now()
);

ALTER TABLE public.ai_provider_settings ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.ai_provider_settings FROM PUBLIC, anon, authenticated;
GRANT SELECT (restaurant_id, provider, model, key_last4, voice_mode, is_enabled, updated_at)
  ON public.ai_provider_settings TO authenticated;
GRANT ALL ON public.ai_provider_settings TO service_role;

DROP POLICY IF EXISTS ai_settings_owner_read ON public.ai_provider_settings;
CREATE POLICY ai_settings_owner_read ON public.ai_provider_settings
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner']));

-- 2. Signed Human-in-the-Loop Action Proposals (10-minute TTL)
CREATE TABLE IF NOT EXISTS public.ai_action_proposals (
  id               UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id    UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  created_by       UUID NOT NULL,
  tool_name        TEXT NOT NULL CHECK (char_length(btrim(tool_name)) BETWEEN 1 AND 100),
  summary_ar       TEXT NOT NULL CHECK (char_length(btrim(summary_ar)) >= 1),
  payload_json     JSONB NOT NULL,
  dry_run_preview  JSONB NOT NULL DEFAULT '{}'::jsonb,
  idempotency_key  TEXT NOT NULL CHECK (char_length(btrim(idempotency_key)) BETWEEN 1 AND 160),
  status           TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'executed', 'cancelled', 'expired', 'failed')),
  execution_result JSONB,
  expires_at       TIMESTAMPTZ NOT NULL DEFAULT (now() + interval '10 minutes'),
  created_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
  executed_at      TIMESTAMPTZ,
  CONSTRAINT uq_ai_proposals_restaurant_idem UNIQUE (restaurant_id, idempotency_key)
);

CREATE INDEX IF NOT EXISTS idx_ai_proposals_restaurant_created
  ON public.ai_action_proposals (restaurant_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_ai_proposals_restaurant_status
  ON public.ai_action_proposals (restaurant_id, status);

ALTER TABLE public.ai_action_proposals ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.ai_action_proposals FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.ai_action_proposals TO authenticated;
GRANT ALL ON public.ai_action_proposals TO service_role;

DROP POLICY IF EXISTS ai_proposals_mgr_read ON public.ai_action_proposals;
CREATE POLICY ai_proposals_mgr_read ON public.ai_action_proposals
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

-- 3. Immutable AI Action Audit Logs
CREATE TABLE IF NOT EXISTS public.ai_action_logs (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id   UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE,
  actor_user_id   UUID NOT NULL,
  actor_role      TEXT NOT NULL,
  event_type      TEXT NOT NULL CHECK (event_type IN (
    'chat_read',
    'custom_sql_report',
    'proposal_created',
    'proposal_executed',
    'proposal_cancelled',
    'proposal_failed',
    'settings_updated'
  )),
  provider        TEXT,
  model           TEXT,
  tool_name       TEXT,
  proposal_id     UUID REFERENCES public.ai_action_proposals(id) ON DELETE SET NULL,
  request_summary TEXT NOT NULL DEFAULT '',
  sql_executed    TEXT,
  status          TEXT NOT NULL DEFAULT 'ok',
  error_message   TEXT,
  latency_ms      INTEGER,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_ai_logs_restaurant_created
  ON public.ai_action_logs (restaurant_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_ai_logs_proposal_id
  ON public.ai_action_logs (proposal_id)
  WHERE proposal_id IS NOT NULL;

CREATE OR REPLACE FUNCTION public.prevent_ai_action_log_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  RAISE EXCEPTION 'IMMUTABLE_AI_LOG: لا يمكن تعديل أو حذف سجلات مساعد الذكاء الاصطناعي';
END;
$$;

DROP TRIGGER IF EXISTS trg_ai_action_logs_immutable ON public.ai_action_logs;
CREATE TRIGGER trg_ai_action_logs_immutable
  BEFORE UPDATE OR DELETE ON public.ai_action_logs
  FOR EACH ROW EXECUTE FUNCTION public.prevent_ai_action_log_mutation();

ALTER TABLE public.ai_action_logs ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.ai_action_logs FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.ai_action_logs TO authenticated;
GRANT INSERT, SELECT ON public.ai_action_logs TO service_role;

DROP POLICY IF EXISTS ai_logs_mgr_read ON public.ai_action_logs;
CREATE POLICY ai_logs_mgr_read ON public.ai_action_logs
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

-- ============================================================================
-- PART B: TENANT-SCOPED READ-ONLY ANALYTICS VIEWS (public.v_ai_*)
-- Every view strictly filters by current_setting('app.ai_restaurant_id', true)
-- and excludes all secrets, PIN hashes, and auth/lockout metadata.
-- ============================================================================

CREATE OR REPLACE VIEW public.v_ai_accounts AS
SELECT
  a.id,
  a.restaurant_id,
  a.code,
  a.name_ar,
  a.name_en,
  a.account_type,
  a.normal_balance,
  a.is_contra,
  a.parent_id,
  a.is_group,
  a.is_system,
  a.system_key,
  a.is_active,
  a.created_at,
  a.updated_at
FROM public.chart_of_accounts a
WHERE a.restaurant_id = NULLIF(current_setting('app.ai_restaurant_id', true), '')::uuid;

CREATE OR REPLACE VIEW public.v_ai_journal_entries AS
SELECT
  je.id,
  je.restaurant_id,
  je.entry_number,
  je.fiscal_period_id,
  je.posting_date,
  je.entry_type,
  je.status,
  je.description,
  je.reference_table,
  je.reference_id,
  je.reversed_entry_id,
  je.reversal_entry_id,
  je.currency_code,
  je.created_by,
  je.posted_at,
  je.created_at
FROM public.journal_entries je
WHERE je.restaurant_id = NULLIF(current_setting('app.ai_restaurant_id', true), '')::uuid;

CREATE OR REPLACE VIEW public.v_ai_journal_lines AS
SELECT
  jl.id,
  jl.restaurant_id,
  jl.journal_entry_id,
  je.entry_number,
  je.posting_date,
  je.entry_type,
  je.status AS entry_status,
  je.description AS entry_description,
  jl.line_no,
  jl.account_id,
  coa.code AS account_code,
  coa.name_ar AS account_name_ar,
  coa.name_en AS account_name_en,
  coa.account_type,
  coa.normal_balance,
  jl.debit,
  jl.credit,
  jl.party_type,
  jl.party_id,
  jl.memo,
  jl.created_at
FROM public.journal_lines jl
JOIN public.journal_entries je
  ON je.id = jl.journal_entry_id
 AND je.restaurant_id = jl.restaurant_id
JOIN public.chart_of_accounts coa
  ON coa.id = jl.account_id
 AND coa.restaurant_id = jl.restaurant_id
WHERE jl.restaurant_id = NULLIF(current_setting('app.ai_restaurant_id', true), '')::uuid;

CREATE OR REPLACE VIEW public.v_ai_orders AS
SELECT
  o.id,
  o.restaurant_id,
  o.service_date,
  o.display_number,
  o.tracking_code,
  o.invoice_number,
  o.order_type,
  o.source_channel,
  o.customer_name,
  o.customer_phone,
  o.delivery_zone_id,
  o.delivery_zone_name,
  o.delivery_address,
  o.delivery_fee,
  o.payment_method,
  o.payment_status,
  o.courier_id,
  o.assigned_at,
  o.picked_up_at,
  o.delivered_at,
  o.delivery_fail_reason,
  o.status,
  o.cancel_reason,
  o.promo_code,
  o.discount_amount,
  o.subtotal_amount,
  o.total_amount,
  o.deposit_paid,
  o.returned_amount,
  o.cod_settled,
  o.cod_settlement_id,
  o.cod_receivable_adjustment,
  o.sales_journal_entry_id,
  o.deposit_journal_entry_id,
  o.created_at,
  o.completed_at,
  o.updated_at
FROM public.orders o
WHERE o.restaurant_id = NULLIF(current_setting('app.ai_restaurant_id', true), '')::uuid;

CREATE OR REPLACE VIEW public.v_ai_order_items AS
SELECT
  oi.id,
  oi.restaurant_id,
  oi.order_id,
  o.service_date,
  o.invoice_number,
  o.status AS order_status,
  o.payment_status,
  oi.dish_id AS product_id,
  oi.variant_id,
  oi.sku,
  oi.dish_name AS product_name,
  oi.category_name,
  oi.variant_label,
  oi.quantity,
  oi.returned_qty,
  (oi.quantity - COALESCE(oi.returned_qty, 0)) AS net_qty,
  oi.unit_price,
  oi.addons_total,
  oi.line_total,
  oi.unit_cost_snapshot,
  oi.created_at
FROM public.order_items oi
JOIN public.orders o
  ON o.id = oi.order_id
 AND o.restaurant_id = oi.restaurant_id
WHERE oi.restaurant_id = NULLIF(current_setting('app.ai_restaurant_id', true), '')::uuid;

CREATE OR REPLACE VIEW public.v_ai_products AS
SELECT
  p.id,
  p.restaurant_id,
  p.category_id,
  p.name,
  p.slug,
  p.description,
  p.base_price,
  p.compare_at_price,
  p.is_active,
  p.sort_order,
  p.created_at,
  p.updated_at
FROM public.products p
WHERE p.restaurant_id = NULLIF(current_setting('app.ai_restaurant_id', true), '')::uuid;

CREATE OR REPLACE VIEW public.v_ai_variants AS
SELECT
  pv.id,
  pv.restaurant_id,
  pv.product_id,
  pv.sku,
  pv.barcode,
  pv.size,
  pv.color,
  pv.color_hex,
  pv.price,
  pv.price_extra,
  pv.cost_price,
  pv.moving_avg_cost,
  pv.stock_qty,
  pv.reserved_qty,
  GREATEST(pv.stock_qty - COALESCE(pv.reserved_qty, 0), 0) AS available_qty,
  pv.reorder_level,
  pv.is_active,
  pv.is_dynamic,
  pv.created_at,
  pv.updated_at
FROM public.product_variants pv
WHERE pv.restaurant_id = NULLIF(current_setting('app.ai_restaurant_id', true), '')::uuid;

CREATE OR REPLACE VIEW public.v_ai_suppliers AS
SELECT
  s.id,
  s.restaurant_id,
  s.code,
  s.name,
  s.phone,
  s.email,
  s.city,
  s.address,
  s.tax_no,
  s.payment_terms_days,
  s.notes,
  s.is_active,
  s.created_at,
  s.updated_at
FROM public.suppliers s
WHERE s.restaurant_id = NULLIF(current_setting('app.ai_restaurant_id', true), '')::uuid;

CREATE OR REPLACE VIEW public.v_ai_purchases AS
SELECT
  pi.id,
  pi.restaurant_id,
  pi.invoice_number,
  pi.invoice_type,
  pi.supplier_id,
  pi.supplier_invoice_no,
  pi.invoice_date,
  pi.due_date,
  pi.status,
  pi.payment_method,
  pi.subtotal,
  pi.freight_cost,
  pi.discount_amount,
  pi.total_amount,
  pi.paid_amount,
  pi.balance_due,
  pi.currency_code,
  pi.exchange_rate,
  pi.foreign_total,
  pi.original_invoice_id,
  pi.journal_entry_id,
  pi.notes,
  pi.posted_at,
  pi.created_at
FROM public.purchase_invoices pi
WHERE pi.restaurant_id = NULLIF(current_setting('app.ai_restaurant_id', true), '')::uuid;

CREATE OR REPLACE VIEW public.v_ai_expenses AS
SELECT
  oe.id,
  oe.restaurant_id,
  oe.expense_number,
  oe.category,
  oe.amount,
  oe.payment_method,
  oe.account_system_key,
  oe.note,
  oe.expense_date,
  oe.journal_entry_id,
  oe.created_at
FROM public.operating_expenses oe
WHERE oe.restaurant_id = NULLIF(current_setting('app.ai_restaurant_id', true), '')::uuid;

CREATE OR REPLACE VIEW public.v_ai_returns AS
SELECT
  r.id,
  r.restaurant_id,
  r.order_id,
  r.credit_note_number,
  r.return_mode,
  r.status,
  r.reason,
  r.refund_amount,
  r.restocked,
  r.journal_entry_id,
  r.created_at,
  r.updated_at
FROM public.returns r
WHERE r.restaurant_id = NULLIF(current_setting('app.ai_restaurant_id', true), '')::uuid;

-- Strictly excludes pin_hash, failed_login_attempts, and locked_until
CREATE OR REPLACE VIEW public.v_ai_couriers AS
SELECT
  c.id,
  c.restaurant_id,
  c.full_name,
  c.phone,
  c.vehicle_type,
  c.is_available,
  c.is_active,
  c.created_at,
  c.updated_at
FROM public.couriers c
WHERE c.restaurant_id = NULLIF(current_setting('app.ai_restaurant_id', true), '')::uuid;

-- Views are ONLY accessible via run_ai_readonly_report (SECURITY DEFINER)
REVOKE ALL ON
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
FROM PUBLIC, anon, authenticated;

-- ============================================================================
-- PART C: SAFE AI COPILOT RPCs (OWNER / MANAGER ONLY)
-- ============================================================================

-- 1. Safe Tenant-Isolated Read-Only SQL Report Executor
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

  -- Must start with SELECT or WITH
  IF NOT (v_sql ~* '^(select|with)\M') THEN
    RAISE EXCEPTION 'UNSAFE_SQL: يُسمح باستعلامات SELECT أو WITH فقط';
  END IF;

  -- Reject statement terminators, comments, backslashes, and dollar-quoting
  IF v_sql ~ '(;|--|/\*|\*/|\\|\$)' THEN
    RAISE EXCEPTION 'UNSAFE_SQL: تم رفض رموز غير مسموح بها في الاستعلام';
  END IF;

  -- Strip single-quoted string literals before keyword & relation scanning
  v_clean := regexp_replace(v_sql, '''([^'']|'''')*''', '''''', 'g');

  -- Reject forbidden DML/DDL/DCL/utility/locking/settings keywords
  IF v_clean ~* '\m(insert|update|delete|drop|alter|truncate|grant|revoke|copy|create|replace|do|call|execute|set|reset|lock|vacuum|analyze|explain|listen|notify|prepare|deallocate|discard|security|definer|into|set_config|current_setting|pg_sleep|pg_read_file|pg_ls_dir|lo_import|lo_export|dblink)\M' THEN
    RAISE EXCEPTION 'UNSAFE_SQL_KEYWORD: تم رفض كلمة محظورة في استعلام القراءة فقط';
  END IF;

  -- Reject row-locking FOR clauses (while allowing SUBSTRING(... FOR ...) / EXTRACT(...))
  IF v_clean ~* '\mfor\s+(update|share|no\s+key\s+update|key\s+share)\M' THEN
    RAISE EXCEPTION 'UNSAFE_SQL_LOCK: لا يُسمح بأقفال الصفوف في التقارير';
  END IF;

  -- Reject restricted schemas, system catalogs, and sensitive base tables anywhere
  IF v_clean ~* '\m(auth|pg_catalog|information_schema|storage|extensions|vault|realtime|supabase_functions)\s*\.'
     OR v_clean ~* '\mpg_[a-z0-9_]*'
     OR v_clean ~* '\m(ai_provider_settings|ai_action_proposals|ai_action_logs|restaurant_staff|courier_sessions|audit_logs)\M' THEN
    RAISE EXCEPTION 'UNSAFE_SQL_SOURCE: الوصول إلى جداول النظام أو الجداول الحساسة محظور';
  END IF;

  -- Reject any explicit public.<non_v_ai> reference (including double-quoted variants)
  IF replace(v_clean, '"', '') ~* '\mpublic\s*\.\s*(?!v_ai_)' THEN
    RAISE EXCEPTION 'UNSAFE_SQL_SOURCE: يُسمح بالاستعلام من عروض v_ai_* فقط';
  END IF;

  -- Collect CTE aliases declared in WITH clause
  FOR v_match IN
    SELECT regexp_matches(
      replace(v_clean, '"', ''),
      '(?:with\s+(?:recursive\s+)?|,)\s*([a-z_][a-z0-9_]*)\s*(?:\([^)]*\))?\s*as\s*(?:(?:not\s+)?materialized\s+)?\(',
      'gi'
    )
  LOOP
    v_cte_names := array_append(v_cte_names, lower(v_match[1]));
  END LOOP;

  -- Neutralize EXTRACT(... FROM ...), TRIM(... FROM ...), SUBSTRING(... FROM ...) before FROM/JOIN relation check
  v_scan_from := replace(v_clean, '"', '');
  v_scan_from := regexp_replace(v_scan_from, '\m(extract|trim|substring)\s*\([^()]*\)', '\1()', 'gi');

  -- Block comma-joins right after FROM <relation> (prevents "FROM v_ai_orders, orders")
  IF v_scan_from ~* '\mfrom\s+(?:public\s*\.\s*)?[a-z_][a-z0-9_]*(?:\s+(?:as\s+)?[a-z_][a-z0-9_]*)?\s*,' THEN
    RAISE EXCEPTION 'UNSAFE_SQL_JOIN: يُرجى استخدام JOIN الصريح مع عروض v_ai_* فقط';
  END IF;

  -- Every FROM / JOIN target (except subqueries starting with "(") MUST be v_ai_* or a declared CTE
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

  -- Enforce tenant isolation GUC, 3000ms statement timeout, and read-only guard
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

  EXECUTE v_wrapped INTO v_rows;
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

-- 2. Safe Chart of Accounts Creation RPC
CREATE OR REPLACE FUNCTION public.ai_create_chart_account(
  p_restaurant_id UUID,
  p_code          TEXT,
  p_name_ar       TEXT,
  p_account_type  TEXT,
  p_parent_code   TEXT DEFAULT NULL,
  p_is_group      BOOLEAN DEFAULT false
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_code           TEXT := btrim(COALESCE(p_code, ''));
  v_name_ar        TEXT := btrim(COALESCE(p_name_ar, ''));
  v_type           TEXT := lower(btrim(COALESCE(p_account_type, '')));
  v_parent_code    TEXT := NULLIF(btrim(COALESCE(p_parent_code, '')), '');
  v_normal_balance TEXT;
  v_parent         RECORD;
  v_parent_id      UUID := NULL;
  v_account_id     UUID;
BEGIN
  IF p_restaurant_id IS NULL THEN
    RAISE EXCEPTION 'INVALID_RESTAURANT_ID: معرف المتجر مطلوب';
  END IF;

  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: صلاحية إنشاء الحسابات مقتصرة على المالك والمدير فقط';
  END IF;

  IF char_length(v_code) < 1 OR char_length(v_code) > 30 OR NOT (v_code ~ '^[A-Za-z0-9._-]+$') THEN
    RAISE EXCEPTION 'INVALID_ACCOUNT_CODE: رمز الحساب غير صالح (%)', v_code;
  END IF;

  IF char_length(v_name_ar) < 1 OR char_length(v_name_ar) > 160 THEN
    RAISE EXCEPTION 'INVALID_ACCOUNT_NAME: اسم الحساب العربي مطلوب';
  END IF;

  IF v_type NOT IN ('asset', 'liability', 'equity', 'revenue', 'expense') THEN
    RAISE EXCEPTION 'INVALID_ACCOUNT_TYPE: نوع الحساب (%) غير صالح', v_type;
  END IF;

  v_normal_balance := CASE WHEN v_type IN ('asset', 'expense') THEN 'debit' ELSE 'credit' END;

  IF EXISTS (
    SELECT 1 FROM public.chart_of_accounts
    WHERE restaurant_id = p_restaurant_id AND code = v_code
  ) THEN
    RAISE EXCEPTION 'DUPLICATE_ACCOUNT_CODE: رمز الحساب (%) موجود مسبقاً في دليل الحسابات', v_code;
  END IF;

  IF v_parent_code IS NOT NULL THEN
    SELECT id, is_group, account_type INTO v_parent
    FROM public.chart_of_accounts
    WHERE restaurant_id = p_restaurant_id AND code = v_parent_code
    LIMIT 1;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'COA_PARENT_NOT_FOUND: الحساب الأب (%) غير موجود', v_parent_code;
    END IF;
    IF NOT v_parent.is_group THEN
      RAISE EXCEPTION 'COA_PARENT_NOT_GROUP: الحساب الأب (%) ليس حساباً تجميعياً', v_parent_code;
    END IF;
    IF v_parent.account_type <> v_type THEN
      RAISE EXCEPTION 'COA_PARENT_TYPE_MISMATCH: نوع الحساب (%) لا يطابق نوع الحساب الأب (%)', v_type, v_parent.account_type;
    END IF;
    v_parent_id := v_parent.id;
  END IF;

  INSERT INTO public.chart_of_accounts (
    restaurant_id, code, name_ar, name_en, account_type,
    normal_balance, is_contra, parent_id, is_group,
    is_system, system_key, is_active
  )
  VALUES (
    p_restaurant_id, v_code, v_name_ar, '', v_type,
    v_normal_balance, false, v_parent_id, COALESCE(p_is_group, false),
    false, NULL, true
  )
  RETURNING id INTO v_account_id;

  INSERT INTO public.audit_logs (
    restaurant_id, actor_user_id, entity_table, entity_id, action, new_data, reason
  )
  VALUES (
    p_restaurant_id, (select auth.uid()), 'chart_of_accounts', v_account_id, 'INSERT',
    jsonb_build_object(
      'code', v_code,
      'name_ar', v_name_ar,
      'account_type', v_type,
      'normal_balance', v_normal_balance,
      'parent_code', v_parent_code,
      'is_group', COALESCE(p_is_group, false)
    ),
    'ai_create_chart_account'
  );

  RETURN jsonb_build_object(
    'ok', true,
    'account_id', v_account_id,
    'code', v_code,
    'name_ar', v_name_ar,
    'account_type', v_type,
    'normal_balance', v_normal_balance,
    'is_group', COALESCE(p_is_group, false)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.ai_create_chart_account(UUID, TEXT, TEXT, TEXT, TEXT, BOOLEAN) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.ai_create_chart_account(UUID, TEXT, TEXT, TEXT, TEXT, BOOLEAN) TO authenticated;

-- 3. Safe Manual Journal Entry Posting RPC (3dp LYD, active leaf accounts, open fiscal period)
CREATE OR REPLACE FUNCTION public.ai_post_manual_journal_entry(
  p_restaurant_id   UUID,
  p_posting_date    DATE,
  p_description     TEXT,
  p_lines           JSONB,
  p_idempotency_key TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_desc             TEXT := btrim(COALESCE(p_description, ''));
  v_idem             TEXT := NULLIF(btrim(COALESCE(p_idempotency_key, '')), '');
  v_line             JSONB;
  v_line_no          INTEGER := 0;
  v_acct             RECORD;
  v_raw_debit        NUMERIC;
  v_raw_credit       NUMERIC;
  v_debit            NUMERIC(15,3);
  v_credit           NUMERIC(15,3);
  v_total_debit      NUMERIC(15,3) := 0;
  v_total_credit     NUMERIC(15,3) := 0;
  v_normalized_lines JSONB := '[]'::jsonb;
BEGIN
  IF p_restaurant_id IS NULL THEN
    RAISE EXCEPTION 'INVALID_RESTAURANT_ID: معرف المتجر مطلوب';
  END IF;

  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: صلاحية ترحيل القيود اليدوية مقتصرة على المالك والمدير فقط';
  END IF;

  IF p_posting_date IS NULL THEN
    RAISE EXCEPTION 'INVALID_POSTING_DATE: تاريخ القيد مطلوب';
  END IF;

  IF char_length(v_desc) < 1 THEN
    RAISE EXCEPTION 'INVALID_DESCRIPTION: وصف القيد اليومي مطلوب';
  END IF;

  IF p_lines IS NULL OR jsonb_typeof(p_lines) <> 'array' OR jsonb_array_length(p_lines) < 2 THEN
    RAISE EXCEPTION 'UNBALANCED_JOURNAL_ENTRY: يجب أن يحتوي القيد اليدوي على سطرين على الأقل';
  END IF;

  -- Verify fiscal period is open before proceeding
  PERFORM public.ensure_fiscal_period(p_restaurant_id, p_posting_date);

  FOR v_line IN SELECT value FROM jsonb_array_elements(p_lines)
  LOOP
    v_line_no := v_line_no + 1;
    v_acct := NULL;

    IF NULLIF(btrim(COALESCE(v_line->>'account_id', '')), '') IS NOT NULL THEN
      SELECT id, restaurant_id, code, name_ar, is_group, is_active, is_system, system_key
      INTO v_acct
      FROM public.chart_of_accounts
      WHERE id = (v_line->>'account_id')::uuid
        AND restaurant_id = p_restaurant_id
      LIMIT 1;
    ELSIF NULLIF(btrim(COALESCE(v_line->>'account_code', '')), '') IS NOT NULL THEN
      SELECT id, restaurant_id, code, name_ar, is_group, is_active, is_system, system_key
      INTO v_acct
      FROM public.chart_of_accounts
      WHERE restaurant_id = p_restaurant_id
        AND code = btrim(v_line->>'account_code')
      LIMIT 1;
    END IF;

    IF v_acct.id IS NULL THEN
      RAISE EXCEPTION 'INVALID_ACCOUNT: تعذر تحديد الحساب في السطر رقم % ضمن دليل حسابات المتجر', v_line_no;
    END IF;

    IF NOT v_acct.is_active THEN
      RAISE EXCEPTION 'INACTIVE_ACCOUNT: الحساب (% — %) غير نشط', v_acct.code, v_acct.name_ar;
    END IF;

    IF v_acct.is_group THEN
      RAISE EXCEPTION 'GROUP_ACCOUNT_POSTING_FORBIDDEN: لا يمكن الترحيل على حساب تجميعي (% — %)', v_acct.code, v_acct.name_ar;
    END IF;

    -- Protect operational subledger control accounts from manual bypass
    IF v_acct.is_system AND COALESCE(v_acct.system_key, '') IN ('INVENTORY', 'COGS') THEN
      RAISE EXCEPTION 'SYSTEM_CONTROL_ACCOUNT_PROTECTED: لا يُسمح بالترحيل اليدوي المباشر على حساب نظام مخزني (% — %)؛ استخدم شاشة تسوية المخزون أو المشتريات', v_acct.code, v_acct.name_ar;
    END IF;

    v_raw_debit  := COALESCE((v_line->>'debit')::numeric, 0);
    v_raw_credit := COALESCE((v_line->>'credit')::numeric, 0);

    IF v_raw_debit < 0 OR v_raw_credit < 0 THEN
      RAISE EXCEPTION 'NEGATIVE_AMOUNT_FORBIDDEN: لا يُسمح بقيم سالبة في السطر رقم %', v_line_no;
    END IF;

    IF v_raw_debit <> ROUND(v_raw_debit, 3) OR v_raw_credit <> ROUND(v_raw_credit, 3) THEN
      RAISE EXCEPTION 'INVALID_PRECISION: يجب ألا تتجاوز المبالغ 3 خانات عشرية (دينار ليبي) في السطر رقم %', v_line_no;
    END IF;

    v_debit  := ROUND(v_raw_debit, 3);
    v_credit := ROUND(v_raw_credit, 3);

    IF (v_debit > 0 AND v_credit > 0) OR (v_debit = 0 AND v_credit = 0) THEN
      RAISE EXCEPTION 'INVALID_LINE_AMOUNTS: يجب أن يحتوي السطر رقم % على مبلغ مدين أو دائن فقط وبقيمة أكبر من صفر', v_line_no;
    END IF;

    v_total_debit  := v_total_debit + v_debit;
    v_total_credit := v_total_credit + v_credit;

    v_normalized_lines := v_normalized_lines || jsonb_build_array(
      jsonb_build_object(
        'account_id', v_acct.id,
        'debit', v_debit,
        'credit', v_credit,
        'party_type', NULLIF(btrim(COALESCE(v_line->>'party_type', '')), ''),
        'party_id', NULLIF(btrim(COALESCE(v_line->>'party_id', '')), ''),
        'memo', COALESCE(v_line->>'memo', '')
      )
    );
  END LOOP;

  IF v_total_debit <= 0 OR v_total_debit <> v_total_credit THEN
    RAISE EXCEPTION 'UNBALANCED_JOURNAL_ENTRY: القيد اليدوي غير متوازن (المدين: % ≠ الدائن: %)', v_total_debit, v_total_credit;
  END IF;

  RETURN public.post_journal_entry(
    p_restaurant_id,
    p_posting_date,
    'manual',
    v_desc,
    v_normalized_lines,
    'ai_manual',
    NULL,
    v_idem
  );
END;
$$;

REVOKE ALL ON FUNCTION public.ai_post_manual_journal_entry(UUID, DATE, TEXT, JSONB, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.ai_post_manual_journal_entry(UUID, DATE, TEXT, JSONB, TEXT) TO authenticated;

COMMIT;
