# Orbit Boutique Women — Remediation Plan v7.7.0 (COMPLETE)

## Summary Matrix (16 Findings: 3 P0 | 7 P1 | 6 P2 — 16/16 RESOLVED)

| Phase | Priority | Findings | Target Artifacts | Status |
| :--- | :---: | :--- | :--- | :---: |
| Phase 1 | P0 (3) | `AUD-01`, `AUD-02`, `AUD-03` | `036_v77_p0_accounting_integrity.sql`, `tests/test_v77_p0_regression.sh` | **DONE & VERIFIED** |
| Phase 2 | P1 (7) | `AUD-04`..`AUD-08`, `AUD-12`, `AUD-13` | `037_v77_p1_rls_locks_and_cod.sql`, `js/admin-app.js`, `js/admin-erp-ops.js`, `tests/test_v77_p1_regression.sh` | **DONE & VERIFIED** |
| Phase 3 | P2 (6) | `AUD-09`..`AUD-11`, `AUD-14`..`AUD-16` | `038_v77_p2_ops_and_defense_in_depth.sql`, `js/supabase-client.js`, `js/admin-app.js`, `js/orders-returns-engine.js`, `js/storefront-app.js`, `js/admin-erp-ops.js`, `js/admin-reports.js`, `tests/test_v77_p2_regression.sh` | **DONE & VERIFIED** |

## Phase 1 (P0) — Completed in `v7.7.0-phase1-p0`
- **AUD-01:** Blocked direct GL reversal of operational subledger entries in `reverse_journal_entry()`, and added posted-JE verification in `post_return_or_exchange_accounting()` and `refund_customer_deposit_accounting()`.
- **AUD-02:** Excluded `entry_type = 'closing'` entries from `get_income_statement()` (aggregate & `monthly_breakdown`) so closed fiscal years retain accurate historical P&L.
- **AUD-03:** Added `BEFORE UPDATE` immutability trigger (`trg_coa_guard_system_update`) on `chart_of_accounts` system accounts and replaced the permissive `coa_manager_write FOR ALL` policy with non-system-only `INSERT`/`UPDATE`/`DELETE` policies.

## Phase 2 (P1) — Completed in `v7.7.0-phase2-p1`
- **AUD-04:** Dropped direct manager `INSERT`/`UPDATE`/`DELETE` RLS policies on `returns` and `courier_settlements` (preserving read-only `staff_read_*` policies) and restricted `v_already_reversed_disc` in `post_return_or_exchange_accounting()` to posted (`journal_entry_id IS NOT NULL`) return rows.
- **AUD-05:** Enforced `payment_method = 'cod'`, posted `COD_RECEIVABLE` debit verification, and remaining COD receivable cap in `post_return_or_exchange_accounting()` for both returns and negative-diff exchanges.
- **AUD-06:** Restricted `p_treasury_account_code` in `post_owner_equity_transaction()`, `record_customer_deposit_accounting()`, and `refund_customer_deposit_accounting()` to active leaf cash/bank accounts (`1110` / `112%`).
- **AUD-07:** Unified lock order in `post_return_or_exchange_accounting()` (`orders` -> `product_variants` UUID ASC -> `order_items`) and added transactional advisory lock (`pg_advisory_xact_lock`) before idempotency lookup in `create_odoo_store_order()`.
- **AUD-08:** Hardened `get_period_analytics()` (excluded `failed_delivery` and rounded to 3dp LYD), `get_loyalty_status()` (per-phone bucket + per-store null-IP cap), and `calculate_combination_price()` (active store/product check + widened `products.base_price` and `product_template_attribute_values.price_extra` to `NUMERIC(15,3)`).
- **AUD-12:** Added `accepted`/`ready` to `STATUS_META`, added `normalizeCloudOrderStatus()` and `getNextOrderStatus()` (eliminating `idx === -1` regression to `'pending'`), and refreshed UI after courier assignment in `js/admin-app.js`.
- **AUD-13:** Eliminated silent local-only fallbacks on non-UUID records in cloud mode across `js/admin-app.js` and `js/admin-erp-ops.js`, and wrapped 7 unguarded async creation buttons with `_guard().withButtonLock(...)`.

## Phase 3 (P2) — Completed in `v7.7.0-final-hardened-release`
- **AUD-09:** Blocked cancelling unposted orders with `deposit_paid > 0` in `set_order_status()` (`UNREFUNDED_DEPOSIT`) until the deposit is refunded via `refund_customer_deposit_accounting()`.
- **AUD-10:** Aligned `get_reconciliation_report()` COD & AP subledgers to point-in-time `posting_date <= v_as_of` (including post-date settlements and supplier payments + `is_historical` flag), exempted authenticated staff from the `5/60s` per-phone bucket in `create_odoo_store_order()`, fixed Realtime order toast to use `rec.tracking_code`, preserved session on transient network/5xx errors in `verifyStaffRole()`, and added `limit: 500` to `fetchChartOfAccounts()`.
- **AUD-11:** Executed defense-in-depth `REVOKE ALL` on `public.couriers`, `public.courier_sessions`, `public.stock_movements`, and `public.orders` from `anon`.
- **AUD-14:** Fixed `o.delivery_address || o.address` and `cod_due`/`cod_receivable_adjustment`/`returned_amount` calculations across order cards, WhatsApp confirmations (`js/admin-app.js`), and courier WhatsApp manifests (`js/orders-returns-engine.js`).
- **AUD-15:** Deferred `?promo=` auto-apply until after `hydrateFromCloud()`, enforced variant stock caps in `s3QtyInc` and `s3BuyBtn`, included `custom_values` in cart line keys, guarded `openDetail`/`renderDetail` against empty catalogs, and restored `phoneErr.style.display = 'block'` on invalid phone in `js/storefront-app.js`.
- **AUD-16:** Standardized LYD inputs (`valExtraInp`, `openCashInp`, `openBankInp`, `openCostInp`) to `step="0.001"` and aligned local reconciliation `subCod` in `js/admin-reports.js` to exclude `delivery_failed`/`failed_delivery` and subtract `deposit_paid`.
