// Supabase Edge Function: telegram-notify (V7-4.1 Hardened — Server-Side Only)
// Sends instant Arabic RTL order alerts to the store owner's Telegram with ZERO customer footprint.
// Triggered exclusively by Supabase Database Webhook on `public.orders` INSERT (never called from browser).
//
// Hardening (V7-4.1 / P2-1):
//   - HTML-safe message truncation at 3900-char ceiling (Telegram 4096-char safety margin)
//   - 8-second AbortController timeout on Telegram API & order_items fallback fetches
//   - Structured try/catch error handling & JSON diagnostic logging (zero silent catches, token redaction)
//   - Unified LYD 3-decimal-place (3dp / 0.001 dirham) currency formatting
//
// Required Supabase Secrets:
//   supabase secrets set \
//     TELEGRAM_BOT_TOKEN=123456:ABC... \
//     TELEGRAM_CHAT_ID=-1001234567890 \
//     TELEGRAM_WEBHOOK_SECRET=<random-64-hex-secret>

export const MAX_TELEGRAM_MESSAGE_LENGTH = 3900;
export const TELEGRAM_FETCH_TIMEOUT_MS = 8000;
export const TRUNCATION_NOTICE = "\n… (تم اختصار باقي التفاصيل لتجاوز الحد المسموح)";

export interface OrderItemPayload {
  name: string;
  sku?: string;
  qty: number;
  unit_price: number;
  variant_label?: string;
  custom_values?: Record<string, string>;
}

export interface OrderWebhookPayload {
  store_name: string;
  order_number: string;
  order_type?: string;
  customer_name: string;
  customer_phone: string;
  delivery_zone?: string;
  address?: string;
  gps_lat?: number | null;
  gps_lng?: number | null;
  total: number;
  deposit_paid?: number;
  currency?: string;
  note?: string;
  track_url?: string;
  items: OrderItemPayload[];
}

export interface SupabaseDbWebhookEvent {
  type?: string;
  table?: string;
  schema?: string;
  record?: Record<string, unknown>;
}

export interface HandleRequestOptions {
  timeoutMs?: number;
  maxMessageLength?: number;
}

export function escapeHtml(value: unknown): string {
  return String(value ?? "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;");
}

/**
 * Formats monetary amounts in Libyan Dinar (LYD) with exact 3 decimal places (0.001 dirham).
 */
export function formatLyd3dp(value: unknown): string {
  const num = Number(value);
  if (!Number.isFinite(num)) return "0.000";
  const rounded = Math.round((num + Math.sign(num) * Number.EPSILON) * 1000) / 1000;
  return (Object.is(rounded, -0) || rounded === 0 ? 0 : rounded).toFixed(3);
}

/**
 * Redacts Telegram bot tokens from error messages before logging.
 */
export function sanitizeErrorMessage(err: unknown): string {
  const raw = err instanceof Error ? `${err.name}: ${err.message}` : String(err ?? "Unknown error");
  return raw.replace(/bot[0-9]+:[A-Za-z0-9_-]+/g, "bot[REDACTED]");
}

function isAbortError(err: unknown): boolean {
  if (!err || typeof err !== "object") return false;
  const name = (err as { name?: unknown }).name;
  return name === "AbortError" || name === "TimeoutError";
}

function logStructuredError(event: string, details: Record<string, unknown>): void {
  try {
    console.error(JSON.stringify({
      service: "telegram-notify",
      level: "error",
      event,
      timestamp: new Date().toISOString(),
      ...details,
    }));
  } catch {
    console.error(`[telegram-notify] ${event}`);
  }
}

export function normalizeLibyaWhatsapp(phone: string): string {
  const digits = String(phone || "").replace(/\D/g, "");
  if (digits.startsWith("218")) return digits;
  if (digits.startsWith("0")) return "218" + digits.slice(1);
  return digits;
}

/**
 * Constant-time secret comparison using SHA-256 digests so neither byte content
 * nor secret length can leak through timing side channels.
 */
export async function timingSafeSecretMatch(
  provided: string | null,
  expected: string | undefined,
): Promise<boolean> {
  if (!provided || !expected) return false;
  const enc = new TextEncoder();
  const [hashA, hashB] = await Promise.all([
    crypto.subtle.digest("SHA-256", enc.encode(provided)),
    crypto.subtle.digest("SHA-256", enc.encode(expected)),
  ]);
  const a = new Uint8Array(hashA);
  const b = new Uint8Array(hashB);
  let diff = 0;
  for (let i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff === 0;
}

function toSafeNumber(value: unknown, fallback = 0): number {
  const n = Number(value);
  return Number.isFinite(n) ? n : fallback;
}

export function normalizeOrderPayload(
  raw: OrderWebhookPayload & SupabaseDbWebhookEvent,
  defaultStoreName = "أوربت بوتيك النسائي",
): OrderWebhookPayload | null {
  if (raw && raw.type === "INSERT" && raw.table === "orders" && raw.record && typeof raw.record === "object") {
    const r = raw.record;
    const rawItems = Array.isArray(r.items_json) ? r.items_json : [];
    const items: OrderItemPayload[] = rawItems.map((it: Record<string, unknown>) => ({
      name: String(it.name || it.dish_name || "صنف"),
      sku: it.sku ? String(it.sku) : undefined,
      qty: toSafeNumber(it.qty ?? it.quantity, 1),
      unit_price: toSafeNumber(it.unit_price ?? it.price, 0),
      variant_label: it.variant_label ? String(it.variant_label) : undefined,
      custom_values: (it.custom_values && typeof it.custom_values === "object")
        ? (it.custom_values as Record<string, string>)
        : undefined,
    }));

    return {
      store_name: defaultStoreName,
      order_number: String(r.tracking_code || (r.display_number ? `OB-${r.display_number}` : r.id || "—")),
      order_type: String(r.order_type || "store_delivery"),
      customer_name: String(r.customer_name || "زبون"),
      customer_phone: String(r.customer_phone || r.customer_whatsapp || ""),
      delivery_zone: r.delivery_zone_name ? String(r.delivery_zone_name) : undefined,
      address: r.delivery_address ? String(r.delivery_address) : undefined,
      gps_lat: typeof r.gps_lat === "number" ? r.gps_lat : (typeof r.delivery_lat === "number" ? r.delivery_lat : null),
      gps_lng: typeof r.gps_lng === "number" ? r.gps_lng : (typeof r.delivery_lng === "number" ? r.delivery_lng : null),
      total: toSafeNumber(r.total_amount, 0),
      deposit_paid: toSafeNumber(r.deposit_paid, 0),
      currency: "د.ل",
      note: r.general_notes ? String(r.general_notes) : undefined,
      items,
    };
  }

  if (raw && typeof raw.order_number === "string" && typeof raw.customer_name === "string") {
    return {
      store_name: raw.store_name || defaultStoreName,
      order_number: raw.order_number,
      order_type: raw.order_type || "store_delivery",
      customer_name: raw.customer_name,
      customer_phone: raw.customer_phone || "",
      delivery_zone: raw.delivery_zone,
      address: raw.address,
      gps_lat: raw.gps_lat ?? null,
      gps_lng: raw.gps_lng ?? null,
      total: toSafeNumber(raw.total, 0),
      deposit_paid: toSafeNumber(raw.deposit_paid, 0),
      currency: raw.currency || "د.ل",
      note: raw.note,
      track_url: raw.track_url,
      items: Array.isArray(raw.items) ? raw.items : [],
    };
  }

  return null;
}

/**
 * Truncates Telegram HTML safely to `maxLen` characters without breaking
 * HTML tags (`<b>`, `<code>`, `<a>`), HTML entities (`&amp;`), or UTF-16 surrogate pairs.
 */
export function truncateTelegramHtml(
  html: string,
  maxLen: number = MAX_TELEGRAM_MESSAGE_LENGTH,
): string {
  if (typeof html !== "string") return "";
  if (maxLen <= 0) return "";
  if (html.length <= maxLen) return html;

  const suffix = maxLen > TRUNCATION_NOTICE.length + 10 ? TRUNCATION_NOTICE : "…";
  const budget = Math.max(0, maxLen - suffix.length);
  const tokens = html.match(/<[^>]+>|&[a-zA-Z0-9#]+;|[^<&]+|[<&]/g) || [];
  const openTags: string[] = [];
  const openTagTokens: string[] = [];
  let out = "";

  const closingLen = (stack: string[]): number =>
    stack.reduce((acc, tag) => acc + tag.length + 3, 0);

  for (const token of tokens) {
    const closeMatch = /^<\/([a-zA-Z0-9]+)\s*>$/.exec(token);
    if (closeMatch) {
      const tagName = closeMatch[1].toLowerCase();
      const idx = openTags.lastIndexOf(tagName);
      if (idx !== -1) {
        const nextStack = openTags.slice(0, idx).concat(openTags.slice(idx + 1));
        if (out.length + token.length + closingLen(nextStack) <= budget) {
          out += token;
          openTags.splice(idx, 1);
          openTagTokens.splice(idx, 1);
          continue;
        }
        break;
      }
      continue;
    }

    const openMatch = /^<([a-zA-Z0-9]+)(?:\s[^>]*)?>$/.exec(token);
    if (openMatch) {
      const tagName = openMatch[1].toLowerCase();
      const needed = token.length + closingLen(openTags) + (tagName.length + 3) + 1;
      if (out.length + needed <= budget) {
        out += token;
        openTags.push(tagName);
        openTagTokens.push(token);
        continue;
      }
      break;
    }

    if (/^&[a-zA-Z0-9#]+;$/.test(token)) {
      if (out.length + token.length + closingLen(openTags) <= budget) {
        out += token;
        continue;
      }
      break;
    }

    const avail = budget - out.length - closingLen(openTags);
    if (avail <= 0) break;

    if (token.length <= avail) {
      out += token;
      continue;
    }

    let chunk = token.slice(0, avail);
    if (chunk.length > 0) {
      const lastCode = chunk.charCodeAt(chunk.length - 1);
      if (lastCode >= 0xd800 && lastCode <= 0xdbff) {
        chunk = chunk.slice(0, -1);
      }
    }
    const lastNewline = chunk.lastIndexOf("\n");
    const lastSpace = chunk.lastIndexOf(" ");
    const bestBreak = Math.max(lastNewline, lastSpace);
    if (bestBreak > Math.floor(chunk.length * 0.5)) {
      chunk = chunk.slice(0, bestBreak);
    }
    out += chunk.trimEnd();
    break;
  }

  // Strip any dangling opening tags that received zero inner content before truncation
  while (openTagTokens.length > 0) {
    const lastOpenToken = openTagTokens[openTagTokens.length - 1];
    if (out.endsWith(lastOpenToken)) {
      out = out.slice(0, -lastOpenToken.length);
      openTagTokens.pop();
      openTags.pop();
    } else {
      break;
    }
  }

  const closers = openTags.slice().reverse().map((tag) => `</${tag}>`).join("");
  return `${out.trimEnd()}${closers}${suffix}`;
}

export function formatTelegramMessage(
  payload: OrderWebhookPayload,
  maxLen: number = MAX_TELEGRAM_MESSAGE_LENGTH,
): string {
  const currency = escapeHtml(payload.currency || "د.ل");
  const rawCurrency = payload.currency || "د.ل";
  const waPhone = normalizeLibyaWhatsapp(payload.customer_phone);
  const waCustomerLink = `https://wa.me/${waPhone}`;
  const hasGps = typeof payload.gps_lat === "number" && typeof payload.gps_lng === "number";
  const mapsLink = hasGps ? `https://maps.google.com/?q=${payload.gps_lat},${payload.gps_lng}` : "";

  const itemLines = (payload.items || []).map((it, i) => {
    const varPart = it.variant_label ? ` (${escapeHtml(it.variant_label)})` : "";
    const skuPart = it.sku ? ` [<code>${escapeHtml(it.sku)}</code>]` : "";
    const customEntries = it.custom_values
      ? Object.entries(it.custom_values)
          .map(([k, v]) => `   ↳ ${escapeHtml(k)}: ${escapeHtml(v)}`)
          .join("\n")
      : "";
    const lineTotal = formatLyd3dp(toSafeNumber(it.unit_price, 0) * toSafeNumber(it.qty, 1));
    return `${i + 1}. <b>${escapeHtml(it.name)}</b>${varPart}${skuPart} × ${toSafeNumber(it.qty, 1)} = ${lineTotal} ${currency}${customEntries ? "\n" + customEntries : ""}`;
  });

  const totalFormatted = formatLyd3dp(payload.total);
  const depositAmount = toSafeNumber(payload.deposit_paid, 0);
  const depositFormatted = formatLyd3dp(depositAmount);

  const confirmMsg = encodeURIComponent(
    `مرحباً ${payload.customer_name}، تم استلام طلبك رقم ${payload.order_number} من ${payload.store_name} بنجاح. الإجمالي: ${totalFormatted} ${rawCurrency}.${payload.track_url ? " رابط التتبع: " + payload.track_url : ""}`,
  );
  const waConfirmLink = `https://wa.me/${waPhone}?text=${confirmMsg}`;

  const headerLines = [
    `🛎 <b>طلب جديد — ${escapeHtml(payload.store_name)}</b>`,
    `رقم الطلب: <code>${escapeHtml(payload.order_number)}</code>`,
    `النوع: ${escapeHtml(payload.order_type || "توصيل متجر")}`,
    ``,
    `👤 <b>بيانات الزبون:</b>`,
    `• الاسم: ${escapeHtml(payload.customer_name)}`,
    waPhone.length >= 7 ? `• واتساب: <a href="${waCustomerLink}">${escapeHtml(payload.customer_phone)}</a>` : `• الهاتف: ${escapeHtml(payload.customer_phone || "غير متوفر")}`,
    payload.delivery_zone ? `• المنطقة: ${escapeHtml(payload.delivery_zone)}` : "",
    payload.address ? `• العنوان: ${escapeHtml(payload.address)}` : "",
    mapsLink ? `• الموقع GPS: <a href="${mapsLink}">فتح في خرائط جوجل</a>` : "",
    ``,
    `📦 <b>الأصناف:</b>`,
  ].filter((line, idx, arr) => line !== "" || (idx > 0 && arr[idx - 1] !== ""));

  const footerLines = [
    ``,
    `💰 <b>الإجمالي:</b> ${totalFormatted} ${currency}`,
    depositAmount > 0 ? `💳 <b>العربون المدفوع:</b> ${depositFormatted} ${currency}` : "",
    payload.note ? `📝 <b>ملاحظة:</b> ${escapeHtml(payload.note)}` : "",
    ``,
    waPhone.length >= 7 ? `✅ <a href="${waConfirmLink}">إرسال رسالة تأكيد الطلب للزبون عبر واتساب</a>` : "",
  ].filter(Boolean);

  const headerBlock = headerLines.join("\n");
  const footerBlock = footerLines.join("\n");
  const fullItemsBlock = itemLines.length > 0 ? itemLines.join("\n") : "—";
  const fullMessage = `${headerBlock}\n${fullItemsBlock}\n\n${footerBlock}`;

  if (fullMessage.length <= maxLen) {
    return fullMessage;
  }

  // Prefer trimming excess items first so the owner retains total, deposit, and WhatsApp link
  if (itemLines.length > 1) {
    const fixedOverhead = headerBlock.length + footerBlock.length + 4; // newlines
    const keptItems: string[] = [];
    let usedChars = fixedOverhead;
    for (let i = 0; i < itemLines.length; i++) {
      const remainingAfter = itemLines.length - (i + 1);
      const moreNotice = remainingAfter > 0 ? `\n… (+${remainingAfter} أصناف إضافية)` : "";
      const nextChunkLen = itemLines[i].length + (keptItems.length > 0 ? 1 : 0);
      if (usedChars + nextChunkLen + moreNotice.length <= maxLen) {
        keptItems.push(itemLines[i]);
        usedChars += nextChunkLen;
      } else {
        break;
      }
    }
    if (keptItems.length > 0 && keptItems.length < itemLines.length) {
      const omitted = itemLines.length - keptItems.length;
      const trimmedCandidate = `${headerBlock}\n${keptItems.join("\n")}\n… (+${omitted} أصناف إضافية)\n\n${footerBlock}`;
      return truncateTelegramHtml(trimmedCandidate, maxLen);
    }
  }

  return truncateTelegramHtml(fullMessage, maxLen);
}

async function fetchWithTimeout(
  fetchImpl: typeof fetch,
  url: string,
  init: RequestInit,
  timeoutMs: number = TELEGRAM_FETCH_TIMEOUT_MS,
): Promise<Response> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    return await fetchImpl(url, {
      ...init,
      signal: controller.signal,
    });
  } finally {
    clearTimeout(timer);
  }
}

async function fetchOrderHeaderFallback(
  orderId: string,
  envGet: (k: string) => string | undefined,
  fetchImpl: typeof fetch,
  timeoutMs: number,
): Promise<Record<string, unknown> | null> {
  const sbUrl = envGet("SUPABASE_URL");
  const serviceKey = envGet("SUPABASE_SERVICE_ROLE_KEY");
  if (!sbUrl || !serviceKey || !orderId) return null;
  try {
    const res = await fetchWithTimeout(
      fetchImpl,
      `${sbUrl.replace(/\/+$/, "")}/rest/v1/orders?select=total_amount,deposit_paid,delivery_zone_name,delivery_address,general_notes,items_json,gps_lat,gps_lng,delivery_lat,delivery_lng&id=eq.${encodeURIComponent(orderId)}&limit=1`,
      {
        method: "GET",
        headers: {
          apikey: serviceKey,
          Authorization: `Bearer ${serviceKey}`,
          Accept: "application/json",
        },
      },
      timeoutMs,
    );
    if (!res.ok) {
      logStructuredError("order_header_fallback_http_error", {
        order_id: orderId,
        status: res.status,
      });
      return null;
    }
    const rows = await res.json();
    if (!Array.isArray(rows) || rows.length === 0 || typeof rows[0] !== "object" || rows[0] === null) {
      return null;
    }
    return rows[0] as Record<string, unknown>;
  } catch (err) {
    logStructuredError("order_header_fallback_failed", {
      order_id: orderId,
      timed_out: isAbortError(err),
      error: sanitizeErrorMessage(err),
    });
    return null;
  }
}

async function fetchOrderItemsFallback(
  orderId: string,
  envGet: (k: string) => string | undefined,
  fetchImpl: typeof fetch,
  timeoutMs: number,
): Promise<OrderItemPayload[]> {
  const sbUrl = envGet("SUPABASE_URL");
  const serviceKey = envGet("SUPABASE_SERVICE_ROLE_KEY");
  if (!sbUrl || !serviceKey || !orderId) return [];
  try {
    const res = await fetchWithTimeout(
      fetchImpl,
      `${sbUrl.replace(/\/+$/, "")}/rest/v1/order_items?select=dish_name,sku,variant_label,quantity,unit_price,custom_values&order_id=eq.${encodeURIComponent(orderId)}`,
      {
        method: "GET",
        headers: {
          apikey: serviceKey,
          Authorization: `Bearer ${serviceKey}`,
          Accept: "application/json",
        },
      },
      timeoutMs,
    );
    if (!res.ok) {
      logStructuredError("order_items_fallback_http_error", {
        order_id: orderId,
        status: res.status,
      });
      return [];
    }
    const rows = await res.json();
    if (!Array.isArray(rows)) {
      logStructuredError("order_items_fallback_invalid_shape", { order_id: orderId });
      return [];
    }
    return rows.map((r: Record<string, unknown>) => ({
      name: String(r.dish_name || "صنف"),
      sku: r.sku ? String(r.sku) : undefined,
      qty: toSafeNumber(r.quantity, 1),
      unit_price: toSafeNumber(r.unit_price, 0),
      variant_label: r.variant_label ? String(r.variant_label) : undefined,
      custom_values: (r.custom_values && typeof r.custom_values === "object")
        ? (r.custom_values as Record<string, string>)
        : undefined,
    }));
  } catch (err) {
    logStructuredError("order_items_fallback_failed", {
      order_id: orderId,
      timed_out: isAbortError(err),
      error: sanitizeErrorMessage(err),
    });
    return [];
  }
}

export async function handleRequest(
  req: Request,
  envGet: (key: string) => string | undefined = (k) =>
    typeof Deno !== "undefined" ? Deno.env.get(k) : undefined,
  fetchImpl: typeof fetch = fetch,
  options: HandleRequestOptions = {},
): Promise<Response> {
  const jsonHeaders = { "Content-Type": "application/json" };
  const timeoutMs =
    typeof options.timeoutMs === "number" && options.timeoutMs > 0
      ? options.timeoutMs
      : TELEGRAM_FETCH_TIMEOUT_MS;
  const maxMessageLength =
    typeof options.maxMessageLength === "number" && options.maxMessageLength > 0
      ? options.maxMessageLength
      : MAX_TELEGRAM_MESSAGE_LENGTH;

  try {
    if (req.method !== "POST") {
      return new Response(JSON.stringify({ ok: false, error: "Method not allowed" }), {
        status: 405,
        headers: jsonHeaders,
      });
    }

    const webhookSecret = envGet("TELEGRAM_WEBHOOK_SECRET");
    const botToken = envGet("TELEGRAM_BOT_TOKEN");
    const chatId = envGet("TELEGRAM_CHAT_ID");

    if (!webhookSecret || !botToken || !chatId) {
      logStructuredError("missing_server_secrets", {
        has_webhook_secret: Boolean(webhookSecret),
        has_bot_token: Boolean(botToken),
        has_chat_id: Boolean(chatId),
      });
      return new Response(JSON.stringify({ ok: false, error: "Server configuration incomplete" }), {
        status: 500,
        headers: jsonHeaders,
      });
    }

    const providedSecret = req.headers.get("x-webhook-secret");
    const authorized = await timingSafeSecretMatch(providedSecret, webhookSecret);
    if (!authorized) {
      return new Response(JSON.stringify({ ok: false, error: "Unauthorized" }), {
        status: 401,
        headers: jsonHeaders,
      });
    }

    let rawBody: OrderWebhookPayload & SupabaseDbWebhookEvent;
    try {
      rawBody = await req.json();
    } catch (err) {
      logStructuredError("invalid_json_payload", {
        error: sanitizeErrorMessage(err),
      });
      return new Response(JSON.stringify({ ok: false, error: "Invalid JSON payload" }), {
        status: 400,
        headers: jsonHeaders,
      });
    }

    const defaultStoreName = envGet("STORE_DISPLAY_NAME") || "أوربت بوتيك النسائي";
    const payload = normalizeOrderPayload(rawBody, defaultStoreName);
    if (!payload) {
      return new Response(JSON.stringify({ ok: false, error: "Unsupported webhook payload" }), {
        status: 400,
        headers: jsonHeaders,
      });
    }

    if (rawBody.record && rawBody.record.id && (payload.total <= 0 || payload.items.length === 0)) {
      const orderId = String(rawBody.record.id);
      const header = await fetchOrderHeaderFallback(orderId, envGet, fetchImpl, timeoutMs);
      if (header) {
        const freshTotal = toSafeNumber(header.total_amount, payload.total);
        if (freshTotal > 0) payload.total = freshTotal;
        const freshDeposit = toSafeNumber(header.deposit_paid, payload.deposit_paid ?? 0);
        if (freshDeposit > 0) payload.deposit_paid = freshDeposit;
        if (!payload.delivery_zone && header.delivery_zone_name) {
          payload.delivery_zone = String(header.delivery_zone_name);
        }
        if (!payload.address && header.delivery_address) {
          payload.address = String(header.delivery_address);
        }
        if (!payload.note && header.general_notes) {
          payload.note = String(header.general_notes);
        }
        if (payload.items.length === 0 && Array.isArray(header.items_json) && header.items_json.length > 0) {
          payload.items = (header.items_json as Record<string, unknown>[]).map((it) => ({
            name: String(it.name || it.dish_name || "صنف"),
            sku: it.sku ? String(it.sku) : undefined,
            qty: toSafeNumber(it.qty ?? it.quantity, 1),
            unit_price: toSafeNumber(it.unit_price ?? it.price, 0),
            variant_label: it.variant_label ? String(it.variant_label) : undefined,
            custom_values: (it.custom_values && typeof it.custom_values === "object")
              ? (it.custom_values as Record<string, string>)
              : undefined,
          }));
        }
      }
      if (payload.items.length === 0) {
        payload.items = await fetchOrderItemsFallback(
          orderId,
          envGet,
          fetchImpl,
          timeoutMs,
        );
      }
      if (payload.total < 0 || payload.items.length === 0) {
        return new Response(
          JSON.stringify({ ok: false, retryable: true, error: "Order header/items not yet finalized" }),
          { status: 503, headers: jsonHeaders },
        );
      }
    }

    const text = formatTelegramMessage(payload, maxMessageLength);

    let tgRes: Response;
    try {
      tgRes = await fetchWithTimeout(
        fetchImpl,
        `https://api.telegram.org/bot${botToken}/sendMessage`,
        {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            chat_id: chatId,
            text,
            parse_mode: "HTML",
            disable_web_page_preview: true,
          }),
        },
        timeoutMs,
      );
    } catch (err) {
      const timedOut = isAbortError(err);
      logStructuredError(timedOut ? "telegram_send_timeout" : "telegram_send_network_error", {
        order_number: payload.order_number,
        timeout_ms: timeoutMs,
        error: sanitizeErrorMessage(err),
      });
      return new Response(
        JSON.stringify({
          ok: false,
          error: timedOut ? "Telegram request timed out" : "Telegram network error",
          code: timedOut ? "TELEGRAM_TIMEOUT" : "TELEGRAM_NETWORK_ERROR",
        }),
        {
          status: timedOut ? 504 : 502,
          headers: jsonHeaders,
        },
      );
    }

    if (!tgRes.ok) {
      let tgBodySnippet = "";
      try {
        tgBodySnippet = (await tgRes.text()).slice(0, 300);
      } catch (readErr) {
        tgBodySnippet = `unreadable_body: ${sanitizeErrorMessage(readErr)}`;
      }
      logStructuredError("telegram_send_http_error", {
        order_number: payload.order_number,
        status: tgRes.status,
        response_snippet: sanitizeErrorMessage(tgBodySnippet),
      });
      return new Response(
        JSON.stringify({
          ok: false,
          error: "Telegram delivery failed",
          status: tgRes.status,
        }),
        {
          status: 502,
          headers: jsonHeaders,
        },
      );
    }

    return new Response(JSON.stringify({ ok: true, truncated: text.length >= maxMessageLength || text.includes("… (") }), {
      status: 200,
      headers: jsonHeaders,
    });
  } catch (err) {
    logStructuredError("unhandled_request_error", {
      error: sanitizeErrorMessage(err),
    });
    return new Response(
      JSON.stringify({ ok: false, error: "Internal server error" }),
      {
        status: 500,
        headers: jsonHeaders,
      },
    );
  }
}

if (typeof Deno !== "undefined" && typeof Deno.serve === "function") {
  Deno.serve((req: Request) => handleRequest(req));
}
