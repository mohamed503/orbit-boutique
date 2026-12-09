# Orbit Boutique Women ERP — Red-Team & Speed-Engineer Remediation Plan (`v6.0.0-redteam-hardening`)

- **Baseline Tag:** `v5.0.0-premium-release`
- **Speed-Engineer Tier:** `Tier S` (early `M` readiness: `< 1,000` users, `< 100k` rows/year, Supabase Free + Cloudflare Pages, zero Redis/paid CDN)
- **Execution Policy:** Phased execution with atomic Git commits per task, 3-layer verification gate (`audit_static_and_syntax.sh` + `test_pg15_full_erp.sh` + `test_playwright_v5_e2e.py`), annotated Git tag, and full `.zip` handoff package after every phase.

## Phase 1 — P0 Security Lockdown & Critical Crash Fixes (`v6.0.0-P1-p0-lockdown`)
- `V6-1.1` (`P0-1`, `P1-6`): Migration `020_revoke_legacy_rpcs_and_public_lockdown.sql` revoking `PUBLIC/anon/authenticated` from legacy RPCs (`create_order`, `create_store_order`, `track_order`, `track_active_order_by_number`, `resolve_or_create_dynamic_variant`), revoking `PUBLIC/anon` from staff-only RPCs (`set_order_status`, `get_general_ledger_paginated`, `get_executive_analytics`), and adding `restaurant_staff.email`.
- `V6-1.2` (`P0-2`): Fix Staff RBAC client/UI to target `public.restaurant_staff` (`display_name`, `email`, `user_id`, `role`, `is_active`) instead of nonexistent `staff_users`.
- `V6-1.3` (`P0-3`): Fix brand logo upload in `js/admin-app.js` (`compressImageToWebP(file, opts)` + `uploadProductImage(blob, opts)` + `up.publicUrl`).
- `V6-1.4` (`P0-4`): Add shared `OrbitUiGuard` (`withButtonLock` + action-scoped `getActionIdempotencyKey` / `clearActionIdempotencyKey`) across all financial/purchase/order RPC buttons in `js/admin-app.js` and `js/admin-erp-ops.js`.

## Phase 2 — DB Indexes, Rate-Limit Pruning & Server-Side Orders Search/Pagination (`v6.0.0-P2-db-pagination`)
- `V6-2.1` (`P1-5`, `P1-4`): Migration `021_fk_indexes_and_ratelimit_pruning.sql` adding 10 missing FK indexes (`purchase_invoices.supplier_id`, `purchase_invoices.journal_entry_id`, `purchase_invoice_lines.variant_id`, `supplier_payments.supplier_id`, `supplier_payments.purchase_invoice_id`, `inventory_adjustments.variant_id`, `journal_entries.reversed_entry_id`, `journal_entries.reversal_entry_id`, `orders.deposit_journal_entry_id`, `loyalty_ledger.order_id`) + `rpc_rate_limits(window_start)` index and bounded probabilistic pruning inside `enforce_rpc_rate_limit`.
- `V6-2.2` (`P1-1`): Server-side `status` & `search` filtering in `fetchAdminOrders`, stable sort `created_at.desc,id.desc`, `Prefer: count=estimated`, and debounced search in `js/admin-app.js`.

## Phase 3 — Payloads (`SELECT *`), Admin Hydration Waterfall & Storefront Caching (`v6.0.0-P3-cache-payloads`)
- `V6-3.1` (`P1-2`): Replace all `select: '*'` in `js/supabase-client.js`, add `limit: 200` on `fetchSuppliers`, fold `fetchStaffMembers` into `Promise.allSettled`, and surface partial query errors in Admin UI.
- `V6-3.2` (`P1-3`): Migration `022_storefront_bundle_limits.sql` bounding `get_storefront_bundle` rows + 90s client TTL cache with invalidation on Admin product/variant/appearance edits (never caching real-time balances or checkout stock checks).

## Phase 4 — LCP, Realtime Resilience, Leak Cleanup & Loading UX (`v6.0.0-hardened-release`)
- `V6-4.1` (`P2-1`): Preload hero LCP image (`assets/images/abaya.webp`) with `fetchpriority="high"` on `#vaImg` in `index.html`.
- `V6-4.2` (`P2-2`): Exponential backoff reconnect + fresh JWT in `subscribeNewOrders`, `URL.revokeObjectURL` on logo preview in `js/admin-app.js`, and `document.hidden` guard in `js/storefront-app.js` carousel timer.
- `V6-4.3` (`P2-3`): Orders skeleton + error/retry banner in `js/admin-app.js`, and clean diagnostic logging replacing empty `catch` blocks.
