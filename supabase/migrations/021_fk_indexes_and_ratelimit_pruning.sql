-- ============================================================================
-- Migration 021 — V6 Phase 2 (P1-5 & P1-4): Missing FK Indexes, Stable Order
--                 Pagination Index & Bounded Pruning for rpc_rate_limits
-- ============================================================================
-- Idempotent & Zero-Regression:
--   1) Adds 10 missing leading FK indexes across growing accounting, purchase,
--      inventory, and loyalty tables.
--   2) Adds composite index (restaurant_id, created_at DESC, id DESC) on orders
--      matching the stable tie-breaker sort in fetchAdminOrders.
--   3) Indexes rpc_rate_limits(window_start) and adds bounded probabilistic
--      pruning inside enforce_rpc_rate_limit() so the rate-limit table never
--      grows unbounded on free-tier storage.
-- ============================================================================

BEGIN;

-- 1. Missing Foreign Key Indexes (P1-5)
CREATE INDEX IF NOT EXISTS idx_purchase_invoices_supplier_id
  ON public.purchase_invoices (supplier_id);

CREATE INDEX IF NOT EXISTS idx_purchase_invoices_journal_entry_id
  ON public.purchase_invoices (journal_entry_id)
  WHERE journal_entry_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_purchase_invoice_lines_variant_id
  ON public.purchase_invoice_lines (variant_id);

CREATE INDEX IF NOT EXISTS idx_supplier_payments_supplier_id
  ON public.supplier_payments (supplier_id);

CREATE INDEX IF NOT EXISTS idx_supplier_payments_invoice_id
  ON public.supplier_payments (purchase_invoice_id)
  WHERE purchase_invoice_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_inventory_adjustments_variant_id
  ON public.inventory_adjustments (variant_id);

CREATE INDEX IF NOT EXISTS idx_journal_entries_reversed_entry_id
  ON public.journal_entries (reversed_entry_id)
  WHERE reversed_entry_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_journal_entries_reversal_entry_id
  ON public.journal_entries (reversal_entry_id)
  WHERE reversal_entry_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_orders_deposit_journal_entry_id
  ON public.orders (deposit_journal_entry_id)
  WHERE deposit_journal_entry_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_loyalty_ledger_order_id
  ON public.loyalty_ledger (order_id)
  WHERE order_id IS NOT NULL;

-- 2. Stable Pagination Index matching ORDER BY created_at DESC, id DESC (P1-1)
CREATE INDEX IF NOT EXISTS idx_orders_rest_created_id
  ON public.orders (restaurant_id, created_at DESC, id DESC);

-- 3. Bounded Rate-Limit Table Pruning (P1-4)
CREATE INDEX IF NOT EXISTS idx_rpc_rate_limits_window_start
  ON public.rpc_rate_limits (window_start);

CREATE OR REPLACE FUNCTION public.prune_expired_rpc_rate_limits(
  p_older_than INTERVAL DEFAULT interval '1 hour'
)
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_deleted INTEGER := 0;
BEGIN
  DELETE FROM public.rpc_rate_limits
  WHERE window_start < now() - COALESCE(p_older_than, interval '1 hour');
  GET DIAGNOSTICS v_deleted = ROW_COUNT;
  RETURN v_deleted;
END;
$$;

REVOKE ALL ON FUNCTION public.prune_expired_rpc_rate_limits(INTERVAL) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.enforce_rpc_rate_limit(
  p_bucket         TEXT,
  p_max_calls      INTEGER,
  p_window_seconds INTEGER
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_count INTEGER;
BEGIN
  IF p_bucket IS NULL OR char_length(p_bucket) = 0 OR p_max_calls < 1 OR p_window_seconds < 1 THEN
    RETURN true;
  END IF;

  -- Bounded probabilistic cleanup (~2% of calls) keeps rpc_rate_limits small without per-call overhead
  IF random() < 0.02 THEN
    DELETE FROM public.rpc_rate_limits
    WHERE window_start < now() - interval '1 hour';
  END IF;

  INSERT INTO public.rpc_rate_limits (bucket, window_start, call_count)
  VALUES (left(p_bucket, 180), now(), 1)
  ON CONFLICT (bucket) DO UPDATE
  SET
    window_start = CASE
      WHEN public.rpc_rate_limits.window_start + make_interval(secs => p_window_seconds) <= now()
        THEN now()
      ELSE public.rpc_rate_limits.window_start
    END,
    call_count = CASE
      WHEN public.rpc_rate_limits.window_start + make_interval(secs => p_window_seconds) <= now()
        THEN 1
      ELSE public.rpc_rate_limits.call_count + 1
    END
  RETURNING call_count INTO v_count;

  RETURN v_count <= p_max_calls;
END;
$$;

REVOKE ALL ON FUNCTION public.enforce_rpc_rate_limit(TEXT, INTEGER, INTEGER) FROM PUBLIC, anon, authenticated;

COMMIT;
