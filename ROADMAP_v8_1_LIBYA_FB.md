# Orbit Boutique Women — Growth & Facebook-First Libya Roadmap (`v8.1.0` – `v8.2.0`)

- **Baseline Tag (Immutable Accounting Core):** `v8.0.0-accounting-erp-release`
- **Active Growth Track Branch:** `feat/v8.1.0-libya-fb-growth`
- **Initial Planning Tag:** `v8.1.0-P0-roadmap`
- **Target Market:** Libya E-Commerce Women's Fashion (~90% Facebook Ads, Reels, Messenger & In-App Browser traffic; Cash on Delivery + Local Wallets/Deposits)
- **Functional Currency & Timezone:** `LYD` (`NUMERIC(15,3)` — 3 decimal places, `0.000` reconciliation tolerance) · `Africa/Tripoli` (`UTC+2`)
- **Execution Mode:** Strict STOP-Gated, Single-Phase-Per-Conversation, Append-Only Migrations (`045`–`048`)

---

## 1. Non-Negotiable Engineering & Security Guardrails

1. **Zero Touch on `v8.0.0` Migrations (`001`–`044`):**
   - Never modify `supabase/core.sql`, `supabase/store.sql`, or `supabase/migrations/001`–`044`.
   - All new schema, indexes, RLS policies, and RPCs MUST live in append-only, 100% idempotent migrations (`045`–`048`).
2. **Zero Accounting Drift (`0.000` across all 12 axes):**
   - Growth, marketing, COD risk, waitlist, and RFM tables MUST NEVER write directly to `journal_entries`, `stock_movements`, or `treasuries`.
   - Any financial action (such as converting a high-risk COD order into a customer deposit `2120` or confirming a sale) MUST invoke the existing `v8.0.0` accounting RPCs.
3. **Strict CSP & Zero External CDNs (`_headers`):**
   - Preserve `script-src 'self'`, `0` inline `<script>` tags, `0` inline event handlers (`onclick`/`onchange`), and `0` external JS CDNs.
   - **Meta Conversions API (CAPI) runs server-side** via a Supabase Edge Function (`https://*.supabase.co`, already allowed in `connect-src`) using first-party `fbclid` / `_fbc` capture in JS—avoiding external `fbevents.js` script injection and bypassing iOS/ad-blocker/FB-WebView drops.
4. **Zero Cost-Price Exposure (`AUD` Hard Rule):**
   - `cost_price` and `moving_avg_cost` MUST NEVER appear in `meta-catalog-feed`, `llms.txt`, `schema.org` JSON-LD, public order tracking RPCs, or any `anon`-accessible table/view.
5. **Supabase Free-Tier Protection (500 MB DB / 500K Edge Calls):**
   - Never insert one row per product view or ad click. Use **daily aggregated `UPSERT` counters** (`ON CONFLICT (restaurant_id, ..., stat_date) DO UPDATE`) paired with `sessionStorage` deduplication.
6. **RBAC & Libyan Store Terminology:**
   - Cashier (`CASHIER_ALLOWED_TABS`) only sees operational views (Orders, Returns, Shipping, Open Tasks); Campaign ROI, CAPI tokens, RFM exports, and Catalog Feed admin settings are strictly `owner`/`manager` only.
   - All Arabic UI copy MUST use Libyan boutique terminology (never `مطعم`). Normalize Libyan phones (`091`/`092`/`094`/`093` ↔ `+2189...`).

---

## 2. Phase Roadmap (`v8.1-P1` – `v8.2-P2`)

| Phase | Working Branch | STOP-Gate Tag | Migration | Primary Deliverables |
| :--- | :--- | :--- | :--- | :--- |
| **P0 (Done)** | `feat/v8.1.0-libya-fb-growth` | `v8.1.0-P0-roadmap` | — | `ROADMAP_v8_1_LIBYA_FB.md` & clean git baseline |
| **`v8.1-P1`** | `feat/v8.1-p1-ops-cod-risk` | `v8.1.0-P1-ops-cod-risk` | `045_v81_p1_ops_cod_risk_and_tracking.sql` | Open Tasks Inbox, Messenger/WhatsApp Paste Parser, COD Risk Score (`0–100`) + Deposit (`2120`) Guard, Public Order Tracking + FB In-App Checkout (`fbclid`/`_fbc`) |
| **`v8.1-P2`** | `feat/v8.1-p2-waitlist-carts` | `v8.1.0-P2-waitlist-carts` | `046_v81_p2_waitlist_and_abandoned_carts.sql` | Variant Back-in-Stock Waitlist (triggered on `post_purchase_invoice`), Abandoned Cart Capture & 1h/24h WhatsApp Recovery Tracker |
| **`v8.2-P1`** | `feat/v8.2-p1-meta-capi-catalog` | `v8.2.0-P1-meta-capi-catalog` | `047_v82_p1_meta_capi_catalog_and_campaigns.sql` | Meta CAPI Edge Function (Confirmed-COD `Purchase` only + Offline CSV), Meta Product Catalog Feed (CSV/XML, zero cost leak), Campaign Links + Auto-Coupon + Budgets + Buy-X-Get-Y + Real Net Profit (`COGS 5100` & `RTO %`) + 30d Product Funnel |
| **`v8.2-P2`** | `feat/v8.2-p2-rfm-seo-geo` | `v8.2.0-release` | `048_v82_p2_rfm_basket_and_seo_geo.sql` | PostgreSQL RFM (`1–5`) Customer Segments + Market Basket (`Bundles`) + Hashed Meta Custom Audience CSV Export + `schema.org` JSON-LD + `/llms.txt` + Store Policies |

---

## 3. Detailed Phase Specifications

### Phase 1 (`v8.1-P1`): Daily Ops Command, Messenger Order Intake & COD Risk Guard
- **Migration:** `supabase/migrations/045_v81_p1_ops_cod_risk_and_tracking.sql`
- **Database & RPCs:**
  - Extend `orders` (idempotently) with attribution & risk metadata: `fbclid TEXT`, `fbc TEXT`, `fbp TEXT`, `utm_source TEXT`, `utm_medium TEXT`, `utm_campaign TEXT`, `cod_risk_score SMALLINT DEFAULT 0`, `cod_risk_reasons JSONB DEFAULT '[]'::jsonb`.
  - `get_open_tasks_inbox(p_restaurant_id UUID)`: Returns live counts & top actionable items (new unconfirmed orders, delivered orders pending accounting settlement, low-stock variants `<= threshold`, open cashier shifts, overdue AR).
  - `compute_cod_risk_score(p_restaurant_id UUID, p_phone TEXT, p_total NUMERIC, p_zone_id UUID)`: Deterministic `0–100` score checking Libyan phone validity (`091/092/094/093`), historical delivered vs. `delivery_failed`/cancelled ratio by phone, duplicate orders within 24h, and order total vs. store average.
  - `lookup_customer_by_phone(p_restaurant_id UUID, p_phone TEXT)`: Auto-fills name, last zone, landmark, AR balance (`1140`), wallet (`2125`), and delivery history for fast manual/Messenger order creation.
  - Hardened `track_order_public(p_order_number TEXT, p_phone_last4 TEXT)` (rate-limited, zero PII/cost leak) returning 5-step status timeline.
- **Frontend (`index.html`, `js/storefront.js`, `admin.html`, `js/admin-app.js`, `js/supabase-client.js`):**
  - Storefront: Single-screen FB In-App Browser friendly COD checkout + automatic URL `fbclid`/`utm_*` & `_fbc` capture + public order tracking modal/section.
  - Admin: **صندوق المهام المفتوحة** widget on Home/Orders, **«لصق رسالة ماسنجر/واتساب»** quick-parser extracting Libyan phone & city + phone auto-fill, COD Risk badge (`منخفض`/`متوسط`/`مرتفع`) with 1-click **طلب عربون (`2120`)** action.
- **Verification Gate:** `tests/test_v81_p1_ops_cod_risk.sh` + full regression suite (`0` contract drifts).

### Phase 2 (`v8.1-P2`): Variant Waitlist & Abandoned Cart Recovery
- **Migration:** `supabase/migrations/046_v81_p2_waitlist_and_abandoned_carts.sql`
- **Database & RPCs:**
  - `variant_waitlist` table (`id`, `restaurant_id`, `variant_id`, `customer_phone`, `customer_name`, `status` `waiting|notified|converted`, `created_at`, `notified_at`) with `anon` rate-limited `join_variant_waitlist(...)` RPC and staff `list_restocked_waitlist_matches(...)` RPC matching variants with `stock_qty > 0` and waiting customers.
  - `abandoned_carts` table (`id`, `restaurant_id`, `session_token`, `customer_phone`, `customer_name`, `items JSONB`, `subtotal NUMERIC(15,3)`, `campaign_code TEXT`, `status` `open|reminded_1h|reminded_24h|recovered|expired`, `recovered_order_id UUID`) with `upsert_abandoned_cart(...)` and `mark_abandoned_cart_status(...)`.
- **Frontend:**
  - Storefront: Replace dead-end disabled button on `stock_qty = 0` variant with **«أعلميني عند التوفر»** quick phone capture; save cart snapshot automatically once phone is entered in checkout.
  - Admin: Restock alert banner after purchase posting showing waiting customers + 1-click WhatsApp message link; Abandoned Carts recovery tab showing 1h / 24h queues & recovered `LYD` total.
- **Verification Gate:** `tests/test_v81_p2_waitlist_carts.sh` + full regression suite (`0` contract drifts).

### Phase 3 (`v8.2-P1`): Meta CAPI (Confirmed-COD Only), Meta Product Catalog & Real-Profit Attribution
- **Migration:** `supabase/migrations/047_v82_p1_meta_capi_catalog_and_campaigns.sql`
- **Edge Functions:**
  - `supabase/functions/meta-capi-dispatch/index.ts`: Sends `Purchase` to Meta Graph API *only* when an order reaches `confirmed` or `delivered` (using `event_id` deduplication, SHA-256 hashed `+218...` phone, `fbclid`/`_fbc`, `LYD` value). Access token stored in Edge Function secret / encrypted `restaurant_marketing_secrets` (never readable by `anon` or `cashier`).
  - `supabase/functions/meta-catalog-feed/index.ts`: Public read-only CSV/XML feed compatible with Meta Commerce Manager (`id`, `item_group_id`, `title`, `description`, `availability`, `price` in `LYD`, `image_link`, `link`, `size`, `color`) — **strictly excluding `cost_price`**.
- **Database & RPCs:**
  - `marketing_campaigns` (short code, `utm_campaign`, `auto_coupon_id`, `budget_limit_lyd`, `budget_used_lyd`, `ad_spend_lyd`, `ad_spend_usd`) + `campaign_daily_stats` (`UPSERT` clicks) + `product_funnel_daily` (`UPSERT` `views`, `add_to_cart`, `begin_checkout`, `orders_confirmed`, `revenue_lyd`).
  - Support `buy_x_get_y` coupon/offer rule + `get_campaign_profitability_report(...)` joining orders with `stock_movements` (`COGS 5100`), `delivery_fee_mode`, and `delivery_failed` (`RTO %`).
  - `export_meta_offline_conversions_csv(...)` for zero-API manual upload to Meta Ads Manager.
- **Verification Gate:** `tests/test_v82_p1_meta_capi_catalog.sh` + full regression suite (`0` contract drifts, `0` CSP violations, `0` cost leaks).

### Phase 4 (`v8.2-P2`): RFM Customer Intelligence, Market Basket & SEO/GEO Readiness
- **Migration:** `supabase/migrations/048_v82_p2_rfm_basket_and_seo_geo.sql`
- **Database & RPCs:**
  - `get_customer_rfm_segments(p_restaurant_id UUID)`: SQL window-function `NTILE(5)` scoring (`Recency`, `Frequency`, `Monetary` in `LYD` over delivered orders) classifying Champions, Loyal, New, At-Risk, and Dormant, joined with `1140` AR balance and `2125` wallet balance + SHA-256 hashed phone export for Meta Custom/Lookalike Audiences.
  - `get_market_basket_pairs(p_restaurant_id UUID)`: Self-join on `order_items` identifying top co-purchased dresses/accessories for bundle creation.
  - `store_policies` & SEO/GEO metadata (`schema.org` Product/Offer JSON-LD generator in `storefront.js` + `/llms.txt` static/edge generator + Libya delivery/return/privacy policy templates).
- **Verification Gate:** `tests/test_v82_p2_rfm_seo_geo.sh` + full regression suite + final `v8.2.0-release` tag & ZIP.

---

## 4. Mandatory Verification Gate (Every Phase)

Before creating any phase STOP-Gate tag, ALL of the following MUST pass 100%:
1. `bash tests/audit_static_and_syntax.sh` (`5/5 PASS`, `0` external CDNs, `0` inline scripts/handlers, `0` cost leaks)
2. `python3 tests/test_contract_drift.py` (`0 contract drifts` on PostgreSQL 15)
3. `bash tests/test_pg15_full_erp.sh` (all SQL files `core.sql` -> `store.sql` -> `001`..latest + idempotency re-runs)
4. `bash tests/test_v80_p5_reconciliation_000.sh` (`12/12` exact `0.000` reconciliation untouched)
5. `bash tests/test_v80_p6_ui_and_contract.sh` & `tests/test_v78_p4_ui_and_csp.sh`
6. The new phase test script (`tests/test_v81_p1_*.sh`, etc.)
7. Update `PROGRESS.json` and `HANDOFF.md`, merge `--no-ff` into `feat/v8.1.0-libya-fb-growth`, tag the phase, and package the full repository ZIP (including `.git`).

---

## 5. Resume Prompt for Next Conversation (Copy & Paste)

> أنت كبير مهندسي أنظمة ERP والتجارة الإلكترونية (Vanilla JS / Strict CSP / PostgreSQL 15 / Supabase Free-Tier).
> فك ضغط ملف الـ ZIP المرفق (`orbit_women_v8.1.0_P0_roadmap.zip`)، تحقق أن الفرع النشط هو `feat/v8.1.0-libya-fb-growth` عند الوسم `v8.1.0-P0-roadmap`.
> اقرأ `ROADMAP_v8_1_LIBYA_FB.md` و`PROGRESS.json` و`HANDOFF.md` حرفياً قبل أي تعديل.
> نفّذ **المرحلة الأولى فقط (`v8.1-P1`: ترحيل `045` + الواجهة والربط + اختبار `tests/test_v81_p1_ops_cod_risk.sh`)** على فرع `feat/v8.1-p1-ops-cod-risk`، مع الحفاظ التام على `001`–`044` دون تعديل، و`0` انحرافات عقود، و`0.000` مطابقة محاسبية، ثم شغّل كامل حزمة الاختبارات، حدّث `PROGRESS.json` و`HANDOFF.md`، اعمل merge `--no-ff`، وضع الوسم `v8.1.0-P1-ops-cod-risk` واحزم المشروع كاملاً مع `.git` في ملف ZIP.
