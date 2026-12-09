-- ============================================================================
-- Migration 013 (Step P1.1): Fix reserved_qty Double-Deduction & Permanent Leak
-- ============================================================================
-- Fixes KL-01 from AUDIT_REPORT_v4.0.0.md:
--   1. create_odoo_store_order ALREADY decrements product_variants.stock_qty on
--      order creation. Previously, record_customer_deposit_accounting ALSO
--      incremented reserved_qty, and get_storefront_bundle subtracted reserved_qty
--      a second time (stock_qty - reserved_qty), causing phantom out-of-stock.
--   2. Previously, reserved_qty was NEVER released upon sale posting or delivery,
--      permanently hiding stock for every delivered deposit order.
--
-- Invariant established by 013:
--   • product_variants.stock_qty  = net available-to-sell physical units
--     (decremented immediately at order creation, restored on cancel/return).
--   • product_variants.reserved_qty = informational count of already-deducted
--     units held under active unposted/undelivered customer deposits.
--   • orders.deposit_stock_reserved = idempotent lock flag ensuring reserved_qty
--     is incremented once per open deposit order and released exactly once upon
--     deposit refund, sale posting, delivery, cancellation, or failed delivery.
-- ============================================================================

-- 1. Idempotent reservation tracking flag on orders
ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS deposit_stock_reserved BOOLEAN NOT NULL DEFAULT false;

-- Backfill open deposit orders and heal any previously leaked reserved_qty
UPDATE public.orders
SET deposit_stock_reserved = (
  COALESCE(deposit_paid, 0) > 0
  AND sales_journal_entry_id IS NULL
  AND status NOT IN ('delivered', 'completed', 'cancelled', 'failed_delivery', 'delivery_failed')
);

UPDATE public.product_variants pv
SET reserved_qty = COALESCE(calc.qty, 0),
    updated_at   = now()
FROM (
  SELECT pv2.id AS variant_id,
         COALESCE(SUM(GREATEST(0, oi.quantity - COALESCE(oi.returned_qty, 0))), 0)::int AS qty
  FROM public.product_variants pv2
  LEFT JOIN public.order_items oi ON oi.variant_id = pv2.id
  LEFT JOIN public.orders o ON o.id = oi.order_id AND o.deposit_stock_reserved = true
  WHERE pv2.is_dynamic = false
  GROUP BY pv2.id
) calc
WHERE pv.id = calc.variant_id
  AND pv.reserved_qty IS DISTINCT FROM calc.qty;

-- 2. Internal idempotent helper to release an order's deposit reservation once
CREATE OR REPLACE FUNCTION public._release_order_deposit_reservation(p_order_id UUID)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ord  RECORD;
  v_item RECORD;
BEGIN
  SELECT id, restaurant_id, deposit_stock_reserved
  INTO v_ord
  FROM public.orders
  WHERE id = p_order_id
  FOR UPDATE;

  IF NOT FOUND OR NOT COALESCE(v_ord.deposit_stock_reserved, false) THEN
    RETURN;
  END IF;

  FOR v_item IN
    SELECT oi.variant_id,
           SUM(GREATEST(0, oi.quantity - COALESCE(oi.returned_qty, 0)))::int AS qty
    FROM public.order_items oi
    WHERE oi.order_id = v_ord.id
      AND oi.variant_id IS NOT NULL
    GROUP BY oi.variant_id
    HAVING SUM(GREATEST(0, oi.quantity - COALESCE(oi.returned_qty, 0))) > 0
    ORDER BY oi.variant_id ASC
  LOOP
    UPDATE public.product_variants
    SET reserved_qty = GREATEST(0, reserved_qty - v_item.qty),
        updated_at   = now()
    WHERE id = v_item.variant_id
      AND restaurant_id = v_ord.restaurant_id
      AND is_dynamic = false;
  END LOOP;

  UPDATE public.orders
  SET deposit_stock_reserved = false,
      updated_at             = now()
  WHERE id = v_ord.id;
END;
$$;

REVOKE ALL ON FUNCTION public._release_order_deposit_reservation(UUID) FROM PUBLIC, anon, authenticated;

-- 3. Automatic trigger releasing reserved_qty on sale posting, delivery, cancel, or failed delivery
CREATE OR REPLACE FUNCTION public._trg_release_deposit_reservation_fn()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF OLD.deposit_stock_reserved = true
     AND (
       NEW.sales_journal_entry_id IS NOT NULL
       OR NEW.status IN ('delivered', 'completed', 'cancelled', 'failed_delivery', 'delivery_failed')
       OR COALESCE(NEW.deposit_paid, 0) <= 0
     )
  THEN
    PERFORM public._release_order_deposit_reservation(NEW.id);
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public._trg_release_deposit_reservation_fn() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_orders_release_deposit_reservation ON public.orders;
CREATE TRIGGER trg_orders_release_deposit_reservation
  AFTER UPDATE OF sales_journal_entry_id, status, deposit_paid ON public.orders
  FOR EACH ROW
  WHEN (OLD.deposit_stock_reserved = true)
  EXECUTE FUNCTION public._trg_release_deposit_reservation_fn();

-- 4. Update record_customer_deposit_accounting to use deposit_stock_reserved idempotently
CREATE OR REPLACE FUNCTION public.record_customer_deposit_accounting(
  p_restaurant_id         UUID,
  p_order_id              UUID,
  p_amount                NUMERIC,
  p_treasury_account_code TEXT DEFAULT '1110',
  p_deposit_date          DATE DEFAULT NULL,
  p_note                  TEXT DEFAULT '',
  p_idempotency_key       TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ord         public.orders%ROWTYPE;
  v_amt         NUMERIC(15,3) := ROUND(COALESCE(p_amount, 0), 3);
  v_date        DATE := COALESCE(p_deposit_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_t_code      TEXT := COALESCE(NULLIF(btrim(p_treasury_account_code), ''), '1110');
  v_je_res      JSONB;
  v_item        RECORD;
  v_reserve_now BOOLEAN := false;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager','cashier']) THEN
    RAISE EXCEPTION 'FORBIDDEN: صلاحيتك لا تسمح بتسجيل عربون زبون';
  END IF;

  IF v_amt <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: يجب أن يكون مبلغ العربون أكبر من صفر';
  END IF;

  SELECT * INTO v_ord
  FROM public.orders
  WHERE id = p_order_id AND restaurant_id = p_restaurant_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ORDER_NOT_FOUND: الطلب غير موجود';
  END IF;

  IF v_ord.status IN ('cancelled', 'delivery_failed', 'failed_delivery', 'delivered', 'completed') THEN
    RAISE EXCEPTION 'ORDER_CLOSED: لا يمكن تسجيل عربون لطلب ملغى أو مكتمل';
  END IF;

  IF v_ord.sales_journal_entry_id IS NOT NULL THEN
    RAISE EXCEPTION 'ORDER_ALREADY_POSTED: الطلب مرحّل محاسبياً بالفعل — استخدم تسوية المبيعات';
  END IF;

  IF ROUND(COALESCE(v_ord.deposit_paid, 0) + v_amt, 3) > ROUND(COALESCE(v_ord.total_amount, 0), 3) THEN
    RAISE EXCEPTION 'DEPOSIT_EXCEEDS_TOTAL: إجمالي العربون يتجاوز قيمة الطلب (% د.ل)', v_ord.total_amount;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.chart_of_accounts
    WHERE restaurant_id = p_restaurant_id AND code = v_t_code
  ) THEN
    v_t_code := '1110';
  END IF;

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    v_date,
    'payment',
    'استلام عربون حجز للطلب #' || COALESCE(v_ord.display_number::text, '') || COALESCE(' — ' || NULLIF(btrim(p_note), ''), ''),
    jsonb_build_array(
      jsonb_build_object(
        'account_code', v_t_code, 'debit', v_amt, 'credit', 0,
        'memo', 'قبض عربون زبون — ' || COALESCE(v_ord.customer_name, '')
      ),
      jsonb_build_object(
        'system_key', 'CUSTOMER_DEPOSITS', 'debit', 0, 'credit', v_amt,
        'memo', 'التزام عربون حجز (2120) — طلب #' || COALESCE(v_ord.display_number::text, '')
      )
    ),
    'orders',
    v_ord.id,
    COALESCE(p_idempotency_key, 'DEP:' || v_ord.id::text || ':' || v_amt::text || ':' || v_date::text)
  );

  -- Mark informational deposit reservation once per open order (stock_qty already deducted on order creation)
  IF NOT COALESCE(v_ord.deposit_stock_reserved, false) THEN
    v_reserve_now := true;
    FOR v_item IN
      SELECT oi.variant_id,
             SUM(GREATEST(0, oi.quantity - COALESCE(oi.returned_qty, 0)))::int AS qty
      FROM public.order_items oi
      WHERE oi.order_id = v_ord.id AND oi.variant_id IS NOT NULL
      GROUP BY oi.variant_id
      HAVING SUM(GREATEST(0, oi.quantity - COALESCE(oi.returned_qty, 0))) > 0
      ORDER BY oi.variant_id ASC
    LOOP
      UPDATE public.product_variants
      SET reserved_qty = reserved_qty + v_item.qty, updated_at = now()
      WHERE id = v_item.variant_id AND restaurant_id = p_restaurant_id AND is_dynamic = false;
    END LOOP;
  END IF;

  UPDATE public.orders
  SET deposit_paid             = ROUND(COALESCE(deposit_paid, 0) + v_amt, 3),
      deposit_journal_entry_id = COALESCE(deposit_journal_entry_id, (v_je_res->>'journal_entry_id')::uuid),
      deposit_stock_reserved   = CASE WHEN v_reserve_now THEN true ELSE deposit_stock_reserved END,
      updated_at               = now()
  WHERE id = v_ord.id;

  RETURN jsonb_build_object(
    'ok', true,
    'order_id', v_ord.id,
    'deposit_added', v_amt,
    'deposit_paid_total', ROUND(COALESCE(v_ord.deposit_paid, 0) + v_amt, 3),
    'journal_entry_id', v_je_res->>'journal_entry_id',
    'entry_number', v_je_res->>'entry_number'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.record_customer_deposit_accounting(UUID, UUID, NUMERIC, TEXT, DATE, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_customer_deposit_accounting(UUID, UUID, NUMERIC, TEXT, DATE, TEXT, TEXT) TO authenticated;

-- 5. Update refund_customer_deposit_accounting to release reservation idempotently via helper
CREATE OR REPLACE FUNCTION public.refund_customer_deposit_accounting(
  p_restaurant_id         UUID,
  p_order_id              UUID,
  p_treasury_account_code TEXT DEFAULT '1110',
  p_refund_date           DATE DEFAULT NULL,
  p_reason                TEXT DEFAULT '',
  p_idempotency_key       TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ord    public.orders%ROWTYPE;
  v_amt    NUMERIC(15,3);
  v_date   DATE := COALESCE(p_refund_date, (now() AT TIME ZONE 'Africa/Tripoli')::DATE);
  v_t_code TEXT := COALESCE(NULLIF(btrim(p_treasury_account_code), ''), '1110');
  v_je_res JSONB;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner','manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: رد العربون مقتصر على المالك أو المدير فقط';
  END IF;

  SELECT * INTO v_ord
  FROM public.orders
  WHERE id = p_order_id AND restaurant_id = p_restaurant_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ORDER_NOT_FOUND: الطلب غير موجود';
  END IF;

  IF v_ord.sales_journal_entry_id IS NOT NULL THEN
    RAISE EXCEPTION 'ORDER_ALREADY_POSTED: الطلب مرحّل محاسبياً — استخدم شاشة المرتجعات';
  END IF;

  v_amt := ROUND(COALESCE(v_ord.deposit_paid, 0), 3);
  IF v_amt <= 0 THEN
    RAISE EXCEPTION 'NO_DEPOSIT: لا يوجد عربون مسجّل على هذا الطلب';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.chart_of_accounts
    WHERE restaurant_id = p_restaurant_id AND code = v_t_code
  ) THEN
    v_t_code := '1110';
  END IF;

  v_je_res := public.post_journal_entry(
    p_restaurant_id,
    v_date,
    'payment',
    'رد عربون حجز للطلب #' || COALESCE(v_ord.display_number::text, '') || COALESCE(' — ' || NULLIF(btrim(p_reason), ''), ''),
    jsonb_build_array(
      jsonb_build_object(
        'system_key', 'CUSTOMER_DEPOSITS', 'debit', v_amt, 'credit', 0,
        'memo', 'إقفال التزام عربون حجز (2120) — رد للزبون'
      ),
      jsonb_build_object(
        'account_code', v_t_code, 'debit', 0, 'credit', v_amt,
        'memo', 'صرف رد عربون للزبون — ' || COALESCE(v_ord.customer_name, '')
      )
    ),
    'orders',
    v_ord.id,
    COALESCE(p_idempotency_key, 'DEP_REFUND:' || v_ord.id::text)
  );

  PERFORM public._release_order_deposit_reservation(v_ord.id);

  UPDATE public.orders
  SET deposit_paid = 0, updated_at = now()
  WHERE id = v_ord.id;

  RETURN jsonb_build_object(
    'ok', true,
    'order_id', v_ord.id,
    'refunded_amount', v_amt,
    'journal_entry_id', v_je_res->>'journal_entry_id',
    'entry_number', v_je_res->>'entry_number'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.refund_customer_deposit_accounting(UUID, UUID, TEXT, DATE, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.refund_customer_deposit_accounting(UUID, UUID, TEXT, DATE, TEXT, TEXT) TO authenticated;

-- 6. Fix get_storefront_bundle to return net available stock_qty WITHOUT double-subtracting reserved_qty
CREATE OR REPLACE FUNCTION public.get_storefront_bundle(
  p_restaurant_ref TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ref TEXT := btrim(COALESCE(p_restaurant_ref, ''));
  v_rest RECORD;
  v_rid UUID;
BEGIN
  IF v_ref ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    SELECT id, slug, name, phone, address, currency_code, whatsapp_phone, theme_config, is_active
      INTO v_rest
      FROM public.restaurants
     WHERE id = v_ref::uuid AND is_active = true
     LIMIT 1;
  END IF;

  IF v_rest.id IS NULL AND v_ref <> '' THEN
    SELECT id, slug, name, phone, address, currency_code, whatsapp_phone, theme_config, is_active
      INTO v_rest
      FROM public.restaurants
     WHERE lower(slug) = lower(v_ref) AND is_active = true
     LIMIT 1;
  END IF;

  IF v_rest.id IS NULL THEN
    SELECT id, slug, name, phone, address, currency_code, whatsapp_phone, theme_config, is_active
      INTO v_rest
      FROM public.restaurants
     WHERE is_active = true
     ORDER BY created_at ASC
     LIMIT 1;
  END IF;

  IF v_rest.id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'STORE_NOT_FOUND');
  END IF;

  v_rid := v_rest.id;

  RETURN jsonb_build_object(
    'ok', true,
    'restaurant', jsonb_build_object(
      'id', v_rest.id,
      'slug', v_rest.slug,
      'name', v_rest.name,
      'phone', v_rest.phone,
      'address', v_rest.address,
      'currency_code', COALESCE(v_rest.currency_code, 'LYD'),
      'whatsapp_phone', v_rest.whatsapp_phone,
      'theme_config', COALESCE(v_rest.theme_config, '{}'::jsonb),
      'is_active', v_rest.is_active
    ),
    'products', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'id', p.id, 'restaurant_id', p.restaurant_id, 'category_id', p.category_id,
        'name', p.name, 'slug', p.slug, 'description', p.description,
        'images', p.images, 'size_guide', p.size_guide,
        'base_price', p.base_price, 'compare_at_price', p.compare_at_price,
        'is_active', p.is_active, 'sort_order', p.sort_order
      ) ORDER BY p.sort_order ASC)
      FROM public.products p
      WHERE p.restaurant_id = v_rid AND p.is_active = true
    ), '[]'::jsonb),
    'attributes', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'id', a.id, 'restaurant_id', a.restaurant_id, 'name', a.name,
        'create_variant', a.create_variant, 'display_type', a.display_type,
        'sequence', a.sequence, 'is_active', a.is_active
      ) ORDER BY a.sequence ASC)
      FROM public.product_attributes a
      WHERE a.restaurant_id = v_rid AND a.is_active = true
    ), '[]'::jsonb),
    'values', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'id', av.id, 'restaurant_id', av.restaurant_id, 'attribute_id', av.attribute_id,
        'name', av.name, 'html_color', av.html_color, 'image_url', av.image_url,
        'default_extra_price', av.default_extra_price, 'is_custom', av.is_custom,
        'sequence', av.sequence, 'is_active', av.is_active
      ) ORDER BY av.sequence ASC)
      FROM public.product_attribute_values av
      WHERE av.restaurant_id = v_rid AND av.is_active = true
    ), '[]'::jsonb),
    'lines', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'id', l.id, 'restaurant_id', l.restaurant_id, 'product_id', l.product_id,
        'attribute_id', l.attribute_id, 'sequence', l.sequence, 'is_active', l.is_active
      ) ORDER BY l.sequence ASC)
      FROM public.product_template_attribute_lines l
      WHERE l.restaurant_id = v_rid AND l.is_active = true
    ), '[]'::jsonb),
    'ptavs', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'id', pt.id, 'restaurant_id', pt.restaurant_id, 'product_id', pt.product_id,
        'attribute_line_id', pt.attribute_line_id, 'attribute_id', pt.attribute_id,
        'attribute_value_id', pt.attribute_value_id, 'price_extra', pt.price_extra,
        'ptav_active', pt.ptav_active
      ))
      FROM public.product_template_attribute_values pt
      WHERE pt.restaurant_id = v_rid AND pt.ptav_active = true
    ), '[]'::jsonb),
    'exclusions', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'id', ex.id, 'restaurant_id', ex.restaurant_id, 'product_id', ex.product_id,
        'ptav_id', ex.ptav_id, 'excluded_ptav_ids', ex.excluded_ptav_ids
      ))
      FROM public.product_attribute_exclusions ex
      WHERE ex.restaurant_id = v_rid
    ), '[]'::jsonb),
    'variants', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'id', v.id, 'product_id', v.product_id, 'restaurant_id', v.restaurant_id,
        'sku', v.sku, 'barcode', v.barcode, 'size', v.size, 'color', v.color,
        'color_hex', v.color_hex, 'combination_indices', v.combination_indices,
        'price', v.price, 'stock_qty', GREATEST(0, v.stock_qty),
        'is_active', v.is_active, 'sort_order', v.sort_order
      ) ORDER BY v.sort_order ASC)
      FROM public.product_variants v
      WHERE v.restaurant_id = v_rid AND v.is_active = true
    ), '[]'::jsonb),
    'zones', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'id', z.id, 'restaurant_id', z.restaurant_id, 'name', z.name,
        'fee', z.fee, 'free_threshold', z.free_threshold, 'min_order', z.min_order,
        'eta_mins', z.eta_mins, 'is_active', z.is_active, 'sort_order', z.sort_order
      ) ORDER BY z.sort_order ASC, z.name ASC)
      FROM public.delivery_zones z
      WHERE z.restaurant_id = v_rid AND z.is_active = true
    ), '[]'::jsonb)
  );
END;
$$;

GRANT EXECUTE ON FUNCTION public.get_storefront_bundle(TEXT) TO anon, authenticated;
