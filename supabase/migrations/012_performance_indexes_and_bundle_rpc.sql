-- ============================================================================
-- Migration 012: Speed-Engineer Performance Indexes, Single-RPC Storefront
-- Bundle, Safe Public Order Tracking & Paginated General Ledger
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Composite & Covering Indexes for Supabase Free Tier (500MB DB / 5GB Egress)
-- ----------------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS idx_journal_lines_account_covering
  ON public.journal_lines (restaurant_id, account_id, journal_entry_id)
  INCLUDE (debit, credit);

CREATE INDEX IF NOT EXISTS idx_journal_entries_posted_date
  ON public.journal_entries (restaurant_id, posting_date, id)
  WHERE status = 'posted';

CREATE INDEX IF NOT EXISTS idx_orders_tracking_lookup
  ON public.orders (restaurant_id, upper(tracking_code));

CREATE INDEX IF NOT EXISTS idx_orders_rest_status_created
  ON public.orders (restaurant_id, status, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_order_items_order_covering
  ON public.order_items (order_id)
  INCLUDE (variant_id, quantity, returned_qty, line_total);

CREATE INDEX IF NOT EXISTS idx_stock_movements_rest_variant_date
  ON public.stock_movements (restaurant_id, variant_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_product_variants_low_stock
  ON public.product_variants (restaurant_id, stock_qty)
  WHERE is_active = true AND stock_qty <= 5;

-- ----------------------------------------------------------------------------
-- 2. Single-RPC Storefront Bundle (Replaces 9 parallel REST calls with 1 RPC)
--    STRICTLY excludes cost_price & moving_avg_cost from public output.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_storefront_bundle(
  p_restaurant_ref TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ref        TEXT := btrim(COALESCE(p_restaurant_ref, ''));
  v_is_uuid    BOOLEAN := v_ref ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  v_rest       RECORD;
  v_rid        UUID;
BEGIN
  IF v_ref = '' THEN
    SELECT id, slug, name, phone, address, currency_code, whatsapp_phone, theme_config, is_active
      INTO v_rest
      FROM public.restaurants
     WHERE is_active = true
     ORDER BY created_at ASC
     LIMIT 1;
  ELSIF v_is_uuid THEN
    SELECT id, slug, name, phone, address, currency_code, whatsapp_phone, theme_config, is_active
      INTO v_rest
      FROM public.restaurants
     WHERE id = v_ref::uuid AND is_active = true
     LIMIT 1;
  ELSE
    SELECT id, slug, name, phone, address, currency_code, whatsapp_phone, theme_config, is_active
      INTO v_rest
      FROM public.restaurants
     WHERE lower(slug) = lower(v_ref) AND is_active = true
     LIMIT 1;
  END IF;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'لم يتم العثور على متجر نشط');
  END IF;

  v_rid := v_rest.id;

  RETURN jsonb_build_object(
    'ok', true,
    'restaurant', jsonb_build_object(
      'id', v_rest.id,
      'slug', v_rest.slug,
      'name', v_rest.name,
      'phone', COALESCE(v_rest.phone, ''),
      'address', COALESCE(v_rest.address, ''),
      'currency_code', COALESCE(v_rest.currency_code, 'LYD'),
      'whatsapp_phone', COALESCE(v_rest.whatsapp_phone, ''),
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
      ) ORDER BY p.sort_order ASC, p.created_at ASC)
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
        'price', v.price, 'stock_qty', GREATEST(0, v.stock_qty - COALESCE(v.reserved_qty, 0)),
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

-- ----------------------------------------------------------------------------
-- 3. Safe Public Order Tracking RPC (Zero PII exposure of other customers)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.track_order_public(
  p_restaurant_id UUID,
  p_tracking_code TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_code TEXT := upper(btrim(COALESCE(p_tracking_code, '')));
  v_ord  RECORD;
  v_items JSONB;
BEGIN
  IF p_restaurant_id IS NULL OR char_length(v_code) < 4 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'يرجى إدخال كود تتبع صحيح');
  END IF;

  -- Rate limit per tracking lookup key
  IF NOT public.enforce_rpc_rate_limit(
    'track_order:' || p_restaurant_id::text || ':' || substr(md5(v_code), 1, 8),
    15,
    60
  ) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'محاولات كثيرة — يرجى الانتظار دقيقة');
  END IF;

  SELECT id, display_number, tracking_code, invoice_number, status,
         delivery_zone_name, subtotal_amount, discount_amount, delivery_fee,
         total_amount, deposit_paid, returned_amount, created_at, updated_at
    INTO v_ord
    FROM public.orders
   WHERE restaurant_id = p_restaurant_id
     AND upper(tracking_code) = v_code
   ORDER BY created_at DESC
   LIMIT 1;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'لم يتم العثور على طلب بهذا الكود');
  END IF;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'name', oi.dish_name,
    'variant_label', COALESCE(oi.variant_label, ''),
    'qty', oi.quantity,
    'returned_qty', COALESCE(oi.returned_qty, 0),
    'line_total', oi.line_total
  ) ORDER BY oi.created_at ASC), '[]'::jsonb)
    INTO v_items
    FROM public.order_items oi
   WHERE oi.order_id = v_ord.id;

  RETURN jsonb_build_object(
    'ok', true,
    'order', jsonb_build_object(
      'order_number', 'ORD-' || v_ord.display_number,
      'tracking_code', v_ord.tracking_code,
      'invoice_number', v_ord.invoice_number,
      'status', v_ord.status,
      'delivery_zone', COALESCE(v_ord.delivery_zone_name, ''),
      'subtotal', v_ord.subtotal_amount,
      'discount', COALESCE(v_ord.discount_amount, 0),
      'delivery_fee', COALESCE(v_ord.delivery_fee, 0),
      'total', v_ord.total_amount,
      'deposit_paid', COALESCE(v_ord.deposit_paid, 0),
      'cod_due', GREATEST(0, ROUND(v_ord.total_amount - COALESCE(v_ord.deposit_paid, 0) - COALESCE(v_ord.returned_amount, 0), 3)),
      'created_at', v_ord.created_at,
      'updated_at', v_ord.updated_at,
      'items', v_items
    )
  );
END;
$$;

GRANT EXECUTE ON FUNCTION public.track_order_public(UUID, TEXT) TO anon, authenticated;

-- ----------------------------------------------------------------------------
-- 4. Paginated General Ledger RPC (Prevents unbounded row dumps on Free Tier)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_general_ledger_paginated(
  p_restaurant_id UUID,
  p_account_code  TEXT,
  p_from_date     DATE DEFAULT NULL,
  p_to_date       DATE DEFAULT NULL,
  p_limit         INTEGER DEFAULT 50,
  p_offset        INTEGER DEFAULT 0
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_acc       RECORD;
  v_lim       INTEGER := LEAST(GREATEST(COALESCE(p_limit, 50), 1), 200);
  v_off       INTEGER := GREATEST(COALESCE(p_offset, 0), 0);
  v_opening   NUMERIC(15,3) := 0;
  v_total_cnt INTEGER := 0;
  v_rows      JSONB;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'Forbidden: manager or owner role required';
  END IF;

  SELECT id, code, name_ar, normal_balance
    INTO v_acc
    FROM public.chart_of_accounts
   WHERE restaurant_id = p_restaurant_id AND code = p_account_code
   LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Account % not found', p_account_code;
  END IF;

  IF p_from_date IS NOT NULL THEN
    SELECT COALESCE(ROUND(SUM(
      CASE WHEN v_acc.normal_balance = 'debit' THEN jl.debit - jl.credit ELSE jl.credit - jl.debit END
    ), 3), 0)
      INTO v_opening
      FROM public.journal_lines jl
      JOIN public.journal_entries je ON je.id = jl.journal_entry_id
     WHERE jl.restaurant_id = p_restaurant_id
       AND jl.account_id = v_acc.id
       AND je.status = 'posted'
       AND je.posting_date < p_from_date;
  END IF;

  SELECT COUNT(*)
    INTO v_total_cnt
    FROM public.journal_lines jl
    JOIN public.journal_entries je ON je.id = jl.journal_entry_id
   WHERE jl.restaurant_id = p_restaurant_id
     AND jl.account_id = v_acc.id
     AND je.status = 'posted'
     AND (p_from_date IS NULL OR je.posting_date >= p_from_date)
     AND (p_to_date IS NULL OR je.posting_date <= p_to_date);

  WITH ordered AS (
    SELECT je.posting_date, je.entry_number, je.entry_type, je.description,
           jl.memo, jl.debit, jl.credit,
           v_opening + SUM(
             CASE WHEN v_acc.normal_balance = 'debit' THEN jl.debit - jl.credit ELSE jl.credit - jl.debit END
           ) OVER (ORDER BY je.posting_date ASC, je.created_at ASC, jl.line_no ASC) AS running_balance
      FROM public.journal_lines jl
      JOIN public.journal_entries je ON je.id = jl.journal_entry_id
     WHERE jl.restaurant_id = p_restaurant_id
       AND jl.account_id = v_acc.id
       AND je.status = 'posted'
       AND (p_from_date IS NULL OR je.posting_date >= p_from_date)
       AND (p_to_date IS NULL OR je.posting_date <= p_to_date)
     ORDER BY je.posting_date ASC, je.created_at ASC, jl.line_no ASC
     LIMIT v_lim OFFSET v_off
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'posting_date', o.posting_date,
    'entry_number', o.entry_number,
    'entry_type', o.entry_type,
    'description', o.description,
    'memo', o.memo,
    'debit', ROUND(o.debit, 3),
    'credit', ROUND(o.credit, 3),
    'running_balance', ROUND(o.running_balance, 3)
  )), '[]'::jsonb)
    INTO v_rows
    FROM ordered o;

  RETURN jsonb_build_object(
    'ok', true,
    'account', jsonb_build_object('code', v_acc.code, 'name_ar', v_acc.name_ar, 'normal_balance', v_acc.normal_balance),
    'opening_balance', v_opening,
    'total_count', v_total_cnt,
    'limit', v_lim,
    'offset', v_off,
    'rows', v_rows
  );
END;
$$;

GRANT EXECUTE ON FUNCTION public.get_general_ledger_paginated(UUID, TEXT, DATE, DATE, INTEGER, INTEGER) TO authenticated;
