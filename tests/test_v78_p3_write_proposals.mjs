#!/usr/bin/env node
// ============================================================================
// Orbit Boutique Women — v7.8.0 Phase 3 Unit & Integration Test Suite
// Tests REAL TypeScript modules in supabase/functions/ai-copilot/:
//   1) Syntax & TypeScript integrity of all 7 Edge Function modules
//   2) All 15 ERP Write Tools registered & NEVER call mutation RPCs directly
//   3) Dry-Run guards: unbalanced journal entries, group/inactive/protected
//      accounts, >3dp precision, owner-only equity, zero-variance adjustment
//   4) Ambiguity handling: ambiguous supplier / variant returns clarification
//      with candidates instead of guessing or inserting a proposal
//   5) Deterministic 3dp LYD calculations (FX purchase invoice, opening
//      balances, inventory adjustment, courier COD settlement)
//   6) Signed Proposal Executor: executes via caller JWT (userClient) with
//      exact verified RPC names/params, updates status & logs audit trail
//   7) Replay/Expiry/Cancel/Cross-Tenant/RBAC/Failure defenses
//   8) System Prompt HITL enforcement in index.ts
// Zero external npm dependencies — runs offline on plain Node.js 18+.
// ============================================================================

import assert from "node:assert/strict";
import { webcrypto } from "node:crypto";
if (!globalThis.crypto) globalThis.crypto = webcrypto;

import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { execFileSync } from "node:child_process";

const ROOT_DIR = path.resolve(path.dirname(new URL(import.meta.url).pathname), "..");
const FUNC_DIR = path.join(ROOT_DIR, "supabase", "functions", "ai-copilot");

function removeBlockDecls(src, headerRegex) {
  let out = src;
  while (true) {
    headerRegex.lastIndex = 0;
    const m = headerRegex.exec(out);
    if (!m) break;
    let idx = m.index + m[0].length - 1;
    let depth = 0;
    while (idx < out.length) {
      if (out[idx] === "{") depth++;
      else if (out[idx] === "}") {
        depth--;
        if (depth === 0) {
          idx++;
          break;
        }
      }
      idx++;
    }
    out = out.slice(0, m.index) + out.slice(idx);
  }
  return out;
}

function stripFunctionSignatures(src) {
  let out = "";
  const n = src.length;

  function findMatching(start, openCh, closeCh) {
    let depth = 0;
    let inStr = null;
    for (let k = start; k < n; k++) {
      const ch = src[k];
      if (inStr) {
        if (ch === "\\" && k + 1 < n) { k++; continue; }
        if (ch === inStr) inStr = null;
        continue;
      }
      if (ch === "'" || ch === '"' || ch === "`") { inStr = ch; continue; }
      if (ch === openCh) depth++;
      else if (ch === closeCh) {
        depth--;
        if (depth === 0) return k;
      }
    }
    return -1;
  }

  function stripParamList(paramStr) {
    const parts = [];
    let cur = "";
    let dP = 0, dB = 0, dK = 0, dA = 0;
    let inStr = null;
    for (let k = 0; k < paramStr.length; k++) {
      const ch = paramStr[k];
      if (inStr) {
        cur += ch;
        if (ch === "\\" && k + 1 < paramStr.length) { cur += paramStr[++k]; continue; }
        if (ch === inStr) inStr = null;
        continue;
      }
      if (ch === "'" || ch === '"' || ch === "`") { inStr = ch; cur += ch; continue; }
      if (ch === "(") dP++;
      else if (ch === ")") dP--;
      else if (ch === "{") dB++;
      else if (ch === "}") dB--;
      else if (ch === "[") dK++;
      else if (ch === "]") dK--;
      else if (ch === "<") dA++;
      else if (ch === ">") dA = Math.max(0, dA - 1);
      if (ch === "," && dP === 0 && dB === 0 && dK === 0 && dA === 0) {
        parts.push(cur);
        cur = "";
      } else {
        cur += ch;
      }
    }
    if (cur.trim()) parts.push(cur);

    return parts
      .map((p) => {
        const trimmed = p.trim();
        if (!trimmed) return "";
        let colonIdx = -1;
        let eqIdx = -1;
        let b = 0, pr = 0, br = 0, an = 0;
        let s = null;
        for (let k = 0; k < trimmed.length; k++) {
          const ch = trimmed[k];
          if (s) {
            if (ch === "\\" && k + 1 < trimmed.length) { k++; continue; }
            if (ch === s) s = null;
            continue;
          }
          if (ch === "'" || ch === '"' || ch === "`") { s = ch; continue; }
          if (ch === "{") b++;
          else if (ch === "}") b--;
          else if (ch === "(") pr++;
          else if (ch === ")") pr--;
          else if (ch === "[") br++;
          else if (ch === "]") br--;
          else if (ch === "<") an++;
          else if (ch === ">") an = Math.max(0, an - 1);
          if (b === 0 && pr === 0 && br === 0 && an === 0) {
            if (ch === ":" && colonIdx === -1 && eqIdx === -1) colonIdx = k;
            else if (ch === "=" && trimmed[k + 1] !== ">" && eqIdx === -1) eqIdx = k;
          }
        }
        if (colonIdx !== -1) {
          const namePart = trimmed.slice(0, colonIdx).replace(/\?\s*$/, "").trim();
          const defaultPart = eqIdx !== -1 ? " " + trimmed.slice(eqIdx).trim() : "";
          return namePart + defaultPart;
        }
        return trimmed.replace(/^([A-Za-z0-9_]+)\?/, "$1");
      })
      .join(", ");
  }

  const fnRe = /\b(?:async\s+)?function\s+[A-Za-z0-9_]+\s*\(/g;
  let last = 0;
  let m;
  while ((m = fnRe.exec(src)) !== null) {
    const parenStart = m.index + m[0].length - 1;
    const parenEnd = findMatching(parenStart, "(", ")");
    if (parenEnd === -1) continue;
    const cleanedParams = stripParamList(src.slice(parenStart + 1, parenEnd));

    let after = parenEnd + 1;
    let bodyStart = after;
    const rest = src.slice(after);
    const wsMatch = rest.match(/^\s*:/);
    if (wsMatch) {
      let k = after + wsMatch[0].length;
      let dP = 0, dB = 0, dK = 0, dA = 0;
      let seenTypeToken = false;
      while (k < n) {
        const ch = src[k];
        if (ch === "(") { dP++; seenTypeToken = true; }
        else if (ch === ")") dP--;
        else if (ch === "<") { dA++; seenTypeToken = true; }
        else if (ch === ">") dA = Math.max(0, dA - 1);
        else if (ch === "[") { dK++; seenTypeToken = true; }
        else if (ch === "]") dK--;
        else if (ch === "{") {
          if (dP === 0 && dA === 0 && dK === 0 && dB === 0 && seenTypeToken) {
            const prev = src.slice(after + wsMatch[0].length, k).trim();
            if (prev.length > 0 && !prev.endsWith("|") && !prev.endsWith("&")) {
              bodyStart = k;
              break;
            }
          }
          dB++;
          seenTypeToken = true;
        } else if (ch === "}") {
          dB--;
        } else if (!/\s/.test(ch)) {
          seenTypeToken = true;
        }
        k++;
      }
    }

    out += src.slice(last, parenStart + 1) + cleanedParams + ") " + src.slice(bodyStart, bodyStart + 1);
    last = bodyStart + 1;
    fnRe.lastIndex = last;
  }
  out += src.slice(last);

  out = out.replace(/\(([A-Za-z0-9_]+)\s*:\s*(?:Record<string,\s*unknown>|string|number|boolean|unknown)\)\s*=>/g, "($1) =>");
  return out;
}

function stripTypeScriptToJs(source) {
  let code = source;
  code = removeBlockDecls(code, /^(?:export\s+)?interface\s+[A-Za-z0-9_]+(?:\s+extends\s+[^{]+)?\s*\{/gm);
  code = code.replace(/^(?:export\s+)?type\s+[A-Za-z0-9_]+\s*=[\s\S]*?;\s*$/gm, "");
  code = code.replace(/^import\s+type\s+[\s\S]*?;\s*$/gm, "");
  code = code.replace(/import\s*\{([^}]*)\}\s*from/g, (_m, inner) => {
    const cleaned = inner
      .split(",")
      .map((s) => s.trim())
      .filter((s) => s && !s.startsWith("type "))
      .join(", ");
    return `import { ${cleaned} } from`;
  });
  code = code.replace(/from\s+["'](\.\/[^"']+)\.ts["']/g, 'from "$1.mjs"');
  code = code.replace(/import\(\s*["'](\.\/[^"']+)\.ts["']\s*\)/g, 'import("$1.mjs")');
  code = code.replace(/\s+as\s+const\b/g, "");
  code = removeBlockDecls(code, /\s+as\s+(?:unknown\s+as\s+)?\{/g);
  code = code.replace(/\s+as\s+unknown\s+as\s+(?:\([^)]*\)\s*=>\s*Promise<[^>]+>|Record<[^;)]+?>|[A-Za-z0-9_<>\[\]| ]+)/g, "");
  code = code.replace(
    /\s+as\s+(?:never|AiProvider|VoiceMode|SupabaseLikeClient|Record<string,\s*unknown>|Array<Record<string,\s*unknown>>|Array<[^>]+>|Promise<unknown>)/g,
    ""
  );
  code = code.replace(/\b(new\s+(?:Set|Map|Array))<[^>]+>\(/g, "$1(");
  code = code.replace(
    /\b(const|let|var)\s+([A-Za-z0-9_]+)\s*:\s*(?:readonly\s+)?(?:Record<[^>]+>(?:\s*\|\s*(?:null|undefined))?|ReadonlySet<[^>]+>|Array<Record<[^>]+>>|Array<[^>]+>|string\[\]|CustomReportCapture\[\]|\{[^}]+\}|[A-Za-z0-9_<>|\[\] ]+)(?=\s*[=;])/g,
    "$1 $2"
  );
  code = stripFunctionSignatures(code);
  return code;
}

// ============================================================================
// In-Memory Mock Supabase Harness (simulates userClient & serviceClient)
// ============================================================================

const STORE_A = "aaaa0000-0000-0000-0000-000000000001";
const STORE_B = "bbbb0000-0000-0000-0000-000000000002";
const OWNER_UID = "11111111-1111-1111-1111-111111111111";
const MANAGER_UID = "22222222-2222-2222-2222-222222222222";

const SUP_1 = "10000000-0000-4000-8000-000000000001";
const SUP_2 = "10000000-0000-4000-8000-000000000002";
const VAR_1 = "20000000-0000-4000-8000-000000000001";
const VAR_2 = "20000000-0000-4000-8000-000000000002";
const VAR_DYN = "20000000-0000-4000-8000-000000000003";
const PROD_1 = "30000000-0000-4000-8000-000000000001";
const ORD_OPEN = "40000000-0000-4000-8000-000000000001";
const ORD_COD = "40000000-0000-4000-8000-000000000002";
const ORD_ITEM_1 = "50000000-0000-4000-8000-000000000001";
const COURIER_1 = "60000000-0000-4000-8000-000000000001";
const PUR_INV_1 = "70000000-0000-4000-8000-000000000001";
const PROMO_1 = "80000000-0000-4000-8000-000000000001";

function createMockEnv() {
  const db = {
    suppliers: [
      { id: SUP_1, restaurant_id: STORE_A, code: "SUP-001", name: "شركة النور للأزياء", phone: "0911111111", payment_terms_days: 30, is_active: true },
      { id: SUP_2, restaurant_id: STORE_A, code: "SUP-002", name: "شركة النور الذهبي", phone: "0922222222", payment_terms_days: 15, is_active: true },
    ],
    products: [
      { id: PROD_1, restaurant_id: STORE_A, name: "عباية حرير سوداء", base_price: 250, compare_at_price: 300, is_active: true },
    ],
    product_variants: [
      { id: VAR_1, restaurant_id: STORE_A, product_id: PROD_1, sku: "ABY-BLK-M", barcode: "6290000000011", size: "M", color: "أسود", price: 250, cost_price: 120, moving_avg_cost: 120, stock_qty: 10, reserved_qty: 0, is_active: true, is_dynamic: false },
      { id: VAR_2, restaurant_id: STORE_A, product_id: PROD_1, sku: "ABY-BLK-L", barcode: "6290000000028", size: "L", color: "أسود", price: 250, cost_price: 120, moving_avg_cost: 120, stock_qty: 5, reserved_qty: 0, is_active: true, is_dynamic: false },
      { id: VAR_DYN, restaurant_id: STORE_A, product_id: PROD_1, sku: "ABY-CUSTOM", barcode: "6290000000035", size: "XL", color: "بيج", price: 280, cost_price: 130, moving_avg_cost: 130, stock_qty: 0, reserved_qty: 0, is_active: true, is_dynamic: true },
    ],
    chart_of_accounts: [
      { id: "a1000000-0000-4000-8000-000000000001", restaurant_id: STORE_A, code: "1110", name_ar: "الصندوق", account_type: "asset", is_group: false, is_active: true, is_system: true, system_key: "CASH" },
      { id: "a1000000-0000-4000-8000-000000000002", restaurant_id: STORE_A, code: "1120", name_ar: "المصرف", account_type: "asset", is_group: false, is_active: true, is_system: true, system_key: "BANK" },
      { id: "a1000000-0000-4000-8000-000000000003", restaurant_id: STORE_A, code: "1130", name_ar: "المخزون", account_type: "asset", is_group: false, is_active: true, is_system: true, system_key: "INVENTORY" },
      { id: "a1000000-0000-4000-8000-000000000004", restaurant_id: STORE_A, code: "5200", name_ar: "مصاريف تشغيلية", account_type: "expense", is_group: true, is_active: true, is_system: true, system_key: null },
      { id: "a1000000-0000-4000-8000-000000000005", restaurant_id: STORE_A, code: "5210", name_ar: "مصروف إيجار", account_type: "expense", is_group: false, is_active: true, is_system: false, system_key: null },
      { id: "a1000000-0000-4000-8000-000000000006", restaurant_id: STORE_A, code: "5299", name_ar: "حساب موقوف", account_type: "expense", is_group: false, is_active: false, is_system: false, system_key: null },
    ],
    purchase_invoices: [
      { id: PUR_INV_1, restaurant_id: STORE_A, invoice_number: "PUR-2026-0001", supplier_id: SUP_1, balance_due: 500.0 },
    ],
    orders: [
      {
        id: ORD_OPEN,
        restaurant_id: STORE_A,
        display_number: 101,
        invoice_number: "INV-2026-0101",
        tracking_code: "TRK-101",
        service_date: "2026-12-09",
        customer_name: "سارة الليبية",
        customer_phone: "0915550101",
        status: "confirmed",
        payment_method: "cod",
        payment_status: "unpaid",
        total_amount: 250.0,
        deposit_paid: 50.0,
        deposit_journal_entry_id: "90000000-0000-4000-8000-000000000001",
        sales_journal_entry_id: null,
        courier_id: COURIER_1,
        cod_settled: false,
        cod_receivable_adjustment: 0,
        returned_amount: 0,
      },
      {
        id: ORD_COD,
        restaurant_id: STORE_A,
        display_number: 102,
        invoice_number: "INV-2026-0102",
        tracking_code: "TRK-102",
        service_date: "2026-12-09",
        customer_name: "فاطمة الطرابلسية",
        customer_phone: "0915550102",
        status: "delivered",
        payment_method: "cod",
        payment_status: "unpaid",
        total_amount: 320.5,
        deposit_paid: 20.5,
        deposit_journal_entry_id: "90000000-0000-4000-8000-000000000002",
        sales_journal_entry_id: "90000000-0000-4000-8000-000000000003",
        courier_id: COURIER_1,
        cod_settled: false,
        cod_receivable_adjustment: 0,
        returned_amount: 0,
      },
    ],
    order_items: [
      { id: ORD_ITEM_1, restaurant_id: STORE_A, order_id: ORD_COD, variant_id: VAR_1, sku: "ABY-BLK-M", dish_name: "عباية حرير سوداء", variant_label: "M / أسود", quantity: 2, returned_qty: 0, unit_price: 160.25 },
    ],
    couriers: [
      { id: COURIER_1, restaurant_id: STORE_A, full_name: "أحمد السريع", phone: "0928880001", vehicle_type: "car", is_active: true },
    ],
    promo_codes: [
      { id: PROMO_1, restaurant_id: STORE_A, code: "WELCOME10", discount_type: "percent", discount_value: 10, is_active: true },
    ],
    delivery_zones: [],
    ai_action_proposals: [],
    ai_action_logs: [],
  };

  const userRpcCalls = [];
  const userTableWrites = [];
  let failNextRpcMessage = null;

  function filterRows(tableName, filters) {
    const src = db[tableName] || [];
    return src.filter((row) =>
      filters.every((f) => {
        if (f.type === "eq") return row[f.col] === f.val;
        if (f.type === "in") return Array.isArray(f.val) && f.val.includes(row[f.col]);
        if (f.type === "ilike") {
          const needle = String(f.val).replace(/%/g, "").toLowerCase();
          return String(row[f.col] ?? "").toLowerCase().includes(needle);
        }
        if (f.type === "or") {
          // Parse simple `col.ilike.%needle%,col2.ilike.%needle%`
          const clauses = String(f.val).split(",");
          return clauses.some((c) => {
            const [col, op, ...rest] = c.split(".");
            const pat = rest.join(".").replace(/%/g, "").toLowerCase();
            if (op === "ilike") return String(row[col] ?? "").toLowerCase().includes(pat);
            return false;
          });
        }
        return true;
      })
    );
  }

  const userClient = {
    rpc: async (fn, params) => {
      userRpcCalls.push({ fn, params });
      if (failNextRpcMessage) {
        const msg = failNextRpcMessage;
        failNextRpcMessage = null;
        return { data: null, error: { message: msg } };
      }
      return { data: { ok: true, rpc: fn, echoed_params: params }, error: null };
    },
    from: (table) => {
      const filters = [];
      const builder = {
        select: () => builder,
        eq: (col, val) => { filters.push({ type: "eq", col, val }); return builder; },
        ilike: (col, val) => { filters.push({ type: "ilike", col, val }); return builder; },
        in: (col, val) => { filters.push({ type: "in", col, val }); return builder; },
        or: (val) => { filters.push({ type: "or", val }); return builder; },
        order: () => builder,
        limit: async (n) => ({ data: filterRows(table, filters).slice(0, n), error: null }),
        insert: (row) => ({
          select: () => ({
            single: async () => {
              const saved = { id: globalThis.crypto.randomUUID(), ...row };
              userTableWrites.push({ op: "insert", table, row: saved });
              if (db[table]) db[table].push(saved);
              return { data: saved, error: null };
            },
          }),
        }),
        update: (values) => {
          const uFilters = [];
          const uBuilder = {
            eq: (col, val) => { uFilters.push({ type: "eq", col, val }); return uBuilder; },
            select: () => ({
              single: async () => {
                const matched = filterRows(table, uFilters);
                if (matched.length === 0) return { data: null, error: { message: "ROW_NOT_FOUND" } };
                Object.assign(matched[0], values);
                userTableWrites.push({ op: "update", table, values, id: matched[0].id });
                return { data: matched[0], error: null };
              },
            }),
          };
          return uBuilder;
        },
        upsert: (row) => ({
          select: () => ({
            single: async () => {
              const saved = { id: globalThis.crypto.randomUUID(), ...row };
              userTableWrites.push({ op: "upsert", table, row: saved });
              if (db[table]) db[table].push(saved);
              return { data: saved, error: null };
            },
          }),
        }),
      };
      return builder;
    },
  };

  const serviceClient = {
    from: (table) => ({
      insert: (row) => {
        const saved = { id: globalThis.crypto.randomUUID(), ...row };
        if (db[table]) db[table].push(saved);
        const promise = Promise.resolve({ data: saved, error: null });
        promise.select = () => ({
          single: async () => ({ data: saved, error: null }),
        });
        return promise;
      },
      select: () => {
        const filters = [];
        const sb = {
          eq: (col, val) => { filters.push({ type: "eq", col, val }); return sb; },
          maybeSingle: async () => {
            const matched = filterRows(table, filters);
            return { data: matched[0] ?? null, error: null };
          },
        };
        return sb;
      },
      update: (values) => {
        const filters = [];
        const ub = {
          eq: (col, val) => { filters.push({ type: "eq", col, val }); return ub; },
          select: async () => {
            const matched = filterRows(table, filters);
            for (const row of matched) Object.assign(row, values);
            return { data: matched, error: null };
          },
        };
        return ub;
      },
    }),
  };

  return {
    db,
    userClient,
    serviceClient,
    userRpcCalls,
    userTableWrites,
    setFailNextRpc: (msg) => { failNextRpcMessage = msg; },
  };
}

// ============================================================================
// Run Test Suite
// ============================================================================

const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "orbit_v78_p3_"));
const tsFiles = [
  "vault.ts",
  "providers.ts",
  "schema-context.ts",
  "tools-read.ts",
  "tools-write.ts",
  "executor.ts",
  "index.ts",
];

try {
  for (const fname of tsFiles) {
    const srcPath = path.join(FUNC_DIR, fname);
    assert.ok(fs.existsSync(srcPath), `Missing required artifact: ${srcPath}`);
    const raw = fs.readFileSync(srcPath, "utf8");
    const js = stripTypeScriptToJs(raw);
    const outPath = path.join(tmpDir, fname.replace(/\.ts$/, ".mjs"));
    fs.writeFileSync(outPath, js, "utf8");
    execFileSync(process.execPath, ["--check", outPath], { stdio: "pipe" });
  }
  console.log("[1/8] PASS: All 7 TypeScript modules (including tools-write.ts & executor.ts) syntax-checked cleanly.");

  const toolsWrite = await import(pathToFileURL(path.join(tmpDir, "tools-write.mjs")).href);
  const executor = await import(pathToFileURL(path.join(tmpDir, "executor.mjs")).href);
  const edgeIndex = await import(pathToFileURL(path.join(tmpDir, "index.mjs")).href);

  // =========================================================================
  // TEST 2: All 15 Write Tools Registered + ZERO Direct Mutation Calls
  // =========================================================================
  const env = createMockEnv();
  const capturedProposals = [];
  const writeTools = toolsWrite.buildWriteTools({
    userClient: env.userClient,
    serviceClient: env.serviceClient,
    restaurantId: STORE_A,
    actorUserId: OWNER_UID,
    actorRole: "owner",
    todayIso: "2026-12-09",
    onProposalCreated: (p) => capturedProposals.push(p),
  });

  assert.equal(Object.keys(writeTools).length, 15, "Must register all 15 ERP write-proposal tools");
  for (const name of toolsWrite.WRITE_TOOL_NAMES) {
    assert.ok(writeTools[name], `Missing write tool: ${name}`);
  }

  // Invoke a valid proposal for every single tool category and verify ZERO mutation RPCs or ERP writes run!
  const pPurchase = await writeTools.propose_purchase_invoice.execute({
    supplier_query: "SUP-001",
    payment_method: "credit",
    currency_code: "USD",
    exchange_rate: 5,
    lines: [{ sku: "ABY-BLK-M", qty: 4, unit_cost: 20 }],
    freight_cost: 10,
    discount_amount: 5,
    paid_now: 100,
    notes: "شحنة الشتاء",
  });
  assert.equal(pPurchase.ok, true);
  assert.equal(pPurchase.status, "pending_approval");
  assert.equal(pPurchase.dry_run_preview.subtotal_lyd, 400);
  assert.equal(pPurchase.dry_run_preview.freight_lyd, 50);
  assert.equal(pPurchase.dry_run_preview.discount_lyd, 25);
  assert.equal(pPurchase.dry_run_preview.total_lyd, 425);
  assert.equal(pPurchase.dry_run_preview.paid_now_lyd, 100);
  assert.equal(pPurchase.dry_run_preview.balance_due_lyd, 325);

  const pSupPay = await writeTools.propose_supplier_payment.execute({
    supplier_id: SUP_1,
    amount: 200.5,
    payment_method: "bank",
    purchase_invoice_id: PUR_INV_1,
  });
  assert.equal(pSupPay.ok, true);

  const pCreateSup = await writeTools.propose_create_supplier.execute({
    code: "SUP-099",
    name: "دار الأناقة للجملة",
    phone: "0919999999",
  });
  assert.equal(pCreateSup.ok, true);

  const pManualJe = await writeTools.propose_manual_journal_entry.execute({
    description: "تسوية مصروف إيجار نقداً",
    lines: [
      { account_code: "5210", debit: 1500.25, credit: 0, memo: "إيجار ديسمبر" },
      { account_code: "1110", debit: 0, credit: 1500.25, memo: "صرف من الصندوق" },
    ],
  });
  assert.equal(pManualJe.ok, true);
  assert.equal(pManualJe.dry_run_preview.balanced, true);

  const pCoa = await writeTools.propose_create_coa_account.execute({
    code: "5240",
    name_ar: "مصروف كهرباء وإنترنت",
    account_type: "expense",
    parent_code: "5200",
  });
  assert.equal(pCoa.ok, true);

  const pOpex = await writeTools.propose_operating_expense.execute({
    category: "تغليف",
    amount: 85.75,
    payment_method: "cash",
    account_system_key: "OPEX_PACKAGING",
  });
  assert.equal(pOpex.ok, true);

  const pEquity = await writeTools.propose_owner_equity.execute({
    type: "drawing",
    amount: 300,
    treasury_account_code: "1110",
    note: "مسحوبات شخصية",
  });
  assert.equal(pEquity.ok, true);

  const pOpening = await writeTools.propose_opening_balances.execute({
    posting_date: "2026-01-01",
    cash_amount: 5000,
    bank_amount: 10000,
    inventory_lines: [{ sku: "ABY-BLK-M", qty: 10, unit_cost: 120 }],
  });
  assert.equal(pOpening.ok, true);
  assert.equal(pOpening.dry_run_preview.total_equity_lyd, 16200);

  const pInvAdj = await writeTools.propose_inventory_adjustment.execute({
    sku: "ABY-BLK-M",
    counted_qty: 8,
    reason: "عجز جرد دوري",
  });
  assert.equal(pInvAdj.ok, true);
  assert.equal(pInvAdj.dry_run_preview.qty_delta, -2);
  assert.equal(pInvAdj.dry_run_preview.cost_impact_lyd, 240);

  const pDeposit = await writeTools.propose_customer_deposit.execute({
    order_query: "TRK-101",
    amount: 50,
    treasury_account_code: "1110",
  });
  assert.equal(pDeposit.ok, true);

  const pRefundDep = await writeTools.propose_refund_deposit.execute({
    order_id: ORD_OPEN,
    treasury_account_code: "1110",
    reason: "إلغاء بناء على طلب العميلة",
  });
  assert.equal(pRefundDep.ok, true);

  const pSale = await writeTools.propose_order_sale_posting.execute({
    order_id: ORD_OPEN,
    collection_channel: "cod",
  });
  assert.equal(pSale.ok, true);

  const pReturn = await writeTools.propose_return_or_exchange.execute({
    order_item_id: ORD_ITEM_1,
    mode: "return",
    qty: 1,
    refund_method: "cash",
    reason: "تغيير المقاس",
  });
  assert.equal(pReturn.ok, true);

  const pCourierSet = await writeTools.propose_courier_settlement.execute({
    courier_query: "أحمد السريع",
    payment_method: "cash",
  });
  assert.equal(pCourierSet.ok, true);
  assert.equal(pCourierSet.dry_run_preview.total_cod_lyd, 300);

  const pOpsPromo = await writeTools.propose_catalog_or_ops_action.execute({
    operation: "create_promo_code",
    promo_code: "EID20",
    discount_type: "percent",
    discount_value: 20,
  });
  assert.equal(pOpsPromo.ok, true);

  const pOpsCourier = await writeTools.propose_catalog_or_ops_action.execute({
    operation: "create_courier",
    full_name: "سالم التوصيل",
    phone: "0917777777",
    pin: "4321",
    vehicle_type: "bike",
  });
  assert.equal(pOpsCourier.ok, true);
  assert.equal(pOpsCourier.dry_run_preview.pin_masked, "••••");
  assert.ok(!JSON.stringify(pOpsCourier.dry_run_preview).includes("4321"), "Preview must NEVER expose raw courier PIN");

  // CRITICAL INVARIANT: ZERO mutation RPCs and ZERO ERP table writes during propose_*!
  assert.equal(env.userRpcCalls.length, 0, "propose_* tools MUST NEVER call any mutation RPC directly");
  assert.equal(env.userTableWrites.length, 0, "propose_* tools MUST NEVER write to ERP tables directly");
  assert.equal(capturedProposals.length, 16);
  console.log("[2/8] PASS: All 15 write tools registered, deterministic 3dp LYD math verified, ZERO direct mutations.");

  // =========================================================================
  // TEST 3: Dry-Run Accounting & Security Guards
  // =========================================================================
  const beforeCount = env.db.ai_action_proposals.length;

  // 3a. Unbalanced manual journal entry blocked
  const unbalanced = await writeTools.propose_manual_journal_entry.execute({
    description: "قيد غير متوازن",
    lines: [
      { account_code: "5210", debit: 100, credit: 0 },
      { account_code: "1110", debit: 0, credit: 99.999 },
    ],
  });
  assert.equal(unbalanced.ok, false);
  assert.equal(unbalanced.error_code, "UNBALANCED_JOURNAL_ENTRY");

  // 3b. Group account blocked
  const groupAcct = await writeTools.propose_manual_journal_entry.execute({
    description: "قيد على حساب تجميعي",
    lines: [
      { account_code: "5200", debit: 100, credit: 0 },
      { account_code: "1110", debit: 0, credit: 100 },
    ],
  });
  assert.equal(groupAcct.ok, false);
  assert.equal(groupAcct.error_code, "GROUP_ACCOUNT_POSTING_FORBIDDEN");

  // 3c. Inactive account blocked
  const inactiveAcct = await writeTools.propose_manual_journal_entry.execute({
    description: "قيد على حساب موقوف",
    lines: [
      { account_code: "5299", debit: 100, credit: 0 },
      { account_code: "1110", debit: 0, credit: 100 },
    ],
  });
  assert.equal(inactiveAcct.ok, false);
  assert.equal(inactiveAcct.error_code, "INACTIVE_ACCOUNT");

  // 3d. Protected system control account (INVENTORY) blocked
  const sysInvAcct = await writeTools.propose_manual_journal_entry.execute({
    description: "محاولة تلاعب بالمخزون",
    lines: [
      { account_code: "1130", debit: 100, credit: 0 },
      { account_code: "1110", debit: 0, credit: 100 },
    ],
  });
  assert.equal(sysInvAcct.ok, false);
  assert.equal(sysInvAcct.error_code, "SYSTEM_CONTROL_ACCOUNT_PROTECTED");

  // 3e. >3 decimal places precision blocked
  const badPrecision = await writeTools.propose_manual_journal_entry.execute({
    description: "دقة عشرية خاطئة",
    lines: [
      { account_code: "5210", debit: 10.1234, credit: 0 },
      { account_code: "1110", debit: 0, credit: 10.1234 },
    ],
  });
  assert.equal(badPrecision.ok, false);
  assert.equal(badPrecision.error_code, "INVALID_PRECISION");

  // 3f. Dynamic variant inventory adjustment & zero variance blocked
  const dynAdj = await writeTools.propose_inventory_adjustment.execute({
    sku: "ABY-CUSTOM",
    counted_qty: 5,
    reason: "جرد",
  });
  assert.equal(dynAdj.ok, false);
  assert.equal(dynAdj.error_code, "DYNAMIC_VARIANT_FORBIDDEN");

  const noVarAdj = await writeTools.propose_inventory_adjustment.execute({
    sku: "ABY-BLK-M",
    counted_qty: 10,
    reason: "جرد مطابق",
  });
  assert.equal(noVarAdj.ok, false);
  assert.equal(noVarAdj.error_code, "NO_VARIANCE");

  // 3g. Manager blocked from proposing owner equity
  const managerTools = toolsWrite.buildWriteTools({
    userClient: env.userClient,
    serviceClient: env.serviceClient,
    restaurantId: STORE_A,
    actorUserId: MANAGER_UID,
    actorRole: "manager",
    todayIso: "2026-12-09",
  });
  const mgrEquity = await managerTools.propose_owner_equity.execute({
    type: "drawing",
    amount: 100,
    treasury_account_code: "1110",
  });
  assert.equal(mgrEquity.ok, false);
  assert.equal(mgrEquity.error_code, "FORBIDDEN");

  assert.equal(env.db.ai_action_proposals.length, beforeCount, "Blocked Dry-Runs MUST NOT insert any proposal");
  console.log("[3/8] PASS: Dry-Run guards (unbalanced JE, group/inactive/protected COA, 3dp precision, dynamic variant, manager equity) verified.");

  // =========================================================================
  // TEST 4: Ambiguity Handling (Supplier & Variant return clarification)
  // =========================================================================
  const ambigSup = await writeTools.propose_purchase_invoice.execute({
    supplier_query: "النور",
    payment_method: "cash",
    lines: [{ sku: "ABY-BLK-M", qty: 2, unit_cost: 100 }],
  });
  assert.equal(ambigSup.ok, false);
  assert.equal(ambigSup.needs_clarification, true);
  assert.equal(ambigSup.candidates.length, 2, "Ambiguous supplier must return both candidates");

  const ambigVar = await writeTools.propose_inventory_adjustment.execute({
    variant_query: "ABY-BLK",
    counted_qty: 7,
    reason: "جرد",
  });
  assert.equal(ambigVar.ok, false);
  assert.equal(ambigVar.needs_clarification, true);
  assert.equal(ambigVar.candidates.length, 2, "Ambiguous SKU prefix must return candidate variants");

  assert.equal(env.db.ai_action_proposals.length, beforeCount, "Ambiguous requests MUST NOT insert proposals");
  console.log("[4/8] PASS: Ambiguous supplier & product/variant queries return clarification with candidates.");

  // =========================================================================
  // TEST 5: Signed Proposal Executor — Executes via Caller JWT & Exact RPCs
  // =========================================================================
  const execPurchase = await executor.executeProposal({
    userClient: env.userClient,
    serviceClient: env.serviceClient,
    restaurantId: STORE_A,
    actorUserId: OWNER_UID,
    actorRole: "owner",
    proposalId: pPurchase.proposal_id,
  });
  assert.equal(execPurchase.ok, true);
  assert.equal(execPurchase.httpStatus, 200);
  assert.equal(execPurchase.body.status, "executed");
  assert.equal(env.userRpcCalls.length, 1);
  assert.equal(env.userRpcCalls[0].fn, "post_purchase_invoice");
  assert.equal(env.userRpcCalls[0].params.p_restaurant_id, STORE_A);
  assert.equal(env.userRpcCalls[0].params.p_supplier_id, SUP_1);
  assert.equal(env.userRpcCalls[0].params.p_currency_code, "USD");
  assert.equal(env.userRpcCalls[0].params.p_exchange_rate, 5);
  assert.equal(env.userRpcCalls[0].params.p_idempotency_key, pPurchase.idempotency_key);

  const execManualJe = await executor.executeProposal({
    userClient: env.userClient,
    serviceClient: env.serviceClient,
    restaurantId: STORE_A,
    actorUserId: OWNER_UID,
    actorRole: "owner",
    proposalId: pManualJe.proposal_id,
  });
  assert.equal(execManualJe.ok, true);
  assert.equal(env.userRpcCalls[1].fn, "ai_post_manual_journal_entry");
  assert.equal(env.userRpcCalls[1].params.p_lines.length, 2);

  const execCreateSup = await executor.executeProposal({
    userClient: env.userClient,
    serviceClient: env.serviceClient,
    restaurantId: STORE_A,
    actorUserId: OWNER_UID,
    actorRole: "owner",
    proposalId: pCreateSup.proposal_id,
  });
  assert.equal(execCreateSup.ok, true);
  assert.equal(env.userTableWrites.length, 1);
  assert.equal(env.userTableWrites[0].table, "suppliers");

  // Verify immutable audit logs recorded `proposal_executed`
  const execLogs = env.db.ai_action_logs.filter((l) => l.event_type === "proposal_executed");
  assert.equal(execLogs.length, 3);
  console.log("[5/8] PASS: Signed Proposal Executor executes via caller JWT with exact verified RPC params & logs audit trail.");

  // =========================================================================
  // TEST 6: Double-Execution, Expiry, Cancel, Cross-Tenant & Owner-Only Guards
  // =========================================================================
  const rpcCountBeforeGuards = env.userRpcCalls.length;

  // 6a. Double execution MUST be rejected (409) without calling RPC again
  const doubleExec = await executor.executeProposal({
    userClient: env.userClient,
    serviceClient: env.serviceClient,
    restaurantId: STORE_A,
    actorUserId: OWNER_UID,
    actorRole: "owner",
    proposalId: pPurchase.proposal_id,
  });
  assert.equal(doubleExec.ok, false);
  assert.equal(doubleExec.httpStatus, 409);
  assert.equal(doubleExec.body.error_code, "PROPOSAL_ALREADY_EXECUTED");

  // 6b. Expired proposal MUST be rejected (410), marked expired, and NOT executed
  const expiredExec = await executor.executeProposal({
    userClient: env.userClient,
    serviceClient: env.serviceClient,
    restaurantId: STORE_A,
    actorUserId: OWNER_UID,
    actorRole: "owner",
    proposalId: pOpex.proposal_id,
    nowMs: Date.now() + 15 * 60 * 1000, // 15 minutes later (> 10m TTL)
  });
  assert.equal(expiredExec.ok, false);
  assert.equal(expiredExec.httpStatus, 410);
  assert.equal(expiredExec.body.error_code, "PROPOSAL_EXPIRED");
  const expiredRow = env.db.ai_action_proposals.find((p) => p.id === pOpex.proposal_id);
  assert.equal(expiredRow.status, "expired");

  // 6c. Cancel pending proposal -> subsequent execute MUST fail (409 PROPOSAL_CANCELLED)
  const cancelRes = await executor.cancelProposal({
    userClient: env.userClient,
    serviceClient: env.serviceClient,
    restaurantId: STORE_A,
    actorUserId: OWNER_UID,
    actorRole: "owner",
    proposalId: pCoa.proposal_id,
  });
  assert.equal(cancelRes.ok, true);
  assert.equal(cancelRes.httpStatus, 200);
  assert.equal(cancelRes.body.status, "cancelled");

  const execCancelled = await executor.executeProposal({
    userClient: env.userClient,
    serviceClient: env.serviceClient,
    restaurantId: STORE_A,
    actorUserId: OWNER_UID,
    actorRole: "owner",
    proposalId: pCoa.proposal_id,
  });
  assert.equal(execCancelled.ok, false);
  assert.equal(execCancelled.httpStatus, 409);
  assert.equal(execCancelled.body.error_code, "PROPOSAL_CANCELLED");

  // 6d. Cross-tenant execution attempt MUST fail (404)
  const crossTenant = await executor.executeProposal({
    userClient: env.userClient,
    serviceClient: env.serviceClient,
    restaurantId: STORE_B,
    actorUserId: OWNER_UID,
    actorRole: "owner",
    proposalId: pSale.proposal_id,
  });
  assert.equal(crossTenant.ok, false);
  assert.equal(crossTenant.httpStatus, 404);

  // 6e. Manager attempting to execute owner_only equity proposal MUST fail (403)
  const mgrExecEquity = await executor.executeProposal({
    userClient: env.userClient,
    serviceClient: env.serviceClient,
    restaurantId: STORE_A,
    actorUserId: MANAGER_UID,
    actorRole: "manager",
    proposalId: pEquity.proposal_id,
  });
  assert.equal(mgrExecEquity.ok, false);
  assert.equal(mgrExecEquity.httpStatus, 403);

  assert.equal(env.userRpcCalls.length, rpcCountBeforeGuards, "Blocked executions MUST NEVER invoke any RPC");
  console.log("[6/8] PASS: Double-execution, expiry, cancellation, cross-tenant & owner-only guards verified.");

  // =========================================================================
  // TEST 7: Failed RPC Execution -> Marks `failed` + Appends `proposal_failed`
  // =========================================================================
  env.setFailNextRpc("PERIOD_CLOSED: الفترة المحاسبية مغلقة");
  const failedExec = await executor.executeProposal({
    userClient: env.userClient,
    serviceClient: env.serviceClient,
    restaurantId: STORE_A,
    actorUserId: OWNER_UID,
    actorRole: "owner",
    proposalId: pInvAdj.proposal_id,
  });
  assert.equal(failedExec.ok, false);
  assert.equal(failedExec.httpStatus, 400);
  assert.equal(failedExec.body.status, "failed");
  assert.ok(failedExec.body.error.includes("PERIOD_CLOSED"));
  const failedRow = env.db.ai_action_proposals.find((p) => p.id === pInvAdj.proposal_id);
  assert.equal(failedRow.status, "failed");
  const failLogs = env.db.ai_action_logs.filter((l) => l.proposal_id === pInvAdj.proposal_id && l.event_type === "proposal_failed");
  assert.equal(failLogs.length, 1);
  console.log("[7/8] PASS: Failed RPC execution transitions proposal to failed & appends immutable audit log.");

  // =========================================================================
  // TEST 8: System Prompt HITL Enforcement in index.ts
  // =========================================================================
  const sysPrompt = edgeIndex.buildCopilotSystemPrompt("Orbit Boutique Women", "2026-12-09");
  assert.ok(sysPrompt.includes("propose_*"), "System prompt must instruct LLM to call propose_* tools");
  assert.ok(sysPrompt.includes("اعتماد وتنفيذ"), "System prompt must enforce human approval button");
  assert.ok(!sysPrompt.includes("مطعم"), "System prompt must refer to boutique/store, never restaurant");
  console.log("[8/8] PASS: System Prompt HITL enforcement verified.");

  console.log("PASS: tests/test_v78_p3_write_proposals.mjs");
} finally {
  fs.rmSync(tmpDir, { recursive: true, force: true });
}
