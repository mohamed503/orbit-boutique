# خطة التطوير والإصلاح المرحلية التفصيلية — Orbit Boutique Women v4.0.0

- **المرجع التدقيقي:** `AUDIT_REPORT_v3.0.0.md`
- **ملف الحالة الحية:** `PROGRESS.json` (يُحدَّث فور إتمام كل مهمة فرعية)
- **ملف التسليم بين المحادثات:** `HANDOFF.md`
- **قاعدة التنفيذ الصارمة:** كل مرحلة مقسمة إلى مهام ذرّية صغيرة (`R1.1` .. `R4.6` = **21 مهمة**). يُنفَّذ كل جزء بدقة، يُختبر بأمر التحقق المحدد له، يُحدَّث `PROGRESS.json` و`HANDOFF.md`، ثم يُسجَّل Commit مستقل في Git. بعد نهاية كل مرحلة توجد **بوابة توقّف (STOP-Gate)** إلزامية قبل الانتقال للمرحلة التالية.

---

## المرحلة 1 (`R1`) — إصلاح الكوارث الحرجة والأمان (`P0 Cloud Auth + RLS + Cancel + CSS/CSP`)

### `R1.1` [P0] — إصلاح مصادقة `auth: 'staff'` ومنع السقوط الصامت في `supabase-client.js`
- **الملفات المستهدفة:** `js/supabase-client.js:165-190`
- **المطلوب الدقيق:**
  1. تعديل `request()` بحيث يعامل `authMode === 'staff'` تماماً مثل `authMode === 'user'` (يرسل `Bearer <session.access_token>`، وإن لم توجد جلسة نشطة يرمي خطأ `AUTH_REQUIRED` ولا يرسل `anonKey` أبداً).
  2. إضافة `AbortController` بمهلة افتراضية `15000ms` (مع معامل `timeoutMs`) وإرجاع كود خطأ واضح عند انقطاع الشبكة أو خمول السيرفر (`NETWORK_TIMEOUT` / `OFFLINE`).
- **معيار التحقق:** `node --check js/supabase-client.js` + اختبار وحدة/سكربت يثبت أن استدعاء أي دالة `auth: 'staff'` بدون جلسة يرمي خطأ ولا يرسل `anonKey`، ومع جلسة يرسل `Bearer <token>`.
- **Git Commit:** `fix(R1.1): fix auth:'staff' header bug and add AbortController timeout in supabase-client.js`

### `R1.2` [P0] — ترحيل SQL أمني وإصلاح إلغاء الطلب ومنع Deadlock (`009_security_and_cancel_hardening.sql`)
- **الملفات المستهدفة:** `supabase/migrations/009_security_and_cancel_hardening.sql` (ملف جديد؛ الترتيب بعد `008`)
- **المطلوب الدقيق:**
  1. **إصلاح `set_order_status` (`store.sql:552-566`):** استبدال `UPDATE public.dishes` غير الموجود بإرجاع المخزون الصحيح إلى `public.product_variants` عبر قراءة `public.order_items` وتسجيل حركة `stock_movements` (`movement_type = 'return_restock'` أو `'cancel_restock'`) مع حماية ضد الإلغاء المزدوج (`status <> 'cancelled'`).
  2. **إغلاق تصعيد صلاحيات `cashier`:**
     - تقييد سياسات `FOR ALL` على `products` و`product_variants` لتكون `owner`/`manager` فقط (السماح لـ `cashier` بـ `SELECT` فقط دون تعديل الأسعار/التكلفة/المخزون).
     - تعديل `post_journal_entry` (`005:691`) لمنع `cashier` من الاستدعاء المباشر (قصرها على `owner`/`manager` أو استدعاء داخلي من دوال `SECURITY DEFINER` المصرّح بها).
     - تقييد `SELECT` على `journal_entries` و`journal_lines` (`005:937-944`) لـ `owner`/`manager` فقط.
     - تقييد `get_period_analytics` (`core.sql:1047`) و`get_executive_analytics` (`store.sql:994`) لـ `owner`/`manager` فقط.
     - سحب `EXECUTE` (`REVOKE ALL ... FROM authenticated, anon`) عن الدوال القديمة غير المحاسبية: `settle_courier_cod`, `process_order_return`, `process_store_return`, `process_item_return_or_exchange`.
  3. **منع Deadlock في `create_odoo_store_order` (`003:177-257`):** فرز صفوف عناصر الطلب حسب `variant_id ASC` قبل تنفيذ `SELECT ... FOR UPDATE` على `product_variants`، وملء `orders.items_json` تلقائياً لتجنب الاستعلام الإضافي في `telegram-notify`.
- **معيار التحقق:** تشغيل `tests/test_pg15_full_erp.sh` + اختبار PG15 مخصص يثبت: (أ) نجاح `set_order_status('cancelled')` وعودة المخزون لـ `product_variants`، (ب) رفض `cashier` عند محاولة تعديل `cost_price` أو استدعاء `post_journal_entry` أو قراءة `journal_entries`.
- **Git Commit:** `fix(R1.2): add migration 009 fixing cancel public.dishes bug, cashier RLS escalation & variant lock order`

### `R1.3` [P1/P2] — سد ثغرات CSS Injection وتهريب الاقتباسات وتشديد CSP وRBAC في الواجهة
- **الملفات المستهدفة:** `js/storefront-app.js:280,381`, `js/admin-app.js:93` + إخفاء التبويبات حسب الدور, `_headers:2`, `supabase/functions/telegram-notify/index.ts:173`
- **المطلوب الدقيق:**
  1. إضافة دالة `sanitizeHexColor(val)` تتحقق بصرامة من `/^#[0-9a-fA-F]{3,8}$/` (وإلا تعيد `#999999`) وتطبيقها في `storefront-app.js:280,381`.
  2. إضافة تهريب علامة الاقتباس المفردة `'` (`&#39;`) في `escapeHtml` بـ `admin-app.js:93` وتهريب جميع المعرّفات المحقونة في خصائص HTML.
  3. تشديد `_headers`: تضييق `img-src` وتضمين ترويسات `Cache-Control: public, max-age=31536000, immutable` للأصول الثابتة (`assets/fonts/*`, `assets/images/*`).
  4. تطبيق إخفاء التبويبات المحاسبية والإدارية الحساسة عن `cashier` في `admin-app.js` بناءً على `role` الفعلي.
  5. التحقق من صلاحية رقم الهاتف قبل توليد `wa.me` في `telegram-notify/index.ts:173`.
- **معيار التحقق:** `bash tests/audit_static_and_syntax.sh` بنجاح 100% + اختبار Playwright ببيانات لون خبيثة (`#000;background-image:url(https://evil.test)`).
- **Git Commit:** `security(R1.3): sanitize CSS hex colors, harden CSP/headers, add UI RBAC & telegram phone guard`

### `R1.4` [P1] — تحسين حماية Rate Limit ضد DoS وإلغاء الـ `ROLLBACK`
- **الملفات المستهدفة:** `supabase/migrations/009_security_and_cancel_hardening.sql` (أو دالة مخصصة) + `DEPLOY_GUIDE.md`
- **المطلوب الدقيق:**
  1. تعديل `enforce_rpc_rate_limit` ليدعم مفتاحاً فرعياً (`p_client_key` مثل تجزئة الهاتف/التوكن) بدلاً من دلو واحد عام يحجب كل الزبونات عند هجوم شخص واحد.
  2. توثيق إعداد Cloudflare WAF Rate Limiting Rule في `DEPLOY_GUIDE.md` لحماية نقطة النهاية على طبقة الحافة قبل وصولها لـ PostgreSQL.
- **معيار التحقق:** اختبار PG15 يثبت عدم حجب زبونة طبيعية عند تجاوز زبون آخر حد المحاولات.
- **Git Commit:** `security(R1.4): scope rate-limit keys per client to prevent global store DoS`

> **🛑 STOP-Gate 1 (بوابة التوقف الأولى):**
> تشغيل `tests/audit_static_and_syntax.sh` + `tests/test_pg15_full_erp.sh` (شاملاً اختبارات `R1.2` و`R1.4`). لا يُنتقل للمرحلة 2 قبل نجاح 100% من الفحوصات وتحديث `PROGRESS.json` و`HANDOFF.md` وتسجيل Tag `v4.0.0-R1-security-auth`.

---

## المرحلة 2 (`R2`) — المحاسبة المتكاملة (`IFRS / IAS 2`) والعربون وCOD وفشل التوصيل

### `R2.0` [P0] — ترقية الدقة المحاسبية إلى 3 خانات عشرية للدينار الليبي (`ISO 4217: LYD — NUMERIC(15,3)`)
- **الملفات المستهدفة:** `supabase/migrations/010_accounting_deposits_cod_fiscal.sql`, `js/boutique-core.js`, `js/admin-app.js`, `js/admin-erp-ops.js`, `js/admin-reports.js`, `js/orders-returns-engine.js`, `js/storefront-app.js`, `js/variants-configurator.js`, `js/variants-engine.js`
- **المطلوب الدقيق:**
  1. ترقية جميع الأعمدة والمتغيرات المالية في PostgreSQL (`journal_lines.debit/credit`, `orders`, `order_items`, `purchase_invoices`, `purchase_invoice_items.line_total`, `supplier_payments.amount`, `returns`, `stock_movements.total_cost`) من `NUMERIC(14,2)` إلى **`NUMERIC(15,3)`** وتوحيد التقريب في دوال المحاسبة إلى **`ROUND(..., 3)`**.
  2. الإبقاء على `unit_cost` و`moving_avg_cost` بدقة **`NUMERIC(14,4)`** (أو أعلى) لمنع تراكم أخطاء التقريب في المتوسط المتحرك (`IAS 2`).
  3. تطبيق قاعدة **موازنة السطر الأخير (Last-Line Balancing)** عند توزيع خصم الكوبون أو مصاريف الشحن لتحميل فرق الدرهم (`0.001`–`0.002` د.ل) وضمان توازن كل قيد بدقة `0.000`.
  4. إضافة دالة مركزية `formatLYD(amount, { smart: false })` في الواجهة تعرض **3 خانات عشرية دائماً (`125.750 د.ل`)** في التقارير المالية والفواتير 80mm/A4 وكشوفات المصارف، وعرضاً أنيقاً في بطاقات المتجر (`125 د.ل` للأرقام الصحيحة و`125.500 د.ل` عند وجود كسر)، واستبدال جميع `.toFixed(2)` المالية بحسابات دقيقة بـ 3 خانات.
- **معيار التحقق:** اختبار PG15 بقيد وفاتورة تحتوي كسوراً بـ 3 خانات (`45.250` مع خصم 10% = `4.525` -> صافي `40.725`) والتحقق من توازن ميزان المراجعة والمطابقة بدقة `0.000` + فحص عرض 3 خانات في الفاتورة والتقارير.
- **Git Commit:** `feat(R2.0): upgrade accounting schema and JS formatters to 3-decimal LYD (NUMERIC 15,3)`

### `R2.1` [P0] — تمرير الكوبون سيرفرياً في `create_odoo_store_order` (`010_accounting_deposits_cod_fiscal.sql`)
- **الملفات المستهدفة:** `supabase/migrations/010_accounting_deposits_cod_fiscal.sql`, `js/boutique-core.js:446-456`
- **المطلوب الدقيق:**
  1. إضافة معامل `p_promo_code TEXT DEFAULT NULL` إلى `create_odoo_store_order`.
  2. التحقق السيرفري من `promo_codes` (`is_active`, `expires_at`, `min_order`, `max_uses`) وحساب `discount_amount` وحفظه في `orders.discount_amount` و`orders.promo_code` مع زيادة `uses_count` ذرياً.
  3. تحديث `boutique-core.js:446-456` لتمرير `p_promo_code` بدلاً من حشره في `order_note`.
- **معيار التحقق:** اختبار PG15 لطلب بكوبون نسبة وكوبون مبلغ ثابت وكوبون منتهي/مرفوض.
- **Git Commit:** `feat(R2.1): server-side promo code validation and discount storage in create_odoo_store_order`

### `R2.2` [P0] — دورة العربون والحجز الكاملة (`2120 CUSTOMER_DEPOSITS` + `reserved_qty`)
- **الملفات المستهدفة:** `supabase/migrations/010_accounting_deposits_cod_fiscal.sql`
- **المطلوب الدقيق:**
  1. إضافة عمود `reserved_qty INTEGER NOT NULL DEFAULT 0 CHECK (reserved_qty >= 0)` على `product_variants` لمنع البيع المزدوج عند الحجز.
  2. إنشاء `record_customer_deposit_accounting(p_restaurant_id, p_order_id, p_amount, p_treasury_account_code, p_note)` تقيد `Dr 1110/112x, Cr 2120 CUSTOMER_DEPOSITS` وتحدّث `orders.deposit_paid` وتحجز المخزون.
  3. إنشاء `refund_customer_deposit_accounting(...)` لإلغاء الحجز (`Dr 2120, Cr 1110/112x`) وتحرير `reserved_qty`.
- **معيار التحقق:** اختبار PG15: قبض عربون 50 د.ل -> فحص `2120` دائن 50 -> ترحيل البيع -> فحص `2120 = 0.00` وميزان المراجعة متوازن `0.00`.
- **Git Commit:** `feat(R2.2): add customer deposit accounting RPCs (2120) and variant stock reservation`

### `R2.3` [P0] — إصلاح المرتجع الجزئي مع الكوبون، الاستبدال على COD، وفشل التوصيل
- **الملفات المستهدفة:** `supabase/migrations/010_accounting_deposits_cod_fiscal.sql`
- **المطلوب الدقيق:**
  1. تعديل `post_return_or_exchange_accounting` لحساب الخصم النسبي على الصنف المرتجع (`effective_unit_price = unit_price - proportional_discount`) بدلاً من رد السعر الإجمالي (`007:600`).
  2. إضافة عمود `cod_receivable_adjustment NUMERIC(12,2) NOT NULL DEFAULT 0` على `orders` يُحدَّث **فقط** عندما يمس القيد حساب `1130 COD_RECEIVABLE` (سواء زيادة في استبدال أغلى أو نقص في مرتجع COD)، وتحديث `settle_courier_cod_accounting` (`007:908`) و`get_reconciliation_report` (`008:494`) لاستخدامه.
  3. إنشاء `record_failed_delivery_accounting(p_restaurant_id, p_order_id, p_delivery_fee_bearer TEXT, p_note)` لمعالجة رفض الاستلام عند الباب: إرجاع المخزون + عكس المبيعات/COGS إن كانت مرحّلة + إثبات رسوم التوصيل (مصروف شحن `5210` على المتجر أو خصم من العربون إن وُجد) وتصفير عهدة المندوب بدقة.
- **معيار التحقق:** اختبار PG15 للسيناريوهات الثلاثة (مرتجع جزئي بكوبون، استبدال أغلى على COD، مرتجع COD برد نقدي، وفشل توصيل) والتحقق من `get_reconciliation_report` بفرق `0.00` في كل الحالات.
- **Git Commit:** `fix(R2.3): fix partial return coupon math, COD exchange reconciliation & add failed delivery RPC`

### `R2.4` [P1] — إقفال السنة المالية إلى `3200`، القيد العكسي الصارم، سحوبات المالك `3300`، وتعدد المصارف الليبية
- **الملفات المستهدفة:** `supabase/migrations/010_accounting_deposits_cod_fiscal.sql`
- **المطلوب الدقيق:**
  1. تشديد `reverse_journal_entry`: صلاحية `owner` فقط + اشتراط `length(trim(p_reason)) >= 10`.
  2. إنشاء `close_fiscal_year_to_retained_earnings(p_restaurant_id, p_year)` ترحّل صافي الإيرادات والمصروفات وتكلفة البضاعة إلى `3200 RETAINED_EARNINGS` وتغلق الفترة.
  3. إنشاء `post_owner_equity_transaction(p_restaurant_id, p_type ['drawing'|'capital'], p_amount, p_treasury_code, p_note)` لحسابي `3300 OWNER_DRAWINGS` و`3100 OWNER_CAPITAL`.
  4. توسيع `seed_default_coa` ودوال القبض/الدفع لدعم حسابات الخزائن والمصارف الليبية: `1110` (الخزينة النقدية)، `1121` (بطاقة/تداول)، `1122` (مصرف الجمهورية)، `1123` (مصرف التجارة والتنمية) مع الإبقاء على `1120` للتوافق.
  5. إنشاء `get_journal_entries_paginated(p_restaurant_id, p_from, p_to, p_limit, p_offset)` لاستعراض دفتر اليومية وتفاصيل سطوره.
- **معيار التحقق:** اختبار PG15 يغطي كل دالة من الدوال الأربع + تحقق من رفض `manager`/`cashier` في `reverse_journal_entry`.
- **Git Commit:** `feat(R2.4): add year-end closing (3200), owner-only reversal, owner equity (3300/3100) & Libyan bank accounts`

### `R2.5` [P1] — تحديث جناح اختبار `test_pg15_full_erp.sh` لتغطية جميع سيناريوهات `R2`
- **الملفات المستهدفة:** `tests/test_pg15_full_erp.sh`
- **المطلوب الدقيق:** إضافة اختبارات آلية كاملة لترحيلات `009` و`010` والتحقق من توازن ميزان المراجعة والميزانية والمطابقة الثلاثية بصفر فروقات (`0.00`).
- **معيار التحقق:** `bash tests/test_pg15_full_erp.sh` يمر 100%.
- **Git Commit:** `test(R2.5): expand PG15 ERP test suite for migrations 009-010 and IFRS edge cases`

> **🛑 STOP-Gate 2 (بوابة التوقف الثانية):**
> نجاح `tests/test_pg15_full_erp.sh` بفرق `0.00` عبر جميع السيناريوهات المحاسبية الجديدة، وتحديث `PROGRESS.json` و`HANDOFF.md` وتسجيل Tag `v4.0.0-R2-ifrs-complete`.

---

## المرحلة 3 (`R3`) — إغلاق الفجوة السحابية الكاملة للوحة الإدارة والطباعة (`Admin 100% Cloud`)

### `R3.1` [P0] — بناء `hydrateAdminFromCloud()` كامل ومنع الحفظ المحلي الخادع
- **الملفات المستهدفة:** `js/supabase-client.js`, `js/admin-app.js:233-288`, `js/admin-erp-ops.js:488,567,605,653,729`
- **المطلوب الدقيق:**
  1. جلب جميع جداول لوحة الإدارة من السحابة (`orders` مع `order_items`، `products`، `product_variants`، `product_attributes`، `suppliers`، `purchase_invoices`، `delivery_zones`، `couriers`، `promo_codes`، `expenses`، `audit_logs`) مع ترقيم للطلبات.
  2. إزالة السقوط الصامت للمحلي عندما يكون `cloudConnected === true`: إذا فشل RPC سحابي، عرض رسالة خطأ واضحة وعدم عرض إشعار نجاح محلي كاذب.
  3. إصلاح مسارات `storeState` وإزالة الأرصدة الوهمية الثابتة `3500/1500` في `js/admin-reports.js:123,134,469,494`.
- **معيار التحقق:** `node --check` + اختبار Playwright في الوضع السحابي الوهمي (Mocked REST) يثبت جلب `order_items` وUUIDs الحقيقية.
- **Git Commit:** `feat(R3.1): implement full hydrateAdminFromCloud and remove silent local fallback & phantom balances`

### `R3.2` [P0] — ربط تبويبات الكتالوج والمظهر والكوبونات بالسحابة 100%
- **الملفات المستهدفة:** `js/admin-app.js:1074-1171, 1212-1235`, `js/supabase-client.js`
- **المطلوب الدقيق:**
  1. ربط جميع عمليات تبويب الكتالوج (إضافة منتج، سمة، قيمة، توليد مصفوفة عبر `syncProductVariants`، أرشفة عبر `safeDeleteOrArchiveVariant`، استثناءات، وتحديث السعر/المخزون) بـ Supabase فعلياً.
  2. ربط تبويب الكوبونات (`#addCpBtn`, `data-tog-cp`) بجدول `promo_codes` السحابي مع حقول `min_order`, `expires_at`, `max_uses`.
  3. ربط تبويب مظهر الواجهة (`#saveAppBtn`, `data-hero-st`) بعمود إعدادات `restaurants` في Supabase ليظهر التغيير فعلياً لجميع الزبونات.
- **معيار التحقق:** التحقق البرمجي من استدعاء نقاط Supabase لكل زر + `node --check`.
- **Git Commit:** `feat(R3.2): wire catalog, promo codes & storefront appearance tabs to Supabase`

### `R3.3` [P0] — ربط الشحن وعهدة المناديب، المرتجعات/الاستبدال، المصروفات، وZ-Report بالسحابة
- **الملفات المستهدفة:** `js/admin-app.js:998, 1173-1210`, `js/admin-erp-ops.js`, `js/supabase-client.js`
- **المطلوب الدقيق:**
  1. ربط `#saveExpBtn` بـ `postOperatingExpense` مع اختيار حساب الخزينة/المصرف الليبي.
  2. ربط `data-settle-c` بـ `settleCourierCodAccounting`، و`#addZoneBtn` بـ `delivery_zones`، وإضافة نموذج إضافة مندوب (`couriers`) وإسناد المندوب من تبويب الطلبات + زر «فشل توصيل» مربوط بـ `record_failed_delivery_accounting`.
  3. ربط `#execRetBtn` بـ `postReturnOrExchangeAccounting`، وإضافة زر «مرتجع مشتريات» (`postPurchaseReturn`) في تبويب المشتريات.
  4. إضافة شاشة/زر **إغلاق اليوم (`Z-Report`)** في تبويب الملخص لعرض مبيعات اليوم حسب طريقة الدفع، المرتجعات، المصروفات، وصافي النقدية.
- **معيار التحقق:** اختبار تدفق العمليات في Playwright + التحقق من استدعاء RPCs السحابية.
- **Git Commit:** `feat(R3.3): wire expenses, COD settlement, couriers, failed delivery, returns & Z-Report to cloud`

### `R3.4` [P1] — إضافة واجهات دفتر اليومية، القيد العكسي، الفترات المالية، وسحوبات المالك/رأس المال
- **الملفات المستهدفة:** `js/admin-reports.js`, `js/admin-erp-ops.js`, `js/supabase-client.js`
- **المطلوب الدقيق:**
  1. إضافة تبويب فرعي «دفتر اليومية» داخل التقارير المالية يعرض القيود المرقّمة مع تفاصيل سطورها، وزر «عكس القيد» (يظهر لـ `owner` فقط مع حقل سبب إلزامي >= 10 أحرف).
  2. إضافة قسم «الفترات المالية والإقفال السنوي» لفتح/إقفال الفترة وترحيل نهاية السنة إلى `3200`.
  3. إضافة نموذج «سحوبات المالك / ضخ رأس المال» (`3300`/`3100`) مع اختيار الخزينة/المصرف الليبي، ونموذج «قبض/رد عربون» للطلبات المحجوزة.
- **معيار التحقق:** اختبار Playwright لكل النماذج الجديدة على `390×844` و`1280×800`.
- **Git Commit:** `feat(R3.4): add journal register, owner-only reversal, fiscal closing, owner equity & deposit UIs`

### `R3.5` [P1] — ترقية الطباعة: فاتورة 80mm كاملة + فاتورة A4 + سند تسليم عهدة المندوب
- **الملفات المستهدفة:** `js/orders-returns-engine.js:235-256`, `js/admin-app.js`
- **المطلوب الدقيق:**
  1. تحديث فاتورة 80mm لتطبع: اسم/عنوان/هاتف المتجر، رقم الفاتورة المحاسبي `INV-YYYY-...`، الأصناف الحقيقية (`order_items`)، خصم الكوبون، العربون المدفوع، والمتبقي عند الاستلام.
  2. إضافة زر طباعة **فاتورة A4 رسمية** للزبون أو المورد (تُطبع كـ PDF من المتصفح بـ `@media print`).
  3. إضافة زر طباعة **سند تسليم عهدة مندوب** يحتوي قائمة الطلبات المسندة للمندوب وإجمالي المطلوب تحصيله وتوقيع الاستلام.
- **معيار التحقق:** اختبار توليد HTML الطباعة والتحقق من ظهور `INV-YYYY-...` وجميع الحقول بلا `undefined` أو مصفوفات فارغة.
- **Git Commit:** `feat(R3.5): upgrade 80mm receipt with invoice number/discounts and add A4 & courier handover print`

> **🛑 STOP-Gate 3 (بوابة التوقف الثالثة):**
> فحص جميع التبويبات الـ 11 في لوحة الإدارة للتأكد من صفر أزرار محلية وهمية في الوضع السحابي + تحديث `PROGRESS.json` و`HANDOFF.md` وتسجيل Tag `v4.0.0-R3-cloud-admin`.

---

## المرحلة 4 (`R4`) — الأداء (`speed-engineer`) وتجربة الزبونة والموبايل (`390×844`)

### `R4.1` [P0/P1] — ترحيل الفهارس ودمج استعلامات المتجر والترقيم (`011_performance_indexes_and_bundle_rpc.sql`)
- **الملفات المستهدفة:** `supabase/migrations/011_performance_indexes_and_bundle_rpc.sql`
- **المطلوب الدقيق:**
  1. إنشاء الفهارس الخمسة الناقصة الموثقة في `AUDIT_REPORT_v3.0.0.md` (`journal_entries`, `journal_lines INCLUDE`, `orders COD partial`, `stock_movements`, وفهارس الـ FK).
  2. تحويل حلقة التحديث 2N في `007:362-401` إلى `UPDATE ... FROM` دفعة واحدة.
  3. إنشاء RPC واحدة `get_storefront_bundle(p_restaurant_id)` تدمج استعلامات المتجر الـ 9 في طلب HTTP واحد مضغوط.
  4. إضافة `p_limit`/`p_offset` لـ `get_general_ledger` (`008:164-188`) لحمايتها من تضخم 20,000+ سطر.
- **معيار التحقق:** اختبار PG15 لـ `EXPLAIN` على الاستعلامات الحرجة والتحقق من عمل `get_storefront_bundle` وترقيم الأستاذ العام.
- **Git Commit:** `perf(R4.1): add migration 011 with composite/covering indexes, single-RPC storefront bundle & GL pagination`

### `R4.2` [P1] — التخزين المؤقت (`SWR/TTL`)، الترقيم في الواجهة، وضغط الصور `WebP` (`speed-engineer`)
- **الملفات المستهدفة:** `js/supabase-client.js`, `js/boutique-core.js`, `js/admin-app.js`, `DEPLOY_GUIDE.md`
- **المطلوب الدقيق:**
  1. استبدال 9 استدعاءات `fetchStorefrontBundle` باستدعاء واحد لـ `get_storefront_bundle` مع `Stale-While-Revalidate` في `localStorage` (`TTL = 5 دقائق`).
  2. إضافة أزرار ترقيم (`التالي / السابق`) للطلبات، فواتير المشتريات، حركات المخزون، والأستاذ العام (50 سطر/صفحة).
  3. بناء أداة ضغط صور في المتصفح (`Canvas → WebP, max 900px, quality 0.78, <= 80KB`) لرفع صور المنتجات في تبويب الكتالوج.
  4. توثيق سكريبت Cloudflare Worker Cron (كل 3 أيام) في `DEPLOY_GUIDE.md` لمنع خمول Supabase Free (7-Day Pause).
- **معيار التحقق:** قياس عدد طلبات الشبكة في Playwright عند فتح المتجر (1 طلب بدل 9) والتحقق من إعادة استخدام الكاش.
- **Git Commit:** `perf(R4.2): add SWR storefront cache, UI pagination, client-side WebP compressor & pause-prevention guide`

### `R4.3` [P1] — حالات التحميل (`Skeleton Loading`) والمرونة أمام انقطاع 4G وخمول السحابة
- **الملفات المستهدفة:** `index.html`, `admin.html`, `assets/admin-styles.css`, `js/storefront-app.js`, `js/admin-app.js`
- **المطلوب الدقيق:**
  1. إضافة بطاقات **Skeleton Shimmer** حقيقية في `index.html` (بدلاً من وميض `DEFAULT_PRODUCTS`) وفي جداول `admin.html`.
  2. إضافة شريط حالة اتصال (`متصل بالسحابة` / `انقطاع الإنترنت` / `الخادم في وضع السكون — جارٍ الإيقاظ`) مع زر إعادة المحاولة ومنع ترحيل القيود أثناء الانقطاع.
  3. إضافة `width`/`height` لجميع الصور و`loading="lazy" decoding="async"` لبطاقات الكتالوج و`fetchpriority="high"` لصورة الـ Hero الأولى.
- **معيار التحقق:** فحص Playwright لوجود `width`/`height`/`loading="lazy"` على 100% من صور الكتالوج واختبار محاكاة Offline.
- **Git Commit:** `perf(R4.3): add Skeleton loaders, offline/paused status banner & image CLS/lazy attributes`

### `R4.4` [P1] — إصلاح تجربة الزبونة الليبية في المتجر (`#dockFavs`، أزرار السلة، الفلاتر، التتبع، والنصوص)
- **الملفات المستهدفة:** `index.html`, `js/storefront-app.js`
- **المطلوب الدقيق:**
  1. تفعيل `#dockFavs` بعرض المنتجات المفضلة فعلياً، وإضافة أزرار `+` / `-` / `حذف` لكل سطر داخل السلة.
  2. إضافة شاشة «تتبع طلبي» مربوطة بـ `track_order(p_restaurant_id, p_tracking_code)` (`004:149-230`).
  3. إضافة فلاتر المقاس، اللون، ونطاق السعر + شارة «آخر قطعة» (`stock_qty <= 2`) + تعريب كامل (`أضيفي للسلة`، `ملخص الطلب`) وإزالة الكوبونات الوهمية الثابتة من النص.
- **معيار التحقق:** اختبار Playwright للتصفية، المفضلة، تعديل/حذف السلة، ونموذج تتبع الطلب.
- **Git Commit:** `feat(R4.4): wire favorites dock, cart qty/remove controls, order tracking UI, filters & Libyan copy`

### `R4.5` [P1/P2] — إصلاح تجاوز جداول التقارير (`.tbl-wrap`) وتكبير أهداف اللمس للموبايل (`>= 44px`)
- **الملفات المستهدفة:** `js/admin-reports.js:626,683,736,759,813,827,878,918`, `index.html` / CSS المتجر
- **المطلوب الدقيق:**
  1. استبدال جميع `<div class="table-wrap">` في `js/admin-reports.js` بـ `<div class="tbl-wrap">` لحل التجاوز الأفقي على شاشة `390×844`.
  2. رفع جميع أهداف اللمس في `index.html` (`cat-pill`, `openCartBtn`, `s3-dot`, `s3-sz`, `s3Back`, `rotateHandle`, `brandHomeBtn`) لتصبح `>= 44×44px` (مع مساحة لمس مريحة حول دوائر الألوان).
- **معيار التحقق:** اختبار Playwright على `390×844` يؤكد `0` تجاوز أفقي في كل التقارير المالية و`0` أزرار أساسية أصغر من `44px`.
- **Git Commit:** `fix(R4.5): fix .tbl-wrap overflow in financial reports and enforce 44px mobile touch targets`

### `R4.6` [P1] — اختبار الإجهاد النهائي الشامل (`Playwright + PG15 + Static`) وإصدار `v4.0.0`
- **الملفات المستهدفة:** `tests/test_playwright_e2e.py`, `tests/audit_static_and_syntax.sh`, `DEPLOY_GUIDE.md`
- **المطلوب الدقيق:**
  1. تحديث `tests/test_playwright_e2e.py` ليشمل اختبار الإجهاد (أسماء طويلة، 50 متغيراً، أرقام مالية كبيرة، محاولات XSS/CSS Injection، مقاس `390×844` و`1280×800`، فحص `.tbl-wrap` وأهداف اللمس وأزرار السلة).
  2. تشغيل الاختبارات الثلاثة كاملة (`audit_static_and_syntax.sh` + `test_pg15_full_erp.sh` + `test_playwright_e2e.py`) وتأكيد نجاح `100%`.
  3. تحديث `DEPLOY_GUIDE.md` بترتيب الترحيلات الكامل (`001` إلى `011`).
- **معيار التحقق:** `0` أخطاء عبر جميع الأجنحة الثلاثة.
- **Git Commit:** `chore(R4.6): update E2E stress tests & DEPLOY_GUIDE for v4.0.0 release`

> **🛑 STOP-Gate 4 (بوابة الإطلاق النهائي):**
> نجاح جميع الاختبارات الثلاثة (`Static` + `PG15` + `Playwright 390×844 & 1280×800`) وتحديث `PROGRESS.json` و`HANDOFF.md` وتسجيل Tag `v4.0.0-hardened-production`.
