# Orbit Boutique Women ERP — Adversarial Red-Team Remediation Plan (`v7.0.0-adversarial-hardening`)

- **Baseline Tag:** `v6.0.0-hardened-release`
- **Speed-Engineer Tier:** `Tier S` (early `M` readiness: `< 1,000`–`5,000` users, `10k`–`100k` rows/year, Supabase Free + Cloudflare Pages)
- **Execution Policy:** Step-by-step execution (`single-step-with-stop-gate`) with atomic Git commit per step, real PostgreSQL 15 + static verification per step, annotated Git tag and full `.zip` handoff package at the end of every phase.

## Phase 1 — P0 Storefront Security, POS Order Fix & RLS Lockdown (`v7.0.0-P1-security-rls-pos`)
- `V7-1.1` (`P0-1`, `P0-2`, `P0-9`): Migration `023` (Part A) — Harden `create_odoo_store_order` pricing (lock explicit `variant_id` to `v_var.price`, scope `no_variant_ptav_ids` to `product_id` + `restaurant_id` + `price_extra >= 0`), cap `qty` (`1..100`), enforce `p_delivery_zone_id IS NOT NULL` for `anon` when active zones exist, enforce IP-based `enforce_rpc_rate_limit`, and force `deposit_paid = 0` inside `create_odoo_store_order`.
- `V7-1.2` (`P0-4`, `P0-5`): Migration `023` (Part B) — Add `'manager'` to `order_items`, `order_status_events`, `order_item_addons`, `daily_sales_summary` SELECT RLS; restrict `purchase_invoices`, `purchase_invoice_lines`, `supplier_payments` SELECT to `owner/manager`; lock `returns` and `shipments` direct writes to `owner/manager`; revoke `SELECT (pin_hash)` on `couriers` from `authenticated`.
- `V7-1.3` (`P0-7`): Fix Manual POS Order creation in `js/admin-app.js` and `js/supabase-client.js` (`qty`, `delivery_address`, `delivery_zone_id`, `{ auth: 'staff' }`, automatic `recordCustomerDepositAccounting`, `withButtonLock`).

## Phase 2 — P0 IFRS Accounting Integrity, Courier Sync & Z-Report Audit (`v7.0.0-P2-accounting-integrity`)
- `V7-2.1` (`P0-8`, `P0-9`): Migration `024` (Part A) — Add `'delivery_failed', 'failed_delivery'` to `set_order_status` and `post_order_sale_accounting` guards; require `deposit_journal_entry_id IS NOT NULL` before debiting `2120`.
- `V7-2.2` (`P0-3`): Migration `024` (Part B) — Wire `courier_update_status` to `post_order_sale_accounting` (`delivered`) and `record_failed_delivery_accounting` (`delivery_failed`).
- `V7-2.3` (`P0-10`, `P1-7`): Migration `024` (Part C) — Add `NOT v_ret_var.is_dynamic` guard in `015`; fix exchange COGS/upgrade revenue, `open_cod_custody` filter, and sargable `Africa/Tripoli` date ranges in `get_daily_executive_summary`.
- `V7-2.4` (`P0-6`): Migration `024` (Part D) + `js/admin-app.js` + `js/supabase-client.js` — Add `record_zreport_close` RPC and remove silent empty `catch {}`.

## Phase 3 — P1 Concurrency Guards, Rate-Limits, DB Performance & Cache Safety (`v7.0.0-P3-perf-concurrency`)
- `V7-3.1` (`P1-3`, `P1-4`, `P2-4`): Migration `025` — IP rate-limits on `validate_promo_code`, `get_loyalty_status`, `courier_login`; 10 remaining FK indexes + `stock_movements` composite index + `pg_trgm` GIN indexes on `orders` + `p_limit` on `get_dead_stock_variants`; `restaurants.theme_config` no-Base64 CHECK constraint.
- `V7-3.2` (`P1-1`, `P1-6`): `withButtonLock` + stable `getActionIdempotencyKey` on 6 financial buttons in `js/admin-reports.js` and `js/admin-erp-ops.js`; CSV formula injection neutralization + UTF-8 BOM.
- `V7-3.3` (`P1-2`, `P1-5`, `P2-4`): Separate live `stock_qty` check from 90s catalog cache; periodic JWT `access_token` refresh in `subscribeNewOrders`; remove dead `processItemReturnOrExchange` wrapper.

## Phase 4 — P2 Edge Function Hardening, Lazy Admin Hydration & Image CLS (`v7.0.0-hardened-release`)
- `V7-4.1` (`P2-1`): Harden `supabase/functions/telegram-notify/index.ts` (3900-char limit, 8s Timeout, `try/catch`, 3dp LYD).
- `V7-4.2` (`P2-2`): Split `fetchAdminHydrationBundle` into core boot + lazy per-tab hydration.
- `V7-4.3` (`P2-3`): Add explicit `width`, `height`, and `loading="lazy" decoding="async"` to all 7 flagged `<img>` elements.
