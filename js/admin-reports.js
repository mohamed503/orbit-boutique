/**
 * Orbit Suite — Stage S08: IFRS Financial Statements & Audit Reconciliation UI
 * CSP-compliant (zero inline handlers, zero external CDN).
 *
 * Sub-tabs:
 *  1. trial_balance    — ميزان المراجعة
 *  2. general_ledger   — دفتر الأستاذ العام
 *  3. income_statement — قائمة الدخل (P&L) والتفصيل الشهري
 *  4. balance_sheet    — الميزانية العمومية
 *  5. reconciliation   — مطابقة السيولة والمخزون (1200) وعهدة المناديب (1130) والموردين (2110)
 */
(function (global) {
  'use strict';

  const _guard = () => (typeof globalThis !== 'undefined' && globalThis.OrbitUiGuard) || {
    withButtonLock: async (_, fn) => fn(),
    getActionIdempotencyKey: (k, p) => `${p || 'act'}_${k}_${Date.now()}`,
    clearActionIdempotencyKey: () => {},
    sanitizeCsvCell: (v) => {
      let s = String(v == null ? '' : v);
      const trimmed = s.replace(/^[\s\u0000-\u001F]+/, '');
      if (/^[=+@]/.test(trimmed) || (/^-/.test(trimmed) && !/^-\d+(\.\d+)?$/.test(trimmed)) || /^[\t\r]/.test(s)) s = "'" + s;
      return /[",\r\n]/.test(s) ? '"' + s.replace(/"/g, '""') + '"' : s;
    }
  };

  const DEFAULT_COA = [
    { code: '1110', system_key: 'CASH', name_ar: 'الصندوق (النقدية)', account_type: 'asset', normal_balance: 'debit' },
    { code: '1120', system_key: 'BANK', name_ar: 'المصرف / التحويلات', account_type: 'asset', normal_balance: 'debit' },
    { code: '1130', system_key: 'COD_RECEIVABLE', name_ar: 'عهدة مناديب التوصيل (COD)', account_type: 'asset', normal_balance: 'debit' },
    { code: '1140', system_key: 'AR_CUSTOMERS', name_ar: 'ذمم الزبائن المدينة', account_type: 'asset', normal_balance: 'debit' },
    { code: '1200', system_key: 'INVENTORY', name_ar: 'المخزون (IAS 2)', account_type: 'asset', normal_balance: 'debit' },
    { code: '2110', system_key: 'AP_SUPPLIERS', name_ar: 'ذمم الموردين الدائنة', account_type: 'liability', normal_balance: 'credit' },
    { code: '2120', system_key: 'CUSTOMER_DEPOSITS', name_ar: 'عربون الزبائن المقدم', account_type: 'liability', normal_balance: 'credit' },
    { code: '3100', system_key: 'OWNER_CAPITAL', name_ar: 'رأس المال والأرصدة الافتتاحية', account_type: 'equity', normal_balance: 'credit' },
    { code: '4100', system_key: 'SALES_REVENUE', name_ar: 'إيرادات المبيعات', account_type: 'revenue', normal_balance: 'credit' },
    { code: '4110', system_key: 'SALES_RETURNS', name_ar: 'مردودات المبيعات', account_type: 'revenue', normal_balance: 'debit' },
    { code: '4120', system_key: 'SALES_DISCOUNTS', name_ar: 'خصومات المبيعات', account_type: 'revenue', normal_balance: 'debit' },
    { code: '4200', system_key: 'DELIVERY_REVENUE', name_ar: 'إيرادات التوصيل', account_type: 'revenue', normal_balance: 'credit' },
    { code: '5100', system_key: 'COGS', name_ar: 'تكلفة البضاعة المباعة (COGS)', account_type: 'expense', normal_balance: 'debit' },
    { code: '5110', system_key: 'INVENTORY_ADJUSTMENT', name_ar: 'فروقات الجرد والتسويات المخزنية', account_type: 'expense', normal_balance: 'debit' },
    { code: '5210', system_key: 'OPEX_PACKAGING', name_ar: 'مصاريف التغليف والأكياس', account_type: 'expense', normal_balance: 'debit' },
    { code: '5220', system_key: 'OPEX_MARKETING', name_ar: 'مصاريف التسويق والإعلانات', account_type: 'expense', normal_balance: 'debit' },
    { code: '5290', system_key: 'OPEX_GENERAL', name_ar: 'مصاريف تشغيلية عامة', account_type: 'expense', normal_balance: 'debit' }
  ];

  const TYPE_LABELS = {
    asset: 'أصول',
    liability: 'التزامات',
    equity: 'حقوق ملكية',
    revenue: 'إيرادات',
    expense: 'مصروفات'
  };

  function esc(s) {
    return String(s == null ? '' : s)
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;')
      .replace(/'/g, '&#39;');
  }

  function r2(n) {
    return Math.round((Number(n) || 0) * 1000) / 1000;
  }

  function fmtMoney(n) {
    return r2(n).toFixed(3) + ' د.ل';
  }

  function tripoliParts(dateObj) {
    const d = dateObj || new Date();
    try {
      const iso = new Intl.DateTimeFormat('en-CA', {
        timeZone: 'Africa/Tripoli',
        year: 'numeric',
        month: '2-digit',
        day: '2-digit'
      }).format(d);
      const [y, m, day] = iso.split('-').map(Number);
      return { y, m, day, iso };
    } catch (_) {
      const iso = d.toISOString().slice(0, 10);
      const [y, m, day] = iso.split('-').map(Number);
      return { y, m, day, iso };
    }
  }

  function pad2(n) {
    return String(n).padStart(2, '0');
  }

  function todayIso() {
    return tripoliParts().iso;
  }

  function monthStartIso() {
    const p = tripoliParts();
    return p.y + '-' + pad2(p.m) + '-01';
  }

  function getDatePresetRange(preset) {
    const p = tripoliParts();
    if (preset === 'this_month') {
      return { from: p.y + '-' + pad2(p.m) + '-01', to: p.iso };
    }
    if (preset === 'last_month') {
      const lmYear = p.m === 1 ? p.y - 1 : p.y;
      const lmMonth = p.m === 1 ? 12 : p.m - 1;
      const lastDay = new Date(Date.UTC(lmYear, lmMonth, 0)).getUTCDate();
      return {
        from: lmYear + '-' + pad2(lmMonth) + '-01',
        to: lmYear + '-' + pad2(lmMonth) + '-' + pad2(lastDay)
      };
    }
    if (preset === 'this_quarter') {
      const qStartMonth = Math.floor((p.m - 1) / 3) * 3 + 1;
      return { from: p.y + '-' + pad2(qStartMonth) + '-01', to: p.iso };
    }
    if (preset === 'this_year') {
      return { from: p.y + '-01-01', to: p.iso };
    }
    return { from: '', to: p.iso };
  }

  function csvCell(v) {
    return _guard().sanitizeCsvCell(v);
  }

  function num3(n) {
    return r2(n).toFixed(3);
  }

  function buildReportCsv(repState) {
    const rows = [];
    let filename = 'orbit_report_' + repState.sub + '_' + todayIso() + '.csv';
    if (repState.sub === 'trial_balance' && repState.trialBalance) {
      rows.push(['الرمز', 'الحساب', 'التصنيف', 'حركة مدين (د.ل)', 'حركة دائن (د.ل)', 'ختامي مدين (د.ل)', 'ختامي دائن (د.ل)']);
      (repState.trialBalance.rows || []).forEach((r) => {
        rows.push([r.code, r.name_ar, TYPE_LABELS[r.account_type] || r.account_type, num3(r.period_debit), num3(r.period_credit), num3(r.closing_debit), num3(r.closing_credit)]);
      });
      rows.push(['', 'الإجمالي', '', num3(repState.trialBalance.total_period_debit), num3(repState.trialBalance.total_period_credit), num3(repState.trialBalance.total_closing_debit), num3(repState.trialBalance.total_closing_credit)]);
    } else if (repState.sub === 'general_ledger' && repState.generalLedger) {
      const gl = repState.generalLedger;
      rows.push(['التاريخ', 'رقم القيد', 'البيان', 'مدين (د.ل)', 'دائن (د.ل)', 'الرصيد التراكمي (د.ل)']);
      (gl.entries || []).forEach((e) => {
        rows.push([e.posting_date, e.entry_number, e.description || e.memo || '', num3(e.debit), num3(e.credit), num3(e.running_balance)]);
      });
    } else if (repState.sub === 'income_statement' && repState.incomeStatement) {
      const pl = repState.incomeStatement;
      rows.push(['البند المحاسبي', 'المبلغ (د.ل)']);
      rows.push(['إجمالي المبيعات (4100)', num3(pl.gross_sales)]);
      rows.push(['إيرادات التوصيل (4200)', num3(pl.delivery_revenue)]);
      rows.push(['مردودات المبيعات (4110)', num3(-Math.abs(pl.sales_returns || 0))]);
      rows.push(['خصومات المبيعات (4120)', num3(-Math.abs(pl.sales_discounts || 0))]);
      rows.push(['صافي الإيرادات', num3(pl.net_revenue)]);
      rows.push(['خصم تعجيل المشتريات (4300)', num3(pl.purchase_cash_discount || 0)]);
      rows.push(['أرباح استبعاد الأصول (4310)', num3(pl.gain_on_disposal || 0)]);
      rows.push(['إيرادات أخرى', num3(pl.other_revenue || 0)]);
      rows.push(['تكلفة البضاعة المباعة COGS (5100)', num3(-Math.abs(pl.cogs || 0))]);
      rows.push(['مجمل الربح', num3(pl.gross_profit)]);
      rows.push(['فروقات الجرد والهبوط NRV (5110)', num3(-Math.abs(pl.inventory_adjustment || 0))]);
      rows.push(['فروقات الصندوق والورديات (5115)', num3(-Number(pl.cash_short_over || 0))]);
      rows.push(['مصاريف التغليف والتوصيل (5210)', num3(-Math.abs(pl.opex_packaging || 0))]);
      rows.push(['مصاريف التسويق (5220)', num3(-Math.abs(pl.opex_marketing || 0))]);
      rows.push(['عمولات بوابات الدفع (5250)', num3(-Math.abs(pl.gateway_fees || 0))]);
      rows.push(['مصروف الإهلاك (5280)', num3(-Math.abs(pl.depreciation_expense || 0))]);
      rows.push(['خسائر استبعاد الأصول (5295)', num3(-Math.abs(pl.loss_on_disposal || 0))]);
      rows.push(['مصاريف تشغيلية عامة (5290)', num3(-Math.abs(Number(pl.opex_general || 0) + Number(pl.other_expenses || 0)))]);
      rows.push(['صافي الربح / الخسارة', num3(pl.net_profit)]);
    } else if (repState.sub === 'cash_flow' && repState.cashFlow) {
      const cf = repState.cashFlow;
      rows.push(['البند', 'المبلغ (د.ل)']);
      rows.push(['الرصيد النقدي الافتتاحي', num3(cf.opening_cash_balance)]);
      (cf.operating_lines || []).forEach((l) => rows.push(['تشغيلي: ' + l.label_ar, num3(l.amount)]));
      rows.push(['صافي التدفقات التشغيلية', num3(cf.operating_cash_flow)]);
      (cf.investing_lines || []).forEach((l) => rows.push(['استثماري: ' + l.label_ar, num3(l.amount)]));
      rows.push(['صافي التدفقات الاستثمارية', num3(cf.investing_cash_flow)]);
      (cf.financing_lines || []).forEach((l) => rows.push(['تمويلي: ' + l.label_ar, num3(l.amount)]));
      rows.push(['صافي التدفقات التمويلية', num3(cf.financing_cash_flow)]);
      rows.push(['صافي التغير في النقد', num3(cf.net_change_in_cash)]);
      rows.push(['الرصيد النقدي الختامي', num3(cf.closing_cash_balance)]);
    } else if (repState.sub === 'balance_sheet' && repState.balanceSheet) {
      const bs = repState.balanceSheet;
      rows.push(['القسم', 'الرمز', 'الحساب', 'الرصيد (د.ل)']);
      (bs.assets || []).forEach((a) => rows.push(['الأصول', a.code, a.name_ar, num3(a.balance)]));
      (bs.liabilities || []).forEach((l) => rows.push(['الالتزامات', l.code, l.name_ar, num3(l.balance)]));
      (bs.equity || []).forEach((e) => rows.push(['حقوق الملكية', e.code, e.name_ar, num3(e.balance)]));
      rows.push(['حقوق الملكية', '', 'صافي ربح الفترة الحالي', num3(bs.current_net_income)]);
    } else if (repState.sub === 'reconciliation' && repState.reconciliation) {
      const rec = repState.reconciliation;
      rows.push(['محور المطابقة (12 محوراً)', 'رصيد الأستاذ العام (د.ل)', 'الدفتر الفرعي (د.ل)', 'الفرق (د.ل)']);
      const axes = [
        ['ميزان المراجعة (TB)', rec.trial_balance && rec.trial_balance.total_debit, rec.trial_balance && rec.trial_balance.total_credit, rec.trial_balance && rec.trial_balance.variance],
        ['الميزانية العمومية (BS)', rec.balance_sheet && rec.balance_sheet.total_assets, rec.balance_sheet && rec.balance_sheet.total_liabilities_and_equity, rec.balance_sheet && rec.balance_sheet.variance],
        ['المخزون (1200)', rec.inventory && rec.inventory.gl_balance, rec.inventory && rec.inventory.subledger_valuation, rec.inventory && rec.inventory.variance],
        ['عهدة المناديب (1130)', rec.cod && rec.cod.gl_balance, rec.cod && rec.cod.unsettled_orders_total, rec.cod && rec.cod.variance],
        ['ذمم العملاء (1140)', rec.customers_ar && rec.customers_ar.gl_balance, rec.customers_ar && rec.customers_ar.subledger_total, rec.customers_ar && rec.customers_ar.variance],
        ['ذمم الموردين (2110)', rec.suppliers_ap && rec.suppliers_ap.gl_balance, rec.suppliers_ap && rec.suppliers_ap.open_invoices_total, rec.suppliers_ap && rec.suppliers_ap.variance],
        ['سلف الموردين (1150)', rec.supplier_advances && rec.supplier_advances.gl_balance, rec.supplier_advances && rec.supplier_advances.subledger_total, rec.supplier_advances && rec.supplier_advances.variance],
        ['عربون العملاء (2120)', rec.customer_deposits && rec.customer_deposits.gl_balance, rec.customer_deposits && rec.customer_deposits.subledger_total, rec.customer_deposits && rec.customer_deposits.variance],
        ['محافظ العملاء (2125)', rec.customer_wallets && rec.customer_wallets.gl_balance, rec.customer_wallets && rec.customer_wallets.subledger_total, rec.customer_wallets && rec.customer_wallets.variance],
        ['مصاريف مستحقة (2130)', rec.accrued_expenses && rec.accrued_expenses.gl_balance, rec.accrued_expenses && rec.accrued_expenses.subledger_total, rec.accrued_expenses && rec.accrued_expenses.variance],
        ['مستحقات شركات التوصيل (2140)', rec.courier_payable && rec.courier_payable.gl_balance, rec.courier_payable && rec.courier_payable.subledger_total, rec.courier_payable && rec.courier_payable.variance],
        ['الأصول الثابتة صافي (1510-1590)', rec.fixed_assets_ppe && rec.fixed_assets_ppe.nbv_gl, rec.fixed_assets_ppe && rec.fixed_assets_ppe.nbv_subledger, rec.fixed_assets_ppe && rec.fixed_assets_ppe.nbv_variance]
      ];
      axes.forEach((ax) => rows.push([ax[0], num3(ax[1]), num3(ax[2]), num3(ax[3])]));
    } else if (repState.sub === 'ar_aging' && repState.arAging) {
      const ar = repState.arAging;
      rows.push(['رقم الطلب', 'العميل', 'الهاتف', 'تاريخ الاستحقاق', 'أيام التأخير', 'المتبقي (د.ل)', 'الفئة']);
      (ar.items || []).forEach((it) => {
        rows.push([it.order_code || '', it.customer_name || '', it.customer_phone || '', it.ar_due_date || '', String(it.days_past_due || 0), num3(it.ar_balance_due), it.bucket || '']);
      });
    } else {
      rows.push(['رقم القيد', 'التاريخ', 'النوع', 'البيان']);
      (repState.journalEntries || []).forEach((j) => rows.push([j.entry_number || '', String(j.posting_date || '').slice(0, 10), j.entry_type || '', j.description || '']));
    }
    const csvBody = '\uFEFF' + rows.map((r) => r.map(csvCell).join(',')).join('\r\n');
    return { filename, csvBody };
  }

  function ensureReportState(uiState) {
    if (!uiState.reports) {
      uiState.reports = {
        sub: 'trial_balance',
        fromDate: '',
        toDate: todayIso(),
        asOfDate: todayIso(),
        accountCode: '1110',
        loading: false,
        error: '',
        source: 'local',
        coa: DEFAULT_COA.slice(),
        trialBalance: null,
        generalLedger: null,
        incomeStatement: null,
        balanceSheet: null,
        cashFlow: null,
        reconciliation: null,
        journalEntries: [],
        journalOffset: 0,
        fiscalPeriods: []
      };
    }
    return uiState.reports;
  }

  // --------------------------------------------------------------------------
  // Local Preview Double-Entry Simulator (for offline/demo mode)
  // Builds balanced virtual journal entries from storeState so all 5 IFRS
  // reports work identically in Local Preview Mode before connecting Supabase.
  // --------------------------------------------------------------------------
  function buildLocalEntries(storeState) {
    const entries = [];
    let seq = 1;
    function pushEntry(date, entryType, description, lines) {
      const clean = lines
        .map((l) => ({
          code: l.code,
          debit: r2(l.debit || 0),
          credit: r2(l.credit || 0),
          memo: l.memo || description
        }))
        .filter((l) => l.debit > 0 || l.credit > 0);
      if (!clean.length) return;
      const totDr = r2(clean.reduce((s, l) => s + l.debit, 0));
      const totCr = r2(clean.reduce((s, l) => s + l.credit, 0));
      if (Math.abs(totDr - totCr) > 0.01) return;
      entries.push({
        entry_number: 'LOC-' + String(seq++).padStart(4, '0'),
        posting_date: (date || todayIso()).slice(0, 10),
        entry_type: entryType,
        status: 'posted',
        description,
        lines: clean
      });
    }

    // 1. Opening inventory & baseline capital from variants
    const variants = Array.isArray(storeState.variants) ? storeState.variants : ((storeState.catalog && storeState.catalog.variants) || []);
    const baseInvVal = r2(variants.reduce((s, v) => {
      const qty = Math.max(0, Number(v.stock_qty || 0));
      const cost = Number(v.moving_avg_cost != null ? v.moving_avg_cost : (v.cost_price || 0));
      return s + r2(qty * cost);
    }, 0));

    // Add sold quantities back to derive opening inventory so closing matches current sub-ledger!
    const orders = Array.isArray(storeState.orders) ? storeState.orders : [];
    const activeOrders = orders.filter((o) => o.status !== 'cancelled');

    const purchaseInvoices = Array.isArray(storeState.purchaseInvoices)
      ? storeState.purchaseInvoices
      : ((storeState.erp && Array.isArray(storeState.erp.purchaseInvoices)) ? storeState.erp.purchaseInvoices : []);
    const totalPurchasedInv = r2(purchaseInvoices.reduce((s, inv) => s + Number(inv.total_amount || 0), 0));

    let totalSalesCogs = 0;
    activeOrders.forEach((o) => {
      (o.items || []).forEach((it) => {
        const netQty = Math.max(0, Number(it.qty || 1) - Number(it.returned_qty || 0));
        const unitCost = Number(it.cost_price || 0);
        totalSalesCogs = r2(totalSalesCogs + r2(netQty * unitCost));
      });
    });

    const invAdjustments = Array.isArray(storeState.inventoryAdjustments)
      ? storeState.inventoryAdjustments
      : ((storeState.erp && Array.isArray(storeState.erp.inventoryAdjustments)) ? storeState.erp.inventoryAdjustments : []);
    const netInvAdjCost = r2(invAdjustments.reduce((s, a) => {
      const c = r2(a.total_cost || 0);
      return Number(a.qty_delta || 0) >= 0 ? s + c : s - c;
    }, 0));

    const openingCash = Number(storeState.openingCash ?? (storeState.erp && storeState.erp.openingCash) ?? 0);
    const openingBank = Number(storeState.openingBank ?? (storeState.erp && storeState.erp.openingBank) ?? 0);
    const derivedOpeningInv = Math.max(0, r2(baseInvVal + totalSalesCogs - totalPurchasedInv - netInvAdjCost));
    const totalOpeningCap = r2(openingCash + openingBank + derivedOpeningInv);

    if (totalOpeningCap > 0) {
      pushEntry(monthStartIso(), 'opening', 'قيد الأرصدة الافتتاحية وبضاعة أول المدة', [
        { code: '1110', debit: openingCash, memo: 'رصيد الصندوق الافتتاحي' },
        { code: '1120', debit: openingBank, memo: 'رصيد المصرف الافتتاحي' },
        { code: '1200', debit: derivedOpeningInv, memo: 'بضاعة أول المدة (IAS 2)' },
        { code: '3100', credit: totalOpeningCap, memo: 'رأس المال الافتتاحي' }
      ]);
    }

    // 2. Purchase invoices
    purchaseInvoices.forEach((inv) => {
      const total = r2(inv.total_amount || 0);
      const paid = r2(inv.paid_amount || 0);
      const due = Math.max(0, r2(total - paid));
      const payAcct = inv.payment_method === 'bank' ? '1120' : '1110';
      if (total > 0) {
        pushEntry(inv.invoice_date || todayIso(), 'purchase', 'فاتورة شراء ' + (inv.invoice_number || ''), [
          { code: '1200', debit: total, memo: 'توريد مخزون' },
          { code: payAcct, credit: paid, memo: 'سداد فوري للمورد' },
          { code: '2110', credit: due, memo: 'ذمم موردين دائنة' }
        ]);
      }
    });

    // 3. Sales orders, deposits (2120) & COD settlements
    activeOrders.forEach((o) => {
      const sub = r2(o.subtotal || 0);
      const deliv = r2(o.delivery_fee || 0);
      const disc = r2(o.discount || 0);
      const retAmt = r2(o.returned_amount || 0);
      const netCollect = Math.max(0, r2(sub + deliv - disc));
      const deposit = Math.min(netCollect, Math.max(0, r2(o.deposit_paid || 0)));
      const remainingDue = Math.max(0, r2(netCollect - deposit));
      const d = (o.created_at || todayIso()).slice(0, 10);
      const isCod = (o.payment_method || 'cod') === 'cod';
      const drAcct = isCod ? '1130' : (o.payment_method === 'bank' ? '1120' : '1110');

      if (deposit > 0) {
        pushEntry(d, 'deposit', 'استلام عربون طلب ' + (o.code || ''), [
          { code: '1110', debit: deposit, memo: 'تحصيل عربون نقدي' },
          { code: '2120', credit: deposit, memo: 'عربون زبائن مقدم (2120)' }
        ]);
      }

      const saleLines = [
        { code: '2120', debit: deposit, memo: 'تسوية عربون طلب ' + (o.code || '') },
        { code: drAcct, debit: remainingDue, memo: 'تحصيل / عهدة طلب ' + (o.code || '') },
        { code: '4120', debit: disc, memo: 'خصم مبيعات' },
        { code: '4100', credit: sub, memo: 'إيراد مبيعات' },
        { code: '4200', credit: deliv, memo: 'إيراد توصيل' }
      ];
      let cogsGross = 0;
      let cogsRet = 0;
      (o.items || []).forEach((it) => {
        const unitCost = Number(it.cost_price || 0);
        cogsGross = r2(cogsGross + r2(Number(it.qty || 1) * unitCost));
        cogsRet = r2(cogsRet + r2(Number(it.returned_qty || 0) * unitCost));
      });
      if (cogsGross > 0) {
        saleLines.push({ code: '5100', debit: cogsGross, memo: 'تكلفة البضاعة المباعة' });
        saleLines.push({ code: '1200', credit: cogsGross, memo: 'صرف مخزون' });
      }
      pushEntry(d, 'sale', 'قيد مبيعات طلب ' + (o.code || ''), saleLines);

      if (retAmt > 0) {
        const retLines = [
          { code: '4110', debit: retAmt, memo: 'مردودات مبيعات طلب ' + (o.code || '') },
          { code: isCod && !o.cod_settled ? '1130' : '1110', credit: retAmt, memo: 'تخفيض عهدة / رد نقدي' }
        ];
        if (cogsRet > 0) {
          retLines.push({ code: '1200', debit: cogsRet, memo: 'إعادة مرتجع للمخزون' });
          retLines.push({ code: '5100', credit: cogsRet, memo: 'عكس تكلفة المرتجع' });
        }
        pushEntry(d, 'return', 'إشعار دائن مرتجع طلب ' + (o.code || ''), retLines);
      }

      if (isCod && o.cod_settled) {
        const settledAmt = o.cod_receivable_adjustment != null
          ? Math.max(0, r2(remainingDue + Number(o.cod_receivable_adjustment || 0)))
          : Math.max(0, r2(remainingDue - retAmt));
        if (settledAmt > 0) {
          pushEntry(d, 'cod_settlement', 'تصفية عهدة مندوب طلب ' + (o.code || ''), [
            { code: '1110', debit: settledAmt, memo: 'استلام نقدية من المندوب' },
            { code: '1130', credit: settledAmt, memo: 'إقفال عهدة COD' }
          ]);
        }
      }
    });

    // 4. Operating expenses
    const expenses = Array.isArray(storeState.expenses) ? storeState.expenses : [];
    expenses.forEach((ex) => {
      const amt = r2(ex.amount || 0);
      if (amt <= 0) return;
      const cat = String(ex.category || '');
      const acct = cat.includes('تغليف') ? '5210' : (cat.includes('تسويق') || cat.includes('إعلان') ? '5220' : '5290');
      pushEntry(ex.date || todayIso(), 'expense', 'مصروف: ' + (ex.title || cat || 'عام'), [
        { code: acct, debit: amt, memo: ex.title || cat },
        { code: '1110', credit: amt, memo: 'دفع من الصندوق' }
      ]);
    });

    // 5. Inventory adjustments (5110 / 1200)
    invAdjustments.forEach((adj) => {
      const cost = r2(adj.total_cost || 0);
      const delta = Number(adj.qty_delta || 0);
      if (cost <= 0 || delta === 0) return;
      const d = (adj.adjustment_date || todayIso()).slice(0, 10);
      const label = adj.adjustment_number || adj.sku || '';
      if (delta < 0) {
        pushEntry(d, 'inventory_adjustment', 'عجز/تالف جرد فعلي ' + label, [
          { code: '5110', debit: cost, memo: adj.reason || 'عجز جرد فعلي' },
          { code: '1200', credit: cost, memo: 'تخفيض مخزون' }
        ]);
      } else {
        pushEntry(d, 'inventory_adjustment', 'فائض جرد فعلي ' + label, [
          { code: '1200', debit: cost, memo: 'إثبات فائض مخزون' },
          { code: '5110', credit: cost, memo: adj.reason || 'فائض جرد فعلي' }
        ]);
      }
    });

    return entries.sort((a, b) => a.posting_date.localeCompare(b.posting_date));
  }

  function computeLocalReports(storeState, repState) {
    const entries = buildLocalEntries(storeState);
    const fromDate = repState.fromDate || null;
    const toDate = repState.toDate || null;
    const asOfDate = repState.asOfDate || todayIso();

    const coaByCode = {};
    DEFAULT_COA.forEach((a) => { coaByCode[a.code] = a; });

    // 1. Trial Balance
    const tbMap = {};
    DEFAULT_COA.forEach((a) => {
      tbMap[a.code] = {
        code: a.code,
        name_ar: a.name_ar,
        account_type: a.account_type,
        normal_balance: a.normal_balance,
        system_key: a.system_key,
        opening_net: 0,
        period_debit: 0,
        period_credit: 0,
        closing_net: 0
      };
    });

    entries.forEach((je) => {
      je.lines.forEach((l) => {
        const row = tbMap[l.code];
        if (!row) return;
        if (fromDate && je.posting_date < fromDate) {
          row.opening_net = r2(row.opening_net + l.debit - l.credit);
        }
        if ((!fromDate || je.posting_date >= fromDate) && (!toDate || je.posting_date <= toDate)) {
          row.period_debit = r2(row.period_debit + l.debit);
          row.period_credit = r2(row.period_credit + l.credit);
        }
        if (!toDate || je.posting_date <= toDate) {
          row.closing_net = r2(row.closing_net + l.debit - l.credit);
        }
      });
    });

    const tbRows = Object.values(tbMap)
      .filter((r) => r.opening_net !== 0 || r.period_debit !== 0 || r.period_credit !== 0 || r.closing_net !== 0)
      .map((r) => ({
        ...r,
        closing_debit: r.closing_net > 0 ? r.closing_net : 0,
        closing_credit: r.closing_net < 0 ? r2(Math.abs(r.closing_net)) : 0
      }))
      .sort((a, b) => a.code.localeCompare(b.code));

    const totPDr = r2(tbRows.reduce((s, r) => s + r.period_debit, 0));
    const totPCr = r2(tbRows.reduce((s, r) => s + r.period_credit, 0));
    const totCDr = r2(tbRows.reduce((s, r) => s + r.closing_debit, 0));
    const totCCr = r2(tbRows.reduce((s, r) => s + r.closing_credit, 0));

    const trialBalance = {
      ok: true,
      from_date: fromDate,
      to_date: toDate,
      rows: tbRows,
      total_period_debit: totPDr,
      total_period_credit: totPCr,
      total_closing_debit: totCDr,
      total_closing_credit: totCCr,
      is_balanced: Math.abs(totCDr - totCCr) < 0.01
    };

    // 2. General Ledger
    const acc = coaByCode[repState.accountCode] || DEFAULT_COA[0];
    const sign = acc.normal_balance === 'credit' ? -1 : 1;
    let glOpen = 0;
    const glEntries = [];
    entries.forEach((je) => {
      je.lines.forEach((l) => {
        if (l.code !== acc.code) return;
        const delta = r2((l.debit - l.credit) * sign);
        if (fromDate && je.posting_date < fromDate) {
          glOpen = r2(glOpen + delta);
        } else if ((!fromDate || je.posting_date >= fromDate) && (!toDate || je.posting_date <= toDate)) {
          const prev = glEntries.length ? glEntries[glEntries.length - 1].running_balance : glOpen;
          glEntries.push({
            entry_number: je.entry_number,
            posting_date: je.posting_date,
            entry_type: je.entry_type,
            status: je.status,
            description: je.description,
            memo: l.memo,
            debit: l.debit,
            credit: l.credit,
            running_balance: r2(prev + delta)
          });
        }
      });
    });
    const generalLedger = {
      ok: true,
      account: acc,
      from_date: fromDate,
      to_date: toDate,
      opening_balance: glOpen,
      closing_balance: glEntries.length ? glEntries[glEntries.length - 1].running_balance : glOpen,
      entries: glEntries
    };

    // 3. Income Statement (P&L)
    let grossSales = 0, delivRev = 0, salesRet = 0, salesDisc = 0, cogs = 0, invAdj = 0, opPack = 0, opMkt = 0, opGen = 0;
    const monthMap = {};
    entries.forEach((je) => {
      if ((fromDate && je.posting_date < fromDate) || (toDate && je.posting_date > toDate)) return;
      const ym = je.posting_date.slice(0, 7);
      if (!monthMap[ym]) monthMap[ym] = { month: ym, net_revenue: 0, cogs: 0, opex_and_adj: 0 };
      je.lines.forEach((l) => {
        const meta = coaByCode[l.code];
        if (!meta) return;
        const crDr = r2(l.credit - l.debit);
        const drCr = r2(l.debit - l.credit);
        if (meta.system_key === 'SALES_REVENUE') grossSales = r2(grossSales + crDr);
        else if (meta.system_key === 'DELIVERY_REVENUE') delivRev = r2(delivRev + crDr);
        else if (meta.system_key === 'SALES_RETURNS') salesRet = r2(salesRet + drCr);
        else if (meta.system_key === 'SALES_DISCOUNTS') salesDisc = r2(salesDisc + drCr);
        else if (meta.system_key === 'COGS') cogs = r2(cogs + drCr);
        else if (meta.system_key === 'INVENTORY_ADJUSTMENT') invAdj = r2(invAdj + drCr);
        else if (meta.system_key === 'OPEX_PACKAGING') opPack = r2(opPack + drCr);
        else if (meta.system_key === 'OPEX_MARKETING') opMkt = r2(opMkt + drCr);
        else if (meta.system_key === 'OPEX_GENERAL') opGen = r2(opGen + drCr);

        if (meta.account_type === 'revenue') monthMap[ym].net_revenue = r2(monthMap[ym].net_revenue + crDr);
        else if (meta.system_key === 'COGS') monthMap[ym].cogs = r2(monthMap[ym].cogs + drCr);
        else if (meta.account_type === 'expense') monthMap[ym].opex_and_adj = r2(monthMap[ym].opex_and_adj + drCr);
      });
    });

    const netRev = r2(grossSales + delivRev - salesRet - salesDisc);
    const grossProfit = r2(netRev - cogs);
    const totalOpex = r2(opPack + opMkt + opGen);
    const netProfit = r2(grossProfit - invAdj - totalOpex);
    const monthlyBreakdown = Object.values(monthMap)
      .filter((m) => m.net_revenue !== 0 || m.cogs !== 0 || m.opex_and_adj !== 0)
      .sort((a, b) => b.month.localeCompare(a.month))
      .map((m) => ({
        ...m,
        gross_profit: r2(m.net_revenue - m.cogs),
        net_profit: r2(m.net_revenue - m.cogs - m.opex_and_adj)
      }));

    const incomeStatement = {
      ok: true,
      from_date: fromDate,
      to_date: toDate,
      gross_sales: grossSales,
      delivery_revenue: delivRev,
      sales_returns: salesRet,
      sales_discounts: salesDisc,
      net_revenue: netRev,
      cogs,
      gross_profit: grossProfit,
      gross_margin_pct: netRev > 0 ? r2((grossProfit / netRev) * 100) : 0,
      inventory_adjustment: invAdj,
      opex_packaging: opPack,
      opex_marketing: opMkt,
      opex_general: opGen,
      other_expenses: 0,
      total_operating_expenses: totalOpex,
      net_profit: netProfit,
      monthly_breakdown: monthlyBreakdown
    };

    // 4. Balance Sheet (up to asOfDate)
    const bsBal = {};
    let cumNetIncome = 0;
    entries.forEach((je) => {
      if (je.posting_date > asOfDate) return;
      je.lines.forEach((l) => {
        const meta = coaByCode[l.code];
        if (!meta) return;
        if (meta.account_type === 'revenue' || meta.account_type === 'expense') {
          cumNetIncome = r2(cumNetIncome + l.credit - l.debit);
        } else {
          const delta = meta.account_type === 'asset' ? r2(l.debit - l.credit) : r2(l.credit - l.debit);
          bsBal[l.code] = r2((bsBal[l.code] || 0) + delta);
        }
      });
    });

    const bsAssets = [], bsLiab = [], bsEq = [];
    DEFAULT_COA.forEach((a) => {
      const bal = r2(bsBal[a.code] || 0);
      if (bal === 0) return;
      const row = { code: a.code, name_ar: a.name_ar, system_key: a.system_key, balance: bal };
      if (a.account_type === 'asset') bsAssets.push(row);
      else if (a.account_type === 'liability') bsLiab.push(row);
      else if (a.account_type === 'equity') bsEq.push(row);
    });

    const totAssets = r2(bsAssets.reduce((s, r) => s + r.balance, 0));
    const totLiab = r2(bsLiab.reduce((s, r) => s + r.balance, 0));
    const totEqAcct = r2(bsEq.reduce((s, r) => s + r.balance, 0));
    const totEq = r2(totEqAcct + cumNetIncome);
    const totLE = r2(totLiab + totEq);

    const balanceSheet = {
      ok: true,
      as_of_date: asOfDate,
      assets: bsAssets,
      total_assets: totAssets,
      liabilities: bsLiab,
      total_liabilities: totLiab,
      equity: bsEq,
      current_net_income: cumNetIncome,
      total_equity: totEq,
      total_liabilities_and_equity: totLE,
      difference: r2(totAssets - totLE),
      is_balanced: Math.abs(totAssets - totLE) < 0.01
    };

    // 5. 3-Way Reconciliation
    const glCash = r2(bsBal['1110'] || 0);
    const glBank = r2(bsBal['1120'] || 0);
    const glInv = r2(bsBal['1200'] || 0);
    const glCod = r2(bsBal['1130'] || 0);
    const glAp = r2(bsBal['2110'] || 0);

    const variants = Array.isArray(storeState.variants) ? storeState.variants : ((storeState.catalog && storeState.catalog.variants) || []);
    const subInv = r2(variants.reduce((s, v) => {
      const q = Math.max(0, Number(v.stock_qty || 0));
      const c = Number(v.moving_avg_cost != null ? v.moving_avg_cost : (v.cost_price || 0));
      return s + r2(q * c);
    }, 0));

    const orders = (storeState.orders || []).filter((o) => !['cancelled', 'delivery_failed', 'failed_delivery'].includes(o.status));
    const unsettledCod = orders.filter((o) => (o.payment_method || 'cod') === 'cod' && !o.cod_settled);
    const calcOrderCodDue = (o) => {
      if (o.cod_due != null) return Math.max(0, r2(Number(o.cod_due)));
      const base = Number(o.subtotal || 0) + Number(o.delivery_fee || 0) - Number(o.discount || 0) - Number(o.deposit_paid || 0);
      if (o.cod_receivable_adjustment != null) return Math.max(0, r2(base + Number(o.cod_receivable_adjustment || 0)));
      return Math.max(0, r2(base - Number(o.returned_amount || 0)));
    };
    const subCod = r2(unsettledCod.reduce((s, o) => s + calcOrderCodDue(o), 0));

    const courierMap = {};
    (storeState.couriers || []).forEach((c) => {
      courierMap[c.id] = { courier_id: c.id, courier_name: c.name || c.full_name || 'مندوب', unsettled_orders: 0, cod_pending: 0 };
    });
    unsettledCod.forEach((o) => {
      const cid = o.courier_id || 'unassigned';
      if (!courierMap[cid]) courierMap[cid] = { courier_id: cid, courier_name: 'غير مسند لمندوب', unsettled_orders: 0, cod_pending: 0 };
      const amt = calcOrderCodDue(o);
      courierMap[cid].unsettled_orders += 1;
      courierMap[cid].cod_pending = r2(courierMap[cid].cod_pending + amt);
    });

    const purchaseInvoices = Array.isArray(storeState.purchaseInvoices)
      ? storeState.purchaseInvoices
      : ((storeState.erp && Array.isArray(storeState.erp.purchaseInvoices)) ? storeState.erp.purchaseInvoices : []);
    const subAp = r2(purchaseInvoices.reduce((s, inv) => s + Math.max(0, r2(Number(inv.total_amount || 0) - Number(inv.paid_amount || 0))), 0));

    const reconciliation = {
      ok: true,
      as_of_date: asOfDate,
      liquidity: {
        cash_gl: glCash,
        bank_gl: glBank,
        total_liquidity: r2(glCash + glBank)
      },
      inventory: {
        gl_balance: glInv,
        subledger_valuation: subInv,
        variance: r2(glInv - subInv),
        is_reconciled: Math.abs(glInv - subInv) < 0.01
      },
      cod: {
        gl_balance: glCod,
        unsettled_orders_total: subCod,
        variance: r2(glCod - subCod),
        is_reconciled: Math.abs(glCod - subCod) < 0.01,
        couriers: Object.values(courierMap).sort((a, b) => b.cod_pending - a.cod_pending)
      },
      suppliers_ap: {
        gl_balance: glAp,
        open_invoices_total: subAp,
        variance: r2(glAp - subAp),
        is_reconciled: Math.abs(glAp - subAp) < 0.01
      }
    };

    repState.source = 'local';
    repState.coa = DEFAULT_COA.slice();
    repState.trialBalance = trialBalance;
    repState.generalLedger = generalLedger;
    repState.incomeStatement = incomeStatement;
    repState.balanceSheet = balanceSheet;
    repState.reconciliation = reconciliation;
  }

  // --------------------------------------------------------------------------
  // Render Helpers
  // --------------------------------------------------------------------------
  function renderToolbar(repState, isCloud) {
    const subTabs = [
      { id: 'trial_balance', label: 'ميزان المراجعة' },
      { id: 'general_ledger', label: 'الأستاذ العام' },
      { id: 'income_statement', label: 'قائمة الدخل (P&L)' },
      { id: 'balance_sheet', label: 'الميزانية العمومية' },
      { id: 'cash_flow', label: 'التدفقات النقدية (IAS 7)' },
      { id: 'reconciliation', label: 'المطابقة الصفرية (12 محوراً)' },
      { id: 'ar_aging', label: 'أعمار ذمم العملاء (AR)' },
      { id: 'journal_register', label: 'دفتر اليومية والعكس' },
      { id: 'fiscal_closing', label: 'إقفال الفترات والسنة' },
      { id: 'owner_equity', label: 'مسحوبات ورأس المال' }
    ];

    const needsRange = repState.sub === 'trial_balance' || repState.sub === 'general_ledger' || repState.sub === 'income_statement' || repState.sub === 'cash_flow';
    const needsAccount = repState.sub === 'general_ledger';

    return `
      <div class="card stack">
        <div class="row-between" style="flex-wrap:wrap; gap:8px;">
          <div style="display:flex; gap:6px; flex-wrap:wrap;">
            ${subTabs.map((t) => `
              <button type="button" data-rep-sub="${t.id}" class="${repState.sub === t.id ? 'btn-accent' : 'btn-ghost'} btn-sm">${t.label}</button>
            `).join('')}
          </div>
          <div style="display:flex; gap:8px; align-items:center;">
            <span class="pill ${isCloud ? 'pill-ok' : 'pill-warn'}">${isCloud ? 'بيانات سحابية حيّة (IFRS)' : 'محاكاة محلية (معاينة)'}</span>
            <button type="button" id="repRefreshBtn" class="btn-ghost btn-sm">${repState.loading ? 'جاري التحديث...' : 'تحديث التقرير'}</button>
            <button type="button" id="exportRepXlsxBtn" class="btn-accent btn-sm">تصدير Excel (.xlsx)</button>
            <button type="button" id="exportRepCsvBtn" class="btn-ghost btn-sm">تصدير CSV</button>
            <button type="button" id="repPrintBtn" class="btn-ghost btn-sm">طباعة / PDF</button>
            <button type="button" id="repShareWaBtn" class="btn-ghost btn-sm">مشاركة واتساب</button>
          </div>
        </div>

        ${needsRange ? `
          <div style="display:flex; gap:6px; flex-wrap:wrap; align-items:center;">
            <span style="font-size:11.5px; color:var(--muted);">فترة سريعة (طرابلس):</span>
            <button type="button" data-date-preset="this_month" class="btn-ghost btn-sm" style="min-height:36px;">هذا الشهر</button>
            <button type="button" data-date-preset="last_month" class="btn-ghost btn-sm" style="min-height:36px;">الشهر الماضي</button>
            <button type="button" data-date-preset="this_quarter" class="btn-ghost btn-sm" style="min-height:36px;">هذا الربع</button>
            <button type="button" data-date-preset="this_year" class="btn-ghost btn-sm" style="min-height:36px;">السنة الحالية</button>
          </div>
        ` : ''}
        <div class="grid-3" style="align-items:end; gap:10px;">
          ${needsRange ? `
            <div>
              <label class="field-label" for="repFromDate">من تاريخ (اختياري)</label>
              <input id="repFromDate" type="date" class="inp mono" value="${esc(repState.fromDate || '')}" />
            </div>
            <div>
              <label class="field-label" for="repToDate">إلى تاريخ</label>
              <input id="repToDate" type="date" class="inp mono" value="${esc(repState.toDate || todayIso())}" />
            </div>
          ` : `
            <div>
              <label class="field-label" for="repAsOfDate">الرصيد كما في تاريخ</label>
              <input id="repAsOfDate" type="date" class="inp mono" value="${esc(repState.asOfDate || todayIso())}" />
            </div>
            <div></div>
          `}
          ${needsAccount ? `
            <div>
              <label class="field-label" for="repAccountSelect">الحساب المحاسبي</label>
              <select id="repAccountSelect" class="inp">
                ${(repState.coa || DEFAULT_COA).map((a) => `
                  <option value="${esc(a.code)}" ${repState.accountCode === a.code ? 'selected' : ''}>${esc(a.code)} — ${esc(a.name_ar)}</option>
                `).join('')}
              </select>
            </div>
          ` : `
            <div>
              <button type="button" id="repApplyFilterBtn" class="btn-accent btn-sm" style="width:100%;">تطبيق الفلتر</button>
            </div>
          `}
        </div>
        ${needsAccount ? `
          <div style="display:flex; justify-content:flex-end;">
            <button type="button" id="repApplyFilterBtn" class="btn-accent btn-sm">عرض حركة الحساب</button>
          </div>
        ` : ''}
        ${repState.error ? `
          <div class="erp-error-state" role="alert">
            <span>⚠ ${esc(repState.error)}</span>
            <button type="button" id="repRetryBtn" class="btn-accent btn-sm">إعادة المحاولة</button>
          </div>
        ` : ''}
      </div>
    `;
  }

  function renderTrialBalance(tb) {
    if (!tb) return `<div class="card"><p style="margin:0;color:var(--muted);">لا توجد بيانات لميزان المراجعة بعد.</p></div>`;
    const rows = Array.isArray(tb.rows) ? tb.rows : [];
    return `
      <div class="card stack">
        <div class="row-between">
          <div>
            <h3 style="margin:0; font-size:15px;">ميزان المراجعة (Trial Balance)</h3>
            <p style="margin:4px 0 0; font-size:12px; color:var(--muted);">مجموع الأرصدة المدينة والدائنة للحسابات النشطة وفق القيد المزدوج</p>
          </div>
          <span class="pill ${tb.is_balanced ? 'pill-ok' : 'pill-danger'}">${tb.is_balanced ? 'متوازن ✓' : 'غير متوازن !'}</span>
        </div>
        <div class="grid-3">
          <div class="kpi"><div class="kpi-label">إجمالي الختامي مدين</div><div class="kpi-val mono">${fmtMoney(tb.total_closing_debit)}</div></div>
          <div class="kpi"><div class="kpi-label">إجمالي الختامي دائن</div><div class="kpi-val mono">${fmtMoney(tb.total_closing_credit)}</div></div>
          <div class="kpi"><div class="kpi-label">عدد الحسابات النشطة</div><div class="kpi-val mono">${rows.length}</div></div>
        </div>
        <div class="table-wrap">
          <table class="tbl">
            <thead>
              <tr>
                <th>الرمز</th>
                <th>الحساب</th>
                <th>التصنيف</th>
                <th>حركة مدين</th>
                <th>حركة دائن</th>
                <th>ختامي مدين</th>
                <th>ختامي دائن</th>
              </tr>
            </thead>
            <tbody>
              ${rows.length ? rows.map((r) => `
                <tr>
                  <td class="mono">
                    <button type="button" data-drill-acc="${esc(r.code)}" class="btn-ghost btn-sm mono" style="min-height:36px; padding:4px 8px;" title="عرض حركة الحساب في الأستاذ العام">${esc(r.code)}</button>
                  </td>
                  <td>
                    <button type="button" data-drill-acc="${esc(r.code)}" class="btn-ghost btn-sm" style="min-height:36px; padding:4px 8px; text-align:right; border:none; background:transparent;"><strong>${esc(r.name_ar)}</strong></button>
                  </td>
                  <td><span class="pill pill-accent">${esc(TYPE_LABELS[r.account_type] || r.account_type)}</span></td>
                  <td class="mono">${fmtMoney(r.period_debit)}</td>
                  <td class="mono">${fmtMoney(r.period_credit)}</td>
                  <td class="mono">${Number(r.closing_debit) > 0 ? fmtMoney(r.closing_debit) : '—'}</td>
                  <td class="mono">${Number(r.closing_credit) > 0 ? fmtMoney(r.closing_credit) : '—'}</td>
                </tr>
              `).join('') : '<tr><td colspan="7" style="text-align:center;color:var(--muted);">لا توجد قيود مرحّلة في الفترة المحددة</td></tr>'}
            </tbody>
            <tfoot>
              <tr>
                <td colspan="3"><strong>الإجمالي</strong></td>
                <td class="mono"><strong>${fmtMoney(tb.total_period_debit)}</strong></td>
                <td class="mono"><strong>${fmtMoney(tb.total_period_credit)}</strong></td>
                <td class="mono"><strong>${fmtMoney(tb.total_closing_debit)}</strong></td>
                <td class="mono"><strong>${fmtMoney(tb.total_closing_credit)}</strong></td>
              </tr>
            </tfoot>
          </table>
        </div>
      </div>
    `;
  }

  function renderGeneralLedger(gl) {
    if (!gl || !gl.account) return `<div class="card"><p style="margin:0;color:var(--muted);">اختر حساباً واضغط "عرض حركة الحساب".</p></div>`;
    const entries = Array.isArray(gl.entries) ? gl.entries : [];
    return `
      <div class="card stack">
        <div class="row-between">
          <div>
            <h3 style="margin:0; font-size:15px;">الأستاذ العام — ${esc(gl.account.code)} ${esc(gl.account.name_ar)}</h3>
            <p style="margin:4px 0 0; font-size:12px; color:var(--muted);">الطبيعة المحاسبية: ${gl.account.normal_balance === 'credit' ? 'دائن' : 'مدين'} | عدد الحركات: ${entries.length}</p>
          </div>
          <span class="pill pill-accent">${esc(TYPE_LABELS[gl.account.account_type] || gl.account.account_type)}</span>
        </div>
        <div class="grid-2">
          <div class="kpi"><div class="kpi-label">الرصيد الافتتاحي للفترة</div><div class="kpi-val mono">${fmtMoney(gl.opening_balance)}</div></div>
          <div class="kpi"><div class="kpi-label">الرصيد الختامي التراكمي</div><div class="kpi-val mono">${fmtMoney(gl.closing_balance)}</div></div>
        </div>
        <div class="table-wrap">
          <table class="tbl">
            <thead>
              <tr>
                <th>التاريخ</th>
                <th>رقم القيد</th>
                <th>البيان</th>
                <th>مدين</th>
                <th>دائن</th>
                <th>الرصيد التراكمي</th>
              </tr>
            </thead>
            <tbody>
              ${entries.length ? entries.map((e) => `
                <tr>
                  <td class="mono">${esc(e.posting_date)}</td>
                  <td class="mono">${esc(e.entry_number)}</td>
                  <td>
                    <div><strong>${esc(e.description || '')}</strong></div>
                    ${e.memo && e.memo !== e.description ? `<div style="font-size:11.5px;color:var(--muted);">${esc(e.memo)}</div>` : ''}
                  </td>
                  <td class="mono">${Number(e.debit) > 0 ? fmtMoney(e.debit) : '—'}</td>
                  <td class="mono">${Number(e.credit) > 0 ? fmtMoney(e.credit) : '—'}</td>
                  <td class="mono"><strong>${fmtMoney(e.running_balance)}</strong></td>
                </tr>
              `).join('') : '<tr><td colspan="6" style="text-align:center;color:var(--muted);">لا توجد حركات على هذا الحساب في الفترة المحددة</td></tr>'}
            </tbody>
          </table>
        </div>
      </div>
    `;
  }

  function renderIncomeStatement(pl) {
    if (!pl) return `<div class="card"><p style="margin:0;color:var(--muted);">لا توجد بيانات لقائمة الدخل.</p></div>`;
    const months = Array.isArray(pl.monthly) ? pl.monthly : (Array.isArray(pl.monthly_breakdown) ? pl.monthly_breakdown : []);
    const profitCls = Number(pl.net_profit) >= 0 ? 'pill-ok' : 'pill-danger';
    const totalOpex = pl.total_opex != null ? r2(pl.total_opex) : r2(
      Number(pl.inventory_adjustment || 0) +
      Number(pl.cash_short_over || 0) +
      Number(pl.opex_packaging || 0) +
      Number(pl.opex_marketing || 0) +
      Number(pl.gateway_fees || 0) +
      Number(pl.depreciation_expense || 0) +
      Number(pl.loss_on_disposal || 0) +
      Number(pl.opex_general || 0) +
      Number(pl.other_expenses || 0)
    );
    const isProfit = Number(pl.net_profit || 0) >= 0;
    const ownerHeadline = isProfit
      ? 'النتيجة الصافية ربح قدره ' + fmtMoney(pl.net_profit)
      : 'النتيجة الصافية خسارة قدرها ' + fmtMoney(Math.abs(pl.net_profit || 0));

    return `
      <div class="stack">
        <div id="plOwnerSummaryCard" class="card stack" style="border-color: var(--accent);">
          <div class="row-between" style="flex-wrap:wrap; gap:8px;">
            <strong>ملخص المالك بلغة مبسّطة</strong>
            <span class="pill ${profitCls}">${ownerHeadline}</span>
          </div>
          <p style="margin:0; font-size:13px; line-height:1.8; color:var(--text);">
            خلال الفترة المحددة، حقّق البوتيك صافي مبيعات وإيرادات بقيمة <strong class="mono">${fmtMoney(pl.net_revenue)}</strong>،
            وبلغت تكلفة البضاعة المباعة <strong class="mono">${fmtMoney(pl.cogs)}</strong>
            ليبقى مجمل ربح <strong class="mono">${fmtMoney(pl.gross_profit)}</strong> (بهامش <strong class="mono">${r2(pl.gross_margin_pct).toFixed(1)}%</strong>).
            بعد خصم مصاريف التشغيل والتغليف والتسويق والتسويات بقيمة <strong class="mono">${fmtMoney(totalOpex)}</strong>،
            يكون صافي النتيجة النهائية <strong class="mono">${fmtMoney(pl.net_profit)}</strong>.
          </p>
        </div>

        <div class="card stack">
          <div class="row-between">
            <div>
              <h3 style="margin:0; font-size:15px;">قائمة الدخل والأرباح والخسائر (IFRS P&amp;L)</h3>
              <p style="margin:4px 0 0; font-size:12px; color:var(--muted);">صافي الإيرادات، تكلفة البضاعة المباعة (IAS 2)، المصاريف التشغيلية، وصافي الربح</p>
            </div>
            <span class="pill ${profitCls}">صافي الربح: ${fmtMoney(pl.net_profit)}</span>
          </div>
          <div class="grid-4">
            <div class="kpi"><div class="kpi-label">صافي الإيرادات</div><div class="kpi-val mono">${fmtMoney(pl.net_revenue)}</div></div>
            <div class="kpi"><div class="kpi-label">تكلفة البضاعة (COGS)</div><div class="kpi-val mono">${fmtMoney(pl.cogs)}</div></div>
            <div class="kpi"><div class="kpi-label">مجمل الربح (${r2(pl.gross_margin_pct)}%)</div><div class="kpi-val mono">${fmtMoney(pl.gross_profit)}</div></div>
            <div class="kpi"><div class="kpi-label">صافي الربح التشغيلي</div><div class="kpi-val mono">${fmtMoney(pl.net_profit)}</div></div>
          </div>
          <div class="table-wrap">
            <table class="tbl">
              <thead><tr><th>البند المحاسبي</th><th>المبلغ (د.ل)</th></tr></thead>
              <tbody>
                <tr><td>إجمالي المبيعات (4100)</td><td class="mono">${fmtMoney(pl.gross_sales)}</td></tr>
                <tr><td>إيرادات التوصيل (4200)</td><td class="mono">${fmtMoney(pl.delivery_revenue)}</td></tr>
                <tr><td>(-) مردودات المبيعات (4110)</td><td class="mono">-${fmtMoney(pl.sales_returns)}</td></tr>
                <tr><td>(-) خصومات المبيعات (4120)</td><td class="mono">-${fmtMoney(pl.sales_discounts)}</td></tr>
                <tr><td><strong>= صافي الإيرادات</strong></td><td class="mono"><strong>${fmtMoney(pl.net_revenue)}</strong></td></tr>
                <tr><td>(-) تكلفة البضاعة المباعة COGS (5100)</td><td class="mono">-${fmtMoney(pl.cogs)}</td></tr>
                <tr><td><strong>= مجمل الربح (Gross Profit)</strong></td><td class="mono"><strong>${fmtMoney(pl.gross_profit)}</strong></td></tr>
                <tr><td>(+) خصم تعجيل المشتريات (4300)</td><td class="mono">${fmtMoney(pl.purchase_cash_discount || 0)}</td></tr>
                <tr><td>(+) أرباح استبعاد الأصول الثابتة (4310)</td><td class="mono">${fmtMoney(pl.gain_on_disposal || 0)}</td></tr>
                <tr><td>(+) إيرادات أخرى غير تشغيلية</td><td class="mono">${fmtMoney(pl.other_revenue || 0)}</td></tr>
                <tr><td>(-) فروقات الجرد وهبوط المخزون NRV (5110)</td><td class="mono">-${fmtMoney(pl.inventory_adjustment)}</td></tr>
                <tr><td>(-) فروقات الصندوق وورديات الكاشير (5115)</td><td class="mono">-${fmtMoney(pl.cash_short_over || 0)}</td></tr>
                <tr><td>(-) مصاريف التغليف والتوصيل المتحمل (5210)</td><td class="mono">-${fmtMoney(pl.opex_packaging)}</td></tr>
                <tr><td>(-) مصاريف التسويق والإعلانات (5220)</td><td class="mono">-${fmtMoney(pl.opex_marketing)}</td></tr>
                <tr><td>(-) عمولات بوابات الدفع والمصارف (5250)</td><td class="mono">-${fmtMoney(pl.gateway_fees || 0)}</td></tr>
                <tr><td>(-) مصروف الإهلاك الشهري IAS 16 (5280)</td><td class="mono">-${fmtMoney(pl.depreciation_expense || 0)}</td></tr>
                <tr><td>(-) خسائر استبعاد الأصول الثابتة (5295)</td><td class="mono">-${fmtMoney(pl.loss_on_disposal || 0)}</td></tr>
                <tr><td>(-) مصاريف تشغيلية عامة وأخرى (5290)</td><td class="mono">-${fmtMoney(r2(Number(pl.opex_general || 0) + Number(pl.other_expenses || 0)))}</td></tr>
                <tr><td><strong>= صافي الربح / الخسارة (Net Profit)</strong></td><td class="mono"><strong>${fmtMoney(pl.net_profit)}</strong></td></tr>
              </tbody>
            </table>
          </div>
        </div>

        <div class="card stack">
          <h3 style="margin:0; font-size:14.5px;">التفصيل الشهري للأرباح (Monthly P&amp;L)</h3>
          <div class="table-wrap">
            <table class="tbl">
              <thead>
                <tr>
                  <th>الشهر</th>
                  <th>صافي الإيرادات</th>
                  <th>COGS</th>
                  <th>مجمل الربح</th>
                  <th>المصاريف والتسويات</th>
                  <th>صافي الربح</th>
                </tr>
              </thead>
              <tbody>
                ${months.length ? months.map((m) => `
                  <tr>
                    <td class="mono"><strong>${esc(m.month)}</strong></td>
                    <td class="mono">${fmtMoney(m.net_revenue)}</td>
                    <td class="mono">${fmtMoney(m.cogs)}</td>
                    <td class="mono">${fmtMoney(m.gross_profit)}</td>
                    <td class="mono">${fmtMoney(m.opex_and_adj)}</td>
                    <td class="mono"><strong>${fmtMoney(m.net_profit)}</strong></td>
                  </tr>
                `).join('') : '<tr><td colspan="6" style="text-align:center;color:var(--muted);">لا توجد حركة شهرية في الفترة المحددة</td></tr>'}
              </tbody>
            </table>
          </div>
        </div>
      </div>
    `;
  }

  function renderCashFlowStatement(cf) {
    if (!cf || cf.ok === false) {
      return '<div class="card"><div class="empty-msg">اضغط «تحديث التقرير» لتحميل قائمة التدفقات النقدية (IAS 7) من الأستاذ العام.</div></div>';
    }
    const sectionRows = (title, lines, total) => {
      const items = Array.isArray(lines) && lines.length
        ? lines.map((l) => `<tr><td>${esc(l.label_ar || l.entry_type)}</td><td class="mono">${num3(l.amount)}</td></tr>`).join('')
        : '<tr><td colspan="2" style="color:var(--muted);">لا توجد حركات نقدية في هذا القسم خلال الفترة</td></tr>';
      return `
        <tr><td colspan="2" style="background:var(--surface-2); font-weight:700;">${esc(title)}</td></tr>
        ${items}
        <tr style="font-weight:700; border-top:1px solid var(--border);"><td>صافي ${esc(title)}</td><td class="mono">${num3(total)}</td></tr>
      `;
    };
    const isOk = cf.is_reconciled !== false && Number(cf.reconciliation_variance || 0) === 0;
    return `
      <div class="card stack">
        <div class="row-between" style="flex-wrap:wrap; gap:8px;">
          <div>
            <strong>قائمة التدفقات النقدية (IAS 7 — الطريقة المباشرة)</strong>
            <div style="font-size:12px; color:var(--muted);">الفترة: ${esc(cf.from_date || '')} إلى ${esc(cf.to_date || '')}</div>
          </div>
          <span class="pill ${isOk ? 'pill-ok' : 'pill-danger'}">${isOk ? 'مطابق صفرياً 0.000 د.ل' : 'فارق: ' + num3(cf.reconciliation_variance)}</span>
        </div>
        <div class="grid-4" style="gap:10px;">
          <div class="kpi"><span class="kpi-label">رصيد النقد الافتتاحي</span><strong class="mono">${num3(cf.opening_cash_balance)} د.ل</strong></div>
          <div class="kpi"><span class="kpi-label">التدفق التشغيلي</span><strong class="mono">${num3(cf.operating_cash_flow)} د.ل</strong></div>
          <div class="kpi"><span class="kpi-label">صافي التغير النقدي</span><strong class="mono">${num3(cf.net_change_in_cash)} د.ل</strong></div>
          <div class="kpi"><span class="kpi-label">رصيد النقد الختامي</span><strong class="mono">${num3(cf.closing_cash_balance)} د.ل</strong></div>
        </div>
        <div class="table-wrap">
          <table>
            <thead><tr><th>البند النقدي</th><th>المبلغ (د.ل)</th></tr></thead>
            <tbody>
              <tr style="font-weight:700;"><td>الرصيد النقدي والبنكي في بداية الفترة</td><td class="mono">${num3(cf.opening_cash_balance)}</td></tr>
              ${sectionRows('التدفقات النقدية من الأنشطة التشغيلية', cf.operating_lines, cf.operating_cash_flow)}
              ${sectionRows('التدفقات النقدية من الأنشطة الاستثمارية', cf.investing_lines, cf.investing_cash_flow)}
              ${sectionRows('التدفقات النقدية من الأنشطة التمويلية', cf.financing_lines, cf.financing_cash_flow)}
              <tr style="font-weight:800; background:var(--surface-2);"><td>صافي التغير في النقد وما يعادله</td><td class="mono">${num3(cf.net_change_in_cash)}</td></tr>
              <tr style="font-weight:800; border-top:2px solid var(--border);"><td>الرصيد النقدي والبنكي في نهاية الفترة</td><td class="mono">${num3(cf.closing_cash_balance)}</td></tr>
            </tbody>
          </table>
        </div>
      </div>
    `;
  }

  function renderBalanceSheet(bs) {
    if (!bs) return `<div class="card"><p style="margin:0;color:var(--muted);">لا توجد بيانات للميزانية العمومية.</p></div>`;
    const assets = Array.isArray(bs.assets) ? bs.assets : [];
    const liabs = Array.isArray(bs.liabilities) ? bs.liabilities : [];
    const eqs = Array.isArray(bs.equity) ? bs.equity : [];

    return `
      <div class="card stack">
        <div class="row-between">
          <div>
            <h3 style="margin:0; font-size:15px;">الميزانية العمومية (Balance Sheet) كما في ${esc(bs.as_of_date)}</h3>
            <p style="margin:4px 0 0; font-size:12px; color:var(--muted);">المعادلة المحاسبية: الأصول = الالتزامات + حقوق الملكية (شاملة صافي ربح الفترة)</p>
          </div>
          <span class="pill ${bs.is_balanced ? 'pill-ok' : 'pill-danger'}">${bs.is_balanced ? 'متوازنة ✓ (الفرق 0.00)' : 'غير متوازنة — فرق ' + fmtMoney(bs.difference)}</span>
        </div>

        <div class="grid-3">
          <div class="kpi"><div class="kpi-label">إجمالي الأصول</div><div class="kpi-val mono">${fmtMoney(bs.total_assets)}</div></div>
          <div class="kpi"><div class="kpi-label">إجمالي الالتزامات</div><div class="kpi-val mono">${fmtMoney(bs.total_liabilities)}</div></div>
          <div class="kpi"><div class="kpi-label">إجمالي حقوق الملكية</div><div class="kpi-val mono">${fmtMoney(bs.total_equity)}</div></div>
        </div>

        <div class="grid-2" style="align-items:start;">
          <div class="table-wrap">
            <table class="tbl">
              <thead><tr><th colspan="2">الأصول (Assets)</th></tr></thead>
              <tbody>
                ${assets.length ? assets.map((a) => `
                  <tr><td><span class="mono">${esc(a.code)}</span> ${esc(a.name_ar)}</td><td class="mono">${fmtMoney(a.balance)}</td></tr>
                `).join('') : '<tr><td colspan="2" style="color:var(--muted);">لا توجد أرصدة أصول</td></tr>'}
              </tbody>
              <tfoot>
                <tr><td><strong>إجمالي الأصول</strong></td><td class="mono"><strong>${fmtMoney(bs.total_assets)}</strong></td></tr>
              </tfoot>
            </table>
          </div>

          <div class="table-wrap">
            <table class="tbl">
              <thead><tr><th colspan="2">الالتزامات وحقوق الملكية</th></tr></thead>
              <tbody>
                ${liabs.map((l) => `
                  <tr><td><span class="mono">${esc(l.code)}</span> ${esc(l.name_ar)}</td><td class="mono">${fmtMoney(l.balance)}</td></tr>
                `).join('')}
                <tr><td><strong>إجمالي الالتزامات</strong></td><td class="mono"><strong>${fmtMoney(bs.total_liabilities)}</strong></td></tr>
                ${eqs.map((e) => `
                  <tr><td><span class="mono">${esc(e.code)}</span> ${esc(e.name_ar)}</td><td class="mono">${fmtMoney(e.balance)}</td></tr>
                `).join('')}
                <tr><td>صافي ربح الفترة الحالي (غير مقفل)</td><td class="mono">${fmtMoney(bs.current_net_income)}</td></tr>
                <tr><td><strong>إجمالي حقوق الملكية</strong></td><td class="mono"><strong>${fmtMoney(bs.total_equity)}</strong></td></tr>
              </tbody>
              <tfoot>
                <tr><td><strong>إجمالي الالتزامات + حقوق الملكية</strong></td><td class="mono"><strong>${fmtMoney(bs.total_liabilities_and_equity)}</strong></td></tr>
              </tfoot>
            </table>
          </div>
        </div>
      </div>
    `;
  }

  function renderReconciliation(rec, repState) {
    if (!rec) return `<div class="card"><p style="margin:0;color:var(--muted);">لا توجد بيانات لتقرير المطابقة.</p></div>`;
    const liq = rec.liquidity || {};
    const inv = rec.inventory || {};
    const cod = rec.cod || {};
    const ap = rec.suppliers_ap || {};
    const tb = rec.trial_balance || {};
    const bs = rec.balance_sheet || {};
    const ar = rec.customers_ar || {};
    const sadv = rec.supplier_advances || {};
    const dep = rec.customer_deposits || {};
    const wlt = rec.customer_wallets || {};
    const accr = rec.accrued_expenses || {};
    const cpay = rec.courier_payable || {};
    const ppe = rec.fixed_assets_ppe || {};
    const summary = rec.summary || {};
    const treasuries = Array.isArray(rec.treasuries) ? rec.treasuries : [];
    const couriers = Array.isArray(cod.couriers) ? cod.couriers : [];
    const audit = repState && repState.exactAudit ? repState.exactAudit : null;

    const axes = [
      { key: 'trial_balance', label: '1. توازن ميزان المراجعة (Trial Balance)', gl: tb.total_debit, sub: tb.total_credit, variance: tb.variance, ok: tb.is_reconciled !== false },
      { key: 'balance_sheet', label: '2. توازن الميزانية العمومية (Balance Sheet)', gl: bs.total_assets, sub: bs.total_liabilities_and_equity, variance: bs.variance, ok: bs.is_reconciled !== false },
      { key: 'inventory', label: '3. المخزون (1200 vs IAS 2 + المحجوز)', gl: inv.gl_balance, sub: inv.subledger_valuation, variance: inv.variance, ok: Boolean(inv.is_reconciled) },
      { key: 'cod', label: '4. عهدة مناديب التوصيل (1130 vs COD)', gl: cod.gl_balance, sub: cod.unsettled_orders_total, variance: cod.variance, ok: Boolean(cod.is_reconciled) },
      { key: 'customers_ar', label: '5. ذمم العملاء المدينة (1140 vs AR)', gl: ar.gl_balance, sub: ar.subledger_total, variance: ar.variance, ok: ar.is_reconciled !== false },
      { key: 'suppliers_ap', label: '6. ذمم الموردين الدائنة (2110 vs AP)', gl: ap.gl_balance, sub: ap.open_invoices_total, variance: ap.variance, ok: Boolean(ap.is_reconciled) },
      { key: 'supplier_advances', label: '7. سلف الموردين (1150 vs Advances)', gl: sadv.gl_balance, sub: sadv.subledger_total, variance: sadv.variance, ok: sadv.is_reconciled !== false },
      { key: 'customer_deposits', label: '8. عربون العملاء (2120 vs Deposits)', gl: dep.gl_balance, sub: dep.subledger_total, variance: dep.variance, ok: dep.is_reconciled !== false },
      { key: 'customer_wallets', label: '9. محافظ العملاء (2125 vs Wallets)', gl: wlt.gl_balance, sub: wlt.subledger_total, variance: wlt.variance, ok: wlt.is_reconciled !== false },
      { key: 'accrued_expenses', label: '10. المصاريف المستحقة (2130 vs Accruals)', gl: accr.gl_balance, sub: accr.subledger_total, variance: accr.variance, ok: accr.is_reconciled !== false },
      { key: 'courier_payable', label: '11. مستحقات شركات التوصيل (2140)', gl: cpay.gl_balance, sub: cpay.subledger_total, variance: cpay.variance, ok: cpay.is_reconciled !== false },
      { key: 'fixed_assets_ppe', label: '12. الأصول الثابتة صافي القيمة الدفترية (1510-1590)', gl: ppe.nbv_gl, sub: ppe.nbv_subledger, variance: ppe.nbv_variance, ok: ppe.is_reconciled !== false }
    ];

    const passedCount = summary.checks_passed != null ? Number(summary.checks_passed) : axes.filter((a) => a.ok).length;
    const totalCount = summary.checks_total != null ? Number(summary.checks_total) : axes.length;
    const allOk = rec.all_reconciled != null ? Boolean(rec.all_reconciled) : (passedCount === totalCount);

    return `
      <div class="stack">
        <div class="card stack">
          <div class="row-between" style="flex-wrap:wrap; gap:8px;">
            <div>
              <h3 style="margin:0; font-size:15px;">المطابقة الصفرية الشاملة — 12 محوراً (Tolerance: 0.000 LYD)</h3>
              <p style="margin:4px 0 0; font-size:12px; color:var(--muted);">مقارنة الأستاذ العام (GL) مع كافة الدفاتر الفرعية كما في ${esc(rec.as_of_date)} بتوقيت طرابلس</p>
            </div>
            <div style="display:flex; gap:8px; align-items:center; flex-wrap:wrap;">
              <span class="pill ${allOk ? 'pill-ok' : 'pill-danger'}">
                ${allOk ? `مطابق 100% (${passedCount}/${totalCount}) ✓` : `تنبيه: ${passedCount}/${totalCount} مطابق`}
              </span>
              <button type="button" id="runExactAuditBtn" class="btn-accent btn-sm">تشغيل التدقيق الشامل (0.000)</button>
            </div>
          </div>

          ${audit ? `
            <div class="card" style="background:rgba(16,185,129,0.08); border-color:${audit.passed ? 'var(--ok, #10b981)' : 'var(--danger, #ef4444)'};">
              <div class="row-between" style="flex-wrap:wrap; gap:8px;">
                <strong>نتيجة التدقيق الشامل (run_exact_reconciliation_audit)</strong>
                <span class="pill ${audit.passed ? 'pill-ok' : 'pill-danger'}">${audit.passed ? 'PASS 0.000 ✓' : 'FAILED !'}</span>
              </div>
              <div class="grid-4" style="margin-top:8px;">
                <div class="kpi"><div class="kpi-label">فرق صافي الدخل (P&amp;L vs BS)</div><div class="kpi-val mono">${fmtMoney(audit.pl_vs_bs_net_income_variance)}</div></div>
                <div class="kpi"><div class="kpi-label">قيود غير متوازنة</div><div class="kpi-val mono">${Number(audit.unbalanced_journal_entries_count || 0)}</div></div>
                <div class="kpi"><div class="kpi-label">أصناف بمخزون سالب</div><div class="kpi-val mono">${Number(audit.negative_stock_variants_count || 0)}</div></div>
                <div class="kpi"><div class="kpi-label">صافي ربح الفترة</div><div class="kpi-val mono">${fmtMoney(audit.bs_current_net_income)}</div></div>
              </div>
            </div>
          ` : ''}

          <div class="grid-4">
            <div class="kpi"><div class="kpi-label">الصندوق الرئيسي (1110)</div><div class="kpi-val mono">${fmtMoney(liq.cash_gl)}</div></div>
            <div class="kpi"><div class="kpi-label">درج الكاشير (1111)</div><div class="kpi-val mono">${fmtMoney(liq.pos_drawer_gl || 0)}</div></div>
            <div class="kpi"><div class="kpi-label">المصارف والمحافظ (112x)</div><div class="kpi-val mono">${fmtMoney(liq.bank_gl)}</div></div>
            <div class="kpi"><div class="kpi-label">المقاصة وإجمالي السيولة</div><div class="kpi-val mono">${fmtMoney(liq.total_liquidity)}</div></div>
          </div>

          <div class="table-wrap">
            <table class="tbl" id="reconciliation12Table">
              <thead>
                <tr>
                  <th>محور المطابقة (12 محوراً)</th>
                  <th>الأستاذ العام (GL)</th>
                  <th>الدفتر الفرعي (Sub-Ledger)</th>
                  <th>الفرق (0.000)</th>
                  <th>الحالة</th>
                </tr>
              </thead>
              <tbody>
                ${axes.map((ax) => `
                  <tr data-rec-axis="${esc(ax.key)}">
                    <td><strong>${esc(ax.label)}</strong></td>
                    <td class="mono">${fmtMoney(ax.gl || 0)}</td>
                    <td class="mono">${fmtMoney(ax.sub || 0)}</td>
                    <td class="mono">${fmtMoney(ax.variance || 0)}</td>
                    <td><span class="pill ${ax.ok ? 'pill-ok' : 'pill-danger'}">${ax.ok ? 'مطابق 0.000 ✓' : 'فرق !'}</span></td>
                  </tr>
                `).join('')}
              </tbody>
            </table>
          </div>
        </div>

        <div class="card stack">
          <h3 style="margin:0; font-size:14.5px;">تفصيل السيولة حسب الخزائن الديناميكية (Treasuries Breakdown)</h3>
          <div class="table-wrap">
            <table class="tbl">
              <thead>
                <tr>
                  <th>الرمز</th>
                  <th>اسم الخزينة</th>
                  <th>النوع</th>
                  <th>حساب GL</th>
                  <th>الرصيد (د.ل)</th>
                </tr>
              </thead>
              <tbody>
                ${treasuries.length ? treasuries.map((t) => `
                  <tr>
                    <td class="mono">${esc(t.code || '')}</td>
                    <td><strong>${esc(t.name_ar || t.name_en || '')}</strong></td>
                    <td><span class="pill pill-accent">${esc(t.treasury_type || '')}</span></td>
                    <td class="mono">${esc(t.gl_code || '')}</td>
                    <td class="mono"><strong>${fmtMoney(t.balance || 0)}</strong></td>
                  </tr>
                `).join('') : '<tr><td colspan="5" style="text-align:center;color:var(--muted);">يتم تحميل تفصيل الخزائن من قاعدة البيانات السحابية</td></tr>'}
              </tbody>
            </table>
          </div>
        </div>

        <div class="card stack">
          <h3 style="margin:0; font-size:14.5px;">تفصيل عهدة التحصيل حسب المندوب (Unsettled COD)</h3>
          <div class="table-wrap">
            <table class="tbl">
              <thead>
                <tr>
                  <th>المندوب</th>
                  <th>الطلبات غير المصفّاة</th>
                  <th>إجمالي العهدة المعلّقة</th>
                </tr>
              </thead>
              <tbody>
                ${couriers.length ? couriers.map((c) => `
                  <tr>
                    <td><strong>${esc(c.courier_name)}</strong></td>
                    <td class="mono">${Number(c.unsettled_orders || 0)}</td>
                    <td class="mono"><strong>${fmtMoney(c.cod_pending)}</strong></td>
                  </tr>
                `).join('') : '<tr><td colspan="3" style="text-align:center;color:var(--muted);">لا توجد عهدة معلّقة لدى المناديب</td></tr>'}
              </tbody>
            </table>
          </div>
        </div>
      </div>
    `;
  }

  function renderArAging(ar, storeState) {
    const data = ar || { as_of_date: todayIso(), buckets: { '0_30': 0, '31_60': 0, '61_90': 0, '90_plus': 0 }, overdue_total: 0, subledger_total: 0, gl_ar_balance: 0, variance: 0, items: [] };
    const b = data.buckets || {};
    const items = Array.isArray(data.items) ? data.items : [];
    const pms = Array.isArray(storeState && storeState.paymentMethods) ? storeState.paymentMethods.filter((m) => m.is_active !== false) : [];
    const treas = Array.isArray(storeState && storeState.treasuries) ? storeState.treasuries.filter((t) => t.is_active !== false) : [];
    const varZero = Math.abs(Number(data.variance || 0)) === 0;
    return `
      <div class="stack">
        <div class="card stack">
          <div class="row-between" style="flex-wrap:wrap; gap:8px;">
            <div>
              <h3 style="margin:0; font-size:15px;">تقرير أعمار ذمم العملاء (AR Aging — GL 1140)</h3>
              <p style="margin:4px 0 0; font-size:12px; color:var(--muted);">تحليل الذمم الآجلة كما في ${esc(data.as_of_date || todayIso())} ومطابقتها مع حساب 1140</p>
            </div>
            <span class="pill ${varZero ? 'pill-ok' : 'pill-danger'}">${varZero ? 'مطابق مع GL 1140 (0.000) ✓' : 'فرق: ' + fmtMoney(data.variance)}</span>
          </div>
          <div class="grid-4">
            <div class="kpi"><div class="kpi-label">0 – 30 يوماً</div><div class="kpi-val mono">${fmtMoney(b['0_30'] || 0)}</div></div>
            <div class="kpi"><div class="kpi-label">31 – 60 يوماً</div><div class="kpi-val mono">${fmtMoney(b['31_60'] || 0)}</div></div>
            <div class="kpi"><div class="kpi-label">61 – 90 يوماً</div><div class="kpi-val mono">${fmtMoney(b['61_90'] || 0)}</div></div>
            <div class="kpi"><div class="kpi-label">+90 يوماً (متأخرة)</div><div class="kpi-val mono">${fmtMoney(b['90_plus'] || 0)}</div></div>
          </div>
          <div class="grid-3">
            <div class="kpi"><div class="kpi-label">إجمالي الدفتر الفرعي (AR)</div><div class="kpi-val mono">${fmtMoney(data.subledger_total || 0)}</div></div>
            <div class="kpi"><div class="kpi-label">رصيد الأستاذ العام (1140)</div><div class="kpi-val mono">${fmtMoney(data.gl_ar_balance || 0)}</div></div>
            <div class="kpi"><div class="kpi-label">إجمالي المتأخر عن الاستحقاق</div><div class="kpi-val mono">${fmtMoney(data.overdue_total || 0)}</div></div>
          </div>
          <div class="table-wrap">
            <table class="tbl">
              <thead>
                <tr>
                  <th>رقم الطلب</th>
                  <th>العميل</th>
                  <th>الاستحقاق</th>
                  <th>أيام التأخير</th>
                  <th>المتبقي (د.ل)</th>
                  <th>تحصيل دفعة</th>
                </tr>
              </thead>
              <tbody>
                ${items.length ? items.map((it) => `
                  <tr>
                    <td class="mono"><strong>${esc(it.order_code || '')}</strong></td>
                    <td>${esc(it.customer_name || '')} <span class="mono" style="color:var(--muted);">${esc(it.customer_phone || '')}</span></td>
                    <td class="mono">${esc(it.ar_due_date || '—')}</td>
                    <td class="mono">${Number(it.days_past_due || 0)}</td>
                    <td class="mono"><strong>${fmtMoney(it.ar_balance_due || 0)}</strong></td>
                    <td>
                      <div style="display:flex; gap:4px; align-items:center; flex-wrap:wrap;">
                        <input type="number" step="0.001" min="0.001" max="${Number(it.ar_balance_due || 0)}" value="${num3(it.ar_balance_due || 0)}" class="inp mono" style="width:95px;" data-ar-pay-amt="${esc(it.order_id)}" />
                        <select class="inp" style="width:130px;" data-ar-pay-pm="${esc(it.order_id)}">
                          ${pms.length ? pms.map((m) => `<option value="${esc(m.id)}">${esc(m.name_ar || m.code)}</option>`).join('') : (treas.length ? treas.map((t) => `<option value="tr:${esc(t.id)}">${esc(t.name_ar || t.code)}</option>`).join('') : '<option value="cash">نقدي</option>')}
                        </select>
                        <button type="button" class="btn-accent btn-sm" data-collect-ar="${esc(it.order_id)}">تحصيل</button>
                      </div>
                    </td>
                  </tr>
                `).join('') : '<tr><td colspan="6" style="text-align:center;color:var(--muted);">لا توجد ذمم عملاء مفتوحة حالياً</td></tr>'}
              </tbody>
            </table>
          </div>
        </div>
      </div>
    `;
  }

  function renderJournalRegister(repState, uiState) {
    const entries = Array.isArray(repState.journalEntries) ? repState.journalEntries : [];
    const canReverse = uiState.role === 'owner' || uiState.authMode !== 'cloud';
    return `
      <div class="card stack">
        <div class="row-between">
          <div>
            <h3 style="margin:0; font-size:15px;">دفتر اليومية العام (Journal Entries Register)</h3>
            <p style="margin:4px 0 0; font-size:12px; color:var(--muted);">استعراض القيود المرحّلة مع سطور المدين والدائن · القيد العكسي حصري لصلاحية المالك (Owner) وبسبب إلزامي (10 أحرف على الأقل).</p>
          </div>
          <div class="row-wrap">
            <button type="button" id="jePrevBtn" class="btn-ghost btn-sm" ${repState.journalOffset <= 0 ? 'disabled' : ''}>السابق</button>
            <span class="pill pill-accent mono">صفحة ${Math.floor((repState.journalOffset || 0) / 25) + 1}</span>
            <button type="button" id="jeNextBtn" class="btn-ghost btn-sm" ${entries.length < 25 ? 'disabled' : ''}>التالي</button>
          </div>
        </div>
        ${entries.length ? entries.map((je) => {
          const lines = Array.isArray(je.lines) ? je.lines : [];
          const totDr = lines.reduce((s, l) => s + Number(l.debit || 0), 0);
          const totCr = lines.reduce((s, l) => s + Number(l.credit || 0), 0);
          const isRev = je.status === 'reversed' || je.entry_type === 'reversal';
          return `
            <div class="s2 stack" style="font-size:12.5px">
              <div class="row-between" style="flex-wrap:wrap; gap:6px">
                <div>
                  <strong class="mono">${esc(je.entry_number || '—')}</strong>
                  <span class="pill ${je.status === 'reversed' ? 'pill-warn' : 'pill-ok'}">${esc(je.status || 'posted')}</span>
                  <span style="color:var(--muted)"> · ${esc(String(je.posting_date || '').slice(0, 10))} · ${esc(je.entry_type || '')}</span>
                </div>
                <strong class="mono">مدين: ${fmtMoney(totDr)} | دائن: ${fmtMoney(totCr)}</strong>
              </div>
              <div>${esc(je.description || '')}</div>
              ${lines.length ? `
                <div class="tbl-wrap">
                  <table class="tbl">
                    <thead><tr><th>الحساب</th><th>البيان</th><th>مدين</th><th>دائن</th></tr></thead>
                    <tbody>
                      ${lines.map((l) => `
                        <tr>
                          <td class="mono">${esc(l.account_code || l.code || '')} ${esc(l.account_name_ar || '')}</td>
                          <td>${esc(l.memo || '')}</td>
                          <td class="mono">${Number(l.debit || 0) > 0 ? fmtMoney(l.debit) : '—'}</td>
                          <td class="mono">${Number(l.credit || 0) > 0 ? fmtMoney(l.credit) : '—'}</td>
                        </tr>
                      `).join('')}
                    </tbody>
                  </table>
                </div>
              ` : ''}
              ${canReverse && !isRev && je.id ? `
                <div class="row-wrap">
                  <input type="text" data-rev-reason="${esc(je.id)}" class="inp" style="flex:1; min-height:36px; font-size:12px" placeholder="سبب القيد العكسي (10 أحرف على الأقل — إلزامي)" />
                  <button type="button" data-rev-je="${esc(je.id)}" class="btn-ghost btn-sm" style="color:var(--danger)">عكس القيد (Owner)</button>
                </div>
              ` : ''}
            </div>
          `;
        }).join('') : '<div style="font-size:12.5px; color:var(--muted)">لا توجد قيود يومية في هذه الصفحة.</div>'}
      </div>
    `;
  }

  function renderFiscalClosing(repState, uiState) {
    const periods = Array.isArray(repState.fiscalPeriods) ? repState.fiscalPeriods : [];
    const isOwner = uiState.role === 'owner' || uiState.authMode !== 'cloud';
    const curYear = new Date().getFullYear();
    return `
      <div class="stack">
        <div class="grid-2">
          <div class="card stack">
            <strong>إقفال السنة المالية وترحيل الأرباح المحتجزة (3200)</strong>
            <p style="margin:0; font-size:12px; color:var(--muted)">يُقفل جميع حسابات الإيرادات والمصروفات للسنة المحددة ويرحّل صافي الربح أو الخسارة تلقائياً إلى حساب الأرباح المحتجزة (3200).</p>
            <div class="row-wrap">
              <input id="closeYearInp" type="number" min="2020" max="2099" value="${curYear}" class="inp mono" style="width:120px" />
              <button type="button" id="closeYearBtn" class="btn-accent btn-sm" ${isOwner ? '' : 'disabled'}>ترحيل إقفال السنة (3200)</button>
            </div>
          </div>

          <div class="card stack">
            <strong>تفعيل الخزائن والمصارف الليبية المتعددة</strong>
            <p style="margin:0; font-size:12px; color:var(--muted)">يُضيف تلقائياً حسابات المصارف الليبية: بطاقة/تداول (1121)، مصرف الجمهورية (1122)، مصرف التجارة والتنمية (1123) إلى دليل الحسابات.</p>
            <div>
              <button type="button" id="seedLibyanBanksBtn" class="btn-ghost btn-sm">تفعيل حسابات المصارف الليبية (1121–1123)</button>
            </div>
          </div>
        </div>

        <div class="card stack">
          <strong>الفترات المحاسبية (Fiscal Periods)</strong>
          <div class="tbl-wrap">
            <table class="tbl">
              <thead><tr><th>الفترة</th><th>من</th><th>إلى</th><th>الحالة</th><th>إجراء</th></tr></thead>
              <tbody>
                ${periods.length ? periods.map((fp) => `
                  <tr>
                    <td><strong>${esc(fp.name || fp.period_name || 'فترة')}</strong></td>
                    <td class="mono">${esc(fp.start_date || '')}</td>
                    <td class="mono">${esc(fp.end_date || '')}</td>
                    <td><span class="pill ${fp.status === 'open' ? 'pill-ok' : 'pill-warn'}">${fp.status === 'open' ? 'مفتوحة' : fp.status === 'locked' ? 'مقفلة نهائياً' : 'مغلقة'}</span></td>
                    <td>
                      ${fp.status === 'open' && isOwner
                        ? `<button type="button" data-close-fp="${esc(fp.id)}" class="btn-ghost btn-sm" style="color:var(--warn)">إقفال الفترة</button>`
                        : '<span style="font-size:11.5px; color:var(--muted)">—</span>'}
                    </td>
                  </tr>
                `).join('') : '<tr><td colspan="5" style="text-align:center; color:var(--muted)">لا توجد فترات محاسبية محمّلة (اضغط تحديث التقرير في الوضع السحابي).</td></tr>'}
              </tbody>
            </table>
          </div>
        </div>
      </div>
    `;
  }

  function renderOwnerEquity(uiState, storeState) {
    const isOwner = uiState.role === 'owner' || uiState.authMode !== 'cloud';
    const treasuries = Array.isArray(storeState && storeState.treasuries)
      ? storeState.treasuries.filter((t) => t.is_active !== false)
      : [];
    const paymentMethods = Array.isArray(storeState && storeState.paymentMethods)
      ? storeState.paymentMethods.filter((m) => m.is_active !== false)
      : [];
    const treasuryOpts = treasuries.length
      ? treasuries.map((t) => `<option value="${esc(t.id)}" data-tr-code="${esc(t.code || '')}">${esc(t.name_ar || t.code)} (${esc(t.code || t.treasury_type || '')})</option>`).join('')
      : `<option value="1110">الصندوق الرئيسي (افتراضي محلي)</option>`;
    const pmOpts = paymentMethods.length
      ? `<option value="">تلقائي حسب الخزينة</option>` + paymentMethods.map((m) => `<option value="${esc(m.id)}">${esc(m.name_ar || m.code)}</option>`).join('')
      : `<option value="">تلقائي حسب الخزينة</option>`;
    return `
      <div class="card stack">
        <strong>حقوق الملكية والمسحوبات وجاري الشركاء (3100 / 3200 / 2210)</strong>
        <p style="margin:0; font-size:12px; color:var(--muted)">يُسجّل قيداً مزدوجاً رسمياً في دفتر اليومية باستخدام الخزائن وطرق الدفع الديناميكية من قاعدة البيانات.</p>
        <div class="grid-4">
          <div>
            <label class="field-label" for="eqTypeSel">نوع العملية</label>
            <select id="eqTypeSel" class="inp">
              <option value="drawing">مسحوبات المالك الشخصية (3200/3300)</option>
              <option value="capital">إيداع / زيادة رأس المال (3100)</option>
              <option value="current_in">تمويل جاري المالك — إيداع (2210)</option>
              <option value="current_out">سداد جاري المالك — صرف (2210)</option>
            </select>
          </div>
          <div>
            <label class="field-label" for="eqTreasurySel">الخزينة / المصرف (ديناميكي)</label>
            <select id="eqTreasurySel" class="inp">${treasuryOpts}</select>
          </div>
          <div>
            <label class="field-label" for="eqPaymentMethodSel">طريقة الدفع (اختياري)</label>
            <select id="eqPaymentMethodSel" class="inp">${pmOpts}</select>
          </div>
          <div>
            <label class="field-label" for="eqAmountInp">المبلغ (د.ل)</label>
            <input id="eqAmountInp" type="number" min="0.001" step="0.001" class="inp mono" placeholder="0.000" />
          </div>
        </div>
        <div class="grid-2">
          <div>
            <label class="field-label" for="eqDateInp">التاريخ</label>
            <input id="eqDateInp" type="date" value="${todayIso()}" class="inp mono" />
          </div>
          <div>
            <label class="field-label" for="eqNoteInp">البيان / الملاحظة</label>
            <input id="eqNoteInp" class="inp" placeholder="مثال: سحب شخصي للمالك / تعزيز سيولة" />
          </div>
        </div>
        <div>
          <button type="button" id="postEquityBtn" class="btn-accent" ${isOwner ? '' : 'disabled'}>ترحيل قيد حقوق الملكية</button>
        </div>
      </div>
    `;
  }

  function renderReports(storeState, uiState) {
    const repState = ensureReportState(uiState);
    const isCloud = !!(
      global.OrbitSupabaseClient &&
      global.OrbitSupabaseClient.isConfigured() &&
      global.OrbitSupabaseClient.getSession()
    );

    if (!isCloud || (!repState.trialBalance && !repState.loading && repState.source === 'local')) {
      computeLocalReports(storeState, repState);
    }

    const renderSkeleton = (title, rows) => {
      if (global.OrbitAdminErpOps && typeof global.OrbitAdminErpOps.renderErpLoadingSkeleton === 'function') {
        return global.OrbitAdminErpOps.renderErpLoadingSkeleton(null, title, rows);
      }
      return `<div class="card erp-skeleton-wrap" role="status" aria-busy="true"><div class="erp-skeleton-header"><strong>${esc(title)}</strong></div><div class="erp-skeleton-table"><div class="erp-skeleton-row"></div><div class="erp-skeleton-row"></div></div></div>`;
    };

    let body = '';
    if (repState.loading) {
      body = renderSkeleton('جاري تحميل التقرير المالي (IFRS)...', 6);
    } else if (repState.auditLoading && repState.sub === 'reconciliation') {
      body = renderSkeleton('جاري تشغيل التدقيق المحاسبي الشامل (0.000)...', 4);
    } else if (repState.sub === 'trial_balance') body = renderTrialBalance(repState.trialBalance);
    else if (repState.sub === 'general_ledger') body = renderGeneralLedger(repState.generalLedger);
    else if (repState.sub === 'income_statement') body = renderIncomeStatement(repState.incomeStatement);
    else if (repState.sub === 'balance_sheet') body = renderBalanceSheet(repState.balanceSheet);
    else if (repState.sub === 'cash_flow') body = renderCashFlowStatement(repState.cashFlow);
    else if (repState.sub === 'reconciliation') body = renderReconciliation(repState.reconciliation, repState);
    else if (repState.sub === 'ar_aging') body = renderArAging(repState.arAging, storeState);
    else if (repState.sub === 'journal_register') {
      if (repState.source === 'local') repState.journalEntries = buildLocalEntries(storeState).slice().reverse();
      body = renderJournalRegister(repState, uiState);
    } else if (repState.sub === 'fiscal_closing') body = renderFiscalClosing(repState, uiState);
    else if (repState.sub === 'owner_equity') body = renderOwnerEquity(uiState, storeState);

    return `<div class="stack">${renderToolbar(repState, isCloud && repState.source === 'cloud')}${body}</div>`;
  }

  async function refreshCloudReport(ctx) {
    const { storeState, uiState, Supabase, isUuid, toast, renderAll } = ctx;
    const repState = ensureReportState(uiState);
    const cfg = Supabase && Supabase.getConfig ? Supabase.getConfig() : {};
    let session = Supabase && Supabase.getSession ? Supabase.getSession() : null;
    const restId = cfg.restaurantId || '';

    if (Supabase && Supabase.isConfigured() && isUuid(restId) && !session && typeof Supabase.refreshSession === 'function') {
      try {
        session = await Supabase.refreshSession();
      } catch (_) {
        session = null;
      }
    }

    if (!Supabase || !Supabase.isConfigured() || !session || !isUuid(restId)) {
      computeLocalReports(storeState, repState);
      repState.error = (Supabase && Supabase.isConfigured() && isUuid(restId) && !session)
        ? 'انتهت الجلسة السحابية — يتم عرض البيانات المحلية مؤقتاً (أعيدي تسجيل الدخول للتقارير السحابية)'
        : '';
      renderAll();
      return;
    }

    repState.loading = true;
    repState.error = '';
    renderAll();

    try {
      const fromD = repState.fromDate || null;
      const toD = repState.toDate || null;
      const asOfD = repState.asOfDate || todayIso();

      if (!repState.coa || repState.coa.length === DEFAULT_COA.length) {
        try {
          const coaRows = await Supabase.fetchChartOfAccounts(restId);
          if (Array.isArray(coaRows) && coaRows.length) {
            repState.coa = coaRows;
          }
        } catch (_) { /* keep default COA fallback */ }
      }

      if (repState.sub === 'trial_balance') {
        repState.trialBalance = await Supabase.getTrialBalance(restId, fromD, toD);
      } else if (repState.sub === 'general_ledger') {
        repState.generalLedger = await Supabase.getGeneralLedger(restId, repState.accountCode || '1110', fromD, toD);
      } else if (repState.sub === 'income_statement') {
        repState.incomeStatement = await Supabase.getIncomeStatement(restId, fromD, toD);
      } else if (repState.sub === 'balance_sheet') {
        repState.balanceSheet = await Supabase.getBalanceSheet(restId, asOfD);
      } else if (repState.sub === 'cash_flow') {
        repState.cashFlow = await Supabase.getCashFlowStatement(restId, fromD, toD);
      } else if (repState.sub === 'reconciliation') {
        repState.reconciliation = await Supabase.getReconciliationReport(restId, asOfD);
      } else if (repState.sub === 'ar_aging') {
        repState.arAging = await Supabase.getArAgingReport(restId, asOfD);
      } else if (repState.sub === 'journal_register') {
        const res = await Supabase.getJournalEntriesPaginated(restId, { fromDate: fromD, toDate: toD, limit: 25, offset: repState.journalOffset || 0 });
        repState.journalEntries = Array.isArray(res) ? res : ((res && Array.isArray(res.entries)) ? res.entries : []);
      } else if (repState.sub === 'fiscal_closing') {
        const fps = await Supabase.fetchFiscalPeriods(restId);
        repState.fiscalPeriods = Array.isArray(fps) ? fps : [];
      }
      repState.source = 'cloud';
      if (toast) toast('تم تحديث التقرير المالي من قاعدة البيانات');
    } catch (err) {
      repState.error = (err && err.message) ? err.message : 'تعذر تحميل التقرير المالي من السحابة';
      if (toast) toast(repState.error);
    } finally {
      repState.loading = false;
      renderAll();
    }
  }

  function bindEvents(ctx) {
    const { storeState, uiState, renderAll } = ctx;
    const repState = ensureReportState(uiState);

    document.querySelectorAll('[data-rep-sub]').forEach((btn) => {
      btn.addEventListener('click', () => {
        repState.sub = btn.dataset.repSub;
        repState.error = '';
        refreshCloudReport(ctx);
      });
    });

    const fromEl = document.getElementById('repFromDate');
    const toEl = document.getElementById('repToDate');
    const asOfEl = document.getElementById('repAsOfDate');
    const accEl = document.getElementById('repAccountSelect');

    function syncInputs() {
      if (fromEl) repState.fromDate = fromEl.value || '';
      if (toEl) repState.toDate = toEl.value || '';
      if (asOfEl) repState.asOfDate = asOfEl.value || todayIso();
      if (accEl) repState.accountCode = accEl.value || '1110';
    }

    const applyBtn = document.getElementById('repApplyFilterBtn');
    if (applyBtn) {
      applyBtn.addEventListener('click', () => {
        syncInputs();
        refreshCloudReport(ctx);
      });
    }

    const refreshBtn = document.getElementById('repRefreshBtn');
    if (refreshBtn) {
      refreshBtn.addEventListener('click', () => {
        syncInputs();
        refreshCloudReport(ctx);
      });
    }
    const retryBtn = document.getElementById('repRetryBtn');
    if (retryBtn) {
      retryBtn.addEventListener('click', () => {
        syncInputs();
        refreshCloudReport(ctx);
      });
    }

    const printBtn = document.getElementById('repPrintBtn');
    if (printBtn) {
      printBtn.addEventListener('click', () => {
        window.print();
      });
    }

    const xlsxBtn = document.getElementById('exportRepXlsxBtn');
    if (xlsxBtn) {
      xlsxBtn.addEventListener('click', () => {
        const Xlsx = global.OrbitXlsxEngine;
        if (!Xlsx || typeof Xlsx.downloadXlsx !== 'function') {
          if (toast) toast('محرك Excel المحلي غير محمّل');
          return;
        }
        const { filename, csvBody } = buildReportCsv(repState);
        const parsed = Xlsx.parseCsvRows(csvBody);
        const headers = parsed.length ? parsed[0] : ['تقرير'];
        const rows = parsed.slice(1).map((r) => r.map((cell) => {
          const num = Number(cell);
          return (cell !== '' && Number.isFinite(num) && /^-?\d+(\.\d+)?$/.test(cell)) ? num : cell;
        }));
        const moneyCols = [];
        headers.forEach((h, idx) => {
          if (/(د\.ل|مدين|دائن|رصيد|مبلغ|صافي|إجمالي|قيمة|تدفق|ربح|مبيعات|تكلفة)/i.test(String(h))) {
            moneyCols.push(idx);
          }
        });
        const xlsxName = String(filename || 'report.csv').replace(/\.csv$/i, '.xlsx');
        Xlsx.downloadXlsx(xlsxName, [{ name: repState.sub || 'IFRS_Report', headers, rows, moneyCols }]);
        if (toast) toast('✓ تم تصدير ملف Excel (.xlsx) بنجاح (RTL · 0.000 د.ل)');
      });
    }

    const shareWaBtn = document.getElementById('repShareWaBtn');
    if (shareWaBtn) {
      shareWaBtn.addEventListener('click', () => {
        const { filename } = buildReportCsv(repState);
        const msg = `ملخص التقرير المالي (${repState.sub || 'IFRS'}) — الفترة ${repState.from || ''} إلى ${repState.to || ''}\nالملف: ${filename.replace(/\.csv$/i, '.pdf')}\nتم التوليد من نظام أوربت بوتيك ERP (الدقة 0.000 د.ل).`;
        window.open(`https://wa.me/?text=${encodeURIComponent(msg)}`, '_blank', 'noopener,noreferrer');
      });
    }

    const csvBtn = document.getElementById('exportRepCsvBtn');
    if (csvBtn) {
      csvBtn.addEventListener('click', () => {
        const { filename, csvBody } = buildReportCsv(repState);
        const blob = new Blob([csvBody], { type: 'text/csv;charset=utf-8;' });
        const url = URL.createObjectURL(blob);
        const a = document.createElement('a');
        a.href = url;
        a.download = filename;
        document.body.appendChild(a);
        a.click();
        a.remove();
        setTimeout(() => URL.revokeObjectURL(url), 60000);
        if (ctx.toast) ctx.toast('✓ تم تصدير التقرير بصيغة CSV (UTF-8 BOM)');
      });
    }

    document.querySelectorAll('[data-date-preset]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const range = getDatePresetRange(btn.dataset.datePreset);
        repState.fromDate = range.from;
        repState.toDate = range.to;
        repState.asOfDate = range.to;
        refreshCloudReport(ctx);
      });
    });

    document.querySelectorAll('[data-drill-acc]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const code = btn.dataset.drillAcc;
        if (!code) return;
        repState.sub = 'general_ledger';
        repState.accountCode = code;
        repState.error = '';
        refreshCloudReport(ctx);
      });
    });

    if (accEl) {
      accEl.addEventListener('change', () => {
        syncInputs();
        computeLocalReports(storeState, repState);
        if (repState.source === 'cloud') refreshCloudReport(ctx);
        else renderAll();
      });
    }

    const { Supabase, isUuid, toast, persist } = ctx;
    const cfg = Supabase && Supabase.getConfig ? Supabase.getConfig() : {};
    const restId = (uiState && uiState.restaurantId) || cfg.restaurantId || '';
    const isCloud = uiState && uiState.authMode === 'cloud' && Supabase && isUuid(restId);

    const jePrev = document.getElementById('jePrevBtn');
    if (jePrev) jePrev.addEventListener('click', () => {
      repState.journalOffset = Math.max(0, (repState.journalOffset || 0) - 25);
      refreshCloudReport(ctx);
    });
    const jeNext = document.getElementById('jeNextBtn');
    if (jeNext) jeNext.addEventListener('click', () => {
      repState.journalOffset = (repState.journalOffset || 0) + 25;
      refreshCloudReport(ctx);
    });

    document.querySelectorAll('[data-rev-je]').forEach((b) => {
      b.addEventListener('click', () => _guard().withButtonLock(b, async () => {
        const jeId = b.dataset.revJe;
        const inp = document.querySelector(`[data-rev-reason="${jeId}"]`);
        const reason = (inp ? inp.value : '').trim();
        if (reason.length < 10) return toast && toast('يجب إدخال سبب واضح للقيد العكسي (10 أحرف على الأقل)');
        if (!isCloud || !isUuid(jeId)) return toast && toast('القيد العكسي يعمل على القيود المرحّلة سحابياً في Supabase');
        try {
          await Supabase.reverseJournalEntry(jeId, reason);
          if (toast) toast('✓ تم إنشاء القيد العكسي بنجاح');
          refreshCloudReport(ctx);
        } catch (err) {
          if (toast) toast('⚠ ' + (err.message || 'تعذر عكس القيد (تأكد من صلاحية المالك)'));
        }
      }));
    });

    document.querySelectorAll('[data-close-fp]').forEach((b) => {
      b.addEventListener('click', () => _guard().withButtonLock(b, async () => {
        const fpId = b.dataset.closeFp;
        if (!isCloud || !isUuid(fpId)) return;
        try {
          await Supabase.closeFiscalPeriod(fpId, false);
          if (toast) toast('✓ تم إقفال الفترة المحاسبية بنجاح');
          refreshCloudReport(ctx);
        } catch (err) {
          if (toast) toast('⚠ ' + (err.message || 'تعذر إقفال الفترة'));
        }
      }));
    });

    const closeYearBtn = document.getElementById('closeYearBtn');
    if (closeYearBtn) closeYearBtn.addEventListener('click', () => _guard().withButtonLock(closeYearBtn, async () => {
      const yr = Number((document.getElementById('closeYearInp') && document.getElementById('closeYearInp').value) || new Date().getFullYear());
      if (!isCloud) return toast && toast('إقفال السنة المالية يعمل في الوضع السحابي (Supabase)');
      try {
        await Supabase.closeFiscalYearToRetainedEarnings(restId, yr);
        if (toast) toast(`✓ تم إقفال السنة المالية ${yr} وترحيل صافي النتيجة إلى الأرباح المحتجزة (3200)`);
        refreshCloudReport(ctx);
      } catch (err) {
        if (toast) toast('⚠ ' + (err.message || 'تعذر إقفال السنة المالية'));
      }
    }));

    const seedBanksBtn = document.getElementById('seedLibyanBanksBtn');
    if (seedBanksBtn) seedBanksBtn.addEventListener('click', () => _guard().withButtonLock(seedBanksBtn, async () => {
      if (!isCloud) return toast && toast('حسابات المصارف الليبية (1121–1123) تُضاف في قاعدة Supabase السحابية');
      try {
        await Supabase.seedLibyanBankAccounts(restId);
        if (toast) toast('✓ تم تفعيل حسابات المصارف الليبية (تداول 1121، الجمهورية 1122، التجارة والتنمية 1123)');
        refreshCloudReport(ctx);
      } catch (err) {
        if (toast) toast('⚠ ' + (err.message || 'تعذر تفعيل حسابات المصارف'));
      }
    }));

    const runAuditBtn = document.getElementById('runExactAuditBtn');
    if (runAuditBtn) runAuditBtn.addEventListener('click', () => _guard().withButtonLock(runAuditBtn, async () => {
      if (!isCloud) return toast && toast('التدقيق الشامل 0.000 يعمل على قاعدة بيانات Supabase السحابية');
      repState.auditLoading = true;
      repState.error = '';
      renderAll();
      try {
        const auditRes = await Supabase.runExactReconciliationAudit(restId, repState.asOfDate || todayIso());
        repState.exactAudit = auditRes;
        if (auditRes && auditRes.reconciliation) repState.reconciliation = auditRes.reconciliation;
        if (toast) toast(auditRes && auditRes.passed ? '✓ التدقيق الشامل ناجح 12/12 (الفرق 0.000 د.ل)' : '⚠ التدقيق الشامل كشف فروقات تتطلب مراجعة');
      } catch (err) {
        repState.error = (err && err.message) ? err.message : 'تعذر تشغيل التدقيق الشامل';
        if (toast) toast('⚠ ' + repState.error);
      } finally {
        repState.auditLoading = false;
        renderAll();
      }
    }));

    document.querySelectorAll('[data-collect-ar]').forEach((b) => {
      b.addEventListener('click', () => _guard().withButtonLock(b, async () => {
        const orderId = b.dataset.collectAr;
        const amtEl = document.querySelector(`[data-ar-pay-amt="${orderId}"]`);
        const pmEl = document.querySelector(`[data-ar-pay-pm="${orderId}"]`);
        const amount = Number(amtEl ? amtEl.value : 0);
        const pmVal = pmEl ? pmEl.value : '';
        if (amount <= 0) return toast && toast('أدخل مبلغ تحصيل أكبر من صفر');
        if (!isCloud || !isUuid(orderId)) return toast && toast('تحصيل ذمم العملاء الآجلة يعمل في الوضع السحابي');
        const arScope = `ar:${restId}:${orderId}:${amount}:${todayIso()}`;
        try {
          const isTr = pmVal.startsWith('tr:');
          await Supabase.recordCustomerArPayment({
            restaurant_id: restId,
            order_id: orderId,
            amount,
            payment_method: (!isTr && !isUuid(pmVal) && pmVal) ? pmVal : 'cash',
            payment_date: todayIso(),
            payment_method_id: (!isTr && isUuid(pmVal)) ? pmVal : null,
            treasury_id: isTr ? pmVal.slice(3) : null,
            idempotency_key: _guard().getActionIdempotencyKey(arScope, 'ar')
          });
          _guard().clearActionIdempotencyKey(arScope);
          if (toast) toast('✓ تم تحصيل دفعة العميل وتحديث ذمم 1140 بنجاح');
          refreshCloudReport(ctx);
        } catch (err) {
          if (toast) toast('⚠ ' + (err.message || 'تعذر تسجيل تحصيل الذمة'));
        }
      }));
    });

    const postEqBtn = document.getElementById('postEquityBtn');
    if (postEqBtn) postEqBtn.addEventListener('click', () => _guard().withButtonLock(postEqBtn, async () => {
      const type = document.getElementById('eqTypeSel').value;
      const treasuryVal = document.getElementById('eqTreasurySel').value;
      const pmEl = document.getElementById('eqPaymentMethodSel');
      const pmId = pmEl ? pmEl.value : '';
      const amount = Number(document.getElementById('eqAmountInp').value || 0);
      const txDate = document.getElementById('eqDateInp').value || todayIso();
      const note = (document.getElementById('eqNoteInp').value || '').trim();
      if (amount <= 0) return toast && toast('أدخل مبلغاً أكبر من صفر');
      if (isCloud) {
        const eqScope = `eq:${restId}:${type}:${treasuryVal}:${txDate}:${amount}`;
        try {
          await Supabase.postOwnerEquityTransaction({
            restaurant_id: restId,
            type,
            amount,
            treasury_account_code: isUuid(treasuryVal) ? '1110' : (treasuryVal || '1110'),
            treasury_id: isUuid(treasuryVal) ? treasuryVal : null,
            payment_method_id: isUuid(pmId) ? pmId : null,
            tx_date: txDate,
            note,
            idempotency_key: _guard().getActionIdempotencyKey(eqScope, 'eq')
          });
          _guard().clearActionIdempotencyKey(eqScope);
          if (toast) toast('✓ تم ترحيل قيد حقوق الملكية بنجاح');
          refreshCloudReport(ctx);
        } catch (err) {
          if (toast) toast('⚠ ' + (err.message || 'تعذر ترحيل قيد حقوق الملكية'));
        }
        return;
      }
      storeState.auditLogs = storeState.auditLogs || [];
      storeState.auditLogs.unshift({
        id: 'aud_' + Date.now(),
        entity_table: 'journal_entries',
        action: type === 'withdrawal' ? 'OWNER_WITHDRAWAL' : 'CAPITAL_INJECTION',
        reason: `${type === 'withdrawal' ? 'مسحوبات مالك' : 'زيادة رأس مال'}: ${fmtMoney(amount)} عبر ${treasury}${note ? ' — ' + note : ''}`,
        created_at: new Date().toISOString()
      });
      if (persist) persist();
      if (toast) toast('✓ تم توثيق العملية في المعاينة المحلية');
      renderAll();
    }));
  }

  const OrbitAdminReports = {
    renderReports,
    renderReconciliation,
    renderIncomeStatement,
    renderArAging,
    renderOwnerEquity,
    buildReportCsv,
    bindEvents,
    refreshCloudReport
  };
  global.OrbitAdminReports = OrbitAdminReports;
  if (typeof module === 'object' && module.exports) {
    module.exports = OrbitAdminReports;
  }
})(typeof window !== 'undefined' ? window : globalThis);
