// ============================================================================
// Orbit Boutique Women — Supabase Edge Function: ai-copilot (v7.8.0 Phase 3)
// Multi-Provider Hybrid AI Copilot (Gemini / OpenAI / Claude via Vercel AI SDK)
//
// Security Invariants:
//   - Strict CORS + caller JWT verification via Supabase Auth
//   - Role check via resolve_my_restaurant_role + restaurant_staff:
//       * save_settings / test_connection -> owner ONLY
//       * chat / execute_proposal / cancel_proposal -> owner & manager ONLY
//         (cashier, kitchen, anon -> 401/403)
//   - BYOK API keys encrypted at rest with AES-256-GCM (AI_VAULT_SECRET)
//   - Two-Phase HITL: Write tools ONLY perform Dry-Run validation & persist
//     pending proposals in `public.ai_action_proposals` (10m TTL).
//   - Actual execution happens ONLY on `action: 'execute_proposal'` using the
//     CALLER'S own Supabase JWT (`userClient`).
//   - Immutable audit trail written to public.ai_action_logs
// ============================================================================

import {
  encryptApiKey,
  decryptApiKey,
  redactSecrets,
} from "./vault.ts";
import {
  type AiProvider,
  createLanguageModel,
  normalizeProviderConfig,
  normalizeVoiceMode,
  listProviderModels,
  testProviderConnection,
  transcribeAudioWithWhisper,
} from "./providers.ts";
import { buildSchemaContextPrompt } from "./schema-context.ts";
import {
  buildReadTools,
  type CustomReportCapture,
  type SupabaseLikeClient,
} from "./tools-read.ts";

export type AiCopilotAction =
  | "save_settings"
  | "test_connection"
  | "list_models"
  | "chat"
  | "execute_proposal"
  | "cancel_proposal";

export const OWNER_ONLY_ACTIONS: ReadonlySet<string> = new Set([
  "save_settings",
  "test_connection",
  "list_models",
]);

export const MANAGER_ALLOWED_ACTIONS: ReadonlySet<string> = new Set([
  "chat",
  "execute_proposal",
  "cancel_proposal",
]);

export function authorizeAiAction(
  role: string | null | undefined,
  action: string
): { allowed: boolean; status: number; error?: string } {
  const normRole = String(role || "").trim().toLowerCase();
  const normAction = String(action || "").trim().toLowerCase();

  if (!normRole || normRole === "anon") {
    return {
      allowed: false,
      status: 401,
      error: "UNAUTHORIZED: يرجى تسجيل الدخول أولاً",
    };
  }

  if (OWNER_ONLY_ACTIONS.has(normAction)) {
    if (normRole !== "owner") {
      return {
        allowed: false,
        status: 403,
        error: "FORBIDDEN: إدارة إعدادات ومفاتيح الذكاء الاصطناعي مقتصرة على المالك (owner) فقط",
      };
    }
    return { allowed: true, status: 200 };
  }

  if (MANAGER_ALLOWED_ACTIONS.has(normAction)) {
    if (normRole !== "owner" && normRole !== "manager") {
      return {
        allowed: false,
        status: 403,
        error: "FORBIDDEN: صلاحية مساعد الذكاء الاصطناعي مقتصرة على المالك والمدير فقط",
      };
    }
    return { allowed: true, status: 200 };
  }

  return {
    allowed: false,
    status: 400,
    error: `INVALID_ACTION: الإجراء (${action}) غير معروف`,
  };
}

export function buildCorsHeaders(req: Request, allowedOriginsRaw?: string): Record<string, string> {
  const origin = req.headers.get("origin") || "";
  const allowedList = String(allowedOriginsRaw || "")
    .split(",")
    .map((s) => s.trim())
    .filter(Boolean);

  let allowOrigin = "*";
  if (allowedList.length > 0) {
    allowOrigin = allowedList.includes(origin) ? origin : allowedList[0];
  } else if (origin) {
    allowOrigin = origin;
  }

  return {
    "Access-Control-Allow-Origin": allowOrigin,
    "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Vary": "Origin",
    "Content-Type": "application/json; charset=utf-8",
  };
}

function jsonResponse(body: Record<string, unknown>, status: number, corsHeaders: Record<string, string>): Response {
  return new Response(JSON.stringify(body), { status, headers: corsHeaders });
}

export function buildCopilotSystemPrompt(storeName: string, todayIso: string): string {
  return [
    `أنت المساعد المالي والإداري الذكي لمتجر «${storeName || "Orbit Boutique Women"}» للأزياء النسائية (العملة: الدينار الليبي LYD بدقة 3 خانات عشرية مثل 125.500 د.ل، المنطقة الزمنية: Africa/Tripoli، تاريخ اليوم: ${todayIso}).`,
    "قواعد إلزامية لا تُخترق:",
    "1. أجب باللغة العربية الواضحة والمهنية وبطريقة مختصرة ومباشرة.",
    "2. لا تحسب أي إجماليات أو أرباح أو أرصدة بذاكرتك؛ استدعِ الأدوات الرسمية المتاحة دائماً لقراءة الأرقام من الخادم.",
    "3. لا تدّعِ أبداً أن أي عملية كتابة أو ترحيل أو تعديل قد تم تنفيذها. استدعِ أداة propose_* المناسبة لإنشاء بطاقة اعتماد بشرية (تُنفَّذ فقط بعد ضغط المستخدم على «اعتماد وتنفيذ»). إذا كان أي معامل مطلوب (المورد، طريقة الدفع، الحساب، الصنف، السعر، أو الكمية) مفقوداً أو غامضاً، اسأل المستخدم بالعربية بدلاً من التخمين.",
    "4. عندما يطلب المستخدم تقريراً تحليلياً غير متوفر في الأدوات الجاهزة، استخدم أداة run_custom_report باستعلام SELECT آمن يستهدف عروض v_ai_* فقط.",
    "5. لا تذكر أي بيانات حساسة (مفاتيح API، كلمات مرور، أو رموز PIN).",
    "",
    buildSchemaContextPrompt(),
  ].join("\n");
}

async function resolveCallerRole(
  userClient: SupabaseLikeClient,
  serviceClient: SupabaseLikeClient,
  userId: string,
  targetRef: string
): Promise<{ ok: boolean; restaurantId?: string; restaurantName?: string; role?: string; error?: string }> {
  const { data: resolvedRaw, error: resolveErr } = await userClient.rpc("resolve_my_restaurant_role", {
    p_target_ref: targetRef || null,
  });
  if (resolveErr) {
    return { ok: false, error: resolveErr.message };
  }
  const resolved = (resolvedRaw || {}) as {
    ok?: boolean;
    restaurant_id?: string;
    restaurant_name?: string;
    is_owner?: boolean;
  };
  if (!resolved.ok || !resolved.restaurant_id) {
    return { ok: false, error: "FORBIDDEN: لا تملك صلاحية على هذا المتجر" };
  }
  if (resolved.is_owner === true) {
    return {
      ok: true,
      restaurantId: resolved.restaurant_id,
      restaurantName: resolved.restaurant_name || "",
      role: "owner",
    };
  }

  // Resolve exact staff role (manager vs cashier vs kitchen)
  const { data: staffRows, error: staffErr } = await serviceClient
    .from("restaurant_staff")
    .select("role, is_active")
    .eq("restaurant_id", resolved.restaurant_id)
    .eq("user_id", userId)
    .eq("is_active", true)
    .limit(1);

  if (staffErr || !Array.isArray(staffRows) || staffRows.length === 0) {
    return { ok: false, error: "FORBIDDEN: لم يتم العثور على صلاحية موظف نشطة" };
  }
  const staffRole = String((staffRows[0] as { role?: string }).role || "").toLowerCase();
  return {
    ok: true,
    restaurantId: resolved.restaurant_id,
    restaurantName: resolved.restaurant_name || "",
    role: staffRole,
  };
}

async function appendAiLog(
  serviceClient: {
    from: (table: string) => {
      insert: (row: Record<string, unknown>) => Promise<{ error: { message: string } | null }>;
    };
  },
  entry: Record<string, unknown>
): Promise<void> {
  try {
    await serviceClient.from("ai_action_logs").insert(entry);
  } catch (err) {
    console.error("[ai-copilot] Failed to append ai_action_logs:", err);
  }
}

export async function handleAiCopilotRequest(req: Request): Promise<Response> {
  const g = globalThis as unknown as {
    Deno?: { env?: { get?: (key: string) => string | undefined } };
  };
  const envGet = (k: string) => g.Deno?.env?.get?.(k) ?? "";
  const corsHeaders = buildCorsHeaders(req, envGet("ALLOWED_ORIGINS"));

  if (req.method === "OPTIONS") {
    return new Response("ok", { status: 200, headers: corsHeaders });
  }
  if (req.method !== "POST") {
    return jsonResponse({ ok: false, error: "METHOD_NOT_ALLOWED" }, 405, corsHeaders);
  }

  const authHeader = req.headers.get("authorization") || req.headers.get("Authorization") || "";
  if (!authHeader.toLowerCase().startsWith("bearer ")) {
    return jsonResponse({ ok: false, error: "UNAUTHORIZED: رمز الجلسة مفقود" }, 401, corsHeaders);
  }

  const supabaseUrl = envGet("SUPABASE_URL");
  const supabaseAnonKey = envGet("SUPABASE_ANON_KEY");
  const supabaseServiceKey = envGet("SUPABASE_SERVICE_ROLE_KEY");
  if (!supabaseUrl || !supabaseAnonKey || !supabaseServiceKey) {
    return jsonResponse(
      { ok: false, error: "SERVER_MISCONFIGURED: متغيرات بيئة Supabase غير مكتملة" },
      500,
      corsHeaders
    );
  }

  let body: Record<string, unknown>;
  try {
    body = (await req.json()) as Record<string, unknown>;
  } catch {
    return jsonResponse({ ok: false, error: "INVALID_JSON: صيغة الطلب غير صالحة" }, 400, corsHeaders);
  }

  const action = String(body.action || "").trim().toLowerCase();
  const restaurantRef = String(body.restaurant_id || body.store_slug || "").trim();

  const { createClient } = await import("npm:@supabase/supabase-js@2");
  const userClient = createClient(supabaseUrl, supabaseAnonKey, {
    global: { headers: { Authorization: authHeader } },
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const serviceClient = createClient(supabaseUrl, supabaseServiceKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  const { data: userData, error: userErr } = await userClient.auth.getUser();
  if (userErr || !userData?.user?.id) {
    return jsonResponse({ ok: false, error: "UNAUTHORIZED: جلسة غير صالحة أو منتهية" }, 401, corsHeaders);
  }
  const userId = userData.user.id;

  const roleCheck = await resolveCallerRole(
    userClient as unknown as SupabaseLikeClient,
    serviceClient as unknown as SupabaseLikeClient,
    userId,
    restaurantRef
  );
  if (!roleCheck.ok || !roleCheck.restaurantId || !roleCheck.role) {
    return jsonResponse({ ok: false, error: roleCheck.error || "FORBIDDEN" }, 403, corsHeaders);
  }

  const authz = authorizeAiAction(roleCheck.role, action);
  if (!authz.allowed) {
    return jsonResponse({ ok: false, error: authz.error }, authz.status, corsHeaders);
  }

  const restaurantId = roleCheck.restaurantId;
  const actorRole = roleCheck.role;
  const startedAt = Date.now();

  // -------------------------------------------------------------------------
  // ACTION 1: save_settings (owner ONLY)
  // -------------------------------------------------------------------------
  if (action === "save_settings") {
    try {
      const rawProvider = String(body.provider || "").trim().toLowerCase() as AiProvider;
      const rawModel = String(body.model || "").trim();
      const rawApiKey = String(body.api_key || "").trim();
      const isEnabled = body.is_enabled !== false;

      let encryptedPayload: { encrypted_api_key: string; key_iv: string; key_last4: string };
      let normalizedModel: string;

      if (rawApiKey) {
        const cfg = normalizeProviderConfig({
          provider: rawProvider,
          model: rawModel,
          apiKey: rawApiKey,
        });
        normalizedModel = cfg.model;
        encryptedPayload = await encryptApiKey(cfg.apiKey);
      } else {
        const { data: existing, error: exErr } = await serviceClient
          .from("ai_provider_settings")
          .select("encrypted_api_key, key_iv, key_last4")
          .eq("restaurant_id", restaurantId)
          .maybeSingle();
        if (exErr || !existing?.encrypted_api_key) {
          return jsonResponse(
            { ok: false, error: "API_KEY_REQUIRED: يرجى إدخال مفتاح API عند الإعداد لأول مرة" },
            400,
            corsHeaders
          );
        }
        const cfg = normalizeProviderConfig({
          provider: rawProvider,
          model: rawModel,
          apiKey: "placeholder-existing-key",
        });
        normalizedModel = cfg.model;
        encryptedPayload = {
          encrypted_api_key: existing.encrypted_api_key,
          key_iv: existing.key_iv,
          key_last4: existing.key_last4 || "",
        };
      }

      const voiceMode = normalizeVoiceMode(String(body.voice_mode || ""), rawProvider);

      const { error: upsertErr } = await serviceClient.from("ai_provider_settings").upsert(
        {
          restaurant_id: restaurantId,
          provider: rawProvider,
          model: normalizedModel,
          encrypted_api_key: encryptedPayload.encrypted_api_key,
          key_iv: encryptedPayload.key_iv,
          key_last4: encryptedPayload.key_last4,
          voice_mode: voiceMode,
          is_enabled: isEnabled,
          updated_by: userId,
          updated_at: new Date().toISOString(),
        },
        { onConflict: "restaurant_id" }
      );
      if (upsertErr) {
        throw new Error(upsertErr.message);
      }

      await appendAiLog(serviceClient as never, {
        restaurant_id: restaurantId,
        actor_user_id: userId,
        actor_role: actorRole,
        event_type: "settings_updated",
        provider: rawProvider,
        model: normalizedModel,
        request_summary: `Updated AI settings (${rawProvider}/${normalizedModel}, voice=${voiceMode})`,
        status: "ok",
        latency_ms: Date.now() - startedAt,
      });

      return jsonResponse(
        {
          ok: true,
          provider: rawProvider,
          model: normalizedModel,
          key_last4: encryptedPayload.key_last4,
          voice_mode: voiceMode,
          is_enabled: isEnabled,
        },
        200,
        corsHeaders
      );
    } catch (err) {
      const msg = redactSecrets(err instanceof Error ? err.message : String(err));
      return jsonResponse({ ok: false, error: msg }, 400, corsHeaders);
    }
  }

  // -------------------------------------------------------------------------
  // ACTION 2: test_connection (owner ONLY)
  // -------------------------------------------------------------------------
  if (action === "test_connection") {
    try {
      let provider = String(body.provider || "").trim().toLowerCase();
      let model = String(body.model || "").trim();
      let apiKey = String(body.api_key || "").trim();

      if (!apiKey) {
        const { data: saved, error: savedErr } = await serviceClient
          .from("ai_provider_settings")
          .select("provider, model, encrypted_api_key, key_iv")
          .eq("restaurant_id", restaurantId)
          .maybeSingle();
        if (savedErr || !saved?.encrypted_api_key) {
          return jsonResponse(
            { ok: false, error: "SETTINGS_NOT_CONFIGURED: لم يتم حفظ مفتاح API بعد" },
            400,
            corsHeaders
          );
        }
        provider = provider || saved.provider;
        model = model || saved.model;
        apiKey = await decryptApiKey(saved.encrypted_api_key, saved.key_iv);
      }

      const ping = await testProviderConnection({ provider, model, apiKey });
      return jsonResponse(ping as unknown as Record<string, unknown>, ping.ok ? 200 : 502, corsHeaders);
    } catch (err) {
      const msg = redactSecrets(err instanceof Error ? err.message : String(err));
      return jsonResponse({ ok: false, error: msg }, 400, corsHeaders);
    }
  }


  // -------------------------------------------------------------------------
  // ACTION 2B: list_models (owner ONLY — live models available for API key)
  // -------------------------------------------------------------------------
  if (action === "list_models") {
    try {
      let provider = String(body.provider || "").trim().toLowerCase();
      let apiKey = String(body.api_key || "").trim();

      if (!apiKey) {
        const { data: saved, error: savedErr } = await serviceClient
          .from("ai_provider_settings")
          .select("provider, encrypted_api_key, key_iv")
          .eq("restaurant_id", restaurantId)
          .maybeSingle();
        if (savedErr || !saved?.encrypted_api_key) {
          return jsonResponse(
            { ok: false, error: "SETTINGS_NOT_CONFIGURED: أدخل مفتاح API أو احفظه أولاً لجلب النماذج المتاحة" },
            400,
            corsHeaders
          );
        }
        if (provider && saved.provider && provider !== saved.provider) {
          return jsonResponse(
            { ok: false, error: "PROVIDER_KEY_MISMATCH: أدخل مفتاح API للمزود المختار لجلب نماذجه المتاحة" },
            400,
            corsHeaders
          );
        }
        provider = provider || saved.provider;
        apiKey = await decryptApiKey(saved.encrypted_api_key, saved.key_iv);
      }

      const listed = await listProviderModels({ provider, apiKey });
      return jsonResponse(
        {
          ok: listed.ok,
          provider: listed.provider,
          source: "live",
          count: listed.models.length,
          models: listed.models,
          error: listed.error,
        },
        listed.ok ? 200 : 502,
        corsHeaders
      );
    } catch (err) {
      const msg = redactSecrets(err instanceof Error ? err.message : String(err));
      return jsonResponse({ ok: false, error: msg }, 400, corsHeaders);
    }
  }

  // -------------------------------------------------------------------------
  // ACTION 3: chat (owner & manager ONLY — Read Tools + Dry-Run Write Proposals)
  // -------------------------------------------------------------------------
  if (action === "chat") {
    let providerName = "";
    let modelName = "";
    let decryptedKey = "";
    const toolsUsed: string[] = [];
    const customReports: CustomReportCapture[] = [];
    const proposals: Array<Record<string, unknown>> = [];

    try {
      const { data: settings, error: setErr } = await serviceClient
        .from("ai_provider_settings")
        .select("provider, model, encrypted_api_key, key_iv, voice_mode, is_enabled")
        .eq("restaurant_id", restaurantId)
        .maybeSingle();

      if (setErr || !settings?.encrypted_api_key) {
        return jsonResponse(
          {
            ok: false,
            error: "AI_NOT_CONFIGURED: يرجى إعداد مزود ومفتاح الذكاء الاصطناعي من تبويب الإعدادات أولاً",
          },
          400,
          corsHeaders
        );
      }
      if (settings.is_enabled === false) {
        return jsonResponse(
          { ok: false, error: "AI_DISABLED: مساعد الذكاء الاصطناعي معطّل حالياً من الإعدادات" },
          403,
          corsHeaders
        );
      }

      providerName = settings.provider;
      modelName = settings.model;
      decryptedKey = await decryptApiKey(settings.encrypted_api_key, settings.key_iv);

      const userText = String(body.message || "").trim();
      const audioBase64 = String(body.audio_base64 || "").trim();
      const audioMimeType = String(body.audio_mime_type || "audio/webm").trim();
      const historyRaw = Array.isArray(body.history) ? body.history : [];

      if (!userText && !audioBase64) {
        return jsonResponse(
          { ok: false, error: "EMPTY_MESSAGE: يرجى كتابة رسالة أو تسجيل أمر صوتي" },
          400,
          corsHeaders
        );
      }

      // RT-07: Enforce 10MB decoded audio cap BEFORE native_audio or Whisper branches
      const MAX_AUDIO_BASE64_CHARS = 14_000_000;
      if (audioBase64 && audioBase64.length > MAX_AUDIO_BASE64_CHARS) {
        return jsonResponse(
          {
            ok: false,
            error: "AUDIO_PAYLOAD_TOO_LARGE: حجم الملف الصوتي يتجاوز الحد الأقصى المسموح (10MB)",
          },
          413,
          corsHeaders
        );
      }

      let transcript = "";
      let effectiveUserPrompt = userText;
      let passNativeAudioToGemini = false;

      if (audioBase64) {
        if (providerName === "gemini" && settings.voice_mode === "native_audio") {
          passNativeAudioToGemini = true;
          if (!effectiveUserPrompt) {
            effectiveUserPrompt = "استمع للأمر الصوتي المرفق وأجب بدقة باستخدام أدوات النظام المتاحة.";
          }
        } else if (providerName === "openai" || settings.voice_mode === "whisper") {
          if (providerName !== "openai") {
            return jsonResponse(
              {
                ok: false,
                error: "WHISPER_REQUIRES_OPENAI: وضع Whisper يتطلب مزود OpenAI — استخدم وضع المتصفح (browser_stt) مع هذا المزود",
              },
              400,
              corsHeaders
            );
          }
          transcript = await transcribeAudioWithWhisper(audioBase64, audioMimeType, decryptedKey);
          effectiveUserPrompt = [userText, transcript].filter(Boolean).join("\n").trim();
        } else {
          return jsonResponse(
            {
              ok: false,
              error: "VOICE_MODE_UNSUPPORTED: هذا المزود يستخدم تحويل الصوت من المتصفح (browser_stt) — أرسل النص المحوّل",
            },
            400,
            corsHeaders
          );
        }
      }

      const aiSdk = await import("npm:ai");
      const { buildWriteTools } = await import("./tools-write.ts");
      const { model } = await createLanguageModel({
        provider: providerName,
        model: modelName,
        apiKey: decryptedKey,
      });

      const todayIso = new Intl.DateTimeFormat("en-CA", {
        timeZone: "Africa/Tripoli",
      }).format(new Date());

      const readTools = buildReadTools({
        userClient: userClient as unknown as SupabaseLikeClient,
        restaurantId,
        schemaAdapter: (s) => aiSdk.jsonSchema(s as never),
        onToolUsed: (name) => {
          if (!toolsUsed.includes(name)) toolsUsed.push(name);
        },
        onCustomReport: (rep) => {
          customReports.push(rep);
        },
      });

      const writeTools = buildWriteTools({
        userClient: userClient as unknown as SupabaseLikeClient,
        serviceClient: serviceClient as never,
        restaurantId,
        actorUserId: userId,
        actorRole,
        todayIso,
        schemaAdapter: (s) => aiSdk.jsonSchema(s as never),
        onToolUsed: (name) => {
          if (!toolsUsed.includes(name)) toolsUsed.push(name);
        },
        onProposalCreated: (p) => {
          proposals.push(p as unknown as Record<string, unknown>);
        },
      });

      const allTools = { ...readTools, ...writeTools };

      const messages: Array<Record<string, unknown>> = [];
      for (const h of historyRaw.slice(-10)) {
        const item = h as { role?: string; content?: string };
        if ((item.role === "user" || item.role === "assistant") && typeof item.content === "string" && item.content.trim()) {
          messages.push({ role: item.role, content: item.content.trim().slice(0, 4000) });
        }
      }

      if (passNativeAudioToGemini) {
        messages.push({
          role: "user",
          content: [
            { type: "text", text: effectiveUserPrompt },
            {
              type: "file",
              data: audioBase64,
              mimeType: audioMimeType.split(";")[0].trim() || "audio/webm",
            },
          ],
        });
      } else {
        messages.push({ role: "user", content: effectiveUserPrompt });
      }

      // RT-07: Bounded 45s AbortController timeout on LLM generateText
      const genController = new AbortController();
      const genTimeoutId = setTimeout(() => genController.abort(), 45_000);
      let result: { text?: string };
      try {
        result = await aiSdk.generateText({
          model: model as never,
          system: buildCopilotSystemPrompt(roleCheck.restaurantName || "", todayIso),
          messages: messages as never,
          tools: allTools as never,
          maxSteps: 6,
          temperature: 0.1,
          abortSignal: genController.signal,
        });
      } finally {
        clearTimeout(genTimeoutId);
      }

      const latencyMs = Date.now() - startedAt;
      const lastSql = customReports.length > 0 ? customReports[customReports.length - 1].sql : null;

      await appendAiLog(serviceClient as never, {
        restaurant_id: restaurantId,
        actor_user_id: userId,
        actor_role: actorRole,
        event_type: customReports.length > 0 ? "custom_sql_report" : "chat_read",
        provider: providerName,
        model: modelName,
        tool_name: toolsUsed.join(",") || null,
        request_summary: (transcript || userText || "[native_audio]").slice(0, 300),
        sql_executed: lastSql,
        status: "ok",
        latency_ms: latencyMs,
      });

      return jsonResponse(
        {
          ok: true,
          reply: String(result.text || "").trim(),
          transcript: transcript || undefined,
          provider: providerName,
          model: modelName,
          tool_calls: toolsUsed,
          custom_reports: customReports,
          proposals,
          latency_ms: latencyMs,
        },
        200,
        corsHeaders
      );
    } catch (err) {
      const safeErr = redactSecrets(
        err instanceof Error ? err.message : String(err),
        decryptedKey ? [decryptedKey] : []
      );
      await appendAiLog(serviceClient as never, {
        restaurant_id: restaurantId,
        actor_user_id: userId,
        actor_role: actorRole,
        event_type: "chat_read",
        provider: providerName || null,
        model: modelName || null,
        tool_name: toolsUsed.join(",") || null,
        request_summary: String(body.message || "[audio]").slice(0, 300),
        status: "error",
        error_message: safeErr.slice(0, 500),
        latency_ms: Date.now() - startedAt,
      });
      const isTimeout =
        (err instanceof Error && err.name === "AbortError") ||
        /aborted|timeout/i.test(safeErr);
      return jsonResponse(
        {
          ok: false,
          error: isTimeout
            ? "AI_PROVIDER_TIMEOUT: انتهت مهلة استجابة مزود الذكاء الاصطناعي (45 ثانية)"
            : safeErr,
        },
        isTimeout ? 504 : 500,
        corsHeaders
      );
    }
  }

  // -------------------------------------------------------------------------
  // ACTION 4 & 5: execute_proposal & cancel_proposal (owner & manager ONLY)
  // -------------------------------------------------------------------------
  if (action === "execute_proposal" || action === "cancel_proposal") {
    const proposalId = String(body.proposal_id || "").trim();
    const { executeProposal, cancelProposal } = await import("./executor.ts");
    const execCtx = {
      userClient: userClient as never,
      serviceClient: serviceClient as never,
      restaurantId,
      actorUserId: userId,
      actorRole,
      proposalId,
      nowMs: startedAt,
    };
    const res =
      action === "execute_proposal"
        ? await executeProposal(execCtx)
        : await cancelProposal(execCtx);
    return jsonResponse(res.body, res.httpStatus, corsHeaders);
  }

  return jsonResponse({ ok: false, error: `INVALID_ACTION: ${action}` }, 400, corsHeaders);
}

// Start Deno HTTP server only when running in Supabase Edge Runtime
const gRuntime = globalThis as unknown as {
  Deno?: { serve?: (handler: (req: Request) => Response | Promise<Response>) => void };
};
if (typeof gRuntime.Deno?.serve === "function") {
  gRuntime.Deno.serve(handleAiCopilotRequest);
}
