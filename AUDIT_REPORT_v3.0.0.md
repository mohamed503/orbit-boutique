# تقرير التدقيق الهجومي الشامل (Red-Team Audit Report) — Orbit Boutique Women v3.0.0

- **التاريخ:** 2026-12-07
- **النسخة المدقَّقة:** `v3.0.0-production-ready` (Commit `accfbab`)
- **النطاق:** `index.html`, `admin.html`, `js/*.js`, `assets/admin-styles.css`, `_headers`, `supabase/core.sql`, `supabase/store.sql`, `supabase/migrations/001`–`008`, `supabase/functions/telegram-notify/index.ts`
- **المنهجية:** فحص كود ساكن (Static Audit) + تحليل RLS/GRANT في PostgreSQL 15 + اختبار Playwright حقيقي على مقاسي `390×844` و`1280×800` ببيانات إجهاد قصوى (أسماء طويلة، 50 متغيراً، أرقام مالية كبيرة، محاولات XSS) + تدقيق أداء `speed-engineer` لحدود Supabase Free (`500MB DB / 5GB Egress / 50K MAU / 7-day Pause`) وCloudflare Pages Free.

---

## 1. التقييم الرقمي الصارم للمحاور السبعة (من 10)

| # | المحور | الدرجة | التبرير المختصر بالدليل |
|---|---|---:|---|
| 1 | الأداء وحدود الخطة المجانية (`speed-engineer`) | **2.5 / 10** | 9 طلبات REST بلا `limit` ولا `Cache` في كل تحميل لـ `index.html` (`js/supabase-client.js:415-477`)، 8/8 صور بلا `width`/`height`/`loading="lazy"`، لا ضغط صور قبل الرفع، لا `Skeleton`، لا `AbortController` ولا حماية من خمول Supabase (7 أيام). |
| 2 | الفجوة بين الوضع المحلي والوضع السحابي | **1.5 / 10** | عطل مصادقة `P0`: جميع دوال S05/S06/S08 الـ 20 تمرر `{ auth: 'staff' }` بينما `request()` لا يعترف إلا بـ `'user'` و`'auto'` (`js/supabase-client.js:165-180`)؛ 7 تبويبات محلية 100%؛ `syncCloudOrdersIfConnected()` يثبت `items: []` (`js/admin-app.js:252`). |
| 3 | المحاسبة والرقابة المالية (`IFRS / IAS 2`) | **4.5 / 10** | المرتجع الجزئي مع كوبون يرد السعر قبل الخصم (`007:600`)؛ العربون يُقفل مديناً في `2120` دون وجود دالة تقيد استلامه دائناً (`007:325-332`)؛ الاستبدال الأغلى على COD يكسر `get_reconciliation_report` (`007:704-716`, `008:494`)؛ لا واجهة للفترات/الإقفال السنوي `3200`/القيد العكسي/دفتر اليومية/سحوبات المالك `3300`/تعدد المصارف. |
| 4 | الفواتير، 80mm، العربون، COD، التتبع | **3.0 / 10** | فاتورة 80mm بلا رقم `INV-YYYY-...` ولا بيانات المتجر ولا خصم الكوبون (`js/orders-returns-engine.js:235-256`)؛ `set_order_status('cancelled')` ينفجر على جدول غير موجود `public.dishes` (`store.sql:552-566`)؛ لا معالجة لفشل التوصيل؛ `track_order` (`004:149-230`) بلا أي واجهة في المتجر. |
| 5 | واجهة المتجر وتجربة الزبونة الليبية | **4.5 / 10** | `#dockFavs` زر ميت (`index.html:358`)؛ السلة بلا أزرار حذف/تعديل كمية (`storefront-app.js:428-438`, `receipt_item_buttons_count=0`)؛ الكوبون يُهمل سحابياً (`boutique-core.js:446-456`)؛ لا فلاتر مقاس/لون/سعر؛ لا شارة «آخر قطعة». |
| 6 | التصميم البصري، الوصول، واختبار الإجهاد (`390×844`) | **4.0 / 10** | جميع جداول التقارير المالية تستخدم `.table-wrap` بدل `.tbl-wrap` (`assets/admin-styles.css:157` vs `js/admin-reports.js:626..918`) مما سبب `overflowX: visible` وخروج الجداول (`643px` داخل `324px`)؛ 25 هدف لمس `< 44px` في المتجر منها دوائر الألوان `24×24px`. |
| 7 | الأمان والاختراق (`AppSec / RLS / CSP`) | **3.0 / 10** | `cashier` يملك `FOR ALL` على `products`/`product_variants` (`store.sql:1228-1261`)، ويمكنه استدعاء `post_journal_entry` (`005:691`) وقراءة `journal_entries`/`journal_lines` (`005:937-944`) والتحليلات المالية (`core.sql:1047`, `store.sql:994`)، واستدعاء 4 دوال قديمة غير محاسبية؛ ثغرة حقن CSS في `style="background:..."` (`storefront-app.js:280,381`)؛ Rate Limit عالمي ينهار بالـ `ROLLBACK` (`core.sql:528-563`). |

---

## 2. جدول تغطية السحابة الكامل لجميع التبويبات الـ 11 (`admin.html`)

| # | التبويب (`NAV_ITEMS`) | الإجراء / النموذج | الحالة الفعلية في v3.0.0 |
|---:|---|---|---|
| 1 | `overview` (الملخص والأرباح) | KPIs + `#saveExpBtn` + Z-Report | محلي فقط (`admin-app.js:203,998`)؛ Z-Report غير موجود أصلاً. |
| 2 | `orders` (الطلبات والطباعة) | `data-adv-ord` / `data-post-ord` / طباعة 80mm | تغيير الحالة مربوط لكن الإلغاء مكسور (`public.dishes`)؛ الترحيل معطّل بـ `auth:'staff'` ويثبت `'cod'`؛ `items: []` يكسر الطباعة؛ لا إسناد مندوب ولا فشل توصيل. |
| 3 | `catalog` (الكتالوج والمنتجات) | كل أزرار المنتجات والسمات والمصفوفة والمخزون (`L1074-1171`) | محلي فقط 100% — لا يستدعي `syncProductVariants` ولا `safeDeleteOrArchiveVariant`. |
| 4 | `purchases` (المشتريات والموردون) | مورد / فاتورة شراء / دفعة / رصيد افتتاحي | معطّل 100% سحابياً بسبب `auth:'staff'` + عدم جلب UUIDs (`isUuid()` يسقطه للمحلي بصمت)؛ لا واجهة لمرتجع المشتريات. |
| 5 | `inventory` (المخزون والجرد) | تسوية الجرد وكرت الصنف | معطّل 100% سحابياً بنفس عطل `auth:'staff'` + المعرفات غير UUID؛ لا يجلب `stock_movements`. |
| 6 | `reports` (التقارير المالية) | القوائم الـ 5 والمطابقة الثلاثية | معطّل 100% سحابياً بسبب `auth:'staff'`؛ وفي الوضع المحلي يقرأ مسارات خاطئة (`storeState.catalog.variants`, `storeState.erp.purchaseInvoices`) ويعرض أرصدة وهمية `3500/1500`. |
| 7 | `shipping` (الشحن وعهدة المناديب) | `data-settle-c` + `#addZoneBtn` (`L1173,1186`) | محلي فقط 100% — لا يستدعي `settleCourierCodAccounting` ولا يحفظ `delivery_zones`؛ لا نموذج إضافة مندوب. |
| 8 | `returns` (المرتجعات والاستبدال) | `#execRetBtn` (`L1194`) | محلي فقط 100% — لا يستدعي `postReturnOrExchangeAccounting`. |
| 9 | `campaigns` (الكوبونات والعروض) | `#addCpBtn` + `data-tog-cp` (`L1212,1219`) | محلي فقط 100% — لا يحفظ في `promo_codes`. |
| 10 | `appearance` (مظهر الواجهة) | `data-hero-st` + `#saveAppBtn` (`L1226-1235`) | محلي فقط 100% — يكتب في `localStorage` المتصفح فقط. |
| 11 | `system` (الربط السحابي والأمان) | `#testCloudBtn` / إعدادات / نسخ احتياطي / سجل التدقيق | اختبار الاتصال مربوط؛ الباقي محلي وسجل التدقيق السحابي لا يُجلب. |

---

## 3. ملخص نتائج `speed-engineer` للخطة المجانية

- **حجم الأصول الحالية:** `abaya.webp` (42.5 KB), `blazer.webp` (82.7 KB), `dress.webp` (54.4 KB), `handbag.webp` (23.2 KB), `lucide.min.js` (347.6 KB).
- **حساب Egress الحرج:**
  - 9 طلبات REST بلا Cache = ~50–80 KB لكل تحميل متجر (0.5–0.8 GB شهرياً عند 10,000 زيارة).
  - بدون ضغط WebP قبل الرفع، 1,250 مشاهدة لصور هاتف خام (4 MB) = **استهلاك 5 GB Egress بالكامل**.
- **الفهارس الناقصة الحرجة:**
  1. `journal_entries (restaurant_id, status, posting_date)`
  2. `journal_lines (restaurant_id, account_id, journal_entry_id) INCLUDE (debit, credit)`
  3. `orders (restaurant_id, payment_method, cod_settled, service_date) WHERE sales_journal_entry_id IS NOT NULL`
  4. `stock_movements (restaurant_id, ref_order_id, variant_id, movement_type)`
  5. فهارس FK: `orders(sales_journal_entry_id)`, `orders(cod_settlement_id)`, `returns(journal_entry_id)`, `inventory_adjustments(variant_id)`, `inventory_adjustments(journal_entry_id)`.
- **نتائج Playwright (`390×844`):**
  - أخطاء Console/Page: `0` | تنفيذ XSS: `0` (محمي).
  - تجاوز جداول التقارير: `Trial Balance scrollW=590 > clientW=324`, `Reconciliation scrollW=643 > clientW=324` بسبب خطأ `.table-wrap` مقابل `.tbl-wrap`.
  - أهداف لمس `< 44px`: `15` في `s2` و`10` في `s3` (أصغرها `s3-dot` بحجم `24×24px`).
  - أزرار السلة: `0` | `#dockFavs`: ميت (`cards 4->4`).
