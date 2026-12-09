// ============================================================================
// Orbit Boutique Women — Supabase Edge Function: llms-txt (v8.2.1-P2)
// Public Read-Only GEO / AI Search Discovery Endpoint (/llms.txt)
//
// Security Invariants:
//   - STRICTLY ZERO cost_price / moving_avg_cost exposure
//   - Zero customer or staff PII
//   - LYD 3 decimal places (0.000) & Libya delivery/return policies
//   - RT-08: Untrusted base_url query param locked down (strict ALLOWED_ORIGINS
//     validation; otherwise ignored so DB canonical URL governs links)
//   - RT-08: 8000ms AbortController timeout on upstream Supabase RPC -> 504
// ============================================================================

export interface LlmsTxtPayload {
  ok?: boolean;
  base_url?: string;
  rate_limited?: boolean;
  store?: {
    store_name?: string;
    store_tagline?: string;
    meta_description?: string;
    store_city?: string;
    store_country?: string;
    whatsapp_public?: string;
    delivery_policy?: string;
    return_exchange_policy?: string;
    privacy_policy?: string;
    payment_methods_summary?: string;
    llms_custom_notes?: string;
  };
  delivery_zones?: Array<{ name?: string; fee_lyd?: number }>;
  products?: Array<{
    id?: string;
    name?: string;
    category?: string;
    description?: string;
    price_lyd?: number;
    in_stock?: boolean;
    url?: string;
  }>;
}

function fmtLyd3(val: unknown): string {
  const n = Number(val);
  return (Number.isFinite(n) ? n : 0).toFixed(3);
}

function cleanLine(val: unknown): string {
  return String(val ?? "")
    .replace(/[\r\n]+/g, " ")
    .replace(/\s+/g, " ")
    .trim();
}

export function formatLlmsTxt(payload: LlmsTxtPayload): string {
  const store = payload.store || {};
  const storeName = cleanLine(store.store_name || "Orbit Boutique Women");
  const tagline = cleanLine(store.store_tagline || "أزياء نسائية وعبايات فاخرة في ليبيا");
  const desc = cleanLine(store.meta_description || "");
  const city = cleanLine(store.store_city || "طرابلس");
  const baseUrl = cleanLine(payload.base_url || "https://orbit-boutique.example").replace(/\/+$/, "");

  const lines: string[] = [
    `# ${storeName}`,
    "",
    `> ${tagline}${desc ? " — " + desc : ""}`,
    "",
    "## Store Overview",
    `- Location: ${city}, Libya (LY)`,
    `- Currency: LYD (Libyan Dinar, 3 decimal places)`,
    `- Timezone: Africa/Tripoli (UTC+2)`,
    `- Storefront URL: ${baseUrl}`,
    `- Payment Methods: ${cleanLine(store.payment_methods_summary || "Cash on Delivery (COD) / Local Deposits")}`,
  ];

  if (store.whatsapp_public) {
    lines.push(`- Customer Support WhatsApp: ${cleanLine(store.whatsapp_public)}`);
  }

  lines.push(
    "",
    "## Store Policies",
    `- Delivery Policy: ${cleanLine(store.delivery_policy || "Fast delivery across Tripoli and Libyan cities.")}`,
    `- Return & Exchange Policy: ${cleanLine(store.return_exchange_policy || "Exchange available within 48 hours in original condition.")}`,
    `- Privacy Policy: ${cleanLine(store.privacy_policy || "Customer contact details are used solely for order fulfillment.")}`
  );

  if (store.llms_custom_notes) {
    lines.push(`- Notes: ${cleanLine(store.llms_custom_notes)}`);
  }

  const zones = Array.isArray(payload.delivery_zones) ? payload.delivery_zones : [];
  if (zones.length > 0) {
    lines.push("", "## Libya Delivery Zones");
    for (const z of zones) {
      lines.push(`- ${cleanLine(z.name || "Zone")}: ${fmtLyd3(z.fee_lyd)} LYD`);
    }
  }

  const products = Array.isArray(payload.products) ? payload.products : [];
  lines.push("", "## Active Product Catalog");
  if (products.length === 0) {
    lines.push("- Catalog updates live at the storefront URL.");
  } else {
    for (const p of products) {
      const name = cleanLine(p.name || "Product");
      const cat = cleanLine(p.category || "Fashion");
      const price = fmtLyd3(p.price_lyd);
      const avail = p.in_stock ? "In Stock" : "Out of Stock";
      const link = cleanLine(p.url || baseUrl);
      const pDesc = cleanLine(p.description || "");
      lines.push(`- [${name}](${link}): ${price} LYD | ${cat} | ${avail}${pDesc && pDesc !== name ? " — " + pDesc.slice(0, 140) : ""}`);
    }
  }

  lines.push("");
  return lines.join("\n");
}

export function resolveTrustedBaseUrl(rawBaseUrl: string, allowedOriginsRaw?: string): string {
  const candidate = String(rawBaseUrl || "").trim().replace(/\/+$/, "");
  if (!candidate) return "";

  const allowedOrigins = String(allowedOriginsRaw || "")
    .split(",")
    .map((s) => s.trim().replace(/\/+$/, ""))
    .filter(Boolean);

  if (allowedOrigins.length === 0) {
    return "";
  }

  try {
    const parsed = new URL(candidate);
    if (parsed.protocol !== "https:" && parsed.protocol !== "http:") {
      return "";
    }
    const normalizedOrigin = parsed.origin.replace(/\/+$/, "");
    if (allowedOrigins.includes(normalizedOrigin)) {
      return normalizedOrigin;
    }
  } catch {
    return "";
  }
  return "";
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

export interface LlmsTxtHandlerDeps {
  fetchImpl?: typeof fetch;
  envGet?: (key: string) => string | undefined;
  timeoutMs?: number;
}

export async function handleRequest(req: Request, deps?: LlmsTxtHandlerDeps): Promise<Response> {
  const fetchFn = deps?.fetchImpl ?? fetch;
  const envGet =
    deps?.envGet ??
    ((k: string) => (globalThis as { Deno?: { env?: { get(key: string): string | undefined } } }).Deno?.env?.get(k));
  const upstreamTimeoutMs = Number(deps?.timeoutMs) > 0 ? Number(deps?.timeoutMs) : 8000;

  if (req.method === "OPTIONS") {
    return new Response(null, {
      status: 204,
      headers: {
        "Access-Control-Allow-Origin": "*",
        "Access-Control-Allow-Methods": "GET, OPTIONS",
      },
    });
  }
  if (req.method !== "GET") {
    return new Response("Method Not Allowed", { status: 405 });
  }

  const url = new URL(req.url);
  const restaurantId = String(url.searchParams.get("restaurant_id") || "").trim();
  const rawBaseUrl = String(url.searchParams.get("base_url") || "").trim();
  // RT-08: Never trust arbitrary query base_url; only pass if strictly in ALLOWED_ORIGINS
  const trustedBaseUrl = resolveTrustedBaseUrl(rawBaseUrl, envGet("ALLOWED_ORIGINS"));

  if (!restaurantId) {
    return new Response("Missing restaurant_id query parameter", { status: 400 });
  }

  const supabaseUrl = envGet("SUPABASE_URL") || "";
  const anonKey = envGet("SUPABASE_ANON_KEY") || "";

  let rpcRes: Response;
  try {
    rpcRes = await fetchWithTimeout(
      fetchFn,
      `${supabaseUrl}/rest/v1/rpc/get_llms_txt_payload`,
      {
        method: "POST",
        headers: {
          apikey: anonKey,
          Authorization: `Bearer ${anonKey}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({ p_restaurant_id: restaurantId, p_base_url: trustedBaseUrl }),
      },
      upstreamTimeoutMs
    );
  } catch (err) {
    if ((err as Error)?.name === "AbortError") {
      return new Response("UPSTREAM_TIMEOUT: llms.txt RPC timed out", { status: 504 });
    }
    return new Response("Failed to load llms.txt payload", { status: 502 });
  }

  if (!rpcRes.ok) {
    return new Response("Failed to load llms.txt payload", { status: 502 });
  }

  const payload: LlmsTxtPayload & { error?: string } = await rpcRes.json();
  if (!payload?.ok) {
    const status = payload?.rate_limited ? 429 : 404;
    return new Response(String(payload?.error || "llms.txt unavailable"), { status });
  }

  const md = formatLlmsTxt(payload);
  return new Response(md, {
    status: 200,
    headers: {
      "Content-Type": "text/markdown; charset=utf-8",
      "Cache-Control": "public, max-age=300",
      "Access-Control-Allow-Origin": "*",
    },
  });
}

const denoGlobal = (globalThis as { Deno?: { serve?: (fn: (req: Request) => Promise<Response>) => void } }).Deno;
if (denoGlobal?.serve) {
  denoGlobal.serve((req) => handleRequest(req));
}
