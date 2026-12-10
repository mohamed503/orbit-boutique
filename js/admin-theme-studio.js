/* ============================================================================
 * Orbit Boutique Women — v8.4.0 White-Label Theme Studio (Dual-Mode & CSP-Safe)
 * - 1-Click Industry Presets (Women Luxury, Men Classic, Tech, Perfumes)
 * - Full Color Pickers + Luxury Palettes + Runway/Arch/Dive Hero Modes
 * - Typography Studio (Font Selector, Heading/Body Scale, Custom Font Upload)
 * - 100% Editable Labels + Click-to-Edit Directly in Live Preview
 * - Mobile App Bottom Bar Customizer (3-5 items, icon picker, floating/full bar)
 * - Safe Draft vs Publish Workflow (Zero impact on live store until Publish)
 * ============================================================================ */
(function initOrbitThemeStudio() {
  'use strict';

  const DEFAULT_LABELS = {
    brandName: 'ORBIT',
    brandSub: 'BOUTIQUE WOMEN',
    announce: 'توصيل سريع إلى كافة مدن ليبيا • الدفع عند الاستلام مع إمكانية المعاينة',
    heroEyebrow: 'ORBIT BOUTIQUE • NEW EDIT',
    heroTitle: 'أناقة هادئة لكل مناسبة',
    heroSub: 'تشكيلة منتقاة من العبايات والفساتين النسائية الفاخرة بهوية أوربت بوتيك.',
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

  const DEFAULT_COLORS = {
    canvas: '#F7F4EF',
    surface: '#FFFFFF',
    soft: '#EFECE6',
    ink: '#221B17',
    accent: '#C7A77E',
    accentInk: '#16110E',
    heroBg: '#16110E'
  };

  const DEFAULT_TYPOGRAPHY = {
    fontFamily: "'Readex Pro', system-ui, sans-serif",
    headingScale: 1,
    bodySize: 14,
    customFontName: '',
    customFontUrl: ''
  };

  const DEFAULT_SECTIONS = {
    showCats: true,
    showBrands: true,
    showOffers: true,
    showHowItWorks: true,
    posterMotion: 'ken_burns',
    heroImage: 'assets/images/abaya.webp'
  };

  const DEFAULT_MOBILE_NAV = {
    style: 'floating_pill', // floating_pill | full_bar
    items: [
      { id: 'home', label: 'الرئيسية', icon: 'home', enabled: true },
      { id: 'categories', label: 'الأقسام', icon: 'grid', enabled: true },
      { id: 'offers', label: 'العروض', icon: 'tag', enabled: true },
      { id: 'bag', label: 'الحقيبة', icon: 'bag', enabled: true },
      { id: 'track', label: 'تتبّع', icon: 'truck', enabled: false }
    ]
  };

  const INDUSTRY_PRESETS = {
    women: {
      name: 'أزياء نسائية فاخرة',
      desc: 'عاجي ذهبي + لغة بوتيك نسائي',
      palette: 'ivory_gold',
      colors: Object.assign({}, DEFAULT_COLORS),
      labels: Object.assign({}, DEFAULT_LABELS),
      heroImage: 'assets/images/abaya.webp',
      bagLabel: 'الحقيبة'
    },
    men: {
      name: 'أزياء رجالية كلاسيكية',
      desc: 'فحمي وكحلي + لغة متجر رجالي',
      palette: 'obsidian_rose',
      colors: {
        canvas: '#F4F5F7',
        surface: '#FFFFFF',
        soft: '#E9ECF0',
        ink: '#111827',
        accent: '#1E3A5F',
        accentInk: '#FFFFFF',
        heroBg: '#0F172A'
      },
      labels: {
        brandName: 'MONARCH',
        brandSub: 'MENSWEAR HOUSE',
        announce: 'شحن سريع لجميع المدن الليبية • استبدال مجاني للمقاس خلال 48 ساعة',
        heroEyebrow: 'TAILORED COLLECTION',
        heroTitle: 'تفاصيل كلاسيكية لحضور واثق',
        heroSub: 'بليزرات وبدلات وأطقم رجالية بقصّات دقيقة وخامات مختارة.',
        heroCta: 'تصفّح التشكيلة',
        heroCtaSec: 'عروض البدلات',
        secCats: 'تسوّق حسب القسم',
        secBrands: 'تسوّق حسب الماركة',
        secNew: 'أحدث الإصدارات',
        secFeatured: 'مختاراتنا للرجل',
        secOffers: 'عروض الموسم الرجالي',
        secOffersCta: 'تسوّق التخفيضات',
        bagLabel: 'السلة',
        footerText: 'مونارك للأزياء الرجالية — أناقة رسمية وعملية للرجل العصري.'
      },
      heroImage: 'assets/images/blazer.webp',
      bagLabel: 'السلة'
    },
    tech: {
      name: 'إلكترونيات وتقنية',
      desc: 'داكن تقني + أزرق كهربائي',
      palette: 'midnight_silk',
      colors: {
        canvas: '#0B0F19',
        surface: '#131A2A',
        soft: '#1A2338',
        ink: '#F1F5F9',
        accent: '#38BDF8',
        accentInk: '#082F49',
        heroBg: '#060913'
      },
      labels: {
        brandName: 'NOVA TECH',
        brandSub: 'SMART DEVICES',
        announce: 'ضمان رسمي لمدة سنة • توصيل فوري داخل طرابلس وبنغازي',
        heroEyebrow: 'FLAGSHIP SERIES',
        heroTitle: 'تقنية الجيل القادم بين يديك',
        heroSub: 'أحدث الهواتف والأجهزة الذكية والملحقات الأصلية بضمان معتمد.',
        heroCta: 'استكشف الأجهزة',
        heroCtaSec: 'أقوى العروض',
        secCats: 'تصفّح حسب الفئة',
        secBrands: 'تسوّق حسب العلامة',
        secNew: 'أحدث الأجهزة',
        secFeatured: 'الأكثر طلباً',
        secOffers: 'عروض التقنية الأسبوعية',
        secOffersCta: 'شاهد العروض',
        bagLabel: 'السلة',
        footerText: 'نوفا تك — متجرك المعتمد للأجهزة الذكية والملحقات الأصلية.'
      },
      heroImage: 'assets/images/handbag.webp',
      bagLabel: 'السلة'
    },
    perfume: {
      name: 'عطور وتجميل',
      desc: 'عاجي وردي + برغندي فاخر',
      palette: 'velvet_plum',
      colors: {
        canvas: '#FAF6F5',
        surface: '#FFFFFF',
        soft: '#F3EAE8',
        ink: '#2A181B',
        accent: '#883A4B',
        accentInk: '#FFFFFF',
        heroBg: '#261217'
      },
      labels: {
        brandName: 'VELOURA',
        brandSub: 'PARFUMS & BEAUTY',
        announce: 'تغليف هدايا فاخر مجاني • عطور أصلية 100% بضمان التوريد',
        heroEyebrow: 'SIGNATURE SCENTS',
        heroTitle: 'نفحات تدوم وتترك أثراً لا يُنسى',
        heroSub: 'مجموعة مختارة من العطور النيش والعود والزيوت العطرية الفاخرة.',
        heroCta: 'اكتشفي العطور',
        heroCtaSec: 'هدايا ومجموعات',
        secCats: 'تسوّقي حسب العائلة العطرية',
        secBrands: 'تسوّقي حسب الدار العطرية',
        secNew: 'إصدارات حصرية',
        secFeatured: 'الأكثر مبيعاً',
        secOffers: 'عروض مجموعات الهدايا',
        secOffersCta: 'تسوّقي الهدايا',
        bagLabel: 'الحقيبة',
        footerText: 'فيلورا للعطور — أصالة العطور العالمية والشرقية في ليبيا.'
      },
      heroImage: 'assets/images/dress.webp',
      bagLabel: 'الحقيبة'
    }
  };

  const ICON_SVGS = {
    home: '<svg class="st-ic" viewBox="0 0 24 24"><path d="M3 9l9-7 9 7v11a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z"/><polyline points="9 22 9 12 15 12 15 22"/></svg>',
    grid: '<svg class="st-ic" viewBox="0 0 24 24"><rect x="3" y="3" width="7" height="7"/><rect x="14" y="3" width="7" height="7"/><rect x="14" y="14" width="7" height="7"/><rect x="3" y="14" width="7" height="7"/></svg>',
    tag: '<svg class="st-ic" viewBox="0 0 24 24"><path d="M20.59 13.41l-7.17 7.17a2 2 0 0 1-2.83 0L2 12V2h10l8.59 8.59a2 2 0 0 1 0 2.82z"/><line x1="7" y1="7" x2="7.01" y2="7"/></svg>',
    bag: '<svg class="st-ic" viewBox="0 0 24 24"><path d="M6 2L3 6v14a2 2 0 0 0 2 2h14a2 2 0 0 0 2-2V6l-3-4z"/><line x1="3" y1="6" x2="21" y2="6"/><path d="M16 10a4 4 0 0 1-8 0"/></svg>',
    truck: '<svg class="st-ic" viewBox="0 0 24 24"><rect x="1" y="3" width="15" height="13"/><polygon points="16 8 20 8 23 11 23 16 16 16 16 8"/><circle cx="5.5" cy="18.5" r="2.5"/><circle cx="18.5" cy="18.5" r="2.5"/></svg>',
    search: '<svg class="st-ic" viewBox="0 0 24 24"><circle cx="11" cy="11" r="8"/><line x1="21" y1="21" x2="16.65" y2="16.65"/></svg>',
    heart: '<svg class="st-ic" viewBox="0 0 24 24"><path d="M20.84 4.61a5.5 5.5 0 0 0-7.78 0L12 5.67l-1.06-1.06a5.5 5.5 0 0 0-7.78 7.78l1.06 1.06L12 21.23l7.78-7.78 1.06-1.06a5.5 5.5 0 0 0 0-7.78z"/></svg>',
    phone: '<svg class="st-ic" viewBox="0 0 24 24"><path d="M22 16.92v3a2 2 0 0 1-2.18 2 19.79 19.79 0 0 1-8.63-3.07 19.5 19.5 0 0 1-6-6 19.79 19.79 0 0 1-3.07-8.67A2 2 0 0 1 4.11 2h3a2 2 0 0 1 2 1.72c.127.96.361 1.903.7 2.81a2 2 0 0 1-.45 2.11L8.09 9.91a16 16 0 0 0 6 6l1.27-1.27a2 2 0 0 1 2.11-.45c.907.339 1.85.573 2.81.7A2 2 0 0 1 22 16.92z"/></svg>'
  };

  function esc(str) {
    return String(str == null ? '' : str)
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;')
      .replace(/'/g, '&#39;');
  }

  function deepClone(obj) {
    return JSON.parse(JSON.stringify(obj || {}));
  }

  function normalizeStudioConfig(rawCfg) {
    const base = deepClone(rawCfg || {});
    base.presetKey = base.presetKey || 'women';
    base.colors = Object.assign({}, DEFAULT_COLORS, base.colors || {});
    if (base.paletteColors && !rawCfg?.colors) {
      base.colors.canvas = base.paletteColors.bg || base.colors.canvas;
      base.colors.surface = base.paletteColors.surface || base.colors.surface;
      base.colors.accent = base.paletteColors.accent || base.colors.accent;
      base.colors.ink = base.paletteColors.text || base.colors.ink;
    }
    base.labels = Object.assign({}, DEFAULT_LABELS, base.labels || {});
    if (base.storeName && (!rawCfg || !rawCfg.labels || !rawCfg.labels.brandName)) {
      base.labels.brandName = base.storeName;
    }
    if (base.ctaText && (!rawCfg || !rawCfg.labels || !rawCfg.labels.heroCta)) {
      base.labels.heroCta = base.ctaText;
    }
    base.typography = Object.assign({}, DEFAULT_TYPOGRAPHY, base.typography || {});
    base.sections = Object.assign({}, DEFAULT_SECTIONS, base.sections || {});
    base.mobileNav = Object.assign({}, deepClone(DEFAULT_MOBILE_NAV), base.mobileNav || {});
    if (!Array.isArray(base.mobileNav.items) || !base.mobileNav.items.length) {
      base.mobileNav.items = deepClone(DEFAULT_MOBILE_NAV.items);
    }
    base.heroStyle = base.heroStyle || 'runway';
    return base;
  }

  function buildStudioPreviewHtml(cfg, opts) {
    const c = normalizeStudioConfig(cfg);
    const col = c.colors;
    const l = c.labels;
    const t = c.typography;
    const s = c.sections;
    const mnav = c.mobileNav;
    const isMobile = (opts && opts.device) !== 'desktop';
    const enabledNav = (mnav.items || []).filter((x) => x.enabled !== false).slice(0, 5);
    const sampleImg = s.heroImage || 'assets/images/abaya.webp';
    const cats = (opts && Array.isArray(opts.categories) && opts.categories.length)
      ? opts.categories.filter((x) => !x.parent_id).slice(0, 4)
      : [{ name: 'العبايات' }, { name: 'الفساتين' }, { name: 'الأطقم' }, { name: 'الحقائب' }];
    const brands = (opts && Array.isArray(opts.brands) && opts.brands.length)
      ? opts.brands.slice(0, 3)
      : [{ name: 'أوربت سيجنتشر' }, { name: 'دار كهرمان' }, { name: 'سيرين أتيليه' }];
    const styleVars = [
      `--st-canvas:${col.canvas}`,
      `--st-surface:${col.surface}`,
      `--st-soft:${col.soft}`,
      `--st-ink:${col.ink}`,
      `--st-accent:${col.accent}`,
      `--st-accent-ink:${col.accentInk}`,
      `--st-hero-bg:${col.heroBg}`,
      `--st-font:${t.fontFamily}`,
      `--st-hscale:${Number(t.headingScale || 1)}`,
      `--st-bsize:${Number(t.bodySize || 14)}px`
    ].join(';');

    return `
      <div class="st-preview-root ${isMobile ? 'is-mobile' : 'is-desktop'}" id="appearanceLivePreview" data-palette="${esc(c.palette || 'ivory_gold')}" data-hero-style="${esc(c.heroStyle)}" style="${styleVars}; background:${esc(col.canvas)}; color:${esc(col.ink)}; font-family:${esc(t.fontFamily)}; font-size:${Number(t.bodySize || 14)}px;">
        <div class="st-pv-scroll">
          <div class="st-pv-announce" data-studio-edit="announce" style="background:${esc(col.heroBg)}; color:#F6EFE7;">${esc(l.announce)}</div>
          <div class="st-pv-hero mode-${esc(c.heroStyle)}" style="background:${esc(col.heroBg)};">
            <img class="st-pv-poster-img motion-${esc(s.posterMotion || 'ken_burns')}" src="${esc(sampleImg)}" alt="${esc(l.brandName)}" />
            <div class="st-pv-scrim"></div>
            <div class="st-pv-topbar">
              <span class="st-pv-icon">${ICON_SVGS.search}</span>
              <div class="st-pv-brand">
                <strong data-studio-edit="brandName">${esc(l.brandName)}</strong>
                <span data-studio-edit="brandSub" style="color:${esc(col.accent)};">${esc(l.brandSub)}</span>
              </div>
              <span class="st-pv-icon">${ICON_SVGS.bag}</span>
            </div>
            <div class="st-pv-hero-body">
              <div class="st-pv-eyebrow" data-studio-edit="heroEyebrow" style="color:${esc(col.accent)};">${esc(l.heroEyebrow)}</div>
              <div class="st-pv-h1" data-studio-edit="heroTitle" style="font-size:calc(22px * ${Number(t.headingScale || 1)});">${esc(l.heroTitle)}</div>
              <div class="st-pv-sub" data-studio-edit="heroSub">${esc(l.heroSub)}</div>
              <div class="st-pv-ctas">
                <span class="st-pv-cta-main" data-studio-edit="heroCta" style="background:${esc(col.accent)}; color:${esc(col.accentInk)};">${esc(l.heroCta)}</span>
                <span class="st-pv-cta-sec" data-studio-edit="heroCtaSec">${esc(l.heroCtaSec)}</span>
              </div>
            </div>
          </div>

          ${s.showCats ? `
            <div class="st-pv-sec">
              <div class="st-pv-sec-head"><strong data-studio-edit="secCats">${esc(l.secCats)}</strong></div>
              <div class="st-pv-cats">
                ${cats.map((ct) => `<div class="st-pv-cat" style="background:${esc(col.surface)};">${esc(ct.name)}</div>`).join('')}
              </div>
            </div>
          ` : ''}

          ${s.showBrands ? `
            <div class="st-pv-sec">
              <div class="st-pv-sec-head"><strong data-studio-edit="secBrands">${esc(l.secBrands)}</strong></div>
              <div class="st-pv-brands">
                ${brands.map((br) => `<div class="st-pv-brand-pill" style="background:${esc(col.surface)}; border-color:${esc(col.accent)};">${esc(br.name)}</div>`).join('')}
              </div>
            </div>
          ` : ''}

          <div class="st-pv-sec">
            <div class="st-pv-sec-head"><strong data-studio-edit="secNew">${esc(l.secNew)}</strong></div>
            <div class="st-pv-grid">
              <div class="st-pv-card" style="background:${esc(col.surface)};">
                <img src="assets/images/abaya.webp" alt="منتج" />
                <div class="st-pv-card-info"><span>عباية كريب ياباني</span><strong class="mono">320.000 د.ل</strong></div>
              </div>
              <div class="st-pv-card" style="background:${esc(col.surface)};">
                <img src="assets/images/dress.webp" alt="منتج" />
                <div class="st-pv-card-info"><span>فستان سهرة حريري</span><strong class="mono">540.000 د.ل</strong></div>
              </div>
            </div>
          </div>

          ${s.showOffers ? `
            <div class="st-pv-offer" style="background:${esc(col.heroBg)}; color:#F6EFE7;">
              <strong data-studio-edit="secOffers">${esc(l.secOffers)}</strong>
              <span class="st-pv-cta-main" data-studio-edit="secOffersCta" style="background:${esc(col.accent)}; color:${esc(col.accentInk)}; padding:4px 10px; font-size:10px;">${esc(l.secOffersCta)}</span>
            </div>
          ` : ''}

          <div class="st-pv-footer" style="background:${esc(col.soft)};">
            <div data-studio-edit="footerText">${esc(l.footerText)}</div>
          </div>
        </div>

        ${isMobile ? `
          <div class="st-pv-mobbar style-${esc(mnav.style || 'floating_pill')}" style="background:${esc(col.surface)}; color:${esc(col.ink)};">
            ${enabledNav.map((it, idx) => `
              <div class="st-pv-mob-item ${idx === 0 ? 'active' : ''}" style="${idx === 0 ? `color:${esc(col.accent)};` : ''}">
                ${ICON_SVGS[it.icon] || ICON_SVGS.home}
                <span>${esc(it.label)}</span>
              </div>
            `).join('')}
          </div>
        ` : ''}
      </div>
    `;
  }

  function renderStudioPanel(panelKey, draft, opts) {
    const c = normalizeStudioConfig(draft);
    const palettes = (opts && opts.palettes) || [];
    const customFonts = (opts && opts.customFonts) || [];
    const styles = [
      { id: 'runway', name: 'Runway السينمائي', desc: 'بوستر ملء الشاشة' },
      { id: 'arch', name: 'Arch المعماري', desc: 'إطار قوسي فاخر' },
      { id: 'dive', name: 'Dive الغامر', desc: 'تركيز تحريري' }
    ];

    if (panelKey === 'presets') {
      return `
        <div class="stack">
          <strong style="font-size:12.5px">1. حوّل نشاط متجرك بنقرة واحدة (قوالب جاهزة)</strong>
          <div style="font-size:11.5px; color:var(--muted)">اختر قالباً يضبط الألوان والمسمّيات تلقائياً لأي نشاط، ثم خصّص أي تفصيل بحرية.</div>
          <div class="st-preset-grid">
            ${Object.entries(INDUSTRY_PRESETS).map(([k, p]) => `
              <button type="button" class="st-preset-btn ${c.presetKey === k ? 'active' : ''}" data-st-preset="${esc(k)}">
                <span class="palette-swatches">
                  <span class="palette-dot" style="background:${esc(p.colors.canvas)}"></span>
                  <span class="palette-dot" style="background:${esc(p.colors.heroBg)}"></span>
                  <span class="palette-dot" style="background:${esc(p.colors.accent)}"></span>
                </span>
                <strong style="font-size:12px">${esc(p.name)}</strong>
                <span style="font-size:10.5px; color:var(--muted)">${esc(p.desc)}</span>
              </button>
            `).join('')}
          </div>

          <strong style="font-size:12.5px; margin-top:6px">لوحات ألوان أوربت الفاخرة</strong>
          <div class="palette-grid" id="paletteGrid">
            ${palettes.map((p) => `
              <button type="button" data-palette-id="${esc(p.id)}" class="palette-btn${c.palette === p.id ? ' active' : ''}">
                <div>
                  <div style="font-weight:700; font-size:12px">${esc(p.name)}</div>
                  <div style="font-size:10.5px; color:var(--muted)">${esc(p.arName)}</div>
                </div>
                <span class="palette-swatches">
                  <span class="palette-dot" style="background:${esc(p.bg)}"></span>
                  <span class="palette-dot" style="background:${esc(p.surface)}"></span>
                  <span class="palette-dot" style="background:${esc(p.accent)}"></span>
                </span>
              </button>
            `).join('')}
          </div>

          <strong style="font-size:12.5px; margin-top:6px">نمط البوستر الرئيسي (Hero)</strong>
          <div class="grid-3">
            ${styles.map((s) => `
              <button type="button" data-hero-st="${esc(s.id)}" class="s2 stack ${c.heroStyle === s.id ? 'active-hero' : ''}" style="text-align:right; cursor:pointer; border:2px solid ${c.heroStyle === s.id ? 'var(--accent)' : 'var(--border)'};">
                <strong style="font-size:12px">${esc(s.name)}</strong>
                <span style="font-size:10.5px; color:var(--muted)">${esc(s.desc)}</span>
              </button>
            `).join('')}
          </div>
        </div>
      `;
    }

    if (panelKey === 'colors') {
      const col = c.colors;
      const colorRows = [
        ['canvas', 'خلفية المتجر العامة'],
        ['surface', 'خلفية البطاقات'],
        ['soft', 'خلفية التذييل والفواصل'],
        ['ink', 'لون النصوص والعناوين'],
        ['accent', 'اللون المميز (الأزرار والشارات)'],
        ['accentInk', 'لون النص داخل الأزرار'],
        ['heroBg', 'خلفية البوستر والشريط العلوي']
      ];
      return `
        <div class="stack">
          <strong style="font-size:12.5px">تخصيص كل ألوان المتجر بحرية</strong>
          ${colorRows.map(([k, lbl]) => `
            <div class="st-color-row">
              <label for="stCol_${esc(k)}">${esc(lbl)}</label>
              <div class="row-wrap" style="gap:8px; align-items:center">
                <span class="mono" style="font-size:11px; color:var(--muted)">${esc(col[k])}</span>
                <input type="color" id="stCol_${esc(k)}" data-st-color="${esc(k)}" value="${esc(col[k])}" />
              </div>
            </div>
          `).join('')}

          <div class="grid-2" style="margin-top:6px">
            <div>
              <label class="field-label" for="appStoreName">اسم المتجر (للفواتير)</label>
              <input id="appStoreName" class="inp" value="${esc(c.storeName || c.labels.brandName)}" />
            </div>
            <div>
              <label class="field-label" for="appCtaText">نص الزر الرئيسي</label>
              <input id="appCtaText" class="inp" value="${esc(c.ctaText || c.labels.heroCta)}" />
            </div>
            <div>
              <label class="field-label" for="appPhone">رقم الهاتف / واتساب</label>
              <input id="appPhone" class="inp mono" value="${esc(c.phone || '')}" placeholder="091-0000000" />
            </div>
            <div>
              <label class="field-label" for="appAddress">عنوان المتجر</label>
              <input id="appAddress" class="inp" value="${esc(c.address || '')}" placeholder="طرابلس — حي الأندلس" />
            </div>
            <div>
              <label class="field-label" for="appLogoUrl">رابط الشعار (URL)</label>
              <input id="appLogoUrl" class="inp mono" dir="ltr" value="${esc(c.logoUrl || '')}" />
            </div>
            <div>
              <label class="field-label" for="appLogoFile">أو رفع شعار WebP</label>
              <input id="appLogoFile" type="file" accept="image/*" class="inp" />
            </div>
          </div>
          <div>
            <label class="field-label" for="appExchangePolicy">سياسة الاستبدال (تظهر في الفواتير)</label>
            <textarea id="appExchangePolicy" class="inp" rows="2">${esc(c.exchangePolicy || '')}</textarea>
          </div>
        </div>
      `;
    }

    if (panelKey === 'fonts') {
      const t = c.typography;
      const fontOpts = [
        { label: 'Readex Pro — افتراضي أوربت (عصري)', value: "'Readex Pro', system-ui, sans-serif" },
        { label: 'خط تحريري كلاسيكي (Serif Editorial)', value: "Georgia, 'Times New Roman', 'Readex Pro', serif" },
        { label: 'خط نظامي هندسي ناعم (System UI)', value: "system-ui, -apple-system, 'Segoe UI', Tahoma, sans-serif" }
      ].concat(customFonts.map((f) => ({ label: `خط مرفوع: ${f.name}`, value: `'${f.family}', 'Readex Pro', sans-serif` })));
      return `
        <div class="stack">
          <strong style="font-size:12.5px">استوديو الخطوط والأحجام + رفع خط مخصص</strong>
          <div>
            <label class="field-label" for="stFontSelect">الخط المعتمد للمتجر</label>
            <select id="stFontSelect" class="inp">
              ${fontOpts.map((o) => `<option value="${esc(o.value)}" ${t.fontFamily === o.value ? 'selected' : ''}>${esc(o.label)}</option>`).join('')}
            </select>
          </div>
          <label class="st-upload-box" for="stCustomFontFile">
            <div>
              <strong style="font-size:12px; display:block">رفع خط عربي مخصص (.woff2 / .ttf / .otf)</strong>
              <span style="font-size:11px; color:var(--muted)">يُطبَّق فوراً في المعاينة عبر FontFace API</span>
            </div>
            <span class="btn-ghost btn-sm">اختيار ملف</span>
            <input id="stCustomFontFile" type="file" accept=".woff2,.woff,.ttf,.otf" style="display:none" />
          </label>
          <div>
            <div class="row-between"><label class="field-label" for="stHeadScaleInp">حجم العناوين الرئيسية</label><span class="mono" id="stHeadScaleLbl">${Math.round((t.headingScale || 1) * 100)}%</span></div>
            <input id="stHeadScaleInp" type="range" min="0.85" max="1.25" step="0.05" value="${Number(t.headingScale || 1)}" style="width:100%" />
          </div>
          <div>
            <div class="row-between"><label class="field-label" for="stBodySizeInp">حجم النصوص الأساسية</label><span class="mono" id="stBodySizeLbl">${Number(t.bodySize || 14)}px</span></div>
            <input id="stBodySizeInp" type="range" min="12" max="17" step="1" value="${Number(t.bodySize || 14)}" style="width:100%" />
          </div>
        </div>
      `;
    }

    if (panelKey === 'labels') {
      const l = c.labels;
      const fields = [
        ['brandName', 'اسم المتجر في الهيدر'],
        ['brandSub', 'الشعار الفرعي'],
        ['announce', 'شريط الإعلانات العلوي'],
        ['heroEyebrow', 'الوسم الذهبي فوق العنوان'],
        ['heroTitle', 'عنوان البوستر الرئيسي'],
        ['heroSub', 'النص التعريفي بالبوستر'],
        ['heroCta', 'نص الزر الرئيسي'],
        ['heroCtaSec', 'نص الزر الثانوي'],
        ['secCats', 'عنوان قسم الفئات (تسوّقي حسب الفئة)'],
        ['secBrands', 'عنوان قسم البراندات (تسوّقي حسب الدار)'],
        ['secNew', 'عنوان قسم الجديد (وصل حديثاً)'],
        ['secFeatured', 'عنوان قسم المختارات'],
        ['secOffers', 'عنوان بانر العروض'],
        ['secOffersCta', 'زر بانر العروض'],
        ['bagLabel', 'مسمّى السلة (الحقيبة / السلة)'],
        ['footerText', 'نبذة المتجر في التذييل']
      ];
      return `
        <div class="stack">
          <strong style="font-size:12.5px">تعديل كافة المسمّيات والجُمل (أو اضغط مباشرة في المعاينة)</strong>
          ${fields.map(([k, lbl]) => `
            <div>
              <label class="field-label" for="stLbl_${esc(k)}">${esc(lbl)}</label>
              <input id="stLbl_${esc(k)}" class="inp" data-st-label="${esc(k)}" value="${esc(l[k] || '')}" />
            </div>
          `).join('')}
        </div>
      `;
    }

    if (panelKey === 'sections') {
      const s = c.sections;
      const mnav = c.mobileNav;
      const iconChoices = [
        ['home', 'الرئيسية'],
        ['grid', 'أقسام'],
        ['tag', 'عروض'],
        ['bag', 'حقيبة/سلة'],
        ['truck', 'توصيل/تتبع'],
        ['search', 'بحث'],
        ['heart', 'مفضلة'],
        ['phone', 'تواصل']
      ];
      return `
        <div class="stack">
          <strong style="font-size:12.5px">الأقسام وحركة البوستر السينمائية</strong>
          <div class="grid-2">
            <div>
              <label class="field-label" for="stHeroImgSel">صورة البوستر الرئيسي</label>
              <select id="stHeroImgSel" class="inp">
                <option value="assets/images/abaya.webp" ${s.heroImage === 'assets/images/abaya.webp' ? 'selected' : ''}>عباية فاخرة</option>
                <option value="assets/images/dress.webp" ${s.heroImage === 'assets/images/dress.webp' ? 'selected' : ''}>فستان سهرة</option>
                <option value="assets/images/blazer.webp" ${s.heroImage === 'assets/images/blazer.webp' ? 'selected' : ''}>بليزر رسمي</option>
                <option value="assets/images/handbag.webp" ${s.heroImage === 'assets/images/handbag.webp' ? 'selected' : ''}>حقيبة / إكسسوار</option>
              </select>
            </div>
            <div>
              <label class="field-label" for="stPosterMotionSel">حركة البوستر السينمائية</label>
              <select id="stPosterMotionSel" class="inp">
                <option value="ken_burns" ${s.posterMotion === 'ken_burns' ? 'selected' : ''}>تكبير سينمائي هادئ (Ken Burns)</option>
                <option value="runway_fade" ${s.posterMotion === 'runway_fade' ? 'selected' : ''}>تلاشي عرض أزياء (Runway)</option>
                <option value="parallax" ${s.posterMotion === 'parallax' ? 'selected' : ''}>بارالاكس مع التمرير (GSAP)</option>
              </select>
            </div>
          </div>
          <label class="st-chk-row"><span>إظهار قسم «تسوّقي حسب الفئة»</span><input type="checkbox" data-st-sec="showCats" ${s.showCats ? 'checked' : ''} /></label>
          <label class="st-chk-row"><span>إظهار قسم «تسوّقي حسب الدار / الماركة»</span><input type="checkbox" data-st-sec="showBrands" ${s.showBrands ? 'checked' : ''} /></label>
          <label class="st-chk-row"><span>إظهار بانر العروض الموسمية</span><input type="checkbox" data-st-sec="showOffers" ${s.showOffers ? 'checked' : ''} /></label>
          <label class="st-chk-row"><span>إظهار قسم «تجربة طلب سلسة»</span><input type="checkbox" data-st-sec="showHowItWorks" ${s.showHowItWorks ? 'checked' : ''} /></label>

          <strong style="font-size:12.5px; margin-top:8px">تخصيص شريط الجوال السفلي (مثل التطبيق الأصلي)</strong>
          <div>
            <label class="field-label" for="stMobNavStyleSel">شكل الشريط السفلي على الجوال</label>
            <select id="stMobNavStyleSel" class="inp">
              <option value="floating_pill" ${mnav.style === 'floating_pill' ? 'selected' : ''}>عائم زجاجي (Floating Pill)</option>
              <option value="full_bar" ${mnav.style === 'full_bar' ? 'selected' : ''}>مثبّت ممتد بعرض الشاشة</option>
            </select>
          </div>
          <div class="stack" style="gap:6px">
            ${(mnav.items || []).map((it, idx) => `
              <div class="s2 st-mobnav-row" data-mnav-idx="${idx}">
                <input type="checkbox" data-mnav-toggle="${idx}" ${it.enabled !== false ? 'checked' : ''} title="تفعيل/إخفاء" />
                <input type="text" class="inp" data-mnav-label="${idx}" value="${esc(it.label)}" style="flex:1; padding:6px 8px; font-size:12px" />
                <select class="inp" data-mnav-icon="${idx}" style="width:110px; padding:6px; font-size:11.5px">
                  ${iconChoices.map(([ik, il]) => `<option value="${esc(ik)}" ${it.icon === ik ? 'selected' : ''}>${esc(il)}</option>`).join('')}
                </select>
              </div>
            `).join('')}
          </div>
        </div>
      `;
    }

    if (panelKey === 'ai') {
      const Designer = window.OrbitAiStoreDesigner;
      const col = c.colors || DEFAULT_COLORS;
      const lbl = c.labels || DEFAULT_LABELS;
      const o = opts || {};
      const wcag = Designer ? Designer.validateThemeColors(col) : { inkOnCanvas: 12, accentInkOnAccent: 8, passesAA: true, warnings: [] };
      const aiProp = o.aiProposal || null;
      const prompts = o.posterPrompts || (Designer ? Designer.buildPosterPrompts({
        brandName: lbl.brandName || c.storeName,
        heroMode: c.heroStyle || 'runway',
        archetype: o.posterArchetype || 'editorial_photo',
        focalSubject: o.posterSubject || '',
        colors: col
      }) : { visualPrompt: '', motion21stPrompt: '' });

      return `
        <div class="stack" style="gap:12px">
          <div class="card" style="padding:12px; background:var(--surface-soft, rgba(199,167,126,0.08)); border:1px solid var(--border)">
            <div class="row-between" style="margin-bottom:6px">
              <strong style="font-size:12.5px">مصمم المتجر بالذكاء الاصطناعي (AI Store Designer)</strong>
              <span class="pill ${wcag.passesAA ? 'pill-ok' : 'pill-warn'}" id="aiWcagBadge">WCAG AA: ${wcag.inkOnCanvas}:1</span>
            </div>
            <p style="font-size:11.5px; color:var(--muted); margin-bottom:8px">صِف الهوية أو النشاط الذي تريده (مثلاً: «متجر عبايات مخمل داكن»، «بوتيك عطور بالبرغندي والذهبي»، «أزياء رجالية كلاسيكية») وسيقترح النظام لوحة ألوان متباينة ومسمّيات جاهزة للمعاينة الحية.</p>
            <textarea id="aiThemeBriefInp" class="inp" rows="2" placeholder="اكتب وصف التصميم المطلوب هنا...">${esc(opts.aiBrief || '')}</textarea>
            <div class="row-wrap" style="gap:8px; margin-top:8px">
              <button type="button" id="aiThemeRunBtn" class="btn-accent btn-sm">توليد مقترح تصميم بالذكاء الاصطناعي</button>
              ${aiProp ? `<button type="button" id="aiThemeApplyBtn" class="btn-ghost btn-sm" style="border-color:var(--accent)">تطبيق المقترح على المعاينة الحية</button>` : ''}
            </div>
            ${aiProp ? `
              <div id="aiProposalPreviewBox" style="margin-top:10px; padding:10px; border-radius:10px; background:var(--card, #1c1917); border:1px solid var(--border); font-size:12px;">
                <div style="font-weight:700; margin-bottom:4px">${esc(aiProp.summary)}</div>
                <div style="display:flex; gap:6px; align-items:center; flex-wrap:wrap; margin:6px 0">
                  <span style="width:18px;height:18px;border-radius:50%;display:inline-block;background:${esc(aiProp.colors.canvas)};border:1px solid rgba(128,128,128,0.4)" title="الخلفية"></span>
                  <span style="width:18px;height:18px;border-radius:50%;display:inline-block;background:${esc(aiProp.colors.heroBg)};border:1px solid rgba(128,128,128,0.4)" title="البوستر"></span>
                  <span style="width:18px;height:18px;border-radius:50%;display:inline-block;background:${esc(aiProp.colors.accent)};border:1px solid rgba(128,128,128,0.4)" title="المميز"></span>
                  <span style="font-size:11px; color:var(--muted)">الواجهة: ${esc(aiProp.heroStyle)} • تباين ${aiProp.wcag.inkOnCanvas}:1 (${aiProp.wcag.passesAA ? 'WCAG AA ✓' : 'تحذير تباين'})</span>
                </div>
              </div>
            ` : ''}
          </div>

          <div class="card" style="padding:12px; border:1px solid var(--border)">
            <strong style="font-size:12.5px; display:block; margin-bottom:6px">مولّد برومبتات البوستر السينمائي وموشن 21st.dev</strong>
            <div class="grid-2" style="margin-bottom:8px">
              <div>
                <label class="field-label" for="aiPosterArchetypeSel">أسلوب الإخراج</label>
                <select id="aiPosterArchetypeSel" class="inp">
                  <option value="editorial_photo" ${(opts.posterArchetype || 'editorial_photo') === 'editorial_photo' ? 'selected' : ''}>تصوير أزياء فاخر (Vogue Editorial)</option>
                  <option value="cinema_video" ${opts.posterArchetype === 'cinema_video' ? 'selected' : ''}>فيديو بوستر سينمائي (Veo / Runway)</option>
                  <option value="motion_21st" ${opts.posterArchetype === 'motion_21st' ? 'selected' : ''}>موشن واجهة تفاعلي (21st.dev GSAP)</option>
                  <option value="spotlight_3d" ${opts.posterArchetype === 'spotlight_3d' ? 'selected' : ''}>بوستر منتج 3D Spotlight</option>
                </select>
              </div>
              <div>
                <label class="field-label" for="aiPosterSubjectInp">القطعة المحورية في البوستر</label>
                <input id="aiPosterSubjectInp" class="inp" type="text" value="${esc(opts.posterSubject || (c.presetKey === 'men' ? 'بدلة رجالية كلاسيكية مفصّلة بقماش صوف فاخر' : (c.presetKey === 'electronics' ? 'جهاز ذكي بتصميم معدني عصري وإضاءة استوديو' : (c.presetKey === 'women' ? 'عباية حرير شامبين فاخرة بانسيابية معمارية' : 'المنتج الرئيسي للعلامة بتكوين استوديو احترافي'))))}" />
              </div>
            </div>
            <button type="button" id="aiPosterGenBtn" class="btn-ghost btn-sm" style="margin-bottom:10px">تحديث البرومبتات حسب ألوان المتجر الحالية</button>

            <div class="stack" style="gap:8px">
              <div>
                <div class="row-between" style="margin-bottom:4px">
                  <label class="field-label" for="aiVisualPromptOut" style="margin:0">1) برومبت الصورة / الفيديو السينمائي (6 طبقات)</label>
                  <button type="button" id="copyVisualPromptBtn" class="btn-ghost btn-sm" style="padding:3px 10px; font-size:11px">نسخ</button>
                </div>
                <textarea id="aiVisualPromptOut" class="inp mono" rows="4" readonly style="font-size:11px; direction:ltr; text-align:left">${esc(prompts.visualPrompt)}</textarea>
              </div>
              <div>
                <div class="row-between" style="margin-bottom:4px">
                  <label class="field-label" for="aiMotionPromptOut" style="margin:0">2) برومبت الموشن التفاعلي (أسلوب 21st.dev + GSAP)</label>
                  <button type="button" id="copyMotionPromptBtn" class="btn-ghost btn-sm" style="padding:3px 10px; font-size:11px">نسخ</button>
                </div>
                <textarea id="aiMotionPromptOut" class="inp mono" rows="4" readonly style="font-size:11px; direction:ltr; text-align:left">${esc(prompts.motion21stPrompt)}</textarea>
              </div>
            </div>
          </div>
        </div>
      `;
    }

    return '';
  }

  window.OrbitThemeStudio = {
    DEFAULT_LABELS,
    DEFAULT_COLORS,
    DEFAULT_TYPOGRAPHY,
    DEFAULT_SECTIONS,
    DEFAULT_MOBILE_NAV,
    INDUSTRY_PRESETS,
    ICON_SVGS,
    normalizeStudioConfig,
    buildStudioPreviewHtml,
    renderStudioPanel
  };
})();
