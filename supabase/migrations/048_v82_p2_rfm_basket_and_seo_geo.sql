-- ============================================================================
-- Migration 048: v8.2-P2 — RFM Customer Intelligence, Market Basket Analysis
--                & SEO/GEO Readiness (store_policies, schema.org, /llms.txt)
-- ============================================================================
-- Guardrails:
--   1. Append-only & 100% idempotent (core.sql, store.sql, 001..047 untouched).
--   2. Zero writes to journal_entries, stock_movements, or treasuries (0.000 drift).
--   3. Zero cost_price / moving_avg_cost exposure in SEO/GEO, llms.txt, or anon RPCs.
--   4. Full non-partial FK indexes (0 unindexed FKs) & Supabase Free-Tier safe.
--   5. Strict RBAC: RFM, Meta Audience Export, Market Basket, Policy edits -> owner/manager ONLY.
--   6. Currency: LYD NUMERIC(15,3) | Timezone: Africa/Tripoli (UTC+2).
-- ============================================================================

-- ============================================================================
-- PART A: Schema, Indexes & Strict RLS
-- ============================================================================

-- A.1 Store Policies & SEO/GEO Configuration (1 row per store — Free-Tier Safe)
CREATE TABLE IF NOT EXISTS public.store_policies (
  restaurant_id           UUID PRIMARY KEY REFERENCES public.restaurants(id) ON DELETE CASCADE,
  store_tagline           TEXT NOT NULL DEFAULT '',
  meta_description        TEXT NOT NULL DEFAULT '',
  store_city              TEXT NOT NULL DEFAULT 'طرابلس',
  store_country           TEXT NOT NULL DEFAULT 'LY',
  canonical_url           TEXT NOT NULL DEFAULT '',
  whatsapp_public         TEXT NOT NULL DEFAULT '',
  delivery_policy         TEXT NOT NULL DEFAULT '',
  return_exchange_policy  TEXT NOT NULL DEFAULT '',
  privacy_policy          TEXT NOT NULL DEFAULT '',
  payment_methods_summary TEXT NOT NULL DEFAULT 'الدفع عند الاستلام (نقداً) أو عربون عبر المحافظ المحلية',
  llms_custom_notes       TEXT NOT NULL DEFAULT '',
  llms_enabled            BOOLEAN NOT NULL DEFAULT true,
  jsonld_enabled          BOOLEAN NOT NULL DEFAULT true,
  updated_at              TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_by              UUID
);

ALTER TABLE public.store_policies ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.store_policies FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.store_policies TO authenticated;
DROP POLICY IF EXISTS store_policies_mgr_read ON public.store_policies;
CREATE POLICY store_policies_mgr_read ON public.store_policies
  FOR SELECT TO authenticated
  USING (public.has_restaurant_role(restaurant_id, ARRAY['owner', 'manager']));

-- A.2 Composite non-partial index for fast RFM & Market Basket scans
CREATE INDEX IF NOT EXISTS idx_orders_rfm_status_created
  ON public.orders (restaurant_id, status, created_at DESC);

-- A.3 Complete non-partial FK index coverage across public schema (0 unindexed FKs)
CREATE INDEX IF NOT EXISTS idx_v82_ai_action_logs_proposal_id ON public.ai_action_logs (proposal_id);
CREATE INDEX IF NOT EXISTS idx_v82_courier_settlements_je_id ON public.courier_settlements (journal_entry_id);
CREATE INDEX IF NOT EXISTS idx_v82_inventory_adjustments_je_id ON public.inventory_adjustments (journal_entry_id);
CREATE INDEX IF NOT EXISTS idx_v82_journal_entries_reversal_id ON public.journal_entries (reversal_entry_id);
CREATE INDEX IF NOT EXISTS idx_v82_journal_entries_reversed_id ON public.journal_entries (reversed_entry_id);
CREATE INDEX IF NOT EXISTS idx_v82_loyalty_ledger_order_id ON public.loyalty_ledger (order_id);
CREATE INDEX IF NOT EXISTS idx_v82_operating_expenses_je_id ON public.operating_expenses (journal_entry_id);
CREATE INDEX IF NOT EXISTS idx_v82_order_items_variant_id ON public.order_items (variant_id);
CREATE INDEX IF NOT EXISTS idx_v82_orders_cod_settlement_id ON public.orders (cod_settlement_id);
CREATE INDEX IF NOT EXISTS idx_v82_orders_delivery_zone_id ON public.orders (delivery_zone_id);
CREATE INDEX IF NOT EXISTS idx_v82_orders_deposit_je_id ON public.orders (deposit_journal_entry_id);
CREATE INDEX IF NOT EXISTS idx_v82_orders_sales_je_id ON public.orders (sales_journal_entry_id);
CREATE INDEX IF NOT EXISTS idx_v82_orders_shift_id ON public.orders (shift_id);
CREATE INDEX IF NOT EXISTS idx_v82_products_category_id ON public.products (category_id);
CREATE INDEX IF NOT EXISTS idx_v82_purchase_invoices_je_id ON public.purchase_invoices (journal_entry_id);
CREATE INDEX IF NOT EXISTS idx_v82_purchase_invoices_orig_id ON public.purchase_invoices (original_invoice_id);
CREATE INDEX IF NOT EXISTS idx_v82_returns_je_id ON public.returns (journal_entry_id);

-- ============================================================================
-- PART B: RFM Customer Intelligence (NTILE(5) + AR 1140 + Wallet 2125 + SHA-256)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.get_customer_rfm_segments(
  p_restaurant_id UUID,
  p_lookback_days INTEGER DEFAULT 365,
  p_limit         INTEGER DEFAULT 200
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_days        INTEGER := GREATEST(7, LEAST(COALESCE(p_lookback_days, 365), 1825));
  v_lim         INTEGER := GREATEST(1, LEAST(COALESCE(p_limit, 200), 1000));
  v_today       DATE    := (now() AT TIME ZONE 'Africa/Tripoli')::date;
  v_since_ts    TIMESTAMPTZ := now() - make_interval(days => v_days);
  v_customers   JSONB   := '[]'::jsonb;
  v_summary     JSONB   := '{}'::jsonb;
  v_total_cust  INTEGER := 0;
  v_total_lyd   NUMERIC(15,3) := 0.000;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تقارير ذكاء العملاء RFM متاحة للمالك والمدير فقط';
  END IF;

  WITH delivered_orders AS (
    SELECT
      public._normalize_libyan_phone(o.customer_phone) AS norm_phone,
      o.customer_name,
      o.delivery_zone_name,
      o.total_amount,
      o.created_at
    FROM public.orders o
    WHERE o.restaurant_id = p_restaurant_id
      AND o.status IN ('delivered', 'completed')
      AND o.created_at >= v_since_ts
      AND char_length(public._normalize_libyan_phone(o.customer_phone)) >= 7
  ),
  latest_meta AS (
    SELECT DISTINCT ON (norm_phone)
      norm_phone,
      COALESCE(NULLIF(btrim(customer_name), ''), 'عميلة') AS customer_name,
      COALESCE(NULLIF(btrim(delivery_zone_name), ''), '') AS last_city
    FROM delivered_orders
    ORDER BY norm_phone, created_at DESC
  ),
  agg AS (
    SELECT
      d.norm_phone,
      COUNT(*)::INTEGER AS frequency,
      ROUND(COALESCE(SUM(d.total_amount), 0), 3)::NUMERIC(15,3) AS monetary_lyd,
      ROUND(COALESCE(AVG(d.total_amount), 0), 3)::NUMERIC(15,3) AS avg_order_value_lyd,
      MAX(d.created_at) AS last_order_at,
      GREATEST(0, (v_today - (MAX(d.created_at) AT TIME ZONE 'Africa/Tripoli')::date))::INTEGER AS recency_days
    FROM delivered_orders d
    GROUP BY d.norm_phone
  ),
  ar_by_phone AS (
    SELECT
      public._normalize_libyan_phone(o.customer_phone) AS norm_phone,
      ROUND(COALESCE(SUM(COALESCE(o.ar_balance_due, 0)), 0), 3)::NUMERIC(15,3) AS ar_balance_lyd
    FROM public.orders o
    WHERE o.restaurant_id = p_restaurant_id
      AND o.status <> 'cancelled'
      AND COALESCE(o.ar_balance_due, 0) > 0
      AND char_length(public._normalize_libyan_phone(o.customer_phone)) >= 7
    GROUP BY public._normalize_libyan_phone(o.customer_phone)
  ),
  wallet_by_phone AS (
    SELECT
      public._normalize_libyan_phone(cw.customer_phone) AS norm_phone,
      ROUND(COALESCE(SUM(cw.balance), 0), 3)::NUMERIC(15,3) AS wallet_balance_lyd
    FROM public.customer_wallets cw
    WHERE cw.restaurant_id = p_restaurant_id
      AND char_length(public._normalize_libyan_phone(cw.customer_phone)) >= 7
    GROUP BY public._normalize_libyan_phone(cw.customer_phone)
  ),
  scored AS (
    SELECT
      a.norm_phone,
      lm.customer_name,
      lm.last_city,
      a.frequency,
      a.monetary_lyd,
      a.avg_order_value_lyd,
      a.last_order_at,
      a.recency_days,
      COALESCE(ar.ar_balance_lyd, 0.000)::NUMERIC(15,3) AS ar_balance_lyd,
      COALESCE(w.wallet_balance_lyd, 0.000)::NUMERIC(15,3) AS wallet_balance_lyd,
      CASE
        WHEN COUNT(*) OVER () >= 5 THEN
          NTILE(5) OVER (ORDER BY a.recency_days DESC, a.monetary_lyd ASC, a.norm_phone ASC)
        ELSE
          CASE
            WHEN a.recency_days <= 14 THEN 5
            WHEN a.recency_days <= 30 THEN 4
            WHEN a.recency_days <= 60 THEN 3
            WHEN a.recency_days <= 120 THEN 2
            ELSE 1
          END
      END AS r_score,
      CASE
        WHEN COUNT(*) OVER () >= 5 THEN
          NTILE(5) OVER (ORDER BY a.frequency ASC, a.monetary_lyd ASC, a.norm_phone ASC)
        ELSE
          CASE
            WHEN a.frequency >= 5 THEN 5
            WHEN a.frequency >= 3 THEN 4
            WHEN a.frequency = 2 THEN 3
            ELSE 1
          END
      END AS f_score,
      CASE
        WHEN COUNT(*) OVER () >= 5 THEN
          NTILE(5) OVER (ORDER BY a.monetary_lyd ASC, a.frequency ASC, a.norm_phone ASC)
        ELSE
          CASE
            WHEN a.monetary_lyd >= 1000 THEN 5
            WHEN a.monetary_lyd >= 500 THEN 4
            WHEN a.monetary_lyd >= 250 THEN 3
            WHEN a.monetary_lyd >= 100 THEN 2
            ELSE 1
          END
      END AS m_score
    FROM agg a
    JOIN latest_meta lm ON lm.norm_phone = a.norm_phone
    LEFT JOIN ar_by_phone ar ON ar.norm_phone = a.norm_phone
    LEFT JOIN wallet_by_phone w ON w.norm_phone = a.norm_phone
  ),
  classified AS (
    SELECT
      s.*,
      (s.r_score::text || s.f_score::text || s.m_score::text) AS rfm_code,
      ROUND((s.r_score + s.f_score + s.m_score)::NUMERIC / 3.0, 2) AS rfm_avg,
      CASE
        WHEN s.r_score >= 4 AND s.f_score >= 4 AND s.m_score >= 4 THEN 'champions'
        WHEN s.r_score >= 3 AND s.f_score >= 3 THEN 'loyal'
        WHEN s.frequency = 1 AND s.recency_days <= 30 THEN 'new_customers'
        WHEN s.r_score <= 2 AND (s.f_score >= 3 OR s.m_score >= 3) THEN 'at_risk'
        WHEN s.r_score <= 2 THEN 'dormant'
        ELSE 'potential'
      END AS segment,
      public._libyan_phone_sha256(s.norm_phone) AS phone_sha256
    FROM scored s
  ),
  totals AS (
    SELECT
      COUNT(*)::INTEGER AS total_customers,
      ROUND(COALESCE(SUM(monetary_lyd), 0), 3)::NUMERIC(15,3) AS total_monetary_lyd
    FROM classified
  ),
  seg_agg AS (
    SELECT
      segment,
      COUNT(*)::INTEGER AS count,
      ROUND(COALESCE(SUM(monetary_lyd), 0), 3)::NUMERIC(15,3) AS monetary_lyd
    FROM classified
    GROUP BY segment
  ),
  limited AS (
    SELECT *
    FROM classified
    ORDER BY
      CASE segment
        WHEN 'champions' THEN 1
        WHEN 'loyal' THEN 2
        WHEN 'at_risk' THEN 3
        WHEN 'potential' THEN 4
        WHEN 'new_customers' THEN 5
        ELSE 6
      END,
      monetary_lyd DESC,
      recency_days ASC
    LIMIT v_lim
  )
  SELECT
    t.total_customers,
    t.total_monetary_lyd,
    COALESCE((
      SELECT jsonb_object_agg(
        sa.segment,
        jsonb_build_object('count', sa.count, 'monetary_lyd', sa.monetary_lyd)
      )
      FROM seg_agg sa
    ), '{}'::jsonb),
    COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'phone', l.norm_phone,
        'phone_sha256', l.phone_sha256,
        'customer_name', l.customer_name,
        'last_city', l.last_city,
        'segment', l.segment,
        'r_score', l.r_score,
        'f_score', l.f_score,
        'm_score', l.m_score,
        'rfm_code', l.rfm_code,
        'rfm_avg', l.rfm_avg,
        'recency_days', l.recency_days,
        'frequency', l.frequency,
        'monetary_lyd', l.monetary_lyd,
        'avg_order_value_lyd', l.avg_order_value_lyd,
        'ar_balance_lyd', l.ar_balance_lyd,
        'wallet_balance_lyd', l.wallet_balance_lyd,
        'last_order_at', l.last_order_at
      ))
      FROM limited l
    ), '[]'::jsonb)
  INTO v_total_cust, v_total_lyd, v_summary, v_customers
  FROM totals t;

  RETURN jsonb_build_object(
    'ok', true,
    'lookback_days', v_days,
    'as_of_date', v_today,
    'total_customers', COALESCE(v_total_cust, 0),
    'total_monetary_lyd', COALESCE(v_total_lyd, 0.000),
    'segment_summary', COALESCE(v_summary, '{}'::jsonb),
    'customers', COALESCE(v_customers, '[]'::jsonb)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_customer_rfm_segments(UUID, INTEGER, INTEGER) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_customer_rfm_segments(UUID, INTEGER, INTEGER) TO authenticated;

-- B.2 Hashed Meta Custom / Lookalike Audience Export (Zero Raw Phone PII in Export Rows)
CREATE OR REPLACE FUNCTION public.export_rfm_meta_audience_csv(
  p_restaurant_id UUID,
  p_segment       TEXT DEFAULT 'all',
  p_lookback_days INTEGER DEFAULT 365
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_rfm   JSONB;
  v_seg   TEXT := lower(btrim(COALESCE(p_segment, 'all')));
  v_rows  JSONB := '[]'::jsonb;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تصدير جمهور ميتا متاح للمالك والمدير فقط';
  END IF;

  v_rfm := public.get_customer_rfm_segments(p_restaurant_id, p_lookback_days, 1000);

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'phone_sha256', elem->>'phone_sha256',
    'country', 'LY',
    'segment', elem->>'segment',
    'rfm_code', elem->>'rfm_code',
    'value_lyd', ROUND(COALESCE((elem->>'monetary_lyd')::NUMERIC, 0), 3),
    'orders_count', COALESCE((elem->>'frequency')::INTEGER, 0),
    'recency_days', COALESCE((elem->>'recency_days')::INTEGER, 0)
  )), '[]'::jsonb)
  INTO v_rows
  FROM jsonb_array_elements(COALESCE(v_rfm->'customers', '[]'::jsonb)) AS elem
  WHERE NULLIF(btrim(COALESCE(elem->>'phone_sha256', '')), '') IS NOT NULL
    AND (v_seg = 'all' OR v_seg = '' OR (elem->>'segment') = v_seg);

  RETURN jsonb_build_object(
    'ok', true,
    'segment', v_seg,
    'count', jsonb_array_length(v_rows),
    'rows', v_rows
  );
END;
$$;

REVOKE ALL ON FUNCTION public.export_rfm_meta_audience_csv(UUID, TEXT, INTEGER) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.export_rfm_meta_audience_csv(UUID, TEXT, INTEGER) TO authenticated;

-- ============================================================================
-- PART C: Market Basket Analysis (Co-Purchased Product Pairs for Bundles)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.get_market_basket_pairs(
  p_restaurant_id      UUID,
  p_lookback_days      INTEGER DEFAULT 180,
  p_min_co_occurrences INTEGER DEFAULT 2,
  p_limit              INTEGER DEFAULT 25
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_days          INTEGER := GREATEST(7, LEAST(COALESCE(p_lookback_days, 180), 1825));
  v_min_co        INTEGER := GREATEST(1, LEAST(COALESCE(p_min_co_occurrences, 2), 100));
  v_lim           INTEGER := GREATEST(1, LEAST(COALESCE(p_limit, 25), 100));
  v_since_ts      TIMESTAMPTZ := now() - make_interval(days => v_days);
  v_total_orders  INTEGER := 0;
  v_multi_orders  INTEGER := 0;
  v_pairs         JSONB := '[]'::jsonb;
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تحليل سلة المشتريات متاح للمالك والمدير فقط';
  END IF;

  WITH valid_orders AS (
    SELECT o.id AS order_id
    FROM public.orders o
    WHERE o.restaurant_id = p_restaurant_id
      AND o.status IN ('accepted', 'confirmed', 'preparing', 'ready', 'assigned', 'out_for_delivery', 'delivered', 'completed')
      AND o.created_at >= v_since_ts
  ),
  order_products AS (
    SELECT DISTINCT
      oi.order_id,
      COALESCE(pv.product_id, oi.dish_id) AS product_id
    FROM public.order_items oi
    JOIN valid_orders vo ON vo.order_id = oi.order_id
    LEFT JOIN public.product_variants pv ON pv.id = oi.variant_id
    WHERE oi.restaurant_id = p_restaurant_id
      AND COALESCE(pv.product_id, oi.dish_id) IS NOT NULL
  ),
  order_counts AS (
    SELECT
      (SELECT COUNT(*)::INTEGER FROM valid_orders) AS total_orders,
      COUNT(*)::INTEGER AS multi_item_orders
    FROM (
      SELECT order_id
      FROM order_products
      GROUP BY order_id
      HAVING COUNT(*) >= 2
    ) m
  ),
  product_freq AS (
    SELECT
      product_id,
      COUNT(*)::INTEGER AS order_count
    FROM order_products
    GROUP BY product_id
  ),
  pair_counts AS (
    SELECT
      a.product_id AS product_a_id,
      b.product_id AS product_b_id,
      COUNT(*)::INTEGER AS co_occurrences
    FROM order_products a
    JOIN order_products b
      ON a.order_id = b.order_id
     AND a.product_id < b.product_id
    GROUP BY a.product_id, b.product_id
    HAVING COUNT(*) >= v_min_co
  ),
  enriched AS (
    SELECT
      pc.product_a_id,
      COALESCE(p1.name, 'منتج أ') AS product_a_name,
      ROUND(COALESCE(p1.base_price, 0), 3)::NUMERIC(15,3) AS product_a_price_lyd,
      pc.product_b_id,
      COALESCE(p2.name, 'منتج ب') AS product_b_name,
      ROUND(COALESCE(p2.base_price, 0), 3)::NUMERIC(15,3) AS product_b_price_lyd,
      pc.co_occurrences,
      ROUND((pc.co_occurrences::NUMERIC / NULLIF(oc.total_orders, 0)) * 100.0, 2) AS support_pct,
      ROUND((pc.co_occurrences::NUMERIC / NULLIF(pf1.order_count, 0)) * 100.0, 2) AS confidence_a_to_b_pct,
      ROUND((pc.co_occurrences::NUMERIC / NULLIF(pf2.order_count, 0)) * 100.0, 2) AS confidence_b_to_a_pct,
      ROUND(
        (pc.co_occurrences::NUMERIC * GREATEST(oc.total_orders, 1))
        / NULLIF(pf1.order_count::NUMERIC * pf2.order_count::NUMERIC, 0),
        2
      ) AS lift,
      ROUND(COALESCE(p1.base_price, 0) + COALESCE(p2.base_price, 0), 3)::NUMERIC(15,3) AS combined_price_lyd,
      ROUND((COALESCE(p1.base_price, 0) + COALESCE(p2.base_price, 0)) * 0.90, 3)::NUMERIC(15,3) AS suggested_bundle_price_lyd
    FROM pair_counts pc
    CROSS JOIN order_counts oc
    JOIN product_freq pf1 ON pf1.product_id = pc.product_a_id
    JOIN product_freq pf2 ON pf2.product_id = pc.product_b_id
    LEFT JOIN public.products p1 ON p1.id = pc.product_a_id
    LEFT JOIN public.products p2 ON p2.id = pc.product_b_id
    ORDER BY pc.co_occurrences DESC, lift DESC NULLS LAST, combined_price_lyd DESC
    LIMIT v_lim
  )
  SELECT
    oc.total_orders,
    oc.multi_item_orders,
    COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'product_a_id', e.product_a_id,
        'product_a_name', e.product_a_name,
        'product_a_price_lyd', e.product_a_price_lyd,
        'product_b_id', e.product_b_id,
        'product_b_name', e.product_b_name,
        'product_b_price_lyd', e.product_b_price_lyd,
        'co_occurrences', e.co_occurrences,
        'support_pct', COALESCE(e.support_pct, 0),
        'confidence_a_to_b_pct', COALESCE(e.confidence_a_to_b_pct, 0),
        'confidence_b_to_a_pct', COALESCE(e.confidence_b_to_a_pct, 0),
        'lift', COALESCE(e.lift, 0),
        'combined_price_lyd', e.combined_price_lyd,
        'suggested_bundle_price_lyd', e.suggested_bundle_price_lyd
      ))
      FROM enriched e
    ), '[]'::jsonb)
  INTO v_total_orders, v_multi_orders, v_pairs
  FROM order_counts oc;

  RETURN jsonb_build_object(
    'ok', true,
    'lookback_days', v_days,
    'min_co_occurrences', v_min_co,
    'total_orders', COALESCE(v_total_orders, 0),
    'multi_item_orders', COALESCE(v_multi_orders, 0),
    'pairs', COALESCE(v_pairs, '[]'::jsonb)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_market_basket_pairs(UUID, INTEGER, INTEGER, INTEGER) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_market_basket_pairs(UUID, INTEGER, INTEGER, INTEGER) TO authenticated;

-- ============================================================================
-- PART D: Store Policies & SEO/GEO Readiness (Public Safe — Zero Cost Leak)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.upsert_store_policies_and_seo(
  p_restaurant_id           UUID,
  p_store_tagline           TEXT DEFAULT NULL,
  p_meta_description        TEXT DEFAULT NULL,
  p_store_city              TEXT DEFAULT NULL,
  p_canonical_url           TEXT DEFAULT NULL,
  p_whatsapp_public         TEXT DEFAULT NULL,
  p_delivery_policy         TEXT DEFAULT NULL,
  p_return_exchange_policy  TEXT DEFAULT NULL,
  p_privacy_policy          TEXT DEFAULT NULL,
  p_payment_methods_summary TEXT DEFAULT NULL,
  p_llms_custom_notes       TEXT DEFAULT NULL,
  p_llms_enabled            BOOLEAN DEFAULT true,
  p_jsonld_enabled          BOOLEAN DEFAULT true
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_url TEXT := regexp_replace(btrim(COALESCE(p_canonical_url, '')), '/+$', '');
BEGIN
  IF NOT public.has_restaurant_role(p_restaurant_id, ARRAY['owner', 'manager']) THEN
    RAISE EXCEPTION 'FORBIDDEN: تعديل سياسات المتجر وإعدادات SEO متاح للمالك والمدير فقط';
  END IF;

  INSERT INTO public.store_policies (
    restaurant_id,
    store_tagline,
    meta_description,
    store_city,
    canonical_url,
    whatsapp_public,
    delivery_policy,
    return_exchange_policy,
    privacy_policy,
    payment_methods_summary,
    llms_custom_notes,
    llms_enabled,
    jsonld_enabled,
    updated_at,
    updated_by
  )
  VALUES (
    p_restaurant_id,
    left(btrim(COALESCE(p_store_tagline, '')), 200),
    left(btrim(COALESCE(p_meta_description, '')), 320),
    COALESCE(NULLIF(left(btrim(COALESCE(p_store_city, '')), 80), ''), 'طرابلس'),
    left(v_url, 260),
    left(btrim(COALESCE(p_whatsapp_public, '')), 30),
    left(btrim(COALESCE(p_delivery_policy, '')), 2500),
    left(btrim(COALESCE(p_return_exchange_policy, '')), 2500),
    left(btrim(COALESCE(p_privacy_policy, '')), 2500),
    COALESCE(NULLIF(left(btrim(COALESCE(p_payment_methods_summary, '')), 400), ''), 'الدفع عند الاستلام (نقداً) أو عربون عبر المحافظ المحلية'),
    left(btrim(COALESCE(p_llms_custom_notes, '')), 1500),
    COALESCE(p_llms_enabled, true),
    COALESCE(p_jsonld_enabled, true),
    now(),
    auth.uid()
  )
  ON CONFLICT (restaurant_id) DO UPDATE SET
    store_tagline           = EXCLUDED.store_tagline,
    meta_description        = EXCLUDED.meta_description,
    store_city              = EXCLUDED.store_city,
    canonical_url           = EXCLUDED.canonical_url,
    whatsapp_public         = EXCLUDED.whatsapp_public,
    delivery_policy         = EXCLUDED.delivery_policy,
    return_exchange_policy  = EXCLUDED.return_exchange_policy,
    privacy_policy          = EXCLUDED.privacy_policy,
    payment_methods_summary = EXCLUDED.payment_methods_summary,
    llms_custom_notes       = EXCLUDED.llms_custom_notes,
    llms_enabled            = EXCLUDED.llms_enabled,
    jsonld_enabled          = EXCLUDED.jsonld_enabled,
    updated_at              = now(),
    updated_by              = auth.uid();

  RETURN jsonb_build_object(
    'ok', true,
    'restaurant_id', p_restaurant_id,
    'updated_at', now()
  );
END;
$$;

REVOKE ALL ON FUNCTION public.upsert_store_policies_and_seo(UUID, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, BOOLEAN, BOOLEAN) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.upsert_store_policies_and_seo(UUID, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, BOOLEAN, BOOLEAN) TO authenticated;

-- D.2 Public Read-Only Store SEO & Policies (Safe for anon — Zero Cost / Zero PII)
CREATE OR REPLACE FUNCTION public.get_public_store_seo_and_policies(
  p_restaurant_id UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_store_name TEXT;
  v_rec        RECORD;
  v_has_row    BOOLEAN := false;
BEGIN
  SELECT COALESCE(NULLIF(btrim(r.name), ''), 'أوربت بوتيك النسائي')
  INTO v_store_name
  FROM public.restaurants r
  WHERE r.id = p_restaurant_id AND r.is_active = true;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'المتجر غير موجود أو غير نشط');
  END IF;

  SELECT *
  INTO v_rec
  FROM public.store_policies sp
  WHERE sp.restaurant_id = p_restaurant_id;

  v_has_row := FOUND;

  RETURN jsonb_build_object(
    'ok', true,
    'store_name', v_store_name,
    'currency', 'LYD',
    'timezone', 'Africa/Tripoli',
    'store_tagline', CASE WHEN v_has_row AND v_rec.store_tagline <> '' THEN v_rec.store_tagline ELSE 'أزياء نسائية وعبايات فاخرة في ليبيا' END,
    'meta_description', CASE WHEN v_has_row AND v_rec.meta_description <> '' THEN v_rec.meta_description ELSE 'تسوقي أحدث العبايات والأزياء النسائية الفاخرة مع توصيل سريع داخل ليبيا والدفع عند الاستلام.' END,
    'store_city', CASE WHEN v_has_row AND v_rec.store_city <> '' THEN v_rec.store_city ELSE 'طرابلس' END,
    'store_country', CASE WHEN v_has_row AND v_rec.store_country <> '' THEN v_rec.store_country ELSE 'LY' END,
    'canonical_url', CASE WHEN v_has_row THEN v_rec.canonical_url ELSE '' END,
    'whatsapp_public', CASE WHEN v_has_row THEN v_rec.whatsapp_public ELSE '' END,
    'delivery_policy', CASE WHEN v_has_row AND v_rec.delivery_policy <> '' THEN v_rec.delivery_policy
      ELSE 'التوصيل متاح داخل طرابلس خلال 24 ساعة، وإلى باقي المدن الليبية خلال 48–72 ساعة مع إمكانية الدفع عند الاستلام.' END,
    'return_exchange_policy', CASE WHEN v_has_row AND v_rec.return_exchange_policy <> '' THEN v_rec.return_exchange_policy
      ELSE 'يحق للعميلة الاستبدال خلال 48 ساعة من الاستلام بشرط بقاء القطعة بحالتها الأصلية ومع البطاقة، وتُضاف قيمة المرتجع كرصيد محفظة أو استبدال مقاس.' END,
    'privacy_policy', CASE WHEN v_has_row AND v_rec.privacy_policy <> '' THEN v_rec.privacy_policy
      ELSE 'تُستخدم بيانات الاسم ورقم الهاتف والعنوان حصراً لتأكيد الطلب وتوصيله داخل ليبيا ولا تتم مشاركتها مع أي أطراف غير مصرح لها.' END,
    'payment_methods_summary', CASE WHEN v_has_row AND v_rec.payment_methods_summary <> '' THEN v_rec.payment_methods_summary
      ELSE 'الدفع عند الاستلام (نقداً) أو عربون عبر المحافظ المحلية' END,
    'llms_custom_notes', CASE WHEN v_has_row THEN v_rec.llms_custom_notes ELSE '' END,
    'llms_enabled', CASE WHEN v_has_row THEN v_rec.llms_enabled ELSE true END,
    'jsonld_enabled', CASE WHEN v_has_row THEN v_rec.jsonld_enabled ELSE true END
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_public_store_seo_and_policies(UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_public_store_seo_and_policies(UUID) TO anon, authenticated;

-- D.3 Public /llms.txt Structured Payload (GEO / AI Search Ready — Zero Cost Leak)
CREATE OR REPLACE FUNCTION public.get_llms_txt_payload(
  p_restaurant_id UUID,
  p_base_url      TEXT DEFAULT ''
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_pol      JSONB;
  v_base     TEXT := regexp_replace(btrim(COALESCE(p_base_url, '')), '/+$', '');
  v_zones    JSONB := '[]'::jsonb;
  v_products JSONB := '[]'::jsonb;
BEGIN
  v_pol := public.get_public_store_seo_and_policies(p_restaurant_id);
  IF NOT COALESCE((v_pol->>'ok')::boolean, false) THEN
    RETURN v_pol;
  END IF;

  IF NOT COALESCE((v_pol->>'llms_enabled')::boolean, true) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'ملف llms.txt معطّل لهذا المتجر');
  END IF;

  IF v_base = '' THEN
    v_base := COALESCE(NULLIF(regexp_replace(btrim(COALESCE(v_pol->>'canonical_url', '')), '/+$', ''), ''), 'https://orbit-boutique.example');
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
$$;

REVOKE ALL ON FUNCTION public.get_llms_txt_payload(UUID, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_llms_txt_payload(UUID, TEXT) TO anon, authenticated;
