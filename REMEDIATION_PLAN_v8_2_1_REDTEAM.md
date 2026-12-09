# Orbit Boutique Women — Red-Team Remediation Plan (`v8.2.1-redteam-hardening`)

- **Baseline Tag:** `v8.2.0-release` (`3db2d35`)
- **Active Branch:** `fix/v8.2.1-redteam-hardening`
- **Deployment Model:** Single-Tenant Libyan Women's Fashion Store & IFRS/IAS 2 ERP (`LYD`, `NUMERIC(15,3)`, `0.000` reconciliation tolerance, `Africa/Tripoli`)
- **Migration Policy:** Strictly append-only, 100% idempotent migrations (`049`, `050`, `051`). **ZERO edits to `core.sql`, `store.sql`, or `001`–`048`.**
- **Workflow:** STOP-Gated staged execution with live PostgreSQL 15 + Node.js proof suites before every commit.

---

## Phase 1 — P0 Blockers (`RT-01`..`RT-04`) — COMPLETED & VERIFIED (`v8.2.1-P1-redteam-p0`)
- **`RT-01` (AI Read-Only SQL Kernel Isolation):** `supabase/migrations/049_v821_p0_redteam_blockers.sql`
  - Created `NOLOGIN` role `ai_readonly_executor` with `SELECT` strictly on the 12 `v_ai_*` views (zero privileges on `restaurant_marketing_secrets`, `orders`, `ai_provider_settings`, etc.).
  - Delegated `EXECUTE` from `run_ai_readonly_report` to `public._exec_ai_readonly_sql(TEXT)` owned by `ai_readonly_executor` (`SECURITY DEFINER`).
- **`RT-02` (AI Proposal Execution TOCTOU Race):** `049` + `supabase/functions/ai-copilot/executor.ts`
  - Added `'executing'` to `ai_action_proposals_status_check` and implemented atomic `pending -> executing` claim before `runSignedPayload` (concurrent race returns `409`).
- **`RT-03` (Meta CAPI Role Resolution):** `supabase/functions/meta-capi-dispatch/index.ts`
  - Replaced broken `get_my_restaurant_role` call with `resolve_my_restaurant_role({ p_target_ref })` + `is_owner` / `restaurant_staff` role resolution (`owner`/`manager` allowed, `cashier` blocked `403`).
- **`RT-04` (Cashier Shift Close Zero-Sweep & Cash Refunds):** `049`
  - Fixed `close_cashier_shift` so `v_sweep_amount = 0` skips `post_treasury_transfer` cleanly, and computed real `v_cash_refunds` from `returns` + `customer_wallet_transactions`.
- **Proof:** `tests/test_v821_p0_regression.sh` (4/4 PASS + `049` idempotency + `0.000` recon).

---

## Phase 2 — P1 Hardening (`RT-05`..`RT-07`) — COMPLETED & VERIFIED (`v8.2.1-P2-redteam-p1`)
- **`RT-05` (Treasury Transfer Cashier Scope Lockdown):** `supabase/migrations/050_v821_p1_treasury_transfer_rbac.sql`
  - Replaced `public.post_treasury_transfer` (exact 10-arg signature preserved).
  - Enforces strict cashier scope on `shift_sweep`: `v_from.treasury_type = 'cash_drawer'` (`FORBIDDEN_TREASURY_SOURCE`), `v_to.treasury_type <> 'cash_drawer'` (`FORBIDDEN_TREASURY_DESTINATION`), and active `open` shift on `v_from.id` in `public.cashier_shifts` (`NO_OPEN_SHIFT_FOR_SWEEP`).
- **`RT-06` (Meta CAPI Edge Function Hardening):** `supabase/functions/meta-capi-dispatch/index.ts`
  - Replaced `Access-Control-Allow-Origin: *` with `ALLOWED_ORIGINS` allowlist (`buildCorsHeaders`, closed by default for untrusted origins, localhost dev allowed, `Vary: Origin`).
  - Added `fetchWithTimeout` (`AbortController`, default `8000ms`, returns `504 UPSTREAM_TIMEOUT`) on all 5 Supabase calls + Meta Graph API call.
  - Moved Meta Graph auth from `?access_token=` query param to `Authorization: Bearer ${capiToken}` header.
  - Surfaced `record_meta_capi_dispatch` HTTP failure explicitly via `audit_log_recorded` & `audit_log_status`.
- **`RT-07` (AI Copilot Audio Cap & Provider Timeouts):** `supabase/functions/ai-copilot/index.ts`, `providers.ts`
  - Added `MAX_AUDIO_BASE64_CHARS = 14_000_000` (~10MB, returns `413 AUDIO_PAYLOAD_TOO_LARGE`) BEFORE both `native_audio` and Whisper branches.
  - Added `AbortController` `45s` timeout (`abortSignal: genController.signal`, returns `504 AI_PROVIDER_TIMEOUT`) to `aiSdk.generateText` in `index.ts`, and `15s` timeout to `testProviderConnection` in `providers.ts`.
- **Proof:** `tests/test_v821_p1_regression.sh` (3/3 PASS + 52 SQL scripts + `050` idempotency + `0.000` recon) + all 6 zero-regression gates PASS.

---

## Phase 3 — P2 Hardening (`RT-08`) — COMPLETED & VERIFIED (`v8.2.1-redteam-release`)

Create append-only idempotent migration **`supabase/migrations/051_v821_p2_redteam_hardening.sql`**, patch the two Edge Functions below, and create **`tests/test_v821_p2_regression.sh`**.

### Exact Surgical Fixes Required for `RT-08`
1. **Lock `base_url` + Add Rate Limit & Row `LIMIT` in `meta-catalog-feed` and `llms-txt`:**
   - **`supabase/functions/meta-catalog-feed/index.ts` (line `149`, `165`):**
     - Do NOT trust arbitrary `url.searchParams.get("base_url")` for link generation (prevents link/phishing poisoning in catalog feeds).
     - Ignore untrusted `base_url` query param (or validate strictly against `ALLOWED_ORIGINS` / canonical store URL stored in DB `store_policies.canonical_url` / `restaurant_marketing_secrets.storefront_base_url`).
     - Add `AbortController` timeout (`8000ms`, `504`) on upstream Supabase RPC fetch.
   - **`supabase/functions/llms-txt/index.ts` (line `132`, `148`):**
     - Same `base_url` lockdown: ignore untrusted `base_url` query param (rely on DB `store_policies.canonical_url` or validated `ALLOWED_ORIGINS`).
     - Add `AbortController` timeout (`8000ms`, `504`) on upstream Supabase RPC fetch.
   - **`supabase/migrations/051_v821_p2_redteam_hardening.sql`:**
     - Upgrade `get_meta_catalog_feed_rows` (originally `047:1149-1224`): add per-IP / per-store rate limit check via existing `_check_rate_limit` (if applicable or guard `p_limit` capped at e.g. `LEAST(GREATEST(COALESCE(p_limit, 500), 1), 2000)` — **preserve exact existing RPC signature** so `test_contract_drift.py` reports 0 drifts! Add `LIMIT 2000` inside the query and prefer DB canonical URL over untrusted `p_base_url` when DB URL is configured).
     - Upgrade `get_llms_txt_payload` (originally `048:638-712`): prefer DB `store_policies.canonical_url` over untrusted `p_base_url`, keep `LIMIT 200` and zero cost exposure.
2. **Fix `22P02` Crash in `upsert_abandoned_cart` (`046_v81_p2_waitlist_and_abandoned_carts.sql:440`):**
   - Currently: `NULLIF(regexp_replace(COALESCE(elem->>'unit_price', '0'), '[^0-9.]', '', 'g'), '')::numeric` crashes with `22P02 invalid input syntax for type numeric: "1.2.3"` when `unit_price` contains multiple dots (e.g. `"1.2.3"` or `"."`).
   - Fix in `051`: replace with safe regex extraction/guard:
     ```sql
     CASE
       WHEN COALESCE(elem->>'unit_price', '') ~ '^\s*[0-9]+(\.[0-9]+)?\s*$'
         THEN GREATEST(0.000, ROUND(btrim(elem->>'unit_price')::numeric, 3))
       ELSE 0.000
     END
     ```
   - Preserve exact RPC signature & `anon, authenticated` grants.
3. **Reverse `marketing_campaigns.budget_used_lyd` on Cancelled / Failed COD Orders (`047_v82_p1_meta_capi_catalog_and_campaigns.sql:758-776`):**
   - Currently `create_odoo_store_order` increments `marketing_campaigns.budget_used_lyd` when a campaign auto-coupon is applied, but cancelling the order or marking failed COD delivery never releases that budget.
   - Fix in `051`: add an idempotent trigger or guard column (`campaign_budget_released BOOLEAN NOT NULL DEFAULT false` on `public.orders`) + `AFTER UPDATE OF status ON public.orders` trigger (`trg_orders_release_campaign_budget`) that, when an order transitions into `('cancelled', 'failed_delivery')` (and has `promo_code` + `discount_amount > 0` + `NOT campaign_budget_released`), atomically decrements `marketing_campaigns.budget_used_lyd = GREATEST(0.000, ROUND(budget_used_lyd - OLD.discount_amount, 3))` for the matching `auto_coupon_id` and marks `campaign_budget_released = true` (preventing double-release). Verify zero interference with accounting triggers or `trg_orders_posted_invoice_guard`.

### Phase 3 Verification & Final Release Gates (MUST ALL PASS 100%)
1. `/bin/bash tests/test_v821_p2_regression.sh` (NEW — proves all 3 `RT-08` fixes on live PG 15 + Node.js + `051` idempotency + `0.000` reconciliation).
2. `/bin/bash tests/audit_static_and_syntax.sh`
3. `python3 tests/test_contract_drift.py` (0 drifts across all 51 migrations)
4. `node tests/test_v78_p3_write_proposals.mjs`
5. `/bin/bash tests/test_v821_p0_regression.sh`
6. `/bin/bash tests/test_v821_p1_regression.sh`
7. `/bin/bash tests/test_v80_p3_pos_shifts.sh`
8. `/bin/bash tests/test_v82_p1_meta_capi_catalog.sh`
9. `/bin/bash tests/test_v82_p2_rfm_seo_geo.sh`
10. `/bin/bash tests/test_pg15_full_erp.sh` (update migration count / idempotency loop if appropriate, or verify it passes cleanly).

### Known Environment Quirks
- Always run bash scripts with `/bin/bash tests/<script>.sh` (not bare `bash`).
- Node.js is `v18.20.4`; use `stripTypeScriptToJs` from `tests/test_v78_p3_write_proposals.mjs` when unit-testing Deno `.ts` Edge Functions in Node.
- `public.restaurants` columns for test inserts: `(name, slug, owner_id, is_active)` (no `subscription_status` column).
- `public.seed_default_coa(v_rest)` and `public.post_opening_balances(v_rest, CURRENT_DATE, 5000.000, 0.000, '[]'::jsonb, 'REF', 'Note')` are the exact bootstrap RPCs.
- `run_exact_reconciliation_audit(v_rest, CURRENT_DATE)` returns JSONB with top-level `"passed": true`.
