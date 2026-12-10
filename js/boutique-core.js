/* Orbit Boutique — Women's Fashion Store Shared Core (Zero Cost Leak, Unified Storage + Supabase Cloud Bridge) */
(function (global) {
  'use strict';

  const OrbitLYD = {
    decimals: 3,
    round(n) {
      return Math.round((Number(n || 0) + Number.EPSILON) * 1000) / 1000;
    },
    format(n, opts) {
      const val = this.round(n);
      const smart = Boolean(opts && opts.smart);
      const withCurrency = !(opts && opts.currency === false);
      const str = (smart && Math.abs(val - Math.round(val)) < 0.0005)
        ? String(Math.round(val))
        : val.toFixed(3);
      return withCurrency ? `${str} د.ل` : str;
    }
  };
  global.OrbitLYD = OrbitLYD;


  const PROFILE = global.ORBIT_STORE_PROFILE || {
    key: 'women',
    name: 'أوربت بوتيك النسائي',
    configStorageKey: 'orbit_women_config_v1',
    stateStorageKey: 'orbit_women_erp_state_v2'
  };

  const KEYS = {
    CONFIG: PROFILE.configStorageKey || 'orbit_women_config_v1',
    ERP_STATE: PROFILE.stateStorageKey || 'orbit_women_erp_state_v2',
    PRODUCTS: 'orbit_women_products_v2',
    CATEGORIES: 'orbit_women_categories_v1',
    BRANDS: 'orbit_women_brands_v1'
  };

  const DEFAULT_CONFIG = {
    storeName: 'أوربت بوتيك',
    tagline: 'دار الأزياء النسائية الراقية',
    currency: 'د.ل',
    deliveryFee: 15,
    heroStyle: 'runway', // "runway" | "arch" | "dive"
    theme: 'ivory',      // "ivory" | "velvet"
    ctaText: 'استكشف التشكيلة',
    heroSlides: [
      {
        num: '01',
        kicker: 'تشكيلة الموسم · 2026',
        title: 'عباية الكريب\nالياباني الحريري',
        sub: 'حرير كريب مطفي بتطريز ذهبي ناعم وانسيابية فاخرة لكل مناسبة.',
        img: 'assets/images/abaya.webp'
      },
      {
        num: '02',
        kicker: 'سهرة الأتيليه · 2026',
        title: 'فستان ساتان\nالشامبين',
        sub: 'قَصّة محتشمة متوازنة بلمعة حريرية هادئة وتفاصيل أكمام بليسيه.',
        img: 'assets/images/dress.webp'
      },
      {
        num: '03',
        kicker: 'أناقة العمل · 2026',
        title: 'بدلة الكتّان\nالعاجية',
        sub: 'بليزر مخصّر وبنطال واسع من مزيج الكتّان الطبيعي الفاخر.',
        img: 'assets/images/blazer.webp'
      }
    ],
    diveProductId: 'handbag-atelier',
    palette: 'ivory-gold',
    logoUrl: '',
    promoBanner: {
      enabled: true,
      badge: 'عرض الموسم',
      title: 'شحن مجاني داخل طرابلس للطلبات فوق 200 د.ل',
      subtitle: 'استخدمي كود WELCOME10 لخصم 10% على أول طلب',
      couponCode: 'WELCOME10',
      ctaText: 'تسوقي العروض'
    },
    howItWorks: {
      enabled: true,
      title: 'تجربة تسوّق راقية في 3 خطوات',
      steps: [
        { num: '01', title: 'اختاري إطلالتك', desc: 'تصفّحي العبايات والفساتين وحددي اللون والمقاس بدقة.' },
        { num: '02', title: 'أكّدي طلبك بسهولة', desc: 'أدخلي عنوانك في طرابلس أو أي مدينة ليبية دون تسجيل معقد.' },
        { num: '03', title: 'توصيل سريع والدفع عند الاستلام', desc: 'تتبع لحظي لطلبك مع خيار المعاينة والاستبدال المرن.' }
      ]
    },
    footer: {
      about: 'دار أزياء نسائية ليبية تجمع بين الفخامة الهادئة، خامات الكريب والساتان المختارة بعناية، والتوصيل الموثوق.',
      phone: '091-1234567',
      whatsapp: '218911234567',
      address: 'طرابلس — حي الأندلس، ليبيا',
      hours: 'يومياً من 10:00 صباحاً حتى 10:00 مساءً',
      instagram: '',
      facebook: '',
      tiktok: ''
    }
  };

  // Dual-mode 2-level hierarchical fashion categories (Level 1 = Main, Level 2 = Sub)
  const DEFAULT_CATEGORIES = [
    { id: 'cat_abayas', parent_id: null, level: 1, name: 'عبايات', slug: 'abayas', image_url: 'assets/images/abaya.webp', icon_key: 'abaya', backdrop_key: 'cream', show_in_nav: true, sort_order: 1, is_active: true },
    { id: 'cat_abayas_daily', parent_id: 'cat_abayas', level: 2, name: 'عبايات يومية', slug: 'daily-abayas', image_url: 'assets/images/abaya.webp', icon_key: 'abaya', backdrop_key: 'cream', show_in_nav: true, sort_order: 1, is_active: true },
    { id: 'cat_abayas_occasion', parent_id: 'cat_abayas', level: 2, name: 'عبايات مناسبات', slug: 'occasion-abayas', image_url: 'assets/images/abaya.webp', icon_key: 'abaya', backdrop_key: 'cream', show_in_nav: true, sort_order: 2, is_active: true },
    { id: 'cat_dresses', parent_id: null, level: 1, name: 'فساتين', slug: 'dresses', image_url: 'assets/images/dress.webp', icon_key: 'dress', backdrop_key: 'champagne', show_in_nav: true, sort_order: 2, is_active: true },
    { id: 'cat_dresses_evening', parent_id: 'cat_dresses', level: 2, name: 'فساتين سهرة', slug: 'evening-dresses', image_url: 'assets/images/dress.webp', icon_key: 'dress', backdrop_key: 'champagne', show_in_nav: true, sort_order: 1, is_active: true },
    { id: 'cat_dresses_casual', parent_id: 'cat_dresses', level: 2, name: 'فساتين كاجوال', slug: 'casual-dresses', image_url: 'assets/images/dress.webp', icon_key: 'dress', backdrop_key: 'champagne', show_in_nav: true, sort_order: 2, is_active: true },
    { id: 'cat_suits', parent_id: null, level: 1, name: 'بدلات', slug: 'suits', image_url: 'assets/images/blazer.webp', icon_key: 'suit', backdrop_key: 'ivory', show_in_nav: true, sort_order: 3, is_active: true },
    { id: 'cat_bags', parent_id: null, level: 1, name: 'حقائب', slug: 'bags', image_url: 'assets/images/handbag.webp', icon_key: 'bag', backdrop_key: 'taupe', show_in_nav: true, sort_order: 4, is_active: true }
  ];

  // Dual-mode luxury fashion brands (own house brand + partner brands)
  const DEFAULT_BRANDS = [
    { id: 'brand_orbit', name: 'أوربت أتيليه', slug: 'orbit-atelier', logo_url: '', description: 'إنتاجنا الحصري بخامات فاخرة وتفصيل متقن.', is_own_brand: true, sort_order: 1, is_active: true },
    { id: 'brand_yasmin', name: 'دار الياسمين', slug: 'dar-alyasmin', logo_url: '', description: 'تشكيلة عبايات وكريب ياباني للمناسبات.', is_own_brand: false, sort_order: 2, is_active: true },
    { id: 'brand_lamar', name: 'لامار كوتور', slug: 'lamar-couture', logo_url: '', description: 'فساتين سهرة وبدلات رسمية معاصرة.', is_own_brand: false, sort_order: 3, is_active: true }
  ];

  // Strictly public storefront catalog (NO cost / cost_price fields exposed to visitors)
  const DEFAULT_PRODUCTS = [
    {
      id: 'prod_abaya',
      sku: 'OW-ABY',
      category: 'عبايات',
      categoryId: 'cat_abayas_occasion',
      parentCategoryId: 'cat_abayas',
      subCategoryName: 'عبايات مناسبات',
      brandId: 'brand_orbit',
      brandName: 'أوربت أتيليه',
      compareAtPrice: 435,
      showInStorefront: true,
      isFeatured: true,
      isNew: true,
      isOnSale: true,
      fabricType: 'كريب ياباني حريري مطفي',
      careInstructions: 'غسيل جاف أو بخار لطيف بدرجة منخفضة',
      shortDesc: 'حرير كريب ياباني بتطريز ذهبي ناعم وطرحة متناسقة.',
      name: 'عباية الكريب الياباني الحريري',
      shortName: 'عباية الكريب الحريري',
      desc: 'عباية مفتوحة من حرير الكريب الياباني المطفي مع حواف ذهبية دقيقة وطرحة متناسقة — تدعم اختيار الألوان والمقاسات والخدمات الإضافية.',
      price: 390,
      discount: '-10%',
      displayMode: 'portrait',
      hasOdooVariants: true,
      stock: 14,
      sizes: ['54', '56', '58'],
      sizeGuide: 'مقاس 54 (طول 137 سم) · مقاس 56 (طول 142 سم) · مقاس 58 (طول خاص 147 سم)',
      variants: [
        { id: 'pt_blk', name: 'أسود ملكي', colorHex: '#1b1d22', img: 'assets/images/abaya.webp' },
        { id: 'pt_snd', name: 'رملي دافئ', colorHex: '#c9b39c', img: 'assets/images/dress.webp' }
      ]
    },
    {
      id: 'dress-champagne',
      sku: 'OB-DRS-02',
      category: 'فساتين',
      categoryId: 'cat_dresses_evening',
      parentCategoryId: 'cat_dresses',
      subCategoryName: 'فساتين سهرة',
      brandId: 'brand_lamar',
      brandName: 'لامار كوتور',
      compareAtPrice: 570,
      showInStorefront: true,
      isFeatured: true,
      isNew: false,
      isOnSale: true,
      fabricType: 'ساتان حريري بليسيه',
      careInstructions: 'تنظيف جاف فقط للحفاظ على طيّات البليسيه',
      shortDesc: 'فستان ماكسي بلمعة حريرية هادئة وأكمام بليسيه.',
      name: 'فستان ساتان الشامبين',
      shortName: 'فستان شامبين',
      desc: 'فستان ماكسي بأكمام طويلة وأساور بليسيه ناعمة من الساتان الحريري الفاخر.',
      price: 540,
      discount: '-5%',
      displayMode: 'portrait',
      hasOdooVariants: false,
      stock: 9,
      sizes: ['36', '38', '40', '42'],
      sizeGuide: '36 (S) · 38 (M) · 40 (L) · 42 (XL) — قَصّة انسيابية مريحة.',
      variants: [
        { id: 'champagne', name: 'شامبين لؤلؤي', colorHex: '#dfd0ba', img: 'assets/images/dress.webp' },
        { id: 'ivory', name: 'عاجي ناعم', colorHex: '#f0e9dd', img: 'assets/images/blazer.webp' }
      ]
    },
    {
      id: 'suit-ivory',
      sku: 'OB-SUT-03',
      category: 'بدلات',
      categoryId: 'cat_suits',
      parentCategoryId: null,
      subCategoryName: '',
      brandId: 'brand_lamar',
      brandName: 'لامار كوتور',
      compareAtPrice: 535,
      showInStorefront: true,
      isFeatured: false,
      isNew: true,
      isOnSale: true,
      fabricType: 'كتّان طبيعي مبطن',
      careInstructions: 'غسيل بارد أو تنظيف جاف مع كي بالبخار',
      shortDesc: 'بليزر مخصّر وبنطال واسع بقصّة معمارية راقية.',
      name: 'بدلة الكتّان العاجية',
      shortName: 'بدلة عاجية',
      desc: 'بليزر مزدوج الأزرار مع بنطال واسع بقصة معمارية راقية للاجتماعات والمناسبات النهارية.',
      price: 480,
      discount: '-10%',
      displayMode: 'portrait',
      hasOdooVariants: false,
      stock: 11,
      sizes: ['S', 'M', 'L', 'XL'],
      sizeGuide: 'S (36) · M (38) · L (40) · XL (42) — طول البنطال 106 سم.',
      variants: [
        { id: 'ivory', name: 'عاجي كريمي', colorHex: '#efe9dc', img: 'assets/images/blazer.webp' },
        { id: 'espresso', name: 'إسبريسو', colorHex: '#3c2f2a', img: 'assets/images/abaya.webp' }
      ]
    },
    {
      id: 'handbag-atelier',
      sku: 'OB-BAG-04',
      category: 'حقائب',
      categoryId: 'cat_bags',
      parentCategoryId: null,
      subCategoryName: '',
      brandId: 'brand_orbit',
      brandName: 'أوربت أتيليه',
      compareAtPrice: 460,
      showInStorefront: true,
      isFeatured: true,
      isNew: false,
      isOnSale: true,
      fabricType: 'جلد طبيعي ناعم بقفل معدني ذهبي',
      careInstructions: 'تُحفظ داخل الكيس القماشي بعيداً عن الرطوبة',
      shortDesc: 'حقيبة جلدية منحوتة بقفل ذهبي مطفي لإطلالة متكاملة.',
      name: 'حقيبة الكشمير المنحوتة',
      shortName: 'حقيبة كشمير',
      desc: 'حقيبة جلد طبيعي ناعم بقفل معدني ذهبي مطفي وتصميم انسيابي خفيف يناسب الإطلالة اليومية والمسائية.',
      price: 390,
      discount: '-15%',
      displayMode: 'cutout',
      hasOdooVariants: false,
      stock: 7,
      sizes: ['قياسي'],
      sizeGuide: 'الأبعاد: العرض 28 سم × الارتفاع 22 سم × العمق 11 سم.',
      variants: [
        { id: 'taupe', name: 'كشمير دافئ', colorHex: '#a89886', img: 'assets/images/handbag.webp' }
      ]
    }
  ];

  const DEFAULT_COUPONS = [
    { id: 'cp1', code: 'WELCOME10', type: 'percent', value: 10, minOrder: 80, active: true, label: 'خصم 10%' },
    { id: 'cp2', code: 'FREESHIP', type: 'freeship', value: 0, minOrder: 200, active: true, label: 'شحن مجاني' },
    { id: 'cp3', code: 'SAVE10', type: 'percent', value: 10, minOrder: 0, active: true, label: 'خصم 10%' }
  ];

  // Runtime cloud cache (populated when Supabase is configured; never stores cost_price)
  const cloudRuntime = {
    active: false,
    restaurant: null,
    categories: null,
    brands: null,
    products: null,
    zones: null,
    odooConfigsByProduct: {}
  };

  function clone(val) {
    try {
      return typeof structuredClone === 'function' ? structuredClone(val) : JSON.parse(JSON.stringify(val));
    } catch (_) {
      return JSON.parse(JSON.stringify(val));
    }
  }

  function readJSON(key, fallback) {
    try {
      const raw = global.localStorage ? global.localStorage.getItem(key) : null;
      return raw ? JSON.parse(raw) : clone(fallback);
    } catch (_) {
      return clone(fallback);
    }
  }

  function writeJSON(key, val) {
    try {
      if (global.localStorage) global.localStorage.setItem(key, JSON.stringify(val));
    } catch (stErr) {
      if (typeof console !== 'undefined' && console.debug) console.debug('[OrbitStorage] Write skipped:', stErr && stErr.message ? stErr.message : stErr);
    }
  }

  // Ensure shared ERP state exists when visitor opens index.html before admin.html
  function getSharedErpState() {
    const saved = readJSON(KEYS.ERP_STATE, null);
    if (saved && Array.isArray(saved.variants) && Array.isArray(saved.attributes)) {
      return saved;
    }
    if (global.OrbitVariantsAdminUI && global.OrbitVariantsEngine) {
      const seed = global.OrbitVariantsAdminUI.createSeedState(PROFILE.key || 'women');
      global.OrbitVariantsAdminUI.runSync(seed, global.OrbitVariantsEngine);
      seed.variants.forEach((v, i) => { v.stock_qty = i === 1 ? 4 : 12; });
      seed.expenses = [{ id: 'e1', title: 'تغليف وأكياس شحن', amount: 85, date: new Date().toISOString().slice(0, 10) }];
      seed.zones = [
        { id: 'z1', name: 'طرابلس — وسط المدينة', fee: 15, eta: '2–3 ساعات' },
        { id: 'z2', name: 'المدن الأخرى (شحن خارجي)', fee: 30, eta: '24–48 ساعة' }
      ];
      seed.couriers = [{ id: 'c1', name: 'مندوب التوصيل السريع', phone: '091-7001122', codBalance: 0 }];
      seed.coupons = clone(DEFAULT_COUPONS);
      seed.orders = [];
      seed.orderItems = [];
      seed.stockMovements = [];
      seed.auditLogs = [];
      seed.cloud = { url: '', anonKey: '', restaurantId: '', storeSlug: '', whatsapp: '218911234567' };
      writeJSON(KEYS.ERP_STATE, seed);
      return seed;
    }
    return null;
  }

  function sanitizePublicVariant(v) {
    return {
      id: v.id,
      product_id: v.product_id,
      sku: v.sku,
      barcode: v.barcode || '',
      combination_indices: v.combination_indices || '',
      ptav_ids: v.ptav_ids || [],
      label: v.label || [v.color, v.size].filter(Boolean).join(' / ') || v.sku,
      price_extra: Number(v.price_extra || 0),
      price: Number(v.price || 0),
      stock_qty: Number(v.stock_qty || 0),
      is_active: v.is_active !== false,
      is_dynamic: Boolean(v.is_dynamic),
      image_url: v.image_url || ''
    };
  }

  function isUuid(val) {
    return /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(String(val || ''));
  }

  const OrbitBoutiqueDB = {
    KEYS,
    isCloudActive() {
      return Boolean(cloudRuntime.active && cloudRuntime.restaurant && global.OrbitSupabaseClient && global.OrbitSupabaseClient.isConfigured());
    },
    getCloudContext() {
      return {
        active: this.isCloudActive(),
        restaurant: cloudRuntime.restaurant ? clone(cloudRuntime.restaurant) : null
      };
    },
    async hydrateFromCloud(opts) {
      if (!global.OrbitSupabaseClient || !global.OrbitSupabaseClient.isConfigured()) {
        cloudRuntime.active = false;
        return { ok: false, mode: 'local' };
      }
      const force = Boolean(opts && opts.force);
      const SWR_KEY = 'orbit_swr_storefront_v2';
      const SWR_TTL_MS = 10 * 60 * 1000; // 10 min fresh TTL (protects 5GB Supabase Free Egress)
      try {
        let bundle = null;
        if (!force) {
          try {
            const cached = JSON.parse(localStorage.getItem(SWR_KEY) || 'null');
            if (cached && cached.ts && (Date.now() - cached.ts) < SWR_TTL_MS && cached.bundle && cached.bundle.restaurant) {
              bundle = cached.bundle;
            }
          } catch (swrReadErr) {
            if (typeof console !== 'undefined' && console.debug) console.debug('[OrbitSWR] Cache read skipped:', swrReadErr && swrReadErr.message ? swrReadErr.message : swrReadErr);
          }
        }
        if (!bundle) {
          bundle = await global.OrbitSupabaseClient.fetchStorefrontBundle();
          try { localStorage.setItem(SWR_KEY, JSON.stringify({ ts: Date.now(), bundle })); } catch (swrWriteErr) { if (typeof console !== 'undefined' && console.debug) console.debug('[OrbitSWR] Cache write skipped:', swrWriteErr && swrWriteErr.message ? swrWriteErr.message : swrWriteErr); }
        }
        cloudRuntime.active = true;
        cloudRuntime.restaurant = bundle.restaurant;
        cloudRuntime.categories = Array.isArray(bundle.categories) ? clone(bundle.categories) : [];
        cloudRuntime.brands = Array.isArray(bundle.brands) ? clone(bundle.brands) : [];

        const catById = {};
        cloudRuntime.categories.forEach((c) => { catById[c.id] = c; });
        const brandById = {};
        cloudRuntime.brands.forEach((b) => { brandById[b.id] = b; });

        const odooMap = {};
        const fallbackImgs = [
          'assets/images/abaya.webp',
          'assets/images/dress.webp',
          'assets/images/blazer.webp',
          'assets/images/handbag.webp'
        ];

        const mappedProducts = (bundle.products || []).map((p, idx) => {
          const pLines = (bundle.lines || []).filter((l) => l.product_id === p.id);
          const pPtavs = (bundle.ptavs || []).filter((pt) => pt.product_id === p.id);
          const pExclusions = (bundle.exclusions || []).filter((ex) => ex.product_id === p.id);
          const pVariants = (bundle.variants || []).filter((v) => v.product_id === p.id).map(sanitizePublicVariant);
          const hasOdoo = pLines.length > 0 && pPtavs.length > 0;

          if (hasOdoo) {
            odooMap[p.id] = {
              product: {
                id: p.id,
                slug: p.slug || p.id,
                name: p.name,
                base_price: Number(p.base_price || 0)
              },
              attributes: clone(bundle.attributes || []),
              values: clone(bundle.values || []),
              lines: clone(pLines),
              ptavs: clone(pPtavs),
              exclusions: clone(pExclusions),
              variants: pVariants
            };
          }

          const imgs = Array.isArray(p.images) && p.images.length ? p.images : [fallbackImgs[idx % fallbackImgs.length]];
          const valByIdCloud = {};
          (bundle.values || []).forEach((val) => { valByIdCloud[val.id] = val; });
          const ptavByIdCloud = {};
          pPtavs.forEach((pt) => { ptavByIdCloud[pt.id] = pt; });
          const colorAttrIds = new Set((bundle.attributes || []).filter((a) => a.display_type === 'color').map((a) => a.id));
          const colorPtavs = pPtavs.filter((pt) => colorAttrIds.has(pt.attribute_id));
          const visualVariants = colorPtavs.length
            ? colorPtavs.map((pt) => {
                const val = valByIdCloud[pt.attribute_value_id] || {};
                const matchedVar = pVariants.find((v) => (v.ptav_ids || []).includes(pt.id) && v.image_url);
                return {
                  id: pt.id,
                  name: val.name || pt.id,
                  colorHex: val.html_color || '#221B17',
                  img: (matchedVar && matchedVar.image_url) || val.image_url || imgs[0]
                };
              })
            : (pVariants.length
                ? pVariants.map((v) => ({
                    id: v.id,
                    name: v.label || v.sku,
                    colorHex: '#221B17',
                    img: v.image_url || imgs[0]
                  }))
                : [{ id: 'default', name: 'قياسي', colorHex: '#221B17', img: imgs[0] }]);

          const catObj = p.category_id ? catById[p.category_id] : null;
          const parentCatObj = (catObj && catObj.parent_id) ? catById[catObj.parent_id] : null;
          const mainCategoryName = parentCatObj ? parentCatObj.name : (catObj ? catObj.name : 'تشكيلة البوتيك');
          const subCategoryName = parentCatObj && catObj ? catObj.name : '';
          const brandObj = p.brand_id ? brandById[p.brand_id] : null;
          const comparePrice = p.compare_at_price != null ? Number(p.compare_at_price) : null;
          const basePrice = Number(p.base_price || 0);
          const computedDiscount = (comparePrice && comparePrice > basePrice)
            ? `-${Math.round((1 - basePrice / comparePrice) * 100)}%`
            : '';

          return {
            id: p.id,
            sku: p.slug || p.id,
            category: mainCategoryName,
            categoryId: p.category_id || null,
            parentCategoryId: parentCatObj ? parentCatObj.id : (catObj ? catObj.id : null),
            subCategoryName,
            brandId: p.brand_id || null,
            brandName: brandObj ? brandObj.name : '',
            name: p.name,
            shortName: p.name,
            shortDesc: p.short_description || '',
            desc: p.description || '',
            fabricType: p.fabric_type || '',
            careInstructions: p.care_instructions || '',
            price: basePrice,
            compareAtPrice: comparePrice,
            discount: computedDiscount,
            showInStorefront: p.show_in_storefront !== false,
            isFeatured: Boolean(p.is_featured),
            isNew: Boolean(p.is_new),
            isOnSale: Boolean(p.is_on_sale || computedDiscount),
            isActive: p.is_active !== false,
            displayMode: p.display_mode || 'portrait',
            images: imgs,
            hasOdooVariants: hasOdoo,
            stock: pVariants.reduce((s, v) => s + Number(v.stock_qty || 0), 0),
            sizes: ['قياسي'],
            sizeGuide: typeof p.size_guide === 'string' ? p.size_guide : (p.size_guide && p.size_guide.text) || 'قياسات قياسية دقيقة.',
            variants: visualVariants
          };
        });

        cloudRuntime.odooConfigsByProduct = odooMap;
        cloudRuntime.products = mappedProducts.length ? mappedProducts : null;
        cloudRuntime.zones = (bundle.zones || []).length
          ? bundle.zones.map((z) => ({
              id: z.id,
              name: z.name,
              fee: Number(z.fee || 0),
              free_threshold: z.free_threshold != null ? Number(z.free_threshold) : null,
              min_order: z.min_order != null ? Number(z.min_order) : 0,
              eta: z.eta_mins ? `${z.eta_mins} دقيقة` : 'حسب المندوب'
            }))
          : null;

        return { ok: true, mode: 'cloud', restaurant: bundle.restaurant, productsCount: mappedProducts.length };
      } catch (err) {
        cloudRuntime.active = false;
        return { ok: false, mode: 'local', error: err.message || 'تعذر الاتصال بالسحابة' };
      }
    },
    getConfig() {
      const defaults = clone(DEFAULT_CONFIG);
      if (cloudRuntime.active && cloudRuntime.restaurant) {
        const tc = (cloudRuntime.restaurant.theme_config && typeof cloudRuntime.restaurant.theme_config === 'object')
          ? clone(cloudRuntime.restaurant.theme_config)
          : {};
        const merged = Object.assign({}, defaults, tc);
        if (tc.promoBanner && typeof tc.promoBanner === 'object') {
          merged.promoBanner = Object.assign({}, defaults.promoBanner, tc.promoBanner);
        }
        if (tc.howItWorks && typeof tc.howItWorks === 'object') {
          merged.howItWorks = Object.assign({}, defaults.howItWorks, tc.howItWorks);
        }
        if (tc.footer && typeof tc.footer === 'object') {
          merged.footer = Object.assign({}, defaults.footer, tc.footer);
        }
        if (cloudRuntime.restaurant.name && !tc.storeName) {
          merged.storeName = cloudRuntime.restaurant.name;
        }
        if (cloudRuntime.restaurant.whatsapp_phone && (!merged.footer || !merged.footer.whatsapp)) {
          merged.footer = Object.assign({}, merged.footer || {}, { whatsapp: cloudRuntime.restaurant.whatsapp_phone });
        }
        if (cloudRuntime.restaurant.phone && (!merged.footer || !merged.footer.phone)) {
          merged.footer = Object.assign({}, merged.footer || {}, { phone: cloudRuntime.restaurant.phone });
        }
        if (cloudRuntime.restaurant.address && (!merged.footer || !merged.footer.address)) {
          merged.footer = Object.assign({}, merged.footer || {}, { address: cloudRuntime.restaurant.address });
        }
        return merged;
      }
      const saved = readJSON(KEYS.CONFIG, {});
      const base = Object.assign({}, defaults, saved);
      if (saved && saved.promoBanner && typeof saved.promoBanner === 'object') {
        base.promoBanner = Object.assign({}, defaults.promoBanner, saved.promoBanner);
      }
      if (saved && saved.howItWorks && typeof saved.howItWorks === 'object') {
        base.howItWorks = Object.assign({}, defaults.howItWorks, saved.howItWorks);
      }
      if (saved && saved.footer && typeof saved.footer === 'object') {
        base.footer = Object.assign({}, defaults.footer, saved.footer);
      }
      return base;
    },
    getCategories(opts) {
      const includeInactive = Boolean(opts && opts.includeInactive);
      const list = (cloudRuntime.active && Array.isArray(cloudRuntime.categories))
        ? clone(cloudRuntime.categories)
        : readJSON(KEYS.CATEGORIES, DEFAULT_CATEGORIES);
      return includeInactive ? list : list.filter((c) => c && c.is_active !== false);
    },
    saveCategories(list) {
      writeJSON(KEYS.CATEGORIES, Array.isArray(list) ? list : []);
    },
    getBrands(opts) {
      const includeInactive = Boolean(opts && opts.includeInactive);
      const list = (cloudRuntime.active && Array.isArray(cloudRuntime.brands))
        ? clone(cloudRuntime.brands)
        : readJSON(KEYS.BRANDS, DEFAULT_BRANDS);
      return includeInactive ? list : list.filter((b) => b && b.is_active !== false);
    },
    saveBrands(list) {
      writeJSON(KEYS.BRANDS, Array.isArray(list) ? list : []);
    },
    saveConfig(cfg) {
      writeJSON(KEYS.CONFIG, cfg);
    },
    getOdooProductConfig(productId) {
      if (cloudRuntime.active) {
        if (productId && cloudRuntime.odooConfigsByProduct[productId]) {
          return clone(cloudRuntime.odooConfigsByProduct[productId]);
        }
        const firstKey = Object.keys(cloudRuntime.odooConfigsByProduct)[0];
        if (firstKey) return clone(cloudRuntime.odooConfigsByProduct[firstKey]);
      }
      const erp = getSharedErpState();
      if (!erp) return null;
      return {
        product: {
          id: erp.product.id,
          slug: erp.product.slug,
          name: erp.product.name,
          base_price: erp.product.base_price
        },
        attributes: clone(erp.attributes || []),
        values: clone(erp.values || []),
        lines: clone(erp.lines || []),
        ptavs: clone(erp.ptavs || []),
        exclusions: clone(erp.exclusions || []),
        variants: (erp.variants || []).map(sanitizePublicVariant)
      };
    },
    getProducts(opts) {
      const includeHidden = Boolean(opts && opts.includeHidden);
      if (cloudRuntime.active && Array.isArray(cloudRuntime.products)) {
        const cloudList = clone(cloudRuntime.products);
        return includeHidden ? cloudList : cloudList.filter((p) => p && p.isActive !== false && p.showInStorefront !== false);
      }
      const list = readJSON(KEYS.PRODUCTS, DEFAULT_PRODUCTS);
      const erp = getSharedErpState();
      const mapped = list.map((p) => {
        const clean = clone(p);
        delete clean.cost;
        delete clean.cost_price;
        const erpProd = erp
          ? ((erp.products || []).find((ep) => ep.id === clean.id) || (erp.product && erp.product.id === clean.id ? erp.product : null))
          : null;
        if (erpProd) {
          clean.name = erpProd.name || clean.name;
          clean.price = Number(erpProd.base_price != null ? erpProd.base_price : clean.price);
          clean.hasOdooVariants = true;
          const mainImg = (Array.isArray(erpProd.images) && erpProd.images[0]) || '';
          const valById = Object.fromEntries((erp.values || []).map((v) => [v.id, v]));
          const ptavById = Object.fromEntries((erp.ptavs || []).map((pt) => [pt.id, pt]));
          if (Array.isArray(clean.variants) && clean.variants.length) {
            clean.variants = clean.variants.map((vr, idx) => {
              const pt = ptavById[vr.id];
              const val = pt ? valById[pt.attribute_value_id] : null;
              const swatchImg = val && val.image_url ? val.image_url : '';
              return {
                ...vr,
                img: swatchImg || (idx === 0 && mainImg ? mainImg : (mainImg || vr.img))
              };
            });
          } else if (mainImg) {
            clean.variants = [{ id: 'default', name: 'قياسي', colorHex: '#221B17', img: mainImg }];
          }
        }
        return clean;
      });
      return includeHidden ? mapped : mapped.filter((p) => p && p.isActive !== false && p.showInStorefront !== false);
    },
    saveProducts(list) {
      const cleanList = (list || []).map((p) => {
        const c = clone(p);
        delete c.cost;
        delete c.cost_price;
        return c;
      });
      writeJSON(KEYS.PRODUCTS, cleanList);
    },
    getCoupons() {
      const erp = getSharedErpState();
      if (erp && Array.isArray(erp.coupons) && erp.coupons.length) {
        return clone(erp.coupons);
      }
      return clone(DEFAULT_COUPONS);
    },
    getZones() {
      if (cloudRuntime.active && Array.isArray(cloudRuntime.zones) && cloudRuntime.zones.length) {
        return clone(cloudRuntime.zones);
      }
      const erp = getSharedErpState();
      if (erp && Array.isArray(erp.zones) && erp.zones.length) {
        return clone(erp.zones);
      }
      return [{ id: 'z1', name: 'طرابلس — وسط المدينة', fee: 15, eta: '2–3 ساعات' }];
    },
    async validateCouponAsync(code, subtotal) {
      const cleanCode = String(code || '').trim().toUpperCase();
      if (!cleanCode) return { valid: false, reason: 'empty' };

      if (this.isCloudActive()) {
        const res = await global.OrbitSupabaseClient.validatePromoCode(
          cloudRuntime.restaurant.id,
          cleanCode,
          subtotal
        );
        if (res && (res.ok === true || res.valid === true)) {
          const isFreeDelivery = Boolean(res.free_delivery || res.discount_type === 'free_delivery');
          const mappedType = isFreeDelivery ? 'freeship' : (res.discount_type || 'fixed');
          const rawValue = (res.discount_value !== undefined && res.discount_value !== null)
            ? Number(res.discount_value)
            : Number(res.discount_amount || 0);
          const discountAmount = Number(res.discount_amount || 0);
          const buyQty = Number(res.buy_qty || 0);
          const getQty = Number(res.get_qty || 0);
          const getDiscountPct = Number(res.get_discount_pct != null ? res.get_discount_pct : 100);
          const label = isFreeDelivery
            ? 'توصيل مجاني'
            : (mappedType === 'buy_x_get_y'
              ? `اشترِ ${buyQty} واحصل على ${getQty}${getDiscountPct < 100 ? ` بخصم ${getDiscountPct}%` : ' مجاناً'}`
              : (mappedType === 'percent'
                ? `خصم ${rawValue}%`
                : `خصم ${Number(discountAmount || rawValue).toFixed(3)} د.ل`));
          return {
            valid: true,
            promo_id: res.promo_id || null,
            code: res.code || cleanCode,
            type: mappedType,
            discount_type: res.discount_type || mappedType,
            value: isFreeDelivery ? 0 : rawValue,
            discount_value: isFreeDelivery ? 0 : rawValue,
            discountAmount,
            freeDelivery: isFreeDelivery,
            buy_qty: buyQty,
            get_qty: getQty,
            get_discount_pct: getDiscountPct,
            label
          };
        }
        const errMsg = (res && (res.error || res.reason)) || 'not_found';
        return { valid: false, reason: errMsg, error: (res && res.error) ? String(res.error) : null };
      }

      const list = this.getCoupons();
      const found = list.find((c) => c.code.toUpperCase() === cleanCode && c.active);
      if (!found) return { valid: false, reason: 'not_found' };
      if (Number(subtotal || 0) < Number(found.minOrder || 0)) {
        return { valid: false, reason: 'min_order', minOrder: found.minOrder };
      }
      return Object.assign({ valid: true }, found);
    },
    async verifyCartStockLive(items) {
      if (!this.isCloudActive() || !global.OrbitSupabaseClient || typeof global.OrbitSupabaseClient.fetchLiveVariantStock !== 'function') {
        return { ok: true, shortages: [], checked: false };
      }
      const rid = cloudRuntime.restaurant && cloudRuntime.restaurant.id;
      const neededByVariant = new Map();
      const metaByVariant = new Map();
      (Array.isArray(items) ? items : []).forEach((it) => {
        const vid = isUuid(it && it.variant_id) ? String(it.variant_id) : null;
        if (!vid) return;
        const qty = Math.max(1, Number((it && it.qty) || 1));
        neededByVariant.set(vid, (neededByVariant.get(vid) || 0) + qty);
        if (!metaByVariant.has(vid)) {
          metaByVariant.set(vid, (it && (it.name || it.variant_label || it.sku)) || 'الصنف');
        }
      });
      const ids = Array.from(neededByVariant.keys());
      if (!ids.length) return { ok: true, shortages: [], checked: false };

      const liveMap = await global.OrbitSupabaseClient.fetchLiveVariantStock(ids, rid);
      const shortages = [];
      ids.forEach((vid) => {
        const needed = neededByVariant.get(vid) || 1;
        const live = liveMap && liveMap[vid];
        if (!live || !live.is_active) {
          shortages.push({ variant_id: vid, label: metaByVariant.get(vid), requested: needed, available: 0 });
        } else if (!live.is_dynamic && live.available_qty < needed) {
          shortages.push({ variant_id: vid, label: metaByVariant.get(vid), requested: needed, available: live.available_qty });
        }
      });
      if (shortages.length) {
        if (typeof global.OrbitSupabaseClient.invalidateStorefrontCache === 'function') {
          global.OrbitSupabaseClient.invalidateStorefrontCache();
        }
        try { localStorage.removeItem('orbit_swr_storefront_v1'); } catch (e) {
          if (typeof console !== 'undefined' && console.debug) console.debug('[OrbitStock] Cache clear skipped:', e);
        }
      }
      return { ok: shortages.length === 0, shortages, checked: true };
    },
    async submitOrderAsync(orderInput) {
      // Cloud mode: authoritative server-side RPC (Telegram notification runs 100% server-side via DB Webhook)
      if (this.isCloudActive()) {
        const rid = cloudRuntime.restaurant.id;
        // V7-3.3 (P1-2): Separate live stock_qty check from 90s catalog cache before submitting
        const stockCheck = await this.verifyCartStockLive(orderInput.items);
        if (!stockCheck.ok && stockCheck.shortages.length) {
          const first = stockCheck.shortages[0];
          throw new Error(`الكمية غير متوفرة حالياً للصنف "${first.label}" (المتوفر الآن: ${first.available})`);
        }
        const rpcItems = (orderInput.items || []).map((it) => ({
          product_id: it.productId,
          variant_id: isUuid(it.variant_id) ? it.variant_id : null,
          selected_ptav_ids: Array.isArray(it.selected_ptav_ids) ? it.selected_ptav_ids : [],
          no_variant_ptav_ids: Array.isArray(it.no_variant_ptav_ids) ? it.no_variant_ptav_ids : [],
          custom_values: it.custom_values || {},
          variant_label: it.variant_label || `${it.color || ''} · ${it.size || ''}`,
          qty: Number(it.qty || 1),
          item_note: it.note || ''
        }));

        const res = await global.OrbitSupabaseClient.createOdooStoreOrder({
          restaurant_id: rid,
          customer_name: orderInput.customerName,
          customer_phone: orderInput.customerPhone,
          customer_whatsapp: orderInput.customerPhone,
          delivery_address: orderInput.city || orderInput.deliveryZone || '',
          delivery_zone_id: isUuid(orderInput.deliveryZoneId) ? orderInput.deliveryZoneId : null,
          promo_code: (orderInput.couponCode || orderInput.coupon) ? String(orderInput.couponCode || orderInput.coupon).trim().toUpperCase() : null,
          delivery_fee: Number(orderInput.deliveryFee || 0),
          order_note: orderInput.coupon ? `كوبون: ${orderInput.coupon}` : '',
          items: rpcItems,
          idempotency_key: orderInput.idempotencyKey || null,
          fbclid: orderInput.fbclid || null,
          fbc: orderInput.fbc || null,
          fbp: orderInput.fbp || null,
          utm_source: orderInput.utm_source || null,
          utm_medium: orderInput.utm_medium || null,
          utm_campaign: orderInput.utm_campaign || null
        });

        // Invalidate stale storefront caches and refresh public stock counts in background
        if (typeof global.OrbitSupabaseClient.invalidateStorefrontCache === 'function') {
          global.OrbitSupabaseClient.invalidateStorefrontCache();
        }
        try { localStorage.removeItem('orbit_swr_storefront_v1'); } catch (e) {
          if (typeof console !== 'undefined' && console.debug) console.debug('[OrbitStock] Post-order SWR clear skipped:', e);
        }
        this.hydrateFromCloud({ force: true }).catch((err) => {
          if (typeof console !== 'undefined' && console.debug) console.debug('[OrbitStock] Post-order refresh skipped:', err && err.message ? err.message : err);
        });

        return {
          id: res.order_id,
          order_number: res.tracking_code || ('OB-' + res.display_number),
          tracking_code: res.tracking_code,
          display_number: res.display_number,
          subtotal: Number(res.subtotal || 0),
          delivery_fee: Number(res.delivery_fee || 0),
          total: Number(res.total || 0),
          cod_due: Number(res.cod_due || 0),
          mode: 'cloud'
        };
      }

      // Local fallback mode
      return this.submitOrder(orderInput);
    },
    submitOrder(orderInput) {
      const erp = getSharedErpState();
      const odooItems = (orderInput.items || []).filter((it) => it.variant_id);
      const flatItems = (orderInput.items || []).filter((it) => !it.variant_id);

      let createdOrder = null;

      // 1. Atomic Odoo variant order creation (updates stock + stockMovements + orderItems)
      if (erp && global.OrbitOrdersReturnsEngine && global.OrbitVariantsEngine && odooItems.length > 0 && flatItems.length === 0) {
        const res = global.OrbitOrdersReturnsEngine.createOrderWithVariants(erp, global.OrbitVariantsEngine, {
          customer_name: orderInput.customerName,
          customer_phone: orderInput.customerPhone,
          customer_whatsapp: orderInput.customerPhone,
          delivery_zone: orderInput.deliveryZone || orderInput.city,
          delivery_address: orderInput.city,
          delivery_fee: orderInput.deliveryFee,
          deposit_paid: 0,
          note: orderInput.coupon ? `كوبون: ${orderInput.coupon}` : '',
          items: odooItems.map((it) => ({
            variant_id: it.variant_id,
            product_name: it.name,
            variant_label: it.variant_label || `${it.color} · ${it.size}`,
            qty: it.qty,
            no_variant_ptav_ids: it.no_variant_ptav_ids || [],
            custom_values: it.custom_values || {}
          }))
        });
        createdOrder = res.order;
        if (orderInput.discount > 0) {
          createdOrder.discount = orderInput.discount;
          createdOrder.total = Math.max(0, Number((createdOrder.subtotal - orderInput.discount + createdOrder.delivery_fee).toFixed(3)));
          createdOrder.cod_due = createdOrder.total;
        }
        if (erp.couriers && erp.couriers[0]) {
          erp.couriers[0].codBalance = Number((Number(erp.couriers[0].codBalance || 0) + createdOrder.cod_due).toFixed(3));
        }
        writeJSON(KEYS.ERP_STATE, erp);
        return createdOrder;
      }

      // 2. Mixed or standard catalog order — still synced directly into unified ERP state for admin.html
      const orderId = 'ORD-' + Date.now();
      const orderNumber = 'OB-' + Math.floor(1000 + Math.random() * 9000);
      const itemsMapped = (orderInput.items || []).map((it, idx) => ({
        id: 'oi_' + Date.now() + '_' + idx,
        order_id: orderId,
        product_id: it.productId,
        variant_id: it.variant_id || null,
        sku: it.sku || it.productId,
        barcode: it.barcode || '',
        name: it.name,
        variant_label: it.variant_label || `${it.color || ''} · مقاس ${it.size || ''}`,
        qty: it.qty,
        returned_qty: 0,
        unit_price: it.price,
        line_total: Number((it.price * it.qty).toFixed(3)),
        no_variant_ptav_ids: it.no_variant_ptav_ids || [],
        custom_values: it.custom_values || {}
      }));

      const total = Math.max(0, Number((orderInput.subtotal - (orderInput.discount || 0) + (orderInput.deliveryFee || 0)).toFixed(3)));
      createdOrder = {
        id: orderId,
        order_number: orderNumber,
        customer_name: orderInput.customerName,
        customer_phone: orderInput.customerPhone,
        customer_whatsapp: orderInput.customerPhone,
        delivery_zone: orderInput.deliveryZone || orderInput.city,
        delivery_address: orderInput.city,
        status: 'pending',
        subtotal: orderInput.subtotal,
        discount: orderInput.discount || 0,
        delivery_fee: orderInput.deliveryFee || 0,
        total,
        deposit_paid: 0,
        cod_due: total,
        note: orderInput.coupon ? `كوبون: ${orderInput.coupon}` : '',
        items: itemsMapped,
        created_at: new Date().toISOString()
      };

      if (erp) {
        for (const it of odooItems) {
          const v = (erp.variants || []).find((x) => x.id === it.variant_id);
          if (v && !v.is_dynamic) {
            if (v.stock_qty < it.qty) {
              throw new Error(`الكمية غير كافية للصنف ${v.sku} (المتوفر: ${v.stock_qty})`);
            }
            v.stock_qty -= it.qty;
            erp.stockMovements = erp.stockMovements || [];
            erp.stockMovements.unshift({
              id: 'mov_' + Date.now() + '_' + v.sku,
              variant_id: v.id,
              sku: v.sku,
              movement_type: 'SALE',
              qty_delta: -it.qty,
              balance_after: v.stock_qty,
              ref_order_id: orderId,
              note: `بيع طلب ${orderNumber}`,
              created_at: new Date().toISOString()
            });
          }
        }
        erp.orders = erp.orders || [];
        erp.orders.unshift(createdOrder);
        erp.orderItems = erp.orderItems || [];
        erp.orderItems.push(...itemsMapped);
        if (erp.couriers && erp.couriers[0]) {
          erp.couriers[0].codBalance = Number((Number(erp.couriers[0].codBalance || 0) + createdOrder.cod_due).toFixed(3));
        }
        writeJSON(KEYS.ERP_STATE, erp);
      }

      const prods = this.getProducts();
      flatItems.forEach((it) => {
        const p = prods.find((x) => x.id === it.productId || x.name === it.name);
        if (p && typeof p.stock === 'number') p.stock = Math.max(0, p.stock - it.qty);
      });
      this.saveProducts(prods);

      return createdOrder;
    }
  };

  // P3.1 Speed-Engineer: Client-side WebP Image Compressor (Zero CDN, maxW=1000, quality=0.82, target <120KB)
  function canvasToWebpBlob(canvas, quality) {
    return new Promise((resolve, reject) => {
      canvas.toBlob((blob) => {
        if (!blob) return reject(new Error('فشل ضغط الصورة إلى WebP'));
        resolve(blob);
      }, 'image/webp', quality);
    });
  }

  function compressImageToWebP(file, opts) {
    return new Promise((resolve, reject) => {
      if (!file) return reject(new Error('لم يتم اختيار صورة'));
      const maxW = Number((opts && (opts.maxWidth || opts.maxW)) || 1000);
      const startQ = Number((opts && opts.quality) || 0.82);
      const maxBytes = Number((opts && opts.maxBytes) || (120 * 1024));
      const reader = new FileReader();
      reader.onerror = () => reject(new Error('تعذر قراءة ملف الصورة'));
      reader.onload = () => {
        const img = new Image();
        img.onerror = () => reject(new Error('ملف صورة غير صالح'));
        img.onload = async () => {
          try {
            let curMaxW = maxW;
            let best = null;
            for (let pass = 0; pass < 3; pass++) {
              const scale = img.width > curMaxW ? (curMaxW / img.width) : 1;
              const w = Math.max(1, Math.round(img.width * scale));
              const h = Math.max(1, Math.round(img.height * scale));
              const canvas = document.createElement('canvas');
              canvas.width = w;
              canvas.height = h;
              const ctx = canvas.getContext('2d');
              ctx.drawImage(img, 0, 0, w, h);

              let q = startQ;
              for (let step = 0; step < 5; step++) {
                const blob = await canvasToWebpBlob(canvas, q);
                best = { blob, width: w, height: h, sizeBytes: blob.size, quality: Number(q.toFixed(2)), mimeType: 'image/webp' };
                if (blob.size <= maxBytes) return resolve(best);
                q = Math.max(0.35, q - 0.12);
              }
              curMaxW = Math.max(320, Math.round(curMaxW * 0.78));
            }
            resolve(best);
          } catch (err) {
            reject(err);
          }
        };
        img.src = reader.result;
      };
      reader.readAsDataURL(file);
    });
  }

  // v8.3.0-P2 Speed-Engineer: Dual WebP compressor (full 1000px <=120KB + catalog/cart thumb 360px <=30KB)
  async function compressImageWithThumb(file, opts) {
    if (!file) throw new Error('لم يتم اختيار صورة');
    const o = (opts && typeof opts === 'object') ? opts : {};
    const fullOpts = Object.assign(
      { maxWidth: 1000, maxBytes: 120 * 1024, quality: 0.82 },
      (o.full && typeof o.full === 'object') ? o.full : {
        maxWidth: o.maxWidth || o.maxW || 1000,
        maxBytes: o.maxBytes || (120 * 1024),
        quality: o.quality || 0.82
      }
    );
    const thumbOpts = Object.assign(
      { maxWidth: 360, maxBytes: 30 * 1024, quality: 0.76 },
      (o.thumb && typeof o.thumb === 'object') ? o.thumb : {}
    );
    const full = await compressImageToWebP(file, fullOpts);
    let thumb = null;
    try {
      thumb = await compressImageToWebP(file, thumbOpts);
    } catch (_thumbErr) {
      thumb = null;
    }
    return { full, thumb };
  }

  function blobToDataUrl(blob) {
    return new Promise((resolve, reject) => {
      const r = new FileReader();
      r.onerror = () => reject(new Error('تعذر قراءة الصورة المضغوطة'));
      r.onload = () => resolve(String(r.result || ''));
      r.readAsDataURL(blob);
    });
  }

  function isDataImageUri(val) {
    return typeof val === 'string' && /^\s*data:image\//i.test(val);
  }


  // V6-1.4: Shared double-submit button lock & stable action-scoped idempotency keys
  const _idemScopeMap = new Map();
  function getActionIdempotencyKey(scopeKey, prefix) {
    const k = String(scopeKey || 'default');
    if (!_idemScopeMap.has(k)) {
      const rand = (typeof crypto !== 'undefined' && crypto.randomUUID)
        ? crypto.randomUUID()
        : (Date.now().toString(36) + '-' + Math.random().toString(36).slice(2, 10));
      _idemScopeMap.set(k, `${prefix || 'act'}_${rand}`);
    }
    return _idemScopeMap.get(k);
  }
  function clearActionIdempotencyKey(scopeKey) {
    _idemScopeMap.delete(String(scopeKey || 'default'));
  }
  async function withButtonLock(btn, fn) {
    if (btn && btn.dataset && btn.dataset.orbitBusy === '1') return;
    if (btn) {
      if (btn.dataset) btn.dataset.orbitBusy = '1';
      btn.disabled = true;
      btn.setAttribute('aria-busy', 'true');
    }
    try {
      return await fn();
    } finally {
      if (btn && btn.isConnected) {
        btn.disabled = false;
        if (btn.dataset) delete btn.dataset.orbitBusy;
        btn.removeAttribute('aria-busy');
      }
    }
  }
  function sanitizeCsvCell(v) {
    let s = String(v == null ? '' : v);
    const trimmed = s.replace(/^[\s\u0000-\u001F]+/, '');
    if (/^[=+@]/.test(trimmed) || (/^-/.test(trimmed) && !/^-\d+(\.\d+)?$/.test(trimmed)) || /^[\t\r]/.test(s)) {
      s = "'" + s;
    }
    if (/[",\r\n]/.test(s)) return '"' + s.replace(/"/g, '""') + '"';
    return s;
  }
  global.OrbitUiGuard = {
    withButtonLock,
    getActionIdempotencyKey,
    clearActionIdempotencyKey,
    sanitizeCsvCell
  };

  global.OrbitMedia = {
    compressImageToWebP,
    compressToWebP: compressImageToWebP,
    compressImageWithThumb,
    blobToDataUrl,
    isDataImageUri
  };

  if (typeof module === 'object' && module.exports) {
    module.exports = OrbitBoutiqueDB;
  } else {
    global.OrbitBoutiqueDB = OrbitBoutiqueDB;
  }
})(typeof window !== 'undefined' ? window : globalThis);
