-- =============================================================================
-- 061 v8.5.1 — Restore the AUD-05 direct-write guard on public.orders (P0)
-- =============================================================================
-- Migration 034 (v7.6 AUD-05) made trg_orders_posted_invoice_guard fire
-- BEFORE INSERT OR UPDATE OR DELETE and, for the API roles (anon /
-- authenticated), rejected direct INSERTs and direct changes to status,
-- payment, courier, COD and money columns.
--
-- Migration 057 (v8.5.0-P2, draft orders) rewrote guard_posted_order_invoice()
-- to add the draft/gapless-sequence DELETE rules, but:
--   1. recreated the trigger as BEFORE UPDATE OR DELETE (INSERT dropped), and
--      removed the DIRECT_ORDER_INSERT_FORBIDDEN branch;
--   2. dropped courier_id, payment_status, payment_method, cod_settlement_id,
--      deposit_journal_entry_id and deposit_stock_reserved from the
--      direct-UPDATE guard.
-- Because "authenticated" keeps table INSERT/UPDATE on orders and the
-- managers_insert_orders / managers_update_orders RLS policies allow owners and
-- managers, a manager could POST /rest/v1/orders a "delivered + paid" order at
-- any price (bypassing stock, gapless numbering and the F-05 price check), or
-- PATCH payment_status / payment_method / courier_id on an existing order.
--
-- This migration keeps every 057 rule and restores the 034 ones, and also
-- guards columns added after 034: display_number (gapless sequence, 057) and
-- ar_paid_amount / ar_balance_due (customer credit, 042).
--
-- Safe for the application: no admin/storefront JS writes public.orders over
-- REST, and all 23 functions that INSERT/UPDATE orders are SECURITY DEFINER
-- (current_user is the owner there, not anon/authenticated). Edge functions
-- use service_role. The function itself must stay SECURITY INVOKER so that
-- current_user reflects the caller.
-- Idempotent.
-- =============================================================================

BEGIN;

CREATE OR REPLACE FUNCTION public.guard_posted_order_invoice()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
  -- 034 AUD-05: orders are only created through the approved RPCs
  -- (create_odoo_store_order, create_draft_order, ...), never directly.
  IF TG_OP = 'INSERT' THEN
    IF current_user IN ('anon', 'authenticated') THEN
      RAISE EXCEPTION 'DIRECT_ORDER_INSERT_FORBIDDEN: لا يمكن إنشاء الطلبات مباشرة — استخدم دالة create_odoo_store_order أو create_draft_order المعتمدة';
    END IF;
    RETURN NEW;
  END IF;

  -- 057: posted invoices and numbered orders are never deleted (no sequence gaps)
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

  -- Posted invoice amounts and numbers are immutable for everyone (credit note instead)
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

  -- API roles may not change status, payment, courier, COD, sequence or money columns directly
  IF TG_OP = 'UPDATE' AND current_user IN ('anon', 'authenticated') THEN
    IF NEW.status                       IS DISTINCT FROM OLD.status
       OR NEW.courier_id                IS DISTINCT FROM OLD.courier_id                -- restored (034)
       OR NEW.payment_status            IS DISTINCT FROM OLD.payment_status            -- restored (034)
       OR NEW.payment_method            IS DISTINCT FROM OLD.payment_method            -- restored (034)
       OR NEW.cod_settlement_id         IS DISTINCT FROM OLD.cod_settlement_id         -- restored (034)
       OR NEW.deposit_journal_entry_id  IS DISTINCT FROM OLD.deposit_journal_entry_id  -- restored (034)
       OR NEW.deposit_stock_reserved    IS DISTINCT FROM OLD.deposit_stock_reserved    -- restored (034)
       OR NEW.display_number            IS DISTINCT FROM OLD.display_number            -- new: gapless sequence (057)
       OR NEW.ar_paid_amount            IS DISTINCT FROM OLD.ar_paid_amount            -- new: customer credit (042)
       OR NEW.ar_balance_due            IS DISTINCT FROM OLD.ar_balance_due            -- new: customer credit (042)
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
      RAISE EXCEPTION 'DIRECT_ORDER_FINANCIAL_UPDATE_FORBIDDEN: لا يمكن تعديل الحالة أو بيانات الدفع أو المندوب أو الرقم التسلسلي أو المبالغ المالية للطلب مباشرة — استخدم دوال النظام المعتمدة';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.guard_posted_order_invoice() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_orders_posted_invoice_guard ON public.orders;
CREATE TRIGGER trg_orders_posted_invoice_guard
  BEFORE INSERT OR UPDATE OR DELETE ON public.orders
  FOR EACH ROW EXECUTE FUNCTION public.guard_posted_order_invoice();

COMMIT;
