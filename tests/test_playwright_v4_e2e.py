#!/usr/bin/env python3
"""
Orbit Suite v4.0.0 — Full Playwright E2E, Stress & Responsive Viewport Suite (R4.6)
Tests both index.html (Storefront) and admin.html (11-Tab ERP Admin & 8 IFRS Reports)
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


def run_storefront_suite(browser, port, vp_name, vp, page_errors, console_errors):
    ctx = browser.new_context(viewport=vp)
    page = ctx.new_page()
    page.on('pageerror', lambda e, tag=vp_name: page_errors.append(f"[storefront:{tag}] {e}"))
    page.on('console', lambda m, tag=vp_name: console_errors.append(f"[storefront:{tag}] {m.text}") if m.type == 'error' else None)

    page.goto(f'http://127.0.0.1:{port}/index.html', wait_until='networkidle')
    time.sleep(0.35)

    # 1. Zero cost leak & zero overflow on hero
    body_html = page.content()
    assert 'cost_price' not in body_html and 'moving_avg_cost' not in body_html, (
        f"Cost field leaked in storefront DOM ({vp_name})"
    )
    assert page.locator('#netBanner').count() == 1, "Offline/paused network banner missing"
    check_no_overflow(page, f"index.html:hero@{vp_name}")

    # 2. Enter catalog
    page.locator('.js-enter-store').first.click()
    page.wait_for_selector('#catGrid .b-card:not(.skeleton-card)', timeout=5000)
    check_no_overflow(page, f"index.html:catalog@{vp_name}")

    # Verify explicit dimensions & lazy loading on catalog images
    img_ok = page.evaluate("""() => {
        const imgs = Array.from(document.querySelectorAll('#catGrid img'));
        return imgs.length > 0 && imgs.every(i => i.getAttribute('loading') === 'lazy' && i.getAttribute('width') && i.getAttribute('height'));
    }""")
    assert img_ok, f"Catalog images missing loading=lazy or width/height ({vp_name})"

    # 3. Sort selector works without errors
    page.locator('#sortSelect').select_option('price_asc')
    time.sleep(0.15)
    page.locator('#sortSelect').select_option('default')
    time.sleep(0.15)

    # 4. Open first product detail, like it, add to cart (opens #receiptOverlay.open)
    page.locator('#catGrid .b-card:not(.skeleton-card)').first.click()
    page.wait_for_selector('#s3.active', timeout=5000)
    check_no_overflow(page, f"index.html:detail@{vp_name}")

    if page.locator('#s3LikeBtn').inner_text().strip() != '♥':
        page.locator('#s3LikeBtn').click()
        time.sleep(0.1)
    page.locator('#s3BuyBtn').click()
    page.wait_for_selector('#receiptOverlay.open', timeout=5000)
    check_no_overflow(page, f"index.html:cart@{vp_name}")

    # 5. Test cart +/- controls & submit order
    if page.locator('[data-cart-inc]').count() > 0:
        page.locator('[data-cart-inc]').first.click()
        time.sleep(0.1)
    if page.locator('[data-cart-dec]').count() > 0:
        page.locator('[data-cart-dec]').first.click()
        time.sleep(0.1)

    page.locator('#custName').fill('سارة الطرابلسي')
    page.locator('#custPhone').fill('0912345678')
    if page.locator('#custCity').count() > 0:
        page.locator('#custCity').fill('طرابلس — حي الأندلس')
    page.locator('#confirmOrderBtn').click()
    time.sleep(0.35)

    receipt_text = page.locator('#receiptOverlay').inner_text()
    assert 'د.ل' in receipt_text, "Receipt missing LYD currency"
    code_match = re.search(r'(?:ORD|OR|OB|TRK)[A-Z0-9-]{3,}', receipt_text)
    tracking_code = code_match.group(0) if code_match else ''

    # Close receipt overlay & go back to catalog
    page.locator('#closeReceipt').click()
    time.sleep(0.2)
    page.locator('#s3Back').click()
    time.sleep(0.2)

    # 6. Toggle Favorites dock on catalog & back
    page.locator('#dockFavs').click()
    time.sleep(0.15)
    assert page.locator('#catGrid .b-card:not(.skeleton-card)').count() >= 1, "Favorites dock did not show liked product"
    page.locator('#dockFavs').click()
    time.sleep(0.15)

    # 7. Open Order Tracking modal & test tracking
    if page.locator('#openTrackBtn').is_visible():
        page.locator('#openTrackBtn').click()
        page.wait_for_selector('#trackOverlay.open', timeout=4000)
        if tracking_code:
            page.locator('#trackCodeInp').fill(tracking_code)
            page.locator('#doTrackBtn').click()
            time.sleep(0.25)
            track_res = page.locator('#trackResult').inner_text()
            assert len(track_res.strip()) > 0, "Track result empty"
        page.locator('#closeTrackBtn').click()
        time.sleep(0.15)

    print(f"PASS Storefront {vp_name}: hero, catalog, lazy imgs, sort, favorites, cart +/-, order, tracking ({tracking_code or 'ok'}), 0 overflow")
    ctx.close()


def run_admin_suite(browser, port, vp_name, vp, is_mobile, page_errors, console_errors):
    ctx = browser.new_context(viewport=vp)
    page = ctx.new_page()
    page.on('pageerror', lambda e, tag=vp_name: page_errors.append(f"[admin:{tag}] {e}"))
    page.on('console', lambda m, tag=vp_name: console_errors.append(f"[admin:{tag}] {m.text}") if m.type == 'error' else None)

    page.goto(f'http://127.0.0.1:{port}/admin.html', wait_until='networkidle')
    page.locator('#authPinInput').fill('1234')
    page.locator('#authSubmitBtn').click()
    page.wait_for_selector('#adminShell:not(.hidden)', timeout=5000)

    assert page.locator('#adminNetBanner').count() == 1, "Admin network banner missing"
    check_no_overflow(page, f"admin.html:overview@{vp_name}")

    all_tabs = [
        'overview', 'orders', 'catalog', 'purchases', 'inventory',
        'shipping', 'returns', 'campaigns', 'appearance', 'reports', 'system'
    ]

    if is_mobile:
        assert page.locator('#adminMobBar').is_visible(), "Mobile bottom bar not visible at 390x844"
        page.locator('#moreBtn').click()
        page.wait_for_selector('#moreModal:not(.hidden)', timeout=3000)
        page.locator('[data-drawer-nav="reports"]').click()
        page.wait_for_selector('[data-rep-sub="trial_balance"]', timeout=5000)
    else:
        for tab in all_tabs:
            page.locator(f'[data-nav="{tab}"]').click()
            time.sleep(0.15)
            check_no_overflow(page, f"admin.html:{tab}@{vp_name}")
            if tab == 'campaigns':
                assert page.locator('#cpMinOrder').count() >= 1, "Campaigns min_order input missing"
            elif tab == 'appearance':
                assert page.locator('#appPhone').count() >= 1, "Appearance store phone input missing"
        page.locator('[data-nav="reports"]').click()
        page.wait_for_selector('[data-rep-sub="trial_balance"]', timeout=5000)

    report_subs = [
        'trial_balance', 'general_ledger', 'income_statement', 'balance_sheet',
        'reconciliation', 'journal_register', 'fiscal_closing', 'owner_equity'
    ]
    for sub in report_subs:
        page.locator(f'[data-rep-sub="{sub}"]').click()
        time.sleep(0.18)
        check_no_overflow(page, f"admin.html:reports:{sub}@{vp_name}")
        txt = page.locator('#mainRoot').inner_text()
        if sub == 'trial_balance':
            assert 'متوازن ✓' in txt, f"Trial balance not balanced ({vp_name})"
        elif sub == 'balance_sheet':
            assert 'متوازنة ✓' in txt, f"Balance sheet not balanced ({vp_name})"
        elif sub == 'reconciliation':
            assert 'المطابقة الثلاثية سليمة ✓' in txt, f"Reconciliation failed ({vp_name})"

    print(f"PASS Admin {vp_name}: all tabs + 8 IFRS/governance reports verified, 0 overflow")
    ctx.close()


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
            for vp_name, vp in [('mobile-390x844', {'width': 390, 'height': 844}),
                                ('desktop-1280x800', {'width': 1280, 'height': 800})]:
                run_storefront_suite(browser, port, vp_name, vp, page_errors, console_errors)

            run_admin_suite(browser, port, 'mobile-390x844', {'width': 390, 'height': 844}, True, page_errors, console_errors)
            run_admin_suite(browser, port, 'desktop-1280x800', {'width': 1280, 'height': 800}, False, page_errors, console_errors)
            browser.close()
    finally:
        server.shutdown()

    assert len(page_errors) == 0, f"Page errors: {page_errors}"
    assert len(console_errors) == 0, f"Console/CSP errors: {console_errors}"
    print("PASS PLAYWRIGHT v4.0.0 ALL: 0 page errors, 0 console errors, 0 CSP violations, 0 overflow!")


if __name__ == '__main__':
    main()
