#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

echo "=== v7.8.0 Phase 4: Admin UI Copilot, CSP, RBAC & CSV Injection Tests ==="

# 1. Node syntax checks on Phase 4 JS files
echo "[1/7] Checking JS syntax..."
node --check js/admin-ai-copilot.js
node --check js/supabase-client.js
node --check js/admin-app.js
echo "  PASS: JS syntax valid."

# 2. Verify _headers Permissions-Policy & strict CSP connect-src
echo "[2/7] Checking _headers Permissions-Policy & CSP..."
grep -Fq "Permissions-Policy: camera=(), microphone=(self), payment=()" _headers || {
  echo "FAIL: _headers missing microphone=(self) Permissions-Policy"
  exit 1
}
grep -Fq "connect-src 'self' https://*.supabase.co wss://*.supabase.co;" _headers || {
  echo "FAIL: _headers connect-src was unexpectedly modified"
  exit 1
}
echo "  PASS: _headers microphone=(self) enabled and strict CSP preserved."

# 3. Verify static audit (5/5 PASS) + zero inline handlers / zero CDNs in admin-ai-copilot.js
echo "[3/7] Running audit_static_and_syntax.sh and CSP checks on admin-ai-copilot.js..."
/bin/bash "$ROOT/tests/audit_static_and_syntax.sh"
if grep -En "on(click|change|submit|input|load|error)=" js/admin-ai-copilot.js; then
  echo "FAIL: Inline event handler found in js/admin-ai-copilot.js"
  exit 1
fi
if grep -En "cdn\.|unpkg\.com|jsdelivr\.net|cdnjs\.|fonts\.googleapis\.com|esm\.sh" js/admin-ai-copilot.js; then
  echo "FAIL: External CDN URL found in js/admin-ai-copilot.js"
  exit 1
fi
echo "  PASS: Zero inline handlers and zero external CDNs."

# 4. Verify script load order & hidden-by-default Copilot DOM in admin.html
echo "[4/7] Checking admin.html script order and hidden-by-default Copilot UI..."
node - << 'EOF'
const fs = require('fs');
const html = fs.readFileSync('admin.html', 'utf8');
const idxAi = html.indexOf('js/admin-ai-copilot.js');
const idxApp = html.indexOf('js/admin-app.js');
if (idxAi === -1 || idxApp === -1 || idxAi >= idxApp) {
  console.error('FAIL: admin-ai-copilot.js must be loaded before admin-app.js');
  process.exit(1);
}
if (!html.includes('id="aiCopilotToggleBtn"') || !html.includes('id="aiCopilotDrawer"')) {
  console.error('FAIL: Missing aiCopilotToggleBtn or aiCopilotDrawer in admin.html');
  process.exit(1);
}
if (html.includes('مطعم')) {
  console.error('FAIL: Found restaurant terminology (مطعم) in admin.html');
  process.exit(1);
}
console.log('  PASS: admin.html script order & DOM verified.');
EOF

# 5. Verify supabase-client.js exposes invokeAiCopilot & fetchAiProviderSettings without secret columns
echo "[5/7] Checking supabase-client.js AI Copilot helpers & zero secret exposure..."
node - << 'EOF'
const fs = require('fs');
const scSrc = fs.readFileSync('js/supabase-client.js', 'utf8');
const sc = require('./js/supabase-client.js');
if (typeof sc.invokeAiCopilot !== 'function') {
  console.error('FAIL: invokeAiCopilot not exported from supabase-client.js');
  process.exit(1);
}
if (typeof sc.fetchAiProviderSettings !== 'function') {
  console.error('FAIL: fetchAiProviderSettings not exported from supabase-client.js');
  process.exit(1);
}
if (/encrypted_api_key|key_iv/.test(scSrc)) {
  console.error('FAIL: Secret column reference found in js/supabase-client.js');
  process.exit(1);
}
if (!scSrc.includes('/functions/v1/ai-copilot')) {
  console.error('FAIL: Edge Function endpoint /functions/v1/ai-copilot missing');
  process.exit(1);
}
console.log('  PASS: supabase-client.js AI Copilot API verified.');
EOF

# 6. Unit tests: RBAC (cashier exclusion), Owner settings rendering, 3dp LYD, CSV formula injection neutralization
echo "[6/7] Running Node unit tests for RBAC, Owner Settings, 3dp LYD & CSV neutralization..."
node - << 'EOF'
const assert = require('assert');
const fs = require('fs');
const Copilot = require('./js/admin-ai-copilot.js');

// RBAC: Copilot access (owner + manager ONLY; strictly false for cashier)
assert.strictEqual(Copilot.canAccessCopilot('owner'), true);
assert.strictEqual(Copilot.canAccessCopilot('manager'), true);
assert.strictEqual(Copilot.canAccessCopilot('OWNER'), true);
assert.strictEqual(Copilot.canAccessCopilot('cashier'), false);
assert.strictEqual(Copilot.canAccessCopilot('kitchen'), false);
assert.strictEqual(Copilot.canAccessCopilot(''), false);
assert.strictEqual(Copilot.canAccessCopilot(null), false);

// RBAC: Owner Settings (owner ONLY)
assert.strictEqual(Copilot.canManageAiSettings('owner'), true);
assert.strictEqual(Copilot.canManageAiSettings('manager'), false);
assert.strictEqual(Copilot.canManageAiSettings('cashier'), false);
assert.strictEqual(Copilot.renderOwnerSettingsSection('cashier'), '');
assert.strictEqual(Copilot.renderOwnerSettingsSection('manager'), '');

const ownerHtml = Copilot.renderOwnerSettingsSection('owner');
assert.ok(ownerHtml.includes('ownerAiSettingsCard'), 'Owner settings card missing');
assert.ok(ownerHtml.includes('aiSaveSettingsBtn'), 'Save settings button missing');
assert.ok(ownerHtml.includes('aiTestConnectionBtn'), 'Test connection button missing');
assert.ok(ownerHtml.includes('aiVoiceModeSelect'), 'Voice mode selector missing');
assert.ok(ownerHtml.includes('aiRefreshModelsBtn'), 'Refresh models button missing');
assert.ok(!/on(click|change|submit)=/i.test(ownerHtml), 'Inline handler found in Owner settings HTML');

// 3dp LYD formatting
assert.strictEqual(Copilot.formatLyd3(125.5), '125.500 د.ل');
assert.strictEqual(Copilot.formatLyd3(0), '0.000 د.ل');
assert.strictEqual(Copilot.formatLyd3(19.9994), '19.999 د.ل');

// CSV formula-injection neutralization (=, +, -, @, \t, \r, and leading spaces)
const payloads = [
  '=SUM(A1:A10)',
  "+cmd|' /C calc'!A0",
  '-1+1',
  '@SUM(1+1)',
  '\t=1+1',
  '\r=1+1',
  '  =HYPERLINK("http://evil.example")'
];
for (const p of payloads) {
  const safe = Copilot.sanitizeCsvCell(p);
  assert.ok(safe.startsWith('"\''), `Formula payload not neutralized: ${p} -> ${safe}`);
}

const csv = Copilot.buildCsvContent(
  [{ key: 'name', label: 'المنتج' }, { key: 'formula', label: 'ملاحظة' }, { key: 'total', label: 'الإجمالي' }],
  [{ name: 'فستان سهرة', formula: '=CMD()', total: '250.000' }]
);
assert.ok(csv.startsWith('\uFEFF'), 'CSV missing UTF-8 BOM');
assert.ok(csv.includes('"\'=CMD()"'), 'CSV body formula not neutralized');

// Domain terminology check
const copilotSrc = fs.readFileSync('js/admin-ai-copilot.js', 'utf8');
assert.ok(!copilotSrc.includes('مطعم'), 'Found restaurant terminology (مطعم) in js/admin-ai-copilot.js');

console.log('  PASS: All RBAC, Owner Settings, 3dp LYD, and CSV injection tests passed.');
EOF

# 7. Verify admin-app.js mounts AiCopilot safely and preserves cashier restrictions
echo "[7/7] Verifying admin-app.js integration..."
grep -Fq "window.OrbitAdminAiCopilot" js/admin-app.js || { echo "FAIL: OrbitAdminAiCopilot not referenced in admin-app.js"; exit 1; }
grep -Fq "AiCopilot.renderOwnerSettingsSection(uiState.role)" js/admin-app.js || { echo "FAIL: renderOwnerSettingsSection not wired in admin-app.js"; exit 1; }
grep -Fq "AiCopilot.syncUi(" js/admin-app.js || { echo "FAIL: AiCopilot.syncUi not wired in admin-app.js"; exit 1; }
echo "  PASS: admin-app.js integration verified."

echo "=== ALL PHASE 4 UI, CSP, RBAC & CSV TESTS PASSED (7/7) ==="
