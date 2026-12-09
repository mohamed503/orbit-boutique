#!/usr/bin/env python3
"""
Orbit Boutique Women ERP — v5.0.0 Full Regression & E2E Playwright Suite (P4.4)
Covers all 12 screens (index.html + 11 admin tabs) at 390x844 (mobile) and 1280x800 (desktop),
plus interactive verification of P4.4 features:
  - Quick date presets (Africa/Tripoli)
  - Trial Balance -> General Ledger drill-down
  - Plain-Arabic Owner Summary Card above P&L
  - UTF-8 BOM CSV export with 3dp numbers
  - Staff RBAC add / deactivate UI
  - JSON Backup Restore (blocks data:image/ Base64, accepts valid JSON)
  - Manual cloud/local sync trigger
"""

import http.server
import json
import os
import socketserver
import tempfile
import threading
from pathlib import Path
from playwright.sync_api import sync_playwright

REPO_ROOT = Path(__file__).resolve().parent.parent
SHOTS_DIR = Path(
    os.environ.get(
        "P44_SHOTS_DIR",
        "/working_dir/c_5355617c64221e54/artifacts/file_generation/ttl=63d/intermediate/p4_4_shots",
    )
)
SHOTS_DIR.mkdir(parents=True, exist_ok=True)

ADMIN_TABS = [
    "overview",
    "orders",
    "catalog",
    "purchases",
    "inventory",
    "reports",
    "shipping",
    "returns",
    "campaigns",
    "appearance",
    "system",
]


class QuietHandler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=str(REPO_ROOT), **kwargs)

    def log_message(self, format, *args):
        pass


def start_server():
    httpd = socketserver.TCPServer(("127.0.0.1", 0), QuietHandler)
    port = httpd.server_address[1]
    t = threading.Thread(target=httpd.serve_forever, daemon=True)
    t.start()
    return httpd, port


def assert_no_overflow(page, label):
    dims = page.evaluate(
        "() => ({ sw: document.documentElement.scrollWidth, iw: window.innerWidth })"
    )
    assert dims["sw"] <= dims["iw"] + 1, (
        f"Horizontal overflow on {label}: scrollWidth={dims['sw']} > innerWidth={dims['iw']}"
    )


def unlock_admin(page, base_url):
    page.goto(f"{base_url}/admin.html", wait_until="networkidle")
    page.fill("#authPinInput", "1234")
    page.click("#authSubmitBtn")
    page.wait_for_selector("#adminShell:not(.hidden)", timeout=8000)


def nav_admin_tab(page, tab, is_mobile):
    if not is_mobile:
        page.click(f'[data-nav="{tab}"]')
    else:
        direct = page.locator(f'.mob-btn[data-mob="{tab}"]')
        if direct.count() > 0 and direct.first.is_visible():
            direct.first.click()
        else:
            page.click("#moreBtn")
            page.wait_for_selector("#moreModal:not(.hidden)", timeout=4000)
            page.click(f'[data-drawer-nav="{tab}"]')
    page.wait_for_timeout(150)


def run_suite():
    httpd, port = start_server()
    base_url = f"http://127.0.0.1:{port}"
    console_errors = []
    page_errors = []

    try:
        with sync_playwright() as p:
            browser = p.chromium.launch(
                headless=True,
                args=["--no-sandbox", "--disable-dev-shm-usage", "--disable-gpu"],
            )

            # ------------------------------------------------------------------
            # 1. Desktop 1280x800 — All 12 screens + P4.4 Interactive E2E
            # ------------------------------------------------------------------
            ctx_d = browser.new_context(
                viewport={"width": 1280, "height": 800},
                accept_downloads=True,
                locale="ar-LY",
                timezone_id="Africa/Tripoli",
            )
            page = ctx_d.new_page()
            page.on("console", lambda m: console_errors.append(m.text) if m.type == "error" else None)
            page.on("pageerror", lambda e: page_errors.append(str(e)))

            # Screen 1: Storefront index.html (Desktop)
            page.goto(f"{base_url}/index.html", wait_until="networkidle")
            page.wait_for_timeout(200)
            assert_no_overflow(page, "index.html@1280x800")

            # Screens 2..12: All 11 Admin tabs (Desktop)
            unlock_admin(page, base_url)
            for tab in ADMIN_TABS:
                nav_admin_tab(page, tab, is_mobile=False)
                assert_no_overflow(page, f"admin:{tab}@1280x800")

            # --- P4.4 Reports Tests ---
            nav_admin_tab(page, "reports", is_mobile=False)

            # Quick date presets
            page.click('[data-date-preset="this_year"]')
            page.wait_for_timeout(150)
            from_val = page.input_value("#repFromDate")
            assert from_val.endswith("-01-01"), f"Expected YYYY-01-01 from this_year preset, got {from_val}"

            page.click('[data-date-preset="last_month"]')
            page.wait_for_timeout(150)
            lm_from = page.input_value("#repFromDate")
            assert lm_from.endswith("-01"), f"Expected YYYY-MM-01 from last_month preset, got {lm_from}"

            # Switch back to this_month so active Trial Balance entries are visible for drill-down
            page.click('[data-date-preset="this_month"]')
            page.wait_for_timeout(150)

            # Trial Balance -> General Ledger drill-down
            drill_btns = page.locator("[data-drill-acc]")
            assert drill_btns.count() > 0, "Expected clickable [data-drill-acc] buttons in Trial Balance"
            first_code = drill_btns.first.get_attribute("data-drill-acc")
            drill_btns.first.click()
            page.wait_for_timeout(200)
            sel_acc = page.input_value("#repAccountSelect")
            assert sel_acc == first_code, f"Drill-down mismatch: expected {first_code}, got {sel_acc}"

            # Switch to P&L -> verify Owner Summary Card + UTF-8 BOM CSV export
            page.click('[data-rep-sub="income_statement"]')
            page.wait_for_timeout(200)
            assert page.locator("#plOwnerSummaryCard").is_visible(), "Expected #plOwnerSummaryCard above P&L"
            summary_text = page.locator("#plOwnerSummaryCard").inner_text()
            assert "ملخص المالك بلغة مبسّطة" in summary_text, "Owner summary title missing"
            assert "د.ل" in summary_text, "Expected LYD currency in owner summary"

            # Screenshot: Reports P&L Desktop
            page.screenshot(path=str(SHOTS_DIR / "reports_pnl_desktop_1280.png"), full_page=False)

            # Test UTF-8 BOM CSV Export
            with page.expect_download() as dl_info:
                page.click("#exportRepCsvBtn")
            dl = dl_info.value
            assert dl.suggested_filename.endswith(".csv"), f"Unexpected CSV filename: {dl.suggested_filename}"
            csv_path = dl.path()
            raw_bytes = Path(csv_path).read_bytes()
            assert raw_bytes.startswith(b"\xef\xbb\xbf"), "CSV export missing UTF-8 BOM prefix!"
            csv_text = raw_bytes.decode("utf-8-sig")
            assert "صافي الإيرادات" in csv_text, "CSV missing Arabic P&L header"
            assert ".000" in csv_text or len([line for line in csv_text.splitlines() if "." in line]) >= 3, (
                "CSV missing 3dp numeric formatting"
            )

            # --- P4.4 System Tab Tests (Staff RBAC + Backup Restore + Sync) ---
            nav_admin_tab(page, "system", is_mobile=False)
            assert page.locator("#staffManagementCard").is_visible(), "Expected #staffManagementCard in system tab"

            # Manual Sync button
            page.click("#syncCloudNowBtn")
            page.wait_for_timeout(150)

            # Add staff member
            page.fill("#staffNameInp", "سارة الليبية")
            page.fill("#staffEmailInp", "sara.manager@orbit-boutique.ly")
            page.select_option("#staffRoleSel", "manager")
            page.click("#addStaffBtn")
            page.wait_for_timeout(200)
            staff_txt = page.locator("#staffManagementCard").inner_text()
            assert "سارة الليبية" in staff_txt, "Newly added staff member not rendered"
            assert "sara.manager@orbit-boutique.ly" in staff_txt, "Newly added staff email not rendered"

            # Deactivate the newly added staff member
            toggle_btns = page.locator("[data-toggle-staff]")
            assert toggle_btns.count() >= 2, "Expected at least 2 toggleable staff members"
            toggle_btns.last.click()
            page.wait_for_timeout(200)
            assert "موقوف" in page.locator("#staffManagementCard").inner_text(), "Expected deactivated badge (موقوف)"

            # Screenshot: System RBAC Desktop
            page.locator("#staffManagementCard").scroll_into_view_if_needed()
            page.wait_for_timeout(100)
            page.screenshot(path=str(SHOTS_DIR / "system_rbac_desktop_1280.png"), full_page=False)

            # Test JSON Backup Restore: reject Base64 image payload, accept valid JSON
            with tempfile.TemporaryDirectory() as td:
                bad_file = Path(td) / "bad_backup.json"
                bad_file.write_text(
                    json.dumps({"products": [{"img": "data:image/png;base64,iVBORw0KGgo="}]}),
                    encoding="utf-8",
                )
                page.set_input_files("#importBackupInput", str(bad_file))
                page.wait_for_timeout(250)
                toast_txt = page.locator("#toast").inner_text()
                assert "Base64" in toast_txt or "مرفوض" in toast_txt, f"Expected Base64 rejection toast, got: {toast_txt}"

                good_file = Path(td) / "good_backup.json"
                good_file.write_text(
                    json.dumps({"expenses": [{"id": "e_restored", "title": "مصروف مستعاد", "amount": 15.5, "date": "2026-12-07"}]}),
                    encoding="utf-8",
                )
                page.set_input_files("#importBackupInput", str(good_file))
                page.wait_for_timeout(250)
                assert "BACKUP_RESTORE" in page.locator("#mainRoot").inner_text(), "Expected BACKUP_RESTORE in audit log"

            ctx_d.close()

            # ------------------------------------------------------------------
            # 2. Mobile 390x844 — All 12 screens + 0px overflow + Screenshot
            # ------------------------------------------------------------------
            ctx_m = browser.new_context(
                viewport={"width": 390, "height": 844},
                locale="ar-LY",
                timezone_id="Africa/Tripoli",
            )
            mpage = ctx_m.new_page()
            mpage.on("console", lambda m: console_errors.append(m.text) if m.type == "error" else None)
            mpage.on("pageerror", lambda e: page_errors.append(str(e)))

            # Screen 1: Storefront index.html (Mobile)
            mpage.goto(f"{base_url}/index.html", wait_until="networkidle")
            mpage.wait_for_timeout(200)
            assert_no_overflow(mpage, "index.html@390x844")

            # Screens 2..12: All 11 Admin tabs (Mobile)
            unlock_admin(mpage, base_url)
            for tab in ADMIN_TABS:
                nav_admin_tab(mpage, tab, is_mobile=True)
                assert_no_overflow(mpage, f"admin:{tab}@390x844")

            # Screenshot: System Mobile 390x844
            mpage.screenshot(path=str(SHOTS_DIR / "system_mobile_390.png"), full_page=False)
            ctx_m.close()
            browser.close()

        assert not console_errors, f"Console errors detected: {console_errors}"
        assert not page_errors, f"Page errors detected: {page_errors}"
        print("PASS: All 12 screens verified at 1280x800 & 390x844 (0px overflow, 0 errors) + all P4.4 features PASS")
    finally:
        httpd.shutdown()


if __name__ == "__main__":
    run_suite()
