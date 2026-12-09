-- ============================================================================
-- Migration 050: v8.2.1-P1 — Treasury Transfer RBAC Hardening (RT-05)
-- ============================================================================
-- Guardrails:
--   1. Append-only & 100% idempotent (001..049 untouched).
--   2. RT-05: Prevent cashier role from draining MAIN_CASH / MAIN_BANK or any
--      non-drawer treasury by passing p_transfer_type = 'shift_sweep' directly
--      to public.post_treasury_transfer.
--      Cashier shift sweeps are strictly restricted to:
--        (a) v_from.treasury_type = 'cash_drawer'
--        (b) v_to.treasury_type <> 'cash_drawer'
--        (c) An active open shift exists on v_from.id in public.cashier_shifts.
-- ============================================================================

BEGIN;

CREATE OR REPLACE FUNCTION public.post_treasury_transfer(
  p_restaurant_id    UUID,
  p_from_treasury_id UUID,
  p_to_treasury_id   UUID,
  p_amount           NUMERIC,
  p_transfer_date    DATE DEFAULT NULL,
  p_transfer_type    TEXT DEFAULT 'internal_transfer',
  p_received_by_name TEXT DEFAULT '',
  p_reference_no     TEXT DEFAULT '',
  p_notes            TEXT DEFAULT '',
  p_idempotency_key  TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_existing   RECORD;
  v_from       RECORD;
  v_to         RECORD;
  v_amt        NUMERIC(15,3) := ROUND(COALESCE(p_amount, 0), 3);
  v_date       DATE := COALESCE(p_transfer_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_tr_id      UUID := gen_random_uuid();
  v_tr_num     TEXT;
  v_je_res     JSONB;
  v_idem       TEXT := NULLIF(btrim(COALESCE(p_idempotency_key, '')), '');
  v_is_manager BOOLEAN := false;
BEGIN
  IF (SELECT auth.uid()) IS NOT NULL THEN
    v_is_manager := public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager']);
    IF p_transfer_type = 'shift_sweep' THEN
      IF NOT v_is_manager AND NOT public.has_restaurant_role(p_restaurant_id, ARRAY['cashier']) THEN
        RAISE EXCEPTION 'FORBIDDEN: ترحيل درج الكاشير يتطلب صلاحية موظف مخوّل';
      END IF;
    ELSIF NOT v_is_manager THEN
      RAISE EXCEPTION 'FORBIDDEN: التحويلات الداخلية بين الخزائن تتطلب صلاحية المالك أو المدير';
    END IF;
  ELSE
    v_is_manager := true;
  END IF;

  IF p_transfer_type NOT IN ('internal_transfer', 'shift_sweep') THEN
    RAISE EXCEPTION 'INVALID_TRANSFER_TYPE: نوع التحويل يجب أن يكون internal_transfer أو shift_sweep';
  END IF;

  IF v_amt <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: مبلغ التحويل يجب أن يكون أكبر من صفر';
  END IF;

  IF v_idem IS NOT NULL THEN
    SELECT id, transfer_number, journal_entry_id, amount INTO v_existing
    FROM public.treasury_transfers
    WHERE restaurant_id = p_restaurant_id AND idempotency_key = v_idem
    LIMIT 1;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', true, 'idempotent_replay', true,
        'transfer_id', v_existing.id,
        'transfer_number', v_existing.transfer_number,
        'journal_entry_id', v_existing.journal_entry_id,
        'amount', v_existing.amount
      );
    END IF;
  END IF;

  SELECT * INTO v_from
  FROM public.treasuries
  WHERE id = p_from_treasury_id AND restaurant_id = p_restaurant_id AND is_active = true;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'FROM_TREASURY_NOT_FOUND: الخزينة المحوّل منها غير موجودة أو غير نشطة';
  END IF;

  SELECT * INTO v_to
  FROM public.treasuries
  WHERE id = p_to_treasury_id AND restaurant_id = p_restaurant_id AND is_active = true;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'TO_TREASURY_NOT_FOUND: الخزينة المحوّل إليها غير موجودة أو غير نشطة';
  END IF;

  -- RT-05: Strict cashier scope enforcement on shift_sweep
  IF NOT v_is_manager THEN
    IF v_from.treasury_type <> 'cash_drawer' THEN
      RAISE EXCEPTION 'FORBIDDEN_TREASURY_SOURCE: لا يُسمح للكاشير بترحيل الأموال إلا من درج الكاشير (cash_drawer) فقط';
    END IF;

    IF v_to.treasury_type = 'cash_drawer' THEN
      RAISE EXCEPTION 'FORBIDDEN_TREASURY_DESTINATION: يجب ترحيل درج الكاشير إلى الخزينة الرئيسية أو المصرف فقط';
    END IF;

    IF NOT EXISTS (
      SELECT 1
      FROM public.cashier_shifts cs
      WHERE cs.restaurant_id = p_restaurant_id
        AND cs.drawer_treasury_id = v_from.id
        AND cs.status = 'open'
    ) THEN
      RAISE EXCEPTION 'NO_OPEN_SHIFT_FOR_SWEEP: لا توجد وردية مفتوحة مرتبطة بدرج الكاشير المحدد للسماح بالترحيل';
    END IF;
  END IF;

  IF v_from.gl_account_id = v_to.gl_account_id THEN
    RAISE EXCEPTION 'SAME_TREASURY_ACCOUNT: لا يمكن التحويل بين خزينتين مرتبطتين بنفس حساب الأستاذ العام';
  END IF;

  v_tr_num := public.next_accounting_number(p_restaurant_id, 'TRF', EXTRACT(YEAR FROM v_date)::INTEGER);

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    v_date,
    'treasury_transfer',
    'تحويل خزينة ' || v_tr_num || ' من (' || v_from.name_ar || ') إلى (' || v_to.name_ar || ')',
    jsonb_build_array(
      jsonb_build_object('account_id', v_to.gl_account_id,   'debit', v_amt, 'credit', 0,     'memo', 'استلام تحويل خزينة — ' || v_tr_num),
      jsonb_build_object('account_id', v_from.gl_account_id, 'debit', 0,     'credit', v_amt, 'memo', 'صرف تحويل خزينة — ' || v_tr_num)
    ),
    'treasury_transfers',
    v_tr_id,
    CASE WHEN v_idem IS NOT NULL THEN 'JE:' || v_idem ELSE NULL END
  );

  INSERT INTO public.treasury_transfers (
    id, restaurant_id, transfer_number, transfer_date,
    from_treasury_id, to_treasury_id, from_gl_account_id, to_gl_account_id,
    amount, transfer_type, received_by_name, reference_no, notes,
    journal_entry_id, idempotency_key
  )
  VALUES (
    v_tr_id, p_restaurant_id, v_tr_num, v_date,
    v_from.id, v_to.id, v_from.gl_account_id, v_to.gl_account_id,
    v_amt, p_transfer_type, COALESCE(btrim(p_received_by_name), ''),
    COALESCE(btrim(p_reference_no), ''), COALESCE(btrim(p_notes), ''),
    (v_je_res->>'journal_entry_id')::UUID, v_idem
  );

  RETURN jsonb_build_object(
    'ok', true,
    'transfer_id', v_tr_id,
    'transfer_number', v_tr_num,
    'journal_entry_id', (v_je_res->>'journal_entry_id')::UUID,
    'entry_number', v_je_res->>'entry_number',
    'amount', v_amt
  );
END;
$$;

REVOKE ALL ON FUNCTION public.post_treasury_transfer(UUID, UUID, UUID, NUMERIC, DATE, TEXT, TEXT, TEXT, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_treasury_transfer(UUID, UUID, UUID, NUMERIC, DATE, TEXT, TEXT, TEXT, TEXT, TEXT) TO authenticated;

COMMIT;
