// ============================================================================
// Orbit Boutique Women — AI Copilot Signed Proposal Executor (v7.8.0 Phase 3)
//
// Handles:
//   - action: 'execute_proposal'
//   - action: 'cancel_proposal'
//
// Non-Negotiable Security Invariants:
//   1. Strictly verifies proposal belongs to verified `restaurant_id`,
//      `status === 'pending'`, and `expires_at > now()`.
//   2. Rejects double-execution, cancelled, failed, or expired proposals
//      deterministically without invoking any mutation RPC.
//   3. Executes ONLY allowlisted ERP RPCs / table operations using the
//      CALLER'S authenticated Supabase JWT (`userClient`), NEVER `serviceClient`,
//      so all PG15 RLS, SECURITY DEFINER RBAC, and `auth.uid()` triggers apply.
//   4. Appends an immutable audit row to `public.ai_action_logs` for every
//      execution, failure, expiry, or cancellation.
// ============================================================================

import { redactSecrets } from "./vault.ts";

export interface ProposalExecutorContext {
  userClient: {
    rpc: (
      fn: string,
      params?: Record<string, unknown>
    ) => Promise<{ data: unknown; error: { message: string } | null }>;
    from: (table: string) => {
      insert: (row: Record<string, unknown>) => {
        select: (cols: string) => {
          single: () => Promise<{ data: unknown; error: { message: string } | null }>;
        };
      };
      update: (values: Record<string, unknown>) => {
        eq: (col: string, val: unknown) => {
          eq: (col2: string, val2: unknown) => {
            select: (cols: string) => {
              single: () => Promise<{ data: unknown; error: { message: string } | null }>;
            };
          };
        };
      };
      upsert: (
        row: Record<string, unknown>,
        opts?: { onConflict?: string }
      ) => {
        select: (cols: string) => {
          single: () => Promise<{ data: unknown; error: { message: string } | null }>;
        };
      };
    };
  };
  serviceClient: {
    from: (table: string) => {
      select: (cols: string) => {
        eq: (col: string, val: unknown) => {
          eq: (col2: string, val2: unknown) => {
            maybeSingle: () => Promise<{ data: Record<string, unknown> | null; error: { message: string } | null }>;
          };
        };
      };
      update: (values: Record<string, unknown>) => {
        eq: (col: string, val: unknown) => {
          eq: (col2: string, val2: unknown) => {
            eq: (col3: string, val3: unknown) => {
              select: (cols: string) => Promise<{ data: unknown[] | null; error: { message: string } | null }>;
            };
          };
        };
      };
      insert: (row: Record<string, unknown>) => Promise<{ error: { message: string } | null }>;
    };
  };
  restaurantId: string;
  actorUserId: string;
  actorRole: string;
  proposalId: string;
  nowMs?: number;
}

export interface ExecutorResult {
  ok: boolean;
  httpStatus: number;
  body: Record<string, unknown>;
}

const UUID_REGEX = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export const ALLOWED_WRITE_RPCS: ReadonlySet<string> = new Set([
  "post_purchase_invoice",
  "record_supplier_payment",
  "ai_post_manual_journal_entry",
  "ai_create_chart_account",
  "post_operating_expense",
  "post_owner_equity_transaction",
  "post_opening_balances",
  "post_inventory_adjustment",
  "record_customer_deposit_accounting",
  "refund_customer_deposit_accounting",
  "post_order_sale_accounting",
  "post_return_or_exchange_accounting",
  "settle_courier_cod_accounting",
  "create_courier",
]);

export const ALLOWED_TABLE_OPS: ReadonlySet<string> = new Set([
  "insert_supplier",
  "update_product_price",
  "update_variant_price",
  "create_promo_code",
  "update_promo_code",
  "upsert_delivery_zone",
]);

async function writeAuditLog(
  serviceClient: ProposalExecutorContext["serviceClient"],
  row: Record<string, unknown>
): Promise<void> {
  try {
    await serviceClient.from("ai_action_logs").insert(row);
  } catch {
    // Do not mask primary execution result if audit log insert fails
  }
}

async function runSignedPayload(
  userClient: ProposalExecutorContext["userClient"],
  restaurantId: string,
  payload: Record<string, unknown>
): Promise<{ ok: boolean; data?: unknown; error?: string }> {
  const rpcName = typeof payload.rpc === "string" ? payload.rpc.trim() : "";
  const tableOp = typeof payload.table_op === "string" ? payload.table_op.trim() : "";

  if (rpcName) {
    if (!ALLOWED_WRITE_RPCS.has(rpcName)) {
      return { ok: false, error: `FORBIDDEN_RPC: الدالة (${rpcName}) غير مدرجة في قائمة الدوال المصرح بها` };
    }
    const rawParams = (payload.params && typeof payload.params === "object"
      ? { ...(payload.params as Record<string, unknown>) }
      : {}) as Record<string, unknown>;

    // Enforce verified tenant restaurant_id whenever the RPC accepts p_restaurant_id
    if ("p_restaurant_id" in rawParams) {
      rawParams.p_restaurant_id = restaurantId;
    }

    const { data, error } = await userClient.rpc(rpcName, rawParams);
    if (error) {
      return { ok: false, error: error.message };
    }
    return { ok: true, data: data ?? { ok: true } };
  }

  if (tableOp) {
    if (!ALLOWED_TABLE_OPS.has(tableOp)) {
      return { ok: false, error: `FORBIDDEN_TABLE_OP: العملية (${tableOp}) غير مصرح بها` };
    }

    if (tableOp === "insert_supplier") {
      const row = { ...(payload.row as Record<string, unknown>), restaurant_id: restaurantId };
      const { data, error } = await userClient
        .from("suppliers")
        .insert(row)
        .select("id, code, name")
        .single();
      if (error) return { ok: false, error: error.message };
      return { ok: true, data };
    }

    if (tableOp === "update_product_price") {
      const productId = String(payload.product_id || "").trim();
      const rawUpdates = (payload.updates || {}) as Record<string, unknown>;
      const safeUpdates: Record<string, unknown> = { base_price: rawUpdates.base_price };
      if (rawUpdates.compare_at_price !== undefined) {
        safeUpdates.compare_at_price = rawUpdates.compare_at_price;
      }
      const { data, error } = await userClient
        .from("products")
        .update(safeUpdates)
        .eq("id", productId)
        .eq("restaurant_id", restaurantId)
        .select("id, name, base_price, compare_at_price")
        .single();
      if (error) return { ok: false, error: error.message };
      return { ok: true, data };
    }

    if (tableOp === "update_variant_price") {
      const variantId = String(payload.variant_id || "").trim();
      const rawUpdates = (payload.updates || {}) as Record<string, unknown>;
      // Strictly allow ONLY price update — never stock_qty!
      const safeUpdates: Record<string, unknown> = { price: rawUpdates.price };
      const { data, error } = await userClient
        .from("product_variants")
        .update(safeUpdates)
        .eq("id", variantId)
        .eq("restaurant_id", restaurantId)
        .select("id, sku, price")
        .single();
      if (error) return { ok: false, error: error.message };
      return { ok: true, data };
    }

    if (tableOp === "create_promo_code") {
      const row = { ...(payload.row as Record<string, unknown>), restaurant_id: restaurantId };
      const { data, error } = await userClient
        .from("promo_codes")
        .insert(row)
        .select("id, code, discount_type, discount_value, is_active")
        .single();
      if (error) return { ok: false, error: error.message };
      return { ok: true, data };
    }

    if (tableOp === "update_promo_code") {
      const promoId = String(payload.promo_id || "").trim();
      const updates = (payload.updates || {}) as Record<string, unknown>;
      const { data, error } = await userClient
        .from("promo_codes")
        .update(updates)
        .eq("id", promoId)
        .eq("restaurant_id", restaurantId)
        .select("id, code, discount_value, is_active, expires_at")
        .single();
      if (error) return { ok: false, error: error.message };
      return { ok: true, data };
    }

    if (tableOp === "upsert_delivery_zone") {
      const row = { ...(payload.row as Record<string, unknown>), restaurant_id: restaurantId };
      const { data, error } = await userClient
        .from("delivery_zones")
        .upsert(row, { onConflict: "restaurant_id,name" })
        .select("id, name, fee, eta_mins, is_active")
        .single();
      if (error) return { ok: false, error: error.message };
      return { ok: true, data };
    }
  }

  return { ok: false, error: "INVALID_PROPOSAL_PAYLOAD: حمولة المقترح لا تحتوي على عملية صالحة" };
}

export async function executeProposal(ctx: ProposalExecutorContext): Promise<ExecutorResult> {
  const startedAt = ctx.nowMs ?? Date.now();
  const proposalId = String(ctx.proposalId || "").trim();

  if (!UUID_REGEX.test(proposalId)) {
    return {
      ok: false,
      httpStatus: 400,
      body: { ok: false, error: "INVALID_PROPOSAL_ID: معرف المقترح غير صالح" },
    };
  }

  // 1. Load proposal strictly scoped to caller's verified restaurant_id
  const { data: proposal, error: loadErr } = await ctx.serviceClient
    .from("ai_action_proposals")
    .select("id, restaurant_id, created_by, tool_name, summary_ar, payload_json, dry_run_preview, idempotency_key, status, execution_result, expires_at")
    .eq("id", proposalId)
    .eq("restaurant_id", ctx.restaurantId)
    .maybeSingle();

  if (loadErr) {
    return {
      ok: false,
      httpStatus: 500,
      body: { ok: false, error: `DB_ERROR: ${redactSecrets(loadErr.message)}` },
    };
  }

  if (!proposal) {
    return {
      ok: false,
      httpStatus: 404,
      body: { ok: false, error: "PROPOSAL_NOT_FOUND: المقترح غير موجود أو لا يتبع هذا المتجر" },
    };
  }

  const toolName = String(proposal.tool_name || "");
  const summaryAr = String(proposal.summary_ar || "");
  const status = String(proposal.status || "");

  // 2. Reject non-pending proposals idempotently without re-executing
  if (status === "executed") {
    return {
      ok: false,
      httpStatus: 409,
      body: {
        ok: false,
        error_code: "PROPOSAL_ALREADY_EXECUTED",
        error: "PROPOSAL_ALREADY_EXECUTED: تم تنفيذ هذا المقترح مسبقاً ولا يمكن تنفيذه مرة أخرى",
        proposal_id: proposalId,
        status: "executed",
        execution_result: proposal.execution_result ?? null,
      },
    };
  }

  if (status === "cancelled") {
    return {
      ok: false,
      httpStatus: 409,
      body: {
        ok: false,
        error_code: "PROPOSAL_CANCELLED",
        error: "PROPOSAL_CANCELLED: تم إلغاء هذا المقترح مسبقاً",
        proposal_id: proposalId,
        status: "cancelled",
      },
    };
  }

  if (status === "expired") {
    return {
      ok: false,
      httpStatus: 410,
      body: {
        ok: false,
        error_code: "PROPOSAL_EXPIRED",
        error: "PROPOSAL_EXPIRED: انتهت صلاحية هذا المقترح — يرجى إنشاء مقترح جديد",
        proposal_id: proposalId,
        status: "expired",
      },
    };
  }

  if (status === "executing") {
    return {
      ok: false,
      httpStatus: 409,
      body: {
        ok: false,
        error_code: "PROPOSAL_IN_PROGRESS",
        error: "PROPOSAL_IN_PROGRESS: جاري تنفيذ هذا المقترح حالياً من طلب آخر",
        proposal_id: proposalId,
        status: "executing",
      },
    };
  }

  if (status !== "pending") {
    return {
      ok: false,
      httpStatus: 409,
      body: {
        ok: false,
        error_code: "PROPOSAL_NOT_PENDING",
        error: `PROPOSAL_NOT_PENDING: حالة المقترح الحالية (${status}) لا تسمح بالتنفيذ`,
        proposal_id: proposalId,
        status,
      },
    };
  }

  // 3. Enforce 10-minute expiry window
  const expiresAtMs = new Date(String(proposal.expires_at || "")).getTime();
  if (!Number.isFinite(expiresAtMs) || expiresAtMs <= startedAt) {
    await ctx.serviceClient
      .from("ai_action_proposals")
      .update({ status: "expired" })
      .eq("id", proposalId)
      .eq("restaurant_id", ctx.restaurantId)
      .eq("status", "pending")
      .select("id");

    await writeAuditLog(ctx.serviceClient, {
      restaurant_id: ctx.restaurantId,
      actor_user_id: ctx.actorUserId,
      actor_role: ctx.actorRole,
      event_type: "proposal_failed",
      tool_name: toolName,
      proposal_id: proposalId,
      request_summary: summaryAr.slice(0, 300),
      status: "expired",
      error_message: "PROPOSAL_EXPIRED",
      latency_ms: Math.max(0, Date.now() - startedAt),
    });

    return {
      ok: false,
      httpStatus: 410,
      body: {
        ok: false,
        error_code: "PROPOSAL_EXPIRED",
        error: "PROPOSAL_EXPIRED: انتهت صلاحية المقترح (10 دقائق) — يرجى طلب مقترح جديد",
        proposal_id: proposalId,
        status: "expired",
      },
    };
  }

  // 4. Enforce owner-only guard for owner equity proposals
  const payload = (proposal.payload_json && typeof proposal.payload_json === "object"
    ? proposal.payload_json
    : {}) as Record<string, unknown>;

  if (payload.owner_only === true && ctx.actorRole !== "owner") {
    return {
      ok: false,
      httpStatus: 403,
      body: {
        ok: false,
        error_code: "FORBIDDEN",
        error: "FORBIDDEN: اعتماد وتنفيذ حركات حقوق الملكية مقتصر على المالك (owner) فقط",
        proposal_id: proposalId,
      },
    };
  }

  // 4.5. RT-02: Atomically claim pending -> executing BEFORE executing any mutation (prevents TOCTOU double-execution)
  const { data: claimedRows } = await ctx.serviceClient
    .from("ai_action_proposals")
    .update({ status: "executing" })
    .eq("id", proposalId)
    .eq("restaurant_id", ctx.restaurantId)
    .eq("status", "pending")
    .select("id");

  if (!claimedRows || claimedRows.length === 0) {
    return {
      ok: false,
      httpStatus: 409,
      body: {
        ok: false,
        error_code: "PROPOSAL_RACE_CONFLICT",
        error: "PROPOSAL_RACE_CONFLICT: جاري تنفيذ هذا المقترح أو تم تحديث حالته بالتزامن",
        proposal_id: proposalId,
      },
    };
  }

  // 5. Execute via CALLER'S authenticated JWT (userClient)
  const execRes = await runSignedPayload(ctx.userClient, ctx.restaurantId, payload);
  const nowIso = new Date().toISOString();
  const latencyMs = Math.max(0, Date.now() - startedAt);

  if (!execRes.ok) {
    const safeError = redactSecrets(execRes.error || "EXECUTION_FAILED").slice(0, 500);
    await ctx.serviceClient
      .from("ai_action_proposals")
      .update({
        status: "failed",
        execution_result: { ok: false, error: safeError },
        executed_at: nowIso,
      })
      .eq("id", proposalId)
      .eq("restaurant_id", ctx.restaurantId)
      .eq("status", "executing")
      .select("id");

    await writeAuditLog(ctx.serviceClient, {
      restaurant_id: ctx.restaurantId,
      actor_user_id: ctx.actorUserId,
      actor_role: ctx.actorRole,
      event_type: "proposal_failed",
      tool_name: toolName,
      proposal_id: proposalId,
      request_summary: summaryAr.slice(0, 300),
      status: "error",
      error_message: safeError,
      latency_ms: latencyMs,
    });

    return {
      ok: false,
      httpStatus: 400,
      body: {
        ok: false,
        error_code: "PROPOSAL_EXECUTION_FAILED",
        error: safeError,
        proposal_id: proposalId,
        tool_name: toolName,
        status: "failed",
      },
    };
  }

  // 6. Finalize executing -> executed
  const { data: updatedRows } = await ctx.serviceClient
    .from("ai_action_proposals")
    .update({
      status: "executed",
      execution_result: (execRes.data ?? { ok: true }) as Record<string, unknown>,
      executed_at: nowIso,
    })
    .eq("id", proposalId)
    .eq("restaurant_id", ctx.restaurantId)
    .eq("status", "executing")
    .select("id");

  if (!updatedRows || updatedRows.length === 0) {
    return {
      ok: false,
      httpStatus: 409,
      body: {
        ok: false,
        error_code: "PROPOSAL_RACE_CONFLICT",
        error: "PROPOSAL_RACE_CONFLICT: تم تحديث حالة المقترح بالتزامن من طلب آخر",
        proposal_id: proposalId,
      },
    };
  }

  await writeAuditLog(ctx.serviceClient, {
    restaurant_id: ctx.restaurantId,
    actor_user_id: ctx.actorUserId,
    actor_role: ctx.actorRole,
    event_type: "proposal_executed",
    tool_name: toolName,
    proposal_id: proposalId,
    request_summary: summaryAr.slice(0, 300),
    status: "ok",
    latency_ms: latencyMs,
  });

  return {
    ok: true,
    httpStatus: 200,
    body: {
      ok: true,
      proposal_id: proposalId,
      tool_name: toolName,
      status: "executed",
      executed_at: nowIso,
      execution_result: execRes.data ?? { ok: true },
    },
  };
}

export async function cancelProposal(ctx: ProposalExecutorContext): Promise<ExecutorResult> {
  const startedAt = ctx.nowMs ?? Date.now();
  const proposalId = String(ctx.proposalId || "").trim();

  if (!UUID_REGEX.test(proposalId)) {
    return {
      ok: false,
      httpStatus: 400,
      body: { ok: false, error: "INVALID_PROPOSAL_ID: معرف المقترح غير صالح" },
    };
  }

  const { data: proposal, error: loadErr } = await ctx.serviceClient
    .from("ai_action_proposals")
    .select("id, restaurant_id, tool_name, summary_ar, status")
    .eq("id", proposalId)
    .eq("restaurant_id", ctx.restaurantId)
    .maybeSingle();

  if (loadErr) {
    return {
      ok: false,
      httpStatus: 500,
      body: { ok: false, error: `DB_ERROR: ${redactSecrets(loadErr.message)}` },
    };
  }

  if (!proposal) {
    return {
      ok: false,
      httpStatus: 404,
      body: { ok: false, error: "PROPOSAL_NOT_FOUND: المقترح غير موجود أو لا يتبع هذا المتجر" },
    };
  }

  const status = String(proposal.status || "");
  if (status !== "pending") {
    return {
      ok: false,
      httpStatus: 409,
      body: {
        ok: false,
        error_code: "PROPOSAL_NOT_PENDING",
        error: `PROPOSAL_NOT_PENDING: لا يمكن إلغاء مقترح بحالته الحالية (${status})`,
        proposal_id: proposalId,
        status,
      },
    };
  }

  const { data: updatedRows } = await ctx.serviceClient
    .from("ai_action_proposals")
    .update({ status: "cancelled" })
    .eq("id", proposalId)
    .eq("restaurant_id", ctx.restaurantId)
    .eq("status", "pending")
    .select("id");

  if (!updatedRows || updatedRows.length === 0) {
    return {
      ok: false,
      httpStatus: 409,
      body: {
        ok: false,
        error_code: "PROPOSAL_NOT_PENDING",
        error: "PROPOSAL_NOT_PENDING: تم تغيير حالة المقترح مسبقاً",
        proposal_id: proposalId,
      },
    };
  }

  await writeAuditLog(ctx.serviceClient, {
    restaurant_id: ctx.restaurantId,
    actor_user_id: ctx.actorUserId,
    actor_role: ctx.actorRole,
    event_type: "proposal_cancelled",
    tool_name: String(proposal.tool_name || ""),
    proposal_id: proposalId,
    request_summary: String(proposal.summary_ar || "").slice(0, 300),
    status: "cancelled",
    latency_ms: Math.max(0, Date.now() - startedAt),
  });

  return {
    ok: true,
    httpStatus: 200,
    body: {
      ok: true,
      proposal_id: proposalId,
      status: "cancelled",
    },
  };
}
