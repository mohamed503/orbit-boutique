# HANDOFF — Orbit Boutique Women ERP (`v8.5.0-P2`)

- **آخر وسم Git معتمد**: `v8.5.0-P2` (الفرع: `feat/v8.5-p2-audit-drafts-credit-note`، السابق: `v8.5.0-P1`، الأساس: `v8.4.1-audit-baseline`)
- **الخطة المعتمدة**: `REMEDIATION_PLAN_v8_5_AUDIT.md` (4 مراحل مع خريطة 8 تبويبات صفر-دفن وتصميم جوال `390×844` احترافي 100%)
- **الحالة الحالية**: **Phase 1 وPhase 2 مكتملتان ومُتحقق منهما 100% — عند بوابة التوقف (STOP Gate) بانتظار اعتماد الانتقال إلى Phase 3**

## ما تم تنفيذه والتحقق منه في Phase 2 (`v8.5.0-P2`)
1. **الهجرة `supabase/migrations/057_v85_p2_audit_drafts_credit_note.sql`** (Idempotent):
   - **AUD-04 (P1) — سجل التدقيق الشامل غير القابل للتعديل (`Append-Only`)**:
     - توسيع جدول `public.audit_logs` بأعمدة `ip_address` و`user_agent` و`session_id` وتوسيع قيد `audit_logs_action_check` ليشمل كافة الإجراءات الدلالية (`POST`, `CANCEL`, `REVERSE`, `DEPOSIT`, `DEPOSIT_REFUND`, `TRANSFER`, `ROLE_CHANGE`, `SETTINGS_UPDATE`, `CREDIT_NOTE`, `DRAFT_CREATE`, `DRAFT_CONFIRM`, `DRAFT_DELETE`, `BACKUP_EXPORT`, `BACKUP_RESTORE`).
     - إنشاء الدالة الداخلية `public._write_audit_log(...)` والمشغّل العام `public.trg_fn_audit_table_changes()` مع تنقيح (Redaction) أي حقول حساسة على `restaurants`، وربطه على الجداول الـ 7 (`orders`, `journal_entries`, `treasury_transfers`, `courier_settlements`, `restaurant_staff`, `restaurants`, `products`).
   - **AUD-05 (P1) — دورة المسودات (`Draft`) ومنع فجوات التسلسل**:
     - إضافة حالة `'draft'` إلى `orders_status_check`، وجعل `orders.display_number` فارغًا (`NULL`) **فقط** للمسودات، وإلزاميًا (`>= 1`) لأي حالة أخرى.
     - تشديد المشغّل `guard_posted_order_invoice()` لمنع `DELETE` قطعيًا على أي طلب غير مسودة أو استهلك `display_number` أو رُحّل (`IMMUTABLE_NUMBERED_ORDER` / `IMMUTABLE_POSTED_INVOICE`).
     - إضافة دوال RPC: `create_draft_order` (صفر خصم مخزني، صفر رقم تسلسلي، صفر قيد محاسبي)، `delete_draft_order` (حذف المسودات فقط بلا فجوة تسلسل)، و`confirm_draft_order` (اعتماد المسودة ومنحها رقمًا تسلسليًا متواصلًا وخصم المخزون وتثبيت `unit_cost_snapshot`).
     - تحديث `get_reconciliation_report` لاستثناء الطلبات بحالة `'draft'` من المخزون المحجوز غير المرحّل.
   - **AUD-10 (P2) — إشعار الدائن الكامل للفاتورة بضغطة واحدة**:
     - إضافة RPC `credit_note_full_order(...)` بصلاحية المالك/المدير فقط (`owner`/`manager`) لعكس كافة الأصناف المتبقية غير المرتجعة ذريًا عبر `post_return_or_exchange_accounting` وتسجيل حدث `CREDIT_NOTE` في `audit_logs`.
2. **عميل الواجهة (`js/supabase-client.js`)**:
   - توسيع استعلام `audit_logs` ليشمل `actor_user_id,ip_address,user_agent,session_id`.
   - إضافة وتصدير الدوال: `createDraftOrder`, `deleteDraftOrder`, `confirmDraftOrder`, `creditNoteFullOrder`.
3. **الاختبارات والتحقق**:
   - `tests/test_v85_p2_audit_drafts_credit_note.sh`: نجاح 100% على PostgreSQL 15 حي (57 هجرة + إعادة تشغيل `057` + `AUD-04` 7/7 جداول و`user_agent`/`session_id` + `AUD-05` مسودة بدون فجوة تسلسل ومطابقة `0.000` ومنع الحذف + `AUD-10` إشعار دائن كامل `580.000` د.ل بمطابقة `0.000` وقفل RBAC).
   - `tests/test_v85_p1_accounting_cashflow.sh`: إعادة تشغيل كاملة مع `057` — صفر تراجع (Zero Regression).
   - `tests/test_contract_drift.py`: `0` انحرافات عبر جميع الـ RPCs والـ 59 ملف SQL.
   - فحص صياغة JS (`node --check js/*.js`): نجاح 100%.

## الخطوة التالية عند فتح محادثة جديدة
- اقرأ `REMEDIATION_PLAN_v8_5_AUDIT.md` و`PROGRESS.json` ثم ابدأ **Phase 3 (`feat/v8.5-p3-ux-8tabs-mobile`)**:
  - تنفيذ خريطة **8 تبويبات صفر-دفن** (`AUD-07`) في `admin.html` و`css/admin-ui.css` و`js/admin-app.js` مع إظهار كافة ميزات فيسبوك/واتساب/استوديو المتجر/الذكاء الاصطناعي/تليجرام بوضوح، ومفتاح التبديل (وضع التاجر المبسط / وضع المحاسب)، وتصميم جوال `390×844` احترافي 100% بلا أي تمرير أفقي (`overflow-x: 0`).
