# Orbit Boutique Women — Hybrid AI Copilot Master Implementation Plan (`v7.8.0`)

> **AUTHORITATIVE AGENT HANDOFF SPECIFICATION**
> This file is the single source of truth for implementing the Hybrid AI Copilot (`v7.8.0`) across multiple independent conversations. Any agent resuming work MUST read this document end-to-end before modifying any file.

---

## 0. Agent Handoff Protocol & Non-Negotiable Invariants

### Execution Rules for Every New Conversation
1. **Check the Phase Status Matrix below** and execute **ONLY the next `Pending` phase** (or the exact phase requested by the user). Do NOT jump ahead to future phases.
2. **Read existing code before editing.** Never assume RPC parameter names, column names, or RLS policies—verify directly against `supabase/migrations/001..038` and `js/*.js`.
3. **Zero Regressions Policy:** Every phase MUST pass its own new test suite **AND** all existing regression suites before delivery:
   - `bash tests/test_v77_p0_regression.sh`
   - `bash tests/test_v77_p1_regression.sh`
   - `bash tests/test_v77_p2_regression.sh`
   - `python3 tests/test_contract_drift.py`
   - `bash tests/test_pg15_full_erp.sh`
   - `bash tests/test_v76_redteam_regression.sh`
   - `bash tests/audit_static_and_syntax.sh`
4. **Deliverable Gate:** After all tests pass, update the **Phase Status Matrix** in this file, package the complete clean project (`orbit_boutique_women/...`, excluding `__pycache__` and `*.pyc`) into `orbit_women_v7.8.0_phase<N>_<slug>.zip`, deliver it to the user, and **STOP** awaiting approval (or next-chat handoff).

### Non-Negotiable Security & Accounting Invariants
- **Two-Phase Human-in-the-Loop (HITL):** The LLM MUST NEVER execute any database write, journal posting, invoice creation, inventory mutation, or configuration change directly. Every write tool MUST perform server-side Dry-Run validation and create a time-limited `pending` record in `public.ai_action_proposals`. Actual execution happens **ONLY** when the human user clicks **«اعتماد وتنفيذ»** (`POST /execute-proposal`), authenticated with the user's own Supabase JWT and a unique `idempotency_key`.
- **Zero Financial Math by LLM:** All totals, subtotals, tax/discount allocations, and debit/credit balance checks MUST be computed and verified deterministically on the server/DB in 3-decimal-place LYD (`NUMERIC(15,3)` / `0.001`).
- **Strict RBAC Isolation:** AI Copilot access (both Read/Reports and Write Proposals) is restricted strictly to `owner` and `manager` roles (`public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager'])`). `cashier`, `kitchen`, and `anon` MUST be rejected at both the Edge Function and PostgreSQL layers (preventing cost/profit leaks). API Key management (`ai_provider_settings`) is restricted to `owner` ONLY.
- **BYOK Server-Side Encryption:** Merchant API keys (`Gemini`, `OpenAI`, `Claude`) are encrypted inside the Edge Function with Web Crypto `AES-256-GCM` using `AI_VAULT_SECRET` (Supabase Secret). Neither `anon` nor `authenticated` roles may ever `SELECT` the `encrypted_api_key` or `key_iv` columns.
- **Strict CSP & Zero External CDNs:** Frontend stays 100% Vanilla JS with zero external CDN `<script>`/`<link>` tags and zero inline scripts/event handlers (`audit_static_and_syntax.sh` must stay `5/5 PASS`). All LLM traffic routes through `https://<project>.supabase.co/functions/v1/ai-copilot` so `connect-src` in `_headers` stays locked to `'self' https://*.supabase.co wss://*.supabase.co`.

---

## Phase Status Matrix (`v7.8.0` Hybrid AI Copilot)

| Phase | Scope | Target Artifacts | Status |
| :--- | :--- | :--- | :---: |
| **Phase 1** | DB Foundation: Encrypted Vault Table, Signed Proposals, Immutable Logs, Tenant-Scoped `v_ai_*` Views & Safe `run_ai_readonly_report` RPC | `supabase/migrations/039_v78_ai_copilot_foundation.sql`, `tests/test_v78_p1_ai_db.sh` | **Completed** |
| **Phase 2** | Multi-Provider Edge Function Core (`Vercel AI SDK` for Gemini/OpenAI/Claude), AES-256-GCM Vault, Voice Audio Handler & All Read-Only + Custom Report Tools | `supabase/functions/ai-copilot/{index.ts,vault.ts,providers.ts,tools-read.ts,schema-context.ts,README.md}`, `tests/test_v78_p2_edge_core.mjs` | **Completed** |
| **Phase 3** | Full ERP Write-Tool Registry (Dry-Run Validators) & Signed Proposal Executor (`POST /execute-proposal` via Caller JWT) | `supabase/functions/ai-copilot/{tools-write.ts,executor.ts}`, `tests/test_v78_p3_write_proposals.mjs` | **Completed** |
| **Phase 4** | Admin UI Copilot Drawer, Owner BYOK Settings, Generative Approval Cards (CopilotKit Pattern), Custom Report Table + CSV Export & Voice Mic (`_headers` update) | `_headers`, `admin.html`, `assets/admin-styles.css`, `js/supabase-client.js`, `js/admin-ai-copilot.js`, `js/admin-app.js`, `tests/test_v78_p4_ui_and_csp.sh` | **Completed** |

---

## 1. Hybrid Architecture Blueprint

Combines the strongest proven open-source patterns without adding Python/React servers or breaking Supabase Free Tier / CSP:
1. **Multi-Provider Engine (`Vercel AI SDK` in Deno Edge Function):** Uses `npm:ai`, `npm:@ai-sdk/google`, `npm:@ai-sdk/openai`, and `npm:@ai-sdk/anthropic` inside `supabase/functions/ai-copilot` so merchants can plug in **any** Gemini, OpenAI (ChatGPT), or Anthropic (Claude) API key (free or paid tier) with unified Tool Calling.
2. **Human-in-the-Loop Generative UI (`CopilotKit` Pattern in Vanilla JS):** Write tools return structured proposal payloads rendered as interactive Arabic approval cards inside the chat drawer (showing supplier, items, 3dp LYD totals, journal lines, or new COA account details) with explicit **«اعتماد وتنفيذ»** and **«إلغاء»** buttons.
3. **Tenant-Isolated Ad-Hoc Analytics (`Vanna 2.0` Pattern in PostgreSQL 15):** Custom reports not built into the UI are generated via schema-guided + few-shot SQL targeting **strictly** tenant-filtered read-only views (`public.v_ai_*`) inside `SET LOCAL TRANSACTION READ ONLY` with a `3000ms` timeout.

---

## 2. Detailed Phase Specifications

### Phase 1: Database Foundation & Safe Read-Only Analytics (`039_v78_ai_copilot_foundation.sql`)

#### A. Tables & Column Security
1. **`public.ai_provider_settings`**
   - Columns:
     - `restaurant_id UUID PRIMARY KEY REFERENCES public.restaurants(id) ON DELETE CASCADE`
     - `provider TEXT NOT NULL CHECK (provider IN ('gemini', 'openai', 'claude'))`
     - `model TEXT NOT NULL`
     - `encrypted_api_key TEXT NOT NULL`
     - `key_iv TEXT NOT NULL`
     - `key_last4 TEXT NOT NULL DEFAULT ''`
     - `voice_mode TEXT NOT NULL DEFAULT 'native_audio' CHECK (voice_mode IN ('native_audio', 'whisper', 'browser_stt'))`
     - `is_enabled BOOLEAN NOT NULL DEFAULT true`
     - `updated_by UUID`
     - `updated_at TIMESTAMPTZ NOT NULL DEFAULT now()`
   - Security:
     - `ENABLE ROW LEVEL SECURITY`
     - `REVOKE ALL ON public.ai_provider_settings FROM PUBLIC, anon, authenticated;`
     - `GRANT SELECT (restaurant_id, provider, model, key_last4, voice_mode, is_enabled, updated_at) ON public.ai_provider_settings TO authenticated;`
     - RLS policy `ai_settings_owner_read` (`FOR SELECT TO authenticated` using `public.has_restaurant_role(restaurant_id, ARRAY['owner'])`).
     - All writes occur strictly through the Edge Function using `service_role` after verifying caller JWT is `owner` of `restaurant_id`.

2. **`public.ai_action_proposals`**
   - Columns:
     - `id UUID PRIMARY KEY DEFAULT gen_random_uuid()`
     - `restaurant_id UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE`
     - `created_by UUID NOT NULL`
     - `tool_name TEXT NOT NULL`
     - `summary_ar TEXT NOT NULL`
     - `payload_json JSONB NOT NULL`
     - `dry_run_preview JSONB NOT NULL DEFAULT '{}'::jsonb`
     - `idempotency_key TEXT NOT NULL`
     - `status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'executed', 'cancelled', 'expired', 'failed'))`
     - `execution_result JSONB`
     - `expires_at TIMESTAMPTZ NOT NULL DEFAULT (now() + interval '10 minutes')`
     - `created_at TIMESTAMPTZ NOT NULL DEFAULT now()`
     - `executed_at TIMESTAMPTZ`
     - `UNIQUE (restaurant_id, idempotency_key)`
   - Indexes: `(restaurant_id, created_at DESC)`, `(restaurant_id, status)`.
   - Security:
     - `ENABLE ROW LEVEL SECURITY`
     - `REVOKE ALL ON public.ai_action_proposals FROM PUBLIC, anon;`
     - `GRANT SELECT ON public.ai_action_proposals TO authenticated;`
     - RLS policy `ai_proposals_mgr_read` (`FOR SELECT TO authenticated` using `public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager'])`).

3. **`public.ai_action_logs`** (Immutable Audit Trail)
   - Columns:
     - `id UUID PRIMARY KEY DEFAULT gen_random_uuid()`
     - `restaurant_id UUID NOT NULL REFERENCES public.restaurants(id) ON DELETE CASCADE`
     - `actor_user_id UUID NOT NULL`
     - `actor_role TEXT NOT NULL`
     - `event_type TEXT NOT NULL CHECK (event_type IN ('chat_read', 'custom_sql_report', 'proposal_created', 'proposal_executed', 'proposal_cancelled', 'proposal_failed', 'settings_updated'))`
     - `provider TEXT`
     - `model TEXT`
     - `tool_name TEXT`
     - `proposal_id UUID REFERENCES public.ai_action_proposals(id) ON DELETE SET NULL`
     - `request_summary TEXT NOT NULL DEFAULT ''`
     - `sql_executed TEXT`
     - `status TEXT NOT NULL DEFAULT 'ok'`
     - `error_message TEXT`
     - `latency_ms INTEGER`
     - `created_at TIMESTAMPTZ NOT NULL DEFAULT now()`
   - Immutability Trigger: `BEFORE UPDATE OR DELETE` raises `IMMUTABLE_AI_LOG`.
   - Security: `REVOKE ALL FROM PUBLIC, anon; GRANT SELECT ON public.ai_action_logs TO authenticated;` with RLS policy `owner`/`manager` read-only.

#### B. Tenant-Scoped Read-Only Analytics Views (`public.v_ai_*`)
Create views that enforce `WHERE restaurant_id = NULLIF(current_setting('app.ai_restaurant_id', true), '')::uuid` AND exclude all secrets/PINs/tokens:
- `public.v_ai_accounts` (`chart_of_accounts`)
- `public.v_ai_journal_entries` (`journal_entries`)
- `public.v_ai_journal_lines` (`journal_lines` joined with `journal_entries` & `chart_of_accounts`)
- `public.v_ai_orders` (`orders`)
- `public.v_ai_order_items` (`order_items` joined with `orders`)
- `public.v_ai_products` (`products`)
- `public.v_ai_variants` (`product_variants` — includes `cost_price`, `moving_avg_cost`, `stock_qty` because ONLY `owner`/`manager` can query via `run_ai_readonly_report`)
- `public.v_ai_suppliers` (`suppliers`)
- `public.v_ai_purchases` (`purchase_invoices`)
- `public.v_ai_expenses` (`operating_expenses`)
- `public.v_ai_returns` (`returns`)
- `public.v_ai_couriers` (`couriers` — strictly EXCLUDING `pin_hash`!)

`REVOKE ALL` on all `v_ai_*` views from `PUBLIC, anon, authenticated` (only accessible inside `run_ai_readonly_report`).

#### C. Safe RPCs in `039_v78_ai_copilot_foundation.sql`
1. **`public.run_ai_readonly_report(p_restaurant_id UUID, p_sql TEXT, p_max_rows INTEGER DEFAULT 200) RETURNS JSONB`**
   - `SECURITY DEFINER`, `SET search_path = public`.
   - Verifies `public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager'])`.
   - Validates `p_max_rows` clamped to `1..500`.
   - Normalizes & validates `p_sql`:
     - Must start with `SELECT` or `WITH` (case-insensitive after `btrim`).
     - Rejects `;`, `--`, `/*`, `*/`, `\`.
     - Rejects any forbidden keyword (`\m(insert|update|delete|drop|alter|truncate|grant|revoke|copy|create|replace|do|call|execute|set|reset|lock|vacuum|analyze|explain|listen|notify|prepare|deallocate|discard|security|definer)\M`).
     - Rejects any table reference outside `v_ai_*` (specifically rejects `auth.`, `pg_`, `information_schema`, `storage.`, and verifies every `FROM`/`JOIN` identifier matches `v_ai_[a-z_]+` or a CTE alias).
   - Executes `PERFORM set_config('app.ai_restaurant_id', p_restaurant_id::text, true);`, `SET LOCAL statement_timeout = '3000ms';`, `SET LOCAL default_transaction_read_only = on;` (or `SET TRANSACTION READ ONLY` guard).
   - Wraps `p_sql` as `SELECT COALESCE(jsonb_agg(to_jsonb(q)), '[]'::jsonb) FROM (SELECT * FROM (<p_sql>) _sub LIMIT <p_max_rows + 1>) q`.
   - Returns `{ ok: true, rows: [...], row_count: N, truncated: boolean }`.
   - `REVOKE ALL FROM PUBLIC, anon; GRANT EXECUTE TO authenticated;`.

2. **`public.ai_create_chart_account(p_restaurant_id UUID, p_code TEXT, p_name_ar TEXT, p_account_type TEXT, p_parent_code TEXT DEFAULT NULL, p_is_group BOOLEAN DEFAULT false) RETURNS JSONB`**
   - `SECURITY DEFINER`, `SET search_path = public`.
   - Verifies `has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager'])`.
   - Validates `p_code`, `p_name_ar`, `p_account_type IN ('asset','liability','equity','revenue','expense')`, derives `normal_balance`, resolves optional `parent_id` by `p_parent_code`, inserts with `is_system = false`, returns `{ ok: true, account_id, code, name_ar }`.
   - `REVOKE ALL FROM PUBLIC, anon; GRANT EXECUTE TO authenticated;`.

3. **Check `post_manual_journal_entry`:** Verify whether an RPC for posting balanced manual journal entries already exists in `005..038`. If not (or if it lacks `owner`/`manager` check / 3dp LYD validation), add `public.ai_post_manual_journal_entry(p_restaurant_id UUID, p_posting_date DATE, p_description TEXT, p_lines JSONB, p_idempotency_key TEXT)` enforcing `SUM(debit) = SUM(credit) > 0`, active leaf accounts, open fiscal period, and `is_system` safety.

#### D. Phase 1 Verification Gate (`tests/test_v78_p1_ai_db.sh`)
Must verify on live PG15:
1. `anon` and `cashier` CANNOT read `ai_provider_settings`, `ai_action_proposals`, `ai_action_logs`, or call `run_ai_readonly_report` / `ai_create_chart_account`.
2. `owner` CANNOT `SELECT encrypted_api_key` or `key_iv` from `ai_provider_settings` (permission denied), while `SELECT provider, model, key_last4` succeeds.
3. `run_ai_readonly_report` returns exact tenant rows from `v_ai_orders`/`v_ai_expenses`, NEVER leaks Restaurant B's rows even if `WHERE` is omitted, and REJECTS SQL injection (`; DROP TABLE`, `DELETE`, `auth.users`, `ai_provider_settings`, `public.orders`).
4. `ai_action_logs` rejects `UPDATE` and `DELETE` (`IMMUTABLE_AI_LOG`).
5. `ai_create_chart_account` creates a valid non-system account and rejects duplicate codes or invalid types.
6. All 7 existing test suites PASS with 0 regressions.

---

### Phase 2: Multi-Provider Edge Function Core, Vault & Read Tools

#### Artifacts
- `supabase/functions/ai-copilot/vault.ts`: Web Crypto `AES-256-GCM` encrypt/decrypt using `Deno.env.get('AI_VAULT_SECRET')`.
- `supabase/functions/ai-copilot/providers.ts`: Unified factory using `Vercel AI SDK` (`npm:ai`, `npm:@ai-sdk/google`, `npm:@ai-sdk/openai`, `npm:@ai-sdk/anthropic`) creating a provider instance dynamically from the merchant's decrypted key and selected model (supports free & paid tiers, e.g. `gemini-2.5-flash`, `gpt-4o-mini`, `claude-3-5-sonnet-latest`, plus custom model string).
- `supabase/functions/ai-copilot/schema-context.ts`: Compact Arabic+English documentation of all `v_ai_*` views + 8 verified Few-Shot SQL examples (expenses by category, top products by net margin, supplier balances, courier pending COD, daily sales trend, low-stock variants, monthly return rate, customer deposit liabilities).
- `supabase/functions/ai-copilot/tools-read.ts`:
  - `get_income_statement`, `get_balance_sheet`, `get_trial_balance`, `get_general_ledger`, `get_reconciliation_report`, `get_daily_executive_summary`
  - `search_suppliers`, `search_products_and_variants`, `search_orders`, `search_chart_of_accounts`, `search_couriers`, `search_promo_codes`
  - `run_custom_report` (invokes `run_ai_readonly_report` using caller's JWT and returns structured columns/rows for table rendering).
- `supabase/functions/ai-copilot/index.ts`:
  - Strict CORS + JWT verification via Supabase client.
  - Role check via `resolve_my_restaurant_role` (`owner`/`manager` only; `owner` only for `/settings` and `/test-connection`).
  - Endpoints via `action` field in JSON body:
    - `save_settings` (encrypts key, stores `key_last4`, verifies `owner`)
    - `test_connection` (performs a lightweight 1-token ping against chosen provider)
    - `chat` (accepts text and/or base64 audio; passes native audio directly to Gemini, transcribes via Whisper for OpenAI, runs multi-step tool loop with `maxSteps: 6`, logs to `ai_action_logs`).
- `supabase/functions/ai-copilot/README.md`: Deployment & secret setup guide (`AI_VAULT_SECRET`).
- `tests/test_v78_p2_edge_core.mjs`: Unit tests covering AES-256-GCM encryption/decryption, wrong-key failure, provider factory routing, schema-context completeness, and strict RBAC rejection.

#### Phase 2 Verification Gate
- `node tests/test_v78_p2_edge_core.mjs` PASS + TypeScript/syntax check + all Phase 1 & existing 7 suites PASS.

---

### Phase 3: Full ERP Write-Tool Registry & Signed Proposal Executor

#### Artifacts
- `supabase/functions/ai-copilot/tools-write.ts`:
  - System Prompt Enforcement: *"You MUST NEVER claim a write action has been executed. Call the corresponding `propose_*` tool. If any required parameter (supplier, payment method, account, item, price, or quantity) is missing or ambiguous, ask the user in Arabic instead of guessing."*
  - **Every write tool runs server-side Dry-Run validation** (resolves names -> exact `UUID`s in the merchant's `restaurant_id`, computes 3dp LYD totals deterministically, validates debit=credit balance, checks active leaf accounts/variants) and inserts a `pending` row into `public.ai_action_proposals` (10-minute TTL, unique `idempotency_key`), returning `{ proposal_id, summary_ar, dry_run_preview, expires_at }` to the UI.
  - **Complete Write-Tool Coverage (14 Tools):**
    1. `propose_purchase_invoice` -> `post_purchase_invoice`
    2. `propose_supplier_payment` -> `record_supplier_payment`
    3. `propose_create_supplier` -> inserts into `public.suppliers`
    4. `propose_manual_journal_entry` -> `post_manual_journal_entry` / `ai_post_manual_journal_entry`
    5. `propose_create_coa_account` -> `ai_create_chart_account`
    6. `propose_operating_expense` -> `post_operating_expense`
    7. `propose_owner_equity` -> `post_owner_equity_transaction`
    8. `propose_opening_balances` -> `post_opening_balances`
    9. `propose_inventory_adjustment` -> `post_inventory_adjustment`
    10. `propose_customer_deposit` / `propose_refund_deposit` -> `record_customer_deposit_accounting` / `refund_customer_deposit_accounting`
    11. `propose_order_sale_posting` -> `post_order_sale_accounting`
    12. `propose_return_or_exchange` -> `post_return_or_exchange_accounting`
    13. `propose_courier_settlement` -> `settle_courier_cod_accounting`
    14. `propose_catalog_or_ops_action` -> create/update product price, promo code, delivery zone, or courier via existing audited RPCs/tables.
- `supabase/functions/ai-copilot/executor.ts`:
  - Handles `action: 'execute_proposal'` and `action: 'cancel_proposal'`.
  - Atomically locks/validates `proposal.status === 'pending'` and `proposal.expires_at > now()` and `proposal.restaurant_id === verified_restaurant_id`.
  - Executes the mapped RPC using the **caller's authenticated Supabase JWT** (so all PG15 RLS, triggers, and `auth.uid()` checks run identically to manual UI clicks).
  - Marks proposal `executed` (or `failed` with exact error message) and appends an immutable row to `ai_action_logs`.
- `tests/test_v78_p3_write_proposals.mjs`:
  - Verifies unbalanced journal entries are blocked in Dry-Run.
  - Verifies ambiguous supplier/product names return clarification instead of creating a proposal.
  - Verifies `propose_*` NEVER calls mutation RPCs directly.
  - Verifies double-execution / expired proposals are rejected idempotently.

#### Phase 3 Verification Gate
- `node tests/test_v78_p3_write_proposals.mjs` PASS + all previous suites PASS.

---

### Phase 4: Admin UI Copilot Drawer, Generative Approval Cards, Custom Report Exporter & Voice

#### Artifacts
- **`_headers`:** Update ONLY `Permissions-Policy` line from:
  `Permissions-Policy: camera=(), microphone=(), payment=()`
  to:
  `Permissions-Policy: camera=(), microphone=(self), payment=()`
  *(CRITICAL: Without `microphone=(self)`, browser `getUserMedia` / `SpeechRecognition` is silently blocked in production!)*
- **`js/supabase-client.js`:** Add `invokeAiCopilot(payload)` calling `${url}/functions/v1/ai-copilot` with the authenticated staff JWT and `AbortController` timeout (45s for LLM/voice).
- **`js/admin-ai-copilot.js`:** New CSP-compliant Vanilla JS module (zero inline `onclick`, zero external CDN, full Arabic RTL dark-mode matching `admin.html`):
  1. **Owner AI Settings Section** (rendered inside Settings tab for `owner` only):
     - Provider dropdown: `Google Gemini` / `OpenAI (ChatGPT)` / `Anthropic (Claude)`
     - Model selector with recommended free & paid presets + custom model ID field
     - Masked API Key input (never pre-filled with secret; shows `••••last4` badge when configured)
     - Voice mode selector (`صوت مباشر (Gemini)` / `Whisper (OpenAI)` / `المتصفح (عربي/ليبي)`)
     - Buttons: **«حفظ الإعدادات»** and **«اختبار الاتصال»** (wrapped with `withButtonLock`)
  2. **AI Copilot Drawer / Tab** (visible strictly to `owner` and `manager`; completely hidden from `cashier`):
     - Text box + **Microphone button** (`MediaRecorder` audio capture for Gemini/Whisper + `SpeechRecognition` `ar-LY` fallback with editable transcript).
     - **Generative UI Proposal Cards:** Renders structured Arabic preview table (items, quantities, 3dp LYD prices, totals, journal debit/credit lines, or new account details), expiry countdown, and explicit **«اعتماد وتنفيذ»** + **«إلغاء»** buttons (both locked with `withButtonLock`). After execution, updates card state to `✓ تم التنفيذ` and triggers `hydrateAdminFromCloud` + `renderAll()` so the admin UI reflects the new invoice/entry immediately.
     - **Custom Report Table Card:** Renders dynamic columns & rows from `run_custom_report`, with 3dp LYD formatting, **«تصدير CSV»** (with strict CSV formula-injection neutralization prefixing `=`, `+`, `-`, `@`), and **«طباعة»**.
- **`admin.html` & `js/admin-app.js`:** Include `<script src="js/admin-ai-copilot.js"></script>` before `admin-app.js`, mount the Copilot toggle button & Settings panel for `owner`/`manager` only.
- **`tests/test_v78_p4_ui_and_csp.sh`:** Verifies `node --check`, `_headers` `microphone=(self)`, `audit_static_and_syntax.sh` (`5/5 PASS`), cashier RBAC exclusion, and CSV injection neutralization.

#### Phase 4 Verification Gate (Final Release `v7.8.0`)
- All 11 verification suites (`test_v78_p1..p4`, `test_v77_p0..p2`, `test_v76_redteam_regression.sh`, `test_pg15_full_erp.sh`, `test_contract_drift.py`, `audit_static_and_syntax.sh`) MUST PASS with 0 errors and 0 regressions.

---

## 3. Ready-to-Use Prompt for Any New Conversation

Copy and paste this exact prompt when uploading the latest project `.zip` in a new chat:

```text
أرفقت لك أحدث نسخة كاملة من مشروع Orbit Boutique Women.
اقرأ ملف `AI_COPILOT_MASTER_PLAN_v7_8.md` بالكامل أولاً، والتزم بجميع القواعد والضوابط المذكورة في القسم 0 بدون أي استثناء.
نفّذ **المرحلة التالية غير المكتملة فقط** بحذافيرها، ثم شغّل حزمة اختباراتها الجديدة مع جميع حزم اختبارات التراجع الموجودة في المشروع وتأكد من نجاحها بالكامل بصفر أخطاء وصفر تراجعات.
بعد النجاح، حدّث جدول حالة المراحل داخل `AI_COPILOT_MASTER_PLAN_v7_8.md`، ثم سلّمني نسخة كاملة جديدة من المشروع (`.zip`) وتوقف عند بوابة المرحلة.
```
