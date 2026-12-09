// ============================================================================
// Orbit Boutique Women — AI Copilot Write-Tool Registry (v7.8.0 Phase 3)
//
// Non-Negotiable Invariants:
//   - Two-Phase Human-in-the-Loop (HITL): Every tool ONLY performs server-side
//     Dry-Run validation (resolving names -> UUIDs, computing 3dp LYD totals
//     deterministically, validating debit === credit and active leaf accounts)
//     and inserts a time-limited `pending` row into `public.ai_action_proposals`.
//   - NEVER calls any mutation RPC or mutates ERP tables directly.
//   - Ambiguous or missing entities return `needs_clarification: true` with
//     exact candidate lists instead of guessing.
// ============================================================================

import type { AiToolDefinition, SupabaseLikeClient } from "./tools-read.ts";

export interface ServiceClientForProposals {
  from: (table: string) => {
    insert: (row: Record<string, unknown>) => unknown;
    select?: (columns: string) => unknown;
    update?: (values: Record<string, unknown>) => unknown;
  };
}

export interface CreatedProposalSummary {
  proposal_id: string;
  tool_name: string;
  summary_ar: string;
  dry_run_preview: Record<string, unknown>;
  expires_at: string;
  idempotency_key: string;
}

export interface WriteToolsContext {
  userClient: SupabaseLikeClient;
  serviceClient: ServiceClientForProposals;
  restaurantId: string;
  actorUserId: string;
  actorRole: string;
  todayIso: string;
  onProposalCreated?: (proposal: CreatedProposalSummary) => void;
  onToolUsed?: (toolName: string) => void;
  schemaAdapter?: (schema: Record<string, unknown>) => unknown;
}

export const WRITE_TOOL_NAMES = [
  "propose_purchase_invoice",
  "propose_supplier_payment",
  "propose_create_supplier",
  "propose_manual_journal_entry",
  "propose_create_coa_account",
  "propose_operating_expense",
  "propose_owner_equity",
  "propose_opening_balances",
  "propose_inventory_adjustment",
  "propose_customer_deposit",
  "propose_refund_deposit",
  "propose_order_sale_posting",
  "propose_return_or_exchange",
  "propose_courier_settlement",
  "propose_catalog_or_ops_action",
] as const;

const UUID_REGEX = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const DATE_REGEX = /^\d{4}-\d{2}-\d{2}$/;
const ACCOUNT_CODE_REGEX = /^[A-Za-z0-9._-]+$/;
const PROPOSAL_TTL_MS = 10 * 60 * 1000; // 10 minutes

export function round3(val: unknown): number {
  const n = Number(val);
  if (!Number.isFinite(n)) return 0;
  return Math.round((n + Number.EPSILON) * 1000) / 1000;
}

export function round4(val: unknown): number {
  const n = Number(val);
  if (!Number.isFinite(n)) return 0;
  return Math.round((n + Number.EPSILON) * 10000) / 10000;
}

export function formatLyd(val: number): string {
  return `${round3(val).toFixed(3)} د.ل`;
}

function hasMax3Decimals(val: number): boolean {
  return Math.abs(val - round3(val)) < 1e-9;
}

function isUuid(raw: unknown): boolean {
  return UUID_REGEX.test(String(raw || "").trim());
}

function sanitizeSearchTerm(raw: unknown): string {
  return String(raw || "")
    .trim()
    .replace(/[%_,()]/g, " ")
    .replace(/\s+/g, " ")
    .slice(0, 80);
}

function parseRequiredDate(raw: unknown, fallback: string): string {
  const s = String(raw || "").trim() || fallback;
  if (!DATE_REGEX.test(s)) {
    throw new Error(`INVALID_DATE_FORMAT: صيغة التاريخ يجب أن تكون YYYY-MM-DD (${s})`);
  }
  return s;
}

function parseOptionalDate(raw: unknown): string | null {
  const s = String(raw || "").trim();
  if (!s) return null;
  if (!DATE_REGEX.test(s)) {
    throw new Error(`INVALID_DATE_FORMAT: صيغة التاريخ يجب أن تكون YYYY-MM-DD (${s})`);
  }
  return s;
}

function generateIdempotencyKey(toolName: string): string {
  const rand =
    typeof globalThis.crypto?.randomUUID === "function"
      ? globalThis.crypto.randomUUID()
      : `${Date.now()}-${Math.random().toString(36).slice(2, 12)}`;
  return `ai:${toolName}:${rand}`;
}

function clarification(messageAr: string, candidates?: unknown[]) {
  return {
    ok: false,
    needs_clarification: true,
    message_ar: messageAr,
    ...(candidates ? { candidates } : {}),
  };
}

function dryRunError(code: string, messageAr: string) {
  return {
    ok: false,
    error_code: code,
    error: `${code}: ${messageAr}`,
  };
}

// ============================================================================
// Entity Resolvers (read-only via caller's userClient — never guesses!)
// ============================================================================

async function resolveSupplier(
  userClient: SupabaseLikeClient,
  restaurantId: string,
  supplierId?: unknown,
  supplierQuery?: unknown
): Promise<{ ok: boolean; supplier?: Record<string, unknown>; response?: Record<string, unknown> }> {
  const rawId = String(supplierId || "").trim();
  const rawQuery = sanitizeSearchTerm(supplierQuery);

  if (rawId && isUuid(rawId)) {
    const { data, error } = await userClient
      .from("suppliers")
      .select("id, code, name, phone, payment_terms_days, is_active")
      .eq("restaurant_id", restaurantId)
      .eq("id", rawId)
      .limit(2);
    if (error) return { ok: false, response: dryRunError("DB_ERROR", error.message) };
    if (!data || data.length === 0) {
      return { ok: false, response: clarification("لم يتم العثور على المورد المحدد في المتجر. يرجى التحقق من اسم المورد أو رمزه.") };
    }
    const sup = data[0] as Record<string, unknown>;
    if (sup.is_active === false) {
      return { ok: false, response: dryRunError("SUPPLIER_INACTIVE", `المورد (${sup.name}) غير نشط حالياً`) };
    }
    return { ok: true, supplier: sup };
  }

  if (!rawQuery) {
    return { ok: false, response: clarification("يرجى تحديد اسم المورد أو رمزه لإكمال المقترح.") };
  }

  const { data, error } = await userClient
    .from("suppliers")
    .select("id, code, name, phone, payment_terms_days, is_active")
    .eq("restaurant_id", restaurantId)
    .eq("is_active", true)
    .or(`name.ilike.%${rawQuery}%,code.ilike.%${rawQuery}%,phone.ilike.%${rawQuery}%`)
    .order("name", { ascending: true })
    .limit(10);

  if (error) return { ok: false, response: dryRunError("DB_ERROR", error.message) };
  const rows = (data ?? []) as Array<Record<string, unknown>>;
  if (rows.length === 0) {
    return {
      ok: false,
      response: clarification(`لم يتم العثور على مورد نشط يطابق «${rawQuery}». هل ترغب في إنشاء مورد جديد أولاً أو تحديد اسم آخر؟`),
    };
  }
  const exact = rows.filter(
    (r) =>
      String(r.name || "").trim().toLowerCase() === rawQuery.toLowerCase() ||
      String(r.code || "").trim().toLowerCase() === rawQuery.toLowerCase()
  );
  if (exact.length === 1) {
    return { ok: true, supplier: exact[0] };
  }
  if (rows.length > 1) {
    return {
      ok: false,
      response: clarification(
        `يوجد أكثر من مورد يطابق «${rawQuery}» (${rows.length} موردين). يرجى تحديد المورد المقصود بدقة:`,
        rows.map((r) => ({ id: r.id, code: r.code, name: r.name, phone: r.phone }))
      ),
    };
  }
  return { ok: true, supplier: rows[0] };
}

async function resolveVariant(
  userClient: SupabaseLikeClient,
  restaurantId: string,
  variantId?: unknown,
  variantQuery?: unknown
): Promise<{ ok: boolean; variant?: Record<string, unknown>; response?: Record<string, unknown> }> {
  const rawId = String(variantId || "").trim();
  const rawQuery = sanitizeSearchTerm(variantQuery);

  if (rawId && isUuid(rawId)) {
    const { data, error } = await userClient
      .from("product_variants")
      .select("id, product_id, sku, barcode, size, color, price, cost_price, moving_avg_cost, stock_qty, reserved_qty, is_active, is_dynamic")
      .eq("restaurant_id", restaurantId)
      .eq("id", rawId)
      .limit(2);
    if (error) return { ok: false, response: dryRunError("DB_ERROR", error.message) };
    if (!data || data.length === 0) {
      return { ok: false, response: clarification(`لم يتم العثور على المتغير/الصنف (${rawId}) في المتجر.`) };
    }
    const v = data[0] as Record<string, unknown>;
    if (v.is_active === false) {
      return { ok: false, response: dryRunError("VARIANT_INACTIVE", `الصنف (${v.sku}) غير نشط`) };
    }
    return { ok: true, variant: v };
  }

  if (!rawQuery) {
    return { ok: false, response: clarification("يرجى تحديد رمز SKU أو اسم الصنف/المقاس/اللون بدقة.") };
  }

  const { data, error } = await userClient
    .from("product_variants")
    .select("id, product_id, sku, barcode, size, color, price, cost_price, moving_avg_cost, stock_qty, reserved_qty, is_active, is_dynamic")
    .eq("restaurant_id", restaurantId)
    .eq("is_active", true)
    .or(`sku.ilike.%${rawQuery}%,barcode.ilike.%${rawQuery}%,size.ilike.%${rawQuery}%,color.ilike.%${rawQuery}%`)
    .order("sku", { ascending: true })
    .limit(10);

  if (error) return { ok: false, response: dryRunError("DB_ERROR", error.message) };
  let rows = (data ?? []) as Array<Record<string, unknown>>;

  if (rows.length === 0) {
    const { data: prods } = await userClient
      .from("products")
      .select("id, name")
      .eq("restaurant_id", restaurantId)
      .eq("is_active", true)
      .ilike("name", `%${rawQuery}%`)
      .limit(10);
    const prodList = (prods ?? []) as Array<Record<string, unknown>>;
    if (prodList.length > 0) {
      const prodIds = prodList.map((p) => p.id);
      const { data: pVars } = await userClient
        .from("product_variants")
        .select("id, product_id, sku, barcode, size, color, price, cost_price, moving_avg_cost, stock_qty, reserved_qty, is_active, is_dynamic")
        .eq("restaurant_id", restaurantId)
        .eq("is_active", true)
        .in("product_id", prodIds)
        .order("sku", { ascending: true })
        .limit(10);
      rows = (pVars ?? []) as Array<Record<string, unknown>>;
    }
  }

  if (rows.length === 0) {
    return {
      ok: false,
      response: clarification(`لم يتم العثور على صنف/متغير نشط يطابق «${rawQuery}». يرجى تحديد رمز SKU أو الباركود الصحيح.`),
    };
  }

  const exact = rows.filter(
    (r) =>
      String(r.sku || "").trim().toLowerCase() === rawQuery.toLowerCase() ||
      String(r.barcode || "").trim().toLowerCase() === rawQuery.toLowerCase()
  );
  if (exact.length === 1) {
    return { ok: true, variant: exact[0] };
  }
  if (rows.length > 1) {
    return {
      ok: false,
      response: clarification(
        `يوجد أكثر من متغير/صنف يطابق «${rawQuery}» (${rows.length} أصناف). يرجى تحديد رمز SKU أو المقاس واللون بدقة:`,
        rows.map((r) => ({ id: r.id, sku: r.sku, size: r.size, color: r.color, stock_qty: r.stock_qty, price: r.price }))
      ),
    };
  }
  return { ok: true, variant: rows[0] };
}

async function resolveOrder(
  userClient: SupabaseLikeClient,
  restaurantId: string,
  orderId?: unknown,
  orderQuery?: unknown
): Promise<{ ok: boolean; order?: Record<string, unknown>; response?: Record<string, unknown> }> {
  const rawId = String(orderId || "").trim();
  const rawQuery = sanitizeSearchTerm(orderQuery);
  const cols =
    "id, display_number, invoice_number, tracking_code, service_date, customer_name, customer_phone, status, payment_method, payment_status, total_amount, deposit_paid, deposit_journal_entry_id, sales_journal_entry_id, courier_id, cod_settled, cod_receivable_adjustment, returned_amount";

  if (rawId && isUuid(rawId)) {
    const { data, error } = await userClient
      .from("orders")
      .select(cols)
      .eq("restaurant_id", restaurantId)
      .eq("id", rawId)
      .limit(2);
    if (error) return { ok: false, response: dryRunError("DB_ERROR", error.message) };
    if (!data || data.length === 0) {
      return { ok: false, response: clarification("لم يتم العثور على الطلب المحدد في هذا المتجر.") };
    }
    return { ok: true, order: data[0] as Record<string, unknown> };
  }

  if (!rawQuery) {
    return { ok: false, response: clarification("يرجى تحديد رقم الطلب أو الفاتورة أو كود التتبع أو اسم العميلة.") };
  }

  const { data, error } = await userClient
    .from("orders")
    .select(cols)
    .eq("restaurant_id", restaurantId)
    .or(
      `invoice_number.ilike.%${rawQuery}%,tracking_code.ilike.%${rawQuery}%,customer_name.ilike.%${rawQuery}%,customer_phone.ilike.%${rawQuery}%`
    )
    .order("created_at", { ascending: false })
    .limit(10);

  if (error) return { ok: false, response: dryRunError("DB_ERROR", error.message) };
  const rows = (data ?? []) as Array<Record<string, unknown>>;
  if (rows.length === 0) {
    return { ok: false, response: clarification(`لم يتم العثور على طلب يطابق «${rawQuery}».`) };
  }
  const exact = rows.filter(
    (r) =>
      String(r.invoice_number || "").trim().toLowerCase() === rawQuery.toLowerCase() ||
      String(r.tracking_code || "").trim().toLowerCase() === rawQuery.toLowerCase()
  );
  if (exact.length === 1) return { ok: true, order: exact[0] };
  if (rows.length > 1) {
    return {
      ok: false,
      response: clarification(
        `يوجد أكثر من طلب يطابق «${rawQuery}» (${rows.length} طلبات). يرجى تحديد الطلب المقصود:`,
        rows.map((r) => ({
          id: r.id,
          display_number: r.display_number,
          invoice_number: r.invoice_number,
          customer_name: r.customer_name,
          total_amount: r.total_amount,
          status: r.status,
        }))
      ),
    };
  }
  return { ok: true, order: rows[0] };
}

async function resolveCourier(
  userClient: SupabaseLikeClient,
  restaurantId: string,
  courierId?: unknown,
  courierQuery?: unknown
): Promise<{ ok: boolean; courier?: Record<string, unknown>; response?: Record<string, unknown> }> {
  const rawId = String(courierId || "").trim();
  const rawQuery = sanitizeSearchTerm(courierQuery);

  if (rawId && isUuid(rawId)) {
    const { data, error } = await userClient
      .from("couriers")
      .select("id, full_name, phone, vehicle_type, is_active")
      .eq("restaurant_id", restaurantId)
      .eq("id", rawId)
      .limit(2);
    if (error) return { ok: false, response: dryRunError("DB_ERROR", error.message) };
    if (!data || data.length === 0) {
      return { ok: false, response: clarification("لم يتم العثور على المندوب المحدد.") };
    }
    return { ok: true, courier: data[0] as Record<string, unknown> };
  }

  if (!rawQuery) {
    return { ok: false, response: clarification("يرجى تحديد اسم المندوب أو رقم هاتفه.") };
  }

  const { data, error } = await userClient
    .from("couriers")
    .select("id, full_name, phone, vehicle_type, is_active")
    .eq("restaurant_id", restaurantId)
    .eq("is_active", true)
    .or(`full_name.ilike.%${rawQuery}%,phone.ilike.%${rawQuery}%`)
    .order("full_name", { ascending: true })
    .limit(10);

  if (error) return { ok: false, response: dryRunError("DB_ERROR", error.message) };
  const rows = (data ?? []) as Array<Record<string, unknown>>;
  if (rows.length === 0) {
    return { ok: false, response: clarification(`لم يتم العثور على مندوب نشط يطابق «${rawQuery}».`) };
  }
  const exact = rows.filter(
    (r) => String(r.full_name || "").trim().toLowerCase() === rawQuery.toLowerCase()
  );
  if (exact.length === 1) return { ok: true, courier: exact[0] };
  if (rows.length > 1) {
    return {
      ok: false,
      response: clarification(
        `يوجد أكثر من مندوب يطابق «${rawQuery}». يرجى تحديد المندوب المقصود:`,
        rows.map((r) => ({ id: r.id, full_name: r.full_name, phone: r.phone }))
      ),
    };
  }
  return { ok: true, courier: rows[0] };
}

async function verifyTreasuryAccount(
  userClient: SupabaseLikeClient,
  restaurantId: string,
  accountCodeRaw?: unknown
): Promise<{ ok: boolean; code?: string; name_ar?: string; response?: Record<string, unknown> }> {
  const code = String(accountCodeRaw || "1110").trim() || "1110";
  if (code !== "1110" && !code.startsWith("112")) {
    return {
      ok: false,
      response: dryRunError(
        "INVALID_TREASURY",
        `حساب الخزينة/المصرف (${code}) غير صالح — يجب أن يكون 1110 (الصندوق) أو 112x (حساب مصرفي)`
      ),
    };
  }
  const { data, error } = await userClient
    .from("chart_of_accounts")
    .select("id, code, name_ar, is_active, is_group")
    .eq("restaurant_id", restaurantId)
    .eq("code", code)
    .limit(1);
  if (error) return { ok: false, response: dryRunError("DB_ERROR", error.message) };
  if (!data || data.length === 0) {
    return {
      ok: false,
      response: dryRunError("INVALID_TREASURY", `حساب الخزينة/المصرف (${code}) غير موجود في دليل الحسابات`),
    };
  }
  const acct = data[0] as Record<string, unknown>;
  if (acct.is_active === false || acct.is_group === true) {
    return {
      ok: false,
      response: dryRunError("INVALID_TREASURY", `الحساب (${code}) غير نشط أو حساب تجميعي لا يقبل الترحيل`),
    };
  }
  return { ok: true, code, name_ar: String(acct.name_ar || code) };
}

// ============================================================================
// Proposal Persistence Helper (inserts pending proposal + audit log)
// ============================================================================

async function persistProposal(
  ctx: WriteToolsContext,
  toolName: string,
  summaryAr: string,
  payloadJson: Record<string, unknown>,
  dryRunPreview: Record<string, unknown>,
  idempotencyKey: string
): Promise<Record<string, unknown>> {
  const expiresAt = new Date(Date.now() + PROPOSAL_TTL_MS).toISOString();

  const insertOp = ctx.serviceClient.from("ai_action_proposals").insert({
    restaurant_id: ctx.restaurantId,
    created_by: ctx.actorUserId,
    tool_name: toolName,
    summary_ar: summaryAr,
    payload_json: payloadJson,
    dry_run_preview: dryRunPreview,
    idempotency_key: idempotencyKey,
    status: "pending",
    expires_at: expiresAt,
  }) as {
    select: (cols: string) => {
      single: () => Promise<{ data: Record<string, unknown> | null; error: { message: string } | null }>;
    };
  };

  const { data, error } = await insertOp.select("id, expires_at").single();
  if (error || !data?.id) {
    return dryRunError("PROPOSAL_SAVE_FAILED", error?.message || "تعذر حفظ مقترح العملية");
  }

  const proposalId = String(data.id);
  const savedExpiresAt = String(data.expires_at || expiresAt);

  try {
    await (ctx.serviceClient.from("ai_action_logs").insert({
      restaurant_id: ctx.restaurantId,
      actor_user_id: ctx.actorUserId,
      actor_role: ctx.actorRole,
      event_type: "proposal_created",
      tool_name: toolName,
      proposal_id: proposalId,
      request_summary: summaryAr.slice(0, 300),
      status: "ok",
    }) as Promise<unknown>);
  } catch {
    // Secondary audit log should not block proposal return
  }

  const summary: CreatedProposalSummary = {
    proposal_id: proposalId,
    tool_name: toolName,
    summary_ar: summaryAr,
    dry_run_preview: dryRunPreview,
    expires_at: savedExpiresAt,
    idempotency_key: idempotencyKey,
  };

  if (ctx.onProposalCreated) {
    ctx.onProposalCreated(summary);
  }

  return {
    ok: true,
    status: "pending_approval",
    requires_human_confirmation: true,
    ...summary,
  };
}

// ============================================================================
// Write-Tool Registry Builder (All 15 ERP Write Proposals)
// ============================================================================

export function buildWriteTools(ctx: WriteToolsContext): Record<string, AiToolDefinition> {
  const wrapSchema = ctx.schemaAdapter ?? ((s: Record<string, unknown>) => s);
  const track = (name: string) => {
    if (ctx.onToolUsed) ctx.onToolUsed(name);
  };

  return {
    // ------------------------------------------------------------------------
    // 1. propose_purchase_invoice -> post_purchase_invoice
    // ------------------------------------------------------------------------
    propose_purchase_invoice: {
      description:
        "إنشاء مقترح فاتورة مشتريات (لا يرحّل الفاتورة مباشرة؛ ينشئ بطاقة اعتماد بشرية بعد التحقق وحساب الإجماليات بدقة 3 خانات عشرية).",
      parameters: wrapSchema({
        type: "object",
        properties: {
          supplier_id: { type: "string", description: "معرف المورد UUID (اختياري إذا تم تمرير supplier_query)" },
          supplier_query: { type: "string", description: "اسم المورد أو رمزه للبحث عنه" },
          invoice_date: { type: "string", description: "تاريخ الفاتورة YYYY-MM-DD (الافتراضي اليوم)" },
          payment_method: { type: "string", enum: ["credit", "cash", "bank"], description: "طريقة الدفع" },
          lines: {
            type: "array",
            description: "أصناف الفاتورة (كل سطر: variant_id أو sku/variant_query، qty، unit_cost)",
            items: {
              type: "object",
              properties: {
                variant_id: { type: "string" },
                sku: { type: "string" },
                variant_query: { type: "string" },
                qty: { type: "integer" },
                unit_cost: { type: "number" },
              },
              required: ["qty", "unit_cost"],
            },
          },
          freight_cost: { type: "number", description: "تكلفة الشحن/النقل (اختياري، الافتراضي 0)" },
          discount_amount: { type: "number", description: "الخصم المكتسب على الفاتورة (اختياري، الافتراضي 0)" },
          paid_now: { type: "number", description: "الدفعة النقدية المقدمة عند الشراء الآجل credit (اختياري، الافتراضي 0)" },
          supplier_invoice_no: { type: "string", description: "رقم فاتورة المورد المرجعي (اختياري)" },
          due_date: { type: "string", description: "تاريخ الاستحقاق YYYY-MM-DD (اختياري)" },
          notes: { type: "string", description: "ملاحظات (اختياري)" },
          currency_code: { type: "string", enum: ["LYD", "USD", "EUR", "TRY"], description: "العملة (الافتراضي LYD)" },
          exchange_rate: { type: "number", description: "سعر الصرف مقابل الدينار الليبي للعملات الأجنبية (الافتراضي 1)" },
        },
        required: ["payment_method", "lines"],
        additionalProperties: false,
      }),
      execute: async (args) => {
        track("propose_purchase_invoice");
        try {
          const supRes = await resolveSupplier(ctx.userClient, ctx.restaurantId, args.supplier_id, args.supplier_query);
          if (!supRes.ok || !supRes.supplier) return supRes.response;
          const supplier = supRes.supplier;

          const paymentMethod = String(args.payment_method || "").trim().toLowerCase();
          if (!["credit", "cash", "bank"].includes(paymentMethod)) {
            return clarification("يرجى تحديد طريقة الدفع لفاتورة الشراء: آجل (credit) أو نقدي (cash) أو مصرفي (bank).");
          }

          const currency = String(args.currency_code || "LYD").trim().toUpperCase();
          if (!["LYD", "USD", "EUR", "TRY"].includes(currency)) {
            return dryRunError("INVALID_CURRENCY", "العملة المدعومة هي LYD أو USD أو EUR أو TRY فقط");
          }
          const fxRate = currency === "LYD" ? 1 : Number(args.exchange_rate || 0);
          if (!Number.isFinite(fxRate) || fxRate <= 0) {
            return clarification(`يرجى تحديد سعر الصرف للعملة ${currency} مقابل الدينار الليبي.`);
          }

          const rawLines = Array.isArray(args.lines) ? args.lines : [];
          if (rawLines.length === 0) {
            return clarification("يرجى تحديد صنف واحد على الأقل مع الكمية وسعر التكلفة.");
          }

          const resolvedLines: Array<Record<string, unknown>> = [];
          const previewLines: Array<Record<string, unknown>> = [];
          let foreignSub = 0;
          let lydSub = 0;

          for (let idx = 0; idx < rawLines.length; idx++) {
            const line = rawLines[idx] as Record<string, unknown>;
            const qty = Math.trunc(Number(line.qty));
            const unitCost = round4(line.unit_cost);
            if (!Number.isFinite(qty) || qty <= 0) {
              return dryRunError("INVALID_QTY", `الكمية في السطر ${idx + 1} يجب أن تكون عدداً صحيحاً أكبر من صفر`);
            }
            if (!Number.isFinite(unitCost) || unitCost <= 0) {
              return dryRunError("INVALID_UNIT_COST", `سعر التكلفة في السطر ${idx + 1} يجب أن يكون أكبر من صفر`);
            }

            const varRes = await resolveVariant(
              ctx.userClient,
              ctx.restaurantId,
              line.variant_id,
              line.sku || line.variant_query
            );
            if (!varRes.ok || !varRes.variant) return varRes.response;
            const v = varRes.variant;

            const lineForeign = round3(qty * unitCost);
            const lineLyd = round3(qty * unitCost * fxRate);
            foreignSub = round3(foreignSub + lineForeign);
            lydSub = round3(lydSub + lineLyd);

            resolvedLines.push({
              variant_id: String(v.id),
              qty,
              unit_cost: unitCost,
            });
            previewLines.push({
              sku: v.sku,
              size: v.size,
              color: v.color,
              qty,
              unit_cost: unitCost,
              line_total_lyd: lineLyd,
            });
          }

          const foreignFreight = round3(args.freight_cost ?? 0);
          const foreignDiscount = round3(args.discount_amount ?? 0);
          const paidNow = round3(args.paid_now ?? 0);
          if (foreignFreight < 0 || foreignDiscount < 0 || paidNow < 0) {
            return dryRunError("INVALID_AMOUNT", "لا يُسمح بقيم سالبة للشحن أو الخصم أو الدفعة المقدمة");
          }
          if (foreignDiscount > foreignSub) {
            return dryRunError("INVALID_DISCOUNT", "قيمة الخصم أكبر من إجمالي الأصناف");
          }

          const lydFreight = round3(foreignFreight * fxRate);
          const lydDiscount = round3(foreignDiscount * fxRate);
          const totalLyd = round3(lydSub - lydDiscount + lydFreight);
          if (totalLyd <= 0) {
            return dryRunError("INVALID_TOTAL", "صافي فاتورة الشراء يجب أن يكون أكبر من صفر");
          }

          const effectivePaid = paymentMethod === "credit" ? paidNow : totalLyd;
          if (effectivePaid > totalLyd) {
            return dryRunError("OVERPAYMENT_NOT_ALLOWED", "الدفعة المقدمة تتجاوز صافي الفاتورة");
          }
          const balanceDue = round3(totalLyd - effectivePaid);
          const invoiceDate = parseRequiredDate(args.invoice_date, ctx.todayIso);
          const dueDate = parseOptionalDate(args.due_date);
          const idemKey = generateIdempotencyKey("propose_purchase_invoice");

          const rpcParams = {
            p_restaurant_id: ctx.restaurantId,
            p_supplier_id: String(supplier.id),
            p_invoice_date: invoiceDate,
            p_payment_method: paymentMethod,
            p_lines: resolvedLines,
            p_freight_cost: foreignFreight,
            p_discount_amount: foreignDiscount,
            p_paid_now: paymentMethod === "credit" ? paidNow : 0,
            p_supplier_invoice_no: String(args.supplier_invoice_no || "").trim(),
            p_due_date: dueDate,
            p_notes: String(args.notes || "").trim(),
            p_idempotency_key: idemKey,
            p_currency_code: currency,
            p_exchange_rate: fxRate,
          };

          const summaryAr = `ترحيل فاتورة مشتريات من المورد «${supplier.name}» (${resolvedLines.length} صنف) بإجمالي ${formatLyd(totalLyd)} — الدفع: ${paymentMethod}`;
          const preview = {
            kind: "purchase_invoice",
            supplier_name: supplier.name,
            supplier_code: supplier.code,
            invoice_date: invoiceDate,
            payment_method: paymentMethod,
            currency_code: currency,
            exchange_rate: fxRate,
            lines: previewLines,
            subtotal_lyd: lydSub,
            discount_lyd: lydDiscount,
            freight_lyd: lydFreight,
            total_lyd: totalLyd,
            paid_now_lyd: effectivePaid,
            balance_due_lyd: balanceDue,
          };

          return await persistProposal(
            ctx,
            "propose_purchase_invoice",
            summaryAr,
            { rpc: "post_purchase_invoice", params: rpcParams },
            preview,
            idemKey
          );
        } catch (err) {
          return dryRunError("VALIDATION_ERROR", err instanceof Error ? err.message : String(err));
        }
      },
    },

    // ------------------------------------------------------------------------
    // 2. propose_supplier_payment -> record_supplier_payment
    // ------------------------------------------------------------------------
    propose_supplier_payment: {
      description: "إنشاء مقترح سند سداد لمورد (نقداً أو مصرفياً) بانتظار الاعتماد البشري.",
      parameters: wrapSchema({
        type: "object",
        properties: {
          supplier_id: { type: "string" },
          supplier_query: { type: "string", description: "اسم المورد أو رمزه" },
          amount: { type: "number", description: "مبلغ السداد بالدينار الليبي (3 خانات عشرية)" },
          payment_method: { type: "string", enum: ["cash", "bank"], description: "طريقة السداد" },
          payment_date: { type: "string", description: "تاريخ السداد YYYY-MM-DD (الافتراضي اليوم)" },
          purchase_invoice_id: { type: "string", description: "معرف فاتورة الشراء (اختياري)" },
          reference_no: { type: "string", description: "رقم المرجع أو الحوالة (اختياري)" },
          notes: { type: "string", description: "ملاحظات (اختياري)" },
        },
        required: ["amount", "payment_method"],
        additionalProperties: false,
      }),
      execute: async (args) => {
        track("propose_supplier_payment");
        try {
          const supRes = await resolveSupplier(ctx.userClient, ctx.restaurantId, args.supplier_id, args.supplier_query);
          if (!supRes.ok || !supRes.supplier) return supRes.response;
          const supplier = supRes.supplier;

          const method = String(args.payment_method || "").trim().toLowerCase();
          if (!["cash", "bank"].includes(method)) {
            return clarification("يرجى تحديد طريقة السداد: نقداً (cash) أو مصرفياً (bank).");
          }

          const amount = round3(args.amount);
          if (amount <= 0) {
            return dryRunError("INVALID_AMOUNT", "مبلغ السداد يجب أن يكون أكبر من صفر");
          }

          let invoiceId: string | null = null;
          let invoiceNumber: string | null = null;
          if (args.purchase_invoice_id && isUuid(args.purchase_invoice_id)) {
            const { data: invs, error: invErr } = await ctx.userClient
              .from("purchase_invoices")
              .select("id, invoice_number, balance_due, supplier_id")
              .eq("restaurant_id", ctx.restaurantId)
              .eq("id", String(args.purchase_invoice_id).trim())
              .limit(1);
            if (invErr) return dryRunError("DB_ERROR", invErr.message);
            if (!invs || invs.length === 0) {
              return dryRunError("PURCHASE_INVOICE_NOT_FOUND", "فاتورة الشراء غير موجودة");
            }
            const inv = invs[0] as Record<string, unknown>;
            if (String(inv.supplier_id) !== String(supplier.id)) {
              return dryRunError("SUPPLIER_MISMATCH", "فاتورة الشراء المحددة لا تتبع هذا المورد");
            }
            const balanceDue = round3(inv.balance_due);
            if (amount > balanceDue) {
              return dryRunError(
                "OVERPAYMENT_NOT_ALLOWED",
                `مبلغ السداد (${formatLyd(amount)}) يتجاوز المتبقي على الفاتورة (${formatLyd(balanceDue)})`
              );
            }
            invoiceId = String(inv.id);
            invoiceNumber = String(inv.invoice_number || "");
          }

          const paymentDate = parseRequiredDate(args.payment_date, ctx.todayIso);
          const idemKey = generateIdempotencyKey("propose_supplier_payment");

          const rpcParams = {
            p_restaurant_id: ctx.restaurantId,
            p_supplier_id: String(supplier.id),
            p_payment_date: paymentDate,
            p_payment_method: method,
            p_amount: amount,
            p_purchase_invoice_id: invoiceId,
            p_reference_no: String(args.reference_no || "").trim(),
            p_notes: String(args.notes || "").trim(),
            p_idempotency_key: idemKey,
          };

          const summaryAr = `سند سداد للمورد «${supplier.name}» بمبلغ ${formatLyd(amount)} (${method === "bank" ? "مصرفي" : "نقدي"})`;
          return await persistProposal(
            ctx,
            "propose_supplier_payment",
            summaryAr,
            { rpc: "record_supplier_payment", params: rpcParams },
            {
              kind: "supplier_payment",
              supplier_name: supplier.name,
              amount_lyd: amount,
              payment_method: method,
              payment_date: paymentDate,
              invoice_number: invoiceNumber,
              reference_no: rpcParams.p_reference_no,
            },
            idemKey
          );
        } catch (err) {
          return dryRunError("VALIDATION_ERROR", err instanceof Error ? err.message : String(err));
        }
      },
    },

    // ------------------------------------------------------------------------
    // 3. propose_create_supplier -> INSERT INTO public.suppliers
    // ------------------------------------------------------------------------
    propose_create_supplier: {
      description: "إنشاء مقترح لإضافة مورد جديد إلى دليل الموردين.",
      parameters: wrapSchema({
        type: "object",
        properties: {
          code: { type: "string", description: "رمز المورد الفريد (مثال: SUP-010)" },
          name: { type: "string", description: "اسم المورد" },
          phone: { type: "string", description: "رقم الهاتف (اختياري)" },
          email: { type: "string", description: "البريد الإلكتروني (اختياري)" },
          city: { type: "string", description: "المدينة (اختياري)" },
          address: { type: "string", description: "العنوان (اختياري)" },
          tax_no: { type: "string", description: "الرقم الضريبي (اختياري)" },
          payment_terms_days: { type: "integer", description: "مدة السداد بالأيام (الافتراضي 0)" },
          notes: { type: "string", description: "ملاحظات (اختياري)" },
        },
        required: ["code", "name"],
        additionalProperties: false,
      }),
      execute: async (args) => {
        track("propose_create_supplier");
        const code = String(args.code || "").trim().toUpperCase();
        const name = String(args.name || "").trim();
        if (code.length < 1 || code.length > 32) {
          return clarification("يرجى تحديد رمز صالح للمورد (بين 1 و 32 حرفاً).");
        }
        if (name.length < 1 || name.length > 160) {
          return clarification("يرجى تحديد اسم المورد.");
        }
        const terms = Math.max(0, Math.trunc(Number(args.payment_terms_days ?? 0)));

        const { data: existing, error: exErr } = await ctx.userClient
          .from("suppliers")
          .select("id, code, name")
          .eq("restaurant_id", ctx.restaurantId)
          .eq("code", code)
          .limit(1);
        if (exErr) return dryRunError("DB_ERROR", exErr.message);
        if (existing && existing.length > 0) {
          return dryRunError("DUPLICATE_SUPPLIER_CODE", `رمز المورد (${code}) مستخدم مسبقاً`);
        }

        const idemKey = generateIdempotencyKey("propose_create_supplier");
        const row = {
          restaurant_id: ctx.restaurantId,
          code,
          name,
          phone: String(args.phone || "").trim(),
          email: String(args.email || "").trim(),
          city: String(args.city || "").trim(),
          address: String(args.address || "").trim(),
          tax_no: String(args.tax_no || "").trim(),
          payment_terms_days: terms,
          notes: String(args.notes || "").trim(),
          is_active: true,
        };

        return await persistProposal(
          ctx,
          "propose_create_supplier",
          `إضافة مورد جديد: «${name}» (${code})`,
          { table_op: "insert_supplier", row },
          { kind: "create_supplier", ...row },
          idemKey
        );
      },
    },

    // ------------------------------------------------------------------------
    // 4. propose_manual_journal_entry -> ai_post_manual_journal_entry
    // ------------------------------------------------------------------------
    propose_manual_journal_entry: {
      description:
        "إنشاء مقترح قيد يومي يدوي متوازن (المدين = الدائن بدقة 3 خانات عشرية وعلى حسابات فرعية نشطة فقط).",
      parameters: wrapSchema({
        type: "object",
        properties: {
          posting_date: { type: "string", description: "تاريخ القيد YYYY-MM-DD (الافتراضي اليوم)" },
          description: { type: "string", description: "البيان / الوصف العام للقيد" },
          lines: {
            type: "array",
            description: "سطور القيد (سطران على الأقل، كل سطر يحتوي على account_code أو account_id ومبلغ debit أو credit)",
            items: {
              type: "object",
              properties: {
                account_id: { type: "string" },
                account_code: { type: "string" },
                debit: { type: "number" },
                credit: { type: "number" },
                party_type: { type: "string" },
                party_id: { type: "string" },
                memo: { type: "string" },
              },
            },
          },
        },
        required: ["description", "lines"],
        additionalProperties: false,
      }),
      execute: async (args) => {
        track("propose_manual_journal_entry");
        try {
          const postingDate = parseRequiredDate(args.posting_date, ctx.todayIso);
          const description = String(args.description || "").trim();
          if (!description) {
            return clarification("يرجى إدخال وصف/بيان للقيد اليومي.");
          }
          const rawLines = Array.isArray(args.lines) ? args.lines : [];
          if (rawLines.length < 2) {
            return dryRunError("UNBALANCED_JOURNAL_ENTRY", "يجب أن يحتوي القيد اليومي على سطرين على الأقل");
          }

          let totalDebit = 0;
          let totalCredit = 0;
          const normalizedLines: Array<Record<string, unknown>> = [];
          const previewLines: Array<Record<string, unknown>> = [];

          for (let i = 0; i < rawLines.length; i++) {
            const line = rawLines[i] as Record<string, unknown>;
            const rawDebit = Number(line.debit ?? 0);
            const rawCredit = Number(line.credit ?? 0);

            if (!Number.isFinite(rawDebit) || !Number.isFinite(rawCredit) || rawDebit < 0 || rawCredit < 0) {
              return dryRunError("NEGATIVE_AMOUNT_FORBIDDEN", `لا يُسمح بقيم سالبة أو غير صالحة في السطر رقم ${i + 1}`);
            }
            if (!hasMax3Decimals(rawDebit) || !hasMax3Decimals(rawCredit)) {
              return dryRunError("INVALID_PRECISION", `المبالغ في السطر ${i + 1} يجب ألا تتجاوز 3 خانات عشرية`);
            }
            const debit = round3(rawDebit);
            const credit = round3(rawCredit);
            if ((debit > 0 && credit > 0) || (debit === 0 && credit === 0)) {
              return dryRunError(
                "INVALID_LINE_AMOUNTS",
                `السطر رقم ${i + 1} يجب أن يحتوي على مبلغ مدين أو دائن فقط وبقيمة أكبر من صفر`
              );
            }

            const acctId = String(line.account_id || "").trim();
            const acctCode = String(line.account_code || "").trim();
            if (!acctId && !acctCode) {
              return clarification(`يرجى تحديد رمز الحساب في السطر رقم ${i + 1}.`);
            }

            let q = ctx.userClient
              .from("chart_of_accounts")
              .select("id, code, name_ar, account_type, is_group, is_active, is_system, system_key")
              .eq("restaurant_id", ctx.restaurantId);
            q = acctId && isUuid(acctId) ? q.eq("id", acctId) : q.eq("code", acctCode);
            const { data: accts, error: acctErr } = await q.limit(1);
            if (acctErr) return dryRunError("DB_ERROR", acctErr.message);
            if (!accts || accts.length === 0) {
              return dryRunError("INVALID_ACCOUNT", `الحساب (${acctCode || acctId}) غير موجود في دليل الحسابات`);
            }
            const acct = accts[0] as Record<string, unknown>;
            if (acct.is_active === false) {
              return dryRunError("INACTIVE_ACCOUNT", `الحساب (${acct.code} — ${acct.name_ar}) غير نشط`);
            }
            if (acct.is_group === true) {
              return dryRunError("GROUP_ACCOUNT_POSTING_FORBIDDEN", `لا يمكن الترحيل على حساب تجميعي (${acct.code} — ${acct.name_ar})`);
            }
            const sysKey = String(acct.system_key || "");
            if (acct.is_system === true && (sysKey === "INVENTORY" || sysKey === "COGS")) {
              return dryRunError(
                "SYSTEM_CONTROL_ACCOUNT_PROTECTED",
                `لا يُسمح بالترحيل اليدوي المباشر على حساب نظام مخزني (${acct.code} — ${acct.name_ar})`
              );
            }

            totalDebit = round3(totalDebit + debit);
            totalCredit = round3(totalCredit + credit);

            normalizedLines.push({
              account_id: String(acct.id),
              account_code: String(acct.code),
              debit,
              credit,
              party_type: String(line.party_type || "").trim() || null,
              party_id: String(line.party_id || "").trim() || null,
              memo: String(line.memo || "").trim(),
            });
            previewLines.push({
              account_code: acct.code,
              account_name_ar: acct.name_ar,
              debit,
              credit,
              memo: String(line.memo || "").trim(),
            });
          }

          if (totalDebit <= 0 || Math.abs(totalDebit - totalCredit) > 1e-9) {
            return dryRunError(
              "UNBALANCED_JOURNAL_ENTRY",
              `القيد اليدوي غير متوازن (إجمالي المدين: ${formatLyd(totalDebit)} ≠ إجمالي الدائن: ${formatLyd(totalCredit)})`
            );
          }

          const idemKey = generateIdempotencyKey("propose_manual_journal_entry");
          const rpcParams = {
            p_restaurant_id: ctx.restaurantId,
            p_posting_date: postingDate,
            p_description: description,
            p_lines: normalizedLines,
            p_idempotency_key: idemKey,
          };

          const summaryAr = `ترحيل قيد يومي يدوي: «${description}» بإجمالي ${formatLyd(totalDebit)} (${normalizedLines.length} سطور متوازنة)`;
          return await persistProposal(
            ctx,
            "propose_manual_journal_entry",
            summaryAr,
            { rpc: "ai_post_manual_journal_entry", params: rpcParams },
            {
              kind: "manual_journal_entry",
              posting_date: postingDate,
              description,
              lines: previewLines,
              total_debit_lyd: totalDebit,
              total_credit_lyd: totalCredit,
              balanced: true,
            },
            idemKey
          );
        } catch (err) {
          return dryRunError("VALIDATION_ERROR", err instanceof Error ? err.message : String(err));
        }
      },
    },

    // ------------------------------------------------------------------------
    // 5. propose_create_coa_account -> ai_create_chart_account
    // ------------------------------------------------------------------------
    propose_create_coa_account: {
      description: "إنشاء مقترح لإضافة حساب جديد إلى دليل الحسابات (شجرة الحسابات).",
      parameters: wrapSchema({
        type: "object",
        properties: {
          code: { type: "string", description: "رمز الحساب (مثال: 5240)" },
          name_ar: { type: "string", description: "الاسم العربي للحساب" },
          account_type: {
            type: "string",
            enum: ["asset", "liability", "equity", "revenue", "expense"],
            description: "نوع الحساب",
          },
          parent_code: { type: "string", description: "رمز الحساب الأب التجميعي (اختياري)" },
          is_group: { type: "boolean", description: "هل هو حساب تجميعي (الافتراضي false)" },
        },
        required: ["code", "name_ar", "account_type"],
        additionalProperties: false,
      }),
      execute: async (args) => {
        track("propose_create_coa_account");
        const code = String(args.code || "").trim();
        const nameAr = String(args.name_ar || "").trim();
        const accountType = String(args.account_type || "").trim().toLowerCase();
        const parentCode = String(args.parent_code || "").trim() || null;
        const isGroup = Boolean(args.is_group);

        if (!code || code.length > 30 || !ACCOUNT_CODE_REGEX.test(code)) {
          return dryRunError("INVALID_ACCOUNT_CODE", `رمز الحساب (${code}) غير صالح`);
        }
        if (!nameAr || nameAr.length > 160) {
          return dryRunError("INVALID_ACCOUNT_NAME", "اسم الحساب العربي مطلوب");
        }
        if (!["asset", "liability", "equity", "revenue", "expense"].includes(accountType)) {
          return dryRunError("INVALID_ACCOUNT_TYPE", `نوع الحساب (${accountType}) غير صالح`);
        }

        const { data: dup, error: dupErr } = await ctx.userClient
          .from("chart_of_accounts")
          .select("id")
          .eq("restaurant_id", ctx.restaurantId)
          .eq("code", code)
          .limit(1);
        if (dupErr) return dryRunError("DB_ERROR", dupErr.message);
        if (dup && dup.length > 0) {
          return dryRunError("DUPLICATE_ACCOUNT_CODE", `رمز الحساب (${code}) موجود مسبقاً`);
        }

        let parentName: string | null = null;
        if (parentCode) {
          const { data: parents, error: pErr } = await ctx.userClient
            .from("chart_of_accounts")
            .select("id, name_ar, is_group, account_type")
            .eq("restaurant_id", ctx.restaurantId)
            .eq("code", parentCode)
            .limit(1);
          if (pErr) return dryRunError("DB_ERROR", pErr.message);
          if (!parents || parents.length === 0) {
            return dryRunError("COA_PARENT_NOT_FOUND", `الحساب الأب (${parentCode}) غير موجود`);
          }
          const parent = parents[0] as Record<string, unknown>;
          if (parent.is_group !== true) {
            return dryRunError("COA_PARENT_NOT_GROUP", `الحساب الأب (${parentCode}) ليس حساباً تجميعياً`);
          }
          if (String(parent.account_type) !== accountType) {
            return dryRunError("COA_PARENT_TYPE_MISMATCH", `نوع الحساب لا يطابق نوع الحساب الأب (${parent.account_type})`);
          }
          parentName = String(parent.name_ar || parentCode);
        }

        const normalBalance = accountType === "asset" || accountType === "expense" ? "debit" : "credit";
        const idemKey = generateIdempotencyKey("propose_create_coa_account");

        const rpcParams = {
          p_restaurant_id: ctx.restaurantId,
          p_code: code,
          p_name_ar: nameAr,
          p_account_type: accountType,
          p_parent_code: parentCode,
          p_is_group: isGroup,
        };

        return await persistProposal(
          ctx,
          "propose_create_coa_account",
          `إنشاء حساب جديد في دليل الحسابات: ${code} — ${nameAr} (${accountType})`,
          { rpc: "ai_create_chart_account", params: rpcParams },
          {
            kind: "create_coa_account",
            code,
            name_ar: nameAr,
            account_type: accountType,
            normal_balance: normalBalance,
            parent_code: parentCode,
            parent_name_ar: parentName,
            is_group: isGroup,
          },
          idemKey
        );
      },
    },

    // ------------------------------------------------------------------------
    // 6. propose_operating_expense -> post_operating_expense
    // ------------------------------------------------------------------------
    propose_operating_expense: {
      description: "إنشاء مقترح لتسجيل مصروف تشغيلي وترحيله محاسبياً.",
      parameters: wrapSchema({
        type: "object",
        properties: {
          category: { type: "string", description: "فئة المصروف (مثل إيجار، كهرباء، تغليف، إعلانات)" },
          amount: { type: "number", description: "مبلغ المصروف بالدينار الليبي" },
          payment_method: { type: "string", enum: ["cash", "bank"], description: "طريقة الصرف (الافتراضي cash)" },
          expense_date: { type: "string", description: "تاريخ المصروف YYYY-MM-DD (الافتراضي اليوم)" },
          account_system_key: {
            type: "string",
            enum: ["OPEX_GENERAL", "OPEX_PACKAGING", "OPEX_MARKETING"],
            description: "حساب المصروف المحاسبي (الافتراضي OPEX_GENERAL)",
          },
          note: { type: "string", description: "ملاحظات تفصيلية (اختياري)" },
        },
        required: ["category", "amount"],
        additionalProperties: false,
      }),
      execute: async (args) => {
        track("propose_operating_expense");
        try {
          const category = String(args.category || "").trim();
          if (!category) return clarification("يرجى تحديد فئة/بند المصروف التشغيلي.");
          const amount = round3(args.amount);
          if (amount <= 0) return dryRunError("INVALID_AMOUNT", "مبلغ المصروف يجب أن يكون أكبر من صفر");

          const method = String(args.payment_method || "cash").trim().toLowerCase();
          if (!["cash", "bank"].includes(method)) {
            return dryRunError("INVALID_PAYMENT_METHOD", "طريقة الصرف يجب أن تكون cash أو bank");
          }

          const acctKey = String(args.account_system_key || "OPEX_GENERAL").trim().toUpperCase();
          if (!["OPEX_GENERAL", "OPEX_PACKAGING", "OPEX_MARKETING"].includes(acctKey)) {
            return dryRunError("INVALID_EXPENSE_ACCOUNT", "حساب المصروف يجب أن يكون OPEX_GENERAL أو OPEX_PACKAGING أو OPEX_MARKETING");
          }

          const expenseDate = parseRequiredDate(args.expense_date, ctx.todayIso);
          const idemKey = generateIdempotencyKey("propose_operating_expense");

          const rpcParams = {
            p_restaurant_id: ctx.restaurantId,
            p_category: category,
            p_amount: amount,
            p_payment_method: method,
            p_expense_date: expenseDate,
            p_account_system_key: acctKey,
            p_note: String(args.note || "").trim(),
            p_idempotency_key: idemKey,
          };

          return await persistProposal(
            ctx,
            "propose_operating_expense",
            `ترحيل مصروف تشغيلي (${category}) بمبلغ ${formatLyd(amount)} — ${method === "bank" ? "مصرفي" : "نقدي"}`,
            { rpc: "post_operating_expense", params: rpcParams },
            {
              kind: "operating_expense",
              category,
              amount_lyd: amount,
              payment_method: method,
              account_system_key: acctKey,
              expense_date: expenseDate,
              note: rpcParams.p_note,
            },
            idemKey
          );
        } catch (err) {
          return dryRunError("VALIDATION_ERROR", err instanceof Error ? err.message : String(err));
        }
      },
    },

    // ------------------------------------------------------------------------
    // 7. propose_owner_equity -> post_owner_equity_transaction (owner ONLY)
    // ------------------------------------------------------------------------
    propose_owner_equity: {
      description: "إنشاء مقترح لمسحوبات المالك أو ضخ رأس مال إضافي (مقتصر على المالك فقط).",
      parameters: wrapSchema({
        type: "object",
        properties: {
          type: { type: "string", enum: ["drawing", "capital"], description: "نوع الحركة: مسحوبات (drawing) أو ضخ رأس مال (capital)" },
          amount: { type: "number", description: "المبلغ بالدينار الليبي" },
          treasury_account_code: { type: "string", description: "رمز حساب الصندوق أو المصرف (1110 أو 112x)" },
          tx_date: { type: "string", description: "تاريخ الحركة YYYY-MM-DD (الافتراضي اليوم)" },
          note: { type: "string", description: "بيان الحركة (اختياري)" },
        },
        required: ["type", "amount"],
        additionalProperties: false,
      }),
      execute: async (args) => {
        track("propose_owner_equity");
        try {
          if (ctx.actorRole !== "owner") {
            return dryRunError("FORBIDDEN", "مسحوبات المالك وضخ رأس المال مقتصرة على المالك (owner) فقط");
          }
          const txType = String(args.type || "").trim().toLowerCase();
          if (!["drawing", "capital"].includes(txType)) {
            return clarification("يرجى تحديد نوع الحركة: مسحوبات مالك (drawing) أو ضخ رأس مال (capital).");
          }
          const amount = round3(args.amount);
          if (amount <= 0) return dryRunError("INVALID_AMOUNT", "المبلغ يجب أن يكون أكبر من صفر");

          const treasuryRes = await verifyTreasuryAccount(ctx.userClient, ctx.restaurantId, args.treasury_account_code);
          if (!treasuryRes.ok || !treasuryRes.code) return treasuryRes.response;

          const txDate = parseRequiredDate(args.tx_date, ctx.todayIso);
          const idemKey = generateIdempotencyKey("propose_owner_equity");

          const rpcParams = {
            p_restaurant_id: ctx.restaurantId,
            p_type: txType,
            p_amount: amount,
            p_treasury_account_code: treasuryRes.code,
            p_tx_date: txDate,
            p_note: String(args.note || "").trim(),
            p_idempotency_key: idemKey,
          };

          const label = txType === "drawing" ? "مسحوبات شخصية للمالك" : "ضخ رأس مال إضافي";
          return await persistProposal(
            ctx,
            "propose_owner_equity",
            `${label} بمبلغ ${formatLyd(amount)} عبر الحساب ${treasuryRes.code} (${treasuryRes.name_ar})`,
            { rpc: "post_owner_equity_transaction", owner_only: true, params: rpcParams },
            {
              kind: "owner_equity",
              type: txType,
              type_label_ar: label,
              amount_lyd: amount,
              treasury_account_code: treasuryRes.code,
              treasury_account_name_ar: treasuryRes.name_ar,
              tx_date: txDate,
              note: rpcParams.p_note,
            },
            idemKey
          );
        } catch (err) {
          return dryRunError("VALIDATION_ERROR", err instanceof Error ? err.message : String(err));
        }
      },
    },

    // ------------------------------------------------------------------------
    // 8. propose_opening_balances -> post_opening_balances
    // ------------------------------------------------------------------------
    propose_opening_balances: {
      description: "إنشاء مقترح لقيد الأرصدة الافتتاحية (الصندوق، المصرف، وبضاعة أول المدة IAS 2).",
      parameters: wrapSchema({
        type: "object",
        properties: {
          posting_date: { type: "string", description: "تاريخ القيد الافتتاحي YYYY-MM-DD" },
          cash_amount: { type: "number", description: "الرصيد الافتتاحي للصندوق (الافتراضي 0)" },
          bank_amount: { type: "number", description: "الرصيد الافتتاحي للمصرف (الافتراضي 0)" },
          inventory_lines: {
            type: "array",
            description: "سطور بضاعة أول المدة (اختياري)",
            items: {
              type: "object",
              properties: {
                variant_id: { type: "string" },
                sku: { type: "string" },
                variant_query: { type: "string" },
                qty: { type: "integer" },
                unit_cost: { type: "number" },
              },
              required: ["qty", "unit_cost"],
            },
          },
          description: { type: "string", description: "وصف القيد (اختياري)" },
        },
        additionalProperties: false,
      }),
      execute: async (args) => {
        track("propose_opening_balances");
        try {
          const postingDate = parseRequiredDate(args.posting_date, ctx.todayIso);
          const cashAmount = round3(args.cash_amount ?? 0);
          const bankAmount = round3(args.bank_amount ?? 0);
          if (cashAmount < 0 || bankAmount < 0) {
            return dryRunError("INVALID_AMOUNT", "لا يمكن أن يكون رصيد الصندوق أو المصرف سالباً");
          }

          const rawInvLines = Array.isArray(args.inventory_lines) ? args.inventory_lines : [];
          const resolvedInvLines: Array<Record<string, unknown>> = [];
          const previewInvLines: Array<Record<string, unknown>> = [];
          let invTotal = 0;

          for (let i = 0; i < rawInvLines.length; i++) {
            const line = rawInvLines[i] as Record<string, unknown>;
            const qty = Math.trunc(Number(line.qty));
            const unitCost = round4(line.unit_cost);
            if (!Number.isFinite(qty) || qty <= 0 || !Number.isFinite(unitCost) || unitCost < 0) {
              return dryRunError("INVALID_OPENING_LINE", `سطر المخزون الافتتاحي رقم ${i + 1} غير صالح`);
            }
            const varRes = await resolveVariant(
              ctx.userClient,
              ctx.restaurantId,
              line.variant_id,
              line.sku || line.variant_query
            );
            if (!varRes.ok || !varRes.variant) return varRes.response;
            const v = varRes.variant;
            const lineVal = round3(qty * unitCost);
            invTotal = round3(invTotal + lineVal);
            resolvedInvLines.push({ variant_id: String(v.id), qty, unit_cost: unitCost });
            previewInvLines.push({ sku: v.sku, qty, unit_cost: unitCost, total_lyd: lineVal });
          }

          const totalEquity = round3(cashAmount + bankAmount + invTotal);
          if (totalEquity <= 0) {
            return dryRunError("EMPTY_OPENING_BALANCE", "يجب إدخال رصيد افتتاحي موجب واحد على الأقل (صندوق أو مصرف أو مخزون)");
          }

          const description = String(args.description || "قيد الأرصدة الافتتاحية وبضاعة أول المدة").trim();
          const idemKey = generateIdempotencyKey("propose_opening_balances");

          const rpcParams = {
            p_restaurant_id: ctx.restaurantId,
            p_posting_date: postingDate,
            p_cash_amount: cashAmount,
            p_bank_amount: bankAmount,
            p_inventory_lines: resolvedInvLines,
            p_description: description,
            p_idempotency_key: idemKey,
          };

          return await persistProposal(
            ctx,
            "propose_opening_balances",
            `قيد أرصدة افتتاحية بتاريخ ${postingDate} بإجمالي رأس مال ${formatLyd(totalEquity)}`,
            { rpc: "post_opening_balances", params: rpcParams },
            {
              kind: "opening_balances",
              posting_date: postingDate,
              cash_lyd: cashAmount,
              bank_lyd: bankAmount,
              inventory_lyd: invTotal,
              total_equity_lyd: totalEquity,
              inventory_lines: previewInvLines,
            },
            idemKey
          );
        } catch (err) {
          return dryRunError("VALIDATION_ERROR", err instanceof Error ? err.message : String(err));
        }
      },
    },

    // ------------------------------------------------------------------------
    // 9. propose_inventory_adjustment -> post_inventory_adjustment
    // ------------------------------------------------------------------------
    propose_inventory_adjustment: {
      description: "إنشاء مقترح لتسوية جرد مخزني لصنف محدد بعد الجرد الفعلي.",
      parameters: wrapSchema({
        type: "object",
        properties: {
          variant_id: { type: "string" },
          sku: { type: "string", description: "رمز SKU للصنف" },
          variant_query: { type: "string", description: "اسم الصنف أو الباركود" },
          counted_qty: { type: "integer", description: "الكمية الفعلية المجرودة (>= 0)" },
          adjustment_date: { type: "string", description: "تاريخ التسوية YYYY-MM-DD (الافتراضي اليوم)" },
          reason: { type: "string", description: "سبب التسوية (جرد دوري، تالف، عجز، زيادة)" },
        },
        required: ["counted_qty", "reason"],
        additionalProperties: false,
      }),
      execute: async (args) => {
        track("propose_inventory_adjustment");
        try {
          const countedQty = Math.trunc(Number(args.counted_qty));
          if (!Number.isFinite(countedQty) || countedQty < 0) {
            return dryRunError("INVALID_QTY", "الكمية المجرودة يجب أن تكون صفراً أو أكبر");
          }
          const reason = String(args.reason || "").trim();
          if (!reason) return clarification("يرجى توضيح سبب تسوية الجرد.");

          const varRes = await resolveVariant(
            ctx.userClient,
            ctx.restaurantId,
            args.variant_id,
            args.sku || args.variant_query
          );
          if (!varRes.ok || !varRes.variant) return varRes.response;
          const v = varRes.variant;

          if (v.is_dynamic === true) {
            return dryRunError("DYNAMIC_VARIANT_FORBIDDEN", "لا يمكن إجراء تسوية جرد على صنف ديناميكي غير مخزني");
          }

          const currentQty = Math.trunc(Number(v.stock_qty ?? 0));
          const delta = countedQty - currentQty;
          if (delta === 0) {
            return dryRunError("NO_VARIANCE", `لا يوجد فرق بين الرصيد الدفتري (${currentQty}) والجرد الفعلي (${countedQty})`);
          }

          const avgCost = round4(v.moving_avg_cost ?? v.cost_price ?? 0);
          const costImpact = round3(Math.abs(delta) * avgCost);
          const adjDate = parseRequiredDate(args.adjustment_date, ctx.todayIso);
          const idemKey = generateIdempotencyKey("propose_inventory_adjustment");

          const rpcParams = {
            p_restaurant_id: ctx.restaurantId,
            p_variant_id: String(v.id),
            p_counted_qty: countedQty,
            p_adjustment_date: adjDate,
            p_reason: reason,
            p_idempotency_key: idemKey,
          };

          const dirLabel = delta > 0 ? `زيادة (+${delta})` : `عجز (${delta})`;
          return await persistProposal(
            ctx,
            "propose_inventory_adjustment",
            `تسوية جرد للصنف ${v.sku}: من ${currentQty} إلى ${countedQty} (${dirLabel}) — الأثر المالي ${formatLyd(costImpact)}`,
            { rpc: "post_inventory_adjustment", params: rpcParams },
            {
              kind: "inventory_adjustment",
              sku: v.sku,
              size: v.size,
              color: v.color,
              book_qty: currentQty,
              counted_qty: countedQty,
              qty_delta: delta,
              moving_avg_cost: avgCost,
              cost_impact_lyd: costImpact,
              adjustment_date: adjDate,
              reason,
            },
            idemKey
          );
        } catch (err) {
          return dryRunError("VALIDATION_ERROR", err instanceof Error ? err.message : String(err));
        }
      },
    },

    // ------------------------------------------------------------------------
    // 10a. propose_customer_deposit -> record_customer_deposit_accounting
    // ------------------------------------------------------------------------
    propose_customer_deposit: {
      description: "إنشاء مقترح لتسجيل عربون زبون على طلب مفتوح (حساب 2120).",
      parameters: wrapSchema({
        type: "object",
        properties: {
          order_id: { type: "string" },
          order_query: { type: "string", description: "رقم الفاتورة أو كود التتبع أو اسم العميلة" },
          amount: { type: "number", description: "مبلغ العربون بالدينار الليبي" },
          treasury_account_code: { type: "string", description: "رمز حساب الخزينة/المصرف (1110 أو 112x)" },
          deposit_date: { type: "string", description: "تاريخ العربون YYYY-MM-DD (الافتراضي اليوم)" },
          note: { type: "string", description: "ملاحظات (اختياري)" },
        },
        required: ["amount"],
        additionalProperties: false,
      }),
      execute: async (args) => {
        track("propose_customer_deposit");
        try {
          const ordRes = await resolveOrder(ctx.userClient, ctx.restaurantId, args.order_id, args.order_query);
          if (!ordRes.ok || !ordRes.order) return ordRes.response;
          const ord = ordRes.order;

          const status = String(ord.status || "");
          if (["cancelled", "delivery_failed", "failed_delivery", "delivered", "completed"].includes(status)) {
            return dryRunError("ORDER_CLOSED", `لا يمكن تسجيل عربون لطلب بحالة (${status})`);
          }
          if (ord.sales_journal_entry_id) {
            return dryRunError("ORDER_ALREADY_POSTED", "الطلب مرحّل محاسبياً بالفعل");
          }

          const amount = round3(args.amount);
          if (amount <= 0) return dryRunError("INVALID_AMOUNT", "مبلغ العربون يجب أن يكون أكبر من صفر");

          const currentDeposit = round3(ord.deposit_paid ?? 0);
          const totalAmount = round3(ord.total_amount ?? 0);
          if (round3(currentDeposit + amount) > totalAmount) {
            return dryRunError(
              "DEPOSIT_EXCEEDS_TOTAL",
              `إجمالي العربون (${formatLyd(currentDeposit + amount)}) يتجاوز قيمة الطلب (${formatLyd(totalAmount)})`
            );
          }

          const treasuryRes = await verifyTreasuryAccount(ctx.userClient, ctx.restaurantId, args.treasury_account_code);
          if (!treasuryRes.ok || !treasuryRes.code) return treasuryRes.response;

          const depositDate = parseRequiredDate(args.deposit_date, ctx.todayIso);
          const idemKey = generateIdempotencyKey("propose_customer_deposit");

          const rpcParams = {
            p_restaurant_id: ctx.restaurantId,
            p_order_id: String(ord.id),
            p_amount: amount,
            p_treasury_account_code: treasuryRes.code,
            p_deposit_date: depositDate,
            p_note: String(args.note || "").trim(),
            p_idempotency_key: idemKey,
          };

          return await persistProposal(
            ctx,
            "propose_customer_deposit",
            `تسجيل عربون بمبلغ ${formatLyd(amount)} للطلب #${ord.display_number || ord.invoice_number} (${ord.customer_name})`,
            { rpc: "record_customer_deposit_accounting", params: rpcParams },
            {
              kind: "customer_deposit",
              order_display_number: ord.display_number,
              customer_name: ord.customer_name,
              order_total_lyd: totalAmount,
              previous_deposit_lyd: currentDeposit,
              deposit_amount_lyd: amount,
              new_deposit_total_lyd: round3(currentDeposit + amount),
              treasury_account_code: treasuryRes.code,
              deposit_date: depositDate,
            },
            idemKey
          );
        } catch (err) {
          return dryRunError("VALIDATION_ERROR", err instanceof Error ? err.message : String(err));
        }
      },
    },

    // ------------------------------------------------------------------------
    // 10b. propose_refund_deposit -> refund_customer_deposit_accounting
    // ------------------------------------------------------------------------
    propose_refund_deposit: {
      description: "إنشاء مقترح لرد عربون زبون مسجّل على طلب غير مرحّل أو فشل توصيله.",
      parameters: wrapSchema({
        type: "object",
        properties: {
          order_id: { type: "string" },
          order_query: { type: "string", description: "رقم الفاتورة أو كود التتبع أو اسم العميلة" },
          treasury_account_code: { type: "string", description: "رمز حساب الخزينة/المصرف (1110 أو 112x)" },
          refund_date: { type: "string", description: "تاريخ رد العربون YYYY-MM-DD (الافتراضي اليوم)" },
          reason: { type: "string", description: "سبب رد العربون" },
        },
        required: ["reason"],
        additionalProperties: false,
      }),
      execute: async (args) => {
        track("propose_refund_deposit");
        try {
          const ordRes = await resolveOrder(ctx.userClient, ctx.restaurantId, args.order_id, args.order_query);
          if (!ordRes.ok || !ordRes.order) return ordRes.response;
          const ord = ordRes.order;

          const depositAmt = round3(ord.deposit_paid ?? 0);
          if (depositAmt <= 0) {
            return dryRunError("NO_DEPOSIT", "لا يوجد عربون مسجّل على هذا الطلب");
          }
          const status = String(ord.status || "");
          if (ord.sales_journal_entry_id && !["delivery_failed", "failed_delivery"].includes(status)) {
            return dryRunError("ORDER_ALREADY_POSTED", "الطلب مرحّل محاسبياً — استخدم أداة المرتجعات بدلاً من رد العربون");
          }

          const treasuryRes = await verifyTreasuryAccount(ctx.userClient, ctx.restaurantId, args.treasury_account_code);
          if (!treasuryRes.ok || !treasuryRes.code) return treasuryRes.response;

          const refundDate = parseRequiredDate(args.refund_date, ctx.todayIso);
          const idemKey = generateIdempotencyKey("propose_refund_deposit");

          const rpcParams = {
            p_restaurant_id: ctx.restaurantId,
            p_order_id: String(ord.id),
            p_treasury_account_code: treasuryRes.code,
            p_refund_date: refundDate,
            p_reason: String(args.reason || "").trim(),
            p_idempotency_key: idemKey,
          };

          return await persistProposal(
            ctx,
            "propose_refund_deposit",
            `رد عربون بمبلغ ${formatLyd(depositAmt)} للطلب #${ord.display_number || ord.invoice_number} (${ord.customer_name})`,
            { rpc: "refund_customer_deposit_accounting", params: rpcParams },
            {
              kind: "refund_deposit",
              order_display_number: ord.display_number,
              customer_name: ord.customer_name,
              refund_amount_lyd: depositAmt,
              treasury_account_code: treasuryRes.code,
              refund_date: refundDate,
              reason: rpcParams.p_reason,
            },
            idemKey
          );
        } catch (err) {
          return dryRunError("VALIDATION_ERROR", err instanceof Error ? err.message : String(err));
        }
      },
    },

    // ------------------------------------------------------------------------
    // 11. propose_order_sale_posting -> post_order_sale_accounting
    // ------------------------------------------------------------------------
    propose_order_sale_posting: {
      description: "إنشاء مقترح لترحيل فاتورة مبيعات طلب محاسبياً (إيرادات + تكلفة بضاعة مباعة COGS).",
      parameters: wrapSchema({
        type: "object",
        properties: {
          order_id: { type: "string" },
          order_query: { type: "string", description: "رقم الفاتورة أو كود التتبع أو اسم العميلة" },
          posting_date: { type: "string", description: "تاريخ الترحيل YYYY-MM-DD (اختياري)" },
          collection_channel: {
            type: "string",
            enum: ["cash", "bank", "cod", "ar"],
            description: "قناة التحصيل (اختياري؛ الافتراضي حسب طريقة دفع الطلب)",
          },
        },
        additionalProperties: false,
      }),
      execute: async (args) => {
        track("propose_order_sale_posting");
        try {
          const ordRes = await resolveOrder(ctx.userClient, ctx.restaurantId, args.order_id, args.order_query);
          if (!ordRes.ok || !ordRes.order) return ordRes.response;
          const ord = ordRes.order;

          if (ord.sales_journal_entry_id) {
            return dryRunError("ORDER_ALREADY_POSTED", `الطلب #${ord.display_number} مرحّل محاسبياً مسبقاً`);
          }
          const status = String(ord.status || "");
          if (status === "cancelled" || status === "delivery_failed" || status === "failed_delivery") {
            return dryRunError("CANNOT_POST_CLOSED_ORDER", `لا يمكن ترحيل فاتورة مبيعات لطلب بحالة (${status})`);
          }
          if (round3(ord.deposit_paid ?? 0) > 0 && !ord.deposit_journal_entry_id) {
            return dryRunError("UNPOSTED_DEPOSIT_ERROR", "الطلب يحتوي على عربون غير مرحّل محاسبياً بعد");
          }

          const postingDate = parseOptionalDate(args.posting_date);
          const channel = args.collection_channel ? String(args.collection_channel).trim().toLowerCase() : null;
          const idemKey = generateIdempotencyKey("propose_order_sale_posting");

          const rpcParams = {
            p_order_id: String(ord.id),
            p_posting_date: postingDate,
            p_collection_channel: channel,
          };

          const totalLyd = round3(ord.total_amount ?? 0);
          return await persistProposal(
            ctx,
            "propose_order_sale_posting",
            `ترحيل فاتورة مبيعات الطلب #${ord.display_number || ord.invoice_number} (${ord.customer_name}) بمبلغ ${formatLyd(totalLyd)}`,
            { rpc: "post_order_sale_accounting", params: rpcParams },
            {
              kind: "order_sale_posting",
              order_display_number: ord.display_number,
              customer_name: ord.customer_name,
              total_amount_lyd: totalLyd,
              deposit_paid_lyd: round3(ord.deposit_paid ?? 0),
              collection_channel: channel || ord.payment_method || "cod",
              posting_date: postingDate || ord.service_date || ctx.todayIso,
            },
            idemKey
          );
        } catch (err) {
          return dryRunError("VALIDATION_ERROR", err instanceof Error ? err.message : String(err));
        }
      },
    },

    // ------------------------------------------------------------------------
    // 12. propose_return_or_exchange -> post_return_or_exchange_accounting
    // ------------------------------------------------------------------------
    propose_return_or_exchange: {
      description: "إنشاء مقترح لإرجاع أو استبدال صنف من طلب مرحّل (إشعار دائن + عكس COGS).",
      parameters: wrapSchema({
        type: "object",
        properties: {
          order_item_id: { type: "string", description: "معرف سطر الطلب UUID (إن عُرف)" },
          order_id: { type: "string", description: "معرف الطلب (في حال البحث عن السطر)" },
          order_query: { type: "string", description: "رقم الطلب أو اسم العميلة" },
          item_sku: { type: "string", description: "رمز SKU للصنف المراد إرجاعه (عند البحث عبر الطلب)" },
          mode: { type: "string", enum: ["return", "exchange"], description: "نوع العملية: إرجاع (return) أو استبدال (exchange)" },
          qty: { type: "integer", description: "الكمية المراد إرجاعها أو استبدالها" },
          restock: { type: "boolean", description: "إعادة الصنف للمخزون (الافتراضي true)" },
          exchange_variant_id: { type: "string", description: "معرف الصنف البديل في حالة الاستبدال" },
          exchange_sku: { type: "string", description: "رمز SKU للصنف البديل في حالة الاستبدال" },
          refund_method: { type: "string", enum: ["cash", "bank"], description: "طريقة رد الفرق المالي (الافتراضي cash)" },
          reason: { type: "string", description: "سبب الإرجاع أو الاستبدال" },
          posting_date: { type: "string", description: "تاريخ الترحيل YYYY-MM-DD (اختياري)" },
        },
        required: ["mode", "qty", "reason"],
        additionalProperties: false,
      }),
      execute: async (args) => {
        track("propose_return_or_exchange");
        try {
          const mode = String(args.mode || "").trim().toLowerCase();
          if (!["return", "exchange"].includes(mode)) {
            return dryRunError("INVALID_MODE", "نوع العملية يجب أن يكون return أو exchange");
          }
          const qty = Math.trunc(Number(args.qty));
          if (!Number.isFinite(qty) || qty <= 0) {
            return dryRunError("INVALID_QTY", "الكمية يجب أن تكون أكبر من صفر");
          }
          const refundMethod = String(args.refund_method || "cash").trim().toLowerCase();
          if (!["cash", "bank"].includes(refundMethod)) {
            return dryRunError("INVALID_REFUND_METHOD", "طريقة رد المبلغ يجب أن تكون cash أو bank");
          }

          let orderItem: Record<string, unknown> | null = null;
          if (args.order_item_id && isUuid(args.order_item_id)) {
            const { data, error } = await ctx.userClient
              .from("order_items")
              .select("id, order_id, variant_id, sku, dish_name, variant_label, quantity, returned_qty, unit_price")
              .eq("restaurant_id", ctx.restaurantId)
              .eq("id", String(args.order_item_id).trim())
              .limit(1);
            if (error) return dryRunError("DB_ERROR", error.message);
            if (data && data.length > 0) orderItem = data[0] as Record<string, unknown>;
          } else {
            const ordRes = await resolveOrder(ctx.userClient, ctx.restaurantId, args.order_id, args.order_query);
            if (!ordRes.ok || !ordRes.order) return ordRes.response;
            const { data: items, error: itemsErr } = await ctx.userClient
              .from("order_items")
              .select("id, order_id, variant_id, sku, dish_name, variant_label, quantity, returned_qty, unit_price")
              .eq("restaurant_id", ctx.restaurantId)
              .eq("order_id", String(ordRes.order.id))
              .limit(50);
            if (itemsErr) return dryRunError("DB_ERROR", itemsErr.message);
            const list = (items ?? []) as Array<Record<string, unknown>>;
            const skuFilter = sanitizeSearchTerm(args.item_sku).toLowerCase();
            const matched = skuFilter
              ? list.filter((it) => String(it.sku || "").toLowerCase().includes(skuFilter))
              : list;
            if (matched.length === 0) {
              return clarification("لم يتم العثور على الصنف المطلوب داخل هذا الطلب.");
            }
            if (matched.length > 1) {
              return clarification(
                "يحتوي الطلب على أكثر من صنف. يرجى تحديد رمز SKU للصنف المراد إرجاعه/استبداله:",
                matched.map((it) => ({
                  order_item_id: it.id,
                  sku: it.sku,
                  name: it.dish_name,
                  qty: it.quantity,
                  returned_qty: it.returned_qty,
                }))
              );
            }
            orderItem = matched[0];
          }

          if (!orderItem) {
            return dryRunError("ORDER_ITEM_NOT_FOUND", "سطر الطلب غير موجود");
          }

          const remaining = Math.trunc(Number(orderItem.quantity ?? 0)) - Math.trunc(Number(orderItem.returned_qty ?? 0));
          if (qty > remaining) {
            return dryRunError("EXCEEDS_RETURNABLE_QTY", `الكمية المطلوبة (${qty}) تتجاوز المتبقي القابل للإرجاع (${remaining})`);
          }

          let exchangeVariant: Record<string, unknown> | null = null;
          if (mode === "exchange") {
            const exRes = await resolveVariant(
              ctx.userClient,
              ctx.restaurantId,
              args.exchange_variant_id,
              args.exchange_sku
            );
            if (!exRes.ok || !exRes.variant) return exRes.response;
            exchangeVariant = exRes.variant;
          }

          const postingDate = parseOptionalDate(args.posting_date);
          const restock = args.restock !== false;
          const idemKey = generateIdempotencyKey("propose_return_or_exchange");

          const rpcParams = {
            p_order_item_id: String(orderItem.id),
            p_mode: mode,
            p_qty: qty,
            p_restock: restock,
            p_exchange_variant_id: exchangeVariant ? String(exchangeVariant.id) : null,
            p_refund_method: refundMethod,
            p_reason: String(args.reason || "").trim(),
            p_posting_date: postingDate,
            p_idempotency_key: idemKey,
          };

          const estAmount = round3(qty * Number(orderItem.unit_price ?? 0));
          const actionAr = mode === "exchange" ? "استبدال" : "مرتجع";
          return await persistProposal(
            ctx,
            "propose_return_or_exchange",
            `${actionAr} كمية (${qty}) من الصنف ${orderItem.sku || orderItem.dish_name} بقيمة تقديرية ${formatLyd(estAmount)}`,
            { rpc: "post_return_or_exchange_accounting", params: rpcParams },
            {
              kind: "return_or_exchange",
              mode,
              sku: orderItem.sku,
              product_name: orderItem.dish_name,
              qty,
              restock,
              exchange_sku: exchangeVariant ? exchangeVariant.sku : null,
              refund_method: refundMethod,
              estimated_value_lyd: estAmount,
              reason: rpcParams.p_reason,
            },
            idemKey
          );
        } catch (err) {
          return dryRunError("VALIDATION_ERROR", err instanceof Error ? err.message : String(err));
        }
      },
    },

    // ------------------------------------------------------------------------
    // 13. propose_courier_settlement -> settle_courier_cod_accounting
    // ------------------------------------------------------------------------
    propose_courier_settlement: {
      description: "إنشاء مقترح لتصفية عهدة مندوب التوصيل (COD) وتوريدها للصندوق أو المصرف.",
      parameters: wrapSchema({
        type: "object",
        properties: {
          courier_id: { type: "string" },
          courier_query: { type: "string", description: "اسم المندوب أو رقم هاتفه" },
          order_ids: {
            type: "array",
            items: { type: "string" },
            description: "معرفات الطلبات المراد تصفيتها (اختياري؛ إذا تُرك فارغاً يتم جلب كل طلبات COD المرحّلة وغير المصفّاة للمندوب)",
          },
          payment_method: { type: "string", enum: ["cash", "bank"], description: "طريقة التوريد (الافتراضي cash)" },
          settlement_date: { type: "string", description: "تاريخ التصفية YYYY-MM-DD (الافتراضي اليوم)" },
          notes: { type: "string", description: "ملاحظات (اختياري)" },
        },
        additionalProperties: false,
      }),
      execute: async (args) => {
        track("propose_courier_settlement");
        try {
          const cRes = await resolveCourier(ctx.userClient, ctx.restaurantId, args.courier_id, args.courier_query);
          if (!cRes.ok || !cRes.courier) return cRes.response;
          const courier = cRes.courier;

          const method = String(args.payment_method || "cash").trim().toLowerCase();
          if (!["cash", "bank"].includes(method)) {
            return dryRunError("INVALID_PAYMENT_METHOD", "طريقة التوريد يجب أن تكون cash أو bank");
          }

          let query = ctx.userClient
            .from("orders")
            .select(
              "id, display_number, invoice_number, status, payment_method, total_amount, deposit_paid, returned_amount, cod_receivable_adjustment, cod_settled, sales_journal_entry_id, courier_id"
            )
            .eq("restaurant_id", ctx.restaurantId)
            .eq("courier_id", String(courier.id));

          const explicitIds = Array.isArray(args.order_ids)
            ? args.order_ids.map((x) => String(x || "").trim()).filter(isUuid)
            : [];
          if (explicitIds.length > 0) {
            query = query.in("id", explicitIds);
          } else {
            query = query.eq("cod_settled", false);
          }

          const { data: ordRows, error: ordErr } = await query.order("created_at", { ascending: true }).limit(100);
          if (ordErr) return dryRunError("DB_ERROR", ordErr.message);

          const eligible: Array<Record<string, unknown>> = [];
          let totalCod = 0;

          for (const raw of (ordRows ?? []) as Array<Record<string, unknown>>) {
            const st = String(raw.status || "");
            const pm = String(raw.payment_method || "").toLowerCase();
            if (raw.cod_settled === true) {
              if (explicitIds.length > 0) {
                return dryRunError("ALREADY_SETTLED", `الطلب #${raw.display_number} مصفّى عهدته مسبقاً`);
              }
              continue;
            }
            if (["cancelled", "delivery_failed", "failed_delivery"].includes(st)) {
              if (explicitIds.length > 0) {
                return dryRunError("ORDER_CLOSED_FOR_SETTLEMENT", `الطلب #${raw.display_number} ملغى أو فشل توصيله`);
              }
              continue;
            }
            if (!raw.sales_journal_entry_id || pm !== "cod") {
              if (explicitIds.length > 0) {
                return dryRunError("ORDER_NOT_ELIGIBLE_COD", `الطلب #${raw.display_number} ليس طلب COD مرحّلاً`);
              }
              continue;
            }

            const netCod = round3(
              Number(raw.total_amount ?? 0) -
                Number(raw.deposit_paid ?? 0) -
                Number(raw.cod_receivable_adjustment ?? 0)
            );
            if (netCod <= 0) continue;
            totalCod = round3(totalCod + netCod);
            eligible.push({
              id: String(raw.id),
              display_number: raw.display_number,
              invoice_number: raw.invoice_number,
              net_cod_lyd: netCod,
            });
          }

          if (eligible.length === 0) {
            return dryRunError("NO_ELIGIBLE_COD_ORDERS", `لا توجد طلبات COD مرحّلة ومستحقة للتصفية للمندوب «${courier.full_name}»`);
          }

          const settlementDate = parseRequiredDate(args.settlement_date, ctx.todayIso);
          const idemKey = generateIdempotencyKey("propose_courier_settlement");
          const orderIds = eligible.map((o) => String(o.id));

          const rpcParams = {
            p_restaurant_id: ctx.restaurantId,
            p_courier_id: String(courier.id),
            p_order_ids: orderIds,
            p_payment_method: method,
            p_settlement_date: settlementDate,
            p_notes: String(args.notes || "").trim(),
            p_idempotency_key: idemKey,
          };

          return await persistProposal(
            ctx,
            "propose_courier_settlement",
            `تصفية عهدة المندوب «${courier.full_name}» لعدد (${eligible.length}) طلب بإجمالي ${formatLyd(totalCod)} (${method === "bank" ? "مصرفي" : "نقدي"})`,
            { rpc: "settle_courier_cod_accounting", params: rpcParams },
            {
              kind: "courier_settlement",
              courier_name: courier.full_name,
              orders_count: eligible.length,
              orders: eligible,
              total_cod_lyd: totalCod,
              payment_method: method,
              settlement_date: settlementDate,
            },
            idemKey
          );
        } catch (err) {
          return dryRunError("VALIDATION_ERROR", err instanceof Error ? err.message : String(err));
        }
      },
    },

    // ------------------------------------------------------------------------
    // 14. propose_catalog_or_ops_action -> products / variants / promo_codes / delivery_zones / create_courier
    // ------------------------------------------------------------------------
    propose_catalog_or_ops_action: {
      description:
        "إنشاء مقترح لإجراء تشغيلي أو تعديل في الكتالوج: تحديث سعر منتج أو متغير، إنشاء/تحديث كود خصم، إنشاء/تحديث منطقة توصيل، أو إضافة مندوب توصيل.",
      parameters: wrapSchema({
        type: "object",
        properties: {
          operation: {
            type: "string",
            enum: [
              "update_product_price",
              "update_variant_price",
              "create_promo_code",
              "update_promo_code",
              "upsert_delivery_zone",
              "create_courier",
            ],
            description: "نوع العملية التشغيلية",
          },
          product_id: { type: "string" },
          product_query: { type: "string" },
          variant_id: { type: "string" },
          sku: { type: "string" },
          new_price: { type: "number" },
          compare_at_price: { type: "number" },
          promo_code: { type: "string" },
          discount_type: { type: "string", enum: ["percent", "fixed", "free_delivery"] },
          discount_value: { type: "number" },
          min_order_amount: { type: "number" },
          expires_at: { type: "string" },
          is_active: { type: "boolean" },
          zone_name: { type: "string" },
          delivery_fee: { type: "number" },
          free_threshold: { type: "number" },
          min_order: { type: "number" },
          eta_mins: { type: "integer" },
          full_name: { type: "string" },
          phone: { type: "string" },
          pin: { type: "string" },
          vehicle_type: { type: "string", enum: ["bike", "car", "van"] },
        },
        required: ["operation"],
        additionalProperties: false,
      }),
      execute: async (args) => {
        track("propose_catalog_or_ops_action");
        try {
          const op = String(args.operation || "").trim().toLowerCase();
          const idemKey = generateIdempotencyKey(`propose_catalog_or_ops_${op}`);

          if (op === "update_product_price") {
            const newPrice = round3(args.new_price);
            if (newPrice <= 0) return dryRunError("INVALID_PRICE", "السعر الجديد يجب أن يكون أكبر من صفر");
            const q = sanitizeSearchTerm(args.product_query);
            const rawId = String(args.product_id || "").trim();
            if (!rawId && !q) return clarification("يرجى تحديد اسم المنتج المراد تعديل سعره.");

            let builder = ctx.userClient
              .from("products")
              .select("id, name, base_price, compare_at_price")
              .eq("restaurant_id", ctx.restaurantId);
            builder = rawId && isUuid(rawId) ? builder.eq("id", rawId) : builder.ilike("name", `%${q}%`);
            const { data, error } = await builder.limit(10);
            if (error) return dryRunError("DB_ERROR", error.message);
            const rows = (data ?? []) as Array<Record<string, unknown>>;
            if (rows.length === 0) return clarification(`لم يتم العثور على منتج يطابق «${q || rawId}».`);
            if (rows.length > 1) {
              return clarification(
                `يوجد أكثر من منتج يطابق «${q}». يرجى التحديد:`,
                rows.map((r) => ({ id: r.id, name: r.name, base_price: r.base_price }))
              );
            }
            const prod = rows[0];
            const updates: Record<string, unknown> = { base_price: newPrice };
            if (args.compare_at_price !== undefined && args.compare_at_price !== null) {
              updates.compare_at_price = round3(args.compare_at_price);
            }
            return await persistProposal(
              ctx,
              "propose_catalog_or_ops_action",
              `تعديل سعر المنتج «${prod.name}» من ${formatLyd(Number(prod.base_price ?? 0))} إلى ${formatLyd(newPrice)}`,
              { table_op: "update_product_price", product_id: String(prod.id), updates },
              {
                kind: "update_product_price",
                product_name: prod.name,
                old_price_lyd: round3(prod.base_price ?? 0),
                new_price_lyd: newPrice,
              },
              idemKey
            );
          }

          if (op === "update_variant_price") {
            const newPrice = round3(args.new_price);
            if (newPrice <= 0) return dryRunError("INVALID_PRICE", "سعر المتغير الجديد يجب أن يكون أكبر من صفر");
            const varRes = await resolveVariant(ctx.userClient, ctx.restaurantId, args.variant_id, args.sku);
            if (!varRes.ok || !varRes.variant) return varRes.response;
            const v = varRes.variant;
            return await persistProposal(
              ctx,
              "propose_catalog_or_ops_action",
              `تعديل سعر المتغير (${v.sku}) من ${formatLyd(Number(v.price ?? 0))} إلى ${formatLyd(newPrice)}`,
              { table_op: "update_variant_price", variant_id: String(v.id), updates: { price: newPrice } },
              {
                kind: "update_variant_price",
                sku: v.sku,
                size: v.size,
                color: v.color,
                old_price_lyd: round3(v.price ?? 0),
                new_price_lyd: newPrice,
              },
              idemKey
            );
          }

          if (op === "create_promo_code") {
            const code = String(args.promo_code || "").trim().toUpperCase();
            if (!code || code.length > 40) return clarification("يرجى تحديد رمز كود الخصم.");
            const discountType = String(args.discount_type || "percent").trim().toLowerCase();
            if (!["percent", "fixed", "free_delivery"].includes(discountType)) {
              return dryRunError("INVALID_DISCOUNT_TYPE", "نوع الخصم يجب أن يكون percent أو fixed أو free_delivery");
            }
            const discountValue = round3(args.discount_value ?? 0);
            if (discountType === "percent" && (discountValue <= 0 || discountValue > 100)) {
              return dryRunError("INVALID_DISCOUNT_VALUE", "نسبة الخصم يجب أن تكون بين 1% و 100%");
            }
            if (discountType === "fixed" && discountValue <= 0) {
              return dryRunError("INVALID_DISCOUNT_VALUE", "قيمة الخصم الثابت يجب أن تكون أكبر من صفر");
            }
            const minOrder = Math.max(0, round3(args.min_order_amount ?? 0));
            const expiresAt = parseOptionalDate(args.expires_at);

            const { data: dup } = await ctx.userClient
              .from("promo_codes")
              .select("id")
              .eq("restaurant_id", ctx.restaurantId)
              .eq("code", code)
              .limit(1);
            if (dup && dup.length > 0) {
              return dryRunError("DUPLICATE_PROMO_CODE", `كود الخصم (${code}) موجود مسبقاً`);
            }

            const row = {
              restaurant_id: ctx.restaurantId,
              code,
              discount_type: discountType,
              discount_value: discountType === "free_delivery" ? 0 : discountValue,
              min_order_amount: minOrder,
              expires_at: expiresAt,
              is_active: args.is_active !== false,
            };
            return await persistProposal(
              ctx,
              "propose_catalog_or_ops_action",
              `إنشاء كود خصم جديد «${code}» (${discountType}: ${discountValue})`,
              { table_op: "create_promo_code", row },
              { kind: "create_promo_code", ...row },
              idemKey
            );
          }

          if (op === "update_promo_code") {
            const code = String(args.promo_code || "").trim().toUpperCase();
            if (!code) return clarification("يرجى تحديد رمز كود الخصم المراد تحديثه.");
            const { data: existing, error: exErr } = await ctx.userClient
              .from("promo_codes")
              .select("id, code, discount_type, discount_value, is_active")
              .eq("restaurant_id", ctx.restaurantId)
              .eq("code", code)
              .limit(1);
            if (exErr) return dryRunError("DB_ERROR", exErr.message);
            if (!existing || existing.length === 0) {
              return clarification(`كود الخصم (${code}) غير موجود.`);
            }
            const promo = existing[0] as Record<string, unknown>;
            const updates: Record<string, unknown> = {};
            if (args.is_active !== undefined) updates.is_active = Boolean(args.is_active);
            if (args.discount_value !== undefined) updates.discount_value = round3(args.discount_value);
            if (args.min_order_amount !== undefined) updates.min_order_amount = Math.max(0, round3(args.min_order_amount));
            if (args.expires_at !== undefined) updates.expires_at = parseOptionalDate(args.expires_at);
            if (Object.keys(updates).length === 0) {
              return clarification("يرجى تحديد التعديل المطلوب على كود الخصم (تفعيل/تعطيل، قيمة الخصم، أو تاريخ الانتهاء).");
            }
            return await persistProposal(
              ctx,
              "propose_catalog_or_ops_action",
              `تحديث كود الخصم «${code}»`,
              { table_op: "update_promo_code", promo_id: String(promo.id), updates },
              { kind: "update_promo_code", code, updates },
              idemKey
            );
          }

          if (op === "upsert_delivery_zone") {
            const zoneName = String(args.zone_name || "").trim();
            if (!zoneName) return clarification("يرجى تحديد اسم منطقة التوصيل.");
            const fee = round3(args.delivery_fee ?? 0);
            if (fee < 0) return dryRunError("INVALID_FEE", "رسوم التوصيل لا يمكن أن تكون سالبة");
            const etaMins = Math.max(5, Math.min(240, Math.trunc(Number(args.eta_mins ?? 35))));
            const minOrder = Math.max(0, round3(args.min_order ?? 0));
            const freeThreshold =
              args.free_threshold !== undefined && args.free_threshold !== null
                ? Math.max(0, round3(args.free_threshold))
                : null;

            const row = {
              restaurant_id: ctx.restaurantId,
              name: zoneName,
              fee,
              free_threshold: freeThreshold,
              min_order: minOrder,
              eta_mins: etaMins,
              is_active: args.is_active !== false,
            };
            return await persistProposal(
              ctx,
              "propose_catalog_or_ops_action",
              `حفظ منطقة التوصيل «${zoneName}» برسوم ${formatLyd(fee)}`,
              { table_op: "upsert_delivery_zone", row },
              { kind: "upsert_delivery_zone", ...row },
              idemKey
            );
          }

          if (op === "create_courier") {
            const fullName = String(args.full_name || "").trim();
            const phone = String(args.phone || "").trim();
            const pin = String(args.pin || "").trim();
            const vehicleType = String(args.vehicle_type || "bike").trim().toLowerCase();
            if (!fullName || !phone) {
              return clarification("يرجى تحديد الاسم الكامل ورقم الهاتف للمندوب الجديد.");
            }
            if (!/^\d{4,8}$/.test(pin)) {
              return clarification("يرجى تحديد رمز دخول (PIN) للمندوب مكون من 4 إلى 8 أرقام.");
            }
            if (!["bike", "car", "van"].includes(vehicleType)) {
              return dryRunError("INVALID_VEHICLE_TYPE", "نوع المركبة يجب أن يكون bike أو car أو van");
            }
            const rpcParams = {
              p_restaurant_id: ctx.restaurantId,
              p_full_name: fullName,
              p_phone: phone,
              p_pin: pin,
              p_vehicle_type: vehicleType,
            };
            return await persistProposal(
              ctx,
              "propose_catalog_or_ops_action",
              `إضافة مندوب توصيل جديد: «${fullName}» (${phone})`,
              { rpc: "create_courier", params: rpcParams },
              {
                kind: "create_courier",
                full_name: fullName,
                phone,
                vehicle_type: vehicleType,
                pin_masked: "••••",
              },
              idemKey
            );
          }

          return dryRunError("INVALID_OPERATION", `العملية التشغيلية (${op}) غير مدعومة`);
        } catch (err) {
          return dryRunError("VALIDATION_ERROR", err instanceof Error ? err.message : String(err));
        }
      },
    },
  };
}
