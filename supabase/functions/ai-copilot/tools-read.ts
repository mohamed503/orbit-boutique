// ============================================================================
// Orbit Boutique Women — AI Copilot Read-Only & Custom Analytics Tools
// Every tool executes strictly with the authenticated caller's Supabase JWT
// (owner or manager) so PostgreSQL RLS and SECURITY DEFINER RBAC checks apply.
// ============================================================================

export interface SupabaseQueryBuilder {
  select: (columns: string) => SupabaseQueryBuilder;
  eq: (column: string, value: unknown) => SupabaseQueryBuilder;
  ilike: (column: string, pattern: string) => SupabaseQueryBuilder;
  or: (filters: string) => SupabaseQueryBuilder;
  in: (column: string, values: unknown[]) => SupabaseQueryBuilder;
  order: (column: string, opts?: { ascending?: boolean }) => SupabaseQueryBuilder;
  limit: (count: number) => Promise<{ data: unknown[] | null; error: { message: string } | null }>;
}

export interface SupabaseLikeClient {
  rpc: (
    fn: string,
    params?: Record<string, unknown>
  ) => Promise<{ data: unknown; error: { message: string } | null }>;
  from: (table: string) => SupabaseQueryBuilder;
}

export interface CustomReportCapture {
  title: string;
  sql: string;
  columns: string[];
  rows: Record<string, unknown>[];
  row_count: number;
  truncated: boolean;
}

export interface ReadToolsContext {
  userClient: SupabaseLikeClient;
  restaurantId: string;
  onCustomReport?: (report: CustomReportCapture) => void;
  onToolUsed?: (toolName: string) => void;
  schemaAdapter?: (schema: Record<string, unknown>) => unknown;
}

export interface AiToolDefinition {
  description: string;
  parameters: unknown;
  execute: (args: Record<string, unknown>) => Promise<unknown>;
}

export const READ_TOOL_NAMES = [
  "get_income_statement",
  "get_balance_sheet",
  "get_trial_balance",
  "get_general_ledger",
  "get_reconciliation_report",
  "get_daily_executive_summary",
  "search_suppliers",
  "search_products_and_variants",
  "search_orders",
  "search_chart_of_accounts",
  "search_couriers",
  "search_promo_codes",
  "run_custom_report",
] as const;

function sanitizeLikeQuery(raw: unknown): string {
  return String(raw || "")
    .trim()
    .replace(/[%_,()]/g, " ")
    .replace(/\s+/g, " ")
    .slice(0, 80);
}

function clampLimit(raw: unknown, fallback = 25, max = 100): number {
  const n = Number(raw);
  if (!Number.isFinite(n)) return fallback;
  return Math.max(1, Math.min(Math.trunc(n), max));
}

function toNullableDate(raw: unknown): string | null {
  const s = String(raw || "").trim();
  if (!s) return null;
  if (!/^\d{4}-\d{2}-\d{2}$/.test(s)) {
    throw new Error(`INVALID_DATE_FORMAT: صيغة التاريخ يجب أن تكون YYYY-MM-DD (${s})`);
  }
  return s;
}

function extractColumns(rows: Record<string, unknown>[]): string[] {
  if (!Array.isArray(rows) || rows.length === 0) return [];
  const colSet = new Set<string>();
  for (const row of rows.slice(0, 10)) {
    if (row && typeof row === "object") {
      for (const k of Object.keys(row)) colSet.add(k);
    }
  }
  return Array.from(colSet);
}

export function buildReadTools(ctx: ReadToolsContext): Record<string, AiToolDefinition> {
  const wrapSchema = ctx.schemaAdapter ?? ((s: Record<string, unknown>) => s);
  const track = (name: string) => {
    if (ctx.onToolUsed) ctx.onToolUsed(name);
  };

  async function callRpc(toolName: string, rpcName: string, params: Record<string, unknown>) {
    track(toolName);
    const { data, error } = await ctx.userClient.rpc(rpcName, params);
    if (error) {
      return { ok: false, error: error.message };
    }
    return data ?? { ok: true };
  }

  return {
    get_income_statement: {
      description:
        "جلب قائمة الدخل (الأرباح والخسائر) وفق معايير IFRS لفترة محددة بدقة 3 خانات عشرية للدينار الليبي.",
      parameters: wrapSchema({
        type: "object",
        properties: {
          from_date: { type: "string", description: "تاريخ البداية بصيغة YYYY-MM-DD (اختياري)" },
          to_date: { type: "string", description: "تاريخ النهاية بصيغة YYYY-MM-DD (اختياري)" },
        },
        additionalProperties: false,
      }),
      execute: async (args) =>
        callRpc("get_income_statement", "get_income_statement", {
          p_restaurant_id: ctx.restaurantId,
          p_from_date: toNullableDate(args.from_date),
          p_to_date: toNullableDate(args.to_date),
        }),
    },

    get_balance_sheet: {
      description:
        "جلب الميزانية العمومية (الأصول والالتزامات وحقوق الملكية) كما في تاريخ محدد.",
      parameters: wrapSchema({
        type: "object",
        properties: {
          as_of_date: { type: "string", description: "تاريخ الميزانية بصيغة YYYY-MM-DD (اختياري)" },
        },
        additionalProperties: false,
      }),
      execute: async (args) =>
        callRpc("get_balance_sheet", "get_balance_sheet", {
          p_restaurant_id: ctx.restaurantId,
          p_as_of_date: toNullableDate(args.as_of_date),
        }),
    },

    get_trial_balance: {
      description:
        "جلب ميزان المراجعة (الأرصدة الافتتاحية، حركات الفترة، والأرصدة الختامية) لفترة محددة.",
      parameters: wrapSchema({
        type: "object",
        properties: {
          from_date: { type: "string", description: "تاريخ البداية بصيغة YYYY-MM-DD (اختياري)" },
          to_date: { type: "string", description: "تاريخ النهاية بصيغة YYYY-MM-DD (اختياري)" },
        },
        additionalProperties: false,
      }),
      execute: async (args) =>
        callRpc("get_trial_balance", "get_trial_balance", {
          p_restaurant_id: ctx.restaurantId,
          p_from_date: toNullableDate(args.from_date),
          p_to_date: toNullableDate(args.to_date),
        }),
    },

    get_general_ledger: {
      description:
        "جلب كشف حساب الأستاذ العام لحساب محدد برمزه في دليل الحسابات (مثل 1110 للصندوق أو 1120 للمصرف).",
      parameters: wrapSchema({
        type: "object",
        properties: {
          account_code: { type: "string", description: "رمز الحساب في شجرة الحسابات (مثال: 1110)" },
          from_date: { type: "string", description: "تاريخ البداية بصيغة YYYY-MM-DD (اختياري)" },
          to_date: { type: "string", description: "تاريخ النهاية بصيغة YYYY-MM-DD (اختياري)" },
        },
        required: ["account_code"],
        additionalProperties: false,
      }),
      execute: async (args) => {
        const code = String(args.account_code || "").trim();
        if (!code) return { ok: false, error: "رمز الحساب مطلوب" };
        return callRpc("get_general_ledger", "get_general_ledger", {
          p_restaurant_id: ctx.restaurantId,
          p_account_code: code,
          p_from_date: toNullableDate(args.from_date),
          p_to_date: toNullableDate(args.to_date),
        });
      },
    },

    get_reconciliation_report: {
      description:
        "جلب تقرير المطابقة المحاسبية الشامل (مطابقة الصندوق، المخزون، ذمم الموردين، عهدة المناديب COD، وعربون العملاء).",
      parameters: wrapSchema({
        type: "object",
        properties: {
          as_of_date: { type: "string", description: "تاريخ المطابقة بصيغة YYYY-MM-DD (اختياري)" },
        },
        additionalProperties: false,
      }),
      execute: async (args) =>
        callRpc("get_reconciliation_report", "get_reconciliation_report", {
          p_restaurant_id: ctx.restaurantId,
          p_as_of_date: toNullableDate(args.as_of_date),
        }),
    },

    get_daily_executive_summary: {
      description:
        "جلب الملخص التنفيذي اليومي (تقرير Z اليومي: المبيعات، الطلبات، المرتجعات، المصاريف، والهامش التقديري).",
      parameters: wrapSchema({
        type: "object",
        properties: {
          date: { type: "string", description: "التاريخ المطلوب بصيغة YYYY-MM-DD (اختياري، الافتراضي اليوم)" },
        },
        additionalProperties: false,
      }),
      execute: async (args) =>
        callRpc("get_daily_executive_summary", "get_daily_executive_summary", {
          p_restaurant_id: ctx.restaurantId,
          p_date: toNullableDate(args.date),
        }),
    },

    search_suppliers: {
      description: "البحث في قائمة الموردين بالاسم أو الرمز أو رقم الهاتف.",
      parameters: wrapSchema({
        type: "object",
        properties: {
          query: { type: "string", description: "كلمة البحث (اختياري)" },
          active_only: { type: "boolean", description: "عرض الموردين النشطين فقط (الافتراضي true)" },
          limit: { type: "integer", description: "الحد الأقصى للنتائج (1-50)" },
        },
        additionalProperties: false,
      }),
      execute: async (args) => {
        track("search_suppliers");
        const q = sanitizeLikeQuery(args.query);
        let builder = ctx.userClient
          .from("suppliers")
          .select("id, code, name, phone, email, city, payment_terms_days, is_active")
          .eq("restaurant_id", ctx.restaurantId);
        if (args.active_only !== false) {
          builder = builder.eq("is_active", true);
        }
        if (q) {
          builder = builder.or(`name.ilike.%${q}%,code.ilike.%${q}%,phone.ilike.%${q}%`);
        }
        const { data, error } = await builder.order("name", { ascending: true }).limit(clampLimit(args.limit, 25, 50));
        if (error) return { ok: false, error: error.message };
        return { ok: true, suppliers: data ?? [] };
      },
    },

    search_products_and_variants: {
      description:
        "البحث في المنتجات والمتغيرات (المقاسات والألوان وSKU والباركود وأسعار البيع والتكلفة والكمية المتوفرة).",
      parameters: wrapSchema({
        type: "object",
        properties: {
          query: { type: "string", description: "اسم المنتج أو رمز SKU أو الباركود (اختياري)" },
          active_only: { type: "boolean", description: "عرض المنتجات النشطة فقط (الافتراضي true)" },
          limit: { type: "integer", description: "الحد الأقصى للمنتجات (1-50)" },
        },
        additionalProperties: false,
      }),
      execute: async (args) => {
        track("search_products_and_variants");
        const q = sanitizeLikeQuery(args.query);
        let prodQuery = ctx.userClient
          .from("products")
          .select("id, name, slug, base_price, compare_at_price, is_active")
          .eq("restaurant_id", ctx.restaurantId);
        if (args.active_only !== false) prodQuery = prodQuery.eq("is_active", true);
        if (q) prodQuery = prodQuery.or(`name.ilike.%${q}%,slug.ilike.%${q}%`);
        const { data: products, error: prodErr } = await prodQuery
          .order("name", { ascending: true })
          .limit(clampLimit(args.limit, 20, 50));
        if (prodErr) return { ok: false, error: prodErr.message };

        let varQuery = ctx.userClient
          .from("product_variants")
          .select("id, product_id, sku, barcode, size, color, price, cost_price, moving_avg_cost, stock_qty, reorder_level, is_active")
          .eq("restaurant_id", ctx.restaurantId);
        if (args.active_only !== false) varQuery = varQuery.eq("is_active", true);
        if (q && (!products || products.length === 0)) {
          varQuery = varQuery.or(`sku.ilike.%${q}%,barcode.ilike.%${q}%,size.ilike.%${q}%,color.ilike.%${q}%`);
        } else if (products && products.length > 0) {
          const ids = (products as Array<{ id: string }>).map((p) => p.id);
          varQuery = varQuery.in("product_id", ids);
        }
        const { data: variants, error: varErr } = await varQuery
          .order("sku", { ascending: true })
          .limit(clampLimit(args.limit, 40, 100));
        if (varErr) return { ok: false, error: varErr.message };

        return { ok: true, products: products ?? [], variants: variants ?? [] };
      },
    },

    search_orders: {
      description:
        "البحث في الطلبات حسب اسم العميلة أو رقم الهاتف أو رقم الفاتورة أو كود التتبع أو الحالة.",
      parameters: wrapSchema({
        type: "object",
        properties: {
          query: { type: "string", description: "اسم العميلة أو الهاتف أو رقم الفاتورة أو كود التتبع (اختياري)" },
          status: { type: "string", description: "حالة الطلب (اختياري، مثل new, delivered, completed, cancelled)" },
          limit: { type: "integer", description: "الحد الأقصى للطلبات (1-50)" },
        },
        additionalProperties: false,
      }),
      execute: async (args) => {
        track("search_orders");
        const q = sanitizeLikeQuery(args.query);
        let builder = ctx.userClient
          .from("orders")
          .select(
            "id, display_number, invoice_number, tracking_code, service_date, customer_name, customer_phone, status, payment_method, payment_status, subtotal_amount, delivery_fee, discount_amount, total_amount, deposit_paid, returned_amount, cod_settled"
          )
          .eq("restaurant_id", ctx.restaurantId);
        if (args.status && String(args.status).trim()) {
          builder = builder.eq("status", String(args.status).trim());
        }
        if (q) {
          builder = builder.or(
            `customer_name.ilike.%${q}%,customer_phone.ilike.%${q}%,invoice_number.ilike.%${q}%,tracking_code.ilike.%${q}%`
          );
        }
        const { data, error } = await builder
          .order("created_at", { ascending: false })
          .limit(clampLimit(args.limit, 20, 50));
        if (error) return { ok: false, error: error.message };
        return { ok: true, orders: data ?? [] };
      },
    },

    search_chart_of_accounts: {
      description: "البحث في شجرة الحسابات (دليل الحسابات) بالرمز أو الاسم العربي أو الإنجليزي أو نوع الحساب.",
      parameters: wrapSchema({
        type: "object",
        properties: {
          query: { type: "string", description: "رمز الحساب أو جزء من اسمه (اختياري)" },
          account_type: {
            type: "string",
            enum: ["asset", "liability", "equity", "revenue", "expense"],
            description: "نوع الحساب (اختياري)",
          },
          limit: { type: "integer", description: "الحد الأقصى للحسابات (1-100)" },
        },
        additionalProperties: false,
      }),
      execute: async (args) => {
        track("search_chart_of_accounts");
        const q = sanitizeLikeQuery(args.query);
        let builder = ctx.userClient
          .from("chart_of_accounts")
          .select("id, code, name_ar, name_en, account_type, normal_balance, is_group, is_system, system_key, is_active")
          .eq("restaurant_id", ctx.restaurantId);
        if (args.account_type && String(args.account_type).trim()) {
          builder = builder.eq("account_type", String(args.account_type).trim());
        }
        if (q) {
          builder = builder.or(`code.ilike.%${q}%,name_ar.ilike.%${q}%,name_en.ilike.%${q}%`);
        }
        const { data, error } = await builder
          .order("code", { ascending: true })
          .limit(clampLimit(args.limit, 50, 100));
        if (error) return { ok: false, error: error.message };
        return { ok: true, accounts: data ?? [] };
      },
    },

    search_couriers: {
      description: "البحث في قائمة مناديب التوصيل بالاسم أو الهاتف (دون أي بيانات حساسة).",
      parameters: wrapSchema({
        type: "object",
        properties: {
          query: { type: "string", description: "اسم المندوب أو رقم هاتفه (اختياري)" },
          active_only: { type: "boolean", description: "عرض المناديب النشطين فقط (الافتراضي true)" },
          limit: { type: "integer", description: "الحد الأقصى للنتائج (1-50)" },
        },
        additionalProperties: false,
      }),
      execute: async (args) => {
        track("search_couriers");
        const q = sanitizeLikeQuery(args.query);
        // Strictly excludes pin_hash, failed_login_attempts, and locked_until
        let builder = ctx.userClient
          .from("couriers")
          .select("id, full_name, phone, vehicle_type, is_available, is_active")
          .eq("restaurant_id", ctx.restaurantId);
        if (args.active_only !== false) {
          builder = builder.eq("is_active", true);
        }
        if (q) {
          builder = builder.or(`full_name.ilike.%${q}%,phone.ilike.%${q}%`);
        }
        const { data, error } = await builder
          .order("full_name", { ascending: true })
          .limit(clampLimit(args.limit, 25, 50));
        if (error) return { ok: false, error: error.message };
        return { ok: true, couriers: data ?? [] };
      },
    },

    search_promo_codes: {
      description: "البحث في أكواد الخصم (الكوبونات) وقيمها وتواريخ انتهائها.",
      parameters: wrapSchema({
        type: "object",
        properties: {
          query: { type: "string", description: "كود الخصم (اختياري)" },
          active_only: { type: "boolean", description: "عرض الكوبونات النشطة فقط (الافتراضي true)" },
          limit: { type: "integer", description: "الحد الأقصى للنتائج (1-50)" },
        },
        additionalProperties: false,
      }),
      execute: async (args) => {
        track("search_promo_codes");
        const q = sanitizeLikeQuery(args.query);
        let builder = ctx.userClient
          .from("promo_codes")
          .select("id, code, discount_type, discount_value, min_order_amount, expires_at, is_active")
          .eq("restaurant_id", ctx.restaurantId);
        if (args.active_only !== false) {
          builder = builder.eq("is_active", true);
        }
        if (q) {
          builder = builder.ilike("code", `%${q}%`);
        }
        const { data, error } = await builder
          .order("created_at", { ascending: false })
          .limit(clampLimit(args.limit, 25, 50));
        if (error) return { ok: false, error: error.message };
        return { ok: true, promo_codes: data ?? [] };
      },
    },

    run_custom_report: {
      description:
        "تنفيذ استعلام SQL مخصص للقراءة فقط على عروض v_ai_* المعزولة للمتجر لإنتاج تقارير تحليلية غير جاهزة في القوائم.",
      parameters: wrapSchema({
        type: "object",
        properties: {
          title: { type: "string", description: "عنوان التقرير بالعربية لعرضه فوق الجدول" },
          sql: {
            type: "string",
            description: "استعلام SELECT أو WITH ... SELECT يستهدف عروض v_ai_* فقط بدون فاصلة منقوطة أو تعليقات",
          },
          max_rows: { type: "integer", description: "الحد الأقصى للصفوف (1-500، الافتراضي 200)" },
        },
        required: ["title", "sql"],
        additionalProperties: false,
      }),
      execute: async (args) => {
        track("run_custom_report");
        const title = String(args.title || "تقرير تحليلي مخصص").trim().slice(0, 120);
        const sql = String(args.sql || "").trim();
        const maxRows = clampLimit(args.max_rows, 200, 500);
        if (!sql) {
          return { ok: false, error: "استعلام SQL مطلوب" };
        }

        const { data, error } = await ctx.userClient.rpc("run_ai_readonly_report", {
          p_restaurant_id: ctx.restaurantId,
          p_sql: sql,
          p_max_rows: maxRows,
        });
        if (error) {
          return { ok: false, error: error.message };
        }

        const payload = (data || {}) as {
          ok?: boolean;
          rows?: Record<string, unknown>[];
          row_count?: number;
          truncated?: boolean;
        };
        const rows = Array.isArray(payload.rows) ? payload.rows : [];
        const columns = extractColumns(rows);
        const result: CustomReportCapture = {
          title,
          sql,
          columns,
          rows,
          row_count: typeof payload.row_count === "number" ? payload.row_count : rows.length,
          truncated: Boolean(payload.truncated),
        };
        if (ctx.onCustomReport) {
          ctx.onCustomReport(result);
        }
        return {
          ok: true,
          ...result,
        };
      },
    },
  };
}
