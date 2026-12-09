# Orbit Boutique Women ERP — Remediation Plan `v7.6.0-redteam-remediation`

- **Project:** `orbit_boutique_women`
- **Baseline Tag:** `v7.5.0-hardened-release`
- **Active Branch:** `fix/v7.6.0-redteam-remediation`
- **Execution Mode:** `single-step-with-stop-gate`
- **Regression Suite:** `tests/test_v76_redteam_regression.sh` (with Supabase `ALTER DEFAULT PRIVILEGES` simulation)

## Phases Overview

### Phase 0 — Baseline & TDD Regression Harness (`v7.6.0-P0-baseline`)
- Create `fix/v7.6.0-redteam-remediation` from `v7.5.0-hardened-release`.
- Create `REMEDIATION_PLAN_v7_6.md` and `tests/test_v76_redteam_regression.sh`.
- Confirm red baseline on `AUD-01..04` before applying `033`.

### Phase 1 — P0 Launch Blockers (`v7.6.0-P1-p0-lockdown`)
- **Migration:** `supabase/migrations/033_v76_p0_ownership_and_rpc_lockdown.sql`
- **Findings:**
  - `AUD-01` (`P0`): Revoke table-level `UPDATE` on `public.restaurants` from `PUBLIC, anon, authenticated`, re-grant `UPDATE` only on safe mutable columns (excluding `id`, `owner_id`, `created_at`), and add `BEFORE UPDATE` trigger `guard_restaurant_ownership_mutation()` blocking `owner_id` / `id` changes from `anon`/`authenticated`.
  - `AUD-02` (`P0`): `REVOKE ALL ON FUNCTION public.update_shipment_status(UUID, TEXT, UUID, TEXT, TEXT) FROM PUBLIC, anon, authenticated;`.
  - `AUD-03` (`P0`): Harden `public.assign_courier(UUID, UUID)` to reject `delivery_failed` / `failed_delivery` orders and orders with `sales_journal_entry_id IS NOT NULL`, and compute `cod_expected` as `NUMERIC(15,3)` subtracting `deposit_paid`.
  - `AUD-04` (`P0`): `REVOKE ALL ON FUNCTION ... FROM PUBLIC, anon, authenticated` on `next_queue_number(UUID, DATE)`, `auto_archive_stale_ready_orders()`, and `_rate_limit_client_fp(TEXT)`, plus `REVOKE ALL ... FROM anon` on staff-only RPCs (`assign_courier`, `create_courier`, `get_period_analytics`, `has_restaurant_role`, `safe_delete_or_archive_variant`, `sync_product_variants`).
- **Gate:** `test_v76_redteam_regression.sh` (`AUD-01..04` PASS + `033` idempotent re-run), `test_contract_drift.py` (0 drifts), `test_pg15_full_erp.sh` (100% PASS), `test_v75_redteam_regression.sh` (100% PASS).

### Phase 2 — P1 Database Integrity, Rate Limiting & Returns (`v7.6.0-P2-db-integrity`)
- **Migration:** `supabase/migrations/034_v76_p1_orders_ratelimit_and_returns.sql`
- **Findings:**
  - `AUD-05` (`P1`): Extend `trg_orders_posted_invoice_guard` to `BEFORE INSERT OR UPDATE OR DELETE` (blocking direct `INSERT` by `anon`/`authenticated`) and guard `payment_status`, `payment_method`, `cod_settlement_id`, `deposit_journal_entry_id`, `deposit_stock_reserved`.
  - `AUD-06` (`P1`): Remove guessed `v_code` from `_rate_limit_client_fp` scope in `track_order_public` and `validate_promo_code`, add per-store NULL-IP cap, and apply `_rate_limit_client_fp` in `create_odoo_store_order`.
  - `AUD-07` (`P1`): Reject `record_failed_delivery_accounting` when `returned_amount > 0` or any `order_items.returned_qty > 0`.
  - `AUD-08` (`P1`): Restrict `create_courier` to `ARRAY['owner', 'manager']` and revoke `anon`.
  - `AUD-10` (`P1`): Revoke `get_executive_analytics(UUID, INT)` from `PUBLIC, anon, authenticated`.

### Phase 3 — P1/P2 Frontend Idempotency & Auth Resilience (`v7.6.0-P3-frontend-resilience`)
- **Files:** `js/admin-app.js`, `js/supabase-client.js`
- **Findings:**
  - `AUD-09` (`P1` frontend part): Pass `idempotency_key` in manual order `createOdooStoreOrder` (`js/admin-app.js:2288`) and pass `ord.payment_method || null` instead of hardcoded `'cod'` in `postOrderSaleAccounting` (`js/admin-app.js:2427`).
  - `AUD-13` (`P2`): In `refreshSession()` (`js/supabase-client.js:319`), only call `clearSession()` on auth errors (`400/401/403`), preserving `refresh_token` on `NETWORK_TIMEOUT`/`OFFLINE`/`5xx`.

### Phase 4 — P2 Performance, Accounting Precision & Final Release (`v7.6.0-hardened-release`)
- **Migration:** `supabase/migrations/035_v76_p2_fk_indexes_and_precision.sql`
- **Findings:**
  - `AUD-09` (DB part): Sync `delivery_assignments.status = 'cancelled'` and `order_items.returned_qty = quantity` on cancellation in `set_order_status`.
  - `AUD-11` (`P2`): Add indexes for all 23 unindexed foreign keys.
  - `AUD-12` (`P2`): Fix multi-line same-variant `stock_movements.total_cost` stamping in `post_order_sale_accounting` (`-(ROUND(ABS(qty_delta) * v_item_cost, 3))`).
  - `AUD-14` (`P2`): Restrict `resolve_my_restaurant_role` to owner/active staff and revoke `SELECT (reserved_qty)` on `product_variants` from `authenticated`.
  - `AUD-15` (`P2`): Round `unit_cost` to 4dp in `post_purchase_invoice` pre-subtotal query to match loop calculation.
  - Final merge to `main` and tag `v7.6.0-hardened-release`.
