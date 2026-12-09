#!/usr/bin/env python3
"""
Orbit Suite — Stage S09 Full Playwright E2E & Responsive Viewport Suite
Tests both index.html (Storefront) and admin.html (ERP Admin & Reports)
under live _headers Content-Security-Policy at:
  - Mobile:  390x844
  - Desktop: 1280x800
"""
import os
import re
import threading
import time
from http.server import HTTPServer, SimpleHTTPRequestHandler
from pathlib import Path
from playwright.sync_api import sync_playwright

ROOT = Path(__file__).resolve().parent.parent
os.chdir(ROOT)

headers_txt = (ROOT / '_headers').read_text(encoding='utf-8')
csp_match = re.search(r'Content-Security-Policy:\s*(.+)', headers_txt)
assert csp_match, "Content-Security-Policy missing in _headers"
CSP_VALUE = csp_match.group(1).strip()


class CSPHandler(SimpleHTTPRequestHandler):
    def end_headers(self):
        self.send_header('Content-Security-Policy', CSP_VALUE)
        super().end_headers()

    def log_message(self, format, *args):
        pass


def check_no_overflow(page, label):
    metrics = page.evaluate("""() => ({
        scrollW: document.documentElement.scrollWidth,
        innerW: window.innerWidth
    })""")
    assert metrics['scrollW'] <= metrics['innerW'] + 2, (
        f"Horizontal overflow on {label}: scrollWidth={metrics['scrollW']} > innerWidth={metrics['innerW']}"
    )


def main():
    server = HTTPServer(('127.0.0.1', 0), CSPHandler)
    port = server.server_address[1]
    t = threading.Thread(target=server.serve_forever, daemon=True)
    t.start()

    page_errors = []
    console_errors = []

    try:
        with sync_playwright() as p:
            browser = p.chromium.launch(headless=True)

            # ------------------------------------------------------------------
            # 1. STOREFRONT (index.html) at 390x844 (Mobile) & 1280x800 (Desktop)
            # ------------------------------------------------------------------
            for vp_name, vp in [('mobile-390x844', {'width': 390, 'height': 844}),
                                ('desktop-1280x800', {'width': 1280, 'height': 800})]:
                ctx = browser.new_context(viewport=vp)
                page = ctx.new_page()
                page.on('pageerror', lambda e, tag=vp_name: page_errors.append(f"[storefront:{tag}] {e}"))
                page.on('console', lambda m, tag=vp_name: console_errors.append(f"[storefront:{tag}] {m.text}") if m.type == 'error' else None)

                page.goto(f'http://127.0.0.1:{port}/index.html', wait_until='networkidle')
                time.sleep(0.3)

                body_html = page.content()
                assert 'cost_price' not in body_html and 'moving_avg_cost' not in body_html, (
                    f"Cost field leaked in storefront DOM ({vp_name})"
                )
                check_no_overflow(page, f"index.html@{vp_name}")
                print(f"PASS Storefront {vp_name}: 0 errors, 0 CSP issues, 0 cost leak, 0 overflow")
                ctx.close()

            # ------------------------------------------------------------------
            # 2. ADMIN (admin.html) at 390x844 (Mobile-First)
            # ------------------------------------------------------------------
            ctx_m = browser.new_context(viewport={'width': 390, 'height': 844})
            page_m = ctx_m.new_page()
            page_m.on('pageerror', lambda e: page_errors.append(f"[admin:mobile] {e}"))
            page_m.on('console', lambda m: console_errors.append(f"[admin:mobile] {m.text}") if m.type == 'error' else None)

            page_m.goto(f'http://127.0.0.1:{port}/admin.html', wait_until='networkidle')
            page_m.locator('#authPinInput').fill('1234')
            page_m.locator('#authSubmitBtn').click()
            page_m.wait_for_selector('#adminShell:not(.hidden)', timeout=5000)

            assert page_m.locator('#adminMobBar').is_visible(), "Mobile bottom bar not visible at 390x844"
            check_no_overflow(page_m, "admin.html@overview@390x844")

            # Open More Drawer -> navigate to Reports -> verify Trial Balance
            page_m.locator('#moreBtn').click()
            page_m.wait_for_selector('#moreModal:not(.hidden)', timeout=3000)
            page_m.locator('[data-drawer-nav="reports"]').click()
            page_m.wait_for_selector('[data-rep-sub="trial_balance"]', timeout=5000)
            assert 'متوازن ✓' in page_m.locator('#mainRoot').inner_text()
            check_no_overflow(page_m, "admin.html@reports@390x844")
            print("PASS Admin mobile-390x844: PIN gate, mobile bar, more drawer, reports, 0 overflow")
            ctx_m.close()

            # ------------------------------------------------------------------
            # 3. ADMIN (admin.html) at 1280x800 (Desktop) — Full ERP & 5 Reports
            # ------------------------------------------------------------------
            ctx_d = browser.new_context(viewport={'width': 1280, 'height': 800})
            page_d = ctx_d.new_page()
            page_d.on('pageerror', lambda e: page_errors.append(f"[admin:desktop] {e}"))
            page_d.on('console', lambda m: console_errors.append(f"[admin:desktop] {m.text}") if m.type == 'error' else None)

            page_d.goto(f'http://127.0.0.1:{port}/admin.html', wait_until='networkidle')
            page_d.locator('#authPinInput').fill('1234')
            page_d.locator('#authSubmitBtn').click()
            page_d.wait_for_selector('#adminShell:not(.hidden)', timeout=5000)

            for tab in ['overview', 'orders', 'catalog', 'purchases', 'inventory', 'shipping', 'returns', 'reports', 'system']:
                page_d.locator(f'[data-nav="{tab}"]').click()
                time.sleep(0.15)
                check_no_overflow(page_d, f"admin.html@{tab}@1280x800")

            # Verify all 5 financial reports sub-tabs
            page_d.locator('[data-nav="reports"]').click()
            page_d.wait_for_selector('[data-rep-sub="trial_balance"]', timeout=5000)
            assert 'متوازن ✓' in page_d.locator('#mainRoot').inner_text()

            page_d.locator('[data-rep-sub="general_ledger"]').click()
            page_d.wait_for_selector('#repAccountSelect', timeout=3000)
            page_d.locator('[data-rep-sub="income_statement"]').click()
            time.sleep(0.15)
            assert 'قائمة الدخل' in page_d.locator('#mainRoot').inner_text()
            page_d.locator('[data-rep-sub="balance_sheet"]').click()
            time.sleep(0.15)
            assert 'متوازنة ✓' in page_d.locator('#mainRoot').inner_text()
            page_d.locator('[data-rep-sub="reconciliation"]').click()
            time.sleep(0.15)
            assert 'المطابقة الثلاثية سليمة ✓' in page_d.locator('#mainRoot').inner_text()

            print("PASS Admin desktop-1280x800: all 9 nav tabs + 5 IFRS reports verified, 0 overflow")
            ctx_d.close()

            browser.close()
    finally:
        server.shutdown()

    assert len(page_errors) == 0, f"Page errors: {page_errors}"
    assert len(console_errors) == 0, f"Console/CSP errors: {console_errors}"
    print("PASS PLAYWRIGHT S09 ALL: 0 page errors, 0 console errors, 0 CSP violations!")


if __name__ == '__main__':
    main()
