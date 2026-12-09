# Orbit Boutique Women — v8.2.1 Red-Team Hardening Final Release Handoff (STOP-Gate Reached)

- **Active Track:** `v8.2.1-redteam-hardening` (Principal Red-Team Audit Remediation — Single-Tenant Libya Store & IFRS/IAS 2 ERP)
- **Active Branch:** `fix/v8.2.1-redteam-hardening` (branched from `v8.2.0-release` / `3db2d35`)
- **Final Release Tag:** `v8.2.1-redteam-release`
- **Completed Phases:**
  - **Phase 1 (`P0 Blockers`: RT-01..RT-04)** — COMPLETE & VERIFIED (`v8.2.1-P1-redteam-p0`)
  - **Phase 2 (`P1 Hardening`: RT-05..RT-07)** — COMPLETE & VERIFIED (`v8.2.1-P2-redteam-p1`)
  - **Phase 3 (`P2 Hardening`: RT-08)** — COMPLETE & VERIFIED (`v8.2.1-redteam-release`)
- **Release Status:** **COMPLETE — Ready for Production Deployment (Final STOP-Gate Reached)**
- **Immutable SQL Baseline (`core.sql`, `store.sql`, `001`–`050`):** **0 files modified**
- **Currency & Timezone:** `LYD` 3dp (`0.000`, `NUMERIC(15,3)`) · `Africa/Tripoli` (`UTC+2`) · Reconciliation Tolerance `0.000`

## Completed in Phase 3 (`v8.2.1-redteam-release` — `RT-08`)
- `supabase/migrations/051_v821_p2_redteam_hardening.sql` (Append-only, 100% idempotent):
  - **`RT-08.1` (`get_meta_catalog_feed_rows` & `get_llms_txt_payload`):** Exact 2-arg RPC signatures preserved (`0` contract drifts); added per-IP, null-IP-store, and per-store global rate limiting (`enforce_rpc_rate_limit`), `LIMIT 2000` row cap on catalog feed, and DB canonical URL precedence (`store_policies.canonical_url` -> `restaurant_marketing_secrets.default_store_url`) over untrusted `p_base_url`, with strictly zero `cost_price` / `moving_avg_cost` exposure.
  - **`RT-08.2` (`upsert_abandoned_cart`):** Fixed `22P02` numeric cast crash on malformed `unit_price` values (e.g. `"1.2.3"`, `"."`) and `22003` integer overflow on `qty` via strict regex guards before casting, preserving exact 7-arg signature & `anon, authenticated` grants.
  - **`RT-08.3` (`marketing_campaigns.budget_used_lyd` Atomic Reversal):** Added `public.orders.campaign_budget_released BOOLEAN NOT NULL DEFAULT false` and non-accounting `AFTER UPDATE OF status` trigger `trg_orders_release_campaign_budget` that atomically releases `budget_used_lyd` once when an order transitions into `('cancelled', 'failed_delivery', 'delivery_failed')`, with zero interference with accounting triggers or `trg_orders_posted_invoice_guard`.
- `supabase/functions/meta-catalog-feed/index.ts` & `supabase/functions/llms-txt/index.ts`:
  - Locked down untrusted `base_url` query parameter via `resolveTrustedBaseUrl` (strict `ALLOWED_ORIGINS` allowlist; otherwise ignored so DB canonical URL governs links).
  - Added `8000ms` `AbortController` timeout on upstream Supabase RPC calls returning `504 UPSTREAM_TIMEOUT`, plus explicit `429` handling when rate-limited.
- `tests/test_v821_p2_regression.sh` & `tests/test_pg15_full_erp.sh` & `tests/test_v82_p2_rfm_seo_geo.sh`:
  - All 10/10 verification & zero-regression gates **100% PASS**:
    1. `tests/test_v821_p2_regression.sh`: **3/3 PASS** (Node.js `meta-catalog-feed`/`llms-txt` + 53 SQL scripts + `051` idempotency + live PG 15 `RT-08.1..3` + `0.000` recon)
    2. `tests/audit_static_and_syntax.sh`: **5/5 PASS** (`12/12` JS valid, `0` CDNs, `0` inline scripts/handlers, `0` cost leak, `0` Telegram traces)
    3. `python3 tests/test_contract_drift.py`: **PASS — 0 drifts** (`85/85` RPCs, `39/39` selects, `76` anon & `283` staff columns across `53` SQL migrations on live PG 15)
    4. `node tests/test_v78_p3_write_proposals.mjs`: **8/8 PASS**
    5. `tests/test_v821_p0_regression.sh`: **4/4 PASS**
    6. `tests/test_v821_p1_regression.sh`: **3/3 PASS**
    7. `tests/test_v80_p3_pos_shifts.sh`: **6/6 PASS**
    8. `tests/test_v82_p1_meta_capi_catalog.sh`: **7/7 PASS**
    9. `tests/test_v82_p2_rfm_seo_geo.sh`: **7/7 PASS** (`0` unindexed FKs across `public`)
    10. `tests/test_pg15_full_erp.sh`: **100% PASS** (`53/53` SQL scripts + `040..051` idempotent re-runs)

## Completed in Phase 1 (`v8.2.1-P1-redteam-p0`)
- `supabase/migrations/049_v821_p0_redteam_blockers.sql` (`RT-01` kernel-isolated `ai_readonly_executor` + `_exec_ai_readonly_sql`, `RT-02` `executing` status CHECK on `ai_action_proposals`, `RT-04` `close_cashier_shift` zero-sweep fix + real `v_cash_refunds`).
- `supabase/functions/ai-copilot/executor.ts` (`RT-02` atomic `pending -> executing` claim, `409` on race).
- `supabase/functions/meta-capi-dispatch/index.ts` (`RT-03` real `resolve_my_restaurant_role` + `is_owner`/`restaurant_staff` RBAC).
- `tests/test_v821_p0_regression.sh` (4/4 PASS + `049` idempotency + `0.000` recon).

## Completed in Phase 2 (`v8.2.1-P2-redteam-p1`)
- `supabase/migrations/050_v821_p1_treasury_transfer_rbac.sql` (`RT-05` `post_treasury_transfer` cashier `shift_sweep` scope lockdown: `cash_drawer` source only, non-drawer destination only, active `open` shift required).
- `supabase/functions/meta-capi-dispatch/index.ts` (`RT-06` `ALLOWED_ORIGINS` CORS allowlist, `AbortController` `8000ms` timeout -> `504`, Meta Graph `Authorization: Bearer` header, explicit `audit_log_recorded`/`audit_log_status` surfacing).
- `supabase/functions/ai-copilot/index.ts` & `providers.ts` (`RT-07` `10MB` base64 audio cap -> `413` before `native_audio` & Whisper, `AbortController` `45s` timeout on `generateText` -> `504`, `15s` timeout on `testProviderConnection`).
- `tests/test_v821_p1_regression.sh` (3/3 PASS + 52 SQL scripts + `050` idempotency + `0.000` recon) + all 6 zero-regression gates PASS (`audit_static_and_syntax.sh` 5/5, `test_contract_drift.py` 0 drifts across 50 migrations & 85/85 RPCs, `test_v78_p3_write_proposals.mjs` 8/8, `test_v821_p0_regression.sh` 4/4, `test_v80_p3_pos_shifts.sh` 6/6, `test_v82_p1_meta_capi_catalog.sh` 7/7).

---

# Orbit Boutique Women — v8.2.0 Final Release Handoff (STOP-Gate Reached)

- **Active Release Track:** `v8.1.0-libya-fb-growth` (Facebook-First Libya Growth Roadmap — All 4 Phases Complete)
- **Completed Phase:** `v8.2-P2` (Final Phase) — RFM Customer Intelligence, Market Basket Analysis & SEO/GEO Readiness
- **Active Branch:** `feat/v8.1.0-libya-fb-growth` (merged `--no-ff` from `feat/v8.2-p2-rfm-seo-geo`)
- **Final Release Tag:** `v8.2.0-release`
- **Previous STOP-Gate Tag:** `v8.2.0-P1-meta-capi-catalog`
- **Immutable Accounting Core Tag:** `v8.0.0-accounting-erp-release`
- **Currency & Timezone:** `LYD` 3dp (`0.000`, `NUMERIC(15,3)`) · `Africa/Tripoli` (`UTC+2`)
- **Immutable SQL Baseline (`core.sql`, `store.sql`, `001`–`047`):** **0 files modified**
- **Release Status:** **COMPLETE — Ready for Production Deployment**

## v8.2-P2 Deliverables
1. **`supabase/migrations/048_v82_p2_rfm_basket_and_seo_geo.sql`** (Append-only, 100% idempotent, zero accounting ledger writes)
   - Created `public.store_policies` (PK `restaurant_id`, RLS enabled, `owner`/`manager` SELECT policy, `REVOKE ALL` from `PUBLIC`/`anon`).
   - Added composite index `idx_orders_rfm_status_created` + 17 non-partial FK indexes (`idx_v82_*`) achieving **0 unindexed FKs** across the entire `public` schema.
   - Added 6 RPCs:
     - `get_customer_rfm_segments` (`owner`/`manager` only; `NTILE(5)` with `<5` customer fallback, joins GL `1140` AR & GL `2125` `customer_wallets` balances, includes `_libyan_phone_sha256`).
     - `export_rfm_meta_audience_csv` (`owner`/`manager` only; returns SHA-256 hashed Libyan `218` phones & segment/monetary metadata with zero raw phone leakage).
     - `get_market_basket_pairs` (`owner`/`manager` only; self-join on `order_items` via `COALESCE(pv.product_id, oi.dish_id)` computing support, confidence, lift, and suggested `-10%` LYD 3dp bundle price).
     - `upsert_store_policies_and_seo` (`owner`/`manager` only; manages store SEO title/description, city, canonical URL, WhatsApp contact, shipping/return/privacy/COD policies, and `llms_txt_enabled`/`json_ld_enabled` flags).
     - `get_public_store_seo_and_policies` (`anon, authenticated`; read-only with Libya defaults and zero cost leakage).
     - `get_llms_txt_payload` (`anon, authenticated`; read-only catalog & policies JSON for `/llms.txt` with zero `cost_price`/`moving_avg_cost` exposure).
2. **Edge Function & Static GEO File (`supabase/functions/llms-txt/index.ts`, `/llms.txt`)**
   - Deno Edge Function serving `text/markdown; charset=utf-8` via `get_llms_txt_payload` with exported `formatLlmsTxt` helper and zero cost leakage, plus root static `/llms.txt` fallback for Cloudflare Pages / static hosting.
3. **Storefront SEO/GEO & Policies Modal (`index.html`, `js/storefront-app.js`, `js/supabase-client.js`)**
   - Added Open Graph & Arabic/Libyan boutique SEO meta tags, `#openPoliciesBtn`, and `#policyOverlay` modal displaying shipping, return/exchange, privacy, and COD policies.
   - Implemented CSP-safe dynamic `schema.org` `ClothingStore` and `Product`/`Offer` JSON-LD injection via `document.createElement('script')` (`type="application/ld+json"`) with zero inline `<script>`, zero inline event handlers, zero external CDNs, and zero `cost_price`/`moving_avg_cost` exposure.
4. **Admin RFM, Market Basket & SEO/GEO Cards (`js/admin-app.js`, `js/supabase-client.js`)**
   - Added 6 RPC wrappers (`getCustomerRfmSegments`, `exportRfmMetaAudienceCsv`, `getMarketBasketPairs`, `upsertStorePoliciesAndSeo`, `getPublicStoreSeoAndPolicies`, `getLlmsTxtPayload`) + `getLlmsTxtUrl` helper.
   - Added `#v82RfmCard` (segment filter, RFM/AR/Wallet table, Meta Custom Audience SHA-256 CSV export with formula-injection neutralization), `#v82BasketCard` (co-occurrence pairs, lift, suggested bundle price), and `#v82SeoGeoCard` (SEO/GEO & policies editor + `/llms.txt` URL copy) inside the Marketing tab, strictly restricted to `owner`/`manager` (`CASHIER_ALLOWED_TABS = ['orders', 'returns', 'shipping']` preserved verbatim).
5. **Tests (`tests/test_v82_p2_rfm_seo_geo.sh`, `tests/test_pg15_full_erp.sh`)**
   - Dedicated 7-gate `v8.2-P2` verification suite covering static/CSP/Zero-CDN/Zero-Cost/RBAC/0-Touch SQL, Node.js JSON-LD/`llms.txt`/RFM CSV unit tests, 50-file SQL chain + `048` idempotency + 0 unindexed FKs, live PG 15 E2E (RBAC, 6-customer `NTILE(5)` RFM + AR/Wallet + SHA-256, Market Basket `co=4` & `315.000 LYD` bundle, `anon` SEO/GEO + `/llms.txt` zero cost leak), and 12/12 exact `0.000` reconciliation.

## v8.2.0-release Verification Gate (100% PASS)
- `tests/test_v82_p2_rfm_seo_geo.sh`: **7/7 PASS**
- `tests/audit_static_and_syntax.sh`: **5/5 PASS** (`12/12` JS valid, `0` external CDNs, `0` inline scripts/handlers, `0` cost leak, `0` Telegram traces)
- `python3 tests/test_contract_drift.py`: **PASS — 0 contract drifts** (`85/85` RPCs, `39/39` selects, `76` anon & `283` staff columns across `50` SQL migrations on live PG 15)
- `tests/test_v82_p1_meta_capi_catalog.sh`: **7/7 PASS**
- `tests/test_v81_p2_waitlist_carts.sh`: **7/7 PASS**
- `tests/test_v81_p1_ops_cod_risk.sh`: **7/7 PASS**
- `tests/test_v80_p6_ui_and_contract.sh`: **8/8 PASS**
- `tests/test_v78_p4_ui_and_csp.sh`: **7/7 PASS**
- `tests/test_v80_p5_reconciliation_000.sh`: **100% PASS** (`12/12` Exact `0.000`)
- `tests/test_pg15_full_erp.sh`: **100% PASS** (`50/50` SQL files + `040..048` idempotent re-runs)

---

# Orbit Boutique Women — v8.2.0 P1 Handoff (STOP-Gate Reached)

- **Active Release Track:** `v8.1.0-libya-fb-growth` (Facebook-First Libya Growth Roadmap)
- **Completed Phase:** `v8.2-P1` — Meta CAPI (Confirmed-COD Only), Meta Product Catalog Feed, Campaign Links/Budgets, Buy-X-Get-Y & Real-Profit Attribution
- **Active Branch:** `feat/v8.1.0-libya-fb-growth` (merged `--no-ff` from `feat/v8.2-p1-meta-capi-catalog`)
- **Latest Tag:** `v8.2.0-P1-meta-capi-catalog`
- **Previous STOP-Gate Tag:** `v8.1.0-P2-waitlist-carts`
- **Immutable Accounting Core Tag:** `v8.0.0-accounting-erp-release`
- **Currency & Timezone:** `LYD` 3dp (`0.000`, `NUMERIC(15,3)`) · `Africa/Tripoli` (`UTC+2`)
- **Immutable SQL Baseline (`core.sql`, `store.sql`, `001`–`046`):** **0 files modified**
- **Next Phase (Awaiting Explicit User Approval):** `v8.2-P2` — RFM Customer Intelligence, Market Basket & SEO/GEO Readiness (`supabase/migrations/048_v82_p2_rfm_basket_and_seo_geo.sql`)

## v8.2-P1 Deliverables
1. **`supabase/migrations/047_v82_p1_meta_capi_catalog_and_campaigns.sql`** (Append-only, 100% idempotent, zero accounting ledger writes)
   - Created 5 tables with full non-partial FK indexes (`0` unindexed FKs) and strict RLS:
     - `public.restaurant_marketing_secrets` (strictly `owner`/`manager` via RPC; `anon`/direct reads revoked; holds `meta_pixel_id`, `meta_capi_token`, `meta_test_event_code`, `catalog_feed_token`, `capi_enabled`).
     - `public.meta_capi_dispatch_log` (`UNIQUE (restaurant_id, order_id, event_name)` strict deduplication + HTTP status/response logging).
     - `public.marketing_campaigns` (slug, `utm_campaign`, `ad_spend_lyd`, `budget_cap_lyd`, optional `auto_coupon_id`, active window).
     - `public.campaign_daily_stats` & `public.product_funnel_daily` (Free-Tier daily aggregated `UPSERT` counters; zero per-click raw event bloat).
   - Extended `public.promo_codes` with `buy_qty`, `get_qty`, `get_discount_pct` and `'buy_x_get_y'` discount type + `_compute_buy_x_get_y_discount` & `_libyan_phone_sha256` helpers.
   - Upgraded `validate_promo_code(UUID, TEXT, NUMERIC)` and 20-arg `create_odoo_store_order` for Buy-X-Get-Y calculation & campaign budget cap enforcement.
   - Added 11 RPCs: `save_meta_capi_settings`, `get_meta_capi_settings`, `get_meta_capi_order_payload` (rejects `'pending'`/`'cancelled'`/`'delivery_failed'`; allows confirmed statuses `'accepted'`..`'completed'`), `record_meta_capi_dispatch`, `export_meta_offline_conversions_csv` (hashed Libyan `218` phone + confirmed COD orders), `get_meta_catalog_feed_rows` (zero `cost_price`/`moving_avg_cost`), `upsert_marketing_campaign`, `resolve_campaign_landing` (`anon` rate-limited), `record_product_funnel_event` (`anon` rate-limited daily UPSERT), `get_campaign_profitability_report` (real net profit after IAS 2 COGS, returns, delivery & ad spend + RTO%), and `get_product_funnel_30d`.
   - Added non-accounting trigger `trg_orders_funnel_confirmed` on `public.orders` (never touches `journal_entries`, `stock_movements`, or `treasuries`).
2. **Edge Functions (Deno / Supabase Free-Tier)**
   - `supabase/functions/meta-capi-dispatch/index.ts`: Server-side Meta Conversions API v21.0 dispatcher (Confirmed-COD only, SHA-256 `ph` normalized `218...`, strict `event_id` deduplication, 8s `AbortController` timeout, zero client `fbevents.js`).
   - `supabase/functions/meta-catalog-feed/index.ts`: Live Meta Commerce Manager CSV product feed (`id,title,description,availability,condition,price,link,image_link,brand,item_group_id`) with CSV injection protection and zero cost leakage.
3. **Storefront (`js/boutique-core.js`, `js/storefront-app.js`, `js/supabase-client.js`)**
   - `?camp=<slug>` landing link resolver (`resolveCampaignLanding`) with automatic coupon application and campaign banner.
   - Buy-X-Get-Y cart discount calculation synced with server-side `create_odoo_store_order`.
   - `sessionStorage`-deduped `view_item` and `add_to_cart` funnel beacons (`recordProductFunnelEvent`) with zero external tracking scripts.
4. **Admin Marketing & Meta CAPI (`admin.html`, `js/admin-app.js`, `js/supabase-client.js`)**
   - Added **التسويق وMeta (`marketing`)** tab in Sidebar & More Drawer, strictly restricted to `owner`/`manager` (`CASHIER_ALLOWED_TABS = ['orders', 'returns', 'shipping']` preserved verbatim).
   - Includes Meta CAPI settings form, Meta Catalog Feed URL copy, Offline Conversions CSV export (UTF-8 BOM + CSV injection guard), Campaign Builder (`?camp=` link generator), Real-Profit ROI table (Revenue, COGS, Delivery, Ad Spend, Net Profit, RTO%), 30-day Product Funnel table, and 1-click **إرسال CAPI** button on confirmed orders.
5. **Tests (`tests/test_v82_p1_meta_capi_catalog.sh`, `tests/test_pg15_full_erp.sh`)**
   - Dedicated `v8.2-P1` verification suite covering static/CSP/Zero-CDN/Zero-Cost/RBAC checks, Edge Function invariants, `047` idempotency, 0 unindexed FKs, live PG 15 E2E (RBAC, CAPI Confirmed-COD + Dedupe, Catalog Feed 0 cost leak, Buy-2-Get-1, Budget Cap, Funnel UPSERT, Real Net Profit `35.000 LYD` / `RTO=50.0%`), and 12/12 exact `0.000` accounting reconciliation.

## v8.2-P1 Verification Gate (100% PASS)
- `tests/test_v82_p1_meta_capi_catalog.sh`: **7/7 PASS**
- `tests/audit_static_and_syntax.sh`: **5/5 PASS** (`12/12` JS valid, `0` external CDNs, `0` inline scripts/handlers, `0` cost leak, `0` Telegram traces)
- `python3 tests/test_contract_drift.py`: **PASS — 0 contract drifts** (`79/79` RPCs, `39/39` selects, `76` anon & `283` staff columns across `49` SQL migrations on live PG 15)
- `tests/test_v81_p2_waitlist_carts.sh`: **7/7 PASS**
- `tests/test_v81_p1_ops_cod_risk.sh`: **7/7 PASS**
- `tests/test_v80_p6_ui_and_contract.sh`: **8/8 PASS**
- `tests/test_v78_p4_ui_and_csp.sh`: **7/7 PASS**
- `tests/test_v80_p5_reconciliation_000.sh`: **100% PASS** (`12/12` Exact `0.000`)
- `tests/test_pg15_full_erp.sh`: **100% PASS** (`49/49` SQL files + `040..047` idempotent re-runs)

---

# Orbit Boutique Women — v8.1.0 P2 Handoff (STOP-Gate Reached)

- **Active Release Track:** `v8.1.0-libya-fb-growth` (Facebook-First Libya Growth Roadmap)
- **Completed Phase:** `v8.1-P2` — Variant Back-in-Stock Waitlist («أعلميني عند التوفر») & Abandoned Cart Recovery (1h / 24h Libyan WhatsApp Queues)
- **Active Branch:** `feat/v8.1.0-libya-fb-growth` (merged `--no-ff` from `feat/v8.1-p2-waitlist-carts`)
- **Latest Tag:** `v8.1.0-P2-waitlist-carts`
- **Previous STOP-Gate Tag:** `v8.1.0-P1-ops-cod-risk`
- **Immutable Accounting Core Tag:** `v8.0.0-accounting-erp-release`
- **Currency & Timezone:** `LYD` 3dp (`0.000`, `NUMERIC(15,3)`) · `Africa/Tripoli` (`UTC+2`)
- **Immutable SQL Baseline (`core.sql`, `store.sql`, `001`–`045`):** **0 files modified**
- **Next Phase (Awaiting Explicit User Approval):** `v8.2-P1` — Meta CAPI (Confirmed-COD Only), Meta Catalog Feed & Real-Profit Attribution (`supabase/migrations/047_v82_p1_meta_capi_catalog_and_campaigns.sql`)

## v8.1-P2 Deliverables
1. **`supabase/migrations/046_v81_p2_waitlist_and_abandoned_carts.sql`** (Append-only, 100% idempotent, zero accounting ledger writes)
   - Created `public.variant_waitlist` with full non-partial FK indexes (`restaurant_id`, `variant_id`, `converted_order_id`), active deduplication index `uq_variant_waitlist_active_phone`, RLS enabled, `anon` direct access revoked, and staff SELECT policy.
   - Created `public.abandoned_carts` with `UNIQUE (restaurant_id, session_token)` Free-Tier row-growth protection, full non-partial FK indexes (`restaurant_id`, `recovered_order_id`), phone/status indexes, RLS enabled, `anon` direct access revoked, and staff SELECT policy.
   - Added 6 RPCs:
     - `join_variant_waitlist` (`anon`, `authenticated`, rate-limited, Libyan phone normalization, rejects in-stock variants, deduplicates active waiting entries)
     - `list_restocked_waitlist_matches` (staff-only, matches waiting entries where `stock_qty > 0`, zero cost columns)
     - `mark_waitlist_entry_status` (staff-only)
     - `upsert_abandoned_cart` (`anon`, `authenticated`, rate-limited, strips any `cost_price`/`moving_avg_cost` keys, caps items at 30, 1 row per `(restaurant_id, session_token)`)
     - `mark_abandoned_cart_status` (staff-only)
     - `list_abandoned_carts_queue` (staff-only, returns `due_1h_count`, `due_24h_count`, `recovered_count`, `recovered_lyd`, `open_potential_lyd`, and categorized `items`)
   - Added 2 non-accounting triggers: `trg_orders_auto_recover_abandoned_cart` (`AFTER INSERT ON public.orders`) and `trg_order_items_auto_convert_waitlist` (`AFTER INSERT ON public.order_items`).
2. **Storefront (`index.html`, `js/storefront-app.js`, `js/supabase-client.js`)**
   - Added `#s3WaitlistBox` («أعلميني عند التوفر») replacing the disabled dead-end button whenever an Odoo variant has `stock_qty <= 0`, with Libyan phone submission via `joinVariantWaitlist`.
   - Added debounced `scheduleAbandonedCartCapture()` with per-session `session_token` (rotated upon confirmed order) + offline `localStorage` fallback.
3. **Admin Ops (`admin.html`, `js/admin-app.js`, `js/admin-erp-ops.js`, `js/supabase-client.js`)**
   - Added **السلات والانتظار (`recovery`)** tab in Sidebar & More Drawer (preserving `CASHIER_ALLOWED_TABS = ['orders', 'returns', 'shipping']` verbatim) with 1h/24h abandoned cart WhatsApp recovery queues, recovered `LYD` KPI, and restocked waitlist management.
   - Added `#purRestockWaitlistBanner` in Purchases immediately after `postPurchaseInvoice` listing matched waiting customers with 1-click Libyan WhatsApp links (`218...`) and «تم الإبلاغ» buttons.
   - Exported `buildLibyanWhatsAppUrl`, `buildWaitlistWhatsAppMessage`, and `buildAbandonedCartWhatsAppMessage` on `window.OrbitAdminOpsV81`.
4. **Tests (`tests/test_v81_p2_waitlist_carts.sh`, `tests/test_pg15_full_erp.sh`)**
   - Dedicated `v8.1-P2` verification suite covering static/CSP/CDN/cost/RBAC checks, Node.js WhatsApp helper checks, `046` idempotency, 0 unindexed FKs, RLS/anon lockdown, live PG 15 E2E waitlist + restock + abandoned cart UPSERT + auto-recovery + auto-convert, and 12/12 exact `0.000` accounting reconciliation.

## v8.1-P2 Verification Gate (100% PASS)
- `tests/test_v81_p2_waitlist_carts.sh`: **7/7 PASS**
- `tests/audit_static_and_syntax.sh`: **5/5 PASS** (`12/12` JS valid, `0` external CDNs, `0` inline scripts/handlers, `0` cost leak, `0` Telegram traces)
- `python3 tests/test_contract_drift.py`: **PASS — 0 contract drifts** (`68/68` RPCs, `39/39` selects, `76` anon & `283` staff columns across `48` SQL migrations on live PG 15)
- `tests/test_v81_p1_ops_cod_risk.sh`: **7/7 PASS**
- `tests/test_v80_p6_ui_and_contract.sh`: **8/8 PASS**
- `tests/test_v78_p4_ui_and_csp.sh`: **7/7 PASS**
- `tests/test_v80_p5_reconciliation_000.sh`: **100% PASS** (`12/12` Exact `0.000`)
- `tests/test_pg15_full_erp.sh`: **100% PASS** (`48/48` SQL files + `040..046` idempotent re-runs)

---

# Orbit Boutique Women — v8.1.0 P1 Handoff (STOP-Gate Reached)

- **Active Release Track:** `v8.1.0-libya-fb-growth` (Facebook-First Libya Growth Roadmap)
- **Completed Phase:** `v8.1-P1` — Daily Ops Inbox, Messenger/WhatsApp Quick Paste Parser, COD Risk Guard (`0–100`), First-Party FB/UTM Attribution & 5-Step Public Order Tracking
- **Active Branch:** `feat/v8.1.0-libya-fb-growth` (merged `--no-ff` from `feat/v8.1-p1-ops-cod-risk`)
- **Latest Tag:** `v8.1.0-P1-ops-cod-risk`
- **Immutable Baseline / Rollback Tag:** `v8.0.0-accounting-erp-release`
- **Currency & Timezone:** `LYD` 3dp (`0.000`, `NUMERIC(15,3)`) · `Africa/Tripoli` (`UTC+2`)
- **Immutable SQL Baseline (`core.sql`, `store.sql`, `001`–`044`):** **0 files modified**
- **Next Phase (Awaiting Explicit User Approval):** `v8.1-P2` — Variant Waitlist (Back-in-Stock) & Abandoned Cart Recovery (`supabase/migrations/046_v81_p2_waitlist_and_abandoned_carts.sql`)

## v8.1-P1 Deliverables
1. **`supabase/migrations/045_v81_p1_ops_cod_risk_and_tracking.sql`** (Append-only, 100% idempotent)
   - Added attribution & COD risk columns to `public.orders` (`fbclid`, `fbc`, `fbp`, `utm_source`, `utm_medium`, `utm_campaign`, `cod_risk_score`, `cod_risk_reasons`) plus composite indexes for phone lookup and open risk inbox queries.
   - Added `compute_cod_risk_score(p_restaurant_id, p_phone, p_total, p_zone_id)` deterministic `0–100` risk engine (history of cancelled/failed deliveries, high ticket threshold, phone/address quality, repeat-buyer trust bonus) and wired automatic computation inside `create_odoo_store_order` (zero score/reason leakage to `anon`). Preserved both 14-arg (with `pg_advisory_xact_lock`) and 20-arg overloads for 100% backwards compatibility.
   - Added `get_open_tasks_inbox(p_restaurant_id)` (RBAC-filtered: `owner`/`manager`/`cashier`, hiding `overdue_ar` from `cashier`, zero `cost_price`/`moving_avg_cost`).
   - Added `lookup_customer_by_phone(p_restaurant_id, p_phone)` returning customer profile, last zone/address, order stats, open AR (`1140`), wallet balance (`2125`), and live COD risk preview.
   - Upgraded `track_order_public` with 5-step visual status timeline and `ORD-###` lookup gated by `p_phone_last4`, preserving both 2-arg `(UUID, TEXT)` and 3-arg `(UUID, TEXT, TEXT)` overloads with zero PII/cost leaks.
2. **Storefront (`index.html`, `js/storefront-app.js`, `js/boutique-core.js`, `js/supabase-client.js`)**
   - First-party `fbclid`/`_fbc`/`_fbp`/`utm_*` capture and forwarding on order submission (zero external scripts/pixels/CDNs).
   - Arabic-Indic digit normalization (`٠-٩` → `0-9`) on phone and tracking inputs.
   - Upgraded public tracking modal (`#trackOverlay`) with optional `trackPhoneLast4Inp`, 5-step progress timeline (`renderTrackingTimelineHtml`), and automatic `?track=` deep-link tracking.
3. **Admin Ops (`js/admin-app.js`, `js/supabase-client.js`)**
   - **Open Tasks Inbox (`صندوق المهام المفتوحة`)** on Overview and compact strip on Orders with instant one-click tab/filter navigation and strict RBAC.
   - **Messenger / WhatsApp Quick Paste Parser (`parseMessengerOrderText`)** + automatic phone lookup (`lookup_customer_by_phone`) inside the manual order creation modal.
   - **COD Risk Guard Badge** (`منخفض` / `متوسط` / `مرتفع`) on order cards + 1-click **طلب عربون (`2120`)** action invoking `recordCustomerDepositAccounting` + 1-click copy tracking link.
4. **Tests (`tests/test_v81_p1_ops_cod_risk.sh`, `tests/test_pg15_full_erp.sh`, `tests/test_v80_p6_ui_and_contract.sh`)**
   - Dedicated `v8.1-P1` verification script covering static/CSP/CDN/cost checks, Node.js unit checks (Messenger parser + Arabic-Indic digits), `045` idempotency, live PG 15 E2E tests (FB attribution, COD risk, customer lookup, Open Tasks RBAC, 5-step tracking, 0 PII/cost leak), and 12/12 `0.000` accounting reconciliation.

## v8.1-P1 Verification Gate (100% PASS)
- `tests/test_v81_p1_ops_cod_risk.sh`: **7/7 PASS**
- `tests/audit_static_and_syntax.sh`: **5/5 PASS** (`12/12` JS valid, `0` external CDNs, `0` inline scripts/handlers, `0` cost leak, `0` Telegram traces)
- `python3 tests/test_contract_drift.py`: **PASS — 0 contract drifts** (`62/62` RPCs, `39/39` selects, `76` anon & `283` staff columns across `47` SQL migrations)
- `tests/test_v80_p6_ui_and_contract.sh`: **8/8 PASS**
- `tests/test_v78_p4_ui_and_csp.sh`: **7/7 PASS**
- `tests/test_v80_p5_reconciliation_000.sh`: **100% PASS** (`12/12` Exact `0.000`)
- `tests/test_v80_p1..p4`: **100% PASS**
- `tests/test_pg15_full_erp.sh`: **100% PASS** (`47/47` SQL files + idempotent re-runs)
- `tests/test_v77_p0_regression.sh` & `tests/test_v77_p1_regression.sh`: **100% PASS**

---

# Orbit Boutique Women — Final Release Handoff (`v8.0.0-accounting-erp-release`)

- **Release Track:** `v8.0.0-accounting-erp` (**COMPLETED — Phases `P0`..`P6`**)
- **Active Branch:** `feat/v8.0.0-accounting-erp` (merged `--no-ff` from `feat/v8.0-p6-dynamic-ui`)
- **Final Release Tag:** `v8.0.0-accounting-erp-release`
- **Baseline Rollback Tag:** `v7.8.0-pre-v8-accounting`
- **Currency & Timezone:** `LYD` 3dp (`0.000`, `NUMERIC(15,3)`) · `Africa/Tripoli` (`UTC+2`)
- **Database Migrations Touched in P6:** **0** (`001`–`044` preserved untouched)

## P6 Deliverables (Zero-Hardcoding Dynamic Frontend UI & Contract Wiring)
1. **`js/supabase-client.js`**
   - Added all **21** `v8.0` RPC wrappers (`seedDefaultTreasuriesAndPaymentMethods`, `upsertTreasury`, `upsertPaymentMethod`, `postTreasuryTransfer`, `settleClearingAccount`, `postPurchaseLandedCost`, `recordSupplierAdvance`, `applySupplierAdvance`, `recordCustomerArPayment`, `getArAgingReport`, `openCashierShift`, `closeCashierShift`, `redeemOrRefundCustomerWallet`, `getCustomerWalletReconciliation`, `postInventoryNrvWritedown`, `recordOperatingExpenseAccounting`, `settleAccruedExpense`, `registerFixedAsset`, `postMonthlyDepreciation`, `disposeFixedAsset`, `runExactReconciliationAudit`) and **9** table fetchers.
   - Updated all 8 legacy RPC wrappers (`postPurchaseInvoice`, `recordSupplierPayment`, `postOrderSaleAccounting`, `postReturnOrExchangeAccounting`, `settleCourierCodAccounting`, `postOperatingExpense`, `postOpeningBalances`, `postOwnerEquityTransaction`) to pass dynamic `v8.0` parameters with **0 contract drifts** (`59/59` RPCs, `39/39` selects).
   - Enforced cashier hydration restrictions (`treasuryTransfers`, `supplierAdvances`, `purchaseLandedCosts`, `fixedAssets`, `nrvWritedowns`).
2. **`js/admin-reports.js`**
   - Upgraded **Zero-Variance Reconciliation (`0.000`)** to display all **12 axes** + dynamic `treasuries` liquidity table + `run_exact_reconciliation_audit` master audit button.
   - Added **AR Aging (`GL 1140`)** report (`0 – 30`, `31 – 60`, `61 – 90`, `+90` days) with inline AR collection (`record_customer_ar_payment`) using dynamic payment methods/treasuries.
   - Upgraded **Income Statement (P&L)** to surface all `v8.0` lines (`4300`, `4310`, `5115`, `5250`, `5280`, `5295`) and **Owner Equity** to dynamic treasuries/payment methods + all 4 equity types.
   - Verified CSV injection neutralization (`=`, `+`, `-`, `@`, `	`, `
`) and `0.000` LYD precision.
3. **`js/admin-erp-ops.js`**
   - Added **الخزائن والأصول (`renderTreasuries`)** module with 5 sub-tabs (`treasuries`, `methods`, `transfers` + `1129` clearing settlement, `ppe` IAS 16 register/depreciate/dispose, `expenses` dynamic + accrued `2130` settlement), strictly locked behind `canAccessFinancialOps(role)` (`owner`/`manager` only).
   - Upgraded **Purchases (`renderPurchases`)** with IAS 2.11 Landed Costs (`landed`), Supplier Advances `1150` (`advances`), early-settlement cash discount `4300` (`suppliers`), comprehensive Opening Voucher (`opening`), and dynamic payment methods (`invoices`).
   - Upgraded **Inventory (`renderInventory`)** with IAS 2.9 NRV Write-Down (`nrv`).
4. **`js/admin-app.js` & `admin.html`**
   - Added `treasuries` tab to sidebar & mobile More Drawer while enforcing strict RBAC (`CASHIER_ALLOWED_TABS = ['orders', 'returns', 'shipping']` and hiding disallowed `[data-drawer-nav]` buttons for cashier).
   - Added **Cashier Shifts & Z-Report Close (`1111 -> 1110`)** card and **Split Payments + 3 Delivery Fee Modes (`store_revenue`, `third_party_courier`, `store_absorbed`)** posting modal in Orders.
   - Upgraded **Shipping** with dynamic COD settlement payment methods, `deduct_courier_payable` (`2140`) netting, and 3 delivery fee modes + `courier_cost` on Delivery Zones.
   - Upgraded **Returns** with `item_condition` (`restockable` vs `damaged` `5280`), dynamic refund channels + Customer Wallet (`2125`), and **Customer Wallets** management card (`redeem_or_refund_customer_wallet`).
5. **`tests/test_v80_p6_ui_and_contract.sh`**
   - Automated Node.js + static verification suite for Zero-Hardcoding, CSP, RBAC, 12-axis reconciliation, AR Aging, v8.0 P&L, 3 delivery modes, CSV injection neutralization, and zero SQL migration tampering.

## Final Release Verification Gate (100% PASS)
- `tests/test_v80_p6_ui_and_contract.sh`: **8/8 PASS**
- `tests/audit_static_and_syntax.sh`: **5/5 PASS** (`12/12` JS valid, `0` external CDNs, `0` inline scripts/handlers, `0` cost leak, `0` Telegram traces)
- `python3 tests/test_contract_drift.py`: **PASS — 0 contract drifts** (`59/59` RPCs, `39/39` selects, `76` anon & `283` staff columns verified on live PG 15)
- `tests/test_v78_p4_ui_and_csp.sh`: **7/7 PASS**
- `tests/test_v80_p5_reconciliation_000.sh`: **100% PASS** (12/12 exact `0.000` reconciliation)
- `tests/test_v80_p4_ppe_equity_returns.sh`: **100% PASS**
- `tests/test_v80_p3_pos_shifts.sh`: **100% PASS**
- `tests/test_v80_p2_purchases_ias2.sh`: **100% PASS**
- `tests/test_v80_p1_treasuries.sh`: **100% PASS**
- `tests/test_pg15_full_erp.sh`: **100% PASS** (`46/46` SQL files + idempotent re-runs)
- `tests/test_v77_p0_regression.sh` & `tests/test_v77_p1_regression.sh`: **100% PASS**

## Production Deployment Guide (`v8.0.0-accounting-erp-release`)
1. **Database (Supabase SQL Editor / CLI):** Apply migrations `040` → `044` in exact order (`040_v80_p1_treasuries_and_payment_methods.sql` through `044_v80_p5_exact_reconciliation_000.sql`); all 5 migrations are append-only and 100% idempotent.
2. **Seed Dynamic Defaults:** From Admin → **الخزائن والأصول**, click initialization (or run `seed_default_treasuries_and_payment_methods(restaurant_id)`) to seed default treasuries (`1110`, `1111`, `1120`) and payment methods without hardcoding.
3. **Static Hosting (Cloudflare Pages / Netlify):** Deploy static assets (`index.html`, `admin.html`, `js/`, `assets/`, `_headers`) — zero build step, zero external CDNs, strict CSP enforced via `_headers`.
4. **Post-Deploy Verification:** Sign in as `owner`, open **التقارير المالية → المطابقة الصفرية (`0.000`)**, and run **تشغيل التدقيق الشامل (`run_exact_reconciliation_audit`)** to confirm `12/12` axes at `0.000` variance.
5. **Rollback Plan:** If needed, revert frontend to tag `v7.8.0-pre-v8-accounting`; all `v8.0` migrations preserve backwards-compatible v7.x RPC overloads.

---

# Orbit Boutique Women — v8.0.0 P5 Handoff (STOP-Gate Reached)

- **Active Release Track:** `v8.0.0-accounting-erp`
- **Completed Phase:** `P5` — Exact `0.000` Subledger-to-GL Reconciliation (12-Way Audit), Full IFRS P&L-to-BS Parity & Compound Multi-Month ERP Stress Proof
- **Active Branch:** `feat/v8.0.0-accounting-erp` (merged `--no-ff` from `feat/v8.0-p5-reconciliation`)
- **Latest Tag:** `v8.0.0-P5-reconciliation`
- **Baseline Rollback Tag:** `v7.8.0-pre-v8-accounting`
- **Next Phase (Awaiting Explicit User Approval):** `P6` — Zero-Hardcoding Dynamic Frontend UI (`admin-app.js`, `admin-erp-ops.js`, `admin-reports.js`, `supabase-client.js`, `admin.html`) & Final `v8.0.0-accounting-erp-release`

## P5 Deliverables
- `supabase/migrations/044_v80_p5_exact_reconciliation_000.sql` (Append-only, 100% idempotent, `NUMERIC(15,3)` LYD, `Africa/Tripoli`, strict `0.000` tolerance)
  - **Part A (`get_income_statement`):** Added `other_revenue` (`4300 PURCHASE_CASH_DISCOUNT`, `4310 GAIN_ON_DISPOSAL`, and any custom `revenue` accounts) plus explicit v8.0 lines (`gateway_fees` `5250`, `cash_short_over` `5115`, `depreciation_expense` `5280`, `loss_on_disposal` `5295`), guaranteeing `get_income_statement.net_profit == get_balance_sheet.current_net_income` with `0.000` variance.
  - **Part B (`get_reconciliation_report`):** Upgraded from 3-way (`0.005` tolerance) to **12-way exact `0.000` point-in-time reconciliation** (`trial_balance`, `balance_sheet`, `inventory` including `reserved_qty`, split-payment-aware `cod`, `customers_ar`, `suppliers_ap` incl. `cash_discount` & advance applications, `supplier_advances`, `customer_deposits`, `customer_wallets`, `accrued_expenses`, `courier_payable`, `fixed_assets_ppe`) plus dynamic `treasuries` liquidity breakdown.
  - **Part C (`run_exact_reconciliation_audit`):** Owner/manager master audit RPC asserting `12/12` subledger checks = `0.000`, `pl_vs_bs_net_income_variance = 0.000`, `0` unbalanced JEs, and `0` negative-stock variants.
  - **Part D (`post_inventory_nrv_writedown`):** Aligned IAS 2.9 NRV write-down with total store-owned inventory (`stock_qty + reserved_qty`) so unposted orders never create GL `1200` drift.
- `tests/test_v80_p5_reconciliation_000.sh` — Full compound multi-month ERP stress test (`P1`+`P2`+`P3`+`P4`+`P5`) proving `12/12` non-zero subledgers reconcile to `0.000` + historical point-in-time audit (`2026-04-06`) + P&L/BS parity (`86.000 == 86.000`).
- `tests/test_pg15_full_erp.sh` — Upgraded to apply the full **46-file** SQL chain (`core.sql` -> `store.sql` -> `001..044` + `040..044` idempotent re-runs).

## P5 Verification Gate (100% PASS)
- `tests/test_v80_p5_reconciliation_000.sh`: **PASS (100% — 12/12 exact `0.000`)**
- `tests/test_v80_p4_ppe_equity_returns.sh`: **PASS (100%)**
- `tests/test_v80_p3_pos_shifts.sh`: **PASS (100%)**
- `tests/test_v80_p2_purchases_ias2.sh`: **PASS (100%)**
- `tests/test_v80_p1_treasuries.sh`: **PASS (100%)**
- `tests/audit_static_and_syntax.sh`: **5/5 PASS**
- `tests/test_contract_drift.py`: **PASS (0 drifts across 38/38 RPCs, 30/30 selects, 46 migrations)**
- `tests/test_pg15_full_erp.sh`: **100% PASS (46/46 SQL files)**
- `tests/test_v77_p0_regression.sh` & `tests/test_v77_p1_regression.sh`: **100% PASS**
- `tests/test_v78_p4_ui_and_csp.sh`: **7/7 PASS**

---

# Orbit Boutique Women — v8.0.0 P4 Handoff (STOP-Gate Reached)

- **Active Release Track:** `v8.0.0-accounting-erp`
- **Completed Phase:** `P4` — Damaged vs. Restockable Returns, Customer Wallet (`2125`), NRV Write-Down (`IAS 2.9`), Dynamic & Accrued OpEx (`2130`), PPE & Depreciation (`IAS 16`), Comprehensive Opening Voucher & Owner Equity/Drawings
- **Active Branch:** `feat/v8.0.0-accounting-erp` (merged `--no-ff` from `feat/v8.0-p4-ppe-equity-returns`)
- **Latest Tag:** `v8.0.0-P4-ppe-equity-returns`
- **Baseline Rollback Tag:** `v7.8.0-pre-v8-accounting`
- **Next Phase (Awaiting Explicit User Approval):** `P5` — Exact `0.000` Subledger-to-GL Reconciliation & Full Compound Stress Test (`supabase/migrations/044_v80_p5_exact_reconciliation_000.sql`)

## P4 Deliverables
- `supabase/migrations/043_v80_p4_returns_nrv_ppe_expenses_equity.sql` (Append-only, 100% idempotent, `NUMERIC(15,3)` LYD, `Africa/Tripoli`, `0` unindexed FKs, zero hardcoded payment channels)
  - **COA & Core Guards:** Extended `seed_default_coa` with `4310 GAIN_ON_DISPOSAL` and `5295 LOSS_ON_DISPOSAL`; expanded `journal_entries` (`wallet_transaction`, `ppe_acquisition`, `ppe_disposal`, `accrual_settlement`, `equity_capital`), `post_journal_entry` RBAC matrix, and `reverse_journal_entry` operational subledger protection (while preserving `owner_equity` reversibility).
  - **Returns & Customer Wallet (`2125`):** Added `customer_wallets` & immutable `customer_wallet_transactions`; upgraded `returns` (`item_condition`, `refund_treasury_id`, `wallet_transaction_id`); upgraded `post_return_or_exchange_accounting` (12-arg + 9-arg v7.x backwards-compatible overload preserving `AUD-07` canonical lock order) so damaged returns do not restock (`DR 5110 / CR 5100`) while restockable returns restock (`DR 1200 / CR 5100`) and wallet refunds credit `2125`; added `redeem_or_refund_customer_wallet` and `get_customer_wallet_reconciliation`.
  - **NRV Write-Down (`IAS 2.9`):** Added immutable `inventory_nrv_writedowns` and `post_inventory_nrv_writedown` (`NRV_WRITEDOWN` with `qty_delta = 0`, `moving_avg_cost` update, `DR 5110 / CR 1200`).
  - **Dynamic & Accrued OpEx (`2130`):** Extended `operating_expenses` + upgraded `guard_posted_expense`; added immutable `accrued_expense_settlements`; upgraded `post_operating_expense` and added `record_operating_expense_accounting` (dynamic `treasuries`/`payment_methods` + accrual mode `CR 2130`) and `settle_accrued_expense` (`DR 2130 / CR Treasury`).
  - **PPE & Depreciation (`IAS 16`):** Added `fixed_assets` & immutable `fixed_asset_depreciations`; added `register_fixed_asset`, `post_monthly_depreciation` (straight-line, duplicate-month guard), and `dispose_fixed_asset` (derecognition with `4310` Gain / `5295` Loss).
  - **Opening Voucher & Owner Equity:** Upgraded `post_opening_balances` (+dynamic `p_treasury_balances`, `p_extra_lines`, `p_ppe_assets` auto-registered in `fixed_assets`) and `post_owner_equity_transaction` (+`current_in`/`current_out` on `2210`, dynamic `p_treasury_id`/`p_payment_method_id`, preserving `AUD-06` non-treasury guard).
- `tests/test_v80_p4_ppe_equity_returns.sh` — Live PostgreSQL 15 numerical proof (`TB_diff=0.000`, `Inv_diff=0.000`, `Wallet_diff=0.000`, `2125=0.000`, `1200=250.000`, `2130=750.000`, `4310=600.000`, `3100=22300.000`, `3200=500.000`, `2210=200.000`, `0` unindexed FKs, RBAC & immutability verified).

## P4 Verification Gate (100% PASS)
- `tests/test_v80_p4_ppe_equity_returns.sh`: **PASS (100%)**
- `tests/test_v80_p3_pos_shifts.sh`: **PASS (100%)**
- `tests/test_v80_p2_purchases_ias2.sh`: **PASS (100%)**
- `tests/test_v80_p1_treasuries.sh`: **PASS (100%)**
- `tests/audit_static_and_syntax.sh`: **5/5 PASS**
- `tests/test_contract_drift.py`: **PASS (0 drifts across 38/38 RPCs, 30/30 selects, 45 migrations)**
- `tests/test_pg15_full_erp.sh`: **100% PASS**
- `tests/test_v77_p0_regression.sh` & `tests/test_v77_p1_regression.sh`: **100% PASS**
- `tests/test_v78_p4_ui_and_csp.sh`: **7/7 PASS**

---

# Orbit Boutique Women — v8.0.0 P3 Handoff (STOP-Gate Reached)

- **Active Release Track:** `v8.0.0-accounting-erp`
- **Completed Phase:** `P3` — POS Split Payments, Gateway Fees & Clearing, Flexible Delivery Fees (3 Modes), Tax-Ready Schema, Customers AR Subledger & Aging (`1140`), and Cashier Shifts & Z-Report Close (`1111 -> 1110`)
- **Active Branch:** `feat/v8.0.0-accounting-erp` (merged `--no-ff` from `feat/v8.0-p3-pos-shifts`)
- **Latest Tag:** `v8.0.0-P3-pos-shifts`
- **Baseline Rollback Tag:** `v7.8.0-pre-v8-accounting`
- **Next Phase (Awaiting Explicit User Approval):** `P4` — Damaged Returns, Customer Wallet (`2125`), NRV Write-Down (IAS 2.9), Dynamic OpEx, PPE Fixed Assets & Depreciation (IAS 16), Opening Voucher & Owner Equity (`supabase/migrations/043_v80_p4_returns_nrv_ppe_expenses_equity.sql`)

## P3 Deliverables
- `supabase/migrations/042_v80_p3_pos_split_delivery_ar_shifts.sql` (Append-only, 100% idempotent, `NUMERIC(15,3)` LYD, 0 unindexed FKs, zero hardcoded payment channels)
  - Expanded `journal_entries` (`shift_variance`) & `reverse_journal_entry` subledger guards (`shift_variance`, `order_payments`, `cashier_shifts`).
  - Expanded `delivery_zones` (`delivery_fee_mode`, `courier_cost`), `orders` (`delivery_fee_mode`, `courier_delivery_cost`, `tax_rate`, `tax_amount`, `ar_due_date`, `ar_paid_amount`, `ar_balance_due`, `shift_id`, `'partial'` `payment_status`), and `courier_settlements` (`courier_fee_deducted`, `net_received`, dynamic `treasury_id`/`payment_method_id`).
  - Created immutable `order_payments` & `customer_payments` with full FK indexes & RLS; upgraded `cashier_shifts` to `NUMERIC(15,3)` + closed-shift immutability trigger.
  - Upgraded `post_order_sale_accounting` (split payments, gateway fees `DR 5250`, clearing `DR 1129`, 3 delivery modes `4200`/`2140`/`5210`, tax-ready `2160`, AR `1140`, shift linking) and `settle_courier_cod_accounting` (dynamic treasuries + `p_deduct_courier_payable` netting `DR 2140` vs `CR 1130`).
  - Added `record_customer_ar_payment`, `get_ar_aging_report` (`0-30`, `31-60`, `61-90`, `90+` + GL `1140` variance), `open_cashier_shift`, and `close_cashier_shift` (`5115 CASH_SHORT_OVER` variance JE + automatic `1111 -> 1110` `shift_sweep` + `Z_REPORT_CLOSE` audit log).
- `tests/test_v80_p3_pos_shifts.sh` — Live PostgreSQL 15 numerical proof (`TB_diff=0.000`, `AR_diff=0.000`, `1130=0.000`, `2140=0.000`, `1111=50.000`, `5115=1.500`, `5250=3.000`, `5210=12.000`, `4200=15.000`, `4100=800.000`).

## P3 Verification Gate (100% PASS)
- `tests/test_v80_p3_pos_shifts.sh`: **PASS (100%)**
- `tests/test_v80_p2_purchases_ias2.sh`: **PASS (100%)**
- `tests/test_v80_p1_treasuries.sh`: **PASS (100%)**
- `tests/audit_static_and_syntax.sh`: **5/5 PASS**
- `tests/test_contract_drift.py`: **PASS (0 drifts across 38/38 RPCs, 30/30 selects, 44 migrations)**
- `tests/test_pg15_full_erp.sh`: **100% PASS**
- `tests/test_v77_p0_regression.sh` & `tests/test_v77_p1_regression.sh`: **100% PASS**
- `tests/test_v78_p4_ui_and_csp.sh`: **7/7 PASS**

---

# Orbit Boutique Women — v8.0.0 P2 Handoff (STOP-Gate Reached)

- **Active Track:** `v8.0.0-accounting-erp`
- **Completed:** `P0` (`v8.0.0-P0-baseline`), `P1` (`v8.0.0-P1-treasuries`), `P2` (`v8.0.0-P2-landed-costs`)
- **Next Phase:** `P3` — `supabase/migrations/042_v80_p3_pos_split_delivery_ar_shifts.sql` + `tests/test_v80_p3_pos_shifts.sh`
- **Master Plan:** `REMEDIATION_PLAN_v8_0.md`
- **Git Branch:** `feat/v8.0.0-accounting-erp` (merged from `feat/v8.0-p2-landed-costs` via `--no-ff`, last tag: `v8.0.0-P2-landed-costs`, rollback baseline: `v7.8.0-pre-v8-accounting`)
- **Delivered in P2 (`supabase/migrations/041_v80_p2_landed_costs_and_supplier_advances.sql`):**
  - Dynamic zero-hardcoding payment resolution (`_resolve_purchase_payment_channel`) wired to `treasuries` & `payment_methods` with 100% backwards compatibility for `'cash'`/`'bank'`/`'credit'`.
  - Post-invoice landed costs (`purchase_landed_costs`, `purchase_landed_cost_lines`, `post_purchase_landed_cost`) with exact **IAS 2.11 / IAS 2.34 partial-sale split** (`DR 1200 INVENTORY` for remaining batch units + `DR 5100 COGS` for already-sold units, `moving_avg_cost` update, `LANDED_COST_ADJ` audit movement).
  - Supplier advances subledger (`supplier_advances`, `supplier_advance_applications`, `record_supplier_advance`, `apply_supplier_advance`, plus automatic FIFO advance application inside `post_purchase_invoice`) tracking GL `1150`.
  - Trade discount (`post_purchase_invoice.p_discount_amount` reducing `1200 INVENTORY`) vs. Cash early-settlement discount (`record_supplier_payment.p_cash_discount` posting `CR 4300 PURCHASE_CASH_DISCOUNT` without altering inventory cost).
  - Mixed/split payments (`purchase_invoice_payments`, `p_payment_splits`) on both `post_purchase_invoice` and `record_supplier_payment`.
  - Full FK indexing, immutability triggers, `reverse_journal_entry` subledger guards, `idempotency_key` replay protection, and `PUBLIC`/`anon` privilege revocation.
- **Verification (100% PASS on PG 15):**
  - `tests/test_v80_p2_purchases_ias2.sh` (PASS: `041` idempotent, `TB_diff=0.000`, `Inv=3190.000` diff `0.000`, `Adv=0.000` diff `0.000`, `AP=60.000` diff `0.000`, `4300=50.000`, `5100=1170.000`, `1124=3580.000`, RBAC & immutability verified)
  - `tests/test_v80_p1_treasuries.sh` (PASS)
  - `tests/audit_static_and_syntax.sh` (5/5 PASS)
  - `tests/test_contract_drift.py` (0 drifts, 38/38 RPCs, 30/30 selects, 43 migrations)
  - `tests/test_pg15_full_erp.sh` (100% PASS)
  - `tests/test_v77_p0_regression.sh` & `tests/test_v77_p1_regression.sh` (100% PASS)
  - `tests/test_v78_p4_ui_and_csp.sh` (7/7 PASS)

---

# Orbit Boutique Women — v8.0.0 P1 Handoff (STOP-Gate Reached)

- **Active Track:** `v8.0.0-accounting-erp`
- **Completed:** `P0` (`v8.0.0-P0-baseline`), `P1` (`v8.0.0-P1-treasuries`)
- **Next Phase:** `P2` — `supabase/migrations/041_v80_p2_landed_costs_and_supplier_advances.sql` + `tests/test_v80_p2_purchases_ias2.sh`
- **Master Plan:** `REMEDIATION_PLAN_v8_0.md`
- **Git Branch:** `feat/v8.0.0-accounting-erp` (last tag: `v8.0.0-P1-treasuries`, rollback baseline: `v7.8.0-pre-v8-accounting`)
- **Verification (100% PASS on PG 15):**
  - `tests/test_v80_p1_treasuries.sh` (COA=46, 0 rigid payment_method CHECKs, 040 idempotent, `1111->1110` sweep & `1129->1120` clearing settlement `TB_diff=0.000`, RBAC + immutability verified)
  - `tests/audit_static_and_syntax.sh` (5/5 PASS)
  - `tests/test_contract_drift.py` (0 drifts, 38/38 RPCs, 30/30 selects)
  - `tests/test_pg15_full_erp.sh` (100% PASS)
  - `tests/test_v77_p0_regression.sh` & `tests/test_v77_p1_regression.sh` (100% PASS)
  - `tests/test_v78_p4_ui_and_csp.sh` (7/7 PASS)

---

# Orbit Boutique Women ERP — Final Hardened Release Handoff (`v7.6.0-hardened-release`)

- **Project:** `orbit_boutique_women`
- **Branch:** `main` (merged from `fix/v7.6.0-redteam-remediation`)
- **Current Release Tag:** `v7.6.0-hardened-release`
- **Baseline Tag:** `v7.5.0-hardened-release`
- **Track:** `v7.6.0-redteam-remediation` (**COMPLETE — Phases 0–4, 15/15 Audit Findings `AUD-01..15` Resolved**)
- **Reference Plan:** `REMEDIATION_PLAN_v7_6.md` & `PROGRESS.json`
- **Regression Suite:** `tests/test_v76_redteam_regression.sh`
- **Currency & Timezone:** `LYD 3dp` (`0.001` dirham, `NUMERIC(15,3)`) · `Africa/Tripoli` (`UTC+2`)

## Completed in Phase 4 (`supabase/migrations/035_v76_p2_fk_indexes_and_precision.sql`)
1. **`AUD-09` (DB part — `set_order_status`):** Extended `delivery_assignments_status_check` to include `'cancelled'`, and updated `public.set_order_status` on `'cancelled'` to sync `order_items.returned_qty = quantity` and `delivery_assignments.status = 'cancelled'` for active (`assigned`, `out_for_delivery`) assignments.
2. **`AUD-11` (`P2` — FK Indexes):** Added btree indexes covering all remaining unindexed foreign keys across `public` (`0` unindexed FKs remaining).
3. **`AUD-12` (`P2` — Multi-Line COGS Stamping):** Fixed `public.post_order_sale_accounting` to stamp each `SALE` row in `stock_movements` with `-(ROUND(ABS(qty_delta) * v_item_cost, 3))` instead of overwriting all rows for the same variant with a single line's total.
4. **`AUD-14` (`P2` — Role Enumeration & `reserved_qty` Lockdown):** Restricted `public.resolve_my_restaurant_role` to restaurant owners or active `restaurant_staff` members (returning `ok: false` to unrelated authenticated callers), and revoked `SELECT (reserved_qty)` on `public.product_variants` from `authenticated`.
5. **`AUD-15` (`P2` — Purchase Precision Alignment):** Rounded `(elem->>'unit_cost')::NUMERIC` to 4dp (`ROUND(..., 4)`) inside `public.post_purchase_invoice` pre-subtotal query so invoice headers and GL 1200 match `SUM(purchase_invoice_lines.line_total)` exactly.
6. Registered `035` in `PROGRESS.json` (`sql_migration_order`, 37 files) and `tests/test_pg15_full_erp.sh`, and extended `tests/test_v76_redteam_regression.sh` with `AUD-09` (DB), `AUD-11`, `AUD-12`, `AUD-14`, `AUD-15` + `035` idempotency.

## Final Release Verification Evidence (`v7.6.0-hardened-release`)
- `tests/test_v76_redteam_regression.sh`: **100% PASS** (`033..035` idempotent re-runs + PG 15 `AUD-01..15` + Node.js `AUD-09` frontend & `AUD-13`).
- `tests/test_pg15_full_erp.sh`: **100% PASS** (`37/37` SQL files `core.sql` → `store.sql` → `001..035` + `028..035` idempotent re-runs + full IFRS/IAS 2 E2E & adversarial suite).
- `tests/test_contract_drift.py`: **0 contract drifts** (`38/38` RPCs, `29/29` selects, `76` anon columns, `132` staff columns, `37` SQL migrations).
- `tests/audit_static_and_syntax.sh`: **5/5 PASS** (`11/11` JS files valid, `0` external CDN, `0` inline scripts/handlers, `0` cost leak, `0` Telegram client traces).
- `tests/test_v75_redteam_regression.sh`: **ALL PASS** (`030..032` idempotent + PG 15 `AUD-01..14` + static checks).

## Production Deployment Order
1. Apply all **37 SQL files** in the exact order listed in `PROGRESS.json` (`sql_migration_order`: `supabase/core.sql` → `supabase/store.sql` → `001..035`).
2. Deploy `supabase/functions/telegram-notify/index.ts` to Supabase Edge Functions.
3. Publish static root to Cloudflare Pages with `_headers` (`script-src 'self'`).

---

# Orbit Boutique Women ERP — `v7.6.0-redteam-remediation` Handoff (Phase 3 Complete — STOP GATE)

- **Project:** `orbit_boutique_women`
- **Active Branch:** `fix/v7.6.0-redteam-remediation`
- **Baseline Tag:** `v7.5.0-hardened-release`
- **Current Phase:** `PHASE_3_COMPLETED` (`v7.6.0-P3-frontend-resilience`)
- **Next Phase (Start Here in New Session):** `PHASE_4` — P2 Performance, Accounting Precision & Final Release (`AUD-09` DB part, `AUD-11`, `AUD-12`, `AUD-14`, `AUD-15`, migration `035_v76_p2_fk_indexes_and_precision.sql`)
- **Reference Plan:** `REMEDIATION_PLAN_v7_6.md` & `PROGRESS.json`
- **Regression Suite:** `tests/test_v76_redteam_regression.sh`
- **Currency & Timezone:** `LYD 3dp` (`0.001` dirham, `NUMERIC(15,3)`) · `Africa/Tripoli` (`UTC+2`)

## Completed in Phase 3 (`js/admin-app.js`, `js/supabase-client.js`, `tests/test_v76_redteam_regression.sh`)
1. **`AUD-09` (`P1` frontend part — `js/admin-app.js`):**
   - Added stable action-scoped `idempotency_key` (`_guard().getActionIdempotencyKey(ordScope, 'pos-ord')`) to manual POS order submission in `Supabase.createOdooStoreOrder(...)`, clearing the key via `_guard().clearActionIdempotencyKey(ordScope)` only after success so retries reuse the same key without creating duplicate orders.
   - Replaced hardcoded `'cod'` with `ord.payment_method || null` in `Supabase.postOrderSaleAccounting(ord.id, null, ord.payment_method || null)` so non-COD orders preserve their actual payment channel.
2. **`AUD-13` (`P2` — `js/supabase-client.js`):**
   - Updated `refreshSession()` catch block to inspect `Number(err && err.status)` and call `clearSession()` **only** on explicit auth errors (`400`, `401`, `403`), preserving `refresh_token` across transient `NETWORK_TIMEOUT`, `OFFLINE`, and `5xx` errors so staff sessions recover automatically when connectivity returns.
3. **Regression Suite (`tests/test_v76_redteam_regression.sh`):**
   - Added Node.js structural and live runtime unit/regression assertions covering `AUD-09` (frontend idempotency retry/clear & dynamic `payment_method`) and `AUD-13` (`NETWORK_TIMEOUT`, `OFFLINE`, `503` preservation + recovery + `400/401/403` `clearSession()`).

## Verification Evidence (Phase 3 Gate)
- `tests/audit_static_and_syntax.sh`: **5/5 PASS** (`11/11` JS files valid, `0` external CDN, `0` inline scripts/handlers, `0` cost leak, `0` Telegram traces).
- `tests/test_contract_drift.py`: **0 contract drifts** (`38/38` RPCs, `29/29` selects, `76` anon columns, `132` staff columns, `36` SQL migrations).
- `tests/test_v76_redteam_regression.sh`: **100% PASS** (`033` + `034` idempotent re-runs + PG 15 `AUD-01..08, AUD-10` + Node.js `AUD-09` frontend & `AUD-13`).
- `tests/test_v72_redteam_regression.sh`: **9/9 PASS** (confirming zero regression on single-flight `refreshSession` lock & Realtime auth).

## Exact Instructions for Next Session (Phase 4 — Final Release)
1. Confirm branch `fix/v7.6.0-redteam-remediation` and tag `v7.6.0-P3-frontend-resilience`.
2. Create `supabase/migrations/035_v76_p2_fk_indexes_and_precision.sql`:
   - `AUD-09` (DB part): Sync `delivery_assignments.status = 'cancelled'` and `order_items.returned_qty = quantity` on cancellation in `set_order_status`.
   - `AUD-11` (`P2`): Add indexes for all 23 unindexed foreign keys.
   - `AUD-12` (`P2`): Fix multi-line same-variant `stock_movements.total_cost` stamping in `post_order_sale_accounting` (`-(ROUND(ABS(qty_delta) * v_item_cost, 3))`).
   - `AUD-14` (`P2`): Restrict `resolve_my_restaurant_role` to owner/active staff and revoke `SELECT (reserved_qty)` on `product_variants` from `authenticated`.
   - `AUD-15` (`P2`): Round `unit_cost` to 4dp in `post_purchase_invoice` pre-subtotal query to match loop calculation.
3. Register `035` in `PROGRESS.json` (`sql_migration_order`) and `tests/test_pg15_full_erp.sh`, extend `tests/test_v76_redteam_regression.sh` with `AUD-09` (DB), `AUD-11`, `AUD-12`, `AUD-14`, `AUD-15`.
4. Run full verification (`test_v76_redteam_regression.sh`, `test_pg15_full_erp.sh`, `test_contract_drift.py`, `audit_static_and_syntax.sh`, `test_v75_redteam_regression.sh`), update `PROGRESS.json` & `HANDOFF.md`, merge to `main`, tag `v7.6.0-hardened-release`, and package final `.zip` (including `.git`).

---

# Orbit Boutique Women ERP — `v7.6.0-redteam-remediation` Handoff (Phase 2 Complete — STOP GATE)

- **Project:** `orbit_boutique_women`
- **Active Branch:** `fix/v7.6.0-redteam-remediation`
- **Baseline Tag:** `v7.5.0-hardened-release`
- **Current Phase:** `PHASE_2_COMPLETED` (`v7.6.0-P2-db-integrity`)
- **Next Phase (Start Here in New Session):** `PHASE_3` — P1/P2 Frontend Idempotency & Auth Resilience (`AUD-09` frontend part, `AUD-13` in `js/admin-app.js` & `js/supabase-client.js`)
- **Reference Plan:** `REMEDIATION_PLAN_v7_6.md` & `PROGRESS.json`
- **Regression Suite:** `tests/test_v76_redteam_regression.sh`
- **Currency & Timezone:** `LYD 3dp` (`0.001` dirham, `NUMERIC(15,3)`) · `Africa/Tripoli` (`UTC+2`)

## Completed in Phase 2 (`supabase/migrations/034_v76_p1_orders_ratelimit_and_returns.sql`)
1. **`AUD-05` (`P1`):** Extended `trg_orders_posted_invoice_guard` to `BEFORE INSERT OR UPDATE OR DELETE`, blocking direct `INSERT` on `public.orders` by `anon`/`authenticated` (`DIRECT_ORDER_INSERT_FORBIDDEN`) and guarding `payment_status`, `payment_method`, `cod_settlement_id`, `deposit_journal_entry_id`, and `deposit_stock_reserved` against direct `UPDATE`.
2. **`AUD-06` (`P1`):** Removed guessed `v_code` from `_rate_limit_client_fp('')` in `track_order_public` and `validate_promo_code`, added per-store NULL-IP caps (`60/60s` and `40/60s`), and enforced `_rate_limit_client_fp('')` + NULL-IP store cap unconditionally in `create_odoo_store_order`.
3. **`AUD-07` (`P1`):** Hardened `record_failed_delivery_accounting` to reject orders with `returned_amount > 0` or any `order_items.returned_qty > 0` (`PARTIAL_RETURN_EXISTS`).
4. **`AUD-08` (`P1`):** Restricted `public.create_courier` to `ARRAY['owner','manager']` (blocking `cashier`) and revoked `anon`.
5. **`AUD-10` (`P1`):** Revoked legacy unused `public.get_executive_analytics(UUID, INT)` from `PUBLIC, anon, authenticated`.
6. Registered `034` in `PROGRESS.json` (`sql_migration_order`, 36 files) and `tests/test_pg15_full_erp.sh`.

## Verification Evidence (Phase 2 Gate)
- `tests/test_v76_redteam_regression.sh`: **100% PASS** (`033` + `034` idempotent re-runs + `AUD-01..08`, `AUD-10` PASS under Supabase default privileges on PG 15).
- `tests/test_contract_drift.py`: **0 contract drifts** (`38/38` RPCs, `29/29` selects, `36` SQL migrations).
- `tests/test_v75_redteam_regression.sh`: **ALL PASS** (`030..032` idempotent + PG 15 `AUD-01..14` + static checks).
- `tests/test_pg15_full_erp.sh`: **100% PASS** (`36/36` SQL files + `028..034` idempotent re-runs + full IFRS/IAS 2 E2E & adversarial suite).

## Exact Instructions for Next Session (Phase 3 — `AUD-09` frontend & `AUD-13`)
1. Confirm branch `fix/v7.6.0-redteam-remediation` and tag `v7.6.0-P2-db-integrity`.
2. Update `js/admin-app.js`:
   - `AUD-09` (frontend part): Pass `idempotency_key` in manual order `createOdooStoreOrder` (`js/admin-app.js:2288`) and pass `ord.payment_method || null` instead of hardcoded `'cod'` in `postOrderSaleAccounting` (`js/admin-app.js:2427`).
3. Update `js/supabase-client.js`:
   - `AUD-13` (`P2`): In `refreshSession()` (`js/supabase-client.js:319`), only call `clearSession()` on auth errors (`400/401/403`), preserving `refresh_token` on `NETWORK_TIMEOUT`/`OFFLINE`/`5xx`.
4. Add Node.js unit/regression assertions for `AUD-09` (frontend) & `AUD-13`, run `tests/audit_static_and_syntax.sh`, `tests/test_contract_drift.py`, and `tests/test_v76_redteam_regression.sh`.
5. Update `PROGRESS.json` & `HANDOFF.md`, commit + tag `v7.6.0-P3-frontend-resilience`, and package full `.zip` (including `.git`).

---

# Orbit Boutique Women ERP — `v7.6.0-redteam-remediation` Handoff (Phase 1 Complete — STOP GATE)

- **Project:** `orbit_boutique_women`
- **Active Branch:** `fix/v7.6.0-redteam-remediation`
- **Baseline Tag:** `v7.5.0-hardened-release`
- **Current Phase:** `PHASE_1_COMPLETED` (`v7.6.0-P1-p0-lockdown`)
- **Next Phase (Start Here in New Session):** `PHASE_2` — P1 DB RLS, Accounting Integrity & Inventory Safety (`AUD-05`, `AUD-06`, `AUD-07`, `AUD-08`, `AUD-10`, migration `034`)
- **Reference Plan:** `REMEDIATION_PLAN_v7_6.md` & `PROGRESS.json`
- **Regression Suite:** `tests/test_v76_redteam_regression.sh`
- **Currency & Timezone:** `LYD 3dp` (`0.001` dirham, `NUMERIC(15,3)`) · `Africa/Tripoli` (`UTC+2`)

## Completed in Phase 0 & Phase 1 (`AUD-01..04`)
1. **Phase 0 (`v7.6.0-P0-baseline`):**
   - Created `REMEDIATION_PLAN_v7_6.md` (Phases 0–4 covering `AUD-01..15`, migrations `033..035`, per-phase STOP gates).
   - Created `tests/test_v76_redteam_regression.sh` simulating exact Supabase production `ALTER DEFAULT PRIVILEGES` on live PostgreSQL 15 and verified TDD red baseline prior to `033`.
2. **Phase 1 (`v7.6.0-P1-p0-lockdown` — `supabase/migrations/033_v76_p0_ownership_and_rpc_lockdown.sql`):**
   - **`AUD-01` (`P0`):** Revoked table-level `UPDATE` on `public.restaurants` from `PUBLIC, anon, authenticated`, re-granted column-level `UPDATE` excluding `id`, `owner_id`, `created_at` to `authenticated`, and added `BEFORE UPDATE` trigger `trg_guard_restaurant_ownership_mutation` (`public.guard_restaurant_ownership_mutation()`).
   - **`AUD-02` (`P0`):** Revoked unused legacy `SECURITY DEFINER` function `public.update_shipment_status(UUID, TEXT, UUID, TEXT, TEXT)` from `PUBLIC, anon, authenticated`.
   - **`AUD-03` (`P0`):** Hardened `public.assign_courier(UUID, UUID)` to block `delivery_failed`/`failed_delivery` and posted orders (`sales_journal_entry_id IS NOT NULL`), and compute 3dp net COD (`GREATEST(0, ROUND(COALESCE(total_amount,0) - COALESCE(deposit_paid,0), 3))`).
   - **`AUD-04` (`P0`):** Explicitly revoked internal helpers (`next_queue_number`, `auto_archive_stale_ready_orders`, `_rate_limit_client_fp`) from `PUBLIC, anon, authenticated` and staff-only RPCs (`assign_courier`, `create_courier`, `get_period_analytics`, `has_restaurant_role`, `safe_delete_or_archive_variant`, `sync_product_variants`) from `PUBLIC, anon`.
   - Registered `033` in `PROGRESS.json` (`sql_migration_order`, 35 files) and `tests/test_pg15_full_erp.sh`.

## Verification Evidence (Phase 1 Gate)
- `tests/test_v76_redteam_regression.sh`: **100% PASS** (`033` idempotent re-run + `AUD-01`, `AUD-02`, `AUD-03`, `AUD-04` PASS under Supabase default privileges on PG 15).
- `tests/test_contract_drift.py`: **0 contract drifts** (`38/38` RPCs, `29/29` selects, `35` SQL migrations).
- `tests/test_v75_redteam_regression.sh`: **ALL PASS** (`030..032` idempotent + PG 15 `AUD-01..14` + static checks).
- `tests/test_pg15_full_erp.sh`: **100% PASS** (`35/35` SQL files + `028..033` idempotent re-runs + full IFRS/IAS 2 E2E & adversarial suite).

## Exact Instructions for Next Session (Phase 2 — `AUD-05..08, AUD-10`)
1. Confirm branch `fix/v7.6.0-redteam-remediation` and tag `v7.6.0-P1-p0-lockdown`.
2. Extend `tests/test_v76_redteam_regression.sh` with TDD assertions for `AUD-05`, `AUD-06`, `AUD-07`, `AUD-08`, and `AUD-10` (verify failure before `034`).
3. Create `supabase/migrations/034_v76_p1_rls_accounting_and_inventory.sql`:
   - `AUD-05`: Fix `storage.objects` `product_images_manager_*` RLS policies using exact `storage.foldername(name)[1]` + `has_restaurant_role` UUID check.
   - `AUD-06`: Lock `public.operating_expenses` (`REVOKE INSERT, UPDATE, DELETE` / guard) and `public.purchase_invoices` / `public.purchase_invoice_lines` / `public.supplier_payments` against direct PostgREST financial mutations outside accounting RPCs.
   - `AUD-07`: Enforce strict FIFO / moving-average & return quantity / stock-guard consistency on `process_return` / `cancel_order` / `create_odoo_store_order` (as specified in `REMEDIATION_PLAN_v7_6.md`).
   - `AUD-08`: Lock `public.restaurant_staff` and `public.couriers` sensitive columns (`pin_hash`) and prevent manager self-escalation to `owner`.
   - `AUD-10`: Fix `get_executive_analytics` / reporting RPCs RBAC & tenant isolation (per `REMEDIATION_PLAN_v7_6.md`).
4. Register `034` in `PROGRESS.json` and `tests/test_pg15_full_erp.sh`, pass all 4 test suites, update `PROGRESS.json` & `HANDOFF.md`, commit + tag `v7.6.0-P2-db-rls-accounting`, and package full `.zip` (including `.git`).

---

# Orbit Boutique Women ERP — Final Hardened Release Handoff (`v7.2.0-hardened-release`)

- **Project:** `orbit_boutique_women`
- **Branch:** `main` (merged from `fix/v7.2.0-redteam-remediation`)
- **Current Release Tag:** `v7.2.0-hardened-release`
- **Baseline Tag:** `v7.1.0-pre-audit-fix` (`main` at `4f6760b`)
- **Track:** `v7.2.0-redteam-remediation` (**COMPLETE — 5/5 Phases, 9/9 Audit Findings Resolved**)
- **Reference Plan:** `REMEDIATION_PLAN_v7_2.md` & `PROGRESS.json`
- **Currency & Timezone:** `LYD 3dp` (`0.001` dirham, `NUMERIC(15,3)`) · `Africa/Tripoli` (`UTC+2`)

## Completed in Phase 4 (Final)
1. **`AUD-09` (`P2`) — Non-Retroactive Z-Report Returns Attribution (`027_v72_redteam_hardening.sql` Part G):**
   - Updated `public.get_daily_executive_summary(UUID, DATE)` so `today_gross_sales`, `today_returns_total`, `today_returned_qty`, `today_net_sales`, `today_cogs` (and `yesterday.*`) attribute returns (`returns.created_at`) and `RETURN_RESTOCK`/`EXCHANGE_IN` COGS reversals (`stock_movements.created_at` with `ref_table = 'returns'`) to the actual return date within sargable `Africa/Tripoli` boundaries—never retroactively mutating prior-day sales or COGS.
   - Preserved all existing response keys and `cashier` COGS/net_profit hiding.
2. **Migration `027` Registration & CI Integration:**
   - Registered `supabase/migrations/027_v72_redteam_hardening.sql` in `PROGRESS.json` (`sql_migration_order`, 29 files total), `tests/test_pg15_full_erp.sh` (full chain + idempotent re-run + R1.2 privilege check update), and `DEPLOY_GUIDE.md`.

## Final Release Verification Evidence (`v7.2.0-hardened-release`)
- `tests/test_v72_redteam_regression.sh`: **9/9 PASS** (`PASS=9, FAIL=0`, `AUD-01`..`AUD-09`).
- `tests/test_pg15_full_erp.sh`: **100% PASS** on PostgreSQL 15.20 (`29/29` SQL files `core.sql` → `store.sql` → `001`..`027` + `026`/`027` idempotent re-runs + `[P2.3]` + all legacy & V7.1 adversarial tests).
- `tests/test_contract_drift.py`: **0 contract drifts detected** (`35/35` RPC signatures & privileges, `30/30` table selects, `76` anon columns, `137` staff columns).
- `tests/audit_static_and_syntax.sh`: **5/5 PASS** (`11/11` JS files valid, `0` external CDN, `0` inline scripts/handlers, `0` cost leak, `0` Telegram client traces).
- **Compound Accounting Scenario (PG 15):** COD + Deposit (`30.000`) + Failed Delivery (`customer_deposit`) + Deposit Refund (`20.000`) + Next-Day Return (`100.000`) -> `TB_diff = 0.000`, `GL 2120 = 0.000`, `D1_net_sales = 110.000` (unchanged), `D2_returns_total = 100.000`.

## Production Deployment Order
1. Apply all **29 SQL files** in the exact order listed in `PROGRESS.json` (`sql_migration_order`: `supabase/core.sql` → `supabase/store.sql` → `001`..`027`).
2. Deploy `supabase/functions/telegram-notify/index.ts` to Supabase Edge Functions.
3. Publish static root to Cloudflare Pages with `_headers` (`script-src 'self'`).

---

# Orbit Boutique Women ERP — `v7.2.0-redteam-remediation` Handoff (Phase 3 Complete)

- **Project:** `orbit_boutique_women`
- **Active Branch:** `fix/v7.2.0-redteam-remediation`
- **Baseline Tag:** `v7.1.0-pre-audit-fix` (`main` at `4f6760b`)
- **Current Phase:** `PHASE_3_COMPLETED`
- **Next Phase (Start Here in New Session):** `PHASE_4` — P2 Z-Report Consistency & Final Release Hardening (`AUD-09`)
- **Reference Plan:** `REMEDIATION_PLAN_v7_2.md` & `PROGRESS.json`
- **Regression Suite:** `tests/test_v72_redteam_regression.sh`

## Completed in Phase 3 (`js/supabase-client.js`)
1. **`AUD-07` (`P1`) — Single-Flight `refreshSession()` Lock:**
   - Added module-scoped `refreshInFlight` promise deduplication to `refreshSession()` (`js/supabase-client.js`) so concurrent requests hitting an expired JWT share a single `grant_type=refresh_token` call instead of racing single-use refresh tokens and wiping the session.
2. **`AUD-08` (`P1`) — Realtime Auth & Error Resilience (`subscribeNewOrders`):**
   - Removed `cfg.anonKey` fallback in `resolveAccessToken()` (returns `null` when no authenticated `access_token` is available).
   - Updated `connect()` and `pushFreshAccessToken()` to skip/close the WebSocket cleanly when `!accessToken` instead of joining with `anonKey`.
   - Added handling in `ws.addEventListener('message')` for `phx_error`, `phx_close`, and `phx_reply` (`status === 'error'`) frames to close the socket and trigger backoff reconnect cleanly.
3. **Verification Gate (Phase 3):**
   - Node.js `AUD-07` = **PASS** (`refreshCount=1`, 3/3 concurrent requests fulfilled, session preserved).
   - Node.js `AUD-08` = **PASS** (0 `anonKey` joins on expired/failing refresh, `phx_reply` error closes socket cleanly).
   - `tests/audit_static_and_syntax.sh`: **5/5 PASS** (`11/11` JS files valid).

## Exact Instructions for Next Session (Phase 4 — Final)
1. Ensure you are on branch `fix/v7.2.0-redteam-remediation`.
2. Append **Part G (`AUD-09`)** to `supabase/migrations/027_v72_redteam_hardening.sql`:
   - Fix `public.get_daily_executive_summary` so `today_net_sales`, `today_returns_total`, `today_returned_qty`, and `yesterday_*` attribute returns to `returns.created_at` (Africa/Tripoli date range) rather than subtracting `o.returned_amount` / `oi.returned_qty` retroactively from `o.created_at`.
3. Register `supabase/migrations/027_v72_redteam_hardening.sql` in:
   - `PROGRESS.json` (`sql_migration_order`)
   - `tests/test_pg15_full_erp.sh` (add `027` to migration list + idempotency check)
   - `DEPLOY_GUIDE.md` (if migration list is documented there)
4. Run full verification (`test_v72_redteam_regression.sh` -> **9/9 PASS**, `test_pg15_full_erp.sh` -> **100% PASS**, `test_contract_drift.py` -> **0 drifts**, `audit_static_and_syntax.sh` -> **5/5 PASS**).
5. Update `PROGRESS.json` & `HANDOFF.md`, commit Phase 4, merge to `main`, tag `v7.2.0-hardened-release`, and package final `.zip` (including `.git`).

---

# Orbit Boutique Women ERP — `v7.2.0-redteam-remediation` Handoff (Phase 2 Complete)

- **Project:** `orbit_boutique_women`
- **Active Branch:** `fix/v7.2.0-redteam-remediation`
- **Baseline Tag:** `v7.1.0-pre-audit-fix` (`main` at `4f6760b`)
- **Current Phase:** `PHASE_2_COMPLETED`
- **Next Phase (Start Here in New Session):** `PHASE_3` — P1 Client Auth & Realtime Resilience (`AUD-07`, `AUD-08`)
- **Reference Plan:** `REMEDIATION_PLAN_v7_2.md` & `PROGRESS.json`
- **Regression Suite:** `tests/test_v72_redteam_regression.sh`

## Completed in Phase 2 (`supabase/migrations/027_v72_redteam_hardening.sql` Parts D–F & `js/supabase-client.js`)
1. **`AUD-04` (`P1`) — COD Settlement Guard (Part D):**
   - Updated `public.settle_courier_cod_accounting` to enforce `LOWER(orders.payment_method) = 'cod'` AND verify a `COD_RECEIVABLE` debit (`jl.debit > 0`) on `orders.sales_journal_entry_id`, blocking cash-posted or bank-posted orders from being settled as COD.
2. **`AUD-05` (`P1`) — Cashier Cost Leak Lockdown (Part E & `js/supabase-client.js`):**
   - Revoked table-level `SELECT` on `public.order_items` from `PUBLIC, anon, authenticated` and granted `SELECT` only on non-cost columns (excluding `unit_cost_snapshot`).
   - Restricted `stock_movements_staff_read` and `inv_adj_staff_select` RLS policies to `ARRAY['owner', 'manager']`.
   - Removed `unit_cost_snapshot` from `fetchAdminOrders()` (`js/supabase-client.js:734`) and added `'stockMovements'` and `'expenses'` to `CASHIER_RESTRICTED_HYDRATION_KEYS` (`js/supabase-client.js:816`).
3. **`AUD-06` (`P1`) — Direct Inventory & Expense Mutation Lockdown (Part F):**
   - Revoked table-level `UPDATE` on `public.product_variants` from `PUBLIC, anon, authenticated` and granted `UPDATE` only on non-stock/non-cost columns (excluding `stock_qty`, `reserved_qty`, `moving_avg_cost`, `cost_price`).
   - Tightened `managers_insert_variants` `WITH CHECK` to require `COALESCE(stock_qty, 0) = 0 AND COALESCE(reserved_qty, 0) = 0` (preserving `admin-app.js:2823` new-product creation).
   - Replaced `opex_staff_all` (`FOR ALL`) on `public.operating_expenses` with `opex_staff_select` (`FOR SELECT` for `owner/manager`), forcing all expense inserts through `post_operating_expense`.
4. **Verification Gate (Phase 2):**
   - `tests/test_v72_redteam_regression.sh 0`: `AUD-01..06` = **PASS** (`PASS=6, FAIL=3`; remaining 3 are Phases 3–4).
   - `tests/test_pg15_full_erp.sh`: **100% PASS**.
   - `tests/test_contract_drift.py`: **PASS** (`35/35` RPCs, `30/30` selects).
   - `tests/audit_static_and_syntax.sh`: **5/5 PASS**.

## Exact Instructions for Next Session (Phase 3)
1. Ensure you are on branch `fix/v7.2.0-redteam-remediation`.
2. Update `js/supabase-client.js`:
   - `AUD-07`: Add single-flight promise lock (`refreshInFlight`) to `refreshSession()` so concurrent expired-token requests share one refresh call instead of racing single-use refresh tokens.
   - `AUD-08`: In `subscribeNewOrders()`, require a valid authenticated `access_token` (never fall back to `anonKey` on `phx_join` or token refresh), handle `phx_error`/`phx_close`/auth-reply failures cleanly, and trigger reconnect/backoff.
3. Verify:
   - `tests/test_v72_redteam_regression.sh 0` (`AUD-01..08` must flip to `PASS`, `PASS=8, FAIL=1`).
   - `tests/audit_static_and_syntax.sh` (`5/5 PASS`).
   - `tests/test_contract_drift.py` (`0` drifts).
4. Update `PROGRESS.json` & `HANDOFF.md`, commit Phase 3, and package full `.zip` (including `.git`).

---

# Orbit Boutique Women ERP — `v7.2.0-redteam-remediation` Handoff (Phase 1 Complete)

- **Project:** `orbit_boutique_women`
- **Active Branch:** `fix/v7.2.0-redteam-remediation`
- **Baseline Tag:** `v7.1.0-pre-audit-fix` (`main` at `4f6760b`)
- **Current Phase:** `PHASE_1_COMPLETED`
- **Next Phase (Start Here in New Session):** `PHASE_2` — P1 Accounting & Security Lockdown (`AUD-04`, `AUD-05`, `AUD-06`)
- **Reference Plan:** `REMEDIATION_PLAN_v7_2.md` & `PROGRESS.json`
- **Regression Suite:** `tests/test_v72_redteam_regression.sh`

## Completed in Phase 1 (`supabase/migrations/027_v72_redteam_hardening.sql`)
1. **`AUD-01` (`P0`) — Staff RLS Lockout Fix (Part A):**
   - Added `staff_read_own_membership` (`FOR SELECT TO authenticated USING (user_id = (select auth.uid()))`) on `public.restaurant_staff` so `manager` and `cashier` roles can read their own active membership in `verifyStaffRole()` (`js/supabase-client.js:433`) without opening cross-staff or cross-tenant visibility.
2. **`AUD-03` (`P0`) — GL 2120 Deposit Trap Fix (Part B):**
   - Updated `public.refund_customer_deposit_accounting` to allow refunding remaining `GL 2120` deposit balances when `orders.status IN ('delivery_failed', 'failed_delivery')`, even if `sales_journal_entry_id IS NOT NULL` (from the failed delivery journal entry).
3. **`AUD-02` (`P0`) — Failed-Delivery Return/Exchange Loop Fix (Part C):**
   - Updated `public.record_failed_delivery_accounting` to mark `order_items.returned_qty = quantity` on restocked lines.
   - Updated `public.post_return_or_exchange_accounting` to reject orders with `status IN ('cancelled', 'delivery_failed', 'failed_delivery')`, preventing phantom double-restocking, negative COGS, and bogus cash refunds.
4. **Verification Gate (Phase 1):**
   - `tests/test_v72_redteam_regression.sh 0`: `AUD-01`, `AUD-02`, `AUD-03` = **PASS** (`PASS=3, FAIL=6`; remaining 6 are Phases 2–4).
   - `tests/test_pg15_full_erp.sh`: **100% PASS**.
   - `tests/test_contract_drift.py`: **PASS** (`35/35` RPCs, `30/30` selects).
   - `tests/audit_static_and_syntax.sh`: **5/5 PASS**.

## Exact Instructions for Next Session (Phase 2)
1. Ensure you are on branch `fix/v7.2.0-redteam-remediation`.
2. Append **Parts D, E, F** (`AUD-04`, `AUD-05`, `AUD-06`) to `supabase/migrations/027_v72_redteam_hardening.sql` (idempotent):
   - `AUD-04`: Block `settle_courier_cod_accounting` on non-COD orders (`payment_method <> 'cod'` or unposted COD).
   - `AUD-05`: Revoke `SELECT (unit_cost_snapshot)` on `order_items`, `*cost*` on `stock_movements`, and `unit_cost` on `inventory_adjustments` from `cashier` (or restrict to `owner, manager`).
   - `AUD-06`: Restrict direct `product_variants` `UPDATE` (block `stock_qty`/`moving_avg_cost`/`cost_price` direct mutation) and restrict `operating_expenses` direct `INSERT` to force RPC accounting.
3. Update `js/supabase-client.js` synchronously:
   - Remove `unit_cost_snapshot` from `fetchAdminOrders` (`order_items` select).
   - Add `'stockMovements'` (and `'expenses'` if restricted) to `CASHIER_RESTRICTED_HYDRATION_KEYS`.
4. Run full verification (`test_v72_redteam_regression.sh`, `test_contract_drift.py`, `audit_static_and_syntax.sh`, `test_pg15_full_erp.sh`), update `PROGRESS.json` & `HANDOFF.md`, commit Phase 2, and package full `.zip` (including `.git`).

---

# Orbit Boutique Women ERP — `v7.2.0-redteam-remediation` Handoff (Phase 0 Complete)

- **Project:** `orbit_boutique_women`
- **Active Branch:** `fix/v7.2.0-redteam-remediation`
- **Baseline Tag:** `v7.1.0-pre-audit-fix` (`main` at `4f6760b`)
- **Current Phase:** `PHASE_0_COMPLETED`
- **Next Phase (Start Here in New Session):** `PHASE_1` — P0 Critical DB Blockers (`AUD-01`, `AUD-02`, `AUD-03`)
- **Reference Plan:** `REMEDIATION_PLAN_v7_2.md` & `PROGRESS.json`
- **Regression Suite:** `tests/test_v72_redteam_regression.sh`

## Completed in Phase 0
1. Tagged baseline `v7.1.0-pre-audit-fix` on `main` and created branch `fix/v7.2.0-redteam-remediation`.
2. Added `REMEDIATION_PLAN_v7_2.md` detailing Phases 0–4 with exact file:line targets, non-breaking guards, and STOP gates.
3. Added `tests/test_v72_redteam_regression.sh` reproducing all 9 audit findings (`AUD-01`..`AUD-09`) deterministically on PostgreSQL 15 + Node.js (`PASS=0, FAIL=9` in Phase 0 baseline).
4. Verified baseline tests pass: `tests/audit_static_and_syntax.sh` (5/5), `tests/test_contract_drift.py` (35/35 RPCs, 30/30 selects), `tests/test_pg15_full_erp.sh` (100% PASS).

## Exact Instructions for Next Session (Phase 1)
1. Ensure you are on branch `fix/v7.2.0-redteam-remediation`.
2. Create `supabase/migrations/027_v72_redteam_hardening.sql` implementing **Phase 1 only** (`AUD-01`, `AUD-02`, `AUD-03` — see `REMEDIATION_PLAN_v7_2.md`).
3. Verify:
   - `bash tests/test_pg15_full_erp.sh` (must remain 100% PASS)
   - `bash tests/test_v72_redteam_regression.sh` (`AUD-01`, `AUD-02`, `AUD-03` must flip to `PASS`, `027` re-run idempotent)
4. Update `PROGRESS.json` & `HANDOFF.md`, commit Phase 1, and package the full repository `.zip` (including `.git`).

---

# Orbit Boutique Women ERP — Final Hardened Release Handoff (`v7.1.0-hardened-release`)

- **Project:** `orbit_boutique_women` (Orbit Boutique Women ERP)
- **Branch:** `main`
- **Track:** `v7.1.0-hotfix` (**COMPLETE — 3/3 Phases, 12/12 Tasks**)
- **Current Release Tag:** `v7.1.0-hardened-release`
- **Baseline Tag:** `v7.0.0-hardened-release`
- **Reference Plan:** `REMEDIATION_PLAN_v7_1.md` & `PROGRESS.json`
- **Currency & Timezone:** Libyan Dinar `LYD 3dp` (`0.001` dirham, `NUMERIC(15,3)`) · `Africa/Tripoli` (`UTC+2`)
- **Architecture:** Zero External CDN · Strict CSP (`script-src 'self'`) · Mobile-First RTL (`390×844` & `1280×800`) · Cloudflare Pages + Supabase Free Tier (`Tier S`)

## Completed: Phase 3 — P2 Polish, Deadlock/CSP Hardening & Automated Contract CI (`v7.1.0-hardened-release`)
1. **`V7.1-3.1` (`P2-1`)** — `js/supabase-client.js`:
   - Replaced fixed 45-minute `setInterval` in `subscribeNewOrders` with dynamic expiry-aware `scheduleTokenRefresh()` (`setTimeout` computing `Math.max(60000, expiresAtMs - Date.now() - 5 * 60 * 1000)`), re-scheduling on every refresh and cleaning up via `clearTimeout` on close/reconnect.
   - Unified Unix-seconds (`< 1e12`) `expires_at` normalization in `getSession()`.
   - Verified: `7/7` Node.js dynamic JWT refresh tests PASS.
2. **`V7.1-3.2` (`P2-2`)** — `supabase/migrations/026_v71_accounting_security_hotfix.sql` (Part F & D.1), `_headers`:
   - Revoked `PUBLIC` execute on `public.track_order_public(UUID, TEXT)` (`GRANT EXECUTE` to `anon, authenticated` only).
   - Refactored `public.create_odoo_store_order` into 3 phases: resolve all explicit + dynamic `variant_id`s first, acquire batch row locks in deterministic `pv.id ASC FOR UPDATE` order, then process and decrement stock in `variant_id ASC` order (eliminating mixed-variant deadlocks).
   - Tightened `_headers` CSP `script-src` from `'self' https://*.supabase.co` to `'self'`.
   - Verified: PG 15 `has_function_privilege('public', 'public.track_order_public(uuid,text)', 'EXECUTE') = false`, mixed-variant order + Trial Balance `diff = 0.000` PASS.
3. **`V7.1-3.3`** — `tests/test_pg15_full_erp.sh`, `tests/test_contract_drift.py`, `PROGRESS.json`, `HANDOFF.md`:
   - Extended `tests/test_pg15_full_erp.sh` through `026_v71_accounting_security_hotfix.sql` (`28/28` SQL files + `026` idempotency) and embedded all 7 V7.0/V7.1 adversarial regression tests (`V7.1-ADV-1..7`).
   - Added `tests/test_contract_drift.py` automated CI verifying all `35/35` JS `rpc(...)` signatures/privileges and all `30/30` `select(...)` column projections (`76` anon columns + `137` staff columns) directly against live PostgreSQL 15 `pg_proc` and `information_schema`.
   - Synced `PROGRESS.json` (`sql_migration_order` through `026`) and cleaned up `HANDOFF.md` header drift.

## Final Release Verification Evidence (`v7.1.0-hardened-release`)
- `tests/audit_static_and_syntax.sh`: **5/5 PASS** (`11/11` JS files valid via `node --check`, `0` external CDN, `0` inline scripts/handlers, `0` cost leak, `0` Telegram client traces, `_headers` Strict CSP `script-src 'self'`).
- `tests/test_pg15_full_erp.sh`: **100% PASS** on live PostgreSQL 15.20 (`Africa/Tripoli` · `LYD 3dp`) across all **28/28 SQL files** (`core.sql` → `store.sql` → `001`..`026`) + `026` idempotent re-run + all legacy IFRS/IAS 2/RLS/FX/bundle suites + all **7/7 V7.1 adversarial regression tests**.
- `tests/test_contract_drift.py`: **100% PASS** (`0` drifts across `35/35` RPCs, `30/30` table selects, `76` anon columns, `137` staff columns).

## Production Deployment Checklist (Supabase + Cloudflare Pages)
1. Apply all **28 SQL files** in the exact order listed in `PROGRESS.json` (`sql_migration_order`: `supabase/core.sql` → `supabase/store.sql` → `001`..`026`).
2. Deploy `supabase/functions/telegram-notify/index.ts` to Supabase Edge Functions.
3. Publish static root to Cloudflare Pages with `_headers` (`script-src 'self'`, zero external CDN).

---

## Historical Archive — `v6.0.0-hardened-release`

- **Project:** `orbit_boutique_women` (Orbit Boutique Women ERP)
- **Branch:** `main`
- **Track:** `v6.0.0-redteam-hardening` (**COMPLETE — 4/4 Phases, 11/11 Tasks**)
- **Current Release Tag:** `v6.0.0-hardened-release`
- **Reference Plan:** `REMEDIATION_PLAN_v6.md` & `PROGRESS.json`
- **Currency & Timezone:** Libyan Dinar `LYD 3dp` (`0.001` dirham, `NUMERIC(15,3)`) · `Africa/Tripoli` (`UTC+2`)
- **Architecture:** Zero External CDN · Strict CSP (`default-src 'self'`) · Mobile-First RTL (`390×844` & `1280×800`) · Free-Tier Cloudflare Pages + Supabase Free (`Tier S`)

## Completed Phases (`v6.0.0-redteam-hardening`)
1. **Phase 1 (`v6.0.0-P1-p0-lockdown`):**
   - `V6-1.1`: Migration `020` revoking legacy anon RPCs, locking `PUBLIC` execute, adding `restaurant_staff.email`.
   - `V6-1.2`: Staff RBAC fixed from nonexistent `staff_users` to `restaurant_staff`.
   - `V6-1.3`: Brand logo upload signature & `up.publicUrl` fixed.
   - `V6-1.4`: Shared `OrbitUiGuard` (`withButtonLock` + action-scoped idempotency keys) applied to all financial/order/purchase RPC buttons.
2. **Phase 2 (`v6.0.0-P2-db-pagination`):**
   - `V6-2.1` (`supabase/migrations/021_fk_indexes_and_ratelimit_pruning.sql`): Added 10 missing FK indexes across accounting, purchase, inventory, and loyalty tables, plus composite index `orders(restaurant_id, created_at DESC, id DESC)`, `rpc_rate_limits(window_start)`, and bounded probabilistic pruning inside `enforce_rpc_rate_limit()`.
   - `V6-2.2` (`js/supabase-client.js`, `js/admin-app.js`): Moved cloud order search and status filtering to the server with PostgREST filter sanitization, stable tie-breaker sort (`created_at.desc,id.desc`), server-capped `limit <= 100`, `Prefer: count=estimated`, and 300ms debounced search.
3. **Phase 3 (`v6.0.0-P3-cache-payloads`):**
   - `V6-3.1` (`js/supabase-client.js`, `js/admin-app.js`): Replaced all 8 `select: '*'` queries (`products`, `delivery_zones`, `couriers` [also removing `pin_hash`], `promo_codes`, `operating_expenses`, `suppliers`, `purchase_invoices`, `stock_movements`) with explicit UI-required column projections; bounded `fetchSuppliers` with `limit: 200`; folded `fetchStaffMembers` into `Promise.allSettled` inside `fetchAdminHydrationBundle`; returned structured `errors[]` and surfaced a retryable warning banner + toast in Admin UI.
   - `V6-3.2` (`supabase/migrations/022_storefront_bundle_limits.sql`, `js/supabase-client.js`, `js/admin-app.js`, `tests/test_pg15_full_erp.sh`): Added safe `LIMIT` caps inside `get_storefront_bundle` (`products: 200`, `variants: 1000`, `zones: 100`, `attributes: 50`, `values: 500`, `lines: 1000`, `ptavs: 2000`, `exclusions: 500`) preserving all JSONB keys, net `stock_qty`, and zero `cost_price` leakage; added 90-second Client TTL Cache (`fetchStorefrontBundle`) with `invalidateStorefrontCache()` on Admin product/variant/appearance/zone edits.
4. **Phase 4 (`v6.0.0-hardened-release`):**
   - `V6-4.1` (`index.html`): Preloaded hero LCP image (`assets/images/abaya.webp`) via `<link rel="preload" as="image" ... fetchpriority="high">` and set `src="assets/images/abaya.webp"` + `fetchpriority="high"` on `#vaImg`.
   - `V6-4.2` (`js/supabase-client.js`, `js/admin-app.js`, `js/storefront-app.js`): Added exponential backoff reconnect (`1s..30s`) with fresh JWT refresh (`getSession() || refreshSession()`) in `subscribeNewOrders`; revoked logo preview `ObjectURL` on replacement, cloud upload, and `beforeunload` in `js/admin-app.js`; guarded hero carousel timer with `if (document.hidden) return;` in `js/storefront-app.js`.
   - `V6-4.3` (`js/admin-app.js`, `js/boutique-core.js`, `js/storefront-app.js`, `js/supabase-client.js`): Added 3-card loading skeleton and error/retry banner (`#ordErrorBanner` / `#retryOrdersBtn`) for Admin orders pagination; replaced all empty `catch (_) {}` blocks across the frontend with clean `console.debug` diagnostic logging.

## Final Verification Evidence (`v6.0.0-hardened-release`)
- `tests/audit_static_and_syntax.sh`: **5/5 PASS** (11/11 JS files valid, 0 external CDN, 0 inline scripts/handlers, 0 cost leak, 0 Telegram client traces).
- `tests/test_pg15_full_erp.sh`: **100% PASS** on live PostgreSQL 15 through `022_storefront_bundle_limits.sql` (all IFRS/IAS 2, RBAC, rate-limit, FK indexes, and storefront bundle limit checks passing).
- `tests/test_playwright_v5_e2e.py`: **100% PASS** across all 12 screens at `1280×800` & `390×844` (`0px` overflow, `0` console/page errors).

## Production Deployment Checklist (Supabase + Cloudflare Pages)
1. Apply SQL migrations in the exact order listed in `PROGRESS.json` (`supabase/core.sql` -> `supabase/store.sql` -> `001`..`022`).
2. Deploy static root to Cloudflare Pages (with `_headers` strict CSP intact and zero external CDN dependencies).
3. Verify live storefront hydration, Admin staff login (`restaurant_staff`), and Realtime order notifications.

---

# V7 Adversarial Hardening Track (`v7.0.0-adversarial-hardening`)

- **Current Release Tag:** `v7.0.0-hardened-release` (Merged to `main` — **COMPLETE — 4/4 Phases, 13/13 Tasks**)
- **Reference Plan:** `REMEDIATION_PLAN_v7.md` & `PROGRESS.json`
- **Execution Mode:** Step-by-step (one task per turn, verified on PostgreSQL 15 + Node.js, STOP-Gate after each task, full `.zip` with `.git` delivered at end of each phase).

## Completed: Phase 1 — Security, RLS & Manual POS (`v7.0.0-P1-security-rls-pos`)
1. **`V7-1.1` (`P0-1`, `P0-2`, `P0-9`)** — `supabase/migrations/023_harden_store_order_pricing_ratelimit_and_rls.sql` (Part A):
   - Enforced authoritative `product_variants.price` when `variant_id` is provided; strictly scoped `no_variant_ptav_ids` (`product_id`, `restaurant_id`, `create_variant='no_variant'`, `price_extra >= 0`).
   - Added per-item quantity bounds (`1..100`), mandatory `p_delivery_zone_id` for `anon` when active zones exist, IP-based `enforce_rpc_rate_limit` (`10/min` anon, `60/min` staff), and forced `v_deposit_paid := 0` on order creation for GL 2120 integrity.
   - Verified on PG 15 (25 SQL migrations applied cleanly + 5/5 adversarial SQL tests PASS).
2. **`V7-1.2` (`P0-4`, `P0-5`)** — `supabase/migrations/023_harden_store_order_pricing_ratelimit_and_rls.sql` (Part B):
   - Added `'manager'` role to `order_items`, `order_status_events`, `order_item_addons`, `daily_sales_summary` SELECT RLS.
   - Restricted `purchase_invoices`, `purchase_invoice_lines`, `supplier_payments` SELECT to `owner/manager` only.
   - Replaced `staff_manage_returns` & `staff_manage_shipments` with read-only for `cashier` and write-only for `owner/manager`.
   - Revoked `SELECT (pin_hash)` on `public.couriers` from `authenticated` while retaining safe columns (`courier_login` unaffected).
   - Verified on PG 15 under `SET LOCAL ROLE authenticated` (6/6 RLS & column-security tests PASS).
3. **`V7-1.3` (`P0-7`)** — `js/supabase-client.js`, `js/admin-app.js`:
   - Updated `createOdooStoreOrder(payload, opts)` to support `{ auth: 'staff' | 'anon' }`, normalize `qty ?? quantity`, and keep `p_deposit_paid: 0`.
   - Fixed Manual POS Order in `js/admin-app.js`: wrapped in `_guard().withButtonLock`, added `max="100"` on `#manOrdQty`, fixed payload keys (`qty`, `delivery_address`, `delivery_zone_id`, `{ auth: 'staff' }`), validated `deposit_paid <= total`, and posted deposits via `recordCustomerDepositAccounting` (GL 1110 DR / GL 2120 CR).
   - Verified: 11/11 `js/*.js` `node --check` PASS, 11/11 Node.js unit assertions PASS, PG 15 E2E POS Order + GL 2120 Deposit PASS.

## Completed: Phase 2 — P0 IFRS Accounting Integrity, Courier Sync & Z-Report Audit (`v7.0.0-P2-accounting-integrity`)
1. **`V7-2.1` (`P0-8`, `P0-9`)** — `supabase/migrations/024_accounting_and_inventory_integrity.sql` (Part A):
   - Added `'delivery_failed'` and `'failed_delivery'` to `set_order_status` terminal-state guard (preventing double-restock) and blocked direct `set_order_status` bypasses to failed-delivery states.
   - Hardened `post_order_sale_accounting` to reject `'delivery_failed'`/`'failed_delivery'` orders (`CANNOT_POST_FAILED_DELIVERY_ORDER`) and require a valid `posted` `deposit_journal_entry_id` before debiting GL `2120` (`CUSTOMER_DEPOSITS`), without burning `INV` sequence numbers on rejection.
   - Verified on PG 15 (26/26 SQL migrations applied cleanly + 7/7 adversarial & Trial Balance tests PASS).
2. **`V7-2.2` (`P0-3`)** — `supabase/migrations/024_accounting_and_inventory_integrity.sql` (Part B):
   - Wired `courier_update_status` atomically to `post_order_sale_accounting` on `'delivered'` and `record_failed_delivery_accounting` on `'delivery_failed'` via scoped transaction-local GUC `app.courier_rpc_order_id` while keeping accounting RPCs revoked from `anon`.
   - Verified on PG 15 under `SET LOCAL ROLE anon` (6/6 courier accounting, idempotency, atomicity & Trial Balance tests PASS).
3. **`V7-2.3` (`P0-10`, `P1-7`)** — `supabase/migrations/024_accounting_and_inventory_integrity.sql` (Part C):
   - Guarded `NOT COALESCE(v_ret_var.is_dynamic, false)` and `v_exc_var.is_dynamic` in `post_return_or_exchange_accounting` so dynamic/made-to-order variants never corrupt `stock_qty` or GL `1200`.
   - Fixed `get_daily_executive_summary`: added positive exchange upgrade revenue (`price_diff > 0`), added replacement `EXCHANGE_OUT` COGS, restricted `open_cod_custody` to posted unsettled non-paid COD orders (`sales_journal_entry_id IS NOT NULL AND payment_status <> 'paid'`), and converted `Africa/Tripoli` date filters to sargable `TIMESTAMPTZ` ranges.
   - Verified on PG 15 (5/5 dynamic return, exchange upgrade/COGS, COD custody, Tripoli boundary & Trial Balance tests PASS).
4. **`V7-2.4` (`P0-6`)** — `supabase/migrations/024_accounting_and_inventory_integrity.sql` (Part D), `js/supabase-client.js`, `js/admin-app.js`:
   - Added `SECURITY DEFINER` `public.record_zreport_close` RPC persisting authoritative server-side `Z_REPORT_CLOSE` snapshots into immutable `public.audit_logs` (role-aware for `owner/manager/cashier`, revoked from `anon`).
   - Added `OrbitSupabaseClient.recordZReportClose`, wired `#closeDayBtn` with `withButtonLock` and explicit cloud error handling, and eliminated all remaining empty `catch {}` blocks in `js/admin-app.js`.
   - Verified on PG 15 (4/4 RLS/immutability/RBAC tests PASS), 11/11 `js/*.js` `node --check` PASS, 8/8 Node.js unit assertions PASS.

## Completed: Phase 3 — P1 Concurrency Guards, Rate-Limits, DB Performance & Cache Safety (`v7.0.0-P3-perf-concurrency`)
1. **`V7-3.1` (`P1-3`, `P1-4`, `P2-4`)** — `supabase/migrations/025_ratelimits_indexes_and_theme_guard.sql`:
   - Added IP-based `enforce_rpc_rate_limit` guards (`cf-connecting-ip` -> `x-forwarded-for` -> `x-real-ip`) to `validate_promo_code` (`20/60s`), `get_loyalty_status` (`20/60s`, converted from `STABLE` to `VOLATILE`), and `courier_login` (`15/60s`).
   - Added all 10 remaining unindexed FK indexes (`0` unindexed FKs left in `public`), composite `idx_stock_movements_rest_type_created`, `pg_trgm` extension + 4 GIN trigram indexes on `orders` search columns, and `p_limit` cap (`1..500`, default `200`) on `get_dead_stock_variants`.
   - Added `chk_restaurants_theme_config_no_base64` CHECK constraint rejecting `data:image/` and `;base64,` in `restaurants.theme_config`.
   - Verified on PG 15 (27/27 SQL migrations + idempotency + 8/8 adversarial/perf tests PASS).
2. **`V7-3.2` (`P1-1`, `P1-6`)** — `js/boutique-core.js`, `js/admin-reports.js`, `js/admin-erp-ops.js`, `js/admin-app.js`:
   - Locked all 6 remaining financial buttons (`[data-rev-je]`, `[data-close-fp]`, `#closeYearBtn`, `#postEquityBtn`, `[data-settle-inv]`, `[data-pay-sup]`, plus `#seedLibyanBanksBtn`) with `OrbitUiGuard.withButtonLock`; replaced volatile `Date.now()` key on `#postEquityBtn` with stable `getActionIdempotencyKey` + `clearActionIdempotencyKey` on success.
   - Added `OrbitUiGuard.sanitizeCsvCell` neutralizing CSV formula injection (`=`, `+`, `@`, `	`, `
`, non-numeric `-`) while preserving pure negative financial numbers (`-120.500`), and added UTF-8 BOM (`﻿`) across all CSV exports.
   - Verified: 11/11 `node --check` PASS + 4/4 Node.js unit suites PASS.
3. **`V7-3.3` (`P1-2`, `P1-5`, `P2-4`)** — `js/supabase-client.js`, `js/boutique-core.js`:
   - Added `OrbitSupabaseClient.fetchLiveVariantStock` & `BoutiqueDB.verifyCartStockLive` querying live `stock_qty`/`reserved_qty` directly (bypassing 90s + SWR catalog caches) before `createOdooStoreOrder`, with automatic cache invalidation on shortage or order commit.
   - Added 45-minute periodic JWT `access_token` refresh and Phoenix `access_token` push (plus near-expiry check and timer cleanup) inside `subscribeNewOrders`.
   - Removed the dead `processItemReturnOrExchange` wrapper from `js/supabase-client.js`.
   - Verified: 11/11 `node --check` PASS + 4/4 Node.js unit suites PASS.

## Completed: Phase 4 — P2 Edge Function Hardening, Lazy Admin Hydration & Image CLS (`v7.0.0-hardened-release`)
1. **`V7-4.1` (`P2-1`)** — `supabase/functions/telegram-notify/index.ts`:
   - Added HTML-safe `truncateTelegramHtml` + item-level smart truncation guaranteeing `<= 3900` characters (`MAX_TELEGRAM_MESSAGE_LENGTH`) with balanced HTML tags, intact entities, and intact UTF-16 surrogate pairs.
   - Added `8s` `AbortController` timeout (`TELEGRAM_FETCH_TIMEOUT_MS = 8000`) on both Telegram `sendMessage` and `fetchOrderItemsFallback`, returning HTTP `504` (`TELEGRAM_TIMEOUT`) on timeout.
   - Added structured `try/catch` JSON error logging (`logStructuredError`) with bot-token redaction (`bot[REDACTED]`), eliminating all silent catch blocks.
   - Unified all monetary figures (item line totals, order total, deposit paid, WhatsApp confirm text) to `LYD 3dp` via `formatLyd3dp`.
   - Verified: Strict TypeScript type-check (`0` errors) + `6/6` Node.js unit & integration tests PASS.
2. **`V7-4.2` (`P2-2`)** — `js/supabase-client.js`, `js/admin-app.js`:
   - Split `fetchAdminHydrationBundle` into `ADMIN_CORE_HYDRATION_KEYS` (`6` core queries) + lazy per-tab `fetchAdminHydrationSlice` via `ADMIN_TAB_HYDRATION_KEYS`, cutting Admin boot queries by `50%` (`14 -> 7` on `overview`), adding `cashier` RBAC slice filtering, `60s` tab TTL + in-flight deduplication (`ensureTabHydrated` / `switchAdminTab`), and reducing Realtime order refresh from `14` to `3` targeted queries (`orders`, `dailySummary`, `variants`).
   - Verified: `8/8` Node.js unit tests PASS + backward compatibility (`scope: 'full'`).
3. **`V7-4.3` (`P2-3`)** — `index.html`, `js/orders-returns-engine.js`, `js/storefront-app.js`, `js/admin-app.js`:
   - Added explicit numeric `width`, `height`, `loading="lazy"`, and `decoding="async"` to all 7 flagged `<img>` elements while preserving `fetchpriority="high"` (non-lazy) on LCP hero `#vaImg`.
   - Verified: `11/11` `<img>` elements across HTML/JS audited and PASS.

## Final Release Verification Evidence (`v7.0.0-hardened-release`)
- `tests/audit_static_and_syntax.sh`: **5/5 PASS** (`11/11` JS files valid via `node --check`, `0` External CDN, `0` inline scripts/handlers, `0` cost leak, `0` Telegram client traces, `SHA-256` webhook secret verified).
- **PostgreSQL 15.20 (`Africa/Tripoli`) Full Chain:** **27/27 SQL migrations** (`core.sql` -> `store.sql` -> `001`..`025`) applied cleanly with `0` errors; migrations `023`–`025` re-applied idempotently; `0` unindexed FKs in `public`; `pg_trgm`, `record_zreport_close`, and `chk_restaurants_theme_config_no_base64` verified.
- **Production Deployment Order:** Apply all 27 SQL files in the exact order listed in `PROGRESS.json` (`sql_migration_order`), deploy `supabase/functions/telegram-notify/index.ts`, and publish static root with `_headers` Strict CSP to Cloudflare Pages.
---

# V7.1 Hotfix Track (`v7.1.0-hotfix`) — Phase 1 Handoff (`v7.1.0-P1-p0-blockers`)

- **Current Release Tag:** `v7.1.0-P1-p0-blockers` (Merged to `main`)
- **Active Track:** `v7.1.0-hotfix` — **Phase 1 COMPLETE (4/4 P0 Blockers Fixed)**
- **Next Task:** `V7.1-2.1` (Start Phase 2 on new branch `fix/v71-phase2-accounting-security`)
- **Reference Plan:** `REMEDIATION_PLAN_v7_1.md` & `PROGRESS.json`
- **Execution Protocol:** Single-step with STOP-Gate, zero-regression live verification (PostgreSQL 15 + Node.js + `tests/audit_static_and_syntax.sh`) before every atomic commit, and full `.zip` handoff (with `.git`) at the end of every phase.

## Completed: Phase 1 — P0 Production Blockers (`v7.1.0-P1-p0-blockers`)
1. **`V7.1-1.1` (`P0-1`)** — `js/supabase-client.js`:
   - Removed anon-denied `reserved_qty` from `fetchLiveVariantStock` `select` (`id,stock_qty,is_active,is_dynamic`) and aligned `available_qty: Math.max(0, stockQty)` with Migration `013`'s net `stock_qty` invariant.
   - Verified: `audit_static_and_syntax.sh` 5/5 PASS, Node.js 6/6 PASS, PG 15 `SET LOCAL ROLE anon` SELECT PASS (`cost_price`/`moving_avg_cost`/`reserved_qty` remain denied).
2. **`V7.1-1.2` (`P0-3`)** — `js/boutique-core.js`, `js/storefront-app.js`:
   - Updated `validateCouponAsync` to accept `res.ok === true || res.valid === true`, map `discount_value` accurately to `value` (preventing percent double-calculation in `calcTotals()`), and propagate `res.error` Arabic server messages to `#couponNote` while keeping local non-cloud mode intact.
   - Verified: `audit_static_and_syntax.sh` 5/5 PASS, PG 15 `validate_promo_code` (`SET LOCAL ROLE anon`) + Node.js 7/7 E2E PASS.
3. **`V7.1-1.3` (`P0-4`)** — `js/supabase-client.js`:
   - Fixed `closeFiscalPeriod` parameter name from `p_fiscal_period_id` to `p_period_id` matching `public.close_fiscal_period(UUID, BOOLEAN)` in Migration `005`.
   - Verified: `audit_static_and_syntax.sh` 5/5 PASS, Node.js 2/2 contract PASS, PG 15 3/3 RBAC/close/lock PASS.
4. **`V7.1-1.4` (`P0-2`)** — `supabase/migrations/026_v71_accounting_security_hotfix.sql` (Part A):
   - Added early + post-JE `idempotent_replay` guards in `record_customer_deposit_accounting` and `refund_customer_deposit_accounting`, preventing double-increment of `orders.deposit_paid`, false `DEPOSIT_EXCEEDS_TOTAL` on retry, and GL `2120` (`CUSTOMER_DEPOSITS`) imbalance.
   - Verified: Migration `026` applied twice idempotently on PG 15.20 (28/28 SQL files clean) + 5/5 adversarial replay & Trial Balance tests PASS (`GL 2120 = 0.000`, `TB_diff = 0.000`).

## Next Steps for Resuming Conversation (Phase 2 & Phase 3)
Read `REMEDIATION_PLAN_v7_1.md` and `PROGRESS.json`, then create branch `fix/v71-phase2-accounting-security` from `main` (`v7.1.0-P1-p0-blockers`) and execute one step at a time with STOP-Gates:
- **Phase 2 (`fix/v71-phase2-accounting-security` -> `v7.1.0-P2-accounting-security`):** `V7.1-2.1` (failed delivery accounting), `V7.1-2.2` (`is_dynamic` guard in `post_order_sale_accounting`), `V7.1-2.3` (`_extract_trusted_client_ip`), `V7.1-2.4` (cashier RLS lockdown), `V7.1-2.5` (`withButtonLock` + stable idempotency keys + paginated/split COD settlement).
- **Phase 3 (`fix/v71-phase3-ci-polish` -> `v7.1.0-hardened-release`):** `V7.1-3.1` (dynamic JWT refresh in `subscribeNewOrders`), `V7.1-3.2` (revoke `PUBLIC` on `track_order_public`, deterministic lock order, tighten CSP `script-src`), `V7.1-3.3` (extend `test_pg15_full_erp.sh` through `026`, add `test_contract_drift.py` CI, sync docs).

---

# V7.1 Hotfix Track (`v7.1.0-hotfix`) — Phase 2 Handoff (`v7.1.0-P2-accounting-security`)

- **Current Release Tag:** `v7.1.0-P2-accounting-security` (Merged to `main`)
- **Active Track:** `v7.1.0-hotfix` — **Phase 2 COMPLETE (5/5 P1 Accounting, Security & Concurrency Fixes)**
- **Next Task:** `V7.1-3.1` (Start Phase 3 on new branch `fix/v71-phase3-ci-polish`)
- **Reference Plan:** `REMEDIATION_PLAN_v7_1.md` & `PROGRESS.json`
- **Execution Protocol:** Single-step with STOP-Gate, zero-regression live verification (PostgreSQL 15 + Node.js + `tests/audit_static_and_syntax.sh`) before every atomic commit, and full `.zip` handoff (with `.git`) at the end of every phase.

## Completed: Phase 2 — P1 Accounting Integrity, Security & Concurrency (`v7.1.0-P2-accounting-security`)
1. **`V7.1-2.1` (`P1-2`)** — `supabase/migrations/026_v71_accounting_security_hotfix.sql` (Part B):
   - Hardened `public.record_failed_delivery_accounting`: moved `'store'` and `'customer_deposit'` delivery fee handling outside `sales_journal_entry_id IS NOT NULL`, resolved the actual collection account (`CASH`/`BANK`/`AR_CUSTOMERS`/`COD_RECEIVABLE`) from original `journal_lines`, restored cleared `GL 2120` deposits on posted reversals, and implemented `customer_deposit` (plus UI alias `'customer'`) forfeiting `LEAST(deposit_paid, delivery_fee)` to `DELIVERY_REVENUE` while absorbing any remainder in `OPEX_DELIVERY/CASH`.
   - Verified: 28/28 SQL migrations + `026` idempotency + 6/6 PG 15 tests (`TB_diff = 0.000`, `all_reconciled = true`) + 2/2 Node.js + 5/5 static audit.
2. **`V7.1-2.2` (`P1-3`)** — `supabase/migrations/026_v71_accounting_security_hotfix.sql` (Part C):
   - Guarded `NOT v_oi.is_dynamic` in `public.post_order_sale_accounting` so dynamic/made-to-order variants skip COGS, `unit_cost_snapshot`, and `stock_movements` cost-stamping.
   - Verified: 28/28 SQL migrations + `026` idempotency + 3/3 PG 15 tests (`dynamic_cogs = 0.000`, `mixed_cogs = 100.000`, `TB_diff = 0.000`, `all_reconciled = true`) + 4/4 Node.js + 5/5 static audit.
3. **`V7.1-2.3` (`P1-1`)** — `supabase/migrations/026_v71_accounting_security_hotfix.sql` (Part D):
   - Added `SECURITY DEFINER` `public._extract_trusted_client_ip()` (revoked from `PUBLIC, anon, authenticated`; ignores spoofable `cf-connecting-ip`; extracts `x-real-ip` or rightmost `x-forwarded-for`) and wired `create_odoo_store_order`, `validate_promo_code`, `get_loyalty_status` (`VOLATILE`), and `courier_login`.
   - Verified: 28/28 SQL migrations + `026` idempotency + 6/6 PG 15 tests under `SET LOCAL ROLE anon` + 4/4 Node.js + 5/5 static audit.
4. **`V7.1-2.4` (`P1-5`)** — `supabase/migrations/026_v71_accounting_security_hotfix.sql` (Part E):
   - Replaced `FOR ALL` policies (`staff_manage_assignments`, `staff_manage_daily_counters`, `shifts_staff_all`) with least-privilege per-command policies; added `opened_by UUID DEFAULT auth.uid()` on `cashier_shifts` scoping cashier INSERT/UPDATE strictly to own open shift and blocking DELETE.
   - Verified: 28/28 SQL migrations + `026` idempotency + 10/10 PG 15 RLS tests under `SET LOCAL ROLE authenticated` (`cashier` + `manager`) + 4/4 Node.js + 5/5 static audit.
5. **`V7.1-2.5` (`P1-4`)** — `js/supabase-client.js`, `js/admin-app.js`:
   - Added `OrbitSupabaseClient.fetchCourierUnsettledOrders(restaurantId, courierId)` fetching all unsettled delivered posted COD orders (`limit: 500`, `order: 'created_at.asc,id.asc'`) independent of paginated UI state.
   - Wrapped `[data-inc-st]`, `[data-dec-st]`, `[data-arc-var]`, and `[data-settle-c]` in `OrbitUiGuard.withButtonLock`; replaced volatile `Date.now()` keys with stable `getActionIdempotencyKey` + `clearActionIdempotencyKey` on success; implemented explicit whole-order Cash/Bank split settlement without silent coercion to `'cash'`.
   - Verified: `audit_static_and_syntax.sh` 5/5 PASS + Node.js 10/10 PASS + PG 15 28/28 migrations + `026` idempotency + Split Cash/Bank COD E2E PASS (`COD = 0.000`, `CASH = 250.000`, `BANK = 200.000`, `TB_DIFF = 0.000`, `REPLAY = true`).

## Next Steps for Resuming Conversation (Phase 3 — Final Hotfix Polish & CI)
Read `REMEDIATION_PLAN_v7_1.md` and `PROGRESS.json`, verify `git log` and tag `v7.1.0-P2-accounting-security`, then create branch `fix/v71-phase3-ci-polish` from `main` and execute one step at a time with STOP-Gates:
- **`V7.1-3.1`:** Dynamic expiry-aware JWT refresh timer in `subscribeNewOrders`.
- **`V7.1-3.2`:** Revoke `PUBLIC` execute on `track_order_public`, deterministic mixed-variant lock order, tighten CSP `script-src`.
- **`V7.1-3.3`:** Extend `tests/test_pg15_full_erp.sh` through `026`, add `tests/test_contract_drift.py` CI, sync docs, merge to `main`, and tag `v7.1.0-hardened-release`.
