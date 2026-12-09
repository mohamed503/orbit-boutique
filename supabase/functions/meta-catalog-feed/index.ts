// ============================================================================
// Orbit Boutique Women — Supabase Edge Function: meta-catalog-feed (v8.2.1-P2)
// Public Read-Only Meta Commerce Manager Product Catalog Feed (CSV / RSS XML)
//
// Security Invariants:
//   - STRICTLY ZERO cost_price / moving_avg_cost exposure
//   - CSV formula-injection neutralization (=, +, -, @, \t, \r)
//   - XML entity escaping for RSS 2.0 / Google-Meta namespace (<g:...>)
//   - RT-08: Untrusted base_url query param locked down (strict ALLOWED_ORIGINS
//     validation; otherwise ignored so DB canonical URL governs links)
//   - RT-08: 8000ms AbortController timeout on upstream Supabase RPC -> 504
// ============================================================================

export interface MetaCatalogFeedRow {
  id: string;
  item_group_id: string;
  title: string;
  description: string;
  availability: string;
  condition: string;
  price: string;
  link: string;
  image_link: string;
  brand: string;
  size: string;
  color: string;
}

const CATALOG_COLUMNS: ReadonlyArray<keyof MetaCatalogFeedRow> = [
  "id",
  "item_group_id",
  "title",
  "description",
  "availability",
  "condition",
  "price",
  "link",
  "image_link",
  "brand",
  "size",
  "color",
];

export function sanitizeCatalogRow(raw: Record<string, unknown>): MetaCatalogFeedRow {
  // Explicitly pick ONLY allowlisted public catalog fields (never cost_price / moving_avg_cost)
  return {
    id: String(raw.id || "").trim(),
    item_group_id: String(raw.item_group_id || "").trim(),
    title: String(raw.title || "").trim(),
    description: String(raw.description || raw.title || "").trim(),
    availability: String(raw.availability || "out of stock").trim(),
    condition: String(raw.condition || "new").trim(),
    price: String(raw.price || "0.000 LYD").trim(),
    link: String(raw.link || "").trim(),
    image_link: String(raw.image_link || "").trim(),
    brand: String(raw.brand || "Orbit Boutique Women").trim(),
    size: String(raw.size || "").trim(),
    color: String(raw.color || "").trim(),
  };
}

function escapeCsvCell(val: string): string {
  let s = String(val ?? "");
  // Neutralize CSV formula injection (skip pure negative numbers)
  if (/^[=+\-@\t\r]/.test(s) && !/^-\d+(\.\d+)?$/.test(s)) {
    s = "'" + s;
  }
  if (/[",\r\n]/.test(s)) {
    return `"${s.replace(/"/g, '""')}"`;
  }
  return s;
}

export function formatMetaCatalogCsv(rows: ReadonlyArray<Record<string, unknown>>): string {
  const header = CATALOG_COLUMNS.join(",");
  const lines = rows.map((r) => {
    const clean = sanitizeCatalogRow(r);
    return CATALOG_COLUMNS.map((col) => escapeCsvCell(clean[col])).join(",");
  });
  return "\uFEFF" + [header, ...lines].join("\r\n") + "\r\n";
}

function escapeXml(val: string): string {
  return String(val ?? "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&apos;");
}

export function formatMetaCatalogXml(
  rows: ReadonlyArray<Record<string, unknown>>,
  brandName = "Orbit Boutique Women",
  baseUrl = "https://orbit-boutique.example"
): string {
  const itemsXml = rows
    .map((r) => {
      const c = sanitizeCatalogRow(r);
      return [
        "    <item>",
        `      <g:id>${escapeXml(c.id)}</g:id>`,
        `      <g:item_group_id>${escapeXml(c.item_group_id)}</g:item_group_id>`,
        `      <g:title>${escapeXml(c.title)}</g:title>`,
        `      <g:description>${escapeXml(c.description)}</g:description>`,
        `      <g:availability>${escapeXml(c.availability)}</g:availability>`,
        `      <g:condition>${escapeXml(c.condition)}</g:condition>`,
        `      <g:price>${escapeXml(c.price)}</g:price>`,
        `      <g:link>${escapeXml(c.link)}</g:link>`,
        `      <g:image_link>${escapeXml(c.image_link)}</g:image_link>`,
        `      <g:brand>${escapeXml(c.brand)}</g:brand>`,
        c.size ? `      <g:size>${escapeXml(c.size)}</g:size>` : "",
        c.color ? `      <g:color>${escapeXml(c.color)}</g:color>` : "",
        "    </item>",
      ]
        .filter(Boolean)
        .join("\n");
    })
    .join("\n");

  return [
    '<?xml version="1.0" encoding="UTF-8"?>',
    '<rss xmlns:g="http://base.google.com/ns/1.0" version="2.0">',
    "  <channel>",
    `    <title>${escapeXml(brandName)} — Meta Product Catalog</title>`,
    `    <link>${escapeXml(baseUrl)}</link>`,
    `    <description>Live product catalog feed in LYD</description>`,
    itemsXml,
    "  </channel>",
    "</rss>",
    "",
  ].join("\n");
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

export interface MetaCatalogFeedHandlerDeps {
  fetchImpl?: typeof fetch;
  envGet?: (key: string) => string | undefined;
  timeoutMs?: number;
}

export async function handleRequest(req: Request, deps?: MetaCatalogFeedHandlerDeps): Promise<Response> {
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
  const format = String(url.searchParams.get("format") || "csv").trim().toLowerCase();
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
      `${supabaseUrl}/rest/v1/rpc/get_meta_catalog_feed_rows`,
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
      return new Response("UPSTREAM_TIMEOUT: Catalog feed RPC timed out", { status: 504 });
    }
    return new Response("Failed to load catalog feed", { status: 502 });
  }

  if (!rpcRes.ok) {
    return new Response("Failed to load catalog feed", { status: 502 });
  }

  const payload = await rpcRes.json();
  if (!payload?.ok) {
    const status = payload?.rate_limited ? 429 : 404;
    return new Response(String(payload?.error || "Catalog feed unavailable"), { status });
  }

  const rows: Record<string, unknown>[] = Array.isArray(payload.rows) ? payload.rows : [];
  const effectiveBaseUrl = String(payload.base_url || trustedBaseUrl || "").trim() || undefined;
  if (format === "xml" || format === "rss") {
    const xml = formatMetaCatalogXml(rows, payload.brand || "Orbit Boutique Women", effectiveBaseUrl);
    return new Response(xml, {
      status: 200,
      headers: {
        "Content-Type": "application/xml; charset=utf-8",
        "Cache-Control": "public, max-age=300",
        "Access-Control-Allow-Origin": "*",
      },
    });
  }

  const csv = formatMetaCatalogCsv(rows);
  return new Response(csv, {
    status: 200,
    headers: {
      "Content-Type": "text/csv; charset=utf-8",
      "Content-Disposition": 'inline; filename="meta-catalog-feed.csv"',
      "Cache-Control": "public, max-age=300",
      "Access-Control-Allow-Origin": "*",
    },
  });
}

const denoGlobal = (globalThis as { Deno?: { serve?: (fn: (req: Request) => Promise<Response>) => void } }).Deno;
if (denoGlobal?.serve) {
  denoGlobal.serve((req) => handleRequest(req));
}
