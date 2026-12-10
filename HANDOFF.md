# HANDOFF — Orbit Boutique Women ERP (`v8.5.0-P1`)

- **آخر وسم Git معتمد**: `v8.5.0-P1` (الفرع: `feat/v8.5-p1-accounting-cashflow`، الأساس: `v8.4.1-audit-baseline`)
- **الخطة المعتمدة**: `REMEDIATION_PLAN_v8_5_AUDIT.md` (4 مراحل مع خريطة 8 تبويبات صفر-دفن وتصميم جوال `390×844` احترافي 100%)
- **الحالة الحالية**: **Phase 1 مكتملة ومُتحقق منها 100% — عند بوابة التوقف (STOP Gate) بانتظار اعتماد الانتقال إلى Phase 2**

## ما تم تنفيذه والتحقق منه في Phase 1 (`v8.5.0-P1`)
1. **الهجرة `supabase/migrations/056_v85_p1_ias2_recon_and_cashflow.sql`** (Idempotent):
   - **AUD-01 (P0)**: إزالة ازدواج احتساب `pv.reserved_qty` في `get_reconciliation_report` وتقييم الطلبات المعلقة بـ `unit_cost_snapshot` (`NUMERIC(18,6)`) مع إعادة إنشاء `v_ai_order_items`.
   - **AUD-02 (P0)**: إعادة حساب `moving_avg_cost` في `set_order_status` عند إلغاء أي طلب معلق وفق `unit_cost_snapshot` لمنع أي تضخم مخزني أو أرباح وهمية بعد تغير سعر الشراء.
   - **AUD-11 (P2)**: تشديد `guard_variant_stock_direct_write` لمنع تعديل `cost_price` مباشرة إلى جانب `moving_avg_cost` و`stock_qty` و`reserved_qty`.
   - **AUD-06 (P1)**: إضافة RPC `get_cash_flow_statement(p_restaurant_id, p_from_date, p_to_date)` وفق معيار `IAS 7` بمطابقة `0.000` د.ل وقفل RBAC للمالك والمدير فقط.
2. **الواجهة والعميل**:
   - `js/supabase-client.js`: إضافة وتصدير `getCashFlowStatement`.
   - `js/admin-reports.js`: إضافة تبويب **التدفقات النقدية (IAS 7)** مع عرض الأقسام الثلاثة (تشغيلي/استثماري/تمويلي) وتصدير CSV.
3. **الاختبارات والتحقق**:
   - `tests/test_v85_p1_accounting_cashflow.sh`: نجاح 100% على PostgreSQL 15 حي (56 هجرة + إعادة تشغيل `056` + `AUD-01` + `AUD-02a/b` + `AUD-06` + `AUD-11`).
   - `tests/test_contract_drift.py`: `0` انحرافات عبر جميع الـ RPCs والـ 58 ملف SQL.
   - فحص صياغة JS (`node --check js/*.js`): نجاح 100%.

## الخطوة التالية عند فتح محادثة جديدة
- اقرأ `REMEDIATION_PLAN_v8_5_AUDIT.md` و`PROGRESS.json` ثم ابدأ **Phase 2 (`feat/v8.5-p2-audit-drafts-credit-note`)**:
  - هجرة `057_v85_p2_audit_drafts_credit_note.sql` لإغلاق `AUD-04` (سجل التدقيق الشامل + IP/Device)، `AUD-05` (المسودات `draft` ومنع حذف الطلبات غير المرحّلة)، و`AUD-10` (إشعار دائن كامل للفاتورة المرحّلة).
