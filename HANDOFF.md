# HANDOFF — Orbit Boutique Women ERP (`v8.5.0-P4` / `v8.5.0-release`)

- **آخر وسم Git معتمد**: `v8.5.0-P4` (الفرع: `feat/v8.5-p4-cloud-backup-excel-pdf`، السوابق: `v8.5.0-P3`، `v8.5.0-P2`، `v8.5.0-P1`، الأساس: `v8.4.1-audit-baseline`)
- **الخطة المعتمدة**: `REMEDIATION_PLAN_v8_5_AUDIT.md` — **جميع المراحل الأربعة (Phase 1..4) مكتملة ومُتحقق منها 100%**
- **العملة والدقة**: الدينار الليبي (`LYD`) بدقة `3` خانات عشرية (`0.001`)

## ما تم تنفيذه والتحقق منه في Phase 4 (`v8.5.0-P4`)
1. **`AUD-03 (P0)` — النسخ الاحتياطي والاستعادة السحابية الحقيقية (`supabase/migrations/058_v85_p4_cloud_backup_restore.sql`)**:
   - جدول `public.cloud_backup_snapshots` محمي بـ RLS وصلاحية المالك فقط ومعزول بـ `restaurant_id`.
   - دالة RPC `export_restaurant_cloud_backup(p_restaurant_id)`: بصلاحية المالك فقط (`FORBIDDEN_OWNER_ONLY`)، تصدّر لقطة JSONB كاملة معزولة بـ `restaurant_id` مع `schema_version = '8.5.0'` وبصمة `SHA-256` حقيقية وتوثّق حدث `BACKUP_EXPORT` في `audit_logs`.
   - دالة RPC `restore_restaurant_cloud_backup(p_restaurant_id, p_backup_payload, p_expected_sha256)`: استعادة ذرية تتحقق من صلاحية المالك، وتطابق `schema_version` و`restaurant_id` (رفض `CROSS_TENANT_BACKUP_FORBIDDEN`)، وتطابق `SHA-256` (رفض `BACKUP_CHECKSUM_MISMATCH`)، وحظر أي `data:image/` Base64 (`BASE64_IMAGE_FORBIDDEN`)، ثم تشغّل تلقائياً `run_exact_reconciliation_audit()` وتوثّق `BACKUP_RESTORE` في `audit_logs`.
   - ربط كامل في `js/supabase-client.js` وبطاقة النسخ الاحتياطي السحابي في `js/admin-app.js`.
2. **`AUD-08 (P1)` — تصدير `.xlsx` حقيقي محلي بلا CDN ومعالج استيراد `Dry-Run` (`js/xlsx-local-engine.js`)**:
   - محرك OOXML `.xlsx` محلي 100% متوافق مع Strict CSP، يولّد أوراق عمل بـ `rightToLeft="1"` (RTL أصيل)، ورؤوس مجمّدة (`state="frozen"`), وتنسيق `#,##0.000` للدينار الليبي (`LYD`)، مع حماية ضد حقن الصيغ.
   - أزرار تصدير Excel (`.xlsx`) في القوائم المالية (`js/admin-reports.js`) والكتالوج والموردين وقوالب الاستيراد (`js/admin-app.js`).
   - معالج استيراد Excel/CSV مع معاينة `Dry-Run` وتقرير أخطاء تفصيلي لكل صف قبل الاعتماد.
3. **`AUD-09 (P1)` — ترقية QR V8-L وتضمين `Readex Pro` وتحسين طباعة/تصدير PDF**:
   - ترقية مولّد QR المحلي في `js/orders-returns-engine.js` من V3-L (53 بايت) إلى **V8-L (`49×49`، سعة `192` بايت >= 150 بايت)** مع BCH Version Info وتداخل كتل Reed-Solomon القياسي.
   - تضمين خط `Readex Pro` المحلي (`@font-face`) وقواعد منع قص الجداول (`table-header-group` و`break-inside: avoid`) في قالب A4 (`js/orders-returns-engine.js`) و`assets/admin-styles.css`، مع زر مشاركة ملخص التقرير عبر واتساب.

## أدلة التحقق النهائية (Zero Regression)
- `node --check js/*.js`: نجاح 100% عبر جميع ملفات JS.
- `python3 tests/test_contract_drift.py`: `0` انحرافات (`94/94` RPC و`44/44` select عبر 60 ملف SQL على PostgreSQL 15 حي).
- `python3 tests/test_v85_p4_cloud_backup_excel_pdf.py`: نجاح 100% (`AUD-03` على PG15 حي + إعادة تشغيل 058 + مطابقة `0.000`، `AUD-08` فحص OOXML `.xlsx` + Dry-Run، `AUD-09` فحص QR V8-L 163B/192B + Readex Pro A4).
- `python3 tests/test_v85_p3_ux_8tabs_mobile.py`: نجاح 100% على Playwright Chromium (`1440×900` و`390×844`، 8/8 تبويبات، `0` أخطاء Console، `0` تجاوز عرضي).
