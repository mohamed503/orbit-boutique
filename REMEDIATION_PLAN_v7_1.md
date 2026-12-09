# Orbit Boutique Women ERP — Red-Team Hotfix Remediation Plan (`v7.1.0-hotfix`)

- **Project:** `orbit_boutique_women`
- **Baseline Tag:** `v7.0.0-hardened-release` (commit `9db15cf`)
- **Currency & Timezone:** Libyan Dinar `LYD 3dp` (`0.001` dirham, `NUMERIC(15,3)`) · `Africa/Tripoli` (`UTC+2`)
- **Architecture:** Zero External CDN · Strict CSP · Mobile-First RTL (`390×844` & `1280×800`) · Supabase Free Tier + Cloudflare Pages
- **Execution Policy (STRICT):**
  1. Execute **one step at a time** (`single-step-with-stop-gate`) with an atomic Git commit per step.
  2. Every step MUST pass **Zero-Regression Verification** (`tests/audit_static_and_syntax.sh` + live PostgreSQL 15.20 tests + Node.js unit assertions) before committing.
  3. At the end of every phase: merge cleanly to `main`, create an annotated Git tag, update `PROGRESS.json` and `HANDOFF.md`, and package the full repository (including `.git`) as a `.zip` handoff archive for seamless continuation in a new session.

---

## Phase 1 — P0 Production Blockers (`fix/v71-phase1-p0-blockers` → Tag: `v7.1.0-P1-p0-blockers`)

### Step `V7.1-1.1` (`P0-1`) — Fix `anon` Checkout Crash & Double-Deduction Regression in `fetchLiveVariantStock`
- **Target File:** `js/supabase-client.js:491-522`
- **Root Cause:** `fetchLiveVariantStock` queries `select: 'id,stock_qty,reserved_qty,is_active,is_dynamic'` as `{ auth: 'anon' }`, but `anon` has `SELECT` revoked on `product_variants.reserved_qty` (`42501: permission denied`), crashing 100% of Cloud storefront checkouts. Furthermore, `available_qty: Math.max(0, stockQty - reservedQty)` violates migration `013`'s invariant (`stock_qty` is already net available-to-sell; `reserved_qty` is informational only).
- **Exact Fix:**
  - Change `select` to `'id,stock_qty,is_active,is_dynamic'`.
  - Compute `available_qty: Math.max(0, stockQty)` (remove `reserved_qty` subtraction; keep `reserved_qty: 0` or omit subtraction).
- **Zero-Regression Verification:**
  - PG 15 under `SET LOCAL ROLE anon`: `SELECT id, stock_qty, is_active, is_dynamic FROM public.product_variants LIMIT 1` succeeds with `0` errors; `cost_price`, `moving_avg_cost`, `reserved_qty` remain denied.
  - Node.js unit test: `verifyCartStockLive` allows `qty=2` when `stock_qty=2` and rejects `qty=3` with shortage `available=2`.
  - `tests/audit_static_and_syntax.sh`: 5/5 PASS.

### Step `V7.1-1.2` (`P0-3`) — Fix 100% Cloud Promo Code Rejection (`res.valid` vs `res.ok`)
- **Target File:** `js/boutique-core.js:476-495`
- **Root Cause:** `public.validate_promo_code` returns `{ ok: true, code, discount_type, discount_value, discount_amount, free_delivery }` (or `{ ok: false, error }`), whereas `BoutiqueDB.validateCouponAsync` checks `if (res && res.valid)` and returns `res.reason || 'not_found'`, rejecting 100% of valid Cloud promo codes.
- **Exact Fix:**
  - Check `if (res && (res.ok === true || res.valid === true))` and return `(res && (res.error || res.reason)) || 'not_found'` on failure.
- **Zero-Regression Verification:**
  - Node.js unit test against actual `validate_promo_code` JSONB shape (`{ ok: true, discount_amount: 20 }`) returns `{ valid: true, discountAmount: 20 }`; `{ ok: false, error: 'انتهت صلاحية كود الخصم' }` returns `{ valid: false, reason: 'انتهت صلاحية كود الخصم' }`.
  - Local fallback mode (non-cloud) continues to work identically.

### Step `V7.1-1.3` (`P0-4`) — Fix `closeFiscalPeriod` Parameter Contract Drift
- **Target File:** `js/supabase-client.js:1083-1088`
- **Root Cause:** `OrbitSupabaseClient.closeFiscalPeriod` passes `p_fiscal_period_id`, while `public.close_fiscal_period` expects `p_period_id`, causing `PGRST202` on every period close attempt.
- **Exact Fix:**
  - Rename payload key from `p_fiscal_period_id` to `p_period_id`.
- **Zero-Regression Verification:**
  - Live PG 15 call `public.close_fiscal_period(p_period_id := ..., p_lock := false)` succeeds cleanly.
  - Node.js contract assertion verifies `closeFiscalPeriod` sends `{ p_period_id, p_lock }`.

### Step `V7.1-1.4` (`P0-2`) — Fix `record_customer_deposit_accounting` & `refund_customer_deposit_accounting` Idempotent Replay Corruption
- **Target File:** `supabase/migrations/026_v71_accounting_security_hotfix.sql` (Part A)
- **Root Cause:** `record_customer_deposit_accounting` calls `post_journal_entry` with `p_idempotency_key`, but ignores `v_je_res->>'idempotent_replay' = 'true'` and still executes `UPDATE public.orders SET deposit_paid = deposit_paid + v_amt`. Retrying with the same key doubles `orders.deposit_paid` while `GL 2120` only has one credit, driving `GL 2120` negative upon sale posting.
- **Exact Fix:**
  - Immediately after `post_journal_entry` in both `record_customer_deposit_accounting` and `refund_customer_deposit_accounting`, short-circuit and return `{ ok: true, idempotent_replay: true, ... }` when `COALESCE((v_je_res->>'idempotent_replay')::boolean, false)` is true.
- **Zero-Regression Verification:**
  - Live PG 15 test: calling `record_customer_deposit_accounting` twice with the same `p_idempotency_key` keeps `orders.deposit_paid = 50.000`, `GL 2120 = 50.000`, and after `post_order_sale_accounting` results in `GL 2120 = 0.000` and balanced Trial Balance (`difference = 0.000`).
  - Re-applying migration `026` is idempotent.

---

## Phase 2 — P1 Accounting Integrity, Security & Concurrency (`fix/v71-phase2-accounting-security` → Tag: `v7.1.0-P2-accounting-security`)

### Step `V7.1-2.1` (`P1-2`) — Fix `record_failed_delivery_accounting` (Non-COD Reversal, Unposted Store Fee, Customer Deposit Bearer)
- **Target File:** `supabase/migrations/026_v71_accounting_security_hotfix.sql` (Part B)
- **Exact Fix:**
  - Move `p_delivery_fee_bearer = 'store'` (`DR OPEX_DELIVERY / CR CASH`) **outside** `IF v_ord.sales_journal_entry_id IS NOT NULL` so unposted failed deliveries still record courier delivery expense.
  - When `sales_journal_entry_id IS NOT NULL`, resolve the actual original collection account (`CASH`, `BANK`, `AR_CUSTOMERS`, or `COD_RECEIVABLE`) from the original `journal_lines` / `payment_method` instead of hardcoding `COD_RECEIVABLE`; reverse `deposit_paid` to `CUSTOMER_DEPOSITS (2120)` if applicable.
  - Implement `p_delivery_fee_bearer = 'customer_deposit'` by debiting `CUSTOMER_DEPOSITS (2120)` up to `LEAST(v_ord.deposit_paid, v_deliv_fee)` and crediting `DELIVERY_REVENUE` (with any remainder absorbed if needed).
- **Zero-Regression Verification:**
  - PG 15 tests: (a) failed posted Cash order keeps `COD_reconciled = true`, (b) failed unposted order with `bearer = 'store'` posts `OPEX_DELIVERY = 20.000`, (c) failed deposit order keeps `Trial Balance` balanced `0.000`.

### Step `V7.1-2.2` (`P1-3`) — Guard `is_dynamic` Variants in `post_order_sale_accounting`
- **Target File:** `supabase/migrations/026_v71_accounting_security_hotfix.sql` (Part C)
- **Exact Fix:**
  - Select `COALESCE(pv.is_dynamic, false) AS is_dynamic` inside the `order_items` loop of `post_order_sale_accounting` and skip COGS calculation and `stock_movements` cost-stamping for `is_dynamic = true` variants.
- **Zero-Regression Verification:**
  - PG 15 test: posting a sale for an `is_dynamic = true` variant with `cost_price = 120.000` yields `cogs_total = 0.000` and keeps 3-way Inventory Reconciliation `is_reconciled = true`.

### Step `V7.1-2.3` (`P1-1`) — Harden Trusted Client IP Extraction for `enforce_rpc_rate_limit`
- **Target File:** `supabase/migrations/026_v71_accounting_security_hotfix.sql` (Part D)
- **Exact Fix:**
  - Add internal `SECURITY DEFINER` helper `public._extract_trusted_client_ip()` (revoked from `PUBLIC, anon, authenticated`) that ignores spoofable client `cf-connecting-ip` on direct Supabase API calls and extracts `x-real-ip` or the **rightmost** proxy-appended IP in `x-forwarded-for`.
  - Wire `create_odoo_store_order`, `validate_promo_code`, `get_loyalty_status`, and `courier_login` to use `public._extract_trusted_client_ip()`.
- **Zero-Regression Verification:**
  - PG 15 test: rotating `cf-connecting-ip` with fixed `x-real-ip` triggers `RATE_LIMIT_EXCEEDED` on the 11th `create_odoo_store_order` call.

### Step `V7.1-2.4` (`P1-5`) — Lock Down Cashier Direct Writes on `delivery_assignments`, `restaurant_daily_counters`, `cashier_shifts`
- **Target File:** `supabase/migrations/026_v71_accounting_security_hotfix.sql` (Part E)
- **Exact Fix:**
  - Replace `FOR ALL` policies (`staff_manage_assignments`, `staff_manage_daily_counters`, `shifts_staff_all`) with `SELECT` for `owner/manager/cashier` and `INSERT/UPDATE/DELETE` restricted to `owner/manager` only (keeping `cashier` shift insert/update scoped strictly to `opened_by = auth.uid()` on open shifts if required, and blocking `DELETE` for `cashier`).
- **Zero-Regression Verification:**
  - PG 15 test under `SET LOCAL ROLE authenticated` (`cashier`): `INSERT`/`UPDATE`/`DELETE` on `restaurant_daily_counters` and `delivery_assignments` and `DELETE` on `cashier_shifts` are all blocked by RLS.

### Step `V7.1-2.5` (`P1-4`) — Lock Remaining Financial/Inventory Buttons & Fix Split/Paginated COD Settlement
- **Target File:** `js/admin-app.js:2941-3010,3079-3117`
- **Exact Fix:**
  - Wrap `[data-inc-st]`, `[data-dec-st]`, `[data-arc-var]`, and `[data-settle-c]` in `_guard().withButtonLock(...)`.
  - Replace volatile `Date.now()` idempotency keys with `_guard().getActionIdempotencyKey(...)` + `clearActionIdempotencyKey(...)` on success.
  - In `[data-settle-c]`, fetch all unsettled delivered orders for `c.id` directly from cloud (`courier_id=eq.${c.id}&cod_settled=eq.false&status=eq.delivered&sales_journal_entry_id=not.is.null`) instead of reading only the 20-row paginated `storeState.orders`, and handle split Cash+Bank settlement accurately without silently coercing to `cash`.
- **Zero-Regression Verification:**
  - Node.js unit tests verify double-click lock, stable idempotency key across retries, and full unsettled order fetch.

---

## Phase 3 — P2 Polish, Deadlock/CSP Hardening & Automated Contract CI (`fix/v71-phase3-ci-polish` → Tag: `v7.1.0-hardened-release`)

### Step `V7.1-3.1` (`P2-1`) — Dynamic Expiry-Aware JWT Refresh in `subscribeNewOrders`
- **Target File:** `js/supabase-client.js:1333-1485`
- **Exact Fix:**
  - Replace fixed 45-minute `setInterval` with `scheduleTokenRefresh()` computing `delayMs = Math.max(60000, expiresAtMs - Date.now() - 5 * 60 * 1000)` via `setTimeout`, re-scheduling after every successful refresh and cleaning up on close/reconnect.
- **Zero-Regression Verification:**
  - Node.js unit test simulates a session expiring in 10 minutes and verifies refresh triggers at ~5 minutes instead of 45 minutes.

### Step `V7.1-3.2` (`P2-2`) — Revoke `PUBLIC` on `track_order_public`, Fix Mixed-Variant Lock Order & Tighten CSP
- **Target Files:** `supabase/migrations/026_v71_accounting_security_hotfix.sql` (Part F), `_headers`
- **Exact Fix:**
  - `REVOKE ALL ON FUNCTION public.track_order_public(UUID, TEXT) FROM PUBLIC; GRANT EXECUTE ON FUNCTION public.track_order_public(UUID, TEXT) TO anon, authenticated;`
  - In `create_odoo_store_order`: resolve all `v_var_id` values first into a temporary array/table, then lock `product_variants` in deterministic `v_var_id ASC` order before decrementing stock.
  - Tighten `_headers` `script-src` from `'self' https://*.supabase.co` to `'self'`.
- **Zero-Regression Verification:**
  - PG 15 catalog check confirms `has_function_privilege('public', 'public.track_order_public(uuid,text)', 'EXECUTE') = false`.
  - `tests/audit_static_and_syntax.sh` 5/5 PASS.

### Step `V7.1-3.3` — Upgrade `tests/test_pg15_full_erp.sh`, Add Contract Drift CI & Sync Docs
- **Target Files:** `tests/test_pg15_full_erp.sh`, `tests/test_contract_drift.py`, `PROGRESS.json`, `HANDOFF.md`
- **Exact Fix:**
  - Extend `tests/test_pg15_full_erp.sh` to apply all 28 SQL files (`core.sql`, `store.sql`, `001`..`026`) and embed all 7 adversarial regression tests from the v7.0.0 audit.
  - Add `tests/test_contract_drift.py` verifying every `rpc(...)` parameter and `anon` `select(...)` column in `js/*.js` directly against live PostgreSQL 15 `pg_proc` and `information_schema`.
  - Update `PROGRESS.json` (`sql_migration_order` through `026`) and clean up `HANDOFF.md` header drift.
- **Zero-Regression Verification:**
  - Full `tests/test_pg15_full_erp.sh` + `tests/audit_static_and_syntax.sh` + `tests/test_contract_drift.py` all 100% PASS.
