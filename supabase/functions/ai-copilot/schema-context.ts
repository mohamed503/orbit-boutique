// ============================================================================
// Orbit Boutique Women — Tenant-Isolated Analytics Schema Context & Few-Shot SQL
// Documents all 12 public.v_ai_* views and 8 verified Few-Shot SQL queries
// executed strictly through public.run_ai_readonly_report().
// ============================================================================

export const AI_VIEW_NAMES: readonly string[] = [
  "v_ai_accounts",
  "v_ai_journal_entries",
  "v_ai_journal_lines",
  "v_ai_orders",
  "v_ai_order_items",
  "v_ai_products",
  "v_ai_variants",
  "v_ai_suppliers",
  "v_ai_purchases",
  "v_ai_expenses",
  "v_ai_returns",
  "v_ai_couriers",
] as const;

export interface FewShotSqlExample {
  id: string;
  title_ar: string;
  title_en: string;
  sql: string;
}

export const FEW_SHOT_SQL_EXAMPLES: readonly FewShotSqlExample[] = [
  {
    id: "expenses_by_category",
    title_ar: "المصاريف التشغيلية حسب التصنيف",
    title_en: "Operating expenses by category",
    sql: `SELECT category, COUNT(*) AS expense_count, ROUND(SUM(amount), 3) AS total_lyd
FROM v_ai_expenses
WHERE expense_date >= date_trunc('month', CURRENT_DATE)::date
GROUP BY category
ORDER BY total_lyd DESC`,
  },
  {
    id: "top_products_by_net_margin",
    title_ar: "أعلى المنتجات حسب صافي الهامش الربحي",
    title_en: "Top products by net margin",
    sql: `SELECT oi.product_name,
       SUM(oi.net_qty) AS net_units_sold,
       ROUND(SUM(oi.net_qty * oi.unit_price), 3) AS net_revenue_lyd,
       ROUND(SUM(oi.net_qty * COALESCE(oi.unit_cost_snapshot, 0)), 3) AS cogs_lyd,
       ROUND(SUM(oi.net_qty * (oi.unit_price - COALESCE(oi.unit_cost_snapshot, 0))), 3) AS net_margin_lyd
FROM v_ai_order_items oi
JOIN v_ai_orders o ON o.id = oi.order_id
WHERE o.status NOT IN ('cancelled', 'failed_delivery', 'delivery_failed')
GROUP BY oi.product_name
ORDER BY net_margin_lyd DESC
LIMIT 15`,
  },
  {
    id: "supplier_balances",
    title_ar: "أرصدة الموردين المستحقة",
    title_en: "Supplier outstanding balances",
    sql: `SELECT s.code, s.name, s.phone,
       COUNT(p.id) AS invoices_count,
       ROUND(COALESCE(SUM(p.total_amount), 0), 3) AS total_purchased_lyd,
       ROUND(COALESCE(SUM(p.paid_amount), 0), 3) AS total_paid_lyd,
       ROUND(COALESCE(SUM(p.balance_due), 0), 3) AS balance_due_lyd
FROM v_ai_suppliers s
LEFT JOIN v_ai_purchases p ON p.supplier_id = s.id AND p.status = 'posted'
WHERE s.is_active = true
GROUP BY s.id, s.code, s.name, s.phone
ORDER BY balance_due_lyd DESC`,
  },
  {
    id: "courier_pending_cod",
    title_ar: "عهدة المناديب (مبالغ الدفع عند الاستلام غير المسوّاة)",
    title_en: "Courier pending COD receivables",
    sql: `SELECT c.full_name, c.phone,
       COUNT(o.id) AS pending_orders,
       ROUND(SUM(GREATEST(o.total_amount - COALESCE(o.deposit_paid, 0) - COALESCE(o.cod_receivable_adjustment, 0), 0)), 3) AS pending_cod_lyd
FROM v_ai_orders o
JOIN v_ai_couriers c ON c.id = o.courier_id
WHERE o.payment_method = 'cod'
  AND COALESCE(o.cod_settled, false) = false
  AND o.status IN ('delivered', 'completed')
GROUP BY c.id, c.full_name, c.phone
ORDER BY pending_cod_lyd DESC`,
  },
  {
    id: "daily_sales_trend",
    title_ar: "اتجاه المبيعات اليومي (آخر 30 يوماً)",
    title_en: "Daily sales trend (last 30 days)",
    sql: `SELECT service_date,
       COUNT(*) AS orders_count,
       ROUND(SUM(subtotal_amount - COALESCE(discount_amount, 0)), 3) AS net_merchandise_lyd,
       ROUND(SUM(delivery_fee), 3) AS delivery_fees_lyd,
       ROUND(SUM(total_amount), 3) AS gross_total_lyd
FROM v_ai_orders
WHERE status NOT IN ('cancelled', 'failed_delivery', 'delivery_failed')
  AND service_date >= (CURRENT_DATE - INTERVAL '30 days')::date
GROUP BY service_date
ORDER BY service_date ASC`,
  },
  {
    id: "low_stock_variants",
    title_ar: "المقاسات والألوان القريبة من النفاد",
    title_en: "Low-stock variants below reorder level",
    sql: `SELECT p.name AS product_name, v.sku, v.size, v.color,
       v.stock_qty, v.reserved_qty, v.available_qty, v.reorder_level,
       ROUND(v.moving_avg_cost, 3) AS avg_cost_lyd
FROM v_ai_variants v
JOIN v_ai_products p ON p.id = v.product_id
WHERE v.is_active = true
  AND v.available_qty <= COALESCE(v.reorder_level, 3)
ORDER BY v.available_qty ASC, p.name ASC`,
  },
  {
    id: "monthly_return_rate",
    title_ar: "معدل المرتجعات الشهري",
    title_en: "Monthly return rate",
    sql: `WITH monthly_orders AS (
  SELECT date_trunc('month', service_date)::date AS month_start,
         COUNT(*) AS total_orders,
         ROUND(SUM(total_amount), 3) AS gross_sales_lyd
  FROM v_ai_orders
  WHERE status NOT IN ('cancelled', 'failed_delivery', 'delivery_failed')
  GROUP BY 1
),
monthly_returns AS (
  SELECT date_trunc('month', created_at)::date AS month_start,
         COUNT(*) AS return_count,
         ROUND(SUM(refund_amount), 3) AS total_refunded_lyd
  FROM v_ai_returns
  GROUP BY 1
)
SELECT mo.month_start,
       mo.total_orders,
       COALESCE(mr.return_count, 0) AS return_count,
       mo.gross_sales_lyd,
       COALESCE(mr.total_refunded_lyd, 0) AS total_refunded_lyd,
       ROUND(CASE WHEN mo.total_orders > 0 THEN (COALESCE(mr.return_count, 0)::numeric / mo.total_orders) * 100 ELSE 0 END, 2) AS return_rate_pct
FROM monthly_orders mo
LEFT JOIN monthly_returns mr ON mr.month_start = mo.month_start
ORDER BY mo.month_start DESC`,
  },
  {
    id: "customer_deposit_liabilities",
    title_ar: "التزامات عربون العملاء المفتوحة",
    title_en: "Open customer deposit liabilities",
    sql: `SELECT o.invoice_number, o.display_number, o.service_date,
       o.customer_name, o.customer_phone, o.status,
       ROUND(o.total_amount, 3) AS order_total_lyd,
       ROUND(o.deposit_paid, 3) AS deposit_paid_lyd
FROM v_ai_orders o
WHERE COALESCE(o.deposit_paid, 0) > 0
  AND o.sales_journal_entry_id IS NULL
  AND o.status NOT IN ('cancelled', 'failed_delivery', 'delivery_failed')
ORDER BY o.service_date DESC`,
  },
] as const;

export function buildSchemaContextPrompt(): string {
  const viewsDoc = [
    "Allowed Tenant-Isolated Read-Only Views (public.v_ai_* ONLY; tenant filter is enforced automatically by PostgreSQL):",
    "- v_ai_accounts: id, code, name_ar, name_en, account_type (asset|liability|equity|revenue|expense), normal_balance (debit|credit), is_contra, parent_id, is_group, is_system, system_key, is_active",
    "- v_ai_journal_entries: id, entry_number, fiscal_period_id, posting_date, entry_type, status, description, reference_table, reference_id, reversed_entry_id, reversal_entry_id, currency_code, posted_at",
    "- v_ai_journal_lines: id, journal_entry_id, entry_number, posting_date, entry_type, entry_status, entry_description, line_no, account_id, account_code, account_name_ar, account_type, normal_balance, debit, credit, party_type, party_id, memo",
    "- v_ai_orders: id, service_date, display_number, tracking_code, invoice_number, order_type, source_channel, customer_name, customer_phone, delivery_zone_name, delivery_fee, payment_method, payment_status, courier_id, status, cancel_reason, promo_code, discount_amount, subtotal_amount, total_amount, deposit_paid, returned_amount, cod_settled, cod_receivable_adjustment, sales_journal_entry_id, deposit_journal_entry_id, created_at",
    "- v_ai_order_items: id, order_id, service_date, invoice_number, order_status, payment_status, product_id, variant_id, sku, product_name, category_name, variant_label, quantity, returned_qty, net_qty, unit_price, addons_total, line_total, unit_cost_snapshot",
    "- v_ai_products: id, category_id, name, slug, description, base_price, compare_at_price, is_active",
    "- v_ai_variants: id, product_id, sku, barcode, size, color, color_hex, price, price_extra, cost_price, moving_avg_cost, stock_qty, reserved_qty, available_qty, reorder_level, is_active, is_dynamic",
    "- v_ai_suppliers: id, code, name, phone, email, city, address, tax_no, payment_terms_days, notes, is_active",
    "- v_ai_purchases: id, invoice_number, invoice_type, supplier_id, supplier_invoice_no, invoice_date, due_date, status, payment_method, subtotal, freight_cost, discount_amount, total_amount, paid_amount, balance_due, currency_code, exchange_rate, foreign_total, posted_at",
    "- v_ai_expenses: id, expense_number, category, amount, payment_method, account_system_key, note, expense_date, journal_entry_id",
    "- v_ai_returns: id, order_id, credit_note_number, return_mode, status, reason, refund_amount, restocked, journal_entry_id, created_at",
    "- v_ai_couriers: id, full_name, phone, vehicle_type, is_available, is_active (no sensitive PIN columns)",
  ].join("\n");

  const examplesDoc = FEW_SHOT_SQL_EXAMPLES.map(
    (ex, i) => `Example ${i + 1} (${ex.title_ar} / ${ex.title_en}):\n${ex.sql}`
  ).join("\n\n");

  return [
    viewsDoc,
    "",
    "SQL Rules for run_custom_report:",
    "- Use SELECT or WITH ... SELECT only; NO semicolons, NO SQL comments (-- or /* */), NO comma-joins (use explicit JOIN).",
    "- Query ONLY v_ai_* views. Never reference base tables, auth.*, pg_*, or information_schema.",
    "- Format all Libyan Dinar (LYD) currency aggregates with ROUND(..., 3).",
    "",
    "Verified Few-Shot SQL Examples:",
    examplesDoc,
  ].join("\n");
}
