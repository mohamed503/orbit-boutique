#!/usr/bin/env python3
"""
Phase 3 (v8.5.0-P3 — AUD-07) Real-Browser Playwright Verification Suite:
- Verifies Zero-Burial 8-Tab IA on Desktop (1440x900) and Mobile (390x844)
- Verifies 0 Console Errors, 0 Page Errors, and 0 Horizontal Overflow (overflow-x: 0)
- Verifies >= 44px touch targets on Mobile
- Verifies all required features: Facebook/Meta CAPI & Catalog, WhatsApp Cart Recovery,
  Store Studio + AI Designer, Finance Merchant Simple Mode & Accountant IFRS Mode (IAS 7),
  AI Copilot & Telegram Server Bot Status, Drafts (AUD-05), and Full Credit Note (AUD-10).
- Captures real PNG screenshots for all 8 tabs (+ both Finance modes) on Desktop & Mobile.
"""
import functools
import http.server
import os
import socketserver
import sys
import threading
from pathlib import Path
from playwright.sync_api import sync_playwright

ROOT = Path(__file__).resolve().parent.parent
OUT_DIR = Path(os.environ.get("P3_SCREENSHOT_DIR", str(ROOT / "tests" / "_p3_screenshots")))
OUT_DIR.mkdir(parents=True, exist_ok=True)


class QuietHandler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, format, *args):
        pass


def start_server():
    handler = functools.partial(QuietHandler, directory=str(ROOT))
    httpd = socketserver.TCPServer(("127.0.0.1", 0), handler)
    port = httpd.server_address[1]
    t = threading.Thread(target=httpd.serve_forever, daemon=True)
    t.start()
    return httpd, port


def check_no_overflow(page, label, viewport_w):
    metrics = page.evaluate("""() => ({
        docScrollW: document.documentElement.scrollWidth,
        docClientW: document.documentElement.clientWidth,
        bodyScrollW: document.body.scrollWidth,
        innerW: window.innerWidth
    })""")
    assert metrics["docScrollW"] <= metrics["docClientW"] + 1, (
        f"HORIZONTAL OVERFLOW on {label}: scrollWidth={metrics['docScrollW']} > clientWidth={metrics['docClientW']}"
    )
    assert metrics["docScrollW"] <= viewport_w + 1, (
        f"VIEWPORT OVERFLOW on {label}: scrollWidth={metrics['docScrollW']} > viewport={viewport_w}"
    )


def unlock_local_admin(page, base_url):
    page.goto(f"{base_url}/admin.html", wait_until="networkidle")
    pin_input = page.locator("#authPinInput")
    pin_input.wait_for(state="visible", timeout=10000)
    pin_input.fill("1234")
    page.locator("#authSubmitBtn").click()
    page.locator("#adminShell").wait_for(state="visible", timeout=10000)
    page.wait_for_timeout(350)


def main():
    httpd, port = start_server()
    base_url = f"http://127.0.0.1:{port}"
    console_errors = []
    page_errors = []

    try:
        with sync_playwright() as p:
            browser = p.chromium.launch(headless=True)

            # =========================================================
            # 1) DESKTOP 1440x900
            # =========================================================
            ctx_d = browser.new_context(viewport={"width": 1440, "height": 900}, locale="ar-LY")
            page_d = ctx_d.new_page()
            page_d.on("console", lambda m: console_errors.append(f"[desktop] {m.text}") if m.type == "error" else None)
            page_d.on("pageerror", lambda e: page_errors.append(f"[desktop] {e}"))

            unlock_local_admin(page_d, base_url)

            # Verify exactly 8 tabs in desktop sidebar
            nav_btns = page_d.locator("#sidebarNav .nav-btn")
            nav_count = nav_btns.count()
            assert nav_count == 8, f"Expected 8 sidebar tabs, got {nav_count}"

            desktop_checks = [
                ("overview", "01_overview", ["الخطوات الأولى", "بيع / مسودة سريعة", "Z-Report"]),
                ("orders", "02_orders", ["الطلبات والمسودات", "التوصيل والمناديب", "المرتجعات وإشعار الدائن", "مسودة"]),
                ("catalog", "03_catalog", ["الكتالوج والمتغيرات", "المخزون وكرت الصنف والجرد"]),
                ("purchases", "04_purchases", ["المشتريات", "المورد"]),
                ("marketing", "05_marketing", ["فيسبوك / Meta CAPI", "واتساب — استرداد السلات", "كتالوج"]),
                ("appearance", "06_studio", ["استوديو تخصيص المتجر", "المصمم الذكي (AI)", "معاينة المتجر الحية"]),
                ("reports", "07a_finance_merchant", ["وضع التاجر المبسّط", "وضع المحاسب", "السيولة المتاحة"]),
                ("system", "08_settings", ["المساعد الذكي (AI Copilot)", "حالة بوت تليجرام الخادمي", "سجل التدقيق"]),
            ]

            for tab_id, shot_name, required_texts in desktop_checks:
                page_d.locator(f'#sidebarNav [data-nav="{tab_id}"]').click()
                page_d.wait_for_timeout(300)
                if tab_id == "reports":
                    # Ensure Simple (Merchant) mode first
                    page_d.locator('[data-finance-mode="simple"]').click()
                    page_d.wait_for_timeout(250)
                check_no_overflow(page_d, f"desktop:{shot_name}", 1440)
                body_text = page_d.locator("#mainRoot").inner_text()
                for txt in required_texts:
                    assert txt in body_text, f"Missing expected text '{txt}' in desktop tab '{tab_id}'"
                page_d.evaluate("const t=document.getElementById('toast'); if(t) t.classList.remove('show');")
                page_d.screenshot(path=str(OUT_DIR / f"desktop_{shot_name}.png"), full_page=False)

                # Also verify Finance Accountant Mode (IFRS + IAS 7 + Treasuries)
                if tab_id == "reports":
                    page_d.locator('[data-finance-mode="accountant"]').click()
                    page_d.wait_for_timeout(350)
                    check_no_overflow(page_d, "desktop:07b_finance_accountant", 1440)
                    acc_text = page_d.locator("#mainRoot").inner_text()
                    assert "القوائم والدفاتر المالية" in acc_text and "الخزائن وطرق الدفع" in acc_text, (
                        "Accountant mode missing IFRS / Treasuries sub-tabs"
                    )
                    page_d.evaluate("const t=document.getElementById('toast'); if(t) t.classList.remove('show');")
                    page_d.screenshot(path=str(OUT_DIR / "desktop_07b_finance_accountant.png"), full_page=False)

                # Verify Returns sub-tab contains Full Credit Note (AUD-10)
                if tab_id == "orders":
                    page_d.locator('[data-orders-sub="returns"]').click()
                    page_d.wait_for_timeout(250)
                    check_no_overflow(page_d, "desktop:orders_returns", 1440)
                    ret_text = page_d.locator("#mainRoot").inner_text()
                    assert "إشعار دائن كامل" in ret_text, "Missing AUD-10 Full Credit Note card in Returns sub-tab"
                    page_d.locator('[data-orders-sub="orders"]').click()
                    page_d.wait_for_timeout(200)

            ctx_d.close()

            # =========================================================
            # 2) MOBILE 390x844
            # =========================================================
            ctx_m = browser.new_context(viewport={"width": 390, "height": 844}, locale="ar-LY", has_touch=True, is_mobile=True)
            page_m = ctx_m.new_page()
            page_m.on("console", lambda m: console_errors.append(f"[mobile] {m.text}") if m.type == "error" else None)
            page_m.on("pageerror", lambda e: page_errors.append(f"[mobile] {e}"))

            unlock_local_admin(page_m, base_url)

            # Verify 5 bottom bar buttons + >= 44px height
            mob_btns = page_m.locator("#adminMobBar .mob-btn")
            assert mob_btns.count() == 5, f"Expected 5 mobile bottom buttons, got {mob_btns.count()}"
            for i in range(5):
                box = mob_btns.nth(i).bounding_box()
                assert box and box["height"] >= 44, f"Mobile bottom button {i} height < 44px: {box}"

            # Verify More drawer has exactly 4 items
            drawer_btns = page_m.locator("#moreModal [data-drawer-nav]")
            assert drawer_btns.count() == 4, f"Expected 4 More Drawer items, got {drawer_btns.count()}"

            def go_mobile_tab(tab_id):
                direct = page_m.locator(f'#adminMobBar [data-mob="{tab_id}"]')
                if direct.count() > 0:
                    direct.click()
                else:
                    page_m.locator("#moreBtn").click()
                    page_m.locator("#moreModal").wait_for(state="visible", timeout=5000)
                    page_m.locator(f'#moreModal [data-drawer-nav="{tab_id}"]').click()
                page_m.wait_for_timeout(320)

            for tab_id, shot_name, required_texts in desktop_checks:
                go_mobile_tab(tab_id)
                if tab_id == "reports":
                    page_m.locator('[data-finance-mode="simple"]').click()
                    page_m.wait_for_timeout(250)
                check_no_overflow(page_m, f"mobile:{shot_name}", 390)
                body_text = page_m.locator("#mainRoot").inner_text()
                for txt in required_texts:
                    assert txt in body_text, f"Missing expected text '{txt}' in mobile tab '{tab_id}'"
                page_m.evaluate("const t=document.getElementById('toast'); if(t) t.classList.remove('show');")
                page_m.screenshot(path=str(OUT_DIR / f"mobile_{shot_name}.png"), full_page=False)

                if tab_id == "reports":
                    page_m.locator('[data-finance-mode="accountant"]').click()
                    page_m.wait_for_timeout(350)
                    check_no_overflow(page_m, "mobile:07b_finance_accountant", 390)
                    page_m.evaluate("const t=document.getElementById('toast'); if(t) t.classList.remove('show');")
                    page_m.screenshot(path=str(OUT_DIR / "mobile_07b_finance_accountant.png"), full_page=False)

            ctx_m.close()
            browser.close()

        assert not console_errors, f"Console errors detected: {console_errors}"
        assert not page_errors, f"Page errors detected: {page_errors}"

        shots = sorted(OUT_DIR.glob("*.png"))
        print(f"PASS: Phase 3 Playwright E2E 100% GREEN!")
        print(f"  - Desktop (1440x900): 8/8 tabs + Accountant mode verified, 0 overflow-x, 0 console errors")
        print(f"  - Mobile (390x844): 5 bottom tabs + 4 More drawer sections + 8/8 tabs + Accountant mode verified, >=44px touch targets, 0 overflow-x, 0 console errors")
        print(f"  - Captured {len(shots)} PNG screenshots in {OUT_DIR}")
    finally:
        httpd.shutdown()


if __name__ == "__main__":
    main()
