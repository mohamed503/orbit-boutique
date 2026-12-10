/* Orbit Suite — Stage S07: ERP Operations UI Module (CSP-Safe, Zero External CDN)
 * Powers: Purchases & Suppliers, Opening Balances, Stock Card (IAS 2), Physical Inventory Count
 * Works seamlessly in Cloud Mode (Supabase RPCs 006/007) and Local Preview Mode.
 */
(function (root, factory) {
  if (typeof module === 'object' && module.exports) {
    module.exports = factory();
  } else {
    root.OrbitAdminErpOps = factory();
  }
})(typeof globalThis !== 'undefined' ? globalThis : this, function () {
  'use strict';
  const _guard = () => (typeof globalThis !== 'undefined' && globalThis.OrbitUiGuard) || {
    withButtonLock: async (_, fn) => fn(),
    getActionIdempotencyKey: (k, p) => `${p || 'act'}_${k}_${Date.now()}`,
    clearActionIdempotencyKey: () => {}
  };


  const MOVE_LABELS = {
    OPENING_BALANCE: { text: 'بضاعة أول المدة', cls: 'pill-accent' },
    PURCHASE_IN:     { text: 'فاتورة شراء', cls: 'pill-ok' },
    PURCHASE_RETURN: { text: 'مردود مشتريات', cls: 'pill-warn' },
    SALE:            { text: 'بيع للزبون', cls: 'pill-accent' },
    RETURN_RESTOCK:  { text: 'مرتجع مبيعات', cls: 'pill-ok' },
    EXCHANGE_IN:     { text: 'استبدال (وارد)', cls: 'pill-ok' },
    EXCHANGE_OUT:    { text: 'استبدال (صادر)', cls: 'pill-warn' },
    ADJUSTMENT:      { text: 'تسوية جرد فعلي', cls: 'pill-warn' },
    WASTE:           { text: 'تالف / هالك', cls: 'pill-danger' }
  };

  const PAY_LABELS = {
    credit: 'آجل (على الحساب)',
    cash:   'كاش من الصندوق',
    bank:   'تحويل مصرفي'
  };

  function esc(s) {
    return String(s ?? '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
  }

  function fmt(n, dec) {
    const d = dec == null ? 3 : dec;
    return Number(n || 0).toFixed(d);
  }

  const FX_CURRENCIES = {
    LYD: { label: 'دينار ليبي (LYD)', defaultRate: 1 },
    USD: { label: 'دولار أمريكي (USD)', defaultRate: 6.150 },
    EUR: { label: 'يورو (EUR)', defaultRate: 6.650 },
    TRY: { label: 'ليرة تركية (TRY)', defaultRate: 0.180 }
  };

  function round3(n) {
    return Math.round((Number(n) || 0) * 1000) / 1000;
  }

  function todayIso() {
    try {
      return new Intl.DateTimeFormat('en-CA', { timeZone: 'Africa/Tripoli' }).format(new Date());
    } catch {
      return new Date().toISOString().slice(0, 10);
    }
  }

  function ensureDraftLines(uiState, activeVars) {
    if (!Array.isArray(uiState.purchaseDraftLines) || !uiState.purchaseDraftLines.length) {
      const firstId = activeVars[0] ? activeVars[0].id : '';
      uiState.purchaseDraftLines = [{ variant_id: firstId, qty: 10, unit_cost: 160 }];
    }
    if (!uiState.purchaseDraftCurrency) uiState.purchaseDraftCurrency = 'LYD';
    if (!uiState.purchaseDraftFxRate || Number(uiState.purchaseDraftFxRate) <= 0) {
      uiState.purchaseDraftFxRate = FX_CURRENCIES[uiState.purchaseDraftCurrency]
        ? FX_CURRENCIES[uiState.purchaseDraftCurrency].defaultRate
        : 1;
    }
    return uiState.purchaseDraftLines;
  }

  function computeLandedPreview(lines, currencyCode, fxRate, freightFx, discountFx, varMap) {
    const curr = FX_CURRENCIES[currencyCode] ? currencyCode : 'LYD';
    const rate = curr === 'LYD' ? 1 : Math.max(0.000001, Number(fxRate || 1));
    const valid = (lines || []).filter((l) => l && l.variant_id && Number(l.qty) > 0 && Number(l.unit_cost) >= 0);
    const foreignSub = round3(valid.reduce((s, l) => s + round3(Number(l.qty) * Number(l.unit_cost)), 0));
    const fFreight = round3(Math.max(0, Number(freightFx || 0)));
    const fDisc = round3(Math.max(0, Number(discountFx || 0)));
    const foreignTotal = round3(foreignSub - fDisc + fFreight);

    const lydSub = round3(valid.reduce((s, l) => s + round3(Number(l.qty) * Number(l.unit_cost) * rate), 0));
    const lydFreight = round3(fFreight * rate);
    const lydDisc = round3(fDisc * rate);
    const lydTotal = round3(lydSub - lydDisc + lydFreight);
    const netAdj = round3(lydFreight - lydDisc);

    let allocRunning = 0;
    const computed = valid.map((l, idx) => {
      const qty = Math.max(1, parseInt(l.qty, 10) || 1);
      const unitFx = Number(l.unit_cost || 0);
      const unitLyd = Number((unitFx * rate).toFixed(4));
      const baseLyd = round3(qty * unitFx * rate);
      let adjLyd = 0;
      if (lydSub > 0) {
        if (idx === valid.length - 1) {
          adjLyd = round3(netAdj - allocRunning);
        } else {
          adjLyd = round3(netAdj * (baseLyd / lydSub));
          allocRunning = round3(allocRunning + adjLyd);
        }
      }
      const capTotal = round3(baseLyd + adjLyd);
      const effUnit = Number((capTotal / qty).toFixed(4));
      const v = varMap[l.variant_id];
      const oldQty = Number((v && v.stock_qty) || 0);
      const oldAvg = Number((v && (v.moving_avg_cost != null ? v.moving_avg_cost : v.cost_price)) || 0);
      const newQty = oldQty + qty;
      const newAvg = Number((((oldQty * oldAvg) + capTotal) / newQty).toFixed(4));
      return {
        variant_id: l.variant_id,
        sku: v ? v.sku : l.variant_id,
        label: v ? (v.label || v.sku) : l.variant_id,
        qty,
        unitFx,
        unitLyd,
        baseLyd,
        adjLyd,
        capTotal,
        effUnit,
        newQty,
        newAvg
      };
    });

    return {
      currency: curr,
      rate,
      foreignSub,
      fFreight,
      fDisc,
      foreignTotal,
      lydSub,
      lydFreight,
      lydDisc,
      lydTotal,
      lines: computed
    };
  }

  function renderLandedPreviewHtml(preview) {
    if (!preview || !preview.lines.length) {
      return '<div style="font-size:12px; color:var(--muted)">أضف صنفاً واحداً على الأقل لمعاينة التكلفة الواصلة (IAS 2.11).</div>';
    }
    const isFx = preview.currency !== 'LYD';
    return `
      <div class="row-between" style="flex-wrap:wrap; gap:8px;">
        <strong style="font-size:12.5px">معاينة التكلفة الواصلة المرسملة (IAS 2.11)</strong>
        <div style="display:flex; gap:8px; flex-wrap:wrap; align-items:center;">
          ${isFx ? `<span class="pill pill-accent mono">${esc(preview.currency)} ${fmt(preview.foreignTotal)} @ ${Number(preview.rate).toFixed(3)}</span>` : ''}
          <span class="pill pill-ok mono" id="purLydTotalBadge">الإجمالي المرسمل: ${fmt(preview.lydTotal)} د.ل</span>
        </div>
      </div>
      <div class="stack" style="gap:6px;">
        ${preview.lines.map((ln) => `
          <div style="display:flex; justify-content:space-between; flex-wrap:wrap; gap:6px; font-size:11.5px; padding:6px 8px; border-radius:8px; background:var(--surface); border:1px solid var(--border);">
            <span><strong class="mono">${esc(ln.sku)}</strong> × <span class="mono">${ln.qty}</span></span>
            <span class="mono">أساسي: ${fmt(ln.baseLyd)} د.ل | شحن/خصم: ${ln.adjLyd >= 0 ? '+' : ''}${fmt(ln.adjLyd)} د.ل</span>
            <span class="mono" style="color:var(--accent); font-weight:700;">واصلة/قطعة: ${fmt(ln.effUnit, 3)} د.ل (متوسط جديد: ${fmt(ln.newAvg, 3)})</span>
          </div>
        `).join('')}
      </div>
    `;
  }

  function computeDeadStock(storeState, daysThreshold) {
    const days = Math.max(1, Number(daysThreshold || 30));
    const nowMs = Date.now();
    const dayMs = 86400000;
    const lastSaleByVar = {};
    for (const m of (storeState.stockMovements || [])) {
      if (m && m.movement_type === 'SALE' && m.variant_id) {
        const ts = Date.parse(m.created_at || '');
        if (!Number.isNaN(ts) && (!lastSaleByVar[m.variant_id] || ts > lastSaleByVar[m.variant_id])) {
          lastSaleByVar[m.variant_id] = ts;
        }
      }
    }
    const dead = [];
    for (const v of (storeState.variants || [])) {
      if (v.is_active === false || Number(v.stock_qty || 0) <= 0) continue;
      const lastSale = lastSaleByVar[v.id];
      const refTs = lastSale || Date.parse(v.created_at || '') || (nowMs - 45 * dayMs);
      const daysUnsold = Math.max(0, Math.floor((nowMs - refTs) / dayMs));
      if (daysUnsold >= days) {
        const avg = Number(v.moving_avg_cost != null ? v.moving_avg_cost : (v.cost_price || 0));
        dead.push({
          id: v.id,
          sku: v.sku,
          label: v.label || v.sku,
          stock_qty: Number(v.stock_qty || 0),
          moving_avg_cost: avg,
          locked_capital: round3(Number(v.stock_qty || 0) * avg),
          days_unsold: daysUnsold,
          never_sold: !lastSale
        });
      }
    }
    dead.sort((a, b) => b.locked_capital - a.locked_capital || b.days_unsold - a.days_unsold);
    const totalLocked = round3(dead.reduce((s, x) => s + x.locked_capital, 0));
    return { items: dead, totalLocked, days };
  }

  function ensureErpState(storeState) {
    if (!Array.isArray(storeState.suppliers)) {
      storeState.suppliers = [
        { id: 'sup_1', code: 'SUP-001', name: 'مصنع النخبة للأزياء — طرابلس', phone: '091-8002211', city: 'طرابلس', payment_terms_days: 30, balance: 0, is_active: true }
      ];
    }
    if (!Array.isArray(storeState.purchaseInvoices)) storeState.purchaseInvoices = [];
    if (!Array.isArray(storeState.supplierPayments)) storeState.supplierPayments = [];
    if (!Array.isArray(storeState.inventoryAdjustments)) storeState.inventoryAdjustments = [];
    if (!Array.isArray(storeState.stockMovements)) storeState.stockMovements = [];
    if (!Array.isArray(storeState.treasuries)) storeState.treasuries = [];
    if (!Array.isArray(storeState.paymentMethods)) storeState.paymentMethods = [];
    if (!Array.isArray(storeState.treasuryTransfers)) storeState.treasuryTransfers = [];
    if (!Array.isArray(storeState.supplierAdvances)) storeState.supplierAdvances = [];
    if (!Array.isArray(storeState.purchaseLandedCosts)) storeState.purchaseLandedCosts = [];
    if (!Array.isArray(storeState.fixedAssets)) storeState.fixedAssets = [];
    if (!Array.isArray(storeState.nrvWritedowns)) storeState.nrvWritedowns = [];
    if (!Array.isArray(storeState.expenses)) storeState.expenses = [];
    for (const v of (storeState.variants || [])) {
      if (v.moving_avg_cost == null) v.moving_avg_cost = Number(v.cost_price || 0);
    }
  }

  function nextLocalSeq(list, prefix) {
    const yr = new Date().getFullYear();
    const num = String((list ? list.length : 0) + 1).padStart(6, '0');
    return `${prefix}-${yr}-${num}`;
  }

  function canAccessFinancialOps(role) {
    const r = String(role || '').toLowerCase();
    return r === 'owner' || r === 'manager';
  }

  function getActiveTreasuries(storeState) {
    return Array.isArray(storeState && storeState.treasuries)
      ? storeState.treasuries.filter((t) => t && t.is_active !== false)
      : [];
  }

  function getActivePaymentMethods(storeState, filterField) {
    const list = Array.isArray(storeState && storeState.paymentMethods)
      ? storeState.paymentMethods.filter((m) => m && m.is_active !== false)
      : [];
    if (!filterField) return list;
    return list.filter((m) => m[filterField] !== false);
  }

  function buildTreasuryOptionsHtml(storeState, selectedId, includeAuto) {
    const treas = getActiveTreasuries(storeState);
    const autoOpt = includeAuto ? '<option value="">تلقائي حسب طريقة الدفع</option>' : '';
    if (!treas.length) {
      return autoOpt + '<option value="">الصندوق الرئيسي (افتراضي محلي)</option>';
    }
    return autoOpt + treas.map((t) =>
      `<option value="${esc(t.id)}" ${selectedId && selectedId === t.id ? 'selected' : ''}>${esc(t.name_ar || t.code)} (${esc(t.code || t.treasury_type || '')})</option>`
    ).join('');
  }

  function buildPaymentMethodOptionsHtml(storeState, filterField, includeCredit) {
    const pms = getActivePaymentMethods(storeState, filterField);
    const creditOpt = includeCredit ? '<option value="credit">آجل (على الحساب — ذمم موردين)</option>' : '';
    if (!pms.length) {
      return creditOpt + '<option value="cash">نقدي (افتراضي محلي)</option><option value="bank">تحويل مصرفي (افتراضي محلي)</option>';
    }
    return creditOpt + pms.map((m) =>
      `<option value="${esc(m.id)}" data-pm-code="${esc(m.code || '')}" data-pm-type="${esc(m.method_type || '')}">${esc(m.name_ar || m.code)}${Number(m.fee_percent || 0) > 0 ? ' (عمولة ' + Number(m.fee_percent) + '%)' : ''}</option>`
    ).join('');
  }


  // ==========================================================================
  // v8.3.0-P4: Shared ERP Skeleton Loader & Retryable Error State (Zero Inline JS)
  // ==========================================================================
  function renderErpLoadingSkeleton(container, title, rows) {
    const rowCount = Math.max(1, Math.min(12, Number(rows) || 5));
    const safeTitle = esc(title || 'جاري تحميل البيانات...');
    const rowHtml = Array.from({ length: rowCount }, () => '<div class="erp-skeleton-row"></div>').join('');
    const html = `
      <div class="card erp-skeleton-wrap" role="status" aria-busy="true" aria-label="${safeTitle}">
        <div class="erp-skeleton-header">
          <strong>${safeTitle}</strong>
          <span class="pill">جاري التحميل...</span>
        </div>
        <div class="erp-skeleton-kpis">
          <div class="erp-skeleton-kpi"></div>
          <div class="erp-skeleton-kpi"></div>
          <div class="erp-skeleton-kpi"></div>
          <div class="erp-skeleton-kpi"></div>
        </div>
        <div class="erp-skeleton-table">${rowHtml}</div>
      </div>
    `;
    if (container && typeof container.innerHTML === 'string') {
      container.innerHTML = html;
    }
    return html;
  }

  function renderErpErrorState(container, title, message, retryKey) {
    const safeTitle = esc(title || 'تعذر تحميل البيانات');
    const safeMsg = esc(message || 'حدث خطأ أثناء الاتصال بقاعدة البيانات.');
    const keyAttr = retryKey ? ` data-erp-retry="${esc(retryKey)}"` : '';
    const html = `
      <div class="erp-error-state" role="alert">
        <div>
          <strong>⚠ ${safeTitle}</strong>
          <div style="font-size:12px; opacity:0.9; margin-top:2px;">${safeMsg}</div>
        </div>
        <button type="button" class="btn-accent btn-sm"${keyAttr}>إعادة المحاولة</button>
      </div>
    `;
    if (container && typeof container.innerHTML === 'string') {
      container.innerHTML = html;
    }
    return html;
  }

  // ==========================================================================
  // 1. RENDER PURCHASES & SUPPLIERS TAB
  // ==========================================================================
  function renderPurchases(storeState, uiState) {
    ensureErpState(storeState);
    if (uiState && uiState.authMode === 'cloud' && uiState._tabLoading && uiState._tabLoading.purchases) {
      return renderErpLoadingSkeleton(null, 'جاري تحميل المشتريات والموردين...', 5);
    }
    const purTabErr = (uiState && uiState.authMode === 'cloud' && uiState._tabErrors && uiState._tabErrors.purchases)
      ? renderErpErrorState(null, 'تعذر تحميل بيانات المشتريات والموردين', uiState._tabErrors.purchases, 'purchases')
      : '';
    const sub = uiState.purchasesSub || 'invoices';
    const activeVars = (storeState.variants || []).filter((v) => v.is_active !== false);
    const suppliers = storeState.suppliers || [];
    const totalPayables = suppliers.reduce((s, x) => s + Number(x.balance || 0), 0);
    const totalPurchased = (storeState.purchaseInvoices || []).reduce((s, inv) => s + Number(inv.total_amount || 0), 0);

    const restockMatches = Array.isArray(uiState.restockedWaitlistMatches) ? uiState.restockedWaitlistMatches : [];
    const restockBannerHtml = restockMatches.length ? `
      <div id="purRestockWaitlistBanner" class="card stack" style="border-color:rgba(16,185,129,0.55); background:rgba(16,185,129,0.08); margin-bottom:12px;">
        <div class="row-between" style="flex-wrap:wrap; gap:8px;">
          <div>
            <strong style="color:var(--ok);">🔔 تنبيه قائمة الانتظار: ${restockMatches.length} عميلة تنتظر أصنافاً توفّرت للتو!</strong>
            <div style="font-size:12px; color:var(--muted); margin-top:2px;">تواصلي معهن عبر واتساب بضغطة واحدة قبل نفاد الكمية الجديدة.</div>
          </div>
          <button type="button" id="dismissPurRestockBanner" class="btn-ghost btn-sm">إخفاء</button>
        </div>
        <div class="stack" style="gap:6px;">
          ${restockMatches.slice(0, 8).map((m) => {
            const digits = String(m.customer_phone || '').replace(/\D/g, '');
            const intl = digits.startsWith('0') ? ('218' + digits.slice(1)) : (digits.startsWith('218') ? digits : ('218' + digits));
            const label = [m.product_name, m.size, m.color].filter(Boolean).join(' — ');
            const msg = `مرحباً ${m.customer_name || 'غاليتي'} 🌷، يسعدنا إبلاغكِ أن ${label} (${m.sku || ''}) توفّر الآن في المتجر بكمية محدودة (${m.stock_qty || 1} قطعة). هل ترغبين بحجزه لكِ؟`;
            const waUrl = `https://wa.me/${intl}?text=${encodeURIComponent(msg)}`;
            return `
              <div class="row-between" style="flex-wrap:wrap; gap:8px; padding:8px 10px; border-radius:10px; background:var(--surface2); border:1px solid var(--border);">
                <div style="font-size:12.5px;">
                  <strong>${escapeHtml(m.customer_name || 'عميلة منتظرة')}</strong>
                  <span class="mono" dir="ltr" style="color:var(--muted); margin-inline-start:6px;">${escapeHtml(m.customer_phone || '')}</span>
                  <span class="pill pill-accent" style="margin-inline-start:6px;">${escapeHtml(label || m.sku || 'صنف')}</span>
                  <span class="pill pill-ok mono" style="margin-inline-start:4px;">متوفر: ${Number(m.stock_qty || 0)}</span>
                </div>
                <div style="display:flex; gap:6px; align-items:center;">
                  <a href="${waUrl}" target="_blank" rel="noopener noreferrer" class="btn-accent btn-sm" style="text-decoration:none;">واتساب</a>
                  <button type="button" data-pur-wl-notified="${escapeHtml(m.id)}" class="btn-ghost btn-sm">تم الإبلاغ</button>
                </div>
              </div>
            `;
          }).join('')}
        </div>
      </div>
    ` : '';

    const subNav = purTabErr + restockBannerHtml + `
      <div style="display:flex; gap:6px; flex-wrap:wrap;">
        <button type="button" data-psub="invoices" class="${sub === 'invoices' ? 'btn-accent' : 'btn-ghost'} btn-sm">1. فواتير الشراء (IAS 2)</button>
        <button type="button" data-psub="landed" class="${sub === 'landed' ? 'btn-accent' : 'btn-ghost'} btn-sm">2. المصاريف التكميلية (IAS 2.11)</button>
        <button type="button" data-psub="advances" class="${sub === 'advances' ? 'btn-accent' : 'btn-ghost'} btn-sm">3. سلف الموردين (1150)</button>
        <button type="button" data-psub="returns" class="${sub === 'returns' ? 'btn-accent' : 'btn-ghost'} btn-sm">4. مردود مشتريات</button>
        <button type="button" data-psub="suppliers" class="${sub === 'suppliers' ? 'btn-accent' : 'btn-ghost'} btn-sm">5. الموردون وخصم التعجيل (4300)</button>
        <button type="button" data-psub="opening" class="${sub === 'opening' ? 'btn-accent' : 'btn-ghost'} btn-sm">6. القيد الافتتاحي الشامل</button>
      </div>
      <div class="grid-3">
        <div class="card kpi-card">
          <div class="kpi-label">إجمالي المشتريات المرحّلة</div>
          <div class="kpi-val mono">${fmt(totalPurchased)} <span style="font-size:12px">د.ل</span></div>
        </div>
        <div class="card kpi-card">
          <div class="kpi-label">ذمم الموردين المستحقة</div>
          <div class="kpi-val mono" style="color:${totalPayables > 0 ? 'var(--warn)' : 'var(--ok)'}">${fmt(totalPayables)} <span style="font-size:12px">د.ل</span></div>
        </div>
        <div class="card kpi-card">
          <div class="kpi-label">عدد الموردين المسجلين</div>
          <div class="kpi-val mono">${suppliers.length}</div>
        </div>
      </div>
    `;

    if (sub === 'landed') {
      const invoices = storeState.purchaseInvoices || [];
      const landedList = storeState.purchaseLandedCosts || [];
      return subNav + `
        <div class="card stack">
          <strong>تحميل مصاريف تكميلية لاحقة على فاتورة شراء (IAS 2.11 / IAS 2.34)</strong>
          <p style="margin:0; font-size:12px; color:var(--muted)">يوزّع الشحن والجمارك والتخليص على بنود الفاتورة؛ يُرسمل نصيب البضاعة المتبقية على المخزون (1200) ويحمّل نصيب المباع على COGS (5100).</p>
          <div class="grid-4">
            <div>
              <label class="field-label" for="lcInvSel">فاتورة الشراء</label>
              <select id="lcInvSel" class="inp">
                ${invoices.length ? invoices.map((i) => `<option value="${esc(i.id)}">${esc(i.invoice_number)} — ${fmt(i.total_amount)} د.ل</option>`).join('') : '<option value="">لا توجد فواتير</option>'}
              </select>
            </div>
            <div>
              <label class="field-label" for="lcCatSel">نوع المصروف التكميلي</label>
              <select id="lcCatSel" class="inp">
                <option value="freight">شحن دولي / محلي</option>
                <option value="customs">جمارك وضرائب استيراد</option>
                <option value="clearance">تخليص جمركي</option>
                <option value="insurance">تأمين شحن</option>
                <option value="other">مصاريف تكميلية أخرى</option>
              </select>
            </div>
            <div>
              <label class="field-label" for="lcAllocSel">أساس التوزيع</label>
              <select id="lcAllocSel" class="inp">
                <option value="value">حسب القيمة (Value)</option>
                <option value="quantity">حسب الكمية (Quantity)</option>
              </select>
            </div>
            <div>
              <label class="field-label" for="lcAmountInp">المبلغ (د.ل)</label>
              <input id="lcAmountInp" type="number" min="0.001" step="0.001" class="inp mono" placeholder="0.000" />
            </div>
          </div>
          <div class="grid-4">
            <div>
              <label class="field-label" for="lcPaySel">طريقة الدفع (ديناميكي)</label>
              <select id="lcPaySel" class="inp">${buildPaymentMethodOptionsHtml(storeState, 'show_in_purchases', true)}</select>
            </div>
            <div>
              <label class="field-label" for="lcTreasurySel">الخزينة (اختياري)</label>
              <select id="lcTreasurySel" class="inp">${buildTreasuryOptionsHtml(storeState, '', true)}</select>
            </div>
            <div>
              <label class="field-label" for="lcDateInp">التاريخ</label>
              <input id="lcDateInp" type="date" value="${todayIso()}" class="inp mono" />
            </div>
            <div>
              <label class="field-label" for="lcNotesInp">ملاحظات / مرجع</label>
              <input id="lcNotesInp" class="inp" placeholder="بوليصة شحن / بيان جمركي" />
            </div>
          </div>
          <div>
            <button type="button" id="postLandedCostBtn" class="btn-accent">ترحيل المصروف التكميلي (IAS 2.11)</button>
          </div>
        </div>
        <div class="card stack">
          <strong>سجل المصاريف التكميلية المرحّلة</strong>
          <div class="tbl-wrap">
            <table>
              <thead><tr><th>الرقم</th><th>التاريخ</th><th>النوع</th><th>الإجمالي</th><th>المرسمل (1200)</th><th>المحمّل COGS (5100)</th></tr></thead>
              <tbody>
                ${landedList.length ? landedList.map((lc) => `
                  <tr>
                    <td class="mono"><strong>${esc(lc.landed_cost_number || '')}</strong></td>
                    <td class="mono">${esc(lc.cost_date || '')}</td>
                    <td>${esc(lc.cost_category || '')}</td>
                    <td class="mono">${fmt(lc.total_cost)} د.ل</td>
                    <td class="mono">${fmt(lc.capitalized_total)} د.ل</td>
                    <td class="mono">${fmt(lc.cogs_expensed_total)} د.ل</td>
                  </tr>
                `).join('') : '<tr><td colspan="6" style="text-align:center;color:var(--muted);">لا توجد مصاريف تكميلية مسجلة بعد</td></tr>'}
              </tbody>
            </table>
          </div>
        </div>
      `;
    }

    if (sub === 'advances') {
      const advances = storeState.supplierAdvances || [];
      const openInvoices = (storeState.purchaseInvoices || []).filter((i) => Number(i.balance_due || 0) > 0);
      return subNav + `
        <div class="card stack">
          <strong>تسجيل سلفة مورد جديدة (GL 1150)</strong>
          <div class="grid-4">
            <div>
              <label class="field-label" for="advSupSel">المورد</label>
              <select id="advSupSel" class="inp">${suppliers.map((s) => `<option value="${esc(s.id)}">${esc(s.name)} (${esc(s.code)})</option>`).join('')}</select>
            </div>
            <div>
              <label class="field-label" for="advAmtInp">مبلغ السلفة (د.ل)</label>
              <input id="advAmtInp" type="number" min="0.001" step="0.001" class="inp mono" placeholder="0.000" />
            </div>
            <div>
              <label class="field-label" for="advPaySel">طريقة الدفع (ديناميكي)</label>
              <select id="advPaySel" class="inp">${buildPaymentMethodOptionsHtml(storeState, 'show_in_purchases', false)}</select>
            </div>
            <div>
              <label class="field-label" for="advTreasurySel">الخزينة (اختياري)</label>
              <select id="advTreasurySel" class="inp">${buildTreasuryOptionsHtml(storeState, '', true)}</select>
            </div>
          </div>
          <div class="grid-3">
            <div>
              <label class="field-label" for="advDateInp">تاريخ السلفة</label>
              <input id="advDateInp" type="date" value="${todayIso()}" class="inp mono" />
            </div>
            <div>
              <label class="field-label" for="advRefInp">رقم المرجع / الحوالة</label>
              <input id="advRefInp" class="inp mono" placeholder="REF-001" />
            </div>
            <div>
              <label class="field-label" for="advNoteInp">ملاحظة</label>
              <input id="advNoteInp" class="inp" placeholder="دفعة مقدمة على طلبية الموسم" />
            </div>
          </div>
          <div>
            <button type="button" id="recordSupAdvBtn" class="btn-accent">ترحيل سلفة المورد (1150)</button>
          </div>
        </div>

        <div class="card stack">
          <strong>تطبيق سلفة مورد على فاتورة شراء مفتوحة (1150 → 2110)</strong>
          <div class="grid-4">
            <div>
              <label class="field-label" for="appAdvSel">السلفة المفتوحة</label>
              <select id="appAdvSel" class="inp">
                ${advances.filter((a) => Number(a.remaining_amount || 0) > 0).map((a) => `<option value="${esc(a.id)}">${esc(a.advance_number)} — متبقي ${fmt(a.remaining_amount)} د.ل</option>`).join('') || '<option value="">لا توجد سلف مفتوحة</option>'}
              </select>
            </div>
            <div>
              <label class="field-label" for="appInvSel">الفاتورة المفتوحة</label>
              <select id="appInvSel" class="inp">
                ${openInvoices.map((i) => `<option value="${esc(i.id)}">${esc(i.invoice_number)} — متبقي ${fmt(i.balance_due)} د.ل</option>`).join('') || '<option value="">لا توجد فواتير مفتوحة</option>'}
              </select>
            </div>
            <div>
              <label class="field-label" for="appAdvAmtInp">المبلغ المطبق (د.ل)</label>
              <input id="appAdvAmtInp" type="number" min="0.001" step="0.001" class="inp mono" placeholder="0.000" />
            </div>
            <div style="display:flex; align-items:end;">
              <button type="button" id="applySupAdvBtn" class="btn-accent" style="width:100%;">تطبيق السلفة</button>
            </div>
          </div>
          <div class="tbl-wrap">
            <table>
              <thead><tr><th>رقم السلفة</th><th>التاريخ</th><th>المبلغ</th><th>المطبق</th><th>المتبقي (1150)</th><th>الحالة</th></tr></thead>
              <tbody>
                ${advances.length ? advances.map((a) => `
                  <tr>
                    <td class="mono"><strong>${esc(a.advance_number || '')}</strong></td>
                    <td class="mono">${esc(a.advance_date || '')}</td>
                    <td class="mono">${fmt(a.amount)} د.ل</td>
                    <td class="mono">${fmt(a.applied_amount)} د.ل</td>
                    <td class="mono"><strong>${fmt(a.remaining_amount)} د.ل</strong></td>
                    <td><span class="pill ${a.status === 'fully_applied' ? 'pill-ok' : 'pill-accent'}">${esc(a.status || 'open')}</span></td>
                  </tr>
                `).join('') : '<tr><td colspan="6" style="text-align:center;color:var(--muted);">لا توجد سلف موردين مسجلة</td></tr>'}
              </tbody>
            </table>
          </div>
        </div>
      `;
    }

    if (sub === 'returns') {
      return subNav + `
        <div class="card stack">
          <strong>تسجيل وترحيل مردود مشتريات لمورد (IAS 2)</strong>
          <p style="margin:0; font-size:12.5px; color:var(--muted)">يخصم الكمية المرتجعة من المخزون ويُنشئ قيداً عكسياً مقابل ذمم المورد أو الصندوق/المصرف.</p>
          <div class="grid-3">
            <div>
              <label class="field-label">المورد</label>
              <select id="prSupSel" class="inp">
                ${suppliers.map((s) => `<option value="${s.id}">${esc(s.name)} (${esc(s.code)})</option>`).join('')}
              </select>
            </div>
            <div>
              <label class="field-label">طريقة التسوية</label>
              <select id="prMethodSel" class="inp">
                <option value="credit">خصم من ذمم المورد (آجل)</option>
                <option value="cash">استرداد نقدي للصندوق</option>
                <option value="bank">استرداد للمصرف</option>
              </select>
            </div>
            <div>
              <label class="field-label">تاريخ المرتجع</label>
              <input id="prDateInp" type="date" value="${todayIso()}" class="inp mono" />
            </div>
          </div>
          <div class="grid-4">
            <div>
              <label class="field-label">الصنف المرتجع</label>
              <select id="prVarSel" class="inp">
                ${activeVars.map((v) => `<option value="${v.id}">${esc(v.sku)} — ${esc(v.label || v.sku)} (متاح: ${v.stock_qty})</option>`).join('')}
              </select>
            </div>
            <div>
              <label class="field-label">الكمية المرتجعة</label>
              <input id="prQtyInp" type="number" min="1" value="1" class="inp mono" />
            </div>
            <div>
              <label class="field-label">تكلفة الوحدة (د.ل)</label>
              <input id="prCostInp" type="number" min="0" step="0.001" value="150" class="inp mono" />
            </div>
            <div>
              <label class="field-label">السبب</label>
              <input id="prReasonInp" class="inp" placeholder="عيب تصنيع / غير مطابق" />
            </div>
          </div>
          <div>
            <button type="button" id="postPurRetBtn" class="btn-accent">ترحيل مردود المشتريات محاسبياً</button>
          </div>
        </div>
      `;
    }

    if (sub === 'suppliers') {
      return subNav + `
        <div class="card stack">
          <strong>إضافة مورد جديد</strong>
          <div class="grid-4">
            <input id="supNameInp" class="inp" placeholder="اسم المورد أو المصنع" />
            <input id="supCodeInp" class="inp mono" placeholder="الكود (مثال: SUP-002)" />
            <input id="supPhoneInp" class="inp mono" placeholder="رقم الهاتف" />
            <input id="supCityInp" class="inp" placeholder="المدينة (طرابلس، مصراتة...)" />
          </div>
          <div class="row-wrap">
            <input id="supTermsInp" type="number" min="0" value="30" class="inp mono" style="width:140px" placeholder="مهلة السداد (أيام)" />
            <button type="button" id="addSupplierBtn" class="btn-accent">+ حفظ المورد</button>
          </div>
        </div>

        <div class="card stack">
          <strong>سداد مورد مع خصم تعجيل الدفع (GL 4300) وطرق الدفع الديناميكية</strong>
          <div class="grid-4">
            <div>
              <label class="field-label" for="supPaySupSel">المورد</label>
              <select id="supPaySupSel" class="inp">${suppliers.map((s) => `<option value="${esc(s.id)}">${esc(s.name)} (رصيد: ${fmt(s.balance)} د.ل)</option>`).join('')}</select>
            </div>
            <div>
              <label class="field-label" for="supPayAmtInp">المبلغ المسدد (د.ل)</label>
              <input id="supPayAmtInp" type="number" min="0.001" step="0.001" class="inp mono" placeholder="0.000" />
            </div>
            <div>
              <label class="field-label" for="supPayDiscInp">خصم تعجيل الدفع (4300)</label>
              <input id="supPayDiscInp" type="number" min="0" step="0.001" value="0" class="inp mono" />
            </div>
            <div>
              <label class="field-label" for="supPayMethodSel">طريقة الدفع (ديناميكي)</label>
              <select id="supPayMethodSel" class="inp">${buildPaymentMethodOptionsHtml(storeState, 'show_in_purchases', false)}</select>
            </div>
          </div>
          <div class="grid-3">
            <div>
              <label class="field-label" for="supPayTreasurySel">الخزينة (اختياري)</label>
              <select id="supPayTreasurySel" class="inp">${buildTreasuryOptionsHtml(storeState, '', true)}</select>
            </div>
            <div>
              <label class="field-label" for="supPayDateInp">تاريخ السداد</label>
              <input id="supPayDateInp" type="date" value="${todayIso()}" class="inp mono" />
            </div>
            <div style="display:flex; align-items:end;">
              <button type="button" id="postSupPayV8Btn" class="btn-accent" style="width:100%;">ترحيل سداد المورد</button>
            </div>
          </div>
        </div>

        <div class="card stack">
          <strong>قائمة الموردين والأرصدة المستحقة</strong>
          <div class="tbl-wrap">
            <table>
              <thead>
                <tr><th>الكود</th><th>المورد</th><th>الهاتف والمدينة</th><th>المهلة</th><th>الرصيد المستحق</th><th>سداد</th></tr>
              </thead>
              <tbody>
                ${suppliers.map((s) => `
                  <tr>
                    <td class="mono">${esc(s.code)}</td>
                    <td><strong>${esc(s.name)}</strong></td>
                    <td style="font-size:12px; color:var(--muted)"><span class="mono">${esc(s.phone || '—')}</span> · ${esc(s.city || '—')}</td>
                    <td class="mono">${Number(s.payment_terms_days || 0)} يوم</td>
                    <td class="mono" style="font-weight:700; color:${Number(s.balance || 0) > 0 ? 'var(--warn)' : 'var(--ok)'}">${fmt(s.balance)} د.ل</td>
                    <td>
                      ${Number(s.balance || 0) > 0
                        ? `<button type="button" data-pay-sup="${s.id}" class="btn-accent btn-sm">سداد نقدي</button>`
                        : '<span class="pill pill-ok">خالصة ✓</span>'}
                    </td>
                  </tr>
                `).join('')}
              </tbody>
            </table>
          </div>
        </div>
      `;
    }

    if (sub === 'opening') {
      return subNav + `
        <div class="card stack">
          <strong>ترحيل الأرصدة الافتتاحية وبضاعة أول المدة (IAS 2)</strong>
          <p style="margin:0; font-size:12.5px; color:var(--muted)">يُنشئ قيداً افتتاحياً متوازناً (الصندوق + المصرف + المخزون مقابل رأس المال) ويحدّث المتوسط المرجح للتكلفة وكرت الصنف تلقائياً.</p>
          <div class="grid-3">
            <div>
              <label class="field-label">رصيد الصندوق الافتتاحي (د.ل)</label>
              <input id="openCashInp" type="number" min="0" step="0.001" value="0" class="inp mono" />
            </div>
            <div>
              <label class="field-label">رصيد المصرف الافتتاحي (د.ل)</label>
              <input id="openBankInp" type="number" min="0" step="0.001" value="0" class="inp mono" />
            </div>
            <div>
              <label class="field-label">تاريخ القيد الافتتاحي</label>
              <input id="openDateInp" type="date" value="${todayIso()}" class="inp mono" />
            </div>
          </div>
          <div class="grid-3">
            <div>
              <label class="field-label">الصنف (بضاعة أول المدة)</label>
              <select id="openVarSel" class="inp">
                ${activeVars.map((v) => `<option value="${v.id}">${esc(v.sku)} — ${esc(v.label || v.sku)} (حالي: ${v.stock_qty})</option>`).join('')}
              </select>
            </div>
            <div>
              <label class="field-label">الكمية الافتتاحية</label>
              <input id="openQtyInp" type="number" min="0" value="10" class="inp mono" />
            </div>
            <div>
              <label class="field-label">تكلفة القطعة (د.ل)</label>
              <input id="openCostInp" type="number" min="0" step="0.001" value="150" class="inp mono" />
            </div>
          </div>
          <div class="grid-3">
            <div>
              <label class="field-label" for="openTreasurySel">خزينة إضافية ديناميكية (اختياري)</label>
              <select id="openTreasurySel" class="inp">${buildTreasuryOptionsHtml(storeState, '', true)}</select>
            </div>
            <div>
              <label class="field-label" for="openTreasuryAmtInp">رصيد الخزينة الافتتاحي (د.ل)</label>
              <input id="openTreasuryAmtInp" type="number" min="0" step="0.001" value="0" class="inp mono" />
            </div>
            <div>
              <label class="field-label" for="openPpeNameInp">أصل ثابت افتتاحي (اختياري — IAS 16)</label>
              <input id="openPpeNameInp" class="inp" placeholder="مثال: تجهيزات وديكور البوتيك" />
            </div>
          </div>
          <div class="grid-3">
            <div>
              <label class="field-label" for="openPpeCostInp">تكلفة الأصل الافتتاحية (د.ل)</label>
              <input id="openPpeCostInp" type="number" min="0" step="0.001" value="0" class="inp mono" />
            </div>
            <div>
              <label class="field-label" for="openPpeAccumInp">مجمع الإهلاك الافتتاحي (1590)</label>
              <input id="openPpeAccumInp" type="number" min="0" step="0.001" value="0" class="inp mono" />
            </div>
            <div>
              <label class="field-label" for="openPpeLifeInp">العمر الإنتاجي (أشهر)</label>
              <input id="openPpeLifeInp" type="number" min="1" value="60" class="inp mono" />
            </div>
          </div>
          <div>
            <button type="button" id="postOpeningBtn" class="btn-accent">ترحيل القيد الافتتاحي الشامل</button>
          </div>
        </div>
      `;
    }

    // Default sub-tab: invoices (Multi-Line FX Purchase Builder)
    const draftLines = ensureDraftLines(uiState, activeVars);
    const currCode = uiState.purchaseDraftCurrency || 'LYD';
    const fxRate = currCode === 'LYD' ? 1 : Number(uiState.purchaseDraftFxRate || 6.15);
    const varMap = Object.fromEntries(activeVars.map((v) => [v.id, v]));
    const initPreview = computeLandedPreview(
      draftLines,
      currCode,
      fxRate,
      uiState.purchaseDraftFreight || 0,
      uiState.purchaseDraftDiscount || 0,
      varMap
    );

    return subNav + `
      <div class="card stack">
        <div class="row-between" style="flex-wrap:wrap; gap:8px;">
          <strong>منشئ فاتورة شراء متعددة البنود والعملات (FX → LYD · IAS 2.11)</strong>
          <button type="button" id="addPurLineBtn" class="btn-ghost btn-sm" style="min-height:44px">+ إضافة صنف</button>
        </div>

        <div class="grid-4">
          <div>
            <label class="field-label">المورد</label>
            <select id="purSupSel" class="inp">
              ${suppliers.map((s) => `<option value="${s.id}">${esc(s.name)} (${esc(s.code)})</option>`).join('')}
            </select>
          </div>
          <div>
            <label class="field-label">طريقة الدفع</label>
            <select id="purPaySel" class="inp">
              ${buildPaymentMethodOptionsHtml(storeState, 'show_in_purchases', true)}
            </select>
          </div>
          <div>
            <label class="field-label">عملة الفاتورة</label>
            <select id="purCurrSel" class="inp mono">
              ${Object.entries(FX_CURRENCIES).map(([k, info]) => `<option value="${k}"${currCode === k ? ' selected' : ''}>${esc(info.label)}</option>`).join('')}
            </select>
          </div>
          <div>
            <label class="field-label">سعر الصرف (مقابل 1 د.ل)</label>
            <input id="purFxRateInp" type="number" min="0.001" step="0.001" value="${currCode === 'LYD' ? '1.000' : Number(fxRate).toFixed(3)}" ${currCode === 'LYD' ? 'readonly' : ''} class="inp mono" />
          </div>
        </div>

        <div class="stack" id="purLinesWrap" style="gap:8px;">
          ${draftLines.map((ln, idx) => `
            <div class="pur-line-row" data-pur-line-idx="${idx}">
              <div class="pur-line-var">
                <label class="field-label">الصنف / المتغير #${idx + 1}</label>
                <select class="inp pur-line-var-sel" data-line-field="variant_id" data-idx="${idx}">
                  ${activeVars.map((v) => `<option value="${v.id}"${ln.variant_id === v.id ? ' selected' : ''}>${esc(v.sku)} — ${esc(v.label || v.sku)} (متوسط: ${fmt(v.moving_avg_cost)} د.ل)</option>`).join('')}
                </select>
              </div>
              <div>
                <label class="field-label">الكمية</label>
                <input type="number" min="1" step="1" value="${Number(ln.qty || 1)}" class="inp mono" data-line-field="qty" data-idx="${idx}" />
              </div>
              <div>
                <label class="field-label">تكلفة القطعة (${esc(currCode)})</label>
                <input type="number" min="0" step="0.001" value="${Number(ln.unit_cost || 0)}" class="inp mono" data-line-field="unit_cost" data-idx="${idx}" />
              </div>
              <button type="button" data-rm-pur-line="${idx}" class="btn-ghost btn-sm pur-line-rm" style="min-height:44px; color:var(--danger, #f87171)" title="حذف البند" ${draftLines.length <= 1 ? 'disabled' : ''}>×</button>
            </div>
          `).join('')}
        </div>

        <div class="grid-4">
          <div>
            <label class="field-label">شحن جوي/نقل (${esc(currCode)} — يُرسمل IAS 2.11)</label>
            <input id="purFreightInp" type="number" min="0" step="0.001" value="${Number(uiState.purchaseDraftFreight || 0)}" class="inp mono" />
          </div>
          <div>
            <label class="field-label">خصم المورد (${esc(currCode)})</label>
            <input id="purDiscInp" type="number" min="0" step="0.001" value="${Number(uiState.purchaseDraftDiscount || 0)}" class="inp mono" />
          </div>
          <div>
            <label class="field-label">دفعة الآن / تطبيق سلفة (1150)</label>
            <div style="display:flex; gap:6px;">
              <input id="purPaidNowInp" type="number" min="0" step="0.001" value="0" class="inp mono" title="دفعة الآن (د.ل)" style="flex:1; min-width:0;" />
              <input id="purApplyAdvInp" type="number" min="0" step="0.001" value="0" class="inp mono" title="تطبيق سلفة مورد (1150)" placeholder="سلفة" style="width:86px;" />
            </div>
          </div>
          <div>
            <label class="field-label">تاريخ الفاتورة / المرجع</label>
            <div style="display:flex; gap:6px;">
              <input id="purDateInp" type="date" value="${todayIso()}" class="inp mono" style="flex:1; min-width:0;" />
              <input id="purRefInp" class="inp mono" placeholder="مرجع" style="width:92px;" />
            </div>
          </div>
        </div>

        <div id="purLandedPreview" class="pur-landed-box">
          ${renderLandedPreviewHtml(initPreview)}
        </div>

        <div class="row-wrap">
          <button type="button" id="postPurchaseBtn" class="btn-accent" style="min-height:44px">ترحيل فاتورة الشراء وتحديث المخزون</button>
        </div>
      </div>

      <div class="card stack">
        <strong>سجل فواتير المشتريات المرحّلة</strong>
        ${storeState.purchaseInvoices.length ? `
          <div class="tbl-wrap">
            <table>
              <thead>
                <tr><th>رقم الفاتورة</th><th>التاريخ</th><th>المورد</th><th>الدفع / العملة</th><th>الإجمالي (د.ل)</th><th>المتبقي</th><th>إجراء</th></tr>
              </thead>
              <tbody>
                ${storeState.purchaseInvoices.map((inv) => {
                  const fxTag = inv.currency_code && inv.currency_code !== 'LYD'
                    ? `<div class="mono" style="font-size:10.5px; color:var(--accent)">${esc(inv.currency_code)} ${fmt(inv.foreign_total)} @ ${Number(inv.exchange_rate || 1).toFixed(3)}</div>`
                    : '';
                  return `
                  <tr>
                    <td class="mono" style="font-weight:700">${esc(inv.invoice_number)}</td>
                    <td class="mono" style="font-size:12px">${esc(inv.invoice_date)}</td>
                    <td>${esc(inv.supplier_name || '—')}</td>
                    <td style="font-size:12px">${esc(PAY_LABELS[inv.payment_method] || inv.payment_method)}${fxTag}</td>
                    <td class="mono" style="font-weight:700">${fmt(inv.total_amount)} د.ل</td>
                    <td class="mono" style="color:${Number(inv.balance_due) > 0 ? 'var(--warn)' : 'var(--ok)'}">${fmt(inv.balance_due)} د.ل</td>
                    <td>
                      ${Number(inv.balance_due) > 0
                        ? `<button type="button" data-settle-inv="${inv.id}" class="btn-ghost btn-sm" style="min-height:44px">سداد المتبقي</button>`
                        : '<span class="pill pill-ok">مسددة ✓</span>'}
                    </td>
                  </tr>
                `;
                }).join('')}
              </tbody>
            </table>
          </div>
        ` : '<div style="font-size:12.5px; color:var(--muted)">لا توجد فواتير شراء مسجلة بعد.</div>'}
      </div>
    `;
  }

  // ==========================================================================
  // 2. RENDER INVENTORY, STOCK CARD & PHYSICAL COUNT TAB
  // ==========================================================================
  function renderInventory(storeState, uiState) {
    ensureErpState(storeState);
    if (uiState && uiState.authMode === 'cloud' && uiState._tabLoading && uiState._tabLoading.inventory) {
      return renderErpLoadingSkeleton(null, 'جاري تحميل كرت الصنف وحركة المخزون...', 5);
    }
    const invTabErr = (uiState && uiState.authMode === 'cloud' && uiState._tabErrors && uiState._tabErrors.inventory)
      ? renderErpErrorState(null, 'تعذر تحميل حركة المخزون وكرت الصنف', uiState._tabErrors.inventory, 'inventory')
      : '';
    const sub = uiState.inventorySub || 'stockcard';
    const activeVars = (storeState.variants || []).filter((v) => v.is_active !== false);
    const filterVarId = uiState.stockCardVariantId || 'all';
    const totalUnits = activeVars.reduce((s, v) => s + Number(v.stock_qty || 0), 0);
    const totalVal = activeVars.reduce((s, v) => s + (Number(v.stock_qty || 0) * Number(v.moving_avg_cost || v.cost_price || 0)), 0);

    const subNav = `
      ${invTabErr}
      <div class="grid-3">
        <button type="button" data-isub="stockcard" class="${sub === 'stockcard' ? 'btn-accent' : 'btn-ghost'}">1. كرت الصنف وحركة المخزون (IAS 2)</button>
        <button type="button" data-isub="count" class="${sub === 'count' ? 'btn-accent' : 'btn-ghost'}">2. الجرد الفعلي وتسويات العجز والفائض</button>
        <button type="button" data-isub="nrv" class="${sub === 'nrv' ? 'btn-accent' : 'btn-ghost'}">3. هبوط المخزون (IAS 2.9 NRV)</button>
      </div>
      <div class="grid-3">
        <div class="card kpi-card">
          <div class="kpi-label">إجمالي القطع في المخزن</div>
          <div class="kpi-val mono">${totalUnits} <span style="font-size:12px">قطعة</span></div>
        </div>
        <div class="card kpi-card">
          <div class="kpi-label">قيمة المخزون الدفترية (IAS 2)</div>
          <div class="kpi-val mono" style="color:var(--accent)">${fmt(totalVal)} <span style="font-size:12px">د.ل</span></div>
        </div>
        <div class="card kpi-card">
          <div class="kpi-label">حركات المخزون المسجلة</div>
          <div class="kpi-val mono">${(storeState.stockMovements || []).length}</div>
        </div>
      </div>
    `;

    if (sub === 'nrv') {
      const nrvList = storeState.nrvWritedowns || [];
      return subNav + `
        <div class="card stack">
          <strong>تسجيل هبوط قيمة المخزون إلى صافي القيمة القابلة للتحقق (IAS 2.9 NRV)</strong>
          <p style="margin:0; font-size:12px; color:var(--muted)">يخفض متوسط التكلفة المرجح دون تغيير الكمية (qty_delta = 0) ويرحّل قيداً: مدين 5110 خسائر هبوط المخزون / دائن 1200 المخزون.</p>
          <div class="grid-4">
            <div>
              <label class="field-label" for="nrvVarSel">الصنف / المتغير</label>
              <select id="nrvVarSel" class="inp">
                ${activeVars.map((v) => `<option value="${esc(v.id)}">${esc(v.sku)} — ${esc(v.label || v.sku)} (متوسط: ${fmt(v.moving_avg_cost, 3)} د.ل · كمية: ${v.stock_qty})</option>`).join('')}
              </select>
            </div>
            <div>
              <label class="field-label" for="nrvNewCostInp">التكلفة الجديدة NRV (د.ل)</label>
              <input id="nrvNewCostInp" type="number" min="0" step="0.001" class="inp mono" placeholder="0.000" />
            </div>
            <div>
              <label class="field-label" for="nrvDateInp">تاريخ الهبوط</label>
              <input id="nrvDateInp" type="date" value="${todayIso()}" class="inp mono" />
            </div>
            <div>
              <label class="field-label" for="nrvReasonInp">السبب</label>
              <input id="nrvReasonInp" class="inp" placeholder="نهاية موسم / تصفية بضاعة" />
            </div>
          </div>
          <div>
            <button type="button" id="postNrvBtn" class="btn-accent">اعتماد وترحيل هبوط المخزون (NRV)</button>
          </div>
        </div>
        <div class="card stack">
          <strong>سجل تسويات هبوط المخزون (IAS 2.9)</strong>
          <div class="tbl-wrap">
            <table>
              <thead><tr><th>الرقم</th><th>التاريخ</th><th>الكمية</th><th>التكلفة القديمة → الجديدة</th><th>مبلغ الهبوط (5110)</th><th>السبب</th></tr></thead>
              <tbody>
                ${nrvList.length ? nrvList.map((w) => `
                  <tr>
                    <td class="mono"><strong>${esc(w.writedown_number || '')}</strong></td>
                    <td class="mono">${esc(w.writedown_date || '')}</td>
                    <td class="mono">${Number(w.qty_on_hand || 0)}</td>
                    <td class="mono">${fmt(w.old_unit_cost)} → ${fmt(w.new_nrv_unit_cost)} د.ل</td>
                    <td class="mono"><strong>${fmt(w.writedown_amount)} د.ل</strong></td>
                    <td>${esc(w.reason || '—')}</td>
                  </tr>
                `).join('') : '<tr><td colspan="6" style="text-align:center;color:var(--muted);">لا توجد عمليات هبوط مخزون مسجلة</td></tr>'}
              </tbody>
            </table>
          </div>
        </div>
      `;
    }

    if (sub === 'count') {
      const selectedId = uiState.countVariantId || (activeVars[0] ? activeVars[0].id : '');
      const selVar = activeVars.find((v) => v.id === selectedId) || activeVars[0];
      return subNav + `
        <div class="card stack">
          <strong>تسجيل جرد فعلي وتسوية الفروقات (عجز / فائض)</strong>
          <div class="grid-3">
            <div>
              <label class="field-label">الصنف المجرود</label>
              <select id="cntVarSel" class="inp">
                ${activeVars.map((v) => `<option value="${v.id}" ${selVar && v.id === selVar.id ? 'selected' : ''}>${esc(v.sku)} — ${esc(v.label || v.sku)} (الرصيد الدفتري: ${v.stock_qty})</option>`).join('')}
              </select>
            </div>
            <div>
              <label class="field-label">الكمية المجرودة فعلياً</label>
              <input id="cntQtyInp" type="number" min="0" value="${selVar ? selVar.stock_qty : 0}" class="inp mono" />
            </div>
            <div>
              <label class="field-label">سبب التسوية</label>
              <input id="cntReasonInp" class="inp" placeholder="جرد نهاية الشهر / قطعة تالفة..." />
            </div>
          </div>
          ${selVar ? `
            <div class="s2 row-between" style="font-size:12.5px">
              <span>الرصيد الدفتري الحالي: <strong class="mono">${selVar.stock_qty}</strong> قطعة</span>
              <span>متوسط التكلفة (IAS 2): <strong class="mono">${fmt(selVar.moving_avg_cost, 4)} د.ل</strong></span>
            </div>
          ` : ''}
          <div>
            <button type="button" id="postAdjBtn" class="btn-accent">اعتماد وترحيل تسوية الجرد</button>
          </div>
        </div>

        <div class="card stack">
          <strong>سجل تسويات الجرد المرحّلة</strong>
          ${storeState.inventoryAdjustments.length ? `
            <div class="tbl-wrap">
              <table>
                <thead>
                  <tr><th>رقم التسوية</th><th>التاريخ</th><th>الصنف</th><th>دفتري → فعلي</th><th>الفرق</th><th>الأثر المالي</th><th>السبب</th></tr>
                </thead>
                <tbody>
                  ${storeState.inventoryAdjustments.map((a) => `
                    <tr>
                      <td class="mono" style="font-weight:700">${esc(a.adjustment_number)}</td>
                      <td class="mono" style="font-size:12px">${esc(a.adjustment_date)}</td>
                      <td class="mono">${esc(a.sku)}</td>
                      <td class="mono">${a.system_qty} ← ${a.counted_qty}</td>
                      <td class="mono" style="font-weight:700; color:${a.qty_delta < 0 ? 'var(--danger)' : 'var(--ok)'}">${a.qty_delta > 0 ? '+' : ''}${a.qty_delta}</td>
                      <td class="mono">${fmt(a.total_cost)} د.ل</td>
                      <td style="font-size:12px; color:var(--muted)">${esc(a.reason || '—')}</td>
                    </tr>
                  `).join('')}
                </tbody>
              </table>
            </div>
          ` : '<div style="font-size:12.5px; color:var(--muted)">لا توجد تسويات جرد مسجلة بعد.</div>'}
        </div>
      `;
    }

    // Default sub-tab: Stock Card (كرت الصنف) + Dead-Stock Widget + Mobile Movement Cards
    const varMap = Object.fromEntries((storeState.variants || []).map((v) => [v.id, v]));
    const moves = (storeState.stockMovements || []).filter((m) => filterVarId === 'all' || m.variant_id === filterVarId);
    const deadStock = computeDeadStock(storeState, 30);

    return subNav + `
      <div class="card stack" id="deadStockWidget">
        <div class="row-between" style="flex-wrap:wrap; gap:8px;">
          <div>
            <strong>تنبيه المخزون الراكد (+30 يوماً بدون بيع)</strong>
            <div style="font-size:11.5px; color:var(--muted)">أصناف متوفرة في المخزن ولم تسجّل أي حركة بيع خلال آخر 30 يوماً</div>
          </div>
          <div style="display:flex; gap:8px; flex-wrap:wrap; align-items:center;">
            <span class="pill ${deadStock.items.length ? 'pill-warn' : 'pill-ok'} mono">${deadStock.items.length} صنف راكد</span>
            <span class="pill pill-accent mono" id="deadStockCapBadge">رأس مال مجمد: ${fmt(deadStock.totalLocked)} د.ل</span>
          </div>
        </div>
        ${deadStock.items.length ? `
          <div class="stack" style="gap:6px;">
            ${deadStock.items.slice(0, 6).map((d) => `
              <div class="dead-stock-row">
                <div>
                  <strong class="mono">${esc(d.sku)}</strong> — ${esc(d.label)}
                  <div style="font-size:11px; color:var(--muted)">${d.never_sold ? 'لم يُبع بعد' : 'آخر بيع قبل'} · <strong class="mono">${d.days_unsold}</strong> يوماً</div>
                </div>
                <div style="text-align:left;">
                  <div class="mono" style="font-weight:700; color:var(--warn)">${fmt(d.locked_capital)} د.ل</div>
                  <div style="font-size:11px; color:var(--muted)">الرصيد: <span class="mono">${d.stock_qty}</span> قطعة</div>
                </div>
              </div>
            `).join('')}
          </div>
        ` : '<div style="font-size:12.5px; color:var(--ok)">ممتاز — لا يوجد مخزون راكد لأكثر من 30 يوماً حالياً.</div>'}
      </div>

      <div class="card stack">
        <div class="row-between" style="flex-wrap:wrap; gap:8px;">
          <strong>كرت الصنف — حركات المخزون بالتكلفة المتوسطة</strong>
          <select id="scFilterSel" class="inp" style="max-width:280px">
            <option value="all" ${filterVarId === 'all' ? 'selected' : ''}>كل الأصناف (${activeVars.length})</option>
            ${activeVars.map((v) => `<option value="${v.id}" ${filterVarId === v.id ? 'selected' : ''}>${esc(v.sku)} — ${esc(v.label || v.sku)}</option>`).join('')}
          </select>
        </div>
        ${moves.length ? `
          <div class="tbl-wrap inv-moves-desktop">
            <table>
              <thead>
                <tr><th>التاريخ</th><th>الصنف</th><th>الحركة</th><th>التغير</th><th>الرصيد بعد</th><th>تكلفة الوحدة</th><th>متوسط بعد</th><th>ملاحظة</th></tr>
              </thead>
              <tbody>
                ${moves.slice(0, 80).map((m) => {
                  const v = varMap[m.variant_id];
                  const meta = MOVE_LABELS[m.movement_type] || { text: m.movement_type, cls: 'pill-accent' };
                  const delta = Number(m.qty_delta || 0);
                  return `
                    <tr>
                      <td class="mono" style="font-size:11.5px">${esc(String(m.created_at || '').slice(0, 10) || todayIso())}</td>
                      <td class="mono">${esc(v ? v.sku : m.variant_id)}</td>
                      <td><span class="pill ${meta.cls}">${meta.text}</span></td>
                      <td class="mono" style="font-weight:700; color:${delta >= 0 ? 'var(--ok)' : 'var(--danger)'}">${delta > 0 ? '+' : ''}${delta}</td>
                      <td class="mono">${m.balance_after}</td>
                      <td class="mono">${fmt(m.unit_cost || (v ? v.moving_avg_cost : 0), 3)} د.ل</td>
                      <td class="mono">${fmt(m.avg_cost_after || (v ? v.moving_avg_cost : 0), 3)} د.ل</td>
                      <td style="font-size:12px; color:var(--muted)">${esc(m.note || '—')}</td>
                    </tr>
                  `;
                }).join('')}
              </tbody>
            </table>
          </div>
          <div class="inv-moves-mobile" id="invMovesMobileList">
            ${moves.slice(0, 40).map((m) => {
              const v = varMap[m.variant_id];
              const meta = MOVE_LABELS[m.movement_type] || { text: m.movement_type, cls: 'pill-accent' };
              const delta = Number(m.qty_delta || 0);
              return `
                <div class="inv-move-card">
                  <div class="row-between">
                    <strong class="mono">${esc(v ? v.sku : m.variant_id)}</strong>
                    <span class="pill ${meta.cls}">${meta.text}</span>
                  </div>
                  <div class="row-between" style="font-size:12px;">
                    <span>التغير: <strong class="mono" style="color:${delta >= 0 ? 'var(--ok)' : 'var(--danger)'}">${delta > 0 ? '+' : ''}${delta}</strong> (الرصيد: <span class="mono">${m.balance_after}</span>)</span>
                    <span class="mono" style="color:var(--muted)">${esc(String(m.created_at || '').slice(0, 10) || todayIso())}</span>
                  </div>
                  <div class="row-between" style="font-size:11.5px; color:var(--muted);">
                    <span>تكلفة: <strong class="mono">${fmt(m.unit_cost || (v ? v.moving_avg_cost : 0), 3)} د.ل</strong></span>
                    <span>متوسط بعد: <strong class="mono">${fmt(m.avg_cost_after || (v ? v.moving_avg_cost : 0), 3)} د.ل</strong></span>
                  </div>
                  ${m.note ? `<div style="font-size:11.5px; color:var(--muted)">${esc(m.note)}</div>` : ''}
                </div>
              `;
            }).join('')}
          </div>
        ` : '<div style="font-size:12.5px; color:var(--muted)">لا توجد حركات مخزون مسجلة بعد.</div>'}
      </div>
    `;
  }

  // ==========================================================================
  // 3. BIND EVENTS FOR PURCHASES & INVENTORY TABS
  // ==========================================================================
  // ==========================================================================
  // 3. RENDER TREASURIES, PAYMENT METHODS, CLEARING, PPE (IAS 16) & ACCRUED OPEX
  // ==========================================================================
  function renderTreasuries(storeState, uiState) {
    ensureErpState(storeState);
    if (uiState && (uiState.role === 'cashier' || (uiState.authMode === 'cloud' && uiState.role && !canAccessFinancialOps(uiState.role)))) {
      return '<div class="card"><strong style="color:var(--danger);">غير مصرح بالوصول — هذه الشاشة مخصصة للمالك والمدير فقط.</strong></div>';
    }
    if (uiState && uiState.authMode === 'cloud' && uiState._tabLoading && uiState._tabLoading.treasuries) {
      return renderErpLoadingSkeleton(null, 'جاري تحميل الخزائن وطرق الدفع والأصول الثابتة...', 5);
    }
    const trTabErr = (uiState && uiState.authMode === 'cloud' && uiState._tabErrors && uiState._tabErrors.treasuries)
      ? renderErpErrorState(null, 'تعذر تحميل بيانات الخزائن والأصول', uiState._tabErrors.treasuries, 'treasuries')
      : '';
    const sub = (uiState && uiState.treasuriesSub) || 'treasuries';
    const treasuries = storeState.treasuries || [];
    const methods = storeState.paymentMethods || [];
    const transfers = storeState.treasuryTransfers || [];
    const assets = storeState.fixedAssets || [];
    const expenses = storeState.expenses || [];
    const accruedOpen = expenses.filter((e) => e.is_accrued && Number(e.balance_due || 0) > 0);
    const nowYear = new Date().getFullYear();
    const nowMonth = new Date().getMonth() + 1;

    const subNav = `
      ${trTabErr}
      <div style="display:flex; gap:6px; flex-wrap:wrap;">
        <button type="button" data-tsub="treasuries" class="${sub === 'treasuries' ? 'btn-accent' : 'btn-ghost'} btn-sm">1. الخزائن والصناديق</button>
        <button type="button" data-tsub="methods" class="${sub === 'methods' ? 'btn-accent' : 'btn-ghost'} btn-sm">2. طرق الدفع والعمولات</button>
        <button type="button" data-tsub="transfers" class="${sub === 'transfers' ? 'btn-accent' : 'btn-ghost'} btn-sm">3. التحويلات وتسوية المقاصة (1129)</button>
        <button type="button" data-tsub="ppe" class="${sub === 'ppe' ? 'btn-accent' : 'btn-ghost'} btn-sm">4. الأصول الثابتة والإهلاك (IAS 16)</button>
        <button type="button" data-tsub="expenses" class="${sub === 'expenses' ? 'btn-accent' : 'btn-ghost'} btn-sm">5. المصاريف التشغيلية والمستحقة (2130)</button>
      </div>
    `;

    if (sub === 'methods') {
      return subNav + `
        <div class="card stack">
          <strong>إضافة / تحديث طريقة دفع ديناميكية (Zero-Hardcoding)</strong>
          <div class="grid-4">
            <div><label class="field-label" for="pmCodeInp">الكود</label><input id="pmCodeInp" class="inp mono" placeholder="YUSRPAY" /></div>
            <div><label class="field-label" for="pmNameArInp">الاسم بالعربية</label><input id="pmNameArInp" class="inp" placeholder="يسر باي / بطاقة تداول" /></div>
            <div>
              <label class="field-label" for="pmTypeSel">النوع</label>
              <select id="pmTypeSel" class="inp">
                <option value="cash">نقدي (Cash)</option>
                <option value="bank">تحويل مصرفي (Bank)</option>
                <option value="card">بطاقة مصرفية (Card)</option>
                <option value="wallet">محفظة / بوابة دفع (Wallet)</option>
                <option value="cod">الدفع عند الاستلام (COD)</option>
                <option value="credit">آجل / ذمم (Credit)</option>
              </select>
            </div>
            <div>
              <label class="field-label" for="pmTreasurySel">الخزينة المرتبطة</label>
              <select id="pmTreasurySel" class="inp">${buildTreasuryOptionsHtml(storeState, '', true)}</select>
            </div>
          </div>
          <div class="grid-4">
            <div><label class="field-label" for="pmFeePctInp">نسبة العمولة % (GL 5250)</label><input id="pmFeePctInp" type="number" min="0" max="100" step="0.001" value="0" class="inp mono" /></div>
            <div><label class="field-label" for="pmFeeMinInp">الحد الأدنى للعمولة (د.ل)</label><input id="pmFeeMinInp" type="number" min="0" step="0.001" value="0" class="inp mono" /></div>
            <div><label class="field-label" for="pmFeeMaxInp">الحد الأقصى للعمولة (اختياري)</label><input id="pmFeeMaxInp" type="number" min="0" step="0.001" class="inp mono" placeholder="بدون حد" /></div>
            <div style="display:flex; align-items:end; gap:10px; flex-wrap:wrap;">
              <label style="font-size:12px;"><input id="pmClearingChk" type="checkbox" /> استخدام حساب مقاصة (1129)</label>
              <label style="font-size:12px;"><input id="pmStorefrontChk" type="checkbox" /> إظهار بالمتجر</label>
            </div>
          </div>
          <div>
            <button type="button" id="upsertPmBtn" class="btn-accent">حفظ طريقة الدفع</button>
          </div>
        </div>
        <div class="card stack">
          <strong>طرق الدفع المسجلة (${methods.length})</strong>
          <div class="tbl-wrap">
            <table>
              <thead><tr><th>الكود</th><th>الاسم</th><th>النوع</th><th>المقاصة (1129)</th><th>العمولة %</th><th>نطاق الظهور</th><th>الحالة</th></tr></thead>
              <tbody>
                ${methods.length ? methods.map((m) => `
                  <tr>
                    <td class="mono"><strong>${esc(m.code || '')}</strong></td>
                    <td>${esc(m.name_ar || m.name_en || '')}</td>
                    <td><span class="pill pill-accent">${esc(m.method_type || '')}</span></td>
                    <td>${m.use_clearing_account ? '<span class="pill pill-warn">1129 مقاصة</span>' : 'مباشر'}</td>
                    <td class="mono">${Number(m.fee_percent || 0).toFixed(2)}%</td>
                    <td style="font-size:11.5px;">${[m.show_in_pos ? 'POS' : '', m.show_in_storefront ? 'المتجر' : '', m.show_in_purchases ? 'مشتريات' : '', m.show_in_expenses ? 'مصاريف' : ''].filter(Boolean).join(' · ')}</td>
                    <td><span class="pill ${m.is_active !== false ? 'pill-ok' : 'pill-danger'}">${m.is_active !== false ? 'نشط' : 'معطل'}</span></td>
                  </tr>
                `).join('') : '<tr><td colspan="7" style="text-align:center;color:var(--muted);">لا توجد طرق دفع مسجلة بعد</td></tr>'}
              </tbody>
            </table>
          </div>
        </div>
      `;
    }

    if (sub === 'transfers') {
      return subNav + `
        <div class="card stack">
          <strong>تحويل سيولة بين الخزائن (Internal Transfer / Sweep)</strong>
          <div class="grid-4">
            <div><label class="field-label" for="trFromSel">من خزينة</label><select id="trFromSel" class="inp">${buildTreasuryOptionsHtml(storeState, '', false)}</select></div>
            <div><label class="field-label" for="trToSel">إلى خزينة</label><select id="trToSel" class="inp">${buildTreasuryOptionsHtml(storeState, '', false)}</select></div>
            <div><label class="field-label" for="trAmtInp">المبلغ (د.ل)</label><input id="trAmtInp" type="number" min="0.001" step="0.001" class="inp mono" placeholder="0.000" /></div>
            <div><label class="field-label" for="trDateInp">التاريخ</label><input id="trDateInp" type="date" value="${todayIso()}" class="inp mono" /></div>
          </div>
          <div class="grid-3">
            <div><label class="field-label" for="trRecvInp">اسم المستلم</label><input id="trRecvInp" class="inp" placeholder="اسم أمين الصندوق" /></div>
            <div><label class="field-label" for="trRefInp">رقم المرجع</label><input id="trRefInp" class="inp mono" placeholder="TRF-001" /></div>
            <div style="display:flex; align-items:end;"><button type="button" id="postTrTransferBtn" class="btn-accent" style="width:100%;">ترحيل التحويل</button></div>
          </div>
        </div>

        <div class="card stack">
          <strong>تسوية حساب المقاصة (GL 1129 → خزينة/مصرف)</strong>
          <div class="grid-4">
            <div><label class="field-label" for="clrTargetSel">الخزينة/المصرف المستلم</label><select id="clrTargetSel" class="inp">${buildTreasuryOptionsHtml(storeState, '', false)}</select></div>
            <div><label class="field-label" for="clrAmtInp">المبلغ المسوّى (د.ل)</label><input id="clrAmtInp" type="number" min="0.001" step="0.001" class="inp mono" placeholder="0.000" /></div>
            <div><label class="field-label" for="clrDateInp">تاريخ التسوية</label><input id="clrDateInp" type="date" value="${todayIso()}" class="inp mono" /></div>
            <div><label class="field-label" for="clrRefInp">مرجع التسوية</label><input id="clrRefInp" class="inp mono" placeholder="BATCH-001" /></div>
          </div>
          <div><button type="button" id="settleClearingBtn" class="btn-accent">تسوية المقاصة (1129 → المصرف)</button></div>
        </div>

        <div class="card stack">
          <strong>سجل التحويلات بين الخزائن</strong>
          <div class="tbl-wrap">
            <table>
              <thead><tr><th>الرقم</th><th>التاريخ</th><th>النوع</th><th>المبلغ</th><th>المستلم / المرجع</th></tr></thead>
              <tbody>
                ${transfers.length ? transfers.map((t) => `
                  <tr>
                    <td class="mono"><strong>${esc(t.transfer_number || '')}</strong></td>
                    <td class="mono">${esc(t.transfer_date || '')}</td>
                    <td>${esc(t.transfer_type || '')}</td>
                    <td class="mono"><strong>${fmt(t.amount)} د.ل</strong></td>
                    <td>${esc(t.received_by_name || '')} ${esc(t.reference_no || '')}</td>
                  </tr>
                `).join('') : '<tr><td colspan="5" style="text-align:center;color:var(--muted);">لا توجد تحويلات مسجلة</td></tr>'}
              </tbody>
            </table>
          </div>
        </div>
      `;
    }

    if (sub === 'ppe') {
      const activeAssets = assets.filter((a) => a.status === 'active');
      return subNav + `
        <div class="card stack">
          <strong>تسجيل أصل ثابت جديد (IAS 16 — GL 1510)</strong>
          <div class="grid-4">
            <div><label class="field-label" for="ppeNameInp">اسم الأصل</label><input id="ppeNameInp" class="inp" placeholder="أرفف عرض / جهاز كاشير" /></div>
            <div>
              <label class="field-label" for="ppeCatSel">التصنيف</label>
              <select id="ppeCatSel" class="inp">
                <option value="equipment">أجهزة ومعدات</option>
                <option value="furniture">أثاث وديكور</option>
                <option value="it">أنظمة وحاسوب</option>
                <option value="vehicle">مركبات</option>
              </select>
            </div>
            <div><label class="field-label" for="ppeCostInp">تكلفة الاقتناء (د.ل)</label><input id="ppeCostInp" type="number" min="0.001" step="0.001" class="inp mono" placeholder="0.000" /></div>
            <div><label class="field-label" for="ppeSalvageInp">القيمة التخريدية (د.ل)</label><input id="ppeSalvageInp" type="number" min="0" step="0.001" value="0" class="inp mono" /></div>
          </div>
          <div class="grid-4">
            <div><label class="field-label" for="ppeLifeInp">العمر الإنتاجي (أشهر)</label><input id="ppeLifeInp" type="number" min="1" value="60" class="inp mono" /></div>
            <div><label class="field-label" for="ppeDateInp">تاريخ الاقتناء</label><input id="ppeDateInp" type="date" value="${todayIso()}" class="inp mono" /></div>
            <div><label class="field-label" for="ppePaySel">طريقة الدفع (ديناميكي)</label><select id="ppePaySel" class="inp">${buildPaymentMethodOptionsHtml(storeState, 'show_in_purchases', true)}</select></div>
            <div><label class="field-label" for="ppeTreasurySel">الخزينة (اختياري)</label><select id="ppeTreasurySel" class="inp">${buildTreasuryOptionsHtml(storeState, '', true)}</select></div>
          </div>
          <div><button type="button" id="registerPpeBtn" class="btn-accent">تسجيل وترحيل الأصل الثابت</button></div>
        </div>

        <div class="card stack">
          <strong>تشغيل الإهلاك الشهري (القسط الثابت — DR 5280 / CR 1590)</strong>
          <div class="grid-4">
            <div><label class="field-label" for="deprYearInp">السنة</label><input id="deprYearInp" type="number" min="2020" max="2100" value="${nowYear}" class="inp mono" /></div>
            <div><label class="field-label" for="deprMonthInp">الشهر (1-12)</label><input id="deprMonthInp" type="number" min="1" max="12" value="${nowMonth}" class="inp mono" /></div>
            <div><label class="field-label" for="deprDateInp">تاريخ القيد</label><input id="deprDateInp" type="date" value="${todayIso()}" class="inp mono" /></div>
            <div style="display:flex; align-items:end;"><button type="button" id="postDeprBtn" class="btn-accent" style="width:100%;">ترحيل الإهلاك الشهري</button></div>
          </div>
        </div>

        <div class="card stack">
          <strong>استبعاد / بيع أصل ثابت (4310 ربح / 5295 خسارة)</strong>
          <div class="grid-4">
            <div>
              <label class="field-label" for="dispAssetSel">الأصل النشط</label>
              <select id="dispAssetSel" class="inp">
                ${activeAssets.length ? activeAssets.map((a) => `<option value="${esc(a.id)}">${esc(a.asset_code)} — ${esc(a.name_ar)} (NBV: ${fmt(a.net_book_value)} د.ل)</option>`).join('') : '<option value="">لا توجد أصول نشطة</option>'}
              </select>
            </div>
            <div><label class="field-label" for="dispProceedsInp">متحصلات البيع (د.ل)</label><input id="dispProceedsInp" type="number" min="0" step="0.001" value="0" class="inp mono" /></div>
            <div><label class="field-label" for="dispPaySel">طريقة التحصيل (ديناميكي)</label><select id="dispPaySel" class="inp">${buildPaymentMethodOptionsHtml(storeState, 'show_in_settlements', false)}</select></div>
            <div style="display:flex; align-items:end;"><button type="button" id="disposePpeBtn" class="btn-ghost" style="width:100%; color:var(--danger);">استبعاد الأصل</button></div>
          </div>
          <div class="tbl-wrap">
            <table>
              <thead><tr><th>الكود</th><th>الأصل</th><th>التكلفة (1510)</th><th>مجمع الإهلاك (1590)</th><th>صافي القيمة الدفترية</th><th>الحالة</th></tr></thead>
              <tbody>
                ${assets.length ? assets.map((a) => `
                  <tr>
                    <td class="mono"><strong>${esc(a.asset_code || '')}</strong></td>
                    <td>${esc(a.name_ar || '')}</td>
                    <td class="mono">${fmt(a.acquisition_cost)} د.ل</td>
                    <td class="mono">${fmt(a.accumulated_depreciation)} د.ل</td>
                    <td class="mono"><strong>${fmt(a.net_book_value)} د.ل</strong></td>
                    <td><span class="pill ${a.status === 'active' ? 'pill-ok' : 'pill-warn'}">${esc(a.status || '')}</span></td>
                  </tr>
                `).join('') : '<tr><td colspan="6" style="text-align:center;color:var(--muted);">لا توجد أصول ثابتة مسجلة</td></tr>'}
              </tbody>
            </table>
          </div>
        </div>
      `;
    }

    if (sub === 'expenses') {
      return subNav + `
        <div class="card stack">
          <strong>تسجيل مصروف تشغيلي ديناميكي أو مستحق (GL 2130)</strong>
          <div class="grid-4">
            <div><label class="field-label" for="opexCatInp">بند المصروف</label><input id="opexCatInp" class="inp" placeholder="إيجار المحل / كهرباء / إعلانات" /></div>
            <div><label class="field-label" for="opexAmtInp">المبلغ (د.ل)</label><input id="opexAmtInp" type="number" min="0.001" step="0.001" class="inp mono" placeholder="0.000" /></div>
            <div>
              <label class="field-label" for="opexAccKeySel">حساب المصروف</label>
              <select id="opexAccKeySel" class="inp">
                <option value="OPEX_GENERAL">مصاريف تشغيلية عامة (5290)</option>
                <option value="OPEX_MARKETING">مصاريف تسويق وإعلانات (5220)</option>
                <option value="OPEX_PACKAGING">مصاريف تغليف وشحن (5210)</option>
              </select>
            </div>
            <div><label class="field-label" for="opexDateInp">التاريخ</label><input id="opexDateInp" type="date" value="${todayIso()}" class="inp mono" /></div>
          </div>
          <div class="grid-4">
            <div><label class="field-label" for="opexPaySel">طريقة الدفع (ديناميكي)</label><select id="opexPaySel" class="inp">${buildPaymentMethodOptionsHtml(storeState, 'show_in_expenses', false)}</select></div>
            <div><label class="field-label" for="opexTreasurySel">الخزينة (اختياري)</label><select id="opexTreasurySel" class="inp">${buildTreasuryOptionsHtml(storeState, '', true)}</select></div>
            <div><label class="field-label" for="opexVendorInp">الجهة / المورد</label><input id="opexVendorInp" class="inp" placeholder="شركة الكهرباء / المالك" /></div>
            <div style="display:flex; align-items:end; gap:8px;">
              <label style="font-size:12px;"><input id="opexAccruedChk" type="checkbox" /> مصروف مستحق غير مدفوع (2130)</label>
            </div>
          </div>
          <div class="grid-3">
            <div><label class="field-label" for="opexDueInp">تاريخ الاستحقاق (للمستحق)</label><input id="opexDueInp" type="date" class="inp mono" /></div>
            <div><label class="field-label" for="opexNoteInp">ملاحظة</label><input id="opexNoteInp" class="inp" placeholder="تفاصيل المصروف" /></div>
            <div style="display:flex; align-items:end;"><button type="button" id="postOpexV8Btn" class="btn-accent" style="width:100%;">ترحيل المصروف</button></div>
          </div>
        </div>

        <div class="card stack">
          <strong>تسوية المصاريف المستحقة المفتوحة (DR 2130 / CR Treasury)</strong>
          <div class="tbl-wrap">
            <table>
              <thead><tr><th>الرقم</th><th>البند / الجهة</th><th>التاريخ</th><th>الإجمالي</th><th>المتبقي (2130)</th><th>تسوية</th></tr></thead>
              <tbody>
                ${accruedOpen.length ? accruedOpen.map((ex) => `
                  <tr>
                    <td class="mono">${esc(ex.expense_number || '')}</td>
                    <td><strong>${esc(ex.category || '')}</strong> <span style="color:var(--muted);">${esc(ex.vendor_name || '')}</span></td>
                    <td class="mono">${esc(ex.expense_date || '')}</td>
                    <td class="mono">${fmt(ex.amount)} د.ل</td>
                    <td class="mono"><strong>${fmt(ex.balance_due)} د.ل</strong></td>
                    <td>
                      <div style="display:flex; gap:4px; align-items:center;">
                        <input type="number" step="0.001" min="0.001" max="${Number(ex.balance_due || 0)}" value="${Number(ex.balance_due || 0).toFixed(3)}" class="inp mono" style="width:90px;" data-settle-accr-amt="${esc(ex.id)}" />
                        <select class="inp" style="width:120px;" data-settle-accr-pm="${esc(ex.id)}">${buildPaymentMethodOptionsHtml(storeState, 'show_in_expenses', false)}</select>
                        <button type="button" class="btn-accent btn-sm" data-settle-accr="${esc(ex.id)}">سداد</button>
                      </div>
                    </td>
                  </tr>
                `).join('') : '<tr><td colspan="6" style="text-align:center;color:var(--muted);">لا توجد مصاريف مستحقة مفتوحة</td></tr>'}
              </tbody>
            </table>
          </div>
        </div>
      `;
    }

    // Default sub-tab: treasuries
    return subNav + `
      <div class="card stack">
        <div class="row-between" style="flex-wrap:wrap; gap:8px;">
          <strong>إدارة الخزائن والصناديق والحسابات المصرفية (Dynamic Treasuries)</strong>
          <button type="button" id="seedTreasuriesBtn" class="btn-ghost btn-sm">تهيئة الخزائن وطرق الدفع الافتراضية</button>
        </div>
        <div class="grid-4">
          <div><label class="field-label" for="trCodeInp">رمز الخزينة</label><input id="trCodeInp" class="inp mono" placeholder="MAIN_CASH / JUMHOURIYA" /></div>
          <div><label class="field-label" for="trNameArInp">الاسم بالعربية</label><input id="trNameArInp" class="inp" placeholder="مصرف الجمهورية" /></div>
          <div>
            <label class="field-label" for="trTypeSel">نوع الخزينة</label>
            <select id="trTypeSel" class="inp">
              <option value="cash">صندوق رئيسي (Cash)</option>
              <option value="pos_drawer">درج كاشير (POS Drawer 1111)</option>
              <option value="bank">حساب مصرفي (Bank)</option>
              <option value="wallet">محفظة إلكترونية (Wallet)</option>
            </select>
          </div>
          <div style="display:flex; align-items:end;">
            <button type="button" id="upsertTreasuryBtn" class="btn-accent" style="width:100%;">حفظ الخزينة</button>
          </div>
        </div>
        <div class="tbl-wrap">
          <table>
            <thead><tr><th>الرمز</th><th>الاسم</th><th>النوع</th><th>افتراضي</th><th>الحالة</th></tr></thead>
            <tbody>
              ${treasuries.length ? treasuries.map((t) => `
                <tr>
                  <td class="mono"><strong>${esc(t.code || '')}</strong></td>
                  <td>${esc(t.name_ar || t.name_en || '')}</td>
                  <td><span class="pill pill-accent">${esc(t.treasury_type || '')}</span></td>
                  <td>${t.is_default ? '✓' : '—'}</td>
                  <td><span class="pill ${t.is_active !== false ? 'pill-ok' : 'pill-danger'}">${t.is_active !== false ? 'نشط' : 'معطل'}</span></td>
                </tr>
              `).join('') : '<tr><td colspan="5" style="text-align:center;color:var(--muted);">لا توجد خزائن مسجلة — اضغط تهيئة الخزائن الافتراضية</td></tr>'}
            </tbody>
          </table>
        </div>
      </div>
    `;
  }

  function bindEvents(ctx) {
    document.querySelectorAll('[data-erp-retry]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const key = btn.dataset.erpRetry;
        if (ctx && typeof ctx.retryTabHydration === 'function' && key) {
          ctx.retryTabHydration(key);
        }
      });
    });
    const { storeState, uiState, Supabase, isUuid, persist, toast, renderAll } = ctx;
    ensureErpState(storeState);

    if (uiState.tab === 'purchases') {
      const dismissWlBanner = document.getElementById('dismissPurRestockBanner');
    if (dismissWlBanner) {
      dismissWlBanner.addEventListener('click', () => {
        uiState.restockedWaitlistMatches = [];
        renderAll();
      });
    }
    document.querySelectorAll('[data-pur-wl-notified]').forEach((btn) => {
      btn.addEventListener('click', async () => {
        const wlId = btn.dataset.purWlNotified;
        if (!wlId) return;
        try {
          if (uiState.authMode === 'cloud' && Supabase && typeof Supabase.markWaitlistEntryStatus === 'function' && isUuid(uiState.restaurantId) && isUuid(wlId)) {
            await Supabase.markWaitlistEntryStatus(uiState.restaurantId, wlId, 'notified', null);
          } else {
            const list = JSON.parse(localStorage.getItem('orbit_waitlist_v81') || '[]');
            const item = list.find((x) => x.id === wlId);
            if (item) { item.status = 'notified'; item.notified_at = new Date().toISOString(); }
            localStorage.setItem('orbit_waitlist_v81', JSON.stringify(list));
          }
          uiState.restockedWaitlistMatches = (uiState.restockedWaitlistMatches || []).filter((x) => x.id !== wlId);
          toast('✓ تم تحديث حالة العميلة إلى: تم الإبلاغ');
          renderAll();
        } catch (err) {
          toast('⚠ ' + (err && err.message ? err.message : 'تعذر تحديث قائمة الانتظار'));
        }
      });
    });

    document.querySelectorAll('[data-psub]').forEach((b) => {
        b.addEventListener('click', () => { uiState.purchasesSub = b.dataset.psub; renderAll(); });
      });

      const addSupBtn = document.getElementById('addSupplierBtn');
      if (addSupBtn) addSupBtn.addEventListener('click', () => _guard().withButtonLock(addSupBtn, async () => {
        const name = (document.getElementById('supNameInp').value || '').trim();
        const code = (document.getElementById('supCodeInp').value || '').trim().toUpperCase() || ('SUP-' + String(storeState.suppliers.length + 1).padStart(3, '0'));
        const phone = (document.getElementById('supPhoneInp').value || '').trim();
        const city = (document.getElementById('supCityInp').value || '').trim();
        const terms = Math.max(0, Number(document.getElementById('supTermsInp').value || 0));
        if (!name) return toast('أدخل اسم المورد');
        if (storeState.suppliers.some((s) => s.code.toUpperCase() === code)) return toast('كود المورد مستخدم مسبقاً');

        let newId = 'sup_' + Date.now();
        if (uiState.authMode === 'cloud') {
          if (!Supabase || !isUuid(uiState.restaurantId)) {
            return toast('⚠ تعذر حفظ المورد سحابياً: معرف المتجر غير متزامن (UUID)');
          }
          try {
            const res = await Supabase.createSupplier({
              restaurant_id: uiState.restaurantId, code, name, phone, city, payment_terms_days: terms
            });
            if (Array.isArray(res) && res[0] && res[0].id) newId = res[0].id;
          } catch (err) {
            return toast('⚠ ' + (err.message || 'تعذر حفظ المورد سحابياً'));
          }
        }
        storeState.suppliers.push({ id: newId, code, name, phone, city, payment_terms_days: terms, balance: 0, is_active: true });
        persist();
        toast(`✓ تمت إضافة المورد ${name}`);
        renderAll();
      }));

      const activeVars = (storeState.variants || []).filter((v) => v.is_active !== false);
      const varMap = Object.fromEntries(activeVars.map((v) => [v.id, v]));

      const syncPurPreview = () => {
        const box = document.getElementById('purLandedPreview');
        if (!box) return;
        const curr = (document.getElementById('purCurrSel') && document.getElementById('purCurrSel').value) || 'LYD';
        const rate = curr === 'LYD' ? 1 : Number((document.getElementById('purFxRateInp') && document.getElementById('purFxRateInp').value) || 1);
        const freight = Number((document.getElementById('purFreightInp') && document.getElementById('purFreightInp').value) || 0);
        const disc = Number((document.getElementById('purDiscInp') && document.getElementById('purDiscInp').value) || 0);
        uiState.purchaseDraftCurrency = curr;
        uiState.purchaseDraftFxRate = rate;
        uiState.purchaseDraftFreight = freight;
        uiState.purchaseDraftDiscount = disc;
        const prev = computeLandedPreview(uiState.purchaseDraftLines || [], curr, rate, freight, disc, varMap);
        box.innerHTML = renderLandedPreviewHtml(prev);
      };

      const currSel = document.getElementById('purCurrSel');
      if (currSel) currSel.addEventListener('change', () => {
        const nextCurr = currSel.value || 'LYD';
        uiState.purchaseDraftCurrency = nextCurr;
        uiState.purchaseDraftFxRate = FX_CURRENCIES[nextCurr] ? FX_CURRENCIES[nextCurr].defaultRate : 1;
        renderAll();
      });

      const addLineBtn = document.getElementById('addPurLineBtn');
      if (addLineBtn) addLineBtn.addEventListener('click', () => {
        const lines = ensureDraftLines(uiState, activeVars);
        const usedIds = new Set(lines.map((x) => x.variant_id));
        const nextVar = activeVars.find((v) => !usedIds.has(v.id)) || activeVars[0];
        lines.push({ variant_id: nextVar ? nextVar.id : '', qty: 5, unit_cost: 25 });
        renderAll();
      });

      document.querySelectorAll('[data-rm-pur-line]').forEach((btn) => {
        btn.addEventListener('click', () => {
          const idx = parseInt(btn.dataset.rmPurLine, 10);
          if (Array.isArray(uiState.purchaseDraftLines) && uiState.purchaseDraftLines.length > 1) {
            uiState.purchaseDraftLines.splice(idx, 1);
            renderAll();
          }
        });
      });

      document.querySelectorAll('[data-line-field]').forEach((el) => {
        const evName = el.tagName === 'SELECT' ? 'change' : 'input';
        el.addEventListener(evName, () => {
          const idx = parseInt(el.dataset.idx, 10);
          const field = el.dataset.lineField;
          const lines = ensureDraftLines(uiState, activeVars);
          if (!lines[idx]) return;
          lines[idx][field] = field === 'variant_id' ? el.value : Number(el.value || 0);
          syncPurPreview();
        });
      });

      ['purFxRateInp', 'purFreightInp', 'purDiscInp'].forEach((id) => {
        const el = document.getElementById(id);
        if (el) el.addEventListener('input', syncPurPreview);
      });

      const postPurBtn = document.getElementById('postPurchaseBtn');
      if (postPurBtn) postPurBtn.addEventListener('click', () => _guard().withButtonLock(postPurBtn, async () => {
        const supplierId = document.getElementById('purSupSel').value;
        const payMethod = document.getElementById('purPaySel').value;
        const invDate = document.getElementById('purDateInp').value || todayIso();
        const currCode = (document.getElementById('purCurrSel') && document.getElementById('purCurrSel').value) || 'LYD';
        const fxRate = currCode === 'LYD' ? 1 : Number((document.getElementById('purFxRateInp') && document.getElementById('purFxRateInp').value) || 0);
        const freightFx = Math.max(0, Number(document.getElementById('purFreightInp').value || 0));
        const discountFx = Math.max(0, Number(document.getElementById('purDiscInp').value || 0));
        const paidNow = Math.max(0, Number(document.getElementById('purPaidNowInp').value || 0));
        const refNo = (document.getElementById('purRefInp').value || '').trim();
        const lines = (uiState.purchaseDraftLines || []).filter((l) => l && l.variant_id && Number(l.qty) > 0 && Number(l.unit_cost) >= 0);

        if (!supplierId || !lines.length) return toast('تحقق من بيانات المورد وأصناف الفاتورة');
        if (currCode !== 'LYD' && fxRate <= 0) return toast('أدخل سعر صرف صحيح أكبر من صفر');

        const preview = computeLandedPreview(lines, currCode, fxRate, freightFx, discountFx, varMap);
        if (preview.fDisc > preview.foreignSub) return toast('الخصم أكبر من إجمالي الأصناف');
        if (preview.lydTotal <= 0) return toast('إجمالي الفاتورة يجب أن يكون أكبر من صفر');

        const sup = storeState.suppliers.find((s) => s.id === supplierId);
        const total = preview.lydTotal;
        const paidAmt = payMethod === 'credit' ? Math.min(total, paidNow) : total;
        const balDue = round3(total - paidAmt);
        let invNumber = nextLocalSeq(storeState.purchaseInvoices, 'PUR');
        let invId = 'pur_' + Date.now();

        const allCloudUuids = isUuid(uiState.restaurantId) && isUuid(supplierId) && lines.every((l) => isUuid(l.variant_id));
        if (uiState.authMode === 'cloud') {
          if (!Supabase || !allCloudUuids) {
            return toast('⚠ تعذر ترحيل فاتورة الشراء سحابياً: تأكد من مزامنة المورد والأصناف السحابية (UUID)');
          }
          try {
            const applyAdv = Math.max(0, Number((document.getElementById('purApplyAdvInp') && document.getElementById('purApplyAdvInp').value) || 0));
            const isPmUuid = isUuid(payMethod);
            const rpcRes = await Supabase.postPurchaseInvoice({
              restaurant_id: uiState.restaurantId,
              supplier_id: supplierId,
              invoice_date: invDate,
              payment_method: isPmUuid ? 'cash' : payMethod,
              payment_method_id: isPmUuid ? payMethod : null,
              lines: lines.map((l) => ({ variant_id: l.variant_id, qty: parseInt(l.qty, 10), unit_cost: Number(l.unit_cost) })),
              freight_cost: freightFx,
              discount_amount: discountFx,
              paid_now: paidNow,
              apply_advance_amount: applyAdv,
              supplier_invoice_no: refNo,
              currency_code: currCode,
              exchange_rate: fxRate,
              idempotency_key: _guard().getActionIdempotencyKey('pur:' + supplierId + ':' + invDate + ':' + total, 'ui-pur')
            });
            if (rpcRes && rpcRes.invoice_number) invNumber = rpcRes.invoice_number;
            if (rpcRes && rpcRes.purchase_invoice_id) invId = rpcRes.purchase_invoice_id;
            _guard().clearActionIdempotencyKey('pur:' + supplierId + ':' + invDate + ':' + total);
          } catch (err) {
            return toast('⚠ ' + (err.message || 'تعذر ترحيل فاتورة الشراء سحابياً'));
          }
        }

        // Update each variant's stock & IAS 2 moving weighted average locally
        const fxTag = currCode !== 'LYD' ? ` [${currCode} @ ${Number(fxRate).toFixed(3)}]` : '';
        preview.lines.forEach((ln, idx) => {
          const v = storeState.variants.find((x) => x.id === ln.variant_id);
          if (!v) return;
          v.stock_qty = ln.newQty;
          v.moving_avg_cost = ln.newAvg;
          v.cost_price = round3(ln.newAvg);
          storeState.stockMovements.unshift({
            id: 'sm_' + Date.now() + '_' + idx,
            variant_id: v.id,
            movement_type: 'PURCHASE_IN',
            qty_delta: ln.qty,
            balance_after: ln.newQty,
            unit_cost: ln.effUnit,
            total_cost: ln.capTotal,
            avg_cost_after: ln.newAvg,
            note: `فاتورة شراء ${invNumber} — ${sup ? sup.name : ''}${fxTag}`,
            created_at: new Date().toISOString()
          });
        });

        if (sup && balDue > 0) sup.balance = round3(Number(sup.balance || 0) + balDue);

        storeState.purchaseInvoices.unshift({
          id: invId,
          invoice_number: invNumber,
          invoice_date: invDate,
          supplier_id: supplierId,
          supplier_name: sup ? sup.name : '—',
          payment_method: payMethod,
          currency_code: currCode,
          exchange_rate: fxRate,
          foreign_total: preview.foreignTotal,
          subtotal: preview.lydSub,
          freight_cost: preview.lydFreight,
          discount_amount: preview.lydDisc,
          total_amount: total,
          paid_amount: paidAmt,
          balance_due: balDue,
          supplier_invoice_no: refNo,
          lines_count: preview.lines.length
        });

        storeState.auditLogs.unshift({
          action: 'PURCHASE_INVOICE',
          entity_table: 'purchase_invoices',
          reason: `فاتورة شراء ${invNumber} (${preview.lines.length} أصناف) بقيمة ${fmt(total)} د.ل${fxTag}`,
          created_at: new Date().toISOString()
        });

        uiState.purchaseDraftLines = [{ variant_id: activeVars[0] ? activeVars[0].id : '', qty: 10, unit_cost: 160 }];
        uiState.purchaseDraftCurrency = 'LYD';
        uiState.purchaseDraftFxRate = 1;
        uiState.purchaseDraftFreight = 0;
        uiState.purchaseDraftDiscount = 0;

        // v8.1-P2: Check waiting customers for newly restocked variants (stock_qty > 0)
        try {
          if (uiState.authMode === 'cloud' && Supabase && typeof Supabase.listRestockedWaitlistMatches === 'function' && isUuid(uiState.restaurantId)) {
            const wlRes = await Supabase.listRestockedWaitlistMatches(uiState.restaurantId, false);
            if (wlRes && Array.isArray(wlRes.items) && wlRes.items.length) {
              uiState.restockedWaitlistMatches = wlRes.items;
            }
          } else {
            const localWl = JSON.parse(localStorage.getItem('orbit_waitlist_v81') || '[]');
            const matches = localWl.filter((w) => {
              if (w.status !== 'waiting') return false;
              const vObj = (storeState.variants || []).find((x) => x.id === w.variant_id);
              return vObj && Number(vObj.stock_qty || 0) > 0;
            }).map((w) => {
              const vObj = (storeState.variants || []).find((x) => x.id === w.variant_id);
              return Object.assign({}, w, { stock_qty: vObj ? vObj.stock_qty : 1, is_restocked: true });
            });
            if (matches.length) uiState.restockedWaitlistMatches = matches;
          }
        } catch (wlErr) {
          if (console && console.debug) console.debug('[OrbitPurchases] waitlist check skipped:', wlErr && wlErr.message ? wlErr.message : wlErr);
        }

        persist();
        toast(`✓ تم ترحيل الفاتورة ${invNumber} (${preview.lines.length} أصناف · ${fmt(total)} د.ل)`);
        renderAll();
      }));

      document.querySelectorAll('[data-settle-inv]').forEach((btn) => {
        btn.addEventListener('click', () => _guard().withButtonLock(btn, async () => {
          const inv = storeState.purchaseInvoices.find((x) => x.id === btn.dataset.settleInv);
          if (!inv || Number(inv.balance_due) <= 0) return;
          const amt = Number(inv.balance_due);
          const scopeKey = 'spay-inv:' + inv.id + ':' + amt;
          if (uiState.authMode === 'cloud') {
            if (!Supabase || !isUuid(uiState.restaurantId) || !isUuid(inv.id) || !isUuid(inv.supplier_id)) {
              return toast('⚠ تعذر سداد الفاتورة سحابياً: معرف الفاتورة أو المورد غير متزامن (UUID)');
            }
            try {
              await Supabase.recordSupplierPayment({
                restaurant_id: uiState.restaurantId,
                supplier_id: inv.supplier_id,
                payment_date: todayIso(),
                payment_method: 'cash',
                amount: amt,
                purchase_invoice_id: inv.id,
                idempotency_key: _guard().getActionIdempotencyKey(scopeKey, 'ui-spay')
              });
              _guard().clearActionIdempotencyKey(scopeKey);
            } catch (err) {
              return toast('⚠ ' + (err.message || 'تعذر تسجيل السداد سحابياً'));
            }
          }
          inv.paid_amount = Number((Number(inv.paid_amount || 0) + amt).toFixed(3));
          inv.balance_due = 0;
          const sup = storeState.suppliers.find((s) => s.id === inv.supplier_id);
          if (sup) sup.balance = Math.max(0, Number((Number(sup.balance || 0) - amt).toFixed(3)));
          storeState.supplierPayments.unshift({
            id: 'spay_' + Date.now(),
            payment_number: nextLocalSeq(storeState.supplierPayments, 'SPAY'),
            supplier_id: inv.supplier_id,
            purchase_invoice_id: inv.id,
            amount: amt,
            payment_date: todayIso()
          });
          persist();
          toast(`✓ تم سداد الفاتورة ${inv.invoice_number} (${fmt(amt)} د.ل)`);
          renderAll();
        }));
      });

      document.querySelectorAll('[data-pay-sup]').forEach((btn) => {
        btn.addEventListener('click', () => _guard().withButtonLock(btn, async () => {
          const sup = storeState.suppliers.find((s) => s.id === btn.dataset.paySup);
          if (!sup || Number(sup.balance) <= 0) return;
          const amt = Number(sup.balance);
          const scopeKey = 'spay-sup:' + sup.id + ':' + amt;
          if (uiState.authMode === 'cloud') {
            if (!Supabase || !isUuid(uiState.restaurantId) || !isUuid(sup.id)) {
              return toast('⚠ تعذر سداد رصيد المورد سحابياً: معرف المورد غير متزامن (UUID)');
            }
            try {
              await Supabase.recordSupplierPayment({
                restaurant_id: uiState.restaurantId,
                supplier_id: sup.id,
                payment_date: todayIso(),
                payment_method: 'cash',
                amount: amt,
                idempotency_key: _guard().getActionIdempotencyKey(scopeKey, 'ui-spay-sup')
              });
              _guard().clearActionIdempotencyKey(scopeKey);
            } catch (err) {
              return toast('⚠ ' + (err.message || 'تعذر تسجيل السداد سحابياً'));
            }
          }
          sup.balance = 0;
          for (const inv of storeState.purchaseInvoices) {
            if (inv.supplier_id === sup.id && Number(inv.balance_due) > 0) {
              inv.paid_amount = inv.total_amount;
              inv.balance_due = 0;
            }
          }
          persist();
          toast(`✓ تم سداد رصيد المورد ${sup.name} (${fmt(amt)} د.ل)`);
          renderAll();
        }));
      });

      const postOpenBtn = document.getElementById('postOpeningBtn');
      if (postOpenBtn) postOpenBtn.addEventListener('click', () => _guard().withButtonLock(postOpenBtn, async () => {
        const cash = Math.max(0, Number(document.getElementById('openCashInp').value || 0));
        const bank = Math.max(0, Number(document.getElementById('openBankInp').value || 0));
        const pDate = document.getElementById('openDateInp').value || todayIso();
        const varId = document.getElementById('openVarSel').value;
        const qty = Math.max(0, parseInt(document.getElementById('openQtyInp').value, 10) || 0);
        const unitCost = Math.max(0, Number(document.getElementById('openCostInp').value || 0));

        const invLines = qty > 0 && varId ? [{ variant_id: varId, qty, unit_cost: unitCost }] : [];
        if (cash <= 0 && bank <= 0 && invLines.length === 0) {
          return toast('أدخل رصيد صندوق أو مصرف أو كمية بضاعة أول المدة');
        }

        if (uiState.authMode === 'cloud') {
          if (!Supabase || !isUuid(uiState.restaurantId)) {
            return toast('⚠ تعذر ترحيل الأرصدة الافتتاحية سحابياً: معرف المتجر غير متزامن (UUID)');
          }
          if (invLines.some((l) => !isUuid(l.variant_id))) {
            return toast('⚠ تعذر ترحيل بضاعة أول المدة سحابياً: الصنف المختار غير متزامن (UUID)');
          }
          const openScope = 'open:' + uiState.restaurantId + ':' + pDate;
          try {
            const extraTrId = (document.getElementById('openTreasurySel') && document.getElementById('openTreasurySel').value) || '';
            const extraTrAmt = Number((document.getElementById('openTreasuryAmtInp') && document.getElementById('openTreasuryAmtInp').value) || 0);
            const ppeName = ((document.getElementById('openPpeNameInp') && document.getElementById('openPpeNameInp').value) || '').trim();
            const ppeCost = Number((document.getElementById('openPpeCostInp') && document.getElementById('openPpeCostInp').value) || 0);
            const ppeAccum = Number((document.getElementById('openPpeAccumInp') && document.getElementById('openPpeAccumInp').value) || 0);
            const ppeLife = Number((document.getElementById('openPpeLifeInp') && document.getElementById('openPpeLifeInp').value) || 60);
            const treasuryBalances = (isUuid(extraTrId) && extraTrAmt > 0) ? [{ treasury_id: extraTrId, amount: extraTrAmt }] : [];
            const ppeAssets = (ppeName && ppeCost > 0) ? [{ name_ar: ppeName, category: 'equipment', acquisition_cost: ppeCost, accumulated_depreciation: ppeAccum, useful_life_months: ppeLife }] : [];
            await Supabase.postOpeningBalances({
              restaurant_id: uiState.restaurantId,
              posting_date: pDate,
              cash_amount: cash,
              bank_amount: bank,
              inventory_lines: invLines,
              treasury_balances: treasuryBalances,
              ppe_assets: ppeAssets,
              idempotency_key: _guard().getActionIdempotencyKey(openScope, 'ui-open')
            });
            _guard().clearActionIdempotencyKey(openScope);
          } catch (err) {
            return toast('⚠ ' + (err.message || 'تعذر ترحيل الأرصدة الافتتاحية سحابياً'));
          }
        }

        if (invLines.length) {
          const v = storeState.variants.find((x) => x.id === varId);
          if (v) {
            const oldQty = Number(v.stock_qty || 0);
            const oldAvg = Number(v.moving_avg_cost != null ? v.moving_avg_cost : (v.cost_price || 0));
            const addVal = Number((qty * unitCost).toFixed(3));
            const newQty = oldQty + qty;
            const newAvg = Number((((oldQty * oldAvg) + addVal) / newQty).toFixed(4));
            v.stock_qty = newQty;
            v.moving_avg_cost = newAvg;
            v.cost_price = Number(newAvg.toFixed(3));
            storeState.stockMovements.unshift({
              id: 'sm_' + Date.now(),
              variant_id: v.id,
              movement_type: 'OPENING_BALANCE',
              qty_delta: qty,
              balance_after: newQty,
              unit_cost: unitCost,
              total_cost: addVal,
              avg_cost_after: newAvg,
              note: 'بضاعة أول المدة (IAS 2)',
              created_at: new Date().toISOString()
            });
          }
        }

        storeState.auditLogs.unshift({
          action: 'OPENING_BALANCE',
          reason: `قيد أول المدة: صندوق ${fmt(cash)} + مصرف ${fmt(bank)} + مخزون ${qty} قطعة`,
          created_at: new Date().toISOString()
        });
        persist();
        toast('✓ تم ترحيل قيد الأرصدة الافتتاحية وبضاعة أول المدة');
        renderAll();
      }));
    }

    if (uiState.tab === 'inventory' || uiState.activeSubView === 'inventory') {
      document.querySelectorAll('[data-isub]').forEach((b) => {
        b.addEventListener('click', () => { uiState.inventorySub = b.dataset.isub; renderAll(); });
      });

      const scFilter = document.getElementById('scFilterSel');
      if (scFilter) scFilter.addEventListener('change', () => {
        uiState.stockCardVariantId = scFilter.value;
        renderAll();
      });

      const cntSel = document.getElementById('cntVarSel');
      if (cntSel) cntSel.addEventListener('change', () => {
        uiState.countVariantId = cntSel.value;
        renderAll();
      });

      const postAdjBtn = document.getElementById('postAdjBtn');
      if (postAdjBtn) postAdjBtn.addEventListener('click', () => _guard().withButtonLock(postAdjBtn, async () => {
        const varId = document.getElementById('cntVarSel').value;
        const counted = parseInt(document.getElementById('cntQtyInp').value, 10);
        const reason = (document.getElementById('cntReasonInp').value || '').trim();
        const v = storeState.variants.find((x) => x.id === varId);
        if (!v || isNaN(counted) || counted < 0) return toast('أدخل كمية جرد صالحة');
        const delta = counted - Number(v.stock_qty || 0);
        if (delta === 0) return toast('لا يوجد فرق بين الرصيد الدفتري والجرد الفعلي');

        const avg = Number(v.moving_avg_cost != null ? v.moving_avg_cost : (v.cost_price || 0));
        const absCost = Number((Math.abs(delta) * avg).toFixed(3));
        let adjNum = nextLocalSeq(storeState.inventoryAdjustments, 'ADJ');

        if (uiState.authMode === 'cloud') {
          if (!Supabase || !isUuid(uiState.restaurantId) || !isUuid(varId)) {
            return toast('⚠ تعذر ترحيل تسوية الجرد سحابياً: الصنف غير متزامن سحابياً (UUID)');
          }
          const adjScope = 'adj:' + varId + ':' + counted;
          try {
            const rpcRes = await Supabase.postInventoryAdjustment({
              restaurant_id: uiState.restaurantId,
              variant_id: varId,
              counted_qty: counted,
              adjustment_date: todayIso(),
              reason,
              idempotency_key: _guard().getActionIdempotencyKey(adjScope, 'ui-adj')
            });
            _guard().clearActionIdempotencyKey(adjScope);
            if (rpcRes && rpcRes.adjustment_number) adjNum = rpcRes.adjustment_number;
          } catch (err) {
            return toast('⚠ ' + (err.message || 'تعذر ترحيل تسوية الجرد سحابياً'));
          }
        }

        const sysQty = Number(v.stock_qty || 0);
        v.stock_qty = counted;
        storeState.inventoryAdjustments.unshift({
          id: 'adj_' + Date.now(),
          adjustment_number: adjNum,
          adjustment_date: todayIso(),
          variant_id: v.id,
          sku: v.sku,
          system_qty: sysQty,
          counted_qty: counted,
          qty_delta: delta,
          unit_cost: avg,
          total_cost: absCost,
          reason: reason || (delta < 0 ? 'عجز جرد فعلي' : 'فائض جرد فعلي')
        });

        storeState.stockMovements.unshift({
          id: 'sm_' + Date.now(),
          variant_id: v.id,
          movement_type: 'ADJUSTMENT',
          qty_delta: delta,
          balance_after: counted,
          unit_cost: avg,
          total_cost: delta < 0 ? -absCost : absCost,
          avg_cost_after: avg,
          note: `تسوية جرد ${adjNum}${reason ? ' — ' + reason : ''}`,
          created_at: new Date().toISOString()
        });

        storeState.auditLogs.unshift({
          action: 'INVENTORY_ADJUSTMENT',
          reason: `تسوية جرد ${adjNum} للصنف ${v.sku}: ${sysQty} ← ${counted} (${delta > 0 ? '+' : ''}${delta})`,
          created_at: new Date().toISOString()
        });

        persist();
        toast(`✓ تم اعتماد تسوية الجرد ${adjNum} (${delta > 0 ? 'فائض +' : 'عجز '}${delta})`);
        renderAll();
      }));
    }

    const postPurRetBtn = document.getElementById('postPurRetBtn');
    if (postPurRetBtn) {
      postPurRetBtn.addEventListener('click', () => _guard().withButtonLock(postPurRetBtn, async () => {
        const supId = document.getElementById('prSupSel').value;
        const varId = document.getElementById('prVarSel').value;
        const qty = Number(document.getElementById('prQtyInp').value || 0);
        const unitCost = Number(document.getElementById('prCostInp').value || 0);
        const refundMethod = document.getElementById('prMethodSel').value || 'credit';
        const retDate = document.getElementById('prDateInp').value || todayIso();
        const reason = (document.getElementById('prReasonInp').value || '').trim() || 'مردود مشتريات';
        const sup = storeState.suppliers.find((s) => s.id === supId);
        const v = storeState.variants.find((x) => x.id === varId);
        if (!sup || !v || qty <= 0) return toast('تحقق من المورد والصنف والكمية');
        if (qty > Number(v.stock_qty || 0)) return toast('الكمية المرتجعة تتجاوز الرصيد المتاح في المخزون');

        const totalAmt = Number((qty * unitCost).toFixed(3));
        let retNum = nextLocalSeq(storeState.purchaseInvoices, 'PRET');

        if (uiState.authMode === 'cloud' && Supabase) {
          if (!isUuid(uiState.restaurantId) || !isUuid(supId) || !isUuid(varId)) {
            return toast('⚠ في الوضع السحابي يجب اختيار مورد وصنف مسجلين في Supabase');
          }
          const pretScope = 'pret:' + supId + ':' + varId + ':' + qty;
          try {
            const rpcRes = await Supabase.postPurchaseReturn({
              restaurant_id: uiState.restaurantId,
              supplier_id: supId,
              return_date: retDate,
              refund_method: refundMethod,
              lines: [{ variant_id: varId, qty, unit_cost: unitCost }],
              reason,
              idempotency_key: _guard().getActionIdempotencyKey(pretScope, 'ui-pret')
            });
            _guard().clearActionIdempotencyKey(pretScope);
            if (rpcRes && rpcRes.invoice_number) retNum = rpcRes.invoice_number;
          } catch (err) {
            return toast('⚠ ' + (err.message || 'تعذر ترحيل مردود المشتريات سحابياً'));
          }
        }

        v.stock_qty = Math.max(0, Number(v.stock_qty || 0) - qty);
        if (refundMethod === 'credit') {
          sup.balance = Math.max(0, Number((Number(sup.balance || 0) - totalAmt).toFixed(3)));
        }
        storeState.purchaseInvoices.unshift({
          id: 'pret_' + Date.now(),
          invoice_number: retNum,
          invoice_type: 'purchase_return',
          supplier_id: sup.id,
          supplier_name: sup.name,
          invoice_date: retDate,
          payment_method: refundMethod,
          total_amount: -totalAmt,
          notes: reason
        });
        storeState.stockMovements.unshift({
          id: 'sm_' + Date.now(),
          variant_id: v.id,
          movement_type: 'PURCHASE_RETURN',
          qty_delta: -qty,
          balance_after: v.stock_qty,
          unit_cost: unitCost,
          total_cost: -totalAmt,
          note: `مردود مشتريات ${retNum} (${sup.name})`,
          created_at: new Date().toISOString()
        });
        persist();
        toast(`✓ تم ترحيل مردود المشتريات ${retNum} بقيمة ${fmt(totalAmt)} د.ل`);
        renderAll();
      }));

      // v8.0 P6: Landed Cost (IAS 2.11)
      const lcBtn = document.getElementById('postLandedCostBtn');
      if (lcBtn) lcBtn.addEventListener('click', () => _guard().withButtonLock(lcBtn, async () => {
        const invId = (document.getElementById('lcInvSel') && document.getElementById('lcInvSel').value) || '';
        const cat = (document.getElementById('lcCatSel') && document.getElementById('lcCatSel').value) || 'freight';
        const alloc = (document.getElementById('lcAllocSel') && document.getElementById('lcAllocSel').value) || 'value';
        const amt = Number((document.getElementById('lcAmountInp') && document.getElementById('lcAmountInp').value) || 0);
        const pmVal = (document.getElementById('lcPaySel') && document.getElementById('lcPaySel').value) || 'cash';
        const trVal = (document.getElementById('lcTreasurySel') && document.getElementById('lcTreasurySel').value) || '';
        const costDate = (document.getElementById('lcDateInp') && document.getElementById('lcDateInp').value) || todayIso();
        const notes = ((document.getElementById('lcNotesInp') && document.getElementById('lcNotesInp').value) || '').trim();
        if (!invId || amt <= 0) return toast('اختر فاتورة الشراء وأدخل مبلغ المصروف التكميلي');
        if (uiState.authMode === 'cloud' && Supabase && isUuid(uiState.restaurantId) && isUuid(invId)) {
          const scope = `lc:${invId}:${amt}:${costDate}`;
          try {
            await Supabase.postPurchaseLandedCost({
              restaurant_id: uiState.restaurantId,
              purchase_invoice_id: invId,
              cost_date: costDate,
              total_cost: amt,
              payment_method: isUuid(pmVal) ? 'cash' : pmVal,
              payment_method_id: isUuid(pmVal) ? pmVal : null,
              treasury_id: isUuid(trVal) ? trVal : null,
              cost_category: cat,
              allocation_method: alloc,
              notes,
              idempotency_key: _guard().getActionIdempotencyKey(scope, 'ui-lc')
            });
            _guard().clearActionIdempotencyKey(scope);
            toast('✓ تم ترحيل المصروف التكميلي وتحديث تكلفة المخزون (IAS 2.11)');
            renderAll();
          } catch (err) {
            toast('⚠ ' + (err.message || 'تعذر ترحيل المصروف التكميلي'));
          }
          return;
        }
        storeState.purchaseLandedCosts.unshift({ id: 'lc_' + Date.now(), landed_cost_number: nextLocalSeq(storeState.purchaseLandedCosts, 'LC'), purchase_invoice_id: invId, cost_date: costDate, cost_category: cat, total_cost: amt, capitalized_total: amt, cogs_expensed_total: 0 });
        persist();
        toast('✓ تم تسجيل المصروف التكميلي محلياً');
        renderAll();
      }));

      // v8.0 P6: Supplier Advance (1150) & Apply Advance
      const advBtn = document.getElementById('recordSupAdvBtn');
      if (advBtn) advBtn.addEventListener('click', () => _guard().withButtonLock(advBtn, async () => {
        const supId = (document.getElementById('advSupSel') && document.getElementById('advSupSel').value) || '';
        const amt = Number((document.getElementById('advAmtInp') && document.getElementById('advAmtInp').value) || 0);
        const pmVal = (document.getElementById('advPaySel') && document.getElementById('advPaySel').value) || 'cash';
        const trVal = (document.getElementById('advTreasurySel') && document.getElementById('advTreasurySel').value) || '';
        const advDate = (document.getElementById('advDateInp') && document.getElementById('advDateInp').value) || todayIso();
        const refNo = ((document.getElementById('advRefInp') && document.getElementById('advRefInp').value) || '').trim();
        const notes = ((document.getElementById('advNoteInp') && document.getElementById('advNoteInp').value) || '').trim();
        if (!supId || amt <= 0) return toast('اختر المورد وأدخل مبلغ السلفة');
        if (uiState.authMode === 'cloud' && Supabase && isUuid(uiState.restaurantId) && isUuid(supId)) {
          const scope = `sadv:${supId}:${amt}:${advDate}`;
          try {
            await Supabase.recordSupplierAdvance({
              restaurant_id: uiState.restaurantId,
              supplier_id: supId,
              advance_date: advDate,
              payment_method: isUuid(pmVal) ? 'cash' : pmVal,
              payment_method_id: isUuid(pmVal) ? pmVal : null,
              treasury_id: isUuid(trVal) ? trVal : null,
              amount: amt,
              reference_no: refNo,
              notes,
              idempotency_key: _guard().getActionIdempotencyKey(scope, 'ui-sadv')
            });
            _guard().clearActionIdempotencyKey(scope);
            toast('✓ تم ترحيل سلفة المورد (GL 1150)');
            renderAll();
          } catch (err) {
            toast('⚠ ' + (err.message || 'تعذر ترحيل سلفة المورد'));
          }
          return;
        }
        storeState.supplierAdvances.unshift({ id: 'sadv_' + Date.now(), advance_number: nextLocalSeq(storeState.supplierAdvances, 'SADV'), supplier_id: supId, advance_date: advDate, amount: amt, applied_amount: 0, remaining_amount: amt, status: 'open' });
        persist();
        toast('✓ تم تسجيل سلفة المورد محلياً');
        renderAll();
      }));

      const appAdvBtn = document.getElementById('applySupAdvBtn');
      if (appAdvBtn) appAdvBtn.addEventListener('click', () => _guard().withButtonLock(appAdvBtn, async () => {
        const advId = (document.getElementById('appAdvSel') && document.getElementById('appAdvSel').value) || '';
        const invId = (document.getElementById('appInvSel') && document.getElementById('appInvSel').value) || '';
        const amt = Number((document.getElementById('appAdvAmtInp') && document.getElementById('appAdvAmtInp').value) || 0);
        if (!advId || !invId || amt <= 0) return toast('اختر السلفة والفاتورة والمبلغ');
        if (uiState.authMode === 'cloud' && Supabase && isUuid(uiState.restaurantId) && isUuid(advId) && isUuid(invId)) {
          const scope = `sapp:${advId}:${invId}:${amt}`;
          try {
            await Supabase.applySupplierAdvance({
              restaurant_id: uiState.restaurantId,
              supplier_advance_id: advId,
              purchase_invoice_id: invId,
              amount: amt,
              application_date: todayIso(),
              idempotency_key: _guard().getActionIdempotencyKey(scope, 'ui-sapp')
            });
            _guard().clearActionIdempotencyKey(scope);
            toast('✓ تم تطبيق سلفة المورد على الفاتورة (1150 → 2110)');
            renderAll();
          } catch (err) {
            toast('⚠ ' + (err.message || 'تعذر تطبيق سلفة المورد'));
          }
        }
      }));

      // v8.0 P6: Supplier Payment with Early-Settlement Cash Discount (4300)
      const supPayV8Btn = document.getElementById('postSupPayV8Btn');
      if (supPayV8Btn) supPayV8Btn.addEventListener('click', () => _guard().withButtonLock(supPayV8Btn, async () => {
        const supId = (document.getElementById('supPaySupSel') && document.getElementById('supPaySupSel').value) || '';
        const amt = Number((document.getElementById('supPayAmtInp') && document.getElementById('supPayAmtInp').value) || 0);
        const cashDisc = Math.max(0, Number((document.getElementById('supPayDiscInp') && document.getElementById('supPayDiscInp').value) || 0));
        const pmVal = (document.getElementById('supPayMethodSel') && document.getElementById('supPayMethodSel').value) || 'cash';
        const trVal = (document.getElementById('supPayTreasurySel') && document.getElementById('supPayTreasurySel').value) || '';
        const payDate = (document.getElementById('supPayDateInp') && document.getElementById('supPayDateInp').value) || todayIso();
        if (!supId || amt <= 0) return toast('اختر المورد وأدخل المبلغ المسدد');
        if (uiState.authMode === 'cloud' && Supabase && isUuid(uiState.restaurantId) && isUuid(supId)) {
          const scope = `spay8:${supId}:${amt}:${cashDisc}:${payDate}`;
          try {
            await Supabase.recordSupplierPayment({
              restaurant_id: uiState.restaurantId,
              supplier_id: supId,
              payment_date: payDate,
              payment_method: isUuid(pmVal) ? 'cash' : pmVal,
              payment_method_id: isUuid(pmVal) ? pmVal : null,
              treasury_id: isUuid(trVal) ? trVal : null,
              amount: amt,
              cash_discount: cashDisc,
              idempotency_key: _guard().getActionIdempotencyKey(scope, 'ui-spay8')
            });
            _guard().clearActionIdempotencyKey(scope);
            toast('✓ تم ترحيل سداد المورد' + (cashDisc > 0 ? ` مع خصم تعجيل ${fmt(cashDisc)} د.ل (4300)` : ''));
            renderAll();
          } catch (err) {
            toast('⚠ ' + (err.message || 'تعذر ترحيل سداد المورد'));
          }
          return;
        }
        const sup = (storeState.suppliers || []).find((s) => s.id === supId);
        if (sup) sup.balance = Math.max(0, round3(Number(sup.balance || 0) - amt - cashDisc));
        persist();
        toast('✓ تم تسجيل سداد المورد محلياً');
        renderAll();
      }));
    }

    // v8.0 P6: Inventory NRV Write-Down (IAS 2.9)
    if (uiState.tab === 'inventory' || uiState.activeSubView === 'inventory') {
      const nrvBtn = document.getElementById('postNrvBtn');
      if (nrvBtn) nrvBtn.addEventListener('click', () => _guard().withButtonLock(nrvBtn, async () => {
        const varId = (document.getElementById('nrvVarSel') && document.getElementById('nrvVarSel').value) || '';
        const newCost = Number((document.getElementById('nrvNewCostInp') && document.getElementById('nrvNewCostInp').value) || -1);
        const wdDate = (document.getElementById('nrvDateInp') && document.getElementById('nrvDateInp').value) || todayIso();
        const reason = ((document.getElementById('nrvReasonInp') && document.getElementById('nrvReasonInp').value) || '').trim();
        if (!varId || newCost < 0) return toast('اختر الصنف وأدخل تكلفة NRV الجديدة');
        if (uiState.authMode === 'cloud' && Supabase && isUuid(uiState.restaurantId) && isUuid(varId)) {
          const scope = `nrv:${varId}:${newCost}:${wdDate}`;
          try {
            await Supabase.postInventoryNrvWritedown({
              restaurant_id: uiState.restaurantId,
              variant_id: varId,
              new_nrv_unit_cost: newCost,
              writedown_date: wdDate,
              reason,
              idempotency_key: _guard().getActionIdempotencyKey(scope, 'ui-nrv')
            });
            _guard().clearActionIdempotencyKey(scope);
            toast('✓ تم ترحيل هبوط المخزون (IAS 2.9 NRV) بنجاح');
            renderAll();
          } catch (err) {
            toast('⚠ ' + (err.message || 'تعذر ترحيل هبوط المخزون'));
          }
          return;
        }
        const v = (storeState.variants || []).find((x) => x.id === varId);
        if (v) {
          const oldCost = Number(v.moving_avg_cost || 0);
          const wdAmt = round3(Math.max(0, oldCost - newCost) * Number(v.stock_qty || 0));
          v.moving_avg_cost = newCost;
          storeState.nrvWritedowns.unshift({ id: 'nrv_' + Date.now(), writedown_number: nextLocalSeq(storeState.nrvWritedowns, 'NRV'), writedown_date: wdDate, variant_id: varId, qty_on_hand: v.stock_qty, old_unit_cost: oldCost, new_nrv_unit_cost: newCost, writedown_amount: wdAmt, reason });
          persist();
          toast('✓ تم تسجيل هبوط المخزون محلياً');
          renderAll();
        }
      }));
    }

    // v8.0 P6: Treasuries, Payment Methods, Transfers, Clearing (1129), PPE (IAS 16) & Accrued OpEx (2130)
    if (uiState.tab === 'treasuries' || uiState.activeSubView === 'treasuries') {
      document.querySelectorAll('[data-tsub]').forEach((b) => b.addEventListener('click', () => {
        uiState.treasuriesSub = b.dataset.tsub;
        renderAll();
      }));

      const seedTrBtn = document.getElementById('seedTreasuriesBtn');
      if (seedTrBtn) seedTrBtn.addEventListener('click', () => _guard().withButtonLock(seedTrBtn, async () => {
        if (uiState.authMode !== 'cloud' || !Supabase || !isUuid(uiState.restaurantId)) return toast('تهيئة الخزائن الافتراضية تعمل في الوضع السحابي');
        try {
          await Supabase.seedDefaultTreasuriesAndPaymentMethods(uiState.restaurantId);
          toast('✓ تم تفعيل الخزائن وطرق الدفع الافتراضية بنجاح');
          renderAll();
        } catch (err) {
          toast('⚠ ' + (err.message || 'تعذر تهيئة الخزائن'));
        }
      }));

      const upsertTrBtn = document.getElementById('upsertTreasuryBtn');
      if (upsertTrBtn) upsertTrBtn.addEventListener('click', () => _guard().withButtonLock(upsertTrBtn, async () => {
        const code = ((document.getElementById('trCodeInp') && document.getElementById('trCodeInp').value) || '').trim().toUpperCase();
        const nameAr = ((document.getElementById('trNameArInp') && document.getElementById('trNameArInp').value) || '').trim();
        const trType = (document.getElementById('trTypeSel') && document.getElementById('trTypeSel').value) || 'bank';
        if (!code || !nameAr) return toast('أدخل رمز الخزينة واسمها بالعربية');
        if (uiState.authMode === 'cloud' && Supabase && isUuid(uiState.restaurantId)) {
          try {
            await Supabase.upsertTreasury({ restaurant_id: uiState.restaurantId, code, name_ar: nameAr, treasury_type: trType, is_active: true });
            toast('✓ تم حفظ الخزينة بنجاح');
            renderAll();
          } catch (err) {
            toast('⚠ ' + (err.message || 'تعذر حفظ الخزينة'));
          }
          return;
        }
        storeState.treasuries.push({ id: 'tr_' + Date.now(), code, name_ar: nameAr, treasury_type: trType, is_active: true });
        persist();
        toast('✓ تم حفظ الخزينة محلياً');
        renderAll();
      }));

      const upsertPmBtn = document.getElementById('upsertPmBtn');
      if (upsertPmBtn) upsertPmBtn.addEventListener('click', () => _guard().withButtonLock(upsertPmBtn, async () => {
        const code = ((document.getElementById('pmCodeInp') && document.getElementById('pmCodeInp').value) || '').trim().toUpperCase();
        const nameAr = ((document.getElementById('pmNameArInp') && document.getElementById('pmNameArInp').value) || '').trim();
        const methodType = (document.getElementById('pmTypeSel') && document.getElementById('pmTypeSel').value) || 'wallet';
        const trId = (document.getElementById('pmTreasurySel') && document.getElementById('pmTreasurySel').value) || '';
        const feePct = Number((document.getElementById('pmFeePctInp') && document.getElementById('pmFeePctInp').value) || 0);
        const feeMin = Number((document.getElementById('pmFeeMinInp') && document.getElementById('pmFeeMinInp').value) || 0);
        const feeMaxRaw = (document.getElementById('pmFeeMaxInp') && document.getElementById('pmFeeMaxInp').value) || '';
        const useClearing = Boolean(document.getElementById('pmClearingChk') && document.getElementById('pmClearingChk').checked);
        const showSf = Boolean(document.getElementById('pmStorefrontChk') && document.getElementById('pmStorefrontChk').checked);
        if (!code || !nameAr) return toast('أدخل كود واسم طريقة الدفع');
        if (uiState.authMode === 'cloud' && Supabase && isUuid(uiState.restaurantId)) {
          try {
            await Supabase.upsertPaymentMethod({
              restaurant_id: uiState.restaurantId,
              code,
              name_ar: nameAr,
              method_type: methodType,
              treasury_id: isUuid(trId) ? trId : null,
              use_clearing_account: useClearing,
              fee_percent: feePct,
              fee_min: feeMin,
              fee_max: feeMaxRaw !== '' ? Number(feeMaxRaw) : null,
              show_in_storefront: showSf
            });
            toast('✓ تم حفظ طريقة الدفع بنجاح');
            renderAll();
          } catch (err) {
            toast('⚠ ' + (err.message || 'تعذر حفظ طريقة الدفع'));
          }
          return;
        }
        storeState.paymentMethods.push({ id: 'pm_' + Date.now(), code, name_ar: nameAr, method_type: methodType, treasury_id: trId || null, use_clearing_account: useClearing, fee_percent: feePct, show_in_pos: true, show_in_storefront: showSf, show_in_purchases: true, show_in_expenses: true, is_active: true });
        persist();
        toast('✓ تم حفظ طريقة الدفع محلياً');
        renderAll();
      }));

      const postTrBtn = document.getElementById('postTrTransferBtn');
      if (postTrBtn) postTrBtn.addEventListener('click', () => _guard().withButtonLock(postTrBtn, async () => {
        const fromId = (document.getElementById('trFromSel') && document.getElementById('trFromSel').value) || '';
        const toId = (document.getElementById('trToSel') && document.getElementById('trToSel').value) || '';
        const amt = Number((document.getElementById('trAmtInp') && document.getElementById('trAmtInp').value) || 0);
        const dt = (document.getElementById('trDateInp') && document.getElementById('trDateInp').value) || todayIso();
        const recv = ((document.getElementById('trRecvInp') && document.getElementById('trRecvInp').value) || '').trim();
        const refNo = ((document.getElementById('trRefInp') && document.getElementById('trRefInp').value) || '').trim();
        if (!fromId || !toId || fromId === toId || amt <= 0) return toast('اختر خزينتين مختلفتين وأدخل مبلغاً أكبر من صفر');
        if (uiState.authMode === 'cloud' && Supabase && isUuid(uiState.restaurantId) && isUuid(fromId) && isUuid(toId)) {
          const scope = `trf:${fromId}:${toId}:${amt}:${dt}`;
          try {
            await Supabase.postTreasuryTransfer({
              restaurant_id: uiState.restaurantId,
              from_treasury_id: fromId,
              to_treasury_id: toId,
              amount: amt,
              transfer_date: dt,
              received_by_name: recv,
              reference_no: refNo,
              idempotency_key: _guard().getActionIdempotencyKey(scope, 'ui-trf')
            });
            _guard().clearActionIdempotencyKey(scope);
            toast('✓ تم ترحيل التحويل بين الخزائن بنجاح');
            renderAll();
          } catch (err) {
            toast('⚠ ' + (err.message || 'تعذر ترحيل التحويل'));
          }
        }
      }));

      const clrBtn = document.getElementById('settleClearingBtn');
      if (clrBtn) clrBtn.addEventListener('click', () => _guard().withButtonLock(clrBtn, async () => {
        const targetId = (document.getElementById('clrTargetSel') && document.getElementById('clrTargetSel').value) || '';
        const amt = Number((document.getElementById('clrAmtInp') && document.getElementById('clrAmtInp').value) || 0);
        const dt = (document.getElementById('clrDateInp') && document.getElementById('clrDateInp').value) || todayIso();
        const refNo = ((document.getElementById('clrRefInp') && document.getElementById('clrRefInp').value) || '').trim();
        if (!targetId || amt <= 0) return toast('اختر الخزينة المستلمة وأدخل مبلغ التسوية');
        if (uiState.authMode === 'cloud' && Supabase && isUuid(uiState.restaurantId) && isUuid(targetId)) {
          const scope = `clr:${targetId}:${amt}:${dt}`;
          try {
            const coa = await Supabase.fetchChartOfAccounts(uiState.restaurantId);
            const clrAcc = (Array.isArray(coa) ? coa : []).find((a) => a.code === '1129' || a.system_key === 'PAYMENT_CLEARING');
            if (!clrAcc) return toast('⚠ لم يتم العثور على حساب المقاصة 1129 في شجرة الحسابات');
            await Supabase.settleClearingAccount({
              restaurant_id: uiState.restaurantId,
              clearing_account_id: clrAcc.id,
              target_treasury_id: targetId,
              amount: amt,
              settlement_date: dt,
              reference_no: refNo,
              idempotency_key: _guard().getActionIdempotencyKey(scope, 'ui-clr')
            });
            _guard().clearActionIdempotencyKey(scope);
            toast('✓ تم تسوية حساب المقاصة (1129) بنجاح');
            renderAll();
          } catch (err) {
            toast('⚠ ' + (err.message || 'تعذر تسوية حساب المقاصة'));
          }
        }
      }));

      const regPpeBtn = document.getElementById('registerPpeBtn');
      if (regPpeBtn) regPpeBtn.addEventListener('click', () => _guard().withButtonLock(regPpeBtn, async () => {
        const nameAr = ((document.getElementById('ppeNameInp') && document.getElementById('ppeNameInp').value) || '').trim();
        const cat = (document.getElementById('ppeCatSel') && document.getElementById('ppeCatSel').value) || 'equipment';
        const cost = Number((document.getElementById('ppeCostInp') && document.getElementById('ppeCostInp').value) || 0);
        const salvage = Math.max(0, Number((document.getElementById('ppeSalvageInp') && document.getElementById('ppeSalvageInp').value) || 0));
        const life = Math.max(1, Number((document.getElementById('ppeLifeInp') && document.getElementById('ppeLifeInp').value) || 60));
        const acqDate = (document.getElementById('ppeDateInp') && document.getElementById('ppeDateInp').value) || todayIso();
        const pmVal = (document.getElementById('ppePaySel') && document.getElementById('ppePaySel').value) || 'bank';
        const trVal = (document.getElementById('ppeTreasurySel') && document.getElementById('ppeTreasurySel').value) || '';
        if (!nameAr || cost <= 0) return toast('أدخل اسم الأصل وتكلفة الاقتناء');
        if (uiState.authMode === 'cloud' && Supabase && isUuid(uiState.restaurantId)) {
          const scope = `ppe:${nameAr}:${cost}:${acqDate}`;
          try {
            await Supabase.registerFixedAsset({
              restaurant_id: uiState.restaurantId,
              name_ar: nameAr,
              category: cat,
              acquisition_cost: cost,
              salvage_value: salvage,
              useful_life_months: life,
              acquisition_date: acqDate,
              payment_method: isUuid(pmVal) ? 'bank' : pmVal,
              payment_method_id: isUuid(pmVal) ? pmVal : null,
              treasury_id: isUuid(trVal) ? trVal : null,
              idempotency_key: _guard().getActionIdempotencyKey(scope, 'ui-ppe')
            });
            _guard().clearActionIdempotencyKey(scope);
            toast('✓ تم تسجيل الأصل الثابت وترحيل قيد الاقتناء (1510)');
            renderAll();
          } catch (err) {
            toast('⚠ ' + (err.message || 'تعذر تسجيل الأصل الثابت'));
          }
          return;
        }
        storeState.fixedAssets.unshift({ id: 'ppe_' + Date.now(), asset_code: nextLocalSeq(storeState.fixedAssets, 'FA'), name_ar: nameAr, category: cat, acquisition_cost: cost, accumulated_depreciation: 0, net_book_value: cost, status: 'active' });
        persist();
        toast('✓ تم تسجيل الأصل الثابت محلياً');
        renderAll();
      }));

      const deprBtn = document.getElementById('postDeprBtn');
      if (deprBtn) deprBtn.addEventListener('click', () => _guard().withButtonLock(deprBtn, async () => {
        const yr = Number((document.getElementById('deprYearInp') && document.getElementById('deprYearInp').value) || new Date().getFullYear());
        const mo = Number((document.getElementById('deprMonthInp') && document.getElementById('deprMonthInp').value) || (new Date().getMonth() + 1));
        const dt = (document.getElementById('deprDateInp') && document.getElementById('deprDateInp').value) || todayIso();
        if (uiState.authMode === 'cloud' && Supabase && isUuid(uiState.restaurantId)) {
          const scope = `depr:${uiState.restaurantId}:${yr}-${mo}`;
          try {
            await Supabase.postMonthlyDepreciation({
              restaurant_id: uiState.restaurantId,
              period_year: yr,
              period_month: mo,
              posting_date: dt,
              idempotency_key: _guard().getActionIdempotencyKey(scope, 'ui-depr')
            });
            _guard().clearActionIdempotencyKey(scope);
            toast(`✓ تم ترحيل إهلاك شهر ${yr}-${String(mo).padStart(2, '0')} (5280 / 1590)`);
            renderAll();
          } catch (err) {
            toast('⚠ ' + (err.message || 'تعذر ترحيل الإهلاك الشهري'));
          }
        }
      }));

      const dispBtn = document.getElementById('disposePpeBtn');
      if (dispBtn) dispBtn.addEventListener('click', () => _guard().withButtonLock(dispBtn, async () => {
        const assetId = (document.getElementById('dispAssetSel') && document.getElementById('dispAssetSel').value) || '';
        const proceeds = Math.max(0, Number((document.getElementById('dispProceedsInp') && document.getElementById('dispProceedsInp').value) || 0));
        const pmVal = (document.getElementById('dispPaySel') && document.getElementById('dispPaySel').value) || 'cash';
        if (!assetId) return toast('اختر الأصل المراد استبعاده');
        if (uiState.authMode === 'cloud' && Supabase && isUuid(uiState.restaurantId) && isUuid(assetId)) {
          const scope = `disp:${assetId}:${proceeds}`;
          try {
            await Supabase.disposeFixedAsset({
              restaurant_id: uiState.restaurantId,
              fixed_asset_id: assetId,
              disposal_date: todayIso(),
              proceeds,
              payment_method: isUuid(pmVal) ? 'cash' : pmVal,
              payment_method_id: isUuid(pmVal) ? pmVal : null,
              idempotency_key: _guard().getActionIdempotencyKey(scope, 'ui-disp')
            });
            _guard().clearActionIdempotencyKey(scope);
            toast('✓ تم استبعاد الأصل الثابت وترحيل الربح/الخسارة (4310/5295)');
            renderAll();
          } catch (err) {
            toast('⚠ ' + (err.message || 'تعذر استبعاد الأصل الثابت'));
          }
        }
      }));

      const opexBtn = document.getElementById('postOpexV8Btn');
      if (opexBtn) opexBtn.addEventListener('click', () => _guard().withButtonLock(opexBtn, async () => {
        const cat = ((document.getElementById('opexCatInp') && document.getElementById('opexCatInp').value) || '').trim();
        const amt = Number((document.getElementById('opexAmtInp') && document.getElementById('opexAmtInp').value) || 0);
        const accKey = (document.getElementById('opexAccKeySel') && document.getElementById('opexAccKeySel').value) || 'OPEX_GENERAL';
        const dt = (document.getElementById('opexDateInp') && document.getElementById('opexDateInp').value) || todayIso();
        const pmVal = (document.getElementById('opexPaySel') && document.getElementById('opexPaySel').value) || 'cash';
        const trVal = (document.getElementById('opexTreasurySel') && document.getElementById('opexTreasurySel').value) || '';
        const vendor = ((document.getElementById('opexVendorInp') && document.getElementById('opexVendorInp').value) || '').trim();
        const isAccrued = Boolean(document.getElementById('opexAccruedChk') && document.getElementById('opexAccruedChk').checked);
        const dueDate = (document.getElementById('opexDueInp') && document.getElementById('opexDueInp').value) || null;
        const note = ((document.getElementById('opexNoteInp') && document.getElementById('opexNoteInp').value) || '').trim();
        if (!cat || amt <= 0) return toast('أدخل بند المصروف والمبلغ');
        if (uiState.authMode === 'cloud' && Supabase && isUuid(uiState.restaurantId)) {
          const scope = `opex8:${cat}:${amt}:${dt}:${isAccrued}`;
          try {
            await Supabase.recordOperatingExpenseAccounting({
              restaurant_id: uiState.restaurantId,
              category: cat,
              amount: amt,
              payment_method: isUuid(pmVal) ? 'cash' : pmVal,
              payment_method_id: isUuid(pmVal) ? pmVal : null,
              treasury_id: isUuid(trVal) ? trVal : null,
              expense_date: dt,
              account_system_key: accKey,
              is_accrued: isAccrued,
              due_date: dueDate,
              vendor_name: vendor,
              note,
              idempotency_key: _guard().getActionIdempotencyKey(scope, 'ui-opex8')
            });
            _guard().clearActionIdempotencyKey(scope);
            toast(isAccrued ? '✓ تم تسجيل المصروف المستحق (GL 2130)' : '✓ تم ترحيل المصروف التشغيلي بنجاح');
            renderAll();
          } catch (err) {
            toast('⚠ ' + (err.message || 'تعذر ترحيل المصروف'));
          }
          return;
        }
        storeState.expenses.unshift({ id: 'exp_' + Date.now(), expense_number: nextLocalSeq(storeState.expenses, 'EXP'), category: cat, amount: amt, expense_date: dt, is_accrued: isAccrued, balance_due: isAccrued ? amt : 0, vendor_name: vendor, note });
        persist();
        toast('✓ تم تسجيل المصروف محلياً');
        renderAll();
      }));

      document.querySelectorAll('[data-settle-accr]').forEach((b) => {
        b.addEventListener('click', () => _guard().withButtonLock(b, async () => {
          const expId = b.dataset.settleAccr;
          const amtEl = document.querySelector(`[data-settle-accr-amt="${expId}"]`);
          const pmEl = document.querySelector(`[data-settle-accr-pm="${expId}"]`);
          const amt = Number(amtEl ? amtEl.value : 0);
          const pmVal = pmEl ? pmEl.value : 'cash';
          if (amt <= 0) return toast('أدخل مبلغ التسوية');
          if (uiState.authMode === 'cloud' && Supabase && isUuid(uiState.restaurantId) && isUuid(expId)) {
            const scope = `saccr:${expId}:${amt}:${todayIso()}`;
            try {
              await Supabase.settleAccruedExpense({
                restaurant_id: uiState.restaurantId,
                expense_id: expId,
                amount: amt,
                payment_method: isUuid(pmVal) ? 'cash' : pmVal,
                payment_method_id: isUuid(pmVal) ? pmVal : null,
                settlement_date: todayIso(),
                idempotency_key: _guard().getActionIdempotencyKey(scope, 'ui-saccr')
              });
              _guard().clearActionIdempotencyKey(scope);
              toast('✓ تم سداد المصروف المستحق (DR 2130)');
              renderAll();
            } catch (err) {
              toast('⚠ ' + (err.message || 'تعذر سداد المصروف المستحق'));
            }
          }
        }));
      });
    }
  }

  return {
    renderErpLoadingSkeleton,
    renderErpErrorState,
    MOVE_LABELS,
    PAY_LABELS,
    canAccessFinancialOps,
    buildTreasuryOptionsHtml,
    buildPaymentMethodOptionsHtml,
    ensureErpState,
    renderPurchases,
    renderInventory,
    renderTreasuries,
    bindEvents
  };
});
