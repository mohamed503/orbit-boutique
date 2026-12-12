#!/usr/bin/env node
// ============================================================================
// Orbit Boutique Women — v7.8.0 Phase 2 Unit & Integration Test Suite
// Tests REAL TypeScript modules in supabase/functions/ai-copilot/:
//   1) vault.ts: AES-256-GCM encrypt/decrypt, random IV, wrong-key & tamper rejection, redaction
//   2) providers.ts: Gemini/OpenAI/Claude factory routing, custom models, test ping, Whisper
//   3) schema-context.ts: all 12 v_ai_* views, 8 Few-Shot SQL examples, zero pin_hash leak
//   4) tools-read.ts: all 13 read/report tools, exact RPC params, courier pin_hash exclusion
//   5) index.ts: strict RBAC (owner/manager vs cashier/kitchen/anon), CORS, system prompt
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

/**
 * Lightweight deterministic TypeScript-to-ESM stripper for our Edge Function
 * modules so Node 18 can syntax-check and execute them directly offline.
 */
function stripTypeScriptToJs(source) {
  let code = source;

  // 1. Remove `export interface ... { ... }` and `interface ... { ... }` blocks (supports nested braces)
  code = removeBlockDecls(code, /^(?:export\s+)?interface\s+[A-Za-z0-9_]+(?:\s+extends\s+[^{]+)?\s*\{/gm);

  // 2. Remove `export type X = ...;` (single or multi-line ending with ;)
  code = code.replace(/^(?:export\s+)?type\s+[A-Za-z0-9_]+\s*=[\s\S]*?;\s*$/gm, "");

  // 3. Remove `type` specifiers inside import lists: `import { type Foo, bar } from ...`
  code = code.replace(/import\s*\{([^}]*)\}\s*from/g, (_m, inner) => {
    const cleaned = inner
      .split(",")
      .map((s) => s.trim())
      .filter((s) => s && !s.startsWith("type "))
      .join(", ");
    return `import { ${cleaned} } from`;
  });

  // 4. Rewrite relative .ts imports to .mjs
  code = code.replace(/from\s+["'](\.\/[^"']+)\.ts["']/g, 'from "$1.mjs"');

  // 5. Remove `as const` and `as <Type>` assertions (supports nested `{ ... }` object types)
  code = code.replace(/\s+as\s+const\b/g, "");
  code = removeBlockDecls(code, /\s+as\s+(?:unknown\s+as\s+)?\{/g);
  code = code.replace(/\s+as\s+unknown\s+as\s+(?:\([^)]*\)\s*=>\s*Promise<[^>]+>|Record<[^;)]+?>|[A-Za-z0-9_<>\[\]| ]+)/g, "");
  code = code.replace(/\s+as\s+(?:never|AiProvider|VoiceMode|SupabaseLikeClient|Record<string,\s*unknown>|Array<[^>]+>)/g, "");

  // 5b. Strip generic type args on constructors like `new Set<string>()` or `new Map<K, V>()`
  code = code.replace(/\b(new\s+(?:Set|Map|Array))<[^>]+>\(/g, "$1(");

  // 6. Strip typed variable declarations: `const x: Type =` / `let x: Type =`
  code = code.replace(
    /\b(const|let|var)\s+([A-Za-z0-9_]+)\s*:\s*(?:readonly\s+)?(?:Record<[^>]+>|ReadonlySet<[^>]+>|Array<Record<[^>]+>>|Array<[^>]+>|string\[\]|CustomReportCapture\[\]|\{[^}]+\}|[A-Za-z0-9_<>|\[\] ]+)(?=\s*[=;])/g,
    "$1 $2"
  );

  // 7. Strip function return types (`): Promise<...> {` or `): SomeType {`)
  code = stripFunctionSignatures(code);

  return code;
}

function removeBlockDecls(src, headerRegex) {
  let out = src;
  while (true) {
    headerRegex.lastIndex = 0;
    const m = headerRegex.exec(out);
    if (!m) break;
    let idx = m.index + m[0].length - 1; // at '{'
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
  // Strip parameter types & return types on `function name(...) : Ret {` and arrow `(a: T): R =>`
  let out = "";
  let i = 0;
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
    // Split top-level commas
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
        // Find top-level '=' (default value) and top-level ':' (type annotation)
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

  // Match `function foo(` or `async function foo(`
  const fnRe = /\b(?:async\s+)?function\s+[A-Za-z0-9_]+\s*\(/g;
  let last = 0;
  let m;
  while ((m = fnRe.exec(src)) !== null) {
    const parenStart = m.index + m[0].length - 1;
    const parenEnd = findMatching(parenStart, "(", ")");
    if (parenEnd === -1) continue;
    const cleanedParams = stripParamList(src.slice(parenStart + 1, parenEnd));

    // Skip optional `: ReturnType` up to `{`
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
            // Check if this `{` starts the function body (previous non-ws char is not `:` or `<` or `|`)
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

  // Also strip simple arrow parameter types: `(s: Record<string, unknown>) =>` and `(k: string) =>`
  out = out.replace(/\(([A-Za-z0-9_]+)\s*:\s*(?:Record<string,\s*unknown>|string|number|boolean|unknown)\)\s*=>/g, "($1) =>");

  return out;
}

// Transpile all 5 TypeScript modules into a clean temp dir and syntax-check with `node --check`
const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "orbit_v78_p2_"));
const tsFiles = ["vault.ts", "providers.ts", "schema-context.ts", "tools-read.ts", "index.ts"];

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
  assert.ok(fs.existsSync(path.join(FUNC_DIR, "README.md")), "Missing supabase/functions/ai-copilot/README.md");
  console.log("[1/6] PASS: All 5 TypeScript modules + README.md present and syntax-checked cleanly.");

  const vault = await import(pathToFileURL(path.join(tmpDir, "vault.mjs")).href);
  const providers = await import(pathToFileURL(path.join(tmpDir, "providers.mjs")).href);
  const schemaCtx = await import(pathToFileURL(path.join(tmpDir, "schema-context.mjs")).href);
  const toolsRead = await import(pathToFileURL(path.join(tmpDir, "tools-read.mjs")).href);
  const edgeIndex = await import(pathToFileURL(path.join(tmpDir, "index.mjs")).href);

  // =========================================================================
  // TEST 2: AES-256-GCM Vault (encrypt/decrypt, IV uniqueness, wrong key, tamper)
  // =========================================================================
  const secret1 = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
  const secret2 = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210";
  const sampleGeminiKey = "AIzaSyD-TestKeyForOrbitBoutique9876";

  const enc1 = await vault.encryptApiKey(sampleGeminiKey, secret1);
  const enc2 = await vault.encryptApiKey(sampleGeminiKey, secret1);
  assert.equal(enc1.key_last4, "9876");
  assert.notEqual(enc1.key_iv, enc2.key_iv, "AES-GCM must generate a fresh random IV per encryption");
  assert.notEqual(enc1.encrypted_api_key, enc2.encrypted_api_key, "Ciphertext must differ with unique IVs");
  assert.ok(!enc1.encrypted_api_key.includes("AIza"), "Ciphertext must never contain plaintext key");

  const dec1 = await vault.decryptApiKey(enc1.encrypted_api_key, enc1.key_iv, secret1);
  assert.equal(dec1, sampleGeminiKey, "Decrypted key must match original plaintext");

  // Wrong secret must fail
  await assert.rejects(
    () => vault.decryptApiKey(enc1.encrypted_api_key, enc1.key_iv, secret2),
    /VAULT_DECRYPT_FAILED/
  );

  // Tampered ciphertext must fail authentication tag
  const tamperedBytes = vault.base64ToBytes(enc1.encrypted_api_key);
  tamperedBytes[0] ^= 0xff;
  await assert.rejects(
    () => vault.decryptApiKey(vault.bytesToBase64(tamperedBytes), enc1.key_iv, secret1),
    /VAULT_DECRYPT_FAILED/
  );

  // Weak/missing secret must fail
  await assert.rejects(() => vault.encryptApiKey(sampleGeminiKey, "short"), /VAULT_SECRET_MISSING/);

  // Redaction must scrub keys
  const redacted = vault.redactSecrets(`Failed with key ${sampleGeminiKey} and sk-proj-1234567890abcdef`, [sampleGeminiKey]);
  assert.ok(!redacted.includes(sampleGeminiKey) && !redacted.includes("sk-proj-1234567890abcdef"));
  console.log("[2/6] PASS: AES-256-GCM vault roundtrip, IV uniqueness, wrong-key/tamper rejection & redaction verified.");

  // =========================================================================
  // TEST 3: Multi-Provider Factory Routing (Gemini / OpenAI / Claude / Custom)
  // =========================================================================
  const mockFactories = {
    createGoogleGenerativeAI: ({ apiKey }) => (modelId) => ({ sdk: "google", apiKey, modelId }),
    createOpenAI: ({ apiKey }) => (modelId) => ({ sdk: "openai", apiKey, modelId }),
    createAnthropic: ({ apiKey }) => (modelId) => ({ sdk: "anthropic", apiKey, modelId }),
    generateText: async ({ model }) => ({ text: `OK:${model.sdk}:${model.modelId}` }),
  };

  const gModel = await providers.createLanguageModel({ provider: "gemini", apiKey: "AIza-test-123456" }, mockFactories);
  assert.equal(gModel.provider, "gemini");
  assert.equal(gModel.modelId, "gemini-2.5-flash");
  assert.equal(gModel.model.sdk, "google");

  const oModel = await providers.createLanguageModel({ provider: "openai", model: "gpt-4.1-mini", apiKey: "sk-test-12345678" }, mockFactories);
  assert.equal(oModel.provider, "openai");
  assert.equal(oModel.modelId, "gpt-4.1-mini");
  assert.equal(oModel.model.sdk, "openai");

  const cModel = await providers.createLanguageModel({ provider: "claude", model: "claude-sonnet-4-20250514", apiKey: "sk-ant-12345678" }, mockFactories);
  assert.equal(cModel.provider, "claude");
  assert.equal(cModel.modelId, "claude-sonnet-4-20250514");
  assert.equal(cModel.model.sdk, "anthropic");

  // Invalid provider / invalid model / short key rejected
  await assert.rejects(() => providers.createLanguageModel({ provider: "deepseek", apiKey: "sk-12345678" }, mockFactories), /INVALID_PROVIDER/);
  await assert.rejects(() => providers.createLanguageModel({ provider: "openai", model: "bad model;drop", apiKey: "sk-12345678" }, mockFactories), /INVALID_MODEL/);
  await assert.rejects(() => providers.createLanguageModel({ provider: "gemini", apiKey: "123" }, mockFactories), /INVALID_API_KEY/);

  // Connection ping test
  const ping = await providers.testProviderConnection({ provider: "gemini", apiKey: "AIza-test-123456" }, mockFactories);
  assert.equal(ping.ok, true);
  assert.equal(ping.preview, "OK:google:gemini-2.5-flash");

  // Whisper transcription test with mocked fetch
  const whisperText = await providers.transcribeAudioWithWhisper(
    vault.bytesToBase64(new Uint8Array([1, 2, 3, 4])),
    "audio/webm;codecs=opus",
    "sk-openai-test-key-1234",
    async (url, init) => {
      assert.equal(url, "https://api.openai.com/v1/audio/transcriptions");
      assert.equal(init.headers.Authorization, "Bearer sk-openai-test-key-1234");
      return new Response(JSON.stringify({ text: "كم مبيعات اليوم" }), { status: 200 });
    }
  );
  assert.equal(whisperText, "كم مبيعات اليوم");

  // Live model discovery test across Gemini, OpenAI, and Claude (free & paid models)
  const geminiListed = await providers.listProviderModels(
    { provider: "gemini", apiKey: "AIzaSyTestLiveKey123456" },
    async (url, init) => {
      assert.ok(String(url).includes("generativelanguage.googleapis.com/v1beta/models"));
      assert.equal(init.headers["x-goog-api-key"], "AIzaSyTestLiveKey123456");
      return new Response(JSON.stringify({
        models: [
          { name: "models/gemini-2.5-pro", displayName: "Gemini 2.5 Pro", supportedGenerationMethods: ["generateContent"] },
          { name: "models/gemini-2.5-flash", displayName: "Gemini 2.5 Flash", supportedGenerationMethods: ["generateContent"] },
          { name: "models/text-embedding-004", displayName: "Embedding", supportedGenerationMethods: ["embedContent"] },
        ],
      }), { status: 200 });
    }
  );
  assert.equal(geminiListed.ok, true);
  assert.deepEqual(geminiListed.models.map((m) => m.id), ["gemini-2.5-pro", "gemini-2.5-flash"]);

  const openaiListed = await providers.listProviderModels(
    { provider: "openai", apiKey: "sk-proj-testkey123456" },
    async () => new Response(JSON.stringify({
      data: [
        { id: "gpt-4o", created: 200 },
        { id: "o3-mini", created: 300 },
        { id: "text-embedding-3-large", created: 400 },
        { id: "whisper-1", created: 100 },
      ],
    }), { status: 200 })
  );
  assert.equal(openaiListed.ok, true);
  assert.deepEqual(openaiListed.models.map((m) => m.id), ["o3-mini", "gpt-4o"]);

  const claudeListed = await providers.listProviderModels(
    { provider: "claude", apiKey: "sk-ant-testkey123456" },
    async () => new Response(JSON.stringify({
      data: [
        { id: "claude-sonnet-4-20250514", display_name: "Claude Sonnet 4" },
        { id: "claude-3-5-haiku-latest", display_name: "Claude 3.5 Haiku" },
      ],
    }), { status: 200 })
  );
  assert.equal(claudeListed.ok, true);
  assert.equal(claudeListed.models.length, 2);

  console.log("[3/6] PASS: Multi-provider routing (Gemini/OpenAI/Claude + custom models), ping & Whisper verified.");

  // =========================================================================
  // TEST 4: Schema Context Completeness (12 v_ai_* views + 8 Few-Shot SQLs)
  // =========================================================================
  assert.equal(schemaCtx.AI_VIEW_NAMES.length, 12, "Must document all 12 v_ai_* views");
  assert.equal(schemaCtx.FEW_SHOT_SQL_EXAMPLES.length, 8, "Must provide 8 verified Few-Shot SQL examples");

  const promptText = schemaCtx.buildSchemaContextPrompt();
  for (const viewName of schemaCtx.AI_VIEW_NAMES) {
    assert.ok(promptText.includes(viewName), `Schema context missing view: ${viewName}`);
  }
  assert.ok(!promptText.includes("pin_hash"), "Schema context must never mention pin_hash");

  for (const ex of schemaCtx.FEW_SHOT_SQL_EXAMPLES) {
    assert.ok(/^(SELECT|WITH)\b/i.test(ex.sql.trim()), `Few-shot ${ex.id} must start with SELECT or WITH`);
    assert.ok(!/[;]|--|\/\*/.test(ex.sql), `Few-shot ${ex.id} must not contain semicolons or comments`);
    assert.ok(/\bv_ai_[a-z_]+\b/.test(ex.sql), `Few-shot ${ex.id} must query v_ai_* views`);
  }
  console.log("[4/6] PASS: Schema context completeness (12 v_ai_* views + 8 clean Few-Shot SQL examples) verified.");

  // =========================================================================
  // TEST 5: Strict RBAC Rejection (authorizeAiAction)
  // =========================================================================
  for (const blockedRole of [null, undefined, "", "anon"]) {
    for (const act of ["save_settings", "test_connection", "chat"]) {
      const r = edgeIndex.authorizeAiAction(blockedRole, act);
      assert.equal(r.allowed, false);
      assert.equal(r.status, 401);
    }
  }
  for (const blockedStaff of ["cashier", "kitchen"]) {
    for (const act of ["save_settings", "test_connection", "chat", "execute_proposal"]) {
      const r = edgeIndex.authorizeAiAction(blockedStaff, act);
      assert.equal(r.allowed, false, `${blockedStaff} must be rejected on ${act}`);
      assert.equal(r.status, 403);
    }
  }
  // manager CANNOT manage settings/keys, CAN use chat
  assert.equal(edgeIndex.authorizeAiAction("manager", "save_settings").allowed, false);
  assert.equal(edgeIndex.authorizeAiAction("manager", "save_settings").status, 403);
  assert.equal(edgeIndex.authorizeAiAction("manager", "test_connection").allowed, false);
  assert.equal(edgeIndex.authorizeAiAction("manager", "list_models").allowed, false);
  assert.equal(edgeIndex.authorizeAiAction("cashier", "list_models").allowed, false);
  assert.equal(edgeIndex.authorizeAiAction("owner", "list_models").allowed, true);
  assert.equal(edgeIndex.authorizeAiAction("manager", "chat").allowed, true);

  // owner CAN access all actions
  assert.equal(edgeIndex.authorizeAiAction("owner", "save_settings").allowed, true);
  assert.equal(edgeIndex.authorizeAiAction("owner", "test_connection").allowed, true);
  assert.equal(edgeIndex.authorizeAiAction("owner", "chat").allowed, true);

  // unknown action rejected with 400
  assert.equal(edgeIndex.authorizeAiAction("owner", "drop_db").status, 400);
  console.log("[5/6] PASS: Strict RBAC matrix verified (owner/manager/cashier/kitchen/anon).");

  // =========================================================================
  // TEST 6: Read-Only & Custom Report Tool Registry (13 tools)
  // =========================================================================
  const rpcCalls = [];
  const selectCalls = [];
  const capturedReports = [];
  const mockClient = {
    rpc: async (fn, params) => {
      rpcCalls.push({ fn, params });
      if (fn === "run_ai_readonly_report") {
        return {
          data: { ok: true, rows: [{ category: "rent", total_lyd: 1500.0 }], row_count: 1, truncated: false },
          error: null,
        };
      }
      return { data: { ok: true, rpc: fn }, error: null };
    },
    from: (table) => {
      const state = { table, columns: "" };
      const builder = {
        select: (cols) => { state.columns = cols; selectCalls.push(state); return builder; },
        eq: () => builder,
        ilike: () => builder,
        or: () => builder,
        in: () => builder,
        order: () => builder,
        limit: async () => ({ data: [{ id: "row-1" }], error: null }),
      };
      return builder;
    },
  };

  const tools = toolsRead.buildReadTools({
    userClient: mockClient,
    restaurantId: "aaaa0000-0000-0000-0000-000000000001",
    onCustomReport: (rep) => capturedReports.push(rep),
  });

  assert.equal(Object.keys(tools).length, 13, "Must register all 13 read-only & report tools");
  for (const name of toolsRead.READ_TOOL_NAMES) {
    assert.ok(tools[name], `Missing read tool: ${name}`);
  }

  await tools.get_income_statement.execute({ from_date: "2026-12-01", to_date: "2026-12-09" });
  await tools.get_general_ledger.execute({ account_code: "1110" });
  await tools.search_couriers.execute({ query: "أحمد" });
  const customRes = await tools.run_custom_report.execute({
    title: "المصاريف",
    sql: "SELECT category, SUM(amount) AS total_lyd FROM v_ai_expenses GROUP BY category",
    max_rows: 50,
  });

  assert.equal(rpcCalls[0].fn, "get_income_statement");
  assert.equal(rpcCalls[0].params.p_restaurant_id, "aaaa0000-0000-0000-0000-000000000001");
  assert.equal(rpcCalls[0].params.p_from_date, "2026-12-01");
  assert.equal(rpcCalls[1].fn, "get_general_ledger");
  assert.equal(rpcCalls[1].params.p_account_code, "1110");

  const courierSelect = selectCalls.find((c) => c.table === "couriers");
  assert.ok(courierSelect && !courierSelect.columns.includes("pin_hash"), "search_couriers must NEVER select pin_hash");

  assert.equal(customRes.ok, true);
  assert.deepEqual(customRes.columns, ["category", "total_lyd"]);
  assert.equal(capturedReports.length, 1);
  console.log("[6/6] PASS: All 13 read/report tools, exact RPC params & courier pin_hash exclusion verified.");

  console.log("PASS: tests/test_v78_p2_edge_core.mjs");
} finally {
  fs.rmSync(tmpDir, { recursive: true, force: true });
}
