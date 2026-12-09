# REMEDIATION & TRANSFORMATION PLAN — Orbit Boutique Women ERP (`v5.0.0-premium`)

> **RESUME PROTOCOL (FOR ANY NEW CONVERSATION / AGENT):**
> 1. Read `PROGRESS.json` and check `next_task` (e.g., `"P1.1"`).
> 2. Read `git log -n 5` and `git status` to verify clean working tree on `main`.
> 3. Locate the exact section for `next_task` in this file (`REMEDIATION_PLAN_v5.md`).
> 4. Execute **STRICTLY ONE STEP ONLY** (`next_task`). Do NOT touch files belonging to future steps.
> 5. Run the step's exact **STOP-Gate Verification** commands and confirm 100% PASS.
> 6. Update `PROGRESS.json` (mark step `completed`, advance `next_task`) and `HANDOFF.md`.
> 7. Create a clean Git commit (`feat(Px.y): ...` or `fix(Px.y): ...`) and tag at phase completion (`v5.0.0-P1-...`, etc.).
> 8. **Phase-End Full Archive:** At the final step of every Phase (`P1.4`, `P2.4`, `P3.4`, `P4.4`), package and deliver the complete project `.zip` (including `.git` and tracking files) to the user.
> 9. **STOP** and report test evidence to the user; wait for explicit approval before starting the next step.

---

## Architecture Guardrails (Non-Negotiable Across All 16 Steps)
- **Zero External CDN:** Maintain strict `_headers` CSP (`default-src 'self'`). All fonts, icons, QR SVG generators, and charts must be 100% local/inline.
- **Free-Tier Budget:** Cloudflare Pages Free + Supabase Free (`500MB DB`, `5GB Egress`, `50K MAU`). Never store Base64 images in PostgreSQL; use WebP `< 120KB` in Supabase Storage with `immutable` cache headers.
- **Currency Standard:** Libyan Dinar (`LYD`) at **3 decimal places (`0.001` dirham)** across all SQL (`NUMERIC(15,3)` / `ROUND(..., 3)`) and JS (`toFixed(3)`).
- **Timezone Standard:** `Africa/Tripoli` (`UTC+2`) for all daily boundaries, Z-Reports, and posting dates.
- **Mobile-First RTL:** All interactive targets `>= 44×44px` on `390×844`, `0px` horizontal overflow, clean Libyan-friendly Arabic copy.

---

## PHASE 1: Security & IFRS Accounting Lockdown (`v4.1 Hotfix`)
**Phase Target Tag:** `v5.0.0-P1-security-accounting`

### Step `P1.1` — Fix `reserved_qty` Double-Deduction & Permanent Leak
- **Root Cause:** `010_accounting_deposits_cod_fiscal.sql:500-504` decrements `stock_qty` on order creation, then `010:721-733` increments `reserved_qty` on deposit, and `012:153` exposes `stock_qty - reserved_qty` (double deduction). Moreover, `reserved_qty` is never released on sale posting or delivery.
- **Target Files:**
  - Create `supabase/migrations/013_fix_reserved_qty_and_lyd3dp.sql` (Part 1: `reserved_qty` lifecycle)
  - Update `PROGRESS.json` (`sql_migration_order`)
- **Specification:**
  - Clarify invariant: `stock_qty` is physical stock on hand; when `create_odoo_store_order` already decrements `stock_qty`, deposit orders must NOT double-subtract `reserved_qty` from `get_storefront_bundle`, OR `reserved_qty` tracks purely informational deposit-held units (`stock_qty` is already net available) AND `post_sale_order_accounting` / `set_order_status('delivered')` releases `reserved_qty = GREATEST(0, reserved_qty - item.qty)` so delivered orders never leak `reserved_qty`.
  - Update `get_storefront_bundle` (`012:153`) so `stock_qty` returned to storefront accurately reflects available stock without double-deduction.
  - Ensure `record_stocktake_adjustment` (`007`) checks and preserves `reserved_qty` integrity.
- **STOP-Gate (`P1.1`):**
  - Run `bash --norc tests/audit_static_and_syntax.sh`
  - Run SQL test (or `tests/test_pg15_full_erp.sh` extended) verifying: initial `stock_qty=5` → order qty `1` → `stock_qty=4` → deposit `50.000` → storefront available stays `4` (not `3`) → sale posted/delivered → `reserved_qty=0`.
- **Commit:** `fix(P1.1): eliminate reserved_qty double-deduction and release reservation on sale posting`

### Step `P1.2` — Unify LYD 3-Decimal Precision (`0.001`) Across `006`, `007`, `008`
- **Root Cause:** `007_sales_returns_posting.sql:301-386, 1023, 1191`, `006_purchases_opening_ias2.sql:299-1086`, and `008_financial_reports.sql:275-278` still use `ROUND(..., 2)` / `NUMERIC(14,2)`, causing `UNBALANCED_JOURNAL_ENTRY` crashes and `2120` drift on 3-decimal LYD amounts.
- **Target Files:**
  - Create `supabase/migrations/014_unify_lyd_3dp_accounting.sql`
  - Update `PROGRESS.json` (`sql_migration_order`)
- **Specification:**
  - Replace `post_sale_order_accounting` (`007`), `post_expense_accounting` (`007`), `record_stocktake_adjustment` (`007`), `post_opening_balances` / `post_purchase_invoice` / `post_purchase_return` / `post_supplier_payment` (`006`), and `get_income_statement` (`008`) with `NUMERIC(15,3)` and `ROUND(..., 3)` throughout.
  - Ensure `post_sale_order_accounting` balances `debit == credit` at 3dp exact tolerance (`0.000`).
- **STOP-Gate (`P1.2`):**
  - Test posting an order with `subtotal=100.000`, `discount=12.345`, `deposit=20.125`, `delivery=15.000` → succeeds with `0.000` imbalance and `2120` balance `= 0.000`.
  - Test `get_income_statement` returns exact 3dp values matching Trial Balance.
- **Commit:** `fix(P1.2): unify 3-decimal LYD precision across sales, purchases, stocktake and P&L RPCs`

### Step `P1.3` — Fix Coupon Size-Exchange Overcharge, `0.001` Return Rounding Cap & Settled-COD Guard
- **Root Cause:** `010_accounting_deposits_cod_fiscal.sql:1006-1010, 1083, 1119` overcharges customers on equal-price size exchanges when a coupon was used, drifts by `+0.001` LYD when returning 3 discounted items individually, and (`010:985-990, 1201`) allows `cod` returns on already-settled orders (`cod_settled = true`).
- **Target Files:**
  - Create `supabase/migrations/015_fix_returns_exchange_and_cod_guard.sql`
  - Update `PROGRESS.json` (`sql_migration_order`)
- **Specification:**
  - **Last-item residual cap:** Track already-reversed proportional discount on the order (`SUM((item->>'proportional_discount')::numeric)` from `public.returns`); when returning the final remaining quantity of an order, set `v_prop_disc = GREATEST(0, ROUND(v_ord.discount_amount - v_already_reversed_disc, 3))` so total refunded across partial returns equals exact net paid (`290.000`, zero `+0.001` drift).
  - **Exchange coupon fairness:** In `exchange` mode, apply the original order's effective discount rate (`v_ord.discount_amount / v_ord.subtotal_amount`) to `v_exc_price` when exchanging within the same price tier (or compare gross-to-gross when same price) so swapping Size 54 → Size 56 of an identical-price item yields `v_price_diff = 0.000`.
  - **Settled-COD Guard:** Raise `COD_ALREADY_SETTLED` if `p_refund_method = 'cod'` and `v_ord.cod_settled = true`, requiring `cash`, `bank`, or `ar`.
- **STOP-Gate (`P1.3`):**
  - SQL test proving: (1) 3 partial returns of 100 LYD items with 10 LYD coupon refund `290.000` exact, (2) size exchange of 300 LYD item with 10% coupon produces `price_diff = 0.000`, (3) `cod` return on settled order raises `COD_ALREADY_SETTLED`.
- **Commit:** `fix(P1.3): fix coupon exchange overcharge, 0.001 return rounding cap and settled COD guard`

### Step `P1.4` — Lock Down Cashier RLS, Hide Cost Columns & Fix `track_order_public` Rate Limit
- **Root Cause:** `core.sql:959-971, 986-988` and `store.sql:48-50` grant `cashier` direct `FOR ALL` on `orders`, `promo_codes`, `delivery_zones`, `couriers`, `courier_settlements`; `009:145-172` exposes `cost_price` / `moving_avg_cost` to `cashier`; `012:196-200` keys rate limit on `md5(v_code)`.
- **Target Files:**
  - Create `supabase/migrations/016_rls_cashier_lockdown_and_ratelimit.sql`
  - Update `PROGRESS.json` (`sql_migration_order`)
- **Specification:**
  - Restrict `promo_codes`, `delivery_zones`, `couriers`, `courier_settlements` write policies (`INSERT/UPDATE/DELETE`) to `ARRAY['owner','manager']`; keep `SELECT` for `cashier`.
  - Restrict `orders` direct `UPDATE/DELETE` to `ARRAY['owner','manager']` (`cashier` reads via `SELECT` and mutates strictly via `SECURITY DEFINER` RPCs: `set_order_status`, `assign_courier`, `create_odoo_store_order`, etc.).
  - Revoke `SELECT (cost_price, moving_avg_cost)` on `product_variants` and `SELECT (cost_price)` on `products` from `authenticated` (or gate via owner/manager RPC/view) so `cashier` cannot query wholesale costs via PostgREST.
  - Fix `track_order_public` rate-limit key to bucket per restaurant + client header (`request.headers->>'cf-connecting-ip'` / `x-forwarded-for`, falling back to global per-restaurant bucket `'track_order:' || p_restaurant_id::text`) with `30 req / 60s` so brute-forcing distinct codes is blocked.
- **STOP-Gate (`P1.4`):**
  - SQL test confirming cashier `UPDATE`/`DELETE` on `orders` & `promo_codes` fails with RLS violation, and 31 distinct `track_order_public` guesses within 60s get rate-limited.
  - Tag release: `v5.0.0-P1-security-accounting`.
- **Commit:** `fix(P1.4): lock down cashier RLS, protect cost columns and harden track_order_public rate limit`

---

## PHASE 2: Visual, Mobile & Operational Bug Fixes (`v4.2 Polish`)
**Phase Target Tag:** `v5.0.0-P2-visual-ops-polish`

### Step `P2.1` — Fix `.mono` Broken Tables, Add `@media print` & Unify 3dp in Inventory Card
- **Target Files:** `assets/admin-styles.css`, `js/admin-erp-ops.js`
- **Specification:**
  - Change `.mono` (`assets/admin-styles.css:64-69`) to remove `display: inline-block` (keep `td.mono { display: table-cell; }` intact, apply `unicode-bidi: isolate;` or `direction: ltr; text-align: right;` cleanly without breaking table layout).
  - Add clean `@media print` rules in `assets/admin-styles.css` so printing `#receiptModal` (80mm) or `#repContent` (financial reports) hides `.sidebar`, `.topbar`, `.mob-bar`, `.toast`, buttons/filters, and renders crisp black-on-white typography.
  - Fix `js/admin-erp-ops.js:460-461` from `fmt(..., 2)` to `fmt(..., 3)`.
- **STOP-Gate (`P2.1`):** Playwright screenshots on `1280×800` (`catalog`, `inventory`, `reports`) + `emulateMedia('print')` visually verified with `view_file`.
- **Commit:** `fix(P2.1): fix .mono table layout break, add @media print rules and enforce 3dp in stock card`

### Step `P2.2` — Mobile `390×844` Polish, Courier Handover Filter Fix & Copy Cleanup
- **Target Files:** `index.html`, `assets/admin-styles.css`, `js/admin-app.js`
- **Specification:**
  - Move `.net-banner` (`index.html:263`) to top non-blocking bar (`top: 0; bottom: auto; border-radius: 0;`) with dismiss button; only display when actually offline or cloud fails.
  - Ensure all storefront interactive targets (`searchInput`, header logo button, icon buttons) have `min-height: 44px; min-width: 44px` on `390×844`.
  - Compact Admin `.topbar` on mobile (`max-width: 768px`) so `.topbar-actions` sits cleanly in a single horizontal row without wasting 130px vertically.
  - Fix courier add form in `renderShipping()` (`js/admin-app.js`) so `اسم المندوب` takes full width on mobile (`grid-2` / stacked).
  - Fix courier handover filter (`js/admin-app.js:1733`) from `(o.courier_id === c.id || !o.courier_id)` to strictly `o.courier_id === c.id`.
  - Replace raw developer/legacy copy: `مرتبط مباشرة بملف index.html` (`admin-app.js:1122`) → `تُطبّق التعديلات مباشرة على واجهة المتجر` and `Restaurant UUID أو Slug` (`admin-app.js:1174`) → `معرّف البوتيك (Store UUID أو Slug)`.
- **STOP-Gate (`P2.2`):** Playwright visual & DOM verification on `390×844` (`storefront`, `overview`, `shipping`, `appearance`, `system`) confirming 0 hero obstruction, 0 small touch targets `< 40px`, readable courier input, and clean Arabic copy.
- **Commit:** `fix(P2.2): fix mobile 390x844 layout, net-banner obstruction, courier handover filter and copy`

### Step `P2.3` — True Cloud Pagination + Server-Side `Africa/Tripoli` Daily Z-Report RPC
- **Target Files:** `supabase/migrations/017_daily_zreport_and_pagination_rpc.sql`, `js/supabase-client.js`, `js/admin-app.js`, `PROGRESS.json`
- **Specification:**
  - Create `get_daily_executive_summary(p_restaurant_id UUID, p_date DATE DEFAULT NULL)` RPC using `(now() AT TIME ZONE 'Africa/Tripoli')::DATE` returning today's exact orders count, today's net sales, today's expenses, today's COGS, today's net profit, open courier COD custody, and yesterday comparison deltas.
  - Wire `Orders` pager (`js/admin-app.js:1292-1294`) to fetch real server pages (`fetchAdminOrders` with `limit`/`offset` + `Prefer: count=exact`) so orders beyond #50 are reachable in cloud mode.
  - Use `Africa/Tripoli` date helper in `js/admin-app.js` instead of `new Date().toISOString().slice(0,10)`.
- **STOP-Gate (`P2.3`):** SQL + Playwright tests confirming Z-Report displays strictly today's Tripoli-time metrics and Orders pagination fetches page 2+ cleanly.
- **Commit:** `feat(P2.3): add server-side Tripoli Z-Report RPC and real cloud pagination for orders`

### Step `P2.4` — Storefront Coupon 3dp Sync, Returns Order/Customer Labels & Blob Memory Cleanup
- **Target Files:** `js/storefront-app.js`, `js/admin-app.js`
- **Specification:**
  - Fix `js/storefront-app.js:431-434` to calculate percentage coupons at 3 decimal places (`Math.round(sub * val * 10) / 1000` or `Number((sub * val / 100).toFixed(3))`) and re-evaluate dynamically whenever cart items/quantities change.
  - Enhance `renderReturns()` (`js/admin-app.js:992`) so each `<option>` shows `#order_number — customer_name — product (variant) — متبقي X`, and hide the replacement variant selector when `mode === 'return'`.
  - Add `setTimeout(() => URL.revokeObjectURL(url), 60000)` after every `URL.createObjectURL(blob)` in `js/admin-app.js:1467, 1586, 1737`.
- **STOP-Gate (`P2.4`):** Playwright test verifying cart coupon recalculates to 3dp on qty change, returns dropdown shows order number & customer name, and 0 console errors.
  - Tag release: `v5.0.0-P2-visual-ops-polish`.
- **Commit:** `fix(P2.4): sync storefront coupon 3dp math, label return items by order/customer and revoke blobs`

---

## PHASE 3: Storage Images, Catalog & Premium Orders/Printing (`v5.0 Core`)
**Phase Target Tag:** `v5.0.0-P3-core-premium`

### Step `P3.1` — WebP Image Upload to Supabase Storage (Product & Color Swatch Photos)
- **Target Files:** `supabase/migrations/018_storage_product_images.sql`, `js/supabase-client.js`, `js/admin-app.js`, `js/boutique-core.js`
- **Specification:**
  - Configure `product-images` public bucket RLS (owner/manager upload/delete, public read) with `Cache-Control: public, max-age=31536000, immutable`.
  - Wire `compressImageToWebP` (`maxW=1000`, `quality=0.82`, target `< 120KB`) in Catalog UI for main product photos and per-color swatch photos, persisting public Storage URLs (never Base64 in DB).
- **STOP-Gate (`P3.1`):** Playwright + unit test verifying image compression to WebP `< 120KB` and rendering in Catalog + Storefront.
- **Commit:** `feat(P3.1): wire WebP image compression and Supabase Storage upload for products and swatches`

### Step `P3.2` — Catalog Visual Grid, Edit/Archive Product & EAN-13 Thermal Barcode Labels
- **Target Files:** `js/admin-app.js`, `js/variants-admin-ui.js`, `assets/admin-styles.css`
- **Specification:**
  - Replace raw `<select>` product picker with searchable visual product cards (thumbnail, SKU prefix, active variants count, low-stock badge, edit/archive controls).
  - Add inline local SVG EAN-13 barcode generator (zero CDN) + "طباعة ملصق باركود" button per variant (price + size + SKU + scannable EAN-13 bars).
- **STOP-Gate (`P3.2`):** Playwright test for searching, editing a product, and opening a clean SVG EAN-13 label preview on `390×844` & `1280×800`.
- **Commit:** `feat(P3.2): upgrade catalog to visual searchable grid with edit/archive and SVG EAN-13 labels`

### Step `P3.3` — Orders Tab Upgrade (Search, Status Counters, WhatsApp Confirm, Quick Manual POS Order)
- **Target Files:** `js/admin-app.js`, `assets/admin-styles.css`
- **Specification:**
  - Add instant search bar (phone / name / order number) + status filter pills with live counts (`الكل`, `جديد`, `مؤكد`, `قيد التجهيز`, `مع المندوب`, `مكتمل`).
  - Add one-tap **«تأكيد واتساب»** button (`https://wa.me/218...`) with pre-filled Arabic confirmation message (items, size, address, remaining COD).
  - Clean card hierarchy: 1 primary CTA (`ترقية الحالة`) + WhatsApp button + collapsible `⋮` menu for secondary actions (deposit, failed delivery, print).
  - Add **«+ طلب يدوي سريع (واتساب/محل)»** drawer/modal for boutique staff.
- **STOP-Gate (`P3.3`):** Playwright E2E test: create manual order → search/filter → verify `wa.me/218...` link → advance status.
- **Commit:** `feat(P3.3): add orders search, status pills, WhatsApp confirm and quick manual order entry`

### Step `P3.4` — Premium Invoices (Logo + Local SVG QR + Exchange Policy) & Courier WhatsApp Manifest
- **Target Files:** `js/orders-returns-engine.js`, `js/admin-app.js`
- **Specification:**
  - Embed zero-dependency local SVG QR generator (linking to `?track=CODE`) + store logo + configurable exchange policy footer in both `buildThermalReceipt80mm` and `buildA4OfficialInvoiceHtml`.
  - Add **«إرسال كشف اليوم للمندوب عبر واتساب»** button in `shipping` tab + support partial COD settlement (cash/bank split).
- **STOP-Gate (`P3.4`):** Verify A4 invoice HTML contains SVG QR, logo slot, and exchange policy; verify courier WhatsApp manifest generation.
  - Tag release: `v5.0.0-P3-core-premium`.
- **Commit:** `feat(P3.4): add local SVG QR, logo and exchange policy to invoices plus courier WhatsApp manifest`

---

## PHASE 4: Luxury Storefront & Commercial ERP Intelligence (`v5.0 Luxury`)
**Phase Target Tag:** `v5.0.0-premium-release`

### Step `P4.1` — Luxury Storefront Conversion Upgrade (`index.html` + `js/storefront-app.js`)
- **Target Files:** `index.html`, `js/storefront-app.js`
- **Specification:**
  - Interactive **Abaya/Dress Smart Size Guide** (enter height in cm → highlights recommended size 52/54/56/58/60).
  - **One-Sheet Checkout** with local customer memory (name, Libyan phone `091/092/094` validation, zone) and real scarcity badges (`باقي X فقط`).
  - Auto-apply coupon from URL query `?promo=CODE` (for Instagram/TikTok story links).
- **STOP-Gate (`P4.1`):** Playwright E2E customer journey on `390×844` starting from `index.html?promo=WELCOME10` through smart size selection to order confirmation with `>= 44px` touch targets.
- **Commit:** `feat(P4.1): add smart abaya size guide, one-sheet checkout and ?promo= auto-apply links`

### Step `P4.2` — Live Mobile Preview in `appearance` & Influencer/Coupon Analytics in `campaigns`
- **Target Files:** `js/admin-app.js`, `assets/admin-styles.css`
- **Specification:**
  - Add side-by-side **Live Mobile Preview (`390px` scaled frame)** in `appearance` tab with 4 curated luxury palettes (`Obsidian Rose`, `Champagne Ivory`, `Emerald Silk`, `Warm Sand`), logo URL/upload, and editable exchange policy text.
  - Upgrade `campaigns` tab with per-coupon metrics (uses / max uses, attributed orders, revenue generated), edit/delete support, and one-tap **«نسخ رابط العرض»** (`?promo=CODE`).
- **STOP-Gate (`P4.2`):** Playwright test verifying live preview updates on palette/theme change and coupon link copy/metrics display.
- **Commit:** `feat(P4.2): add live storefront preview, luxury palettes and coupon/influencer performance stats`

### Step `P4.3` — Multi-Line FX Purchases (`USD/TRY/EUR → LYD`) & Dead-Stock / Mobile Inventory Cards
- **Target Files:** `supabase/migrations/019_fx_purchases_and_dead_stock.sql`, `js/admin-erp-ops.js`, `PROGRESS.json`
- **Specification:**
  - Extend `purchase_invoices` with `currency_code` (`LYD`, `USD`, `EUR`, `TRY`), `exchange_rate`, `foreign_total`, computing LYD capitalized cost (`IAS 2.11`) automatically.
  - Upgrade `purchases` UI to a **Multi-Line Invoice Builder** (`+ إضافة صنف`) with live landed-cost preview.
  - Add **Dead Stock (30+ days unsold)** widget and responsive mobile movement cards in `inventory` tab.
- **STOP-Gate (`P4.3`):** SQL + UI test for a 3-line USD purchase invoice with air freight capitalized across variants and balanced Trial Balance (`0.000`).
- **Commit:** `feat(P4.3): add multi-line FX purchase builder (USD/TRY/EUR) and dead-stock inventory analytics`

### Step `P4.4` — Financial Drill-Down, Arabic Excel CSV Export, Multi-Device Sync & Staff RBAC UI
- **Target Files:** `js/admin-reports.js`, `js/admin-app.js`, `js/supabase-client.js`, `tests/test_playwright_v5_e2e.py`
- **Specification:**
  - Add quick date range presets (`هذا الشهر`, `الشهر الماضي`, `هذا الربع`, `السنة الحالية`), clickable **Trial Balance → General Ledger Drill-Down**, plain-Arabic owner summary card above P&L, and **UTF-8 BOM CSV export** for Excel.
  - Add multi-device auto-refresh on `visibilitychange` + lightweight Supabase Realtime subscription for new `orders` inserts + manual cloud refresh button.
  - Add **Staff Management UI** (view/add/deactivate `manager`/`cashier`) and JSON backup **Restore/Import** in `system` tab.
- **STOP-Gate (`P4.4`):** Full regression suite (`audit_static_and_syntax.sh` + `test_pg15_full_erp.sh` + `test_playwright_v5_e2e.py` across all 12 screens at `390×844` and `1280×800`).
  - Final Tag: `v5.0.0-premium-release`.
- **Commit:** `feat(P4.4): add report drill-down, UTF-8 CSV export, multi-device sync, staff RBAC UI and v5 E2E suite`
