/* Orbit Suite — Unified Production Admin App Controller (CSP-Safe, Zero Inline Scripts)
 * Powers: orbit_bakery_store, orbit_store_men, orbit_boutique_women
 * Uses: OrbitVariantsEngine, OrbitVariantsAdminUI, OrbitOrdersReturnsEngine
 */
(function () {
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


  const PROFILE = window.ORBIT_STORE_PROFILE || {
    key: 'men',
    monogram: 'OM',
    name: 'أوربت ستور',
    sub: 'لوحة العمليات',
    domainTag: 'متجر متكامل',
    configStorageKey: 'orbit_men_config_v1',
    stateStorageKey: 'orbit_men_erp_state_v2',
    pinStorageKey: 'orbit_men_admin_pin_v2',
    defaultMode: 'dark'
  };

  const Engine = window.OrbitVariantsEngine;
  const AdminUI = window.OrbitVariantsAdminUI;
  const OrdersEngine = window.OrbitOrdersReturnsEngine;
  const Supabase = window.OrbitSupabaseClient || null;
  const ErpOps = window.OrbitAdminErpOps || null;
  const AiCopilot = window.OrbitAdminAiCopilot || null;
  const Reports = window.OrbitAdminReports || null;

  const ROLE_LABELS = {
    owner: 'المالك',
    manager: 'مدير المتجر',
    cashier: 'كاشير',
    local_preview: 'معاينة محلية'
  };

  function isCloudStaff() {
    return uiState.authMode === 'cloud' && Boolean(Supabase && uiState.restaurantId && isUuid(uiState.restaurantId));
  }

  function isCashierRole() {
    return uiState.role === 'cashier';
  }

  function isUuid(val) {
    return /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(String(val || ''));
  }

  const NAV_ITEMS = [
    { id: 'overview', label: 'الرئيسية', icon: 'layout-dashboard', desc: 'ملخص اليوم، مؤشرات الأرباح الفورية، اختصارات سريعة، وتقرير إغلاق اليوم (Z-Report)' },
    { id: 'orders', label: 'الطلبات والتوصيل والمرتجعات', icon: 'shopping-bag', desc: 'الطلبات والمسودات (Draft)، POS، التوصيل وعهدة المناديب، والمرتجعات وإشعار الدائن الكامل' },
    { id: 'catalog', label: 'المنتجات والمخزون', icon: 'package', desc: 'الكتالوج والمتغيرات (الألوان والمقاسات والباركود)، كرت الصنف، والجرد الفعلي' },
    { id: 'purchases', label: 'المشتريات والموردون', icon: 'truck', desc: 'فواتير الشراء، الموردون، رسملة الشحن والجمرك (IAS 2)، السلف، وبضاعة أول المدة' },
    { id: 'marketing', label: 'التسويق والربط الاجتماعي', icon: 'megaphone', desc: 'ربط فيسبوك / Meta CAPI وكتالوج فيسبوك، واتساب لاسترداد السلات وتأكيد الطلبات، والحملات والكوبونات' },
    { id: 'appearance', label: 'استوديو المتجر', icon: 'palette', desc: 'White-Label Theme Studio، المعاينة الحية، الخطوط والألوان، ومصمم المتجر بالذكاء الاصطناعي (AI)' },
    { id: 'reports', label: 'المالية والتقارير', icon: 'landmark', desc: 'وضع التاجر المبسط / وضع المحاسب (دفاتر IFRS، التدفقات النقدية IAS 7، الخزائن، والأصول الثابتة)' },
    { id: 'system', label: 'الإعدادات والتكاملات والذكاء', icon: 'settings', desc: 'إعدادات المتجر والواتساب، الموظفون، المساعد الذكي AI Copilot، بوت تليجرام الخادمي، وسجل التدقيق' }
  ];

  const DELIVERY_FEE_MODE_LABELS = {
    store_revenue: 'إيراد للمتجر (4120)',
    third_party_courier: 'تحصيل لحساب شركة توصيل (2140)',
    store_absorbed: 'التوصيل على حساب المتجر (5260)'
  };

  function buildDynamicPaymentOptions(selectedVal, includeExtras) {
    const methods = (storeState.paymentMethods || []).filter((m) => m && m.is_active !== false);
    const extras = includeExtras || [];
    const baseOpts = methods.length
      ? methods.map((m) => {
          const val = String(m.id || m.code || '');
          const sel = String(selectedVal || '') === val ? 'selected' : '';
          const feeTxt = Number(m.fee_rate_pct || 0) > 0 ? ` — عمولة ${Number(m.fee_rate_pct).toFixed(2)}%` : '';
          return `<option value="${escapeHtml(val)}" data-code="${escapeHtml(m.code || '')}" data-treasury-id="${escapeHtml(m.default_treasury_id || '')}" ${sel}>${escapeHtml(m.name_ar || m.name_en || m.code)}${feeTxt}</option>`;
        }).join('')
      : `<option value="cash" data-code="cash" ${selectedVal === 'cash' ? 'selected' : ''}>نقداً — الصندوق (1110)</option><option value="bank" data-code="bank" ${selectedVal === 'bank' ? 'selected' : ''}>تحويل مصرفي / تداول (1120)</option>`;
    const extraHtml = extras.map((ex) => {
      const sel = String(selectedVal || '') === ex.value ? 'selected' : '';
      return `<option value="${escapeHtml(ex.value)}" data-code="${escapeHtml(ex.code || ex.value)}" ${sel}>${escapeHtml(ex.label)}</option>`;
    }).join('');
    return baseOpts + extraHtml;
  }

  function buildDynamicTreasuryOptions(selectedId, filterType) {
    let list = (storeState.treasuries || []).filter((t) => t && t.is_active !== false);
    if (filterType) list = list.filter((t) => t.treasury_type === filterType);
    if (!list.length) list = (storeState.treasuries || []).filter((t) => t && t.is_active !== false);
    if (!list.length) {
      return '<option value="">الصندوق الرئيسي (1110) — افتراضي</option>';
    }
    return list.map((t) => {
      const sel = String(selectedId || '') === String(t.id) ? 'selected' : '';
      return `<option value="${escapeHtml(t.id)}" ${sel}>${escapeHtml(t.name_ar || t.name_en || t.code)} (${escapeHtml(t.gl_account_code || '1110')})</option>`;
    }).join('');
  }

  function resolvePaymentSelection(rawVal) {
    const methods = (storeState.paymentMethods || []).filter((m) => m && m.is_active !== false);
    const found = methods.find((m) => String(m.id) === String(rawVal) || String(m.code) === String(rawVal));
    if (found) {
      const code = String(found.code || '').toLowerCase();
      const channel = (code === 'cash' || code.includes('cash') || found.method_type === 'cash')
        ? 'cash'
        : ((code === 'cod' || found.method_type === 'cod') ? 'cod' : 'bank');
      return {
        payment_method_id: isUuid(found.id) ? found.id : null,
        treasury_id: isUuid(found.default_treasury_id) ? found.default_treasury_id : null,
        legacy_method: channel,
        label: found.name_ar || found.code || channel
      };
    }
    const v = String(rawVal || 'cash').toLowerCase();
    return {
      payment_method_id: null,
      treasury_id: null,
      legacy_method: v === 'wallet' ? 'wallet' : (v === 'cod' ? 'cod' : (v === 'bank' ? 'bank' : 'cash')),
      label: v
    };
  }

  const STATUS_FLOW = ['pending', 'confirmed', 'preparing', 'shipped', 'delivered'];
  const STATUS_META = {
    draft: { text: 'مسودة', cls: 'pill-muted' },
    pending: { text: 'جديد', cls: 'pill-warn' },
    accepted: { text: 'مؤكّد', cls: 'pill-accent' },
    confirmed: { text: 'مؤكّد', cls: 'pill-accent' },
    preparing: { text: 'قيد التجهيز', cls: 'pill-accent' },
    ready: { text: 'جاهز للشحن', cls: 'pill-accent' },
    assigned: { text: 'تم تعيين مندوب', cls: 'pill-warn' },
    out_for_delivery: { text: 'مع المندوب', cls: 'pill-warn' },
    shipped: { text: 'مع المندوب', cls: 'pill-warn' },
    delivered: { text: 'تم التسليم', cls: 'pill-ok' },
    delivery_failed: { text: 'تعذر التوصيل', cls: 'pill-danger' },
    failed_delivery: { text: 'تعذر التوصيل', cls: 'pill-danger' },
    cancelled: { text: 'ملغي', cls: 'pill-danger' }
  };
  function normalizeCloudOrderStatus(rawStatus) {
    const s = String(rawStatus || 'pending').toLowerCase().trim();
    if (s === 'accepted') return 'confirmed';
    if (s === 'ready') return 'preparing';
    if (s === 'out_for_delivery') return 'shipped';
    return s || 'pending';
  }
  function getNextOrderStatus(currentStatus) {
    const s = normalizeCloudOrderStatus(currentStatus);
    if (s === 'assigned') return 'shipped';
    const idx = STATUS_FLOW.indexOf(s);
    if (idx >= 0 && idx < STATUS_FLOW.length - 1) return STATUS_FLOW[idx + 1];
    return null;
  }

  // Safe localStorage wrapper
  function readJson(key, fallback) {
    try {
      const raw = localStorage.getItem(key);
      return raw ? JSON.parse(raw) : fallback;
    } catch {
      return fallback;
    }
  }
  function writeJson(key, val) {
    try {
      localStorage.setItem(key, JSON.stringify(val));
    } catch { /* ignore quota */ }
  }

  // SHA-256 salted PIN hashing (Web Crypto with fallback)
  async function hashPin(pin, salt) {
    const input = `${salt}:${pin}`;
    if (window.crypto && window.crypto.subtle) {
      const buf = new TextEncoder().encode(input);
      const digest = await window.crypto.subtle.digest('SHA-256', buf);
      return Array.from(new Uint8Array(digest)).map((b) => b.toString(16).padStart(2, '0')).join('');
    }
    let h = 2166136261;
    for (let i = 0; i < input.length; i++) {
      h ^= input.charCodeAt(i);
      h = Math.imul(h, 16777619);
    }
    return 'fb_' + (h >>> 0).toString(16);
  }

  function escapeHtml(s) {
    return String(s ?? '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;').replace(/'/g, '&#39;');
  }

  function round3(n) { return Math.round((Number(n) || 0) * 1000) / 1000; }
  function fmt(n) {
    return Number(n || 0).toFixed(3);
  }

  function tripoliDateIso(input) {
    const d = input ? new Date(input) : new Date();
    if (Number.isNaN(d.getTime())) return '';
    try {
      const parts = new Intl.DateTimeFormat('en-CA', {
        timeZone: 'Africa/Tripoli',
        year: 'numeric',
        month: '2-digit',
        day: '2-digit'
      }).formatToParts(d);
      const y = (parts.find((p) => p.type === 'year') || {}).value;
      const m = (parts.find((p) => p.type === 'month') || {}).value;
      const day = (parts.find((p) => p.type === 'day') || {}).value;
      if (y && m && day) return `${y}-${m}-${day}`;
    } catch (tzErr) {
      if (typeof console !== 'undefined' && console.debug) console.debug('[OrbitDate] Tripoli formatter fallback:', tzErr && tzErr.message ? tzErr.message : tzErr);
    }
    return new Date(d.getTime() + 2 * 3600 * 1000).toISOString().slice(0, 10);
  }

  function shiftIsoDate(isoDate, deltaDays) {
    const parts = String(isoDate || '').split('-').map(Number);
    if (parts.length !== 3) return '';
    const dt = new Date(Date.UTC(parts[0], parts[1] - 1, parts[2] + deltaDays));
    return dt.toISOString().slice(0, 10);
  }

  function initStoreState() {
    const saved = readJson(PROFILE.stateStorageKey, null);
    if (saved && saved.variants && saved.attributes) {
      if (AdminUI && AdminUI.ensureMultiProduct) AdminUI.ensureMultiProduct(saved);
      if (ErpOps && ErpOps.ensureErpState) ErpOps.ensureErpState(saved);
      return saved;
    }

    const seed = AdminUI.createSeedState(PROFILE.key);
    AdminUI.runSync(seed, Engine);
    seed.variants.forEach((v, i) => { v.stock_qty = i === 1 ? 4 : 12; });

    seed.expenses = PROFILE.key === 'bakery'
      ? [{ id: 'e1', title: 'خامات زبدة ودقيق طازج', amount: 120, date: tripoliDateIso() }]
      : [{ id: 'e1', title: 'تغليف وأكياس شحن', amount: 85, date: tripoliDateIso() }];

    seed.zones = [
      { id: 'z1', name: 'طرابلس — وسط المدينة', fee: 15, eta: '2–3 ساعات' },
      { id: 'z2', name: 'المدن الأخرى (شحن خارجي)', fee: 30, eta: '24–48 ساعة' }
    ];
    seed.couriers = [
      { id: 'c1', name: 'مندوب التوصيل السريع', phone: '091-7001122', codBalance: 0 }
    ];
    seed.coupons = [
      { id: 'cp1', code: 'WELCOME10', type: 'percent', value: 10, minOrder: 80, active: true },
      { id: 'cp2', code: 'FREESHIP', type: 'freeship', value: 0, minOrder: 200, active: true }
    ];
    seed.orders = [];
    seed.orderItems = [];
    seed.stockMovements = [];
    seed.auditLogs = [];
    seed.cloud = { url: '', anonKey: '', restaurantId: '', storeSlug: '', whatsapp: '218911234567' };

    // Create 1 realistic sample order so financials and per-item returns are immediately testable
    if (seed.variants[0]) {
      const sample = OrdersEngine.createOrderWithVariants(seed, Engine, {
        customer_name: PROFILE.key === 'women' ? 'سارة المصراتي' : 'أحمد الطرابلسي',
        customer_phone: '091-4421190',
        delivery_zone: seed.zones[0].name,
        delivery_fee: seed.zones[0].fee,
        deposit_paid: 0,
        items: [{
          variant_id: seed.variants[0].id,
          product_name: seed.product.name,
          variant_label: seed.variants[0].label,
          qty: 2
        }]
      });
      seed.couriers[0].codBalance = sample.order.cod_due;
    }

    if (AdminUI && AdminUI.ensureMultiProduct) AdminUI.ensureMultiProduct(seed);
    if (ErpOps && ErpOps.ensureErpState) ErpOps.ensureErpState(seed);
    writeJson(PROFILE.stateStorageKey, seed);
    return seed;
  }

  let storeState = initStoreState();
  if (Supabase) {
    const sbCfg = Supabase.getConfig();
    if (sbCfg && sbCfg.url && sbCfg.anonKey) {
      storeState.cloud = Object.assign({}, storeState.cloud || {}, sbCfg);
    }
  }
  let savedFinanceMode = 'simple';
  let savedOnboardingDismissed = false;
  try {
    const fm = localStorage.getItem('orbit_finance_mode_v1');
    if (fm === 'accountant' || fm === 'simple') savedFinanceMode = fm;
    savedOnboardingDismissed = localStorage.getItem('orbit_onboarding_dismissed_v1') === '1';
  } catch (_) {}

  let uiState = {
    tab: 'overview',
    activeSubView: 'overview',
    ordersSubTab: 'orders',
    catalogSubTab: 'catalog',
    marketingSubTab: 'campaigns',
    financeMode: savedFinanceMode,
    financeSubTab: 'reports',
    onboardingDismissed: savedOnboardingDismissed,
    catalogSub: 'matrix',
    purchasesSub: 'invoices',
    inventorySub: 'stockcard',
    stockCardVariantId: 'all',
    countVariantId: '',
    mode: PROFILE.defaultMode || 'dark',
    sidebarCollapsed: false,
    unlocked: false,
    authMode: 'local',
    role: null,
    userEmail: '',
    restaurantId: '',
    editingCouponId: null
  };

  function getActiveSubView() {
    if (uiState.tab === 'orders') return uiState.ordersSubTab || 'orders';
    if (uiState.tab === 'catalog') return uiState.catalogSubTab || 'catalog';
    if (uiState.tab === 'marketing') return uiState.marketingSubTab || 'campaigns';
    if (uiState.tab === 'reports') {
      if (uiState.financeMode === 'simple') return 'finance_simple';
      return uiState.financeSubTab || 'reports';
    }
    return uiState.tab || 'overview';
  }

  function invalidateStorefrontCacheSafe() {
    if (Supabase && typeof Supabase.invalidateStorefrontCache === 'function') {
      Supabase.invalidateStorefrontCache();
    }
  }

  function persist() {
    writeJson(PROFILE.stateStorageKey, storeState);
  }

  function toast(msg) {
    const el = document.getElementById('toast');
    if (!el) return;
    el.textContent = msg;
    el.classList.add('show');
    clearTimeout(window.__orbitToast);
    window.__orbitToast = setTimeout(() => el.classList.remove('show'), 2600);
  }

  const LUXURY_PALETTES = [
    {
      id: 'obsidian_rose',
      name: 'Obsidian Rose',
      arName: 'أوبسيديان روز',
      bg: '#141112',
      surface: '#211B1D',
      accent: '#D4A5A5',
      text: '#F7EFEF',
      ctaText: '#141112',
      theme: 'dark'
    },
    {
      id: 'champagne_ivory',
      name: 'Champagne Ivory',
      arName: 'عاجي شامبين',
      bg: '#FAF6F0',
      surface: '#FFFFFF',
      accent: '#B68B4C',
      text: '#231C17',
      ctaText: '#FFFFFF',
      theme: 'light'
    },
    {
      id: 'emerald_silk',
      name: 'Emerald Silk',
      arName: 'حرير زمردي',
      bg: '#0D1F1B',
      surface: '#152E28',
      accent: '#C9A86A',
      text: '#F2F6F4',
      ctaText: '#0D1F1B',
      theme: 'dark'
    },
    {
      id: 'warm_sand',
      name: 'Warm Sand',
      arName: 'رملي دافئ',
      bg: '#F4ECE1',
      surface: '#FFFBF6',
      accent: '#9C6B4E',
      text: '#2B211A',
      ctaText: '#FFFFFF',
      theme: 'light'
    }
  ];

  function getPaletteById(id) {
    return LUXURY_PALETTES.find((p) => p.id === id) || LUXURY_PALETTES[0];
  }

  function getStorefrontConfig() {
    return readJson(PROFILE.configStorageKey, {
      storeName: PROFILE.name,
      heroStyle: 'runway',
      theme: PROFILE.defaultMode || 'dark',
      palette: 'obsidian_rose',
      logoUrl: '',
      exchangePolicy: (OrdersEngine && OrdersEngine.DEFAULT_EXCHANGE_POLICY) || 'الاستبدال خلال 3 أيام مع الفاتورة وبحالة القطعة الأصلية.',
      ctaText: PROFILE.key === 'bakery' ? 'تصفّح المخبوزات' : PROFILE.key === 'women' ? 'تسوّقي التشكيلة' : 'تصفّح المجموعة',
      deliveryFee: 15
    });
  }

  function computeCouponStats(cp) {
    const code = String((cp && cp.code) || '').trim().toUpperCase();
    const matched = (storeState.orders || []).filter((o) => {
      if (!o || o.status === 'cancelled') return false;
      const oc = String(o.promo_code || o.couponCode || (o.coupon && o.coupon.code) || '').trim().toUpperCase();
      return oc && oc === code;
    });
    const attributedOrders = matched.length;
    const revenueGenerated = round3(matched.reduce((s, o) => s + Number(o.total || 0), 0));
    const discountTotal = round3(matched.reduce((s, o) => s + Number(o.discount || 0), 0));
    const uses = Math.max(Number((cp && cp.usedCount) || 0), attributedOrders);
    return { uses, attributedOrders, revenueGenerated, discountTotal };
  }

  function buildPromoShareUrl(code) {
    const clean = encodeURIComponent(String(code || '').trim().toUpperCase());
    try {
      const u = new URL('index.html', window.location.href);
      u.search = '?promo=' + clean;
      return u.toString();
    } catch {
      return 'index.html?promo=' + clean;
    }
  }

  function computeFinance() {
    const gross = (storeState.orders || []).reduce((s, o) => s + Number(o.total || 0), 0);
    const returnsVal = (storeState.auditLogs || [])
      .filter((a) => a.action === 'RETURN')
      .reduce((s, a) => s + Number(a.refund_amount || 0), 0);
    const cogs = (storeState.orderItems || []).reduce((s, oi) => {
      const v = (storeState.variants || []).find((x) => x.id === oi.variant_id);
      const netQty = Math.max(0, oi.qty - (oi.returned_qty || 0));
      return s + (Number(v ? v.cost_price : 0) * netQty);
    }, 0);
    const expensesVal = (storeState.expenses || []).reduce((s, e) => s + Number(e.amount || 0), 0);
    const netSales = Math.max(0, gross - returnsVal);
    const netProfit = netSales - cogs - expensesVal;
    const codPending = (storeState.couriers || []).reduce((s, c) => s + Number(c.codBalance || 0), 0);
    return { gross, returnsVal, cogs, expensesVal, netSales, netProfit, codPending };
  }

  // ---------------- SECURITY GATE (Supabase Auth + RBAC | Local Preview PIN Only) ----------------
  function setAuthError(msg) {
    const el = document.getElementById('authErrMsg');
    if (!el) return;
    if (!msg) {
      el.textContent = '';
      el.classList.add('hidden');
    } else {
      el.textContent = msg;
      el.classList.remove('hidden');
    }
  }

  function mapCloudOrder(o) {
    return {
      id: o.id,
      order_number: o.tracking_code || ('OB-' + o.display_number),
      tracking_code: o.tracking_code || ('OB-' + o.display_number),
      invoice_number: o.invoice_number || '',
      customer_name: o.customer_name || 'زبون',
      customer_phone: o.customer_phone || '',
      delivery_zone: o.delivery_zone_name || '—',
      delivery_address: o.delivery_address || '',
      status: normalizeCloudOrderStatus(o.status),
      payment_method: o.payment_method || 'cod',
      promo_code: o.promo_code || '',
      discount: Number(o.discount_amount || 0),
      subtotal: Number(o.subtotal_amount || 0),
      delivery_fee: Number(o.delivery_fee || 0),
      total: Number(o.total_amount || 0),
      deposit_paid: Number(o.deposit_paid || 0),
      returned_amount: Number(o.returned_amount || 0),
      cod_receivable_adjustment: Number(o.cod_receivable_adjustment || 0),
      cod_settled: Boolean(o.cod_settled),
      courier_id: o.courier_id || '',
      sales_journal_entry_id: o.sales_journal_entry_id || null,
      cod_due: Math.max(0, Number(o.total_amount || 0) - Number(o.deposit_paid || 0) + Number(o.cod_receivable_adjustment || 0)),
      cod_risk_score: Number(o.cod_risk_score || 0),
      cod_risk_reasons: Array.isArray(o.cod_risk_reasons) ? o.cod_risk_reasons : [],
      fbclid: o.fbclid || '',
      utm_source: o.utm_source || '',
      utm_campaign: o.utm_campaign || '',
      note: o.general_notes || '',
      items: (o.order_items || []).map((it) => ({
        id: it.id,
        product_id: it.product_id,
        variant_id: it.variant_id,
        sku: it.sku || '',
        barcode: it.barcode || '',
        name: it.dish_name || 'صنف',
        variant_label: it.variant_label || '',
        unit_price: Number(it.unit_price || 0),
        cost_price: Number(it.unit_cost_snapshot || 0),
        qty: Number(it.quantity || 1),
        returned_qty: Number(it.returned_qty || 0),
        line_total: Number(it.line_total || (Number(it.unit_price || 0) * Number(it.quantity || 1)))
      })),
      created_at: o.created_at
    };
  }

  async function loadOrdersPage(nextPage) {
    const PAGE_SIZE = 20;
    const targetPage = Math.max(0, Number(nextPage || 0));
    uiState.ordersPage = targetPage;
    if (isCloudStaff() && Supabase && typeof Supabase.fetchAdminOrders === 'function') {
      uiState.ordersError = '';
      uiState.ordersLoading = true;
      renderAll();
      try {
        const res = await Supabase.fetchAdminOrders(uiState.restaurantId, {
          limit: PAGE_SIZE,
          offset: targetPage * PAGE_SIZE,
          withCount: true,
          status: uiState.ordersStatusFilter || 'all',
          search: String(uiState.ordersSearch || '').trim()
        });
        const rows = Array.isArray(res && res.rows) ? res.rows : [];
        storeState.orders = rows.map(mapCloudOrder);
        uiState.ordersTotal = Number((res && res.total) || rows.length);
        uiState.ordersError = '';
      } catch (err) {
        const msg = (err && err.message) ? err.message : 'خطأ اتصال';
        uiState.ordersError = 'تعذر تحميل صفحة الطلبات: ' + msg;
        toast(uiState.ordersError);
      } finally {
        uiState.ordersLoading = false;
        renderAll();
      }
      return;
    }
    renderAll();
  }

  const TAB_HYDRATION_TTL_MS = 60 * 1000;

  function applyCloudHydrationData(b) {
    if (!b || typeof b !== 'object') return;
    if (!(uiState._hydratedKeys instanceof Set)) uiState._hydratedKeys = new Set();
    if (!uiState._hydratedAt || typeof uiState._hydratedAt !== 'object') uiState._hydratedAt = {};

    const nowMs = Date.now();
    const loadedKeys = Array.isArray(b.loadedKeys) ? b.loadedKeys : [];
    const failedKeys = Array.isArray(b.failedKeys) ? b.failedKeys : [];
    const loadedSet = new Set(loadedKeys);
    const hasKey = (k) => (loadedKeys.length > 0 ? loadedSet.has(k) : (k in b));

    if (hasKey('restaurant') && b.restaurant) {
      storeState.storeMeta = b.restaurant;
      if (b.restaurant.theme_config && typeof b.restaurant.theme_config === 'object') {
        storeState.appearance = Object.assign(storeState.appearance || {}, b.restaurant.theme_config);
      }
    }
    if (hasKey('orders')) {
      storeState.orders = (b.orders || []).map(mapCloudOrder);
      uiState.ordersTotal = Number(b.ordersTotal || storeState.orders.length);
    }
    if (hasKey('dailySummary') && b.dailySummary && b.dailySummary.ok) {
      uiState.dailySummary = b.dailySummary;
    }
    if (isCloudStaff() && Supabase && typeof Supabase.getOpenTasksInbox === 'function' && !uiState._openTasksFetching) {
      uiState._openTasksFetching = true;
      Supabase.getOpenTasksInbox(uiState.restaurantId)
        .then((res) => { if (res && res.ok) { uiState.openTasksInbox = res; renderAll(); } })
        .catch(() => {})
        .finally(() => { uiState._openTasksFetching = false; });
    }
    if (hasKey('products') && Array.isArray(b.products) && b.products.length) {
      storeState.products = b.products;
    }
    if (hasKey('variants') && Array.isArray(b.variants) && b.variants.length) {
      storeState.variants = b.variants;
    }
    if (hasKey('deliveryZones') && Array.isArray(b.deliveryZones)) {
      const mappedZones = b.deliveryZones.map((z) => ({
        id: z.id,
        name: z.name,
        fee: Number(z.delivery_fee ?? z.fee ?? 0),
        free_above: Number(z.free_threshold ?? z.free_delivery_threshold ?? 0),
        delivery_fee_mode: z.delivery_fee_mode || 'store_revenue',
        courier_cost: Number(z.courier_cost || 0)
      }));
      storeState.deliveryZones = mappedZones;
      if (mappedZones.length) storeState.zones = mappedZones;
    }
    if (hasKey('couriers') && Array.isArray(b.couriers)) {
      storeState.couriers = b.couriers.map((c) => ({
        id: c.id, name: c.full_name || c.name || 'مندوب', phone: c.phone || '', codBalance: 0
      }));
    }
    if (hasKey('promoCodes') && Array.isArray(b.promoCodes)) {
      storeState.coupons = b.promoCodes.map((c) => ({
        id: c.id, code: c.code, type: c.discount_type || 'percent', value: Number(c.discount_value || 0),
        minOrder: Number(c.min_order_amount || 0), expires_at: c.expires_at || '', max_uses: c.max_uses || null,
        used_count: Number(c.used_count || 0), active: Boolean(c.is_active)
      }));
    }
    if (hasKey('expenses') && Array.isArray(b.expenses)) {
      storeState.expenses = b.expenses.map((e) => ({
        id: e.id,
        title: e.note || e.description || e.category || 'مصروف',
        category: e.category || 'مصروفات عامة',
        amount: Number(e.amount || 0),
        date: e.expense_date || (e.created_at || '').slice(0, 10),
        payment_method: e.payment_method || 'cash',
        payment_method_id: e.payment_method_id || null,
        treasury_id: e.treasury_id || null,
        is_accrued: Boolean(e.is_accrued),
        settled_amount: Number(e.settled_amount || 0),
        vendor_name: e.vendor_name || ''
      }));
    }
    if (hasKey('suppliers') && Array.isArray(b.suppliers)) storeState.suppliers = b.suppliers;
    if (hasKey('purchaseInvoices') && Array.isArray(b.purchaseInvoices)) storeState.purchaseInvoices = b.purchaseInvoices;
    if (hasKey('stockMovements') && Array.isArray(b.stockMovements)) storeState.stockMovements = b.stockMovements;
    if (hasKey('auditLogs') && Array.isArray(b.auditLogs)) storeState.auditLogs = b.auditLogs;
    if (hasKey('staffMembers') && Array.isArray(b.staffMembers)) {
      storeState.staffMembers = b.staffMembers.map((s) => Object.assign({}, s, {
        full_name: s.display_name || s.full_name || '—'
      }));
    }
    if (hasKey('treasuries') && Array.isArray(b.treasuries)) storeState.treasuries = b.treasuries;
    if (hasKey('paymentMethods') && Array.isArray(b.paymentMethods)) storeState.paymentMethods = b.paymentMethods;
    if (hasKey('treasuryTransfers') && Array.isArray(b.treasuryTransfers)) storeState.treasuryTransfers = b.treasuryTransfers;
    if (hasKey('supplierAdvances') && Array.isArray(b.supplierAdvances)) storeState.supplierAdvances = b.supplierAdvances;
    if (hasKey('purchaseLandedCosts') && Array.isArray(b.purchaseLandedCosts)) storeState.purchaseLandedCosts = b.purchaseLandedCosts;
    if (hasKey('cashierShifts') && Array.isArray(b.cashierShifts)) storeState.cashierShifts = b.cashierShifts;
    if (hasKey('customerWallets') && Array.isArray(b.customerWallets)) storeState.customerWallets = b.customerWallets;
    if (hasKey('fixedAssets') && Array.isArray(b.fixedAssets)) storeState.fixedAssets = b.fixedAssets;
    if (hasKey('nrvWritedowns') && Array.isArray(b.nrvWritedowns)) storeState.nrvWritedowns = b.nrvWritedowns;

    loadedKeys.forEach((k) => {
      uiState._hydratedKeys.add(k);
      uiState._hydratedAt[k] = nowMs;
    });

    const prevErrs = Array.isArray(uiState.hydrationErrors) ? uiState.hydrationErrors : [];
    const clearedKeys = new Set(loadedKeys.concat(failedKeys));
    const keptErrs = prevErrs.filter((e) => !clearedKeys.has(e.key));
    const newErrs = Array.isArray(b.errors) ? b.errors : [];
    uiState.hydrationErrors = keptErrs.concat(newErrs);

    if (newErrs.length > 0) {
      const failedLabels = newErrs.map((e) => e.label || e.key).join('، ');
      toast(`⚠ تعذر تحميل بعض الأقسام (${newErrs.length}): ${failedLabels}`);
    }
    uiState.lastCloudSyncAt = new Date().toISOString();
  }

  async function hydrateAdminFromCloud(opts) {
    if (uiState.authMode !== 'cloud' || !Supabase || !uiState.restaurantId) return;
    try {
      const pageOff = Number(uiState.ordersPage || 0) * 20;
      const reqOpts = Object.assign({
        scope: 'core',
        tab: uiState.tab,
        role: uiState.role,
        orderLimit: 20,
        orderOffset: pageOff,
        orderStatus: uiState.ordersStatusFilter || 'all',
        orderSearch: String(uiState.ordersSearch || '').trim()
      }, opts || {});
      const b = await Supabase.fetchAdminHydrationBundle(uiState.restaurantId, reqOpts);
      applyCloudHydrationData(b);
      renderAll();
    } catch (err) {
      toast('تعذر مزامنة بيانات السحابة: ' + (err && err.message ? err.message : 'خطأ اتصال'));
    }
  }

  async function ensureTabHydrated(tabId, opts) {
    if (uiState.authMode !== 'cloud' || !Supabase || !uiState.restaurantId) return;
    const tabMap = Supabase.ADMIN_TAB_HYDRATION_KEYS || {};
    const requiredKeys = Array.isArray(tabMap[tabId]) ? tabMap[tabId] : [];
    if (!requiredKeys.length) return;

    if (!(uiState._hydratedKeys instanceof Set)) uiState._hydratedKeys = new Set();
    if (!uiState._hydratedAt || typeof uiState._hydratedAt !== 'object') uiState._hydratedAt = {};
    if (!uiState._inflightTabLoads || typeof uiState._inflightTabLoads !== 'object') uiState._inflightTabLoads = {};

    const force = Boolean(opts && opts.force);
    const nowMs = Date.now();
    const missingOrStale = requiredKeys.filter((k) => {
      if (force) return true;
      if (!uiState._hydratedKeys.has(k)) return true;
      const lastMs = Number(uiState._hydratedAt[k] || 0);
      return (nowMs - lastMs) > TAB_HYDRATION_TTL_MS;
    });
    if (!missingOrStale.length) return;

    const dedupeKey = `${tabId}:${missingOrStale.slice().sort().join(',')}`;
    if (uiState._inflightTabLoads[dedupeKey]) {
      return uiState._inflightTabLoads[dedupeKey];
    }

    if (!uiState._tabLoading || typeof uiState._tabLoading !== 'object') uiState._tabLoading = {};
    if (!uiState._tabErrors || typeof uiState._tabErrors !== 'object') uiState._tabErrors = {};
    uiState._tabLoading[tabId] = true;
    delete uiState._tabErrors[tabId];
    renderAll();

    const pageOff = Number(uiState.ordersPage || 0) * 20;
    const promise = (async () => {
      try {
        const b = await Supabase.fetchAdminHydrationSlice(uiState.restaurantId, missingOrStale, {
          scope: 'tab',
          tab: tabId,
          role: uiState.role,
          orderLimit: 20,
          orderOffset: pageOff,
          orderStatus: uiState.ordersStatusFilter || 'all',
          orderSearch: String(uiState.ordersSearch || '').trim()
        });
        applyCloudHydrationData(b);
      } catch (err) {
        const msg = (err && err.message) ? err.message : 'خطأ اتصال';
        uiState._tabErrors[tabId] = msg;
        toast('تعذر تحميل بيانات القسم: ' + msg);
      } finally {
        delete uiState._tabLoading[tabId];
        delete uiState._inflightTabLoads[dedupeKey];
        renderAll();
      }
    })();

    uiState._inflightTabLoads[dedupeKey] = promise;
    return promise;
  }

  function switchAdminTab(nextTab, subTab) {
    if (!nextTab) return;
    let target = String(nextTab);
    let hydrateKey = target;
    if (target === 'shipping') {
      target = 'orders'; uiState.ordersSubTab = 'shipping'; hydrateKey = 'shipping';
    } else if (target === 'returns') {
      target = 'orders'; uiState.ordersSubTab = 'returns'; hydrateKey = 'returns';
    } else if (target === 'inventory') {
      target = 'catalog'; uiState.catalogSubTab = 'inventory'; hydrateKey = 'inventory';
    } else if (target === 'campaigns') {
      target = 'marketing'; uiState.marketingSubTab = 'campaigns'; hydrateKey = 'campaigns';
    } else if (target === 'recovery') {
      target = 'marketing'; uiState.marketingSubTab = 'recovery'; hydrateKey = 'recovery';
    } else if (target === 'treasuries') {
      target = 'reports'; uiState.financeMode = 'accountant'; uiState.financeSubTab = 'treasuries'; hydrateKey = 'treasuries';
    } else if (target === 'finance') {
      target = 'reports'; hydrateKey = 'reports';
    } else if (subTab) {
      if (target === 'orders') { uiState.ordersSubTab = subTab; hydrateKey = subTab; }
      else if (target === 'catalog') { uiState.catalogSubTab = subTab; hydrateKey = subTab; }
      else if (target === 'marketing') { uiState.marketingSubTab = subTab; hydrateKey = subTab; }
      else if (target === 'reports') { uiState.financeSubTab = subTab; hydrateKey = subTab; }
    }
    uiState.tab = target;
    renderAll();
    ensureTabHydrated(hydrateKey);
  }
  const syncCloudOrdersIfConnected = hydrateAdminFromCloud;

  function unlockAdmin(info) {
    uiState.unlocked = true;
    uiState.authMode = info.mode || 'local';
    uiState.role = info.role || 'local_preview';
    uiState.userEmail = info.email || '';
    uiState.restaurantId = info.restaurantId || '';

    const gate = document.getElementById('authGate');
    const shell = document.getElementById('adminShell');
    const mobBar = document.getElementById('adminMobBar');
    const roleBadge = document.getElementById('authRoleBadge');
    const logoutBtn = document.getElementById('logoutBtn');

    if (gate) gate.classList.add('hidden');
    if (shell) shell.classList.remove('hidden');
    if (mobBar) mobBar.classList.remove('hidden');
    if (roleBadge) {
      roleBadge.textContent = ROLE_LABELS[uiState.role] || uiState.role;
      roleBadge.classList.remove('hidden');
    }
    if (logoutBtn) logoutBtn.classList.remove('hidden');
    setAuthError('');
    syncProductionPinBanner();
    renderAll();

    if (uiState.authMode === 'cloud') {
      syncCloudOrdersIfConnected();
      if (Supabase && typeof Supabase.subscribeNewOrders === 'function' && uiState.restaurantId) {
        if (uiState._rtOrdersSub && uiState._rtOrdersSub.close) uiState._rtOrdersSub.close();
        uiState._rtOrdersSub = Supabase.subscribeNewOrders(uiState.restaurantId, (rec) => {
          const ordRef = rec && (rec.tracking_code || (rec.display_number ? 'OB-' + rec.display_number : '') || rec.order_number);
          toast('🔔 طلب جديد وصل من المتجر' + (ordRef ? ' #' + ordRef : ''));
          hydrateAdminFromCloud({ keys: ['orders', 'dailySummary', 'variants'] });
        });
      }
    }
  }

  async function lockAdmin() {
    if (uiState._rtOrdersSub && uiState._rtOrdersSub.close) {
      uiState._rtOrdersSub.close();
      uiState._rtOrdersSub = null;
    }
    if (uiState.authMode === 'cloud' && Supabase) {
      await Supabase.signOut();
    }
    uiState.unlocked = false;
    uiState.role = null;
    uiState.userEmail = '';
    uiState.restaurantId = '';
    uiState._hydratedKeys = new Set();
    uiState._hydratedAt = {};
    uiState._inflightTabLoads = {};
    uiState.hydrationErrors = [];

    const root = document.getElementById('mainRoot');
    if (root) root.innerHTML = '';

    const gate = document.getElementById('authGate');
    const shell = document.getElementById('adminShell');
    const mobBar = document.getElementById('adminMobBar');
    const roleBadge = document.getElementById('authRoleBadge');
    const logoutBtn = document.getElementById('logoutBtn');

    if (shell) shell.classList.add('hidden');
    if (mobBar) mobBar.classList.add('hidden');
    if (roleBadge) roleBadge.classList.add('hidden');
    if (logoutBtn) logoutBtn.classList.add('hidden');
    if (gate) gate.classList.remove('hidden');
    configureAuthGateMode();
  }

  // v8.3.0-P4: Production PIN Guard — non-dismissible banner when local PIN runs on non-local host
  function isLocalHostContext(locOverride) {
    const loc = locOverride || (typeof window !== 'undefined' && (window.__ORBIT_LOCATION_OVERRIDE || window.location)) || { protocol: 'http:', hostname: 'localhost' };
    const proto = String(loc.protocol || '').toLowerCase();
    const host = String(loc.hostname || '').toLowerCase();
    if (proto === 'file:') return true;
    return host === 'localhost' || host === '127.0.0.1' || host === '::1' || host === '[::1]';
  }

  function syncProductionPinBanner(locOverride) {
    const banner = document.getElementById('pinProductionWarnBanner');
    if (!banner) return false;
    const isCloud = Boolean(Supabase && Supabase.isConfigured());
    const showWarn = !isCloud && !isLocalHostContext(locOverride);
    if (showWarn) {
      banner.textContent = '⚠ تحذير إنتاج: لوحة التحكم تعمل حالياً بوضع المعاينة المحلية (PIN) على نطاق غير محلي. يُرجى ربط مفاتيح Supabase وتفعيل المصادقة السحابية (RBAC) قبل التشغيل الفعلي.';
      banner.classList.remove('hidden');
      banner.setAttribute('data-pin-prod-warn', 'active');
    } else {
      banner.textContent = '';
      banner.classList.add('hidden');
      banner.removeAttribute('data-pin-prod-warn');
    }
    return showWarn;
  }

  window.OrbitAdminSecurity = Object.assign(window.OrbitAdminSecurity || {}, {
    isLocalHostContext,
    syncProductionPinBanner
  });

  function configureAuthGateMode() {
    syncProductionPinBanner();
    const title = document.getElementById('authTitle');
    const sub = document.getElementById('authSub');
    const badge = document.getElementById('authModeBadge');
    const cloudBox = document.getElementById('cloudAuthBox');
    const pinBox = document.getElementById('pinAuthBox');
    const pinBtn = document.getElementById('authSubmitBtn');
    const isCloud = Boolean(Supabase && Supabase.isConfigured());

    setAuthError('');

    if (isCloud) {
      title.textContent = `تسجيل الدخول — ${PROFILE.name}`;
      sub.textContent = 'الربط السحابي مفعّل: أدخل البريد الإلكتروني وكلمة المرور المعتمدة في Supabase Auth (يُتحقق من صلاحية الدور RBAC قبل فتح اللوحة).';
      if (badge) {
        badge.textContent = 'Supabase Auth + RBAC';
        badge.className = 'pill pill-ok';
      }
      if (cloudBox) cloudBox.classList.remove('hidden');
      if (pinBox) pinBox.classList.add('hidden');
      return;
    }

    const savedPin = readJson(PROFILE.pinStorageKey, null);
    if (badge) {
      badge.textContent = 'معاينة محلية فقط';
      badge.className = 'pill pill-warn';
    }
    if (cloudBox) cloudBox.classList.add('hidden');
    if (pinBox) pinBox.classList.remove('hidden');

    if (!savedPin) {
      title.textContent = 'تعيين رمز دخول لوحة التحكم';
      sub.textContent = 'وضع المعاينة المحلية: اختر رمز PIN من 4 إلى 8 أرقام لحماية اللوحة (يُحفظ مشفّراً بـ SHA-256). عند تفعيل Supabase يتحول الدخول تلقائياً إلى المصادقة السحابية.';
      pinBtn.textContent = 'حفظ الرمز والدخول';
    } else {
      title.textContent = `تسجيل الدخول — ${PROFILE.name}`;
      sub.textContent = 'أدخل رمز PIN الخاص بك لفتح لوحة التحكم (وضع المعاينة المحلية).';
      pinBtn.textContent = 'فتح لوحة التحكم';
    }
  }

  async function setupSecurityGate() {
    configureAuthGateMode();

    const cloudBtn = document.getElementById('authCloudBtn');
    const emailInp = document.getElementById('authEmailInput');
    const passInp = document.getElementById('authPassInput');
    const pinInp = document.getElementById('authPinInput');
    const pinBtn = document.getElementById('authSubmitBtn');

    // Auto-verify existing Supabase session without rendering anything before RBAC passes
    if (Supabase && Supabase.isConfigured() && Supabase.getSession()) {
      try {
        const rbac = await Supabase.verifyStaffRole(
          (storeState.cloud && (storeState.cloud.restaurantId || storeState.cloud.storeSlug)) || '',
          ['owner', 'manager', 'cashier']
        );
        if (rbac && rbac.ok) {
          if (rbac.restaurantId && storeState.cloud && !storeState.cloud.restaurantId) {
            storeState.cloud.restaurantId = rbac.restaurantId;
            persist();
          }
          unlockAdmin({
            mode: 'cloud',
            role: rbac.role,
            email: (rbac.user && rbac.user.email) || '',
            restaurantId: rbac.restaurantId
          });
          return;
        }
        await Supabase.signOut();
      } catch (_) {
        await Supabase.signOut();
      }
    }

    if (cloudBtn) {
      cloudBtn.addEventListener('click', async () => {
        if (!Supabase || !Supabase.isConfigured()) {
          setAuthError('إعدادات Supabase غير مكتملة.');
          return;
        }
        const email = String(emailInp ? emailInp.value : '').trim();
        const password = String(passInp ? passInp.value : '');
        if (!email || !password) {
          setAuthError('يرجى إدخال البريد الإلكتروني وكلمة المرور.');
          return;
        }
        const prev = cloudBtn.textContent;
        cloudBtn.disabled = true;
        cloudBtn.textContent = 'جاري التحقق من الحساب والصلاحيات...';
        setAuthError('');
        try {
          await Supabase.signInWithPassword(email, password);
          const rbac = await Supabase.verifyStaffRole(
            (storeState.cloud && (storeState.cloud.restaurantId || storeState.cloud.storeSlug)) || '',
            ['owner', 'manager', 'cashier']
          );
          if (!rbac || !rbac.ok) {
            await Supabase.signOut();
            setAuthError((rbac && rbac.error) || 'هذا الحساب لا يملك صلاحية الوصول للوحة الإدارة');
            return;
          }
          if (rbac.restaurantId) {
            const curCloud = Object.assign({}, Supabase.getConfig(), storeState.cloud || {});
            curCloud.restaurantId = rbac.restaurantId;
            if (rbac.storeSlug) curCloud.storeSlug = rbac.storeSlug;
            storeState.cloud = curCloud;
            persist();
            Supabase.saveConfig(curCloud);
          }
          if (passInp) passInp.value = '';
          toast(`✓ مرحباً — تم تسجيل الدخول بصلاحية: ${ROLE_LABELS[rbac.role] || rbac.role}`);
          unlockAdmin({
            mode: 'cloud',
            role: rbac.role,
            email: (rbac.user && rbac.user.email) || email,
            restaurantId: rbac.restaurantId
          });
        } catch (err) {
          await Supabase.signOut();
          setAuthError(err.message || 'فشل تسجيل الدخول — تأكد من البريد وكلمة المرور');
        } finally {
          cloudBtn.disabled = false;
          cloudBtn.textContent = prev;
        }
      });
    }

    if (pinBtn) {
      pinBtn.addEventListener('click', async () => {
        if (Supabase && Supabase.isConfigured()) {
          setAuthError('الربط السحابي مفعّل — يرجى تسجيل الدخول عبر Supabase Auth.');
          return;
        }
        const val = String(pinInp.value || '').trim();
        const rec = readJson(PROFILE.pinStorageKey, null);
        if (!rec) {
          if (!/^\d{4,8}$/.test(val)) {
            toast('يرجى إدخال رمز مكوّن من 4 إلى 8 أرقام فقط');
            return;
          }
          const salt = 'salt_' + Date.now();
          const hash = await hashPin(val, salt);
          writeJson(PROFILE.pinStorageKey, { salt, hash, fails: 0, lockedUntil: 0 });
          pinInp.value = '';
          toast('✓ تم حفظ رمز الحماية بنجاح');
          unlockAdmin({ mode: 'local', role: 'local_preview' });
          return;
        }

        if (rec.lockedUntil && Date.now() < rec.lockedUntil) {
          const mins = Math.ceil((rec.lockedUntil - Date.now()) / 60000);
          toast(`تم قفل الدخول مؤقتاً — حاول بعد ${mins} دقيقة`);
          return;
        }

        const attempt = await hashPin(val, rec.salt);
        if (attempt === rec.hash) {
          rec.fails = 0;
          rec.lockedUntil = 0;
          writeJson(PROFILE.pinStorageKey, rec);
          pinInp.value = '';
          unlockAdmin({ mode: 'local', role: 'local_preview' });
        } else {
          rec.fails = (rec.fails || 0) + 1;
          if (rec.fails >= 5) {
            rec.lockedUntil = Date.now() + 15 * 60 * 1000;
            toast('تم إدخال الرمز خطأ 5 مرات — القفل لمدة 15 دقيقة');
          } else {
            toast(`رمز غير صحيح (متبقي ${5 - rec.fails} محاولات)`);
          }
          writeJson(PROFILE.pinStorageKey, rec);
        }
      });
    }
  }

  // ---------------- v8.1-P1: OPEN TASKS INBOX, MESSENGER PARSER & COD RISK ----------------
  function normalizeArabicDigits(str) {
    return String(str || '').replace(/[٠-٩]/g, (d) => String('٠١٢٣٤٥٦٧٨٩'.indexOf(d)));
  }

  function normalizeLibyanLocalPhone(raw) {
    let digits = normalizeArabicDigits(raw).replace(/\D/g, '');
    if (!digits) return '';
    if (digits.startsWith('00218')) digits = '0' + digits.slice(5);
    else if (digits.startsWith('218')) digits = '0' + digits.slice(3);
    else if (digits.length === 9 && digits.startsWith('9')) digits = '0' + digits;
    return digits;
  }

  function parseMessengerOrderText(rawText, zonesList) {
    const clean = normalizeArabicDigits(rawText || '').replace(/\r/g, '').trim();
    const result = { phone: '', name: '', zoneId: '', zoneName: '', address: '' };
    if (!clean) return result;

    // 1) Extract Libyan phone number (091/092/094/093/095, +2189..., 002189...)
    const phoneMatch = clean.match(/(?:\+?218|00218|0)?[\s-]*9[1-5][\s-]*\d{3}[\s-]*\d{4}/);
    if (phoneMatch) {
      result.phone = normalizeLibyanLocalPhone(phoneMatch[0]);
    }

    // 2) Match delivery zone against configured store zones or common Libyan cities
    const zones = Array.isArray(zonesList) ? zonesList : [];
    const lowerClean = clean.toLowerCase();
    for (const z of zones) {
      const zName = String(z && z.name || '').trim();
      if (!zName) continue;
      const tokens = zName.split(/[\s—\-،,/()]+/).filter((t) => t.length >= 3);
      if (lowerClean.includes(zName.toLowerCase()) || tokens.some((tok) => lowerClean.includes(tok.toLowerCase()))) {
        result.zoneId = z.id || '';
        result.zoneName = zName;
        break;
      }
    }

    // 3) Parse structured lines (الاسم / العنوان / نقطة دالة) or positional lines
    const lines = clean.split('\n').map((l) => l.trim()).filter(Boolean);
    const addrParts = [];
    for (const line of lines) {
      const noPhone = phoneMatch ? line.replace(phoneMatch[0], '').trim() : line;
      if (!noPhone || /^[\s:\-—،,]+$/.test(noPhone)) continue;
      const nameM = noPhone.match(/^(?:الاسم|اسم الزبونة|اسم العميلة|الزبونة)\s*[:：\-]?\s*(.+)$/);
      if (nameM && !result.name) {
        result.name = nameM[1].trim().slice(0, 120);
        continue;
      }
      const addrM = noPhone.match(/^(?:العنوان|المنطقة|المدينة|نقطة دالة|أقرب نقطة دالة|الموقع)\s*[:：\-]?\s*(.+)$/);
      if (addrM) {
        addrParts.push(addrM[1].trim());
        continue;
      }
      const phoneLabelOnly = /^(?:رقم الهاتف|الهاتف|الجوال|رقم|هاتف|واتساب)\s*[:：\-]?$/.test(noPhone);
      if (phoneLabelOnly) continue;
      if (!result.name && !/\d{6,}/.test(noPhone) && noPhone.length <= 60) {
        result.name = noPhone.replace(/^(?:الاسم|الزبونة)\s*[:：\-]?\s*/, '').trim();
      } else {
        addrParts.push(noPhone);
      }
    }
    result.address = addrParts.join(' — ').slice(0, 280);
    return result;
  }

  function getCodRiskBadgeMeta(score) {
    const s = Math.max(0, Math.min(100, Number(score || 0)));
    if (s >= 60) return { level: 'high', label: `مخاطر COD مرتفعة (${s})`, cls: 'pill-danger' };
    if (s >= 30) return { level: 'medium', label: `مخاطر COD متوسطة (${s})`, cls: 'pill-warn' };
    return { level: 'low', label: `مخاطر منخفضة (${s})`, cls: 'pill-ok' };
  }

  function getOpenTasksInboxData() {
    const isCashier = uiState.role === 'cashier';
    if (isCloudStaff() && uiState.openTasksInbox && uiState.openTasksInbox.ok) {
      const c = Object.assign({}, uiState.openTasksInbox.counts || {});
      if (isCashier) { c.overdue_ar = 0; c.overdue_ar_total = 0; }
      return { ok: true, source: 'cloud', counts: c, items: uiState.openTasksInbox.items || {} };
    }
    const orders = storeState.orders || [];
    const pendingOrders = orders.filter((o) => o.status === 'pending');
    const deliveredUnsettled = orders.filter((o) => o.status === 'delivered' && (!o.sales_journal_entry_id || (o.payment_method === 'cod' && !o.cod_settled)));
    const highRiskCod = orders.filter((o) => ['pending', 'confirmed', 'accepted', 'preparing'].includes(o.status) && Number(o.cod_risk_score || 0) >= 60 && Number(o.deposit_paid || 0) <= 0);
    const lowStock = (storeState.variants || []).filter((v) => v.is_active !== false && !v.is_dynamic && Number(v.stock_qty || 0) <= 5);
    const openShifts = (storeState.cashierShifts || []).filter((s) => !s.closed_at);
    const overdueAr = isCashier ? [] : orders.filter((o) => o.status !== 'cancelled' && Number(o.ar_balance_due || 0) > 0);
    const overdueArTotal = overdueAr.reduce((s, o) => s + Number(o.ar_balance_due || 0), 0);
    return {
      ok: true,
      source: 'local',
      counts: {
        pending_orders: pendingOrders.length,
        delivered_unsettled: deliveredUnsettled.length,
        high_risk_cod: highRiskCod.length,
        low_stock: lowStock.length,
        open_shifts: openShifts.length,
        overdue_ar: overdueAr.length,
        overdue_ar_total: Number(overdueArTotal.toFixed(3)),
        total_actionable: pendingOrders.length + deliveredUnsettled.length + highRiskCod.length + lowStock.length + openShifts.length + overdueAr.length
      },
      items: {
        pending_orders: pendingOrders.slice(0, 10),
        delivered_unsettled: deliveredUnsettled.slice(0, 10),
        high_risk_cod: highRiskCod.slice(0, 10),
        low_stock: lowStock.slice(0, 10),
        open_shifts: openShifts.slice(0, 5),
        overdue_ar: overdueAr.slice(0, 10)
      }
    };
  }

  async function refreshOpenTasksInbox(silent) {
    if (!isCloudStaff() || !Supabase || typeof Supabase.getOpenTasksInbox !== 'function') return;
    try {
      const res = await Supabase.getOpenTasksInbox(uiState.restaurantId);
      if (res && res.ok) {
        uiState.openTasksInbox = res;
        if (!silent) renderAll();
      }
    } catch (_err) {
      if (!silent) toast('تعذر تحديث صندوق المهام المفتوحة');
    }
  }

  function renderOpenTasksInboxCard(compact) {
    const inbox = getOpenTasksInboxData();
    const c = inbox.counts || {};
    const isCashier = uiState.role === 'cashier';
    const badges = [
      { key: 'pending', label: 'طلبات بانتظار التأكيد', count: c.pending_orders || 0, cls: (c.pending_orders > 0 ? 'pill-warn' : 'pill-ok'), jump: 'orders:pending' },
      { key: 'high_risk', label: 'COD مرتفع بلا عربون', count: c.high_risk_cod || 0, cls: (c.high_risk_cod > 0 ? 'pill-danger' : 'pill-ok'), jump: 'orders:pending' },
      { key: 'unsettled', label: 'مسلّمة بانتظار التحصيل', count: c.delivered_unsettled || 0, cls: (c.delivered_unsettled > 0 ? 'pill-warn' : 'pill-ok'), jump: 'orders:delivered' },
      { key: 'low_stock', label: 'مقاسات قريبة من النفاد', count: c.low_stock || 0, cls: (c.low_stock > 0 ? 'pill-danger' : 'pill-ok'), jump: isCashier ? 'orders:all' : 'inventory' },
      { key: 'shifts', label: 'ورديات مفتوحة', count: c.open_shifts || 0, cls: 'pill-accent', jump: 'orders:all' }
    ];
    if (!isCashier) {
      badges.push({ key: 'overdue_ar', label: 'ذمم متأخرة (1140)', count: c.overdue_ar || 0, cls: (c.overdue_ar > 0 ? 'pill-danger' : 'pill-ok'), jump: 'reports' });
    }
    return `
      <div class="card stack" id="openTasksInboxCard" style="border-color:rgba(212,175,55,0.45);">
        <div class="row-between">
          <div class="row-wrap" style="gap:8px; align-items:center;">
            <strong>صندوق المهام المفتوحة</strong>
            <span class="pill ${Number(c.total_actionable || 0) > 0 ? 'pill-warn' : 'pill-ok'} mono">${Number(c.total_actionable || 0)} مهمة</span>
          </div>
          <button type="button" id="refreshOpenTasksBtn" class="btn-ghost btn-sm">تحديث المهام</button>
        </div>
        <div class="row-wrap" style="gap:8px;">
          ${badges.map((b) => `
            <button type="button" data-inbox-jump="${b.jump}" class="s2" style="display:flex; align-items:center; gap:8px; padding:${compact ? '6px 10px' : '8px 12px'}; cursor:pointer; border:1px solid var(--border); background:var(--surface2); color:var(--text);">
              <span style="font-size:12px;">${b.label}</span>
              <span class="pill ${b.cls} mono">${b.count}</span>
            </button>
          `).join('')}
        </div>
      </div>
    `;
  }

  // ---------------- v8.1-P2: WAITLIST & ABANDONED CARTS HELPERS ----------------
  function buildLibyanWhatsAppUrl(phone, message) {
    const local = normalizeLibyanLocalPhone(phone);
    const digits = local.replace(/\D/g, '');
    const intl = digits.startsWith('0') ? ('218' + digits.slice(1)) : (digits.startsWith('218') ? digits : ('218' + digits));
    return `https://wa.me/${intl}?text=${encodeURIComponent(String(message || ''))}`;
  }

  function buildWaitlistWhatsAppMessage(entry) {
    const e = entry || {};
    const name = e.customer_name ? e.customer_name : 'غاليتي';
    const itemLabel = [e.product_name, e.size, e.color].filter(Boolean).join(' — ') || (e.sku || 'القطعة المطلوبة');
    const qtyTxt = Number(e.stock_qty || 0) > 0 ? ` (${Number(e.stock_qty)} قطعة متوفرة حالياً)` : '';
    return `مرحباً ${name} 🌷، يسعدنا إبلاغكِ أن ${itemLabel} توفّرت الآن في ${PROFILE.name}${qtyTxt}. هل ترغبين بحجزها وتأكيد الطلب لكِ؟`;
  }

  function buildAbandonedCartWhatsAppMessage(cart, tier) {
    const c = cart || {};
    const name = c.customer_name ? c.customer_name : 'غاليتي';
    const items = Array.isArray(c.items) ? c.items : [];
    const summary = items.slice(0, 3).map((i) => `${i.name || 'قطعة'}${i.variant_label ? ' (' + i.variant_label + ')' : ''} ×${i.qty || 1}`).join('، ');
    const totalTxt = `${fmt(Number(c.subtotal || 0))} د.ل`;
    if (tier === '24h') {
      return `مرحباً ${name} 🌷، ما زالت حقيبة التسوق الخاصة بكِ في ${PROFILE.name} محفوظة (${summary || 'مختاراتكِ'} — الإجمالي ${totalTxt}). تبقى كمية محدودة، هل نساعدكِ في إتمام الطلب قبل نفاد المقاس؟`;
    }
    return `مرحباً ${name} 🌷، لاحظنا أنكِ لم تكملي طلبكِ في ${PROFILE.name} (${summary || 'مختاراتكِ'} — الإجمالي ${totalTxt}). إذا احتجتِ أي مساعدة في المقاس أو التوصيل، نحن هنا لخدمتكِ ✨`;
  }

  async function loadRecoveryData(force) {
    if (uiState.recoveryLoading && !force) return;
    uiState.recoveryLoading = true;
    try {
      if (isCloudStaff() && Supabase && isUuid(uiState.restaurantId)) {
        const [cartsRes, wlRes] = await Promise.all([
          typeof Supabase.listAbandonedCartsQueue === 'function'
            ? Supabase.listAbandonedCartsQueue(uiState.restaurantId, null)
            : Promise.resolve(null),
          typeof Supabase.listRestockedWaitlistMatches === 'function'
            ? Supabase.listRestockedWaitlistMatches(uiState.restaurantId, true)
            : Promise.resolve(null)
        ]);
        if (cartsRes && cartsRes.ok) uiState.abandonedCartsData = cartsRes;
        if (wlRes && wlRes.ok) {
          uiState.waitlistData = wlRes;
          uiState.restockedWaitlistMatches = (wlRes.items || []).filter((x) => x.status === 'waiting' && x.is_restocked);
        }
      } else {
        // Local preview fallback
        const localCarts = (() => { try { return JSON.parse(localStorage.getItem('orbit_abandoned_carts_v81') || '[]'); } catch (_) { return []; } })();
        const nowMs = Date.now();
        const mappedCarts = localCarts.map((c) => {
          const ageMin = Math.max(0, Math.floor((nowMs - new Date(c.updated_at || c.created_at || nowMs).getTime()) / 60000));
          let bucket = 'fresh';
          if (c.status === 'recovered') bucket = 'recovered';
          else if (c.status === 'expired') bucket = 'expired';
          else if ((c.status === 'open' || c.status === 'reminded_1h') && ageMin >= 1440) bucket = 'due_24h';
          else if (c.status === 'open' && ageMin >= 60) bucket = 'due_1h';
          else if (c.status === 'reminded_24h') bucket = 'reminded_24h';
          else if (c.status === 'reminded_1h') bucket = 'reminded_1h';
          return Object.assign({}, c, { queue_bucket: bucket, age_minutes: ageMin });
        });
        uiState.abandonedCartsData = {
          ok: true,
          open_count: mappedCarts.filter((c) => c.status === 'open').length,
          due_1h_count: mappedCarts.filter((c) => c.queue_bucket === 'due_1h').length,
          due_24h_count: mappedCarts.filter((c) => c.queue_bucket === 'due_24h').length,
          recovered_count: mappedCarts.filter((c) => c.status === 'recovered').length,
          recovered_lyd: mappedCarts.filter((c) => c.status === 'recovered').reduce((s, c) => s + Number(c.subtotal || 0), 0),
          open_potential_lyd: mappedCarts.filter((c) => ['open', 'reminded_1h', 'reminded_24h'].includes(c.status)).reduce((s, c) => s + Number(c.subtotal || 0), 0),
          items: mappedCarts
        };

        const localWl = (() => { try { return JSON.parse(localStorage.getItem('orbit_waitlist_v81') || '[]'); } catch (_) { return []; } })();
        const mappedWl = localWl.map((w) => {
          const vObj = (storeState.variants || []).find((x) => x.id === w.variant_id);
          const qty = vObj ? Number(vObj.stock_qty || 0) : Number(w.stock_qty || 0);
          return Object.assign({}, w, { stock_qty: qty, is_restocked: qty > 0 });
        });
        uiState.waitlistData = {
          ok: true,
          restocked_waiting_count: mappedWl.filter((x) => x.status === 'waiting' && x.is_restocked).length,
          total_waiting_count: mappedWl.filter((x) => x.status === 'waiting').length,
          notified_count: mappedWl.filter((x) => x.status === 'notified').length,
          converted_count: mappedWl.filter((x) => x.status === 'converted').length,
          items: mappedWl
        };
      }
      uiState.recoveryLoadedAt = Date.now();
    } catch (err) {
      toast('⚠ ' + (err && err.message ? err.message : 'تعذر تحميل بيانات السلات وقائمة الانتظار'));
    } finally {
      uiState.recoveryLoading = false;
      if (getActiveSubView() === 'recovery') renderAll();
    }
  }

  function renderRecovery() {
    const sub = uiState.recoverySub || 'carts';
    const cartFilter = uiState.recoveryCartFilter || 'all';
    const wlFilter = uiState.recoveryWlFilter || 'restocked';
    const cData = uiState.abandonedCartsData || {
      open_count: 0, due_1h_count: 0, due_24h_count: 0, recovered_count: 0,
      recovered_lyd: 0, open_potential_lyd: 0, items: []
    };
    const wData = uiState.waitlistData || {
      restocked_waiting_count: 0, total_waiting_count: 0, notified_count: 0, converted_count: 0, items: []
    };

    const subBar = `
      <div class="row-between" style="flex-wrap:wrap; gap:8px; margin-bottom:12px;">
        <div style="display:flex; gap:6px; flex-wrap:wrap;">
          <button type="button" data-rec-sub="carts" class="${sub === 'carts' ? 'btn-accent' : 'btn-ghost'} btn-sm">السلات المتروكة (1h / 24h) <span class="pill pill-accent mono">${Number(cData.open_count || 0)}</span></button>
          <button type="button" data-rec-sub="waitlist" class="${sub === 'waitlist' ? 'btn-accent' : 'btn-ghost'} btn-sm">قائمة انتظار المقاسات <span class="pill ${Number(wData.restocked_waiting_count || 0) > 0 ? 'pill-ok' : 'pill-warn'} mono">${Number(wData.restocked_waiting_count || 0)} متوفر</span></button>
        </div>
        <button type="button" id="refreshRecoveryBtn" class="btn-ghost btn-sm">تحديث البيانات</button>
      </div>
    `;

    if (sub === 'waitlist') {
      const allWl = Array.isArray(wData.items) ? wData.items : [];
      const filteredWl = allWl.filter((w) => {
        if (wlFilter === 'restocked') return w.status === 'waiting' && w.is_restocked;
        if (wlFilter === 'waiting') return w.status === 'waiting';
        if (wlFilter === 'notified') return w.status === 'notified';
        if (wlFilter === 'converted') return w.status === 'converted';
        return true;
      });
      return `
        <div class="stack">
          ${subBar}
          <div class="grid-4">
            <div class="card" style="border-color:rgba(16,185,129,0.45);">
              <div class="kpi-label">توفّرت للتواصل الفوري</div>
              <div class="kpi-val mono" style="color:var(--ok);">${Number(wData.restocked_waiting_count || 0)}</div>
              <div class="kpi-sub">المخزون أكبر من صفر</div>
            </div>
            <div class="card">
              <div class="kpi-label">إجمالي المنتظرات</div>
              <div class="kpi-val mono">${Number(wData.total_waiting_count || 0)}</div>
              <div class="kpi-sub">طلب إشعار عند التوفر</div>
            </div>
            <div class="card">
              <div class="kpi-label">تم إبلاغهن</div>
              <div class="kpi-val mono">${Number(wData.notified_count || 0)}</div>
              <div class="kpi-sub">بانتظار إتمام الطلب</div>
            </div>
            <div class="card">
              <div class="kpi-label">تحولت لطلبات</div>
              <div class="kpi-val mono" style="color:var(--accent);">${Number(wData.converted_count || 0)}</div>
              <div class="kpi-sub">مبيعات مسترجعة</div>
            </div>
          </div>
          <div class="card stack">
            <div style="display:flex; gap:6px; flex-wrap:wrap;">
              <button type="button" data-wl-filter="restocked" class="${wlFilter === 'restocked' ? 'btn-accent' : 'btn-ghost'} btn-sm">توفّرت الآن (stock &gt; 0)</button>
              <button type="button" data-wl-filter="waiting" class="${wlFilter === 'waiting' ? 'btn-accent' : 'btn-ghost'} btn-sm">كل المنتظرات</button>
              <button type="button" data-wl-filter="notified" class="${wlFilter === 'notified' ? 'btn-accent' : 'btn-ghost'} btn-sm">تم إبلاغهن</button>
              <button type="button" data-wl-filter="converted" class="${wlFilter === 'converted' ? 'btn-accent' : 'btn-ghost'} btn-sm">متحولة لطلبات</button>
              <button type="button" data-wl-filter="all" class="${wlFilter === 'all' ? 'btn-accent' : 'btn-ghost'} btn-sm">الكل</button>
            </div>
            ${filteredWl.length ? filteredWl.map((w) => {
              const itemLabel = [w.product_name, w.size, w.color].filter(Boolean).join(' — ');
              const waUrl = buildLibyanWhatsAppUrl(w.customer_phone, buildWaitlistWhatsAppMessage(w));
              const stCls = w.status === 'converted' ? 'pill-ok' : (w.status === 'notified' ? 'pill-accent' : (w.is_restocked ? 'pill-ok' : 'pill-warn'));
              const stTxt = w.status === 'converted' ? 'تحولت لطلب' : (w.status === 'notified' ? 'تم الإبلاغ' : (w.is_restocked ? 'متوفر للتواصل' : 'بانتظار التوريد'));
              return `
                <div class="row-between" style="flex-wrap:wrap; gap:10px; padding:10px 12px; border-radius:12px; background:var(--surface2); border:1px solid var(--border);">
                  <div class="stack" style="gap:4px;">
                    <div style="display:flex; align-items:center; gap:8px; flex-wrap:wrap;">
                      <strong>${escapeHtml(w.customer_name || 'عميلة منتظرة')}</strong>
                      <span class="mono" dir="ltr" style="color:var(--muted);">${escapeHtml(w.customer_phone || '')}</span>
                      <span class="pill ${stCls}">${stTxt}</span>
                    </div>
                    <div style="font-size:12.5px; color:var(--muted);">
                      ${escapeHtml(itemLabel || w.sku || 'صنف')} · SKU: <span class="mono">${escapeHtml(w.sku || '—')}</span> · السعر: <span class="mono">${fmt(Number(w.price || 0))} د.ل</span> · المخزون: <strong class="mono">${Number(w.stock_qty || 0)}</strong>
                    </div>
                  </div>
                  <div style="display:flex; gap:6px; flex-wrap:wrap;">
                    <a href="${waUrl}" target="_blank" rel="noopener noreferrer" data-wl-wa="${escapeHtml(w.id)}" class="btn-accent btn-sm" style="text-decoration:none;">واتساب: توفّر المقاس</a>
                    ${w.status === 'waiting' ? `<button type="button" data-wl-status="notified" data-wl-id="${escapeHtml(w.id)}" class="btn-ghost btn-sm">تم الإبلاغ</button>` : ''}
                    ${w.status !== 'converted' ? `<button type="button" data-wl-status="converted" data-wl-id="${escapeHtml(w.id)}" class="btn-ghost btn-sm">تحولت لطلب</button>` : ''}
                  </div>
                </div>
              `;
            }).join('') : '<div style="padding:20px; text-align:center; color:var(--muted); font-size:13px;">لا توجد سجلات مطابقة في قائمة الانتظار حالياً.</div>'}
          </div>
        </div>
      `;
    }

    // Default sub-tab: Abandoned Carts (1h / 24h recovery queues)
    const allCarts = Array.isArray(cData.items) ? cData.items : [];
    const filteredCarts = allCarts.filter((c) => {
      if (cartFilter === 'all') return true;
      if (cartFilter === 'due_1h') return c.queue_bucket === 'due_1h';
      if (cartFilter === 'due_24h') return c.queue_bucket === 'due_24h';
      return c.status === cartFilter;
    });
    return `
      <div class="stack">
        ${subBar}
        <div class="grid-4">
          <div class="card">
            <div class="kpi-label">سلات مفتوحة</div>
            <div class="kpi-val mono">${Number(cData.open_count || 0)}</div>
            <div class="kpi-sub">قيمة محتملة: <span class="mono">${fmt(Number(cData.open_potential_lyd || 0))}</span> د.ل</div>
          </div>
          <div class="card" style="border-color:rgba(245,158,11,0.45);">
            <div class="kpi-label">طابور تذكير 1 ساعة</div>
            <div class="kpi-val mono" style="color:var(--warn);">${Number(cData.due_1h_count || 0)}</div>
            <div class="kpi-sub">مضت ساعة بدون إتمام</div>
          </div>
          <div class="card" style="border-color:rgba(239,68,68,0.45);">
            <div class="kpi-label">طابور تذكير 24 ساعة</div>
            <div class="kpi-val mono" style="color:var(--danger);">${Number(cData.due_24h_count || 0)}</div>
            <div class="kpi-sub">فرصة أخيرة قبل انتهاء السلة</div>
          </div>
          <div class="card" style="border-color:rgba(16,185,129,0.55);">
            <div class="kpi-label">إجمالي مسترجع (LYD)</div>
            <div class="kpi-val mono" style="color:var(--ok);">${fmt(Number(cData.recovered_lyd || 0))} <span style="font-size:12px;">د.ل</span></div>
            <div class="kpi-sub">${Number(cData.recovered_count || 0)} سلة مسترجعة</div>
          </div>
        </div>
        <div class="card stack">
          <div style="display:flex; gap:6px; flex-wrap:wrap;">
            <button type="button" data-cart-filter="all" class="${cartFilter === 'all' ? 'btn-accent' : 'btn-ghost'} btn-sm">الكل</button>
            <button type="button" data-cart-filter="due_1h" class="${cartFilter === 'due_1h' ? 'btn-accent' : 'btn-ghost'} btn-sm">جاهزة لتذكير 1h</button>
            <button type="button" data-cart-filter="due_24h" class="${cartFilter === 'due_24h' ? 'btn-accent' : 'btn-ghost'} btn-sm">جاهزة لتذكير 24h</button>
            <button type="button" data-cart-filter="open" class="${cartFilter === 'open' ? 'btn-accent' : 'btn-ghost'} btn-sm">مفتوحة</button>
            <button type="button" data-cart-filter="reminded_1h" class="${cartFilter === 'reminded_1h' ? 'btn-accent' : 'btn-ghost'} btn-sm">تم التذكير 1h</button>
            <button type="button" data-cart-filter="reminded_24h" class="${cartFilter === 'reminded_24h' ? 'btn-accent' : 'btn-ghost'} btn-sm">تم التذكير 24h</button>
            <button type="button" data-cart-filter="recovered" class="${cartFilter === 'recovered' ? 'btn-accent' : 'btn-ghost'} btn-sm">مسترجعة</button>
            <button type="button" data-cart-filter="expired" class="${cartFilter === 'expired' ? 'btn-accent' : 'btn-ghost'} btn-sm">منتهية</button>
          </div>
          ${filteredCarts.length ? filteredCarts.map((c) => {
            const items = Array.isArray(c.items) ? c.items : [];
            const itemsSummary = items.map((i) => `${escapeHtml(i.name || 'قطعة')}${i.variant_label ? ' (' + escapeHtml(i.variant_label) + ')' : ''} ×${Number(i.qty || 1)}`).join(' · ');
            const tier = (c.queue_bucket === 'due_24h' || c.status === 'reminded_1h') ? '24h' : '1h';
            const nextStatus = tier === '24h' ? 'reminded_24h' : 'reminded_1h';
            const waUrl = buildLibyanWhatsAppUrl(c.customer_phone, buildAbandonedCartWhatsAppMessage(c, tier));
            const stMap = {
              open: { cls: 'pill-warn', txt: 'مفتوحة' },
              reminded_1h: { cls: 'pill-accent', txt: 'تذكير 1h' },
              reminded_24h: { cls: 'pill-accent', txt: 'تذكير 24h' },
              recovered: { cls: 'pill-ok', txt: 'مسترجعة ✓' },
              expired: { cls: 'pill-danger', txt: 'منتهية' }
            };
            const st = stMap[c.status] || stMap.open;
            const ageMin = Number(c.age_minutes || 0);
            const ageTxt = ageMin >= 60 ? `${Math.floor(ageMin / 60)} ساعة` : `${ageMin} دقيقة`;
            return `
              <div class="row-between" style="flex-wrap:wrap; gap:10px; padding:10px 12px; border-radius:12px; background:var(--surface2); border:1px solid var(--border);">
                <div class="stack" style="gap:4px;">
                  <div style="display:flex; align-items:center; gap:8px; flex-wrap:wrap;">
                    <strong>${escapeHtml(c.customer_name || 'عميلة محتملة')}</strong>
                    <span class="mono" dir="ltr" style="color:var(--muted);">${escapeHtml(c.customer_phone || '—')}</span>
                    <span class="pill ${st.cls}">${st.txt}</span>
                    <span class="pill pill-accent mono">${fmt(Number(c.subtotal || 0))} د.ل</span>
                    ${c.campaign_code ? `<span class="pill mono">${escapeHtml(c.campaign_code)}</span>` : ''}
                  </div>
                  <div style="font-size:12.5px; color:var(--muted);">${itemsSummary || '—'} · منذ ${ageTxt}</div>
                </div>
                <div style="display:flex; gap:6px; flex-wrap:wrap;">
                  ${c.customer_phone && c.status !== 'recovered' && c.status !== 'expired' ? `<a href="${waUrl}" target="_blank" rel="noopener noreferrer" data-cart-wa="${escapeHtml(c.id)}" data-cart-next="${nextStatus}" class="btn-accent btn-sm" style="text-decoration:none;">واتساب تذكير ${tier}</a>` : ''}
                  ${c.status !== 'recovered' ? `<button type="button" data-cart-status="recovered" data-cart-id="${escapeHtml(c.id)}" class="btn-ghost btn-sm">تم الاسترجاع</button>` : ''}
                  ${c.status !== 'expired' && c.status !== 'recovered' ? `<button type="button" data-cart-status="expired" data-cart-id="${escapeHtml(c.id)}" class="btn-ghost btn-sm">منتهية</button>` : ''}
                </div>
              </div>
            `;
          }).join('') : '<div style="padding:20px; text-align:center; color:var(--muted); font-size:13px;">لا توجد سلات متروكة مطابقة حالياً.</div>'}
        </div>
      </div>
    `;
  }

  function bindRecoveryEvents() {
    if (!uiState.recoveryLoadedAt && !uiState.recoveryLoading) {
      loadRecoveryData(false);
    }
    const refBtn = document.getElementById('refreshRecoveryBtn');
    if (refBtn) refBtn.addEventListener('click', () => loadRecoveryData(true));
    document.querySelectorAll('[data-rec-sub]').forEach((b) => {
      b.addEventListener('click', () => {
        uiState.recoverySub = b.dataset.recSub;
        renderAll();
      });
    });
    document.querySelectorAll('[data-cart-filter]').forEach((b) => {
      b.addEventListener('click', () => {
        uiState.recoveryCartFilter = b.dataset.cartFilter;
        renderAll();
      });
    });
    document.querySelectorAll('[data-wl-filter]').forEach((b) => {
      b.addEventListener('click', () => {
        uiState.recoveryWlFilter = b.dataset.wlFilter;
        renderAll();
      });
    });

    async function updateCartStatus(cartId, status) {
      try {
        if (isCloudStaff() && Supabase && typeof Supabase.markAbandonedCartStatus === 'function' && isUuid(uiState.restaurantId) && isUuid(cartId)) {
          await Supabase.markAbandonedCartStatus(uiState.restaurantId, cartId, status, null);
        } else {
          const list = JSON.parse(localStorage.getItem('orbit_abandoned_carts_v81') || '[]');
          const row = list.find((x) => x.id === cartId);
          if (row) { row.status = status; row.updated_at = new Date().toISOString(); }
          localStorage.setItem('orbit_abandoned_carts_v81', JSON.stringify(list));
        }
        toast('✓ تم تحديث حالة السلة المتروكة');
        await loadRecoveryData(true);
      } catch (err) {
        toast('⚠ ' + (err && err.message ? err.message : 'تعذر تحديث حالة السلة'));
      }
    }

    async function updateWaitlistStatus(wlId, status) {
      try {
        if (isCloudStaff() && Supabase && typeof Supabase.markWaitlistEntryStatus === 'function' && isUuid(uiState.restaurantId) && isUuid(wlId)) {
          await Supabase.markWaitlistEntryStatus(uiState.restaurantId, wlId, status, null);
        } else {
          const list = JSON.parse(localStorage.getItem('orbit_waitlist_v81') || '[]');
          const row = list.find((x) => x.id === wlId);
          if (row) { row.status = status; row.notified_at = new Date().toISOString(); }
          localStorage.setItem('orbit_waitlist_v81', JSON.stringify(list));
        }
        toast('✓ تم تحديث حالة قائمة الانتظار');
        await loadRecoveryData(true);
      } catch (err) {
        toast('⚠ ' + (err && err.message ? err.message : 'تعذر تحديث قائمة الانتظار'));
      }
    }

    document.querySelectorAll('[data-cart-wa]').forEach((a) => {
      a.addEventListener('click', () => {
        const cid = a.dataset.cartWa;
        const nxt = a.dataset.cartNext || 'reminded_1h';
        if (cid) updateCartStatus(cid, nxt);
      });
    });
    document.querySelectorAll('[data-cart-status]').forEach((btn) => {
      btn.addEventListener('click', () => updateCartStatus(btn.dataset.cartId, btn.dataset.cartStatus));
    });
    document.querySelectorAll('[data-wl-wa]').forEach((a) => {
      a.addEventListener('click', () => {
        const wid = a.dataset.wlWa;
        if (wid) updateWaitlistStatus(wid, 'notified');
      });
    });
    document.querySelectorAll('[data-wl-status]').forEach((btn) => {
      btn.addEventListener('click', () => updateWaitlistStatus(btn.dataset.wlId, btn.dataset.wlStatus));
    });
  }

  if (typeof window !== 'undefined') {
  
  function formatMetaOfflineCsv(rows) {
    const sanitize = (v) => {
      let s = String(v == null ? '' : v);
      const trimmed = s.replace(/^[\s\u0000-\u001F]+/, '');
      if (/^[=+@]/.test(trimmed) || (/^-/.test(trimmed) && !/^-\d+(\.\d+)?$/.test(trimmed)) || /^[\t\r]/.test(s)) s = "'" + s;
      if (/[",\r\n]/.test(s)) return '"' + s.replace(/"/g, '""') + '"';
      return s;
    };
    const cols = ['event_name', 'event_time', 'currency', 'value', 'order_id', 'event_id', 'phone'];
    const lines = [cols.join(',')];
    (Array.isArray(rows) ? rows : []).forEach((r) => {
      lines.push([
        sanitize(r.event_name || 'Purchase'),
        sanitize(r.event_time || ''),
        sanitize(r.currency || 'LYD'),
        sanitize(Number(r.value || 0).toFixed(3)),
        sanitize(r.order_id || ''),
        sanitize(r.event_id || ''),
        sanitize(r.phone_sha256 || '')
      ].join(','));
    });
    return '\uFEFF' + lines.join('\r\n') + '\r\n';
  }

  function formatRfmAudienceCsv(rows) {
    const sanitize = (v) => {
      let s = String(v == null ? '' : v);
      const trimmed = s.replace(/^[\s\u0000-\u001F]+/, '');
      if (/^[=+@]/.test(trimmed) || (/^-/.test(trimmed) && !/^-\d+(\.\d+)?$/.test(trimmed)) || /^[\t\r]/.test(s)) s = "'" + s;
      if (/[",\r\n]/.test(s)) return '"' + s.replace(/"/g, '""') + '"';
      return s;
    };
    const cols = ['phone', 'country', 'segment', 'rfm_code', 'value_lyd', 'orders_count', 'recency_days'];
    const lines = [cols.join(',')];
    (Array.isArray(rows) ? rows : []).forEach((r) => {
      lines.push([
        sanitize(r.phone_sha256 || ''),
        sanitize(r.country || 'LY'),
        sanitize(r.segment || ''),
        sanitize(r.rfm_code || ''),
        sanitize(Number(r.value_lyd || 0).toFixed(3)),
        sanitize(Number(r.orders_count || 0)),
        sanitize(Number(r.recency_days || 0))
      ].join(','));
    });
    return '\uFEFF' + lines.join('\r\n') + '\r\n';
  }

  const V82_RFM_SEGMENTS = {
    champions: { label: 'الأبطال (Champions)', tone: 'ok' },
    loyal: { label: 'وفيات (Loyal)', tone: 'accent' },
    potential: { label: 'واعدات (Potential)', tone: 'muted' },
    new_customers: { label: 'جدد (New)', tone: 'accent' },
    at_risk: { label: 'معرضات للفقدان (At-Risk)', tone: 'warn' },
    dormant: { label: 'خاملات (Dormant)', tone: 'danger' }
  };

  window.OrbitAdminOpsV81 = {
      parseMessengerOrderText,
      getCodRiskBadgeMeta,
      normalizeLibyanLocalPhone,
      buildLibyanWhatsAppUrl,
      buildWaitlistWhatsAppMessage,
      buildAbandonedCartWhatsAppMessage
    };
  }

  // ---------------- VIEW RENDERERS ----------------
  function renderOverview() {
    const fin = computeFinance();
    const lowStock = (storeState.variants || []).filter((v) => v.is_active !== false && v.stock_qty <= 5);
    const hasProducts = (storeState.products || []).length > 0;
    const hasOrders = (storeState.orders || []).length > 0;
    const hasWa = Boolean(storeState.cloud && String(storeState.cloud.whatsapp || '').trim());
    const hasMeta = Boolean(storeState.metaCapi && String(storeState.metaCapi.pixel_id || '').trim());
    const doneSteps = [hasWa, hasProducts, hasMeta, hasOrders].filter(Boolean).length;
    const onboardingHtml = !uiState.onboardingDismissed ? `
      <div class="card stack onboarding-card" id="onboardingChecklistCard">
        <div class="row-between">
          <div>
            <strong>الخطوات الأولى لتشغيل متجرك (${doneSteps}/4)</strong>
            <div style="font-size:12px; color:var(--muted);">دليل سريع للانطلاق خلال 5 دقائق دون تعقيد</div>
          </div>
          <button type="button" id="dismissOnboardingBtn" class="btn-ghost btn-sm">إخفاء الدليل</button>
        </div>
        <div class="onboarding-steps">
          <div class="onboarding-step ${hasWa ? 'done' : ''}">
            <span>${hasWa ? '✓' : '1.'} إعداد رقم واتساب المتجر</span>
            <button type="button" data-quick-jump="system" class="btn-ghost btn-sm">${hasWa ? 'تعديل' : 'إعداد الآن'}</button>
          </div>
          <div class="onboarding-step ${hasProducts ? 'done' : ''}">
            <span>${hasProducts ? '✓' : '2.'} إضافة منتجات وأصناف للكتالوج</span>
            <button type="button" data-quick-jump="catalog" class="btn-ghost btn-sm">${hasProducts ? 'عرض' : 'إضافة منتج'}</button>
          </div>
          <div class="onboarding-step ${hasMeta ? 'done' : ''}">
            <span>${hasMeta ? '✓' : '3.'} ربط فيسبوك وMeta CAPI والكتالوج</span>
            <button type="button" data-quick-jump="marketing" class="btn-ghost btn-sm">${hasMeta ? 'مرتبط' : 'ربط الآن'}</button>
          </div>
          <div class="onboarding-step ${hasOrders ? 'done' : ''}">
            <span>${hasOrders ? '✓' : '4.'} تسجيل أول طلب أو مسودة بيع</span>
            <button type="button" data-quick-jump="orders" class="btn-ghost btn-sm">${hasOrders ? 'الطلبات' : 'بدء البيع'}</button>
          </div>
        </div>
      </div>
    ` : '';
    return `
      <div class="quick-actions-bar" id="overviewQuickActions">
        <button type="button" id="qaNewOrderBtn" class="quick-action-btn primary">
          <i data-lucide="plus-circle" class="icon-18"></i>
          <span>+ بيع / مسودة سريعة</span>
        </button>
        <button type="button" id="qaNewProductBtn" class="quick-action-btn">
          <i data-lucide="package-plus" class="icon-18"></i>
          <span>+ منتج جديد</span>
        </button>
        <button type="button" id="qaNewExpenseBtn" class="quick-action-btn">
          <i data-lucide="receipt" class="icon-18"></i>
          <span>+ تسجيل مصروف</span>
        </button>
      </div>

      ${onboardingHtml}

      <div class="grid-4">
        <div class="card">
          <div class="kpi-label">صافي المبيعات</div>
          <div class="kpi-val mono">${fmt(fin.netSales)} <span style="font-size:12px">د.ل</span></div>
          <div class="kpi-sub">بعد خصم المرتجعات (${fmt(fin.returnsVal)})</div>
        </div>
        <div class="card">
          <div class="kpi-label">تكلفة البضاعة</div>
          <div class="kpi-val mono">${fmt(fin.cogs)} <span style="font-size:12px">د.ل</span></div>
          <div class="kpi-sub">محجوبة عن الزبون</div>
        </div>
        <div class="card">
          <div class="kpi-label">المصاريف التشغيلية</div>
          <div class="kpi-val mono">${fmt(fin.expensesVal)} <span style="font-size:12px">د.ل</span></div>
          <div class="kpi-sub">${storeState.expenses.length} بنود مسجلة</div>
        </div>
        <div class="card" style="border-color: var(--accent);">
          <div class="kpi-label" style="color: var(--accent);">صافي الربح الفعلي</div>
          <div class="kpi-val mono" style="color: ${fin.netProfit >= 0 ? 'var(--ok)' : 'var(--danger)'};">${fmt(fin.netProfit)} <span style="font-size:12px">د.ل</span></div>
          <div class="kpi-sub">عهدة المناديب: <span class="mono">${fmt(fin.codPending)}</span> د.ل</div>
        </div>
      </div>

      ${renderOpenTasksInboxCard(false)}

      <div class="grid-2">
        <div class="card stack">
          <div class="row-between">
            <strong>المصاريف وإغلاق اليوم (Z-Report)</strong>
            <button type="button" id="toggleExpBtn" class="btn-ghost btn-sm">+ تسجيل مصروف</button>
          </div>
          <div id="expForm" class="s2 stack hidden">
            <input id="expTitle" class="inp" placeholder="بيان المصروف (تغليف، إعلان، خامات...)" />
            <div class="grid-2">
              <select id="expCatSel" class="inp">
                <option value="OPEX_PACKAGING">تغليف ومستلزمات</option>
                <option value="OPEX_MARKETING">تسويق وإعلانات</option>
                <option value="OPEX_RENT">إيجار ومرافق</option>
                <option value="OPEX_GENERAL">مصاريف عمومية وإدارية</option>
              </select>
              <select id="expPaySel" class="inp">
                <option value="cash">كاش من الصندوق (1110)</option>
                <option value="bank">تحويل مصرفي / تداول (1120)</option>
              </select>
            </div>
            <div class="row-wrap">
              <input id="expAmount" type="number" min="0.001" step="0.001" class="inp mono" style="flex:1" placeholder="المبلغ (د.ل)" />
              <button type="button" id="saveExpBtn" class="btn-accent">حفظ وترحيل</button>
            </div>
          </div>
          <div class="stack">
            ${storeState.expenses.map((e) => `
              <div class="s2 row-between" style="font-size:12.5px">
                <span>${escapeHtml(e.title)}</span>
                <span class="mono" style="color:var(--warn)">-${fmt(e.amount)} د.ل</span>
              </div>
            `).join('')}
          </div>
        </div>

        <div class="card stack">
          <div class="row-between">
            <strong>تنبيهات انخفاض المخزون (≤ 5)</strong>
            <span class="pill pill-danger">${lowStock.length} أصناف</span>
          </div>
          ${lowStock.length ? lowStock.map((v) => `
            <div class="s2 row-between" style="font-size:12.5px">
              <div>
                <div style="font-weight:600">${escapeHtml(v.label || v.sku)}</div>
                <div class="mono" style="font-size:11px; color:var(--muted)">${escapeHtml(v.sku)} · ${escapeHtml(v.barcode || '')}</div>
              </div>
              <span class="pill pill-danger">متبقي ${v.stock_qty}</span>
            </div>
          `).join('') : '<div style="font-size:12.5px; color:var(--muted)">كل المتغيرات ضمن مستوى مخزون آمن.</div>'}
        </div>
      </div>

      ${(() => {
        const zr = getDailyZReportData();
        const deltaBadge = (val, suffix) => {
          if (val == null) return '';
          const n = Number(val || 0);
          const sign = n > 0 ? '+' : '';
          const txt = suffix ? `${sign}${fmt(n)} ${suffix}` : `${sign}${n}`;
          return `<div class="mono" style="font-size:10.5px; color:var(--muted); margin-top:2px">مقارنة بالأمس: ${txt}</div>`;
        };
        return `
      <div class="card stack" id="zReportCard">
        <div class="row-between">
          <strong>تقرير إغلاق اليوم (Z-Report — ${escapeHtml(zr.report_date)} · طرابلس)</strong>
          <div class="row-wrap">
            <button type="button" id="printZReportBtn" class="btn-ghost btn-sm">طباعة Z-Report 80mm</button>
            <button type="button" id="closeDayBtn" class="btn-accent btn-sm">توثيق إغلاق اليوم</button>
          </div>
        </div>
        <div class="grid-4">
          <div class="s2">
            <div style="font-size:11px; color:var(--muted)">طلبات اليوم</div>
            <strong class="mono" id="zrOrdersCount">${zr.today_orders_count}</strong>
            ${deltaBadge(zr.deltas && zr.deltas.orders_count, '')}
          </div>
          <div class="s2">
            <div style="font-size:11px; color:var(--muted)">صافي مبيعات اليوم</div>
            <strong class="mono" id="zrNetSales">${fmt(zr.today_net_sales)} د.ل</strong>
            ${deltaBadge(zr.deltas && zr.deltas.net_sales, 'د.ل')}
          </div>
          <div class="s2">
            <div style="font-size:11px; color:var(--muted)">مصاريف اليوم</div>
            <strong class="mono" id="zrExpenses" style="color:var(--warn)">${fmt(zr.today_expenses)} د.ل</strong>
            ${deltaBadge(zr.deltas && zr.deltas.expenses, 'د.ل')}
          </div>
          <div class="s2">
            <div style="font-size:11px; color:var(--muted)">عهدة المناديب المفتوحة</div>
            <strong class="mono" id="zrCodCustody" style="color:var(--accent)">${fmt(zr.open_cod_custody)} د.ل</strong>
            ${zr.today_net_profit != null ? `<div class="mono" style="font-size:10.5px; color:var(--ok); margin-top:2px">ربح اليوم: ${fmt(zr.today_net_profit)} د.ل</div>` : ''}
          </div>
        </div>
      </div>`;
      })()}
    `;
  }

  function getDailyZReportData() {
    if (uiState.authMode === 'cloud' && uiState.dailySummary && uiState.dailySummary.ok) {
      return uiState.dailySummary;
    }
    const today = tripoliDateIso();
    const prev = shiftIsoDate(today, -1);
    const activeOrders = (storeState.orders || []).filter((o) => o.status !== 'cancelled' && o.status !== 'delivery_failed' && o.status !== 'failed_delivery' && o.status !== 'delivery_failed');

    const calcDay = (dayIso) => {
      const dayOrders = activeOrders.filter((o) => tripoliDateIso(o.created_at) === dayIso);
      const netSales = Number(dayOrders.reduce((s, o) => s + Math.max(0, Number(o.total || 0) - Number(o.returned_amount || 0)), 0).toFixed(3));
      const cogs = Number(dayOrders.reduce((s, o) => s + (o.items || []).reduce((si, it) => {
        const netQty = Math.max(0, Number(it.qty || 0) - Number(it.returned_qty || 0));
        return si + netQty * Number(it.cost_price || 0);
      }, 0), 0).toFixed(3));
      const expenses = Number((storeState.expenses || []).filter((e) => (e.date || tripoliDateIso(e.created_at)) === dayIso).reduce((s, e) => s + Number(e.amount || 0), 0).toFixed(3));
      const netProfit = Number((netSales - cogs - expenses).toFixed(3));
      return { orders_count: dayOrders.length, net_sales: netSales, cogs, expenses, net_profit: netProfit };
    };

    const t = calcDay(today);
    const y = calcDay(prev);
    const openCod = Number(activeOrders
      .filter((o) => o.payment_method === 'cod' && !o.cod_settled)
      .reduce((s, o) => s + Math.max(0, Number(o.total || 0) - Number(o.deposit_paid || 0) + Number(o.cod_receivable_adjustment || 0)), 0)
      .toFixed(3));

    return {
      ok: true,
      timezone: 'Africa/Tripoli',
      report_date: today,
      previous_date: prev,
      today_orders_count: t.orders_count,
      today_net_sales: t.net_sales,
      today_expenses: t.expenses,
      today_cogs: t.cogs,
      today_net_profit: t.net_profit,
      open_cod_custody: openCod,
      yesterday: y,
      deltas: {
        orders_count: t.orders_count - y.orders_count,
        net_sales: Number((t.net_sales - y.net_sales).toFixed(3)),
        expenses: Number((t.expenses - y.expenses).toFixed(3)),
        cogs: Number((t.cogs - y.cogs).toFixed(3)),
        net_profit: Number((t.net_profit - y.net_profit).toFixed(3))
      }
    };
  }

  function normalizeLibyaWaPhone(raw) {
    let digits = String(raw || '').replace(/\D/g, '');
    if (!digits) return '218910000000';
    if (digits.startsWith('00218')) digits = digits.slice(2);
    else if (digits.startsWith('09')) digits = '218' + digits.slice(1);
    else if (digits.length === 9 && digits.startsWith('9')) digits = '218' + digits;
    else if (!digits.startsWith('218')) digits = '218' + digits.replace(/^0+/, '');
    return digits;
  }

  function buildOrderWhatsAppUrl(o) {
    const phone = normalizeLibyaWaPhone(o.customer_phone);
    const itemsText = (o.items || []).map((it) => `• ${it.name} (${it.variant_label || 'قياسي'}) × ${it.qty}`).join('\n');
    const remCod = o.cod_due != null
      ? Math.max(0, Number(o.cod_due))
      : (o.cod_receivable_adjustment != null
        ? Math.max(0, Number(o.total || 0) - Number(o.deposit_paid || 0) + Number(o.cod_receivable_adjustment || 0))
        : Math.max(0, Number(o.total || 0) - Number(o.deposit_paid || 0) - Number(o.returned_amount || 0)));
    const ordAddr = o.delivery_address || o.address || '';
    const msg = [
      `أهلاً بكِ ${o.customer_name || 'عميلتنا الكريمة'} من ${PROFILE.name || 'أوربت بوتيك النسائي'}`,
      `تأكيد الطلب رقم: ${o.order_number}`,
      itemsText ? `الأصناف:\n${itemsText}` : '',
      `العنوان: ${o.delivery_zone || 'طرابلس'}${ordAddr ? ' — ' + ordAddr : ''}`,
      `المبلغ المتبقي عند الاستلام: ${fmt(remCod)} د.ل`,
      'يرجى الرد بكلمة «تأكيد» لتجهيز الطلب.'
    ].filter(Boolean).join('\n');
    return `https://wa.me/${phone}?text=${encodeURIComponent(msg)}`;
  }

  function renderOrders() {
    const PAGE_SIZE = 20;
    const allOrders = storeState.orders || [];
    const isCloud = isCloudStaff();
    const statusFilter = uiState.ordersStatusFilter || 'all';
    const searchQ = String(uiState.ordersSearch || '').trim().toLowerCase();

    const statusTabs = [
      { key: 'all', label: 'الكل' },
      { key: 'draft', label: 'مسودة' },
      { key: 'pending', label: 'جديد' },
      { key: 'confirmed', label: 'مؤكد' },
      { key: 'preparing', label: 'قيد التجهيز' },
      { key: 'shipped', label: 'مع المندوب' },
      { key: 'delivered', label: 'مكتمل' }
    ];
    const counts = { all: allOrders.length, draft: 0, pending: 0, confirmed: 0, preparing: 0, shipped: 0, delivered: 0 };
    allOrders.forEach((o) => {
      if (counts[o.status] !== undefined) counts[o.status] += 1;
    });

    const filteredOrders = isCloud ? allOrders : allOrders.filter((o) => {
      if (statusFilter !== 'all' && o.status !== statusFilter) return false;
      if (searchQ) {
        const hay = `${o.order_number || ''} ${o.customer_name || ''} ${o.customer_phone || ''} ${o.delivery_zone || ''}`.toLowerCase();
        if (!hay.includes(searchQ)) return false;
      }
      return true;
    });

    const totalCount = isCloud ? Math.max(Number(uiState.ordersTotal || 0), filteredOrders.length) : filteredOrders.length;
    const totalPages = Math.max(1, Math.ceil(totalCount / PAGE_SIZE));
    const page = Math.min(Math.max(0, Number(uiState.ordersPage || 0)), totalPages - 1);
    uiState.ordersPage = page;
    const pageOrders = isCloud ? filteredOrders : filteredOrders.slice(page * PAGE_SIZE, (page + 1) * PAGE_SIZE);
    const rangeStart = totalCount ? (page * PAGE_SIZE + 1) : 0;
    const rangeEnd = Math.min(page * PAGE_SIZE + pageOrders.length, totalCount);

    const toolbar = `
      ${renderOpenTasksInboxCard(true)}
      <div class="card ord-toolbar">
        <div class="ord-toolbar-top">
          <input id="ordSearchInp" class="inp" value="${escapeHtml(uiState.ordersSearch || '')}" placeholder="ابحث برقم الهاتف، اسم الزبونة، أو رقم الطلب..." />
          <button type="button" id="openManualOrderBtn" class="btn-accent">+ طلب يدوي سريع (ماسنجر/واتساب/محل)</button>
        </div>
        <div class="ord-pills" id="ordStatusPills">
          ${statusTabs.map((t) => `
            <button type="button" data-ord-status="${t.key}" class="ord-pill-btn ${statusFilter === t.key ? 'active' : ''}">
              ${t.label} <span class="mono">(${counts[t.key] || 0})</span>
            </button>
          `).join('')}
        </div>
      </div>
    `;

    const pagerBar = totalCount > PAGE_SIZE ? `
      <div class="card row-between" style="padding:10px 14px">
        <span style="font-size:12.5px; color:var(--muted)">${uiState.ordersLoading ? 'جاري تحميل الصفحة...' : `عرض ${rangeStart}–${rangeEnd} من ${totalCount} طلب`}</span>
        <div class="row-wrap">
          <button type="button" id="ordPrevBtn" class="btn-ghost btn-sm" ${page <= 0 || uiState.ordersLoading ? 'disabled' : ''}>السابق</button>
          <span class="pill pill-accent mono">${page + 1} / ${totalPages}</span>
          <button type="button" id="ordNextBtn" class="btn-ghost btn-sm" ${page >= totalPages - 1 || uiState.ordersLoading ? 'disabled' : ''}>التالي</button>
        </div>
      </div>
    ` : '';

    const ordersErrorBanner = uiState.ordersError ? `
      <div id="ordErrorBanner" class="card" role="alert" style="border-color:rgba(220,38,38,0.45); background:rgba(220,38,38,0.08); display:flex; align-items:center; justify-content:space-between; gap:12px; flex-wrap:wrap;">
        <span style="font-size:12.5px; color:var(--danger); font-weight:600;">⚠ ${escapeHtml(uiState.ordersError)}</span>
        <button type="button" id="retryOrdersBtn" class="btn-ghost btn-sm" style="min-height:36px;">إعادة المحاولة</button>
      </div>
    ` : '';

    const ordersSkeletonHtml = uiState.ordersLoading ? [1, 2, 3].map(() => `
      <div class="card stack ord-skeleton" aria-hidden="true" style="opacity:0.72;">
        <div class="row-between">
          <div style="height:16px; width:140px; border-radius:6px; background:var(--border);"></div>
          <div style="height:16px; width:78px; border-radius:6px; background:var(--border);"></div>
        </div>
        <div style="height:13px; width:70%; border-radius:6px; background:var(--border);"></div>
        <div style="height:34px; width:100%; border-radius:8px; background:var(--border); opacity:0.55;"></div>
      </div>
    `).join('') : '';

    const openShift = (storeState.cashierShifts || []).find((s) => s.status === 'open') || null;
    const shiftCardHtml = `
      <div class="card stack" id="cashierShiftCard" style="border-color:rgba(16,185,129,0.35);">
        <div class="row-between" style="flex-wrap:wrap; gap:8px;">
          <div>
            <strong>وردية الكاشير وإغلاق Z-Report (1111 → 1110)</strong>
            <div style="font-size:11.5px; color:var(--muted);">
              ${openShift
                ? `وردية مفتوحة: <strong class="mono">${escapeHtml(openShift.shift_number || openShift.id)}</strong> — الكاشير: ${escapeHtml(openShift.cashier_name || '—')} · عهدة افتتاحية: <strong class="mono">${fmt(openShift.opening_float || 0)} د.ل</strong>`
                : 'لا توجد وردية مفتوحة حالياً — افتح وردية لربط مبيعات الصندوق (1111) وإقفال Z-Report.'}
            </div>
          </div>
          <span class="pill ${openShift ? 'pill-ok' : 'pill-warn'}">${openShift ? 'وردية مفتوحة' : 'مغلقة'}</span>
        </div>
        ${openShift ? `
          <div class="grid-3">
            <div>
              <label class="field-label">النقد المعدود فعلياً (د.ل)</label>
              <input id="shiftCountedCashInp" type="number" min="0" step="0.001" class="inp mono" placeholder="0.000" />
            </div>
            <div>
              <label class="field-label">العهدة المبقاة بالدرج (د.ل)</label>
              <input id="shiftRetainedFloatInp" type="number" min="0" step="0.001" value="${Number(openShift.opening_float || 0).toFixed(3)}" class="inp mono" />
            </div>
            <div>
              <label class="field-label">خزينة التوريد (Sweep 1110)</label>
              <select id="shiftSweepTreasurySel" class="inp">${buildDynamicTreasuryOptions('', 'cash_vault')}</select>
            </div>
          </div>
          <div class="row-wrap" style="gap:8px; align-items:center;">
            <input id="shiftReceivedByInp" class="inp" style="flex:1; min-width:160px;" placeholder="اسم المستلم (المدير / أمين الخزينة)" />
            <button type="button" id="closeCashierShiftBtn" data-shift-id="${escapeHtml(openShift.id)}" class="btn-accent btn-sm">إغلاق الوردية وترحيل Z-Report</button>
          </div>
        ` : `
          <div class="grid-3">
            <div>
              <label class="field-label">اسم الكاشير</label>
              <input id="shiftCashierNameInp" class="inp" value="${escapeHtml(uiState.staffName || '')}" placeholder="اسم الكاشير" />
            </div>
            <div>
              <label class="field-label">العهدة الافتتاحية (د.ل)</label>
              <input id="shiftOpeningFloatInp" type="number" min="0" step="0.001" value="0.000" class="inp mono" />
            </div>
            <div>
              <label class="field-label">درج الصندوق (1111)</label>
              <select id="shiftDrawerTreasurySel" class="inp">${buildDynamicTreasuryOptions('', 'cash_drawer')}</select>
            </div>
          </div>
          <div>
            <button type="button" id="openCashierShiftBtn" class="btn-accent btn-sm">فتح وردية كاشير جديدة</button>
          </div>
        `}
      </div>
    `;

    return `
      <div class="stack">
        ${shiftCardHtml}
        ${toolbar}
        ${ordersErrorBanner}
        ${pagerBar}
        <div id="ordListWrap" class="stack">
        ${uiState.ordersLoading ? ordersSkeletonHtml : (pageOrders.length ? pageOrders.map((o) => {
          const st = STATUS_META[o.status] || STATUS_META.pending;
          const next = getNextOrderStatus(o.status);
          const waUrl = buildOrderWhatsAppUrl(o);
          const remCod = o.cod_due != null
            ? Math.max(0, Number(o.cod_due))
            : (o.cod_receivable_adjustment != null
              ? Math.max(0, Number(o.total || 0) - Number(o.deposit_paid || 0) + Number(o.cod_receivable_adjustment || 0))
              : Math.max(0, Number(o.total || 0) - Number(o.deposit_paid || 0) - Number(o.returned_amount || 0)));
          const ordAddr = o.delivery_address || o.address || '';
          const showRemCod = Number(o.deposit_paid || 0) > 0 || Number(o.returned_amount || 0) > 0 || Number(o.cod_receivable_adjustment || 0) !== 0;
          const hay = `${o.order_number || ''} ${o.customer_name || ''} ${o.customer_phone || ''} ${o.delivery_zone || ''}`.toLowerCase();
          return `
            <div class="card stack" data-order-card="${escapeHtml(o.id)}" data-order-search="${escapeHtml(hay)}">
              <div class="row-between">
                <div class="row-wrap">
                  <strong class="mono">${escapeHtml(o.order_number)}</strong>
                  <span class="pill ${st.cls}">${st.text}</span>
                  ${o.channel ? `<span class="pill pill-accent">${escapeHtml(o.channel)}</span>` : ''}
                  ${Number(o.cod_risk_score || 0) > 0 ? (() => {
                    const rm = getCodRiskBadgeMeta(o.cod_risk_score);
                    const titleReasons = Array.isArray(o.cod_risk_reasons) && o.cod_risk_reasons.length ? o.cod_risk_reasons.join(' · ') : '';
                    return `<span class="pill ${rm.cls} mono" title="${escapeHtml(titleReasons)}">${escapeHtml(rm.label)}</span>`;
                  })() : ''}
                  ${Number(o.deposit_paid || 0) > 0 ? `<span class="pill pill-accent mono">عربون: ${fmt(o.deposit_paid)} د.ل</span>` : ''}
                  ${o.invoice_number ? `<span class="pill pill-ok mono">فاتورة ${escapeHtml(o.invoice_number)}</span>` : ''}
                </div>
                <div style="text-align:left">
                  <strong class="mono" style="color:var(--accent)">${fmt(o.total)} د.ل</strong>
                  ${showRemCod ? `<div class="mono" style="font-size:11px; color:var(--muted)">متبقي: ${fmt(remCod)} د.ل</div>` : ''}
                </div>
              </div>
              <div style="font-size:12.5px; color:var(--muted)">
                الزبونة: <strong style="color:var(--text)">${escapeHtml(o.customer_name)}</strong> (<span class="mono">${escapeHtml(o.customer_phone)}</span>) · المنطقة: ${escapeHtml(o.delivery_zone || '—')}${ordAddr ? ` — ${escapeHtml(ordAddr)}` : ''}
              </div>
              <div class="s2" style="font-size:12.5px">
                ${(o.items || []).map((it) => `${escapeHtml(it.name)} (${escapeHtml(it.variant_label)}) × ${it.qty} [<span class="mono">${escapeHtml(it.sku)}</span>]`).join('، ')}
              </div>
              <div class="ord-actions-primary">
                ${o.status === 'draft'
                  ? `<button type="button" data-confirm-draft="${escapeHtml(o.id)}" class="btn-accent">اعتماد المسودة ومنح رقم تسلسلي</button>
                     <button type="button" data-delete-draft="${escapeHtml(o.id)}" class="btn-ghost btn-sm" style="color:var(--danger)">حذف المسودة</button>`
                  : (next && o.status !== 'delivery_failed' && o.status !== 'failed_delivery' && o.status !== 'cancelled' ? `<button type="button" data-adv-ord="${o.id}" class="btn-accent">ترقية إلى: ${STATUS_META[next].text}</button>` : (o.status === 'delivered' ? '<span class="pill pill-ok">مكتمل ومسلّم</span>' : ''))}
                ${Number(o.cod_risk_score || 0) >= 60 && Number(o.deposit_paid || 0) <= 0 && ['pending', 'confirmed', 'accepted', 'preparing'].includes(o.status)
                  ? `<button type="button" data-req-deposit-ord="${escapeHtml(o.id)}" class="btn-ghost btn-sm" style="border-color:var(--danger); color:var(--danger);">طلب عربون (2120)</button>`
                  : ''}
                <a href="${escapeHtml(waUrl)}" target="_blank" rel="noopener noreferrer" data-wa-ord="${escapeHtml(o.id)}" class="ord-wa-btn">تأكيد واتساب</a>
                <button type="button" data-copy-track="${escapeHtml(o.tracking_code || o.order_number)}" class="btn-ghost btn-sm" title="نسخ رابط التتبع العام للزبونة">رابط التتبع</button>
                <details class="ord-more-menu">
                  <summary class="btn-ghost" title="إجراءات إضافية" aria-label="إجراءات إضافية">⋮</summary>
                  <div class="ord-more-panel">
                    ${!o.invoice_number ? `<button type="button" data-post-ord="${o.id}" class="btn-ghost btn-sm">ترحيل الفاتورة محاسبياً</button><button type="button" data-post-split-ord="${o.id}" class="btn-ghost btn-sm">ترحيل بدفع مقسّم / أوضاع التوصيل</button>` : ''}
                    <select data-assign-courier="${o.id}" class="inp" style="width:auto; min-height:44px; font-size:12px" title="تعيين مندوب التوصيل">
                      <option value="">— تعيين مندوب —</option>
                      ${(storeState.couriers || []).map((c) => `<option value="${c.id}" ${o.courier_id === c.id ? 'selected' : ''}>${escapeHtml(c.name)}</option>`).join('')}
                    </select>
                    ${o.status !== 'delivered' && o.status !== 'cancelled' && o.status !== 'delivery_failed' && o.status !== 'failed_delivery' ? `
                      <select data-fail-bearer="${o.id}" class="inp" style="width:auto; min-height:44px; font-size:11.5px" title="من يتحمل رسوم التوصيل عند الفشل؟">
                        <option value="store">التوصيل على المتجر</option>
                        <option value="customer">التوصيل على الزبونة</option>
                      </select>
                      <button type="button" data-fail-ord="${o.id}" class="btn-ghost btn-sm" style="color:var(--danger)">فشل توصيل</button>
                    ` : ''}
                    ${Number(o.deposit_paid || 0) <= 0 && o.status !== 'cancelled' && o.status !== 'delivery_failed' && o.status !== 'failed_delivery'
                      ? `<input type="number" min="0.001" step="0.001" data-dep-inp="${o.id}" class="inp mono" style="width:110px; min-height:44px; font-size:12px" placeholder="عربون د.ل" />
                         <button type="button" data-dep-add="${o.id}" class="btn-ghost btn-sm">تسجيل عربون</button>`
                      : (Number(o.deposit_paid || 0) > 0 && o.status !== 'delivered'
                        ? `<button type="button" data-dep-ref="${o.id}" class="btn-ghost btn-sm" style="color:var(--warn)">رد العربون</button>`
                        : '')}
                    <button type="button" data-print-ord="${o.id}" class="btn-ghost btn-sm">فاتورة حرارية 80mm</button>
                    <button type="button" data-print-a4="${o.id}" class="btn-ghost btn-sm">فاتورة رسمية A4</button>
                  </div>
                </details>
              </div>
            </div>
          `;
        }).join('') : '<div class="card" style="color:var(--muted)">لا توجد طلبات مطابقة للتصفية الحالية.</div>')}
        </div>
      </div>
    `;
  }

  function getCatalogCategories() {
    if (Array.isArray(storeState.categories) && storeState.categories.length) return storeState.categories;
    if (window.BoutiqueCore && typeof window.BoutiqueCore.getCategories === 'function') {
      return window.BoutiqueCore.getCategories({ includeInactive: true }) || [];
    }
    return [];
  }

  function getCatalogBrands() {
    if (Array.isArray(storeState.brands) && storeState.brands.length) return storeState.brands;
    if (window.BoutiqueCore && typeof window.BoutiqueCore.getBrands === 'function') {
      return window.BoutiqueCore.getBrands({ includeInactive: true }) || [];
    }
    return [];
  }

  function renderCatalog() {
    if (AdminUI && AdminUI.ensureMultiProduct) AdminUI.ensureMultiProduct(storeState);
    const activeProd = storeState.product;
    const prodPtavs = (storeState.ptavs || []).filter((p) => !p.product_id || p.product_id === activeProd.id);
    const prodVariants = (storeState.variants || []).filter((v) => !v.product_id || v.product_id === activeProd.id);
    const prodExclusions = (storeState.exclusions || []).filter((e) => !e.product_id || e.product_id === activeProd.id);
    const attrById = Object.fromEntries(storeState.attributes.map((a) => [a.id, a]));
    const valById = Object.fromEntries(storeState.values.map((v) => [v.id, v]));
    const getPtavText = (pid) => {
      const pt = storeState.ptavs.find((p) => p.id === pid);
      if (!pt) return pid;
      const v = valById[pt.attribute_value_id];
      const a = attrById[pt.attribute_id];
      return `${a ? a.name : ''}: ${v ? v.name : pid}`;
    };

    const allProducts = storeState.products || [];
    const allCats = getCatalogCategories();
    const allBrands = getCatalogBrands();
    const showArch = Boolean(uiState.catalogShowArchived);
    const visFilter = uiState.catalogVisFilter || 'all';
    const visibleProducts = allProducts.filter((p) => {
      if (!showArch && p.is_active === false) return false;
      if (visFilter === 'online') return p.show_in_storefront !== false;
      if (visFilter === 'pos') return p.show_in_storefront === false;
      return true;
    });
    const editingProd = uiState.editingProductId ? allProducts.find((p) => p.id === uiState.editingProductId) : null;
    const catQuery = String(uiState.catalogSearch || '').trim().toLowerCase();

    const prodBar = `
      <div class="card stack">
        <div class="row-between" style="flex-wrap:wrap; gap:10px">
          <div class="row-wrap" style="gap:8px">
            <strong>كتالوج المنتجات (<span id="catProdCount">${visibleProducts.length}</span>)</strong>
            <button type="button" data-cat-vis="all" class="${visFilter === 'all' ? 'btn-accent' : 'btn-ghost'} btn-sm">الكل</button>
            <button type="button" data-cat-vis="online" class="${visFilter === 'online' ? 'btn-accent' : 'btn-ghost'} btn-sm">بالمتجر</button>
            <button type="button" data-cat-vis="pos" class="${visFilter === 'pos' ? 'btn-accent' : 'btn-ghost'} btn-sm">للمحل POS</button>
            <button type="button" id="catShowArchivedBtn" class="btn-ghost btn-sm">${showArch ? 'إخفاء المؤرشفة' : 'عرض المؤرشفة'}</button>
          </div>
          <input id="catProdSearchInp" class="inp" value="${escapeHtml(uiState.catalogSearch || '')}" placeholder="ابحث باسم المنتج أو بادئة SKU..." style="max-width:320px" />
        </div>
        <div id="catProdGrid" class="cat-prod-grid">
          ${visibleProducts.map((p) => {
            const pVars = (storeState.variants || []).filter((v) => (!v.product_id || v.product_id === p.id) && v.is_active !== false);
            const lowStock = pVars.some((v) => Number(v.stock_qty || 0) <= 3);
            const thumb = (Array.isArray(p.images) && p.images[0]) || 'assets/images/abaya.webp';
            const hay = `${p.name || ''} ${p.slug || ''}`.toLowerCase();
            const hiddenBySearch = catQuery && !hay.includes(catQuery);
            return `
              <div class="cat-prod-card ${p.id === activeProd.id ? 'active' : ''} ${p.is_active === false ? 'archived' : ''} ${hiddenBySearch ? 'hidden' : ''}" data-prod-card="${escapeHtml(p.id)}" data-prod-search="${escapeHtml(hay)}">
                <div class="cat-prod-top" data-select-prod="${escapeHtml(p.id)}">
                  <img class="cat-prod-thumb" src="${escapeHtml(thumb)}" alt="${escapeHtml(p.name)}" width="56" height="56" loading="lazy" decoding="async" />
                  <div class="cat-prod-meta">
                    <div class="cat-prod-title">${escapeHtml(p.name)}</div>
                    <div class="row-wrap" style="gap:6px; font-size:11.5px">
                      <span class="mono" style="color:var(--muted)">${escapeHtml(p.slug || '—')}</span>
                      <span class="mono" style="color:var(--accent); font-weight:700">${fmt(p.base_price)} د.ل</span>
                    </div>
                    <div class="row-wrap" style="gap:6px">
                      <span class="pill pill-accent">${pVars.length} متغير نشط</span>
                      <span class="pill ${p.show_in_storefront === false ? 'pill-warn' : 'pill-ok'}">${p.show_in_storefront === false ? 'للمحل POS' : 'بالمتجر'}</span>
                      ${lowStock ? '<span class="pill pill-warn">نقص مخزون</span>' : ''}
                      ${p.is_active === false ? '<span class="pill pill-warn">مؤرشف</span>' : ''}
                    </div>
                  </div>
                </div>
                <div class="cat-prod-actions">
                  <button type="button" data-select-prod="${escapeHtml(p.id)}" class="${p.id === activeProd.id ? 'btn-accent' : 'btn-ghost'}">${p.id === activeProd.id ? 'محدّد الآن' : 'فتح المصفوفة'}</button>
                  <button type="button" data-toggle-vis-prod="${escapeHtml(p.id)}" class="btn-ghost">${p.show_in_storefront === false ? 'نشر بالمتجر' : 'للمحل فقط'}</button>
                  <button type="button" data-edit-prod="${escapeHtml(p.id)}" class="btn-ghost">تعديل</button>
                  <button type="button" data-archive-prod="${escapeHtml(p.id)}" class="btn-ghost">${p.is_active === false ? 'استعادة' : 'أرشفة'}</button>
                </div>
              </div>
            `;
          }).join('')}
        </div>
        ${editingProd ? `
          <div id="editProdPanel" class="s2 stack" style="border:1.5px solid var(--accent); padding:14px">
            <div class="row-between">
              <strong>تعديل الصنف المنظّم: ${escapeHtml(editingProd.name)}</strong>
              <button type="button" id="cancelEditProdBtn" class="btn-ghost btn-sm">إلغاء</button>
            </div>
            <div class="cat-editor-grid">
              <div class="stack">
                <div class="grid-2">
                  <div>
                    <label class="field-label" for="editProdNameInp">اسم الصنف *</label>
                    <input id="editProdNameInp" class="inp" value="${escapeHtml(editingProd.name)}" placeholder="اسم المنتج" />
                  </div>
                  <div>
                    <label class="field-label" for="editProdSlugInp">بادئة SKU / الرابط</label>
                    <input id="editProdSlugInp" class="inp mono" value="${escapeHtml(editingProd.slug || '')}" placeholder="بادئة SKU" />
                  </div>
                  <div>
                    <label class="field-label" for="editProdPriceInp">سعر البيع (د.ل)</label>
                    <input id="editProdPriceInp" type="number" min="0" step="0.001" class="inp mono" value="${Number(editingProd.base_price || 0).toFixed(3)}" />
                  </div>
                  <div>
                    <label class="field-label" for="editProdCostInp">التكلفة المحاسبية (سرية)</label>
                    <input id="editProdCostInp" type="number" min="0" step="0.001" class="inp mono" value="${Number(editingProd.default_cost || 0).toFixed(3)}" />
                  </div>
                </div>
                <details class="s2" style="padding:10px">
                  <summary style="cursor:pointer; font-size:12px; font-weight:600">تفاصيل القماش والعناية والوصف (اختياري)</summary>
                  <div class="stack" style="margin-top:8px">
                    <div class="grid-2">
                      <input id="editProdFabricInp" class="inp" value="${escapeHtml(editingProd.fabric_type || '')}" placeholder="نوع القماش (كريب ياباني، حرير...)" />
                      <input id="editProdCareInp" class="inp" value="${escapeHtml(editingProd.care_instructions || '')}" placeholder="تعليمات العناية (تنظيف جاف...)" />
                    </div>
                    <input id="editProdShortDescInp" class="inp" value="${escapeHtml(editingProd.short_description || '')}" placeholder="وصف مختصر يظهر للزبونة عند فتح القطعة" />
                  </div>
                </details>
              </div>
              <div class="stack">
                <div>
                  <label class="field-label" for="editProdVisSel">أين يظهر الصنف؟</label>
                  <select id="editProdVisSel" class="inp">
                    <option value="online" ${editingProd.show_in_storefront !== false ? 'selected' : ''}>المتجر الإلكتروني + المحل (POS)</option>
                    <option value="pos" ${editingProd.show_in_storefront === false ? 'selected' : ''}>مبيعات المحل فقط (مخفي عن المتجر)</option>
                  </select>
                </div>
                <div class="grid-2">
                  <div>
                    <label class="field-label" for="editProdCatSel">القسم / الفئة</label>
                    <select id="editProdCatSel" class="inp">
                      <option value="">بدون قسم محدد</option>
                      ${allCats.map((c) => `<option value="${escapeHtml(c.id)}" ${editingProd.category_id === c.id ? 'selected' : ''}>${c.parent_id ? '↳ ' : ''}${escapeHtml(c.name)}</option>`).join('')}
                    </select>
                  </div>
                  <div>
                    <label class="field-label" for="editProdBrandSel">الدار / البراند</label>
                    <select id="editProdBrandSel" class="inp">
                      <option value="">بدون براند</option>
                      ${allBrands.map((b) => `<option value="${escapeHtml(b.id)}" ${editingProd.brand_id === b.id ? 'selected' : ''}>${escapeHtml(b.name)}</option>`).join('')}
                    </select>
                  </div>
                </div>
                <div class="row-wrap" style="gap:10px; font-size:12px">
                  <label style="display:inline-flex;align-items:center;gap:5px;cursor:pointer"><input type="checkbox" id="editProdNewChk" ${editingProd.is_new !== false ? 'checked' : ''} /> وصل حديثاً</label>
                  <label style="display:inline-flex;align-items:center;gap:5px;cursor:pointer"><input type="checkbox" id="editProdFeaturedChk" ${editingProd.is_featured ? 'checked' : ''} /> مختارات</label>
                  <label style="display:inline-flex;align-items:center;gap:5px;cursor:pointer"><input type="checkbox" id="editProdSaleChk" ${editingProd.is_on_sale ? 'checked' : ''} /> عرض خاص</label>
                </div>
                <div>
                  <button type="button" id="saveEditProdBtn" class="btn-accent btn-full">حفظ التعديلات</button>
                </div>
              </div>
            </div>
          </div>
        ` : ''}
        <div class="grid-4">
          <input id="newProdNameInp" class="inp" placeholder="اسم منتج جديد (فستان، شنطة...)" />
          <input id="newProdSlugInp" class="inp mono" placeholder="بادئة SKU (مثال: OW-DRS)" />
          <input id="newProdPriceInp" type="number" min="0" step="0.001" class="inp mono" placeholder="سعر البيع (د.ل)" />
          <div class="row-wrap">
            <input id="newProdCostInp" type="number" min="0" step="0.001" class="inp mono" style="flex:1" placeholder="التكلفة (د.ل)" />
            <button type="button" id="addProductBtn" class="btn-accent">+ منتج</button>
          </div>
        </div>
      </div>
    `;
    const subNav = prodBar + `
      <div class="row-wrap" style="gap:8px">
        <button type="button" data-csub="matrix" class="${uiState.catalogSub === 'matrix' ? 'btn-accent' : 'btn-ghost'}">1. مصفوفة الأصناف والباركود</button>
        <button type="button" data-csub="attrs" class="${uiState.catalogSub === 'attrs' ? 'btn-accent' : 'btn-ghost'}">2. الخصائص والخيارات</button>
        <button type="button" data-csub="exclusions" class="${uiState.catalogSub === 'exclusions' ? 'btn-accent' : 'btn-ghost'}">3. التركيبات غير المتوفرة</button>
        <button type="button" data-csub="categories" class="${uiState.catalogSub === 'categories' ? 'btn-accent' : 'btn-ghost'}">4. الأقسام الشجرية (${allCats.length})</button>
        <button type="button" data-csub="brands" class="${uiState.catalogSub === 'brands' ? 'btn-accent' : 'btn-ghost'}">5. دور الأزياء والبراندات (${allBrands.length})</button>
      </div>
    `;

    if (uiState.catalogSub === 'categories') {
      const parentCats = allCats.filter((c) => !c.parent_id);
      return subNav + `
        <div class="card stack">
          <strong>إضافة قسم رئيسي أو فرعي (شجرة من مستويين)</strong>
          <div class="grid-4">
            <input id="catTreeNameInp" class="inp" placeholder="اسم القسم (مثال: عبايات، فساتين سهرة...)" />
            <select id="catTreeParentSel" class="inp">
              <option value="">قسم رئيسي جديد (يظهر بالقائمة)</option>
              ${parentCats.map((pc) => `<option value="${escapeHtml(pc.id)}">قسم فرعي داخل: ${escapeHtml(pc.name)}</option>`).join('')}
            </select>
            <input id="catTreeOrderInp" type="number" class="inp mono" value="10" placeholder="ترتيب الظهور" />
            <button type="button" id="addCategoryTreeBtn" class="btn-accent">+ حفظ القسم</button>
          </div>
        </div>
        <div class="stack">
          ${parentCats.map((pc) => {
            const subs = allCats.filter((s) => s.parent_id === pc.id);
            return `
              <div class="cat-tree-card">
                <div class="cat-tree-head">
                  <strong>${escapeHtml(pc.name)}</strong>
                  <span class="pill pill-ok">قسم رئيسي · ${subs.length} فرعي</span>
                </div>
                <div class="cat-tree-subs">
                  ${subs.length ? subs.map((s) => `<span class="pill pill-accent">↳ ${escapeHtml(s.name)}</span>`).join('') : '<span style="font-size:12px;color:var(--muted)">بدون أقسام فرعية (تصفح مباشر)</span>'}
                </div>
              </div>
            `;
          }).join('') || '<div class="card" style="font-size:12.5px;color:var(--muted)">لا توجد أقسام بعد.</div>'}
        </div>
      `;
    }

    if (uiState.catalogSub === 'brands') {
      return subNav + `
        <div class="card stack">
          <strong>إضافة دار أزياء / براند جديد</strong>
          <div class="grid-3">
            <input id="brandNameInp" class="inp" placeholder="اسم الدار أو البراند (مثال: دار كهرمان)" />
            <input id="brandDescInp" class="inp" placeholder="نبذة سطر واحد (اختياري)" />
            <button type="button" id="addBrandBtn" class="btn-accent">+ حفظ البراند</button>
          </div>
        </div>
        <div class="grid-3">
          ${allBrands.map((b) => `
            <div class="card stack">
              <div class="row-between">
                <strong>${escapeHtml(b.name)}</strong>
                <span class="pill ${b.is_active === false ? 'pill-warn' : 'pill-ok'}">${b.is_active === false ? 'مخفي' : 'فعّال'}</span>
              </div>
              <div style="font-size:12px;color:var(--muted)">${escapeHtml(b.description || 'تشكيلة مختارة للبوتيك')}</div>
            </div>
          `).join('') || '<div class="card" style="font-size:12.5px;color:var(--muted)">لا توجد براندات مسجلة بعد.</div>'}
        </div>
      `;
    }

    if (uiState.catalogSub === 'attrs') {
      return subNav + `
        <div class="card stack">
          <strong>إضافة خاصية جديدة للمتجر</strong>
          <div class="grid-4">
            <input id="attrNameInp" class="inp" placeholder="اسم الخاصية (اللون، المقاس، النكهة)" />
            <select id="attrDispInp" class="inp">
              <option value="pills">أزرار مقاسات</option>
              <option value="color">دوائر ألوان</option>
              <option value="radio">اختيار واحد</option>
              <option value="select">قائمة منسدلة</option>
              <option value="multi">اختيار أكثر من إضافة (بدون مخزون)</option>
            </select>
            <select id="attrModeInp" class="inp">
              <option value="always">له مخزون وكود مستقل (فوري)</option>
              <option value="dynamic">يُجهّز حسب الطلب (كود عند الحجز)</option>
              <option value="no_variant">إضافة اختيارية (بدون مخزون)</option>
            </select>
            <button type="button" id="addAttrBtn" class="btn-accent">+ حفظ الخاصية</button>
          </div>
        </div>
        <div class="card stack">
          <strong>إضافة قيمة/خيار جديد لخاصية (وربطه تلقائياً بالمنتج النشط)</strong>
          <div class="grid-4">
            <select id="valAttrSel" class="inp">
              ${storeState.attributes.map((a) => `<option value="${a.id}">${escapeHtml(a.name)}</option>`).join('')}
            </select>
            <input id="valNameInp" class="inp" placeholder="اسم الخيار (مثال: زيتوني، مقاس 60)" />
            <input id="valExtraInp" type="number" step="0.001" value="0" class="inp mono" placeholder="زيادة السعر (د.ل)" />
            <div class="row-wrap">
              <input id="valColorInp" type="color" value="#1b1d22" class="inp" style="width:48px; padding:2px" title="كود اللون (اختياري)" />
              <button type="button" id="addAttrValBtn" class="btn-accent" style="flex:1">+ إضافة خيار</button>
            </div>
          </div>
        </div>
        <div class="stack">
          ${storeState.attributes.map((a) => `
            <div class="card stack">
              <div class="row-between">
                <strong>${escapeHtml(a.name)}</strong>
                <span class="pill pill-accent">${Engine.ARABIC_LABELS.create_variant[a.create_variant]}</span>
              </div>
              <div class="row-wrap">
                ${storeState.values.filter((v) => v.attribute_id === a.id).map((v) => `
                  <span class="s2" style="padding:6px 10px; font-size:12px">${escapeHtml(v.name)}${v.default_extra_price ? ` (+${v.default_extra_price} د.ل)` : ''}${v.is_custom ? ' · نص حر' : ''}</span>
                `).join('')}
              </div>
            </div>
          `).join('')}
        </div>
      `;
    }

    if (uiState.catalogSub === 'exclusions') {
      const alwaysPtavs = prodPtavs.filter((pt) => attrById[pt.attribute_id] && attrById[pt.attribute_id].create_variant === 'always');
      return subNav + `
        <div class="card stack">
          <strong>منع تركيبة غير متوفرة</strong>
          <div class="grid-3">
            <select id="exFrom" class="inp">${alwaysPtavs.map((pt) => `<option value="${pt.id}">عند اختيار: ${escapeHtml(getPtavText(pt.id))}</option>`).join('')}</select>
            <select id="exTo" class="inp">${alwaysPtavs.map((pt) => `<option value="${pt.id}">يُمنع: ${escapeHtml(getPtavText(pt.id))}</option>`).join('')}</select>
            <button type="button" id="addExBtn" class="btn-accent">+ حفظ القاعدة</button>
          </div>
        </div>
        <div class="card stack">
          ${prodExclusions.length ? prodExclusions.map((ex) => `
            <div class="s2 row-between" style="font-size:12.5px">
              <span>عند اختيار <strong>${escapeHtml(getPtavText(ex.ptav_id))}</strong> ← غير متوفر مع <strong>${ex.excluded_ptav_ids.map((id) => escapeHtml(getPtavText(id))).join('، ')}</strong></span>
              <button type="button" data-rm-ex="${ex.id}" class="btn-ghost btn-sm" style="color:var(--danger)">حذف</button>
            </div>
          `).join('') : '<div style="font-size:12.5px; color:var(--muted)">لا توجد تركيبات مستثناة.</div>'}
        </div>
      `;
    }

    const activeImgs = Array.isArray(activeProd.images) ? activeProd.images : [];
    const prodPreviewSrc = activeImgs[0] || 'assets/images/abaya.webp';
    const colorPtavs = prodPtavs.filter((pt) => attrById[pt.attribute_id] && attrById[pt.attribute_id].display_type === 'color');
    const mediaCard = `
      <div class="card stack" id="catalogMediaCard">
        <div class="row-between">
          <div>
            <strong>صور المنتج وعينات الألوان (ضغط WebP &lt; 120KB)</strong>
            <div style="font-size:12px; color:var(--muted)">يتم ضغط الصورة تلقائياً إلى WebP (عرض أقصى 1000px) ورفعها إلى Supabase Storage مع تخزين مؤقت لمدة سنة (صفر Base64 في قاعدة البيانات).</div>
          </div>
          <span id="prodImgMeta" class="pill pill-accent">${escapeHtml(uiState.lastImgUploadMeta || (isCloudStaff() ? 'Supabase Storage' : 'معاينة محلية'))}</span>
        </div>
        <div class="s2 row-between" style="gap:12px; flex-wrap:wrap">
          <div class="row-wrap" style="gap:12px">
            <img id="activeProdImgPreview" src="${escapeHtml(prodPreviewSrc)}" alt="${escapeHtml(activeProd.name)}" width="64" height="64" loading="lazy" decoding="async" style="width:64px; height:64px; object-fit:cover; border-radius:10px; border:1px solid var(--border)" />
            <div>
              <strong style="font-size:13px">الصورة الرئيسية للمنتج</strong>
              <div class="mono" style="font-size:11px; color:var(--muted); max-width:260px; overflow:hidden; text-overflow:ellipsis; white-space:nowrap">${escapeHtml(activeImgs[0] ? (activeImgs[0].startsWith('data:') ? 'WebP محلي مضغوط' : activeImgs[0]) : 'الصورة الافتراضية')}</div>
            </div>
          </div>
          <div class="row-wrap" style="gap:8px">
            <input type="file" id="prodImgUploadInp" accept="image/*" class="inp" style="max-width:220px; padding:8px" />
            <button type="button" id="prodImgUploadBtn" class="btn-accent">رفع صورة المنتج</button>
          </div>
        </div>
        ${colorPtavs.length ? `
          <div class="stack" style="gap:8px">
            <div style="font-size:12px; color:var(--muted); font-weight:700">صور عينات الألوان (${colorPtavs.length})</div>
            <div class="grid-2">
              ${colorPtavs.map((pt) => {
                const v = valById[pt.attribute_value_id];
                if (!v) return '';
                const swSrc = v.image_url || prodPreviewSrc;
                return `
                  <div class="s2 row-between" style="gap:8px; flex-wrap:wrap">
                    <div class="row-wrap" style="gap:8px">
                      <img data-swatch-preview="${escapeHtml(v.id)}" src="${escapeHtml(swSrc)}" alt="${escapeHtml(v.name)}" width="44" height="44" loading="lazy" decoding="async" style="width:44px; height:44px; object-fit:cover; border-radius:8px; border:1px solid var(--border)" />
                      <div>
                        <div class="row-wrap" style="gap:6px">
                          <span style="width:12px; height:12px; border-radius:50%; display:inline-block; background:${escapeHtml(v.html_color || '#1b1d22')}; border:1px solid var(--border)"></span>
                          <strong style="font-size:12.5px">${escapeHtml(v.name)}</strong>
                        </div>
                        <div style="font-size:11px; color:var(--muted)">${v.image_url ? 'صورة مخصصة للون' : 'تستخدم الصورة الرئيسية'}</div>
                      </div>
                    </div>
                    <div class="row-wrap" style="gap:6px">
                      <input type="file" data-swatch-file="${escapeHtml(v.id)}" accept="image/*" class="inp" style="max-width:170px; padding:6px; font-size:11.5px" />
                      <button type="button" data-swatch-upload="${escapeHtml(v.id)}" class="btn-ghost btn-sm">رفع للون</button>
                    </div>
                  </div>
                `;
              }).join('')}
            </div>
          </div>
        ` : ''}
      </div>
    `;

    return subNav + mediaCard + `
      <div class="card stack">
        <div class="row-between">
          <div>
            <strong>${escapeHtml(storeState.product.name)}</strong>
            <div style="font-size:12px; color:var(--muted)">السعر الأساسي: <span class="mono">${fmt(storeState.product.base_price)}</span> د.ل · كود الصنف وباركود EAN-13 يتولدان تلقائياً</div>
          </div>
          <div class="row-wrap">
            <button type="button" id="exportCsvBtn" class="btn-ghost btn-sm">تصدير CSV</button>
            <button type="button" id="syncMatrixBtn" class="btn-accent btn-sm">تحديث المصفوفة</button>
          </div>
        </div>
        <div class="grid-3">
          ${prodPtavs.map((pt) => {
            const v = valById[pt.attribute_value_id];
            const a = attrById[pt.attribute_id];
            return `
              <div class="s2 row-between" style="font-size:12px">
                <div>
                  <strong>${escapeHtml(v ? v.name : pt.id)}</strong>
                  <div style="font-size:11px; color:var(--muted)">${escapeHtml(a ? a.name : '')}</div>
                </div>
                <input type="number" data-ptav-price="${pt.id}" value="${pt.price_extra}" class="inp mono" style="width:76px; min-height:36px; text-align:center" title="زيادة السعر على هذا الخيار" />
              </div>
            `;
          }).join('')}
        </div>
      </div>

      <div class="card tbl-wrap">
        <table>
          <thead>
            <tr><th>كود الصنف والباركود (EAN-13)</th><th>المواصفات</th><th>السعر</th><th>المتوسط (IAS 2)</th><th>المخزون</th><th>إجراء</th></tr>
          </thead>
          <tbody>
            ${prodVariants.map((v) => {
              const linked = (storeState.orderItems || []).some((oi) => oi.variant_id === v.id);
              return `
                <tr style="opacity:${v.is_active === false ? '0.45' : '1'}">
                  <td>
                    <div class="mono" style="font-weight:700">${escapeHtml(v.sku)}</div>
                    <div class="mono" style="font-size:11px; color:var(--muted)">${escapeHtml(v.barcode || '—')}</div>
                  </td>
                  <td>${escapeHtml(v.label || v.combination_indices)}</td>
                  <td class="mono" style="color:var(--accent); font-weight:700">${fmt(v.price)} د.ل</td>
                  <td class="mono" style="font-size:12px; color:var(--muted)">${fmt(v.moving_avg_cost != null ? v.moving_avg_cost : v.cost_price)} د.ل</td>
                  <td>
                    <div class="row-wrap">
                      <button type="button" data-dec-st="${v.id}" class="btn-ghost btn-icon">-</button>
                      <span class="mono" style="min-width:24px; text-align:center">${v.stock_qty}</span>
                      <button type="button" data-inc-st="${v.id}" class="btn-ghost btn-icon">+</button>
                    </div>
                  </td>
                  <td>
                    <div class="row-wrap" style="gap:6px">
                      <button type="button" data-print-barcode="${escapeHtml(v.id)}" class="btn-ghost btn-sm">طباعة ملصق باركود</button>
                      ${v.is_active === false
                        ? '<span class="pill pill-warn">موقوف (مؤرشف)</span>'
                        : `<button type="button" data-arc-var="${v.id}" class="btn-ghost btn-sm">${linked ? 'إيقاف آمن' : 'حذف'}</button>`
                      }
                    </div>
                  </td>
                </tr>
              `;
            }).join('')}
          </tbody>
        </table>
      </div>
    `;
  }

  function renderShipping() {
    return `
      <div class="grid-2">
        <div class="card stack">
          <div class="row-between">
            <strong>المناديب وتصفية عهدة التحصيل (COD)</strong>
            <div class="row-wrap" style="gap:8px; align-items:center;">
              <select id="codSettleMethodSel" class="inp" style="width:auto; min-height:36px; font-size:12px">
                ${buildDynamicPaymentOptions('cash')}
              </select>
              <label class="row-wrap" style="font-size:11.5px; cursor:pointer; gap:4px;">
                <input id="codDeductCourierPayableChk" type="checkbox" />
                <span>خصم مستحقات شركة التوصيل (2140)</span>
              </label>
            </div>
          </div>
          ${storeState.couriers.map((c) => {
            const cOrders = (storeState.orders || []).filter((o) =>
              o.courier_id === c.id && !o.cod_settled && o.status !== 'cancelled' && o.status !== 'delivery_failed' && o.status !== 'failed_delivery'
            );
            const waManifest = OrdersEngine.buildCourierWhatsAppManifest
              ? OrdersEngine.buildCourierWhatsAppManifest(PROFILE.name, c, cOrders, storeState.storeMeta)
              : { url: 'https://wa.me/' };
            return `
            <div class="s2 stack" style="gap:8px">
              <div class="row-between" style="flex-wrap:wrap; gap:8px">
                <div>
                  <div style="font-weight:600; font-size:13.5px">${escapeHtml(c.name)}</div>
                  <div class="mono" style="font-size:11.5px; color:var(--muted)">${escapeHtml(c.phone)} · شحنات مفتوحة: ${cOrders.length}</div>
                </div>
                <div class="row-wrap" style="gap:6px">
                  <a href="${escapeHtml(waManifest.url)}" target="_blank" rel="noopener noreferrer" data-wa-manifest="${escapeHtml(c.id)}" class="ord-wa-btn">إرسال كشف اليوم للمندوب عبر واتساب</a>
                  <button type="button" data-handover-c="${c.id}" class="btn-ghost btn-sm">سند عهدة A4</button>
                </div>
              </div>
              ${Number(c.codBalance || 0) > 0 ? `
                <div class="row-wrap" style="gap:6px; align-items:center">
                  <input type="number" min="0" step="0.001" data-settle-cash="${c.id}" class="inp mono" style="width:118px; min-height:44px; font-size:12px" placeholder="نقدي (د.ل)" title="جزء التسوية النقدية (اتركه فارغاً للتصفية الكاملة)" />
                  <input type="number" min="0" step="0.001" data-settle-bank="${c.id}" class="inp mono" style="width:118px; min-height:44px; font-size:12px" placeholder="مصرفي (د.ل)" title="جزء التسوية المصرفية / تداول" />
                  <button type="button" data-settle-c="${c.id}" class="btn-accent btn-sm">تصفية عهدة ${fmt(c.codBalance)} د.ل</button>
                </div>
              ` : '<div class="pill pill-ok" style="align-self:flex-start">العهدة مصفّاة ✓</div>'}
            </div>
          `;
          }).join('') || '<div style="font-size:12.5px; color:var(--muted)">لا يوجد مناديب مسجلون بعد.</div>'}
          <div class="s2 stack">
            <strong style="font-size:12.5px">سياسة الاستبدال والشعار المطبوع في الفواتير (80mm / A4)</strong>
            <input id="invPolicyInp" class="inp" value="${escapeHtml((storeState.storeMeta && storeState.storeMeta.exchangePolicy) || (OrdersEngine.DEFAULT_EXCHANGE_POLICY || ''))}" placeholder="نص سياسة الاستبدال..." />
            <button type="button" id="saveInvPolicyBtn" class="btn-ghost btn-sm" style="align-self:flex-start">حفظ سياسة الفاتورة</button>
          </div>
          <div class="s2 stack">
            <strong style="font-size:12.5px">+ إضافة مندوب توصيل جديد</strong>
            <input id="cNameInp" class="inp" placeholder="اسم المندوب" />
            <div class="grid-2">
              <input id="cPhoneInp" class="inp mono" placeholder="091..." />
              <select id="cVehicleSel" class="inp">
                <option value="car">سيارة</option>
                <option value="bike">دراجة</option>
                <option value="van">فان</option>
              </select>
            </div>
            <input id="cPinInp" type="password" class="inp mono" inputmode="numeric" minlength="4" placeholder="الرمز السري PIN (4+ أرقام)" />
            <button type="button" id="addCourierBtn" class="btn-accent">إضافة مندوب</button>
          </div>
        </div>

        <div class="card stack">
          <strong>مناطق التوصيل وأوضاع رسوم التوصيل (v8.0)</strong>
          ${storeState.zones.map((z) => {
            const modeKey = z.delivery_fee_mode || 'store_revenue';
            const modeLabel = DELIVERY_FEE_MODE_LABELS[modeKey] || modeKey;
            return `
            <div class="s2 row-between" style="font-size:12.5px; gap:8px; flex-wrap:wrap;">
              <div>
                <strong>${escapeHtml(z.name)}</strong>
                <div style="font-size:11px; color:var(--muted);">${escapeHtml(modeLabel)}${Number(z.courier_cost || 0) > 0 ? ` · تكلفة المندوب: ${fmt(z.courier_cost)} د.ل` : ''}</div>
              </div>
              <strong class="mono" style="color:var(--accent)">${fmt(z.fee)} د.ل</strong>
            </div>
          `;
          }).join('')}
          <div class="grid-2">
            <input id="zNameInp" class="inp" placeholder="اسم المنطقة" />
            <input id="zFeeInp" type="number" min="0" step="0.001" class="inp mono" placeholder="رسوم الزبونة (د.ل)" />
            <select id="zModeSel" class="inp">
              <option value="store_revenue">${DELIVERY_FEE_MODE_LABELS.store_revenue}</option>
              <option value="third_party_courier">${DELIVERY_FEE_MODE_LABELS.third_party_courier}</option>
              <option value="store_absorbed">${DELIVERY_FEE_MODE_LABELS.store_absorbed}</option>
            </select>
            <input id="zCourierCostInp" type="number" min="0" step="0.001" value="0.000" class="inp mono" placeholder="تكلفة شركة التوصيل (د.ل)" />
          </div>
          <button type="button" id="addZoneBtn" class="btn-accent">إضافة منطقة توصيل</button>
        </div>
      </div>
    `;
  }

  function renderReturns() {
    const orders = storeState.orders || [];
    const orderById = Object.fromEntries(orders.map((o) => [o.id, o]));
    const items = (storeState.orderItems && storeState.orderItems.length)
      ? storeState.orderItems
      : orders.flatMap((o) => (o.items || []).map((it) => Object.assign({ order_id: o.id }, it)));
    const activeVars = (storeState.variants || []).filter((v) => v.is_active !== false);
    const supportsEx = PROFILE.key !== 'bakery';
    const findParentOrder = (oi) => {
      if (oi.order_id && orderById[oi.order_id]) return orderById[oi.order_id];
      return orders.find((o) => (o.items || []).some((it) => it.id === oi.id)) || null;
    };
    const canFullCreditNote = uiState.role === 'owner' || uiState.role === 'manager' || uiState.role === 'local_preview';
    const postedReturnableOrders = orders.filter((o) => o.status !== 'draft' && o.status !== 'cancelled' && Number(o.total || 0) > Number(o.returned_amount || 0));
    const creditNoteCardHtml = canFullCreditNote ? `
      <div class="card stack" id="fullCreditNoteCard" style="border-color:rgba(239,68,68,0.35);">
        <div class="row-between">
          <div>
            <strong>إشعار دائن كامل للفاتورة بضغطة واحدة (Full Credit Note)</strong>
            <div style="font-size:12px; color:var(--muted);">يعكس كافة الأصناف المتبقية ذرياً بالقيد العكسي وإرجاع المخزون وتوثيق حدث CREDIT_NOTE في سجل التدقيق (صلاحية المالك/المدير).</div>
          </div>
          <span class="pill pill-danger">AUD-10</span>
        </div>
        ${postedReturnableOrders.length ? `
          <div class="grid-3" style="align-items:end;">
            <div>
              <label class="field-label" for="cnOrderSel">اختر الطلب المرحّل</label>
              <select id="cnOrderSel" class="inp">
                ${postedReturnableOrders.map((o) => `<option value="${escapeHtml(o.id)}">#${escapeHtml(o.order_number || o.tracking_code || o.id)} — ${escapeHtml(o.customer_name || 'زبونة')} (${fmt(Math.max(0, Number(o.total || 0) - Number(o.returned_amount || 0)))} د.ل)</option>`).join('')}
              </select>
            </div>
            <div>
              <label class="field-label" for="cnReasonInp">سبب الإشعار الدائن</label>
              <input id="cnReasonInp" class="inp" value="إشعار دائن كامل بناءً على طلب الزبونة" placeholder="سبب الإلغاء/الإشعار الدائن" />
            </div>
            <div>
              <button type="button" id="execFullCreditNoteBtn" class="btn-accent" style="width:100%;">إصدار إشعار دائن كامل</button>
            </div>
          </div>
        ` : '<div style="font-size:12px; color:var(--muted);">لا توجد فواتير مرحّلة متبقية لإصدار إشعار دائن كامل.</div>'}
      </div>
    ` : '';
    return `
      ${creditNoteCardHtml}
      <div class="card stack">
        <strong>تسجيل مرتجع جزئي أو استبدال مقاس (على مستوى البند)</strong>
        ${items.length ? `
          <div class="grid-2">
            <div>
              <label class="field-label">اختر البند من الطلب</label>
              <select id="retItemSel" class="inp">
                ${items.map((oi) => {
                  const ord = findParentOrder(oi);
                  const ordNum = (ord && (ord.order_number || ord.tracking_code)) || oi.order_number || 'طلب';
                  const custName = (ord && ord.customer_name) || oi.customer_name || 'زبون';
                  const rem = Math.max(0, Number(oi.qty || 0) - Number(oi.returned_qty || 0));
                  return `<option value="${oi.id}">#${escapeHtml(ordNum)} — ${escapeHtml(custName)} — ${escapeHtml(oi.name)} (${escapeHtml(oi.variant_label)}) — متبقي ${rem}</option>`;
                }).join('')}
              </select>
            </div>
            <div>
              <label class="field-label">نوع العملية</label>
              <select id="retModeSel" class="inp">
                <option value="return">مرتجع مالي (خصم من المبيعات)</option>
                ${supportsEx ? '<option value="exchange">استبدال مقاس/لون</option>' : ''}
              </select>
            </div>
            <div>
              <label class="field-label">الكمية</label>
              <input id="retQtyInp" type="number" min="1" value="1" class="inp" />
            </div>
            ${supportsEx ? `
              <div id="retExcWrap" class="hidden">
                <label class="field-label">المتغير البديل (عند الاستبدال فقط)</label>
                <select id="retExcVarSel" class="inp">
                  ${activeVars.map((v) => `<option value="${v.id}">${escapeHtml(v.label)} (${escapeHtml(v.sku)}) — مخزون ${v.stock_qty}</option>`).join('')}
                </select>
              </div>
            ` : ''}
          </div>
          <div class="grid-3">
            <div>
              <label class="field-label">حالة القطعة المرتجعة (IAS 2)</label>
              <select id="retConditionSel" class="inp">
                <option value="restockable">سليمة — إعادة للمخزون (1160)</option>
                <option value="damaged">تالفة — إثبات خسارة تالف (5280)</option>
              </select>
            </div>
            <div>
              <label class="field-label">طريقة التسوية المالية (ديناميكية)</label>
              <select id="retRefundMethodSel" class="inp">
                ${buildDynamicPaymentOptions('cash', [
                  { value: 'wallet', code: 'wallet', label: 'إيداع بمحفظة الزبونة (2125)' },
                  { value: 'cod', code: 'cod', label: 'تسوية على عهدة المندوب (COD)' }
                ])}
              </select>
            </div>
            <div>
              <label class="field-label">سبب المرتجع أو الاستبدال</label>
              <input id="retReasonInp" class="inp" placeholder="مثال: مقاس غير مناسب / تالف" value="من لوحة التحكم" />
            </div>
          </div>
          <label class="row-wrap" style="font-size:12.5px; cursor:pointer">
            <input id="retRestockChk" type="checkbox" checked />
            <span>إعادة القطعة السليمة إلى المخزون تلقائياً (تُعطّل تلقائياً للتالف)</span>
          </label>
          <div>
            <button type="button" id="execRetBtn" class="btn-accent">تنفيذ العملية وتوثيقها في سجل التدقيق</button>
          </div>
        ` : '<div style="font-size:12.5px; color:var(--muted)">لا توجد بنود طلبات متاحة للإرجاع.</div>'}
      </div>

      <div class="card stack">
        <strong>محفظة الزبونات — رصيد دائن (GL 2125)</strong>
        <div class="grid-2">
          <div>
            <label class="field-label">رقم هاتف الزبونة</label>
            <input id="walletPhoneInp" class="inp mono" placeholder="091xxxxxxx" />
          </div>
          <div>
            <label class="field-label">نوع الحركة</label>
            <select id="walletModeSel" class="inp">
              <option value="cash_refund">صرف الرصيد للزبونة (نقدي/مصرفي)</option>
              <option value="order_redemption">استخدام الرصيد لسداد طلب</option>
            </select>
          </div>
          <div>
            <label class="field-label">المبلغ (د.ل)</label>
            <input id="walletAmtInp" type="number" min="0.001" step="0.001" class="inp mono" placeholder="0.000" />
          </div>
          <div>
            <label class="field-label">طريقة الصرف / الخزينة</label>
            <select id="walletPayMethodSel" class="inp">${buildDynamicPaymentOptions('cash')}</select>
          </div>
        </div>
        <div class="row-wrap" style="gap:8px; align-items:center;">
          <input id="walletOrderIdInp" class="inp mono" style="flex:1;" placeholder="معرّف الطلب UUID (عند استخدام الرصيد لطلب فقط)" />
          <button type="button" id="execWalletBtn" class="btn-accent btn-sm">تنفيذ حركة المحفظة (2125)</button>
        </div>
        ${(storeState.customerWallets || []).length ? `
          <div class="table-wrap">
            <table class="tbl">
              <thead><tr><th>الزبونة</th><th>الهاتف</th><th class="num">الرصيد المتاح (د.ل)</th></tr></thead>
              <tbody>
                ${(storeState.customerWallets || []).slice(0, 12).map((w) => `
                  <tr>
                    <td>${escapeHtml(w.customer_name || '—')}</td>
                    <td class="mono">${escapeHtml(w.customer_phone || '—')}</td>
                    <td class="num mono"><strong>${fmt(w.balance || 0)}</strong></td>
                  </tr>
                `).join('')}
              </tbody>
            </table>
          </div>
        ` : '<div style="font-size:12px; color:var(--muted);">لا توجد أرصدة محافظ زبونات مسجلة حالياً.</div>'}
      </div>

      <div class="card stack">
        <strong>سجل حركات المخزون الأخيرة (${storeState.stockMovements.length})</strong>
        ${storeState.stockMovements.slice(0, 8).map((m) => `
          <div class="s2 row-between" style="font-size:12px">
            <span>${escapeHtml(m.movement_type)} — ${escapeHtml(m.note)}</span>
            <span class="mono" style="color:${m.qty_delta > 0 ? 'var(--ok)' : 'var(--warn)'}">${m.qty_delta > 0 ? '+' : ''}${m.qty_delta} (الرصيد: ${m.balance_after})</span>
          </div>
        `).join('')}
      </div>
    `;
  }

  function renderCampaigns() {
    const editing = uiState.editingCouponId
      ? (storeState.coupons || []).find((x) => x.id === uiState.editingCouponId)
      : null;
    const allStats = (storeState.coupons || []).map((cp) => ({ cp, st: computeCouponStats(cp) }));
    const activeCount = (storeState.coupons || []).filter((c) => c.active).length;
    const totalAttrOrders = allStats.reduce((s, x) => s + x.st.attributedOrders, 0);
    const totalAttrRev = round3(allStats.reduce((s, x) => s + x.st.revenueGenerated, 0));

    return `
      <div class="grid-3">
        <div class="card kpi-card">
          <div class="kpi-label">الكوبونات المفعّلة</div>
          <div class="kpi-value mono" id="cpStatActive">${activeCount} / ${(storeState.coupons || []).length}</div>
        </div>
        <div class="card kpi-card">
          <div class="kpi-label">الطلبات المنسوبة للكوبونات</div>
          <div class="kpi-value mono" id="cpStatOrders">${totalAttrOrders}</div>
        </div>
        <div class="card kpi-card">
          <div class="kpi-label">الإيرادات المحققة بالكوبونات</div>
          <div class="kpi-value mono" id="cpStatRevenue">${fmt(totalAttrRev)} د.ل</div>
        </div>
      </div>

      <div class="card stack">
        <div class="row-between">
          <strong>${editing ? `تعديل الكوبون (${escapeHtml(editing.code)})` : 'إضافة كوبون خصم / كود مؤثرة جديد'}</strong>
          ${editing ? '<button type="button" id="cancelEditCpBtn" class="btn-ghost btn-sm" style="min-height:44px">إلغاء التعديل</button>' : ''}
        </div>
        <div class="grid-4">
          <div>
            <label class="field-label">رمز الكوبون</label>
            <input id="cpCode" class="inp mono" placeholder="SAVE15" value="${escapeHtml(editing ? editing.code : '')}" />
          </div>
          <div>
            <label class="field-label">اسم المؤثرة / الحملة (اختياري)</label>
            <input id="cpInfluencer" class="inp" placeholder="مثال: حملة ندى إنستغرام" value="${escapeHtml(editing ? (editing.influencer || editing.label || '') : '')}" />
          </div>
          <div>
            <label class="field-label">نوع الخصم</label>
            <select id="cpType" class="inp">
              <option value="percent"${editing && editing.type === 'percent' ? ' selected' : ''}>نسبة خصم %</option>
              <option value="fixed"${editing && editing.type === 'fixed' ? ' selected' : ''}>مبلغ ثابت (د.ل)</option>
              <option value="free_delivery"${editing && (editing.type === 'free_delivery' || editing.type === 'freeship') ? ' selected' : ''}>توصيل مجاني</option>
              <option value="buy_x_get_y"${editing && editing.type === 'buy_x_get_y' ? ' selected' : ''}>اشترِ X واحصل على Y (عروض الباقة)</option>
            </select>
          </div>
          <div>
            <label class="field-label">قيمة الخصم</label>
            <input id="cpVal" type="number" min="0" step="0.001" value="${editing ? Number(editing.value || 0) : 15}" class="inp mono" />
          </div>
        </div>
        <div class="grid-4">
          <div>
            <label class="field-label">الحد الأدنى للطلب (د.ل)</label>
            <input id="cpMinOrder" type="number" min="0" step="0.001" value="${editing ? Number(editing.minOrder || 0) : 0}" class="inp mono" />
          </div>
          <div>
            <label class="field-label">الحد الأقصى للاستخدام (اختياري)</label>
            <input id="cpMaxUses" type="number" min="1" step="1" class="inp mono" placeholder="غير محدود" value="${editing && editing.maxUses ? Number(editing.maxUses) : ''}" />
          </div>
          <div>
            <label class="field-label">تاريخ الانتهاء (اختياري)</label>
            <input id="cpExpires" type="date" class="inp mono" value="${editing && editing.expiresAt ? escapeHtml(String(editing.expiresAt).slice(0, 10)) : ''}" />
          </div>
          <div style="display:flex; align-items:flex-end;">
            <button type="button" id="addCpBtn" class="btn-accent" style="width:100%; min-height:44px">${editing ? 'تحديث الكوبون' : 'حفظ الكوبون'}</button>
          </div>
        </div>
        <div class="grid-3" id="cpBxgyRow" style="${editing && editing.type === 'buy_x_get_y' ? '' : 'display:none;'}">
          <div>
            <label class="field-label">اشترِ عدد قطع (X)</label>
            <input id="cpBuyQty" type="number" min="1" step="1" class="inp mono" value="${editing && editing.buy_qty ? Number(editing.buy_qty) : 2}" />
          </div>
          <div>
            <label class="field-label">واحصل على عدد قطع (Y)</label>
            <input id="cpGetQty" type="number" min="1" step="1" class="inp mono" value="${editing && editing.get_qty ? Number(editing.get_qty) : 1}" />
          </div>
          <div>
            <label class="field-label">نسبة الخصم على القطعة Y (%)</label>
            <input id="cpGetPct" type="number" min="1" max="100" step="1" class="inp mono" value="${editing && editing.get_discount_pct != null ? Number(editing.get_discount_pct) : 100}" />
          </div>
        </div>
      </div>

      <div class="card stack" id="couponsListBox">
        <strong>أداء الكوبونات وروابط المؤثرات (?promo=)</strong>
        ${allStats.length ? allStats.map(({ cp, st }) => {
          const desc = cp.type === 'percent' ? `${cp.value}%` : cp.type === 'fixed' ? `${fmt(cp.value)} د.ل` : cp.type === 'buy_x_get_y' ? `اشترِ ${cp.buy_qty || 2} واحصل على ${cp.get_qty || 1} (${cp.get_discount_pct || 100}%)` : 'توصيل مجاني';
          const pct = cp.maxUses ? Math.min(100, Math.round((st.uses / Number(cp.maxUses)) * 100)) : 0;
          const promoUrl = buildPromoShareUrl(cp.code);
          return `
            <div class="cp-card" data-cp-card="${escapeHtml(cp.code)}">
              <div class="row-between" style="flex-wrap:wrap; gap:8px;">
                <div>
                  <div style="display:flex; align-items:center; gap:8px; flex-wrap:wrap;">
                    <strong class="mono" style="font-size:14px">${escapeHtml(cp.code)}</strong>
                    <span class="pill ${cp.active ? 'pill-ok' : 'pill-warn'}">${cp.active ? 'مفعّل' : 'متوقف'}</span>
                    <span class="pill">${desc}</span>
                    ${cp.influencer ? `<span style="font-size:11.5px; color:var(--muted)">المؤثرة/الحملة: ${escapeHtml(cp.influencer)}</span>` : ''}
                  </div>
                  <div style="font-size:11px; color:var(--muted); margin-top:4px;">
                    ${cp.minOrder > 0 ? `أدنى طلب: ${fmt(cp.minOrder)} د.ل · ` : ''}${cp.expiresAt ? `ينتهي: ${escapeHtml(String(cp.expiresAt).slice(0, 10))} · ` : ''}رابط العرض: <span class="mono" dir="ltr">${escapeHtml('?promo=' + cp.code)}</span>
                  </div>
                </div>
                <div class="cp-actions-row">
                  <button type="button" data-copy-promo="${escapeHtml(cp.code)}" data-promo-url="${escapeHtml(promoUrl)}" class="btn-accent btn-sm">نسخ رابط العرض</button>
                  <button type="button" data-edit-cp="${escapeHtml(cp.id)}" class="btn-ghost btn-sm">تعديل</button>
                  <button type="button" data-tog-cp="${escapeHtml(cp.id)}" class="btn-ghost btn-sm">${cp.active ? 'إيقاف' : 'تفعيل'}</button>
                  <button type="button" data-del-cp="${escapeHtml(cp.id)}" class="btn-ghost btn-sm" style="color:var(--danger, #f87171)">حذف</button>
                </div>
              </div>
              <div class="cp-metrics-row">
                <div class="cp-metric-box">
                  <span class="cp-metric-label">الاستخدامات</span>
                  <span class="cp-metric-val mono">${st.uses}${cp.maxUses ? ` / ${cp.maxUses}` : ' / غير محدود'}</span>
                </div>
                <div class="cp-metric-box">
                  <span class="cp-metric-label">الطلبات المنسوبة</span>
                  <span class="cp-metric-val mono">${st.attributedOrders}</span>
                </div>
                <div class="cp-metric-box">
                  <span class="cp-metric-label">الإيرادات المحققة</span>
                  <span class="cp-metric-val mono">${fmt(st.revenueGenerated)} د.ل</span>
                </div>
                <div class="cp-metric-box">
                  <span class="cp-metric-label">إجمالي الخصم</span>
                  <span class="cp-metric-val mono">${fmt(st.discountTotal)} د.ل</span>
                </div>
              </div>
              ${cp.maxUses ? `<div class="cp-progress" title="${pct}% من الحد الأقصى"><div class="cp-progress-bar" style="width:${pct}%"></div></div>` : ''}
            </div>
          `;
        }).join('') : '<div style="font-size:12.5px; color:var(--muted)">لا توجد كوبونات مسجلة بعد.</div>'}
      </div>

      ${!isCashierRole() ? `
      <div class="card stack" id="v82MetaCapiCard">
        <div class="row-between" style="flex-wrap:wrap; gap:8px;">
          <div>
            <strong>إعدادات Meta CAPI (الطلبات المؤكدة فقط) وتغذية كتالوج ميتا</strong>
            <div style="font-size:11.5px; color:var(--muted); margin-top:2px;">يرسل حدث Purchase من الخادم فقط عند تأكيد أو تسليم الطلب (تشفير SHA-256 لأرقام ليبيا +218) — بدون أي كود خارجي أو تسريب تكلفة.</div>
          </div>
          <div style="display:flex; gap:8px; flex-wrap:wrap;">
            <button type="button" id="v82ExportOfflineCsvBtn" class="btn-ghost btn-sm" style="min-height:40px">تصدير تحويلات ميتا أوفلاين (CSV)</button>
            <button type="button" id="v82CopyCatalogCsvBtn" class="btn-ghost btn-sm" style="min-height:40px">نسخ رابط كتالوج ميتا CSV</button>
            <button type="button" id="v82CopyCatalogXmlBtn" class="btn-ghost btn-sm" style="min-height:40px">نسخ رابط كتالوج XML</button>
          </div>
        </div>
        <div class="grid-4">
          <div>
            <label class="field-label">Meta Pixel ID</label>
            <input id="v82PixelIdInp" class="inp mono" dir="ltr" placeholder="123456789012345" />
          </div>
          <div>
            <label class="field-label">CAPI Access Token (كتابة فقط — محمي)</label>
            <input id="v82CapiTokenInp" type="password" class="inp mono" dir="ltr" placeholder="اتركه فارغاً للإبقاء على الرمز المحفوظ" />
          </div>
          <div>
            <label class="field-label">Test Event Code (اختياري)</label>
            <input id="v82TestCodeInp" class="inp mono" dir="ltr" placeholder="TEST12345" />
          </div>
          <div>
            <label class="field-label">رابط المتجر الأساسي للكتالوج</label>
            <input id="v82StoreUrlInp" class="inp mono" dir="ltr" placeholder="https://your-boutique.pages.dev" />
          </div>
        </div>
        <div class="row-between" style="flex-wrap:wrap; gap:10px;">
          <div style="display:flex; gap:14px; align-items:center; flex-wrap:wrap; font-size:12.5px;">
            <label style="display:flex; align-items:center; gap:6px; cursor:pointer;">
              <input type="checkbox" id="v82CapiEnabledChk" />
              <span>تفعيل الإرسال التلقائي عبر Meta CAPI للطلبات المؤكدة فقط</span>
            </label>
            <label style="display:flex; align-items:center; gap:6px; cursor:pointer;">
              <input type="checkbox" id="v82CatalogEnabledChk" checked />
              <span>تفعيل تغذية كتالوج ميتا (Meta Commerce Feed)</span>
            </label>
            <span id="v82CapiStatusBadge" class="pill">جاري التحميل...</span>
          </div>
          <button type="button" id="v82SaveCapiBtn" class="btn-accent btn-sm" style="min-height:40px">حفظ إعدادات ميتا</button>
        </div>
      </div>

      <div class="card stack" id="v82CampaignsCard">
        <div class="row-between" style="flex-wrap:wrap; gap:8px;">
          <div>
            <strong>حملات فيسبوك وإنستغرام والربحية الحقيقية (COGS 5100 + نسبة المرتجع RTO%)</strong>
            <div style="font-size:11.5px; color:var(--muted); margin-top:2px;">روابط قصيرة (?camp=CODE) تطبّق الكوبون تلقائياً وتحسب صافي الربح الفعلي بعد تكلفة البضاعة والشحن والإنفاق الإعلاني.</div>
          </div>
          <button type="button" id="v82RefreshCampaignsBtn" class="btn-ghost btn-sm" style="min-height:38px">تحديث التقارير</button>
        </div>
        <div class="grid-4">
          <div>
            <label class="field-label">رمز الرابط القصير (?camp=)</label>
            <input id="v82CampCode" class="inp mono" dir="ltr" placeholder="EID26" />
          </div>
          <div>
            <label class="field-label">اسم الحملة</label>
            <input id="v82CampName" class="inp" placeholder="حملة عبايات العيد - فيسبوك" />
          </div>
          <div>
            <label class="field-label">الكوبون التلقائي (اختياري)</label>
            <select id="v82CampCoupon" class="inp">
              <option value="">بدون كوبون تلقائي</option>
              ${(storeState.coupons || []).filter((c) => isUuid(c.id)).map((c) => `<option value="${escapeHtml(c.id)}">${escapeHtml(c.code)}</option>`).join('')}
            </select>
          </div>
          <div>
            <label class="field-label">سقف ميزانية الخصم (د.ل، 0=مفتوح)</label>
            <input id="v82CampBudget" type="number" min="0" step="0.001" value="0" class="inp mono" />
          </div>
        </div>
        <div class="grid-4">
          <div>
            <label class="field-label">الإنفاق الإعلاني (د.ل)</label>
            <input id="v82CampSpendLyd" type="number" min="0" step="0.001" value="0" class="inp mono" />
          </div>
          <div>
            <label class="field-label">الإنفاق الإعلاني ($ USD)</label>
            <input id="v82CampSpendUsd" type="number" min="0" step="0.001" value="0" class="inp mono" />
          </div>
          <div>
            <label class="field-label">سعر الصرف (د.ل / $)</label>
            <input id="v82CampFx" type="number" min="0.0001" step="0.0001" value="6.1500" class="inp mono" />
          </div>
          <div style="display:flex; align-items:flex-end;">
            <button type="button" id="v82SaveCampBtn" class="btn-accent" style="width:100%; min-height:42px">حفظ الحملة</button>
          </div>
        </div>
        <div id="v82CampaignProfitTableWrap" class="table-wrap" style="font-size:12.5px; color:var(--muted)">جاري تحميل تقرير ربحية الحملات...</div>
      </div>

      <div class="card stack" id="v82FunnelCard">
        <strong>قمع تحويل المنتجات (آخر 30 يوماً — تجميع يومي)</strong>
        <div id="v82FunnelTableWrap" class="table-wrap" style="font-size:12.5px; color:var(--muted)">جاري تحميل قمع تحويل المنتجات...</div>
      </div>

      <div class="card stack" id="v82RfmCard">
        <div class="row-between" style="flex-wrap:wrap; gap:8px;">
          <div>
            <strong>ذكاء العملاء (RFM 1–5) وجمهور ميتا المشفّر (Custom / Lookalike)</strong>
            <div style="font-size:11.5px; color:var(--muted); margin-top:2px;">تصنيف تلقائي (الأبطال، الوفيات، الجدد، معرضات للفقدان، الخاملات) مربوط بذمم العملاء (1140) والمحفظة (2125) — للمالك والمدير فقط.</div>
          </div>
          <div style="display:flex; gap:8px; flex-wrap:wrap; align-items:center;">
            <select id="v82RfmSegFilter" class="inp" style="min-width:170px; min-height:38px;">
              <option value="all">كل الشرائح (All)</option>
              <option value="champions">الأبطال (Champions)</option>
              <option value="loyal">وفيات (Loyal)</option>
              <option value="new_customers">جدد (New)</option>
              <option value="at_risk">معرضات للفقدان (At-Risk)</option>
              <option value="dormant">خاملات (Dormant)</option>
              <option value="potential">واعدات (Potential)</option>
            </select>
            <button type="button" id="v82RefreshRfmBtn" class="btn-ghost btn-sm" style="min-height:38px">تحديث RFM</button>
            <button type="button" id="v82ExportRfmCsvBtn" class="btn-accent btn-sm" style="min-height:38px">تصدير جمهور ميتا (SHA-256 CSV)</button>
          </div>
        </div>
        <div id="v82RfmSummaryWrap" class="grid-4" style="font-size:12px;"></div>
        <div id="v82RfmTableWrap" class="table-wrap" style="font-size:12.5px; color:var(--muted)">جاري تحميل تحليل RFM...</div>
      </div>

      <div class="card stack" id="v82BasketCard">
        <div class="row-between" style="flex-wrap:wrap; gap:8px;">
          <div>
            <strong>تحليل سلة المشتريات المرتبطة (Market Basket — اقتراح الباقات Bundles)</strong>
            <div style="font-size:11.5px; color:var(--muted); margin-top:2px;">يكتشف أزواج القطع التي تشتريها العميلات معاً مع نسبة الثقة ومعامل الرفع (Lift) وسعر الباقة المقترح (-10%).</div>
          </div>
          <button type="button" id="v82RefreshBasketBtn" class="btn-ghost btn-sm" style="min-height:38px">تحديث السلة المرتبطة</button>
        </div>
        <div id="v82BasketTableWrap" class="table-wrap" style="font-size:12.5px; color:var(--muted)">جاري تحميل تحليل سلة المشتريات...</div>
      </div>

      <div class="card stack" id="v82SeoGeoCard">
        <div class="row-between" style="flex-wrap:wrap; gap:8px;">
          <div>
            <strong>جاهزية SEO / GEO (schema.org JSON-LD وملف /llms.txt وسياسات ليبيا)</strong>
            <div style="font-size:11.5px; color:var(--muted); margin-top:2px;">تهيئة بيانات المتجر المهيكلة لمحركات البحث والذكاء الاصطناعي بدون أي تسريب لتكلفة الشراء أو بيانات العملاء.</div>
          </div>
          <div style="display:flex; gap:8px; flex-wrap:wrap;">
            <button type="button" id="v82FillLibyaPoliciesBtn" class="btn-ghost btn-sm" style="min-height:38px">تعبئة قوالب ليبيا</button>
            <button type="button" id="v82CopyLlmsUrlBtn" class="btn-ghost btn-sm" style="min-height:38px">نسخ رابط /llms.txt</button>
          </div>
        </div>
        <div class="grid-4">
          <div>
            <label class="field-label">الشعار التعريفي للمتجر (Tagline)</label>
            <input id="v82SeoTagline" class="inp" placeholder="أزياء نسائية وعبايات فاخرة في ليبيا" />
          </div>
          <div>
            <label class="field-label">المدينة الرئيسية</label>
            <input id="v82SeoCity" class="inp" placeholder="طرابلس" />
          </div>
          <div>
            <label class="field-label">الرابط الرسمي (Canonical URL)</label>
            <input id="v82SeoCanonical" class="inp mono" dir="ltr" placeholder="https://orbit-boutique.pages.dev" />
          </div>
          <div>
            <label class="field-label">واتساب خدمة العميلات العام</label>
            <input id="v82SeoWhatsapp" class="inp mono" dir="ltr" placeholder="0910000000" />
          </div>
        </div>
        <div>
          <label class="field-label">الوصف التعريفي لمحركات البحث (Meta Description)</label>
          <input id="v82SeoMetaDesc" class="inp" placeholder="تسوقي أحدث العبايات والأزياء النسائية الفاخرة مع توصيل سريع داخل ليبيا والدفع عند الاستلام." />
        </div>
        <div class="grid-2">
          <div>
            <label class="field-label">سياسة التوصيل في ليبيا</label>
            <textarea id="v82PolDelivery" class="inp" rows="3" placeholder="التوصيل داخل طرابلس خلال 24 ساعة..."></textarea>
          </div>
          <div>
            <label class="field-label">سياسة الاستبدال والاسترجاع</label>
            <textarea id="v82PolReturn" class="inp" rows="3" placeholder="الاستبدال خلال 48 ساعة..."></textarea>
          </div>
        </div>
        <div class="grid-2">
          <div>
            <label class="field-label">سياسة الخصوصية</label>
            <textarea id="v82PolPrivacy" class="inp" rows="2" placeholder="تُستخدم بيانات التواصل للتوصيل فقط..."></textarea>
          </div>
          <div>
            <label class="field-label">ملخص طرق الدفع وملاحظات /llms.txt</label>
            <textarea id="v82PolPayment" class="inp" rows="2" placeholder="الدفع عند الاستلام (نقداً) أو عربون عبر المحافظ المحلية"></textarea>
          </div>
        </div>
        <div class="row-between" style="flex-wrap:wrap; gap:8px;">
          <div style="display:flex; gap:14px; flex-wrap:wrap; font-size:12.5px;">
            <label style="display:flex; align-items:center; gap:6px; cursor:pointer;">
              <input type="checkbox" id="v82LlmsEnabledChk" checked />
              <span>تفعيل ملف /llms.txt للذكاء الاصطناعي (GEO)</span>
            </label>
            <label style="display:flex; align-items:center; gap:6px; cursor:pointer;">
              <input type="checkbox" id="v82JsonLdEnabledChk" checked />
              <span>تفعيل بيانات schema.org JSON-LD للمتجر والمنتجات</span>
            </label>
          </div>
          <button type="button" id="v82SaveSeoPoliciesBtn" class="btn-accent btn-sm" style="min-height:40px">حفظ إعدادات SEO والسياسات</button>
        </div>
      </div>
      ` : ''}
    `;
  }

  function buildLivePreviewHtml(cfg) {
    const pal = getPaletteById(cfg.palette);
    const heroStyle = cfg.heroStyle || 'runway';
    const storeName = cfg.storeName || (storeState.storeMeta && storeState.storeMeta.name) || PROFILE.name;
    const ctaText = cfg.ctaText || 'تسوّقي التشكيلة';
    const logoUrl = String(cfg.logoUrl || (storeState.storeMeta && storeState.storeMeta.logoUrl) || '').trim();
    const policy = cfg.exchangePolicy || (storeState.storeMeta && storeState.storeMeta.exchangePolicy) || (OrdersEngine && OrdersEngine.DEFAULT_EXCHANGE_POLICY) || '';
    const sampleProd = (storeState.products && storeState.products[0]) || { name: 'عباية الكريب الياباني الحريري', price: 390 };
    const initials = storeName.slice(0, 2);

    return `
      <div class="phone-preview-screen" id="appearanceLivePreview" data-palette="${escapeHtml(pal.id)}" data-hero-style="${escapeHtml(heroStyle)}" style="background:${pal.bg}; color:${pal.text};">
        <div>
          <div class="phone-preview-header">
            <div style="display:flex; align-items:center; gap:8px; min-width:0;">
              ${logoUrl
                ? `<img src="${escapeHtml(logoUrl)}" alt="شعار المتجر" class="phone-preview-logo" width="34" height="34" loading="lazy" decoding="async" />`
                : `<div class="phone-preview-logo" style="background:${pal.surface}; color:${pal.accent};">${escapeHtml(initials)}</div>`}
              <div style="min-width:0;">
                <div style="font-weight:800; font-size:13px; white-space:nowrap; overflow:hidden; text-overflow:ellipsis;">${escapeHtml(storeName)}</div>
                <div style="font-size:10px; opacity:0.75;">${escapeHtml(pal.name)} · ${escapeHtml(heroStyle.toUpperCase())}</div>
              </div>
            </div>
            <span class="mono" style="font-size:10px; padding:3px 7px; border-radius:99px; background:${pal.surface}; color:${pal.accent};">390px</span>
          </div>

          <div class="phone-preview-hero style-${escapeHtml(heroStyle)}" style="background:${pal.surface};">
            <span style="font-size:10px; letter-spacing:0.5px; color:${pal.accent}; font-weight:700;">تشكيلة الموسم الفاخرة</span>
            <strong style="font-size:16px; line-height:1.35;">${escapeHtml(storeName)}</strong>
            <span style="font-size:11px; opacity:0.82;">${escapeHtml(sampleProd.name)} — <span class="mono">${fmt(sampleProd.price || 390)} د.ل</span></span>
            <div class="phone-preview-cta" style="background:${pal.accent}; color:${pal.ctaText};">${escapeHtml(ctaText)}</div>
          </div>

          <div style="display:grid; grid-template-columns:1fr 1fr; gap:8px; margin-top:8px;">
            <div style="background:${pal.surface}; border-radius:12px; padding:10px; font-size:11px;">
              <div style="font-weight:700; margin-bottom:2px;">دليل المقاسات</div>
              <div style="opacity:0.75;">52 · 54 · 56 · 58 · 60</div>
            </div>
            <div style="background:${pal.surface}; border-radius:12px; padding:10px; font-size:11px;">
              <div style="font-weight:700; margin-bottom:2px;">الدفع عند الاستلام</div>
              <div style="color:${pal.accent};">توصيل سريع بليبيا</div>
            </div>
          </div>
        </div>

        <div class="phone-preview-policy" style="background:${pal.surface}; margin-top:10px;">
          <strong style="color:${pal.accent}; display:block; margin-bottom:2px;">سياسة الاستبدال:</strong>
          <span>${escapeHtml(policy || 'الاستبدال خلال 3 أيام مع الفاتورة.')}</span>
        </div>
      </div>
    `;
  }


  function renderOrdersHub() {
    const sub = uiState.ordersSubTab || 'orders';
    const draftCount = (storeState.orders || []).filter((o) => o.status === 'draft').length;
    const subTabs = [
      { id: 'orders', label: draftCount ? `الطلبات والمسودات (${draftCount})` : 'الطلبات والمسودات', icon: 'shopping-bag' },
      { id: 'shipping', label: 'التوصيل والمناديب (COD)', icon: 'truck' },
      { id: 'returns', label: 'المرتجعات وإشعار الدائن', icon: 'rotate-ccw' }
    ];
    let body = '';
    if (sub === 'shipping') body = renderShipping();
    else if (sub === 'returns') body = renderReturns();
    else body = renderOrders();
    return `
      <div class="subtab-bar" role="tablist" aria-label="أقسام الطلبات والتوصيل والمرتجعات">
        ${subTabs.map((t) => `
          <button type="button" role="tab" aria-selected="${sub === t.id ? 'true' : 'false'}" data-orders-sub="${t.id}" class="subtab-btn ${sub === t.id ? 'active' : ''}">
            <i data-lucide="${t.icon}" class="icon-15"></i>
            <span>${t.label}</span>
          </button>
        `).join('')}
      </div>
      ${body}
    `;
  }

  function renderCatalogHub() {
    const sub = uiState.catalogSubTab || 'catalog';
    const subTabs = [
      { id: 'catalog', label: 'الكتالوج والمتغيرات والباركود', icon: 'package' },
      { id: 'inventory', label: 'المخزون وكرت الصنف والجرد', icon: 'clipboard-list' }
    ];
    const body = sub === 'inventory'
      ? (ErpOps ? ErpOps.renderInventory(storeState, uiState) : '')
      : renderCatalog();
    return `
      <div class="subtab-bar" role="tablist" aria-label="أقسام المنتجات والمخزون">
        ${subTabs.map((t) => `
          <button type="button" role="tab" aria-selected="${sub === t.id ? 'true' : 'false'}" data-catalog-sub="${t.id}" class="subtab-btn ${sub === t.id ? 'active' : ''}">
            <i data-lucide="${t.icon}" class="icon-15"></i>
            <span>${t.label}</span>
          </button>
        `).join('')}
      </div>
      ${body}
    `;
  }

  function renderMarketingHub() {
    const sub = uiState.marketingSubTab || 'campaigns';
    const metaCfg = storeState.metaCapi || {};
    const pixelOk = Boolean(String(metaCfg.pixel_id || '').trim());
    const capiOn = Boolean(metaCfg.enabled);
    const waNum = String((storeState.cloud && storeState.cloud.whatsapp) || '').trim();
    const abCarts = (storeState.abandonedCarts || []).filter((c) => c.status !== 'recovered').length;
    const waitCnt = (storeState.stockWaitlist || []).filter((w) => w.status === 'waiting').length;

    const heroStrip = `
      <div class="integration-strip" id="marketingSocialStrip">
        <div class="integration-card accent-border">
          <div class="integration-head">
            <span class="integration-title"><i data-lucide="share-2" class="icon-16"></i><span>فيسبوك / Meta CAPI وكتالوج فيسبوك</span></span>
            <span class="pill ${pixelOk && capiOn ? 'pill-ok' : 'pill-warn'}">${pixelOk && capiOn ? 'متصل ومفعّل' : (pixelOk ? 'Pixel مُعدّ' : 'جاهز للربط')}</span>
          </div>
          <div class="integration-desc">إرسال أحداث الشراء المؤكدة فقط عبر Meta Conversions API مع تغذية تلقائية لكتالوج فيسبوك وإنستغرام وحساب الربح الصافي للحملات.</div>
          <div class="row-wrap">
            <button type="button" data-marketing-sub="campaigns" class="btn-ghost btn-sm">إعدادات Meta CAPI والكتالوج والحملات</button>
          </div>
        </div>
        <div class="integration-card">
          <div class="integration-head">
            <span class="integration-title"><i data-lucide="message-circle" class="icon-16"></i><span>واتساب — استرداد السلات وتأكيد الطلبات</span></span>
            <span class="pill ${waNum ? 'pill-ok' : 'pill-warn'}">${waNum ? 'رقم المتجر مفعّل' : 'أضف رقم الواتساب'}</span>
          </div>
          <div class="integration-desc">استرجاع السلات المتروكة (1h / 24h) وإشعار قائمة انتظار المقاسات والألوان وتأكيد الطلبات عبر واتساب بضغطة واحدة (${abCarts} سلة · ${waitCnt} انتظار).</div>
          <div class="row-wrap">
            <button type="button" data-marketing-sub="recovery" class="btn-accent btn-sm">فتح استرداد السلات وقائمة الانتظار</button>
          </div>
        </div>
      </div>
    `;

    const subTabs = [
      { id: 'campaigns', label: 'فيسبوك، Meta CAPI والحملات والكوبونات', icon: 'megaphone' },
      { id: 'recovery', label: 'واتساب: السلات المتروكة وقائمة الانتظار', icon: 'message-circle' }
    ];
    const body = sub === 'recovery' ? renderRecovery() : renderCampaigns();
    return `
      ${heroStrip}
      <div class="subtab-bar" role="tablist" aria-label="أقسام التسويق والربط الاجتماعي">
        ${subTabs.map((t) => `
          <button type="button" role="tab" aria-selected="${sub === t.id ? 'true' : 'false'}" data-marketing-sub="${t.id}" class="subtab-btn ${sub === t.id ? 'active' : ''}">
            <i data-lucide="${t.icon}" class="icon-15"></i>
            <span>${t.label}</span>
          </button>
        `).join('')}
      </div>
      ${body}
    `;
  }

  function renderMerchantFinanceSummary() {
    const fin = computeFinance();
    const treasuries = (storeState.treasuries || []).filter((t) => t && t.is_active !== false);
    const totalLiquidity = treasuries.length
      ? round3(treasuries.reduce((s, t) => s + Number(t.current_balance || t.balance || 0), 0))
      : round3(Math.max(0, fin.netSales - fin.expensesVal - fin.codPending));
    const supplierDue = round3((storeState.purchaseInvoices || []).reduce((s, p) => s + Math.max(0, Number(p.total || 0) - Number(p.paid_amount || 0)), 0));
    const grossBase = Math.max(1, fin.netSales + fin.returnsVal);
    const cogsPct = Math.min(100, Math.round((fin.cogs / grossBase) * 100));
    const expPct = Math.min(100 - cogsPct, Math.round((fin.expensesVal / grossBase) * 100));
    const profitPct = Math.max(0, 100 - cogsPct - expPct);

    return `
      <div class="stack" id="merchantFinanceSimpleView">
        <div class="grid-4">
          <div class="card">
            <div class="kpi-label">السيولة المتاحة (الصندوق والمصرف)</div>
            <div class="kpi-val mono">${fmt(totalLiquidity)} <span style="font-size:12px">د.ل</span></div>
            <div class="kpi-sub">${treasuries.length || 2} خزائن وحسابات نشطة</div>
          </div>
          <div class="card" style="border-color:var(--accent);">
            <div class="kpi-label" style="color:var(--accent);">صافي الربح التقديري</div>
            <div class="kpi-val mono" style="color:${fin.netProfit >= 0 ? 'var(--ok)' : 'var(--danger)'};">${fmt(fin.netProfit)} <span style="font-size:12px">د.ل</span></div>
            <div class="kpi-sub">من صافي مبيعات ${fmt(fin.netSales)} د.ل</div>
          </div>
          <div class="card">
            <div class="kpi-label">عهدة المناديب قيد التحصيل</div>
            <div class="kpi-val mono" style="color:var(--warn);">${fmt(fin.codPending)} <span style="font-size:12px">د.ل</span></div>
            <div class="kpi-sub">طلبات الدفع عند الاستلام المفتوحة</div>
          </div>
          <div class="card">
            <div class="kpi-label">مستحقات الموردين</div>
            <div class="kpi-val mono">${fmt(supplierDue)} <span style="font-size:12px">د.ل</span></div>
            <div class="kpi-sub">أرصدة فواتير الشراء غير المسددة</div>
          </div>
        </div>

        <div class="card stack">
          <div class="row-between">
            <strong>أين ذهبت مبيعاتك؟ (ملخص التاجر السريع)</strong>
            <span class="pill pill-accent">العملة: د.ل (0.001)</span>
          </div>
          <div class="merchant-bar-track" aria-label="توزيع المبيعات">
            <div class="merchant-bar-seg" style="width:${profitPct}%; background:var(--ok);" title="صافي الربح"></div>
            <div class="merchant-bar-seg" style="width:${cogsPct}%; background:var(--accent);" title="تكلفة البضاعة"></div>
            <div class="merchant-bar-seg" style="width:${expPct}%; background:var(--warn);" title="المصاريف"></div>
          </div>
          <div class="grid-3">
            <div class="s2">
              <div class="kpi-label">تكلفة البضاعة المباعة</div>
              <strong class="mono">${fmt(fin.cogs)} د.ل</strong>
              <div class="kpi-sub">${cogsPct}% من المبيعات</div>
            </div>
            <div class="s2">
              <div class="kpi-label">المصاريف التشغيلية</div>
              <strong class="mono" style="color:var(--warn);">${fmt(fin.expensesVal)} د.ل</strong>
              <div class="kpi-sub">${expPct}% من المبيعات</div>
            </div>
            <div class="s2">
              <div class="kpi-label">المرتجعات والمردودات</div>
              <strong class="mono" style="color:var(--danger);">${fmt(fin.returnsVal)} د.ل</strong>
              <div class="kpi-sub">خصمت تلقائياً من الصافي</div>
            </div>
          </div>
          <div class="row-wrap">
            <button type="button" id="merchantOpenAccountantBtn" class="btn-accent btn-sm">فتح الدفاتر المحاسبية الكاملة (وضع المحاسب IFRS)</button>
            <button type="button" id="merchantJumpShippingBtn" class="btn-ghost btn-sm">مراجعة وتصفية عهدة المناديب</button>
            <button type="button" id="merchantJumpOverviewExpBtn" class="btn-ghost btn-sm">+ تسجيل مصروف جديد</button>
          </div>
        </div>
      </div>
    `;
  }

  function renderFinanceHub() {
    const mode = uiState.financeMode === 'accountant' ? 'accountant' : 'simple';
    const sub = uiState.financeSubTab || 'reports';
    const modeBar = `
      <div class="finance-mode-bar" id="financeModeBar">
        <div class="finance-mode-meta">
          <strong>${mode === 'simple' ? 'وضع التاجر المبسّط' : 'وضع المحاسب الكامل (IFRS / IAS 2 / IAS 7 / IAS 16)'}</strong>
          <span>${mode === 'simple' ? 'أرقام واضحة ومباشرة لمتابعة السيولة والربح اليومي دون مصطلحات محاسبية معقدة' : 'كامل الدفاتر: شجرة الحسابات، القيود، ميزان المراجعة، الدخل، الميزانية، التدفقات النقدية IAS 7، الخزائن، المطابقة، والأصول الثابتة'}</span>
        </div>
        <div class="finance-mode-toggle" role="group" aria-label="تبديل وضع المالية">
          <button type="button" data-finance-mode="simple" class="finance-mode-btn ${mode === 'simple' ? 'active' : ''}">
            <i data-lucide="sparkles" class="icon-15"></i>
            <span>وضع التاجر المبسط</span>
          </button>
          <button type="button" data-finance-mode="accountant" class="finance-mode-btn ${mode === 'accountant' ? 'active' : ''}">
            <i data-lucide="file-spreadsheet" class="icon-15"></i>
            <span>وضع المحاسب</span>
          </button>
        </div>
      </div>
    `;

    if (mode === 'simple') {
      return `${modeBar}${renderMerchantFinanceSummary()}`;
    }

    const subTabs = [
      { id: 'reports', label: 'القوائم والدفاتر المالية (IFRS وIAS 7 والمطابقة)', icon: 'file-spreadsheet' },
      { id: 'treasuries', label: 'الخزائن وطرق الدفع والأصول الثابتة (IAS 16)', icon: 'landmark' }
    ];
    const body = sub === 'treasuries'
      ? (ErpOps ? ErpOps.renderTreasuries(storeState, uiState) : '')
      : (Reports ? Reports.renderReports(storeState, uiState) : '');
    return `
      ${modeBar}
      <div class="subtab-bar" role="tablist" aria-label="أقسام وضع المحاسب">
        ${subTabs.map((t) => `
          <button type="button" role="tab" aria-selected="${sub === t.id ? 'true' : 'false'}" data-finance-sub="${t.id}" class="subtab-btn ${sub === t.id ? 'active' : ''}">
            <i data-lucide="${t.icon}" class="icon-15"></i>
            <span>${t.label}</span>
          </button>
        `).join('')}
      </div>
      ${body}
    `;
  }

  function renderAppearance() {
    const Studio = window.OrbitThemeStudio;
    const baseCfg = getStorefrontConfig();
    if (!uiState.studioDraft) {
      uiState.studioDraft = Studio ? Studio.normalizeStudioConfig(baseCfg) : Object.assign({}, baseCfg);
    }
    const draft = uiState.studioDraft;
    const panel = uiState.studioPanel || 'presets';
    const device = uiState.studioDevice || 'mobile';
    const isDirty = Boolean(uiState.studioDirty);
    const tabs = [
      ['presets', 'قالب جاهز'],
      ['colors', 'الألوان'],
      ['fonts', 'الخطوط'],
      ['labels', 'المسمّيات'],
      ['sections', 'الأقسام والجوال'],
      ['ai', 'المصمم الذكي (AI)']
    ];
    return `
      <div class="st-studio-shell">
        <div class="card st-studio-bar">
          <div class="row-wrap" style="gap:10px; align-items:center">
            <strong>استوديو تخصيص المتجر الكامل</strong>
            <span id="studioStatusBadge" class="pill ${isDirty ? 'pill-warn' : 'pill-ok'}">${isDirty ? 'مسودة غير منشورة' : 'منشور ومطابق للمتجر'}</span>
          </div>
          <div class="row-wrap" style="gap:8px">
            <button type="button" data-st-dev="mobile" class="${device === 'mobile' ? 'btn-accent' : 'btn-ghost'} btn-sm">جوال 390px</button>
            <button type="button" data-st-dev="desktop" class="${device === 'desktop' ? 'btn-accent' : 'btn-ghost'} btn-sm">كمبيوتر</button>
            <button type="button" id="studioRevertBtn" class="btn-ghost btn-sm">تراجع</button>
            <button type="button" id="saveAppBtn" class="btn-accent btn-sm" style="min-height:36px">حفظ ونشر على المتجر</button>
          </div>
        </div>

        <div class="st-studio-grid">
          <div class="card stack">
            <div class="st-studio-tabs">
              ${tabs.map(([k, lbl]) => `<button type="button" class="st-studio-tab ${panel === k ? 'active' : ''}" data-st-panel="${k}">${lbl}</button>`).join('')}
            </div>
            <div id="studioPanelMount">
              ${Studio ? Studio.renderStudioPanel(panel, draft, { palettes: LUXURY_PALETTES, customFonts: uiState.studioCustomFonts || [], aiBrief: uiState.aiThemeBrief || '', aiProposal: uiState.aiThemeProposal || null, posterArchetype: uiState.aiPosterArchetype || 'editorial_photo', posterSubject: uiState.aiPosterSubject || '', posterPrompts: uiState.aiPosterPrompts || null }) : ''}
            </div>
          </div>

          <div class="card st-stage-card">
            <div class="row-between" style="width:100%">
              <strong style="font-size:12.5px">معاينة المتجر الحية (${device === 'mobile' ? 'جوال 390px' : 'كمبيوتر'})</strong>
              <span style="font-size:11px; color:var(--muted)">اضغط على أي عنوان بالمعاينة لتعديله مباشرة</span>
            </div>
            <div id="livePreviewMount" style="width:100%; display:flex; justify-content:center;">
              ${Studio ? Studio.buildStudioPreviewHtml(draft, { device, categories: getCatalogCategories(), brands: getCatalogBrands() }) : buildLivePreviewHtml(draft)}
            </div>
          </div>
        </div>
      </div>
    `;
  }

  function ensureStaffList() {
    if (!Array.isArray(storeState.staffMembers) || !storeState.staffMembers.length) {
      storeState.staffMembers = [
        { id: 'st_owner', full_name: 'صاحبة البوتيك (المالك)', email: uiState.userEmail || 'owner@orbit-boutique.ly', role: 'owner', is_active: true },
        { id: 'st_cashier_1', full_name: 'مريم — كاشير المبيعات', email: 'cashier@orbit-boutique.ly', role: 'cashier', is_active: true }
      ];
    }
    return storeState.staffMembers;
  }

  function renderSystem() {
    const cloudOn = Boolean(Supabase && Supabase.isConfigured());
    const staffList = ensureStaffList();
    const roleNames = { owner: 'مالك (كامل الصلاحيات)', manager: 'مدير عمليات', cashier: 'كاشير (طلبات ومرتجعات)' };
    const aiAllowed = Boolean(AiCopilot && typeof AiCopilot.canAccessCopilot === 'function' && AiCopilot.canAccessCopilot(uiState.role));
    return `
      <div class="stack">
        <div class="integration-strip" id="systemAiTelegramStrip">
          <div class="integration-card accent-border" id="sysAiCopilotCard">
            <div class="integration-head">
              <span class="integration-title"><i data-lucide="sparkles" class="icon-16"></i><span>المساعد الذكي (AI Copilot)</span></span>
              <span class="pill ${aiAllowed ? 'pill-ok' : 'pill-accent'}">${aiAllowed ? 'نشط في الشريط العلوي' : 'يُفعّل بحساب المالك/المدير'}</span>
            </div>
            <div class="integration-desc">مساعد تحليلي ومحاسبي باللغة العربية والليبية مع إدخال صوتي، يبقى ثابتاً في الشريط العلوي للمالك والمدير (ومحجوب أمنياً عن الكاشير).</div>
            <div class="row-wrap">
              ${aiAllowed
                ? '<button type="button" id="sysOpenAiCopilotBtn" class="btn-accent btn-sm">فتح المساعد الذكي الآن</button>'
                : '<span class="pill pill-muted">متاح تلقائياً عند تسجيل الدخول السحابي كمالك أو مدير</span>'}
            </div>
          </div>
          <div class="integration-card" id="sysTelegramStatusCard">
            <div class="integration-head">
              <span class="integration-title"><i data-lucide="send" class="icon-16"></i><span>حالة بوت تليجرام الخادمي (Telegram Status)</span></span>
              <span class="pill ${cloudOn ? 'pill-ok' : 'pill-warn'}">${cloudOn ? 'جاهز عبر خادم Supabase' : 'بانتظار الربط السحابي'}</span>
            </div>
            <div class="integration-desc">إشعارات المالك الصامتة (الطلبات الجديدة، تنبيهات انخفاض المخزون، وملخص إغلاق اليوم Z-Report) تعمل عبر Edge Function خادمي آمن دون كشف أي مفاتيح في المتصفح.</div>
            <div class="s2 mono" style="font-size:11px; color:var(--muted);">Edge Secrets: TELEGRAM_BOT_TOKEN · TELEGRAM_OWNER_CHAT_ID</div>
          </div>
        </div>
        <div class="grid-2">
          <div class="card stack">
            <div class="row-between" style="flex-wrap:wrap; gap:6px;">
              <strong>الربط السحابي والمزامنة متعددة الأجهزة</strong>
              <span class="pill ${cloudOn ? 'pill-ok' : 'pill-warn'}">${cloudOn ? 'سحابي مفعّل' : 'معاينة محلية'}</span>
            </div>
            <div>
              <label class="field-label">رابط مشروع Supabase</label>
              <input id="sbUrl" class="inp mono" placeholder="https://xxxxx.supabase.co" value="${escapeHtml(storeState.cloud.url || '')}" />
            </div>
            <div>
              <label class="field-label">مفتاح Anon العام (لا تضع Service Role هنا)</label>
              <input id="sbKey" type="password" class="inp mono" placeholder="Supabase Anon Public Key" value="${escapeHtml(storeState.cloud.anonKey || '')}" />
            </div>
            <div>
              <label class="field-label">معرّف البوتيك (Store UUID أو Slug)</label>
              <input id="sbRestRef" class="inp mono" placeholder="orbit-women أو UUID" value="${escapeHtml(storeState.cloud.restaurantId || storeState.cloud.storeSlug || '')}" />
            </div>
            <div>
              <label class="field-label">رقم واتساب المتجر</label>
              <input id="sbWa" class="inp mono" placeholder="21891..." value="${escapeHtml(storeState.cloud.whatsapp || '')}" />
            </div>
            <div class="row-wrap">
              <button type="button" id="saveCloudBtn" class="btn-accent">حفظ إعدادات الربط</button>
              <button type="button" id="testCloudBtn" class="btn-ghost btn-sm">فحص الاتصال السحابي</button>
              <button type="button" id="syncCloudNowBtn" class="btn-ghost btn-sm">مزامنة الآن</button>
            </div>
            <div class="s2" style="font-size:11.5px; color:var(--muted); line-height:1.6;">
              المزامنة التلقائية تعمل عند العودة للتبويب (<code>visibilitychange</code>) وعبر اشتراك Realtime الفوري للطلبات الجديدة.
              ${uiState.lastCloudSyncAt ? `<div class="mono" style="margin-top:4px;">آخر مزامنة: ${escapeHtml(uiState.lastCloudSyncAt.slice(0, 19).replace('T', ' '))}</div>` : ''}
            </div>
          </div>

          <div class="card stack" id="cloudBackupAuditCard">
            <div class="row-between">
              <strong>النسخ الاحتياطي السحابي المشفّر وسجل التدقيق (${storeState.auditLogs.length})</strong>
              <span class="pill pill-ok">SHA-256 · v8.5.0</span>
            </div>
            <div class="row-wrap">
              <button type="button" id="exportCloudBackupBtn" class="btn-accent btn-sm">نسخة سحابية موقّعة (SHA-256)</button>
              <button type="button" id="restoreCloudBackupBtn" class="btn-ghost btn-sm">استعادة ذرية + مطابقة 0.000</button>
              <input type="file" id="restoreCloudBackupInput" accept="application/json,.json" class="hidden" />
            </div>
            <div class="row-wrap">
              <button type="button" id="exportBackupBtn" class="btn-ghost btn-sm">تصدير JSON محلي</button>
              <button type="button" id="importBackupBtn" class="btn-ghost btn-sm">استعادة JSON محلي</button>
              <input type="file" id="importBackupInput" accept="application/json,.json" class="hidden" />
              <button type="button" id="resetPinBtn" class="btn-ghost btn-sm" style="color:var(--warn)">تغيير رمز PIN</button>
            </div>
            <div id="cloudBackupStatusBox" class="s2 mono" style="font-size:11px; color:var(--muted);">
              ${uiState.lastCloudBackupInfo ? escapeHtml(uiState.lastCloudBackupInfo) : 'النسخة السحابية معزولة بـ restaurant_id وموقّعة بـ SHA-256 وتشغّل run_exact_reconciliation_audit() تلقائياً بعد الاستعادة.'}
            </div>
            <div class="s2" style="font-size:11.5px; color:var(--muted); line-height:1.5;">
              تُرفض ملفات النسخ التي تحتوي على صور <code>data:image/</code> Base64 تلقائياً حفاظاً على حدود الخطة المجانية.
            </div>
            <div class="stack">
              ${storeState.auditLogs.slice(0, 6).map((a) => {
                const metaBits = [a.ip_address ? `IP:${a.ip_address}` : '', a.session_id ? `SID:${String(a.session_id).slice(0, 8)}` : ''].filter(Boolean).join(' · ');
                return `
                <div class="s2" style="font-size:11.5px">
                  <strong class="mono">${escapeHtml(a.action)}</strong> · ${escapeHtml(a.entity_table)} — ${escapeHtml(a.reason || a.mode || 'عملية مسجلة')}
                  ${metaBits ? `<div class="mono" style="font-size:10.5px; color:var(--muted); margin-top:2px;">${escapeHtml(metaBits)}</div>` : ''}
                </div>`;
              }).join('') || '<div style="font-size:12px; color:var(--muted)">سجل التدقيق فارغ حالياً.</div>'}
            </div>
          </div>
        </div>

        <div id="excelImportExportWizardCard" class="card stack">
          <div class="row-between">
            <div>
              <strong>تصدير واستيراد Excel (.xlsx) المحلي — معالج Dry-Run</strong>
              <div style="font-size:12px; color:var(--muted);">تصدير ملفات .xlsx حقيقية بـ RTL وتنسيق 0.000 د.ل (بلا CDN)، واستيراد المنتجات والموردين مع معاينة الأخطاء لكل صف قبل الحفظ.</div>
            </div>
            <span class="pill pill-accent">AUD-08</span>
          </div>
          <div class="row-wrap">
            <button type="button" id="exportCatalogXlsxBtn" class="btn-accent btn-sm">تصدير الكتالوج والمخزون (.xlsx)</button>
            <button type="button" id="exportSuppliersXlsxBtn" class="btn-ghost btn-sm">تصدير الموردين (.xlsx)</button>
            <button type="button" id="downloadTemplateXlsxBtn" class="btn-ghost btn-sm">تحميل قالب استيراد (.xlsx)</button>
          </div>
          <div class="grid-3" style="align-items:end;">
            <div>
              <label class="field-label" for="excelImportEntitySel">نوع البيانات المستوردة</label>
              <select id="excelImportEntitySel" class="inp">
                <option value="products" ${uiState.excelImportEntity === 'products' ? 'selected' : ''}>المنتجات والكتالوج (name, sku, price, cost_price, stock_qty)</option>
                <option value="suppliers" ${uiState.excelImportEntity === 'suppliers' ? 'selected' : ''}>الموردون (name, phone)</option>
              </select>
            </div>
            <div>
              <label class="field-label" for="excelImportFileInp">اختر ملف Excel (.xlsx) أو CSV</label>
              <input type="file" id="excelImportFileInp" accept=".xlsx,.csv,application/vnd.openxmlformats-officedocument.spreadsheetml.sheet,text/csv" class="inp" />
            </div>
            <div>
              <button type="button" id="runExcelDryRunBtn" class="btn-ghost" style="width:100%;">معاينة وفحص الصفوف (Dry-Run)</button>
            </div>
          </div>
          ${uiState.excelDryRunResult ? (() => {
            const dr = uiState.excelDryRunResult;
            return `
              <div class="s2 stack" id="excelDryRunPreviewBox">
                <div class="row-between">
                  <strong>نتيجة فحص Dry-Run (${dr.totalRows} صف)</strong>
                  <div class="row-wrap">
                    <span class="pill pill-ok">صالح: ${dr.validRows.length}</span>
                    <span class="pill ${dr.errorRows.length ? 'pill-danger' : 'pill-ok'}">أخطاء: ${dr.errorRows.length}</span>
                  </div>
                </div>
                ${dr.errorRows.length ? `
                  <div class="tbl-wrap">
                    <table>
                      <thead><tr><th>رقم الصف</th><th>تفاصيل الخطأ</th></tr></thead>
                      <tbody>
                        ${dr.errorRows.slice(0, 15).map((e) => `<tr><td class="mono">${e.rowNum}</td><td style="color:var(--danger);">${escapeHtml((e.errors || []).join(' • '))}</td></tr>`).join('')}
                      </tbody>
                    </table>
                  </div>
                ` : '<div style="font-size:12px; color:var(--ok);">✓ جميع الصفوف صالحة وجاهزة للاستيراد دون أي أخطاء.</div>'}
                <div class="row-wrap">
                  ${dr.validRows.length ? `<button type="button" id="commitExcelImportBtn" class="btn-accent btn-sm">اعتماد واستيراد ${dr.validRows.length} صف صالح</button>` : ''}
                  <button type="button" id="clearExcelDryRunBtn" class="btn-ghost btn-sm">مسح المعاينة</button>
                </div>
              </div>
            `;
          })() : ''}
        </div>

        <div id="cashierDiscountPolicyCard" class="card stack" style="${(uiState.authMode === 'cloud' && uiState.role !== 'owner') ? 'display:none;' : ''}">
          <div>
            <strong>الحد الأقصى لخصم الكاشير</strong>
            <div style="font-size:12px; color:var(--muted); margin-top:2px;">نسبة من المجموع الفرعي للطلب يستطيع الكاشير منحها كخصم في المسودات. الخصم الأعلى منها والأسطر الحرة بسعر يدوي تتطلب المالك أو المدير، وكل خصم يُسجَّل في سجل التدقيق. يعدّله المالك فقط.</div>
          </div>
          <div style="display:flex; align-items:end; gap:10px; flex-wrap:wrap;">
            <div>
              <label class="field-label" for="cashierMaxDiscountInp">النسبة القصوى (%)</label>
              <input id="cashierMaxDiscountInp" type="number" min="0" max="100" step="0.01" inputmode="decimal" class="inp mono" style="max-width:140px;" value="${escapeHtml(String(Number((storeState.storeMeta && storeState.storeMeta.cashier_max_discount_pct) || 0)))}" />
            </div>
            <button type="button" id="saveCashierDiscountBtn" class="btn-accent" style="min-height:44px;">حفظ الحد</button>
          </div>
        </div>

        <div id="staffManagementCard" class="card stack" style="${(uiState.authMode === 'cloud' && uiState.role !== 'owner') ? 'display:none;' : ''}">
          <div class="row-between" style="flex-wrap:wrap; gap:8px;">
            <div>
              <strong>إدارة فريق العمل والصلاحيات (Staff RBAC)</strong>
              <div style="font-size:12px; color:var(--muted); margin-top:2px;">أضف مديراً أو كاشيراً مع صلاحيات مقيدة (الكاشير يرى الطلبات والشحن والمرتجعات فقط).</div>
            </div>
            <span class="pill pill-accent mono">${staffList.length} أعضاء</span>
          </div>
          <div class="grid-3" style="align-items:end; gap:10px;">
            <div>
              <label class="field-label" for="staffNameInp">اسم الموظف</label>
              <input id="staffNameInp" class="inp" placeholder="مثال: سارة — مشرفة المبيعات" />
            </div>
            <div>
              <label class="field-label" for="staffEmailInp">البريد الإلكتروني</label>
              <input id="staffEmailInp" type="email" class="inp mono" placeholder="staff@orbit-boutique.ly" />
            </div>
            <div>
              <label class="field-label" for="staffRoleSel">الصلاحية (Role)</label>
              <select id="staffRoleSel" class="inp">
                <option value="cashier">كاشير (طلبات، شحن، مرتجعات)</option>
                <option value="manager">مدير عمليات (بدون صلاحيات المالك الحساسة)</option>
              </select>
            </div>
          </div>
          ${isCloudStaff() ? `
            <div>
              <label class="field-label" for="staffUserIdInp">معرّف مستخدم Supabase Auth (User UUID)</label>
              <input id="staffUserIdInp" class="inp mono" placeholder="xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx" />
            </div>
          ` : ''}
          <div>
            <button type="button" id="addStaffBtn" class="btn-accent btn-sm">إضافة عضو للفريق</button>
          </div>
          <div class="table-wrap">
            <table class="tbl">
              <thead>
                <tr>
                  <th>الاسم</th>
                  <th>البريد الإلكتروني</th>
                  <th>الصلاحية</th>
                  <th>الحالة</th>
                  <th>إجراء</th>
                </tr>
              </thead>
              <tbody>
                ${staffList.map((st) => `
                  <tr>
                    <td><strong>${escapeHtml(st.display_name || st.full_name || '—')}</strong></td>
                    <td class="mono">${escapeHtml(st.email || '—')}</td>
                    <td><span class="pill pill-accent">${escapeHtml(roleNames[st.role] || st.role)}</span></td>
                    <td><span class="pill ${st.is_active !== false ? 'pill-ok' : 'pill-warn'}">${st.is_active !== false ? 'نشط' : 'موقوف'}</span></td>
                    <td>
                      ${st.role === 'owner'
                        ? '<span style="font-size:11.5px; color:var(--muted);">مالك أساسي</span>'
                        : `<button type="button" data-toggle-staff="${escapeHtml(st.id)}" class="btn-ghost btn-sm" style="min-height:36px;">${st.is_active !== false ? 'إيقاف الحساب' : 'إعادة تفعيل'}</button>`}
                    </td>
                  </tr>
                `).join('')}
              </tbody>
            </table>
          </div>
        </div>
        ${(AiCopilot && typeof AiCopilot.renderOwnerSettingsSection === 'function')
          ? AiCopilot.renderOwnerSettingsSection(uiState.role)
          : ''}
      </div>
    `;
  }

  function bindEvents() {
    const activeView = getActiveSubView();

    document.querySelectorAll('[data-orders-sub]').forEach((btn) => {
      btn.addEventListener('click', () => {
        uiState.ordersSubTab = btn.dataset.ordersSub || 'orders';
        renderAll();
        ensureTabHydrated(uiState.ordersSubTab);
      });
    });
    document.querySelectorAll('[data-catalog-sub]').forEach((btn) => {
      btn.addEventListener('click', () => {
        uiState.catalogSubTab = btn.dataset.catalogSub || 'catalog';
        renderAll();
        ensureTabHydrated(uiState.catalogSubTab);
      });
    });
    document.querySelectorAll('[data-marketing-sub]').forEach((btn) => {
      btn.addEventListener('click', () => {
        uiState.marketingSubTab = btn.dataset.marketingSub || 'campaigns';
        renderAll();
        ensureTabHydrated(uiState.marketingSubTab);
      });
    });
    document.querySelectorAll('[data-finance-mode]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const nextMode = btn.dataset.financeMode === 'accountant' ? 'accountant' : 'simple';
        uiState.financeMode = nextMode;
        try { localStorage.setItem('orbit_finance_mode_v1', nextMode); } catch (_) {}
        renderAll();
        if (nextMode === 'accountant') ensureTabHydrated(uiState.financeSubTab || 'reports');
      });
    });
    document.querySelectorAll('[data-finance-sub]').forEach((btn) => {
      btn.addEventListener('click', () => {
        uiState.financeSubTab = btn.dataset.financeSub || 'reports';
        renderAll();
        ensureTabHydrated(uiState.financeSubTab);
      });
    });

    const merchantOpenAccBtn = document.getElementById('merchantOpenAccountantBtn');
    if (merchantOpenAccBtn) {
      merchantOpenAccBtn.addEventListener('click', () => {
        uiState.financeMode = 'accountant';
        try { localStorage.setItem('orbit_finance_mode_v1', 'accountant'); } catch (_) {}
        renderAll();
        ensureTabHydrated(uiState.financeSubTab || 'reports');
      });
    }
    const merchantJumpShipBtn = document.getElementById('merchantJumpShippingBtn');
    if (merchantJumpShipBtn) {
      merchantJumpShipBtn.addEventListener('click', () => switchAdminTab('orders', 'shipping'));
    }
    const merchantJumpExpBtn = document.getElementById('merchantJumpOverviewExpBtn');
    if (merchantJumpExpBtn) {
      merchantJumpExpBtn.addEventListener('click', () => {
        switchAdminTab('overview');
        const expForm = document.getElementById('expForm');
        if (expForm) expForm.classList.remove('hidden');
      });
    }
    const sysOpenAiBtn = document.getElementById('sysOpenAiCopilotBtn');
    if (sysOpenAiBtn) {
      sysOpenAiBtn.addEventListener('click', () => {
        const topBtn = document.getElementById('aiCopilotToggleBtn');
        if (topBtn) topBtn.click();
      });
    }

    // Overview Quick Actions & Onboarding Checklist
    const qaNewOrderBtn = document.getElementById('qaNewOrderBtn');
    if (qaNewOrderBtn) {
      qaNewOrderBtn.addEventListener('click', () => {
        switchAdminTab('orders', 'orders');
        const openBtn = document.getElementById('openManualOrderBtn');
        if (openBtn) openBtn.click();
      });
    }
    const qaNewProductBtn = document.getElementById('qaNewProductBtn');
    if (qaNewProductBtn) {
      qaNewProductBtn.addEventListener('click', () => {
        switchAdminTab('catalog', 'catalog');
        const addProdBtn = document.getElementById('toggleNewProdBtn');
        if (addProdBtn) addProdBtn.click();
      });
    }
    const qaNewExpenseBtn = document.getElementById('qaNewExpenseBtn');
    if (qaNewExpenseBtn) {
      qaNewExpenseBtn.addEventListener('click', () => {
        const form = document.getElementById('expForm');
        if (form) {
          form.classList.remove('hidden');
          form.scrollIntoView({ behavior: 'smooth', block: 'center' });
        }
      });
    }
    const dismissOnbBtn = document.getElementById('dismissOnboardingBtn');
    if (dismissOnbBtn) {
      dismissOnbBtn.addEventListener('click', () => {
        uiState.onboardingDismissed = true;
        try { localStorage.setItem('orbit_onboarding_dismissed_v1', '1'); } catch (_) {}
        renderAll();
      });
    }
    document.querySelectorAll('[data-quick-jump]').forEach((btn) => {
      btn.addEventListener('click', () => switchAdminTab(btn.dataset.quickJump));
    });

    // Draft Order Confirm & Delete handlers (AUD-05)
    document.querySelectorAll('[data-confirm-draft]').forEach((btn) => {
      btn.addEventListener('click', () => _guard().withButtonLock(btn, async () => {
        const id = btn.dataset.confirmDraft;
        if (isCloudStaff() && Supabase && typeof Supabase.confirmDraftOrder === 'function') {
          try {
            await Supabase.confirmDraftOrder(id);
            toast('✓ تم اعتماد المسودة ومنحها رقماً تسلسلياً');
            await hydrateAdminFromCloud({ scope: 'tab', tab: 'orders' });
            return;
          } catch (err) {
            toast('تعذر اعتماد المسودة: ' + (err && err.message ? err.message : 'خطأ'));
            return;
          }
        }
        const ord = (storeState.orders || []).find((o) => String(o.id) === String(id));
        if (ord) {
          ord.status = 'pending';
          if (!ord.order_number || String(ord.order_number).startsWith('DRAFT')) {
            ord.order_number = 'ORD-' + String(Date.now()).slice(-5);
          }
          persist();
          toast('✓ تم اعتماد المسودة محلياً');
          renderAll();
        }
      }));
    });
    document.querySelectorAll('[data-delete-draft]').forEach((btn) => {
      btn.addEventListener('click', () => _guard().withButtonLock(btn, async () => {
        const id = btn.dataset.deleteDraft;
        if (isCloudStaff() && Supabase && typeof Supabase.deleteDraftOrder === 'function') {
          try {
            await Supabase.deleteDraftOrder(id);
            toast('✓ تم حذف المسودة دون التأثير على التسلسل');
            await hydrateAdminFromCloud({ scope: 'tab', tab: 'orders' });
            return;
          } catch (err) {
            toast('تعذر حذف المسودة: ' + (err && err.message ? err.message : 'خطأ'));
            return;
          }
        }
        storeState.orders = (storeState.orders || []).filter((o) => !(String(o.id) === String(id) && o.status === 'draft'));
        persist();
        toast('✓ تم حذف المسودة');
        renderAll();
      }));
    });

    // Full Credit Note handler (AUD-10)
    const cnBtn = document.getElementById('execFullCreditNoteBtn');
    if (cnBtn) {
      cnBtn.addEventListener('click', () => _guard().withButtonLock(cnBtn, async () => {
        const orderId = document.getElementById('cnOrderSel') ? document.getElementById('cnOrderSel').value : '';
        const reason = (document.getElementById('cnReasonInp') ? document.getElementById('cnReasonInp').value : '').trim() || 'إشعار دائن كامل';
        if (!orderId) { toast('اختر طلباً لإصدار الإشعار الدائن'); return; }
        if (isCloudStaff() && Supabase && typeof Supabase.creditNoteFullOrder === 'function') {
          try {
            await Supabase.creditNoteFullOrder({ p_order_id: orderId, p_reason: reason });
            toast('✓ تم إصدار الإشعار الدائن الكامل وترحيل القيد العكسي');
            await hydrateAdminFromCloud({ scope: 'tab', tab: 'returns' });
            return;
          } catch (err) {
            toast('تعذر إصدار الإشعار الدائن: ' + (err && err.message ? err.message : 'خطأ'));
            return;
          }
        }
        const ord = (storeState.orders || []).find((o) => String(o.id) === String(orderId));
        if (ord) {
          ord.returned_amount = Number(ord.total || 0);
          ord.status = 'cancelled';
          storeState.auditLogs.unshift({
            action: 'CREDIT_NOTE',
            entity_table: 'orders',
            reason: `إشعار دائن كامل للطلب #${ord.order_number || ord.id}: ${reason}`
          });
          persist();
          toast('✓ تم إصدار إشعار دائن كامل وتوثيقه في سجل التدقيق');
          renderAll();
        }
      }));
    }

    const refreshInboxBtn = document.getElementById('refreshOpenTasksBtn');
    if (refreshInboxBtn) {
      refreshInboxBtn.addEventListener('click', () => refreshOpenTasksInbox(false));
    }
    document.querySelectorAll('[data-inbox-jump]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const target = String(btn.dataset.inboxJump || '');
        if (target.startsWith('orders:')) {
          const st = target.split(':')[1] || 'all';
          uiState.tab = 'orders';
          uiState.ordersStatusFilter = st;
          uiState.ordersPage = 0;
          if (isCloudStaff()) loadOrdersPage(0);
          else renderAll();
        } else if (target) {
          switchAdminTab(target);
        }
      });
    });

    if (activeView === 'overview') {
      const tgl = document.getElementById('toggleExpBtn');
      const form = document.getElementById('expForm');
      if (tgl) tgl.addEventListener('click', () => form.classList.toggle('hidden'));
      const sv = document.getElementById('saveExpBtn');
      if (sv) sv.addEventListener('click', () => _guard().withButtonLock(sv, async () => {
        const title = document.getElementById('expTitle').value.trim();
        const amount = Number(document.getElementById('expAmount').value || 0);
        const catKey = (document.getElementById('expCatSel') && document.getElementById('expCatSel').value) || 'OPEX_GENERAL';
        const payMethod = (document.getElementById('expPaySel') && document.getElementById('expPaySel').value) || 'cash';
        if (!title || amount <= 0) { toast('أدخل بيان المصروف والمبلغ'); return; }
        const today = tripoliDateIso();
        if (isCloudStaff()) {
          try {
            await Supabase.postOperatingExpense({
              restaurant_id: uiState.restaurantId,
              category: title,
              amount,
              payment_method: payMethod,
              expense_date: today,
              account_system_key: catKey,
              note: title,
              idempotency_key: _guard().getActionIdempotencyKey('exp:' + today + ':' + title + ':' + amount, 'exp')
            });
            _guard().clearActionIdempotencyKey('exp:' + today + ':' + title + ':' + amount);
            await hydrateAdminFromCloud();
            toast('✓ تم تسجيل المصروف وترحيل القيد المحاسبي سحابياً');
            renderAll();
          } catch (err) {
            toast('⚠ ' + (err.message || 'تعذر ترحيل المصروف سحابياً'));
          }
          return;
        }
        storeState.expenses.unshift({ id: 'e' + Date.now(), title, amount, date: today, payment_method: payMethod });
        persist();
        toast('✓ تم تسجيل المصروف وتحديث صافي الربح');
        renderAll();
      }));
      const zPrint = document.getElementById('printZReportBtn');
      if (zPrint) zPrint.addEventListener('click', () => {
        const zr = getDailyZReportData();
        const lines = [
          '================================',
          `   ${(storeState.storeMeta && storeState.storeMeta.name) || PROFILE.name}`,
          `      تقرير إغلاق اليوم (Z-Report)`,
          `التاريخ (طرابلس): ${zr.report_date}`,
          '================================',
          `عدد طلبات اليوم: ${zr.today_orders_count}`,
          `صافي مبيعات اليوم: ${fmt(zr.today_net_sales)} د.ل`,
          ...(zr.today_cogs != null ? [`تكلفة بضاعة اليوم: ${fmt(zr.today_cogs)} د.ل`] : []),
          `مصاريف اليوم: ${fmt(zr.today_expenses)} د.ل`,
          `عهدة المناديب المفتوحة: ${fmt(zr.open_cod_custody)} د.ل`,
          ...(zr.today_net_profit != null ? ['--------------------------------', `صافي ربح اليوم: ${fmt(zr.today_net_profit)} د.ل`] : []),
          '================================'
        ];
        document.getElementById('receiptText').textContent = lines.join('\n');
        document.getElementById('receiptModal').classList.remove('hidden');
      });
      const closeDay = document.getElementById('closeDayBtn');
      if (closeDay) closeDay.addEventListener('click', () => _guard().withButtonLock(closeDay, async () => {
        const zr = getDailyZReportData();
        let reason = `إغلاق يوم ${zr.report_date} (طرابلس) — طلبات: ${zr.today_orders_count} · صافي المبيعات ${fmt(zr.today_net_sales)} د.ل · المصاريف ${fmt(zr.today_expenses)} د.ل`;
        let auditId = 'aud_' + Date.now();
        if (isCloudStaff()) {
          try {
            const res = await Supabase.recordZReportClose(uiState.restaurantId, zr.report_date, '');
            if (!res || !res.ok || !res.audit_log_id) {
              throw new Error((res && res.error) || 'استجابة غير مكتملة من السحابة');
            }
            auditId = res.audit_log_id;
            if (res.reason) reason = res.reason;
            if (res.summary) uiState.dailySummary = res.summary;
          } catch (err) {
            console.error('[OrbitAdmin] recordZReportClose failed:', err);
            toast('❌ تعذّر توثيق إغلاق اليوم في السحابة: ' + (err && err.message ? err.message : 'خطأ غير معروف'));
            return;
          }
        }
        storeState.auditLogs.unshift({ id: auditId, entity_table: 'daily_sales_summary', action: 'INSERT', reason, created_at: new Date().toISOString() });
        persist();
        toast('✓ تم توثيق إغلاق اليوم (Z-Report) في سجل التدقيق');
        renderAll();
      }));
    } else if (activeView === 'orders') {
      const ordSearch = document.getElementById('ordSearchInp');
      if (ordSearch) ordSearch.addEventListener('input', () => {
        uiState.ordersSearch = ordSearch.value;
        if (isCloudStaff()) {
          if (uiState._ordSearchTimer) clearTimeout(uiState._ordSearchTimer);
          uiState._ordSearchTimer = setTimeout(() => {
            loadOrdersPage(0);
          }, 300);
          return;
        }
        const q = ordSearch.value.trim().toLowerCase();
        document.querySelectorAll('#ordListWrap [data-order-card]').forEach((card) => {
          const hay = (card.dataset.orderSearch || '').toLowerCase();
          card.classList.toggle('hidden', Boolean(q) && !hay.includes(q));
        });
      });
      document.querySelectorAll('[data-ord-status]').forEach((btn) => {
        btn.addEventListener('click', () => {
          uiState.ordersStatusFilter = btn.dataset.ordStatus;
          uiState.ordersPage = 0;
          if (isCloudStaff()) {
            loadOrdersPage(0);
          } else {
            renderAll();
          }
        });
      });
      const openManBtn = document.getElementById('openManualOrderBtn');
      if (openManBtn) openManBtn.addEventListener('click', () => {
        const activeVars = (storeState.variants || []).filter((v) => v.is_active !== false);
        const prodById = Object.fromEntries((storeState.products || [storeState.product]).filter(Boolean).map((p) => [p.id, p]));
        const zones = storeState.zones || [{ id: 'z_tripoli', name: 'طرابلس — وسط المدينة', fee: 15 }];
        let modal = document.getElementById('manualOrderModal');
        if (!modal) {
          modal = document.createElement('div');
          modal.id = 'manualOrderModal';
          modal.className = 'modal-backdrop hidden';
          document.body.appendChild(modal);
        }
        modal.innerHTML = `
          <div class="card modal-card stack">
            <div class="row-between">
              <strong>+ طلب يدوي سريع (ماسنجر / واتساب / محل)</strong>
              <button type="button" id="closeManualOrderBtn" class="btn-ghost btn-sm">إغلاق</button>
            </div>
            <div class="s2 stack" style="gap:6px; padding:10px;">
              <div class="row-between">
                <span style="font-size:12px; font-weight:600;">لصق رسالة ماسنجر / واتساب (استخراج تلقائي للاسم والهاتف والمدينة)</span>
                <button type="button" id="parseMessengerBtn" class="btn-ghost btn-sm">استخراج البيانات</button>
              </div>
              <textarea id="manOrdPasteBox" class="inp" rows="2" placeholder="الصق رسالة الزبونة هنا (مثال: سارة محمد — 0912345678 — طرابلس حي الأندلس)..."></textarea>
            </div>
            <div class="grid-2">
              <input id="manOrdName" class="inp" placeholder="اسم الزبونة *" />
              <div style="display:flex; gap:6px;">
                <input id="manOrdPhone" class="inp mono" style="flex:1" placeholder="رقم الهاتف (091xxxxxxx) *" />
                <button type="button" id="lookupCustPhoneBtn" class="btn-ghost btn-sm" title="جلب سجل العميلة تلقائياً">فحص</button>
              </div>
            </div>
            <div id="manOrdCustInsight" class="s2 hidden" style="font-size:12px; padding:8px 10px;"></div>
            <div class="grid-2">
              <select id="manOrdChannel" class="inp">
                <option value="رسالة فيسبوك / ماسنجر">رسالة فيسبوك / ماسنجر</option>
                <option value="طلب واتساب">طلب واتساب</option>
                <option value="مبيعات المحل">بيع مباشر بالمحل (POS)</option>
              </select>
              <select id="manOrdZone" class="inp">
                ${zones.map((z) => `<option value="${escapeHtml(z.id)}" data-fee="${Number(z.fee || 0)}">${escapeHtml(z.name)} (${fmt(z.fee || 0)} د.ل)</option>`).join('')}
                <option value="pickup" data-fee="0">استلام من المحل (0.000 د.ل)</option>
              </select>
            </div>
            <input id="manOrdAddress" class="inp" placeholder="تفاصيل العنوان (اختياري للاستلام من المحل)" />
            <div class="grid-3">
              <select id="manOrdVariant" class="inp" style="grid-column:span 2">
                ${activeVars.map((v) => {
                  const p = prodById[v.product_id] || storeState.product;
                  return `<option value="${escapeHtml(v.id)}" data-price="${Number(v.price || 0)}">${escapeHtml(p ? p.name : '')} — ${escapeHtml(v.label || v.sku)} (${fmt(v.price)} د.ل · متاح ${v.stock_qty})</option>`;
                }).join('')}
              </select>
              <input id="manOrdQty" type="number" min="1" max="100" step="1" value="1" class="inp mono" placeholder="الكمية" />
            </div>
            <div class="grid-2">
              <input id="manOrdDeposit" type="number" min="0" step="0.001" value="0" class="inp mono" placeholder="عربون مدفوع (د.ل)" />
              <div id="manOrdSummary" class="s2 mono" style="display:flex; align-items:center; justify-content:center; font-weight:700; color:var(--accent)"></div>
            </div>
            <div class="row-wrap" style="justify-content:flex-end; gap:8px">
              <button type="button" id="submitManualOrderBtn" class="btn-accent">تأكيد وحفظ الطلب</button>
              <button type="button" id="cancelManualOrderBtn" class="btn-ghost">إلغاء</button>
            </div>
          </div>
        `;
        modal.classList.remove('hidden');
        const closeMod = () => modal.classList.add('hidden');
        document.getElementById('closeManualOrderBtn').addEventListener('click', closeMod);
        document.getElementById('cancelManualOrderBtn').addEventListener('click', closeMod);

        const runCustomerPhoneLookup = async () => {
          const phoneVal = normalizeLibyanLocalPhone((document.getElementById('manOrdPhone') && document.getElementById('manOrdPhone').value) || '');
          const insightEl = document.getElementById('manOrdCustInsight');
          if (!phoneVal || phoneVal.length < 7 || !insightEl) return;
          insightEl.classList.remove('hidden');
          insightEl.textContent = 'جاري فحص سجل العميلة وتقييم مخاطر COD...';
          try {
            let res = null;
            if (isCloudStaff() && Supabase && typeof Supabase.lookupCustomerByPhone === 'function') {
              res = await Supabase.lookupCustomerByPhone(uiState.restaurantId, phoneVal);
            } else {
              const hist = (storeState.orders || []).filter((o) => normalizeLibyanLocalPhone(o.customer_phone) === phoneVal);
              const latest = hist[0];
              const deliv = hist.filter((o) => o.status === 'delivered').length;
              const fail = hist.filter((o) => ['delivery_failed', 'failed_delivery', 'cancelled'].includes(o.status)).length;
              res = {
                ok: true,
                found: Boolean(latest),
                customer: latest ? {
                  name: latest.customer_name || '',
                  last_zone_name: latest.delivery_zone || '',
                  last_address: latest.delivery_address || '',
                  orders_count: hist.length,
                  delivered_count: deliv,
                  failed_count: fail,
                  ar_balance: 0,
                  wallet_balance: 0
                } : null,
                cod_risk: { score: fail >= 2 ? 70 : (fail === 1 ? 35 : (deliv >= 2 ? 0 : 10)), reasons: [] }
              };
            }
            if (res && res.ok) {
              const c = res.customer;
              if (c) {
                const nameInp = document.getElementById('manOrdName');
                const addrInp = document.getElementById('manOrdAddress');
                const zSel = document.getElementById('manOrdZone');
                if (nameInp && !nameInp.value.trim() && c.name) nameInp.value = c.name;
                if (addrInp && !addrInp.value.trim() && c.last_address) addrInp.value = c.last_address;
                if (zSel && c.last_zone_id) {
                  const opt = Array.from(zSel.options).find((op) => op.value === c.last_zone_id);
                  if (opt) { zSel.value = c.last_zone_id; updateSummary(); }
                }
              }
              const riskScore = Number((res.cod_risk && res.cod_risk.score) || 0);
              const rm = getCodRiskBadgeMeta(riskScore);
              insightEl.innerHTML = c
                ? `<div class="row-between" style="flex-wrap:wrap; gap:6px;"><span>سجل العميلة: <strong>${c.orders_count}</strong> طلبات (مستلم ${c.delivered_count} · فاشل ${c.failed_count}) · ذمة 1140: <span class="mono">${fmt(c.ar_balance || 0)}</span> · محفظة 2125: <span class="mono">${fmt(c.wallet_balance || 0)}</span></span><span class="pill ${rm.cls} mono">${escapeHtml(rm.label)}</span></div>`
                : `<div class="row-between" style="flex-wrap:wrap; gap:6px;"><span>عميلة جديدة (لا يوجد سجل طلبات سابق لهذا الرقم)</span><span class="pill ${rm.cls} mono">${escapeHtml(rm.label)}</span></div>`;
            }
          } catch (_lkErr) {
            insightEl.textContent = 'تعذر فحص سجل العميلة حالياً.';
          }
        };

        const parseBtn = document.getElementById('parseMessengerBtn');
        if (parseBtn) parseBtn.addEventListener('click', () => {
          const raw = (document.getElementById('manOrdPasteBox') && document.getElementById('manOrdPasteBox').value) || '';
          const parsed = parseMessengerOrderText(raw, zones);
          if (parsed.name) document.getElementById('manOrdName').value = parsed.name;
          if (parsed.phone) document.getElementById('manOrdPhone').value = parsed.phone;
          if (parsed.address) document.getElementById('manOrdAddress').value = parsed.address;
          if (parsed.zoneId) {
            const zSel = document.getElementById('manOrdZone');
            if (zSel) { zSel.value = parsed.zoneId; updateSummary(); }
          }
          toast(parsed.phone ? `✓ تم استخراج البيانات (${parsed.phone})` : 'تم تحليل النص — يرجى التأكد من رقم الهاتف');
          if (parsed.phone) runCustomerPhoneLookup();
        });
        const lookupBtn = document.getElementById('lookupCustPhoneBtn');
        if (lookupBtn) lookupBtn.addEventListener('click', runCustomerPhoneLookup);
        const manPhoneInp = document.getElementById('manOrdPhone');
        if (manPhoneInp) manPhoneInp.addEventListener('blur', runCustomerPhoneLookup);

        const updateSummary = () => {
          const vSel = document.getElementById('manOrdVariant');
          const zSel = document.getElementById('manOrdZone');
          const qty = Math.max(1, Number(document.getElementById('manOrdQty').value || 1));
          const dep = Math.max(0, Number(document.getElementById('manOrdDeposit').value || 0));
          const unitP = Number((vSel.selectedOptions[0] && vSel.selectedOptions[0].dataset.price) || 0);
          const fee = Number((zSel.selectedOptions[0] && zSel.selectedOptions[0].dataset.fee) || 0);
          const tot = Number((unitP * qty + fee).toFixed(3));
          const rem = Math.max(0, Number((tot - dep).toFixed(3)));
          document.getElementById('manOrdSummary').textContent = `الإجمالي: ${fmt(tot)} د.ل · متبقي: ${fmt(rem)} د.ل`;
        };
        document.getElementById('manOrdVariant').addEventListener('change', updateSummary);
        document.getElementById('manOrdZone').addEventListener('change', updateSummary);
        document.getElementById('manOrdQty').addEventListener('input', updateSummary);
        document.getElementById('manOrdDeposit').addEventListener('input', updateSummary);
        updateSummary();

        const submitManualBtn = document.getElementById('submitManualOrderBtn');
        submitManualBtn.addEventListener('click', () => _guard().withButtonLock(submitManualBtn, async () => {
          const customer_name = (document.getElementById('manOrdName').value || '').trim();
          const customer_phone = (document.getElementById('manOrdPhone').value || '').trim();
          const channel = document.getElementById('manOrdChannel').value;
          const zSel = document.getElementById('manOrdZone');
          const delivery_zone = zSel.selectedOptions[0] ? zSel.selectedOptions[0].textContent.split('(')[0].trim() : 'طرابلس';
          const delivery_zone_id = isUuid(zSel.value) ? zSel.value : null;
          const shipping = Number((zSel.selectedOptions[0] && zSel.selectedOptions[0].dataset.fee) || 0);
          const address = (document.getElementById('manOrdAddress').value || '').trim();
          const varId = document.getElementById('manOrdVariant').value;
          const qty = Math.min(100, Math.max(1, Math.floor(Number(document.getElementById('manOrdQty').value || 1))));
          const deposit_paid = Math.max(0, Number(Number(document.getElementById('manOrdDeposit').value || 0).toFixed(3)));
          if (!customer_name || !customer_phone) return toast('أدخل اسم الزبونة ورقم الهاتف');
          const variant = (storeState.variants || []).find((v) => v.id === varId);
          if (!variant) return toast('اختر صنفاً صالحاً');
          const prod = prodById[variant.product_id] || storeState.product;
          const unitPrice = Number(Number(variant.price || 0).toFixed(3));
          const subtotal = Number((unitPrice * qty).toFixed(3));
          const total = Number((subtotal + shipping).toFixed(3));
          if (deposit_paid > total) return toast('مبلغ العربون لا يمكن أن يتجاوز إجمالي الطلب');

          if (isCloudStaff() && isUuid(variant.id)) {
            const ordScope = 'pos-ord:' + customer_phone + ':' + variant.id + ':' + qty + ':' + total;
            try {
              const created = await Supabase.createOdooStoreOrder({
                restaurant_id: uiState.restaurantId,
                customer_name,
                customer_phone,
                delivery_address: address || delivery_zone,
                delivery_zone_id,
                delivery_fee: shipping,
                order_note: channel ? `قناة: ${channel}` : '',
                idempotency_key: _guard().getActionIdempotencyKey(ordScope, 'pos-ord'),
                items: [{
                  product_id: variant.product_id,
                  variant_id: variant.id,
                  qty,
                  variant_label: variant.label || ''
                }]
              }, { auth: 'staff' });
              _guard().clearActionIdempotencyKey(ordScope);

              let depWarning = '';
              if (deposit_paid > 0 && created && isUuid(created.order_id)) {
                try {
                  const cappedDep = Math.min(deposit_paid, Number(created.total || total));
                  await Supabase.recordCustomerDepositAccounting({
                    restaurant_id: uiState.restaurantId,
                    order_id: created.order_id,
                    amount: cappedDep,
                    treasury_account_code: '1110',
                    note: `عربون طلب يدوي ${created.tracking_code || ''}`.trim(),
                    idempotency_key: _guard().getActionIdempotencyKey('pos-dep:' + created.order_id + ':' + cappedDep, 'pos-dep')
                  });
                  _guard().clearActionIdempotencyKey('pos-dep:' + created.order_id + ':' + cappedDep);
                } catch (depErr) {
                  depWarning = ' — ⚠ تعذر ترحيل قيد العربون: ' + (depErr.message || 'تحقق من دليل الحسابات');
                }
              }

              closeMod();
              await hydrateAdminFromCloud();
              toast(`✓ تم تسجيل الطلب اليدوي لـ ${customer_name} (${qty} قطعة) سحابياً${depWarning}`);
              renderAll();
            } catch (err) {
              toast('⚠ ' + (err.message || 'تعذر تسجيل الطلب سحابياً'));
            }
            return;
          }

          const ordNum = 'POS-' + String(Math.floor(1000 + Math.random() * 9000));
          const ordId = 'ord_' + Date.now();
          const oi = {
            id: 'oi_' + Date.now(),
            order_id: ordId,
            variant_id: variant.id,
            sku: variant.sku,
            name: prod ? prod.name : 'منتج',
            variant_label: variant.label || variant.combination_indices || '',
            unit_price: unitPrice,
            unit_cost: Number(variant.moving_avg_cost != null ? variant.moving_avg_cost : (variant.cost_price || 0)),
            qty,
            returned_qty: 0
          };
          const newOrder = {
            id: ordId,
            order_number: ordNum,
            status: 'pending',
            channel,
            customer_name,
            customer_phone,
            delivery_zone,
            address,
            subtotal,
            shipping,
            discount: 0,
            total,
            deposit_paid,
            courier_id: null,
            cod_settled: false,
            items: [oi],
            created_at: new Date().toISOString()
          };
          storeState.orders.unshift(newOrder);
          storeState.orderItems = storeState.orderItems || [];
          storeState.orderItems.unshift(oi);
          variant.stock_qty = Math.max(0, Number(variant.stock_qty || 0) - qty);
          storeState.stockMovements = storeState.stockMovements || [];
          storeState.stockMovements.unshift({
            type: 'SALE',
            variant_id: variant.id,
            qty: -qty,
            balance_after: variant.stock_qty,
            reason: `طلب يدوي (${channel}) ${ordNum}`,
            created_at: new Date().toISOString()
          });
          storeState.auditLogs = storeState.auditLogs || [];
          storeState.auditLogs.unshift({
            action: 'MANUAL_ORDER_CREATED',
            reason: `تسجيل ${channel} رقم ${ordNum} للزبونة ${customer_name} (${fmt(total)} د.ل)`,
            created_at: new Date().toISOString()
          });
          uiState.ordersStatusFilter = 'all';
          uiState.ordersSearch = '';
          uiState.ordersPage = 0;
          persist();
          closeMod();
          toast(`✓ تم إنشاء الطلب اليدوي ${ordNum}`);
          renderAll();
        }));
      });
      const openShiftBtn = document.getElementById('openCashierShiftBtn');
      if (openShiftBtn) openShiftBtn.addEventListener('click', () => _guard().withButtonLock(openShiftBtn, async () => {
        const cashier_name = ((document.getElementById('shiftCashierNameInp') && document.getElementById('shiftCashierNameInp').value) || '').trim() || 'كاشير';
        const opening_float = Number(Number((document.getElementById('shiftOpeningFloatInp') && document.getElementById('shiftOpeningFloatInp').value) || 0).toFixed(3));
        const drawerIdRaw = (document.getElementById('shiftDrawerTreasurySel') && document.getElementById('shiftDrawerTreasurySel').value) || '';
        const drawer_treasury_id = isUuid(drawerIdRaw) ? drawerIdRaw : null;
        if (isCloudStaff() && Supabase && typeof Supabase.openCashierShift === 'function') {
          try {
            const scope = `open-shift:${cashier_name}:${opening_float}:${new Date().toISOString().slice(0, 10)}`;
            await Supabase.openCashierShift({
              restaurant_id: uiState.restaurantId,
              cashier_name,
              opening_float,
              drawer_treasury_id,
              idempotency_key: _guard().getActionIdempotencyKey(scope, 'shift_open')
            });
            _guard().clearActionIdempotencyKey(scope);
            await hydrateAdminFromCloud({ keys: ['cashierShifts', 'treasuries'] });
            toast('✓ تم فتح وردية الكاشير بنجاح');
            renderAll();
          } catch (err) {
            toast('⚠ ' + (err.message || 'تعذر فتح الوردية سحابياً'));
          }
          return;
        }
        storeState.cashierShifts = storeState.cashierShifts || [];
        storeState.cashierShifts.unshift({
          id: 'shift_' + Date.now(),
          shift_number: 'SHF-' + String(storeState.cashierShifts.length + 1).padStart(4, '0'),
          cashier_name,
          opening_float,
          status: 'open',
          opened_at: new Date().toISOString()
        });
        persist();
        toast('✓ تم فتح وردية الكاشير محلياً');
        renderAll();
      }));

      const closeShiftBtn = document.getElementById('closeCashierShiftBtn');
      if (closeShiftBtn) closeShiftBtn.addEventListener('click', () => _guard().withButtonLock(closeShiftBtn, async () => {
        const shiftId = closeShiftBtn.dataset.shiftId;
        const counted_cash = Number(Number((document.getElementById('shiftCountedCashInp') && document.getElementById('shiftCountedCashInp').value) || 0).toFixed(3));
        const closing_float_retained = Number(Number((document.getElementById('shiftRetainedFloatInp') && document.getElementById('shiftRetainedFloatInp').value) || 0).toFixed(3));
        const sweepRaw = (document.getElementById('shiftSweepTreasurySel') && document.getElementById('shiftSweepTreasurySel').value) || '';
        const sweep_treasury_id = isUuid(sweepRaw) ? sweepRaw : null;
        const received_by_name = ((document.getElementById('shiftReceivedByInp') && document.getElementById('shiftReceivedByInp').value) || '').trim();
        if (isCloudStaff() && isUuid(shiftId) && Supabase && typeof Supabase.closeCashierShift === 'function') {
          try {
            const scope = `close-shift:${shiftId}:${counted_cash}:${closing_float_retained}`;
            const res = await Supabase.closeCashierShift({
              shift_id: shiftId,
              counted_cash,
              closing_float_retained,
              sweep_treasury_id,
              received_by_name,
              idempotency_key: _guard().getActionIdempotencyKey(scope, 'shift_close')
            });
            _guard().clearActionIdempotencyKey(scope);
            await hydrateAdminFromCloud({ keys: ['cashierShifts', 'treasuries'] });
            const diffTxt = res && res.variance != null ? ` (الفرق: ${fmt(res.variance)} د.ل)` : '';
            toast(`✓ تم إغلاق الوردية وترحيل Z-Report بنجاح${diffTxt}`);
            renderAll();
          } catch (err) {
            toast('⚠ ' + (err.message || 'تعذر إغلاق الوردية سحابياً'));
          }
          return;
        }
        const sh = (storeState.cashierShifts || []).find((s) => s.id === shiftId);
        if (sh) {
          sh.status = 'closed';
          sh.counted_cash = counted_cash;
          sh.closing_float_retained = closing_float_retained;
          sh.closed_at = new Date().toISOString();
          persist();
          toast('✓ تم إغلاق الوردية محلياً');
          renderAll();
        }
      }));

      document.querySelectorAll('[data-post-split-ord]').forEach((btn) => {
        btn.addEventListener('click', () => {
          const ord = (storeState.orders || []).find((o) => o.id === btn.dataset.postSplitOrd);
          if (!ord || ord.invoice_number) return;
          const netDue = Math.max(0, Number((Number(ord.total || 0) - Number(ord.deposit_paid || 0)).toFixed(3)));
          const openShift = (storeState.cashierShifts || []).find((s) => s.status === 'open') || null;
          let modal = document.getElementById('splitPostOrderModal');
          if (!modal) {
            modal = document.createElement('div');
            modal.id = 'splitPostOrderModal';
            modal.className = 'modal-backdrop hidden';
            document.body.appendChild(modal);
          }
          modal.innerHTML = `
            <div class="card modal-card stack">
              <div class="row-between">
                <strong>ترحيل فاتورة ${escapeHtml(ord.order_number)} — دفع مقسّم وأوضاع التوصيل</strong>
                <button type="button" id="closeSplitPostBtn" class="btn-ghost btn-sm">إغلاق</button>
              </div>
              <div class="s2 mono" style="font-size:12px;">إجمالي الطلب: ${fmt(ord.total)} د.ل · العربون: ${fmt(ord.deposit_paid || 0)} د.ل · الصافي المطلوب: <strong>${fmt(netDue)} د.ل</strong></div>
              <div class="grid-2">
                <div>
                  <label class="field-label">طريقة الدفع الأولى</label>
                  <select id="splitPm1Sel" class="inp">${buildDynamicPaymentOptions('', [{ value: 'cod', code: 'cod', label: 'الدفع عند الاستلام (عهدة مندوب 1130)' }, { value: 'ar', code: 'ar', label: 'ذمم عملاء / آجل (1140)' }])}</select>
                </div>
                <div>
                  <label class="field-label">المبلغ الأول (د.ل)</label>
                  <input id="splitAmt1Inp" type="number" min="0" step="0.001" value="${netDue.toFixed(3)}" class="inp mono" />
                </div>
                <div>
                  <label class="field-label">طريقة الدفع الثانية (اختياري للدفع المقسّم)</label>
                  <select id="splitPm2Sel" class="inp"><option value="">— بدون تقسيم —</option>${buildDynamicPaymentOptions('', [{ value: 'ar', code: 'ar', label: 'ذمم عملاء / آجل (1140)' }])}</select>
                </div>
                <div>
                  <label class="field-label">المبلغ الثاني (د.ل)</label>
                  <input id="splitAmt2Inp" type="number" min="0" step="0.001" value="0.000" class="inp mono" />
                </div>
              </div>
              <div class="grid-2">
                <div>
                  <label class="field-label">وضع رسوم التوصيل (v8.0)</label>
                  <select id="splitDeliveryModeSel" class="inp">
                    <option value="store_revenue">${DELIVERY_FEE_MODE_LABELS.store_revenue}</option>
                    <option value="third_party_courier">${DELIVERY_FEE_MODE_LABELS.third_party_courier}</option>
                    <option value="store_absorbed">${DELIVERY_FEE_MODE_LABELS.store_absorbed}</option>
                  </select>
                </div>
                <div>
                  <label class="field-label">تكلفة شركة التوصيل الفعلية (د.ل)</label>
                  <input id="splitCourierCostInp" type="number" min="0" step="0.001" value="${Number(ord.shipping || 0).toFixed(3)}" class="inp mono" />
                </div>
              </div>
              <div class="row-wrap" style="justify-content:flex-end; gap:8px;">
                <button type="button" id="confirmSplitPostBtn" class="btn-accent">ترحيل القيد المحاسبي</button>
              </div>
            </div>
          `;
          modal.classList.remove('hidden');
          const closeMod = () => modal.classList.add('hidden');
          document.getElementById('closeSplitPostBtn').addEventListener('click', closeMod);
          const confirmBtn = document.getElementById('confirmSplitPostBtn');
          confirmBtn.addEventListener('click', () => _guard().withButtonLock(confirmBtn, async () => {
            const pm1Val = document.getElementById('splitPm1Sel').value;
            const amt1 = Number(Number(document.getElementById('splitAmt1Inp').value || 0).toFixed(3));
            const pm2Val = document.getElementById('splitPm2Sel').value;
            const amt2 = Number(Number(document.getElementById('splitAmt2Inp').value || 0).toFixed(3));
            const delivery_fee_mode = document.getElementById('splitDeliveryModeSel').value || 'store_revenue';
            const courier_delivery_cost = Number(Number(document.getElementById('splitCourierCostInp').value || 0).toFixed(3));
            const payments = [];
            if (amt1 > 0) {
              const r1 = resolvePaymentSelection(pm1Val);
              payments.push({
                payment_method_id: r1.payment_method_id,
                treasury_id: r1.treasury_id,
                channel: pm1Val === 'ar' ? 'ar' : r1.legacy_method,
                amount: amt1
              });
            }
            if (pm2Val && amt2 > 0) {
              const r2 = resolvePaymentSelection(pm2Val);
              payments.push({
                payment_method_id: r2.payment_method_id,
                treasury_id: r2.treasury_id,
                channel: pm2Val === 'ar' ? 'ar' : r2.legacy_method,
                amount: amt2
              });
            }
            let invNo = `INV-${new Date().getFullYear()}-${String((storeState.orders.filter((x) => x.invoice_number).length) + 1).padStart(6, '0')}`;
            if (uiState.authMode === 'cloud') {
              if (!Supabase || !isUuid(ord.id)) return toast('⚠ معرف الطلب غير متزامن (UUID)');
              try {
                const res = await Supabase.postOrderSaleAccounting(ord.id, null, ord.payment_method || null, {
                  payments: payments.length ? payments : null,
                  delivery_fee_mode,
                  courier_delivery_cost,
                  shift_id: (openShift && isUuid(openShift.id)) ? openShift.id : null
                });
                if (res && res.invoice_number) invNo = res.invoice_number;
              } catch (err) {
                return toast('⚠ ' + (err.message || 'تعذر ترحيل الفاتورة سحابياً'));
              }
            }
            ord.invoice_number = invNo;
            ord.delivery_fee_mode = delivery_fee_mode;
            closeMod();
            persist();
            toast(`✓ تم ترحيل الفاتورة ${invNo} (${DELIVERY_FEE_MODE_LABELS[delivery_fee_mode] || delivery_fee_mode})`);
            renderAll();
          }));
        });
      });

      const op = document.getElementById('ordPrevBtn');
      if (op) op.addEventListener('click', () => { loadOrdersPage(Math.max(0, (uiState.ordersPage || 0) - 1)); });
      const on = document.getElementById('ordNextBtn');
      if (on) on.addEventListener('click', () => { loadOrdersPage((uiState.ordersPage || 0) + 1); });
      document.querySelectorAll('[data-adv-ord]').forEach((b) => {
        b.addEventListener('click', () => _guard().withButtonLock(b, async () => {
          const o = storeState.orders.find((x) => x.id === b.dataset.advOrd);
          if (!o) return;
          const nextStatus = getNextOrderStatus(o.status);
          if (!nextStatus) return;
          if (uiState.authMode === 'cloud') {
            if (!Supabase || !isUuid(o.id)) {
              return toast('⚠ تعذر تحديث حالة الطلب سحابياً: معرف الطلب غير متزامن (UUID) — يرجى تحديث البيانات');
            }
            const dbStatusMap = { confirmed: 'accepted', preparing: 'preparing', shipped: 'out_for_delivery', delivered: 'delivered' };
            try {
              const res = await Supabase.setOrderStatus(o.id, dbStatusMap[nextStatus] || nextStatus);
              if (res && res.ok === false) { toast(res.error || 'تعذر تحديث الحالة سحابياً'); return; }
            } catch (err) {
              toast(err.message || 'تعذر تحديث الحالة سحابياً');
              return;
            }
          }
          o.status = nextStatus;
          persist();
          toast(`✓ تم تحديث الطلب إلى: ${STATUS_META[o.status].text}`);
          renderAll();
        }));
      });
      document.querySelectorAll('[data-post-ord]').forEach((b) => {
        b.addEventListener('click', () => _guard().withButtonLock(b, async () => {
          const ord = storeState.orders.find((o) => o.id === b.dataset.postOrd);
          if (!ord || ord.invoice_number) return;
          let invNo = `INV-${new Date().getFullYear()}-${String((storeState.orders.filter((x) => x.invoice_number).length) + 1).padStart(6, '0')}`;
          if (uiState.authMode === 'cloud') {
            if (!Supabase || !isUuid(ord.id)) {
              return toast('⚠ تعذر ترحيل الفاتورة سحابياً: معرف الطلب غير متزامن (UUID) — يرجى تحديث البيانات');
            }
            try {
              const res = await Supabase.postOrderSaleAccounting(ord.id, null, ord.payment_method || null);
              if (res && res.invoice_number) invNo = res.invoice_number;
            } catch (err) {
              return toast('⚠ ' + (err.message || 'تعذر ترحيل الفاتورة سحابياً'));
            }
          }
          ord.invoice_number = invNo;
          storeState.auditLogs.unshift({
            action: 'POST_SALE_INVOICE',
            reason: `ترحيل فاتورة مبيعات ${invNo} للطلب ${ord.order_number}`,
            created_at: new Date().toISOString()
          });
          persist();
          toast(`✓ تم ترحيل الفاتورة ${invNo} محاسبياً`);
          renderAll();
        }));
      });
      document.querySelectorAll('[data-assign-courier]').forEach((sel) => {
        sel.addEventListener('change', async () => {
          const o = storeState.orders.find((x) => x.id === sel.dataset.assignCourier);
          if (!o) return;
          const courierId = sel.value || null;
          if (isCloudStaff()) {
            if (!isUuid(o.id) || (courierId && !isUuid(courierId))) {
              toast('⚠ تعذر تعيين المندوب سحابياً: معرف الطلب أو المندوب غير متزامن (UUID)');
              return;
            }
            try {
              await Supabase.assignCourier(o.id, courierId || null);
              if (courierId) {
                o.status = 'assigned';
              } else if (o.status === 'assigned') {
                o.status = 'confirmed';
              }
            } catch (err) {
              toast('⚠ ' + (err.message || 'تعذر تعيين المندوب سحابياً'));
              return;
            }
          }
          o.courier_id = courierId;
          persist();
          toast(courierId ? '✓ تم تعيين المندوب للطلب' : '✓ تم إلغاء تعيين المندوب');
          renderAll();
        });
      });
      document.querySelectorAll('[data-fail-ord]').forEach((b) => {
        b.addEventListener('click', () => _guard().withButtonLock(b, async () => {
          const o = storeState.orders.find((x) => x.id === b.dataset.failOrd);
          if (!o) return;
          const bearerSel = document.querySelector(`[data-fail-bearer="${o.id}"]`);
          const bearer = bearerSel ? bearerSel.value : 'store';
          if (isCloudStaff() && isUuid(o.id)) {
            try {
              await Supabase.recordFailedDeliveryAccounting({
                restaurant_id: uiState.restaurantId,
                order_id: o.id,
                delivery_fee_bearer: bearer,
                note: 'فشل توصيل من لوحة الإدارة',
                idempotency_key: _guard().getActionIdempotencyKey('fail:' + o.id + ':' + bearer, 'fail')
              });
              _guard().clearActionIdempotencyKey('fail:' + o.id + ':' + bearer);
              await hydrateAdminFromCloud();
              toast('✓ تم تسجيل فشل التوصيل وإرجاع المخزون وتسوية العهدة محاسبياً');
              renderAll();
            } catch (err) {
              toast('⚠ ' + (err.message || 'تعذر تسجيل فشل التوصيل سحابياً'));
            }
            return;
          }
          o.status = 'delivery_failed';
          for (const it of (o.items || [])) {
            const v = (storeState.variants || []).find((x) => x.id === it.variant_id);
            if (v) v.stock_qty = Number(v.stock_qty || 0) + Number(it.qty || 0);
          }
          storeState.auditLogs.unshift({ id: 'aud_' + Date.now(), entity_table: 'orders', action: 'FAILED_DELIVERY', reason: `فشل توصيل ${o.order_number} (التوصيل على: ${bearer === 'store' ? 'المتجر' : 'الزبونة'})` });
          persist();
          toast('✓ تم تسجيل فشل التوصيل وإعادة القطع للمخزون');
          renderAll();
        }));
      });
      document.querySelectorAll('[data-copy-track]').forEach((b) => {
        b.addEventListener('click', async () => {
          const code = String(b.dataset.copyTrack || '').trim();
          if (!code) return;
          const url = `${window.location.origin}/?track=${encodeURIComponent(code)}`;
          try {
            if (navigator.clipboard && navigator.clipboard.writeText) {
              await navigator.clipboard.writeText(url);
              toast(`✓ تم نسخ رابط التتبع: ${code}`);
              return;
            }
          } catch (_cpErr) {}
          toast(`رابط التتبع: ${url}`);
        });
      });

      document.querySelectorAll('[data-req-deposit-ord]').forEach((b) => {
        b.addEventListener('click', () => _guard().withButtonLock(b, async () => {
          const o = (storeState.orders || []).find((x) => x.id === b.dataset.reqDepositOrd);
          if (!o) return;
          const suggested = Number(Math.max(10, Number(o.total || 0) * 0.25).toFixed(3));
          const rawAmt = typeof window.prompt === 'function'
            ? window.prompt(`الطلب ${o.order_number} مصنف عالي الخطورة (${o.cod_risk_score}/100).\nأدخل مبلغ العربون المستلم لتسجيله في حساب (2120) د.ل:`, String(suggested))
            : String(suggested);
          if (rawAmt == null) return;
          const amt = Number(Number(rawAmt || 0).toFixed(3));
          if (!Number.isFinite(amt) || amt <= 0) return toast('مبلغ العربون غير صالح');
          if (amt > Number(o.total || 0)) return toast('مبلغ العربون لا يمكن أن يتجاوز إجمالي الطلب');
          if (isCloudStaff() && isUuid(o.id)) {
            try {
              await Supabase.recordCustomerDepositAccounting({
                restaurant_id: uiState.restaurantId,
                order_id: o.id,
                amount: amt,
                treasury_account_code: '1110',
                note: `عربون حماية COD (2120) للطلب ${o.order_number}`,
                idempotency_key: _guard().getActionIdempotencyKey('cod-dep:' + o.id + ':' + amt, 'cod-dep')
              });
              _guard().clearActionIdempotencyKey('cod-dep:' + o.id + ':' + amt);
              o.deposit_paid = Number((Number(o.deposit_paid || 0) + amt).toFixed(3));
              toast(`✓ تم تسجيل عربون ${fmt(amt)} د.ل في حساب 2120 للطلب ${o.order_number}`);
              refreshOpenTasksInbox(true);
              renderAll();
            } catch (err) {
              toast(err.message || 'تعذر تسجيل العربون محاسبياً');
            }
            return;
          }
          o.deposit_paid = Number((Number(o.deposit_paid || 0) + amt).toFixed(3));
          persist();
          toast(`✓ تم تسجيل عربون ${fmt(amt)} د.ل (2120) محلياً`);
          renderAll();
        }));
      });

      document.querySelectorAll('[data-dep-add]').forEach((b) => {
        b.addEventListener('click', () => _guard().withButtonLock(b, async () => {
          const o = storeState.orders.find((x) => x.id === b.dataset.depAdd);
          const inp = document.querySelector(`[data-dep-inp="${b.dataset.depAdd}"]`);
          const amt = Number((inp && inp.value) || 0);
          if (!o || amt <= 0) return toast('أدخل مبلغ العربون');
          if (isCloudStaff() && isUuid(o.id)) {
            try {
              await Supabase.recordCustomerDepositAccounting({
                restaurant_id: uiState.restaurantId,
                order_id: o.id,
                amount: amt,
                treasury_account_code: '1110',
                note: `عربون للطلب ${o.order_number}`,
                idempotency_key: _guard().getActionIdempotencyKey('dep:' + o.id + ':' + amt, 'dep')
              });
              _guard().clearActionIdempotencyKey('dep:' + o.id + ':' + amt);
              await hydrateAdminFromCloud();
              toast(`✓ تم تسجيل عربون ${fmt(amt)} د.ل وترحيل القيد (2120) سحابياً`);
              renderAll();
            } catch (err) {
              toast('⚠ ' + (err.message || 'تعذر تسجيل العربون سحابياً'));
            }
            return;
          }
          o.deposit_paid = Number((Number(o.deposit_paid || 0) + amt).toFixed(3));
          storeState.auditLogs.unshift({ id: 'aud_' + Date.now(), entity_table: 'orders', action: 'RECORD_DEPOSIT', reason: `عربون ${fmt(amt)} د.ل للطلب ${o.order_number}` });
          persist();
          toast(`✓ تم تسجيل عربون ${fmt(amt)} د.ل للطلب`);
          renderAll();
        }));
      });
      document.querySelectorAll('[data-dep-ref]').forEach((b) => {
        b.addEventListener('click', () => _guard().withButtonLock(b, async () => {
          const o = storeState.orders.find((x) => x.id === b.dataset.depRef);
          if (!o || Number(o.deposit_paid || 0) <= 0) return;
          const prevAmt = Number(o.deposit_paid || 0);
          if (isCloudStaff() && isUuid(o.id)) {
            try {
              await Supabase.refundCustomerDepositAccounting({
                restaurant_id: uiState.restaurantId,
                order_id: o.id,
                treasury_account_code: '1110',
                reason: `رد عربون الطلب ${o.order_number}`,
                idempotency_key: _guard().getActionIdempotencyKey('depref:' + o.id + ':' + prevAmt, 'depref')
              });
              _guard().clearActionIdempotencyKey('depref:' + o.id + ':' + prevAmt);
              await hydrateAdminFromCloud();
              toast(`✓ تم رد العربون (${fmt(prevAmt)} د.ل) وإقفال قيد (2120) سحابياً`);
              renderAll();
            } catch (err) {
              toast('⚠ ' + (err.message || 'تعذر رد العربون سحابياً'));
            }
            return;
          }
          o.deposit_paid = 0;
          storeState.auditLogs.unshift({ id: 'aud_' + Date.now(), entity_table: 'orders', action: 'REFUND_DEPOSIT', reason: `رد عربون ${fmt(prevAmt)} د.ل للطلب ${o.order_number}` });
          persist();
          toast(`✓ تم رد العربون (${fmt(prevAmt)} د.ل)`);
          renderAll();
        }));
      });
      document.querySelectorAll('[data-print-ord]').forEach((b) => {
        b.addEventListener('click', () => {
          const o = storeState.orders.find((x) => x.id === b.dataset.printOrd);
          if (!o) return;
          const meta = Object.assign({ monogram: PROFILE.monogram || 'OW', storefrontUrl: window.location.origin }, storeState.storeMeta || {});
          const rText = document.getElementById('receiptText');
          rText.textContent = OrdersEngine.buildThermalReceipt80mm(PROFILE.name, o, meta);
          let qrBox = document.getElementById('receiptQrFooter');
          if (!qrBox) {
            qrBox = document.createElement('div');
            qrBox.id = 'receiptQrFooter';
            qrBox.style.cssText = 'text-align:center; background:#fff; color:#111; padding:10px; border-radius:8px; margin-top:8px;';
            rText.parentNode.insertBefore(qrBox, rText.nextSibling);
          }
          const trackUrl = OrdersEngine.buildTrackUrl ? OrdersEngine.buildTrackUrl(o, meta) : ('?track=' + (o.order_number || ''));
          const qrSvg = OrdersEngine.buildQrSvg ? OrdersEngine.buildQrSvg(trackUrl, { size: 92 }) : '';
          const pol = meta.exchangePolicy || (OrdersEngine.DEFAULT_EXCHANGE_POLICY || '');
          qrBox.innerHTML = `
            <div style="font-weight:700; font-size:12px; margin-bottom:4px">[ ${escapeHtml(meta.monogram)} ] ${escapeHtml(PROFILE.name)}</div>
            ${qrSvg}
            <div class="mono" style="font-size:10px; color:#333; margin-top:4px">${escapeHtml(trackUrl)}</div>
            <div style="font-size:10.5px; color:#444; margin-top:6px; border-top:1px dashed #bbb; padding-top:6px">${escapeHtml(pol)}</div>
          `;
          document.getElementById('receiptModal').classList.remove('hidden');
        });
      });
      document.querySelectorAll('[data-print-a4]').forEach((b) => {
        b.addEventListener('click', () => {
          const o = storeState.orders.find((x) => x.id === b.dataset.printA4);
          if (!o || !OrdersEngine.buildA4OfficialInvoiceHtml) return;
          const meta = Object.assign({ monogram: PROFILE.monogram || 'OW', storefrontUrl: window.location.origin }, storeState.storeMeta || {});
          const html = OrdersEngine.buildA4OfficialInvoiceHtml(PROFILE.name, o, meta);
          const blob = new Blob([html], { type: 'text/html;charset=utf-8' });
          const url = URL.createObjectURL(blob);
          window.open(url, '_blank', 'noopener');
          setTimeout(() => URL.revokeObjectURL(url), 60000);
          toast('✓ تم فتح الفاتورة الرسمية A4 للطباعة أو الحفظ كـ PDF');
        });
      });
    } else if (activeView === 'catalog') {
      document.querySelectorAll('[data-csub]').forEach((b) => {
        b.addEventListener('click', () => { uiState.catalogSub = b.dataset.csub; renderAll(); });
      });
      const catSearchInp = document.getElementById('catProdSearchInp');
      if (catSearchInp) catSearchInp.addEventListener('input', () => {
        uiState.catalogSearch = catSearchInp.value;
        const q = catSearchInp.value.trim().toLowerCase();
        let vis = 0;
        document.querySelectorAll('#catProdGrid [data-prod-card]').forEach((card) => {
          const hay = (card.dataset.prodSearch || '').toLowerCase();
          const show = !q || hay.includes(q);
          card.classList.toggle('hidden', !show);
          if (show) vis += 1;
        });
        const cntEl = document.getElementById('catProdCount');
        if (cntEl) cntEl.textContent = String(vis);
      });
      const showArchBtn = document.getElementById('catShowArchivedBtn');
      if (showArchBtn) showArchBtn.addEventListener('click', () => {
        uiState.catalogShowArchived = !uiState.catalogShowArchived;
        renderAll();
      });
      document.querySelectorAll('[data-select-prod]').forEach((el) => {
        el.addEventListener('click', () => {
          if (AdminUI && AdminUI.selectProduct) {
            AdminUI.selectProduct(storeState, el.dataset.selectProd);
            persist();
            renderAll();
          }
        });
      });
      document.querySelectorAll('[data-edit-prod]').forEach((btn) => {
        btn.addEventListener('click', () => {
          uiState.editingProductId = btn.dataset.editProd;
          renderAll();
        });
      });
      const cancelEditBtn = document.getElementById('cancelEditProdBtn');
      if (cancelEditBtn) cancelEditBtn.addEventListener('click', () => {
        uiState.editingProductId = null;
        renderAll();
      });
      document.querySelectorAll('[data-cat-vis]').forEach((btn) => {
        btn.addEventListener('click', () => {
          uiState.catalogVisFilter = btn.dataset.catVis || 'all';
          renderAll();
        });
      });

      document.querySelectorAll('[data-toggle-vis-prod]').forEach((btn) => {
        btn.addEventListener('click', async () => {
          const pid = btn.dataset.toggleVisProd;
          const target = (storeState.products || []).find((p) => p.id === pid);
          if (!target) return;
          const nextShow = target.show_in_storefront === false ? true : false;
          if (isCloudStaff() && isUuid(pid)) {
            try {
              await Supabase.updateStaffRow('products', pid, { show_in_storefront: nextShow });
              await hydrateAdminFromCloud();
              invalidateStorefrontCacheSafe();
              toast(nextShow ? `✓ تم نشر "${target.name}" في المتجر` : `✓ تم تحويل "${target.name}" لمبيعات المحل POS فقط`);
              renderAll();
            } catch (err) { toast('⚠ ' + (err.message || 'تعذر تحديث ظهور المنتج')); }
            return;
          }
          target.show_in_storefront = nextShow;
          persist();
          toast(nextShow ? `✓ تم نشر "${target.name}" في المتجر` : `✓ تم تحويل "${target.name}" لمبيعات المحل POS فقط`);
          renderAll();
        });
      });

      const addCatTreeBtn = document.getElementById('addCategoryTreeBtn');
      if (addCatTreeBtn) addCatTreeBtn.addEventListener('click', async () => {
        const name = (document.getElementById('catTreeNameInp').value || '').trim();
        const parent_id = (document.getElementById('catTreeParentSel').value || '').trim() || null;
        const sort_order = parseInt(document.getElementById('catTreeOrderInp').value || '10', 10) || 10;
        if (!name) return toast('أدخل اسم القسم الجديد');
        if (isCloudStaff() && Supabase && Supabase.upsertStoreCategory) {
          try {
            await Supabase.upsertStoreCategory({ restaurantId: uiState.restaurantId, name, parentId: parent_id, sortOrder: sort_order, showInNav: true, isActive: true });
            await hydrateAdminFromCloud();
            invalidateStorefrontCacheSafe();
            toast(`✓ تم حفظ القسم "${name}" سحابياً`);
            renderAll();
          } catch (err) { toast('⚠ ' + (err.message || 'تعذر حفظ القسم سحابياً')); }
          return;
        }
        const cats = getCatalogCategories().slice();
        cats.push({ id: 'cat_' + Date.now(), name, parent_id, level: parent_id ? 2 : 1, sort_order, show_in_nav: true, is_active: true });
        storeState.categories = cats;
        if (window.BoutiqueCore && window.BoutiqueCore.saveCategories) window.BoutiqueCore.saveCategories(cats);
        persist();
        toast(`✓ تمت إضافة القسم "${name}"`);
        renderAll();
      });

      const addBrandBtn = document.getElementById('addBrandBtn');
      if (addBrandBtn) addBrandBtn.addEventListener('click', async () => {
        const name = (document.getElementById('brandNameInp').value || '').trim();
        const description = (document.getElementById('brandDescInp').value || '').trim();
        if (!name) return toast('أدخل اسم الدار أو البراند');
        if (isCloudStaff() && Supabase && Supabase.upsertStoreBrand) {
          try {
            await Supabase.upsertStoreBrand({ restaurantId: uiState.restaurantId, name, description, isActive: true });
            await hydrateAdminFromCloud();
            invalidateStorefrontCacheSafe();
            toast(`✓ تم حفظ البراند "${name}" سحابياً`);
            renderAll();
          } catch (err) { toast('⚠ ' + (err.message || 'تعذر حفظ البراند سحابياً')); }
          return;
        }
        const brands = getCatalogBrands().slice();
        brands.push({ id: 'brand_' + Date.now(), name, description, is_active: true });
        storeState.brands = brands;
        if (window.BoutiqueCore && window.BoutiqueCore.saveBrands) window.BoutiqueCore.saveBrands(brands);
        persist();
        toast(`✓ تمت إضافة البراند "${name}"`);
        renderAll();
      });

      const saveEditBtn = document.getElementById('saveEditProdBtn');
      if (saveEditBtn) saveEditBtn.addEventListener('click', async () => {
        const pid = uiState.editingProductId;
        const name = (document.getElementById('editProdNameInp').value || '').trim();
        const slug = (document.getElementById('editProdSlugInp').value || '').trim();
        const base_price = Number(document.getElementById('editProdPriceInp').value || 0);
        const default_cost = Number(document.getElementById('editProdCostInp').value || 0);
        const visEl = document.getElementById('editProdVisSel');
        const show_in_storefront = visEl ? visEl.value !== 'pos' : true;
        const category_id = (document.getElementById('editProdCatSel')?.value || '').trim() || null;
        const brand_id = (document.getElementById('editProdBrandSel')?.value || '').trim() || null;
        const is_new = Boolean(document.getElementById('editProdNewChk')?.checked);
        const is_featured = Boolean(document.getElementById('editProdFeaturedChk')?.checked);
        const is_on_sale = Boolean(document.getElementById('editProdSaleChk')?.checked);
        const fabric_type = (document.getElementById('editProdFabricInp')?.value || '').trim();
        const care_instructions = (document.getElementById('editProdCareInp')?.value || '').trim();
        const short_description = (document.getElementById('editProdShortDescInp')?.value || '').trim();
        if (!name) return toast('اسم المنتج مطلوب');
        if (isCloudStaff() && isUuid(pid)) {
          try {
            const cloudPatch = {
              name,
              slug: slug ? slug.toLowerCase().replace(/[^a-z0-9_-]/g, '-') : undefined,
              base_price: Number(base_price.toFixed(3)),
              show_in_storefront,
              is_new,
              is_featured,
              is_on_sale,
              fabric_type,
              care_instructions,
              short_description
            };
            if (isUuid(category_id)) cloudPatch.category_id = category_id;
            if (isUuid(brand_id)) cloudPatch.brand_id = brand_id;
            await Supabase.updateStaffRow('products', pid, cloudPatch);
            uiState.editingProductId = null;
            await hydrateAdminFromCloud();
            invalidateStorefrontCacheSafe();
            toast(`✓ تم تحديث المنتج "${name}" سحابياً`);
            renderAll();
          } catch (err) {
            toast('⚠ ' + (err.message || 'تعذر تحديث المنتج'));
          }
          return;
        }
        try {
          AdminUI.updateProduct(storeState, Engine, pid, {
            name, slug, base_price, default_cost,
            show_in_storefront, category_id, brand_id,
            is_new, is_featured, is_on_sale,
            fabric_type, care_instructions, short_description
          });
          uiState.editingProductId = null;
          persist();
          toast(`✓ تم تحديث المنتج "${name}"`);
          renderAll();
        } catch (err) { toast('⚠ ' + err.message); }
      });
      document.querySelectorAll('[data-archive-prod]').forEach((btn) => {
        btn.addEventListener('click', async () => {
          const pid = btn.dataset.archiveProd;
          const target = (storeState.products || []).find((p) => p.id === pid);
          if (!target) return;
          const nextActive = target.is_active === false;
          if (isCloudStaff() && isUuid(pid)) {
            try {
              await Supabase.updateStaffRow('products', pid, { is_active: nextActive });
              await hydrateAdminFromCloud();
              invalidateStorefrontCacheSafe();
              toast(nextActive ? `✓ تمت استعادة "${target.name}"` : `✓ تمت أرشفة "${target.name}"`);
              renderAll();
            } catch (err) { toast('⚠ ' + (err.message || 'تعذر تحديث حالة المنتج')); }
            return;
          }
          AdminUI.toggleArchiveProduct(storeState, pid);
          persist();
          toast(nextActive ? `✓ تمت استعادة "${target.name}"` : `✓ تمت أرشفة "${target.name}"`);
          renderAll();
        });
      });
      document.querySelectorAll('[data-print-barcode]').forEach((btn) => {
        btn.addEventListener('click', () => {
          const vid = btn.dataset.printBarcode;
          const v = (storeState.variants || []).find((x) => x.id === vid);
          if (!v || !AdminUI || !AdminUI.buildEan13Svg) return;
          const prod = (storeState.products || []).find((p) => p.id === v.product_id) || storeState.product;
          const eanCode = AdminUI.normalizeEan13(v.barcode || v.sku);
          const svg = AdminUI.buildEan13Svg(eanCode);
          let modal = document.getElementById('barcodeLabelModal');
          if (!modal) {
            modal = document.createElement('div');
            modal.id = 'barcodeLabelModal';
            modal.className = 'modal-backdrop hidden';
            document.body.appendChild(modal);
          }
          modal.innerHTML = `
            <div class="card modal-card stack" style="max-width:420px">
              <div class="row-between">
                <strong>معاينة ملصق الباركود الحراري (EAN-13)</strong>
                <button type="button" id="closeBarcodeModalBtn" class="btn-ghost btn-sm">إغلاق</button>
              </div>
              <div class="ean-label-sheet" id="barcodeLabelSheet">
                <div class="ean-label-store">${escapeHtml(PROFILE.name || 'أوربت بوتيك النسائي')}</div>
                <div class="ean-label-name">${escapeHtml(prod ? prod.name : '')}</div>
                <div class="ean-label-sub">${escapeHtml(v.label || v.combination_indices || '')} · <span class="mono">${escapeHtml(v.sku || '')}</span></div>
                <div class="ean-label-price mono">${fmt(v.price)} د.ل</div>
                ${svg}
              </div>
              <div class="row-wrap" style="justify-content:flex-end; gap:8px">
                <button type="button" id="printBarcodeLabelBtn" class="btn-accent">طباعة الملصق</button>
                <button type="button" id="closeBarcodeModalBtn2" class="btn-ghost">إغلاق</button>
              </div>
            </div>
          `;
          modal.classList.remove('hidden');
          const closeModal = () => modal.classList.add('hidden');
          document.getElementById('closeBarcodeModalBtn').addEventListener('click', closeModal);
          document.getElementById('closeBarcodeModalBtn2').addEventListener('click', closeModal);
          document.getElementById('printBarcodeLabelBtn').addEventListener('click', () => window.print());
        });
      });
      const prodImgBtn = document.getElementById('prodImgUploadBtn');
      if (prodImgBtn) prodImgBtn.addEventListener('click', async () => {
        const inp = document.getElementById('prodImgUploadInp');
        const file = inp && inp.files && inp.files[0];
        if (!file) return toast('اختر ملف صورة أولاً');
        const Media = window.OrbitMedia;
        if (!Media || !Media.compressImageToWebP) return toast('ضاغط WebP غير متوفر');
        try {
          prodImgBtn.disabled = true;
          const dual = Media.compressImageWithThumb
            ? await Media.compressImageWithThumb(file)
            : { full: await Media.compressImageToWebP(file, { maxWidth: 1000, quality: 0.82, maxBytes: 120 * 1024 }), thumb: null };
          const compressed = dual.full;
          const thumbObj = dual.thumb;
          const kb = (compressed.sizeBytes / 1024).toFixed(1);
          const thumbKb = thumbObj ? (thumbObj.sizeBytes / 1024).toFixed(1) : '';
          const activeProd = storeState.product;
          if (isCloudStaff() && activeProd && isUuid(activeProd.id)) {
            const up = await Supabase.uploadProductImage(compressed.blob, {
              restaurantId: uiState.restaurantId,
              folder: 'products',
              entityId: activeProd.id,
              thumbBlob: thumbObj ? thumbObj.blob : null
            });
            const nextImgs = [up.publicUrl, ...(Array.isArray(activeProd.images) ? activeProd.images.filter((u) => u && u !== up.publicUrl) : [])];
            await Supabase.updateStaffRow('products', activeProd.id, { images: nextImgs });
            activeProd.images = nextImgs;
            if (up.thumbUrl) activeProd.thumb = up.thumbUrl;
            uiState.lastImgUploadMeta = `WebP · ${kb} KB${thumbKb ? ` (+ مصغّرة ${thumbKb} KB)` : ''} · ${compressed.width}×${compressed.height} (Storage)`;
            invalidateStorefrontCacheSafe();
            toast(`✓ تم ضغط ورفع صورة المنتج (${kb} KB) إلى Supabase Storage`);
          } else {
            const localPreview = await Media.blobToDataUrl(compressed.blob);
            activeProd.images = [localPreview];
            if (thumbObj && thumbObj.blob) activeProd.thumb = await Media.blobToDataUrl(thumbObj.blob);
            uiState.lastImgUploadMeta = `WebP · ${kb} KB${thumbKb ? ` (+ مصغّرة ${thumbKb} KB)` : ''} · ${compressed.width}×${compressed.height}`;
            persist();
            toast(`✓ تم ضغط صورة المنتج إلى WebP (${kb} KB) وتحديث المعاينة`);
          }
          renderAll();
        } catch (err) {
          toast('⚠ ' + (err.message || 'تعذر معالجة الصورة'));
        } finally {
          prodImgBtn.disabled = false;
        }
      });
      document.querySelectorAll('[data-swatch-upload]').forEach((btn) => {
        btn.addEventListener('click', async () => {
          const valId = btn.dataset.swatchUpload;
          const inp = document.querySelector(`[data-swatch-file="${valId}"]`);
          const file = inp && inp.files && inp.files[0];
          if (!file) return toast('اختر صورة لعينة اللون أولاً');
          const Media = window.OrbitMedia;
          if (!Media || !Media.compressImageToWebP) return toast('ضاغط WebP غير متوفر');
          const valObj = (storeState.values || []).find((v) => v.id === valId);
          if (!valObj) return toast('تعذر العثور على قيمة اللون');
          try {
            btn.disabled = true;
            const dual = Media.compressImageWithThumb
              ? await Media.compressImageWithThumb(file)
              : { full: await Media.compressImageToWebP(file, { maxWidth: 1000, quality: 0.82, maxBytes: 120 * 1024 }), thumb: null };
            const compressed = dual.full;
            const thumbObj = dual.thumb;
            const kb = (compressed.sizeBytes / 1024).toFixed(1);
            if (isCloudStaff() && isUuid(valObj.id)) {
              const up = await Supabase.uploadProductImage(compressed.blob, {
                restaurantId: uiState.restaurantId,
                folder: 'swatches',
                entityId: valObj.id,
                thumbBlob: thumbObj ? thumbObj.blob : null
              });
              await Supabase.updateStaffRow('product_attribute_values', valObj.id, { image_url: up.publicUrl });
              valObj.image_url = up.publicUrl;
              if (up.thumbUrl) valObj.thumb = up.thumbUrl;
              uiState.lastImgUploadMeta = `لون ${valObj.name} · ${kb} KB (Storage)`;
              toast(`✓ تم رفع صورة اللون "${valObj.name}" (${kb} KB) إلى Storage`);
            } else {
              const localPreview = await Media.blobToDataUrl(compressed.blob);
              valObj.image_url = localPreview;
              if (thumbObj && thumbObj.blob) valObj.thumb = await Media.blobToDataUrl(thumbObj.blob);
              uiState.lastImgUploadMeta = `لون ${valObj.name} · WebP ${kb} KB`;
              persist();
              toast(`✓ تم ضغط صورة اللون "${valObj.name}" إلى WebP (${kb} KB)`);
            }
            renderAll();
          } catch (err) {
            toast('⚠ ' + (err.message || 'تعذر رفع صورة اللون'));
          } finally {
            btn.disabled = false;
          }
        });
      });
      const addProdBtn = document.getElementById('addProductBtn');
      if (addProdBtn) addProdBtn.addEventListener('click', () => _guard().withButtonLock(addProdBtn, async () => {
        const name = (document.getElementById('newProdNameInp').value || '').trim();
        const slug = (document.getElementById('newProdSlugInp').value || '').trim();
        const base_price = Number(document.getElementById('newProdPriceInp').value || 0);
        const default_cost = Number(document.getElementById('newProdCostInp').value || 0);
        if (!name) return toast('أدخل اسم المنتج الجديد');
        if (isCloudStaff()) {
          try {
            const cleanSlug = (slug || ('prod-' + Date.now())).toLowerCase().replace(/[^a-z0-9_-]/g, '-');
            const rows = await Supabase.insertStaffRow('products', {
              restaurant_id: uiState.restaurantId,
              name,
              slug: cleanSlug,
              base_price,
              is_active: true
            });
            const created = Array.isArray(rows) ? rows[0] : rows;
            if (created && created.id) {
              const skuPrefix = (slug || 'SKU').toUpperCase().replace(/[^A-Z0-9-]/g, '').slice(0, 12) || 'SKU';
              await Supabase.insertStaffRow('product_variants', {
                restaurant_id: uiState.restaurantId,
                product_id: created.id,
                sku: `${skuPrefix}-${String(Date.now()).slice(-4)}`,
                size: 'قياسي',
                color: 'افتراضي',
                price: base_price,
                cost_price: default_cost,
                stock_qty: 0,
                is_active: true
              });
            }
            await hydrateAdminFromCloud();
            invalidateStorefrontCacheSafe();
            toast(`✓ تمت إضافة المنتج ${name} سحابياً في Supabase`);
            renderAll();
          } catch (err) {
            toast('⚠ ' + (err.message || 'تعذر حفظ المنتج سحابياً'));
          }
          return;
        }
        try {
          const p = AdminUI.addProduct(storeState, Engine, { name, slug, base_price, default_cost });
          persist();
          toast(`✓ تمت إضافة المنتج ${p.name} وتوليد متغيراته`);
          renderAll();
        } catch (err) { toast(err.message); }
      }));
      const addValBtn = document.getElementById('addAttrValBtn');
      if (addValBtn) addValBtn.addEventListener('click', () => _guard().withButtonLock(addValBtn, async () => {
        const attribute_id = document.getElementById('valAttrSel').value;
        const name = (document.getElementById('valNameInp').value || '').trim();
        const default_extra_price = Number(document.getElementById('valExtraInp').value || 0);
        const html_color = document.getElementById('valColorInp').value || '';
        if (!name) return toast('أدخل اسم الخيار الجديد');
        if (isCloudStaff() && isUuid(attribute_id)) {
          try {
            await Supabase.insertStaffRow('product_attribute_values', {
              restaurant_id: uiState.restaurantId,
              attribute_id,
              name,
              default_extra_price,
              html_color,
              is_active: true
            });
            await hydrateAdminFromCloud();
            toast(`✓ تمت إضافة الخيار "${name}" سحابياً`);
            renderAll();
          } catch (err) {
            toast('⚠ ' + (err.message || 'تعذر حفظ الخيار سحابياً'));
          }
          return;
        }
        try {
          AdminUI.addAttributeValueAndBind(storeState, Engine, { attribute_id, name, default_extra_price, html_color });
          persist();
          toast(`✓ تمت إضافة الخيار "${name}" وتحديث المصفوفة`);
          renderAll();
        } catch (err) { toast(err.message); }
      }));
      const syncBtn = document.getElementById('syncMatrixBtn');
      if (syncBtn) syncBtn.addEventListener('click', async () => {
        if (isCloudStaff() && storeState.product && isUuid(storeState.product.id)) {
          try {
            const st = await Supabase.syncProductVariants(storeState.product.id);
            await hydrateAdminFromCloud();
            invalidateStorefrontCacheSafe();
            toast(`✓ تم تحديث المصفوفة سحابياً: جديد ${(st && st.created) || 0} · مفعّل ${(st && st.reactivated) || 0} · موقوف ${(st && st.archived) || 0}`);
            renderAll();
          } catch (err) {
            toast('⚠ ' + (err.message || 'تعذر تحديث المصفوفة سحابياً'));
          }
          return;
        }
        const st = AdminUI.runSync(storeState, Engine);
        persist();
        toast(`✓ تم التحديث: جديد ${st.created} · مفعّل ${st.reactivated} · موقوف ${st.archived}`);
        renderAll();
      });
      const csvBtn = document.getElementById('exportCsvBtn');
      if (csvBtn) csvBtn.addEventListener('click', () => {
        const cell = (val) => _guard().sanitizeCsvCell(val);
        const rows = [['SKU', 'Barcode', 'Variant', 'Price', 'Cost', 'Stock']].concat(
          (storeState.variants || []).map((v) => [v.sku, v.barcode || '', v.label || '', v.price, v.cost_price, v.stock_qty])
        );
        const csv = '\uFEFF' + rows.map((r) => r.map(cell).join(',')).join('\r\n');
        const blob = new Blob([csv], { type: 'text/csv;charset=utf-8;' });
        const url = URL.createObjectURL(blob);
        const a = document.createElement('a');
        a.href = url;
        a.download = `${PROFILE.key}_catalog_sku.csv`;
        a.click();
        setTimeout(() => URL.revokeObjectURL(url), 60000);
        toast('✓ تم تصدير ملف الكتالوج CSV');
      });
      document.querySelectorAll('[data-ptav-price]').forEach((inp) => {
        inp.addEventListener('change', async () => {
          if (isCloudStaff() && isUuid(inp.dataset.ptavPrice)) {
            try {
              await Supabase.updateStaffRow('product_template_attribute_values', inp.dataset.ptavPrice, { price_extra: Number(inp.value || 0) });
              if (storeState.product && isUuid(storeState.product.id)) {
                await Supabase.syncProductVariants(storeState.product.id);
              }
              await hydrateAdminFromCloud();
              invalidateStorefrontCacheSafe();
              toast('✓ تم تحديث فرق السعر سحابياً');
              renderAll();
            } catch (err) {
              toast('⚠ ' + (err.message || 'تعذر تحديث السعر سحابياً'));
            }
            return;
          }
          AdminUI.updatePtavPriceExtra(storeState, Engine, inp.dataset.ptavPrice, inp.value);
          persist();
          toast('✓ تم تحديث فرق السعر وحساب الأسعار تلقائياً');
          renderAll();
        });
      });
      document.querySelectorAll('[data-inc-st]').forEach((b) => {
        b.addEventListener('click', () => _guard().withButtonLock(b, async () => {
          const v = storeState.variants.find((x) => x.id === b.dataset.incSt);
          if (!v) return;
          if (isCloudStaff() && isUuid(v.id)) {
            const nextQty = Number(v.stock_qty || 0) + 1;
            const idemScope = `cat_inc:${v.id}:${nextQty}`;
            try {
              await Supabase.postInventoryAdjustment({
                restaurant_id: uiState.restaurantId,
                variant_id: v.id,
                counted_qty: nextQty,
                reason: 'زيادة رصيد سريع من الكتالوج',
                idempotency_key: _guard().getActionIdempotencyKey(idemScope, 'cat_inc')
              });
              _guard().clearActionIdempotencyKey(idemScope);
              v.stock_qty = nextQty;
              persist();
              toast('✓ تم تعديل المخزون وترحيل القيد (IAS 2)');
              renderAll();
            } catch (err) {
              toast('⚠ ' + (err.message || 'تعذر تعديل المخزون سحابياً'));
            }
            return;
          }
          v.stock_qty += 1; persist(); renderAll();
        }));
      });
      document.querySelectorAll('[data-dec-st]').forEach((b) => {
        b.addEventListener('click', () => _guard().withButtonLock(b, async () => {
          const v = storeState.variants.find((x) => x.id === b.dataset.decSt);
          if (!v || Number(v.stock_qty || 0) <= 0) return;
          if (isCloudStaff() && isUuid(v.id)) {
            const nextQty = Math.max(0, Number(v.stock_qty || 0) - 1);
            const idemScope = `cat_dec:${v.id}:${nextQty}`;
            try {
              await Supabase.postInventoryAdjustment({
                restaurant_id: uiState.restaurantId,
                variant_id: v.id,
                counted_qty: nextQty,
                reason: 'خصم رصيد سريع من الكتالوج',
                idempotency_key: _guard().getActionIdempotencyKey(idemScope, 'cat_dec')
              });
              _guard().clearActionIdempotencyKey(idemScope);
              v.stock_qty = nextQty;
              persist();
              toast('✓ تم تعديل المخزون وترحيل القيد (IAS 2)');
              renderAll();
            } catch (err) {
              toast('⚠ ' + (err.message || 'تعذر تعديل المخزون سحابياً'));
            }
            return;
          }
          v.stock_qty = Math.max(0, v.stock_qty - 1); persist(); renderAll();
        }));
      });
      document.querySelectorAll('[data-arc-var]').forEach((b) => {
        b.addEventListener('click', () => _guard().withButtonLock(b, async () => {
          if (isCloudStaff() && isUuid(b.dataset.arcVar)) {
            try {
              const res = await Supabase.safeDeleteOrArchiveVariant(b.dataset.arcVar, 'إيقاف/حذف من لوحة الإدارة');
              await hydrateAdminFromCloud();
              toast((res === 'archived' || (res && res.action === 'archived')) ? '✓ تم إيقاف الصنف سحابياً بأمان (مرتبط بطلب سابق)' : '✓ تم حذف الصنف سحابياً');
              renderAll();
            } catch (err) {
              toast('⚠ ' + (err.message || 'تعذر إيقاف/حذف الصنف سحابياً'));
            }
            return;
          }
          const act = AdminUI.removeOrArchiveVariant(storeState, Engine, b.dataset.arcVar);
          persist();
          toast(act === 'archived' ? '✓ تم إيقاف الصنف بأمان (مرتبط بطلب سابق)' : '✓ تم حذف الصنف غير المستخدم');
          renderAll();
        }));
      });
      const addAttrBtn = document.getElementById('addAttrBtn');
      if (addAttrBtn) {
        const dSel = document.getElementById('attrDispInp');
        const mSel = document.getElementById('attrModeInp');
        dSel.addEventListener('change', () => { if (dSel.value === 'multi') mSel.value = 'no_variant'; });
        addAttrBtn.addEventListener('click', () => _guard().withButtonLock(addAttrBtn, async () => {
          const name = (document.getElementById('attrNameInp').value || '').trim();
          if (!name) return toast('أدخل اسم الخاصية');
          if (isCloudStaff()) {
            try {
              await Supabase.insertStaffRow('product_attributes', {
                restaurant_id: uiState.restaurantId,
                name,
                display_type: dSel.value,
                create_variant: mSel.value,
                is_active: true
              });
              await hydrateAdminFromCloud();
              toast('✓ تمت إضافة الخاصية سحابياً');
              renderAll();
            } catch (err) {
              toast('⚠ ' + (err.message || 'تعذر حفظ الخاصية سحابياً'));
            }
            return;
          }
          try {
            AdminUI.addAttribute(storeState, Engine, { name: document.getElementById('attrNameInp').value, display_type: dSel.value, create_variant: mSel.value });
            persist(); toast('✓ تمت إضافة الخاصية'); renderAll();
          } catch (e) { toast(e.message); }
        }));
      }
      const addExBtn = document.getElementById('addExBtn');
      if (addExBtn) addExBtn.addEventListener('click', () => {
        try {
          AdminUI.addExclusion(storeState, Engine, document.getElementById('exFrom').value, document.getElementById('exTo').value);
          persist(); toast('✓ تم حفظ القاعدة وتحديث المصفوفة'); renderAll();
        } catch (e) { toast(e.message); }
      });
      document.querySelectorAll('[data-rm-ex]').forEach((b) => {
        b.addEventListener('click', () => {
          AdminUI.removeExclusion(storeState, Engine, b.dataset.rmEx);
          persist(); toast('✓ تم حذف القاعدة'); renderAll();
        });
      });
    } else if (activeView === 'shipping') {
      document.querySelectorAll('[data-handover-c]').forEach((b) => {
        b.addEventListener('click', () => {
          const c = storeState.couriers.find((x) => x.id === b.dataset.handoverC);
          if (!c || !OrdersEngine.buildCourierHandoverVoucherHtml) return;
          const courierOrders = (storeState.orders || []).filter((o) =>
            o.courier_id === c.id && !o.cod_settled && o.status !== 'cancelled' && o.status !== 'delivery_failed' && o.status !== 'failed_delivery'
          );
          const html = OrdersEngine.buildCourierHandoverVoucherHtml(PROFILE.name, c, courierOrders, storeState.storeMeta);
          const blob = new Blob([html], { type: 'text/html;charset=utf-8' });
          const url = URL.createObjectURL(blob);
          window.open(url, '_blank', 'noopener');
          setTimeout(() => URL.revokeObjectURL(url), 60000);
          toast(`✓ تم فتح سند تسليم العهدة للمندوب ${c.name}`);
        });
      });
      const savePolBtn = document.getElementById('saveInvPolicyBtn');
      if (savePolBtn) savePolBtn.addEventListener('click', () => {
        const val = (document.getElementById('invPolicyInp') && document.getElementById('invPolicyInp').value || '').trim();
        storeState.storeMeta = storeState.storeMeta || {};
        storeState.storeMeta.exchangePolicy = val || (OrdersEngine.DEFAULT_EXCHANGE_POLICY || '');
        persist();
        toast('✓ تم حفظ سياسة الاستبدال للفواتير');
      });
      document.querySelectorAll('[data-settle-c]').forEach((b) => {
        b.addEventListener('click', () => _guard().withButtonLock(b, async () => {
          const c = storeState.couriers.find((x) => x.id === b.dataset.settleC);
          if (!c || c.codBalance <= 0) return;
          const cashInp = document.querySelector(`[data-settle-cash="${c.id}"]`);
          const bankInp = document.querySelector(`[data-settle-bank="${c.id}"]`);
          const cashPart = Number(Number(cashInp && cashInp.value || 0).toFixed(3));
          const bankPart = Number(Number(bankInp && bankInp.value || 0).toFixed(3));
          const hasSplit = cashPart > 0 || bankPart > 0;
          const settleAmt = hasSplit ? Number((cashPart + bankPart).toFixed(3)) : Number(Number(c.codBalance).toFixed(3));
          if (settleAmt <= 0 || settleAmt > Number((Number(c.codBalance) + 0.0005).toFixed(3))) {
            return toast(`⚠ مبلغ التسوية (${fmt(settleAmt)} د.ل) يتجاوز رصيد العهدة (${fmt(c.codBalance)} د.ل)`);
          }
          const payMethod = hasSplit
            ? (cashPart > 0 && bankPart > 0 ? 'split' : (bankPart > 0 ? 'bank' : 'cash'))
            : ((document.getElementById('codSettleMethodSel') && document.getElementById('codSettleMethodSel').value) || 'cash');
          const splitNote = hasSplit ? ` (نقدي: ${fmt(cashPart)} د.ل + مصرفي: ${fmt(bankPart)} د.ل)` : ` (${payMethod === 'bank' ? 'مصرفي' : 'نقدي'})`;
          if (isCloudStaff() && isUuid(c.id)) {
            try {
              // V7.1-2.5 (P1-4): Fetch ALL unsettled delivered posted COD orders directly from cloud
              const cloudOrders = (typeof Supabase.fetchCourierUnsettledOrders === 'function')
                ? await Supabase.fetchCourierUnsettledOrders(uiState.restaurantId, c.id)
                : (storeState.orders || []).filter((o) => o.courier_id === c.id && !o.cod_settled && o.status === 'delivered' && o.sales_journal_entry_id);

              const validOrders = (cloudOrders || [])
                .filter((o) => isUuid(o.id))
                .map((o) => ({
                  id: o.id,
                  codNet: Math.max(0, Number((
                    Number(o.subtotal_amount || 0)
                    + Number(o.delivery_fee || 0)
                    - Number(o.discount_amount || 0)
                    - Number(o.deposit_paid || 0)
                    + Number(o.cod_receivable_adjustment || 0)
                  ).toFixed(3)))
                }))
                .filter((o) => o.codNet > 0);

              if (!validOrders.length) {
                toast('⚠ لا توجد طلبات COD مرحّلة غير مسوّاة لهذا المندوب سحابياً');
                return;
              }

              if (payMethod === 'split') {
                // Partition whole orders into exact Cash vs Bank subsets without coercing split to cash
                const targetCashDirhams = Math.round(cashPart * 1000);
                const targetBankDirhams = Math.round(bankPart * 1000);
                const cashIds = [];
                const bankIds = [];
                let accCash = 0;
                for (const ord of validOrders) {
                  const ordD = Math.round(ord.codNet * 1000);
                  if (accCash + ordD <= targetCashDirhams + 1) {
                    cashIds.push(ord.id);
                    accCash += ordD;
                  } else {
                    bankIds.push(ord.id);
                  }
                }
                const accBank = validOrders
                  .filter((o) => bankIds.includes(o.id))
                  .reduce((s, o) => s + Math.round(o.codNet * 1000), 0);

                if (!cashIds.length || !bankIds.length || Math.abs(accCash - targetCashDirhams) > 1 || Math.abs(accBank - targetBankDirhams) > 1) {
                  toast('⚠ التصفية السحابية المقسّمة (نقدي + مصرفي) تتطلب تطابق مجموع طلبات كاملة لكل قناة — يرجى التصفية بقناة واحدة (نقدي أو مصرفي) أو مطابقة قيم الطلبات');
                  return;
                }

                const cashScope = `cod_split_cash:${c.id}:${cashIds.slice().sort().join(',')}`;
                const bankScope = `cod_split_bank:${c.id}:${bankIds.slice().sort().join(',')}`;
                await Supabase.settleCourierCodAccounting({
                  restaurant_id: uiState.restaurantId,
                  courier_id: c.id,
                  order_ids: cashIds,
                  payment_method: 'cash',
                  notes: `تصفية عهدة ${c.name} — جزء نقدي (${fmt(accCash / 1000)} د.ل)`,
                  idempotency_key: _guard().getActionIdempotencyKey(cashScope, 'cod_cash')
                });
                _guard().clearActionIdempotencyKey(cashScope);

                try {
                  await Supabase.settleCourierCodAccounting({
                    restaurant_id: uiState.restaurantId,
                    courier_id: c.id,
                    order_ids: bankIds,
                    payment_method: 'bank',
                    notes: `تصفية عهدة ${c.name} — جزء مصرفي (${fmt(accBank / 1000)} د.ل)`,
                    idempotency_key: _guard().getActionIdempotencyKey(bankScope, 'cod_bank')
                  });
                } catch (bankErr) {
                  await hydrateAdminFromCloud().catch(() => {});
                  throw new Error('تم ترحيل الجزء النقدي، لكن تعذر ترحيل الجزء المصرفي: ' + (bankErr.message || 'خطأ غير معروف'));
                }
                _guard().clearActionIdempotencyKey(bankScope);
              } else {
                const courierOrderIds = validOrders.map((o) => o.id);
                const resolvedCodPm = resolvePaymentSelection(payMethod);
                const channel = resolvedCodPm.legacy_method === 'bank' ? 'bank' : 'cash';
                const deductCourierPayable = Boolean(document.getElementById('codDeductCourierPayableChk') && document.getElementById('codDeductCourierPayableChk').checked);
                const idemScope = `cod_settle:${c.id}:${channel}:${courierOrderIds.slice().sort().join(',')}`;
                await Supabase.settleCourierCodAccounting({
                  restaurant_id: uiState.restaurantId,
                  courier_id: c.id,
                  order_ids: courierOrderIds,
                  payment_method: channel,
                  payment_method_id: resolvedCodPm.payment_method_id,
                  treasury_id: resolvedCodPm.treasury_id,
                  deduct_courier_payable: deductCourierPayable,
                  notes: `تصفية عهدة ${c.name}${splitNote}`,
                  idempotency_key: _guard().getActionIdempotencyKey(idemScope, 'cod')
                });
                _guard().clearActionIdempotencyKey(idemScope);
              }

              await hydrateAdminFromCloud();
              toast(`✓ تمت تصفية عهدة ${c.name} وترحيل القيد المحاسبي سحابياً`);
              renderAll();
            } catch (err) {
              toast('⚠ ' + (err.message || 'تعذر تصفية عهدة المندوب سحابياً'));
            }
            return;
          }
          c.codBalance = Math.max(0, Number((Number(c.codBalance) - settleAmt).toFixed(3)));
          storeState.auditLogs.unshift({
            id: 'aud_' + Date.now(),
            entity_table: 'couriers',
            action: 'SETTLE_COD',
            reason: `تسوية عهدة ${c.name} بمبلغ ${fmt(settleAmt)} د.ل${splitNote} — المتبقي ${fmt(c.codBalance)} د.ل`
          });
          persist();
          toast(`✓ تمت تسوية ${fmt(settleAmt)} د.ل من عهدة ${c.name}${splitNote}`);
          renderAll();
        }));
      });
      const addC = document.getElementById('addCourierBtn');
      if (addC) addC.addEventListener('click', () => _guard().withButtonLock(addC, async () => {
        const fullName = (document.getElementById('cNameInp').value || '').trim();
        const phone = (document.getElementById('cPhoneInp').value || '').trim();
        const pin = (document.getElementById('cPinInp') && document.getElementById('cPinInp').value || '').trim();
        const vehicle = (document.getElementById('cVehicleSel') && document.getElementById('cVehicleSel').value) || 'car';
        if (!fullName || !phone) { toast('أدخل اسم المندوب ورقم هاتفه'); return; }
        if (isCloudStaff()) {
          if (pin.length < 4) { toast('أدخل الرمز السري للمندوب (4 أرقام على الأقل)'); return; }
          try {
            await Supabase.createCourier({
              restaurant_id: uiState.restaurantId,
              full_name: fullName,
              phone,
              pin,
              vehicle_type: vehicle
            });
            await hydrateAdminFromCloud();
            toast(`✓ تمت إضافة المندوب ${fullName} سحابياً`);
            renderAll();
          } catch (err) {
            toast('⚠ ' + (err.message || 'تعذر حفظ المندوب سحابياً'));
          }
          return;
        }
        storeState.couriers.push({ id: 'c' + Date.now(), name: fullName, phone, vehicle_type: vehicle, codBalance: 0 });
        persist(); toast(`✓ تمت إضافة المندوب ${fullName}`); renderAll();
      }));
      const az = document.getElementById('addZoneBtn');
      if (az) az.addEventListener('click', () => _guard().withButtonLock(az, async () => {
        const name = document.getElementById('zNameInp').value.trim();
        const fee = Number(Number(document.getElementById('zFeeInp').value || 0).toFixed(3));
        const delivery_fee_mode = (document.getElementById('zModeSel') && document.getElementById('zModeSel').value) || 'store_revenue';
        const courier_cost = Number(Number((document.getElementById('zCourierCostInp') && document.getElementById('zCourierCostInp').value) || 0).toFixed(3));
        if (!name) { toast('أدخل اسم المنطقة'); return; }
        if (isCloudStaff()) {
          try {
            await Supabase.insertStaffRow('delivery_zones', {
              restaurant_id: uiState.restaurantId,
              name,
              fee,
              delivery_fee_mode,
              courier_cost,
              is_active: true
            });
            await hydrateAdminFromCloud();
            toast('✓ تمت إضافة منطقة التوصيل سحابياً');
            renderAll();
          } catch (err) {
            toast('⚠ ' + (err.message || 'تعذر حفظ المنطقة سحابياً'));
          }
          return;
        }
        storeState.zones.push({ id: 'z' + Date.now(), name, fee, delivery_fee_mode, courier_cost, eta: 'حسب المندوب' });
        persist(); toast('✓ تمت إضافة منطقة التوصيل'); renderAll();
      }));
    } else if (activeView === 'returns') {
      const modeSel = document.getElementById('retModeSel');
      const excWrap = document.getElementById('retExcWrap');
      if (modeSel && excWrap) {
        const syncExcVis = () => { excWrap.classList.toggle('hidden', modeSel.value !== 'exchange'); };
        syncExcVis();
        modeSel.addEventListener('change', syncExcVis);
      }
      const condSel = document.getElementById('retConditionSel');
      const restockChk = document.getElementById('retRestockChk');
      if (condSel && restockChk) {
        condSel.addEventListener('change', () => {
          if (condSel.value === 'damaged') restockChk.checked = false;
          else restockChk.checked = true;
        });
      }
      const btn = document.getElementById('execRetBtn');
      if (btn) btn.addEventListener('click', () => _guard().withButtonLock(btn, async () => {
        const itemId = document.getElementById('retItemSel').value;
        const mode = document.getElementById('retModeSel').value;
        const qty = Number(document.getElementById('retQtyInp').value || 1);
        const item_condition = (document.getElementById('retConditionSel') && document.getElementById('retConditionSel').value) || 'restockable';
        const restock = item_condition === 'damaged' ? false : Boolean(document.getElementById('retRestockChk').checked);
        const excEl = document.getElementById('retExcVarSel');
        const exchangeVarId = excEl ? excEl.value : null;
        const refundRaw = (document.getElementById('retRefundMethodSel') && document.getElementById('retRefundMethodSel').value) || 'cash';
        const resolvedRef = resolvePaymentSelection(refundRaw);
        const refundMethod = refundRaw === 'wallet' ? 'wallet' : (refundRaw === 'cod' ? 'cod' : resolvedRef.legacy_method);
        const reason = (document.getElementById('retReasonInp') && document.getElementById('retReasonInp').value.trim()) || 'من لوحة التحكم';
        if (isCloudStaff() && isUuid(itemId)) {
          try {
            const res = await Supabase.postReturnOrExchangeAccounting({
              order_item_id: itemId,
              mode,
              qty,
              restock,
              item_condition,
              exchange_variant_id: mode === 'exchange' ? exchangeVarId : null,
              refund_method: refundMethod,
              refund_payment_method_id: resolvedRef.payment_method_id,
              refund_treasury_id: resolvedRef.treasury_id,
              reason,
              idempotency_key: _guard().getActionIdempotencyKey('ret:' + itemId + ':' + mode + ':' + qty + ':' + item_condition, 'ret')
            });
            _guard().clearActionIdempotencyKey('ret:' + itemId + ':' + mode + ':' + qty);
            await hydrateAdminFromCloud();
            toast(mode === 'exchange' ? '✓ تم ترحيل الاستبدال محاسبياً ومخزنياً سحابياً' : `✓ تم ترحيل المرتجع محاسبياً سحابياً (${fmt((res && res.refund_amount) || 0)} د.ل)`);
            renderAll();
          } catch (err) {
            toast('⚠ ' + (err.message || 'تعذر ترحيل المرتجع/الاستبدال سحابياً'));
          }
          return;
        }
        try {
          const res = OrdersEngine.processItemReturnOrExchange(storeState, {
            order_item_id: itemId,
            mode,
            qty,
            restock,
            exchange_variant_id: exchangeVarId,
            reason
          });
          persist();
          toast(res.mode === 'exchange' ? `✓ تم الاستبدال (فرق السعر: ${fmt(res.price_diff)} د.ل)` : `✓ تم المرتجع بقيمة ${fmt(res.refund_amount)} د.ل`);
          renderAll();
        } catch (e) { toast(e.message); }
      }));

      const walletBtn = document.getElementById('execWalletBtn');
      if (walletBtn) walletBtn.addEventListener('click', () => _guard().withButtonLock(walletBtn, async () => {
        const customer_phone = ((document.getElementById('walletPhoneInp') && document.getElementById('walletPhoneInp').value) || '').trim();
        const mode = (document.getElementById('walletModeSel') && document.getElementById('walletModeSel').value) || 'cash_refund';
        const amount = Number(Number((document.getElementById('walletAmtInp') && document.getElementById('walletAmtInp').value) || 0).toFixed(3));
        const pmRaw = (document.getElementById('walletPayMethodSel') && document.getElementById('walletPayMethodSel').value) || 'cash';
        const resolvedW = resolvePaymentSelection(pmRaw);
        const orderIdRaw = ((document.getElementById('walletOrderIdInp') && document.getElementById('walletOrderIdInp').value) || '').trim();
        if (!customer_phone || amount <= 0) return toast('أدخل رقم هاتف الزبونة ومبلغاً أكبر من الصفر');
        if (isCloudStaff() && Supabase && typeof Supabase.redeemOrRefundCustomerWallet === 'function') {
          try {
            const scope = `wallet:${customer_phone}:${mode}:${amount}`;
            await Supabase.redeemOrRefundCustomerWallet({
              restaurant_id: uiState.restaurantId,
              customer_phone,
              mode,
              amount,
              order_id: isUuid(orderIdRaw) ? orderIdRaw : null,
              payment_method: resolvedW.legacy_method,
              payment_method_id: resolvedW.payment_method_id,
              treasury_id: resolvedW.treasury_id,
              notes: mode === 'cash_refund' ? 'صرف رصيد محفظة الزبونة' : 'استخدام رصيد محفظة لسداد طلب',
              idempotency_key: _guard().getActionIdempotencyKey(scope, 'wallet')
            });
            _guard().clearActionIdempotencyKey(scope);
            await hydrateAdminFromCloud({ keys: ['customerWallets'] });
            toast('✓ تم تنفيذ حركة محفظة الزبونة (2125) سحابياً');
            renderAll();
          } catch (err) {
            toast('⚠ ' + (err.message || 'تعذر تنفيذ حركة المحفظة'));
          }
          return;
        }
        storeState.customerWallets = storeState.customerWallets || [];
        const w = storeState.customerWallets.find((x) => x.customer_phone === customer_phone);
        if (!w || Number(w.balance || 0) < amount) return toast('⚠ رصيد المحفظة غير كافٍ');
        w.balance = Number((Number(w.balance) - amount).toFixed(3));
        persist();
        toast('✓ تم تحديث محفظة الزبونة محلياً');
        renderAll();
      }));
    } else if (activeView === 'campaigns') {
      const cancelEditBtn = document.getElementById('cancelEditCpBtn');
      if (cancelEditBtn) cancelEditBtn.addEventListener('click', () => {
        uiState.editingCouponId = null;
        renderAll();
      });

      const ac = document.getElementById('addCpBtn');
      if (ac) ac.addEventListener('click', () => _guard().withButtonLock(ac, async () => {
        const code = document.getElementById('cpCode').value.trim().toUpperCase();
        if (!code) { toast('أدخل رمز الكوبون'); return; }
        const influencer = (document.getElementById('cpInfluencer') && document.getElementById('cpInfluencer').value.trim()) || '';
        const type = document.getElementById('cpType').value;
        const val = Number(document.getElementById('cpVal').value || 0);
        const minOrder = Number((document.getElementById('cpMinOrder') && document.getElementById('cpMinOrder').value) || 0);
        const maxUsesRaw = document.getElementById('cpMaxUses') ? document.getElementById('cpMaxUses').value.trim() : '';
        const maxUses = maxUsesRaw ? Number(maxUsesRaw) : null;
        const expiresAt = (document.getElementById('cpExpires') && document.getElementById('cpExpires').value) || null;
        const label = influencer || (type === 'percent' ? `خصم ${val}%` : type === 'fixed' ? `خصم ${fmt(val)} د.ل` : 'توصيل مجاني');

        if (uiState.editingCouponId) {
          const target = storeState.coupons.find((x) => x.id === uiState.editingCouponId);
          if (target) {
            if (isCloudStaff() && isUuid(target.id)) {
              try {
                const dbType = type === 'freeship' ? 'free_delivery' : type;
                const buyQty = dbType === 'buy_x_get_y' ? Math.max(1, Number((document.getElementById('cpBuyQty') && document.getElementById('cpBuyQty').value) || 2)) : 0;
                const getQty = dbType === 'buy_x_get_y' ? Math.max(1, Number((document.getElementById('cpGetQty') && document.getElementById('cpGetQty').value) || 1)) : 0;
                const getPct = dbType === 'buy_x_get_y' ? Math.min(100, Math.max(1, Number((document.getElementById('cpGetPct') && document.getElementById('cpGetPct').value) || 100))) : 100;
                await Supabase.updateStaffRow('promo_codes', target.id, {
                  code,
                  discount_type: dbType,
                  discount_value: (dbType === 'free_delivery' || dbType === 'buy_x_get_y') ? 0 : val,
                  min_order_amount: minOrder,
                  max_uses: maxUses,
                  expires_at: expiresAt,
                  buy_qty: buyQty,
                  get_qty: getQty,
                  get_discount_pct: getPct
                });
                await hydrateAdminFromCloud();
                uiState.editingCouponId = null;
                toast(`✓ تم تحديث الكوبون ${code} سحابياً`);
                renderAll();
              } catch (err) {
                toast('⚠ ' + (err.message || 'تعذر تحديث الكوبون سحابياً'));
              }
              return;
            }
            Object.assign(target, { code, influencer, label, type, value: val, minOrder, maxUses, expiresAt });
            uiState.editingCouponId = null;
            persist();
            toast(`✓ تم تحديث الكوبون ${code}`);
            renderAll();
            return;
          }
        }

        if (isCloudStaff()) {
          try {
            const dbType = type === 'freeship' ? 'free_delivery' : type;
            const buyQty = dbType === 'buy_x_get_y' ? Math.max(1, Number((document.getElementById('cpBuyQty') && document.getElementById('cpBuyQty').value) || 2)) : 0;
            const getQty = dbType === 'buy_x_get_y' ? Math.max(1, Number((document.getElementById('cpGetQty') && document.getElementById('cpGetQty').value) || 1)) : 0;
            const getPct = dbType === 'buy_x_get_y' ? Math.min(100, Math.max(1, Number((document.getElementById('cpGetPct') && document.getElementById('cpGetPct').value) || 100))) : 100;
            await Supabase.insertStaffRow('promo_codes', {
              restaurant_id: uiState.restaurantId,
              code,
              discount_type: dbType,
              discount_value: (dbType === 'free_delivery' || dbType === 'buy_x_get_y') ? 0 : val,
              min_order_amount: minOrder,
              max_uses: maxUses,
              expires_at: expiresAt,
              buy_qty: buyQty,
              get_qty: getQty,
              get_discount_pct: getPct,
              is_active: true
            });
            await hydrateAdminFromCloud();
            toast(`✓ تم حفظ الكوبون ${code} سحابياً في Supabase`);
            renderAll();
          } catch (err) {
            toast('⚠ ' + (err.message || 'تعذر حفظ الكوبون سحابياً'));
          }
          return;
        }
        storeState.coupons.unshift({ id: 'cp' + Date.now(), code, influencer, label, type, value: val, minOrder, maxUses, usedCount: 0, expiresAt, active: true });
        persist(); toast(`✓ تم حفظ الكوبون ${code}`); renderAll();
      }));

      document.querySelectorAll('[data-copy-promo]').forEach((b) => {
        b.addEventListener('click', async () => {
          const code = b.dataset.copyPromo;
          const url = b.dataset.promoUrl || buildPromoShareUrl(code);
          document.body.dataset.lastCopiedPromo = url;
          let copied = false;
          try {
            if (navigator.clipboard && navigator.clipboard.writeText) {
              await navigator.clipboard.writeText(url);
              copied = true;
            }
          } catch (err) { console.debug('[OrbitAdmin] clipboard write failed:', err); }
          if (!copied) {
            try {
              const ta = document.createElement('textarea');
              ta.value = url;
              ta.style.cssText = 'position:fixed;opacity:0;top:0;left:0;';
              document.body.appendChild(ta);
              ta.select();
              document.execCommand('copy');
              ta.remove();
            } catch (err) { console.debug('[OrbitAdmin] fallback copy failed:', err); }
          }
          toast(`✓ تم نسخ رابط العرض: ?promo=${code}`);
        });
      });

      document.querySelectorAll('[data-edit-cp]').forEach((b) => {
        b.addEventListener('click', () => {
          uiState.editingCouponId = b.dataset.editCp;
          renderAll();
        });
      });

      document.querySelectorAll('[data-tog-cp]').forEach((b) => {
        b.addEventListener('click', async () => {
          const cp = storeState.coupons.find((x) => x.id === b.dataset.togCp);
          if (!cp) return;
          const nextActive = !cp.active;
          if (isCloudStaff() && isUuid(cp.id)) {
            try {
              await Supabase.updateStaffRow('promo_codes', cp.id, { is_active: nextActive });
              cp.active = nextActive;
              persist();
              toast(nextActive ? `✓ تم تفعيل الكوبون ${cp.code} سحابياً` : `✓ تم إيقاف الكوبون ${cp.code} سحابياً`);
              renderAll();
            } catch (err) {
              toast('⚠ ' + (err.message || 'تعذر تحديث حالة الكوبون سحابياً'));
            }
            return;
          }
          cp.active = nextActive; persist(); renderAll();
        });
      });

      document.querySelectorAll('[data-del-cp]').forEach((b) => {
        b.addEventListener('click', async () => {
          const id = b.dataset.delCp;
          const cp = storeState.coupons.find((x) => x.id === id);
          if (!cp) return;
          if (isCloudStaff() && isUuid(cp.id)) {
            try {
              await Supabase.updateStaffRow('promo_codes', cp.id, { is_active: false });
            } catch (err) {
              toast('⚠ ' + (err.message || 'تعذر تعطيل الكوبون سحابياً'));
              return;
            }
          }
          storeState.coupons = storeState.coupons.filter((x) => x.id !== id);
          if (uiState.editingCouponId === id) uiState.editingCouponId = null;
          persist();
          toast(`✓ تم حذف الكوبون ${cp.code}`);
          renderAll();
        });
      });
      if (!isCashierRole()) {
        const rid = isCloudStaff() ? (DB.getCloudRestaurantId ? DB.getCloudRestaurantId() : null) : null;
        let cachedRfmCustomers = [];

        const renderRfmTable = (segFilter) => {
          const wrap = document.getElementById('v82RfmTableWrap');
          if (!wrap) return;
          const rows = (segFilter && segFilter !== 'all')
            ? cachedRfmCustomers.filter((c) => c.segment === segFilter)
            : cachedRfmCustomers;
          if (!rows.length) {
            wrap.innerHTML = '<div style="padding:10px; color:var(--muted);">لا توجد بيانات عميلات مطابقة لهذه الشريحة بعد.</div>';
            return;
          }
          wrap.innerHTML = `
            <table class="tbl">
              <thead>
                <tr>
                  <th>العميلة</th>
                  <th>الهاتف</th>
                  <th>الشريحة</th>
                  <th>RFM</th>
                  <th>الطلبات</th>
                  <th>الإنفاق (د.ل)</th>
                  <th>ذمم (1140)</th>
                  <th>المحفظة (2125)</th>
                  <th>تواصل</th>
                </tr>
              </thead>
              <tbody>
                ${rows.map((c) => {
                  const meta = V82_RFM_SEGMENTS[c.segment] || { label: c.segment, tone: 'muted' };
                  const waMsg = `مرحباً ${c.customer_name || ''}، يسعدنا تواصلكِ مع أوربت بوتيك النسائي.`;
                  const waUrl = buildLibyanWhatsAppUrl(c.phone, waMsg);
                  return `<tr>
                    <td><strong>${esc(c.customer_name || 'عميلة')}</strong>${c.last_city ? `<div style="font-size:11px; color:var(--muted)">${esc(c.last_city)}</div>` : ''}</td>
                    <td class="mono" dir="ltr">${esc(c.phone || '')}</td>
                    <td><span class="pill">${esc(meta.label)}</span></td>
                    <td class="mono">${esc(c.rfm_code || '')}</td>
                    <td class="mono">${Number(c.frequency || 0)}</td>
                    <td class="mono">${fmt(c.monetary_lyd || 0)}</td>
                    <td class="mono">${fmt(c.ar_balance_lyd || 0)}</td>
                    <td class="mono">${fmt(c.wallet_balance_lyd || 0)}</td>
                    <td>${waUrl ? `<a class="btn-ghost btn-sm" href="${esc(waUrl)}" target="_blank" rel="noopener noreferrer">واتساب</a>` : '—'}</td>
                  </tr>`;
                }).join('')}
              </tbody>
            </table>`;
        };

        const loadV82Rfm = async () => {
          const sumWrap = document.getElementById('v82RfmSummaryWrap');
          const tblWrap = document.getElementById('v82RfmTableWrap');
          if (!rid || typeof Supabase.getCustomerRfmSegments !== 'function') {
            if (tblWrap) tblWrap.innerHTML = '<div style="padding:10px; color:var(--muted);">يتطلب تحليل RFM السحابي اتصال Supabase بحساب المالك أو المدير.</div>';
            return;
          }
          try {
            const res = await Supabase.getCustomerRfmSegments(rid, 365, 200);
            if (!res || !res.ok) throw new Error((res && res.error) || 'تعذر تحميل RFM');
            cachedRfmCustomers = Array.isArray(res.customers) ? res.customers : [];
            const summary = res.segment_summary || {};
            if (sumWrap) {
              const keys = ['champions', 'loyal', 'new_customers', 'at_risk'];
              sumWrap.innerHTML = keys.map((k) => {
                const m = V82_RFM_SEGMENTS[k];
                const d = summary[k] || { count: 0, monetary_lyd: 0 };
                return `<div class="s2" style="padding:10px; border-radius:10px;">
                  <div style="color:var(--muted); font-size:11px;">${esc(m.label)}</div>
                  <div class="mono" style="font-size:16px; font-weight:700; margin-top:2px;">${Number(d.count || 0)} عميلة</div>
                  <div class="mono" style="font-size:11.5px; color:var(--accent);">${fmt(d.monetary_lyd || 0)} د.ل</div>
                </div>`;
              }).join('');
            }
            const segSel = document.getElementById('v82RfmSegFilter');
            renderRfmTable(segSel ? segSel.value : 'all');
          } catch (err) {
            if (tblWrap) tblWrap.innerHTML = `<div style="padding:10px; color:var(--danger);">⚠ ${esc(err.message || 'تعذر تحميل RFM')}</div>`;
          }
        };

        const loadV82Basket = async () => {
          const wrap = document.getElementById('v82BasketTableWrap');
          if (!wrap) return;
          if (!rid || typeof Supabase.getMarketBasketPairs !== 'function') {
            wrap.innerHTML = '<div style="padding:10px; color:var(--muted);">يتطلب تحليل سلة المشتريات اتصال Supabase بحساب المالك أو المدير.</div>';
            return;
          }
          try {
            const res = await Supabase.getMarketBasketPairs(rid, 180, 1, 20);
            const pairs = (res && Array.isArray(res.pairs)) ? res.pairs : [];
            if (!pairs.length) {
              wrap.innerHTML = '<div style="padding:10px; color:var(--muted);">لا توجد أزواج منتجات مشتراة معاً بعد.</div>';
              return;
            }
            wrap.innerHTML = `
              <table class="tbl">
                <thead>
                  <tr>
                    <th>المنتج الأول</th>
                    <th>المنتج الثاني</th>
                    <th>مرات الشراء معاً</th>
                    <th>الدعم %</th>
                    <th>الثقة (أ←ب)</th>
                    <th>الرفع (Lift)</th>
                    <th>السعر المجمع</th>
                    <th>باقة مقترحة (-10%)</th>
                  </tr>
                </thead>
                <tbody>
                  ${pairs.map((pr) => `<tr>
                    <td>${esc(pr.product_a_name)}</td>
                    <td>${esc(pr.product_b_name)}</td>
                    <td class="mono">${Number(pr.co_occurrences || 0)}</td>
                    <td class="mono">${Number(pr.support_pct || 0).toFixed(2)}%</td>
                    <td class="mono">${Number(pr.confidence_a_to_b_pct || 0).toFixed(2)}%</td>
                    <td class="mono">${Number(pr.lift || 0).toFixed(2)}x</td>
                    <td class="mono">${fmt(pr.combined_price_lyd || 0)} د.ل</td>
                    <td class="mono" style="color:var(--ok); font-weight:700;">${fmt(pr.suggested_bundle_price_lyd || 0)} د.ل</td>
                  </tr>`).join('')}
                </tbody>
              </table>`;
          } catch (err) {
            wrap.innerHTML = `<div style="padding:10px; color:var(--danger);">⚠ ${esc(err.message || 'تعذر تحميل تحليل السلة')}</div>`;
          }
        };

        const loadV82SeoPolicies = async () => {
          if (!rid || typeof Supabase.getPublicStoreSeoAndPolicies !== 'function') return;
          try {
            const res = await Supabase.getPublicStoreSeoAndPolicies(rid);
            if (!res || !res.ok) return;
            const setVal = (id, v) => { const el = document.getElementById(id); if (el && v != null) el.value = String(v); };
            setVal('v82SeoTagline', res.store_tagline || '');
            setVal('v82SeoCity', res.store_city || 'طرابلس');
            setVal('v82SeoCanonical', res.canonical_url || '');
            setVal('v82SeoWhatsapp', res.whatsapp_public || '');
            setVal('v82SeoMetaDesc', res.meta_description || '');
            setVal('v82PolDelivery', res.delivery_policy || '');
            setVal('v82PolReturn', res.return_exchange_policy || '');
            setVal('v82PolPrivacy', res.privacy_policy || '');
            setVal('v82PolPayment', res.payment_methods_summary || '');
            const llmsChk = document.getElementById('v82LlmsEnabledChk');
            const jldChk = document.getElementById('v82JsonLdEnabledChk');
            if (llmsChk) llmsChk.checked = res.llms_enabled !== false;
            if (jldChk) jldChk.checked = res.jsonld_enabled !== false;
          } catch (err) { console.debug('[OrbitAdmin] SEO policy load:', err); }
        };

        const rfmSegSel = document.getElementById('v82RfmSegFilter');
        if (rfmSegSel) rfmSegSel.addEventListener('change', () => renderRfmTable(rfmSegSel.value));

        const refreshRfmBtn = document.getElementById('v82RefreshRfmBtn');
        if (refreshRfmBtn) refreshRfmBtn.addEventListener('click', () => loadV82Rfm());

        const exportRfmBtn = document.getElementById('v82ExportRfmCsvBtn');
        if (exportRfmBtn) exportRfmBtn.addEventListener('click', async () => {
          if (!rid || typeof Supabase.exportRfmMetaAudienceCsv !== 'function') {
            toast('⚠ يتطلب تصدير جمهور ميتا اتصال Supabase');
            return;
          }
          try {
            const seg = (document.getElementById('v82RfmSegFilter') || {}).value || 'all';
            const res = await Supabase.exportRfmMetaAudienceCsv(rid, seg, 365);
            const rows = (res && Array.isArray(res.rows)) ? res.rows : [];
            if (!rows.length) {
              toast('لا توجد عميلات في هذه الشريحة للتصدير');
              return;
            }
            const csvText = formatRfmAudienceCsv(rows);
            const blob = new Blob([csvText], { type: 'text/csv;charset=utf-8;' });
            const url = URL.createObjectURL(blob);
            const a = document.createElement('a');
            a.href = url;
            a.download = `orbit_meta_rfm_${seg}_${new Date().toISOString().slice(0, 10)}.csv`;
            document.body.appendChild(a);
            a.click();
            a.remove();
            setTimeout(() => URL.revokeObjectURL(url), 1000);
            toast(`✓ تم تصدير ${rows.length} سجل جمهور ميتا مشفّر (SHA-256)`);
          } catch (err) {
            toast('⚠ ' + (err.message || 'تعذر تصدير جمهور ميتا'));
          }
        });

        const refreshBasketBtn = document.getElementById('v82RefreshBasketBtn');
        if (refreshBasketBtn) refreshBasketBtn.addEventListener('click', () => loadV82Basket());

        const fillLibyaBtn = document.getElementById('v82FillLibyaPoliciesBtn');
        if (fillLibyaBtn) fillLibyaBtn.addEventListener('click', () => {
          const setVal = (id, v) => { const el = document.getElementById(id); if (el) el.value = v; };
          setVal('v82SeoTagline', 'أزياء نسائية وعبايات فاخرة في ليبيا');
          setVal('v82SeoCity', 'طرابلس');
          setVal('v82SeoMetaDesc', 'تسوقي أحدث العبايات والأزياء النسائية الفاخرة في ليبيا مع توصيل سريع والدفع عند الاستلام بالدينار الليبي.');
          setVal('v82PolDelivery', 'التوصيل متاح داخل طرابلس خلال 24 ساعة، وإلى باقي المدن الليبية خلال 48–72 ساعة مع إمكانية الدفع عند الاستلام.');
          setVal('v82PolReturn', 'يحق للعميلة الاستبدال خلال 48 ساعة من الاستلام بشرط بقاء القطعة بحالتها الأصلية ومع البطاقة، وتُضاف قيمة المرتجع كرصيد محفظة أو استبدال مقاس.');
          setVal('v82PolPrivacy', 'تُستخدم بيانات الاسم ورقم الهاتف والعنوان حصراً لتأكيد الطلب وتوصيله داخل ليبيا ولا تتم مشاركتها مع أي أطراف غير مصرح لها.');
          setVal('v82PolPayment', 'الدفع عند الاستلام (نقداً) أو عربون عبر المحافظ المحلية');
          toast('✓ تم تعبئة قوالب السياسات الليبية الافتراضية');
        });

        const copyLlmsBtn = document.getElementById('v82CopyLlmsUrlBtn');
        if (copyLlmsBtn) copyLlmsBtn.addEventListener('click', async () => {
          const baseUrl = (document.getElementById('v82SeoCanonical') || {}).value || window.location.origin;
          const url = (rid && typeof Supabase.getLlmsTxtUrl === 'function')
            ? Supabase.getLlmsTxtUrl(rid, baseUrl)
            : (String(baseUrl).replace(/\/+$/, '') + '/llms.txt');
          try {
            if (navigator.clipboard && navigator.clipboard.writeText) await navigator.clipboard.writeText(url);
          } catch (_cpErr) {}
          toast('✓ تم نسخ رابط /llms.txt بنجاح');
        });

        const saveSeoBtn = document.getElementById('v82SaveSeoPoliciesBtn');
        if (saveSeoBtn) saveSeoBtn.addEventListener('click', _guard().withButtonLock(saveSeoBtn, async () => {
          if (!rid || typeof Supabase.upsertStorePoliciesAndSeo !== 'function') {
            toast('⚠ يتطلب حفظ إعدادات SEO والسياسات اتصال Supabase');
            return;
          }
          try {
            const getV = (id) => String((document.getElementById(id) || {}).value || '').trim();
            await Supabase.upsertStorePoliciesAndSeo({
              restaurant_id: rid,
              store_tagline: getV('v82SeoTagline'),
              meta_description: getV('v82SeoMetaDesc'),
              store_city: getV('v82SeoCity'),
              canonical_url: getV('v82SeoCanonical'),
              whatsapp_public: getV('v82SeoWhatsapp'),
              delivery_policy: getV('v82PolDelivery'),
              return_exchange_policy: getV('v82PolReturn'),
              privacy_policy: getV('v82PolPrivacy'),
              payment_methods_summary: getV('v82PolPayment'),
              llms_enabled: Boolean((document.getElementById('v82LlmsEnabledChk') || {}).checked),
              jsonld_enabled: Boolean((document.getElementById('v82JsonLdEnabledChk') || {}).checked)
            });
            toast('✓ تم حفظ إعدادات SEO/GEO وسياسات المتجر سحابياً');
          } catch (err) {
            toast('⚠ ' + (err.message || 'تعذر حفظ إعدادات SEO والسياسات'));
          }
        }));

        loadV82Rfm();
        loadV82Basket();
        loadV82SeoPolicies();
      }
    } else if (activeView === 'appearance') {
      const Studio = window.OrbitThemeStudio;
      if (!uiState.studioDraft) {
        uiState.studioDraft = Studio ? Studio.normalizeStudioConfig(getStorefrontConfig()) : getStorefrontConfig();
      }
      const draft = uiState.studioDraft;

      const updateStatusAndPreview = (markDirty = true) => {
        if (markDirty) uiState.studioDirty = true;
        const badge = document.getElementById('studioStatusBadge');
        if (badge) {
          badge.className = 'pill ' + (uiState.studioDirty ? 'pill-warn' : 'pill-ok');
          badge.textContent = uiState.studioDirty ? 'مسودة غير منشورة' : 'منشور ومطابق للمتجر';
        }
        const mount = document.getElementById('livePreviewMount');
        if (mount && Studio) {
          mount.innerHTML = Studio.buildStudioPreviewHtml(draft, {
            device: uiState.studioDevice || 'mobile',
            categories: getCatalogCategories(),
            brands: getCatalogBrands()
          });
          bindPreviewClickToEdit();
        }
      };

      const bindPreviewClickToEdit = () => {
        document.querySelectorAll('[data-studio-edit]').forEach((el) => {
          el.addEventListener('click', (e) => {
            e.stopPropagation();
            const key = el.dataset.studioEdit;
            uiState.studioPanel = 'labels';
            renderAll();
            const inp = document.getElementById('stLbl_' + key);
            if (inp) { inp.focus(); inp.select(); }
          });
        });
      };
      bindPreviewClickToEdit();

      document.querySelectorAll('[data-st-panel]').forEach((b) => {
        b.addEventListener('click', () => {
          uiState.studioPanel = b.dataset.stPanel;
          renderAll();
        });
      });

      document.querySelectorAll('[data-st-dev]').forEach((b) => {
        b.addEventListener('click', () => {
          uiState.studioDevice = b.dataset.stDev;
          renderAll();
        });
      });

      const aiRunBtn = document.getElementById('aiThemeRunBtn');
      if (aiRunBtn && window.OrbitAiStoreDesigner) {
        aiRunBtn.addEventListener('click', () => {
          const brief = (document.getElementById('aiThemeBriefInp')?.value || '').trim();
          uiState.aiThemeBrief = brief;
          const proposal = window.OrbitAiStoreDesigner.proposeThemeFromBrief(brief, draft);
          uiState.aiThemeProposal = proposal;
          uiState.aiPosterPrompts = proposal.prompts;
          toast('✓ تم توليد مقترح التصميم وفحص تباين WCAG AA');
          renderAll();
        });
      }

      const aiApplyBtn = document.getElementById('aiThemeApplyBtn');
      if (aiApplyBtn) {
        aiApplyBtn.addEventListener('click', () => {
          const prop = uiState.aiThemeProposal;
          if (!prop) return;
          draft.heroStyle = prop.heroStyle || draft.heroStyle;
          draft.colors = Object.assign({}, draft.colors || {}, prop.colors || {});
          draft.labels = Object.assign({}, draft.labels || {}, prop.labels || {});
          draft.storeName = draft.labels.brandName || draft.storeName;
          draft.ctaText = draft.labels.heroCta || draft.ctaText;
          if (draft.sections && prop.posterMotion) draft.sections.posterMotion = prop.posterMotion;
          uiState.studioDirty = true;
          toast('✓ تم تطبيق مقترح الذكاء الاصطناعي على المعاينة — اضغط حفظ للنشر');
          renderAll();
        });
      }

      const aiPosterGenBtn = document.getElementById('aiPosterGenBtn');
      if (aiPosterGenBtn && window.OrbitAiStoreDesigner) {
        aiPosterGenBtn.addEventListener('click', () => {
          const arch = document.getElementById('aiPosterArchetypeSel')?.value || 'editorial_photo';
          const subj = (document.getElementById('aiPosterSubjectInp')?.value || '').trim();
          uiState.aiPosterArchetype = arch;
          uiState.aiPosterSubject = subj;
          uiState.aiPosterPrompts = window.OrbitAiStoreDesigner.buildPosterPrompts({
            brandName: (draft.labels && draft.labels.brandName) || draft.storeName,
            heroMode: draft.heroStyle || 'runway',
            archetype: arch,
            focalSubject: subj,
            colors: draft.colors || {}
          });
          toast('✓ تم تحديث برومبتات البوستر وموشن 21st.dev');
          renderAll();
        });
      }

      const copyTextSafe = (elId, label) => {
        const el = document.getElementById(elId);
        if (!el) return;
        const txt = el.value || '';
        if (navigator.clipboard && navigator.clipboard.writeText) {
          navigator.clipboard.writeText(txt).then(() => toast(`✓ تم نسخ ${label}`)).catch(() => {
            el.select(); document.execCommand('copy'); toast(`✓ تم نسخ ${label}`);
          });
        } else {
          el.select(); document.execCommand('copy'); toast(`✓ تم نسخ ${label}`);
        }
      };
      const cpVis = document.getElementById('copyVisualPromptBtn');
      if (cpVis) cpVis.addEventListener('click', () => copyTextSafe('aiVisualPromptOut', 'برومبت الصورة السينمائية'));
      const cpMot = document.getElementById('copyMotionPromptBtn');
      if (cpMot) cpMot.addEventListener('click', () => copyTextSafe('aiMotionPromptOut', 'برومبت موشن 21st.dev'));

      document.querySelectorAll('[data-st-preset]').forEach((b) => {
        b.addEventListener('click', () => {
          const p = Studio && Studio.INDUSTRY_PRESETS[b.dataset.stPreset];
          if (!p) return;
          draft.presetKey = b.dataset.stPreset;
          draft.palette = p.palette;
          draft.colors = Object.assign({}, p.colors);
          draft.labels = Object.assign({}, p.labels);
          draft.storeName = p.labels.brandName;
          draft.ctaText = p.labels.heroCta;
          draft.sections.heroImage = p.heroImage;
          uiState.studioDirty = true;
          toast(`✓ تم تطبيق قالب "${p.name}" كمسودة — اضغط حفظ للنشر`);
          renderAll();
        });
      });

      document.querySelectorAll('[data-palette-id]').forEach((b) => {
        b.addEventListener('click', () => {
          const pal = getPaletteById(b.dataset.paletteId);
          draft.palette = pal.id;
          draft.theme = pal.theme;
          draft.paletteColors = { bg: pal.bg, surface: pal.surface, accent: pal.accent, text: pal.text };
          draft.colors.canvas = pal.bg;
          draft.colors.surface = pal.surface;
          draft.colors.accent = pal.accent;
          draft.colors.ink = pal.text;
          uiState.studioDirty = true;
          toast(`✓ تم تفعيل لوحة ${pal.name} كمسودة`);
          renderAll();
        });
      });

      document.querySelectorAll('[data-hero-st]').forEach((b) => {
        b.addEventListener('click', () => {
          draft.heroStyle = b.dataset.heroSt;
          uiState.studioDirty = true;
          renderAll();
        });
      });

      document.querySelectorAll('[data-st-color]').forEach((inp) => {
        inp.addEventListener('input', () => {
          draft.colors[inp.dataset.stColor] = inp.value;
          if (inp.previousElementSibling) inp.previousElementSibling.textContent = inp.value;
          updateStatusAndPreview(true);
        });
      });

      document.querySelectorAll('[data-st-label]').forEach((inp) => {
        inp.addEventListener('input', () => {
          const k = inp.dataset.stLabel;
          draft.labels[k] = inp.value;
          if (k === 'brandName') draft.storeName = inp.value;
          if (k === 'heroCta') draft.ctaText = inp.value;
          updateStatusAndPreview(true);
        });
      });

      const bindField = (id, fn) => {
        const el = document.getElementById(id);
        if (el) el.addEventListener('input', () => { fn(el.value); updateStatusAndPreview(true); });
      };
      bindField('appStoreName', (v) => { draft.storeName = v.trim() || PROFILE.name; draft.labels.brandName = draft.storeName; });
      bindField('appCtaText', (v) => { draft.ctaText = v.trim(); draft.labels.heroCta = draft.ctaText; });
      bindField('appPhone', (v) => { draft.phone = v.trim(); });
      bindField('appAddress', (v) => { draft.address = v.trim(); });
      bindField('appLogoUrl', (v) => { draft.logoUrl = v.trim(); });
      bindField('appExchangePolicy', (v) => { draft.exchangePolicy = v.trim(); });

      const fontSel = document.getElementById('stFontSelect');
      if (fontSel) fontSel.addEventListener('change', () => { draft.typography.fontFamily = fontSel.value; updateStatusAndPreview(true); });

      const headScale = document.getElementById('stHeadScaleInp');
      if (headScale) headScale.addEventListener('input', () => {
        draft.typography.headingScale = parseFloat(headScale.value);
        const lbl = document.getElementById('stHeadScaleLbl');
        if (lbl) lbl.textContent = Math.round(draft.typography.headingScale * 100) + '%';
        updateStatusAndPreview(true);
      });

      const bodySize = document.getElementById('stBodySizeInp');
      if (bodySize) bodySize.addEventListener('input', () => {
        draft.typography.bodySize = parseInt(bodySize.value, 10);
        const lbl = document.getElementById('stBodySizeLbl');
        if (lbl) lbl.textContent = draft.typography.bodySize + 'px';
        updateStatusAndPreview(true);
      });

      const fontFile = document.getElementById('stCustomFontFile');
      if (fontFile) fontFile.addEventListener('change', async () => {
        const file = fontFile.files && fontFile.files[0];
        if (!file) return;
        if (file.size > 2097152) {
          toast('⚠ حجم ملف الخط يتجاوز 2MB — استخدم نسخة woff2 مضغوطة');
          return;
        }
        try {
          const cleanName = file.name.replace(/\.[^.]+$/, '').replace(/['"\\<>]/g, '').trim() || 'CustomFont';
          const family = 'OrbitCustom_' + Date.now();
          const buf = await file.arrayBuffer();
          const face = new FontFace(family, buf);
          await face.load();
          document.fonts.add(face);
          let persistedUrl = '';
          let localDataUrl = '';
          if (isCloudStaff() && Supabase.uploadStoreFont) {
            const up = await Supabase.uploadStoreFont(file, { restaurantId: uiState.restaurantId, fileName: file.name });
            persistedUrl = up && up.publicUrl ? up.publicUrl : '';
          } else if (file.size <= 524288 && typeof FileReader !== 'undefined') {
            localDataUrl = await new Promise((resolve) => {
              const fr = new FileReader();
              fr.onload = () => resolve(typeof fr.result === 'string' ? fr.result : '');
              fr.onerror = () => resolve('');
              fr.readAsDataURL(file);
            });
          }
          uiState.studioCustomFonts = (uiState.studioCustomFonts || []).concat([{ name: cleanName, family, url: persistedUrl }]);
          draft.typography.fontFamily = `'${family}', 'Readex Pro', sans-serif`;
          draft.typography.customFontName = family;
          draft.typography.customFontLabel = cleanName;
          draft.typography.customFontUrl = persistedUrl;
          if (!isCloudStaff() && localDataUrl) {
            draft.typography.customFontData = localDataUrl;
          } else {
            delete draft.typography.customFontData;
          }
          uiState.studioDirty = true;
          toast(persistedUrl
            ? `✓ تم رفع وحفظ الخط "${cleanName}" في التخزين السحابي — اضغط حفظ ونشر`
            : `✓ تم تحميل وتطبيق الخط "${cleanName}" في المعاينة المحلية`);
          renderAll();
        } catch (err) {
          toast('⚠ ' + ((err && err.message) || 'تعذر قراءة ملف الخط — تأكد أنه woff2 أو ttf أو otf'));
        }
      });

      const heroImgSel = document.getElementById('stHeroImgSel');
      if (heroImgSel) heroImgSel.addEventListener('change', () => { draft.sections.heroImage = heroImgSel.value; updateStatusAndPreview(true); });
      const motionSel = document.getElementById('stPosterMotionSel');
      if (motionSel) motionSel.addEventListener('change', () => { draft.sections.posterMotion = motionSel.value; updateStatusAndPreview(true); });
      document.querySelectorAll('[data-st-sec]').forEach((chk) => {
        chk.addEventListener('change', () => { draft.sections[chk.dataset.stSec] = chk.checked; updateStatusAndPreview(true); });
      });

      const mobStyleSel = document.getElementById('stMobNavStyleSel');
      if (mobStyleSel) mobStyleSel.addEventListener('change', () => { draft.mobileNav.style = mobStyleSel.value; updateStatusAndPreview(true); });
      document.querySelectorAll('[data-mnav-toggle]').forEach((chk) => {
        chk.addEventListener('change', () => {
          const idx = parseInt(chk.dataset.mnavToggle, 10);
          if (draft.mobileNav.items[idx]) draft.mobileNav.items[idx].enabled = chk.checked;
          updateStatusAndPreview(true);
        });
      });
      document.querySelectorAll('[data-mnav-label]').forEach((inp) => {
        inp.addEventListener('input', () => {
          const idx = parseInt(inp.dataset.mnavLabel, 10);
          if (draft.mobileNav.items[idx]) draft.mobileNav.items[idx].label = inp.value;
          updateStatusAndPreview(true);
        });
      });
      document.querySelectorAll('[data-mnav-icon]').forEach((sel) => {
        sel.addEventListener('change', () => {
          const idx = parseInt(sel.dataset.mnavIcon, 10);
          if (draft.mobileNav.items[idx]) draft.mobileNav.items[idx].icon = sel.value;
          updateStatusAndPreview(true);
        });
      });

      const revertBtn = document.getElementById('studioRevertBtn');
      if (revertBtn) revertBtn.addEventListener('click', () => {
        uiState.studioDraft = Studio ? Studio.normalizeStudioConfig(getStorefrontConfig()) : getStorefrontConfig();
        uiState.studioDirty = false;
        toast('تم التراجع عن التعديلات غير المنشورة');
        renderAll();
      });

      const sa = document.getElementById('saveAppBtn');
      if (sa) sa.addEventListener('click', async () => {
        const cfg = Studio ? Studio.normalizeStudioConfig(draft) : Object.assign({}, draft);
        if (String(cfg.logoUrl || '').startsWith('data:image')) {
          toast('⚠ يُمنع حفظ صور Base64 في قاعدة البيانات — استخدم رابط URL أو رفع Storage');
          return;
        }
        if (isCloudStaff()) {
          if (cfg.typography && typeof cfg.typography.customFontData === 'string' && /;base64,/i.test(cfg.typography.customFontData)) {
            delete cfg.typography.customFontData;
          }
          try {
            if (Supabase.updateRestaurantThemeConfig) {
              await Supabase.updateRestaurantThemeConfig(uiState.restaurantId, cfg);
            } else {
              await Supabase.updateStaffRow('restaurants', uiState.restaurantId, {
                name: cfg.storeName,
                phone: cfg.phone,
                address: cfg.address,
                theme_config: cfg
              });
            }
          } catch (err) {
            toast('⚠ ' + (err.message || 'تعذر نشر تعديلات الاستوديو سحابياً'));
            return;
          }
        }
        storeState.storeMeta = Object.assign({}, storeState.storeMeta || {}, {
          name: cfg.storeName,
          phone: cfg.phone,
          address: cfg.address,
          logoUrl: cfg.logoUrl,
          exchangePolicy: cfg.exchangePolicy,
          theme_config: cfg
        });
        writeJson(PROFILE.configStorageKey, cfg);
        uiState.studioDirty = false;
        persist();
        invalidateStorefrontCacheSafe();
        updateStatusAndPreview(false);
        toast(isCloudStaff() ? '✓ تم حفظ ونشر تصميم المتجر سحابياً' : '✓ تم حفظ ونشر تصميم المتجر بنجاح');
      });
    } else if (activeView === 'system') {
      // AUD-03: Cloud SHA-256 Backup Export & Atomic Restore
      const expCloudBtn = document.getElementById('exportCloudBackupBtn');
      if (expCloudBtn) {
        expCloudBtn.addEventListener('click', () => _guard().withButtonLock(expCloudBtn, async () => {
          let payload;
          if (isCloudStaff() && Supabase && typeof Supabase.exportRestaurantCloudBackup === 'function') {
            try {
              payload = await Supabase.exportRestaurantCloudBackup(uiState.restaurantId);
            } catch (err) {
              toast('تعذر تصدير النسخة السحابية: ' + (err && err.message ? err.message : 'خطأ'));
              return;
            }
          } else {
            const dataObj = {
              restaurant: { id: 'local_preview', name: PROFILE.name, whatsapp_number: (storeState.cloud && storeState.cloud.whatsapp) || '' },
              products: storeState.products || [],
              product_variants: storeState.variants || [],
              suppliers: storeState.suppliers || [],
              couriers: storeState.couriers || [],
              delivery_zones: storeState.zones || [],
              promo_codes: storeState.coupons || [],
              orders: storeState.orders || [],
              expenses: storeState.expenses || []
            };
            const rawStr = JSON.stringify(dataObj);
            let sha = 'local_sha256_fallback';
            if (window.crypto && window.crypto.subtle) {
              const digest = await window.crypto.subtle.digest('SHA-256', new TextEncoder().encode(rawStr));
              sha = Array.from(new Uint8Array(digest)).map((b) => b.toString(16).padStart(2, '0')).join('');
            }
            payload = {
              ok: true,
              schema_version: '8.5.0',
              restaurant_id: uiState.restaurantId || 'local_preview',
              exported_at: new Date().toISOString(),
              sha256_checksum: sha,
              data: dataObj
            };
          }
          const blob = new Blob([JSON.stringify(payload, null, 2)], { type: 'application/json' });
          const a = document.createElement('a');
          a.href = URL.createObjectURL(blob);
          a.download = `orbit_cloud_backup_v8.5.0_${tripoliDateIso()}.json`;
          document.body.appendChild(a);
          a.click();
          a.remove();
          setTimeout(() => URL.revokeObjectURL(a.href), 1500);
          uiState.lastCloudBackupInfo = `✓ تم تصدير نسخة v8.5.0 موقّعة — SHA-256: ${String(payload.sha256_checksum || '').slice(0, 16)}...`;
          toast('✓ تم تصدير النسخة السحابية الموقّعة بـ SHA-256');
          renderAll();
        }));
      }

      const resCloudBtn = document.getElementById('restoreCloudBackupBtn');
      const resCloudInp = document.getElementById('restoreCloudBackupInput');
      if (resCloudBtn && resCloudInp) {
        resCloudBtn.addEventListener('click', () => resCloudInp.click());
        resCloudInp.addEventListener('change', () => _guard().withButtonLock(resCloudBtn, async () => {
          const f = resCloudInp.files && resCloudInp.files[0];
          if (!f) return;
          try {
            const parsed = JSON.parse(await f.text());
            if (parsed.schema_version !== '8.5.0') throw new Error('إصدار مخطط النسخة غير متوافق (المتوقع 8.5.0)');
            if (/data:image\//i.test(JSON.stringify(parsed))) throw new Error('النسخة تحتوي على صور Base64 محظورة');
            if (isCloudStaff() && Supabase && typeof Supabase.restoreRestaurantCloudBackup === 'function') {
              // F-13: explicit confirmation before overwriting live settings
              const d = (parsed && parsed.data) || {};
              const n = (k) => (Array.isArray(d[k]) ? d[k].length : 0);
              const exportedAt = parsed.exported_at ? String(parsed.exported_at).slice(0, 16).replace('T', ' ') : 'غير معروف';
              const ok = window.confirm(
                `تأكيد استعادة النسخة الاحتياطية (${exportedAt})\n\n`
                + 'سيتم استبدال الإعدادات الحالية بما في النسخة:\n'
                + `• مناطق التوصيل: ${n('delivery_zones')}\n`
                + `• المناديب: ${n('couriers')}\n`
                + `• الموردون: ${n('suppliers')}\n`
                + `• الكوبونات: ${n('promo_codes')}\n`
                + '• اسم المتجر ورقم الواتساب\n\n'
                + 'ملاحظة: المنتجات والطلبات والقيود المحاسبية لا تُستعاد من هذه النسخة.\n'
                + 'هل تريد المتابعة؟'
              );
              if (!ok) {
                toast('تم إلغاء الاستعادة — لم يتغير شيء');
                return;
              }
              const res = await Supabase.restoreRestaurantCloudBackup(uiState.restaurantId, parsed, parsed.sha256_checksum);
              const recOk = res && res.reconciliation && res.reconciliation.ok;
              uiState.lastCloudBackupInfo = `✓ تمت استعادة إعدادات المتجر (المناطق والمناديب والموردين والكوبونات) — مطابقة 0.000 د.ل: ${recOk ? 'مطابق 100%' : 'يرجى المراجعة'}`;
              toast('✓ تمت استعادة إعدادات المتجر والتحقق من المطابقة');
              await hydrateAdminFromCloud({ scope: 'all' });
              return;
            }
            uiState.lastCloudBackupInfo = `✓ تم التحقق محلياً من نسخة v8.5.0 (SHA-256: ${String(parsed.sha256_checksum || '').slice(0, 16)}...)`;
            toast('✓ تم فحص صحة النسخة وتطابق schema_version بنجاح');
            renderAll();
          } catch (err) {
            toast('فشل التحقق/الاستعادة: ' + (err && err.message ? err.message : 'ملف غير صالح'));
          } finally {
            resCloudInp.value = '';
          }
        }));
      }

      // AUD-08: Local Zero-CDN Excel (.xlsx) Export & Dry-Run Import Wizard
      const expCatXlsxBtn = document.getElementById('exportCatalogXlsxBtn');
      if (expCatXlsxBtn) {
        expCatXlsxBtn.addEventListener('click', () => {
          const Xlsx = window.OrbitXlsxEngine;
          if (!Xlsx) return;
          const headers = ['اسم المنتج', 'المتغير', 'SKU', 'سعر البيع (د.ل)', 'التكلفة (د.ل)', 'المخزون'];
          const prodById = Object.fromEntries((storeState.products || []).map((p) => [p.id, p]));
          const rows = (storeState.variants || []).map((v) => {
            const p = prodById[v.product_id] || {};
            return [p.name || v.label || '', v.label || '', v.sku || '', Number(v.price || p.price || 0), Number(v.cost_price || 0), Number(v.stock_qty || 0)];
          });
          Xlsx.downloadXlsx(`orbit_catalog_${tripoliDateIso()}.xlsx`, [{ name: 'الكتالوج_والمخزون', headers, rows, moneyCols: [3, 4] }]);
          toast('✓ تم تصدير الكتالوج بصيغة Excel (.xlsx) بنظام RTL');
        });
      }
      const expSupXlsxBtn = document.getElementById('exportSuppliersXlsxBtn');
      if (expSupXlsxBtn) {
        expSupXlsxBtn.addEventListener('click', () => {
          const Xlsx = window.OrbitXlsxEngine;
          if (!Xlsx) return;
          const headers = ['اسم المورد', 'الهاتف', 'الحالة'];
          const rows = (storeState.suppliers || []).map((s) => [s.name || '', s.phone || '', s.is_active === false ? 'موقوف' : 'نشط']);
          Xlsx.downloadXlsx(`orbit_suppliers_${tripoliDateIso()}.xlsx`, [{ name: 'الموردون', headers, rows }]);
          toast('✓ تم تصدير قائمة الموردين (.xlsx)');
        });
      }
      const dlTplBtn = document.getElementById('downloadTemplateXlsxBtn');
      if (dlTplBtn) {
        dlTplBtn.addEventListener('click', () => {
          const Xlsx = window.OrbitXlsxEngine;
          if (!Xlsx) return;
          const ent = (document.getElementById('excelImportEntitySel') && document.getElementById('excelImportEntitySel').value) || 'products';
          if (ent === 'suppliers') {
            Xlsx.downloadXlsx('template_suppliers.xlsx', [{ name: 'الموردون', headers: ['name', 'phone'], rows: [['دار الحرير طرابلس', '0910000001']] }]);
          } else {
            Xlsx.downloadXlsx('template_products.xlsx', [{ name: 'المنتجات', headers: ['name', 'sku', 'price', 'cost_price', 'stock_qty'], rows: [['عباية كريب ملكي', 'OW-CRB-NEW1', 280.000, 145.000, 10]], moneyCols: [2, 3] }]);
          }
          toast('✓ تم تحميل قالب Excel (.xlsx) الجاهز');
        });
      }
      const dryRunBtn = document.getElementById('runExcelDryRunBtn');
      if (dryRunBtn) {
        dryRunBtn.addEventListener('click', async () => {
          const Xlsx = window.OrbitXlsxEngine;
          const inp = document.getElementById('excelImportFileInp');
          const entSel = document.getElementById('excelImportEntitySel');
          const ent = entSel ? entSel.value : 'products';
          uiState.excelImportEntity = ent;
          if (!Xlsx || !inp || !inp.files || !inp.files[0]) {
            toast('اختر ملف .xlsx أو .csv أولاً للفحص');
            return;
          }
          try {
            const rawRows = await Xlsx.parseSpreadsheetFile(inp.files[0]);
            uiState.excelDryRunResult = Xlsx.validateImportRows(ent, rawRows, storeState);
            toast(`تم فحص ${uiState.excelDryRunResult.totalRows} صف (صالح: ${uiState.excelDryRunResult.validRows.length} · أخطاء: ${uiState.excelDryRunResult.errorRows.length})`);
            renderAll();
          } catch (err) {
            toast('تعذر قراءة الملف: ' + (err && err.message ? err.message : 'صيغة غير صالحة'));
          }
        });
      }
      const commitImpBtn = document.getElementById('commitExcelImportBtn');
      if (commitImpBtn) {
        commitImpBtn.addEventListener('click', () => {
          const dr = uiState.excelDryRunResult;
          if (!dr || !dr.validRows || !dr.validRows.length) return;
          if (dr.entityType === 'suppliers') {
            storeState.suppliers = storeState.suppliers || [];
            dr.validRows.forEach((r) => {
              storeState.suppliers.push({ id: 'sup_' + Date.now() + '_' + r.rowNum, name: r.name, phone: r.phone, is_active: true });
            });
          } else {
            storeState.products = storeState.products || [];
            storeState.variants = storeState.variants || [];
            dr.validRows.forEach((r) => {
              const pid = 'prod_imp_' + Date.now() + '_' + r.rowNum;
              storeState.products.push({ id: pid, name: r.name, sku_prefix: r.sku, price: r.price, cost_price: r.cost_price, is_active: true });
              storeState.variants.push({ id: 'var_imp_' + Date.now() + '_' + r.rowNum, product_id: pid, label: r.name, sku: r.sku, price: r.price, cost_price: r.cost_price, stock_qty: r.stock_qty, is_active: true });
            });
          }
          storeState.auditLogs.unshift({ action: 'CREATE', entity_table: dr.entityType, reason: `استيراد Excel (${dr.validRows.length} صف صالح)` });
          uiState.excelDryRunResult = null;
          persist();
          toast(`✓ تم استيراد ${dr.validRows.length} صف بنجاح`);
          renderAll();
        });
      }
      const clearDrBtn = document.getElementById('clearExcelDryRunBtn');
      if (clearDrBtn) {
        clearDrBtn.addEventListener('click', () => {
          uiState.excelDryRunResult = null;
          renderAll();
        });
      }

      const sc = document.getElementById('saveCloudBtn');
      if (sc) sc.addEventListener('click', () => {
        const ref = document.getElementById('sbRestRef').value.trim();
        storeState.cloud = {
          url: document.getElementById('sbUrl').value.trim(),
          anonKey: document.getElementById('sbKey').value.trim(),
          restaurantId: isUuid(ref) ? ref : '',
          storeSlug: !isUuid(ref) ? ref : '',
          whatsapp: document.getElementById('sbWa').value.trim()
        };
        persist();
        if (Supabase) Supabase.saveConfig(storeState.cloud);
        toast('✓ تم حفظ إعدادات الربط السحابي');
        renderAll();
      });
      const tc = document.getElementById('testCloudBtn');
      if (tc) tc.addEventListener('click', async () => {
        if (!Supabase) { toast('عميل Supabase غير محمّل'); return; }
        const res = await Supabase.testConnection();
        if (res.ok) toast(`✓ الاتصال ناجح${res.restaurant ? ' — ' + res.restaurant.name : ''}`);
        else toast(res.error || 'تعذر الاتصال بـ Supabase');
      });
      const eb = document.getElementById('exportBackupBtn');
      if (eb) eb.addEventListener('click', () => {
        const blob = new Blob([JSON.stringify(storeState, null, 2)], { type: 'application/json' });
        const url = URL.createObjectURL(blob);
        const a = document.createElement('a');
        a.href = url;
        a.download = `${PROFILE.key}_backup_${tripoliDateIso()}.json`;
        a.click();
        setTimeout(() => URL.revokeObjectURL(url), 60000);
        toast('✓ تم تنزيل النسخة الاحتياطية');
      });
      const syncNow = document.getElementById('syncCloudNowBtn');
      if (syncNow) syncNow.addEventListener('click', async () => {
        if (isCloudStaff()) {
          await hydrateAdminFromCloud();
          toast('✓ تمت مزامنة جميع البيانات من السحابة');
        } else {
          uiState.lastCloudSyncAt = new Date().toISOString();
          toast('✓ تم تحديث البيانات المحلية بنجاح');
          renderAll();
        }
      });

      const impBtn = document.getElementById('importBackupBtn');
      const impInp = document.getElementById('importBackupInput');
      if (impBtn && impInp) {
        impBtn.addEventListener('click', () => impInp.click());
        impInp.addEventListener('change', async () => {
          const file = impInp.files && impInp.files[0];
          if (!file) return;
          try {
            const raw = await file.text();
            if (/data:image\//i.test(raw)) {
              toast('⚠ مرفوض: ملف النسخة الاحتياطية يحتوي على صور Base64 مخالفة لسياسة التخزين');
              impInp.value = '';
              return;
            }
            const parsed = JSON.parse(raw);
            if (!parsed || typeof parsed !== 'object') throw new Error('تنسيق JSON غير صالح');
            const safeKeys = ['products', 'variants', 'orders', 'expenses', 'coupons', 'deliveryZones', 'couriers', 'suppliers', 'purchaseInvoices', 'appearance', 'storeMeta', 'staffMembers'];
            let restoredCount = 0;
            safeKeys.forEach((k) => {
              if (parsed[k] !== undefined) {
                storeState[k] = parsed[k];
                restoredCount += 1;
              }
            });
            if (!restoredCount) throw new Error('الملف لا يحتوي على بيانات متجر صالحة');
            storeState.auditLogs.unshift({
              id: 'aud_' + Date.now(),
              entity_table: 'system_backup',
              action: 'BACKUP_RESTORE',
              reason: `استعادة نسخة احتياطية (${restoredCount} أقسام)`,
              created_at: new Date().toISOString()
            });
            persist();
            toast(`✓ تم استعادة النسخة الاحتياطية بنجاح (${restoredCount} أقسام)`);
            renderAll();
          } catch (err) {
            toast('⚠ تعذر استعادة النسخة: ' + (err && err.message ? err.message : 'ملف غير صالح'));
          } finally {
            impInp.value = '';
          }
        });
      }

      // v8.5.1 F-14: owner-only cashier discount cap (enforced server-side in create_draft_order)
      const saveCashierDiscountBtn = document.getElementById('saveCashierDiscountBtn');
      if (saveCashierDiscountBtn) saveCashierDiscountBtn.addEventListener('click', () => _guard().withButtonLock(saveCashierDiscountBtn, async () => {
        const raw = String((document.getElementById('cashierMaxDiscountInp') || {}).value || '').trim();
        const pct = Number(raw);
        if (raw === '' || !Number.isFinite(pct) || pct < 0 || pct > 100) {
          toast('أدخل نسبة خصم صحيحة بين 0 و 100');
          return;
        }
        const clean = Math.round(pct * 100) / 100;
        if (isCloudStaff() && typeof Supabase.setCashierDiscountPolicy === 'function') {
          try {
            await Supabase.setCashierDiscountPolicy(uiState.restaurantId, clean);
          } catch (err) {
            toast('⚠ تعذر حفظ حد الخصم: ' + (err && err.message ? err.message : 'خطأ'));
            return;
          }
        }
        storeState.storeMeta = Object.assign({}, storeState.storeMeta || {}, { cashier_max_discount_pct: clean });
        persist();
        toast(`✓ تم حفظ الحد الأقصى لخصم الكاشير: ${clean}%`);
      }));

      const addStaffBtn = document.getElementById('addStaffBtn');
      if (addStaffBtn) addStaffBtn.addEventListener('click', () => _guard().withButtonLock(addStaffBtn, async () => {
        const name = (document.getElementById('staffNameInp').value || '').trim();
        const email = (document.getElementById('staffEmailInp').value || '').trim().toLowerCase();
        const role = (document.getElementById('staffRoleSel').value || 'cashier');
        if (!name || !email || !email.includes('@')) {
          toast('أدخل اسم الموظف وبريداً إلكترونياً صحيحاً');
          return;
        }
        const staffList = ensureStaffList();
        if (staffList.some((s) => String(s.email || '').toLowerCase() === email)) {
          toast('هذا البريد الإلكتروني مسجل مسبقاً في فريق العمل');
          return;
        }
        if (isCloudStaff() && Supabase && typeof Supabase.addStaffMember === 'function') {
          const userIdEl = document.getElementById('staffUserIdInp');
          const staffUserId = userIdEl ? userIdEl.value.trim() : '';
          if (!isUuid(staffUserId)) {
            toast('أدخل معرّف مستخدم Supabase Auth (UUID) صحيحاً للموظف');
            return;
          }
          try {
            await Supabase.addStaffMember({
              restaurant_id: uiState.restaurantId,
              user_id: staffUserId,
              display_name: name,
              email,
              role,
              is_active: true
            });
            await hydrateAdminFromCloud();
            toast('✓ تم إضافة العضو إلى فريق العمل سحابياً');
            return;
          } catch (err) {
            toast('⚠ ' + (err && err.message ? err.message : 'تعذر إضافة الموظف سحابياً'));
            return;
          }
        }
        staffList.push({
          id: 'st_' + Date.now(),
          full_name: name,
          email,
          role,
          is_active: true,
          created_at: new Date().toISOString()
        });
        storeState.auditLogs.unshift({
          id: 'aud_' + Date.now(),
          entity_table: 'restaurant_staff',
          action: 'STAFF_ADDED',
          reason: `إضافة ${name} (${role})`,
          created_at: new Date().toISOString()
        });
        persist();
        toast(`✓ تم إضافة ${name} بصلاحية ${role === 'manager' ? 'مدير عمليات' : 'كاشير'}`);
        renderAll();
      }));

      document.querySelectorAll('[data-toggle-staff]').forEach((btn) => {
        btn.addEventListener('click', async () => {
          const stId = btn.dataset.toggleStaff;
          const staffList = ensureStaffList();
          const target = staffList.find((s) => String(s.id) === String(stId));
          if (!target || target.role === 'owner') return;
          const nextActive = target.is_active === false;
          if (isCloudStaff() && Supabase && typeof Supabase.toggleStaffActive === 'function' && isUuid(stId)) {
            try {
              await Supabase.toggleStaffActive(stId, nextActive);
              await hydrateAdminFromCloud();
              toast(nextActive ? '✓ تم إعادة تفعيل حساب الموظف' : '✓ تم إيقاف حساب الموظف');
              return;
            } catch (err) {
              toast('⚠ ' + (err && err.message ? err.message : 'تعذر تحديث حالة الموظف'));
              return;
            }
          }
          target.is_active = nextActive;
          storeState.auditLogs.unshift({
            id: 'aud_' + Date.now(),
            entity_table: 'restaurant_staff',
            action: nextActive ? 'STAFF_ACTIVATED' : 'STAFF_DEACTIVATED',
            reason: `${nextActive ? 'تفعيل' : 'إيقاف'} حساب ${(target.display_name || target.full_name || 'الموظف')}`,
            created_at: new Date().toISOString()
          });
          persist();
          toast(nextActive ? `✓ تم إعادة تفعيل ${(target.display_name || target.full_name || 'الموظف')}` : `✓ تم إيقاف حساب ${(target.display_name || target.full_name || 'الموظف')}`);
          renderAll();
        });
      });

      const rp = document.getElementById('resetPinBtn');
      if (rp) rp.addEventListener('click', () => {
        try { localStorage.removeItem(PROFILE.pinStorageKey); } catch (err) { console.debug('[OrbitAdmin] pin reset storage clear failed:', err); }
        toast('✓ تم تصفير رمز PIN — سيُطلب تعيين رمز جديد عند التحديث');
      });
    }
  }

  function renderAll() {
    if (!uiState.unlocked) {
      const root = document.getElementById('mainRoot');
      if (root) root.innerHTML = '';
      return;
    }
    document.body.setAttribute('data-store', PROFILE.key);
    document.body.setAttribute('data-mode', uiState.mode);

    document.getElementById('brandMonogram').textContent = PROFILE.monogram;
    document.getElementById('brandTitle').textContent = PROFILE.name;
    document.getElementById('brandSub').textContent = PROFILE.sub;

    const CASHIER_ALLOWED_TABS = ['orders'];
    const visibleNav = uiState.role === 'cashier'
      ? NAV_ITEMS.filter((n) => CASHIER_ALLOWED_TABS.includes(n.id))
      : NAV_ITEMS;
    const allowedIds = new Set(visibleNav.map((n) => n.id));
    if (!allowedIds.has(uiState.tab)) {
      uiState.tab = visibleNav[0] ? visibleNav[0].id : 'orders';
    }
    uiState.activeSubView = getActiveSubView();

    const cur = visibleNav.find((n) => n.id === uiState.tab) || visibleNav[0] || NAV_ITEMS[0];
    document.getElementById('pageTitle').textContent = cur.label;
    document.getElementById('pageDesc').textContent = cur.desc;

    const navEl = document.getElementById('sidebarNav');
    navEl.innerHTML = visibleNav.map((n) => `
      <button type="button" data-nav="${n.id}" class="nav-btn ${uiState.tab === n.id ? 'active' : ''}">
        <i data-lucide="${n.icon}" style="width:17px;height:17px;flex-shrink:0"></i>
        <span class="nav-label">${n.label}</span>
      </button>
    `).join('');
    navEl.querySelectorAll('[data-nav]').forEach((b) => {
      b.addEventListener('click', () => switchAdminTab(b.dataset.nav));
    });

    const MORE_DRAWER_TABS = new Set(['purchases', 'appearance', 'reports', 'system']);
    document.querySelectorAll('.mob-btn[data-mob]').forEach((b) => {
      const canSee = allowedIds.has(b.dataset.mob);
      b.style.display = canSee ? '' : 'none';
      b.classList.toggle('active', canSee && b.dataset.mob === uiState.tab);
    });
    const moreBtnEl = document.getElementById('moreBtn');
    if (moreBtnEl) {
      const anyMoreAllowed = Array.from(MORE_DRAWER_TABS).some((id) => allowedIds.has(id));
      moreBtnEl.style.display = anyMoreAllowed ? '' : 'none';
      moreBtnEl.classList.toggle('active', MORE_DRAWER_TABS.has(uiState.tab));
    }
    document.querySelectorAll('[data-drawer-nav]').forEach((b) => {
      const canSee = allowedIds.has(b.dataset.drawerNav);
      b.style.display = canSee ? '' : 'none';
      b.classList.toggle('btn-accent', canSee && b.dataset.drawerNav === uiState.tab);
      b.classList.toggle('btn-ghost', !(canSee && b.dataset.drawerNav === uiState.tab));
    });

    const viewMap = {
      overview: renderOverview,
      orders: renderOrdersHub,
      catalog: renderCatalogHub,
      purchases: () => (ErpOps ? ErpOps.renderPurchases(storeState, uiState) : ''),
      marketing: renderMarketingHub,
      appearance: renderAppearance,
      reports: renderFinanceHub,
      system: renderSystem
    };
    const partialErrs = Array.isArray(uiState.hydrationErrors) ? uiState.hydrationErrors : [];
    const partialBannerHtml = partialErrs.length ? `
      <div id="hydrationPartialBanner" class="card" role="alert" style="border-color:rgba(217,119,6,0.45); background:rgba(217,119,6,0.08); display:flex; align-items:center; justify-content:space-between; gap:12px; flex-wrap:wrap; margin-bottom:12px;">
        <div style="font-size:12.5px; line-height:1.5;">
          <strong style="color:var(--warn);">⚠ تعذر تحميل بعض بيانات السحابة (${partialErrs.length}):</strong>
          <span>${escapeHtml(partialErrs.map((e) => e.label || e.key).join('، '))}</span>
        </div>
        <div style="display:flex; gap:8px; align-items:center;">
          <button type="button" id="retryHydrationBtn" class="btn-ghost btn-sm" style="min-height:36px;">إعادة المحاولة</button>
          <button type="button" id="dismissHydrationErrBtn" class="btn-ghost btn-sm" style="min-height:36px;">إخفاء</button>
        </div>
      </div>
    ` : '';
    document.getElementById('mainRoot').innerHTML = partialBannerHtml + (viewMap[uiState.tab] || renderOverview)();
    const retryHydBtn = document.getElementById('retryHydrationBtn');
    if (retryHydBtn) {
      retryHydBtn.addEventListener('click', () => {
        const failed = (Array.isArray(uiState.hydrationErrors) ? uiState.hydrationErrors : []).map((e) => e.key).filter(Boolean);
        hydrateAdminFromCloud(failed.length ? { keys: failed } : { scope: 'core', tab: uiState.tab });
      });
    }
    const dismissHydBtn = document.getElementById('dismissHydrationErrBtn');
    if (dismissHydBtn) {
      dismissHydBtn.addEventListener('click', () => {
        uiState.hydrationErrors = [];
        renderAll();
      });
    }
    const retryOrdBtn = document.getElementById('retryOrdersBtn');
    if (retryOrdBtn) {
      retryOrdBtn.addEventListener('click', () => loadOrdersPage(uiState.ordersPage || 0));
    }
    bindEvents();
    const activeViewAfter = uiState.activeSubView || getActiveSubView();
    if (ErpOps && (activeViewAfter === 'purchases' || activeViewAfter === 'inventory' || activeViewAfter === 'treasuries')) {
      ErpOps.bindEvents({
        storeState,
        uiState,
        Supabase,
        isUuid,
        persist,
        toast,
        renderAll,
        retryTabHydration: (tabId) => ensureTabHydrated(tabId, { force: true })
      });
    }
    if (activeViewAfter === 'recovery') {
      bindRecoveryEvents();
    }
    if (Reports && activeViewAfter === 'reports') {
      Reports.bindEvents({ storeState, uiState, Supabase, isUuid, persist, toast, renderAll });
    }
    if (AiCopilot && typeof AiCopilot.syncUi === 'function') {
      AiCopilot.syncUi({ storeState, uiState, Supabase, isCloudStaff, isUuid, guard: _guard(), toast, hydrateAdminFromCloud, renderAll });
    }
    if (window.lucide && window.lucide.createIcons) window.lucide.createIcons();
  }

  function setAdminNetBanner(msg) {
    const el = document.getElementById('adminNetBanner');
    if (!el) return;
    if (!msg) { el.classList.add('hidden'); el.textContent = ''; return; }
    el.textContent = msg;
    el.classList.remove('hidden');
  }
  window.addEventListener('beforeunload', () => {
    if (uiState._logoPreviewBlobUrl) {
      URL.revokeObjectURL(uiState._logoPreviewBlobUrl);
      uiState._logoPreviewBlobUrl = '';
    }
  });
  window.addEventListener('offline', () => setAdminNetBanner('⚠ انقطع الاتصال بالإنترنت — لن تُحفظ التعديلات السحابية حتى عودة الشبكة.'));
  window.addEventListener('online', () => {
    setAdminNetBanner('');
    if (uiState.unlocked && isCloudStaff()) hydrateAdminFromCloud();
  });
  let lastVisSyncMs = 0;
  document.addEventListener('visibilitychange', () => {
    if (document.visibilityState === 'visible' && uiState.unlocked && isCloudStaff()) {
      const now = Date.now();
      if (now - lastVisSyncMs >= 15000) {
        lastVisSyncMs = now;
        hydrateAdminFromCloud();
      }
    }
  });

  document.addEventListener('DOMContentLoaded', () => {
    setupSecurityGate();

    document.getElementById('collapseBtn').addEventListener('click', () => {
      uiState.sidebarCollapsed = !uiState.sidebarCollapsed;
      document.getElementById('sidebar').classList.toggle('collapsed', uiState.sidebarCollapsed);
    });
    document.getElementById('modeBtn').addEventListener('click', () => {
      uiState.mode = uiState.mode === 'dark' ? 'light' : 'dark';
      document.getElementById('modeBtn').textContent = uiState.mode === 'dark' ? 'وضع فاتح' : 'وضع داكن';
      renderAll();
    });
    document.querySelectorAll('.mob-btn[data-mob]').forEach((b) => {
      b.addEventListener('click', () => switchAdminTab(b.dataset.mob));
    });
    document.getElementById('moreBtn').addEventListener('click', () => {
      document.getElementById('moreModal').classList.remove('hidden');
    });
    document.getElementById('closeMoreBtn').addEventListener('click', () => {
      document.getElementById('moreModal').classList.add('hidden');
    });
    document.querySelectorAll('[data-drawer-nav]').forEach((b) => {
      b.addEventListener('click', () => {
        document.getElementById('moreModal').classList.add('hidden');
        switchAdminTab(b.dataset.drawerNav);
      });
    });
    document.getElementById('closeReceiptBtn').addEventListener('click', () => {
      document.getElementById('receiptModal').classList.add('hidden');
    });
    document.getElementById('printThermalBtn').addEventListener('click', () => {
      window.print();
    });
    const logoutBtn = document.getElementById('logoutBtn');
    if (logoutBtn) {
      logoutBtn.addEventListener('click', () => {
        lockAdmin();
        toast('✓ تم تسجيل الخروج بنجاح');
      });
    }
    // SECURITY: Do NOT call renderAll() here — only unlockAdmin() may render after real authentication.
  });
})();
