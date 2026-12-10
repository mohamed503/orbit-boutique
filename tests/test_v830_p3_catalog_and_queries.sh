#!/usr/bin/env bash
# ============================================================================
# Orbit Boutique Women — v8.3.0-P3 Progressive Catalog & Query Limits Proof Suite
# ============================================================================
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "=== [1/3] Static Python Audit: 39/39 Bounded select(...) Queries & Zero select('*') ==="
python3 - << 'PY'
import re, sys

with open("js/supabase-client.js", "r", encoding="utf-8") as f:
    src = f.read()

lines = src.splitlines()

# 1. Confirm 0 select('*') / select: '*' / select=*
star_matches = []
for i, line in enumerate(lines, 1):
    if line.strip().startswith("//"):
        continue
    if re.search(r"(select\s*:\s*['\"]\*['\"]|\bselect\s*=\s*\*|\bselect\s*\(\s*['\"]\*['\"])", line):
        star_matches.append((i, line.strip()))
assert len(star_matches) == 0, f"FAIL: found select('*') queries: {star_matches}"

# 2. Confirm staffQuery has explicit limit: '20'
staff_block_match = re.search(r"const\s+staffQuery\s*=\s*\{[\s\S]*?\};", src)
assert staff_block_match, "FAIL: staffQuery block not found in js/supabase-client.js"
assert re.search(r"\blimit\s*:\s*['\"]20['\"]", staff_block_match.group(0)), (
    f"FAIL: staffQuery missing limit: '20': {staff_block_match.group(0)}"
)

# 3. Verify every select(...) call (39/39) passes an explicit limit
select_calls = []
for i, line in enumerate(lines, 1):
    if line.strip().startswith("//"):
        continue
    if re.search(r"\bselect\s*\(", line) and not re.search(r"^\s*(async\s+)?function\s+select\s*\(", line):
        select_calls.append((i, line.strip()))

assert len(select_calls) >= 39, f"FAIL: expected >=39 select(...) calls, found {len(select_calls)}"

unbounded = []
for ln, txt in select_calls:
    # Look around the call site (up to 20 lines before for variable-built query objects like params/staffQuery/q, and 18 lines after for inline object literals)
    before = "\n".join(lines[max(0, ln - 22):ln])
    after = "\n".join(lines[ln - 1:min(len(lines), ln + 18)])
    has_inline_limit = bool(re.search(r"(\blimit\s*:|[?&]limit=\d+)", after))
    has_var_limit = bool(re.search(r"(\blimit\s*:|[?&]limit=\d+)", before))
    if not (has_inline_limit or has_var_limit):
        unbounded.append((ln, txt))

assert len(unbounded) == 0, f"FAIL: unbounded select(...) calls without limit: {unbounded}"

# 4. Static CSP & pagination checks on js/storefront-app.js
with open("js/storefront-app.js", "r", encoding="utf-8") as f:
    sf_src = f.read()

assert re.search(r"CATALOG_PAGE_SIZE\s*=\s*24", sf_src), "FAIL: CATALOG_PAGE_SIZE = 24 missing in js/storefront-app.js"
assert not re.search(r"\bon(click|error|load|change)\s*=", sf_src, re.IGNORECASE), (
    "FAIL: CSP violation — inline event handler found in js/storefront-app.js"
)

print(f"  PASS [Supabase Queries]: 0 select('*'), {len(select_calls)}/{len(select_calls)} select(...) calls have explicit limit (staffQuery limit: '20' verified)")
print("  PASS [Storefront Static]: CATALOG_PAGE_SIZE = 24 verified, 0 inline event handlers")
PY

echo "=== [2/3] Live Playwright Proof: 60-Product Progressive Catalog (24 -> 48 -> 60), Filter Reset & Empty State ==="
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
        ctx = browser.new_context(viewport={"width": 1280, "height": 900})
        page = ctx.new_page()
        page_errors = []
        console_errors = []
        page.on("pageerror", lambda e: page_errors.append(str(e)))
        page.on("console", lambda m: console_errors.append(m.text) if m.type == "error" else None)

        # 1. Load index.html to bootstrap OrbitBoutiqueDB, then inject 60 test products
        page.goto(f"{base}/index.html", wait_until="networkidle")
        page.wait_for_timeout(400)

        injected = page.evaluate("""() => {
            const existing = window.OrbitBoutiqueDB.getProducts();
            const tpl = existing[0];
            const list = [];
            for (let i = 1; i <= 60; i++) {
                const cat = i <= 30 ? 'عبايات' : 'فساتين';
                list.push({
                    ...tpl,
                    id: 'p3_test_' + i,
                    name: 'قطعة اختبار رقم ' + i + ' ' + cat,
                    shortName: 'قطعة ' + i,
                    category: cat,
                    price: 100 + i,
                    stock: 10,
                    variants: tpl.variants ? tpl.variants.map((v) => ({ ...v })) : []
                });
            }
            window.OrbitBoutiqueDB.saveProducts(list);
            return window.OrbitBoutiqueDB.getProducts().length;
        }""")
        assert injected == 60, f"FAIL: expected 60 injected products, got {injected}"

        # Reload so storefront-app initializes with the 60 products
        page.goto(f"{base}/index.html", wait_until="networkidle")
        page.wait_for_timeout(450)

        # Enter catalog screen
        page.locator(".hero-mode.active .hero-single-cta").click()
        page.wait_for_timeout(350)

        # Step A: Initial render -> 24 cards + Load More button showing remaining 36
        count_initial = page.locator("#catGrid .b-card").count()
        more_btn = page.locator("#catalogLoadMoreBtn")
        assert count_initial == 24, f"FAIL [Initial]: expected 24 cards, got {count_initial}"
        assert more_btn.count() == 1 and more_btn.is_visible(), "FAIL [Initial]: Load More button must be visible"
        more_txt_1 = more_btn.inner_text()
        assert "36" in more_txt_1, f"FAIL [Initial]: expected remaining 36 in button text, got '{more_txt_1}'"
        print(f"  PASS [Initial]: {count_initial} cards rendered, button='{more_txt_1}'")

        # Step B: First click -> 48 cards + Load More button showing remaining 12
        more_btn.click()
        page.wait_for_timeout(200)
        count_after_1 = page.locator("#catGrid .b-card").count()
        assert count_after_1 == 48, f"FAIL [Click 1]: expected 48 cards, got {count_after_1}"
        assert more_btn.count() == 1 and more_btn.is_visible(), "FAIL [Click 1]: Load More button must remain visible"
        more_txt_2 = more_btn.inner_text()
        assert "12" in more_txt_2, f"FAIL [Click 1]: expected remaining 12 in button text, got '{more_txt_2}'"
        print(f"  PASS [Click 1]: {count_after_1} cards rendered, button='{more_txt_2}'")

        # Step C: Second click -> 60 cards + Load More button hidden
        more_btn.click()
        page.wait_for_timeout(200)
        count_after_2 = page.locator("#catGrid .b-card").count()
        assert count_after_2 == 60, f"FAIL [Click 2]: expected 60 cards, got {count_after_2}"
        assert page.locator("#catalogLoadMoreBtn").count() == 0, "FAIL [Click 2]: Load More button must be hidden at 60/60"
        print(f"  PASS [Click 2]: {count_after_2} cards rendered, Load More button hidden")

        # Step D: Category change resets visibleLimit to 24 (category 'عبايات' has 30 items -> 24 cards + remaining 6)
        page.locator("#catPills .cat-pill", has_text="عبايات").click()
        page.wait_for_timeout(200)
        count_cat = page.locator("#catGrid .b-card").count()
        assert count_cat == 24, f"FAIL [Category Reset]: expected 24 cards after switching to 'عبايات', got {count_cat}"
        cat_more_txt = page.locator("#catalogLoadMoreBtn").inner_text()
        assert "6" in cat_more_txt, f"FAIL [Category Reset]: expected remaining 6 in button text, got '{cat_more_txt}'"
        print(f"  PASS [Category Reset]: visibleLimit reset to {count_cat} cards, button='{cat_more_txt}'")

        # Expand again, then verify Search input also resets visibleLimit to 24
        page.locator("#catalogLoadMoreBtn").click()
        page.wait_for_timeout(150)
        assert page.locator("#catGrid .b-card").count() == 30, "FAIL: expected 30 cards in 'عبايات'"
        page.locator("#searchInput").fill("قطعة اختبار")
        page.wait_for_timeout(200)
        count_search = page.locator("#catGrid .b-card").count()
        assert count_search == 24, f"FAIL [Search Reset]: expected 24 cards after search input, got {count_search}"
        print(f"  PASS [Search Reset]: visibleLimit reset to {count_search} cards on search")

        # Step E: Non-existent search -> Empty State + Reset Filters button -> restores 24 cards
        page.locator("#searchInput").fill("___NON_EXISTENT_ITEM_XYZ___")
        page.wait_for_timeout(200)
        assert page.locator("#catGrid .b-card").count() == 0, "FAIL [Empty State]: expected 0 cards"
        empty_box = page.locator("#catGrid .catalog-empty-state")
        reset_btn = page.locator("#resetCatalogFiltersBtn")
        assert empty_box.count() == 1 and empty_box.is_visible(), "FAIL [Empty State]: empty state container missing"
        assert reset_btn.count() == 1 and reset_btn.is_visible(), "FAIL [Empty State]: reset filters button missing"
        print(f"  PASS [Empty State]: empty container visible with button='{reset_btn.inner_text()}'")

        reset_btn.click()
        page.wait_for_timeout(250)
        count_restored = page.locator("#catGrid .b-card").count()
        search_val = page.locator("#searchInput").input_value()
        assert count_restored == 24, f"FAIL [Reset Filters]: expected 24 cards after reset, got {count_restored}"
        assert search_val == "", f"FAIL [Reset Filters]: expected empty search input, got '{search_val}'"
        assert page.locator("#catalogLoadMoreBtn").count() == 1, "FAIL [Reset Filters]: Load More button must reappear"
        print(f"  PASS [Reset Filters]: restored {count_restored} cards and cleared #searchInput")

        # Step F: Verify 0 inline onclick= attributes in #catGrid and 0 console/page errors
        inline_handlers = page.evaluate("""() => {
            const all = document.querySelectorAll('#catGrid *');
            let bad = 0;
            for (const el of all) {
                for (const attr of el.attributes) {
                    if (/^on/i.test(attr.name)) bad++;
                }
            }
            return bad;
        }""")
        assert inline_handlers == 0, f"FAIL [CSP]: found {inline_handlers} inline event attributes in #catGrid"
        assert len(page_errors) == 0, f"FAIL: page errors: {page_errors}"
        assert len(console_errors) == 0, f"FAIL: console errors: {console_errors}"
        print("  PASS [Runtime & CSP]: 0 inline on* attributes, 0 page errors, 0 console errors")

        ctx.close()
        browser.close()
finally:
    httpd.shutdown()
PY

echo "=== [3/3] Running Phase 2 + Phase 1 + Full Master Regression Gate ==="
bash --norc --noprofile "$ROOT_DIR/tests/test_v830_p2_images_and_lcp.sh"

echo "ALL v8.3.0-P3 PROGRESSIVE CATALOG, 39/39 BOUNDED QUERIES & ZERO-REGRESSION CHECKS PASSED 100%!"
