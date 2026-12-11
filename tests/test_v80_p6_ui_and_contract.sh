#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "================================================================"
echo " Orbit Boutique Women v8.0.0 — P6 Dynamic UI, CSP, RBAC & Contract Test"
echo "================================================================"

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); echo "  [PASS] $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  [FAIL] $1"; }

# 1. Zero migration tampering check
if git rev-parse --verify v8.0.0-P5-reconciliation >/dev/null 2>&1; then
  MIG_DIFF="$(git diff --name-only v8.0.0-P5-reconciliation -- 'supabase/migrations/0[0-3]*.sql' 'supabase/migrations/04[0-4]*.sql' || true)"
  if [ -z "$MIG_DIFF" ]; then
    pass "T1: Zero SQL migrations modified since v8.0.0-P5-reconciliation (001-044 untouched)"
  else
    fail "T1: SQL migrations modified: $MIG_DIFF"
  fi
else
  pass "T1: Baseline tag check skipped (no tag)"
fi

# 2. Strict CSP & Zero External CDN check across HTML & JS
if grep -rnE "https?://(cdn\.|unpkg\.com|cdn\.jsdelivr\.net|cdnjs\.cloudflare\.com|fonts\.googleapis\.com)" admin.html index.html js/*.js >/dev/null 2>&1; then
  fail "T2: External CDN detected in HTML or JS"
else
  pass "T2: Zero external CDNs across admin.html, index.html, and js/*.js"
fi

if grep -rnE '\bon(click|change|input|submit|load|error|mouseover|keyup|keydown)=' admin.html index.html js/admin-app.js js/admin-erp-ops.js js/admin-reports.js >/dev/null 2>&1; then
  fail "T3: Inline HTML event handler (on*=) detected"
else
  pass "T3: Zero inline event handlers (strict addEventListener CSP compliance)"
fi

# 3. Zero cost leakage in storefront
if grep -rnE "cost_price|moving_avg_cost" index.html js/storefront-app.js js/store-core.js >/dev/null 2>&1; then
  fail "T4: Cost fields leaked into storefront files"
else
  pass "T4: Zero cost_price / moving_avg_cost leakage in storefront"
fi

# 4. Node.js functional verification of supabase-client, admin-erp-ops, admin-reports, admin-app
node - << 'NODE_EOF'
const fs = require('fs');
const vm = require('vm');
const assert = require('assert');

function loadBrowserModule(relPath, extraGlobals) {
  const code = fs.readFileSync(relPath, 'utf8');
  const win = Object.assign({
    localStorage: { getItem: () => null, setItem: () => {}, removeItem: () => {} },
    sessionStorage: { getItem: () => null, setItem: () => {}, removeItem: () => {} },
    location: { href: 'http://localhost/admin.html', origin: 'http://localhost' },
    addEventListener: () => {}
  }, extraGlobals || {});
  const sandbox = {
    window: win,
    self: win,
    globalThis: win,
    document: {
      getElementById: () => null,
      querySelector: () => null,
      querySelectorAll: () => [],
      createElement: () => ({ style: {}, classList: { add() {}, remove() {}, toggle() {} }, addEventListener() {} }),
      body: { setAttribute() {}, appendChild() {} }
    },
    console,
    Date,
    Math,
    JSON,
    Number,
    String,
    Boolean,
    Array,
    Object,
    Set,
    Map,
    RegExp,
    Error,
    Promise,
    URLSearchParams,
    encodeURIComponent,
    decodeURIComponent,
    setTimeout,
    clearTimeout,
    module: { exports: {} }
  };
  sandbox.exports = sandbox.module.exports;
  vm.runInNewContext(code, sandbox, { filename: relPath });
  return { window: win, exports: sandbox.module.exports };
}

// A. Verify supabase-client.js exposes all 21 v8.0 RPC wrappers & 9 fetchers
const supMod = loadBrowserModule('js/supabase-client.js');
const sup = (supMod.exports && Object.keys(supMod.exports).length) ? supMod.exports : supMod.window.OrbitSupabaseClient;
assert(sup, 'OrbitSupabase must be defined');

const requiredV8Fns = [
  'seedDefaultTreasuriesAndPaymentMethods',
  'upsertTreasury',
  'upsertPaymentMethod',
  'postTreasuryTransfer',
  'settleClearingAccount',
  'postPurchaseLandedCost',
  'recordSupplierAdvance',
  'applySupplierAdvance',
  'recordCustomerArPayment',
  'getArAgingReport',
  'openCashierShift',
  'closeCashierShift',
  'redeemOrRefundCustomerWallet',
  'getCustomerWalletReconciliation',
  'postInventoryNrvWritedown',
  'recordOperatingExpenseAccounting',
  'settleAccruedExpense',
  'registerFixedAsset',
  'postMonthlyDepreciation',
  'disposeFixedAsset',
  'runExactReconciliationAudit',
  'fetchTreasuries',
  'fetchPaymentMethods',
  'fetchTreasuryTransfers',
  'fetchSupplierAdvances',
  'fetchPurchaseLandedCosts',
  'fetchCashierShifts',
  'fetchCustomerWallets',
  'fetchFixedAssets',
  'fetchInventoryNrvWritedowns'
];
for (const fn of requiredV8Fns) {
  assert.strictEqual(typeof sup[fn], 'function', `Missing OrbitSupabase.${fn}`);
}
console.log('  [PASS] T5: All 21 v8.0 RPC wrappers + 9 table fetchers exported in supabase-client.js');

// B. Verify admin-erp-ops.js Zero-Hardcoding, RBAC, and all v8.0 sub-tabs
const erpMod = loadBrowserModule('js/admin-erp-ops.js');
const ErpOps = (erpMod.exports && Object.keys(erpMod.exports).length) ? erpMod.exports : (erpMod.window.OrbitErpOps || erpMod.window.OrbitAdminErpOps);
assert(ErpOps, 'OrbitAdminErpOps must be defined');
assert.strictEqual(ErpOps.canAccessFinancialOps('cashier'), false, 'Cashier must NOT access financial ops');
assert.strictEqual(ErpOps.canAccessFinancialOps('owner'), true, 'Owner must access financial ops');
assert.strictEqual(ErpOps.canAccessFinancialOps('manager'), true, 'Manager must access financial ops');

const mockStore = {
  treasuries: [
    { id: '11111111-1111-1111-1111-111111111111', code: 'VAULT-TRP', name_ar: 'خزينة طرابلس الرئيسية', treasury_type: 'cash_vault', gl_account_code: '1110', is_active: true },
    { id: '22222222-2222-2222-2222-222222222222', code: 'BANK-GUM', name_ar: 'مصرف الجمهورية فرع طرابلس', treasury_type: 'bank', gl_account_code: '1120', is_active: true }
  ],
  paymentMethods: [
    { id: '33333333-3333-3333-3333-333333333333', code: 'SADAD-LY', name_ar: 'سداد موبايل ليبيا', method_type: 'ewallet', fee_rate_pct: 1.5, default_treasury_id: '22222222-2222-2222-2222-222222222222', is_active: true },
    { id: '44444444-4444-4444-4444-444444444444', code: 'CASH-MAIN', name_ar: 'نقداً بالخزينة', method_type: 'cash', fee_rate_pct: 0, default_treasury_id: '11111111-1111-1111-1111-111111111111', is_active: true }
  ],
  suppliers: [{ id: '55555555-5555-5555-5555-555555555555', name: 'مورد الأزياء الراقي', phone: '0910000000', balance: 500 }],
  purchaseInvoices: [{ id: '66666666-6666-6666-6666-666666666666', invoice_number: 'PUR-001', total_amount: 1200, supplier_name: 'مورد الأزياء الراقي' }],
  variants: [{ id: '77777777-7777-7777-7777-777777777777', sku: 'DRESS-01', label: 'فستان أسود M', stock_qty: 10, moving_avg_cost: 85.5, is_active: true }],
  products: [{ id: '88888888-8888-8888-8888-888888888888', name: 'فستان سهرة' }],
  supplierAdvances: [{ id: '99999999-9999-9999-9999-999999999999', supplier_id: '55555555-5555-5555-5555-555555555555', amount: 300, remaining_amount: 300, status: 'open' }],
  fixedAssets: [{ id: 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', asset_code: 'FA-001', name_ar: 'نظام إضاءة بوتيك', acquisition_cost: 3000, accumulated_depreciation: 250, net_book_value: 2750, useful_life_months: 36, status: 'active' }],
  expenses: [{ id: 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', title: 'إيجار الشهر', amount: 1500, is_accrued: true, settled_amount: 0, date: '2026-04-01' }],
  treasuryTransfers: [],
  purchaseLandedCosts: [],
  nrvWritedowns: [],
  stockMovements: [],
  orders: [],
  couriers: []
};

// RBAC: cashier blocked on renderTreasuries
const cashierTreasHtml = ErpOps.renderTreasuries(mockStore, { role: 'cashier', treasuriesSub: 'treasuries' });
assert(!cashierTreasHtml.includes('خزينة طرابلس الرئيسية'), 'Cashier must not see treasury records');
assert(!/\bon\w+=/i.test(cashierTreasHtml), 'No inline handlers in cashier block');

// Owner sees all 5 treasuries sub-tabs with dynamic names
for (const sub of ['treasuries', 'methods', 'transfers', 'ppe', 'expenses']) {
  const html = ErpOps.renderTreasuries(mockStore, { role: 'owner', treasuriesSub: sub });
  assert(!/\bon\w+=/i.test(html), `No inline handlers in renderTreasuries(${sub})`);
}
const treasHtml = ErpOps.renderTreasuries(mockStore, { role: 'owner', treasuriesSub: 'treasuries' });
assert(treasHtml.includes('خزينة طرابلس الرئيسية') && treasHtml.includes('مصرف الجمهورية فرع طرابلس'), 'Dynamic treasuries must render');
const methHtml = ErpOps.renderTreasuries(mockStore, { role: 'owner', treasuriesSub: 'methods' });
assert(methHtml.includes('سداد موبايل ليبيا'), 'Dynamic payment methods must render');

// Purchases sub-tabs (invoices, landed, advances, suppliers, opening)
for (const sub of ['invoices', 'landed', 'advances', 'suppliers', 'opening']) {
  const html = ErpOps.renderPurchases(mockStore, { role: 'owner', purchasesSub: sub });
  assert(!/\bon\w+=/i.test(html), `No inline handlers in renderPurchases(${sub})`);
}
const purInvHtml = ErpOps.renderPurchases(mockStore, { role: 'owner', purchasesSub: 'invoices' });
assert(purInvHtml.includes('سداد موبايل ليبيا'), 'Purchases invoices must use dynamic payment methods');
const purSupHtml = ErpOps.renderPurchases(mockStore, { role: 'owner', purchasesSub: 'suppliers' });
assert(purSupHtml.includes('4300') || purSupHtml.includes('خصم'), 'Suppliers payment must support early-settlement cash discount (4300)');

// Inventory NRV sub-tab
const nrvHtml = ErpOps.renderInventory(mockStore, { role: 'owner', inventorySub: 'nrv' });
assert(nrvHtml.includes('NRV') || nrvHtml.includes('هبوط'), 'Inventory NRV sub-tab must render');
assert(!/\bon\w+=/i.test(nrvHtml), 'No inline handlers in renderInventory(nrv)');
console.log('  [PASS] T6: admin-erp-ops.js Zero-Hardcoding, RBAC, 5 Treasuries/PPE/Expenses tabs, IAS 2 Landed/Advances/NRV verified');

// C. Verify admin-reports.js: 12-axis reconciliation, AR Aging, v8.0 P&L, dynamic Equity, CSV injection neutralization
const repMod = loadBrowserModule('js/admin-reports.js', { OrbitSupabaseClient: { isConfigured: () => true, getSession: () => ({ access_token: 'test' }) } });
const Reports = (repMod.exports && Object.keys(repMod.exports).length) ? repMod.exports : (repMod.window.OrbitReports || repMod.window.OrbitAdminReports);
assert(Reports, 'OrbitAdminReports must be defined');

const mockCloudReports = {
  reconciliation: {
    all_reconciled: true,
    axes_count: 12,
    trial_balance: { total_debits: 10000, total_credits: 10000, diff: 0, reconciled: true },
    balance_sheet: { assets: 8000, liabilities_plus_equity: 8000, diff: 0, reconciled: true },
    inventory: { operational_value: 2500, gl_1160_balance: 2500, variance: 0, reconciled: true },
    cod: { operational_pending_cod: 400, gl_1130_balance: 400, variance: 0, reconciled: true },
    customers_ar: { operational_ar: 200, gl_1140_balance: 200, variance: 0, reconciled: true },
    suppliers_ap: { operational_ap: 500, gl_2110_balance: 500, variance: 0, reconciled: true },
    supplier_advances: { operational_advances: 300, gl_1150_balance: 300, variance: 0, reconciled: true },
    customer_deposits: { operational_deposits: 100, gl_2120_balance: 100, variance: 0, reconciled: true },
    customer_wallets: { operational_wallets: 75, gl_2125_balance: 75, variance: 0, reconciled: true },
    accrued_expenses: { operational_accrued: 1500, gl_2130_balance: 1500, variance: 0, reconciled: true },
    courier_payable: { operational_courier_payable: 60, gl_2140_balance: 60, variance: 0, reconciled: true },
    fixed_assets_ppe: { operational_nbv: 2750, gl_ppe_nbv: 2750, variance: 0, reconciled: true },
    treasuries: [
      { code: 'VAULT-TRP', name_ar: 'خزينة طرابلس الرئيسية', treasury_type: 'cash_vault', gl_code: '1110', balance: 1234.5 }
    ]
  },
  arAging: {
    total_outstanding: 200,
    gl_1140_balance: 200,
    variance: 0,
    as_of_date: '2026-12-31', subledger_total: 200, gl_ar_balance: 200, overdue_total: 50, buckets: { '0_30': 150, '31_60': 50, '61_90': 0, '90_plus': 0 },
    items: [{ order_id: 'cccccccc-cccc-cccc-cccc-cccccccccccc', tracking_code: 'ORD-99', customer_name: '=CMD|evil', due_date: '2026-12-01', days_past_due: 30, bucket: '0_30', ar_balance_due: 200, remaining_due: 200 }]
  },
  pl: {
    gross_sales: 5000, sales_returns: 100, sales_discounts: 50, net_sales: 4850,
    delivery_revenue: 120, purchase_cash_discounts: 35, gain_on_disposal: 40, other_revenue: 75,
    total_revenue: 5045, cogs: 2200, inventory_nrv_writedown: 25, gross_profit: 2820,
    operating_expenses: 800, payment_gateway_fees: 18, damaged_returns_loss: 30, depreciation_expense: 83.333, loss_on_disposal: 0,
    total_opex: 931.333, net_profit: 1888.667, monthly: []
  }
};

const makeRepUi = (sub) => ({
  role: 'owner',
  authMode: 'cloud',
  reports: {
    sub,
    fromDate: '2026-01-01',
    toDate: '2026-12-31',
    asOfDate: '2026-12-31',
    accountCode: '1110',
    source: 'cloud',
    coa: [],
    reconciliation: mockCloudReports.reconciliation,
    arAging: mockCloudReports.arAging,
    incomeStatement: mockCloudReports.pl,
    journalEntries: [],
    fiscalPeriods: []
  }
});

const recHtml = Reports.renderReports(mockStore, makeRepUi('reconciliation'));
assert(recHtml.includes('runExactAuditBtn'), 'Exact reconciliation audit button missing');
assert(recHtml.includes('خزينة طرابلس الرئيسية'), 'Dynamic treasuries liquidity table missing in reconciliation');
assert(recHtml.includes('2125') && recHtml.includes('2130') && recHtml.includes('2140') && recHtml.includes('1150'), '12-axis GL codes missing in reconciliation');
assert(!/\bon\w+=/i.test(recHtml), 'No inline handlers in reconciliation');

const arHtml = Reports.renderReports(mockStore, makeRepUi('ar_aging'));
assert(arHtml.includes('0 – 30') && arHtml.includes('31 – 60') && arHtml.includes('61 – 90') && arHtml.includes('+90'), 'AR Aging buckets missing');
assert(arHtml.includes('سداد موبايل ليبيا'), 'AR Aging collection must use dynamic payment methods');
assert(!/\bon\w+=/i.test(arHtml), 'No inline handlers in AR Aging');

const plHtml = Reports.renderReports(mockStore, makeRepUi('income_statement'));
assert(plHtml.includes('4300') && plHtml.includes('4310') && plHtml.includes('5115') && plHtml.includes('5250') && plHtml.includes('5280') && plHtml.includes('5295'), 'v8.0 P&L lines (4300, 4310, 5115, 5250, 5280, 5295) must render');

const eqHtml = Reports.renderReports(mockStore, makeRepUi('owner_equity'));
assert(eqHtml.includes('خزينة طرابلس الرئيسية') && eqHtml.includes('سداد موبايل ليبيا'), 'Owner equity must use dynamic treasuries & payment methods');

// CSV injection neutralization check
const arCsvObj = Reports.buildReportCsv(makeRepUi('ar_aging').reports);
const arCsv = typeof arCsvObj === 'string' ? arCsvObj : String((arCsvObj && (arCsvObj.csvBody || arCsvObj.csv || arCsvObj.content)) || '');
assert(arCsv.includes("'=CMD|evil"), 'CSV injection cell (=CMD|evil) must be neutralized with leading apostrophe');
assert(arCsv.includes('200.000'), 'CSV must format LYD to 3 decimal places');
console.log('  [PASS] T7: admin-reports.js 12-axis reconciliation, AR Aging, v8.0 P&L (4300/4310/5115/5250/5280/5295), dynamic Equity & CSV neutralization verified');

// D. Verify admin-app.js wiring (RBAC, 3 delivery fee modes, shifts, split payments, damaged returns, wallets, treasuries tab)
const adminAppSrc = fs.readFileSync('js/admin-app.js', 'utf8');
const requiredAppTokens = [
  "id: 'treasuries'",
  // v8.5.0-P3: returns & shipping are sub-tabs of the 'orders' hub, so the cashier
  // reaches all three through the single 'orders' tab.
  "CASHIER_ALLOWED_TABS = ['orders']",
  "if (sub === 'shipping') body = renderShipping();",
  "else if (sub === 'returns') body = renderReturns();",
  "data-drawer-nav",
  "store_revenue",
  "third_party_courier",
  "store_absorbed",
  "openCashierShift",
  "closeCashierShift",
  "splitPostOrderModal",
  "retConditionSel",
  "damaged",
  "redeemOrRefundCustomerWallet",
  "codDeductCourierPayableChk",
  "ErpOps.renderTreasuries"
];
for (const tok of requiredAppTokens) {
  assert(adminAppSrc.includes(tok), `Missing token in js/admin-app.js: ${tok}`);
}
const adminHtmlSrc = fs.readFileSync('admin.html', 'utf8');
// v8.5.0-P3: treasuries is a sub-tab of Finance (reports) in accountant mode; old
// 'treasuries' links are redirected there. The drawer must still reach Finance.
assert(adminHtmlSrc.includes('data-drawer-nav="reports"'), 'admin.html missing finance (reports) drawer nav');
assert(adminAppSrc.includes("{ id: 'treasuries', label: 'الخزائن")
  && adminAppSrc.includes("financeSubTab = 'treasuries'")
  && adminAppSrc.includes('data-finance-mode="accountant"'),
  'admin-app.js lost the Finance > accountant > treasuries sub-tab or its redirect');
assert(!adminHtmlSrc.includes('مطعم'), 'admin.html must not contain restaurant terminology');
console.log('  [PASS] T8: admin-app.js & admin.html wiring (treasuries tab, RBAC, 3 delivery modes, shifts, split payments, wallets, damaged returns) verified');
NODE_EOF
if [ $? -eq 0 ]; then
  PASS=$((PASS + 4))
else
  FAIL=$((FAIL + 1))
fi

echo "================================================================"
echo " Summary: $PASS passed, $FAIL failed"
echo "================================================================"
[ "$FAIL" -eq 0 ]
