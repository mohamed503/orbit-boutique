# Orbit Boutique Women ERP — Red-Team Remediation Plan (`v7.2.0-hardened`)

- **Project:** `orbit_boutique_women`
- **Baseline Tag:** `v7.1.0-pre-audit-fix` (`main` commit `4f6760b`)
- **Working Branch:** `fix/v7.2.0-redteam-remediation`
- **Currency & Timezone:** `LYD 3dp` (`0.001` dirham, `NUMERIC(15,3)`) · `Africa/Tripoli` (`UTC+2`)
- **Execution Policy (STRICT):**
  1. Forward-only, idempotent SQL migration: **`supabase/migrations/027_v72_redteam_hardening.sql`** (never modify `001`..`026`).
  2. One phase per commit with a **STOP Gate**: every phase MUST pass `tests/audit_static_and_syntax.sh`, `tests/test_contract_drift.py`, `tests/test_pg15_full_erp.sh`, and the targeted checks in `tests/test_v72_redteam_regression.sh`.
  3. At the end of every phase: update `PROGRESS.json` and `HANDOFF.md`, commit cleanly, and package the full repository (including `.git`) as a `.zip` archive so any new conversation can resume seamlessly.

---

## Phase 0 — Baseline & Red-Team Regression Suite (STOP-0)
- **Goal:** Lock baseline tag `v7.1.0-pre-audit-fix`, create branch `fix/v7.2.0-redteam-remediation`, add `REMEDIATION_PLAN_v7_2.md` and `tests/test_v72_redteam_regression.sh` covering `AUD-01`..`AUD-09`.
- **Status:** Active in Phase 0.

---

## Phase 1 — P0 Critical DB Blockers (`AUD-01`, `AUD-02`, `AUD-03`) (STOP-1)
- **Target:** `supabase/migrations/027_v72_redteam_hardening.sql` (Parts A, B, C)
- **Fixes:**
  1. **`AUD-01` (`P0`):** Add self-read RLS policy `staff_read_own_membership` on `public.restaurant_staff` (`FOR SELECT TO authenticated USING (user_id = (select auth.uid()))`) so `manager` and `cashier` logins succeed in `verifyStaffRole()`.
  2. **`AUD-02` (`P0`):** Block `post_return_or_exchange_accounting` when `v_ord.status IN ('cancelled', 'delivery_failed', 'failed_delivery')`, and update `order_items.returned_qty = quantity` inside `record_failed_delivery_accounting` after restocking.
  3. **`AUD-03` (`P0`):** Allow `refund_customer_deposit_accounting` on `delivery_failed`/`failed_delivery` orders even when `sales_journal_entry_id IS NOT NULL` (since `record_failed_delivery_accounting` restores the deposit to `GL 2120`).
- **Verification Gate:** `AUD-01`, `AUD-02`, `AUD-03` pass in `test_v72_redteam_regression.sh` + `test_pg15_full_erp.sh` passes + `027` re-run is idempotent.

---

## Phase 2 — P1 Accounting & Security Lockdown (`AUD-04`, `AUD-05`, `AUD-06`) (STOP-2)
- **Target:** `supabase/migrations/027_v72_redteam_hardening.sql` (Parts D, E, F) + `js/supabase-client.js`
- **Fixes:**
  1. **`AUD-04` (`P1`):** In `settle_courier_cod_accounting`, reject orders that are `cancelled`/`delivery_failed`/`failed_delivery`, `payment_method <> 'cod'`, or lack a `COD_RECEIVABLE` (`GL 1130`) debit line in `sales_journal_entry_id`.
  2. **`AUD-05` (`P1`):** Revoke `SELECT (unit_cost_snapshot)` on `public.order_items` from `authenticated` (and `anon`); restrict `stock_movements_staff_read` and `inv_adj_staff_select` to `owner, manager`. Update `js/supabase-client.js` (`fetchAdminOrders` removes `unit_cost_snapshot`; `CASHIER_RESTRICTED_HYDRATION_KEYS` adds `'stockMovements'` and `'expenses'`).
  3. **`AUD-06` (`P1`):** Revoke `UPDATE (stock_qty, reserved_qty, moving_avg_cost, cost_price)` on `public.product_variants` from `authenticated` (re-granting `UPDATE` on operational columns only); tighten `managers_insert_variants` with `COALESCE(stock_qty, 0) = 0 AND COALESCE(reserved_qty, 0) = 0`; replace `opex_staff_all` on `public.operating_expenses` with `opex_staff_select` (`FOR SELECT` only for `owner, manager`).
- **Verification Gate:** `AUD-04`, `AUD-05`, `AUD-06` pass + `test_contract_drift.py` passes (`0` drifts) + `test_pg15_full_erp.sh` passes.

---

## Phase 3 — P1 Client Auth & Realtime Resilience (`AUD-07`, `AUD-08`) (STOP-3)
- **Target:** `js/supabase-client.js`
- **Fixes:**
  1. **`AUD-07` (`P1`):** Add single-flight `refreshInFlight` promise lock in `refreshSession()` so concurrent `Promise.allSettled` calls share one refresh request and only clear session if the failed `refresh_token` is still the active one.
  2. **`AUD-08` (`P1`):** Prevent `subscribeNewOrders()` from falling back to `cfg.anonKey` when no valid staff JWT exists; handle `phx_error`, `phx_close`, and `phx_reply` (`status === 'error'`) by closing the socket and reconnecting with forced token refresh.
- **Verification Gate:** Node.js concurrency & Realtime tests (`AUD-07`, `AUD-08`) pass + `tests/audit_static_and_syntax.sh` passes.

---

## Phase 4 — P2 Z-Report Consistency (`AUD-09`) + Release Hardening (`v7.2.0-hardened`) (STOP-4)
- **Target:** `supabase/migrations/027_v72_redteam_hardening.sql` (Part G) + `tests/test_pg15_full_erp.sh` + `DEPLOY_GUIDE.md`
- **Fixes:**
  1. **`AUD-09` (`P2`):** Align `get_daily_executive_summary` so returns/refunds and `RETURN_RESTOCK` COGS reversals are attributed to the return's `Africa/Tripoli` date (`r.created_at`) rather than retroactively mutating the original order date (`o.created_at`).
  2. Register `027_v72_redteam_hardening.sql` in `tests/test_pg15_full_erp.sh`, `PROGRESS.json`, and `DEPLOY_GUIDE.md`.
- **Verification Gate:** Full 9/9 `test_v72_redteam_regression.sh` PASS + `test_pg15_full_erp.sh` PASS + `test_contract_drift.py` PASS + `audit_static_and_syntax.sh` PASS. Merge to `main` and tag `v7.2.0-hardened`.
