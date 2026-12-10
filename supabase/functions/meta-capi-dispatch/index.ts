// ============================================================================
// Orbit Boutique Women — Supabase Edge Function: meta-capi-dispatch (v8.4.1-P1)
// Server-Side Meta Conversions API (Confirmed-COD Purchase + Storefront Funnel: ViewContent, AddToCart, InitiateCheckout)
//
// Security & Marketing Invariants:
//   - Strict CORS + caller JWT verification via Supabase Auth
//   - Role check: owner / manager ONLY (anon / cashier -> 401/403)
//   - Confirmed-COD ONLY: refuses to send Purchase for new/cancelled/delivery_failed
//   - SHA-256 hashed Libyan E.164 phone (2189xxxxxxxx) via Web Crypto API
//   - Deduplication via deterministic event_id ("purchase_<order_id>")
//   - Access token read server-side from restaurant_marketing_secrets (or Deno env)
//     and NEVER logged or returned in HTTP responses
//   - 8s AbortController timeout on Meta Graph API fetch
// ============================================================================

export function normalizeLibyanPhoneE164(raw: string | null | undefined): string {
  let digits = String(raw || "")
    .replace(/[٠-٩]/g, (d) => String(d.charCodeAt(0) - 0x0660))
    .replace(/[۰-۹]/g, (d) => String(d.charCodeAt(0) - 0x06f0))
    .replace(/[^0-9]/g, "");

  if (digits.startsWith("00218")) digits = digits.slice(2);
  if (digits.startsWith("09") && digits.length === 10) {
    digits = "218" + digits.slice(1);
  } else if (digits.length === 9 && digits.startsWith("9")) {
    digits = "218" + digits;
  }
  return digits;
}

export async function sha256Hex(input: string): Promise<string> {
  const bytes = new TextEncoder().encode(String(input || "").trim().toLowerCase());
  const hashBuffer = await crypto.subtle.digest("SHA-256", bytes);
  return Array.from(new Uint8Array(hashBuffer))
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
}

export function isOrderEligibleForCapi(status: string | null | undefined): boolean {
  const norm = String(status || "").trim().toLowerCase();
  return ["accepted", "confirmed", "preparing", "ready", "assigned", "out_for_delivery", "delivered", "completed"].includes(norm);
}

export function authorizeCapiRole(role: string | null | undefined): {
  allowed: boolean;
  status: number;
  error?: string;
} {
  const norm = String(role || "").trim().toLowerCase();
  if (!norm || norm === "anon") {
    return { allowed: false, status: 401, error: "UNAUTHORIZED: يرجى تسجيل الدخول أولاً" };
  }
  if (norm !== "owner" && norm !== "manager") {
    return {
      allowed: false,
      status: 403,
      error: "FORBIDDEN: إرسال أحداث Meta CAPI مقتصر على المالك والمدير فقط",
    };
  }
  return { allowed: true, status: 200 };
}

export interface MetaCapiOrderPayloadInput {
  event_id: string;
  event_time: number;
  order_status: string;
  value: number;
  currency?: string;
  ph_sha256?: string | null;
  fbc?: string | null;
  fbp?: string | null;
  content_ids?: string[];
  event_source_url?: string | null;
  test_event_code?: string | null;
}

export const ALLOWED_FUNNEL_EVENTS = ["ViewContent", "AddToCart", "InitiateCheckout"] as const;
export type MetaCapiFunnelEventName = typeof ALLOWED_FUNNEL_EVENTS[number];

export function isAllowedFunnelEvent(name: string | null | undefined): name is MetaCapiFunnelEventName {
  return (ALLOWED_FUNNEL_EVENTS as readonly string[]).includes(String(name || "").trim());
}

export interface MetaCapiFunnelPayloadInput {
  event_name: MetaCapiFunnelEventName;
  event_id: string;
  event_time?: number;
  value?: number;
  currency?: string;
  content_ids?: string[];
  content_name?: string | null;
  content_category?: string | null;
  num_items?: number | null;
  ph_sha256?: string | null;
  fbc?: string | null;
  fbp?: string | null;
  client_ip_address?: string | null;
  client_user_agent?: string | null;
  event_source_url?: string | null;
  test_event_code?: string | null;
}

export function buildMetaCapiFunnelRequestBody(input: MetaCapiFunnelPayloadInput): Record<string, unknown> {
  if (!isAllowedFunnelEvent(input.event_name)) {
    throw new Error("UNSUPPORTED_EVENT: يُسمح فقط بأحداث ViewContent أو AddToCart أو InitiateCheckout أو Purchase");
  }
  const cleanEventId = String(input.event_id || "").trim().slice(0, 128);
  if (!cleanEventId) {
    throw new Error("MISSING_EVENT_ID: يلزم تمرير event_id لمطابقة ومنع تكرار أحداث Meta CAPI");
  }

  const userData: Record<string, unknown> = {};
  if (input.ph_sha256) userData.ph = [String(input.ph_sha256).trim().toLowerCase()];
  if (input.fbc) userData.fbc = String(input.fbc).trim().slice(0, 256);
  if (input.fbp) userData.fbp = String(input.fbp).trim().slice(0, 256);
  if (input.client_ip_address) userData.client_ip_address = String(input.client_ip_address).trim().slice(0, 64);
  if (input.client_user_agent) userData.client_user_agent = String(input.client_user_agent).trim().slice(0, 300);

  const customData: Record<string, unknown> = {
    currency: String(input.currency || "LYD").toUpperCase(),
    value: Number(Number(input.value || 0).toFixed(3)),
    content_type: "product",
    content_ids: Array.isArray(input.content_ids)
      ? input.content_ids.map((x) => String(x || "").trim()).filter(Boolean).slice(0, 50)
      : [],
  };
  if (input.content_name) customData.content_name = String(input.content_name).trim().slice(0, 160);
  if (input.content_category) customData.content_category = String(input.content_category).trim().slice(0, 120);
  if (input.num_items != null && Number.isFinite(Number(input.num_items)) && Number(input.num_items) > 0) {
    customData.num_items = Math.floor(Number(input.num_items));
  }

  const eventObj: Record<string, unknown> = {
    event_name: input.event_name,
    event_time: Math.floor(Number(input.event_time) || Date.now() / 1000),
    event_id: cleanEventId,
    action_source: "website",
    user_data: userData,
    custom_data: customData,
  };
  if (input.event_source_url) {
    eventObj.event_source_url = String(input.event_source_url).trim().slice(0, 512);
  }

  const body: Record<string, unknown> = { data: [eventObj] };
  if (input.test_event_code && String(input.test_event_code).trim()) {
    body.test_event_code = String(input.test_event_code).trim();
  }
  return body;
}

export function buildMetaCapiRequestBody(input: MetaCapiOrderPayloadInput): Record<string, unknown> {
  if (!isOrderEligibleForCapi(input.order_status)) {
    throw new Error("ORDER_NOT_CONFIRMED: لا يُرسل حدث Purchase إلا للطلبات المؤكدة أو المسلّمة فقط");
  }

  const userData: Record<string, unknown> = {};
  if (input.ph_sha256) userData.ph = [String(input.ph_sha256).trim().toLowerCase()];
  if (input.fbc) userData.fbc = String(input.fbc).trim();
  if (input.fbp) userData.fbp = String(input.fbp).trim();

  const eventObj: Record<string, unknown> = {
    event_name: "Purchase",
    event_time: Math.floor(Number(input.event_time) || Date.now() / 1000),
    event_id: String(input.event_id),
    action_source: "website",
    user_data: userData,
    custom_data: {
      currency: String(input.currency || "LYD").toUpperCase(),
      value: Number(Number(input.value || 0).toFixed(3)),
      content_type: "product",
      content_ids: Array.isArray(input.content_ids) ? input.content_ids : [],
    },
  };
  if (input.event_source_url) {
    eventObj.event_source_url = String(input.event_source_url);
  }

  const body: Record<string, unknown> = { data: [eventObj] };
  if (input.test_event_code && String(input.test_event_code).trim()) {
    body.test_event_code = String(input.test_event_code).trim();
  }
  return body;
}

export function buildCorsHeaders(req: Request, allowedOriginsRaw?: string): Record<string, string> {
  const origin = (req.headers.get("origin") || "").trim();
  const allowedList = String(allowedOriginsRaw || "")
    .split(",")
    .map((s) => s.trim())
    .filter(Boolean);

  const headers: Record<string, string> = {
    "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Vary": "Origin",
    "Content-Type": "application/json; charset=utf-8",
  };

  if (allowedList.length > 0) {
    headers["Access-Control-Allow-Origin"] = allowedList.includes(origin) ? origin : allowedList[0];
  } else if (/^https?:\/\/(localhost|127\.0\.0\.1)(:\d+)?$/i.test(origin)) {
    headers["Access-Control-Allow-Origin"] = origin;
  }
  return headers;
}

async function fetchWithTimeout(
  fetchFn: typeof fetch,
  url: string,
  init: RequestInit,
  timeoutMs = 8000
): Promise<Response> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    return await fetchFn(url, { ...init, signal: controller.signal });
  } finally {
    clearTimeout(timer);
  }
}

function redactToken(text: string, token: string): string {
  if (!token) return text;
  return String(text || "").split(token).join("[REDACTED]");
}

export interface MetaCapiHandlerDeps {
  fetchImpl?: typeof fetch;
  envGet?: (key: string) => string | undefined;
  timeoutMs?: number;
}

export async function handleRequest(req: Request, deps?: MetaCapiHandlerDeps): Promise<Response> {
  const fetchFn = deps?.fetchImpl ?? fetch;
  const envGet = deps?.envGet ?? ((k: string) => (globalThis as { Deno?: { env?: { get(key: string): string | undefined } } }).Deno?.env?.get(k));
  const upstreamTimeoutMs = Number(deps?.timeoutMs) > 0 ? Number(deps?.timeoutMs) : 8000;
  const cors = buildCorsHeaders(req, envGet("ALLOWED_ORIGINS"));
  if (req.method === "OPTIONS") {
    return new Response(null, { status: 204, headers: cors });
  }
  if (req.method !== "POST") {
    return new Response(JSON.stringify({ ok: false, error: "Method not allowed" }), {
      status: 405,
      headers: cors,
    });
  }

  const supabaseUrl = envGet("SUPABASE_URL") || "";
  const serviceKey = envGet("SUPABASE_SERVICE_ROLE_KEY") || "";
  const anonKey = envGet("SUPABASE_ANON_KEY") || "";
  const fallbackToken = envGet("META_CAPI_ACCESS_TOKEN") || "";

  let body: {
    restaurant_id?: string;
    order_id?: string;
    force_resend?: boolean;
    event_name?: string;
    event_id?: string;
    event_time?: number;
    value?: number;
    currency?: string;
    content_ids?: string[];
    content_name?: string;
    content_category?: string;
    num_items?: number;
    fbc?: string;
    fbp?: string;
    event_source_url?: string;
  } = {};
  try {
    body = await req.json();
  } catch {
    return new Response(JSON.stringify({ ok: false, error: "Invalid JSON body" }), {
      status: 400,
      headers: cors,
    });
  }

  const restaurantId = String(body.restaurant_id || "").trim();
  const requestedEvent = String(body.event_name || "Purchase").trim();

  // Storefront funnel events (ViewContent, AddToCart, InitiateCheckout) with shared event_id deduplication
  if (requestedEvent !== "Purchase") {
    if (!isAllowedFunnelEvent(requestedEvent)) {
      return new Response(JSON.stringify({ ok: false, error: "UNSUPPORTED_EVENT" }), {
        status: 400,
        headers: cors,
      });
    }
    if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(restaurantId)) {
      return new Response(JSON.stringify({ ok: false, error: "Valid restaurant_id UUID is required" }), {
        status: 400,
        headers: cors,
      });
    }
    const funnelEventId = String(body.event_id || "").trim().slice(0, 128);
    if (!funnelEventId) {
      return new Response(JSON.stringify({ ok: false, error: "event_id is required for funnel deduplication" }), {
        status: 400,
        headers: cors,
      });
    }

    const secRes = await fetchWithTimeout(
      fetchFn,
      `${supabaseUrl}/rest/v1/restaurant_marketing_secrets?restaurant_id=eq.${encodeURIComponent(restaurantId)}&select=meta_pixel_id,meta_capi_token,meta_test_event_code,capi_enabled,default_store_url`,
      { headers: { apikey: serviceKey, Authorization: `Bearer ${serviceKey}` } },
      upstreamTimeoutMs
    );
    const secRows = secRes.ok ? await secRes.json() : [];
    const secretRow = Array.isArray(secRows) && secRows.length > 0 ? secRows[0] : null;
    const pixelId = String(secretRow?.meta_pixel_id || "").trim();
    const capiToken = String(secretRow?.meta_capi_token || fallbackToken || "").trim();
    if (!Boolean(secretRow?.capi_enabled) || !pixelId || !capiToken) {
      return new Response(JSON.stringify({ ok: true, skipped: true, reason: "capi_not_configured", event_name: requestedEvent, event_id: funnelEventId }), {
        status: 200,
        headers: cors,
      });
    }

    const clientIp = (req.headers.get("x-real-ip") || req.headers.get("cf-connecting-ip") || "").split(",")[0].trim() || null;
    const clientUa = req.headers.get("user-agent") || null;
    const graphBody = buildMetaCapiFunnelRequestBody({
      event_name: requestedEvent,
      event_id: funnelEventId,
      event_time: body.event_time,
      value: body.value,
      currency: body.currency || "LYD",
      content_ids: body.content_ids,
      content_name: body.content_name || null,
      content_category: body.content_category || null,
      num_items: body.num_items ?? null,
      fbc: body.fbc || null,
      fbp: body.fbp || null,
      client_ip_address: clientIp,
      client_user_agent: clientUa,
      event_source_url: body.event_source_url || secretRow?.default_store_url || null,
      test_event_code: secretRow?.meta_test_event_code || null,
    });

    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), upstreamTimeoutMs);
    let httpStatus = 0;
    let dispatchStatus: "sent" | "failed" = "failed";
    let responseSummary: Record<string, unknown> = {};
    try {
      const graphUrl = `https://graph.facebook.com/v20.0/${encodeURIComponent(pixelId)}/events`;
      const graphRes = await fetchFn(graphUrl, {
        method: "POST",
        headers: { "Content-Type": "application/json", Authorization: `Bearer ${capiToken}` },
        body: JSON.stringify(graphBody),
        signal: controller.signal,
      });
      httpStatus = graphRes.status;
      const safeText = redactToken(await graphRes.text(), capiToken);
      try { responseSummary = JSON.parse(safeText); } catch { responseSummary = { raw: safeText.slice(0, 300) }; }
      dispatchStatus = graphRes.ok ? "sent" : "failed";
    } catch (err) {
      responseSummary = { error: redactToken(String((err as Error)?.message || err), capiToken) };
      dispatchStatus = "failed";
    } finally {
      clearTimeout(timer);
    }

    return new Response(
      JSON.stringify({
        ok: dispatchStatus === "sent",
        event_name: requestedEvent,
        event_id: funnelEventId,
        dispatch_status: dispatchStatus,
        http_status: httpStatus,
        summary: responseSummary,
      }),
      { status: dispatchStatus === "sent" ? 200 : 502, headers: cors }
    );
  }

  // Confirmed-COD Purchase event path (owner / manager JWT strictly required)
  const authHeader = req.headers.get("authorization") || "";
  if (!authHeader.startsWith("Bearer ")) {
    return new Response(JSON.stringify({ ok: false, error: "UNAUTHORIZED" }), {
      status: 401,
      headers: cors,
    });
  }

  const orderId = String(body.order_id || "").trim();
  if (!restaurantId || !orderId) {
    return new Response(JSON.stringify({ ok: false, error: "restaurant_id and order_id are required" }), {
      status: 400,
      headers: cors,
    });
  }

  // 1. RT-03 & RT-06: Verify caller role with bounded AbortController timeout
  let roleRes: Response;
  try {
    roleRes = await fetchWithTimeout(fetchFn, `${supabaseUrl}/rest/v1/rpc/resolve_my_restaurant_role`, {
    method: "POST",
    headers: {
      apikey: anonKey || serviceKey,
      Authorization: authHeader,
      "Content-Type": "application/json",
    },
    body: JSON.stringify({ p_target_ref: restaurantId }),
  }, upstreamTimeoutMs);
  } catch {
    return new Response(JSON.stringify({ ok: false, error: "UPSTREAM_TIMEOUT: انتهت مهلة التحقق من الصلاحية" }), {
      status: 504,
      headers: cors,
    });
  }
  if (!roleRes.ok) {
    return new Response(JSON.stringify({ ok: false, error: "UNAUTHORIZED" }), {
      status: 401,
      headers: cors,
    });
  }
  const roleJson = (await roleRes.json()) as {
    ok?: boolean;
    restaurant_id?: string;
    is_owner?: boolean;
  };
  if (!roleJson?.ok || roleJson?.restaurant_id !== restaurantId) {
    return new Response(JSON.stringify({ ok: false, error: "FORBIDDEN: لا تملك صلاحية على هذا المتجر" }), {
      status: 403,
      headers: cors,
    });
  }

  let callerRole = "";
  if (roleJson.is_owner === true) {
    callerRole = "owner";
  } else {
    const userRes = await fetchWithTimeout(fetchFn, `${supabaseUrl}/auth/v1/user`, {
      method: "GET",
      headers: {
        apikey: anonKey || serviceKey,
        Authorization: authHeader,
      },
    }, upstreamTimeoutMs);
    if (!userRes.ok) {
      return new Response(JSON.stringify({ ok: false, error: "UNAUTHORIZED" }), {
        status: 401,
        headers: cors,
      });
    }
    const userObj = (await userRes.json()) as { id?: string };
    const userId = String(userObj?.id || "").trim();
    if (!userId) {
      return new Response(JSON.stringify({ ok: false, error: "UNAUTHORIZED" }), {
        status: 401,
        headers: cors,
      });
    }
    const staffRes = await fetchWithTimeout(
      fetchFn,
      `${supabaseUrl}/rest/v1/restaurant_staff?restaurant_id=eq.${encodeURIComponent(restaurantId)}&user_id=eq.${encodeURIComponent(userId)}&is_active=eq.true&select=role&limit=1`,
      {
        headers: {
          apikey: serviceKey,
          Authorization: `Bearer ${serviceKey}`,
        },
      },
      upstreamTimeoutMs
    );
    const staffRows = staffRes.ok ? await staffRes.json() : [];
    callerRole = Array.isArray(staffRows) && staffRows.length > 0
      ? String((staffRows[0] as { role?: string })?.role || "").trim().toLowerCase()
      : "";
  }

  const authCheck = authorizeCapiRole(callerRole);
  if (!authCheck.allowed) {
    return new Response(JSON.stringify({ ok: false, error: authCheck.error }), {
      status: authCheck.status,
      headers: cors,
    });
  }

  // 2. Fetch order CAPI payload via caller JWT (enforces confirmed/delivered & dedupe)
  const payloadRes = await fetchWithTimeout(fetchFn, `${supabaseUrl}/rest/v1/rpc/get_meta_capi_order_payload`, {
    method: "POST",
    headers: {
      apikey: anonKey || serviceKey,
      Authorization: authHeader,
      "Content-Type": "application/json",
    },
    body: JSON.stringify({ p_restaurant_id: restaurantId, p_order_id: orderId }),
  }, upstreamTimeoutMs);
  const payload = await payloadRes.json();
  if (!payloadRes.ok || !payload?.ok) {
    return new Response(JSON.stringify({ ok: false, error: payload?.error || "ORDER_NOT_ELIGIBLE", code: payload?.code }), {
      status: payload?.code === "order_not_confirmed" ? 422 : 400,
      headers: cors,
    });
  }
  if (payload.already_sent && !body.force_resend) {
    return new Response(JSON.stringify({ ok: true, skipped: true, reason: "already_sent", event_id: payload.event_id }), {
      status: 200,
      headers: cors,
    });
  }

  // 3. Read Pixel ID & CAPI Token server-side using service_role (never returned to client)
  const secRes = await fetchWithTimeout(
    fetchFn,
    `${supabaseUrl}/rest/v1/restaurant_marketing_secrets?restaurant_id=eq.${encodeURIComponent(restaurantId)}&select=meta_pixel_id,meta_capi_token,meta_test_event_code,capi_enabled,default_store_url`,
    {
      headers: {
        apikey: serviceKey,
        Authorization: `Bearer ${serviceKey}`,
      },
    },
    upstreamTimeoutMs
  );
  const secRows = secRes.ok ? await secRes.json() : [];
  const secretRow = Array.isArray(secRows) && secRows.length > 0 ? secRows[0] : null;

  const pixelId = String(secretRow?.meta_pixel_id || "").trim();
  const capiToken = String(secretRow?.meta_capi_token || fallbackToken || "").trim();
  const capiEnabled = Boolean(secretRow?.capi_enabled);

  if (!capiEnabled || !pixelId || !capiToken) {
    return new Response(
      JSON.stringify({
        ok: false,
        code: "capi_not_configured",
        error: "يرجى تفعيل Meta CAPI وحفظ Pixel ID ورمز الوصول من تبويب الحملات وميتا أولاً",
      }),
      { status: 400, headers: cors }
    );
  }

  const graphBody = buildMetaCapiRequestBody({
    event_id: payload.event_id,
    event_time: payload.event_time,
    order_status: payload.order_status,
    value: payload.value,
    currency: payload.currency || "LYD",
    ph_sha256: payload.ph_sha256,
    fbc: payload.fbc,
    fbp: payload.fbp,
    content_ids: payload.content_ids,
    event_source_url: secretRow?.default_store_url || null,
    test_event_code: secretRow?.meta_test_event_code || null,
  });

  // 4. Dispatch to Meta Graph API with 8s timeout
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), upstreamTimeoutMs);
  let httpStatus = 0;
  let dispatchStatus: "sent" | "failed" = "failed";
  let responseSummary: Record<string, unknown> = {};

  try {
    // RT-06: Pass access token in Authorization header, NEVER in URL query string
    const graphUrl = `https://graph.facebook.com/v20.0/${encodeURIComponent(pixelId)}/events`;
    const graphRes = await fetchFn(graphUrl, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "Authorization": `Bearer ${capiToken}`,
      },
      body: JSON.stringify(graphBody),
      signal: controller.signal,
    });
    httpStatus = graphRes.status;
    const rawText = await graphRes.text();
    const safeText = redactToken(rawText, capiToken);
    try {
      responseSummary = JSON.parse(safeText);
    } catch {
      responseSummary = { raw: safeText.slice(0, 300) };
    }
    dispatchStatus = graphRes.ok ? "sent" : "failed";
  } catch (err) {
    responseSummary = { error: redactToken(String((err as Error)?.message || err), capiToken) };
    dispatchStatus = "failed";
  } finally {
    clearTimeout(timer);
  }

  // 5. RT-06: Record dispatch log via caller JWT with timeout & explicit failure surfacing
  let auditLogOk = false;
  let auditLogStatus = 0;
  try {
    const logRes = await fetchWithTimeout(
      fetchFn,
      `${supabaseUrl}/rest/v1/rpc/record_meta_capi_dispatch`,
      {
        method: "POST",
        headers: {
          apikey: anonKey || serviceKey,
          Authorization: authHeader,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          p_restaurant_id: restaurantId,
          p_order_id: orderId,
          p_event_id: payload.event_id,
          p_order_status: payload.order_status,
          p_value_lyd: payload.value,
          p_dispatch_status: dispatchStatus,
          p_http_status: httpStatus || null,
          p_response_summary: responseSummary,
        }),
      },
      upstreamTimeoutMs
    );
    auditLogStatus = logRes.status;
    auditLogOk = logRes.ok;
  } catch {
    auditLogOk = false;
    auditLogStatus = 504;
  }

  return new Response(
    JSON.stringify({
      ok: dispatchStatus === "sent",
      event_id: payload.event_id,
      dispatch_status: dispatchStatus,
      http_status: httpStatus,
      audit_log_recorded: auditLogOk,
      audit_log_status: auditLogStatus,
      summary: responseSummary,
    }),
    { status: dispatchStatus === "sent" ? 200 : 502, headers: cors }
  );
}

const denoGlobal = (globalThis as { Deno?: { serve?: (fn: (req: Request) => Promise<Response>) => void } }).Deno;
if (denoGlobal?.serve) {
  denoGlobal.serve(handleRequest);
}
