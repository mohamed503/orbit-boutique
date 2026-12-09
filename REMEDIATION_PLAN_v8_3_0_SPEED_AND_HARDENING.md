# Orbit Boutique Women — خطة الإصلاح والتحسين التنفيذية (`v8.3.0-speed-and-hardening`)

* **المرجع الأساسي (Baseline):** فرع `main` عند `b9a7513` · الوسم المرجعي `v8.2.1-redteam-release` (`8736ff3`)

* **فرع العمل المخصص:** `perf/v8.3.0-speed-and-hardening`

* **الوسم النهائي المستهدف:** `v8.3.0-release`

* **حجم الأداء المستهدف (Speed Engineer):** `Tier S → M` (متجر نسائي أحادي المستأجر في ليبيا · `LYD` 3 خانات عشرية · توقيت `Africa/Tripoli` · بدون Redis أو خدمات مدفوعة)

* **المصدر الموثّق:** التقرير التقديمي المُحقّق `orbit_women_architecture_audit_presentation_verified.html`

## 1. الثوابت غير القابلة للكسر (Zero-Breakage Invariants)

يجب على **أي Agent** ينفّذ أي مرحلة في هذه الخطة الالتزام الصارم بجميع القواعد التالية دون استثناء:

1. **عدم كسر التوافق الخلفي (Zero Regression):**

   * يُمنع تعديل `supabase/core.sql` أو `supabase/store.sql` أو أي ترحيل سابق (`001`–`051`). هذه الخطة (`v8.3.0`) لا تتطلب أي ترحيل SQL جديد؛ وإن استجدت حاجة لاحقاً فتكون بملف جديد `052_*.sql` قابل لإعادة التشغيل (idempotent) فقط.

   * الحفاظ الكامل على توقيعات جميع دوال `RPC` (يجب أن يُخرج `python3 tests/test_contract_drift.py` نتيجة `0 drifts`).

   * الحفاظ الكامل على وضعَي التشغيل: **الوضع السحابي (Cloud / Supabase)** و**وضع المعاينة المحلية (Local Preview)**.

   * الحفاظ على دقة المطابقة المحاسبية الصفرية (`0.000` انحراف) وصلاحيات `CASHIER_ALLOWED_TABS = ['orders', 'returns', 'shipping']`.

2. **الامتثال الصارم لـ CSP واختبار `audit_static_and_syntax.sh`:**

   * **صفر `<script>` سطري (Inline Scripts)** في `index.html` و`admin.html`.

   * **صفر معالجات أحداث سطرية** (`onclick=`, `onerror=`, `onload=`, `onchange=`, إلخ) في HTML أو JS.

   * **صفر روابط CDN خارجية** في `index.html`, `admin.html`, `assets/`, `js/`.

   * **صفر تسريب** لأعمدة التكلفة (`cost_price`, `moving_avg_cost`) أو أي أثر لـ Telegram في الواجهة الأمامية.

3. **قاعدة التنفيذ المرحلي (STOP-Gate):**

   * نفّذ **مرحلة واحدة فقط** في كل محادثة.

   * لا تنتقل للمرحلة التالية قبل نجاح **كامل اختبارات المرحلة + مصفوفة عدم الكسر**، ثم عمل `git commit` + `git tag` + تحديث جدول التقدم أدناه، ثم **التوقف (STOP)**.

## 2. سجل التقدم بين المحادثات (Cross-Chat Progress Ledger)

> **تعليمة إلزامية للـ Agent:** قبل البدء، تحقّق من `git branch` و`git tag` وقارنها بهذا الجدول. وبعد إتمام مرحلتك بنجاح، حدّث صفّها هنا قبل الـ commit النهائي للمرحلة.

| المرحلة | الاسم | الوسم المطلوب قبل البدء | الوسم الناتج بعد النجاح | الحالة | Commit Hash | 
| ----- | ----- | ----- | ----- | ----- | ----- | 
| **Phase 0** | تهيئة فرع العمل والتحقق من خط الأساس | `v8.2.1-redteam-release` (`b9a7513`) | `v8.3.0-P0-baseline` | `[x] Completed` | `b9a7513` | 
| **Phase 1** | عزل ملفات الوضع المحلي + كاش HTTP + تنظيف الحزمة (+ إصلاح نطاق `loadCustomerMemory` في `storefront-app.js:577`) | `v8.3.0-P0-baseline` | `v8.3.0-P1-assets` | `[x] Completed` | `v8.3.0-P1-assets` | 
| **Phase 2** | مصغّرات الصور WebP (`360px`) وإصلاح LCP لصور البطل | `v8.3.0-P1-assets` | `v8.3.0-P2-images-lcp` | `[x] Completed` | `v8.3.0-P2-images-lcp` | 
| **Phase 3** | العرض التدريجي للكتالوج (24/دفعة) + ضبط `limit` الصلاحيات | `v8.3.0-P2-images-lcp` | `v8.3.0-P3-catalog-queries` | `[x] Completed` | `v8.3.0-P3-catalog-queries` | 
| **Phase 4** | قوالب Skeleton لشاشات ERP + تحصين وضع PIN وCSP + الدمج النهائي | `v8.3.0-P3-catalog-queries` | `v8.3.0-release` | `[x] Completed` | `v8.3.0-release` | 

## 3. بروتوكول Git وبوابة عدم الكسر الموحدة (Git & Master Regression Gate)

### 3.1 تهيئة الفرع (تُنفّذ مرة واحدة في Phase 0 أو بداية Phase 1)

```
git status --short                     # يجب أن يكون نظيفاً تماماً
git checkout main
git rev-parse --short HEAD             # التحقق من خط الأساس (b9a7513)
git checkout -b perf/v8.3.0-speed-and-hardening
git tag -a v8.3.0-P0-baseline -m "Baseline for v8.3.0 speed & hardening plan"

```

### 3.2 بوابة عدم الكسر الموحدة (Master Regression Gate — تُشغّل قبل كل Commit)

يجب أن تنجح جميع الأوامر التالية بنسبة **100%** (رمز خروج `0`):

```
/bin/bash tests/audit_static_and_syntax.sh
python3 tests/test_contract_drift.py
node tests/test_v78_p3_write_proposals.mjs
/bin/bash tests/test_v78_p4_ui_and_csp.sh
/bin/bash tests/test_v80_p6_ui_and_contract.sh

```

وفي المراحل النهائية (أو عند توفر PostgreSQL 15 محلياً في البيئة):

```
/bin/bash tests/test_v821_p0_regression.sh
/bin/bash tests/test_v821_p1_regression.sh
/bin/bash tests/test_v821_p2_regression.sh

```

### 3.3 بروتوكول التراجع الفوري (Instant Rollback)

في حال فشل أي اختبار أثناء العمل على مرحلة ما ولم يُعالج فوراً:

```
git reset --hard <PREVIOUS_PHASE_TAG>
git clean -fd

```

## 4. تفاصيل المراحل الأربع (Surgical Phase-by-Phase Execution)

### المرحلة 1 (Phase 1): عزل ملفات الوضع المحلي + كاش HTTP + تنظيف حزمة JS

* **الهدف:** توفير `52.1 KiB` (`18.6%` من JS المتجر) في كل زيارة سحابية، إزالة ملف غير مستخدم من لوحة التحكم (`5.2 KiB`)، تفعيل `defer` في لوحة التحكم، وإضافة ترويسات `Cache-Control` آمنة لـ `/js/*` و`/assets/*.css`.

* **الوسم المستهدف:** `v8.3.0-P1-assets`

#### الخطوات الدقيقة:

1. **حذف `variants-configurator.js` غير المستخدم من `admin.html`:**

   * الملف المستهدف: `admin.html:158` (`<script src="js/variants-configurator.js"></script>`).

   * التحقق المسبق: تأكد عبر `grep -rn "OrbitVariantConfigurator" js/admin*.js` أن النتيجة `0`.

   * الإجراء: إزالة سطر `<script src="js/variants-configurator.js"></script>` من `admin.html` فقط (مع إبقاء الملف موجوداً لأنه مستخدم في `index.html` و`js/storefront-app.js`).

2. **التحميل الكسول (Lazy-Load) لملفّي الوضع المحلي في المتجر (`index.html:602, 604`):**

   * الملفان المستهدفان: `js/variants-admin-ui.js` (`21.2 KiB`) و`js/orders-returns-engine.js` (`30.9 KiB`) — يُستدعيان فقط كـ Fallback محلي في `js/boutique-core.js:195` و`js/boutique-core.js:645`.

   * **قاعدة CSP الحرجة:** ممنوع كتابة `<script>` سطري داخل `index.html`.

   * الإجراء:

     * إنشاء ملف صغير خارجي `js/local-preview-loader.js` (أقل من `1.5 KiB`) يصدّر `window.OrbitLocalPreviewLoader.ensureLoaded()` ويعيد `Promise` تحقن `<script src="js/variants-admin-ui.js?v=8.3.0">` و`<script src="js/orders-returns-engine.js?v=8.3.0">` ديناميكياً **فقط** عندما تكون `OrbitSupabase.isConfigured()` تساوي `false` (وضع المعاينة المحلية).

     * في `index.html:600-607`: استبدال سطري `variants-admin-ui.js` و`orders-returns-engine.js` بـ `<script src="js/local-preview-loader.js?v=8.3.0"></script>` (قبل `boutique-core.js` و`storefront-app.js`).

     * في `js/storefront-app.js` (عند بداية دالة التهيئة `init()` قبل قراءة/بناء بيانات المعاينة المحلية): إذا كان `!OrbitSupabase.isConfigured()` فانتظر `await window.OrbitLocalPreviewLoader.ensureLoaded()`.

     * **ضمان عدم الكسر:** في الوضع السحابي (`isConfigured() === true`) لن يُطلب الملفان إطلاقاً (0 طلبات شبكة لهما). وفي الوضع المحلي (`isConfigured() === false`) يُحمّلان تلقائياً قبل `init()` وتعمل جميع وظائف المعاينة المحلية والسلة والطلبات 100%.

3. **إضافة `defer` ووسم الإصدار `?v=8.3.0` وكاش HTTP في `_headers`:**

   * في `admin.html:154-165`: إضافة سمة `defer` لجميع وسوم `<script src="...">` الـ 11 (بعد إزالة `variants-configurator.js`) مع الحفاظ التام على ترتيبها التسلسلي (`lucide.min.js` → `store-profile.js` → ... → `admin-app.js`) وإضافة `?v=8.3.0` لملفات `js/*` و`assets/admin-styles.css`.

   * في `index.html`: إضافة `?v=8.3.0` لملفات `js/*` المحلية.

   * في `_headers` (بعد السطر 12): إضافة ترويسات كاش آمنة ومحدودة للأصول الثابتة فقط (**ممنوع** كاش `index.html` أو `admin.html` أو أي مسار API):

     ```
     /js/*
       Cache-Control: public, max-age=86400, stale-while-revalidate=604800
     
     /assets/*.css
       Cache-Control: public, max-age=86400, stale-while-revalidate=604800
     
     /assets/vendor/*
       Cache-Control: public, max-age=31536000, immutable
     
     ```

#### اختبارات المرحلة 1 الصارمة (`tests/test_v830_p1_assets_and_cache.sh`):

أنشئ السكربت التنفيذي `tests/test_v830_p1_assets_and_cache.sh` للتحقق الآلي من:

1. غياب `variants-configurator.js` من `admin.html` وبقاء `OrbitVariantConfigurator` يعمل في `index.html`.

2. غياب التحميل المباشر لـ `variants-admin-ui.js` و`orders-returns-engine.js` من `index.html` ووجود `js/local-preview-loader.js`.

3. وجود `defer` على جميع `<script>` في `admin.html` ووجود قواعد `Cache-Control` لـ `/js/*` و`/assets/*.css` و`/assets/vendor/*` في `_headers` دون كاش لـ `/*`.

4. اختبار Playwright حيّ على `index.html` في الوضع المحلي (يتحقق من تحميل `OrbitVariantsAdminUI` و`OrbitOrdersReturnsEngine` وظهور الكتالوج و0 أخطاء Console) وفي محاكاة الوضع السحابي (يتحقق من **0 طلبات شبكة** لـ `variants-admin-ui.js` و`orders-returns-engine.js`).

5. تشغيل **بوابة عدم الكسر الموحدة** كاملة (`audit_static_and_syntax.sh` + `test_contract_drift.py` + `test_v78_p3` + `test_v78_p4` + `test_v80_p6`).

#### إغلاق المرحلة 1 (Git + STOP):

```
/bin/bash tests/test_v830_p1_assets_and_cache.sh
git add admin.html index.html _headers js/local-preview-loader.js js/storefront-app.js tests/test_v830_p1_assets_and_cache.sh REMEDIATION_PLAN_v8_3_0_SPEED_AND_HARDENING.md
git commit -m "perf(v8.3.0-P1): lazy-load local preview scripts, drop unused admin script, add HTTP caching"
git tag -a v8.3.0-P1-assets -m "Phase 1 verified: assets isolation & HTTP caching"

```

> **STOP-Gate:** توقّف هنا، واعرض ملخص القياس قبل/بعد (حجم JS المحمّل في المتجر السحابي ولوحة التحكم ونتائج الاختبارات) وانتظر تأكيد المستخدم أو الانتقال لمحادثة جديدة لـ Phase 2.

### المرحلة 2 (Phase 2): مصغّرات الصور WebP (`360px`) وإصلاح LCP لصور البطل

* **الهدف:** تقليل استهلاك بيانات صور البطاقات والسلة بنسبة \~60–75% على شبكات الهاتف الليبية عبر توليد مصغّرة `360px WebP (≤ 30 KiB)` عند الرفع، وإزالة `loading="lazy"` عن صورة البطل النشطة في نمطي `Arch` و`Dive` مع تفعيل `fetchpriority="high"`.

* **المتطلب السابق:** وسم `v8.3.0-P1-assets`.

* **الوسم المستهدف:** `v8.3.0-P2-images-lcp`

#### الخطوات الدقيقة:

1. **إصلاح LCP لصور البطل في أنماط العرض الثلاثة (`index.html:343, 357, 379` + `js/storefront-app.js:59-135`):**

   * في `js/storefront-app.js` داخل دالة تطبيق نمط العرض (`applyTheme` أو موضع تحديث `vaImg` / `vcImg` / `vbImg`):

     * اضبط صورة البطل النشطة للنمط المختار (`Runway → vaImg`, `Arch → vcImg`, `Dive → vbImg`) بحيث تُزال عنها سمة `loading="lazy"` (`img.loading = 'eager'`) وتُضبط `img.setAttribute('fetchpriority', 'high')`.

     * أبقِ صورتَي النمطين غير النشطين على `loading="lazy"` و`fetchpriority="low"` حتى لا تُحمّل صور غير مرئية.

2. **توليد نسخة مصغّرة `360px WebP` عند الرفع (`js/boutique-core.js:780-814` + `js/supabase-client.js:1051`):**

   * في `js/boutique-core.js`: أضف دالة مساعدة غير كاسرة `compressImageWithThumb(file, opts)` تستدعي `compressImageToWebP` مرتين:

     1. النسخة الكاملة: `maxWidth: 1000`, `maxBytes: 120 * 1024`, `quality: 0.82`.

     2. النسخة المصغّرة: `maxWidth: 360`, `maxBytes: 30 * 1024`, `quality: 0.76`.

   * في `js/supabase-client.js` (`uploadProductImage`): دعم رفع النسخة المصغّرة اختيارياً بمسار `<objectPath_without_ext>_thumb.webp` (عند تمرير `opts.thumbBlob`) وإرجاع `{ url, thumbUrl }` مع إبقاء القيمة الراجعة متوافقة تماماً مع المستدعين الحاليين.

   * في `js/admin-app.js` (موضع رفع صور المنتج/المتغير): تمرير `thumbBlob` عند الرفع وحفظ `thumb` (اختياري) أو الاعتماد على النسخة الأصلية تلقائياً للمنتجات القديمة دون أي كسر.

3. **استخدام المصغّرة في بطاقات الكتالوج والسلة (`js/storefront-app.js:203, 692`):**

   * أضف دالة مساعدة نقية `getVariantThumbUrl(variant)` تعيد `variant.thumb || variant.img` (آمنة 100% للمنتجات القديمة التي لا تملك حقل `thumb`، وصفر `onerror=` سطرية!).

   * استخدم `getVariantThumbUrl(p.variants[0])` في بطاقة الكتالوج (`js/storefront-app.js:203`, `400×520`) و`it.thumb || it.img` في مصغّرة السلة (`js/storefront-app.js:692`, `44×44`) مع الإبقاء على `img` الكاملة في صفحة التفاصيل وصورة البطل (`800px`).

#### اختبارات المرحلة 2 الصارمة (`tests/test_v830_p2_images_and_lcp.sh`):

أنشئ `tests/test_v830_p2_images_and_lcp.sh` للتحقق من:

1. اختبار وحدة بـ Node.js يثبت أن `getVariantThumbUrl` يعيد `thumb` عند وجوده ويعيد `img` تلقائياً للصور القديمة (توافق خلفي 100%).

2. اختبار Playwright يبدّل بين الأنماط الثلاثة (`Runway` / `Arch` / `Dive`) ويتأكد في كل نمط أن صورة البطل النشطة تملك `fetchpriority="high"` ولا تملك `loading="lazy"`، وأن جميع الصور تظهر بأبعاد صالحة (`naturalWidth > 0`) مع `0` أخطاء Console.

3. تشغيل **بوابة عدم الكسر الموحدة** + `/bin/bash tests/test_v830_p1_assets_and_cache.sh`.

#### إغلاق المرحلة 2 (Git + STOP):

```
/bin/bash tests/test_v830_p2_images_and_lcp.sh
git add index.html js/boutique-core.js js/supabase-client.js js/admin-app.js js/storefront-app.js tests/test_v830_p2_images_and_lcp.sh REMEDIATION_PLAN_v8_3_0_SPEED_AND_HARDENING.md
git commit -m "perf(v8.3.0-P2): add 360px WebP thumbnails and dynamic Hero LCP priority"
git tag -a v8.3.0-P2-images-lcp -m "Phase 2 verified: image thumbnails & Hero LCP"

```

> **STOP-Gate:** توقّف هنا، واعرض نتائج الاختبارات وانتظر تأكيد المستخدم أو الانتقال لمحادثة جديدة لـ Phase 3.

### المرحلة 3 (Phase 3): العرض التدريجي للكتالوج (24/دفعة) وضبط `limit` الاستعلامات

* **الهدف:** منع تضخم DOM عند نمو الكتالوج في المتجر عبر عرض تدريجي (`24` منتجاً/دفعة مع زر «عرض المزيد»)، وإغلاق الاستعلام الوحيد المتبقي بلا `limit` صريح (`js/supabase-client.js:436-445`) ليصبح `39/39` استعلاماً مقيداً.

* **المتطلب السابق:** وسم `v8.3.0-P2-images-lcp`.

* **الوسم المستهدف:** `v8.3.0-P3-catalog-queries`

#### الخطوات الدقيقة:

1. **العرض التدريجي للكتالوج في `js/storefront-app.js:172-215`:**

   * أضف في كائن `state` ثابت الدفعة `CATALOG_PAGE_SIZE = 24` والمتغير `visibleLimit: 24`.

   * عند تغيير التصنيف (`state.cat`) أو البحث (`state.search`) أو المفضلة (`state.onlyFavs`)، أعد ضبط `state.visibleLimit = 24`.

   * داخل `renderCatalog()`: اعرض `items.slice(0, state.visibleLimit)` فقط، وإذا كان `items.length > state.visibleLimit` اعرض زر «عرض المزيد (متبقي X)» مربوطاً بـ `addEventListener('click', ...)` (صفر `onclick=` سطري!) يزيد `state.visibleLimit += 24` ويعيد الرسم بسلاسة.

   * اعرض حالة فارغة واضحة (Empty State) مع زر «إعادة ضبط الفلاتر» عند `items.length === 0`.

2. **إضافة `limit: '20'` لاستعلام `restaurant_staff` (`js/supabase-client.js:436-445`):**

   * في دالة `verifyStaffRole` (`js/supabase-client.js:436-445`) أضف `limit: '20'` داخل كائن `staffQuery`.

   * تأكد برمجياً أن جميع استعلامات `select:` الـ 39 في `js/supabase-client.js` تحتوي `limit` صريحاً (`39/39`).

#### اختبارات المرحلة 3 الصارمة (`tests/test_v830_p3_catalog_and_queries.sh`):

أنشئ `tests/test_v830_p3_catalog_and_queries.sh` للتحقق من:

1. فحص Python آلي على `js/supabase-client.js` يؤكد: `0` استعلامات `select('*')` و`0` استعلامات `select:` بلا `limit` (`39/39 PASS`).

2. اختبار Playwright يحقن `60` منتجاً تجريبياً في المتجر المحلي ويتحقق من:

   * العرض الابتدائي يعرض `24` بطاقة بالضبط + زر «عرض المزيد».

   * النقر الأول يعرض `48` بطاقة، والثاني يعرض `60` بطاقة ويخفي الزر.

   * تغيير البحث أو التصنيف يعيد الدفعة إلى `24` ويعرض Empty State عند عدم وجود نتائج.

3. تشغيل **بوابة عدم الكسر الموحدة** + اختبارات P1 وP2.

#### إغلاق المرحلة 3 (Git + STOP):

```
/bin/bash tests/test_v830_p3_catalog_and_queries.sh
git add js/storefront-app.js js/supabase-client.js tests/test_v830_p3_catalog_and_queries.sh REMEDIATION_PLAN_v8_3_0_SPEED_AND_HARDENING.md
git commit -m "perf(v8.3.0-P3): progressive 24-item catalog rendering and explicit staffQuery limit"
git tag -a v8.3.0-P3-catalog-queries -m "Phase 3 verified: catalog pagination & 39/39 bounded queries"

```

> **STOP-Gate:** توقّف هنا، واعرض نتائج الاختبارات وانتظر تأكيد المستخدم أو الانتقال لمحادثة جديدة لـ Phase 4.

### المرحلة 4 (Phase 4): قوالب Skeleton لشاشات ERP + تحصين وضع PIN وCSP + الدمج النهائي

* **الهدف:** إزالة الشاشات البيضاء أثناء تحميل تبويبات ERP والتقارير المالية، إضافة تحذير إنتاج واضح لوضع PIN المحلي، وتوثيق سياسة CORS لـ `telegram-notify`، ثم تنفيذ بوابة الإطلاق النهائية والدمج في `main`.

* **المتطلب السابق:** وسم `v8.3.0-P3-catalog-queries`.

* **الوسم المستهدف:** `v8.3.0-release`

#### الخطوات الدقيقة:

1. **قوالب Skeleton وحالات Empty/Error في `js/admin-erp-ops.js` و`js/admin-reports.js`:**

   * أضف فئات CSS خفيفة للـ Skeleton في `assets/admin-styles.css` (`.erp-skeleton-row`, `.erp-skeleton-kpi` مع `prefers-reduced-motion`).

   * أضف دالة مساعدة مشتركة `renderErpLoadingSkeleton(container, title, rows)` تعرض هيكلاً مطابقاً لتخطيط البطاقات والجداول أثناء استدعاءات `fetchSuppliers`, `fetchPurchaseInvoices`, `fetchStockMovements`, `fetchTreasuries`, `getTrialBalance`, `getIncomeStatement`, `getBalanceSheet`, `runExactReconciliationAudit` مع حالة خطأ قابلة لإعادة المحاولة (Retry button عبر `addEventListener`).

2. **تحصين وضع المعاينة المحلية بـ PIN (`js/admin-app.js:824-840`):**

   * عند فتح لوحة التحكم بوضع PIN المحلي (`!Supabase.isConfigured()`) على نطاق غير محلي (ليس `localhost` ولا `127.0.0.1` ولا `file:`)، أظهر شريط تنبيه بارز غير قابل للإخفاء ينبّه المالك أن اللوحة تعمل بوضع المعاينة المحلية وأن عليه ربط مفاتيح Supabase للإنتاج.

3. **تقليل الأنماط السطرية الثابتة في `admin.html` نحو تقوية CSP مستقبلاً:**

   * انقل الأنماط السطرية الثابتة المتكررة في `admin.html` إلى فئات في `assets/admin-styles.css` (مع إبقاء `style-src 'self' 'unsafe-inline'` مؤقتاً فقط إذا بقيت أنماط ديناميكية بـ JS لتفادي أي كسر بصري، وتوثيق القائمة المتبقية بوضوح).

4. **اختبارات المرحلة 4 الصارمة + المصفوفة الشاملة (`tests/test_v830_p4_ux_and_security.sh`):**

   * التحقق من وجود Skeleton في `js/admin-erp-ops.js` و`js/admin-reports.js` و`assets/admin-styles.css`.

   * اختبار Playwright للوحة التحكم: فتح تبويبات المشتريات والمخزون والخزائن والتقارير المالية بلا أخطاء Console، والتحقق من ظهور تنبيه وضع PIN عند محاكاة نطاق إنتاج، والتحقق من تقييد الكاشير (`CASHIER_ALLOWED_TABS`).

   * تشغيل **جميع اختبارات المشروع**:

     ```
     /bin/bash tests/test_v830_p1_assets_and_cache.sh
     /bin/bash tests/test_v830_p2_images_and_lcp.sh
     /bin/bash tests/test_v830_p3_catalog_and_queries.sh
     /bin/bash tests/test_v830_p4_ux_and_security.sh
     /bin/bash tests/audit_static_and_syntax.sh
     python3 tests/test_contract_drift.py
     node tests/test_v78_p3_write_proposals.mjs
     /bin/bash tests/test_v78_p4_ui_and_csp.sh
     /bin/bash tests/test_v80_p6_ui_and_contract.sh
     /bin/bash tests/test_v821_p0_regression.sh
     /bin/bash tests/test_v821_p1_regression.sh
     /bin/bash tests/test_v821_p2_regression.sh
     
     ```

#### إغلاق المرحلة 4 والدمج النهائي في `main`:

```
git add assets/admin-styles.css admin.html js/admin-erp-ops.js js/admin-reports.js js/admin-app.js tests/test_v830_p4_ux_and_security.sh REMEDIATION_PLAN_v8_3_0_SPEED_AND_HARDENING.md
git commit -m "feat(v8.3.0-P4): ERP skeleton loading UX and production PIN guard"
git tag -a v8.3.0-P4-ux-security -m "Phase 4 verified: ERP skeletons & security UX"

# الدمج الآمن في main بعد نجاح 100% من الاختبارات
git checkout main
git merge --no-ff perf/v8.3.0-speed-and-hardening -m "Merge perf/v8.3.0-speed-and-hardening into main (v8.3.0-release)"
git tag -a v8.3.0-release -m "Orbit Boutique Women v8.3.0 — Speed Engineer & Hardening Release"

```

## 5. برومبتات جاهزة للتنفيذ المستقل في محادثة جديدة (Plug-and-Play Agent Prompts)

> **طريقة الاستخدام:** افتح محادثة جديدة، أرفق حزمة المشروع المحدّثة + ملف `REMEDIATION_PLAN_v8_3_0_SPEED_AND_HARDENING.md`، ثم انسخ البرومبت الخاص بالمرحلة المطلوبة كما هو:

### برومبت تنفيذ المرحلة 1 (`Phase 1 — Assets & Caching`)

```
أنت مهندس برمجيات أول ومهندس أداء (speed-engineer) تعمل على مشروع Orbit Boutique Women المرفق.
المهمة: نفّذ **المرحلة 1 فقط (Phase 1)** من ملف الخطة المرفق `REMEDIATION_PLAN_v8_3_0_SPEED_AND_HARDENING.md`.

القواعد الإلزامية:
1. اقرأ ملف الخطة بالكامل أولاً وتحقّق من `git status` و`git branch` و`git tag`. إن لم يكن فرع `perf/v8.3.0-speed-and-hardening` موجوداً، أنشئه من `main` وضع وسم `v8.3.0-P0-baseline` أولاً.
2. نفّذ خطوات Phase 1 حرفياً وبجراحة دقيقة: حذف `variants-configurator.js` من `admin.html`، إنشاء `js/local-preview-loader.js` (بلا أي inline script)، إضافة `defer` و`?v=8.3.0`، وإضافة كاش `/js/*` و`/assets/*.css` و`/assets/vendor/*` في `_headers`.
3. أنشئ وشغّل اختبار `tests/test_v830_p1_assets_and_cache.sh` ثم شغّل كامل بوابة عدم الكسر الموحدة (`audit_static_and_syntax.sh`، `test_contract_drift.py`، `test_v78_p3`، `test_v78_p4`، `test_v80_p6`). يُمنع عمل Commit قبل نجاح 100% من الاختبارات.
4. حدّث جدول Progress Ledger في الخطة لحالة Phase 1، ثم نفّذ `git commit` ووسم `v8.3.0-P1-assets`.
5. **STOP-Gate:** لا تبدأ Phase 2 إطلاقاً. سلّمني تقريراً موجزاً يتضمن: مخرجات الاختبارات الفعلية، الفرق في حجم JS قبل/بعد، و`git log -n 2 --decorate`.

```

### برومبت تنفيذ المرحلة 2 (`Phase 2 — Images & Hero LCP`)

```
أنت مهندس برمجيات أول ومهندس أداء (speed-engineer) تعمل على مشروع Orbit Boutique Women المرفق.
المهمة: نفّذ **المرحلة 2 فقط (Phase 2)** من ملف الخطة المرفق `REMEDIATION_PLAN_v8_3_0_SPEED_AND_HARDENING.md`.

القواعد الإلزامية:
1. تحقّق أولاً من وجود الوسم السابق `v8.3.0-P1-assets` ومن أنك على فرع `perf/v8.3.0-speed-and-hardening` وأن `git status` نظيف. إذا لم يوجد الوسم توقّف وأبلغني فوراً.
2. نفّذ خطوات Phase 2 بدقة: ضبط `fetchpriority="high"` وإزالة `loading="lazy"` ديناميكياً عن صورة البطل النشطة في أنماط Runway/Arch/Dive، وإضافة `compressImageWithThumb` (`360px WebP ≤ 30 KiB`) مع توافق خلفي 100% للصور القديمة و`0` معالجات `onerror=` سطرية.
3. أنشئ وشغّل `tests/test_v830_p2_images_and_lcp.sh` + `tests/test_v830_p1_assets_and_cache.sh` + كامل بوابة عدم الكسر الموحدة.
4. حدّث جدول Progress Ledger، ثم نفّذ `git commit` ووسم `v8.3.0-P2-images-lcp`.
5. **STOP-Gate:** لا تبدأ Phase 3. سلّمني ملخص الأدلة ومخرجات الاختبارات و`git log -n 2 --decorate`.

```

### برومبت تنفيذ المرحلة 3 (`Phase 3 — Progressive Catalog & Query Limits`)

```
أنت مهندس برمجيات أول ومهندس أداء (speed-engineer) تعمل على مشروع Orbit Boutique Women المرفق.
المهمة: نفّذ **المرحلة 3 فقط (Phase 3)** من ملف الخطة المرفق `REMEDIATION_PLAN_v8_3_0_SPEED_AND_HARDENING.md`.

القواعد الإلزامية:
1. تحقّق أولاً من وجود الوسم السابق `v8.3.0-P2-images-lcp` ومن أنك على فرع `perf/v8.3.0-speed-and-hardening` وأن `git status` نظيف.
2. نفّذ خطوات Phase 3 بدقة: إضافة العرض التدريجي للكتالوج (`24` منتجاً/دفعة + زر «عرض المزيد» + Empty State عبر `addEventListener`) في `js/storefront-app.js:172-215`، وإضافة `limit: '20'` إلى `staffQuery` في `js/supabase-client.js:436-445`.
3. أنشئ وشغّل `tests/test_v830_p3_catalog_and_queries.sh` + اختبارات P1 وP2 + كامل بوابة عدم الكسر الموحدة، وتأكد أن `39/39` استعلام `select:` في `supabase-client.js` محدد بـ `limit`.
4. حدّث جدول Progress Ledger، ثم نفّذ `git commit` ووسم `v8.3.0-P3-catalog-queries`.
5. **STOP-Gate:** لا تبدأ Phase 4. سلّمني ملخص الأدلة ومخرجات الاختبارات و`git log -n 2 --decorate`.

```

### برومبت تنفيذ المرحلة 4 والإطلاق (`Phase 4 — ERP Skeletons, Security UX & Merge`)

```
أنت مهندس برمجيات أول ومهندس أداء (speed-engineer) تعمل على مشروع Orbit Boutique Women المرفق.
المهمة: نفّذ **المرحلة 4 والإطلاق النهائي (Phase 4)** من ملف الخطة المرفق `REMEDIATION_PLAN_v8_3_0_SPEED_AND_HARDENING.md`.

القواعد الإلزامية:
1. تحقّق أولاً من وجود الوسم السابق `v8.3.0-P3-catalog-queries` ومن أنك على فرع `perf/v8.3.0-speed-and-hardening` وأن `git status` نظيف.
2. نفّذ خطوات Phase 4 بدقة: قوالب Skeleton وحالات Empty/Error في `js/admin-erp-ops.js` و`js/admin-reports.js` و`assets/admin-styles.css`، وشريط التحذير الإنتاجي لوضع PIN المحلي في `js/admin-app.js:824-840`.
3. أنشئ وشغّل `tests/test_v830_p4_ux_and_security.sh` ثم شغّل **مصفوفة الاختبارات الشاملة** (جميع اختبارات `v830` الأربعة + `audit_static_and_syntax.sh` + `test_contract_drift.py` + `test_v78_*` + `test_v80_p6` + `test_v821_p0/p1/p2` إن توفر PG 15).
4. حدّث جدول Progress Ledger، نفّذ `git commit` ووسم `v8.3.0-P4-ux-security`، ثم ادمج الفرع في `main` بـ `--no-ff` وضع الوسم النهائي `v8.3.0-release`.
5. سلّمني تقرير الإطلاق النهائي متضمناً نتائج جميع الاختبارات و`git log -n 5 --decorate`.

```