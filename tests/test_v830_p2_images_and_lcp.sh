#!/usr/bin/env bash
# ============================================================================
# Orbit Boutique Women — v8.3.0-P2 WebP 360px Thumbnails & Hero LCP Proof Suite
# ============================================================================
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "=== [1/4] Node.js Unit Tests (compressImageWithThumb, getVariantThumbUrl, uploadProductImage) ==="
node - << 'JS'
const assert = require('assert');
const fs = require('fs');
const vm = require('vm');

// 1. Verify compressImageWithThumb is exported in boutique-core.js
const corePath = './js/boutique-core.js';
require(corePath);
assert.strictEqual(typeof globalThis.OrbitMedia, 'object', 'OrbitMedia must be exported');
assert.strictEqual(typeof globalThis.OrbitMedia.compressImageToWebP, 'function', 'compressImageToWebP must be exported');
assert.strictEqual(typeof globalThis.OrbitMedia.compressImageWithThumb, 'function', 'compressImageWithThumb must be exported');

// Verify source enforces 360px / 30KB / 0.76 thumb defaults and 1000px / 120KB / 0.82 full defaults
const coreSrc = fs.readFileSync(corePath, 'utf8');
assert.ok(/maxWidth:\s*1000/.test(coreSrc) && /120\s*\*\s*1024/.test(coreSrc) && /quality:\s*0\.82/.test(coreSrc), 'Full WebP defaults missing');
assert.ok(/maxWidth:\s*360/.test(coreSrc) && /30\s*\*\s*1024/.test(coreSrc) && /quality:\s*0\.76/.test(coreSrc), 'Thumb WebP defaults missing');

// 2. Verify getVariantThumbUrl behavior in storefront-app.js (pure function, zero inline onerror)
const sfSrc = fs.readFileSync('./js/storefront-app.js', 'utf8');
assert.ok(!/\bonerror\s*=/i.test(sfSrc), 'CSP VIOLATION: inline onerror= found in storefront-app.js');
const fnMatch = sfSrc.match(/function\s+getVariantThumbUrl\s*\([^)]*\)\s*\{[\s\S]*?\n  \}/);
assert.ok(fnMatch, 'getVariantThumbUrl function not found in storefront-app.js');
const ctx = {};
vm.runInNewContext(fnMatch[0] + '; this.getVariantThumbUrl = getVariantThumbUrl;', ctx);
const getVariantThumbUrl = ctx.getVariantThumbUrl;

assert.strictEqual(
  getVariantThumbUrl({ img: 'https://cdn.local/p1.webp', thumb: 'https://cdn.local/p1_thumb.webp' }),
  'https://cdn.local/p1_thumb.webp',
  'Must return thumb when available'
);
assert.strictEqual(
  getVariantThumbUrl({ img: 'assets/images/abaya.webp' }),
  'assets/images/abaya.webp',
  'Must fallback to img for legacy products without thumb'
);
assert.strictEqual(
  getVariantThumbUrl({ img: 'assets/images/abaya.webp', thumb: '' }),
  'assets/images/abaya.webp',
  'Must fallback to img when thumb is empty string'
);
assert.strictEqual(getVariantThumbUrl(null), '', 'Must handle null safely');
assert.strictEqual(getVariantThumbUrl(undefined), '', 'Must handle undefined safely');
assert.strictEqual(getVariantThumbUrl({}), '', 'Must handle empty object safely');

// 3. Verify uploadProductImage supports optional thumbBlob with non-fatal fallback
const sbSrc = fs.readFileSync('./js/supabase-client.js', 'utf8');
assert.ok(sbSrc.includes('_thumb.webp'), 'uploadProductImage must target _thumb.webp path');
assert.ok(sbSrc.includes('thumbUrl'), 'uploadProductImage must return thumbUrl');

// Run uploadProductImage in isolated VM with mock fetch (both thumb success and thumb failure)
async function testUploadProductImage() {
  const storage = new Map();
  storage.set('orbit_women_cloud_v1', JSON.stringify({
    url: 'https://mock.supabase.co',
    anonKey: 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.mock.sig',
    restaurantId: 'rest-123'
  }));
  storage.set('orbit_women_sb_session_v1', JSON.stringify({
    access_token: 'tok-abc',
    expires_at: Math.floor(Date.now() / 1000) + 3600
  }));

  const calls = [];
  let failThumb = false;
  const mockFetch = async (url, init) => {
    calls.push({ url, method: init.method });
    if (failThumb && url.endsWith('_thumb.webp')) {
      return { ok: false, status: 500, json: async () => ({ error: 'thumb failed' }) };
    }
    return { ok: true, status: 200, json: async () => ({ Key: url }) };
  };

  const sbCtx = {
    window: {},
    localStorage: {
      getItem: (k) => (storage.has(k) ? storage.get(k) : null),
      setItem: (k, v) => storage.set(k, String(v)),
      removeItem: (k) => storage.delete(k)
    },
    sessionStorage: {
      getItem: (k) => (storage.has(k) ? storage.get(k) : null),
      setItem: (k, v) => storage.set(k, String(v)),
      removeItem: (k) => storage.delete(k)
    },
    navigator: { onLine: true },
    fetch: mockFetch,
    AbortController,
    setTimeout,
    clearTimeout,
    console,
    Date,
    URL,
    URLSearchParams,
    JSON
  };
  sbCtx.window = sbCtx;
  sbCtx.globalThis = sbCtx;
  vm.runInNewContext(sbSrc, sbCtx);
  const client = sbCtx.window.OrbitSupabaseClient;
  assert.strictEqual(typeof client.uploadProductImage, 'function', 'uploadProductImage must be exported');

  // Case A: Main + Thumb both succeed
  calls.length = 0;
  failThumb = false;
  const resA = await client.uploadProductImage(
    { size: 40000, type: 'image/webp' },
    { restaurantId: 'rest-123', folder: 'products', entityId: 'prod1', thumbBlob: { size: 12000, type: 'image/webp' } }
  );
  assert.strictEqual(calls.length, 2, 'Expected 2 storage uploads (main + thumb)');
  assert.ok(resA.publicUrl.endsWith('.webp') && !resA.publicUrl.endsWith('_thumb.webp'), 'Main publicUrl invalid');
  assert.strictEqual(resA.url, resA.publicUrl, 'url alias must match publicUrl');
  assert.ok(resA.thumbUrl.endsWith('_thumb.webp'), 'thumbUrl must end with _thumb.webp');

  // Case B: Thumb fails -> main upload must still succeed with thumbUrl === ''
  calls.length = 0;
  failThumb = true;
  const resB = await client.uploadProductImage(
    { size: 40000, type: 'image/webp' },
    { restaurantId: 'rest-123', folder: 'products', entityId: 'prod1', thumbBlob: { size: 12000, type: 'image/webp' } }
  );
  assert.strictEqual(calls.length, 2, 'Expected 2 attempts');
  assert.ok(resB.publicUrl.endsWith('.webp'), 'Main upload must succeed when thumb fails');
  assert.strictEqual(resB.thumbUrl, '', 'thumbUrl must be empty string when thumb upload fails');

  // Case C: Legacy caller without thumbBlob -> single upload, thumbUrl === ''
  calls.length = 0;
  failThumb = false;
  const resC = await client.uploadProductImage(
    { size: 40000, type: 'image/webp' },
    { restaurantId: 'rest-123', folder: 'products', entityId: 'prod1' }
  );
  assert.strictEqual(calls.length, 1, 'Expected 1 upload when thumbBlob omitted');
  assert.strictEqual(resC.thumbUrl, '', 'thumbUrl must be empty string when thumbBlob omitted');
}

testUploadProductImage().then(() => {
  console.log('  PASS: Node.js unit tests OK (compressImageWithThumb, getVariantThumbUrl, uploadProductImage w/ fallback)');
}).catch((err) => {
  console.error('FAIL:', err);
  process.exit(1);
});
JS

echo "=== [2/4] Live Playwright Proof: Hero LCP Priority (Runway/Arch/Dive), Catalog & Cart Thumbs ==="
python3 - << 'PY'
import http.server, socketserver, threading
from playwright.sync_api import sync_playwright

class QuietHandler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, format, *args):
        pass

httpd = socketserver.TCPServer(("127.0.0.1", 0), QuietHandler)
port = httpd.server_address[1]
t = threading.Thread(target=httpd.serve_forever, daemon=True)
t.start()
base = f"http://127.0.0.1:{port}"

style_map = {
    "runway": "vaImg",
    "arch": "vcImg",
    "dive": "vbImg",
}

try:
    with sync_playwright() as p:
        browser = p.chromium.launch()
        ctx = browser.new_context(viewport={"width": 1280, "height": 900})
        page = ctx.new_page()
        page_errors = []
        console_errors = []
        page.on("pageerror", lambda e: page_errors.append(str(e)))
        page.on("console", lambda m: console_errors.append(m.text) if m.type == "error" else None)

        # First load to initialize local storage
        page.goto(f"{base}/index.html", wait_until="networkidle")
        page.wait_for_timeout(400)

        for style, active_id in style_map.items():
            page.evaluate("""(st) => {
                const cfg = window.OrbitBoutiqueDB.getConfig();
                cfg.heroStyle = st;
                window.OrbitBoutiqueDB.saveConfig(cfg);
            }""", style)
            page.goto(f"{base}/index.html", wait_until="networkidle")
            page.wait_for_timeout(450)

            info = page.evaluate("""() => {
                const ids = ['vaImg', 'vcImg', 'vbImg'];
                const out = {};
                for (const id of ids) {
                    const el = document.getElementById(id);
                    out[id] = {
                        loadingAttr: el.getAttribute('loading'),
                        loadingProp: el.loading,
                        fetchpriority: el.getAttribute('fetchpriority'),
                        complete: el.complete,
                        naturalWidth: el.naturalWidth,
                        src: el.getAttribute('src')
                    };
                }
                return out;
            }""")

            act = info[active_id]
            assert act["fetchpriority"] == "high", f"FAIL [{style}]: active {active_id} fetchpriority={act['fetchpriority']}"
            assert act["loadingAttr"] != "lazy" and act["loadingProp"] != "lazy", f"FAIL [{style}]: active {active_id} still lazy: {act}"
            assert act["naturalWidth"] > 0, f"FAIL [{style}]: active {active_id} naturalWidth={act['naturalWidth']}"

            for other_style, other_id in style_map.items():
                if other_id == active_id:
                    continue
                oth = info[other_id]
                assert oth["loadingAttr"] == "lazy", f"FAIL [{style}]: inactive {other_id} loadingAttr={oth['loadingAttr']}"
                assert oth["fetchpriority"] == "low", f"FAIL [{style}]: inactive {other_id} fetchpriority={oth['fetchpriority']}"

            print(f"  PASS [Hero {style}]: active={active_id} (fetchpriority=high, loading={act['loadingProp']}, naturalWidth={act['naturalWidth']}), others=lazy/low")

        # Enter catalog screen and verify visible catalog images have naturalWidth > 0
        page.locator(".hero-mode.active .hero-single-cta").click()
        page.wait_for_timeout(450)

        cat_imgs = page.evaluate("""() => {
            const imgs = Array.from(document.querySelectorAll('#catGrid .b-card img'));
            return imgs.map((el) => ({
                src: el.getAttribute('src'),
                naturalWidth: el.naturalWidth,
                widthAttr: el.getAttribute('width'),
                heightAttr: el.getAttribute('height'),
                hasInlineOnerror: el.hasAttribute('onerror')
            }));
        }""")
        assert len(cat_imgs) > 0, "FAIL: no catalog card images rendered"
        for ci in cat_imgs:
            assert ci["naturalWidth"] > 0, f"FAIL: broken catalog image: {ci}"
            assert not ci["hasInlineOnerror"], f"FAIL: inline onerror on catalog image: {ci}"
        print(f"  PASS [Catalog]: {len(cat_imgs)} cards rendered with naturalWidth > 0 and 0 inline onerror")

        # Open first product detail, add to cart, verify cart thumb renders with naturalWidth > 0
        page.locator("#catGrid .b-card").first.click()
        page.wait_for_timeout(350)
        detail_nw = page.evaluate("document.getElementById('s3Img').naturalWidth")
        assert detail_nw > 0, f"FAIL: detail image s3Img naturalWidth={detail_nw}"

        page.locator("#s3BuyBtn").click()
        page.wait_for_timeout(350)
        cart_imgs = page.evaluate("""() => {
            return Array.from(document.querySelectorAll('#receiptList img')).map((el) => ({
                src: el.getAttribute('src'),
                naturalWidth: el.naturalWidth,
                hasInlineOnerror: el.hasAttribute('onerror')
            }));
        }""")
        assert len(cart_imgs) > 0, "FAIL: no cart thumbnail rendered"
        for ci in cart_imgs:
            assert ci["naturalWidth"] > 0, f"FAIL: broken cart thumbnail: {ci}"
            assert not ci["hasInlineOnerror"], f"FAIL: inline onerror on cart thumbnail: {ci}"
        print(f"  PASS [Detail & Cart]: s3Img naturalWidth={detail_nw}, cart thumbs={len(cart_imgs)} (naturalWidth > 0)")

        assert len(page_errors) == 0, f"FAIL: page errors: {page_errors}"
        assert len(console_errors) == 0, f"FAIL: console errors: {console_errors}"
        print("  PASS [Runtime Cleanliness]: 0 page errors, 0 console errors")

        ctx.close()
        browser.close()
finally:
    httpd.shutdown()
PY

echo "=== [3/4] Running Phase 1 Proof Suite + Full Master Regression Gate ==="
bash --norc --noprofile "$ROOT_DIR/tests/test_v830_p1_assets_and_cache.sh"

echo "=== [4/4] Summary ==="
echo "ALL v8.3.0-P2 WEBP THUMBNAILS, HERO LCP & ZERO-REGRESSION CHECKS PASSED 100%!"
