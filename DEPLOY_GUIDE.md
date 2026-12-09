# دليل النشر والتشغيل الإنتاجي — أوربت بوتيك النسائي (Orbit Suite v4.0.0-hardened-production)

يغطي هذا الدليل خطوات رفع وتشغيل منظومة **Orbit Boutique Women ERP v4.0.0** في بيئة الإنتاج بأمان كامل (Supabase Free/Pro + Edge Functions + Cloudflare Pages)، وبامتثال تام لمعايير **IFRS / IAS 2**، ودقة **الدينار الليبي (3 خانات عشرية — `0.001` د.ل)**، وسياسة **CSP** بدون أي مكتبات خارجية (0 External CDN).

---

## 1. إعداد قاعدة البيانات على Supabase (الترتيب الإلزامي — 34 ملفاً حسب `PROGRESS.json`)

من لوحة تحكم مشروعك في **Supabase -> SQL Editor**، نفّذ الملفات التالية **بالترتيب الدقيق** دون تجاوز أي ملف:

1. `supabase/core.sql`
2. `supabase/store.sql`
3. `supabase/migrations/001_odoo_variants_and_audit.sql`
4. `supabase/migrations/002_auto_ean13_barcode.sql`
5. `supabase/migrations/003_orders_stock_returns_odoo.sql`
6. `supabase/migrations/004_security_and_constraints_fix.sql`
7. `supabase/migrations/005_accounting_core_ifrs.sql`
8. `supabase/migrations/006_purchases_opening_ias2.sql`
9. `supabase/migrations/007_sales_returns_posting.sql`
10. `supabase/migrations/008_financial_reports.sql`
11. `supabase/migrations/009_security_and_cancel_hardening.sql` *(تحصين إلغاء الطلبات، قفل صلاحيات الكاشير، ومنع Deadlock)*
12. `supabase/migrations/010_accounting_deposits_cod_fiscal.sql` *(الدينار الليبي 3 خانات عشرية `NUMERIC(15,3)`، العربون `2120`، فشل التوصيل، إقفال السنة `3200`، مسحوبات المالك `3300`، والمصارف الليبية `1121`–`1123`)*
13. `supabase/migrations/011_admin_cloud_columns.sql` *(أعمدة مظهر المتجر وبيانات التواصل على `restaurants` وسياسات تحديث المدير)*
14. `supabase/migrations/012_performance_indexes_and_bundle_rpc.sql` *(7 فهارس مركّبة وتغطية، حزمة المتجر `get_storefront_bundle`، التتبّع الآمن `track_order_public`، وترقيم الأستاذ العام)*
15. `supabase/migrations/013_fix_reserved_qty_lifecycle.sql` .. `026_v71_accounting_security_hotfix.sql` *(وفق الترتيب الدقيق في مصفوفة `sql_migration_order` داخل `PROGRESS.json`)*
16. `supabase/migrations/027_v72_redteam_hardening.sql` *(تحصينات `v7.2.0-hardened-release`: RLS الموظفين، منع حلقة المرتجع لفشل التوصيل، استرداد العربون `GL 2120`، قفل تسوية COD وتكاليف الكاشير وتعديل المخزون/المصاريف، وتقرير Z-Report غير الرجعي)*
17. `supabase/migrations/028_v73_redteam_remediation.sql` *(تحصينات `v7.3.0`: حراسة القيود المعكوسة، عزل rate-limit، وتكامل إشعارات تيليغرام)*
18. `supabase/migrations/029_v74_audit_remediation.sql` *(تحصينات `v7.4.0`: دوال المناديب `create_courier`/`assign_courier`، توحيد حالة `delivery_failed`، حراسة الأصناف الديناميكية، ومفتاح عدم التكرار `idempotency_key`)*
19. `supabase/migrations/030_v75_p0_guards_and_cod.sql` *(تحصينات `v7.5.0` P0: منع التعديل/الحذف المباشر عبر PostgREST على الطلبات والمخزون وتوحيد حساب عهدة COD)*
20. `supabase/migrations/031_v75_p1_rls_and_ratelimit.sql` *(تحصينات `v7.5.0` P1: فك تعيين المندوب `assign_courier(NULL)`، سحب صلاحية `restaurants.owner_id` ودالة `resolve_my_restaurant_role`، تقييد القراءة العامة بالمتاجر النشطة، وعزل بصمة rate-limit)*
21. `supabase/migrations/032_v75_p2_integrity_and_cleanup.sql` *(تحصينات `v7.5.0` P2: مزامنة `delivery_assignments` عند فشل التوصيل ومنع شراء الأصناف الديناميكية `is_dynamic`)*

> **تنبيه معماري:** لا تقم بتشغيل أي ملف أرشيفي قديم داخل `supabase/_deprecated/`.

---

## 2. إنشاء حسابات المستخدمين والصلاحيات (Auth + RBAC)

1. من **Supabase -> Authentication -> Users** أنشئ حساب المالك (مثلاً `owner@orbitboutique.ly`) وحسابات المدير/الكاشير عند الحاجة.
2. أنشئ سجل المتجر في جدول `public.restaurants` واحفظ معرّفه `restaurant_id` (UUID) و`slug` (مثلاً `orbit-women`).
3. اربط كل مستخدم بدوره داخل `public.restaurant_staff`:
   - `owner`: كامل الصلاحيات (الإعدادات، دليل الحسابات، القوائم المالية، المشتريات، العكس المحاسبي، إقفال الفترات، مسحوبات ورأس المال).
   - `manager`: إدارة الكتالوج، الكوبونات، المظهر، المشتريات، الجرد، التسويات، والقوائم المالية.
   - `cashier`: متابعة الطلبات والطباعة وتسجيل العربون (محجوب برمجياً وداخل RLS عن التقارير المالية وإعدادات المحاسبة الحساسة).
4. **حماية التكلفة وبيانات الزبائن للزوار (`anon`):** تضمن الترحيلات `004` و`009` و`012` سحب صلاحية `SELECT` على عمودي `cost_price` و`moving_avg_cost` في `product_variants` من دور `anon`، وتقديم كتالوج المتجر عبر `get_storefront_bundle` وتتبّع الطلبات عبر `track_order_public` دون تسريب أي بيانات شخصية (`PII`) أو تكاليف.

---

## 3. تفعيل إشعارات تليجرام الخلفية الآمنة (Server-Side Only)

واجهة الزبون لا تحتوي على أي توكن أو رابط تليجرام. يتم الإشعار خلفياً بالكامل عبر Supabase Edge Function:

1. انشر الدالة `supabase/functions/telegram-notify/index.ts`:
   ```bash
   supabase functions deploy telegram-notify --no-verify-jwt
   ```
2. اضبط المتغيرات السرية (Secrets) في Supabase:
   ```bash
   supabase secrets set TELEGRAM_BOT_TOKEN="<bot_token>"
   supabase secrets set TELEGRAM_CHAT_ID="<chat_id>"
   supabase secrets set WEBHOOK_SECRET="<random_64_char_secret>"
   ```
3. من **Supabase -> Database -> Webhooks** أنشئ Webhook على جدول `public.orders` عند حدث `INSERT` يوجّه الطلب إلى رابط دالة `telegram-notify` مع الترويسة الإلزامية:
   - `x-webhook-secret: <random_64_char_secret>`

---

## 4. النشر على Cloudflare Pages وتفعيل CSP وحماية WAF

1. ارفع مجلد المشروع كاملاً (`index.html`, `admin.html`, `_headers`, `assets/`, `js/`) إلى **Cloudflare Pages** (بناء ثابت بدون خطوة Build).
2. يفرض ملف `_headers` تلقائياً:
   - `Content-Security-Policy` صارم (`script-src 'self' https://*.supabase.co` مع 0 CDN خارجي و0 سكربت مضمّن).
   - `X-Content-Type-Options: nosniff` و`X-Frame-Options: DENY` و`Referrer-Policy`.
3. لحماية طبقة الحافة من هجمات التخمين والضغط، أنشئ قاعدة في **Cloudflare → Security → WAF → Rate limiting rules**:
   - **When incoming requests match:** `URI Path contains /rest/v1/rpc/create_odoo_store_order` OR `URI Path contains /rest/v1/rpc/track_order_public`
   - **Characteristics:** `IP` — **Rate:** `20 requests per 1 minute` → **Action:** `Block` لمدة 60 ثانية.
4. افتح `admin.html` -> تبويب **الربط السحابي والأمان**، أدخل `Supabase Project URL` و`Supabase Anon Key` و`Restaurant ID (UUID)` و`Store Slug` ثم اضغط **حفظ الإعدادات واختبار الاتصال**.

---

## 5. منع إيقاف Supabase المجاني بعد 7 أيام خمول وميزانية الأداء (`speed-engineer`)

تُوقف خطة Supabase المجانية المشروع تلقائياً بعد 7 أيام دون نشاط قاعدة بيانات. لمنع التوقف تماماً مع استهلاك شبه صفري من حصة الـ 5GB Egress، أضف ملف `.github/workflows/supabase-keepalive.yml`:

```yaml
name: Supabase Free-Tier Keepalive
on:
  schedule:
    - cron: '0 6 */4 * *' # كل 4 أيام الساعة 6 صباحاً UTC
  workflow_dispatch:
jobs:
  ping:
    runs-on: ubuntu-latest
    steps:
      - name: Ping lightweight storefront RPC
        run: |
          curl -fsS -X POST "${{ secrets.SUPABASE_URL }}/rest/v1/rpc/get_storefront_bundle" \
            -H "apikey: ${{ secrets.SUPABASE_ANON_KEY }}" \
            -H "Content-Type: application/json" \
            -d '{"p_restaurant_ref": null}' > /dev/null
```

### ميزانية الأداء والـ Egress على الخطة المجانية
- **حزمة المتجر الموحّدة (`get_storefront_bundle`)**: تخفض طلبات التحميل الأولية من 9 طلبات إلى طلب واحد فقط.
- **التخزين المؤقت الذكي (`SWR Cache` 10 دقائق)**: يمنع إعادة تنزيل الكتالوج عند كل تصفح أو تحديث صفحة.
- **ضغط الصور إلى WebP من المتصفح (`OrbitMedia.compressToWebP`)**: يخفض حجم صور الهواتف من ~3MB إلى ~90KB قبل الرفع (توفير >95% من حصة 5GB Egress).
- **فهارس التغطية والترقيم (`012`)**: 7 فهارس مركّبة تمنع Full Table Scan على `journal_lines` و`stock_movements` و`orders`، مع ترقيم الطلبات (20/صفحة) والأستاذ العام (`get_general_ledger_paginated`).

---

## 6. قائمة فحص أول يوم تشغيل (Go-Live Checklist)

1. **الأرصدة الافتتاحية (بدقة `0.000` د.ل):** من تبويب **المشتريات والموردون -> بضاعة أول المدة** سجّل رصيد الصندوق والمصارف الليبية (`1121`–`1123`) وبضاعة أول المدة بالتكلفة الفعلية.
2. **العمليات اليومية:**
   - استلام المشتريات عبر **المشتريات والموردون** (تحديث `IAS 2` المتوسط المتحرك آلياً).
   - تسجيل العربون (`2120`)، ترحيل الطلبات، طباعة فاتورة 80mm (`INV-YYYY`) أو A4 أو سند تسليم المندوب، ومعالجة فشل التوصيل أو المرتجعات.
   - إغلاق اليوم (`Z-Report`) من تبويب **الملخص والأرباح**.
3. **الرقابة الشهرية والسنوية:** من تبويب **التقارير المالية (IFRS)** راجع **ميزان المراجعة** (`متوازن ✓`)، **الميزانية العمومية** (`متوازنة ✓`)، **المطابقة الثلاثية** (فرق `0.000`)، و**دفتر اليومية والعكس** و**إقفال الفترات والسنة (`3200`)**.

---

## 7. تشغيل جناح الاختبارات الآلية محلياً (`tests/`)

```bash
bash --norc tests/audit_static_and_syntax.sh
bash --norc tests/test_pg15_full_erp.sh
python3 tests/test_playwright_v4_e2e.py
```
