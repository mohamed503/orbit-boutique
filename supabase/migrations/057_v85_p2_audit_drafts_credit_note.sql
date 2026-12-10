-- ============================================================================
-- Migration 057: v8.5.0 Phase 2 — Comprehensive Audit Trail, Draft Orders &
--                Gapless Sequences, and One-Click Full-Order Credit Note
-- Fixes:
--   - AUD-04 (P1): Expand audit_logs with ip_address, user_agent, session_id,
--                  expanded action enum, _write_audit_log(), and automatic
--                  append-only audit triggers on orders, journal_entries,
--                  treasury_transfers, courier_settlements, restaurant_staff,
--                  restaurants (secrets redacted), and products.
--   - AUD-05 (P1): Add 'draft' status to public.orders with nullable
--                  display_number ONLY for drafts, zero stock/GL/sequence
--                  consumption until confirm_draft_order(), unconditional
--                  DELETE block on any non-draft / numbered / posted order,
--                  plus create_draft_order() & delete_draft_order() RPCs.
--   - AUD-10 (P2): Add credit_note_full_order() RPC (owner/manager RBAC) to
--                  atomically issue a full Credit Note & reversing accounting
--                  entries for all remaining items on a posted sales order.
-- ============================================================================
BEGIN;

-- ----------------------------------------------------------------------------
-- 1. AUD-04: Expand public.audit_logs schema & action taxonomy (Idempotent)
-- ----------------------------------------------------------------------------
ALTER TABLE public.audit_logs
  ADD COLUMN IF NOT EXISTS ip_address TEXT,
  ADD COLUMN IF NOT EXISTS user_agent TEXT,
  ADD COLUMN IF NOT EXISTS session_id TEXT;

DO $$
DECLARE
  v_con RECORD;
BEGIN
  FOR v_con IN
    SELECT conname
    FROM pg_constraint
    WHERE conrelid = 'public.audit_logs'::regclass
      AND contype = 'c'
      AND pg_get_constraintdef(oid) ILIKE '%action%'
  LOOP
    EXECUTE format('ALTER TABLE public.audit_logs DROP CONSTRAINT IF EXISTS %I', v_con.conname);
  END LOOP;
END;
$$;

ALTER TABLE public.audit_logs
  ADD CONSTRAINT audit_logs_action_check CHECK (
    action IN (
      'INSERT', 'UPDATE', 'DELETE', 'ARCHIVE', 'SETTLE_COD', 'RETURN',
      'POST', 'CANCEL', 'REVERSE', 'DEPOSIT', 'DEPOSIT_REFUND', 'TRANSFER',
      'ROLE_CHANGE', 'SETTINGS_UPDATE', 'CREDIT_NOTE',
      'DRAFT_CREATE', 'DRAFT_CONFIRM', 'DRAFT_DELETE',
      'BACKUP_EXPORT', 'BACKUP_RESTORE'
    )
  );

CREATE INDEX IF NOT EXISTS idx_audit_logs_restaurant_action_created
  ON public.audit_logs (restaurant_id, action, created_at DESC);

-- Internal append-only audit writer with safe request metadata extraction
CREATE OR REPLACE FUNCTION public._write_audit_log(
  p_restaurant_id UUID,
  p_entity_table  TEXT,
  p_entity_id     UUID,
  p_action        TEXT,
  p_old_data      JSONB DEFAULT NULL,
  p_new_data      JSONB DEFAULT NULL,
  p_reason        TEXT DEFAULT ''
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_id        UUID;
  v_actor     UUID := NULL;
  v_ip        TEXT := NULL;
  v_headers   JSONB := NULL;
  v_jwt       JSONB := NULL;
  v_ua        TEXT := NULL;
  v_session   TEXT := NULL;
BEGIN
  IF p_restaurant_id IS NULL THEN
    RETURN NULL;
  END IF;

  BEGIN
    v_actor := auth.uid();
  EXCEPTION WHEN OTHERS THEN
    v_actor := NULL;
  END;

  BEGIN
    v_ip := public._extract_trusted_client_ip();
  EXCEPTION WHEN OTHERS THEN
    v_ip := NULL;
  END;

  BEGIN
    v_headers := NULLIF(current_setting('request.headers', true), '')::jsonb;
  EXCEPTION WHEN OTHERS THEN
    v_headers := NULL;
  END;

  BEGIN
    v_jwt := NULLIF(current_setting('request.jwt.claims', true), '')::jsonb;
  EXCEPTION WHEN OTHERS THEN
    v_jwt := NULL;
  END;

  IF v_headers IS NOT NULL THEN
    v_ua := COALESCE(v_headers->>'user-agent', v_headers->>'User-Agent');
  END IF;

  v_session := COALESCE(
    CASE WHEN v_jwt IS NOT NULL THEN v_jwt->>'session_id' ELSE NULL END,
    CASE WHEN v_headers IS NOT NULL THEN COALESCE(v_headers->>'x-request-id', v_headers->>'cf-ray') ELSE NULL END
  );

  INSERT INTO public.audit_logs (
    restaurant_id, actor_user_id, entity_table, entity_id,
    action, old_data, new_data, reason,
    ip_address, user_agent, session_id
  )
  VALUES (
    p_restaurant_id, v_actor, p_entity_table, p_entity_id,
    p_action, p_old_data, p_new_data, COALESCE(p_reason, ''),
    v_ip, v_ua, v_session
  )
  RETURNING id INTO v_id;

  RETURN v_id;
END;
$$;

REVOKE ALL ON FUNCTION public._write_audit_log(UUID, TEXT, UUID, TEXT, JSONB, JSONB, TEXT) FROM PUBLIC, anon, authenticated;

-- Generic audit trigger covering previously untracked operational & governance tables
CREATE OR REPLACE FUNCTION public.trg_fn_audit_table_changes()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_old_json      JSONB := NULL;
  v_new_json      JSONB := NULL;
  v_restaurant_id UUID := NULL;
  v_entity_id     UUID := NULL;
  v_action        TEXT := TG_OP;
  v_reason        TEXT := '';
  v_redact_keys   TEXT[] := ARRAY[
    'telegram_bot_token', 'api_key', 'secret_key', 'webhook_secret',
    'meta_access_token', 'capi_access_token', 'password_hash'
  ];
BEGIN
  IF TG_OP IN ('UPDATE', 'DELETE') THEN
    v_old_json := to_jsonb(OLD);
  END IF;
  IF TG_OP IN ('INSERT', 'UPDATE') THEN
    v_new_json := to_jsonb(NEW);
  END IF;

  -- Skip pure timestamp-only no-op updates
  IF TG_OP = 'UPDATE' THEN
    IF (v_new_json - ARRAY['updated_at']) = (v_old_json - ARRAY['updated_at']) THEN
      RETURN NEW;
    END IF;
  END IF;

  -- Resolve restaurant_id & entity_id
  IF TG_TABLE_NAME = 'restaurants' THEN
    v_restaurant_id := COALESCE((v_new_json->>'id')::uuid, (v_old_json->>'id')::uuid);
    v_entity_id     := v_restaurant_id;
    -- Redact any sensitive credential fields on restaurants
    IF v_old_json IS NOT NULL THEN v_old_json := v_old_json - v_redact_keys; END IF;
    IF v_new_json IS NOT NULL THEN v_new_json := v_new_json - v_redact_keys; END IF;
  ELSE
    v_restaurant_id := COALESCE(
      (v_new_json->>'restaurant_id')::uuid,
      (v_old_json->>'restaurant_id')::uuid
    );
    v_entity_id := COALESCE(
      (v_new_json->>'id')::uuid,
      (v_old_json->>'id')::uuid
    );
  END IF;

  IF v_restaurant_id IS NULL THEN
    RETURN COALESCE(NEW, OLD);
  END IF;

  -- Semantic action classification
  IF TG_TABLE_NAME = 'orders' THEN
    IF TG_OP = 'INSERT' THEN
      v_action := CASE WHEN (v_new_json->>'status') = 'draft' THEN 'DRAFT_CREATE' ELSE 'INSERT' END;
      v_reason := CASE WHEN (v_new_json->>'status') = 'draft' THEN 'إنشاء مسودة طلب' ELSE 'إنشاء طلب جديد' END;
    ELSIF TG_OP = 'DELETE' THEN
      v_action := CASE WHEN (v_old_json->>'status') = 'draft' THEN 'DRAFT_DELETE' ELSE 'DELETE' END;
      v_reason := CASE WHEN (v_old_json->>'status') = 'draft' THEN 'حذف مسودة طلب' ELSE 'حذف طلب' END;
    ELSIF TG_OP = 'UPDATE' THEN
      IF (v_old_json->>'status') = 'draft' AND (v_new_json->>'status') <> 'draft' THEN
        v_action := 'DRAFT_CONFIRM';
        v_reason := 'اعتماد مسودة طلب ومنحها رقماً تسلسلياً';
      ELSIF (v_new_json->>'status') = 'cancelled' AND (v_old_json->>'status') IS DISTINCT FROM 'cancelled' THEN
        v_action := 'CANCEL';
        v_reason := COALESCE(NULLIF(v_new_json->>'cancel_reason', ''), 'إلغاء طلب');
      ELSIF COALESCE((v_new_json->>'deposit_paid')::numeric, 0) > COALESCE((v_old_json->>'deposit_paid')::numeric, 0) THEN
        v_action := 'DEPOSIT';
        v_reason := 'تسجيل عربون على الطلب';
      ELSIF COALESCE((v_new_json->>'deposit_paid')::numeric, 0) < COALESCE((v_old_json->>'deposit_paid')::numeric, 0) THEN
        v_action := 'DEPOSIT_REFUND';
        v_reason := 'رد عربون من الطلب';
      ELSIF (v_new_json->>'sales_journal_entry_id') IS NOT NULL AND (v_old_json->>'sales_journal_entry_id') IS NULL THEN
        v_action := 'POST';
        v_reason := 'ترحيل فاتورة مبيعات الطلب إلى الأستاذ العام';
      ELSE
        v_action := 'UPDATE';
        v_reason := 'تحديث بيانات الطلب';
      END IF;
    END IF;

  ELSIF TG_TABLE_NAME = 'journal_entries' THEN
    IF TG_OP = 'INSERT' THEN
      v_action := CASE WHEN (v_new_json->>'status') = 'posted' THEN 'POST' ELSE 'INSERT' END;
      v_reason := COALESCE(NULLIF(v_new_json->>'description', ''), 'إنشاء قيد يومية');
    ELSIF TG_OP = 'UPDATE' THEN
      IF (v_new_json->>'status') = 'reversed' AND (v_old_json->>'status') IS DISTINCT FROM 'reversed' THEN
        v_action := 'REVERSE';
        v_reason := 'عكس قيد يومية مرحّل';
      ELSIF (v_new_json->>'status') = 'posted' AND (v_old_json->>'status') IS DISTINCT FROM 'posted' THEN
        v_action := 'POST';
        v_reason := 'ترحيل قيد يومية';
      ELSE
        v_action := 'UPDATE';
        v_reason := 'تحديث قيد يومية';
      END IF;
    END IF;

  ELSIF TG_TABLE_NAME = 'treasury_transfers' THEN
    v_action := CASE WHEN TG_OP = 'INSERT' THEN 'TRANSFER' ELSE TG_OP END;
    v_reason := COALESCE(NULLIF(v_new_json->>'note', ''), 'تحويل بين الخزائن');

  ELSIF TG_TABLE_NAME = 'courier_settlements' THEN
    v_action := CASE WHEN TG_OP = 'INSERT' THEN 'SETTLE_COD' ELSE TG_OP END;
    v_reason := COALESCE(NULLIF(v_new_json->>'notes', ''), 'تسوية عهدة مندوب (COD)');

  ELSIF TG_TABLE_NAME = 'restaurant_staff' THEN
    IF TG_OP = 'UPDATE' AND (
      (v_new_json->>'role') IS DISTINCT FROM (v_old_json->>'role')
      OR (v_new_json->>'is_active') IS DISTINCT FROM (v_old_json->>'is_active')
    ) THEN
      v_action := 'ROLE_CHANGE';
      v_reason := 'تعديل صلاحيات أو حالة موظف';
    ELSE
      v_action := TG_OP;
      v_reason := 'تعديل سجل موظف';
    END IF;

  ELSIF TG_TABLE_NAME = 'restaurants' THEN
    v_action := CASE WHEN TG_OP = 'UPDATE' THEN 'SETTINGS_UPDATE' ELSE TG_OP END;
    v_reason := 'تحديث إعدادات المتجر';

  ELSIF TG_TABLE_NAME = 'products' THEN
    v_action := TG_OP;
    v_reason := CASE TG_OP
      WHEN 'INSERT' THEN 'إضافة منتج جديد'
      WHEN 'UPDATE' THEN 'تعديل بيانات منتج'
      ELSE 'حذف منتج'
    END;
  END IF;

  PERFORM public._write_audit_log(
    v_restaurant_id,
    TG_TABLE_NAME,
    v_entity_id,
    v_action,
    v_old_json,
    v_new_json,
    v_reason
  );

  RETURN COALESCE(NEW, OLD);
END;
$$;

REVOKE ALL ON FUNCTION public.trg_fn_audit_table_changes() FROM PUBLIC, anon, authenticated;

-- Attach append-only audit triggers across all 7 target tables (Idempotent)
DROP TRIGGER IF EXISTS trg_v85_audit_orders ON public.orders;
CREATE TRIGGER trg_v85_audit_orders
  AFTER INSERT OR UPDATE OR DELETE ON public.orders
  FOR EACH ROW EXECUTE FUNCTION public.trg_fn_audit_table_changes();

DROP TRIGGER IF EXISTS trg_v85_audit_journal_entries ON public.journal_entries;
CREATE TRIGGER trg_v85_audit_journal_entries
  AFTER INSERT OR UPDATE OR DELETE ON public.journal_entries
  FOR EACH ROW EXECUTE FUNCTION public.trg_fn_audit_table_changes();

DROP TRIGGER IF EXISTS trg_v85_audit_treasury_transfers ON public.treasury_transfers;
CREATE TRIGGER trg_v85_audit_treasury_transfers
  AFTER INSERT OR UPDATE OR DELETE ON public.treasury_transfers
  FOR EACH ROW EXECUTE FUNCTION public.trg_fn_audit_table_changes();

DROP TRIGGER IF EXISTS trg_v85_audit_courier_settlements ON public.courier_settlements;
CREATE TRIGGER trg_v85_audit_courier_settlements
  AFTER INSERT OR UPDATE OR DELETE ON public.courier_settlements
  FOR EACH ROW EXECUTE FUNCTION public.trg_fn_audit_table_changes();

DROP TRIGGER IF EXISTS trg_v85_audit_restaurant_staff ON public.restaurant_staff;
CREATE TRIGGER trg_v85_audit_restaurant_staff
  AFTER INSERT OR UPDATE OR DELETE ON public.restaurant_staff
  FOR EACH ROW EXECUTE FUNCTION public.trg_fn_audit_table_changes();

DROP TRIGGER IF EXISTS trg_v85_audit_restaurants ON public.restaurants;
CREATE TRIGGER trg_v85_audit_restaurants
  AFTER INSERT OR UPDATE ON public.restaurants
  FOR EACH ROW EXECUTE FUNCTION public.trg_fn_audit_table_changes();

DROP TRIGGER IF EXISTS trg_v85_audit_products ON public.products;
CREATE TRIGGER trg_v85_audit_products
  AFTER INSERT OR UPDATE OR DELETE ON public.products
  FOR EACH ROW EXECUTE FUNCTION public.trg_fn_audit_table_changes();


-- ----------------------------------------------------------------------------
-- 2. AUD-05: Draft Order Lifecycle & Gapless Sequence Guard
-- ----------------------------------------------------------------------------
ALTER TABLE public.orders
  ALTER COLUMN display_number DROP NOT NULL;

DO $$
DECLARE
  v_con RECORD;
BEGIN
  FOR v_con IN
    SELECT conname
    FROM pg_constraint
    WHERE conrelid = 'public.orders'::regclass
      AND contype = 'c'
      AND (
        pg_get_constraintdef(oid) ILIKE '%status%'
        OR pg_get_constraintdef(oid) ILIKE '%display_number%'
      )
  LOOP
    -- Preserve unrelated check constraints like payment_status
    IF v_con.conname NOT ILIKE '%payment_status%'
       AND pg_get_constraintdef(
             (SELECT oid FROM pg_constraint WHERE conrelid = 'public.orders'::regclass AND conname = v_con.conname)
           ) NOT ILIKE '%payment_status%'
    THEN
      EXECUTE format('ALTER TABLE public.orders DROP CONSTRAINT IF EXISTS %I', v_con.conname);
    END IF;
  END LOOP;
END;
$$;

ALTER TABLE public.orders
  ADD CONSTRAINT orders_status_check CHECK (
    status IN (
      'draft', 'pending', 'accepted', 'preparing', 'ready',
      'assigned', 'out_for_delivery', 'delivered', 'delivery_failed',
      'completed', 'cancelled'
    )
  );

ALTER TABLE public.orders
  ADD CONSTRAINT orders_display_number_draft_check CHECK (
    (status = 'draft' AND display_number IS NULL)
    OR (status <> 'draft' AND display_number IS NOT NULL AND display_number >= 1)
  );

-- Harden guard_posted_order_invoice() to block DELETE on ANY non-draft or numbered order
CREATE OR REPLACE FUNCTION public.guard_posted_order_invoice()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF OLD.sales_journal_entry_id IS NOT NULL OR OLD.invoice_number IS NOT NULL THEN
      RAISE EXCEPTION 'IMMUTABLE_POSTED_INVOICE: لا يمكن حذف فاتورة مبيعات مرحّلة (%)', COALESCE(OLD.invoice_number, OLD.id::TEXT);
    END IF;
    IF OLD.status <> 'draft' OR OLD.display_number IS NOT NULL THEN
      RAISE EXCEPTION 'IMMUTABLE_NUMBERED_ORDER: لا يمكن حذف طلب معتمد أو استهلك رقماً تسلسلياً (#%) — استخدم الإلغاء أو الإشعار الدائن لمنع فجوات التسلسل', COALESCE(OLD.display_number::TEXT, OLD.id::TEXT);
    END IF;
    IF current_user IN ('anon', 'authenticated') THEN
      RAISE EXCEPTION 'DIRECT_ORDER_DELETE_FORBIDDEN: لا يمكن حذف المسودات مباشرة — استخدم دالة delete_draft_order المعتمدة';
    END IF;
    RETURN OLD;
  END IF;

  IF TG_OP = 'UPDATE' AND OLD.sales_journal_entry_id IS NOT NULL THEN
    IF NEW.invoice_number            IS DISTINCT FROM OLD.invoice_number
       OR NEW.sales_journal_entry_id IS DISTINCT FROM OLD.sales_journal_entry_id
       OR NEW.subtotal_amount        IS DISTINCT FROM OLD.subtotal_amount
       OR NEW.delivery_fee           IS DISTINCT FROM OLD.delivery_fee
       OR NEW.discount_amount        IS DISTINCT FROM OLD.discount_amount
       OR NEW.total_amount           IS DISTINCT FROM OLD.total_amount
    THEN
      RAISE EXCEPTION 'IMMUTABLE_POSTED_INVOICE: لا يمكن تعديل مبالغ أو رقم فاتورة مبيعات مرحّلة (%) — استخدم إشعاراً دائناً', OLD.invoice_number;
    END IF;
  END IF;

  IF TG_OP = 'UPDATE' AND current_user IN ('anon', 'authenticated') THEN
    IF NEW.status                       IS DISTINCT FROM OLD.status
       OR NEW.subtotal_amount           IS DISTINCT FROM OLD.subtotal_amount
       OR NEW.delivery_fee              IS DISTINCT FROM OLD.delivery_fee
       OR NEW.discount_amount           IS DISTINCT FROM OLD.discount_amount
       OR NEW.total_amount              IS DISTINCT FROM OLD.total_amount
       OR NEW.deposit_paid              IS DISTINCT FROM OLD.deposit_paid
       OR NEW.returned_amount           IS DISTINCT FROM OLD.returned_amount
       OR NEW.cod_receivable_adjustment IS DISTINCT FROM OLD.cod_receivable_adjustment
       OR NEW.cod_settled               IS DISTINCT FROM OLD.cod_settled
       OR NEW.sales_journal_entry_id    IS DISTINCT FROM OLD.sales_journal_entry_id
       OR NEW.invoice_number            IS DISTINCT FROM OLD.invoice_number
    THEN
      RAISE EXCEPTION 'DIRECT_ORDER_FINANCIAL_UPDATE_FORBIDDEN: لا يمكن تعديل الحالة أو المبالغ المالية للطلب مباشرة — استخدم دوال النظام المعتمدة';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_orders_posted_invoice_guard ON public.orders;
CREATE TRIGGER trg_orders_posted_invoice_guard
  BEFORE UPDATE OR DELETE ON public.orders
  FOR EACH ROW EXECUTE FUNCTION public.guard_posted_order_invoice();

-- RPC 2a: create_draft_order (zero stock deduction, zero sequence number, zero GL)
CREATE OR REPLACE FUNCTION public.create_draft_order(
  p_restaurant_id   UUID,
  p_items           JSONB,
  p_customer_name   TEXT DEFAULT NULL,
  p_customer_phone  TEXT DEFAULT NULL,
  p_order_type      TEXT DEFAULT 'store_delivery',
  p_payment_method  TEXT DEFAULT 'cash',
  p_delivery_fee    NUMERIC DEFAULT 0,
  p_discount_amount NUMERIC DEFAULT 0,
  p_general_notes   TEXT DEFAULT ''
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_order_id      UUID := gen_random_uuid();
  v_tracking_code TEXT := 'DRAFT-' || UPPER(substr(replace(gen_random_uuid()::TEXT, '-', ''), 1, 8));
  v_item          JSONB;
  v_variant_id    UUID;
  v_var           RECORD;
  v_prod_name     TEXT;
  v_qty           INTEGER;
  v_unit_price    NUMERIC(12,3);
  v_subtotal      NUMERIC(15,3) := 0;
  v_delivery      NUMERIC(15,3) := GREATEST(0, ROUND(COALESCE(p_delivery_fee, 0), 3));
  v_discount      NUMERIC(15,3) := GREATEST(0, ROUND(COALESCE(p_discount_amount, 0), 3));
  v_total         NUMERIC(15,3) := 0;
  v_items_clean   JSONB := '[]'::jsonb;
  v_order_type    TEXT := COALESCE(NULLIF(btrim(p_order_type), ''), 'store_delivery');
BEGIN
  IF (SELECT auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager', 'cashier']) THEN
    RAISE EXCEPTION 'FORBIDDEN: إنشاء مسودة طلب يتطلب صلاحية موظف مخوّل';
  END IF;

  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'DRAFT_ITEMS_REQUIRED: يجب إضافة صنف واحد على الأقل لإنشاء مسودة طلب';
  END IF;

  IF v_order_type NOT IN ('dine_in', 'takeaway_mobile', 'takeaway_counter', 'store_delivery') THEN
    RAISE EXCEPTION 'INVALID_ORDER_TYPE: نوع الطلب غير صالح (%)', v_order_type;
  END IF;

  -- Pre-validate items & calculate subtotal without touching stock or sequences
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_items) LOOP
    v_qty := COALESCE((v_item->>'quantity')::INTEGER, 0);
    IF v_qty <= 0 THEN
      RAISE EXCEPTION 'INVALID_ITEM_QTY: كمية الصنف يجب أن تكون أكبر من صفر';
    END IF;

    v_variant_id := NULLIF(btrim(COALESCE(v_item->>'variant_id', '')), '')::UUID;
    IF v_variant_id IS NOT NULL THEN
      SELECT pv.*, p.name AS product_name
      INTO v_var
      FROM public.product_variants pv
      LEFT JOIN public.products p ON p.id = pv.product_id
      WHERE pv.id = v_variant_id
        AND pv.restaurant_id = p_restaurant_id;

      IF NOT FOUND THEN
        RAISE EXCEPTION 'VARIANT_NOT_FOUND: الصنف غير موجود في هذا المتجر (%)', v_variant_id;
      END IF;

      v_unit_price := ROUND(COALESCE(NULLIF((v_item->>'unit_price')::NUMERIC, NULL), v_var.price, 0), 3);
      v_prod_name  := COALESCE(NULLIF(btrim(COALESCE(v_item->>'dish_name', '')), ''), v_var.product_name, v_var.sku, 'صنف');
    ELSE
      v_unit_price := ROUND(COALESCE((v_item->>'unit_price')::NUMERIC, 0), 3);
      v_prod_name  := COALESCE(NULLIF(btrim(COALESCE(v_item->>'dish_name', '')), ''), 'صنف');
    END IF;

    IF v_unit_price < 0 THEN
      RAISE EXCEPTION 'INVALID_UNIT_PRICE: سعر الوحدة لا يمكن أن يكون سالباً';
    END IF;

    v_subtotal := ROUND(v_subtotal + (v_unit_price * v_qty), 3);
    v_items_clean := v_items_clean || jsonb_build_array(jsonb_build_object(
      'variant_id', v_variant_id,
      'dish_name', v_prod_name,
      'unit_price', v_unit_price,
      'quantity', v_qty,
      'item_note', COALESCE(v_item->>'item_note', '')
    ));
  END LOOP;

  IF v_discount > v_subtotal THEN
    v_discount := v_subtotal;
  END IF;
  v_total := ROUND(GREATEST(0, v_subtotal - v_discount + v_delivery), 3);

  INSERT INTO public.orders (
    id, restaurant_id, display_number, cycle_number, tracking_code,
    order_type, source_channel,
    customer_name, customer_phone, general_notes,
    delivery_fee, discount_amount, payment_method, payment_status,
    status, subtotal_amount, total_amount, items_json
  )
  VALUES (
    v_order_id, p_restaurant_id, NULL, 1, v_tracking_code,
    v_order_type, 'cashier_companion',
    NULLIF(btrim(COALESCE(p_customer_name, '')), ''),
    NULLIF(btrim(COALESCE(p_customer_phone, '')), ''),
    COALESCE(p_general_notes, ''),
    v_delivery, v_discount, COALESCE(NULLIF(btrim(p_payment_method), ''), 'cash'), 'unpaid',
    'draft', v_subtotal, v_total, v_items_clean
  );

  FOR v_item IN SELECT * FROM jsonb_array_elements(v_items_clean) LOOP
    INSERT INTO public.order_items (
      restaurant_id, order_id, variant_id, dish_name,
      unit_price, quantity, item_note, unit_cost_snapshot
    )
    VALUES (
      p_restaurant_id,
      v_order_id,
      NULLIF(v_item->>'variant_id', '')::UUID,
      v_item->>'dish_name',
      (v_item->>'unit_price')::NUMERIC,
      (v_item->>'quantity')::SMALLINT,
      COALESCE(v_item->>'item_note', ''),
      0
    );
  END LOOP;

  RETURN jsonb_build_object(
    'ok', true,
    'order_id', v_order_id,
    'status', 'draft',
    'display_number', NULL,
    'tracking_code', v_tracking_code,
    'subtotal_amount', v_subtotal,
    'discount_amount', v_discount,
    'delivery_fee', v_delivery,
    'total_amount', v_total
  );
END;
$$;

REVOKE ALL ON FUNCTION public.create_draft_order(UUID, JSONB, TEXT, TEXT, TEXT, TEXT, NUMERIC, NUMERIC, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_draft_order(UUID, JSONB, TEXT, TEXT, TEXT, TEXT, NUMERIC, NUMERIC, TEXT) TO authenticated, service_role;

-- RPC 2b: delete_draft_order (deletes ONLY unnumbered drafts; zero sequence gap, zero stock/GL impact)
CREATE OR REPLACE FUNCTION public.delete_draft_order(
  p_order_id UUID,
  p_reason   TEXT DEFAULT 'حذف مسودة طلب غير معتمدة'
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ord RECORD;
BEGIN
  SELECT * INTO v_ord
  FROM public.orders
  WHERE id = p_order_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ORDER_NOT_FOUND: مسودة الطلب غير موجودة';
  END IF;

  IF (SELECT auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(v_ord.restaurant_id, ARRAY['owner', 'manager', 'cashier']) THEN
    RAISE EXCEPTION 'FORBIDDEN: حذف مسودة الطلب يتطلب صلاحية موظف مخوّل';
  END IF;

  IF v_ord.status <> 'draft'
     OR v_ord.display_number IS NOT NULL
     OR v_ord.sales_journal_entry_id IS NOT NULL
     OR v_ord.invoice_number IS NOT NULL THEN
    RAISE EXCEPTION 'NOT_A_DRAFT_ORDER: لا يمكن حذف طلب معتمد أو مرحّل أو يحمل رقماً تسلسلياً — استخدم الإلغاء أو الإشعار الدائن';
  END IF;

  DELETE FROM public.orders WHERE id = p_order_id;

  RETURN jsonb_build_object(
    'ok', true,
    'deleted_order_id', p_order_id,
    'tracking_code', v_ord.tracking_code,
    'reason', COALESCE(p_reason, '')
  );
END;
$$;

REVOKE ALL ON FUNCTION public.delete_draft_order(UUID, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.delete_draft_order(UUID, TEXT) TO authenticated, service_role;

-- RPC 2c: confirm_draft_order (promotes draft -> pending, allocates gapless display_number, deducts stock)
CREATE OR REPLACE FUNCTION public.confirm_draft_order(
  p_order_id UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ord           RECORD;
  v_num           INTEGER;
  v_cycle         SMALLINT;
  v_new_tracking  TEXT;
  v_item          RECORD;
  v_var           RECORD;
  v_new_qty       INTEGER;
  v_unit_snap     NUMERIC(18,6);
BEGIN
  SELECT * INTO v_ord
  FROM public.orders
  WHERE id = p_order_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ORDER_NOT_FOUND: مسودة الطلب غير موجودة';
  END IF;

  IF (SELECT auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(v_ord.restaurant_id, ARRAY['owner', 'manager', 'cashier']) THEN
    RAISE EXCEPTION 'FORBIDDEN: اعتماد مسودة الطلب يتطلب صلاحية موظف مخوّل';
  END IF;

  IF v_ord.status <> 'draft' OR v_ord.display_number IS NOT NULL THEN
    RAISE EXCEPTION 'ORDER_NOT_DRAFT: هذا الطلب معتمد مسبقاً (حالة: %)', v_ord.status;
  END IF;

  -- Lock variants in deterministic UUID ASC order and deduct stock
  FOR v_item IN
    SELECT oi.id, oi.variant_id, oi.quantity
    FROM public.order_items oi
    WHERE oi.order_id = p_order_id
      AND oi.variant_id IS NOT NULL
    ORDER BY oi.variant_id ASC, oi.id ASC
  LOOP
    SELECT * INTO v_var
    FROM public.product_variants
    WHERE id = v_item.variant_id
      AND restaurant_id = v_ord.restaurant_id
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'VARIANT_NOT_FOUND: الصنف غير موجود (%)', v_item.variant_id;
    END IF;

    IF NOT COALESCE(v_var.is_dynamic, false) THEN
      IF v_var.stock_qty < v_item.quantity THEN
        RAISE EXCEPTION 'INSUFFICIENT_STOCK: الرصيد المتاح (%) أقل من الكمية المطلوبة (%) للصنف %',
          v_var.stock_qty, v_item.quantity, COALESCE(v_var.sku, v_var.id::TEXT);
      END IF;

      v_new_qty   := v_var.stock_qty - v_item.quantity;
      v_unit_snap := COALESCE(NULLIF(v_var.moving_avg_cost, 0), v_var.cost_price, 0);

      UPDATE public.product_variants
      SET stock_qty  = v_new_qty,
          updated_at = now()
      WHERE id = v_var.id;

      UPDATE public.order_items
      SET unit_cost_snapshot = v_unit_snap
      WHERE id = v_item.id;

      INSERT INTO public.stock_movements (
        restaurant_id, variant_id, movement_type, qty_delta, balance_after,
        unit_cost, total_cost, ref_order_id, note
      )
      VALUES (
        v_ord.restaurant_id, v_var.id, 'SALE', -v_item.quantity, v_new_qty,
        ROUND(v_unit_snap, 4), ROUND(v_unit_snap * v_item.quantity, 3),
        p_order_id, 'خصم مخزون — اعتماد مسودة طلب'
      );
    END IF;
  END LOOP;

  -- Allocate atomic gapless daily queue number ONLY upon confirmation
  SELECT n.display_number, n.cycle_number
  INTO v_num, v_cycle
  FROM public.next_queue_number(v_ord.restaurant_id, v_ord.service_date) n;

  v_new_tracking := 'ORD-' || to_char(v_ord.service_date, 'YYMMDD') || '-' || lpad(v_num::TEXT, 4, '0')
                    || '-' || UPPER(substr(replace(gen_random_uuid()::TEXT, '-', ''), 1, 4));

  UPDATE public.orders
  SET status         = 'pending',
      display_number = v_num,
      cycle_number   = v_cycle,
      tracking_code  = v_new_tracking,
      updated_at     = now()
  WHERE id = p_order_id;

  RETURN jsonb_build_object(
    'ok', true,
    'order_id', p_order_id,
    'status', 'pending',
    'display_number', v_num,
    'cycle_number', v_cycle,
    'tracking_code', v_new_tracking
  );
END;
$$;

REVOKE ALL ON FUNCTION public.confirm_draft_order(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.confirm_draft_order(UUID) TO authenticated, service_role;


-- ----------------------------------------------------------------------------
-- 3. AUD-10: One-Click Full-Order Credit Note (credit_note_full_order)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.credit_note_full_order(
  p_order_id                 UUID,
  p_refund_method            TEXT DEFAULT 'cash',
  p_reason                   TEXT DEFAULT 'إشعار دائن كامل للفاتورة',
  p_posting_date             DATE DEFAULT NULL,
  p_idempotency_key          TEXT DEFAULT NULL,
  p_restock                  BOOLEAN DEFAULT true,
  p_item_condition           TEXT DEFAULT 'restockable',
  p_refund_payment_method_id UUID DEFAULT NULL,
  p_refund_treasury_id       UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ord           RECORD;
  v_item          RECORD;
  v_rem           INTEGER;
  v_res           JSONB;
  v_credit_notes  JSONB := '[]'::jsonb;
  v_total_refund  NUMERIC(15,3) := 0;
  v_items_count   INTEGER := 0;
  v_item_idem     TEXT;
BEGIN
  SELECT * INTO v_ord
  FROM public.orders
  WHERE id = p_order_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ORDER_NOT_FOUND: الطلب غير موجود';
  END IF;

  IF (SELECT auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(v_ord.restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: إصدار إشعار دائن كامل للفاتورة يتطلب صلاحية المالك أو المدير';
  END IF;

  IF v_ord.status IN ('draft', 'cancelled', 'delivery_failed') THEN
    RAISE EXCEPTION 'ORDER_INVALID_FOR_CREDIT_NOTE: لا يمكن إصدار إشعار دائن لطلب بحالة (%)', v_ord.status;
  END IF;

  IF v_ord.sales_journal_entry_id IS NULL THEN
    RAISE EXCEPTION 'ORDER_NOT_POSTED: لا يمكن إصدار إشعار دائن لطلب غير مرحّل محاسبياً — استخدم الإلغاء العادي';
  END IF;

  FOR v_item IN
    SELECT oi.id, oi.quantity, COALESCE(oi.returned_qty, 0) AS returned_qty
    FROM public.order_items oi
    WHERE oi.order_id = p_order_id
      AND (oi.quantity - COALESCE(oi.returned_qty, 0)) > 0
    ORDER BY oi.id ASC
  LOOP
    v_rem := v_item.quantity - v_item.returned_qty;
    v_item_idem := CASE
      WHEN NULLIF(btrim(COALESCE(p_idempotency_key, '')), '') IS NOT NULL
        THEN btrim(p_idempotency_key) || ':' || v_item.id::TEXT
      ELSE NULL
    END;

    v_res := public.post_return_or_exchange_accounting(
      p_order_item_id            => v_item.id,
      p_mode                     => 'return',
      p_qty                      => v_rem,
      p_restock                  => COALESCE(p_restock, true),
      p_exchange_variant_id      => NULL,
      p_refund_method            => COALESCE(NULLIF(btrim(p_refund_method), ''), 'cash'),
      p_reason                   => COALESCE(NULLIF(btrim(p_reason), ''), 'إشعار دائن كامل للفاتورة'),
      p_posting_date             => p_posting_date,
      p_idempotency_key          => v_item_idem,
      p_item_condition           => COALESCE(NULLIF(btrim(p_item_condition), ''), 'restockable'),
      p_refund_payment_method_id => p_refund_payment_method_id,
      p_refund_treasury_id       => p_refund_treasury_id
    );

    v_items_count  := v_items_count + 1;
    v_total_refund := ROUND(v_total_refund + COALESCE((v_res->>'refund_amount')::NUMERIC, 0), 3);
    v_credit_notes := v_credit_notes || jsonb_build_array(jsonb_build_object(
      'order_item_id', v_item.id,
      'qty_credited', v_rem,
      'credit_note_number', v_res->>'credit_note_number',
      'journal_entry_id', v_res->>'journal_entry_id',
      'refund_amount', COALESCE((v_res->>'refund_amount')::NUMERIC, 0)
    ));
  END LOOP;

  IF v_items_count = 0 THEN
    RAISE EXCEPTION 'ORDER_ALREADY_FULLY_CREDITED: تم إرجاع أو إصدار إشعار دائن لجميع أصناف هذه الفاتورة مسبقاً';
  END IF;

  PERFORM public._write_audit_log(
    v_ord.restaurant_id,
    'orders',
    p_order_id,
    'CREDIT_NOTE',
    jsonb_build_object('invoice_number', v_ord.invoice_number, 'total_amount', v_ord.total_amount),
    jsonb_build_object(
      'items_credited', v_items_count,
      'total_refund_amount', v_total_refund,
      'refund_method', p_refund_method,
      'credit_notes', v_credit_notes
    ),
    COALESCE(NULLIF(btrim(p_reason), ''), 'إشعار دائن كامل للفاتورة')
  );

  RETURN jsonb_build_object(
    'ok', true,
    'order_id', p_order_id,
    'invoice_number', v_ord.invoice_number,
    'items_credited', v_items_count,
    'total_refund_amount', v_total_refund,
    'credit_notes', v_credit_notes
  );
END;
$$;

REVOKE ALL ON FUNCTION public.credit_note_full_order(UUID, TEXT, TEXT, DATE, TEXT, BOOLEAN, TEXT, UUID, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.credit_note_full_order(UUID, TEXT, TEXT, DATE, TEXT, BOOLEAN, TEXT, UUID, UUID) TO authenticated, service_role;


-- ----------------------------------------------------------------------------
-- 4. AUD-05 Reconciliation Alignment: Exclude 'draft' orders from unposted
--    reserved stock & deposits subledger in get_reconciliation_report()
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_reconciliation_report(p_restaurant_id uuid, p_as_of_date date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_today          DATE := (now() AT TIME ZONE 'Africa/Tripoli')::DATE;
  v_as_of          DATE := COALESCE(p_as_of_date, v_today);

  -- Core GL balances
  v_tb_debit       NUMERIC(15,3) := 0;
  v_tb_credit      NUMERIC(15,3) := 0;
  v_tb_var         NUMERIC(15,3) := 0;

  v_bs             JSONB;
  v_bs_assets      NUMERIC(15,3) := 0;
  v_bs_liab_eq     NUMERIC(15,3) := 0;
  v_bs_var         NUMERIC(15,3) := 0;

  v_gl_cash        NUMERIC(15,3) := 0;
  v_gl_drawer      NUMERIC(15,3) := 0;
  v_gl_bank        NUMERIC(15,3) := 0;
  v_gl_clearing    NUMERIC(15,3) := 0;
  v_gl_all_tr      NUMERIC(15,3) := 0;
  v_treasuries     JSONB         := '[]'::jsonb;

  -- Subledger 3: Inventory (1200)
  v_gl_inv         NUMERIC(15,3) := 0;
  v_sub_inv        NUMERIC(15,3) := 0;
  v_inv_var        NUMERIC(15,3) := 0;

  -- Subledger 4: COD Receivable (1130)
  v_gl_cod         NUMERIC(15,3) := 0;
  v_sub_cod        NUMERIC(15,3) := 0;
  v_cod_var        NUMERIC(15,3) := 0;
  v_courier_rows   JSONB         := '[]'::jsonb;

  -- Subledger 5: Customers AR (1140)
  v_gl_ar          NUMERIC(15,3) := 0;
  v_sub_ar         NUMERIC(15,3) := 0;
  v_ar_var         NUMERIC(15,3) := 0;

  -- Subledger 6: Suppliers AP (2110)
  v_gl_ap          NUMERIC(15,3) := 0;
  v_sub_ap         NUMERIC(15,3) := 0;
  v_ap_var         NUMERIC(15,3) := 0;

  -- Subledger 7: Supplier Advances (1150)
  v_gl_sadv        NUMERIC(15,3) := 0;
  v_sub_sadv       NUMERIC(15,3) := 0;
  v_sadv_var       NUMERIC(15,3) := 0;

  -- Subledger 8: Customer Deposits (2120)
  v_gl_dep         NUMERIC(15,3) := 0;
  v_sub_dep        NUMERIC(15,3) := 0;
  v_dep_var        NUMERIC(15,3) := 0;

  -- Subledger 9: Customer Wallets (2125)
  v_gl_wlt         NUMERIC(15,3) := 0;
  v_sub_wlt        NUMERIC(15,3) := 0;
  v_wlt_var        NUMERIC(15,3) := 0;

  -- Subledger 10: Accrued Expenses (2130)
  v_gl_accr        NUMERIC(15,3) := 0;
  v_sub_accr_opex  NUMERIC(15,3) := 0;
  v_open_accr_gl   NUMERIC(15,3) := 0;
  v_sub_accr       NUMERIC(15,3) := 0;
  v_accr_var       NUMERIC(15,3) := 0;

  -- Subledger 11: Courier Payable (2140)
  v_gl_cpay        NUMERIC(15,3) := 0;
  v_sub_cpay       NUMERIC(15,3) := 0;
  v_cpay_var       NUMERIC(15,3) := 0;

  -- Subledger 12: Fixed Assets / PPE (1510..1530 & 1590)
  v_gl_ppe_cost    NUMERIC(15,3) := 0;
  v_gl_ppe_accum   NUMERIC(15,3) := 0;
  v_sub_ppe_cost   NUMERIC(15,3) := 0;
  v_sub_ppe_accum  NUMERIC(15,3) := 0;
  v_ppe_cost_var   NUMERIC(15,3) := 0;
  v_ppe_accum_var  NUMERIC(15,3) := 0;
  v_ppe_ok         BOOLEAN       := false;

  -- Summary
  v_unreconciled   TEXT[]        := ARRAY[]::TEXT[];
  v_checks_total   INTEGER       := 12;
  v_checks_passed  INTEGER       := 0;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تقرير المطابقة مقتصر على المالك أو المدير فقط';
  END IF;

  -- 1. Single-pass GL totals up to v_as_of
  SELECT
    COALESCE(SUM(jl.debit), 0)::NUMERIC(15,3),
    COALESCE(SUM(jl.credit), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.code = '1110' THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.code = '1111' THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.code LIKE '112%' AND a.code <> '1129' THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.code = '1129' OR a.system_key = 'PAYMENT_CLEARING' THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.system_key = 'INVENTORY'          THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.system_key = 'COD_RECEIVABLE'     THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.system_key = 'AR_CUSTOMERS'       THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.system_key = 'AP_SUPPLIERS'       THEN jl.credit - jl.debit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.system_key = 'SUPPLIER_ADVANCES'  THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.system_key = 'CUSTOMER_DEPOSITS'  THEN jl.credit - jl.debit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.system_key = 'CUSTOMER_WALLETS'   THEN jl.credit - jl.debit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.system_key = 'ACCRUED_EXPENSES'   THEN jl.credit - jl.debit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.system_key = 'ACCRUED_EXPENSES' AND je.entry_type = 'opening' THEN jl.credit - jl.debit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.system_key = 'COURIER_PAYABLE'    THEN jl.credit - jl.debit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.system_key IN ('PPE_FURNITURE','PPE_EQUIPMENT','PPE_IT_POS') THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(15,3),
    COALESCE(SUM(CASE WHEN a.system_key = 'ACCUM_DEPRECIATION' THEN jl.credit - jl.debit ELSE 0 END), 0)::NUMERIC(15,3)
  INTO
    v_tb_debit, v_tb_credit,
    v_gl_cash, v_gl_drawer, v_gl_bank, v_gl_clearing,
    v_gl_inv, v_gl_cod, v_gl_ar, v_gl_ap,
    v_gl_sadv, v_gl_dep, v_gl_wlt,
    v_gl_accr, v_open_accr_gl, v_gl_cpay,
    v_gl_ppe_cost, v_gl_ppe_accum
  FROM public.journal_lines jl
  JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts a ON a.id = jl.account_id
  WHERE jl.restaurant_id = p_restaurant_id
    AND je.status IN ('posted', 'reversed')
    AND je.posting_date <= v_as_of;

  v_tb_var := ROUND(v_tb_debit - v_tb_credit, 3);

  -- Dynamic Treasuries Breakdown
  WITH tr AS (
    SELECT
      t.id AS treasury_id,
      t.code,
      t.name_ar,
      t.treasury_type,
      coa.code AS gl_code,
      COALESCE(SUM(jl.debit - jl.credit), 0)::NUMERIC(15,3) AS gl_balance
    FROM public.treasuries t
    JOIN public.chart_of_accounts coa ON coa.id = t.gl_account_id
    LEFT JOIN public.journal_lines jl
      ON jl.account_id = t.gl_account_id
     AND jl.restaurant_id = p_restaurant_id
    LEFT JOIN public.journal_entries je
      ON je.id = jl.journal_entry_id
     AND je.status IN ('posted', 'reversed')
     AND je.posting_date <= v_as_of
    WHERE t.restaurant_id = p_restaurant_id
      AND t.is_active = true
    GROUP BY t.id, t.code, t.name_ar, t.treasury_type, coa.code
    ORDER BY coa.code ASC, t.code ASC
  )
  SELECT
    COALESCE(jsonb_agg(to_jsonb(tr)), '[]'::jsonb),
    COALESCE(SUM(gl_balance), 0)::NUMERIC(15,3)
  INTO v_treasuries, v_gl_all_tr
  FROM tr;

  -- 2. Balance Sheet Equation Check
  v_bs         := public.get_balance_sheet(p_restaurant_id, v_as_of);
  v_bs_assets  := COALESCE((v_bs->>'total_assets')::NUMERIC, 0);
  v_bs_liab_eq := COALESCE((v_bs->>'total_liabilities_and_equity')::NUMERIC, 0);
  v_bs_var     := ROUND(v_bs_assets - v_bs_liab_eq, 3);

  -- 3. Inventory Subledger (IAS 2 — Exact 0.000)
  -- v8.5.0 AUD-01: Remove reserved_qty double-counting (deposited unposted orders are already
  -- included in unposted order_items) and value unposted items at their historical unit_cost_snapshot
  -- so open pending orders stay reconciled 0.000 with GL 1200 even across purchase price changes.
  SELECT COALESCE(SUM(
    ROUND(COALESCE(pv.stock_qty, 0) * pv.moving_avg_cost, 3)
    + COALESCE((
        SELECT SUM(ROUND(
          GREATEST(0, oi.quantity - COALESCE(oi.returned_qty, 0))
          * COALESCE(NULLIF(oi.unit_cost_snapshot, 0), pv.moving_avg_cost),
          3
        ))
        FROM public.order_items oi
        JOIN public.orders o ON o.id = oi.order_id
        WHERE oi.variant_id = pv.id
          AND o.restaurant_id = p_restaurant_id
          AND o.sales_journal_entry_id IS NULL
          AND COALESCE(o.status, '') NOT IN ('draft', 'cancelled', 'delivery_failed')
      ), 0)
  ), 0)::NUMERIC(15,3)
  INTO v_sub_inv
  FROM public.product_variants pv
  WHERE pv.restaurant_id = p_restaurant_id
    AND pv.is_dynamic = false;

  v_inv_var := ROUND(v_gl_inv - v_sub_inv, 3);

  -- 4. COD Receivable Subledger (1130 — Point-in-time, split-payment & legacy aware)
  WITH open_cod_orders AS (
    SELECT
      o.id,
      o.courier_id,
      CASE
        WHEN EXISTS (SELECT 1 FROM public.order_payments op WHERE op.order_id = o.id) THEN
          CASE
            WHEN EXISTS (
              SELECT 1 FROM public.order_payments op
              JOIN public.chart_of_accounts oa ON oa.id = op.gl_account_id
              WHERE op.order_id = o.id AND oa.system_key = 'COD_RECEIVABLE'
            ) THEN
              GREATEST(0, ROUND(
                COALESCE((
                  SELECT SUM(op.gross_amount)
                  FROM public.order_payments op
                  JOIN public.chart_of_accounts oa ON oa.id = op.gl_account_id
                  WHERE op.order_id = o.id AND oa.system_key = 'COD_RECEIVABLE'
                ), 0) + COALESCE(o.cod_receivable_adjustment, 0), 3
              ))
            ELSE 0
          END
        WHEN o.payment_method = 'cod' THEN
          GREATEST(0, ROUND(
            COALESCE(o.subtotal_amount, 0) + COALESCE(o.delivery_fee, 0)
            - COALESCE(o.discount_amount, 0) - COALESCE(o.deposit_paid, 0)
            + COALESCE(o.cod_receivable_adjustment, 0), 3
          ))
        ELSE 0
      END AS cod_amount
    FROM public.orders o
    JOIN public.journal_entries sje ON sje.id = o.sales_journal_entry_id
    LEFT JOIN public.courier_settlements cs ON cs.id = o.cod_settlement_id
    LEFT JOIN public.journal_entries csje ON csje.id = cs.journal_entry_id
    WHERE o.restaurant_id = p_restaurant_id
      AND o.sales_journal_entry_id IS NOT NULL
      AND sje.status IN ('posted', 'reversed')
      AND sje.posting_date <= v_as_of
      AND o.status NOT IN ('delivery_failed', 'failed_delivery', 'cancelled')
      AND (o.cod_settled = false OR csje.posting_date > v_as_of)
  )
  SELECT COALESCE(SUM(cod_amount), 0)::NUMERIC(15,3)
  INTO v_sub_cod
  FROM open_cod_orders
  WHERE cod_amount > 0;

  v_cod_var := ROUND(v_gl_cod - v_sub_cod, 3);

  WITH open_cod_orders AS (
    SELECT
      o.id,
      o.courier_id,
      CASE
        WHEN EXISTS (SELECT 1 FROM public.order_payments op WHERE op.order_id = o.id) THEN
          CASE
            WHEN EXISTS (
              SELECT 1 FROM public.order_payments op
              JOIN public.chart_of_accounts oa ON oa.id = op.gl_account_id
              WHERE op.order_id = o.id AND oa.system_key = 'COD_RECEIVABLE'
            ) THEN
              GREATEST(0, ROUND(
                COALESCE((
                  SELECT SUM(op.gross_amount)
                  FROM public.order_payments op
                  JOIN public.chart_of_accounts oa ON oa.id = op.gl_account_id
                  WHERE op.order_id = o.id AND oa.system_key = 'COD_RECEIVABLE'
                ), 0) + COALESCE(o.cod_receivable_adjustment, 0), 3
              ))
            ELSE 0
          END
        WHEN o.payment_method = 'cod' THEN
          GREATEST(0, ROUND(
            COALESCE(o.subtotal_amount, 0) + COALESCE(o.delivery_fee, 0)
            - COALESCE(o.discount_amount, 0) - COALESCE(o.deposit_paid, 0)
            + COALESCE(o.cod_receivable_adjustment, 0), 3
          ))
        ELSE 0
      END AS cod_amount
    FROM public.orders o
    JOIN public.journal_entries sje ON sje.id = o.sales_journal_entry_id
    LEFT JOIN public.courier_settlements cs ON cs.id = o.cod_settlement_id
    LEFT JOIN public.journal_entries csje ON csje.id = cs.journal_entry_id
    WHERE o.restaurant_id = p_restaurant_id
      AND o.sales_journal_entry_id IS NOT NULL
      AND sje.status IN ('posted', 'reversed')
      AND sje.posting_date <= v_as_of
      AND o.status NOT IN ('delivery_failed', 'failed_delivery', 'cancelled')
      AND (o.cod_settled = false OR csje.posting_date > v_as_of)
  ),
  cb AS (
    SELECT
      c.id AS courier_id,
      c.full_name AS courier_name,
      COUNT(o.id) FILTER (WHERE o.cod_amount > 0)::INTEGER AS unsettled_orders,
      COALESCE(SUM(o.cod_amount), 0)::NUMERIC(15,3) AS cod_pending
    FROM public.couriers c
    LEFT JOIN open_cod_orders o ON o.courier_id = c.id AND o.cod_amount > 0
    WHERE c.restaurant_id = p_restaurant_id
    GROUP BY c.id, c.full_name
    ORDER BY cod_pending DESC, c.full_name ASC
  )
  SELECT COALESCE(jsonb_agg(to_jsonb(cb)), '[]'::jsonb)
  INTO v_courier_rows
  FROM cb;

  -- 5. Customers AR Subledger (1140 — Point-in-time)
  SELECT COALESCE(SUM(ROUND(
    COALESCE(o.ar_balance_due, 0)
    + COALESCE((
        SELECT SUM(cp.amount)
        FROM public.customer_payments cp
        JOIN public.journal_entries cpje ON cpje.id = cp.journal_entry_id
        WHERE cp.order_id = o.id
          AND cpje.status IN ('posted', 'reversed')
          AND cpje.posting_date > v_as_of
      ), 0)
    + COALESCE((
        SELECT SUM(cwt.amount)
        FROM public.customer_wallet_transactions cwt
        JOIN public.journal_entries wje ON wje.id = cwt.journal_entry_id
        WHERE cwt.order_id = o.id
          AND cwt.tx_type = 'order_redemption'
          AND wje.status IN ('posted', 'reversed')
          AND wje.posting_date > v_as_of
      ), 0), 3
  )), 0)::NUMERIC(15,3)
  INTO v_sub_ar
  FROM public.orders o
  JOIN public.journal_entries sje ON sje.id = o.sales_journal_entry_id
  WHERE o.restaurant_id = p_restaurant_id
    AND o.sales_journal_entry_id IS NOT NULL
    AND sje.status IN ('posted', 'reversed')
    AND sje.posting_date <= v_as_of
    AND o.status NOT IN ('delivery_failed', 'failed_delivery', 'cancelled')
    AND (
      COALESCE(o.ar_balance_due, 0) > 0
      OR COALESCE(o.ar_paid_amount, 0) > 0
    );

  v_ar_var := ROUND(v_gl_ar - v_sub_ar, 3);

  -- 6. Suppliers AP Subledger (2110 — Point-in-time incl. cash_discount & advance applications)
  SELECT COALESCE(SUM(ROUND(
    pi.balance_due
    + COALESCE((
        SELECT SUM(sp.amount + COALESCE(sp.cash_discount, 0))
        FROM public.supplier_payments sp
        JOIN public.journal_entries spje ON spje.id = sp.journal_entry_id
        WHERE sp.purchase_invoice_id = pi.id
          AND spje.status IN ('posted', 'reversed')
          AND spje.posting_date > v_as_of
      ), 0)
    + COALESCE((
        SELECT SUM(saa.amount)
        FROM public.supplier_advance_applications saa
        JOIN public.journal_entries saaje ON saaje.id = saa.journal_entry_id
        WHERE saa.purchase_invoice_id = pi.id
          AND saaje.status IN ('posted', 'reversed')
          AND saaje.posting_date > v_as_of
      ), 0), 3
  )), 0)::NUMERIC(15,3)
  INTO v_sub_ap
  FROM public.purchase_invoices pi
  JOIN public.journal_entries pije ON pije.id = pi.journal_entry_id
  WHERE pi.restaurant_id = p_restaurant_id
    AND pi.invoice_type = 'purchase'
    AND pi.status = 'posted'
    AND pije.status IN ('posted', 'reversed')
    AND pije.posting_date <= v_as_of;

  v_ap_var := ROUND(v_gl_ap - v_sub_ap, 3);

  -- 7. Supplier Advances Subledger (1150 — Point-in-time)
  SELECT COALESCE(SUM(ROUND(
    sa.amount
    - COALESCE((
        SELECT SUM(saa.amount)
        FROM public.supplier_advance_applications saa
        JOIN public.journal_entries saaje ON saaje.id = saa.journal_entry_id
        WHERE saa.supplier_advance_id = sa.id
          AND saaje.status IN ('posted', 'reversed')
          AND saaje.posting_date <= v_as_of
      ), 0), 3
  )), 0)::NUMERIC(15,3)
  INTO v_sub_sadv
  FROM public.supplier_advances sa
  JOIN public.journal_entries saje ON saje.id = sa.journal_entry_id
  WHERE sa.restaurant_id = p_restaurant_id
    AND saje.status IN ('posted', 'reversed')
    AND saje.posting_date <= v_as_of;

  v_sadv_var := ROUND(v_gl_sadv - v_sub_sadv, 3);

  -- 8. Customer Deposits Subledger (2120 — Point-in-time)
  SELECT COALESCE(SUM(ROUND(COALESCE(o.deposit_paid, 0), 3)), 0)::NUMERIC(15,3)
  INTO v_sub_dep
  FROM public.orders o
  JOIN public.journal_entries dje ON dje.id = o.deposit_journal_entry_id
  LEFT JOIN public.journal_entries sje ON sje.id = o.sales_journal_entry_id
  WHERE o.restaurant_id = p_restaurant_id
    AND o.deposit_journal_entry_id IS NOT NULL
    AND COALESCE(o.deposit_paid, 0) > 0
    AND dje.status IN ('posted', 'reversed')
    AND dje.posting_date <= v_as_of
    AND o.status NOT IN ('draft', 'cancelled', 'delivery_failed', 'failed_delivery')
    AND (o.sales_journal_entry_id IS NULL OR sje.posting_date > v_as_of);

  v_dep_var := ROUND(v_gl_dep - v_sub_dep, 3);

  -- 9. Customer Wallets Subledger (2125 — Point-in-time)
  SELECT COALESCE(SUM(cwt.signed_delta), 0)::NUMERIC(15,3)
  INTO v_sub_wlt
  FROM public.customer_wallet_transactions cwt
  JOIN public.journal_entries wje ON wje.id = cwt.journal_entry_id
  WHERE cwt.restaurant_id = p_restaurant_id
    AND wje.status IN ('posted', 'reversed')
    AND wje.posting_date <= v_as_of;

  v_wlt_var := ROUND(v_gl_wlt - v_sub_wlt, 3);

  -- 10. Accrued Expenses Subledger (2130 — Point-in-time + Opening Accruals)
  SELECT COALESCE(SUM(ROUND(
    oe.amount
    - COALESCE((
        SELECT SUM(aes.amount)
        FROM public.accrued_expense_settlements aes
        JOIN public.journal_entries aesje ON aesje.id = aes.journal_entry_id
        WHERE aes.expense_id = oe.id
          AND aesje.status IN ('posted', 'reversed')
          AND aesje.posting_date <= v_as_of
      ), 0), 3
  )), 0)::NUMERIC(15,3)
  INTO v_sub_accr_opex
  FROM public.operating_expenses oe
  JOIN public.journal_entries oeje ON oeje.id = oe.journal_entry_id
  WHERE oe.restaurant_id = p_restaurant_id
    AND oe.is_accrued = true
    AND oeje.status IN ('posted', 'reversed')
    AND oeje.posting_date <= v_as_of;

  v_sub_accr := ROUND(v_sub_accr_opex + v_open_accr_gl, 3);
  v_accr_var := ROUND(v_gl_accr - v_sub_accr, 3);

  -- 11. Courier Payable Subledger (2140 — Point-in-time)
  SELECT COALESCE(SUM(ROUND(COALESCE(o.delivery_fee, 0), 3)), 0)::NUMERIC(15,3)
  INTO v_sub_cpay
  FROM public.orders o
  JOIN public.journal_entries sje ON sje.id = o.sales_journal_entry_id
  LEFT JOIN public.courier_settlements cs ON cs.id = o.cod_settlement_id
  LEFT JOIN public.journal_entries csje ON csje.id = cs.journal_entry_id
  WHERE o.restaurant_id = p_restaurant_id
    AND o.sales_journal_entry_id IS NOT NULL
    AND sje.status IN ('posted', 'reversed')
    AND sje.posting_date <= v_as_of
    AND o.delivery_fee_mode = 'third_party_courier'
    AND COALESCE(o.delivery_fee, 0) > 0
    AND o.status NOT IN ('delivery_failed', 'failed_delivery', 'cancelled')
    AND (o.cod_settled = false OR csje.posting_date > v_as_of);

  v_cpay_var := ROUND(v_gl_cpay - v_sub_cpay, 3);

  -- 12. Fixed Assets / PPE Subledger (1510..1530 & 1590 — Point-in-time)
  SELECT
    COALESCE(SUM(fa.acquisition_cost), 0)::NUMERIC(15,3),
    COALESCE(SUM(ROUND(
      fa.accumulated_depreciation
      - COALESCE((
          SELECT SUM(fad.depreciation_amount)
          FROM public.fixed_asset_depreciations fad
          JOIN public.journal_entries fadje ON fadje.id = fad.journal_entry_id
          WHERE fad.fixed_asset_id = fa.id
            AND fadje.status IN ('posted', 'reversed')
            AND fadje.posting_date > v_as_of
        ), 0), 3
    )), 0)::NUMERIC(15,3)
  INTO v_sub_ppe_cost, v_sub_ppe_accum
  FROM public.fixed_assets fa
  LEFT JOIN public.journal_entries aje ON aje.id = fa.acquisition_journal_entry_id
  LEFT JOIN public.journal_entries dje ON dje.id = fa.disposal_journal_entry_id
  WHERE fa.restaurant_id = p_restaurant_id
    AND COALESCE(aje.posting_date, fa.acquisition_date) <= v_as_of
    AND (fa.status <> 'disposed' OR COALESCE(dje.posting_date, fa.disposal_date) > v_as_of);

  v_ppe_cost_var  := ROUND(v_gl_ppe_cost  - v_sub_ppe_cost, 3);
  v_ppe_accum_var := ROUND(v_gl_ppe_accum - v_sub_ppe_accum, 3);
  v_ppe_ok        := (v_ppe_cost_var = 0 AND v_ppe_accum_var = 0);

  -- Tally all 12 checks (strict 0.000 variance)
  IF v_tb_var = 0    THEN v_checks_passed := v_checks_passed + 1; ELSE v_unreconciled := array_append(v_unreconciled, 'trial_balance'); END IF;
  IF v_bs_var = 0    THEN v_checks_passed := v_checks_passed + 1; ELSE v_unreconciled := array_append(v_unreconciled, 'balance_sheet'); END IF;
  IF v_inv_var = 0   THEN v_checks_passed := v_checks_passed + 1; ELSE v_unreconciled := array_append(v_unreconciled, 'inventory'); END IF;
  IF v_cod_var = 0   THEN v_checks_passed := v_checks_passed + 1; ELSE v_unreconciled := array_append(v_unreconciled, 'cod'); END IF;
  IF v_ar_var = 0    THEN v_checks_passed := v_checks_passed + 1; ELSE v_unreconciled := array_append(v_unreconciled, 'customers_ar'); END IF;
  IF v_ap_var = 0    THEN v_checks_passed := v_checks_passed + 1; ELSE v_unreconciled := array_append(v_unreconciled, 'suppliers_ap'); END IF;
  IF v_sadv_var = 0  THEN v_checks_passed := v_checks_passed + 1; ELSE v_unreconciled := array_append(v_unreconciled, 'supplier_advances'); END IF;
  IF v_dep_var = 0   THEN v_checks_passed := v_checks_passed + 1; ELSE v_unreconciled := array_append(v_unreconciled, 'customer_deposits'); END IF;
  IF v_wlt_var = 0   THEN v_checks_passed := v_checks_passed + 1; ELSE v_unreconciled := array_append(v_unreconciled, 'customer_wallets'); END IF;
  IF v_accr_var = 0  THEN v_checks_passed := v_checks_passed + 1; ELSE v_unreconciled := array_append(v_unreconciled, 'accrued_expenses'); END IF;
  IF v_cpay_var = 0  THEN v_checks_passed := v_checks_passed + 1; ELSE v_unreconciled := array_append(v_unreconciled, 'courier_payable'); END IF;
  IF v_ppe_ok        THEN v_checks_passed := v_checks_passed + 1; ELSE v_unreconciled := array_append(v_unreconciled, 'fixed_assets_ppe'); END IF;

  RETURN jsonb_build_object(
    'ok', true,
    'as_of_date', v_as_of,
    'is_historical', (v_as_of < v_today),
    'tolerance', 0.000,
    'liquidity', jsonb_build_object(
      'cash_gl', v_gl_cash,
      'pos_drawer_gl', v_gl_drawer,
      'bank_gl', v_gl_bank,
      'clearing_gl', v_gl_clearing,
      'all_treasuries_gl', v_gl_all_tr,
      'total_liquidity', ROUND(v_gl_cash + v_gl_drawer + v_gl_bank + v_gl_clearing, 3)
    ),
    'treasuries', v_treasuries,
    'trial_balance', jsonb_build_object(
      'total_debit', v_tb_debit,
      'total_credit', v_tb_credit,
      'variance', v_tb_var,
      'is_reconciled', (v_tb_var = 0)
    ),
    'balance_sheet', jsonb_build_object(
      'total_assets', v_bs_assets,
      'total_liabilities_and_equity', v_bs_liab_eq,
      'variance', v_bs_var,
      'is_reconciled', (v_bs_var = 0)
    ),
    'inventory', jsonb_build_object(
      'gl_balance', v_gl_inv,
      'subledger_valuation', v_sub_inv,
      'variance', v_inv_var,
      'is_reconciled', (v_inv_var = 0)
    ),
    'cod', jsonb_build_object(
      'gl_balance', v_gl_cod,
      'unsettled_orders_total', v_sub_cod,
      'variance', v_cod_var,
      'is_reconciled', (v_cod_var = 0),
      'couriers', v_courier_rows
    ),
    'customers_ar', jsonb_build_object(
      'gl_balance', v_gl_ar,
      'subledger_total', v_sub_ar,
      'variance', v_ar_var,
      'is_reconciled', (v_ar_var = 0)
    ),
    'suppliers_ap', jsonb_build_object(
      'gl_balance', v_gl_ap,
      'open_invoices_total', v_sub_ap,
      'variance', v_ap_var,
      'is_reconciled', (v_ap_var = 0)
    ),
    'supplier_advances', jsonb_build_object(
      'gl_balance', v_gl_sadv,
      'subledger_total', v_sub_sadv,
      'variance', v_sadv_var,
      'is_reconciled', (v_sadv_var = 0)
    ),
    'customer_deposits', jsonb_build_object(
      'gl_balance', v_gl_dep,
      'subledger_total', v_sub_dep,
      'variance', v_dep_var,
      'is_reconciled', (v_dep_var = 0)
    ),
    'customer_wallets', jsonb_build_object(
      'gl_balance', v_gl_wlt,
      'subledger_total', v_sub_wlt,
      'variance', v_wlt_var,
      'is_reconciled', (v_wlt_var = 0)
    ),
    'accrued_expenses', jsonb_build_object(
      'gl_balance', v_gl_accr,
      'subledger_total', v_sub_accr,
      'opex_accrued_open', v_sub_accr_opex,
      'opening_accruals_gl', v_open_accr_gl,
      'variance', v_accr_var,
      'is_reconciled', (v_accr_var = 0)
    ),
    'courier_payable', jsonb_build_object(
      'gl_balance', v_gl_cpay,
      'subledger_total', v_sub_cpay,
      'variance', v_cpay_var,
      'is_reconciled', (v_cpay_var = 0)
    ),
    'fixed_assets_ppe', jsonb_build_object(
      'cost_gl', v_gl_ppe_cost,
      'cost_subledger', v_sub_ppe_cost,
      'cost_variance', v_ppe_cost_var,
      'accum_depr_gl', v_gl_ppe_accum,
      'accum_depr_subledger', v_sub_ppe_accum,
      'accum_depr_variance', v_ppe_accum_var,
      'nbv_gl', ROUND(v_gl_ppe_cost - v_gl_ppe_accum, 3),
      'nbv_subledger', ROUND(v_sub_ppe_cost - v_sub_ppe_accum, 3),
      'nbv_variance', ROUND((v_gl_ppe_cost - v_gl_ppe_accum) - (v_sub_ppe_cost - v_sub_ppe_accum), 3),
      'is_reconciled', v_ppe_ok
    ),
    'summary', jsonb_build_object(
      'checks_total', v_checks_total,
      'checks_passed', v_checks_passed,
      'checks_failed', v_checks_total - v_checks_passed,
      'all_reconciled', (v_checks_passed = v_checks_total),
      'unreconciled_keys', to_jsonb(v_unreconciled)
    ),
    'all_reconciled', (v_checks_passed = v_checks_total)
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.get_reconciliation_report(UUID, DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_reconciliation_report(UUID, DATE) TO authenticated;

COMMIT;
