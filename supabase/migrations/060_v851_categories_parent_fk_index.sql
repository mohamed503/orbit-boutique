-- =============================================================================
-- 060 v8.5.1 — Index the categories.parent_id foreign key
-- =============================================================================
-- Migration 052 added categories.parent_id REFERENCES categories(id)
-- ON DELETE SET NULL, but the only index touching the column,
-- idx_categories_restaurant_parent_sort (restaurant_id, parent_id, ...)
-- WHERE is_active, neither starts with parent_id nor covers inactive rows.
-- Deleting a category therefore seq-scans categories to null its children,
-- and _guard_category_hierarchy() looks up children the same way.
--
-- It also broke the project's "0 unindexed FKs" invariant (v7.6+), which made
-- test_v80_p4 / test_v80_p5 stop at their first check since v8.4.0.
--
-- Partial on parent_id IS NOT NULL: FK and hierarchy lookups are always
-- "parent_id = <id>", and top-level categories (NULL) are not indexed.
-- Idempotent.
-- =============================================================================

BEGIN;

CREATE INDEX IF NOT EXISTS idx_categories_parent_id
  ON public.categories (parent_id)
  WHERE parent_id IS NOT NULL;

COMMIT;
