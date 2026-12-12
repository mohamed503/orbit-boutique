#!/usr/bin/env bash
# ============================================================================
# Orbit Boutique Women — v8.3.0-P4 ERP Skeletons, PIN Guard & Full Release Matrix
# ============================================================================
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "=== [1/4] Static Verification: Skeletons, Reduced Motion, PIN Guard & admin.html CSP Hygiene ==="
python3 - << 'PY'
import re

with open("assets/admin-styles.css", "r", encoding="utf-8") as f:
    css = f.read()
for token in [".erp-skeleton-row", ".erp-skeleton-kpi", ".erp-error-state", ".pin-prod-banner", "prefers-reduced-motion"]:
    assert token in css, f"FAIL: missing {token} in assets/admin-styles.css"

with open("js/admin-erp-ops.js", "r", encoding="utf-8") as f:
    erp = f.read()
assert "function renderErpLoadingSkeleton(" in erp, "FAIL: renderErpLoadingSkeleton missing in js/admin-erp-ops.js"
assert "function renderErpErrorState(" in erp, "FAIL: renderErpErrorState missing in js/admin-erp-ops.js"
assert not re.search(r"\bon(click|error|load|change)\s*=", erp, re.IGNORECASE), "FAIL: inline handler in js/admin-erp-ops.js"

with open("js/admin-reports.js", "r", encoding="utf-8") as f:
    rep = f.read()
assert "renderErpLoadingSkeleton" in rep, "FAIL: renderErpLoadingSkeleton not used in js/admin-reports.js"
assert 'id="repRetryBtn"' in rep, "FAIL: retry button missing in js/admin-reports.js"
assert not re.search(r"\bon(click|error|load|change)\s*=", rep, re.IGNORECASE), "FAIL: inline handler in js/admin-reports.js"

with open("js/admin-app.js", "r", encoding="utf-8") as f:
    app = f.read()
assert "function isLocalHostContext(" in app, "FAIL: isLocalHostContext missing in js/admin-app.js"
assert "function syncProductionPinBanner(" in app, "FAIL: syncProductionPinBanner missing in js/admin-app.js"
assert "CASHIER_ALLOWED_TABS = ['orders', 'returns', 'shipping']" in app, "FAIL: CASHIER_ALLOWED_TABS invariant modified"

with open("admin.html", "r", encoding="utf-8") as f:
    html = f.read()
assert 'id="pinProductionWarnBanner"' in html, "FAIL: pinProductionWarnBanner missing in admin.html"
inline_styles = re.findall(r'\bstyle\s*=', html, re.IGNORECASE)
assert len(inline_styles) <= 1, f"FAIL: expected <= 1 static inline style in admin.html, found {len(inline_styles)}"
assert not re.search(r"\bon(click|error|load|change)\s*=", html, re.IGNORECASE), "FAIL: inline handler in admin.html"

print(f"  PASS [Static]: Skeleton CSS + prefers-reduced-motion, ERP/Reports helpers, PIN Guard, admin.html inline styles={len(inline_styles)}")
PY

echo "=== [2/4] Live Playwright Proof: ERP Tabs, Skeletons, Production PIN Guard & Cashier RBAC ==="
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

try:
    with sync_playwright() as p:
        browser = p.chromium.launch()
        ctx = browser.new_context(viewport={"width": 1366, "height": 900})
        page = ctx.new_page()
        page_errors = []
        console_errors = []
        page.on("pageerror", lambda e: page_errors.append(str(e)))
        page.on("console", lambda m: console_errors.append(m.text) if m.type == "error" else None)

        page.goto(f"{base}/admin.html", wait_until="networkidle")
        page.wait_for_timeout(450)

        # 1. On 127.0.0.1 (local), PIN production warning banner MUST be hidden
        banner = page.locator("#pinProductionWarnBanner")
        assert banner.count() == 1, "FAIL: #pinProductionWarnBanner not in DOM"
        assert not banner.is_visible(), "FAIL: #pinProductionWarnBanner must be hidden on 127.0.0.1"
        print("  PASS [PIN Guard Local]: banner hidden on 127.0.0.1")

        # 2. Simulate production hostname -> banner MUST become visible and non-dismissible
        shown_prod = page.evaluate("""() => window.OrbitAdminSecurity.syncProductionPinBanner({ protocol: 'https:', hostname: 'admin.orbitboutique.ly' })""")
        assert shown_prod is True, "FAIL: syncProductionPinBanner must return True for non-local HTTPS host"
        assert banner.is_visible(), "FAIL: #pinProductionWarnBanner must be visible on simulated production host"
        banner_txt = banner.inner_text()
        assert "Supabase" in banner_txt and "PIN" in banner_txt, f"FAIL: unexpected banner text: {banner_txt}"
        assert banner.locator("button").count() == 0, "FAIL: production PIN banner must be non-dismissible (0 close buttons)"
        print("  PASS [PIN Guard Prod]: prominent non-dismissible warning banner visible on simulated production host")

        # Restore local host check -> hidden again
        shown_local = page.evaluate("""() => window.OrbitAdminSecurity.syncProductionPinBanner({ protocol: 'http:', hostname: 'localhost' })""")
        assert shown_local is False and not banner.is_visible(), "FAIL: banner must hide on localhost"
        shown_file = page.evaluate("""() => window.OrbitAdminSecurity.isLocalHostContext({ protocol: 'file:', hostname: '' })""")
        assert shown_file is True, "FAIL: file: protocol must be treated as local"

        # 3. Unlock local PIN mode (set PIN 1234) and navigate ERP + Reports tabs
        page.locator("#authPinInput").fill("1234")
        page.locator("#authSubmitBtn").click()
        page.wait_for_timeout(450)
        assert page.locator("#adminShell").is_visible(), "FAIL: adminShell did not unlock after PIN setup"

        for tab_id in ["purchases", "inventory", "treasuries", "reports"]:
            nav_btn = page.locator(f"#sidebarNav [data-nav='{tab_id}']")
            assert nav_btn.count() >= 1, f"FAIL: nav button for {tab_id} missing"
            nav_btn.first.click()
            page.wait_for_timeout(300)
            main_text = page.locator("#mainRoot").inner_text().strip()
            assert len(main_text) > 20, f"FAIL: tab {tab_id} rendered empty content"
            print(f"  PASS [Admin Tab '{tab_id}']: rendered cleanly ({len(main_text)} chars)")

        # 4. Verify renderErpLoadingSkeleton & renderErpErrorState output and zero inline on* handlers
        skel_check = page.evaluate("""() => {
            const box = document.createElement('div');
            window.OrbitAdminErpOps.renderErpLoadingSkeleton(box, 'اختبار تحميل ERP', 6);
            const kpis = box.querySelectorAll('.erp-skeleton-kpi').length;
            const rows = box.querySelectorAll('.erp-skeleton-row').length;
            const busy = box.querySelector('[aria-busy="true"]') !== null;

            const errBox = document.createElement('div');
            window.OrbitAdminErpOps.renderErpErrorState(errBox, 'خطأ اختبار', 'فشل الاتصال', 'purchases');
            const retryBtn = errBox.querySelector('[data-erp-retry="purchases"]');
            const hasInline = errBox.innerHTML.includes('onclick=') || box.innerHTML.includes('onclick=');
            return { kpis, rows, busy, hasRetry: Boolean(retryBtn), hasInline };
        }""")
        assert skel_check["kpis"] == 4 and skel_check["rows"] == 6 and skel_check["busy"], f"FAIL: skeleton check: {skel_check}"
        assert skel_check["hasRetry"] and not skel_check["hasInline"], f"FAIL: error state check: {skel_check}"
        print(f"  PASS [Skeleton & Error Helpers]: kpis={skel_check['kpis']}, rows={skel_check['rows']}, retry=OK, inlineOnclick=0")

        # 5. Verify Cashier RBAC restriction (cannot access financial ops)
        cashier_ok = page.evaluate("""() => {
            const canCashier = window.OrbitAdminErpOps.canAccessFinancialOps('cashier');
            const canOwner = window.OrbitAdminErpOps.canAccessFinancialOps('owner');
            const canManager = window.OrbitAdminErpOps.canAccessFinancialOps('manager');
            return { canCashier, canOwner, canManager };
        }""")
        assert cashier_ok["canCashier"] is False and cashier_ok["canOwner"] is True and cashier_ok["canManager"] is True, (
            f"FAIL: RBAC financial ops check failed: {cashier_ok}"
        )
        print("  PASS [Cashier RBAC]: cashier blocked from financial ops, owner/manager permitted")

        assert len(page_errors) == 0, f"FAIL: page errors: {page_errors}"
        assert len(console_errors) == 0, f"FAIL: console errors: {console_errors}"
        print("  PASS [Runtime Cleanliness]: 0 page errors, 0 console errors")

        ctx.close()
        browser.close()
finally:
    httpd.shutdown()
PY

echo "=== [3/4] Running Full v8.3.0 (P3 + P2 + P1) + Master Regression Gate ==="
bash --norc --noprofile "$ROOT_DIR/tests/test_v830_p3_catalog_and_queries.sh"

echo "=== [4/4] Running v8.2.1 Red-Team PostgreSQL 15 Regression Suites (P0 / P1 / P2) ==="
bash --norc --noprofile "$ROOT_DIR/tests/test_v821_p0_regression.sh"
bash --norc --noprofile "$ROOT_DIR/tests/test_v821_p1_regression.sh"
bash --norc --noprofile "$ROOT_DIR/tests/test_v821_p2_regression.sh"

echo "ALL v8.3.0-P4 ERP SKELETONS, PRODUCTION PIN GUARD & FULL RELEASE MATRIX PASSED 100%!"
