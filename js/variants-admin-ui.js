/* Orbit Suite — Phase 2: Odoo 18 Variants Admin UI Module
 * Reusable controller that mounts inside any store admin dashboard (Bakery / Men / Women)
 * Depends on: window.OrbitVariantsEngine (shared/variants-engine.js)
 */
(function (root, factory) {
  if (typeof module === 'object' && module.exports) {
    module.exports = factory();
  } else {
    root.OrbitVariantsAdminUI = factory();
  }
})(typeof globalThis !== 'undefined' ? globalThis : this, function () {
  'use strict';

  const CREATE_MODE_LABELS = {
    always: 'فوري (ينشئ SKU ومخزون)',
    dynamic: 'ديناميكي (ينشئ SKU عند الطلب)',
    no_variant: 'بدون متغير (خيار إضافي)'
  };

  const DISPLAY_TYPE_LABELS = {
    color: 'دوائر ألوان (Color)',
    pills: 'أزرار مقاسات (Pills)',
    radio: 'اختيار فردي (Radio)',
    select: 'قائمة منسدلة (Select)',
    multi: 'اختيار متعدد (Multi)'
  };

  function createSeedState(storeType) {
    if (storeType === 'bakery') {
      const attrs = [
        { id: 'attr_flavor', name: 'النكهة / الحشوة', create_variant: 'always', display_type: 'color', sequence: 10 },
        { id: 'attr_pack', name: 'حجم العبوة', create_variant: 'always', display_type: 'pills', sequence: 20 },
        { id: 'attr_cake_tier', name: 'حجم الكعكة المخصصة', create_variant: 'dynamic', display_type: 'radio', sequence: 30 },
        { id: 'attr_note', name: 'إضافات وكتابة على الكيك', create_variant: 'no_variant', display_type: 'multi', sequence: 40 }
      ];
      const values = [
        { id: 'val_pist', attribute_id: 'attr_flavor', name: 'فستق محمّص', html_color: '#879e4f', default_extra_price: 6, is_custom: false, sequence: 10 },
        { id: 'val_choco', attribute_id: 'attr_flavor', name: 'شوكولاتة بلجيكية', html_color: '#4e2f1e', default_extra_price: 4, is_custom: false, sequence: 20 },
        { id: 'val_pack1', attribute_id: 'attr_pack', name: 'قطعة واحدة', html_color: '', default_extra_price: 0, is_custom: false, sequence: 10 },
        { id: 'val_pack4', attribute_id: 'attr_pack', name: 'بوكس 4 قطع', html_color: '', default_extra_price: 52, is_custom: false, sequence: 20 },
        { id: 'val_tier1', attribute_id: 'attr_cake_tier', name: 'طابق واحد (8 أشخاص)', html_color: '', default_extra_price: 0, is_custom: false, sequence: 10 },
        { id: 'val_tier2', attribute_id: 'attr_cake_tier', name: 'طابقان (18 شخص)', html_color: '', default_extra_price: 140, is_custom: false, sequence: 20 },
        { id: 'val_write', attribute_id: 'attr_note', name: 'كتابة عبارة مخصصة', html_color: '', default_extra_price: 10, is_custom: true, sequence: 10 },
        { id: 'val_candle', attribute_id: 'attr_note', name: 'شموع وكارت إهداء', html_color: '', default_extra_price: 8, is_custom: false, sequence: 20 }
      ];
      const product = { id: 'prod_croissant', slug: 'OB-CRS', name: 'كرواسون الزبدة الفرنسي', base_price: 20, default_cost: 9 };
      const lines = [
        { id: 'line_1', product_id: product.id, attribute_id: 'attr_flavor', sequence: 10, is_active: true },
        { id: 'line_2', product_id: product.id, attribute_id: 'attr_pack', sequence: 20, is_active: true },
        { id: 'line_3', product_id: product.id, attribute_id: 'attr_note', sequence: 30, is_active: true }
      ];
      const ptavs = [
        { id: 'pt_pist', product_id: product.id, attribute_line_id: 'line_1', attribute_id: 'attr_flavor', attribute_value_id: 'val_pist', price_extra: 6, ptav_active: true },
        { id: 'pt_choco', product_id: product.id, attribute_line_id: 'line_1', attribute_id: 'attr_flavor', attribute_value_id: 'val_choco', price_extra: 4, ptav_active: true },
        { id: 'pt_p1', product_id: product.id, attribute_line_id: 'line_2', attribute_id: 'attr_pack', attribute_value_id: 'val_pack1', price_extra: 0, ptav_active: true },
        { id: 'pt_p4', product_id: product.id, attribute_line_id: 'line_2', attribute_id: 'attr_pack', attribute_value_id: 'val_pack4', price_extra: 52, ptav_active: true },
        { id: 'pt_wr', product_id: product.id, attribute_line_id: 'line_3', attribute_id: 'attr_note', attribute_value_id: 'val_write', price_extra: 10, ptav_active: true }
      ];
      return { storeType, product, attributes: attrs, values, lines, ptavs, exclusions: [], variants: [], orderItems: [{ id: 'oi_demo', variant_id: '' }] };
    }

    const isWomen = storeType === 'women';
    const attrs = [
      { id: 'attr_color', name: 'اللون', create_variant: 'always', display_type: 'color', sequence: 10 },
      { id: 'attr_size', name: isWomen ? 'المقاس / الطول' : 'المقاس', create_variant: 'always', display_type: 'pills', sequence: 20 },
      { id: 'attr_gift', name: 'خدمات إضافية (تغليف/إهداء)', create_variant: 'no_variant', display_type: 'multi', sequence: 30 }
    ];
    const values = [
      { id: 'val_blk', attribute_id: 'attr_color', name: isWomen ? 'أسود ملكي' : 'أونيكس أسود', html_color: '#1b1d22', default_extra_price: 0, is_custom: false, sequence: 10 },
      { id: 'val_snd', attribute_id: 'attr_color', name: isWomen ? 'رملي دافئ' : 'زيتوني داكن', html_color: isWomen ? '#c9b39c' : '#4a5d46', default_extra_price: 15, is_custom: false, sequence: 20 },
      { id: 'val_s1', attribute_id: 'attr_size', name: isWomen ? '54' : 'M', html_color: '', default_extra_price: 0, is_custom: false, sequence: 10 },
      { id: 'val_s2', attribute_id: 'attr_size', name: isWomen ? '56' : 'L', html_color: '', default_extra_price: 0, is_custom: false, sequence: 20 },
      { id: 'val_s3', attribute_id: 'attr_size', name: isWomen ? '58 (طول خاص)' : 'XXL', html_color: '', default_extra_price: 25, is_custom: false, sequence: 30 },
      { id: 'val_wrap', attribute_id: 'attr_gift', name: 'تغليف هدية فاخر', html_color: '', default_extra_price: 20, is_custom: false, sequence: 10 },
      { id: 'val_card', attribute_id: 'attr_gift', name: 'كارت إهداء (نص مخصص)', html_color: '', default_extra_price: 10, is_custom: true, sequence: 20 }
    ];
    const product = isWomen
      ? { id: 'prod_abaya', slug: 'OW-ABY', name: 'عباية الكريب الياباني الحريري', base_price: 390, default_cost: 190 }
      : { id: 'prod_bomber', slug: 'OM-BMB', name: 'جاكيت البومبر المعماري', base_price: 320, default_cost: 155 };
    const lines = [
      { id: 'line_1', product_id: product.id, attribute_id: 'attr_color', sequence: 10, is_active: true },
      { id: 'line_2', product_id: product.id, attribute_id: 'attr_size', sequence: 20, is_active: true },
      { id: 'line_3', product_id: product.id, attribute_id: 'attr_gift', sequence: 30, is_active: true }
    ];
    const ptavs = [
      { id: 'pt_blk', product_id: product.id, attribute_line_id: 'line_1', attribute_id: 'attr_color', attribute_value_id: 'val_blk', price_extra: 0, ptav_active: true },
      { id: 'pt_snd', product_id: product.id, attribute_line_id: 'line_1', attribute_id: 'attr_color', attribute_value_id: 'val_snd', price_extra: 15, ptav_active: true },
      { id: 'pt_s1', product_id: product.id, attribute_line_id: 'line_2', attribute_id: 'attr_size', attribute_value_id: 'val_s1', price_extra: 0, ptav_active: true },
      { id: 'pt_s2', product_id: product.id, attribute_line_id: 'line_2', attribute_id: 'attr_size', attribute_value_id: 'val_s2', price_extra: 0, ptav_active: true },
      { id: 'pt_s3', product_id: product.id, attribute_line_id: 'line_2', attribute_id: 'attr_size', attribute_value_id: 'val_s3', price_extra: 25, ptav_active: true },
      { id: 'pt_wrap', product_id: product.id, attribute_line_id: 'line_3', attribute_id: 'attr_gift', attribute_value_id: 'val_wrap', price_extra: 20, ptav_active: true },
      { id: 'pt_card', product_id: product.id, attribute_line_id: 'line_3', attribute_id: 'attr_gift', attribute_value_id: 'val_card', price_extra: 10, ptav_active: true }
    ];
    // Default realistic Odoo exclusion: Sand/Olive + XXL/58 unavailable
    const exclusions = [{ id: 'ex_1', product_id: product.id, ptav_id: 'pt_snd', excluded_ptav_ids: ['pt_s3'] }];
    return { storeType, product, attributes: attrs, values, lines, ptavs, exclusions, variants: [], orderItems: [] };
  }

  function ensureMultiProduct(state) {
    if (!Array.isArray(state.products) || !state.products.length) {
      state.products = state.product ? [state.product] : [];
    }
    if (!state.activeProductId && state.products[0]) {
      state.activeProductId = state.products[0].id;
    }
    const active = state.products.find((p) => p.id === state.activeProductId) || state.products[0];
    if (active) {
      state.product = active;
      state.activeProductId = active.id;
    }
    return active;
  }

  function runSync(state, Engine) {
    const activeProd = ensureMultiProduct(state);
    if (!activeProd) return { created: 0, reactivated: 0, archived: 0 };

    const attrsById = {};
    for (const a of state.attributes) attrsById[a.id] = a;

    const prodLines = (state.lines || []).filter((l) => l.product_id === activeProd.id);
    const prodPtavs = (state.ptavs || []).filter((p) => p.product_id === activeProd.id);
    const prodExclusions = (state.exclusions || []).filter((e) => e.product_id === activeProd.id);
    const otherVariants = (state.variants || []).filter((v) => v.product_id && v.product_id !== activeProd.id);
    const prodVariants = (state.variants || []).filter((v) => !v.product_id || v.product_id === activeProd.id);

    // Pass all existing SKUs via existingVariants? Keep other products' SKUs collision-free too
    const res = Engine.syncProductVariants(
      activeProd,
      attrsById,
      prodLines,
      prodPtavs,
      prodExclusions,
      prodVariants
    );

    const valById = {};
    for (const v of state.values) valById[v.id] = v;
    const ptavById = {};
    for (const p of state.ptavs) ptavById[p.id] = p;

    const otherSkus = new Set(otherVariants.map((v) => String(v.sku || '').toUpperCase()));
    for (const v of res.variants) {
      v.product_id = activeProd.id;
      if (v.moving_avg_cost == null) v.moving_avg_cost = Number(v.cost_price || activeProd.default_cost || 0);
      if (otherSkus.has(String(v.sku || '').toUpperCase()) && Engine.buildUniqueSku) {
        v.sku = Engine.buildUniqueSku(activeProd.slug || activeProd.id, v.ptav_ids || [], otherSkus);
      }
      otherSkus.add(String(v.sku || '').toUpperCase());

      const ids = v.ptav_ids || (v.combination_indices ? v.combination_indices.split(',') : []);
      v.label = ids
        .map((pid) => {
          const pt = ptavById[pid];
          const val = pt ? valById[pt.attribute_value_id] : null;
          return val ? val.name : pid;
        })
        .join(' / ');
    }
    state.variants = [...otherVariants, ...res.variants];
    return res.stats;
  }

  function addProduct(state, Engine, input) {
    ensureMultiProduct(state);
    const name = String(input && input.name || '').trim();
    if (!name) throw new Error('اسم المنتج مطلوب');
    const basePrice = Number(input.base_price || 0);
    const defaultCost = Number(input.default_cost || 0);
    if (basePrice < 0 || defaultCost < 0) throw new Error('السعر والتكلفة يجب أن يكونا صفراً أو أكبر');

    const rawSlug = String(input.slug || '').trim().toUpperCase().replace(/[^A-Z0-9-]/g, '');
    const id = 'prod_' + Date.now() + '_' + Math.floor(Math.random() * 1000);
    const slug = rawSlug || ('OW-' + String(state.products.length + 1).padStart(2, '0'));
    const prod = {
      id,
      slug,
      name,
      base_price: basePrice,
      default_cost: defaultCost,
      category_id: input.category_id || null,
      brand_id: input.brand_id || null,
      show_in_storefront: input.show_in_storefront !== false,
      is_featured: Boolean(input.is_featured),
      is_new: input.is_new !== false,
      is_on_sale: Boolean(input.is_on_sale),
      fabric_type: String(input.fabric_type || '').trim(),
      care_instructions: String(input.care_instructions || '').trim(),
      short_description: String(input.short_description || '').trim()
    };
    state.products.push(prod);
    state.product = prod;
    state.activeProductId = prod.id;

    // Bind default 'always' attributes (Color + Size) to the new product so its matrix generates immediately
    const bindAttrs = (state.attributes || []).filter((a) => a.create_variant === 'always');
    for (const attr of bindAttrs) {
      const lineId = 'line_' + prod.id + '_' + attr.id;
      state.lines.push({ id: lineId, product_id: prod.id, attribute_id: attr.id, sequence: attr.sequence || 10, is_active: true });
      const vals = (state.values || []).filter((v) => v.attribute_id === attr.id).slice(0, 2);
      for (const v of vals) {
        state.ptavs.push({
          id: 'pt_' + prod.id.slice(-4) + '_' + v.id.replace(/^val_/, ''),
          product_id: prod.id,
          attribute_line_id: lineId,
          attribute_id: attr.id,
          attribute_value_id: v.id,
          price_extra: Number(v.default_extra_price || 0),
          ptav_active: true
        });
      }
    }
    runSync(state, Engine);
    return prod;
  }

  function selectProduct(state, productId) {
    ensureMultiProduct(state);
    const found = state.products.find((p) => p.id === productId);
    if (!found) throw new Error('المنتج غير موجود');
    state.product = found;
    state.activeProductId = found.id;
    return found;
  }

  function addAttributeValueAndBind(state, Engine, input) {
    const activeProd = ensureMultiProduct(state);
    const val = addAttributeValue(state, input);
    if (activeProd) {
      let line = (state.lines || []).find((l) => l.product_id === activeProd.id && l.attribute_id === val.attribute_id);
      if (!line) {
        const attr = (state.attributes || []).find((a) => a.id === val.attribute_id);
        line = {
          id: 'line_' + activeProd.id + '_' + val.attribute_id,
          product_id: activeProd.id,
          attribute_id: val.attribute_id,
          sequence: attr ? attr.sequence : 50,
          is_active: true
        };
        state.lines.push(line);
      }
      state.ptavs.push({
        id: 'pt_' + Date.now().toString(36) + '_' + Math.floor(Math.random() * 1000).toString(36),
        product_id: activeProd.id,
        attribute_line_id: line.id,
        attribute_id: val.attribute_id,
        attribute_value_id: val.id,
        price_extra: Number(val.default_extra_price || 0),
        ptav_active: true
      });
      runSync(state, Engine);
    }
    return val;
  }

  function addAttribute(state, Engine, input) {
    const valid = Engine.validateAttributeDefinition(input);
    const id = 'attr_' + Date.now() + '_' + Math.floor(Math.random() * 100);
    const created = { id, ...valid, sequence: (state.attributes.length + 1) * 10 };
    state.attributes.push(created);
    return created;
  }

  function addAttributeValue(state, input) {
    if (!input || !input.attribute_id || !String(input.name || '').trim()) {
      throw new Error('Attribute and value name are required');
    }
    const val = {
      id: 'val_' + Date.now() + '_' + Math.floor(Math.random() * 100),
      attribute_id: input.attribute_id,
      name: String(input.name).trim(),
      html_color: input.html_color || '',
      default_extra_price: Number(input.default_extra_price || 0),
      is_custom: Boolean(input.is_custom),
      sequence: (state.values.length + 1) * 10
    };
    state.values.push(val);
    return val;
  }

  function addExclusion(state, Engine, ptavId, excludedPtavId) {
    if (!ptavId || !excludedPtavId || ptavId === excludedPtavId) {
      throw new Error('Select two distinct attribute values');
    }
    state.exclusions.push({
      id: 'ex_' + Date.now(),
      product_id: state.product.id,
      ptav_id: ptavId,
      excluded_ptav_ids: [excludedPtavId]
    });
    return runSync(state, Engine);
  }

  function removeExclusion(state, Engine, exclusionId) {
    state.exclusions = state.exclusions.filter((e) => e.id !== exclusionId);
    return runSync(state, Engine);
  }

  function updatePtavPriceExtra(state, Engine, ptavId, newExtra) {
    const pt = state.ptavs.find((p) => p.id === ptavId);
    if (!pt) throw new Error('PTAV not found');
    pt.price_extra = Number(newExtra || 0);
    return runSync(state, Engine);
  }

  function removeOrArchiveVariant(state, Engine, variantId) {
    const idx = state.variants.findIndex((v) => v.id === variantId);
    if (idx === -1) throw new Error('Variant not found');
    const res = Engine.safeDeleteOrArchiveVariant(state.variants[idx], state.orderItems);
    if (res.action === 'archived') {
      state.variants[idx] = res.variant;
    } else {
      state.variants.splice(idx, 1);
    }
    return res.action;
  }

  function updateProduct(state, Engine, productId, patch) {
    ensureMultiProduct(state);
    const prod = state.products.find((p) => p.id === productId);
    if (!prod) throw new Error('المنتج غير موجود');
    const name = String(patch && patch.name != null ? patch.name : prod.name).trim();
    if (!name) throw new Error('اسم المنتج مطلوب');
    const basePrice = Number(patch && patch.base_price != null ? patch.base_price : prod.base_price);
    const defaultCost = Number(patch && patch.default_cost != null ? patch.default_cost : (prod.default_cost || 0));
    if (basePrice < 0 || defaultCost < 0) throw new Error('السعر والتكلفة يجب أن يكونا صفراً أو أكبر');
    const rawSlug = String(patch && patch.slug != null ? patch.slug : prod.slug).trim().toUpperCase().replace(/[^A-Z0-9-]/g, '');

    prod.name = name;
    if (rawSlug) prod.slug = rawSlug;
    prod.base_price = Number(basePrice.toFixed(3));
    prod.default_cost = Number(defaultCost.toFixed(3));
    if (patch && 'category_id' in patch) prod.category_id = patch.category_id || null;
    if (patch && 'brand_id' in patch) prod.brand_id = patch.brand_id || null;
    if (patch && 'show_in_storefront' in patch) prod.show_in_storefront = Boolean(patch.show_in_storefront);
    if (patch && 'is_featured' in patch) prod.is_featured = Boolean(patch.is_featured);
    if (patch && 'is_new' in patch) prod.is_new = Boolean(patch.is_new);
    if (patch && 'is_on_sale' in patch) prod.is_on_sale = Boolean(patch.is_on_sale);
    if (patch && 'fabric_type' in patch) prod.fabric_type = String(patch.fabric_type || '').trim();
    if (patch && 'care_instructions' in patch) prod.care_instructions = String(patch.care_instructions || '').trim();
    if (patch && 'short_description' in patch) prod.short_description = String(patch.short_description || '').trim();

    const prevActive = state.activeProductId;
    state.activeProductId = prod.id;
    state.product = prod;
    if (Engine) runSync(state, Engine);
    if (prevActive && prevActive !== prod.id) {
      const prev = state.products.find((p) => p.id === prevActive);
      if (prev) { state.activeProductId = prev.id; state.product = prev; }
    }
    return prod;
  }

  function toggleArchiveProduct(state, productId) {
    ensureMultiProduct(state);
    const prod = state.products.find((p) => p.id === productId);
    if (!prod) throw new Error('المنتج غير موجود');
    prod.is_active = prod.is_active === false ? true : false;
    return prod;
  }

  // Zero-CDN Local GS1 EAN-13 SVG Barcode Generator
  const EAN_L = ['0001101','0011001','0010011','0111101','0100011','0110001','0101111','0111011','0110111','0001011'];
  const EAN_G = ['0100111','0110011','0011011','0100001','0011101','0111001','0000101','0010001','0001001','0010111'];
  const EAN_R = ['1110010','1100110','1101100','1000010','1011100','1001110','1010000','1000100','1001000','1110100'];
  const EAN_PARITY = ['LLLLLL','LLGLGG','LLGGLG','LLGGGL','LGLLGG','LGGLLG','LGGGLL','LGLGLG','LGLGGL','LGGLGL'];

  function normalizeEan13(raw) {
    let digits = String(raw || '').replace(/\D/g, '');
    if (digits.length < 12) {
      let hash = 200;
      const src = String(raw || 'ORBIT');
      for (let i = 0; i < src.length; i++) hash = (hash * 31 + src.charCodeAt(i)) % 1000000000;
      digits = ('200' + digits + String(hash).padStart(9, '0')).slice(0, 12);
    } else {
      digits = digits.slice(0, 12);
    }
    let sum = 0;
    for (let i = 0; i < 12; i++) {
      sum += Number(digits[i]) * (i % 2 === 0 ? 1 : 3);
    }
    const check = (10 - (sum % 10)) % 10;
    return digits + String(check);
  }

  function buildEan13Svg(rawCode, opts) {
    const code = normalizeEan13(rawCode);
    const first = Number(code[0]);
    const parity = EAN_PARITY[first] || 'LLLLLL';
    let bits = '101';
    for (let i = 1; i <= 6; i++) {
      const d = Number(code[i]);
      bits += parity[i - 1] === 'G' ? EAN_G[d] : EAN_L[d];
    }
    bits += '01010';
    for (let i = 7; i <= 12; i++) {
      bits += EAN_R[Number(code[i])];
    }
    bits += '101';

    const modW = Number((opts && opts.moduleWidth) || 2);
    const barH = Number((opts && opts.barHeight) || 54);
    const guardH = barH + 8;
    const quiet = 14;
    const width = quiet * 2 + bits.length * modW;
    const height = guardH + 20;

    let rects = `<rect width="${width}" height="${height}" fill="#ffffff"/>`;
    for (let i = 0; i < bits.length; i++) {
      if (bits[i] !== '1') continue;
      const isGuard = (i < 3) || (i >= 45 && i < 50) || (i >= 92);
      const x = quiet + i * modW;
      rects += `<rect x="${x}" y="4" width="${modW}" height="${isGuard ? guardH : barH}" fill="#000000"/>`;
    }
    const g1 = code.slice(0, 1);
    const g2 = code.slice(1, 7);
    const g3 = code.slice(7, 13);
    const ty = height - 4;
    const texts =
      `<text x="5" y="${ty}" font-family="monospace" font-size="11" font-weight="700" fill="#000000">${g1}</text>` +
      `<text x="${quiet + 3 * modW + 42 * modW / 2}" y="${ty}" text-anchor="middle" font-family="monospace" font-size="11" font-weight="700" letter-spacing="1.5" fill="#000000">${g2}</text>` +
      `<text x="${quiet + 50 * modW + 42 * modW / 2}" y="${ty}" text-anchor="middle" font-family="monospace" font-size="11" font-weight="700" letter-spacing="1.5" fill="#000000">${g3}</text>`;

    return `<svg class="ean13-svg" xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${width} ${height}" width="100%" height="${height}" role="img" aria-label="EAN-13 ${code}">${rects}${texts}</svg>`;
  }

  return {
    CREATE_MODE_LABELS,
    DISPLAY_TYPE_LABELS,
    createSeedState,
    runSync,
    addAttribute,
    ensureMultiProduct,
    addProduct,
    updateProduct,
    toggleArchiveProduct,
    selectProduct,
    addAttributeValue,
    addAttributeValueAndBind,
    addExclusion,
    removeExclusion,
    updatePtavPriceExtra,
    removeOrArchiveVariant,
    normalizeEan13,
    buildEan13Svg
  };
});
