/* ============================================================================
 * Orbit Boutique Women — v8.4.0 Storefront Theme Hydration & Editorial Motion
 * - Reads `cfg.theme_config` from Phase 2 White-Label Theme Studio (Cloud + Local)
 * - Hydrates 7 custom CSS colors, typography (incl. custom FontFace upload),
 *   16 editable storefront labels, section visibility, poster motion, & mobile dock
 * - Renders curated Eleganza-style sections inside #s2 (Categories Tree, Brands,
 *   Seasonal Offers Banner, How It Works, Editorial Footer)
 * - Powered by local GSAP + ScrollTrigger + Lenis (0 external CDN, CSP-safe)
 * ============================================================================ */
(function initOrbitStorefrontTheme() {
  'use strict';

  const DEFAULT_LABELS = {
    brandName: 'ORBIT',
    brandSub: 'BOUTIQUE WOMEN',
    announce: 'توصيل سريع إلى كافة مدن ليبيا • الدفع عند الاستلام مع إمكانية المعاينة',
    heroEyebrow: 'ORBIT BOUTIQUE • NEW EDIT',
    heroTitle: 'أناقة هادئة لكل مناسبة',
    heroSub: 'عبايات وفساتين سهرة فاخرة بتفاصيل ناعمة — توصيل سريع في ليبيا.',
    heroCta: 'اكتشفي التشكيلة',
    heroCtaSec: 'عروض الموسم',
    secCats: 'تسوّقي حسب الفئة',
    secBrands: 'تسوّقي حسب الدار',
    secNew: 'وصل حديثاً',
    secFeatured: 'مختارات أوربت',
    secOffers: 'عروض البوتيك الموسمية',
    secOffersCta: 'تسوّقي العروض',
    bagLabel: 'الحقيبة',
    footerText: 'أوربت بوتيك النسائي — وجهة متكاملة للأزياء النسائية والعبايات الفاخرة في ليبيا.'
  };

  let lenisInstance = null;
  let lenisTickFn = null;
  let loadedCustomFontKey = '';
  let gsapHeroAnimated = false;

  function safeHex(val, fallback) {
    const s = String(val || '').trim();
    return /^#[0-9a-fA-F]{3,8}$/.test(s) ? s : fallback;
  }

  function escapeHtml(s) {
    return String(s == null ? '' : s)
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;');
  }

  function mergeThemeConfig(cfg) {
    const raw = (cfg && cfg.theme_config && typeof cfg.theme_config === 'object') ? cfg.theme_config : {};
    return {
      colors: Object.assign({}, raw.colors || {}),
      typography: Object.assign({ fontFamily: "'Readex Pro', system-ui, sans-serif", headingScale: 1, bodySize: 14, customFontName: '', customFontUrl: '', customFontData: '' }, raw.typography || {}),
      labels: Object.assign({}, DEFAULT_LABELS, raw.labels || {}),
      sections: Object.assign({ showCats: true, showBrands: true, showOffers: true, showHowItWorks: true, posterMotion: 'ken_burns', heroImage: '' }, raw.sections || {}),
      mobileNav: Object.assign({ style: 'floating_pill', items: [] }, raw.mobileNav || {})
    };
  }

  function applyCustomFont(typo) {
    const root = document.documentElement;
    if (typo.fontFamily) {
      root.style.setProperty('--sf-font-family', String(typo.fontFamily));
    }
    const hScale = Math.min(1.3, Math.max(0.8, Number(typo.headingScale) || 1));
    const bSize = Math.min(18, Math.max(12, Number(typo.bodySize) || 14));
    root.style.setProperty('--sf-heading-scale', String(hScale));
    root.style.setProperty('--sf-body-size', bSize + 'px');

    const fontSrc = String(typo.customFontUrl || typo.customFontData || '').trim();
    const safeFontName = String(typo.customFontName || '').replace(/['"\\<>\r\n]/g, '').trim();
    const isSafeFontSrc = /^(https:\/\/|http:\/\/(localhost|127\.0\.0\.1)(:\d+)?\/|\/|assets\/|blob:|data:(font\/|application\/(font-|x-font-|octet-stream)))/i.test(fontSrc);
    if (safeFontName && fontSrc && isSafeFontSrc && typeof window.FontFace === 'function') {
      const key = safeFontName + ':' + fontSrc.slice(0, 64);
      if (key !== loadedCustomFontKey) {
        loadedCustomFontKey = key;
        try {
          const ff = new window.FontFace(safeFontName, `url(${JSON.stringify(fontSrc)})`);
          ff.load().then((loaded) => {
            document.fonts.add(loaded);
            root.style.setProperty('--sf-font-family', `'${safeFontName}', 'Readex Pro', system-ui, sans-serif`);
          }).catch(() => {});
        } catch (_fontErr) {}
      }
    }
  }

  function applyColorsAndLabels(cfg, tc) {
    const root = document.documentElement;
    const c = tc.colors;
    if (c.canvas) root.style.setProperty('--canvas', safeHex(c.canvas, '#F7F4EF'));
    if (c.surface) root.style.setProperty('--surface', safeHex(c.surface, '#FFFFFF'));
    if (c.soft) root.style.setProperty('--surface-soft', safeHex(c.soft, '#EFECE6'));
    if (c.ink) root.style.setProperty('--ink', safeHex(c.ink, '#221B17'));
    if (c.accent) root.style.setProperty('--accent', safeHex(c.accent, '#C7A77E'));
    if (c.accentInk) root.style.setProperty('--accent-ink', safeHex(c.accentInk, '#1B1613'));
    if (c.heroBg) root.style.setProperty('--hero-bg', safeHex(c.heroBg, '#1B1613'));

    applyCustomFont(tc.typography);

    // Apply editable labels cleanly without breaking legacy defaults
    const L = tc.labels;
    const brandNameEl = document.getElementById('brandName');
    if (brandNameEl && cfg && cfg.theme_config && cfg.theme_config.labels && cfg.theme_config.labels.brandName) {
      brandNameEl.textContent = L.brandName;
    }
    const brandSubEl = document.getElementById('brandSub');
    if (brandSubEl) brandSubEl.textContent = L.brandSub || '';

    const ctaEls = document.querySelectorAll('.js-cta-label');
    if (cfg && cfg.theme_config && cfg.theme_config.labels && cfg.theme_config.labels.heroCta) {
      ctaEls.forEach((el) => { el.textContent = L.heroCta; });
    }

    const announceEl = document.getElementById('sfAnnounceText');
    if (announceEl) announceEl.textContent = L.announce;

    const catTitleEl = document.getElementById('sfSecCatsTitle');
    if (catTitleEl) catTitleEl.textContent = L.secCats;

    const brandTitleEl = document.getElementById('sfSecBrandsTitle');
    if (brandTitleEl) brandTitleEl.textContent = L.secBrands;

    const catalogTitleEl = document.getElementById('s2CatalogTitle');
    if (catalogTitleEl) catalogTitleEl.textContent = L.secFeatured;

    const offersTitleEl = document.getElementById('sfSecOffersTitle');
    if (offersTitleEl) offersTitleEl.textContent = L.secOffers;

    const offersCtaEl = document.getElementById('sfSecOffersCta');
    if (offersCtaEl) offersCtaEl.textContent = L.secOffersCta;

    const footerBioEl = document.getElementById('sfFooterBio');
    if (footerBioEl) footerBioEl.textContent = L.footerText;

    // Poster motion class
    const heroEl = document.getElementById('s1');
    if (heroEl) {
      heroEl.dataset.posterMotion = tc.sections.posterMotion || 'ken_burns';
    }
  }

  function renderCuratedSections(cfg, tc, callbacks) {
    const DB = window.OrbitBoutiqueDB;
    if (!DB) return;

    const categories = typeof DB.getCategories === 'function' ? DB.getCategories() : [];
    const brands = typeof DB.getBrands === 'function' ? DB.getBrands() : [];
    const allProducts = typeof DB.getProducts === 'function'
      ? DB.getProducts().filter((p) => p && p.show_in_storefront !== false)
      : [];

    // 1. Curated Categories Section (top-level parents)
    const catsSection = document.getElementById('sfCatsSection');
    const catsGrid = document.getElementById('sfCatShowcaseGrid');
    if (catsSection && catsGrid) {
      const topCats = categories.filter((c) => c && c.is_active !== false && !c.parent_id);
      const showCats = tc.sections.showCats !== false && topCats.length > 0;
      catsSection.style.display = showCats ? '' : 'none';
      if (showCats) {
        catsGrid.innerHTML = '';
        topCats.slice(0, 6).forEach((cat) => {
          const subs = categories.filter((sc) => sc && sc.parent_id === cat.id && sc.is_active !== false);
          const count = allProducts.filter((p) => p.category_id === cat.id || p.category === cat.name || subs.some((sc) => sc.id === p.category_id)).length;
          const fallbackProd = allProducts.find((p) => p.category_id === cat.id || p.category === cat.name);
          const imgUrl = cat.image_url || (fallbackProd && fallbackProd.variants && fallbackProd.variants[0] && (fallbackProd.variants[0].thumb || fallbackProd.variants[0].img)) || 'assets/images/abaya.webp';

          const btn = document.createElement('button');
          btn.type = 'button';
          btn.className = 'sf-cat-card';
          btn.setAttribute('data-sf-cat', cat.name);
          btn.setAttribute('data-sf-cat-id', cat.id);
          btn.innerHTML =
            `<img src="${escapeHtml(imgUrl)}" alt="${escapeHtml(cat.name)}" loading="lazy" decoding="async" />` +
            `<div class="sf-cat-card-meta">` +
              `<div class="sf-cat-card-count">${count} ${count === 1 ? 'قطعة' : 'قطع'}</div>` +
              `<div class="sf-cat-card-name">${escapeHtml(cat.name)}</div>` +
              (subs.length ? `<div class="sf-cat-card-subs">${escapeHtml(subs.map((x) => x.name).slice(0, 3).join(' • '))}</div>` : '') +
            `</div>`;
          btn.addEventListener('click', () => {
            if (callbacks && typeof callbacks.onSelectCategory === 'function') {
              callbacks.onSelectCategory(cat.name, cat.id);
            }
          });
          catsGrid.appendChild(btn);
        });
      }
    }

    // 2. Fashion Houses / Brands Strip
    const brandsSection = document.getElementById('sfBrandsSection');
    const brandsStrip = document.getElementById('sfBrandsStrip');
    if (brandsSection && brandsStrip) {
      const activeBrands = brands.filter((b) => b && b.is_active !== false);
      const showBrands = tc.sections.showBrands !== false && activeBrands.length > 0;
      brandsSection.style.display = showBrands ? '' : 'none';
      if (showBrands) {
        const currentBrandId = (callbacks && callbacks.getActiveBrandId) ? callbacks.getActiveBrandId() : '';
        brandsStrip.innerHTML = '';
        activeBrands.forEach((b) => {
          const chip = document.createElement('button');
          chip.type = 'button';
          chip.className = 'sf-brand-chip' + (currentBrandId === b.id ? ' active' : '');
          chip.setAttribute('data-sf-brand-id', b.id);
          chip.innerHTML =
            `<span class="sf-brand-name">${escapeHtml(b.name)}</span>` +
            (b.slug ? `<span class="sf-brand-slug mono">${escapeHtml(String(b.slug).toUpperCase())}</span>` : '');
          chip.addEventListener('click', () => {
            if (callbacks && typeof callbacks.onSelectBrand === 'function') {
              callbacks.onSelectBrand(b.id, b.name);
            }
          });
          brandsStrip.appendChild(chip);
        });
      }
    }

    // 3. Seasonal Offers Banner
    const offersSection = document.getElementById('sfOffersSection');
    if (offersSection) {
      const hasSaleItems = allProducts.some((p) => p.is_on_sale || Number(p.discount || 0) > 0);
      offersSection.style.display = (tc.sections.showOffers !== false && hasSaleItems) ? '' : 'none';
    }

    // 4. How It Works Section
    const howSection = document.getElementById('sfHowSection');
    if (howSection) {
      howSection.style.display = tc.sections.showHowItWorks !== false ? '' : 'none';
    }
  }

  function applyMobileNavStyle(tc) {
    const dock = document.querySelector('.bottom-dock');
    if (!dock) return;
    const style = (tc.mobileNav && tc.mobileNav.style === 'full_bar') ? 'full_bar' : 'floating_pill';
    dock.classList.toggle('full-bar', style === 'full_bar');
  }

  function initMotionAndSmoothScroll() {
    const reduceMotion = typeof window.matchMedia === 'function' && window.matchMedia('(prefers-reduced-motion: reduce)').matches;
    if (reduceMotion) return;

    // 1. GSAP Hero Entrance (runs once cleanly)
    if (window.gsap && !gsapHeroAnimated) {
      gsapHeroAnimated = true;
      try {
        const mm = window.gsap.matchMedia();
        mm.add('(prefers-reduced-motion: no-preference)', () => {
          window.gsap.from('#modeRunway .va-copy > *', {
            y: 20,
            autoAlpha: 0,
            duration: 0.72,
            stagger: 0.08,
            ease: 'power3.out',
            clearProps: 'transform,opacity,visibility'
          });
        });
      } catch (_gsapErr) {}
    }

    // 2. Local Lenis smooth scroll scoped to #s2 (catalog screen)
    const s2El = document.getElementById('s2');
    if (window.Lenis && s2El && !lenisInstance) {
      try {
        lenisInstance = new window.Lenis({
          wrapper: s2El,
          content: s2El.firstElementChild || s2El,
          duration: 1.05,
          smoothWheel: true
        });
        if (window.gsap && window.ScrollTrigger) {
          window.gsap.registerPlugin(window.ScrollTrigger);
          lenisInstance.on('scroll', window.ScrollTrigger.update);
          lenisTickFn = (time) => {
            if (lenisInstance) lenisInstance.raf(time * 1000);
          };
          window.gsap.ticker.add(lenisTickFn);
          window.gsap.ticker.lagSmoothing(0);
        } else {
          const raf = (time) => {
            if (lenisInstance) lenisInstance.raf(time);
            window.requestAnimationFrame(raf);
          };
          window.requestAnimationFrame(raf);
        }
      } catch (_lenisErr) {
        lenisInstance = null;
      }
    }
  }

  function scrollCatalogToGrid() {
    const grid = document.getElementById('s2CatalogHead');
    if (!grid) return;
    if (lenisInstance && typeof lenisInstance.scrollTo === 'function') {
      lenisInstance.scrollTo(grid, { offset: -80 });
    } else {
      grid.scrollIntoView({ behavior: 'smooth', block: 'start' });
    }
  }

  function hydrate(cfg, callbacks) {
    const tc = mergeThemeConfig(cfg);
    applyColorsAndLabels(cfg, tc);
    renderCuratedSections(cfg, tc, callbacks);
    applyMobileNavStyle(tc);
    initMotionAndSmoothScroll();
    return tc;
  }

  window.OrbitStorefrontTheme = {
    hydrate,
    mergeThemeConfig,
    scrollCatalogToGrid
  };
})();
