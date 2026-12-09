-- ============================================================================
-- Migration 014 (Step P1.2): Unify LYD 3-Decimal Precision (0.001 Dirham)
-- Across Purchases (006), Sales/Expenses/Stocktake (007) & Reports (008)
-- ============================================================================
-- Fixes KL-03 from AUDIT_REPORT_v4.0.0.md:
--   Migration 010 upgraded table columns, deposits & returns to NUMERIC(15,3)
--   but left 006, 007 (post_order_sale_accounting, post_operating_expense,
--   post_inventory_adjustment) and 008 (get_trial_balance, get_general_ledger,
--   get_income_statement, get_balance_sheet) on NUMERIC(14,2) / ROUND(..., 2).
-- ============================================================================

ALTER TABLE public.order_items
  ALTER COLUMN unit_cost_snapshot TYPE NUMERIC(14,4);


-- --- Upgraded to LYD 3dp: public.post_opening_balances ---
CREATE OR REPLACE FUNCTION public.post_opening_balances(
  p_restaurant_id   UUID,
  p_posting_date    DATE,
  p_cash_amount     NUMERIC DEFAULT 0,
  p_bank_amount     NUMERIC DEFAULT 0,
  p_inventory_lines JSONB DEFAULT '[]'::jsonb,
  p_description     TEXT DEFAULT 'قيد الأرصدة الافتتاحية وبضاعة أول المدة',
  p_idempotency_key TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_cash           NUMERIC(15,3) := ROUND(COALESCE(p_cash_amount, 0), 3);
  v_bank           NUMERIC(15,3) := ROUND(COALESCE(p_bank_amount, 0), 3);
  v_inv_total      NUMERIC(15,3) := 0;
  v_total_equity   NUMERIC(15,3) := 0;
  v_existing_je    RECORD;
  v_rec            RECORD;
  v_var            RECORD;
  v_new_qty        INTEGER;
  v_new_avg        NUMERIC(12,4);
  v_line_val       NUMERIC(15,3);
  v_je_lines       JSONB := '[]'::jsonb;
  v_je_res         JSONB;
  v_items_count    INTEGER := 0;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: ترحيل الأرصدة الافتتاحية يتطلب صلاحية المالك أو المدير';
  END IF;

  IF v_cash < 0 OR v_bank < 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: لا يمكن أن يكون الرصيد الافتتاحي للنقدية أو المصرف سالباً';
  END IF;

  IF p_inventory_lines IS NULL OR jsonb_typeof(p_inventory_lines) <> 'array' THEN
    RAISE EXCEPTION 'INVALID_LINES: يجب تمرير سطور المخزون الافتتاحي كمصفوفة JSON';
  END IF;

  -- Idempotency replay check before mutating stock
  IF p_idempotency_key IS NOT NULL THEN
    SELECT id, entry_number, fiscal_period_id INTO v_existing_je
    FROM public.journal_entries
    WHERE restaurant_id = p_restaurant_id
      AND idempotency_key = p_idempotency_key
    LIMIT 1;

    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'journal_entry_id', v_existing_je.id,
        'entry_number', v_existing_je.entry_number
      );
    END IF;
  END IF;

  -- Ensure COA is seeded for this store
  PERFORM public.seed_default_coa(p_restaurant_id);

  -- Process inventory lines in deterministic variant_id order (prevents deadlocks)
  FOR v_rec IN
    SELECT
      (elem->>'variant_id')::UUID AS variant_id,
      (elem->>'qty')::INTEGER AS qty,
      ROUND((elem->>'unit_cost')::NUMERIC, 4) AS unit_cost
    FROM jsonb_array_elements(p_inventory_lines) AS elem
    ORDER BY (elem->>'variant_id')::UUID
  LOOP
    IF v_rec.variant_id IS NULL OR v_rec.qty IS NULL OR v_rec.qty <= 0 OR v_rec.unit_cost IS NULL OR v_rec.unit_cost < 0 THEN
      RAISE EXCEPTION 'INVALID_OPENING_LINE: سطر مخزون افتتاحي غير صالح (الكمية > 0 والتكلفة >= 0)';
    END IF;

    SELECT id, stock_qty, moving_avg_cost, cost_price
    INTO v_var
    FROM public.product_variants
    WHERE id = v_rec.variant_id AND restaurant_id = p_restaurant_id
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'VARIANT_NOT_FOUND: الصنف/المتغير (%) غير موجود في هذا المتجر', v_rec.variant_id;
    END IF;

    v_line_val := ROUND(v_rec.qty * v_rec.unit_cost, 3);
    v_new_qty  := v_var.stock_qty + v_rec.qty;
    v_new_avg  := ROUND(((v_var.stock_qty * v_var.moving_avg_cost) + v_line_val) / v_new_qty, 4);

    UPDATE public.product_variants
    SET stock_qty       = v_new_qty,
        moving_avg_cost = v_new_avg,
        cost_price      = ROUND(v_new_avg, 3),
        updated_at      = now()
    WHERE id = v_var.id;

    INSERT INTO public.stock_movements (
      restaurant_id, variant_id, movement_type, qty_delta, balance_after,
      unit_cost, total_cost, avg_cost_after, ref_table, note
    )
    VALUES (
      p_restaurant_id, v_var.id, 'OPENING_BALANCE', v_rec.qty, v_new_qty,
      v_rec.unit_cost, v_line_val, v_new_avg, 'opening_balances',
      COALESCE(NULLIF(btrim(p_description), ''), 'بضاعة أول المدة')
    );

    v_inv_total   := v_inv_total + v_line_val;
    v_items_count := v_items_count + 1;
  END LOOP;

  v_total_equity := v_cash + v_bank + v_inv_total;
  IF v_total_equity <= 0 THEN
    RAISE EXCEPTION 'EMPTY_OPENING_BALANCE: يجب إدخال رصيد افتتاحي موجب واحد على الأقل (صندوق أو مصرف أو مخزون)';
  END IF;

  -- Assemble balanced opening journal entry lines
  IF v_cash > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'CASH', 'debit', v_cash, 'credit', 0, 'memo', 'رصيد افتتاحي — الصندوق'
    ));
  END IF;
  IF v_bank > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'BANK', 'debit', v_bank, 'credit', 0, 'memo', 'رصيد افتتاحي — المصرف'
    ));
  END IF;
  IF v_inv_total > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'INVENTORY', 'debit', v_inv_total, 'credit', 0, 'memo', 'بضاعة أول المدة (IAS 2)'
    ));
  END IF;

  v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
    'system_key', 'OWNER_CAPITAL', 'debit', 0, 'credit', v_total_equity, 'memo', 'مقابل الأرصدة الافتتاحية — رأس المال'
  ));

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    p_posting_date,
    'opening',
    COALESCE(NULLIF(btrim(p_description), ''), 'قيد الأرصدة الافتتاحية وبضاعة أول المدة'),
    v_je_lines,
    'opening_balances',
    NULL,
    p_idempotency_key
  );

  RETURN jsonb_build_object(
    'ok', true,
    'journal_entry_id', (v_je_res->>'journal_entry_id')::UUID,
    'entry_number', v_je_res->>'entry_number',
    'cash_amount', v_cash,
    'bank_amount', v_bank,
    'inventory_total', v_inv_total,
    'items_count', v_items_count,
    'total_capital', v_total_equity
  );
END;
$$;


-- --- Upgraded to LYD 3dp: public.post_purchase_invoice ---
CREATE OR REPLACE FUNCTION public.post_purchase_invoice(
  p_restaurant_id       UUID,
  p_supplier_id         UUID,
  p_invoice_date        DATE,
  p_payment_method      TEXT,
  p_lines               JSONB,
  p_freight_cost        NUMERIC DEFAULT 0,
  p_discount_amount     NUMERIC DEFAULT 0,
  p_paid_now            NUMERIC DEFAULT 0,
  p_supplier_invoice_no TEXT DEFAULT '',
  p_due_date            DATE DEFAULT NULL,
  p_notes               TEXT DEFAULT '',
  p_idempotency_key     TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_existing        RECORD;
  v_sup             RECORD;
  v_inv_id          UUID := gen_random_uuid();
  v_inv_number      TEXT;
  v_freight         NUMERIC(15,3) := ROUND(COALESCE(p_freight_cost, 0), 3);
  v_discount        NUMERIC(15,3) := ROUND(COALESCE(p_discount_amount, 0), 3);
  v_subtotal        NUMERIC(15,3) := 0;
  v_total_amount    NUMERIC(15,3) := 0;
  v_paid_amount     NUMERIC(15,3) := 0;
  v_balance_due     NUMERIC(15,3) := 0;
  v_net_adj         NUMERIC(15,3) := 0;
  v_alloc_running   NUMERIC(15,3) := 0;
  v_line_count      INTEGER := 0;
  v_line_idx        INTEGER := 0;
  v_rec             RECORD;
  v_var             RECORD;
  v_line_base       NUMERIC(15,3);
  v_line_adj        NUMERIC(15,3);
  v_line_cap_total  NUMERIC(15,3);
  v_eff_unit_cost   NUMERIC(12,4);
  v_alloc_freight_u NUMERIC(12,4);
  v_new_qty         INTEGER;
  v_new_avg         NUMERIC(12,4);
  v_je_lines        JSONB := '[]'::jsonb;
  v_je_res          JSONB;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: ترحيل فواتير المشتريات يتطلب صلاحية المالك أو المدير';
  END IF;

  IF p_payment_method NOT IN ('credit', 'cash', 'bank') THEN
    RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: طريقة الدفع يجب أن تكون credit أو cash أو bank';
  END IF;

  IF v_freight < 0 OR v_discount < 0 OR COALESCE(p_paid_now, 0) < 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: لا يمكن إدخال مبالغ سالبة في فاتورة الشراء';
  END IF;

  IF p_lines IS NULL OR jsonb_typeof(p_lines) <> 'array' OR jsonb_array_length(p_lines) < 1 THEN
    RAISE EXCEPTION 'EMPTY_PURCHASE_LINES: يجب أن تحتوي فاتورة الشراء على صنف واحد على الأقل';
  END IF;

  -- Idempotency check
  IF p_idempotency_key IS NOT NULL THEN
    SELECT id, invoice_number, journal_entry_id, total_amount, balance_due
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

  -- Pre-validate lines and calculate subtotal
  SELECT COUNT(*), COALESCE(SUM(ROUND((elem->>'qty')::INTEGER * (elem->>'unit_cost')::NUMERIC, 3)), 0)
  INTO v_line_count, v_subtotal
  FROM jsonb_array_elements(p_lines) AS elem;

  IF v_subtotal <= 0 THEN
    RAISE EXCEPTION 'INVALID_SUBTOTAL: إجمالي أصناف الفاتورة يجب أن يكون أكبر من صفر';
  END IF;
  IF v_discount > v_subtotal THEN
    RAISE EXCEPTION 'INVALID_DISCOUNT: الخصم (%) أكبر من إجمالي الأصناف (%)', v_discount, v_subtotal;
  END IF;

  v_total_amount := ROUND(v_subtotal - v_discount + v_freight, 3);
  IF v_total_amount <= 0 THEN
    RAISE EXCEPTION 'INVALID_TOTAL: صافي فاتورة الشراء يجب أن يكون أكبر من صفر';
  END IF;

  -- Determine paid_amount & balance_due
  IF p_payment_method IN ('cash', 'bank') THEN
    v_paid_amount := v_total_amount;
    v_balance_due := 0;
  ELSE
    v_paid_amount := ROUND(COALESCE(p_paid_now, 0), 3);
    IF v_paid_amount > v_total_amount THEN
      RAISE EXCEPTION 'OVERPAYMENT_NOT_ALLOWED: الدفعة المقدمة (%) تتجاوز إجمالي الفاتورة (%)', v_paid_amount, v_total_amount;
    END IF;
    v_balance_due := ROUND(v_total_amount - v_paid_amount, 3);
  END IF;

  -- Ensure COA seeded & generate invoice number
  PERFORM public.seed_default_coa(p_restaurant_id);
  v_inv_number := public.next_accounting_number(
    p_restaurant_id, 'PUR', EXTRACT(YEAR FROM p_invoice_date)::INTEGER
  );

  -- Build balanced double-entry journal lines (IAS 2: DR Inventory = total capitalized cost)
  v_je_lines := jsonb_build_array(jsonb_build_object(
    'system_key', 'INVENTORY',
    'debit', v_total_amount,
    'credit', 0,
    'memo', 'إدخال مشتريات للمخزون (IAS 2) — ' || v_inv_number
  ));

  IF p_payment_method = 'cash' THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'CASH', 'debit', 0, 'credit', v_total_amount,
      'party_type', 'supplier', 'party_id', p_supplier_id,
      'memo', 'سداد نقدي لفاتورة شراء — ' || v_sup.name
    ));
  ELSIF p_payment_method = 'bank' THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'BANK', 'debit', 0, 'credit', v_total_amount,
      'party_type', 'supplier', 'party_id', p_supplier_id,
      'memo', 'تحويل مصرفي لفاتورة شراء — ' || v_sup.name
    ));
  ELSE
    IF v_paid_amount > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
        'system_key', 'CASH', 'debit', 0, 'credit', v_paid_amount,
        'party_type', 'supplier', 'party_id', p_supplier_id,
        'memo', 'دفعة نقدية مقدمة للمورد — ' || v_sup.name
      ));
    END IF;
    IF v_balance_due > 0 THEN
      v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
        'system_key', 'AP_SUPPLIERS', 'debit', 0, 'credit', v_balance_due,
        'party_type', 'supplier', 'party_id', p_supplier_id,
        'memo', 'استحقاق ذمة مورد — ' || v_sup.name
      ));
    END IF;
  END IF;

  -- Post journal entry first (validates open fiscal period & balance)
  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    p_invoice_date,
    'purchase',
    'فاتورة شراء رقم ' || v_inv_number || ' — المورد: ' || v_sup.name,
    v_je_lines,
    'purchase_invoices',
    v_inv_id,
    CASE WHEN p_idempotency_key IS NOT NULL THEN 'JE:' || p_idempotency_key ELSE NULL END
  );

  -- Insert invoice header
  INSERT INTO public.purchase_invoices (
    id, restaurant_id, invoice_number, invoice_type, supplier_id,
    supplier_invoice_no, invoice_date, due_date, status, payment_method,
    subtotal, freight_cost, discount_amount, total_amount, paid_amount, balance_due,
    journal_entry_id, idempotency_key, notes
  )
  VALUES (
    v_inv_id, p_restaurant_id, v_inv_number, 'purchase', p_supplier_id,
    COALESCE(btrim(p_supplier_invoice_no), ''), p_invoice_date,
    COALESCE(p_due_date, p_invoice_date + v_sup.payment_terms_days),
    'posted', p_payment_method,
    v_subtotal, v_freight, v_discount, v_total_amount, v_paid_amount, v_balance_due,
    (v_je_res->>'journal_entry_id')::UUID, p_idempotency_key, COALESCE(btrim(p_notes), '')
  );

  -- Net adjustment to allocate proportionally (freight - discount) per IAS 2.11
  v_net_adj := ROUND(v_freight - v_discount, 3);

  -- Process lines in deterministic variant_id order (prevents deadlocks)
  FOR v_rec IN
    SELECT
      (elem->>'variant_id')::UUID AS variant_id,
      (elem->>'qty')::INTEGER AS qty,
      ROUND((elem->>'unit_cost')::NUMERIC, 4) AS unit_cost
    FROM jsonb_array_elements(p_lines) AS elem
    ORDER BY (elem->>'variant_id')::UUID
  LOOP
    v_line_idx := v_line_idx + 1;

    IF v_rec.variant_id IS NULL OR v_rec.qty IS NULL OR v_rec.qty <= 0 OR v_rec.unit_cost IS NULL OR v_rec.unit_cost < 0 THEN
      RAISE EXCEPTION 'INVALID_PURCHASE_LINE: سطر فاتورة شراء غير صالح في السطر %', v_line_idx;
    END IF;

    SELECT id, stock_qty, moving_avg_cost, cost_price
    INTO v_var
    FROM public.product_variants
    WHERE id = v_rec.variant_id AND restaurant_id = p_restaurant_id
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'VARIANT_NOT_FOUND: الصنف/المتغير (%) غير موجود في هذا المتجر', v_rec.variant_id;
    END IF;

    v_line_base := ROUND(v_rec.qty * v_rec.unit_cost, 3);

    -- Allocate (freight - discount) proportionally; assign rounding remainder to final line
    IF v_line_idx = v_line_count THEN
      v_line_adj := ROUND(v_net_adj - v_alloc_running, 3);
    ELSE
      v_line_adj := ROUND(v_net_adj * (v_line_base / v_subtotal), 3);
      v_alloc_running := v_alloc_running + v_line_adj;
    END IF;

    v_line_cap_total  := ROUND(v_line_base + v_line_adj, 3);
    IF v_line_cap_total < 0 THEN
      RAISE EXCEPTION 'INVALID_ALLOCATION: التكلفة المرسملة للسطر % أصبحت سالبة', v_line_idx;
    END IF;

    v_eff_unit_cost   := ROUND(v_line_cap_total / v_rec.qty, 4);
    v_alloc_freight_u := ROUND(v_line_adj / v_rec.qty, 4);

    -- IAS 2 Moving Weighted Average Cost Formula
    v_new_qty := v_var.stock_qty + v_rec.qty;
    v_new_avg := ROUND(((v_var.stock_qty * v_var.moving_avg_cost) + v_line_cap_total) / v_new_qty, 4);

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
      v_rec.unit_cost, v_alloc_freight_u, v_eff_unit_cost, v_line_cap_total,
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
      'فاتورة شراء ' || v_inv_number || ' — ' || v_sup.name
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
      'total_amount', v_total_amount,
      'balance_due', v_balance_due,
      'journal_entry_id', v_je_res->>'journal_entry_id'
    ),
    'ترحيل فاتورة مشتريات (IAS 2)'
  );

  RETURN jsonb_build_object(
    'ok', true,
    'purchase_invoice_id', v_inv_id,
    'invoice_number', v_inv_number,
    'journal_entry_id', (v_je_res->>'journal_entry_id')::UUID,
    'entry_number', v_je_res->>'entry_number',
    'subtotal', v_subtotal,
    'freight_cost', v_freight,
    'discount_amount', v_discount,
    'total_amount', v_total_amount,
    'paid_amount', v_paid_amount,
    'balance_due', v_balance_due
  );
END;
$$;


-- --- Upgraded to LYD 3dp: public.post_purchase_return ---
CREATE OR REPLACE FUNCTION public.post_purchase_return(
  p_restaurant_id       UUID,
  p_supplier_id         UUID,
  p_return_date         DATE,
  p_refund_method       TEXT,
  p_lines               JSONB,
  p_original_invoice_id UUID DEFAULT NULL,
  p_reason              TEXT DEFAULT '',
  p_idempotency_key     TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_existing         RECORD;
  v_sup              RECORD;
  v_orig_inv         RECORD;
  v_ret_id           UUID := gen_random_uuid();
  v_ret_number       TEXT;
  v_return_total     NUMERIC(15,3) := 0;
  v_inv_credit_total NUMERIC(15,3) := 0;
  v_variance         NUMERIC(15,3) := 0;
  v_line_idx         INTEGER := 0;
  v_rec              RECORD;
  v_var              RECORD;
  v_old_val          NUMERIC(15,3);
  v_line_ret_val     NUMERIC(15,3);
  v_new_qty          INTEGER;
  v_new_val          NUMERIC(15,3);
  v_new_avg          NUMERIC(12,4);
  v_line_inv_red     NUMERIC(15,3);
  v_je_lines         JSONB := '[]'::jsonb;
  v_je_res           JSONB;
  v_apply_credit     NUMERIC(15,3);
  v_debit_key        TEXT;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: ترحيل مردودات المشتريات يتطلب صلاحية المالك أو المدير';
  END IF;

  IF p_refund_method NOT IN ('credit', 'cash', 'bank') THEN
    RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: طريقة الاسترداد يجب أن تكون credit أو cash أو bank';
  END IF;

  IF p_lines IS NULL OR jsonb_typeof(p_lines) <> 'array' OR jsonb_array_length(p_lines) < 1 THEN
    RAISE EXCEPTION 'EMPTY_RETURN_LINES: يجب أن يحتوي مردود المشتريات على صنف واحد على الأقل';
  END IF;

  IF p_idempotency_key IS NOT NULL THEN
    SELECT id, invoice_number, journal_entry_id, total_amount
    INTO v_existing
    FROM public.purchase_invoices
    WHERE restaurant_id = p_restaurant_id
      AND idempotency_key = p_idempotency_key
    LIMIT 1;

    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'return_invoice_id', v_existing.id,
        'return_number', v_existing.invoice_number,
        'journal_entry_id', v_existing.journal_entry_id,
        'total_amount', v_existing.total_amount
      );
    END IF;
  END IF;

  SELECT id, name INTO v_sup
  FROM public.suppliers
  WHERE id = p_supplier_id AND restaurant_id = p_restaurant_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'SUPPLIER_NOT_FOUND: المورد غير موجود في هذا المتجر';
  END IF;

  IF p_original_invoice_id IS NOT NULL THEN
    SELECT * INTO v_orig_inv
    FROM public.purchase_invoices
    WHERE id = p_original_invoice_id
      AND restaurant_id = p_restaurant_id
      AND supplier_id = p_supplier_id
      AND invoice_type = 'purchase'
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'ORIGINAL_INVOICE_NOT_FOUND: الفاتورة الأصلية غير موجودة لهذا المورد';
    END IF;
  END IF;

  PERFORM public.seed_default_coa(p_restaurant_id);
  v_ret_number := public.next_accounting_number(
    p_restaurant_id, 'PRET', EXTRACT(YEAR FROM p_return_date)::INTEGER
  );

  -- Insert temporary header after computing totals? No: compute totals & update stock inside transaction,
  -- post journal entry, then insert purchase_invoices + purchase_invoice_lines cleanly.
  -- First, lock variants & compute line-by-line IAS 2 impact using a temp table per transaction.
  CREATE TEMP TABLE IF NOT EXISTS _tmp_pret_lines (
    line_no         SMALLINT,
    variant_id      UUID,
    qty             INTEGER,
    unit_cost       NUMERIC(12,4),
    line_total      NUMERIC(15,3),
    inv_reduction   NUMERIC(15,3),
    avg_cost_before NUMERIC(12,4),
    avg_cost_after  NUMERIC(12,4),
    balance_after   INTEGER
  ) ON COMMIT DROP;
  DELETE FROM _tmp_pret_lines;

  FOR v_rec IN
    SELECT
      (elem->>'variant_id')::UUID AS variant_id,
      (elem->>'qty')::INTEGER AS qty,
      ROUND((elem->>'unit_cost')::NUMERIC, 4) AS unit_cost
    FROM jsonb_array_elements(p_lines) AS elem
    ORDER BY (elem->>'variant_id')::UUID
  LOOP
    v_line_idx := v_line_idx + 1;

    IF v_rec.variant_id IS NULL OR v_rec.qty IS NULL OR v_rec.qty <= 0 OR v_rec.unit_cost IS NULL OR v_rec.unit_cost < 0 THEN
      RAISE EXCEPTION 'INVALID_RETURN_LINE: سطر مردود مشتريات غير صالح في السطر %', v_line_idx;
    END IF;

    SELECT id, stock_qty, moving_avg_cost
    INTO v_var
    FROM public.product_variants
    WHERE id = v_rec.variant_id AND restaurant_id = p_restaurant_id
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'VARIANT_NOT_FOUND: الصنف/المتغير (%) غير موجود في هذا المتجر', v_rec.variant_id;
    END IF;

    IF v_var.stock_qty < v_rec.qty THEN
      RAISE EXCEPTION 'INSUFFICIENT_STOCK: الرصيد المتوفر (%) أقل من الكمية المرتجعة للمورد (%)', v_var.stock_qty, v_rec.qty;
    END IF;

    v_old_val      := ROUND(v_var.stock_qty * v_var.moving_avg_cost, 3);
    v_line_ret_val := ROUND(v_rec.qty * v_rec.unit_cost, 3);
    v_new_qty      := v_var.stock_qty - v_rec.qty;

    IF v_new_qty = 0 THEN
      -- All remaining stock returned: inventory balance goes to exact 0
      v_line_inv_red := v_old_val;
      v_new_avg      := v_var.moving_avg_cost;
    ELSE
      -- Reduce inventory at moving average cost to preserve IAS 2 consistency,
      -- and book any supplier-price difference to INVENTORY_ADJUSTMENT (5110)
      v_line_inv_red := ROUND(v_rec.qty * v_var.moving_avg_cost, 3);
      v_new_val      := GREATEST(0, ROUND(v_old_val - v_line_inv_red, 3));
      v_new_avg      := ROUND(v_new_val / v_new_qty, 4);
    END IF;

    UPDATE public.product_variants
    SET stock_qty       = v_new_qty,
        moving_avg_cost = v_new_avg,
        cost_price      = ROUND(v_new_avg, 3),
        updated_at      = now()
    WHERE id = v_var.id;

    INSERT INTO _tmp_pret_lines VALUES (
      v_line_idx, v_var.id, v_rec.qty, v_rec.unit_cost, v_line_ret_val,
      v_line_inv_red, v_var.moving_avg_cost, v_new_avg, v_new_qty
    );

    v_return_total     := v_return_total + v_line_ret_val;
    v_inv_credit_total := v_inv_credit_total + v_line_inv_red;
  END LOOP;

  IF v_return_total <= 0 THEN
    RAISE EXCEPTION 'INVALID_TOTAL: إجمالي مردود المشتريات يجب أن يكون أكبر من صفر';
  END IF;

  v_debit_key := CASE p_refund_method
    WHEN 'cash' THEN 'CASH'
    WHEN 'bank' THEN 'BANK'
    ELSE 'AP_SUPPLIERS'
  END;

  v_je_lines := jsonb_build_array(
    jsonb_build_object(
      'system_key', v_debit_key,
      'debit', v_return_total,
      'credit', 0,
      'party_type', 'supplier',
      'party_id', p_supplier_id,
      'memo', 'مردود مشتريات — ' || v_sup.name || ' (' || v_ret_number || ')'
    ),
    jsonb_build_object(
      'system_key', 'INVENTORY',
      'debit', 0,
      'credit', v_inv_credit_total,
      'memo', 'تخفيض المخزون بمردود المشتريات (IAS 2) — ' || v_ret_number
    )
  );

  -- Book any variance between supplier credit and IAS 2 inventory reduction
  v_variance := ROUND(v_return_total - v_inv_credit_total, 3);
  IF v_variance > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'INVENTORY_ADJUSTMENT', 'debit', 0, 'credit', v_variance,
      'memo', 'فارق تكلفة مردود مشتريات (دائن)'
    ));
  ELSIF v_variance < 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'INVENTORY_ADJUSTMENT', 'debit', ABS(v_variance), 'credit', 0,
      'memo', 'فارق تكلفة مردود مشتريات (مدين)'
    ));
  END IF;

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    p_return_date,
    'purchase_return',
    'مردود مشتريات رقم ' || v_ret_number || ' — المورد: ' || v_sup.name,
    v_je_lines,
    'purchase_invoices',
    v_ret_id,
    CASE WHEN p_idempotency_key IS NOT NULL THEN 'JE:' || p_idempotency_key ELSE NULL END
  );

  INSERT INTO public.purchase_invoices (
    id, restaurant_id, invoice_number, invoice_type, supplier_id,
    invoice_date, status, payment_method,
    subtotal, freight_cost, discount_amount, total_amount, paid_amount, balance_due,
    original_invoice_id, journal_entry_id, idempotency_key, notes
  )
  VALUES (
    v_ret_id, p_restaurant_id, v_ret_number, 'purchase_return', p_supplier_id,
    p_return_date, 'posted', p_refund_method,
    v_return_total, 0, 0, v_return_total, v_return_total, 0,
    p_original_invoice_id, (v_je_res->>'journal_entry_id')::UUID, p_idempotency_key,
    COALESCE(btrim(p_reason), '')
  );

  INSERT INTO public.purchase_invoice_lines (
    restaurant_id, purchase_invoice_id, line_no, variant_id, qty,
    unit_cost, allocated_freight, effective_unit_cost, line_total,
    avg_cost_before, avg_cost_after
  )
  SELECT
    p_restaurant_id, v_ret_id, line_no, variant_id, qty,
    unit_cost, 0, unit_cost, line_total,
    avg_cost_before, avg_cost_after
  FROM _tmp_pret_lines
  ORDER BY line_no;

  INSERT INTO public.stock_movements (
    restaurant_id, variant_id, movement_type, qty_delta, balance_after,
    unit_cost, total_cost, avg_cost_after, ref_table, ref_id, note
  )
  SELECT
    p_restaurant_id, variant_id, 'PURCHASE_RETURN', -qty, balance_after,
    avg_cost_before, -inv_reduction, avg_cost_after,
    'purchase_invoices', v_ret_id,
    'مردود مشتريات ' || v_ret_number || ' — ' || v_sup.name
  FROM _tmp_pret_lines
  ORDER BY line_no;

  -- If credit return against an original credit invoice, reduce its balance_due
  IF p_original_invoice_id IS NOT NULL AND p_refund_method = 'credit' AND v_orig_inv.balance_due > 0 THEN
    v_apply_credit := LEAST(v_orig_inv.balance_due, v_return_total);
    UPDATE public.purchase_invoices
    SET paid_amount = paid_amount + v_apply_credit,
        balance_due = balance_due - v_apply_credit
    WHERE id = p_original_invoice_id;
  END IF;

  INSERT INTO public.audit_logs (
    restaurant_id, entity_table, entity_id, action, new_data, reason
  )
  VALUES (
    p_restaurant_id, 'purchase_invoices', v_ret_id, 'RETURN',
    jsonb_build_object(
      'return_number', v_ret_number,
      'supplier_id', p_supplier_id,
      'return_total', v_return_total,
      'inventory_reduction', v_inv_credit_total,
      'variance', v_variance
    ),
    COALESCE(NULLIF(btrim(p_reason), ''), 'ترحيل مردود مشتريات')
  );

  RETURN jsonb_build_object(
    'ok', true,
    'return_invoice_id', v_ret_id,
    'return_number', v_ret_number,
    'journal_entry_id', (v_je_res->>'journal_entry_id')::UUID,
    'entry_number', v_je_res->>'entry_number',
    'total_amount', v_return_total,
    'inventory_reduction', v_inv_credit_total,
    'variance', v_variance
  );
END;
$$;


-- --- Upgraded to LYD 3dp: public.record_supplier_payment ---
CREATE OR REPLACE FUNCTION public.record_supplier_payment(
  p_restaurant_id       UUID,
  p_supplier_id         UUID,
  p_payment_date        DATE,
  p_payment_method      TEXT,
  p_amount              NUMERIC,
  p_purchase_invoice_id UUID DEFAULT NULL,
  p_reference_no        TEXT DEFAULT '',
  p_notes               TEXT DEFAULT '',
  p_idempotency_key     TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_existing   RECORD;
  v_sup        RECORD;
  v_inv        RECORD;
  v_pay_id     UUID := gen_random_uuid();
  v_pay_number TEXT;
  v_amt        NUMERIC(15,3) := ROUND(COALESCE(p_amount, 0), 3);
  v_credit_key TEXT;
  v_je_res     JSONB;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تسجيل سندات سداد الموردين يتطلب صلاحية المالك أو المدير';
  END IF;

  IF p_payment_method NOT IN ('cash', 'bank') THEN
    RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: طريقة السداد يجب أن تكون cash أو bank';
  END IF;

  IF v_amt <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: مبلغ السداد يجب أن يكون أكبر من صفر';
  END IF;

  IF p_idempotency_key IS NOT NULL THEN
    SELECT id, payment_number, journal_entry_id, amount
    INTO v_existing
    FROM public.supplier_payments
    WHERE restaurant_id = p_restaurant_id
      AND idempotency_key = p_idempotency_key
    LIMIT 1;

    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'payment_id', v_existing.id,
        'payment_number', v_existing.payment_number,
        'journal_entry_id', v_existing.journal_entry_id,
        'amount', v_existing.amount
      );
    END IF;
  END IF;

  SELECT id, name INTO v_sup
  FROM public.suppliers
  WHERE id = p_supplier_id AND restaurant_id = p_restaurant_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'SUPPLIER_NOT_FOUND: المورد غير موجود في هذا المتجر';
  END IF;

  IF p_purchase_invoice_id IS NOT NULL THEN
    SELECT * INTO v_inv
    FROM public.purchase_invoices
    WHERE id = p_purchase_invoice_id
      AND restaurant_id = p_restaurant_id
      AND supplier_id = p_supplier_id
      AND invoice_type = 'purchase'
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'PURCHASE_INVOICE_NOT_FOUND: فاتورة الشراء غير موجودة لهذا المورد';
    END IF;

    IF v_amt > v_inv.balance_due THEN
      RAISE EXCEPTION 'OVERPAYMENT_NOT_ALLOWED: مبلغ السداد (%) يتجاوز المتبقي على الفاتورة (%)', v_amt, v_inv.balance_due;
    END IF;

    UPDATE public.purchase_invoices
    SET paid_amount = paid_amount + v_amt,
        balance_due = balance_due - v_amt
    WHERE id = p_purchase_invoice_id;
  END IF;

  PERFORM public.seed_default_coa(p_restaurant_id);
  v_pay_number := public.next_accounting_number(
    p_restaurant_id, 'SPAY', EXTRACT(YEAR FROM p_payment_date)::INTEGER
  );

  v_credit_key := CASE p_payment_method WHEN 'bank' THEN 'BANK' ELSE 'CASH' END;

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    p_payment_date,
    'payment',
    'سند سداد مورد رقم ' || v_pay_number || ' — ' || v_sup.name,
    jsonb_build_array(
      jsonb_build_object(
        'system_key', 'AP_SUPPLIERS', 'debit', v_amt, 'credit', 0,
        'party_type', 'supplier', 'party_id', p_supplier_id,
        'memo', 'سداد ذمة المورد — ' || v_sup.name
      ),
      jsonb_build_object(
        'system_key', v_credit_key, 'debit', 0, 'credit', v_amt,
        'party_type', 'supplier', 'party_id', p_supplier_id,
        'memo', 'صرف سداد مورد — ' || v_pay_number
      )
    ),
    'supplier_payments',
    v_pay_id,
    CASE WHEN p_idempotency_key IS NOT NULL THEN 'JE:' || p_idempotency_key ELSE NULL END
  );

  INSERT INTO public.supplier_payments (
    id, restaurant_id, payment_number, supplier_id, purchase_invoice_id,
    payment_date, payment_method, amount, journal_entry_id,
    idempotency_key, reference_no, notes
  )
  VALUES (
    v_pay_id, p_restaurant_id, v_pay_number, p_supplier_id, p_purchase_invoice_id,
    p_payment_date, p_payment_method, v_amt, (v_je_res->>'journal_entry_id')::UUID,
    p_idempotency_key, COALESCE(btrim(p_reference_no), ''), COALESCE(btrim(p_notes), '')
  );

  INSERT INTO public.audit_logs (
    restaurant_id, entity_table, entity_id, action, new_data, reason
  )
  VALUES (
    p_restaurant_id, 'supplier_payments', v_pay_id, 'INSERT',
    jsonb_build_object(
      'payment_number', v_pay_number,
      'supplier_id', p_supplier_id,
      'purchase_invoice_id', p_purchase_invoice_id,
      'amount', v_amt,
      'payment_method', p_payment_method
    ),
    'سداد ذمم مورد'
  );

  RETURN jsonb_build_object(
    'ok', true,
    'payment_id', v_pay_id,
    'payment_number', v_pay_number,
    'journal_entry_id', (v_je_res->>'journal_entry_id')::UUID,
    'entry_number', v_je_res->>'entry_number',
    'amount', v_amt,
    'invoice_balance_after', CASE WHEN p_purchase_invoice_id IS NOT NULL THEN v_inv.balance_due - v_amt ELSE NULL END
  );
END;
$$;


-- --- Upgraded to LYD 3dp: public.post_order_sale_accounting ---
CREATE OR REPLACE FUNCTION public.post_order_sale_accounting(
  p_order_id           UUID,
  p_posting_date       DATE DEFAULT NULL,
  p_collection_channel TEXT DEFAULT NULL -- 'cash' | 'bank' | 'cod' | 'ar'
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ord         RECORD;
  v_oi          RECORD;
  v_post_date   DATE;
  v_inv_number  TEXT;
  v_channel     TEXT;
  v_debit_key   TEXT;
  v_net_due     NUMERIC(15,3);
  v_item_cost   NUMERIC(12,4);
  v_item_cogs   NUMERIC(15,3);
  v_total_cogs  NUMERIC(15,3) := 0;
  v_je_lines    JSONB := '[]'::jsonb;
  v_je_res      JSONB;
  v_party_type  TEXT := NULL;
  v_party_id    UUID := NULL;
BEGIN
  SELECT * INTO v_ord
  FROM public.orders
  WHERE id = p_order_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ORDER_NOT_FOUND: الطلب غير موجود';
  END IF;

  IF NOT public.has_restaurant_role(v_ord.restaurant_id, ARRAY['owner', 'manager', 'cashier']) THEN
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

  v_post_date := COALESCE(p_posting_date, v_ord.service_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);

  -- Resolve collection channel
  v_channel := LOWER(COALESCE(NULLIF(btrim(p_collection_channel), ''), v_ord.payment_method, 'cod'));
  IF v_channel IN ('cash', 'pos_cash') THEN
    v_debit_key := 'CASH';
  ELSIF v_channel IN ('bank', 'card', 'transfer', 'lypay', 'sadad', 'moamalat') THEN
    v_debit_key := 'BANK';
  ELSIF v_channel IN ('ar', 'credit') THEN
    v_debit_key := 'AR_CUSTOMERS';
  ELSE
    v_debit_key := 'COD_RECEIVABLE';
    IF v_ord.courier_id IS NOT NULL THEN
      v_party_type := 'courier';
      v_party_id   := v_ord.courier_id;
    END IF;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.chart_of_accounts WHERE restaurant_id = v_ord.restaurant_id LIMIT 1) THEN
    RAISE EXCEPTION 'COA_NOT_INITIALIZED: يرجى تهيئة دليل الحسابات أولاً بصلاحية المالك أو المدير';
  END IF;
  v_inv_number := public.next_accounting_number(
    v_ord.restaurant_id, 'INV', EXTRACT(YEAR FROM v_post_date)::INTEGER
  );

  -- Calculate net receivable/collected = subtotal + delivery - discount - deposit
  v_net_due := ROUND(
    COALESCE(v_ord.subtotal_amount, 0)
    + COALESCE(v_ord.delivery_fee, 0)
    - COALESCE(v_ord.discount_amount, 0)
    - COALESCE(v_ord.deposit_paid, 0),
    3
  );

  IF v_net_due < 0 THEN
    RAISE EXCEPTION 'INVALID_ORDER_AMOUNTS: صافي المستحق على الطلب سالب (%)', v_net_due;
  END IF;

  -- Revenue & Collection lines
  IF v_net_due > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', v_debit_key,
      'debit', v_net_due,
      'credit', 0,
      'party_type', v_party_type,
      'party_id', v_party_id,
      'memo', 'تحصيل/استحقاق فاتورة مبيعات ' || v_inv_number
    ));
  END IF;

  IF COALESCE(v_ord.deposit_paid, 0) > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'CUSTOMER_DEPOSITS',
      'debit', ROUND(v_ord.deposit_paid, 3),
      'credit', 0,
      'memo', 'تسوية عربون زبون لفاتورة ' || v_inv_number
    ));
  END IF;

  IF COALESCE(v_ord.discount_amount, 0) > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'SALES_DISCOUNTS',
      'debit', ROUND(v_ord.discount_amount, 3),
      'credit', 0,
      'memo', 'خصم مبيعات / كوبون لفاتورة ' || v_inv_number
    ));
  END IF;

  IF COALESCE(v_ord.subtotal_amount, 0) > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'SALES_REVENUE',
      'debit', 0,
      'credit', ROUND(v_ord.subtotal_amount, 3),
      'memo', 'إيراد مبيعات فاتورة ' || v_inv_number
    ));
  END IF;

  IF COALESCE(v_ord.delivery_fee, 0) > 0 THEN
    v_je_lines := v_je_lines || jsonb_build_array(jsonb_build_object(
      'system_key', 'DELIVERY_REVENUE',
      'debit', 0,
      'credit', ROUND(v_ord.delivery_fee, 3),
      'memo', 'إيراد توصيل فاتورة ' || v_inv_number
    ));
  END IF;

  -- IAS 2 Perpetual COGS Calculation from order_items + moving_avg_cost snapshot
  FOR v_oi IN
    SELECT oi.id, oi.variant_id, oi.quantity, oi.unit_cost_snapshot,
           COALESCE(pv.moving_avg_cost, pv.cost_price, 0) AS current_avg_cost
    FROM public.order_items oi
    LEFT JOIN public.product_variants pv ON pv.id = oi.variant_id
    WHERE oi.order_id = p_order_id
    ORDER BY oi.id
  LOOP
    IF v_oi.variant_id IS NOT NULL THEN
      -- Prefer moving_avg_cost snapshot if unit_cost_snapshot was 0 or rounded from old cost_price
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

      v_item_cogs := ROUND(v_oi.quantity * v_item_cost, 3);
      v_total_cogs := v_total_cogs + v_item_cogs;

      -- Stamp IAS 2 cost onto SALE stock_movements linked to this order & variant
      UPDATE public.stock_movements
      SET unit_cost      = v_item_cost,
          total_cost     = -v_item_cogs,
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

  -- Post balanced double-entry journal entry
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

  -- Lock invoice_number & sales_journal_entry_id onto order
  UPDATE public.orders
  SET invoice_number         = v_inv_number,
      sales_journal_entry_id = (v_je_res->>'journal_entry_id')::UUID,
      payment_status         = CASE
                                 WHEN v_debit_key IN ('CASH', 'BANK') THEN 'paid'
                                 ELSE payment_status
                               END
  WHERE id = v_ord.id;

  RETURN jsonb_build_object(
    'ok', true,
    'order_id', v_ord.id,
    'invoice_number', v_inv_number,
    'journal_entry_id', (v_je_res->>'journal_entry_id')::UUID,
    'entry_number', v_je_res->>'entry_number',
    'revenue_subtotal', v_ord.subtotal_amount,
    'delivery_fee', v_ord.delivery_fee,
    'discount_amount', v_ord.discount_amount,
    'net_due', v_net_due,
    'cogs_total', v_total_cogs,
    'debit_account', v_debit_key
  );
END;
$$;


-- --- Upgraded to LYD 3dp: public.post_operating_expense ---
CREATE OR REPLACE FUNCTION public.post_operating_expense(
  p_restaurant_id      UUID,
  p_category           TEXT,
  p_amount             NUMERIC,
  p_payment_method     TEXT DEFAULT 'cash',
  p_expense_date       DATE DEFAULT NULL,
  p_account_system_key TEXT DEFAULT 'OPEX_GENERAL',
  p_note               TEXT DEFAULT '',
  p_idempotency_key    TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_existing   RECORD;
  v_exp_id     UUID := gen_random_uuid();
  v_exp_number TEXT;
  v_exp_date   DATE := COALESCE(p_expense_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_amt        NUMERIC(15,3) := ROUND(COALESCE(p_amount, 0), 3);
  v_credit_key TEXT;
  v_je_res     JSONB;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: ترحيل المصاريف التشغيلية يتطلب صلاحية المالك أو المدير';
  END IF;

  IF p_payment_method NOT IN ('cash', 'bank') THEN
    RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: طريقة الصرف يجب أن تكون cash أو bank';
  END IF;

  IF v_amt <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: مبلغ المصروف يجب أن يكون أكبر من صفر';
  END IF;

  IF p_account_system_key NOT IN ('OPEX_PACKAGING', 'OPEX_MARKETING', 'OPEX_GENERAL') THEN
    RAISE EXCEPTION 'INVALID_EXPENSE_ACCOUNT: حساب المصروف يجب أن يكون OPEX_PACKAGING أو OPEX_MARKETING أو OPEX_GENERAL';
  END IF;

  IF p_idempotency_key IS NOT NULL THEN
    SELECT id, expense_number, journal_entry_id, amount
    INTO v_existing
    FROM public.operating_expenses
    WHERE restaurant_id = p_restaurant_id
      AND idempotency_key = p_idempotency_key
    LIMIT 1;

    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'expense_id', v_existing.id,
        'expense_number', v_existing.expense_number,
        'journal_entry_id', v_existing.journal_entry_id,
        'amount', v_existing.amount
      );
    END IF;
  END IF;

  PERFORM public.seed_default_coa(p_restaurant_id);
  v_exp_number := public.next_accounting_number(
    p_restaurant_id, 'EXP', EXTRACT(YEAR FROM v_exp_date)::INTEGER
  );
  v_credit_key := CASE p_payment_method WHEN 'bank' THEN 'BANK' ELSE 'CASH' END;

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    v_exp_date,
    'expense',
    'مصروف تشغيلي ' || v_exp_number || ' — ' || COALESCE(NULLIF(btrim(p_category), ''), 'مصروف عام'),
    jsonb_build_array(
      jsonb_build_object(
        'system_key', p_account_system_key, 'debit', v_amt, 'credit', 0,
        'memo', COALESCE(NULLIF(btrim(p_note), ''), btrim(p_category))
      ),
      jsonb_build_object(
        'system_key', v_credit_key, 'debit', 0, 'credit', v_amt,
        'memo', 'صرف مصروف ' || v_exp_number
      )
    ),
    'operating_expenses',
    v_exp_id,
    CASE WHEN p_idempotency_key IS NOT NULL THEN 'JE:' || p_idempotency_key ELSE NULL END
  );

  INSERT INTO public.operating_expenses (
    id, restaurant_id, category, amount, note, expense_date,
    expense_number, payment_method, account_system_key, journal_entry_id, idempotency_key
  )
  VALUES (
    v_exp_id, p_restaurant_id, COALESCE(NULLIF(btrim(p_category), ''), 'عام'),
    v_amt, COALESCE(btrim(p_note), ''), v_exp_date,
    v_exp_number, p_payment_method, p_account_system_key,
    (v_je_res->>'journal_entry_id')::UUID, p_idempotency_key
  );

  INSERT INTO public.audit_logs (
    restaurant_id, entity_table, entity_id, action, new_data, reason
  )
  VALUES (
    p_restaurant_id, 'operating_expenses', v_exp_id, 'INSERT',
    jsonb_build_object('expense_number', v_exp_number, 'category', p_category, 'amount', v_amt, 'account', p_account_system_key),
    'ترحيل مصروف تشغيلي'
  );

  RETURN jsonb_build_object(
    'ok', true,
    'expense_id', v_exp_id,
    'expense_number', v_exp_number,
    'journal_entry_id', (v_je_res->>'journal_entry_id')::UUID,
    'entry_number', v_je_res->>'entry_number',
    'amount', v_amt
  );
END;
$$;


-- --- Upgraded to LYD 3dp: public.post_inventory_adjustment ---
CREATE OR REPLACE FUNCTION public.post_inventory_adjustment(
  p_restaurant_id   UUID,
  p_variant_id      UUID,
  p_counted_qty     INTEGER,
  p_adjustment_date DATE DEFAULT NULL,
  p_reason          TEXT DEFAULT '',
  p_idempotency_key TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_existing   RECORD;
  v_var        RECORD;
  v_adj_id     UUID := gen_random_uuid();
  v_adj_number TEXT;
  v_adj_date   DATE := COALESCE(p_adjustment_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_delta      INTEGER;
  v_abs_cost   NUMERIC(15,3);
  v_je_lines   JSONB;
  v_je_res     JSONB;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: ترحيل تسويات الجرد يتطلب صلاحية المالك أو المدير';
  END IF;

  IF p_counted_qty IS NULL OR p_counted_qty < 0 THEN
    RAISE EXCEPTION 'INVALID_QTY: الكمية المجرودة يجب أن تكون صفراً أو أكبر';
  END IF;

  IF p_idempotency_key IS NOT NULL THEN
    SELECT id, adjustment_number, journal_entry_id, qty_delta, total_cost
    INTO v_existing
    FROM public.inventory_adjustments
    WHERE restaurant_id = p_restaurant_id
      AND idempotency_key = p_idempotency_key
    LIMIT 1;

    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent_replay', true,
        'adjustment_id', v_existing.id,
        'adjustment_number', v_existing.adjustment_number,
        'journal_entry_id', v_existing.journal_entry_id,
        'qty_delta', v_existing.qty_delta,
        'total_cost', v_existing.total_cost
      );
    END IF;
  END IF;

  SELECT * INTO v_var
  FROM public.product_variants
  WHERE id = p_variant_id AND restaurant_id = p_restaurant_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'VARIANT_NOT_FOUND: الصنف/المتغير غير موجود في هذا المتجر';
  END IF;

  v_delta := p_counted_qty - v_var.stock_qty;
  IF v_delta = 0 THEN
    RAISE EXCEPTION 'NO_VARIANCE: لا يوجد فرق بين الرصيد الدفتري والجرد الفعلي';
  END IF;

  v_abs_cost := ROUND(ABS(v_delta) * v_var.moving_avg_cost, 3);

  PERFORM public.seed_default_coa(p_restaurant_id);
  v_adj_number := public.next_accounting_number(
    p_restaurant_id, 'ADJ', EXTRACT(YEAR FROM v_adj_date)::INTEGER
  );

  IF v_abs_cost > 0 THEN
    IF v_delta < 0 THEN
      -- Shortage / Shrinkage
      v_je_lines := jsonb_build_array(
        jsonb_build_object('system_key', 'INVENTORY_ADJUSTMENT', 'debit', v_abs_cost, 'credit', 0, 'memo', 'عجز/تالف جرد فعلي — ' || v_var.sku),
        jsonb_build_object('system_key', 'INVENTORY', 'debit', 0, 'credit', v_abs_cost, 'memo', 'تخفيض المخزون بتسوية الجرد — ' || v_adj_number)
      );
    ELSE
      -- Surplus
      v_je_lines := jsonb_build_array(
        jsonb_build_object('system_key', 'INVENTORY', 'debit', v_abs_cost, 'credit', 0, 'memo', 'زيادة جرد فعلي — ' || v_var.sku),
        jsonb_build_object('system_key', 'INVENTORY_ADJUSTMENT', 'debit', 0, 'credit', v_abs_cost, 'memo', 'فائض جرد فعلي — ' || v_adj_number)
      );
    END IF;

    v_je_res := public.post_journal_entry(
      p_restaurant_id,
      v_adj_date,
      'inventory_adjustment',
      'تسوية جرد فعلي ' || v_adj_number || ' — ' || v_var.sku,
      v_je_lines,
      'inventory_adjustments',
      v_adj_id,
      CASE WHEN p_idempotency_key IS NOT NULL THEN 'JE:' || p_idempotency_key ELSE NULL END
    );
  END IF;

  UPDATE public.product_variants
  SET stock_qty  = p_counted_qty,
      updated_at = now()
  WHERE id = v_var.id;

  INSERT INTO public.stock_movements (
    restaurant_id, variant_id, movement_type, qty_delta, balance_after,
    unit_cost, total_cost, avg_cost_after, ref_table, ref_id, note
  )
  VALUES (
    p_restaurant_id, v_var.id, 'ADJUSTMENT', v_delta, p_counted_qty,
    v_var.moving_avg_cost,
    CASE WHEN v_delta < 0 THEN -v_abs_cost ELSE v_abs_cost END,
    v_var.moving_avg_cost,
    'inventory_adjustments', v_adj_id,
    'تسوية جرد ' || v_adj_number || COALESCE(' — ' || NULLIF(btrim(p_reason), ''), '')
  );

  INSERT INTO public.inventory_adjustments (
    id, restaurant_id, adjustment_number, adjustment_date, variant_id,
    system_qty, counted_qty, qty_delta, unit_cost, total_cost,
    reason, journal_entry_id, idempotency_key
  )
  VALUES (
    v_adj_id, p_restaurant_id, v_adj_number, v_adj_date, v_var.id,
    v_var.stock_qty, p_counted_qty, v_delta, v_var.moving_avg_cost, v_abs_cost,
    COALESCE(btrim(p_reason), ''),
    CASE WHEN v_je_res IS NOT NULL THEN (v_je_res->>'journal_entry_id')::UUID ELSE NULL END,
    p_idempotency_key
  );

  INSERT INTO public.audit_logs (
    restaurant_id, entity_table, entity_id, action, new_data, reason
  )
  VALUES (
    p_restaurant_id, 'inventory_adjustments', v_adj_id, 'INSERT',
    jsonb_build_object(
      'adjustment_number', v_adj_number,
      'variant_id', v_var.id,
      'system_qty', v_var.stock_qty,
      'counted_qty', p_counted_qty,
      'qty_delta', v_delta,
      'total_cost', v_abs_cost
    ),
    COALESCE(NULLIF(btrim(p_reason), ''), 'تسوية جرد فعلي')
  );

  RETURN jsonb_build_object(
    'ok', true,
    'adjustment_id', v_adj_id,
    'adjustment_number', v_adj_number,
    'journal_entry_id', CASE WHEN v_je_res IS NOT NULL THEN (v_je_res->>'journal_entry_id')::UUID ELSE NULL END,
    'entry_number', CASE WHEN v_je_res IS NOT NULL THEN v_je_res->>'entry_number' ELSE NULL END,
    'qty_delta', v_delta,
    'total_cost', v_abs_cost
  );
END;
$$;


-- --- Upgraded to LYD 3dp: public.get_trial_balance ---
CREATE OR REPLACE FUNCTION public.get_trial_balance(
  p_restaurant_id UUID,
  p_from_date     DATE DEFAULT NULL,
  p_to_date       DATE DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_rows               JSONB;
  v_total_period_dr    NUMERIC(15,3) := 0;
  v_total_period_cr    NUMERIC(15,3) := 0;
  v_total_closing_dr   NUMERIC(15,3) := 0;
  v_total_closing_cr   NUMERIC(15,3) := 0;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: عرض ميزان المراجعة يتطلب صلاحية المالك أو المدير';
  END IF;

  WITH account_totals AS (
    SELECT
      coa.id AS account_id,
      coa.code,
      coa.name_ar,
      coa.account_type,
      coa.normal_balance,
      coa.system_key,
      COALESCE(SUM(CASE
        WHEN p_from_date IS NOT NULL AND je.posting_date < p_from_date
        THEN jl.debit - jl.credit ELSE 0
      END), 0)::NUMERIC(15,3) AS opening_net,
      COALESCE(SUM(CASE
        WHEN (p_from_date IS NULL OR je.posting_date >= p_from_date)
         AND (p_to_date   IS NULL OR je.posting_date <= p_to_date)
        THEN jl.debit ELSE 0
      END), 0)::NUMERIC(15,3) AS period_debit,
      COALESCE(SUM(CASE
        WHEN (p_from_date IS NULL OR je.posting_date >= p_from_date)
         AND (p_to_date   IS NULL OR je.posting_date <= p_to_date)
        THEN jl.credit ELSE 0
      END), 0)::NUMERIC(15,3) AS period_credit,
      COALESCE(SUM(CASE
        WHEN p_to_date IS NULL OR je.posting_date <= p_to_date
        THEN jl.debit - jl.credit ELSE 0
      END), 0)::NUMERIC(15,3) AS closing_net
    FROM public.chart_of_accounts coa
    LEFT JOIN public.journal_lines jl
      ON jl.account_id = coa.id AND jl.restaurant_id = p_restaurant_id
    LEFT JOIN public.journal_entries je
      ON je.id = jl.journal_entry_id AND je.status IN ('posted', 'reversed')
    WHERE coa.restaurant_id = p_restaurant_id
      AND coa.is_group = false
    GROUP BY coa.id, coa.code, coa.name_ar, coa.account_type, coa.normal_balance, coa.system_key
  ),
  shaped AS (
    SELECT
      account_id, code, name_ar, account_type, normal_balance, system_key,
      opening_net,
      period_debit,
      period_credit,
      CASE WHEN closing_net > 0 THEN closing_net ELSE 0::NUMERIC(15,3) END AS closing_debit,
      CASE WHEN closing_net < 0 THEN ABS(closing_net) ELSE 0::NUMERIC(15,3) END AS closing_credit
    FROM account_totals
    WHERE opening_net <> 0 OR period_debit <> 0 OR period_credit <> 0 OR closing_net <> 0
    ORDER BY code
  )
  SELECT
    COALESCE(jsonb_agg(to_jsonb(shaped) ORDER BY code), '[]'::jsonb),
    COALESCE(SUM(period_debit), 0),
    COALESCE(SUM(period_credit), 0),
    COALESCE(SUM(closing_debit), 0),
    COALESCE(SUM(closing_credit), 0)
  INTO v_rows, v_total_period_dr, v_total_period_cr, v_total_closing_dr, v_total_closing_cr
  FROM shaped;

  RETURN jsonb_build_object(
    'ok', true,
    'from_date', p_from_date,
    'to_date', p_to_date,
    'rows', v_rows,
    'total_period_debit', v_total_period_dr,
    'total_period_credit', v_total_period_cr,
    'total_closing_debit', v_total_closing_dr,
    'total_closing_credit', v_total_closing_cr,
    'is_balanced', (v_total_closing_dr = v_total_closing_cr)
  );
END;
$$;


-- --- Upgraded to LYD 3dp: public.get_general_ledger ---
CREATE OR REPLACE FUNCTION public.get_general_ledger(
  p_restaurant_id UUID,
  p_account_code  TEXT,
  p_from_date     DATE DEFAULT NULL,
  p_to_date       DATE DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_acc             RECORD;
  v_sign            INTEGER;
  v_opening_balance NUMERIC(15,3) := 0;
  v_closing_balance NUMERIC(15,3) := 0;
  v_entries         JSONB;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: عرض دفتر الأستاذ العام يتطلب صلاحية المالك أو المدير';
  END IF;

  SELECT id, code, name_ar, account_type, normal_balance, system_key
  INTO v_acc
  FROM public.chart_of_accounts
  WHERE restaurant_id = p_restaurant_id
    AND is_group = false
    AND (code = btrim(p_account_code) OR system_key = upper(btrim(p_account_code)))
  LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ACCOUNT_NOT_FOUND: الحساب (%) غير موجود في دليل الحسابات', p_account_code;
  END IF;

  v_sign := CASE WHEN v_acc.normal_balance = 'credit' THEN -1 ELSE 1 END;

  IF p_from_date IS NOT NULL THEN
    SELECT COALESCE(SUM((jl.debit - jl.credit) * v_sign), 0)::NUMERIC(15,3)
    INTO v_opening_balance
    FROM public.journal_lines jl
    JOIN public.journal_entries je ON je.id = jl.journal_entry_id
    WHERE jl.restaurant_id = p_restaurant_id
      AND jl.account_id = v_acc.id
      AND je.status IN ('posted', 'reversed')
      AND je.posting_date < p_from_date;
  END IF;

  WITH ledger_rows AS (
    SELECT
      je.entry_number,
      je.posting_date,
      je.entry_type,
      je.status,
      je.description,
      jl.memo,
      jl.debit,
      jl.credit,
      (v_opening_balance + SUM((jl.debit - jl.credit) * v_sign) OVER (
        ORDER BY je.posting_date ASC, je.created_at ASC, jl.line_no ASC
      ))::NUMERIC(15,3) AS running_balance
    FROM public.journal_lines jl
    JOIN public.journal_entries je ON je.id = jl.journal_entry_id
    WHERE jl.restaurant_id = p_restaurant_id
      AND jl.account_id = v_acc.id
      AND je.status IN ('posted', 'reversed')
      AND (p_from_date IS NULL OR je.posting_date >= p_from_date)
      AND (p_to_date   IS NULL OR je.posting_date <= p_to_date)
    ORDER BY je.posting_date ASC, je.created_at ASC, jl.line_no ASC
  )
  SELECT COALESCE(jsonb_agg(to_jsonb(ledger_rows)), '[]'::jsonb)
  INTO v_entries
  FROM ledger_rows;

  SELECT COALESCE(
    (v_entries->(jsonb_array_length(v_entries) - 1)->>'running_balance')::NUMERIC(15,3),
    v_opening_balance
  ) INTO v_closing_balance;

  RETURN jsonb_build_object(
    'ok', true,
    'account', jsonb_build_object(
      'id', v_acc.id,
      'code', v_acc.code,
      'name_ar', v_acc.name_ar,
      'account_type', v_acc.account_type,
      'normal_balance', v_acc.normal_balance,
      'system_key', v_acc.system_key
    ),
    'from_date', p_from_date,
    'to_date', p_to_date,
    'opening_balance', v_opening_balance,
    'closing_balance', v_closing_balance,
    'entries', v_entries
  );
END;
$$;


-- --- Upgraded to LYD 3dp: public.get_income_statement ---
CREATE OR REPLACE FUNCTION public.get_income_statement(
  p_restaurant_id UUID,
  p_from_date     DATE DEFAULT NULL,
  p_to_date       DATE DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_gross_sales    NUMERIC(15,3) := 0;
  v_delivery_rev   NUMERIC(15,3) := 0;
  v_sales_returns  NUMERIC(15,3) := 0;
  v_sales_disc     NUMERIC(15,3) := 0;
  v_net_revenue    NUMERIC(15,3) := 0;
  v_cogs           NUMERIC(15,3) := 0;
  v_gross_profit   NUMERIC(15,3) := 0;
  v_inv_adj        NUMERIC(15,3) := 0;
  v_opex_pack      NUMERIC(15,3) := 0;
  v_opex_mkt       NUMERIC(15,3) := 0;
  v_opex_gen       NUMERIC(15,3) := 0;
  v_other_exp      NUMERIC(15,3) := 0;
  v_total_opex     NUMERIC(15,3) := 0;
  v_net_profit     NUMERIC(15,3) := 0;
  v_margin_pct     NUMERIC(8,2)  := 0;
  v_monthly        JSONB         := '[]'::jsonb;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: عرض قائمة الدخل يتطلب صلاحية المالك أو المدير';
  END IF;

  SELECT
    COALESCE(SUM(CASE WHEN coa.system_key = 'SALES_REVENUE'        THEN jl.credit - jl.debit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'DELIVERY_REVENUE'     THEN jl.credit - jl.debit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'SALES_RETURNS'        THEN jl.debit - jl.credit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'SALES_DISCOUNTS'      THEN jl.debit - jl.credit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'COGS'                 THEN jl.debit - jl.credit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'INVENTORY_ADJUSTMENT' THEN jl.debit - jl.credit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'OPEX_PACKAGING'       THEN jl.debit - jl.credit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'OPEX_MARKETING'       THEN jl.debit - jl.credit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.system_key = 'OPEX_GENERAL'         THEN jl.debit - jl.credit ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN coa.account_type = 'expense'
                       AND COALESCE(coa.system_key, '') NOT IN ('COGS','INVENTORY_ADJUSTMENT','OPEX_PACKAGING','OPEX_MARKETING','OPEX_GENERAL')
                      THEN jl.debit - jl.credit ELSE 0 END), 0)
  INTO
    v_gross_sales, v_delivery_rev, v_sales_returns, v_sales_disc,
    v_cogs, v_inv_adj, v_opex_pack, v_opex_mkt, v_opex_gen, v_other_exp
  FROM public.journal_lines jl
  JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts coa ON coa.id = jl.account_id
  WHERE jl.restaurant_id = p_restaurant_id
    AND je.status IN ('posted', 'reversed')
    AND coa.account_type IN ('revenue', 'expense')
    AND (p_from_date IS NULL OR je.posting_date >= p_from_date)
    AND (p_to_date   IS NULL OR je.posting_date <= p_to_date);

  v_net_revenue  := ROUND(v_gross_sales + v_delivery_rev - v_sales_returns - v_sales_disc, 3);
  v_gross_profit := ROUND(v_net_revenue - v_cogs, 3);
  v_total_opex   := ROUND(v_opex_pack + v_opex_mkt + v_opex_gen + v_other_exp, 3);
  v_net_profit   := ROUND(v_gross_profit - v_inv_adj - v_total_opex, 3);
  v_margin_pct   := CASE WHEN v_net_revenue > 0 THEN ROUND((v_gross_profit / v_net_revenue) * 100, 2) ELSE 0 END;

  -- Monthly P&L breakdown
  WITH m AS (
    SELECT
      to_char(je.posting_date, 'YYYY-MM') AS month,
      COALESCE(SUM(CASE WHEN coa.account_type = 'revenue' THEN jl.credit - jl.debit ELSE 0 END), 0)::NUMERIC(15,3) AS net_revenue,
      COALESCE(SUM(CASE WHEN coa.system_key = 'COGS' THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(15,3) AS cogs,
      COALESCE(SUM(CASE WHEN coa.account_type = 'expense' AND COALESCE(coa.system_key, '') <> 'COGS' THEN jl.debit - jl.credit ELSE 0 END), 0)::NUMERIC(15,3) AS opex_and_adj
    FROM public.journal_lines jl
    JOIN public.journal_entries je ON je.id = jl.journal_entry_id
    JOIN public.chart_of_accounts coa ON coa.id = jl.account_id
    WHERE jl.restaurant_id = p_restaurant_id
      AND je.status IN ('posted', 'reversed')
      AND coa.account_type IN ('revenue', 'expense')
      AND (p_from_date IS NULL OR je.posting_date >= p_from_date)
      AND (p_to_date   IS NULL OR je.posting_date <= p_to_date)
    GROUP BY to_char(je.posting_date, 'YYYY-MM')
    ORDER BY month DESC
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'month', m.month,
    'net_revenue', m.net_revenue,
    'cogs', m.cogs,
    'gross_profit', ROUND(m.net_revenue - m.cogs, 3),
    'opex_and_adj', m.opex_and_adj,
    'net_profit', ROUND(m.net_revenue - m.cogs - m.opex_and_adj, 3)
  )), '[]'::jsonb)
  INTO v_monthly
  FROM m;

  RETURN jsonb_build_object(
    'ok', true,
    'from_date', p_from_date,
    'to_date', p_to_date,
    'gross_sales', v_gross_sales,
    'delivery_revenue', v_delivery_rev,
    'sales_returns', v_sales_returns,
    'sales_discounts', v_sales_disc,
    'net_revenue', v_net_revenue,
    'cogs', v_cogs,
    'gross_profit', v_gross_profit,
    'gross_margin_pct', v_margin_pct,
    'inventory_adjustment', v_inv_adj,
    'opex_packaging', v_opex_pack,
    'opex_marketing', v_opex_mkt,
    'opex_general', v_opex_gen,
    'other_expenses', v_other_exp,
    'total_operating_expenses', v_total_opex,
    'net_profit', v_net_profit,
    'monthly_breakdown', v_monthly
  );
END;
$$;


-- --- Upgraded to LYD 3dp: public.get_balance_sheet ---
CREATE OR REPLACE FUNCTION public.get_balance_sheet(
  p_restaurant_id UUID,
  p_as_of_date    DATE DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_as_of       DATE := COALESCE(p_as_of_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_assets      JSONB := '[]'::jsonb;
  v_liabilities JSONB := '[]'::jsonb;
  v_equity      JSONB := '[]'::jsonb;
  v_tot_assets  NUMERIC(15,3) := 0;
  v_tot_liab    NUMERIC(15,3) := 0;
  v_tot_eq_acct NUMERIC(15,3) := 0;
  v_net_income  NUMERIC(15,3) := 0;
  v_tot_equity  NUMERIC(15,3) := 0;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: عرض الميزانية العمومية يتطلب صلاحية المالك أو المدير';
  END IF;

  -- Assets (normal debit: debit - credit)
  WITH a AS (
    SELECT coa.code, coa.name_ar, coa.system_key,
           COALESCE(SUM(jl.debit - jl.credit), 0)::NUMERIC(15,3) AS balance
    FROM public.chart_of_accounts coa
    LEFT JOIN public.journal_lines jl ON jl.account_id = coa.id AND jl.restaurant_id = p_restaurant_id
    LEFT JOIN public.journal_entries je ON je.id = jl.journal_entry_id AND je.status IN ('posted','reversed') AND je.posting_date <= v_as_of
    WHERE coa.restaurant_id = p_restaurant_id AND coa.is_group = false AND coa.account_type = 'asset'
      AND (je.id IS NOT NULL)
    GROUP BY coa.code, coa.name_ar, coa.system_key
    HAVING COALESCE(SUM(jl.debit - jl.credit), 0) <> 0
    ORDER BY coa.code
  )
  SELECT COALESCE(jsonb_agg(to_jsonb(a) ORDER BY code), '[]'::jsonb), COALESCE(SUM(balance), 0)
  INTO v_assets, v_tot_assets
  FROM a;

  -- Liabilities (normal credit: credit - debit)
  WITH l AS (
    SELECT coa.code, coa.name_ar, coa.system_key,
           COALESCE(SUM(jl.credit - jl.debit), 0)::NUMERIC(15,3) AS balance
    FROM public.chart_of_accounts coa
    LEFT JOIN public.journal_lines jl ON jl.account_id = coa.id AND jl.restaurant_id = p_restaurant_id
    LEFT JOIN public.journal_entries je ON je.id = jl.journal_entry_id AND je.status IN ('posted','reversed') AND je.posting_date <= v_as_of
    WHERE coa.restaurant_id = p_restaurant_id AND coa.is_group = false AND coa.account_type = 'liability'
      AND (je.id IS NOT NULL)
    GROUP BY coa.code, coa.name_ar, coa.system_key
    HAVING COALESCE(SUM(jl.credit - jl.debit), 0) <> 0
    ORDER BY coa.code
  )
  SELECT COALESCE(jsonb_agg(to_jsonb(l) ORDER BY code), '[]'::jsonb), COALESCE(SUM(balance), 0)
  INTO v_liabilities, v_tot_liab
  FROM l;

  -- Equity accounts (normal credit: credit - debit; drawings are contra-equity so negative)
  WITH e AS (
    SELECT coa.code, coa.name_ar, coa.system_key,
           COALESCE(SUM(jl.credit - jl.debit), 0)::NUMERIC(15,3) AS balance
    FROM public.chart_of_accounts coa
    LEFT JOIN public.journal_lines jl ON jl.account_id = coa.id AND jl.restaurant_id = p_restaurant_id
    LEFT JOIN public.journal_entries je ON je.id = jl.journal_entry_id AND je.status IN ('posted','reversed') AND je.posting_date <= v_as_of
    WHERE coa.restaurant_id = p_restaurant_id AND coa.is_group = false AND coa.account_type = 'equity'
      AND (je.id IS NOT NULL)
    GROUP BY coa.code, coa.name_ar, coa.system_key
    HAVING COALESCE(SUM(jl.credit - jl.debit), 0) <> 0
    ORDER BY coa.code
  )
  SELECT COALESCE(jsonb_agg(to_jsonb(e) ORDER BY code), '[]'::jsonb), COALESCE(SUM(balance), 0)
  INTO v_equity, v_tot_eq_acct
  FROM e;

  -- Cumulative unclosed Net Income (Revenue - Expenses up to v_as_of)
  SELECT COALESCE(SUM(jl.credit - jl.debit), 0)::NUMERIC(15,3)
  INTO v_net_income
  FROM public.journal_lines jl
  JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  JOIN public.chart_of_accounts coa ON coa.id = jl.account_id
  WHERE jl.restaurant_id = p_restaurant_id
    AND je.status IN ('posted', 'reversed')
    AND je.posting_date <= v_as_of
    AND coa.account_type IN ('revenue', 'expense');

  v_tot_equity := ROUND(v_tot_eq_acct + v_net_income, 3);

  RETURN jsonb_build_object(
    'ok', true,
    'as_of_date', v_as_of,
    'assets', v_assets,
    'total_assets', v_tot_assets,
    'liabilities', v_liabilities,
    'total_liabilities', v_tot_liab,
    'equity', v_equity,
    'current_net_income', v_net_income,
    'total_equity', v_tot_equity,
    'total_liabilities_and_equity', ROUND(v_tot_liab + v_tot_equity, 3),
    'difference', ROUND(v_tot_assets - (v_tot_liab + v_tot_equity), 3),
    'is_balanced', (v_tot_assets = ROUND(v_tot_liab + v_tot_equity, 3))
  );
END;
$$;
