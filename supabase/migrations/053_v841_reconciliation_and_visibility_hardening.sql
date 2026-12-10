-- ============================================================================
-- Migration 053: v8.4.1-P0 Exact 0.000 LYD IAS 2 Reconciliation,
--                Storefront Visibility Lockdown & Legacy Overload Cleanup
-- ============================================================================
-- Idempotent migration (safe to run multiple times).
-- Fixes:
--   DEF-01: Widen moving_avg_cost to NUMERIC(18,6) + telescoping 3dp COGS +
--           unposted-order inventory subledger parity (0.000 LYD exact match).
--   DEF-02: Block anon storefront orders on show_in_storefront = false items.
--   DEF-03: Exclude show_in_storefront = false items from Meta Catalog Feed,
--           llms-txt payload, and public_read_active_variants RLS policy.
--   DEF-08: Drop stale overloaded RPC signatures to eliminate PostgREST ambiguity.
-- ============================================================================

-- 1. Widen product_variants.moving_avg_cost from NUMERIC(14,4) to NUMERIC(18,6)
DROP VIEW IF EXISTS public.v_ai_variants;

ALTER TABLE public.product_variants
  ALTER COLUMN moving_avg_cost TYPE NUMERIC(18,6);

CREATE OR REPLACE VIEW public.v_ai_variants AS
SELECT pv.id,
    pv.restaurant_id,
    pv.product_id,
    pv.sku,
    pv.barcode,
    pv.size,
    pv.color,
    pv.color_hex,
    pv.price,
    pv.price_extra,
    pv.cost_price,
    pv.moving_avg_cost,
    pv.stock_qty,
    pv.reserved_qty,
    GREATEST(pv.stock_qty - COALESCE(pv.reserved_qty, 0), 0) AS available_qty,
    pv.reorder_level,
    pv.is_active,
    pv.is_dynamic,
    pv.created_at,
    pv.updated_at
   FROM product_variants pv
  WHERE pv.restaurant_id = NULLIF(current_setting('app.ai_restaurant_id'::text, true), ''::text)::uuid;;

REVOKE ALL ON public.v_ai_variants FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.v_ai_variants TO service_role;

-- 2. DEF-03: Tighten public_read_active_variants RLS to require show_in_storefront = true
DROP POLICY IF EXISTS public_read_active_variants ON public.product_variants;
CREATE POLICY public_read_active_variants ON public.product_variants
  FOR SELECT TO anon, authenticated
  USING (
    is_active = true
    AND EXISTS (
      SELECT 1
      FROM public.products p
      JOIN public.restaurants r ON r.id = p.restaurant_id
      WHERE p.id = product_variants.product_id
        AND p.restaurant_id = product_variants.restaurant_id
        AND p.is_active = true
        AND COALESCE(p.show_in_storefront, true) = true
        AND r.is_active = true
    )
  );

-- 3. DEF-08: Drop legacy duplicate RPC overloads (unified latest signatures remain)
DROP FUNCTION IF EXISTS public.create_odoo_store_order(
  UUID, TEXT, TEXT, TEXT, TEXT, DOUBLE PRECISION, DOUBLE PRECISION,
  NUMERIC, NUMERIC, TEXT, JSONB, UUID, TEXT, TEXT
);
DROP FUNCTION IF EXISTS public.post_return_or_exchange_accounting(
  UUID, TEXT, INTEGER, BOOLEAN, UUID, TEXT, TEXT, DATE, TEXT
);
DROP FUNCTION IF EXISTS public.track_order_public(UUID, TEXT);

-- 4. DEF-01: post_purchase_invoice (6dp moving_avg_cost)
CREATE OR REPLACE FUNCTION public.post_purchase_invoice(p_restaurant_id uuid, p_supplier_id uuid, p_invoice_date date, p_payment_method text, p_lines jsonb, p_freight_cost numeric DEFAULT 0, p_discount_amount numeric DEFAULT 0, p_paid_now numeric DEFAULT 0, p_supplier_invoice_no text DEFAULT ''::text, p_due_date date DEFAULT NULL::date, p_notes text DEFAULT ''::text, p_idempotency_key text DEFAULT NULL::text, p_currency_code text DEFAULT 'LYD'::text, p_exchange_rate numeric DEFAULT 1, p_payment_method_id uuid DEFAULT NULL::uuid, p_treasury_id uuid DEFAULT NULL::uuid, p_payment_splits jsonb DEFAULT NULL::jsonb, p_apply_advance_amount numeric DEFAULT 0)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_existing        RECORD;
  v_sup             RECORD;
  v_inv_id          UUID := gen_random_uuid();
  v_inv_number      TEXT;
  v_currency        TEXT := UPPER(COALESCE(NULLIF(btrim(p_currency_code), ''), 'LYD'));
  v_fx_rate         NUMERIC(12,6);
  v_foreign_freight NUMERIC(15,3) := ROUND(COALESCE(p_freight_cost, 0), 3);
  v_foreign_disc    NUMERIC(15,3) := ROUND(COALESCE(p_discount_amount, 0), 3);
  v_foreign_sub     NUMERIC(15,3) := 0;
  v_foreign_total   NUMERIC(15,3) := 0;
  v_freight         NUMERIC(15,3) := 0;
  v_discount        NUMERIC(15,3) := 0;
  v_subtotal        NUMERIC(15,3) := 0;
  v_total_amount    NUMERIC(15,3) := 0;
  v_paid_amount     NUMERIC(15,3) := 0;
  v_balance_due     NUMERIC(15,3) := 0;
  v_apply_adv_req   NUMERIC(15,3) := ROUND(COALESCE(p_apply_advance_amount, 0), 3);
  v_applied_adv_tot NUMERIC(15,3) := 0;
  v_adv_need        NUMERIC(15,3) := 0;
  v_adv_take        NUMERIC(15,3) := 0;
  v_adv_rec         RECORD;
  v_app_num         TEXT;
  v_net_adj         NUMERIC(15,3) := 0;
  v_alloc_running   NUMERIC(15,3) := 0;
  v_line_count      INTEGER := 0;
  v_line_idx        INTEGER := 0;
  v_rec             RECORD;
  v_var             RECORD;
  v_line_base       NUMERIC(15,3);
  v_line_adj        NUMERIC(15,3);
  v_line_cap_total  NUMERIC(15,3);
  v_unit_cost_lyd   NUMERIC(12,4);
  v_eff_unit_cost   NUMERIC(12,4);
  v_alloc_freight_u NUMERIC(12,4);
  v_new_qty         INTEGER;
  v_new_avg         NUMERIC(18,6);
  v_je_lines        JSONB := '[]'::jsonb;
  v_je_res          JSONB;
  v_fx_note         TEXT := '';
  v_chan            RECORD;
  v_split           JSONB;
  v_split_idx       INTEGER := 0;
  v_split_amt       NUMERIC(15,3);
  v_split_paid_sum  NUMERIC(15,3) := 0;
  v_split_credit    NUMERIC(15,3) := 0;
  v_hdr_pm          TEXT := LOWER(btrim(COALESCE(p_payment_method, '')));
  v_hdr_pm_id       UUID := NULL;
  v_hdr_treasury_id UUID := NULL;
  v_has_splits      BOOLEAN := (p_payment_splits IS NOT NULL AND jsonb_typeof(p_payment_splits) = 'array' AND jsonb_array_length(p_payment_splits) > 0);
  v_pip_rows        JSONB := '[]'::jsonb;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: ترحيل فواتير المشتريات يتطلب صلاحية المالك أو المدير';
  END IF;

  IF v_currency NOT IN ('LYD', 'USD', 'EUR', 'TRY') THEN
    RAISE EXCEPTION 'INVALID_CURRENCY: العملة المدعومة هي LYD أو USD أو EUR أو TRY فقط';
  END IF;

  IF v_currency = 'LYD' THEN
    v_fx_rate := 1.000000;
  ELSE
    v_fx_rate := ROUND(COALESCE(p_exchange_rate, 0), 6);
    IF v_fx_rate <= 0 THEN
      RAISE EXCEPTION 'INVALID_EXCHANGE_RATE: سعر الصرف يجب أن يكون أكبر من صفر للعملة %', v_currency;
    END IF;
    v_fx_note := ' [' || v_currency || ' @ ' || v_fx_rate::TEXT || ']';
  END IF;

  IF v_foreign_freight < 0 OR v_foreign_disc < 0 OR COALESCE(p_paid_now, 0) < 0 OR v_apply_adv_req < 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: لا يمكن إدخال مبالغ سالبة في فاتورة الشراء';
  END IF;

  IF p_lines IS NULL OR jsonb_typeof(p_lines) <> 'array' OR jsonb_array_length(p_lines) < 1 THEN
    RAISE EXCEPTION 'EMPTY_PURCHASE_LINES: يجب أن تحتوي فاتورة الشراء على صنف واحد على الأقل';
  END IF;

  -- Idempotency check
  IF p_idempotency_key IS NOT NULL THEN
    SELECT id, invoice_number, journal_entry_id, total_amount, balance_due, currency_code, exchange_rate, foreign_total
    INTO v_existing
    FROM public.purchase_invoices
    WHERE restaurant_id = p_restaurant_id
      AND idempotency_key = p_idempotency_key
    LIMIT 1;

    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'purchase_invoice_id', v_existing.id,
        'invoice_number', v_existing.invoice_number,
        'journal_entry_id', v_existing.journal_entry_id,
        'currency_code', v_existing.currency_code,
        'exchange_rate', v_existing.exchange_rate,
        'foreign_total', v_existing.foreign_total,
        'total_amount', v_existing.total_amount,
        'balance_due', v_existing.balance_due
      );
    END IF;
  END IF;

  -- Validate supplier belongs to tenant and is active
  SELECT id, name, payment_terms_days, is_active
  INTO v_sup
  FROM public.suppliers
  WHERE id = p_supplier_id AND restaurant_id = p_restaurant_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'SUPPLIER_NOT_FOUND: المورد غير موجود في هذا المتجر';
  END IF;
  IF NOT v_sup.is_active THEN
    RAISE EXCEPTION 'SUPPLIER_INACTIVE: المورد (%) غير نشط', v_sup.name;
  END IF;

  -- Ensure COA seeded before resolving payment channels
  PERFORM public.seed_default_coa(p_restaurant_id);

  -- AUD-15: Pre-validate lines using ROUND(unit_cost, 4) to match loop calculation exactly
  SELECT
    COUNT(*),
    COALESCE(SUM(ROUND((elem->>'qty')::INTEGER * ROUND((elem->>'unit_cost')::NUMERIC, 4), 3)), 0),
    COALESCE(SUM(ROUND((elem->>'qty')::INTEGER * ROUND((elem->>'unit_cost')::NUMERIC, 4) * v_fx_rate, 3)), 0)
  INTO v_line_count, v_foreign_sub, v_subtotal
  FROM jsonb_array_elements(p_lines) AS elem;

  IF v_foreign_sub <= 0 OR v_subtotal <= 0 THEN
    RAISE EXCEPTION 'INVALID_SUBTOTAL: إجمالي أصناف الفاتورة يجب أن يكون أكبر من صفر';
  END IF;
  IF v_foreign_disc > v_foreign_sub THEN
    RAISE EXCEPTION 'INVALID_DISCOUNT: الخصم التجاري (%) أكبر من إجمالي الأصناف (%)', v_foreign_disc, v_foreign_sub;
  END IF;

  -- IAS 2.11: Trade discount is deducted before capitalizing inventory; freight is added
  v_foreign_total := ROUND(v_foreign_sub - v_foreign_disc + v_foreign_freight, 3);
  v_freight       := ROUND(v_foreign_freight * v_fx_rate, 3);
  v_discount      := ROUND(v_foreign_disc * v_fx_rate, 3);
  v_total_amount  := ROUND(v_subtotal - v_discount + v_freight, 3);

  IF v_total_amount <= 0 THEN
    RAISE EXCEPTION 'INVALID_TOTAL: صافي فاتورة الشراء يجب أن يكون أكبر من صفر';
  END IF;

  v_inv_number := public.next_accounting_number(
    p_restaurant_id, 'PUR', EXTRACT(YEAR FROM p_invoice_date)::INTEGER
  );

  -- Build balanced double-entry journal lines (IAS 2: DR Inventory = net capitalized cost in LYD)
  v_je_lines := jsonb_build_array(jsonb_build_object(
    'system_key', 'INVENTORY',
    'debit', v_total_amount,
    'credit', 0,
    'memo', 'إدخال مشتريات للمخزون (IAS 2) — ' || v_inv_number || v_fx_note
  ));

  -- Optional automatic FIFO application of open Supplier Advances (GL 1150)
  IF v_apply_adv_req > 0 THEN
    IF v_apply_adv_req > v_total_amount THEN
      RAISE EXCEPTION 'OVERPAYMENT_NOT_ALLOWED: مبلغ تسوية الدفعة المقدمة (%) يتجاوز إجمالي الفاتورة (%)', v_apply_adv_req, v_total_amount;
    END IF;
    v_adv_need := v_apply_adv_req;
    FOR v_adv_rec IN
      SELECT id, remaining_amount
      FROM public.supplier_advances
      WHERE restaurant_id = p_restaurant_id
        AND supplier_id = p_supplier_id
        AND status IN ('open', 'partially_applied')
        AND remaining_amount > 0
      ORDER BY advance_date ASC, created_at ASC, id ASC
      FOR UPDATE
    LOOP
      EXIT WHEN v_adv_need <= 0;
      v_adv_take := LEAST(v_adv_rec.remaining_amount, v_adv_need);
      v_applied_adv_tot := ROUND(v_applied_adv_tot + v_adv_take, 3);
      v_adv_need := ROUND(v_adv_need - v_adv_take, 3);
    END LOOP;

    IF v_applied_adv_tot < v_apply_adv_req THEN
      RAISE EXCEPTION 'INSUFFICIENT_SUPPLIER_ADVANCE: رصيد الدفعات المقدمة المتاح للمورد (%) أقل من المطلوب (%)', v_applied_adv_tot, v_apply_adv_req;
    END IF;

    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'SUPPLIER_ADVANCES',
      'debit', 0,
      'credit', v_applied_adv_tot,
      'party_type', 'supplier',
      'party_id', p_supplier_id,
      'memo', 'تسوية دفعة مقدمة للمورد (1150) — ' || v_sup.name || ' — ' || v_inv_number
    ));
  END IF;

  -- Payment resolution: Mixed splits OR single dynamic/legacy payment method
  IF v_has_splits THEN
    v_hdr_pm := 'mixed';
    FOR v_split IN SELECT value FROM jsonb_array_elements(p_payment_splits)
    LOOP
      v_split_idx := v_split_idx + 1;
      v_split_amt := ROUND(COALESCE((v_split->>'amount')::NUMERIC, 0), 3);
      IF v_split_amt <= 0 THEN
        RAISE EXCEPTION 'INVALID_SPLIT_AMOUNT: مبلغ سطر الدفع رقم % يجب أن يكون أكبر من صفر', v_split_idx;
      END IF;

      SELECT * INTO v_chan
      FROM public._resolve_purchase_payment_channel(
        p_restaurant_id,
        NULLIF(v_split->>'payment_method', ''),
        CASE WHEN NULLIF(v_split->>'payment_method_id', '') IS NOT NULL THEN (v_split->>'payment_method_id')::UUID ELSE NULL END,
        CASE WHEN NULLIF(v_split->>'treasury_id', '') IS NOT NULL THEN (v_split->>'treasury_id')::UUID ELSE NULL END
      );

      IF v_chan.method_type = 'credit' THEN
        v_split_credit := ROUND(v_split_credit + v_split_amt, 3);
      ELSE
        v_split_paid_sum := ROUND(v_split_paid_sum + v_split_amt, 3);
        v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
          'account_id', v_chan.gl_account_id,
          'debit', 0,
          'credit', v_split_amt,
          'party_type', 'supplier',
          'party_id', p_supplier_id,
          'memo', 'سداد مشتريات (' || v_chan.resolved_code || ') — ' || v_sup.name || v_fx_note
        ));
        v_pip_rows := v_pip_rows || jsonb_build_array(jsonb_build_object(
          'line_no', jsonb_array_length(v_pip_rows) + 1,
          'payment_method', v_chan.resolved_code,
          'payment_method_id', v_chan.payment_method_id,
          'treasury_id', v_chan.treasury_id,
          'gl_account_id', v_chan.gl_account_id,
          'amount', v_split_amt,
          'reference_no', COALESCE(btrim(v_split->>'reference_no'), '')
        ));
      END IF;
    END LOOP;

    v_paid_amount := ROUND(v_split_paid_sum + v_applied_adv_tot, 3);
    IF v_paid_amount > v_total_amount THEN
      RAISE EXCEPTION 'OVERPAYMENT_NOT_ALLOWED: مجموع الدفعات (%) يتجاوز إجمالي الفاتورة (%)', v_paid_amount, v_total_amount;
    END IF;
    v_balance_due := ROUND(v_total_amount - v_paid_amount, 3);
    IF v_split_credit > 0 AND v_split_credit <> v_balance_due THEN
      RAISE EXCEPTION 'SPLIT_MISMATCH: مجموع الدفعات + الآجل لا يطابق إجمالي الفاتورة (%)', v_total_amount;
    END IF;

    IF v_balance_due > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
        'system_key', 'AP_SUPPLIERS',
        'debit', 0,
        'credit', v_balance_due,
        'party_type', 'supplier',
        'party_id', p_supplier_id,
        'memo', 'استحقاق ذمة مورد — ' || v_sup.name || v_fx_note
      ));
    END IF;
  ELSE
    SELECT * INTO v_chan
    FROM public._resolve_purchase_payment_channel(
      p_restaurant_id,
      p_payment_method,
      p_payment_method_id,
      p_treasury_id
    );

    v_hdr_pm          := v_chan.resolved_code;
    v_hdr_pm_id       := v_chan.payment_method_id;
    v_hdr_treasury_id := v_chan.treasury_id;

    IF v_chan.method_type <> 'credit' THEN
      -- Immediate full settlement via resolved dynamic treasury (minus any applied advance)
      v_paid_amount := v_total_amount;
      v_balance_due := 0;
      IF ROUND(v_total_amount - v_applied_adv_tot, 3) > 0 THEN
        v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
          'account_id', v_chan.gl_account_id,
          'debit', 0,
          'credit', ROUND(v_total_amount - v_applied_adv_tot, 3),
          'party_type', 'supplier',
          'party_id', p_supplier_id,
          'memo', 'سداد فاتورة شراء (' || v_chan.resolved_code || ') — ' || v_sup.name || v_fx_note
        ));
        v_pip_rows := jsonb_build_array(jsonb_build_object(
          'line_no', 1,
          'payment_method', v_chan.resolved_code,
          'payment_method_id', v_chan.payment_method_id,
          'treasury_id', v_chan.treasury_id,
          'gl_account_id', v_chan.gl_account_id,
          'amount', ROUND(v_total_amount - v_applied_adv_tot, 3),
          'reference_no', ''
        ));
      END IF;
    ELSE
      -- Credit purchase with optional immediate down payment (p_paid_now) and/or applied advance
      v_split_amt := ROUND(COALESCE(p_paid_now, 0), 3);
      v_paid_amount := ROUND(v_split_amt + v_applied_adv_tot, 3);
      IF v_paid_amount > v_total_amount THEN
        RAISE EXCEPTION 'OVERPAYMENT_NOT_ALLOWED: الدفعة المقدمة (%) تتجاوز إجمالي الفاتورة (%)', v_paid_amount, v_total_amount;
      END IF;
      v_balance_due := ROUND(v_total_amount - v_paid_amount, 3);

      IF v_split_amt > 0 THEN
        -- Down payment on credit invoice uses explicit treasury if provided, else main cash (1110)
        SELECT * INTO v_chan
        FROM public._resolve_purchase_payment_channel(
          p_restaurant_id, 'cash', NULL, p_treasury_id
        );
        v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
          'account_id', v_chan.gl_account_id,
          'debit', 0,
          'credit', v_split_amt,
          'party_type', 'supplier',
          'party_id', p_supplier_id,
          'memo', 'دفعة نقدية فورية للمورد — ' || v_sup.name
        ));
        v_pip_rows := jsonb_build_array(jsonb_build_object(
          'line_no', 1,
          'payment_method', v_chan.resolved_code,
          'payment_method_id', v_chan.payment_method_id,
          'treasury_id', v_chan.treasury_id,
          'gl_account_id', v_chan.gl_account_id,
          'amount', v_split_amt,
          'reference_no', ''
        ));
      END IF;

      IF v_balance_due > 0 THEN
        v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
          'system_key', 'AP_SUPPLIERS',
          'debit', 0,
          'credit', v_balance_due,
          'party_type', 'supplier',
          'party_id', p_supplier_id,
          'memo', 'استحقاق ذمة مورد — ' || v_sup.name || v_fx_note
        ));
      END IF;
    END IF;
  END IF;

  -- Post journal entry first (validates open fiscal period & strict 0.000 balance)
  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    p_invoice_date,
    'purchase',
    'فاتورة شراء رقم ' || v_inv_number || ' — المورد: ' || v_sup.name || v_fx_note,
    v_je_lines,
    'purchase_invoices',
    v_inv_id,
    CASE WHEN p_idempotency_key IS NOT NULL THEN 'JE:' || p_idempotency_key ELSE NULL END
  );

  -- Insert invoice header
  INSERT INTO public.purchase_invoices (
    id, restaurant_id, invoice_number, invoice_type, supplier_id,
    supplier_invoice_no, invoice_date, due_date, status,
    payment_method, payment_method_id, treasury_id,
    currency_code, exchange_rate, foreign_total,
    subtotal, freight_cost, discount_amount, total_amount, paid_amount, balance_due,
    journal_entry_id, idempotency_key, notes
  )
  VALUES (
    v_inv_id, p_restaurant_id, v_inv_number, 'purchase', p_supplier_id,
    COALESCE(btrim(p_supplier_invoice_no), ''), p_invoice_date,
    COALESCE(p_due_date, p_invoice_date + v_sup.payment_terms_days),
    'posted',
    v_hdr_pm, v_hdr_pm_id, v_hdr_treasury_id,
    v_currency, v_fx_rate, v_foreign_total,
    v_subtotal, v_freight, v_discount, v_total_amount, v_paid_amount, v_balance_due,
    (v_je_res->>'journal_entry_id')::UUID, p_idempotency_key, COALESCE(btrim(p_notes), '')
  );

  -- Persist normalized payment splits
  FOR v_split IN SELECT value FROM jsonb_array_elements(v_pip_rows)
  LOOP
    INSERT INTO public.purchase_invoice_payments (
      restaurant_id, purchase_invoice_id, line_no,
      payment_method, payment_method_id, treasury_id, gl_account_id,
      amount, reference_no
    )
    VALUES (
      p_restaurant_id, v_inv_id, (v_split->>'line_no')::SMALLINT,
      v_split->>'payment_method',
      CASE WHEN NULLIF(v_split->>'payment_method_id', '') IS NOT NULL THEN (v_split->>'payment_method_id')::UUID ELSE NULL END,
      CASE WHEN NULLIF(v_split->>'treasury_id', '') IS NOT NULL THEN (v_split->>'treasury_id')::UUID ELSE NULL END,
      (v_split->>'gl_account_id')::UUID,
      (v_split->>'amount')::NUMERIC(15,3),
      COALESCE(v_split->>'reference_no', '')
    );
  END LOOP;

  -- Record FIFO supplier advance applications if applied on invoice
  IF v_applied_adv_tot > 0 THEN
    v_adv_need := v_applied_adv_tot;
    FOR v_adv_rec IN
      SELECT id, applied_amount, remaining_amount
      FROM public.supplier_advances
      WHERE restaurant_id = p_restaurant_id
        AND supplier_id = p_supplier_id
        AND status IN ('open', 'partially_applied')
        AND remaining_amount > 0
      ORDER BY advance_date ASC, created_at ASC, id ASC
      FOR UPDATE
    LOOP
      EXIT WHEN v_adv_need <= 0;
      v_adv_take := LEAST(v_adv_rec.remaining_amount, v_adv_need);

      UPDATE public.supplier_advances
      SET applied_amount   = ROUND(applied_amount + v_adv_take, 3),
          remaining_amount = ROUND(remaining_amount - v_adv_take, 3),
          status           = CASE WHEN ROUND(remaining_amount - v_adv_take, 3) = 0 THEN 'applied' ELSE 'partially_applied' END
      WHERE id = v_adv_rec.id;

      v_app_num := public.next_accounting_number(
        p_restaurant_id, 'SAPP', EXTRACT(YEAR FROM p_invoice_date)::INTEGER
      );

      INSERT INTO public.supplier_advance_applications (
        restaurant_id, application_number, supplier_advance_id, supplier_id,
        purchase_invoice_id, application_date, amount, journal_entry_id, notes
      )
      VALUES (
        p_restaurant_id, v_app_num, v_adv_rec.id, p_supplier_id,
        v_inv_id, p_invoice_date, v_adv_take, (v_je_res->>'journal_entry_id')::UUID,
        'تسوية تلقائية مع فاتورة شراء ' || v_inv_number
      );

      v_adv_need := ROUND(v_adv_need - v_adv_take, 3);
    END LOOP;
  END IF;

  -- Net LYD adjustment to allocate proportionally (freight - trade discount) per IAS 2.11
  v_net_adj := ROUND(v_freight - v_discount, 3);

  -- Process lines in deterministic variant_id order (prevents deadlocks)
  FOR v_rec IN
    SELECT
      (elem->>'variant_id')::UUID AS variant_id,
      (elem->>'qty')::INTEGER AS qty,
      ROUND((elem->>'unit_cost')::NUMERIC, 4) AS unit_cost_fx
    FROM jsonb_array_elements(p_lines) AS elem
    ORDER BY (elem->>'variant_id')::UUID
  LOOP
    v_line_idx := v_line_idx + 1;

    IF v_rec.variant_id IS NULL OR v_rec.qty IS NULL OR v_rec.qty <= 0 OR v_rec.unit_cost_fx IS NULL OR v_rec.unit_cost_fx < 0 THEN
      RAISE EXCEPTION 'INVALID_PURCHASE_LINE: سطر فاتورة شراء غير صالح في السطر %', v_line_idx;
    END IF;

    SELECT id, stock_qty, moving_avg_cost, cost_price, is_dynamic
    INTO v_var
    FROM public.product_variants
    WHERE id = v_rec.variant_id AND restaurant_id = p_restaurant_id
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'VARIANT_NOT_FOUND: الصنف/المتغير (%) غير موجود في هذا المتجر', v_rec.variant_id;
    END IF;

    IF COALESCE(v_var.is_dynamic, false) THEN
      RAISE EXCEPTION 'DYNAMIC_VARIANT_NOT_STOCKED: لا يمكن إدخال فاتورة شراء لصنف ديناميكي بدون مخزون (%)', v_rec.variant_id;
    END IF;

    v_unit_cost_lyd := ROUND(v_rec.unit_cost_fx * v_fx_rate, 4);
    v_line_base     := ROUND(v_rec.qty * v_rec.unit_cost_fx * v_fx_rate, 3);

    IF v_line_idx = v_line_count THEN
      v_line_adj := ROUND(v_net_adj - v_alloc_running, 3);
    ELSE
      v_line_adj := ROUND(v_net_adj * (v_line_base / v_subtotal), 3);
      v_alloc_running := v_alloc_running + v_line_adj;
    END IF;

    v_line_cap_total := ROUND(v_line_base + v_line_adj, 3);
    IF v_line_cap_total < 0 THEN
      RAISE EXCEPTION 'INVALID_ALLOCATION: التكلفة المرسملة للسطر % أصبحت سالبة', v_line_idx;
    END IF;

    v_eff_unit_cost   := ROUND(v_line_cap_total / v_rec.qty, 4);
    v_alloc_freight_u := ROUND(v_line_adj / v_rec.qty, 4);

    v_new_qty := v_var.stock_qty + v_rec.qty;
    v_new_avg := ROUND((ROUND(v_var.stock_qty * v_var.moving_avg_cost, 3) + v_line_cap_total) / v_new_qty, 6);

    UPDATE public.product_variants
    SET stock_qty       = v_new_qty,
        moving_avg_cost = v_new_avg,
        cost_price      = ROUND(v_new_avg, 3),
        updated_at      = now()
    WHERE id = v_var.id;

    INSERT INTO public.purchase_invoice_lines (
      restaurant_id, purchase_invoice_id, line_no, variant_id, qty,
      unit_cost, allocated_freight, effective_unit_cost, line_total,
      avg_cost_before, avg_cost_after
    )
    VALUES (
      p_restaurant_id, v_inv_id, v_line_idx, v_var.id, v_rec.qty,
      v_unit_cost_lyd, v_alloc_freight_u, v_eff_unit_cost, v_line_cap_total,
      v_var.moving_avg_cost, v_new_avg
    );

    INSERT INTO public.stock_movements (
      restaurant_id, variant_id, movement_type, qty_delta, balance_after,
      unit_cost, total_cost, avg_cost_after, ref_table, ref_id, note
    )
    VALUES (
      p_restaurant_id, v_var.id, 'PURCHASE_IN', v_rec.qty, v_new_qty,
      v_eff_unit_cost, v_line_cap_total, v_new_avg,
      'purchase_invoices', v_inv_id,
      'فاتورة شراء ' || v_inv_number || ' — ' || v_sup.name || v_fx_note
    );
  END LOOP;

  INSERT INTO public.audit_logs (
    restaurant_id, entity_table, entity_id, action, new_data, reason
  )
  VALUES (
    p_restaurant_id, 'purchase_invoices', v_inv_id, 'INSERT',
    jsonb_build_object(
      'invoice_number', v_inv_number,
      'supplier_id', p_supplier_id,
      'payment_method', v_hdr_pm,
      'currency_code', v_currency,
      'exchange_rate', v_fx_rate,
      'foreign_total', v_foreign_total,
      'total_amount', v_total_amount,
      'paid_amount', v_paid_amount,
      'applied_advance', v_applied_adv_tot,
      'balance_due', v_balance_due,
      'journal_entry_id', v_je_res->>'journal_entry_id'
    ),
    'ترحيل فاتورة مشتريات (IAS 2)' || v_fx_note
  );

  RETURN jsonb_build_object(
    'ok', true,
    'purchase_invoice_id', v_inv_id,
    'invoice_number', v_inv_number,
    'journal_entry_id', (v_je_res->>'journal_entry_id')::UUID,
    'entry_number', v_je_res->>'entry_number',
    'currency_code', v_currency,
    'exchange_rate', v_fx_rate,
    'foreign_total', v_foreign_total,
    'subtotal', v_subtotal,
    'freight_cost', v_freight,
    'discount_amount', v_discount,
    'total_amount', v_total_amount,
    'paid_amount', v_paid_amount,
    'applied_advance_amount', v_applied_adv_tot,
    'balance_due', v_balance_due
  );
END;
$function$;

-- 5. DEF-01: post_purchase_landed_cost (6dp moving_avg_cost)
CREATE OR REPLACE FUNCTION public.post_purchase_landed_cost(p_restaurant_id uuid, p_purchase_invoice_id uuid, p_cost_date date, p_total_cost numeric, p_payment_method text, p_cost_category text DEFAULT 'freight'::text, p_allocation_method text DEFAULT 'value'::text, p_vendor_supplier_id uuid DEFAULT NULL::uuid, p_payment_method_id uuid DEFAULT NULL::uuid, p_treasury_id uuid DEFAULT NULL::uuid, p_reference_no text DEFAULT ''::text, p_notes text DEFAULT ''::text, p_idempotency_key text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_existing      RECORD;
  v_inv           RECORD;
  v_vendor        RECORD;
  v_chan          RECORD;
  v_lc_id         UUID := gen_random_uuid();
  v_lc_num        TEXT;
  v_total_cost    NUMERIC(15,3) := ROUND(COALESCE(p_total_cost, 0), 3);
  v_idem          TEXT := NULLIF(btrim(COALESCE(p_idempotency_key, '')), '');
  v_base_sum      NUMERIC(15,3) := 0;
  v_line_count    INTEGER := 0;
  v_line_idx      INTEGER := 0;
  v_alloc_running NUMERIC(15,3) := 0;
  v_cap_total     NUMERIC(15,3) := 0;
  v_cogs_total    NUMERIC(15,3) := 0;
  v_rec           RECORD;
  v_var           RECORD;
  v_line_alloc    NUMERIC(15,3);
  v_on_hand       INTEGER;
  v_rem_qty       INTEGER;
  v_sold_qty      INTEGER;
  v_cap_amt       NUMERIC(15,3);
  v_cogs_amt      NUMERIC(15,3);
  v_new_avg       NUMERIC(18,6);
  v_je_lines      JSONB := '[]'::jsonb;
  v_je_res        JSONB;
  v_paid_amt      NUMERIC(15,3);
  v_bal_due       NUMERIC(15,3);
  v_lines_buf     JSONB := '[]'::jsonb;
  v_buf_elem      JSONB;
BEGIN
  IF (select auth.uid()) IS NOT NULL
     AND NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: ترحيل مصاريف الشحن والإنزال (IAS 2.11) يتطلب صلاحية المالك أو المدير';
  END IF;

  IF v_total_cost <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: مبلغ مصروف الشحن/الإنزال يجب أن يكون أكبر من صفر';
  END IF;

  IF p_cost_category NOT IN ('freight', 'customs', 'insurance', 'handling', 'clearance', 'other') THEN
    RAISE EXCEPTION 'INVALID_COST_CATEGORY: تصنيف تكلفة الإنزال غير صالح (%)', p_cost_category;
  END IF;

  IF p_allocation_method NOT IN ('value', 'quantity') THEN
    RAISE EXCEPTION 'INVALID_ALLOCATION_METHOD: طريقة التوزيع يجب أن تكون value أو quantity';
  END IF;

  IF v_idem IS NOT NULL THEN
    SELECT id, landed_cost_number, journal_entry_id, total_cost, capitalized_total, cogs_expensed_total
    INTO v_existing
    FROM public.purchase_landed_costs
    WHERE restaurant_id = p_restaurant_id AND idempotency_key = v_idem
    LIMIT 1;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'landed_cost_id', v_existing.id,
        'landed_cost_number', v_existing.landed_cost_number,
        'journal_entry_id', v_existing.journal_entry_id,
        'total_cost', v_existing.total_cost,
        'capitalized_total', v_existing.capitalized_total,
        'cogs_expensed_total', v_existing.cogs_expensed_total
      );
    END IF;
  END IF;

  SELECT * INTO v_inv
  FROM public.purchase_invoices
  WHERE id = p_purchase_invoice_id
    AND restaurant_id = p_restaurant_id
    AND invoice_type = 'purchase'
    AND status = 'posted'
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'PURCHASE_INVOICE_NOT_FOUND: فاتورة الشراء غير موجودة أو غير مرحّلة';
  END IF;

  PERFORM public.seed_default_coa(p_restaurant_id);

  SELECT * INTO v_chan
  FROM public._resolve_purchase_payment_channel(
    p_restaurant_id, p_payment_method, p_payment_method_id, p_treasury_id
  );

  IF v_chan.method_type = 'credit' THEN
    IF p_vendor_supplier_id IS NULL THEN
      RAISE EXCEPTION 'VENDOR_REQUIRED_FOR_CREDIT: يجب تحديد المورد/شركة الشحن عند تسجيل تكلفة الإنزال بالآجل';
    END IF;
    v_paid_amt := 0;
    v_bal_due  := v_total_cost;
  ELSE
    v_paid_amt := v_total_cost;
    v_bal_due  := 0;
  END IF;

  IF p_vendor_supplier_id IS NOT NULL THEN
    SELECT id, name, is_active INTO v_vendor
    FROM public.suppliers
    WHERE id = p_vendor_supplier_id AND restaurant_id = p_restaurant_id;
    IF NOT FOUND OR NOT v_vendor.is_active THEN
      RAISE EXCEPTION 'VENDOR_NOT_FOUND: مورد الشحن/التخليص غير موجود أو غير نشط';
    END IF;
  END IF;

  SELECT
    COUNT(*),
    CASE WHEN p_allocation_method = 'quantity'
         THEN COALESCE(SUM(qty), 0)::NUMERIC(15,3)
         ELSE COALESCE(SUM(line_total), 0)::NUMERIC(15,3)
    END
  INTO v_line_count, v_base_sum
  FROM public.purchase_invoice_lines
  WHERE purchase_invoice_id = p_purchase_invoice_id
    AND restaurant_id = p_restaurant_id;

  IF v_line_count < 1 OR v_base_sum <= 0 THEN
    RAISE EXCEPTION 'EMPTY_PURCHASE_LINES: لا توجد سطور صالحة للتوزيع في فاتورة الشراء';
  END IF;

  v_lc_num := public.next_accounting_number(
    p_restaurant_id, 'LC', EXTRACT(YEAR FROM p_cost_date)::INTEGER
  );

  -- Allocate across purchase lines in deterministic variant_id order (prevents deadlocks)
  FOR v_rec IN
    SELECT pil.id AS line_id, pil.variant_id, pil.qty, pil.line_total
    FROM public.purchase_invoice_lines pil
    WHERE pil.purchase_invoice_id = p_purchase_invoice_id
      AND pil.restaurant_id = p_restaurant_id
    ORDER BY pil.variant_id ASC, pil.line_no ASC
  LOOP
    v_line_idx := v_line_idx + 1;

    SELECT id, stock_qty, moving_avg_cost, cost_price
    INTO v_var
    FROM public.product_variants
    WHERE id = v_rec.variant_id AND restaurant_id = p_restaurant_id
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'VARIANT_NOT_FOUND: الصنف (%) غير موجود', v_rec.variant_id;
    END IF;

    IF v_line_idx = v_line_count THEN
      v_line_alloc := ROUND(v_total_cost - v_alloc_running, 3);
    ELSE
      IF p_allocation_method = 'quantity' THEN
        v_line_alloc := ROUND(v_total_cost * (v_rec.qty::NUMERIC / v_base_sum), 3);
      ELSE
        v_line_alloc := ROUND(v_total_cost * (v_rec.line_total / v_base_sum), 3);
      END IF;
      v_alloc_running := ROUND(v_alloc_running + v_line_alloc, 3);
    END IF;

    -- IAS 2.11 & IAS 2.34: Partial Sale Before Landed Cost Split
    -- Only units still on hand capitalize into 1200 Inventory; already-sold units expense immediately to 5100 COGS
    v_on_hand  := GREATEST(0, COALESCE(v_var.stock_qty, 0));
    v_rem_qty  := LEAST(v_on_hand, v_rec.qty);
    v_sold_qty := v_rec.qty - v_rem_qty;

    IF v_rem_qty > 0 THEN
      v_cap_amt := ROUND(v_line_alloc * (v_rem_qty::NUMERIC / v_rec.qty::NUMERIC), 3);
    ELSE
      v_cap_amt := 0;
    END IF;
    v_cogs_amt := ROUND(v_line_alloc - v_cap_amt, 3);

    IF v_on_hand > 0 AND v_cap_amt > 0 THEN
      v_new_avg := ROUND((ROUND(v_on_hand * v_var.moving_avg_cost, 3) + v_cap_amt) / v_on_hand, 6);
      UPDATE public.product_variants
      SET moving_avg_cost = v_new_avg,
          cost_price      = ROUND(v_new_avg, 3),
          updated_at      = now()
      WHERE id = v_var.id;
    ELSE
      v_new_avg := v_var.moving_avg_cost;
    END IF;

    v_cap_total  := ROUND(v_cap_total + v_cap_amt, 3);
    v_cogs_total := ROUND(v_cogs_total + v_cogs_amt, 3);

    v_lines_buf := v_lines_buf || jsonb_build_array(jsonb_build_object(
      'line_id', v_rec.line_id,
      'variant_id', v_var.id,
      'purchased_qty', v_rec.qty,
      'on_hand_qty_before', v_on_hand,
      'remaining_batch_qty', v_rem_qty,
      'sold_batch_qty', v_sold_qty,
      'allocated_amount', v_line_alloc,
      'capitalized_amount', v_cap_amt,
      'cogs_expensed_amount', v_cogs_amt,
      'avg_cost_before', v_var.moving_avg_cost,
      'avg_cost_after', v_new_avg
    ));
  END LOOP;

  -- Build balanced IAS 2.11 double-entry Journal Entry
  IF v_cap_total > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'INVENTORY',
      'debit', v_cap_total,
      'credit', 0,
      'memo', 'رسملة تكاليف شحن وإنزال (IAS 2.11) — ' || v_lc_num || ' للفاتورة ' || v_inv.invoice_number
    ));
  END IF;

  IF v_cogs_total > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'COGS',
      'debit', v_cogs_total,
      'credit', 0,
      'memo', 'نصيب الوحدات المباعة مسبقاً من تكاليف الإنزال (IAS 2.34) — ' || v_lc_num
    ));
  END IF;

  v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
    'account_id', v_chan.gl_account_id,
    'debit', 0,
    'credit', v_total_cost,
    'party_type', CASE WHEN p_vendor_supplier_id IS NOT NULL THEN 'supplier' ELSE NULL END,
    'party_id', p_vendor_supplier_id,
    'memo', 'سداد/استحقاق تكلفة إنزال (' || p_cost_category || ' / ' || v_chan.resolved_code || ') — ' || v_lc_num
  ));

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    p_cost_date,
    'landed_cost',
    'تكلفة شحن/إنزال ' || v_lc_num || ' (' || p_cost_category || ') للفاتورة ' || v_inv.invoice_number,
    v_je_lines,
    'purchase_landed_costs',
    v_lc_id,
    CASE WHEN v_idem IS NOT NULL THEN 'JE:' || v_idem ELSE NULL END
  );

  INSERT INTO public.purchase_landed_costs (
    id, restaurant_id, landed_cost_number, purchase_invoice_id, cost_date,
    cost_category, allocation_method, vendor_supplier_id,
    payment_method, payment_method_id, treasury_id, gl_credit_account_id,
    total_cost, capitalized_total, cogs_expensed_total,
    paid_amount, balance_due, journal_entry_id,
    idempotency_key, reference_no, notes
  )
  VALUES (
    v_lc_id, p_restaurant_id, v_lc_num, p_purchase_invoice_id, p_cost_date,
    p_cost_category, p_allocation_method, p_vendor_supplier_id,
    v_chan.resolved_code, v_chan.payment_method_id, v_chan.treasury_id, v_chan.gl_account_id,
    v_total_cost, v_cap_total, v_cogs_total,
    v_paid_amt, v_bal_due, (v_je_res->>'journal_entry_id')::UUID,
    v_idem, COALESCE(btrim(p_reference_no), ''), COALESCE(btrim(p_notes), '')
  );

  FOR v_buf_elem IN SELECT value FROM jsonb_array_elements(v_lines_buf)
  LOOP
    INSERT INTO public.purchase_landed_cost_lines (
      restaurant_id, landed_cost_id, purchase_invoice_line_id, variant_id,
      purchased_qty, on_hand_qty_before, remaining_batch_qty, sold_batch_qty,
      allocated_amount, capitalized_amount, cogs_expensed_amount,
      avg_cost_before, avg_cost_after
    )
    VALUES (
      p_restaurant_id, v_lc_id,
      (v_buf_elem->>'line_id')::UUID,
      (v_buf_elem->>'variant_id')::UUID,
      (v_buf_elem->>'purchased_qty')::INTEGER,
      (v_buf_elem->>'on_hand_qty_before')::INTEGER,
      (v_buf_elem->>'remaining_batch_qty')::INTEGER,
      (v_buf_elem->>'sold_batch_qty')::INTEGER,
      (v_buf_elem->>'allocated_amount')::NUMERIC(15,3),
      (v_buf_elem->>'capitalized_amount')::NUMERIC(15,3),
      (v_buf_elem->>'cogs_expensed_amount')::NUMERIC(15,3),
      (v_buf_elem->>'avg_cost_before')::NUMERIC(12,4),
      (v_buf_elem->>'avg_cost_after')::NUMERIC(12,4)
    );

    -- Record zero-qty valuation adjustment movement for audit trail when capitalized > 0
    IF (v_buf_elem->>'capitalized_amount')::NUMERIC > 0 THEN
      INSERT INTO public.stock_movements (
        restaurant_id, variant_id, movement_type, qty_delta, balance_after,
        unit_cost, total_cost, avg_cost_after, ref_table, ref_id, note
      )
      VALUES (
        p_restaurant_id,
        (v_buf_elem->>'variant_id')::UUID,
        'LANDED_COST_ADJ',
        0,
        (v_buf_elem->>'on_hand_qty_before')::INTEGER,
        ROUND((v_buf_elem->>'capitalized_amount')::NUMERIC / GREATEST(1, (v_buf_elem->>'remaining_batch_qty')::INTEGER), 4),
        (v_buf_elem->>'capitalized_amount')::NUMERIC(15,3),
        (v_buf_elem->>'avg_cost_after')::NUMERIC(12,4),
        'purchase_landed_costs',
        v_lc_id,
        'تعديل تكلفة إنزال ' || v_lc_num || ' (' || p_cost_category || ') للفاتورة ' || v_inv.invoice_number
      );
    END IF;
  END LOOP;

  RETURN jsonb_build_object(
    'ok', true,
    'landed_cost_id', v_lc_id,
    'landed_cost_number', v_lc_num,
    'journal_entry_id', (v_je_res->>'journal_entry_id')::UUID,
    'entry_number', v_je_res->>'entry_number',
    'total_cost', v_total_cost,
    'capitalized_total', v_cap_total,
    'cogs_expensed_total', v_cogs_total,
    'lines_count', v_line_count
  );
END;
$function$;

-- 6. DEF-01: post_order_sale_accounting (telescoping exact 3dp COGS)
CREATE OR REPLACE FUNCTION public.post_order_sale_accounting(p_order_id uuid, p_posting_date date DEFAULT NULL::date, p_collection_channel text DEFAULT NULL::text, p_payments jsonb DEFAULT NULL::jsonb, p_delivery_fee_mode text DEFAULT NULL::text, p_courier_delivery_cost numeric DEFAULT NULL::numeric, p_shift_id uuid DEFAULT NULL::uuid, p_ar_due_date date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_ord           RECORD;
  v_zone_mode     TEXT := NULL;
  v_zone_cost     NUMERIC(15,3) := NULL;
  v_oi            RECORD;
  v_shift         RECORD;
  v_post_date     DATE;
  v_inv_number    TEXT;
  v_del_mode      TEXT;
  v_courier_cost  NUMERIC(15,3) := 0;
  v_subtotal      NUMERIC(15,3);
  v_delivery_fee  NUMERIC(15,3);
  v_discount      NUMERIC(15,3);
  v_tax           NUMERIC(15,3);
  v_deposit       NUMERIC(15,3);
  v_net_due       NUMERIC(15,3);
  v_item_cost       NUMERIC(18,6) := 0;
  v_after_qty       INTEGER := 0;
  v_before_qty      INTEGER := 0;
  v_item_cogs     NUMERIC(15,3);
  v_total_cogs    NUMERIC(15,3) := 0;
  v_je_lines      JSONB := '[]'::jsonb;
  v_je_res        JSONB;
  v_je_id         UUID;
  v_elem          JSONB;
  v_pay_line_no   SMALLINT := 0;
  v_pay_amt       NUMERIC(15,3);
  v_pay_sum       NUMERIC(15,3) := 0;
  v_total_gw_fee  NUMERIC(15,3) := 0;
  v_ar_total      NUMERIC(15,3) := 0;
  v_cod_total     NUMERIC(15,3) := 0;
  v_paid_now      NUMERIC(15,3) := 0;
  v_ch            RECORD;
  v_first_key     TEXT := NULL;
  v_pay_rows      JSONB := '[]'::jsonb;
  v_pr            JSONB;
  v_channel_str   TEXT;
  v_new_pay_stat  TEXT;
BEGIN
  SELECT * INTO v_ord
  FROM public.orders
  WHERE id = p_order_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ORDER_NOT_FOUND: الطلب غير موجود';
  END IF;

  IF (SELECT auth.uid()) IS NOT NULL AND NOT (
    public.has_restaurant_role(v_ord.restaurant_id, ARRAY['owner', 'manager', 'cashier'])
    OR current_setting('app.courier_rpc_order_id', true) = p_order_id::text
  ) THEN
    RAISE EXCEPTION 'FORBIDDEN: ترحيل فواتير المبيعات يتطلب صلاحية موظف مخوّل';
  END IF;

  -- Idempotent replay if already posted
  IF v_ord.sales_journal_entry_id IS NOT NULL THEN
    RETURN jsonb_build_object(
      'ok', true,
      'idempotent_replay', true,
      'order_id', v_ord.id,
      'invoice_number', v_ord.invoice_number,
      'journal_entry_id', v_ord.sales_journal_entry_id
    );
  END IF;

  IF v_ord.status = 'cancelled' THEN
    RAISE EXCEPTION 'CANNOT_POST_CANCELLED_ORDER: لا يمكن ترحيل فاتورة لطلب ملغى';
  END IF;

  IF v_ord.status IN ('delivery_failed', 'failed_delivery') THEN
    RAISE EXCEPTION 'CANNOT_POST_FAILED_DELIVERY_ORDER: لا يمكن ترحيل فاتورة لطلب فشل توصيله (%)', v_ord.status;
  END IF;

  IF COALESCE(v_ord.deposit_paid, 0) < 0 THEN
    RAISE EXCEPTION 'INVALID_DEPOSIT_AMOUNT: قيمة العربون لا يمكن أن تكون سالبة (%)', v_ord.deposit_paid;
  END IF;

  IF COALESCE(v_ord.deposit_paid, 0) > 0 THEN
    IF v_ord.deposit_journal_entry_id IS NULL THEN
      RAISE EXCEPTION 'UNPOSTED_DEPOSIT_ERROR: لا يمكن تسوية عربون (% د.ل) من حساب 2120 بدون قيد عربون مرحّل (deposit_journal_entry_id) — يرجى تسجيل العربون عبر record_customer_deposit_accounting أولاً', ROUND(v_ord.deposit_paid, 3);
    END IF;

    IF NOT EXISTS (
      SELECT 1
      FROM public.journal_entries je
      WHERE je.id = v_ord.deposit_journal_entry_id
        AND je.restaurant_id = v_ord.restaurant_id
        AND je.status = 'posted'
    ) THEN
      RAISE EXCEPTION 'INVALID_DEPOSIT_JOURNAL_ENTRY: قيد العربون المرتبط بالطلب غير مرحّل أو غير صالح (%)', v_ord.deposit_journal_entry_id;
    END IF;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.chart_of_accounts WHERE restaurant_id = v_ord.restaurant_id LIMIT 1) THEN
    RAISE EXCEPTION 'COA_NOT_INITIALIZED: يرجى تهيئة دليل الحسابات أولاً بصلاحية المالك أو المدير';
  END IF;

  -- Validate optional cashier shift (must belong to same store & be open)
  IF p_shift_id IS NOT NULL THEN
    SELECT id, status INTO v_shift
    FROM public.cashier_shifts
    WHERE id = p_shift_id AND restaurant_id = v_ord.restaurant_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'SHIFT_NOT_FOUND: الوردية المحددة غير موجودة في هذا المتجر';
    END IF;
    IF v_shift.status <> 'open' THEN
      RAISE EXCEPTION 'SHIFT_NOT_OPEN: لا يمكن ربط مبيعات بوردية كاشير مغلقة';
    END IF;
  END IF;

  v_post_date    := COALESCE(p_posting_date, v_ord.service_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_subtotal     := ROUND(COALESCE(v_ord.subtotal_amount, 0), 3);
  v_delivery_fee := ROUND(COALESCE(v_ord.delivery_fee, 0), 3);
  v_discount     := ROUND(COALESCE(v_ord.discount_amount, 0), 3);
  v_tax          := ROUND(COALESCE(v_ord.tax_amount, 0), 3);
  v_deposit      := ROUND(COALESCE(v_ord.deposit_paid, 0), 3);

  -- Resolve delivery_fee_mode (explicit arg > delivery_zone > order > default 'store_revenue')
  IF v_ord.delivery_zone_id IS NOT NULL THEN
    SELECT delivery_fee_mode, courier_cost INTO v_zone_mode, v_zone_cost
    FROM public.delivery_zones
    WHERE id = v_ord.delivery_zone_id AND restaurant_id = v_ord.restaurant_id;
  END IF;

  v_del_mode := COALESCE(
    NULLIF(btrim(p_delivery_fee_mode), ''),
    CASE WHEN v_ord.delivery_fee_mode <> 'store_revenue' THEN v_ord.delivery_fee_mode ELSE NULL END,
    v_zone_mode,
    'store_revenue'
  );

  IF v_del_mode NOT IN ('store_revenue', 'third_party_courier', 'store_absorbed') THEN
    RAISE EXCEPTION 'INVALID_DELIVERY_FEE_MODE: وضع رسوم التوصيل غير صالح (%) — المسموح: store_revenue, third_party_courier, store_absorbed', v_del_mode;
  END IF;

  IF v_del_mode = 'store_absorbed' THEN
    IF v_delivery_fee > 0 THEN
      RAISE EXCEPTION 'INVALID_ABSORBED_DELIVERY_FEE: وضع التوصيل المجاني على حساب المتجر (store_absorbed) يتطلب أن تكون رسوم التوصيل على الزبون صفراً (الحالي: %)', v_delivery_fee;
    END IF;
    v_courier_cost := ROUND(COALESCE(p_courier_delivery_cost, NULLIF(v_ord.courier_delivery_cost, 0), v_zone_cost, 0), 3);
    IF v_courier_cost < 0 THEN
      RAISE EXCEPTION 'INVALID_COURIER_COST: تكلفة المندوب لا يمكن أن تكون سالبة';
    END IF;
  ELSIF v_del_mode = 'third_party_courier' THEN
    v_courier_cost := v_delivery_fee;
  ELSE
    v_courier_cost := 0;
  END IF;

  -- Calculate net receivable/collected = subtotal + delivery + tax - discount - deposit
  v_net_due := ROUND(v_subtotal + v_delivery_fee + v_tax - v_discount - v_deposit, 3);
  IF v_net_due < 0 THEN
    RAISE EXCEPTION 'INVALID_ORDER_AMOUNTS: صافي المستحق على الطلب سالب (%)', v_net_due;
  END IF;

  v_inv_number := public.next_accounting_number(
    v_ord.restaurant_id, 'INV', EXTRACT(YEAR FROM v_post_date)::INTEGER
  );

  -- 1. Build Debit lines for Payments / Receivables (Split or Single Channel)
  IF p_payments IS NOT NULL AND jsonb_typeof(p_payments) = 'array' AND jsonb_array_length(p_payments) > 0 THEN
    FOR v_elem IN SELECT value FROM jsonb_array_elements(p_payments)
    LOOP
      v_pay_line_no := v_pay_line_no + 1;
      v_pay_amt := ROUND(COALESCE((v_elem->>'amount')::NUMERIC, 0), 3);
      IF v_pay_amt <= 0 THEN
        RAISE EXCEPTION 'INVALID_PAYMENT_LINE: مبلغ سطر الدفع رقم % يجب أن يكون أكبر من صفر', v_pay_line_no;
      END IF;

      SELECT * INTO v_ch
      FROM public._resolve_sales_payment_channel(
        v_ord.restaurant_id,
        NULLIF(v_elem->>'payment_method_id', '')::UUID,
        NULLIF(v_elem->>'treasury_id', '')::UUID,
        v_elem->>'payment_method',
        v_pay_amt,
        v_ord.courier_id
      );

      v_pay_sum      := ROUND(v_pay_sum + v_pay_amt, 3);
      v_total_gw_fee := ROUND(v_total_gw_fee + v_ch.gateway_fee, 3);
      IF v_first_key IS NULL THEN v_first_key := v_ch.system_key; END IF;

      IF v_ch.is_ar THEN
        v_ar_total := ROUND(v_ar_total + v_pay_amt, 3);
      ELSIF v_ch.is_cod THEN
        v_cod_total := ROUND(v_cod_total + v_pay_amt, 3);
      ELSE
        v_paid_now := ROUND(v_paid_now + v_pay_amt, 3);
      END IF;

      IF v_ch.net_amount > 0 THEN
        v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
          'account_id', v_ch.gl_account_id,
          'debit', v_ch.net_amount,
          'credit', 0,
          'party_type', v_ch.party_type,
          'party_id', v_ch.party_id,
          'memo', 'تحصيل/استحقاق (' || v_ch.payment_method_code || ') — فاتورة ' || v_inv_number
        ));
      END IF;

      IF v_ch.gateway_fee > 0 THEN
        v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
          'system_key', 'OPEX_BANK_FEES',
          'debit', v_ch.gateway_fee,
          'credit', 0,
          'memo', 'عمولة بوابة دفع (' || v_ch.payment_method_code || ') — فاتورة ' || v_inv_number
        ));
      END IF;

      v_pay_rows := v_pay_rows || jsonb_build_array(jsonb_build_object(
        'line_no', v_pay_line_no,
        'payment_method', v_ch.payment_method_code,
        'payment_method_id', v_ch.payment_method_id,
        'treasury_id', v_ch.treasury_id,
        'gl_account_id', v_ch.gl_account_id,
        'gross_amount', v_pay_amt,
        'gateway_fee', v_ch.gateway_fee,
        'net_amount', v_ch.net_amount,
        'is_clearing', v_ch.is_clearing,
        'reference_no', btrim(COALESCE(v_elem->>'reference_no', ''))
      ));
    END LOOP;

    IF v_pay_sum <> v_net_due THEN
      RAISE EXCEPTION 'PAYMENT_SPLIT_MISMATCH: مجموع الدفعات المجزأة (%) لا يطابق صافي المستحق على الفاتورة (%)', v_pay_sum, v_net_due;
    END IF;
  ELSE
    -- Single-channel path (100% backwards compatible)
    v_channel_str := LOWER(COALESCE(NULLIF(btrim(p_collection_channel), ''), v_ord.payment_method, 'cod'));
    IF v_net_due > 0 THEN
      SELECT * INTO v_ch
      FROM public._resolve_sales_payment_channel(
        v_ord.restaurant_id, NULL, NULL, v_channel_str, v_net_due, v_ord.courier_id
      );

      v_first_key    := v_ch.system_key;
      v_total_gw_fee := v_ch.gateway_fee;

      IF v_ch.is_ar THEN
        v_ar_total := v_net_due;
      ELSIF v_ch.is_cod THEN
        v_cod_total := v_net_due;
      ELSE
        v_paid_now := v_net_due;
      END IF;

      IF v_ch.net_amount > 0 THEN
        v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
          'account_id', v_ch.gl_account_id,
          'debit', v_ch.net_amount,
          'credit', 0,
          'party_type', v_ch.party_type,
          'party_id', v_ch.party_id,
          'memo', 'تحصيل/استحقاق فاتورة مبيعات ' || v_inv_number
        ));
      END IF;

      IF v_ch.gateway_fee > 0 THEN
        v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
          'system_key', 'OPEX_BANK_FEES',
          'debit', v_ch.gateway_fee,
          'credit', 0,
          'memo', 'عمولة بوابة دفع (' || v_ch.payment_method_code || ') — فاتورة ' || v_inv_number
        ));
      END IF;

      v_pay_rows := v_pay_rows || jsonb_build_array(jsonb_build_object(
        'line_no', 1,
        'payment_method', v_ch.payment_method_code,
        'payment_method_id', v_ch.payment_method_id,
        'treasury_id', v_ch.treasury_id,
        'gl_account_id', v_ch.gl_account_id,
        'gross_amount', v_net_due,
        'gateway_fee', v_ch.gateway_fee,
        'net_amount', v_ch.net_amount,
        'is_clearing', v_ch.is_clearing,
        'reference_no', ''
      ));
    END IF;
  END IF;

  -- 2. Deposit & Sales Discount Debits
  IF v_deposit > 0 AND v_ord.deposit_journal_entry_id IS NOT NULL THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'CUSTOMER_DEPOSITS',
      'debit', v_deposit,
      'credit', 0,
      'memo', 'تسوية عربون زبون لفاتورة ' || v_inv_number
    ));
  END IF;

  IF v_discount > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'SALES_DISCOUNTS',
      'debit', v_discount,
      'credit', 0,
      'memo', 'خصم مبيعات / كوبون لفاتورة ' || v_inv_number
    ));
  END IF;

  -- 3. Gross Sales Revenue Credit (4100 — never reduced by gateway fees!)
  IF v_subtotal > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'SALES_REVENUE',
      'debit', 0,
      'credit', v_subtotal,
      'memo', 'إيراد مبيعات فاتورة ' || v_inv_number
    ));
  END IF;

  -- 4. Flexible Delivery Fee Accounting (3 Approved Modes)
  IF v_del_mode = 'store_revenue' AND v_delivery_fee > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'DELIVERY_REVENUE',
      'debit', 0,
      'credit', v_delivery_fee,
      'memo', 'إيراد توصيل فاتورة ' || v_inv_number
    ));
  ELSIF v_del_mode = 'third_party_courier' AND v_delivery_fee > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'COURIER_PAYABLE',
      'debit', 0,
      'credit', v_delivery_fee,
      'party_type', CASE WHEN v_ord.courier_id IS NOT NULL THEN 'courier' ELSE NULL END,
      'party_id', v_ord.courier_id,
      'memo', 'رسوم توصيل مستحقة للمندوب (شركة توصيل خارجية) — ' || v_inv_number
    ));
  ELSIF v_del_mode = 'store_absorbed' AND v_courier_cost > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(
      jsonb_build_object(
        'system_key', 'OPEX_PACKAGING',
        'debit', v_courier_cost,
        'credit', 0,
        'memo', 'مصروف توصيل مجاني على حساب المتجر — ' || v_inv_number
      ),
      jsonb_build_object(
        'system_key', 'COURIER_PAYABLE',
        'debit', 0,
        'credit', v_courier_cost,
        'party_type', CASE WHEN v_ord.courier_id IS NOT NULL THEN 'courier' ELSE NULL END,
        'party_id', v_ord.courier_id,
        'memo', 'استحقاق أجرة توصيل للمندوب (توصيل مجاني) — ' || v_inv_number
      )
    );
  END IF;

  -- 5. Tax-Ready Line (Libya 0% exempt by default; posts to 2160 if tax_amount > 0)
  IF v_tax > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'SALES_TAX_PAYABLE',
      'debit', 0,
      'credit', v_tax,
      'memo', 'ضريبة مبيعات مستحقة — فاتورة ' || v_inv_number
    ));
  END IF;

  -- 6. IAS 2 Perpetual COGS Calculation (skip is_dynamic variants, stamp per-row total_cost)
  FOR v_oi IN
    SELECT oi.id, oi.variant_id, oi.quantity, oi.unit_cost_snapshot,
           COALESCE(pv.moving_avg_cost, pv.cost_price, 0) AS current_avg_cost,
           COALESCE(pv.is_dynamic, false) AS is_dynamic
    FROM public.order_items oi
    LEFT JOIN public.product_variants pv ON pv.id = oi.variant_id
    WHERE oi.order_id = p_order_id
    ORDER BY oi.id
  LOOP
    IF v_oi.variant_id IS NOT NULL AND NOT v_oi.is_dynamic THEN
      v_item_cost := CASE
        WHEN COALESCE(v_oi.current_avg_cost, 0) > 0 AND COALESCE(v_oi.unit_cost_snapshot, 0) = 0
          THEN v_oi.current_avg_cost
        WHEN COALESCE(v_oi.current_avg_cost, 0) > 0 AND ABS(v_oi.current_avg_cost - v_oi.unit_cost_snapshot) < 0.001
          THEN v_oi.current_avg_cost
        ELSE COALESCE(v_oi.unit_cost_snapshot, 0)
      END;

      IF v_oi.unit_cost_snapshot IS DISTINCT FROM ROUND(v_item_cost, 3) THEN
        UPDATE public.order_items
        SET unit_cost_snapshot = ROUND(v_item_cost, 3)
        WHERE id = v_oi.id;
      END IF;

      -- v8.4.1 DEF-01: Telescoping exact 3dp COGS eliminates cumulative rounding drift vs GL 1200
      SELECT COALESCE(pv.stock_qty, 0) + COALESCE(pv.reserved_qty, 0) + COALESCE((
        SELECT SUM(oi2.quantity)
        FROM public.order_items oi2
        JOIN public.orders o2 ON o2.id = oi2.order_id
        WHERE oi2.variant_id = v_oi.variant_id
          AND o2.restaurant_id = v_ord.restaurant_id
          AND o2.id <> p_order_id
          AND o2.sales_journal_entry_id IS NULL
          AND COALESCE(o2.status, '') NOT IN ('cancelled', 'delivery_failed')
      ), 0)
      INTO v_after_qty
      FROM public.product_variants pv
      WHERE pv.id = v_oi.variant_id;
      v_before_qty := v_after_qty + v_oi.quantity;
      v_item_cogs := GREATEST(0, ROUND(v_before_qty * v_item_cost, 3) - ROUND(v_after_qty * v_item_cost, 3));
      v_total_cogs := v_total_cogs + v_item_cogs;

      UPDATE public.stock_movements
      SET unit_cost      = v_item_cost,
          total_cost     = -(v_item_cogs),
          avg_cost_after = v_item_cost,
          ref_table      = 'orders',
          ref_id         = p_order_id
      WHERE ref_order_id = p_order_id
        AND variant_id   = v_oi.variant_id
        AND movement_type = 'SALE'
        AND total_cost   = 0;
    END IF;
  END LOOP;

  IF v_total_cogs > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(
      jsonb_build_object(
        'system_key', 'COGS', 'debit', v_total_cogs, 'credit', 0,
        'memo', 'تكلفة البضاعة المباعة (IAS 2) — ' || v_inv_number
      ),
      jsonb_build_object(
        'system_key', 'INVENTORY', 'debit', 0, 'credit', v_total_cogs,
        'memo', 'صرف مخزون مباع (IAS 2) — ' || v_inv_number
      )
    );
  END IF;

  -- 7. Post Balanced Double-Entry Journal Entry
  v_je_res := public.post_journal_entry(
    v_ord.restaurant_id,
    v_post_date,
    'sale',
    'فاتورة مبيعات رقم ' || v_inv_number || ' — طلب #' || v_ord.display_number,
    v_je_lines,
    'orders',
    v_ord.id,
    'SALE:' || v_ord.id::TEXT
  );
  v_je_id := (v_je_res->>'journal_entry_id')::UUID;

  -- 8. Persist Normalized order_payments Rows
  FOR v_pr IN SELECT value FROM jsonb_array_elements(v_pay_rows)
  LOOP
    INSERT INTO public.order_payments (
      restaurant_id, order_id, shift_id, line_no,
      payment_method, payment_method_id, treasury_id, gl_account_id,
      gross_amount, gateway_fee, net_amount, is_clearing, reference_no
    )
    VALUES (
      v_ord.restaurant_id, v_ord.id, p_shift_id, (v_pr->>'line_no')::SMALLINT,
      v_pr->>'payment_method',
      NULLIF(v_pr->>'payment_method_id', '')::UUID,
      NULLIF(v_pr->>'treasury_id', '')::UUID,
      (v_pr->>'gl_account_id')::UUID,
      (v_pr->>'gross_amount')::NUMERIC(15,3),
      (v_pr->>'gateway_fee')::NUMERIC(15,3),
      (v_pr->>'net_amount')::NUMERIC(15,3),
      COALESCE((v_pr->>'is_clearing')::BOOLEAN, false),
      COALESCE(v_pr->>'reference_no', '')
    );
  END LOOP;

  -- Determine payment_status
  IF v_ar_total = 0 AND v_cod_total = 0 THEN
    v_new_pay_stat := 'paid';
  ELSIF v_paid_now > 0 THEN
    v_new_pay_stat := 'partial';
  ELSE
    v_new_pay_stat := v_ord.payment_status;
  END IF;

  -- 9. Lock invoice_number, JE, delivery_fee_mode, AR & shift_id onto orders
  UPDATE public.orders
  SET invoice_number         = v_inv_number,
      sales_journal_entry_id = v_je_id,
      delivery_fee_mode      = v_del_mode,
      courier_delivery_cost  = v_courier_cost,
      shift_id               = COALESCE(p_shift_id, shift_id),
      ar_paid_amount         = 0,
      ar_balance_due         = v_ar_total,
      ar_due_date            = CASE WHEN v_ar_total > 0 THEN COALESCE(p_ar_due_date, v_post_date + 30) ELSE NULL END,
      payment_status         = v_new_pay_stat
  WHERE id = v_ord.id;

  RETURN jsonb_build_object(
    'ok', true,
    'order_id', v_ord.id,
    'invoice_number', v_inv_number,
    'journal_entry_id', v_je_id,
    'entry_number', v_je_res->>'entry_number',
    'revenue_subtotal', v_subtotal,
    'delivery_fee', v_delivery_fee,
    'delivery_fee_mode', v_del_mode,
    'courier_delivery_cost', v_courier_cost,
    'discount_amount', v_discount,
    'tax_amount', v_tax,
    'net_due', v_net_due,
    'gateway_fees_total', v_total_gw_fee,
    'ar_balance_due', v_ar_total,
    'cod_amount', v_cod_total,
    'cogs_total', v_total_cogs,
    'debit_account', v_first_key,
    'payments_count', jsonb_array_length(v_pay_rows)
  );
END;
$function$;

-- 7. DEF-01: get_reconciliation_report (unposted-order subledger parity)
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

  -- 3. Inventory Subledger (IAS 2 — Exact 0.000, includes reserved_qty for unposted orders still in GL 1200)
  -- v8.4.1 DEF-01: Include unposted non-cancelled order items still in GL 1200 alongside stock_qty + reserved_qty
  SELECT COALESCE(SUM(ROUND((
    COALESCE(pv.stock_qty, 0)
    + COALESCE(pv.reserved_qty, 0)
    + COALESCE((
        SELECT SUM(oi.quantity)
        FROM public.order_items oi
        JOIN public.orders o ON o.id = oi.order_id
        WHERE oi.variant_id = pv.id
          AND o.restaurant_id = p_restaurant_id
          AND o.sales_journal_entry_id IS NULL
          AND COALESCE(o.status, '') NOT IN ('cancelled', 'delivery_failed')
      ), 0)
  ) * pv.moving_avg_cost, 3)), 0)::NUMERIC(15,3)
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
    AND o.status NOT IN ('cancelled', 'delivery_failed', 'failed_delivery')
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

-- 8. DEF-02: create_odoo_store_order (block anon hidden products)
CREATE OR REPLACE FUNCTION public.create_odoo_store_order(p_restaurant_id uuid, p_customer_name text, p_customer_phone text, p_customer_whatsapp text, p_delivery_address text, p_gps_lat double precision, p_gps_lng double precision, p_delivery_fee numeric, p_deposit_paid numeric, p_order_note text, p_items jsonb, p_delivery_zone_id uuid, p_promo_code text, p_idempotency_key text, p_fbclid text, p_fbc text, p_fbp text, p_utm_source text, p_utm_medium text, p_utm_campaign text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_tz               TEXT;
  v_today            DATE;
  v_display_number   INTEGER;
  v_cycle_number     SMALLINT;
  v_tracking_code    TEXT;
  v_is_staff         BOOLEAN := false;
  v_fp               TEXT;
  v_idem_key         TEXT := NULLIF(left(btrim(COALESCE(p_idempotency_key, '')), 120), '');
  v_existing_ord     public.orders%ROWTYPE;
  v_order_id         UUID;
  v_item             JSONB;
  v_prod_id          UUID;
  v_var_id           UUID;
  v_explicit_var     BOOLEAN;
  v_ptav_ids         UUID[];
  v_no_var_ids       UUID[];
  v_no_var_extra     NUMERIC(15,3) := 0;
  v_custom_vals      JSONB;
  v_qty              INTEGER;
  v_var              RECORD;
  v_unit_price       NUMERIC(15,3);
  v_subtotal         NUMERIC(15,3) := 0;
  v_delivery_fee     NUMERIC(15,3) := 0;
  v_discount_amount  NUMERIC(15,3) := 0;
  v_promo_code_clean TEXT := NULLIF(upper(btrim(COALESCE(p_promo_code, ''))), '');
  v_promo            public.promo_codes%ROWTYPE;
  v_free_delivery    BOOLEAN := false;
  v_zone_name        TEXT := NULL;
  v_quote            JSONB;
  v_deposit_paid     NUMERIC(15,3) := 0;
  v_total            NUMERIC(15,3);
  v_new_balance      INTEGER;
  v_variant_label    TEXT;
  v_items_json       JSONB := '[]'::jsonb;
  v_resolved_items   JSONB := '[]'::jsonb;
  v_lock_var_ids     UUID[] := '{}';
  v_ord_idx          INTEGER := 0;
  v_risk             JSONB;
BEGIN
  v_is_staff := public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager','cashier']);

  IF v_idem_key IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(
      hashtext('ord_idem:' || p_restaurant_id::text || ':' || v_idem_key)
    );

    SELECT * INTO v_existing_ord
    FROM public.orders
    WHERE restaurant_id = p_restaurant_id
      AND idempotency_key = v_idem_key
    LIMIT 1;

    IF FOUND THEN
      RETURN jsonb_build_object(
        'idempotent_replay', true,
        'order_id', v_existing_ord.id,
        'display_number', v_existing_ord.display_number,
        'tracking_code', v_existing_ord.tracking_code,
        'subtotal', v_existing_ord.subtotal_amount,
        'promo_code', v_existing_ord.promo_code,
        'discount_amount', COALESCE(v_existing_ord.discount_amount, 0),
        'delivery_fee', COALESCE(v_existing_ord.delivery_fee, 0),
        'total', v_existing_ord.total_amount,
        'deposit_paid', COALESCE(v_existing_ord.deposit_paid, 0),
        'cod_due', GREATEST(0, ROUND(v_existing_ord.total_amount - COALESCE(v_existing_ord.deposit_paid, 0), 3))
      );
    END IF;
  END IF;

  v_fp := public._rate_limit_client_fp('');

  IF NOT public.enforce_rpc_rate_limit(
       'create_odoo_store_order:' || p_restaurant_id::text || ':' || v_fp,
       CASE WHEN v_is_staff THEN 60 ELSE 10 END,
       60
     ) THEN
    RAISE EXCEPTION 'RATE_LIMIT_EXCEEDED: تم تجاوز الحد المسموح للطلبات من هذا الاتصال — يرجى المحاولة بعد دقيقة';
  END IF;

  IF v_fp LIKE 'fp:%' THEN
    IF NOT public.enforce_rpc_rate_limit(
         'create_odoo_store_order:' || p_restaurant_id::text || ':null_ip_store',
         CASE WHEN v_is_staff THEN 60 ELSE 30 END,
         60
       ) THEN
      RAISE EXCEPTION 'RATE_LIMIT_EXCEEDED: الضغط مرتفع حالياً على المتجر — يرجى المحاولة بعد دقيقة';
    END IF;
  END IF;

  IF NOT v_is_staff THEN
    IF NOT public.enforce_rpc_rate_limit(
         'create_odoo_store_order:' || p_restaurant_id::text || ':client:' || md5(COALESCE(NULLIF(regexp_replace(COALESCE(p_customer_phone, ''), '\D', '', 'g'), ''), 'anon')),
         5, 60
       ) THEN
      RAISE EXCEPTION 'RATE_LIMIT_EXCEEDED: تم تجاوز الحد المسموح لطلباتك — يرجى المحاولة بعد دقيقة';
    END IF;
  END IF;
  IF NOT public.enforce_rpc_rate_limit('create_odoo_store_order:' || p_restaurant_id::text || ':global', 120, 60) THEN
    RAISE EXCEPTION 'RATE_LIMIT_EXCEEDED: الضغط مرتفع حالياً على المتجر — يرجى المحاولة بعد دقيقة';
  END IF;

  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'Order must contain at least one item';
  END IF;
  IF jsonb_array_length(p_items) > 50 THEN
    RAISE EXCEPTION 'Order cannot exceed 50 items';
  END IF;

  SELECT timezone INTO v_tz
  FROM public.restaurants
  WHERE id = p_restaurant_id AND is_active = true;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'STORE_NOT_FOUND: المتجر غير موجود أو غير نشط';
  END IF;

  IF NOT v_is_staff
     AND p_delivery_zone_id IS NULL
     AND EXISTS (
       SELECT 1 FROM public.delivery_zones dz
       WHERE dz.restaurant_id = p_restaurant_id AND dz.is_active = true
     ) THEN
    RAISE EXCEPTION 'DELIVERY_ZONE_REQUIRED: يجب اختيار منطقة التوصيل لإتمام الطلب';
  END IF;

  v_today := (now() AT TIME ZONE COALESCE(v_tz, 'Africa/Tripoli'))::date;
  v_deposit_paid := 0;

  SELECT nq.display_number, nq.cycle_number
  INTO v_display_number, v_cycle_number
  FROM public.next_queue_number(p_restaurant_id, v_today) AS nq;

  v_tracking_code := 'OB-' || upper(substr(md5(gen_random_uuid()::text), 1, 8));

  INSERT INTO public.orders (
    restaurant_id, service_date, display_number, cycle_number, tracking_code,
    order_type, source_channel,
    customer_name, customer_phone, customer_whatsapp,
    delivery_zone_id, delivery_address, delivery_lat, delivery_lng, gps_lat, gps_lng,
    delivery_fee, deposit_paid, general_notes,
    payment_method, payment_status, status,
    subtotal_amount, discount_amount, total_amount, idempotency_key,
    fbclid, fbc, fbp, utm_source, utm_medium, utm_campaign
  )
  VALUES (
    p_restaurant_id, v_today, v_display_number, v_cycle_number, v_tracking_code,
    'store_delivery', 'storefront',
    left(btrim(COALESCE(p_customer_name, '')), 120),
    left(btrim(COALESCE(p_customer_phone, '')), 30),
    left(btrim(COALESCE(NULLIF(p_customer_whatsapp, ''), p_customer_phone, '')), 30),
    p_delivery_zone_id,
    left(btrim(COALESCE(p_delivery_address, '')), 300),
    CASE WHEN p_gps_lat IS NOT NULL THEN round(p_gps_lat::numeric, 6) ELSE NULL END,
    CASE WHEN p_gps_lng IS NOT NULL THEN round(p_gps_lng::numeric, 6) ELSE NULL END,
    p_gps_lat, p_gps_lng,
    0, v_deposit_paid,
    left(COALESCE(p_order_note, ''), 500),
    'cod', 'cod_pending', 'pending',
    0, 0, 0, v_idem_key,
    NULLIF(left(btrim(COALESCE(p_fbclid, '')), 150), ''),
    NULLIF(left(btrim(COALESCE(p_fbc, '')), 150), ''),
    NULLIF(left(btrim(COALESCE(p_fbp, '')), 150), ''),
    NULLIF(left(btrim(COALESCE(p_utm_source, '')), 80), ''),
    NULLIF(left(btrim(COALESCE(p_utm_medium, '')), 80), ''),
    NULLIF(left(btrim(COALESCE(p_utm_campaign, '')), 120), '')
  )
  RETURNING id INTO v_order_id;

  FOR v_item IN
    SELECT elem AS value
    FROM jsonb_array_elements(p_items) WITH ORDINALITY AS t(elem, ord)
    ORDER BY ord ASC
  LOOP
    v_ord_idx := v_ord_idx + 1;
    v_prod_id := NULLIF(v_item->>'product_id', '')::uuid;
    v_qty := COALESCE((v_item->>'qty')::integer, 1);
    IF v_qty < 1 OR v_qty > 100 THEN
      RAISE EXCEPTION 'INVALID_QTY: الكمية لكل صنف يجب أن تكون بين 1 و 100 (المُدخل: %)', v_qty;
    END IF;

    SELECT COALESCE(array_agg(x::uuid), '{}') INTO v_ptav_ids
    FROM jsonb_array_elements_text(COALESCE(v_item->'selected_ptav_ids', '[]'::jsonb)) AS x;

    IF NULLIF(v_item->>'variant_id', '') IS NOT NULL THEN
      v_explicit_var := true;
      v_var_id := (v_item->>'variant_id')::uuid;
    ELSE
      v_explicit_var := false;
      v_var_id := public.resolve_or_create_dynamic_variant(v_prod_id, v_ptav_ids);
    END IF;

    v_lock_var_ids := array_append(v_lock_var_ids, v_var_id);
    v_resolved_items := v_resolved_items || jsonb_build_array(jsonb_build_object(
      'ord', v_ord_idx,
      'variant_id', v_var_id,
      'explicit_var', v_explicit_var,
      'qty', v_qty,
      'selected_ptav_ids', COALESCE(v_item->'selected_ptav_ids', '[]'::jsonb),
      'no_variant_ptav_ids', COALESCE(v_item->'no_variant_ptav_ids', '[]'::jsonb),
      'custom_values', COALESCE(v_item->'custom_values', '{}'::jsonb),
      'variant_label', COALESCE(v_item->>'variant_label', ''),
      'item_note', COALESCE(v_item->>'item_note', '')
    ));
  END LOOP;

  PERFORM pv.id
  FROM public.product_variants pv
  WHERE pv.id = ANY(v_lock_var_ids)
    AND pv.restaurant_id = p_restaurant_id
  ORDER BY pv.id ASC
  FOR UPDATE OF pv;

  FOR v_item IN
    SELECT elem AS value
    FROM jsonb_array_elements(v_resolved_items) AS t(elem)
    ORDER BY (elem->>'variant_id')::uuid ASC, (elem->>'ord')::integer ASC
  LOOP
    v_var_id := (v_item->>'variant_id')::uuid;
    v_explicit_var := COALESCE((v_item->>'explicit_var')::boolean, false);
    v_qty := (v_item->>'qty')::integer;
    v_custom_vals := COALESCE(v_item->'custom_values', '{}'::jsonb);

    SELECT COALESCE(array_agg(x::uuid), '{}') INTO v_ptav_ids
    FROM jsonb_array_elements_text(COALESCE(v_item->'selected_ptav_ids', '[]'::jsonb)) AS x;

    SELECT COALESCE(array_agg(x::uuid), '{}') INTO v_no_var_ids
    FROM jsonb_array_elements_text(COALESCE(v_item->'no_variant_ptav_ids', '[]'::jsonb)) AS x;

    SELECT pv.id, pv.product_id, pv.sku, pv.size, pv.color, pv.price, pv.cost_price,
           pv.moving_avg_cost, pv.stock_qty, pv.is_dynamic, p.name AS product_name, COALESCE(p.show_in_storefront, true) AS show_in_storefront
    INTO v_var
    FROM public.product_variants pv
    JOIN public.products p ON p.id = pv.product_id
    WHERE pv.id = v_var_id
      AND pv.restaurant_id = p_restaurant_id
      AND pv.is_active = true
      AND p.is_active = true
    FOR UPDATE OF pv;

    IF v_var.id IS NULL THEN
      RAISE EXCEPTION 'Active variant not found: %', v_var_id;
    END IF;

    -- v8.4.1 DEF-02: Block non-staff (anon) storefront orders on hidden products
    IF NOT v_is_staff AND NOT v_var.show_in_storefront THEN
      RAISE EXCEPTION 'PRODUCT_HIDDEN: هذا الصنف مخفي عن واجهة المتجر ولا يمكن طلبه أونلاين';
    END IF;

    IF NOT v_var.is_dynamic AND v_var.stock_qty < v_qty THEN
      RAISE EXCEPTION 'Insufficient stock for SKU % (available: %, requested: %)', v_var.sku, v_var.stock_qty, v_qty;
    END IF;

    SELECT COALESCE(SUM(GREATEST(0, COALESCE(ptav.price_extra, 0))), 0)
    INTO v_no_var_extra
    FROM public.product_template_attribute_values ptav
    JOIN public.product_attributes pa ON pa.id = ptav.attribute_id
    WHERE ptav.id = ANY(v_no_var_ids)
      AND ptav.product_id = v_var.product_id
      AND ptav.restaurant_id = p_restaurant_id
      AND ptav.ptav_active = true
      AND pa.create_variant = 'no_variant';

    IF v_explicit_var THEN
      v_unit_price := ROUND(GREATEST(0, COALESCE(v_var.price, 0)) + v_no_var_extra, 3);
    ELSIF cardinality(v_ptav_ids) > 0 THEN
      v_unit_price := ROUND(GREATEST(0, public.calculate_combination_price(v_var.product_id, v_ptav_ids)) + v_no_var_extra, 3);
    ELSE
      v_unit_price := ROUND(GREATEST(0, COALESCE(v_var.price, 0)) + v_no_var_extra, 3);
    END IF;

    IF NOT v_var.is_dynamic THEN
      v_new_balance := v_var.stock_qty - v_qty;
      UPDATE public.product_variants
      SET stock_qty = v_new_balance, updated_at = now()
      WHERE id = v_var.id;

      INSERT INTO public.stock_movements (
        restaurant_id, variant_id, movement_type, qty_delta, balance_after, ref_order_id, note
      )
      VALUES (
        p_restaurant_id, v_var.id, 'SALE', -v_qty, v_new_balance, v_order_id, 'بيع طلب متجر'
      );
    END IF;

    v_variant_label := COALESCE(
      NULLIF(btrim(COALESCE(v_item->>'variant_label', '')), ''),
      NULLIF(btrim(concat_ws(' / ', NULLIF(v_var.color, ''), NULLIF(v_var.size, ''))), ''),
      v_var.sku
    );

    INSERT INTO public.order_items (
      restaurant_id, order_id, dish_id, variant_id, sku, variant_label,
      dish_name, unit_price, unit_cost_snapshot, quantity,
      no_variant_ptav_ids, custom_values, item_note
    )
    VALUES (
      p_restaurant_id, v_order_id, v_var.product_id, v_var.id, v_var.sku, v_variant_label,
      v_var.product_name || ' [' || v_var.sku || ']',
      v_unit_price, COALESCE(NULLIF(v_var.moving_avg_cost, 0), v_var.cost_price, 0), v_qty,
      v_no_var_ids, v_custom_vals,
      COALESCE(v_item->>'item_note', '')
    );

    v_items_json := v_items_json || jsonb_build_array(jsonb_build_object(
      'product_id', v_var.product_id,
      'variant_id', v_var.id,
      'sku', v_var.sku,
      'name', v_var.product_name,
      'variant_label', v_variant_label,
      'qty', v_qty,
      'unit_price', v_unit_price,
      'line_total', ROUND(v_unit_price * v_qty, 3)
    ));

    v_subtotal := ROUND(v_subtotal + ROUND(v_unit_price * v_qty, 3), 3);
  END LOOP;

  IF v_promo_code_clean IS NOT NULL THEN
    SELECT * INTO v_promo
    FROM public.promo_codes
    WHERE restaurant_id = p_restaurant_id
      AND upper(code) = v_promo_code_clean
      AND is_active = true
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'INVALID_PROMO_CODE: كود الخصم (%) غير صالح أو غير نشط', v_promo_code_clean;
    END IF;
    IF v_promo.expires_at IS NOT NULL AND v_promo.expires_at < v_today THEN
      RAISE EXCEPTION 'PROMO_EXPIRED: انتهت صلاحية كود الخصم (%)', v_promo_code_clean;
    END IF;
    IF v_promo.max_uses IS NOT NULL AND v_promo.used_count >= v_promo.max_uses THEN
      RAISE EXCEPTION 'PROMO_LIMIT_REACHED: تم استنفاد الحد الأقصى لاستخدام الكوبون (%)', v_promo_code_clean;
    END IF;
    IF v_subtotal < COALESCE(v_promo.min_order_amount, 0) THEN
      RAISE EXCEPTION 'PROMO_MIN_ORDER: الحد الأدنى للطلب لهذا الكوبون هو % د.ل', v_promo.min_order_amount;
    END IF;

    IF v_promo.discount_type = 'percent' THEN
      v_discount_amount := LEAST(v_subtotal, ROUND(v_subtotal * (v_promo.discount_value / 100.0), 3));
    ELSIF v_promo.discount_type = 'fixed' THEN
      v_discount_amount := LEAST(v_subtotal, ROUND(v_promo.discount_value, 3));
    ELSIF v_promo.discount_type = 'free_delivery' THEN
      v_free_delivery := true;
    ELSIF v_promo.discount_type = 'buy_x_get_y' THEN
      v_discount_amount := LEAST(
        v_subtotal,
        public._compute_buy_x_get_y_discount(
          COALESCE(v_promo.buy_qty, 0),
          COALESCE(v_promo.get_qty, 0),
          COALESCE(v_promo.get_discount_pct, 100.00),
          v_items_json
        )
      );
    END IF;

    -- v8.2-P1: Enforce linked marketing campaign LYD budget cap if configured
    IF v_discount_amount > 0 THEN
      PERFORM 1
      FROM public.marketing_campaigns mc
      WHERE mc.restaurant_id = p_restaurant_id
        AND mc.auto_coupon_id = v_promo.id
        AND mc.is_active = true
        AND mc.budget_limit_lyd > 0
        AND (mc.budget_used_lyd + v_discount_amount) > mc.budget_limit_lyd;
      IF FOUND THEN
        RAISE EXCEPTION 'CAMPAIGN_BUDGET_EXCEEDED: تم استنفاد ميزانية الحملة الترويجية لهذا الكوبون (%)', v_promo_code_clean;
      END IF;

      UPDATE public.marketing_campaigns
      SET budget_used_lyd = ROUND(budget_used_lyd + v_discount_amount, 3),
          updated_at = now()
      WHERE restaurant_id = p_restaurant_id
        AND auto_coupon_id = v_promo.id
        AND is_active = true;
    END IF;

    UPDATE public.promo_codes
    SET used_count = used_count + 1
    WHERE id = v_promo.id;
  END IF;

  IF p_delivery_zone_id IS NOT NULL THEN
    v_quote := public.get_delivery_quote(p_restaurant_id, p_delivery_zone_id, v_subtotal);
    IF COALESCE((v_quote->>'ok')::boolean, false) IS NOT TRUE THEN
      RAISE EXCEPTION 'INVALID_DELIVERY_ZONE: %', COALESCE(v_quote->>'error', 'منطقة التوصيل غير صالحة');
    END IF;
    v_delivery_fee := ROUND(COALESCE((v_quote->>'fee')::numeric, 0), 3);
    v_zone_name := v_quote->>'zone_name';
  ELSIF v_is_staff THEN
    v_delivery_fee := GREATEST(0, ROUND(COALESCE(p_delivery_fee, 0), 3));
  ELSE
    v_delivery_fee := 0;
  END IF;

  IF v_free_delivery THEN
    v_delivery_fee := 0;
  END IF;

  v_total := GREATEST(0, ROUND(v_subtotal - v_discount_amount + v_delivery_fee, 3));

  -- v8.1-P1: Compute deterministic COD Risk Score (excluding current in-flight order)
  v_risk := public._compute_cod_risk_score(
    p_restaurant_id, p_customer_phone, v_total, p_delivery_zone_id, v_order_id
  );

  UPDATE public.orders
  SET subtotal_amount    = v_subtotal,
      promo_code         = v_promo_code_clean,
      discount_amount    = v_discount_amount,
      delivery_fee       = v_delivery_fee,
      delivery_zone_name = v_zone_name,
      deposit_paid       = v_deposit_paid,
      total_amount       = v_total,
      items_json         = v_items_json,
      cod_risk_score     = COALESCE((v_risk->>'score')::smallint, 0),
      cod_risk_reasons   = COALESCE(v_risk->'reasons', '[]'::jsonb),
      updated_at         = now()
  WHERE id = v_order_id;

  RETURN jsonb_build_object(
    'order_id', v_order_id,
    'display_number', v_display_number,
    'tracking_code', v_tracking_code,
    'subtotal', v_subtotal,
    'promo_code', v_promo_code_clean,
    'discount_amount', v_discount_amount,
    'delivery_fee', v_delivery_fee,
    'total', v_total,
    'deposit_paid', v_deposit_paid,
    'cod_due', GREATEST(0, ROUND(v_total - v_deposit_paid, 3))
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.create_odoo_store_order(UUID, TEXT, TEXT, TEXT, TEXT, DOUBLE PRECISION, DOUBLE PRECISION, NUMERIC, NUMERIC, TEXT, JSONB, UUID, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.create_odoo_store_order(UUID, TEXT, TEXT, TEXT, TEXT, DOUBLE PRECISION, DOUBLE PRECISION, NUMERIC, NUMERIC, TEXT, JSONB, UUID, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT) TO anon, authenticated;

-- 9. DEF-03: get_meta_catalog_feed_rows (filter show_in_storefront = true)
CREATE OR REPLACE FUNCTION public.get_meta_catalog_feed_rows(p_restaurant_id uuid, p_base_url text DEFAULT ''::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_store_name TEXT := 'Orbit Boutique Women';
  v_req_base   TEXT := regexp_replace(btrim(COALESCE(p_base_url, '')), '/+$', '');
  v_db_canon   TEXT := '';
  v_db_mkt     TEXT := '';
  v_base       TEXT := '';
  v_feed_on    BOOLEAN := true;
  v_rows       JSONB;
  v_fp         TEXT;
BEGIN
  IF p_restaurant_id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'معرّف المتجر مطلوب', 'rows', '[]'::jsonb);
  END IF;

  -- Per-IP, NULL-IP bucket, and per-store global rate limits
  v_fp := public._rate_limit_client_fp('');
  IF NOT public.enforce_rpc_rate_limit('meta_catalog_feed:' || p_restaurant_id::text || ':' || v_fp, 30, 60) THEN
    RETURN jsonb_build_object('ok', false, 'rate_limited', true, 'error', 'محاولات كثيرة — يرجى الانتظار دقيقة', 'rows', '[]'::jsonb);
  END IF;

  IF v_fp LIKE 'fp:%' THEN
    IF NOT public.enforce_rpc_rate_limit('meta_catalog_feed:' || p_restaurant_id::text || ':null_ip_store', 90, 60) THEN
      RETURN jsonb_build_object('ok', false, 'rate_limited', true, 'error', 'محاولات كثيرة — يرجى الانتظار دقيقة', 'rows', '[]'::jsonb);
    END IF;
  END IF;

  IF NOT public.enforce_rpc_rate_limit('meta_catalog_feed:' || p_restaurant_id::text || ':global', 240, 60) THEN
    RETURN jsonb_build_object('ok', false, 'rate_limited', true, 'error', 'الخدمة مزدحمة حالياً', 'rows', '[]'::jsonb);
  END IF;

  SELECT COALESCE(NULLIF(btrim(r.name), ''), 'Orbit Boutique Women')
  INTO v_store_name
  FROM public.restaurants r
  WHERE r.id = p_restaurant_id AND r.is_active = true;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'المتجر غير موجود أو غير نشط', 'rows', '[]'::jsonb);
  END IF;

  SELECT COALESCE(regexp_replace(btrim(COALESCE(sp.canonical_url, '')), '/+$', ''), '')
  INTO v_db_canon
  FROM public.store_policies sp
  WHERE sp.restaurant_id = p_restaurant_id;

  SELECT
    COALESCE(s.catalog_feed_enabled, true),
    COALESCE(regexp_replace(btrim(COALESCE(s.default_store_url, '')), '/+$', ''), '')
  INTO v_feed_on, v_db_mkt
  FROM public.restaurant_marketing_secrets s
  WHERE s.restaurant_id = p_restaurant_id;

  IF NOT FOUND THEN
    v_feed_on := true;
    v_db_mkt := '';
  END IF;

  IF NOT v_feed_on THEN
    RETURN jsonb_build_object('ok', false, 'error', 'تغذية كتالوج ميتا معطّلة لهذا المتجر', 'rows', '[]'::jsonb);
  END IF;

  -- Prefer DB-configured canonical URL over untrusted caller p_base_url
  IF v_db_canon ~* '^https?://[^\s<>"]+$' THEN
    v_base := v_db_canon;
  ELSIF v_db_mkt ~* '^https?://[^\s<>"]+$' THEN
    v_base := v_db_mkt;
  ELSIF v_req_base ~* '^https?://[^\s<>"]+$' THEN
    v_base := v_req_base;
  ELSE
    v_base := 'https://orbit-boutique.example';
  END IF;

  -- STRICT: NEVER select cost_price or moving_avg_cost; bounded to 2000 rows
  SELECT COALESCE(jsonb_agg(sub.row_obj), '[]'::jsonb)
  INTO v_rows
  FROM (
    SELECT jsonb_build_object(
      'id', COALESCE(NULLIF(btrim(pv.sku), ''), pv.id::text),
      'item_group_id', p.id::text,
      'title', btrim(p.name || CASE WHEN COALESCE(pv.size, '') <> '' OR COALESCE(pv.color, '') <> ''
                                    THEN ' - ' || concat_ws(' / ', NULLIF(pv.color, ''), NULLIF(pv.size, ''))
                                    ELSE '' END),
      'description', COALESCE(NULLIF(btrim(p.description), ''), p.name),
      'availability', CASE WHEN COALESCE(pv.stock_qty, 0) > 0 THEN 'in stock' ELSE 'out of stock' END,
      'condition', 'new',
      'price', to_char(ROUND(COALESCE(NULLIF(pv.price, 0), p.base_price, 0), 3), 'FM999999990.000') || ' LYD',
      'link', v_base || '/?product=' || p.id::text,
      'image_link', COALESCE(NULLIF(btrim(p.images->>0), ''), ''),
      'brand', v_store_name,
      'size', COALESCE(pv.size, ''),
      'color', COALESCE(pv.color, '')
    ) AS row_obj
    FROM public.product_variants pv
    JOIN public.products p ON p.id = pv.product_id
    WHERE pv.restaurant_id = p_restaurant_id
      AND pv.is_active = true
      AND p.is_active = true
      AND COALESCE(p.show_in_storefront, true) = true
      AND COALESCE(pv.is_dynamic, false) = false
    ORDER BY p.name ASC, pv.sku ASC
    LIMIT 2000
  ) sub;

  RETURN jsonb_build_object(
    'ok', true,
    'brand', v_store_name,
    'base_url', v_base,
    'count', jsonb_array_length(v_rows),
    'rows', v_rows
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.get_meta_catalog_feed_rows(UUID, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_meta_catalog_feed_rows(UUID, TEXT) TO anon, authenticated;

-- 10. DEF-03: get_llms_txt_payload (filter show_in_storefront = true)
CREATE OR REPLACE FUNCTION public.get_llms_txt_payload(p_restaurant_id uuid, p_base_url text DEFAULT ''::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_pol      JSONB;
  v_req_base TEXT := regexp_replace(btrim(COALESCE(p_base_url, '')), '/+$', '');
  v_db_canon TEXT := '';
  v_db_mkt   TEXT := '';
  v_base     TEXT := '';
  v_zones    JSONB := '[]'::jsonb;
  v_products JSONB := '[]'::jsonb;
  v_fp       TEXT;
BEGIN
  IF p_restaurant_id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'معرّف المتجر مطلوب');
  END IF;

  -- Per-IP, NULL-IP bucket, and per-store global rate limits
  v_fp := public._rate_limit_client_fp('');
  IF NOT public.enforce_rpc_rate_limit('llms_txt:' || p_restaurant_id::text || ':' || v_fp, 30, 60) THEN
    RETURN jsonb_build_object('ok', false, 'rate_limited', true, 'error', 'محاولات كثيرة — يرجى الانتظار دقيقة');
  END IF;

  IF v_fp LIKE 'fp:%' THEN
    IF NOT public.enforce_rpc_rate_limit('llms_txt:' || p_restaurant_id::text || ':null_ip_store', 90, 60) THEN
      RETURN jsonb_build_object('ok', false, 'rate_limited', true, 'error', 'محاولات كثيرة — يرجى الانتظار دقيقة');
    END IF;
  END IF;

  IF NOT public.enforce_rpc_rate_limit('llms_txt:' || p_restaurant_id::text || ':global', 240, 60) THEN
    RETURN jsonb_build_object('ok', false, 'rate_limited', true, 'error', 'الخدمة مزدحمة حالياً');
  END IF;

  v_pol := public.get_public_store_seo_and_policies(p_restaurant_id);
  IF NOT COALESCE((v_pol->>'ok')::boolean, false) THEN
    RETURN v_pol;
  END IF;

  IF NOT COALESCE((v_pol->>'llms_enabled')::boolean, true) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'ملف llms.txt معطّل لهذا المتجر');
  END IF;

  v_db_canon := regexp_replace(btrim(COALESCE(v_pol->>'canonical_url', '')), '/+$', '');
  SELECT COALESCE(regexp_replace(btrim(COALESCE(s.default_store_url, '')), '/+$', ''), '')
  INTO v_db_mkt
  FROM public.restaurant_marketing_secrets s
  WHERE s.restaurant_id = p_restaurant_id;

  -- Prefer DB canonical URL over untrusted caller p_base_url
  IF v_db_canon ~* '^https?://[^\s<>"]+$' THEN
    v_base := v_db_canon;
  ELSIF v_db_mkt ~* '^https?://[^\s<>"]+$' THEN
    v_base := v_db_mkt;
  ELSIF v_req_base ~* '^https?://[^\s<>"]+$' THEN
    v_base := v_req_base;
  ELSE
    v_base := 'https://orbit-boutique.example';
  END IF;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'name', dz.name,
    'fee_lyd', ROUND(COALESCE(dz.fee, 0), 3)
  ) ORDER BY dz.fee ASC, dz.name ASC), '[]'::jsonb)
  INTO v_zones
  FROM public.delivery_zones dz
  WHERE dz.restaurant_id = p_restaurant_id
    AND dz.is_active = true;

  -- STRICT: NEVER select cost_price or moving_avg_cost
  SELECT COALESCE(jsonb_agg(prod_row), '[]'::jsonb)
  INTO v_products
  FROM (
    SELECT jsonb_build_object(
      'id', p.id,
      'name', p.name,
      'category', COALESCE(c.name, 'عام'),
      'description', COALESCE(NULLIF(btrim(p.description), ''), p.name),
      'price_lyd', ROUND(COALESCE(MIN(NULLIF(pv.price, 0)), p.base_price, 0), 3),
      'in_stock', COALESCE(SUM(GREATEST(COALESCE(pv.stock_qty, 0), 0)), 0) > 0,
      'url', v_base || '/?product=' || p.id::text
    ) AS prod_row
    FROM public.products p
    LEFT JOIN public.categories c ON c.id = p.category_id
    LEFT JOIN public.product_variants pv
      ON pv.product_id = p.id
     AND pv.restaurant_id = p_restaurant_id
     AND pv.is_active = true
    WHERE p.restaurant_id = p_restaurant_id
      AND p.is_active = true
      AND COALESCE(p.show_in_storefront, true) = true
    GROUP BY p.id, p.name, c.name, p.description, p.base_price
    ORDER BY p.name ASC
    LIMIT 200
  ) sub;

  RETURN jsonb_build_object(
    'ok', true,
    'base_url', v_base,
    'store', v_pol,
    'delivery_zones', v_zones,
    'products', v_products
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.get_llms_txt_payload(UUID, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_llms_txt_payload(UUID, TEXT) TO anon, authenticated;
