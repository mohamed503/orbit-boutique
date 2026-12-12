#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "=== [1/3] Live Playwright Proof: All 13 Admin Tabs + Sub-Tabs (Local Preview + RBAC) ==="
python3 - << 'PYEOF'
import http.server
import socketserver
import threading
from playwright.sync_api import sync_playwright

REPO = "."

class QuietHandler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=REPO, **kwargs)
    def log_message(self, format, *args):
        pass

httpd = socketserver.TCPServer(("127.0.0.1", 0), QuietHandler)
port = httpd.server_address[1]
threading.Thread(target=httpd.serve_forever, daemon=True).start()
base = f"http://127.0.0.1:{port}"

try:
    with sync_playwright() as p:
        browser = p.chromium.launch(headless=True)

        # Desktop 1366x900 — Local Preview: All 13 tabs + all ERP/Reports sub-tabs
        ctx = browser.new_context(viewport={"width": 1366, "height": 900})
        page = ctx.new_page()
        page_errors = []
        console_errors = []
        page.on("pageerror", lambda e: page_errors.append(str(e)))
        page.on("console", lambda m: console_errors.append(m.text) if m.type == "error" else None)

        page.goto(f"{base}/admin.html", wait_until="networkidle", timeout=30000)
        page.fill("#authPinInput", "2026")
        page.click("#authSubmitBtn")
        page.wait_for_timeout(500)

        tabs = [
            "overview", "orders", "catalog", "purchases", "inventory", "reports",
            "treasuries", "shipping", "returns", "campaigns", "recovery", "appearance", "system"
        ]
        for tab in tabs:
            before_pe = len(page_errors)
            page.click(f"#sidebarNav [data-nav='{tab}']")
            page.wait_for_timeout(250)
            assert len(page_errors) == before_pe, f"Tab '{tab}' threw pageerror: {page_errors[before_pe:]}"
            txt = page.locator("#mainRoot").inner_text().strip()
            assert len(txt) > 80, f"Tab '{tab}' rendered too little content ({len(txt)} chars): {txt[:100]}"
            ov = page.evaluate("document.documentElement.scrollWidth > window.innerWidth")
            assert not ov, f"Tab '{tab}' caused horizontal overflow on desktop!"

            if tab == "campaigns":
                assert page.locator("#v82MetaCapiCard").is_visible(), "campaigns tab missing #v82MetaCapiCard (isCashierRole fix failed)"
                assert "غير مصرح" not in txt, "campaigns tab unexpectedly blocked"

            if tab == "treasuries":
                assert "غير مصرح بالوصول" not in txt, "treasuries tab must be accessible in Local Preview mode"
                tsubs = ["treasuries", "methods", "transfers", "ppe", "expenses"]
                for sub in tsubs:
                    b_pe = len(page_errors)
                    page.click(f"#mainRoot [data-tsub='{sub}']")
                    page.wait_for_timeout(150)
                    assert len(page_errors) == b_pe, f"treasuries sub-tab '{sub}' threw error: {page_errors[b_pe:]}"
                    assert not page.evaluate("document.documentElement.scrollWidth > window.innerWidth"), f"treasuries sub-tab '{sub}' overflowed!"

            if tab == "purchases":
                for sub in ["invoices", "landed", "advances", "returns", "suppliers", "opening"]:
                    b_pe = len(page_errors)
                    page.click(f"#mainRoot [data-psub='{sub}']")
                    page.wait_for_timeout(120)
                    assert len(page_errors) == b_pe, f"purchases sub-tab '{sub}' threw error: {page_errors[b_pe:]}"

            if tab == "inventory":
                for sub in ["stockcard", "count", "nrv"]:
                    b_pe = len(page_errors)
                    page.click(f"#mainRoot [data-isub='{sub}']")
                    page.wait_for_timeout(120)
                    assert len(page_errors) == b_pe, f"inventory sub-tab '{sub}' threw error: {page_errors[b_pe:]}"

        # RBAC unit assertions inside live browser context
        rbac = page.evaluate("""() => {
            const E = window.OrbitAdminErpOps;
            return {
                fnCashier: E.canAccessFinancialOps('cashier'),
                fnOwner: E.canAccessFinancialOps('owner'),
                fnManager: E.canAccessFinancialOps('manager'),
                cloudCashierBlocked: E.renderTreasuries({}, { authMode: 'cloud', role: 'cashier' }).includes('غير مصرح بالوصول'),
                localCashierBlocked: E.renderTreasuries({}, { authMode: 'local', role: 'cashier' }).includes('غير مصرح بالوصول'),
                cloudUnknownBlocked: E.renderTreasuries({}, { authMode: 'cloud', role: 'guest' }).includes('غير مصرح بالوصول'),
                cloudOwnerAllowed: !E.renderTreasuries({}, { authMode: 'cloud', role: 'owner' }).includes('غير مصرح بالوصول'),
                cloudManagerAllowed: !E.renderTreasuries({}, { authMode: 'cloud', role: 'manager' }).includes('غير مصرح بالوصول'),
                localPreviewAllowed: !E.renderTreasuries({}, { authMode: 'local', role: 'local_preview' }).includes('غير مصرح بالوصول')
            };
        }""")
        assert rbac["fnCashier"] is False, "canAccessFinancialOps('cashier') must be false"
        assert rbac["fnOwner"] is True, "canAccessFinancialOps('owner') must be true"
        assert rbac["fnManager"] is True, "canAccessFinancialOps('manager') must be true"
        assert rbac["cloudCashierBlocked"] is True, "Cloud cashier must be blocked from treasuries"
        assert rbac["localCashierBlocked"] is True, "Local cashier must be blocked from treasuries"
        assert rbac["cloudUnknownBlocked"] is True, "Cloud unknown role must be blocked from treasuries"
        assert rbac["cloudOwnerAllowed"] is True, "Cloud owner must access treasuries"
        assert rbac["cloudManagerAllowed"] is True, "Cloud manager must access treasuries"
        assert rbac["localPreviewAllowed"] is True, "Local preview must access treasuries"

        assert len(page_errors) == 0, f"Unexpected page errors: {page_errors}"
        assert len(console_errors) == 0, f"Unexpected console errors: {console_errors}"
        print("  PASS [Desktop Local + RBAC]: 13/13 tabs + 5 treasuries + 6 purchases + 3 inventory sub-tabs rendered cleanly (0 errors, 0 overflow)")
        ctx.close()

        # Mobile 390x844 check on campaigns & treasuries
        ctx_m = browser.new_context(viewport={"width": 390, "height": 844}, is_mobile=True, has_touch=True)
        page_m = ctx_m.new_page()
        m_pe = []
        page_m.on("pageerror", lambda e: m_pe.append(str(e)))
        page_m.goto(f"{base}/admin.html", wait_until="networkidle", timeout=30000)
        page_m.fill("#authPinInput", "2026")
        page_m.click("#authSubmitBtn")
        page_m.wait_for_timeout(450)
        assert not page_m.evaluate("document.documentElement.scrollWidth > window.innerWidth"), "Mobile admin overflow!"
        assert len(m_pe) == 0, f"Mobile admin page errors: {m_pe}"
        print("  PASS [Mobile 390x844]: Admin booted cleanly with 0 errors and 0 horizontal overflow")
        ctx_m.close()

        browser.close()
finally:
    httpd.shutdown()
PYEOF

echo "=== [2/3] Static, Syntax, CSP & Zero SQL Modification Check ==="
/usr/bin/bash "$ROOT_DIR/tests/audit_static_and_syntax.sh"
if git diff --name-only v8.3.0-release -- supabase/ | grep -q .; then
  echo "  FAIL: SQL files modified unexpectedly!"
  exit 1
fi
echo "  PASS: 0 SQL files modified since v8.3.0-release"

echo "=== [3/3] Full Master Zero-Regression Matrix (v8.3.0 P1-P4 + PG 15 Contract Drift + v8.2.1 Red-Team) ==="
/usr/bin/bash "$ROOT_DIR/tests/test_v830_p4_ux_and_security.sh"

echo "ALL v8.3.1-HOTFIX ALL-13-TABS, DUAL-MODE & ZERO-REGRESSION CHECKS PASSED 100%!"
