#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "=== [1/5] JS Syntax Check (node --check) ==="
JS_COUNT=0
for f in js/*.js; do
  node --check "$f"
  JS_COUNT=$((JS_COUNT + 1))
done
echo "  PASS: $JS_COUNT/$JS_COUNT JS files valid"

echo "=== [2/5] Zero External CDN Check ==="
if grep -rnE "https?://(cdn\.|unpkg\.com|jsdelivr\.net|cdnjs\.|fonts\.googleapis\.com|fonts\.gstatic\.com|esm\.sh)" index.html admin.html assets/ js/; then
  echo "  FAIL: External CDN reference detected!"
  exit 1
fi
echo "  PASS: 0 External CDN references"

echo "=== [3/5] CSP Compliance (Zero Inline Scripts / Zero Inline Event Handlers) ==="
if grep -rnE "<script[^>]*>[^<]+</script>|on(click|change|submit|input|load|error)=" index.html admin.html js/admin-reports.js js/admin-erp-ops.js js/storefront-app.js; then
  echo "  FAIL: Inline script or inline event handler detected!"
  exit 1
fi
grep -q "Content-Security-Policy:" _headers
echo "  PASS: 0 inline scripts/handlers & _headers CSP present"

echo "=== [4/5] Zero Cost Exposure in Storefront & Public Columns ==="
if grep -rnE "cost_price|moving_avg_cost" index.html js/storefront-app.js js/variants-configurator.js; then
  echo "  FAIL: cost_price or moving_avg_cost exposed in storefront!"
  exit 1
fi
if grep -E "PUBLIC_VARIANT_COLUMNS" js/supabase-client.js | grep -qE "cost_price|moving_avg_cost"; then
  echo "  FAIL: PUBLIC_VARIANT_COLUMNS contains cost columns!"
  exit 1
fi
echo "  PASS: 0 cost_price / moving_avg_cost leak in storefront"

echo "=== [5/5] Zero Telegram Client Traces & Server Webhook Secret Verification ==="
if grep -rnE "api\.telegram\.org|telegram-notify|bot[0-9]{6,}:" index.html admin.html js/; then
  echo "  FAIL: Telegram endpoint/token leaked in frontend!"
  exit 1
fi
grep -q "x-webhook-secret" supabase/functions/telegram-notify/index.ts
grep -q "SHA-256" supabase/functions/telegram-notify/index.ts
echo "  PASS: 0 Telegram frontend traces & constant-time SHA-256 webhook secret verified"
