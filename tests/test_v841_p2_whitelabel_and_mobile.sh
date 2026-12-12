#!/usr/bin/env bash
# ============================================================================
# Orbit Boutique v8.4.1-P2/P3 Verification Gate (Stage 4)
# Tests:
#   DEF-07: Neutral offline copy + preset-aware AI Designer default focalSubject
#   DEF-09: Zero overlap between .net-banner and #minimalHeader (brand + cart)
#           on Mobile (390x844) & Desktop (1366x900) across 3 store verticals
# ============================================================================
set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR"

echo "[1/2] Testing DEF-07 (Neutral offline copy & preset-aware AI Designer prompts)..."
node - << 'NODEEOF'
const fs = require('fs');
const vm = require('vm');

const sfSrc = fs.readFileSync('js/storefront-app.js', 'utf8');
if (sfSrc.includes('أنتِ غير متصلة')) {
  throw new Error('DEF-07 FAIL: hardcoded feminine offline message still present in js/storefront-app.js');
}

const sandbox = { window: {}, globalThis: {}, console };
sandbox.window = sandbox;
sandbox.globalThis = sandbox;
vm.runInNewContext(fs.readFileSync('js/admin-ai-theme-designer.js', 'utf8'), sandbox);

const designer = sandbox.OrbitAiStoreDesigner;
if (!designer || typeof designer.buildPosterPrompts !== 'function') {
  throw new Error('OrbitAiStoreDesigner.buildPosterPrompts missing');
}

const menP = designer.buildPosterPrompts({ brandName: 'دار الرجولة', presetKey: 'men' });
const elecP = designer.buildPosterPrompts({ brandName: 'أوربت تك', presetKey: 'electronics' });
const genP = designer.buildPosterPrompts({ brandName: 'متجر عام', presetKey: 'custom' });

if (menP.visualPrompt.includes('عباية')) throw new Error('DEF-07 FAIL: men preset leaked abaya prompt');
if (elecP.visualPrompt.includes('عباية')) throw new Error('DEF-07 FAIL: electronics preset leaked abaya prompt');
if (genP.visualPrompt.includes('عباية')) throw new Error('DEF-07 FAIL: generic preset leaked abaya prompt');
if (!menP.visualPrompt.includes('بدلة رجالية')) throw new Error('DEF-07 FAIL: men preset missing tailored suit subject');
if (!elecP.visualPrompt.includes('جهاز ذكي')) throw new Error('DEF-07 FAIL: electronics preset missing tech device subject');

console.log('  PASS: DEF-07 neutral offline copy & preset-aware AI poster subjects verified (men/electronics/custom).');
NODEEOF

echo "[2/2] Testing DEF-09 + 3-Store Playwright E2E (Desktop 1366x900 & Mobile 390x844)..."
python3 - << 'PYEOF'
import http.server, socketserver, threading, json
from playwright.sync_api import sync_playwright

class QuietHandler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, format, *args): pass

httpd = socketserver.TCPServer(("127.0.0.1", 0), QuietHandler)
port = httpd.server_address[1]
t = threading.Thread(target=httpd.serve_forever, daemon=True)
t.start()

STORES = [
    ("women", "بوتيك ليالينا", "#F7F4EF", "#221B17", "#C7A77E"),
    ("men", "دار النخبة للرجال", "#14161A", "#F5F3EF", "#C5A059"),
    ("electronics", "أوربت تك للإلكترونيات", "#0F172A", "#F8FAFC", "#38BDF8"),
]

try:
    with sync_playwright() as p:
        browser = p.chromium.launch()
        for key, name, canvas, ink, accent in STORES:
            for label, vp in [("Desktop", {"width": 1366, "height": 900}), ("Mobile", {"width": 390, "height": 844})]:
                ctx = browser.new_context(viewport=vp)
                page = ctx.new_page()
                errors = []
                ext_reqs = []
                page.on("pageerror", lambda e: errors.append(str(e)))
                page.on("request", lambda r: ext_reqs.append(r.url) if not r.url.startswith(f"http://127.0.0.1:{port}") and not r.url.startswith("data:") and not r.url.startswith("blob:") else None)

                page.goto(f"http://127.0.0.1:{port}/index.html", wait_until="networkidle")
                page.evaluate("""([key, name, canvas, ink, accent]) => {
                  const sk = (window.ORBIT_STORE_PROFILE && window.ORBIT_STORE_PROFILE.configStorageKey) || 'orbit_boutique_config_v1';
                  const cfg = JSON.parse(localStorage.getItem(sk) || '{}');
                  cfg.storeName = name;
                  cfg.theme_config = cfg.theme_config || {};
                  cfg.theme_config.presetKey = key;
                  cfg.theme_config.colors = { canvas, surface: '#FFFFFF', soft: '#EFECE6', ink, accent, accentInk: '#111111', heroBg: '#16110E' };
                  cfg.theme_config.labels = Object.assign({}, cfg.theme_config.labels || {}, { brandName: name });
                  localStorage.setItem(sk, JSON.stringify(cfg));
                }""", [key, name, canvas, ink, accent])
                page.reload(wait_until="networkidle")
                page.wait_for_timeout(300)

                # Trigger offline event to display .net-banner and assert ZERO overlap with #minimalHeader!
                page.evaluate("() => window.dispatchEvent(new Event('offline'))")
                page.wait_for_timeout(350)

                metrics = page.evaluate("""() => {
                  const banner = document.getElementById('netBanner');
                  const hdr = document.getElementById('minimalHeader');
                  const brand = document.getElementById('brandHomeBtn');
                  const cart = document.getElementById('openCartBtn');
                  const bRect = banner.getBoundingClientRect();
                  const hRect = hdr.getBoundingClientRect();
                  const brRect = brand.getBoundingClientRect();
                  const cRect = cart.getBoundingClientRect();
                  const imgs = Array.from(document.querySelectorAll('img')).filter(i => i.offsetParent !== null);
                  const broken = imgs.filter(i => !i.complete || i.naturalWidth === 0).length;
                  return {
                    bannerVisible: !banner.classList.contains('hidden'),
                    bannerBottom: Math.round(bRect.bottom),
                    headerTop: Math.round(hRect.top),
                    brandTop: Math.round(brRect.top),
                    cartTop: Math.round(cRect.top),
                    overflowX: document.documentElement.scrollWidth - window.innerWidth,
                    brokenImgs: broken,
                    brandText: document.getElementById('brandName').textContent.trim(),
                    bannerText: banner.textContent.trim()
                  };
                }""")

                assert metrics["bannerVisible"], f"{key}/{label}: net-banner did not show on offline event"
                assert metrics["headerTop"] >= metrics["bannerBottom"] - 1, f"DEF-09 FAIL {key}/{label}: header overlapped banner ({metrics})"
                assert metrics["brandTop"] >= metrics["bannerBottom"] - 1, f"DEF-09 FAIL {key}/{label}: brand overlapped banner ({metrics})"
                assert metrics["cartTop"] >= metrics["bannerBottom"] - 1, f"DEF-09 FAIL {key}/{label}: cart overlapped banner ({metrics})"
                assert metrics["overflowX"] <= 0, f"{key}/{label}: horizontal overflow {metrics['overflowX']}px"
                assert metrics["brokenImgs"] == 0, f"{key}/{label}: broken images = {metrics['brokenImgs']}"
                assert "أنتِ" not in metrics["bannerText"], f"DEF-07 FAIL {key}/{label}: feminine copy in banner"
                assert len(errors) == 0, f"{key}/{label}: page errors {errors}"
                assert len(ext_reqs) == 0, f"{key}/{label}: external requests {ext_reqs}"

                # Dismiss banner and verify header returns smoothly to top=0
                page.click("#netDismissBtn")
                page.wait_for_timeout(350)
                hdr_top_after = page.evaluate("() => Math.round(document.getElementById('minimalHeader').getBoundingClientRect().top)")
                assert hdr_top_after == 0, f"DEF-09 FAIL {key}/{label}: header did not return to top=0 after dismiss (got {hdr_top_after})"
                ctx.close()
            print(f"  PASS: Store [{key}] Desktop (1366x900) & Mobile (390x844) — 0 overlap, 0 overflow-x, 0 broken imgs, 0 errors, 0 external reqs.")
        browser.close()
finally:
    httpd.shutdown()
PYEOF
echo "ALL STAGE 4 P2/P3 GATES PASSED 100%!"
