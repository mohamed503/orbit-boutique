/* Orbit Boutique — Storefront Application Controller (CSP-Safe, Zero Inline Scripts, Zero External CDN) */
(function () {
  'use strict';

  const DB = window.OrbitBoutiqueDB;
  const Engine = window.OrbitVariantsEngine;
  const Configurator = window.OrbitVariantConfigurator;

  let cfg = DB.getConfig();
  let products = DB.getProducts();
  let coupons = DB.getCoupons();
  let zones = DB.getZones();

  const CATALOG_PAGE_SIZE = 24;

  const state = {
    screen: 's1',
    slideIdx: 0,
    cat: 'الكل',
    subCatId: '',
    brandId: '',
    onlySale: false,
    search: '',
    onlyFavs: false,
    sort: 'default',
    visibleLimit: CATALOG_PAGE_SIZE,
    detailProd: products[0],
    detailVarIdx: 0,
    detailSizeIdx: 0,
    detailQty: 1,
    odooSelection: {},
    odooCustomTexts: {},
    dragging: false,
    dragX: 0,
    liked: new Set([products[0]?.id]),
    cart: [],
    coupon: null,
    selectedZoneId: zones[0]?.id || ''
  };

  let toastTimer = null;
  function toast(msg) {
    const el = document.getElementById('toast');
    if (!el) return;
    el.textContent = msg;
    el.classList.add('show');
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => el.classList.remove('show'), 2400);
  }

  function sanitizeHexColor(val) {
    const s = String(val || '').trim();
    return /^#[0-9a-fA-F]{3,8}$/.test(s) ? s : '#221B17';
  }

  function escapeHtml(s) {
    return String(s ?? '')
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;');
  }

  // v8.3.0-P2: Pure thumbnail resolver (100% backward compatible with legacy items lacking thumb; zero inline onerror)
  function getVariantThumbUrl(variant) {
    return (variant && (variant.thumb || variant.img)) || '';
  }

  function syncHeroLcpPriority(heroStyle) {
    const activeStyle = (heroStyle === 'arch' || heroStyle === 'dive') ? heroStyle : 'runway';
    const heroMap = {
      runway: document.getElementById('vaImg'),
      arch: document.getElementById('vcImg'),
      dive: document.getElementById('vbImg')
    };
    Object.keys(heroMap).forEach((styleKey) => {
      const img = heroMap[styleKey];
      if (!img) return;
      if (styleKey === activeStyle) {
        img.loading = 'eager';
        img.removeAttribute('loading');
        img.setAttribute('fetchpriority', 'high');
      } else {
        img.loading = 'lazy';
        img.setAttribute('loading', 'lazy');
        img.setAttribute('fetchpriority', 'low');
      }
    });
  }

  window.OrbitStorefrontHelpers = Object.assign(window.OrbitStorefrontHelpers || {}, {
    getVariantThumbUrl,
    syncHeroLcpPriority
  });

  function animateSlideElements() {
    ['vaImg', 'vcImg'].forEach((id) => {
      const el = document.getElementById(id);
      if (el && el.animate) {
        el.animate([{ opacity: 0.55 }, { opacity: 1 }], { duration: 650, easing: 'cubic-bezier(0.22, 1, 0.36, 1)' });
      }
    });
    ['vaTitle', 'vaSub'].forEach((id) => {
      const el = document.getElementById(id);
      if (el && el.animate) {
        el.animate(
          [{ transform: 'translateY(12px)', opacity: 0 }, { transform: 'translateY(0)', opacity: 1 }],
          { duration: 480, easing: 'cubic-bezier(0.22, 1, 0.36, 1)' }
        );
      }
    });
  }

  function applyStoreConfig() {
    cfg = DB.getConfig();
    products = DB.getProducts();
    coupons = DB.getCoupons();
    zones = DB.getZones();

    document.body.classList.toggle('theme-velvet', cfg.theme === 'velvet');
    document.getElementById('brandName').textContent = cfg.storeName;
    document.getElementById('recStoreTitle').textContent = cfg.storeName + ' // إيصال الطلب';
    document.querySelectorAll('.js-cta-label').forEach((el) => {
      el.textContent = cfg.ctaText || 'استكشف التشكيلة';
    });

    const activeHeroStyle = (cfg.heroStyle === 'arch' || cfg.heroStyle === 'dive') ? cfg.heroStyle : 'runway';
    document.getElementById('modeRunway').classList.toggle('active', activeHeroStyle === 'runway');
    document.getElementById('modeArch').classList.toggle('active', activeHeroStyle === 'arch');
    document.getElementById('modeDive').classList.toggle('active', activeHeroStyle === 'dive');
    syncHeroLcpPriority(activeHeroStyle);

    const diveP = products.find((p) => p.id === cfg.diveProductId) || products[products.length - 1];
    if (diveP) {
      document.getElementById('vbTitle').textContent = diveP.name;
      document.getElementById('vbImg').src = diveP.variants[0].img;
    }
    renderZonesSelect();
    renderSlide(false);
    if (window.OrbitStorefrontTheme && typeof window.OrbitStorefrontTheme.hydrate === 'function') {
      window.OrbitStorefrontTheme.hydrate(cfg, {
        getActiveBrandId: () => state.brandId,
        onSelectCategory: (catName) => {
          state.cat = catName;
          state.subCatId = '';
          state.onlySale = false;
          state.visibleLimit = CATALOG_PAGE_SIZE;
          renderCategories();
          renderCatalog();
          window.OrbitStorefrontTheme.scrollCatalogToGrid();
        },
        onSelectBrand: (brandId) => {
          state.brandId = state.brandId === brandId ? '' : brandId;
          state.visibleLimit = CATALOG_PAGE_SIZE;
          renderCatalog();
          applyStoreConfig();
          window.OrbitStorefrontTheme.scrollCatalogToGrid();
        }
      });
    }
  }

  function renderZonesSelect() {
    const sel = document.getElementById('custZone');
    if (!sel) return;
    sel.innerHTML = '';
    zones.forEach((z) => {
      const opt = document.createElement('option');
      opt.value = z.id;
      opt.textContent = `${z.name} (${z.fee} ${cfg.currency})`;
      sel.appendChild(opt);
    });
    if (!zones.some((z) => z.id === state.selectedZoneId) && zones[0]) {
      state.selectedZoneId = zones[0].id;
    }
    sel.value = state.selectedZoneId;
  }

  function renderSlide(animate) {
    const slides = cfg.heroSlides && cfg.heroSlides.length ? cfg.heroSlides : [];
    if (!slides.length) return;
    const sl = slides[state.slideIdx % slides.length];
    document.getElementById('vaImg').src = sl.img;
    document.getElementById('vaNum').textContent = sl.num || ('0' + (state.slideIdx + 1));
    document.getElementById('vaKicker').textContent = sl.kicker;
    document.getElementById('vaTitle').textContent = sl.title;
    document.getElementById('vaSub').textContent = sl.sub;
    document.getElementById('vaProg').style.width = (((state.slideIdx % slides.length) + 1) / slides.length * 100) + '%';

    document.getElementById('vcImg').src = sl.img;
    document.getElementById('vcKicker').textContent = sl.kicker;
    document.getElementById('vcTitle').textContent = sl.title.split('\n').join(' ');
    document.getElementById('vcSub').textContent = sl.sub;

    if (animate) animateSlideElements();
  }

  setInterval(() => {
    if (document.hidden) return;
    if (state.screen === 's1' && (cfg.heroStyle === 'runway' || cfg.heroStyle === 'arch')) {
      if (cfg.heroSlides && cfg.heroSlides.length) {
        state.slideIdx = (state.slideIdx + 1) % cfg.heroSlides.length;
        renderSlide(true);
      }
    }
  }, 5500);

  function goScreen(id) {
    state.screen = id;
    document.querySelectorAll('.screen').forEach((s) => s.classList.toggle('active', s.id === id));
    document.getElementById('minimalHeader').classList.toggle('on-catalog', id !== 's1');
  }

  // Catalog
  function renderSubCategories() {
    const subBox = document.getElementById('subCatPills');
    if (!subBox) return;
    subBox.innerHTML = '';
    const allCats = typeof DB.getCategories === 'function' ? DB.getCategories() : [];
    const parent = allCats.find((c) => c && !c.parent_id && c.name === state.cat);
    const subs = parent ? allCats.filter((c) => c && c.parent_id === parent.id && c.is_active !== false) : [];
    if (!subs.length) {
      subBox.classList.remove('has-subs');
      return;
    }
    subBox.classList.add('has-subs');
    const allBtn = document.createElement('button');
    allBtn.type = 'button';
    allBtn.className = 'subcat-pill ' + (!state.subCatId ? 'active' : '');
    allBtn.textContent = 'كل ' + parent.name;
    allBtn.addEventListener('click', () => {
      state.subCatId = '';
      state.visibleLimit = CATALOG_PAGE_SIZE;
      renderSubCategories();
      renderCatalog();
    });
    subBox.appendChild(allBtn);
    subs.forEach((sc) => {
      const sb = document.createElement('button');
      sb.type = 'button';
      sb.className = 'subcat-pill ' + (state.subCatId === sc.id ? 'active' : '');
      sb.textContent = sc.name;
      sb.addEventListener('click', () => {
        state.subCatId = sc.id;
        state.visibleLimit = CATALOG_PAGE_SIZE;
        renderSubCategories();
        renderCatalog();
      });
      subBox.appendChild(sb);
    });
  }

  function renderCategories() {
    const visibleProds = products.filter((p) => p && p.show_in_storefront !== false);
    const cats = ['الكل', ...new Set(visibleProds.map((p) => p.category).filter(Boolean))];
    const box = document.getElementById('catPills');
    box.innerHTML = '';
    cats.forEach((c) => {
      const b = document.createElement('button');
      b.type = 'button';
      b.className = 'cat-pill ' + (c === state.cat && !state.onlySale ? 'active' : '');
      b.textContent = c;
      b.addEventListener('click', () => {
        state.cat = c;
        state.subCatId = '';
        state.onlySale = false;
        state.visibleLimit = CATALOG_PAGE_SIZE;
        renderCategories();
        renderCatalog();
      });
      box.appendChild(b);
    });
    renderSubCategories();
  }

  function renderCatalog() {
    const grid = document.getElementById('catGrid');
    const q = state.search.trim().toLowerCase();
    let items = products.filter((p) => {
      if (!p || p.show_in_storefront === false) return false;
      const okCat = state.cat === 'الكل' || p.category === state.cat;
      const okSub = !state.subCatId || p.category_id === state.subCatId;
      const okBrand = !state.brandId || p.brand_id === state.brandId;
      const okSale = !state.onlySale || Boolean(p.is_on_sale) || Number(p.discount || 0) > 0;
      const okQ = !q || String(p.name || '').toLowerCase().includes(q) || String(p.category || '').toLowerCase().includes(q);
      const okFav = !state.onlyFavs || state.liked.has(p.id);
      const okStock = state.sort !== 'in_stock' || Number(p.stock == null ? 1 : p.stock) > 0;
      return okCat && okSub && okBrand && okSale && okQ && okFav && okStock;
    });
    if (state.sort === 'price_asc') items = items.slice().sort((a, b) => Number(a.price) - Number(b.price));
    else if (state.sort === 'price_desc') items = items.slice().sort((a, b) => Number(b.price) - Number(a.price));
    grid.innerHTML = '';
    if (!items.length) {
      const emptyBox = document.createElement('div');
      emptyBox.className = 'catalog-empty-state';
      emptyBox.setAttribute('data-catalog-empty', 'true');
      emptyBox.style.cssText = 'grid-column:1/-1; text-align:center; padding:36px 16px; color:var(--ink-muted); font-size:13.5px; display:flex; flex-direction:column; align-items:center; gap:14px;';
      const msgEl = document.createElement('div');
      msgEl.textContent = state.onlyFavs ? 'لم تحفظي قطعاً في المفضلة بعد.' : 'لا توجد قطع مطابقة لبحثك حالياً.';
      const resetBtn = document.createElement('button');
      resetBtn.type = 'button';
      resetBtn.id = 'resetCatalogFiltersBtn';
      resetBtn.className = 'cat-pill active';
      resetBtn.textContent = 'إعادة ضبط الفلاتر';
      resetBtn.addEventListener('click', () => {
        state.cat = 'الكل';
        state.subCatId = '';
        state.brandId = '';
        state.onlySale = false;
        state.search = '';
        state.onlyFavs = false;
        state.sort = 'default';
        state.visibleLimit = CATALOG_PAGE_SIZE;
        const searchEl = document.getElementById('searchInput');
        if (searchEl) searchEl.value = '';
        const favBtn = document.getElementById('dockFavs');
        if (favBtn) favBtn.classList.remove('active');
        const sortEl = document.getElementById('sortSelect');
        if (sortEl) sortEl.value = 'default';
        renderCategories();
        renderCatalog();
      });
      emptyBox.appendChild(msgEl);
      emptyBox.appendChild(resetBtn);
      grid.appendChild(emptyBox);
      document.getElementById('favCount').textContent = String(state.liked.size);
      return;
    }
    const visibleItems = items.slice(0, state.visibleLimit);
    visibleItems.forEach((p) => {
      const card = document.createElement('div');
      card.className = 'b-card';
      const liked = state.liked.has(p.id);
      const mode = p.displayMode === 'cutout' ? 'cutout' : 'portrait';
      const stQty = p.stock == null ? 5 : Number(p.stock);
      const stockBadge = stQty <= 0
        ? '<span class="stock-chip out">نفدت الكمية</span>'
        : (stQty <= 5 ? '<span class="stock-chip last">باقي ' + stQty + ' فقط</span>' : '');
      card.innerHTML =
        '<div class="b-media ' + mode + '">' +
          (p.discount ? '<span class="discount-chip mono">' + escapeHtml(p.discount) + '</span>' : '') +
          stockBadge +
          '<img src="' + escapeHtml(getVariantThumbUrl(p.variants && p.variants[0])) + '" alt="' + escapeHtml(p.name) + '" width="400" height="520" loading="lazy" decoding="async" />' +
        '</div>' +
        '<div class="b-name">' + escapeHtml(p.shortName) + '</div>' +
        '<div class="b-price mono">' + escapeHtml(p.price) + ' <small style="font-family:inherit; font-size:11.5px;">' + escapeHtml(cfg.currency) + '</small></div>' +
        '<button type="button" class="b-heart ' + (liked ? 'liked' : '') + '" aria-label="حفظ">' + (liked ? '♥' : '♡') + '</button>';
      card.addEventListener('click', (e) => {
        if (e.target.closest('.b-heart')) {
          if (state.liked.has(p.id)) state.liked.delete(p.id);
          else state.liked.add(p.id);
          renderCatalog();
          return;
        }
        openDetail(p.id);
      });
      grid.appendChild(card);
    });
    if (items.length > state.visibleLimit) {
      const remaining = items.length - visibleItems.length;
      const moreWrap = document.createElement('div');
      moreWrap.className = 'catalog-load-more-wrap';
      moreWrap.style.cssText = 'grid-column:1/-1; text-align:center; padding:18px 0 8px;';
      const moreBtn = document.createElement('button');
      moreBtn.type = 'button';
      moreBtn.id = 'catalogLoadMoreBtn';
      moreBtn.className = 'cat-pill active';
      moreBtn.style.cssText = 'padding:10px 24px; font-weight:600; cursor:pointer;';
      moreBtn.textContent = 'عرض المزيد (متبقي ' + remaining + ')';
      moreBtn.addEventListener('click', () => {
        state.visibleLimit += CATALOG_PAGE_SIZE;
        renderCatalog();
      });
      moreWrap.appendChild(moreBtn);
      grid.appendChild(moreWrap);
    }
    document.getElementById('favCount').textContent = String(state.liked.size);
  }

  function initOdooSelection(odooCfg) {
    state.odooSelection = {};
    state.odooCustomTexts = {};
    if (!odooCfg) return;
    const attrById = Object.fromEntries(odooCfg.attributes.map((a) => [a.id, a]));
    for (const line of odooCfg.lines) {
      const attr = attrById[line.attribute_id];
      if (!attr) continue;
      if (attr.create_variant === 'no_variant') {
        state.odooSelection[line.id] = [];
      } else {
        const firstPtav = odooCfg.ptavs.find((pt) => pt.attribute_line_id === line.id && pt.ptav_active !== false);
        if (firstPtav) state.odooSelection[line.id] = firstPtav.id;
      }
    }
  }

  function openDetail(prodId) {
    const p = products.find((x) => x.id === prodId) || products[0];
    if (!p) return;
    state.detailProd = p;
    state.detailVarIdx = 0;
    state.detailSizeIdx = 0;
    state.detailQty = 1;
    if (p.hasOdooVariants && Engine && Configurator) {
      initOdooSelection(DB.getOdooProductConfig(p.id));
    }
    renderDetail();
    goScreen('s3');
  }


  // ---- v8.2-P1: Free-Tier Daily Deduplicated Product Funnel & Campaign Resolver ----
  function trackProductFunnelOnce(productId, eventType) {
    try {
      if (!productId || !eventType) return;
      if (!window.OrbitSupabaseClient || !window.OrbitSupabaseClient.isConfigured()) return;
      const rid = DB.getCloudRestaurantId ? DB.getCloudRestaurantId() : null;
      if (!rid || typeof window.OrbitSupabaseClient.recordProductFunnelEvent !== 'function') return;
      const day = new Date().toISOString().slice(0, 10);
      const dedupeKey = 'orbit_funnel_v82:' + day + ':' + productId + ':' + eventType;
      if (sessionStorage.getItem(dedupeKey)) return;
      sessionStorage.setItem(dedupeKey, '1');
      window.OrbitSupabaseClient.recordProductFunnelEvent(rid, productId, eventType).catch(() => {});
    } catch (_fErr) {}
  }

  async function resolveCampaignShortLink(campCode) {
    try {
      const code = String(campCode || '').trim().toUpperCase();
      if (!code) return null;
      if (!window.OrbitSupabaseClient || !window.OrbitSupabaseClient.isConfigured()) return null;
      const rid = DB.getCloudRestaurantId ? DB.getCloudRestaurantId() : null;
      if (!rid || typeof window.OrbitSupabaseClient.resolveCampaignLanding !== 'function') return null;
      const sessKey = 'orbit_camp_resolved_v82:' + code;
      const cached = sessionStorage.getItem(sessKey);
      if (cached) {
        try { return JSON.parse(cached); } catch (_e) {}
      }
      const res = await window.OrbitSupabaseClient.resolveCampaignLanding(rid, code);
      if (res && res.ok) {
        sessionStorage.setItem(sessKey, JSON.stringify(res));
        try {
          const prev = JSON.parse(localStorage.getItem('orbit_fb_attr_v81') || '{}');
          localStorage.setItem('orbit_fb_attr_v81', JSON.stringify(Object.assign({}, prev, {
            utm_source: res.utm_source || prev.utm_source || 'facebook',
            utm_medium: res.utm_medium || prev.utm_medium || 'paid_social',
            utm_campaign: res.utm_campaign || code
          })));
        } catch (_aErr) {}
        return res;
      }
    } catch (_cErr) {}
    return null;
  }

  // ---- v8.2-P2: SEO / GEO schema.org JSON-LD & Store Policies (Strict CSP, Public Fields Only) ----
  let publicStorePolicies = null;

  function buildStoreJsonLd(storeMeta, policies, baseUrl) {
    const p = policies || {};
    const m = storeMeta || {};
    const url = String(p.canonical_url || baseUrl || (typeof location !== 'undefined' ? location.origin + location.pathname : '')).replace(/\/+$/, '');
    const obj = {
      '@context': 'https://schema.org',
      '@type': 'ClothingStore',
      name: String(p.store_name || m.name || 'أوربت بوتيك النسائي'),
      description: String(p.meta_description || p.store_tagline || 'أزياء نسائية وعبايات فاخرة في ليبيا'),
      url: url || undefined,
      priceRange: 'LYD',
      currenciesAccepted: 'LYD',
      paymentAccepted: String(p.payment_methods_summary || 'Cash on Delivery'),
      address: {
        '@type': 'PostalAddress',
        addressLocality: String(p.store_city || 'طرابلس'),
        addressCountry: String(p.store_country || 'LY')
      }
    };
    if (p.whatsapp_public) obj.telephone = String(p.whatsapp_public);
    return obj;
  }

  function buildProductJsonLd(product, odooCfg, storeMeta, baseUrl) {
    if (!product) return null;
    const m = storeMeta || {};
    const cleanBase = String(baseUrl || (typeof location !== 'undefined' ? location.origin + location.pathname : '')).replace(/\/+$/, '');
    const vars = (odooCfg && Array.isArray(odooCfg.variants)) ? odooCfg.variants : [];
    const prices = vars.map((v) => Number(v && v.price)).filter((n) => Number.isFinite(n) && n > 0);
    const basePrice = Number(product.price || 0);
    const minPrice = prices.length ? Math.min(...prices) : basePrice;
    const inStock = vars.length
      ? vars.some((v) => Number(v && v.stock_qty) > 0)
      : (product.inStock !== false);
    const img = (Array.isArray(product.variants) && product.variants[0] && product.variants[0].img) || product.img || '';
    return {
      '@context': 'https://schema.org',
      '@type': 'Product',
      sku: String(product.sku || product.id || ''),
      name: String(product.name || ''),
      description: String(product.desc || product.name || ''),
      image: img ? [String(img)] : undefined,
      brand: {
        '@type': 'Brand',
        name: String(m.name || 'أوربت بوتيك النسائي')
      },
      offers: {
        '@type': 'Offer',
        priceCurrency: 'LYD',
        price: (Number.isFinite(minPrice) ? minPrice : 0).toFixed(3),
        availability: inStock ? 'https://schema.org/InStock' : 'https://schema.org/OutOfStock',
        url: cleanBase ? `${cleanBase}/?product=${encodeURIComponent(String(product.id || ''))}` : undefined
      }
    };
  }

  function upsertJsonLdTag(id, dataObj) {
    try {
      if (typeof document === 'undefined' || !document.head || !dataObj) return;
      let el = document.getElementById(id);
      if (!el) {
        el = document.createElement('script');
        el.type = 'application/ld+json';
        el.id = id;
        document.head.appendChild(el);
      }
      el.textContent = JSON.stringify(dataObj);
    } catch (_seoErr) {}
  }

  function applyPublicPoliciesToDom(pol) {
    if (!pol || typeof document === 'undefined') return;
    publicStorePolicies = pol;
    const setTxt = (id, val) => {
      const node = document.getElementById(id);
      if (node && val) node.textContent = String(val);
    };
    setTxt('policyStoreTagline', pol.store_tagline);
    setTxt('policyDeliveryBody', pol.delivery_policy);
    setTxt('policyReturnBody', pol.return_exchange_policy);
    setTxt('policyPrivacyBody', pol.privacy_policy);
    setTxt('policyPaymentBody', pol.payment_methods_summary);
    if (pol.meta_description) {
      const metaDesc = document.querySelector('meta[name="description"]');
      if (metaDesc) metaDesc.setAttribute('content', String(pol.meta_description));
    }
    if (pol.jsonld_enabled !== false) {
      upsertJsonLdTag('orbitJsonLdStore', buildStoreJsonLd(cfg, pol));
    }
  }

  async function loadPublicStorePolicies() {
    try {
      const basePol = {
        store_name: cfg && cfg.storeName ? cfg.storeName : 'أوربت بوتيك النسائي',
        jsonld_enabled: true
      };
      if (window.OrbitSupabaseClient && window.OrbitSupabaseClient.isConfigured() && typeof window.OrbitSupabaseClient.getPublicStoreSeoAndPolicies === 'function') {
        const rid = DB.getCloudRestaurantId ? DB.getCloudRestaurantId() : null;
        if (rid) {
          const res = await window.OrbitSupabaseClient.getPublicStoreSeoAndPolicies(rid);
          if (res && res.ok) {
            applyPublicPoliciesToDom(res);
            return;
          }
        }
      }
      upsertJsonLdTag('orbitJsonLdStore', buildStoreJsonLd(cfg, basePol));
    } catch (_polErr) {}
  }

  if (typeof window !== 'undefined') {
    window.OrbitStorefrontSeoV82 = {
      buildStoreJsonLd,
      buildProductJsonLd
    };
  }

  function renderDetail() {
    const p = state.detailProd;
    if (!p) return;
    trackProductFunnelOnce(p.id, 'view');
    if (!publicStorePolicies || publicStorePolicies.jsonld_enabled !== false) {
      const prodOdoo = p.hasOdooVariants && Engine && Configurator ? DB.getOdooProductConfig(p.id) : null;
      upsertJsonLdTag('orbitJsonLdProduct', buildProductJsonLd(p, prodOdoo, cfg));
    }
    const odooCfg = p.hasOdooVariants && Engine && Configurator ? DB.getOdooProductConfig(p.id) : null;
    const frame = document.getElementById('s3Frame');
    frame.className = 's3-frame ' + (p.displayMode === 'cutout' ? 'cutout' : 'portrait');

    document.getElementById('s3Name').textContent = p.name;
    document.getElementById('s3Desc').textContent = p.desc;
    document.getElementById('s3Curr').textContent = cfg.currency;
    const discEl = document.getElementById('s3Disc');
    discEl.style.display = p.discount ? 'inline-block' : 'none';
    discEl.textContent = p.discount || '';
    document.getElementById('s3QtyVal').textContent = String(state.detailQty);
    document.getElementById('s3LikeBtn').textContent = state.liked.has(p.id) ? '♥' : '♡';
    document.getElementById('s3SizeGuide').textContent = 'دليل المقاسات: ' + (p.sizeGuide || 'قياسات قياسية دقيقة.');

    const sw = document.getElementById('s3Swatches');
    const sz = document.getElementById('s3Sizes');
    const metaBox = document.getElementById('s3VariantMeta');
    const extrasBox = document.getElementById('s3Extras');
    const buyBtn = document.getElementById('s3BuyBtn');

    sw.innerHTML = '';
    sz.innerHTML = '';
    extrasBox.innerHTML = '';

    if (odooCfg) {
      const attrById = Object.fromEntries(odooCfg.attributes.map((a) => [a.id, a]));
      const valById = Object.fromEntries(odooCfg.values.map((v) => [v.id, v]));
      const resolved = Configurator.resolveSelection(odooCfg, Engine, state.odooSelection, state.odooCustomTexts);

      // Update product preview image based on selected color ptav
      const selectedColorPtav = state.odooSelection.line_1;
      const colorVisual = p.variants.find((vr) => vr.id === selectedColorPtav) || p.variants[0];
      document.getElementById('s3Img').src = colorVisual.img;

      odooCfg.lines.forEach((line) => {
        const attr = attrById[line.attribute_id];
        if (!attr) return;
        const linePtavs = odooCfg.ptavs.filter((pt) => pt.attribute_line_id === line.id && pt.ptav_active !== false);

        if (attr.display_type === 'color') {
          linePtavs.forEach((pt) => {
            const val = valById[pt.attribute_value_id];
            const optState = Configurator.getOptionState(odooCfg, Engine, state.odooSelection, line.id, pt.id);
            const b = document.createElement('button');
            b.type = 'button';
            b.className = 's3-dot ' + (state.odooSelection[line.id] === pt.id ? 'active' : '');
            b.title = (val ? val.name : pt.id) + (pt.price_extra ? ` (+${pt.price_extra} ${cfg.currency})` : '');
            if (optState.excluded) b.style.opacity = '0.35';
            const swDot = document.createElement('span'); swDot.style.backgroundColor = sanitizeHexColor(val?.html_color); b.appendChild(swDot);
            b.addEventListener('click', () => {
              state.odooSelection[line.id] = pt.id;
              renderDetail();
            });
            sw.appendChild(b);
          });
        } else if (attr.create_variant === 'no_variant') {
          const wrap = document.createElement('div');
          wrap.className = 's3-extras-group';
          const lbl = document.createElement('div');
          lbl.className = 's3-extras-title';
          lbl.textContent = attr.name;
          wrap.appendChild(lbl);

          linePtavs.forEach((pt) => {
            const val = valById[pt.attribute_value_id];
            const selectedArr = Array.isArray(state.odooSelection[line.id]) ? state.odooSelection[line.id] : [];
            const checked = selectedArr.includes(pt.id);

            const row = document.createElement('label');
            row.className = 's3-extra-row';
            const chk = document.createElement('input');
            chk.type = 'checkbox';
            chk.checked = checked;
            chk.addEventListener('change', () => {
              const cur = Array.isArray(state.odooSelection[line.id]) ? [...state.odooSelection[line.id]] : [];
              if (chk.checked && !cur.includes(pt.id)) cur.push(pt.id);
              if (!chk.checked) {
                const idx = cur.indexOf(pt.id);
                if (idx >= 0) cur.splice(idx, 1);
                delete state.odooCustomTexts[pt.id];
              }
              state.odooSelection[line.id] = cur;
              renderDetail();
            });
            const txt = document.createElement('span');
            txt.textContent = (val ? val.name : pt.id) + (pt.price_extra ? ` (+${pt.price_extra} ${cfg.currency})` : '');
            row.appendChild(chk);
            row.appendChild(txt);
            wrap.appendChild(row);

            if (checked && val && val.is_custom) {
              const inp = document.createElement('input');
              inp.type = 'text';
              inp.className = 'r-input';
              inp.placeholder = 'اكتبي عبارة الإهداء هنا...';
              inp.value = state.odooCustomTexts[pt.id] || '';
              inp.addEventListener('input', (e) => {
                state.odooCustomTexts[pt.id] = e.target.value;
              });
              wrap.appendChild(inp);
            }
          });
          extrasBox.appendChild(wrap);
        } else {
          linePtavs.forEach((pt) => {
            const val = valById[pt.attribute_value_id];
            const optState = Configurator.getOptionState(odooCfg, Engine, state.odooSelection, line.id, pt.id);
            const b = document.createElement('button');
            b.type = 'button';
            b.className = 's3-sz ' + (state.odooSelection[line.id] === pt.id ? 'active' : '') + (optState.excluded ? ' excluded' : '');
            b.textContent = (val ? val.name : pt.id) + (pt.price_extra ? ` (+${pt.price_extra})` : '');
            b.addEventListener('click', () => {
              state.odooSelection[line.id] = pt.id;
              renderDetail();
            });
            sz.appendChild(b);
          });
        }
      });

      document.getElementById('s3Price').textContent = String(resolved.totalPrice);
      const skuText = resolved.matchedVariant
        ? `${resolved.matchedVariant.sku} · ${resolved.statusText}`
        : resolved.statusText;
      metaBox.textContent = skuText;
      metaBox.style.display = 'block';
      metaBox.className = 's3-variant-meta ' + (resolved.canAdd ? 'ok' : 'warn');

      const wlBox = document.getElementById('s3WaitlistBox');
      const wlLabel = document.getElementById('s3WaitlistVariantLabel');
      const wlMsg = document.getElementById('waitlistMsg');
      const isOutOfStockVariant = Boolean(
        !resolved.canAdd && resolved.matchedVariant && !resolved.matchedVariant.is_dynamic && Number(resolved.matchedVariant.stock_qty || 0) <= 0
      );
      state.waitlistTargetVariant = isOutOfStockVariant ? resolved.matchedVariant : null;

      buyBtn.disabled = !resolved.canAdd;
      buyBtn.style.opacity = resolved.canAdd ? '1' : '0.45';
      buyBtn.style.display = isOutOfStockVariant ? 'none' : '';
      buyBtn.textContent = resolved.canAdd
        ? `أضيفي للإيصال — ${(resolved.totalPrice * state.detailQty)} ${cfg.currency}`
        : resolved.statusText;

      if (wlBox) {
        wlBox.style.display = isOutOfStockVariant ? 'block' : 'none';
        if (wlLabel && isOutOfStockVariant) {
          const v = resolved.matchedVariant;
          wlLabel.textContent = [v.size, v.color, v.sku].filter(Boolean).join(' · ') || 'هذا الخيار';
        }
        if (wlMsg) { wlMsg.style.display = 'none'; wlMsg.textContent = ''; }
        const mem = (typeof state._loadCustomerMemory === 'function') ? state._loadCustomerMemory() : null;
        const wlPhoneEl = document.getElementById('waitlistPhoneInp');
        const wlNameEl = document.getElementById('waitlistNameInp');
        if (wlPhoneEl && !wlPhoneEl.value && mem && mem.phone) wlPhoneEl.value = mem.phone;
        if (wlNameEl && !wlNameEl.value && mem && mem.name) wlNameEl.value = mem.name;
      }
      return;
    }

    // Standard non-Odoo product fallback
    const v = p.variants[state.detailVarIdx] || p.variants[0];
    document.getElementById('s3Img').src = v.img;
    document.getElementById('s3Price').textContent = String(p.price);
    metaBox.style.display = 'none';
    const wlBoxStd = document.getElementById('s3WaitlistBox');
    if (wlBoxStd) wlBoxStd.style.display = 'none';
    state.waitlistTargetVariant = null;
    buyBtn.style.display = '';
    buyBtn.disabled = false;
    buyBtn.style.opacity = '1';
    buyBtn.textContent = 'أضيفي للإيصال — ' + (p.price * state.detailQty) + ' ' + cfg.currency;

    p.variants.forEach((vr, i) => {
      const b = document.createElement('button');
      b.type = 'button';
      b.className = 's3-dot ' + (i === state.detailVarIdx ? 'active' : '');
      const swDot = document.createElement('span'); swDot.style.backgroundColor = sanitizeHexColor(vr.colorHex); b.appendChild(swDot);
      b.addEventListener('click', () => {
        state.detailVarIdx = i;
        renderDetail();
      });
      sw.appendChild(b);
    });

    p.sizes.forEach((s, i) => {
      const b = document.createElement('button');
      b.type = 'button';
      b.className = 's3-sz ' + (i === state.detailSizeIdx ? 'active' : '');
      b.textContent = s;
      b.addEventListener('click', () => {
        state.detailSizeIdx = i;
        renderDetail();
      });
      sz.appendChild(b);
    });
  }

  function calcTotals() {
    const sub = Number(state.cart.reduce((s, c) => s + Number(c.price || 0) * Number(c.qty || 0), 0).toFixed(3));
    let disc = 0;
    const activeZone = zones.find((z) => z.id === state.selectedZoneId) || zones[0];
    let ship = sub > 0 ? Number(Number(activeZone ? activeZone.fee : (cfg.deliveryFee || 15)).toFixed(3)) : 0;
    if (sub > 0 && activeZone && activeZone.free_threshold != null && Number(activeZone.free_threshold) > 0 && sub >= Number(activeZone.free_threshold)) {
      ship = 0;
    }
    if (state.coupon && sub > 0) {
      const minOrd = Number(state.coupon.minOrder || state.coupon.min_order_amount || 0);
      const cType = state.coupon.type || state.coupon.discount_type || '';
      const cVal = Number(state.coupon.value ?? state.coupon.discount_value ?? 0);
      if (state.coupon.freeDelivery || cType === 'freeship') {
        if (sub >= minOrd) ship = 0;
      } else if (cType === 'percent') {
        if (sub >= minOrd) {
          disc = Math.min(sub, Number((sub * cVal / 100).toFixed(3)));
        }
      } else if (cType === 'fixed') {
        if (sub >= minOrd) {
          disc = Math.min(sub, Number(cVal.toFixed(3)));
        }
      } else if (cType === 'buy_x_get_y') {
        if (sub >= minOrd) {
          const buyQty = Math.max(0, Number(state.coupon.buy_qty || 0));
          const getQty = Math.max(0, Number(state.coupon.get_qty || 0));
          const getPct = Math.min(100, Math.max(0, Number(state.coupon.get_discount_pct != null ? state.coupon.get_discount_pct : 100)));
          const groupSize = buyQty + getQty;
          if (buyQty > 0 && getQty > 0 && getPct > 0) {
            const unitPrices = [];
            state.cart.forEach((ci) => {
              const q = Math.min(100, Math.max(0, Number(ci.qty || 0)));
              const pr = Math.max(0, Number(Number(ci.price || 0).toFixed(3)));
              for (let i = 0; i < q; i += 1) unitPrices.push(pr);
            });
            if (unitPrices.length >= groupSize) {
              unitPrices.sort((a, b) => a - b);
              const freeUnits = Math.floor(unitPrices.length / groupSize) * getQty;
              let bxgy = 0;
              for (let i = 0; i < Math.min(freeUnits, unitPrices.length); i += 1) {
                bxgy = Number((bxgy + Number((unitPrices[i] * (getPct / 100)).toFixed(3))).toFixed(3));
              }
              disc = Math.min(sub, bxgy);
            }
          }
        }
      } else if (typeof state.coupon.discountAmount === 'number') {
        if (sub >= minOrd) {
          disc = Math.min(sub, Number(Number(state.coupon.discountAmount || 0).toFixed(3)));
        }
      }
    }
    const total = Math.max(0, Number((sub - disc + ship).toFixed(3)));
    return { sub, disc, ship, total, zoneName: activeZone ? activeZone.name : '' };
  }

  function updateCartUI() {
    document.getElementById('badgeNav').textContent = String(state.cart.reduce((s, c) => s + c.qty, 0));
    const list = document.getElementById('receiptList');
    list.innerHTML = '';
    if (!state.cart.length) {
      list.innerHTML = '<div style="text-align:center; padding:12px 0; font-size:12px; color:#777;">حقيبة التسوق فارغة حالياً</div>';
    } else {
      state.cart.forEach((it, idx) => {
        const row = document.createElement('div');
        row.className = 'r-row';
        const subLabel = it.variant_label ? it.variant_label : `${it.color} · مقاس ${it.size}`;
        row.innerHTML =
          '<img src="' + escapeHtml(getVariantThumbUrl(it)) + '" alt="" width="44" height="44" loading="lazy" decoding="async" />' +
          '<div><div style="font-size:12px; font-weight:700;">' + escapeHtml(it.name) + '</div>' +
          '<div style="font-size:10.5px; color:#666;">' + escapeHtml(subLabel) + '</div>' +
          '<div class="cart-qty-ctrl">' +
            '<button type="button" class="cart-qty-btn" data-cart-dec="' + idx + '" aria-label="إنقاص">−</button>' +
            '<span class="mono" style="font-size:12px; font-weight:700; min-width:18px; text-align:center;">' + escapeHtml(it.qty) + '</span>' +
            '<button type="button" class="cart-qty-btn" data-cart-inc="' + idx + '" aria-label="زيادة">+</button>' +
            '<button type="button" class="cart-rm-btn" data-cart-rm="' + idx + '">حذف</button>' +
          '</div></div>' +
          '<div class="mono" style="font-size:12px; font-weight:700;">' + Number(it.price * it.qty).toFixed(3) + ' ' + escapeHtml(cfg.currency) + '</div>';
        list.appendChild(row);
      });
      list.querySelectorAll('[data-cart-inc]').forEach((b) => {
        b.addEventListener('click', () => {
          const idx = Number(b.dataset.cartInc);
          const item = state.cart[idx];
          if (!item) return;
          let maxStock = 100;
          if (item.variant_id && typeof DB.getOdooProductConfig === 'function') {
            const oCfg = DB.getOdooProductConfig(item.productId);
            const vObj = oCfg && Array.isArray(oCfg.variants) ? oCfg.variants.find((v) => v.id === item.variant_id) : null;
            if (vObj && !vObj.is_dynamic) {
              maxStock = Math.min(100, Math.max(0, Number(vObj.stock_qty || 0)));
            }
          }
          if (item.qty >= maxStock) {
            toast(`الحد الأقصى المتاح في المخزون هو ${maxStock}`);
            return;
          }
          item.qty += 1;
          updateCartUI();
        });
      });
      list.querySelectorAll('[data-cart-dec]').forEach((b) => {
        b.addEventListener('click', () => {
          const idx = Number(b.dataset.cartDec);
          if (state.cart[idx]) {
            if (state.cart[idx].qty > 1) state.cart[idx].qty -= 1;
            else state.cart.splice(idx, 1);
            updateCartUI();
          }
        });
      });
      list.querySelectorAll('[data-cart-rm]').forEach((b) => {
        b.addEventListener('click', () => {
          const idx = Number(b.dataset.cartRm);
          state.cart.splice(idx, 1);
          updateCartUI();
        });
      });
    }
    const t = calcTotals();
    document.getElementById('rSub').textContent = Number(t.sub).toFixed(3) + ' ' + cfg.currency;
    document.getElementById('rShip').textContent = t.ship === 0 && t.sub > 0 ? 'مجاني' : (Number(t.ship).toFixed(3) + ' ' + cfg.currency);
    document.getElementById('rTotal').textContent = Number(t.total).toFixed(3) + ' ' + cfg.currency;
    const cNote = document.getElementById('couponNote');
    if (cNote && state.coupon) {
      if (t.sub <= 0) {
        cNote.textContent = '';
      } else if (t.disc > 0) {
        cNote.textContent = '✓ تم تفعيل: ' + (state.coupon.label || state.coupon.code) + ' (خصم ' + Number(t.disc).toFixed(3) + ' ' + cfg.currency + ')';
      } else if (state.coupon.freeDelivery || state.coupon.type === 'freeship') {
        cNote.textContent = '✓ تم تفعيل: ' + (state.coupon.label || state.coupon.code);
      } else {
        const minOrd = Number(state.coupon.minOrder || state.coupon.min_order_amount || 0);
        cNote.textContent = minOrd > t.sub ? ('الحد الأدنى للكوبون ' + minOrd.toFixed(3) + ' ' + cfg.currency) : '';
      }
    }
  }

  function toggleReceipt(open) {
    document.getElementById('receiptOverlay').classList.toggle('open', open);
    if (open) document.getElementById('rStamp').style.display = 'none';
  }

  function bindEvents() {
    document.getElementById('brandHomeBtn').addEventListener('click', () => goScreen('s1'));
    document.getElementById('dockHome').addEventListener('click', () => goScreen('s1'));
    document.querySelectorAll('.js-enter-store').forEach((b) => b.addEventListener('click', () => goScreen('s2')));
    document.getElementById('searchInput').addEventListener('input', (e) => {
      state.search = e.target.value;
      state.visibleLimit = CATALOG_PAGE_SIZE;
      renderCatalog();
    });
    const dockFavs = document.getElementById('dockFavs');
    if (dockFavs) {
      dockFavs.addEventListener('click', () => {
        state.onlyFavs = !state.onlyFavs;
        state.visibleLimit = CATALOG_PAGE_SIZE;
        dockFavs.classList.toggle('active', state.onlyFavs);
        renderCatalog();
        toast(state.onlyFavs ? 'عرض القطع المفضلة فقط ♥' : 'عرض كل التشكيلة');
      });
    }
    const sortSel = document.getElementById('sortSelect');
    if (sortSel) {
      sortSel.addEventListener('change', (e) => {
        state.sort = e.target.value;
        state.visibleLimit = CATALOG_PAGE_SIZE;
        renderCatalog();
      });
    }
    const openTrackBtn = document.getElementById('openTrackBtn');
    const closeTrackBtn = document.getElementById('closeTrackBtn');
    const trackOverlay = document.getElementById('trackOverlay');
    const doTrackBtn = document.getElementById('doTrackBtn');
    if (openTrackBtn && trackOverlay) openTrackBtn.addEventListener('click', () => trackOverlay.classList.add('open'));
    if (closeTrackBtn && trackOverlay) closeTrackBtn.addEventListener('click', () => trackOverlay.classList.remove('open'));
    const openPoliciesBtn = document.getElementById('openPoliciesBtn');
    const closePolicyBtn = document.getElementById('closePolicyBtn');
    const policyOverlay = document.getElementById('policyOverlay');
    if (openPoliciesBtn && policyOverlay) openPoliciesBtn.addEventListener('click', () => policyOverlay.classList.add('open'));
    if (closePolicyBtn && policyOverlay) closePolicyBtn.addEventListener('click', () => policyOverlay.classList.remove('open'));
    if (policyOverlay) policyOverlay.addEventListener('click', (e) => { if (e.target === policyOverlay) policyOverlay.classList.remove('open'); });
    loadPublicStorePolicies();
    function buildLocalTimeline(status) {
      const st = String(status || 'pending').toLowerCase();
      const idxMap = { pending: 1, accepted: 2, confirmed: 2, preparing: 3, out_for_delivery: 4, shipped: 4, delivered: 5 };
      const idx = idxMap[st] || 0;
      const steps = [
        { step: 1, key: 'pending', label: 'تم استلام الطلب' },
        { step: 2, key: 'accepted', label: 'تم تأكيد الطلب' },
        { step: 3, key: 'preparing', label: 'قيد التجهيز والتغليف' },
        { step: 4, key: 'out_for_delivery', label: 'مع المندوب للتوصيل' },
        { step: 5, key: 'delivered', label: 'تم التسليم بنجاح' }
      ];
      return steps.map((s) => ({ ...s, done: idx >= s.step, current: idx === s.step }));
    }

    function renderTrackingTimelineHtml(timeline, isTerminalIssue, statusLabel) {
      const steps = Array.isArray(timeline) && timeline.length ? timeline : [];
      if (isTerminalIssue) {
        return '<div style="padding:8px 10px; border-radius:8px; background:rgba(220,38,38,0.09); color:#b91c1c; font-weight:700; font-size:12px;">حالة الطلب: ' + escapeHtml(statusLabel) + '</div>';
      }
      return '<div style="display:flex; flex-direction:column; gap:6px; margin-top:4px; padding-top:6px; border-top:1px dashed rgba(0,0,0,0.12);">' +
        steps.map((s) => {
          const dotColor = s.done ? '#15803d' : '#cbd5e1';
          const textWeight = s.current ? '700' : (s.done ? '600' : '400');
          const textColor = s.done ? '#111827' : '#6b7280';
          return '<div style="display:flex; align-items:center; gap:8px; font-size:12px; color:' + textColor + '; font-weight:' + textWeight + ';">' +
            '<span style="width:18px; height:18px; border-radius:50%; display:inline-flex; align-items:center; justify-content:center; font-size:10px; color:#fff; background:' + dotColor + ';">' + (s.done ? '✓' : s.step) + '</span>' +
            '<span>' + escapeHtml(s.label) + (s.current ? ' (الحالة الحالية)' : '') + '</span>' +
          '</div>';
        }).join('') +
      '</div>';
    }

    async function executePublicTrack() {
      const code = String((document.getElementById('trackCodeInp') && document.getElementById('trackCodeInp').value) || '').trim().toUpperCase();
      const phoneLast4 = String((document.getElementById('trackPhoneLast4Inp') && document.getElementById('trackPhoneLast4Inp').value) || '')
        .replace(/[٠-٩]/g, (d) => String('٠١٢٣٤٥٦٧٨٩'.indexOf(d)))
        .replace(/\D/g, '')
        .slice(-4);
      const box = document.getElementById('trackResult');
      if (!box) return;
      if (!code || code.length < 1) { box.textContent = 'يرجى إدخال كود تتبع أو رقم طلب صحيح.'; return; }
      box.textContent = 'جاري البحث عن طلبك...';
      const STATUS_AR = {
        pending: 'بانتظار التأكيد', accepted: 'تم التأكيد', confirmed: 'تم التأكيد',
        preparing: 'جاري التجهيز والتغليف', out_for_delivery: 'خرج مع المندوب للتوصيل',
        shipped: 'خرج مع المندوب للتوصيل', delivered: 'تم التسليم بنجاح ✓',
        delivery_failed: 'تعذر التوصيل', failed_delivery: 'تعذر التوصيل', cancelled: 'ملغي'
      };
      try {
        if (DB.isCloudActive && DB.isCloudActive() && window.OrbitSupabaseClient && window.OrbitSupabaseClient.trackOrderPublic) {
          const ctx = DB.getCloudContext();
          const res = await window.OrbitSupabaseClient.trackOrderPublic(ctx.restaurant.id, code, phoneLast4);
          if (!res || !res.ok || !res.order) {
            box.textContent = (res && res.error) || 'لم يتم العثور على طلب مطابق.';
            return;
          }
          const o = res.order;
          const stLabel = STATUS_AR[o.status] || o.status;
          const timeline = Array.isArray(o.timeline) && o.timeline.length ? o.timeline : buildLocalTimeline(o.status);
          box.innerHTML =
            '<div style="padding:10px; border:1px solid rgba(0,0,0,0.14); border-radius:10px; display:flex; flex-direction:column; gap:6px;">' +
              '<div style="display:flex; justify-content:space-between;"><strong class="mono">' + escapeHtml(o.order_number) + '</strong><strong>' + escapeHtml(stLabel) + '</strong></div>' +
              (o.tracking_code ? '<div class="mono" style="font-size:11px; color:#555;">كود التتبع: ' + escapeHtml(o.tracking_code) + '</div>' : '') +
              (o.delivery_zone ? '<div>المنطقة: ' + escapeHtml(o.delivery_zone) + '</div>' : '') +
              '<div class="mono">الإجمالي: ' + Number(o.total || 0).toFixed(3) + ' د.ل · المتبقي عند الاستلام: <strong>' + Number(o.cod_due || 0).toFixed(3) + ' د.ل</strong></div>' +
              renderTrackingTimelineHtml(timeline, Boolean(o.is_terminal_issue), stLabel) +
            '</div>';
          return;
        }
        // Local preview fallback
        const erp = JSON.parse(localStorage.getItem(DB.KEYS.ERP_STATE) || 'null');
        const found = erp && Array.isArray(erp.orders)
          ? erp.orders.find((o) => String(o.order_number || '').toUpperCase() === code || String(o.tracking_code || '').toUpperCase() === code)
          : null;
        if (!found) { box.textContent = 'لم يتم العثور على طلب بهذا الكود.'; return; }
        const stLabel = STATUS_AR[found.status] || found.status;
        const isIssue = found.status === 'cancelled' || found.status === 'delivery_failed' || found.status === 'failed_delivery';
        box.innerHTML =
          '<div style="padding:10px; border:1px solid rgba(0,0,0,0.14); border-radius:10px; display:flex; flex-direction:column; gap:6px;">' +
            '<div style="display:flex; justify-content:space-between;"><strong class="mono">' + escapeHtml(found.order_number) + '</strong><strong>' + escapeHtml(stLabel) + '</strong></div>' +
            (found.delivery_zone ? '<div>المنطقة: ' + escapeHtml(found.delivery_zone) + '</div>' : '') +
            '<div class="mono">الإجمالي: ' + Number(found.total || 0).toFixed(3) + ' د.ل</div>' +
            renderTrackingTimelineHtml(buildLocalTimeline(found.status), isIssue, stLabel) +
          '</div>';
      } catch (err) {
        box.textContent = err.message || 'تعذر تتبع الطلب حالياً.';
      }
    }
    state._executePublicTrack = executePublicTrack;
    if (doTrackBtn) {
      doTrackBtn.addEventListener('click', executePublicTrack);
    }
    document.getElementById('dockDetail').addEventListener('click', () => openDetail(state.detailProd.id));
    document.getElementById('s3Back').addEventListener('click', () => goScreen('s2'));
    document.getElementById('s3LikeBtn').addEventListener('click', () => {
      const id = state.detailProd.id;
      if (state.liked.has(id)) state.liked.delete(id);
      else state.liked.add(id);
      renderDetail();
      renderCatalog();
    });
    document.getElementById('s3QtyInc').addEventListener('click', () => {
      let maxStock = 100;
      const p = state.detailProd;
      if (p && p.hasOdooVariants && Engine && Configurator && typeof DB.getOdooProductConfig === 'function') {
        try {
          const odooCfg = DB.getOdooProductConfig(p.id);
          const resolved = Configurator.resolveSelection(odooCfg, Engine, state.odooSelection, state.odooCustomTexts);
          const vObj = resolved && resolved.variant;
          if (vObj && !vObj.is_dynamic) {
            maxStock = Math.min(100, Math.max(1, Number(vObj.stock_qty || 0)));
          }
        } catch (_e) {}
      }
      if (state.detailQty >= maxStock) {
        toast(`الحد الأقصى المتاح في المخزون هو ${maxStock}`);
        return;
      }
      state.detailQty += 1;
      renderDetail();
    });
    document.getElementById('s3QtyDec').addEventListener('click', () => {
      state.detailQty = Math.max(1, state.detailQty - 1);
      renderDetail();
    });

    document.getElementById('s3BuyBtn').addEventListener('click', () => {
      const p = state.detailProd;
      if (!p) return;
      if (p.hasOdooVariants && Engine && Configurator) {
        try {
          const odooCfg = DB.getOdooProductConfig(p.id);
          const resolved = Configurator.resolveSelection(odooCfg, Engine, state.odooSelection, state.odooCustomTexts);
          const line = Configurator.buildCartLine(odooCfg, Engine, state.odooSelection, state.odooCustomTexts, state.detailQty);
          const colorVisual = (p.variants || []).find((vr) => vr.id === state.odooSelection.line_1) || (p.variants && p.variants[0]) || { img: '' };
          const customSig = line.custom_values && typeof line.custom_values === 'object'
            ? Object.keys(line.custom_values).sort().map((k) => `${k}=${String(line.custom_values[k] || '').trim()}`).join('|')
            : '';
          const key = line.variant_id + '::' + (line.no_variant_ptav_ids || []).join(',') + (customSig ? '::' + customSig : '');
          const vObj = resolved && resolved.variant
            ? resolved.variant
            : (odooCfg && Array.isArray(odooCfg.variants) ? odooCfg.variants.find((v) => v.id === line.variant_id) : null);
          const maxStock = (vObj && !vObj.is_dynamic) ? Math.min(100, Math.max(0, Number(vObj.stock_qty || 0))) : 100;
          const totalVariantInCart = state.cart
            .filter((c) => c.variant_id === line.variant_id)
            .reduce((s, c) => s + Number(c.qty || 0), 0);
          if (totalVariantInCart + line.qty > maxStock) {
            toast(`الحد الأقصى المتاح في المخزون هو ${maxStock}`);
            return;
          }
          const existing = state.cart.find((c) => c.key === key);
          if (existing) existing.qty += line.qty;
          else {
            state.cart.push({
              key,
              productId: p.id,
              variant_id: line.variant_id,
              sku: line.sku,
              barcode: line.barcode,
              name: p.name,
              variant_label: line.variant_label,
              price: line.unit_price,
              img: colorVisual.img,
              thumb: getVariantThumbUrl(colorVisual),
              qty: line.qty,
              selected_ptav_ids: resolved.variantCreatingIds,
              no_variant_ptav_ids: line.no_variant_ptav_ids,
              custom_values: line.custom_values
            });
          }
          updateCartUI();
          toggleReceipt(true);
        } catch (err) {
          toast(err.message || 'تعذر إضافة الصنف');
        }
        return;
      }

      const v = p.variants[state.detailVarIdx] || p.variants[0];
      const size = p.sizes[state.detailSizeIdx] || p.sizes[0];
      const key = p.id + '::' + v.id + '::' + size;
      const existing = state.cart.find((c) => c.key === key);
      if (existing) existing.qty += state.detailQty;
      else state.cart.push({ key, productId: p.id, name: p.name, color: v.name, size, price: p.price, img: v.img, thumb: getVariantThumbUrl(v), qty: state.detailQty });
      updateCartUI();
      toggleReceipt(true);
    });

    // Smooth CSS-based 3D card drag & rotate (Zero external GSAP CDN)
    const frameEl = document.getElementById('s3Frame');
    frameEl.style.transition = 'transform 0.45s cubic-bezier(0.22, 1, 0.36, 1)';
    frameEl.addEventListener('pointerdown', (e) => {
      state.dragging = true;
      state.dragX = e.clientX;
      frameEl.style.transition = 'transform 0.08s linear';
    });
    window.addEventListener('pointermove', (e) => {
      if (!state.dragging) return;
      const rot = Math.max(-32, Math.min(32, (e.clientX - state.dragX) * 0.3));
      frameEl.style.transform = `rotateY(${rot}deg)`;
    });
    window.addEventListener('pointerup', () => {
      if (!state.dragging) return;
      state.dragging = false;
      frameEl.style.transition = 'transform 0.55s cubic-bezier(0.22, 1, 0.36, 1)';
      frameEl.style.transform = 'rotateY(0deg)';
    });
    document.getElementById('rotateHandle').addEventListener('click', () => {
      if (frameEl.animate) {
        frameEl.animate(
          [
            { transform: 'rotateY(0deg)' },
            { transform: 'rotateY(22deg)' },
            { transform: 'rotateY(-22deg)' },
            { transform: 'rotateY(0deg)' }
          ],
          { duration: 1100, easing: 'ease-in-out' }
        );
      }
    });

    ['openCartBtn', 'dockCart'].forEach((id) => document.getElementById(id).addEventListener('click', () => {
      toggleReceipt(true);
      (state.cart || []).forEach((ci) => { if (ci && ci.prodId) trackProductFunnelOnce(ci.prodId, 'begin_checkout'); });
    }));
    document.getElementById('closeReceipt').addEventListener('click', () => toggleReceipt(false));

    const zoneSel = document.getElementById('custZone');
    if (zoneSel) {
      zoneSel.addEventListener('change', (e) => {
        state.selectedZoneId = e.target.value;
        updateCartUI();
      });
    }

    const CUST_MEM_KEY = 'orbit_women_customer_mem_v1';

    const FB_ATTR_KEY = 'orbit_fb_attr_v1';
    function captureFbAttribution() {
      try {
        const qs = new URLSearchParams(window.location.search || '');
        const nowMs = Date.now();
        let saved = null;
        try {
          const parsed = JSON.parse(localStorage.getItem(FB_ATTR_KEY) || 'null');
          if (parsed && parsed.ts && (nowMs - parsed.ts) < 90 * 24 * 3600 * 1000) saved = parsed;
        } catch (_e) {}
        const attr = saved || { ts: nowMs };
        if (!attr.fbp) {
          attr.fbp = 'fb.1.' + nowMs + '.' + Math.floor(1000000000 + Math.random() * 8999999999);
        }
        const fbclid = (qs.get('fbclid') || '').trim().slice(0, 150);
        if (fbclid) {
          attr.fbclid = fbclid;
          attr.fbc = 'fb.1.' + nowMs + '.' + fbclid;
          attr.ts = nowMs;
        }
        const utmSource = (qs.get('utm_source') || '').trim().slice(0, 80);
        const utmMedium = (qs.get('utm_medium') || '').trim().slice(0, 80);
        const utmCampaign = (qs.get('utm_campaign') || '').trim().slice(0, 120);
        if (utmSource) attr.utm_source = utmSource;
        if (utmMedium) attr.utm_medium = utmMedium;
        if (utmCampaign) attr.utm_campaign = utmCampaign;
        try { localStorage.setItem(FB_ATTR_KEY, JSON.stringify(attr)); } catch (_e) {}
        state.fbAttribution = attr;
        return attr;
      } catch (_e) {
        return {};
      }
    }
    state._captureFbAttribution = captureFbAttribution;

    function toAsciiDigits(str) {
      return String(str || '').replace(/[٠-٩]/g, (d) => String('٠١٢٣٤٥٦٧٨٩'.indexOf(d)));
    }

    function isValidLibyanPhone(raw) {
      const cleaned = toAsciiDigits(raw).replace(/[\s\-()]/g, '');
      return /^(\+?218|00218|0)?9[1-5]\d{7}$/.test(cleaned);
    }

    function loadCustomerMemory() {
      try {
        const mem = JSON.parse(localStorage.getItem(CUST_MEM_KEY) || 'null');
        if (!mem) return;
        const nEl = document.getElementById('custName');
        const pEl = document.getElementById('custPhone');
        const cEl = document.getElementById('custCity');
        const zEl = document.getElementById('custZone');
        if (nEl && !nEl.value && mem.name) nEl.value = mem.name;
        if (pEl && !pEl.value && mem.phone) pEl.value = mem.phone;
        if (cEl && !cEl.value && mem.city) cEl.value = mem.city;
        if (zEl && mem.zoneId && Array.from(zEl.options).some((o) => o.value === mem.zoneId)) {
          zEl.value = mem.zoneId;
          state.selectedZoneId = mem.zoneId;
        }
        const hint = document.getElementById('custMemHint');
        if (hint && (mem.name || mem.phone)) hint.style.display = 'block';
      } catch (memReadErr) {
        if (typeof console !== 'undefined' && console.debug) console.debug('[OrbitCheckout] Memory read skipped:', memReadErr && memReadErr.message ? memReadErr.message : memReadErr);
      }
    }

    function saveCustomerMemory(data) {
      try {
        localStorage.setItem(CUST_MEM_KEY, JSON.stringify({
          name: data.name || '',
          phone: data.phone || '',
          zoneId: data.zoneId || '',
          city: data.city || ''
        }));
      } catch (memWriteErr) {
        if (typeof console !== 'undefined' && console.debug) console.debug('[OrbitCheckout] Memory write skipped:', memWriteErr && memWriteErr.message ? memWriteErr.message : memWriteErr);
      }
    }

    function recommendAbayaSize(cm) {
      const h = Number(cm);
      if (!h || h < 130 || h > 210) return '';
      if (h < 153) return '52';
      if (h <= 159) return '54';
      if (h <= 166) return '56';
      if (h <= 173) return '58';
      return '60';
    }

    function applySizeSelectionByCode(sizeCode) {
      if (!sizeCode) return false;
      const p = state.detailProd;
      const odooCfg = p && p.hasOdooVariants && Engine && Configurator ? DB.getOdooProductConfig(p.id) : null;
      if (odooCfg) {
        const attrById = Object.fromEntries(odooCfg.attributes.map((a) => [a.id, a]));
        const valById = Object.fromEntries(odooCfg.values.map((v) => [v.id, v]));
        const sizeLine = odooCfg.lines.find((l) => attrById[l.attribute_id] && attrById[l.attribute_id].display_type !== 'color' && attrById[l.attribute_id].create_variant !== 'no_variant');
        if (sizeLine) {
          const matchPtav = odooCfg.ptavs.find((pt) => {
            if (pt.attribute_line_id !== sizeLine.id || pt.ptav_active === false) return false;
            const v = valById[pt.attribute_value_id];
            return v && String(v.name || '').includes(String(sizeCode));
          });
          if (matchPtav) {
            state.odooSelection[sizeLine.id] = matchPtav.id;
            renderDetail();
            return true;
          }
        }
      }
      if (p && Array.isArray(p.sizes)) {
        const idx = p.sizes.findIndex((s) => String(s).includes(String(sizeCode)));
        if (idx >= 0) {
          state.detailSizeIdx = idx;
          renderDetail();
          return true;
        }
      }
      return false;
    }

    function updateSmartSizeHighlight(sizeCode) {
      state.recommendedSize = sizeCode || '';
      document.querySelectorAll('#smartSizePills .smart-sz-pill').forEach((btn) => {
        btn.classList.toggle('recommended', Boolean(sizeCode) && btn.dataset.smartSz === sizeCode);
      });
      const recEl = document.getElementById('smartSizeRecText');
      if (recEl) {
        recEl.textContent = sizeCode ? ('المقاس المقترح لكِ: ' + sizeCode) : 'أدخلي طولكِ لاقتراح المقاس';
      }
    }

    const smartHInp = document.getElementById('smartHeightInp');
    if (smartHInp) smartHInp.addEventListener('input', () => {
      const rec = recommendAbayaSize(smartHInp.value);
      updateSmartSizeHighlight(rec);
    });
    document.querySelectorAll('#smartSizePills .smart-sz-pill').forEach((btn) => {
      btn.addEventListener('click', () => {
        const sz = btn.dataset.smartSz;
        updateSmartSizeHighlight(sz);
        if (applySizeSelectionByCode(sz)) {
          toast('✓ تم اختيار مقاس ' + sz);
        } else {
          toast('المقاس المقترح ' + sz + ' — اختاري أقرب مقاس متوفر');
        }
      });
    });
    const applySmartBtn = document.getElementById('applySmartSizeBtn');
    if (applySmartBtn) applySmartBtn.addEventListener('click', () => {
      const sz = state.recommendedSize || recommendAbayaSize(smartHInp && smartHInp.value);
      if (!sz) { toast('أدخلي طولكِ بالسنتيمتر أولاً (مثال: 162)'); return; }
      updateSmartSizeHighlight(sz);
      if (applySizeSelectionByCode(sz)) {
        toast('✓ تم تطبيق المقاس المقترح ' + sz);
      } else {
        toast('المقاس المقترح ' + sz + ' غير متوفر حالياً لهذه القطعة');
      }
    });

    async function applyPromoCode(rawCode, opts) {
      const code = String(rawCode || '').trim().toUpperCase();
      const note = document.getElementById('couponNote');
      const inp = document.getElementById('couponIn');
      if (inp && code) inp.value = code;
      if (!code) {
        state.coupon = null;
        if (note) note.textContent = '';
        updateCartUI();
        return false;
      }
      const sub = state.cart.reduce((s, x) => s + x.price * x.qty, 0);
      try {
        const res = await DB.validateCouponAsync(code, sub > 0 ? sub : 999999);
        if (res && res.valid) {
          state.coupon = res;
          if (note) {
            note.style.color = '#15803d';
            note.textContent = '✓ تم تفعيل: ' + (res.label || res.code);
          }
          if (opts && opts.announce) toast('✓ تم تفعيل كود الخصم ' + (res.code || code) + ' تلقائياً');
          updateCartUI();
          return true;
        } else {
          state.coupon = null;
          if (note) {
            note.style.color = '#b91c1c';
            const reason = String((res && res.reason) || '').toLowerCase();
            note.textContent = (reason === 'min_order')
              ? 'قيمة السلة أقل من الحد الأدنى لهذا الكوبون' + (res && res.minOrder ? ' (' + Number(res.minOrder).toFixed(3) + ' د.ل)' : '')
              : (res && res.error)
                ? String(res.error)
                : 'كود غير صالح — جرّبي WELCOME10 أو FREESHIP';
          }
        }
      } catch (err) {
        state.coupon = null;
        if (note) note.textContent = err.message || 'تعذر التحقق من الكوبون';
      }
      updateCartUI();
      return false;
    }

    state._applyPromoCode = applyPromoCode;
    state._loadCustomerMemory = loadCustomerMemory;

    document.getElementById('applyCoupon').addEventListener('click', async () => {
      const code = document.getElementById('couponIn').value.trim().toUpperCase();
      await applyPromoCode(code, { announce: false });
    });

    const custPhoneEl = document.getElementById('custPhone');
    if (custPhoneEl) custPhoneEl.addEventListener('input', () => {
      const errEl = document.getElementById('phoneErrNote');
      if (errEl && isValidLibyanPhone(custPhoneEl.value)) {
        errEl.style.display = 'none';
        errEl.textContent = '';
      }
    });

    // ---- v8.1-P2: Variant Waitlist & Abandoned Cart Auto-Capture ----
    function getOrCreateCartSessionToken(forceNew) {
      const key = 'orbit_cart_session_token_v81';
      try {
        if (!forceNew) {
          const existing = sessionStorage.getItem(key);
          if (existing && existing.length >= 8) return existing;
        }
        const rand = (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function')
          ? crypto.randomUUID()
          : ('sess-' + Date.now().toString(36) + '-' + Math.random().toString(36).slice(2, 10));
        sessionStorage.setItem(key, rand);
        return rand;
      } catch (_) {
        return 'sess-' + Date.now().toString(36) + '-local';
      }
    }

    let abandonedCartTimer = null;
    let lastAbandonedCartSig = '';
    function scheduleAbandonedCartCapture() {
      if (abandonedCartTimer) clearTimeout(abandonedCartTimer);
      abandonedCartTimer = setTimeout(async () => {
        if (!state.cart || !state.cart.length) return;
        const phoneRaw = (document.getElementById('custPhone')?.value || '').trim();
        const phoneAscii = toAsciiDigits(phoneRaw);
        if (!isValidLibyanPhone(phoneAscii)) return;
        const nameVal = (document.getElementById('custName')?.value || '').trim();
        const t = calcTotals();
        const attr = state.fbAttribution || {};
        const campaignCode = (state.coupon && state.coupon.code) || attr.utm_campaign || '';
        const safeItems = state.cart.map((c) => ({
          product_id: c.product_id || null,
          variant_id: c.variant_id || null,
          name: String(c.name || '').slice(0, 120),
          variant_label: [c.size, c.color].filter(Boolean).join(' / ').slice(0, 100),
          qty: Math.max(1, parseInt(c.qty, 10) || 1),
          unit_price: Number(Number(c.price || 0).toFixed(3))
        }));
        const token = getOrCreateCartSessionToken(false);
        const sig = `${token}|${phoneAscii}|${t.sub}|${safeItems.map((i) => `${i.variant_id || i.name}:${i.qty}`).join(',')}`;
        if (sig === lastAbandonedCartSig) return;
        lastAbandonedCartSig = sig;

        // Local preview fallback storage (never contains cost fields)
        try {
          const localKey = 'orbit_abandoned_carts_v81';
          const list = JSON.parse(localStorage.getItem(localKey) || '[]');
          const idx = list.findIndex((x) => x.session_token === token);
          const entry = {
            id: idx >= 0 ? list[idx].id : ('ac_' + Date.now()),
            session_token: token,
            customer_phone: phoneAscii,
            customer_name: nameVal,
            items: safeItems,
            subtotal: Number(Number(t.sub || 0).toFixed(3)),
            campaign_code: campaignCode,
            status: 'open',
            updated_at: new Date().toISOString()
          };
          if (idx >= 0) list[idx] = entry; else list.unshift(entry);
          localStorage.setItem(localKey, JSON.stringify(list.slice(0, 50)));
        } catch (_) {}

        try {
          const ctx = DB.getCloudContext ? DB.getCloudContext() : null;
          const restId = ctx && ctx.restaurant && ctx.restaurant.id;
          if (restId && window.OrbitSupabaseClient && typeof window.OrbitSupabaseClient.upsertAbandonedCart === 'function') {
            await window.OrbitSupabaseClient.upsertAbandonedCart({
              restaurant_id: restId,
              session_token: token,
              customer_phone: phoneAscii,
              customer_name: nameVal || null,
              items: safeItems,
              subtotal: t.sub,
              campaign_code: campaignCode || null
            });
          }
        } catch (err) {
          if (console && console.debug) console.debug('[OrbitStorefront] abandoned cart sync skipped:', err && err.message ? err.message : err);
        }
      }, 1200);
    }

    if (custPhoneEl) {
      custPhoneEl.addEventListener('input', () => {
        if (isValidLibyanPhone(toAsciiDigits(custPhoneEl.value))) scheduleAbandonedCartCapture();
      });
      custPhoneEl.addEventListener('blur', () => {
        if (isValidLibyanPhone(toAsciiDigits(custPhoneEl.value))) scheduleAbandonedCartCapture();
      });
    }
    const custNameEl = document.getElementById('custName');
    if (custNameEl) {
      custNameEl.addEventListener('blur', () => {
        const pVal = (document.getElementById('custPhone')?.value || '').trim();
        if (isValidLibyanPhone(toAsciiDigits(pVal))) scheduleAbandonedCartCapture();
      });
    }

    const joinWaitlistBtn = document.getElementById('joinWaitlistBtn');
    if (joinWaitlistBtn) {
      joinWaitlistBtn.addEventListener('click', async () => {
        const target = state.waitlistTargetVariant;
        const phoneInp = document.getElementById('waitlistPhoneInp');
        const nameInp = document.getElementById('waitlistNameInp');
        const msgEl = document.getElementById('waitlistMsg');
        const phoneAscii = toAsciiDigits((phoneInp && phoneInp.value) || '').trim();
        const nameVal = ((nameInp && nameInp.value) || '').trim();
        if (!target) {
          toast('يرجى اختيار المقاس غير المتوفر أولاً');
          return;
        }
        if (!isValidLibyanPhone(phoneAscii)) {
          if (msgEl) {
            msgEl.style.display = 'block';
            msgEl.style.color = '#b91c1c';
            msgEl.textContent = 'يرجى إدخال رقم هاتف ليبي صحيح (091 / 092 / 094)';
          }
          return;
        }
        joinWaitlistBtn.disabled = true;
        const prevTxt = joinWaitlistBtn.textContent;
        joinWaitlistBtn.textContent = 'جاري التسجيل...';
        try {
          const ctx = DB.getCloudContext ? DB.getCloudContext() : null;
          const restId = ctx && ctx.restaurant && ctx.restaurant.id;
          const isUuidVal = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(String(target.id || ''));
          let cloudOk = false;
          if (restId && isUuidVal && window.OrbitSupabaseClient && typeof window.OrbitSupabaseClient.joinVariantWaitlist === 'function') {
            const res = await window.OrbitSupabaseClient.joinVariantWaitlist(restId, target.id, phoneAscii, nameVal || null);
            if (res && res.ok === false) {
              throw new Error(res.error || 'تعذر التسجيل في قائمة الانتظار');
            }
            cloudOk = true;
          }
          // Save local copy for offline preview
          try {
            const wlKey = 'orbit_waitlist_v81';
            const list = JSON.parse(localStorage.getItem(wlKey) || '[]');
            const p = state.products.find((x) => x.id === state.detailId);
            list.unshift({
              id: 'wl_' + Date.now(),
              variant_id: target.id,
              product_name: p ? p.name : '',
              sku: target.sku || '',
              size: target.size || '',
              color: target.color || '',
              price: Number(target.price || 0),
              customer_phone: phoneAscii,
              customer_name: nameVal,
              status: 'waiting',
              created_at: new Date().toISOString()
            });
            localStorage.setItem(wlKey, JSON.stringify(list.slice(0, 100)));
          } catch (_) {}
          saveCustomerMemory({ name: nameVal || (loadCustomerMemory().name || ''), phone: phoneAscii });
          if (msgEl) {
            msgEl.style.display = 'block';
            msgEl.style.color = '#15803d';
            msgEl.textContent = cloudOk
              ? '✓ تم تسجيلكِ في قائمة الانتظار — سنراسلكِ فور توفر هذا المقاس'
              : '✓ تم حفظ طلب التنبيه بنجاح — سنراسلكِ فور توفر المقاس';
          }
          toast('✓ تم تسجيلكِ في قائمة الانتظار بنجاح');
        } catch (err) {
          if (msgEl) {
            msgEl.style.display = 'block';
            msgEl.style.color = '#b91c1c';
            msgEl.textContent = err && err.message ? err.message : 'تعذر التسجيل في قائمة الانتظار';
          }
        } finally {
          joinWaitlistBtn.disabled = false;
          joinWaitlistBtn.textContent = prevTxt;
        }
      });
    }


    let pendingOrderIdempotencyKey = null;
    let pendingOrderFingerprint = '';
    function computeOrderFingerprint() {
      const itemsSig = (state.cart || []).map((c) => `${c.variant_id || c.key}:${c.qty}:${c.price}`).join('|');
      const phoneVal = (document.getElementById('custPhone')?.value || '').trim();
      const cityVal = (document.getElementById('custCity')?.value || '').trim();
      const couponVal = state.coupon ? (state.coupon.code || '') : '';
      return `${state.selectedZoneId || ''}|${phoneVal}|${cityVal}|${couponVal}|${itemsSig}`;
    }
    function getOrCreateOrderIdempotencyKey() {
      const fp = computeOrderFingerprint();
      if (pendingOrderIdempotencyKey && pendingOrderFingerprint === fp) {
        return pendingOrderIdempotencyKey;
      }
      const rand = (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function')
        ? crypto.randomUUID()
        : (Date.now().toString(36) + '-' + Math.random().toString(36).slice(2, 10));
      pendingOrderIdempotencyKey = 'ord-' + rand;
      pendingOrderFingerprint = fp;
      return pendingOrderIdempotencyKey;
    }

    document.getElementById('confirmOrderBtn').addEventListener('click', async () => {
      if (!state.cart.length) {
        toast('أضيفي قطعة أولاً');
        return;
      }
      const name = document.getElementById('custName').value.trim();
      const phone = document.getElementById('custPhone').value.trim();
      const city = document.getElementById('custCity').value.trim();
      const phoneErr = document.getElementById('phoneErrNote');
      if (phoneErr) {
        phoneErr.textContent = '';
        phoneErr.style.display = 'none';
      }
      if (!name || !phone) {
        toast('يرجى إدخال الاسم ورقم الهاتف لتأكيد الطلب');
        return;
      }
      if (!isValidLibyanPhone(phone)) {
        if (phoneErr) {
          phoneErr.textContent = 'يرجى إدخال رقم هاتف ليبي صحيح (يبدأ بـ 091 أو 092 أو 094)';
          phoneErr.style.display = 'block';
        }
        toast('رقم الهاتف غير صالح — أدخلي رقماً ليبياً (091/092/094)');
        return;
      }
      saveCustomerMemory({ name, phone, zoneId: state.selectedZoneId, city });
      const btn = document.getElementById('confirmOrderBtn');
      const prevLabel = btn.textContent;
      btn.disabled = true;
      btn.textContent = 'جاري تأكيد الطلب...';
      const t = calcTotals();
      const attr = state.fbAttribution || (typeof state._captureFbAttribution === 'function' ? state._captureFbAttribution() : {}) || {};
      try {
        const order = await DB.submitOrderAsync({
          customerName: name,
          customerPhone: toAsciiDigits(phone),
          deliveryZoneId: state.selectedZoneId,
          deliveryZone: t.zoneName,
          city: city || t.zoneName || 'طرابلس',
          subtotal: t.sub,
          discount: t.disc,
          deliveryFee: t.ship,
          coupon: state.coupon ? state.coupon.code : '',
          items: state.cart,
          idempotencyKey: getOrCreateOrderIdempotencyKey(),
          fbclid: attr.fbclid || null,
          fbc: attr.fbc || null,
          fbp: attr.fbp || null,
          utm_source: attr.utm_source || null,
          utm_medium: attr.utm_medium || null,
          utm_campaign: attr.utm_campaign || null
        });
        pendingOrderIdempotencyKey = null;
        pendingOrderFingerprint = '';
        const stamp = document.getElementById('rStamp');
        stamp.style.display = 'block';
        const trkCode = order.tracking_code || order.order_number;
        stamp.textContent = '✓ تم تأكيد طلبك بنجاح · كود التتبع: ' + trkCode;
        state.cart = [];
        state.coupon = null;
        lastAbandonedCartSig = '';
        getOrCreateCartSessionToken(true);
        updateCartUI();
        renderDetail();
      } catch (err) {
        toast(err.message || 'تعذر تأكيد الطلب');
      } finally {
        btn.disabled = false;
        btn.textContent = prevLabel;
      }
    });

    // Live cross-tab sync when admin.html updates appearance/coupons/stock
    window.addEventListener('storage', (e) => {
      if (e.key === DB.KEYS.CONFIG || e.key === DB.KEYS.ERP_STATE) {
        applyStoreConfig();
        renderCategories();
        renderCatalog();
        renderDetail();
        updateCartUI();
      }
    });
  }

  function setNetBanner(msg, showRetry) {
    const el = document.getElementById('netBanner');
    if (!el) return;
    if (!msg) {
      el.classList.add('hidden');
      el.innerHTML = '';
      if (document.body) document.body.classList.remove('has-net-banner');
      document.documentElement.style.removeProperty('--net-banner-h');
      return;
    }
    el.innerHTML = '<span>' + escapeHtml(msg) + '</span>' +
      '<div class="net-banner-actions">' +
        (showRetry ? '<button type="button" id="netRetryBtn">إعادة المحاولة</button>' : '') +
        '<button type="button" id="netDismissBtn" aria-label="إغلاق التنبيه">×</button>' +
      '</div>';
    el.classList.remove('hidden');
    if (document.body) document.body.classList.add('has-net-banner');
    const syncBannerOffset = () => {
      const h = el.offsetHeight || 60;
      document.documentElement.style.setProperty('--net-banner-h', h + 'px');
    };
    syncBannerOffset();
    if (typeof requestAnimationFrame === 'function') requestAnimationFrame(syncBannerOffset);
    const rb = document.getElementById('netRetryBtn');
    if (rb) rb.addEventListener('click', () => window.location.reload());
    const db = document.getElementById('netDismissBtn');
    if (db) db.addEventListener('click', () => setNetBanner('', false));
  }

  function renderCatalogSkeleton() {
    const grid = document.getElementById('catGrid');
    if (!grid) return;
    grid.innerHTML = Array.from({ length: 4 }).map(() =>
      '<div class="b-card skeleton-card"><div class="skeleton skeleton-img"></div><div class="skeleton skeleton-line"></div><div class="skeleton skeleton-line short"></div></div>'
    ).join('');
  }

  window.addEventListener('offline', () => setNetBanner('انقطع الاتصال بالإنترنت — يتم عرض النسخة المحفوظة مؤقتاً.', false));
  window.addEventListener('online', () => setNetBanner('', false));

  document.addEventListener('DOMContentLoaded', async () => {
    if (typeof navigator !== 'undefined' && navigator.onLine === false) {
      setNetBanner('لا يوجد اتصال بالإنترنت حالياً — يتم عرض التشكيلة المحفوظة مؤقتاً.', false);
    }
    const isCloudConfigured = Boolean(window.OrbitSupabaseClient && typeof window.OrbitSupabaseClient.isConfigured === 'function' && window.OrbitSupabaseClient.isConfigured());
    if (!isCloudConfigured && window.OrbitLocalPreviewLoader && typeof window.OrbitLocalPreviewLoader.ensureLoaded === 'function') {
      try {
        await window.OrbitLocalPreviewLoader.ensureLoaded();
        cfg = DB.getConfig();
        products = DB.getProducts();
        coupons = DB.getCoupons();
        zones = DB.getZones();
        state.detailProd = products[0] || state.detailProd;
        if (state.detailProd && state.detailProd.id) state.liked = new Set([state.detailProd.id]);
        state.selectedZoneId = (zones[0] && zones[0].id) || state.selectedZoneId;
      } catch (localLoadErr) {
        if (typeof console !== 'undefined' && console.debug) console.debug('[OrbitLocalPreview] Loader skipped:', localLoadErr && localLoadErr.message ? localLoadErr.message : localLoadErr);
      }
    }
    bindEvents();
    const sfAllCatsBtn = document.getElementById('sfAllCatsBtn');
    if (sfAllCatsBtn) sfAllCatsBtn.addEventListener('click', () => {
      state.cat = 'الكل'; state.subCatId = ''; state.onlySale = false; state.visibleLimit = CATALOG_PAGE_SIZE;
      renderCategories(); renderCatalog();
      if (window.OrbitStorefrontTheme) window.OrbitStorefrontTheme.scrollCatalogToGrid();
    });
    const sfResetBrandBtn = document.getElementById('sfResetBrandBtn');
    if (sfResetBrandBtn) sfResetBrandBtn.addEventListener('click', () => {
      state.brandId = ''; state.visibleLimit = CATALOG_PAGE_SIZE;
      renderCatalog(); applyStoreConfig();
    });
    const sfOffersCta = document.getElementById('sfSecOffersCta');
    if (sfOffersCta) sfOffersCta.addEventListener('click', () => {
      state.onlySale = true; state.cat = 'الكل'; state.subCatId = ''; state.visibleLimit = CATALOG_PAGE_SIZE;
      renderCategories(); renderCatalog();
      if (window.OrbitStorefrontTheme) window.OrbitStorefrontTheme.scrollCatalogToGrid();
    });
    const sfFooterTrackBtn = document.getElementById('sfFooterTrackBtn');
    if (sfFooterTrackBtn) sfFooterTrackBtn.addEventListener('click', () => {
      const btn = document.getElementById('openTrackBtn');
      if (btn) btn.click();
    });
    const sfFooterPolicyBtn = document.getElementById('sfFooterPolicyBtn');
    if (sfFooterPolicyBtn) sfFooterPolicyBtn.addEventListener('click', () => {
      const btn = document.getElementById('openPoliciesBtn');
      if (btn) btn.click();
    });
    applyStoreConfig();
    renderCategories();
    renderCatalog();
    if (state.detailProd && state.detailProd.hasOdooVariants && Engine && Configurator) {
      initOdooSelection(DB.getOdooProductConfig(state.detailProd.id));
    }
    renderDetail();
    updateCartUI();
    if (typeof state._loadCustomerMemory === 'function') state._loadCustomerMemory();
    if (typeof state._captureFbAttribution === 'function') state._captureFbAttribution();

    // P4.1 / v8.1-P1: Parse ?track= immediately and defer ?promo= until after cloud hydration (AUD-15)
    let pendingPromoParam = '';
    let pendingTrackParam = '';
    let pendingCampParam = '';
    try {
      const qs = new URLSearchParams(window.location.search || '');
      pendingPromoParam = (qs.get('promo') || '').trim().toUpperCase();
      pendingTrackParam = (qs.get('track') || '').trim().toUpperCase();
      pendingCampParam = (qs.get('camp') || qs.get('c') || '').trim().toUpperCase();
      if (pendingTrackParam) {
        const ti = document.getElementById('trackCodeInp');
        const to = document.getElementById('trackOverlay');
        if (ti) ti.value = pendingTrackParam;
        if (to) to.classList.add('open');
      }
    } catch (promoUrlErr) {
      if (typeof console !== 'undefined' && console.debug) console.debug('[OrbitPromo] URL param parse skipped:', promoUrlErr && promoUrlErr.message ? promoUrlErr.message : promoUrlErr);
    }

    if (typeof DB.hydrateFromCloud === 'function') {
      if (window.OrbitSupabaseClient && window.OrbitSupabaseClient.isConfigured() && !localStorage.getItem('orbit_swr_storefront_v1')) {
        renderCatalogSkeleton();
      }
      const cloudRes = await DB.hydrateFromCloud();
      if (cloudRes && cloudRes.error && window.OrbitSupabaseClient && window.OrbitSupabaseClient.isConfigured()) {
        setNetBanner('الشبكة بطيئة أو الخادم السحابي في وضع الاستيقاظ — يرجى المحاولة بعد ثوانٍ.', true);
      }
      if (cloudRes && cloudRes.ok) {
        applyStoreConfig();
        state.detailProd = products[0] || state.detailProd;
        renderCategories();
        renderCatalog();
        if (state.detailProd && state.detailProd.hasOdooVariants && Engine && Configurator) {
          initOdooSelection(DB.getOdooProductConfig(state.detailProd.id));
        }
        renderDetail();
        updateCartUI();
      }
    }

    if (pendingTrackParam && typeof state._executePublicTrack === 'function') {
      try { await state._executePublicTrack(); } catch (_tErr) {}
    }
    if (pendingCampParam) {
      try {
        const campRes = await resolveCampaignShortLink(pendingCampParam);
        if (campRes && campRes.auto_coupon_code && !pendingPromoParam) {
          pendingPromoParam = String(campRes.auto_coupon_code).trim().toUpperCase();
        }
      } catch (_campErr) {}
    }
    if (pendingPromoParam && typeof state._applyPromoCode === 'function') {
      try {
        await state._applyPromoCode(pendingPromoParam, { announce: true });
      } catch (promoApplyErr) {
        if (typeof console !== 'undefined' && console.debug) console.debug('[OrbitPromo] Deferred promo apply failed:', promoApplyErr && promoApplyErr.message ? promoApplyErr.message : promoApplyErr);
      }
    }
  });
})();
