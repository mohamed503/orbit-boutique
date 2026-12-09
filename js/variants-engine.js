/* Orbit Suite — Odoo 18 Style Product Variants Engine (Shared Offline + Supabase)
 * Includes automatic readable SKU generation and valid GS1 In-Store EAN-13 Barcode generator (200-prefix + Mod-10 checksum).
 */
(function (root, factory) {
  if (typeof module === 'object' && module.exports) {
    module.exports = factory();
  } else {
    root.OrbitVariantsEngine = factory();
  }
})(typeof globalThis !== 'undefined' ? globalThis : this, function () {
  'use strict';

  const VALID_CREATE_MODES = ['always', 'dynamic', 'no_variant'];
  const VALID_DISPLAY_TYPES = ['radio', 'pills', 'select', 'color', 'multi'];

  // Clear Arabic labels tailored for Libyan merchants (zero technical jargon)
  const ARABIC_LABELS = {
    create_variant: {
      always: 'له مخزون وكود مستقل (فوري)',
      dynamic: 'يُجهّز حسب الطلب (كود عند الحجز)',
      no_variant: 'إضافة اختيارية (بدون مخزون)'
    },
    display_type: {
      color: 'دوائر ألوان',
      pills: 'أزرار مقاسات',
      radio: 'اختيار واحد',
      select: 'قائمة منسدلة',
      multi: 'اختيار أكثر من إضافة'
    }
  };

  // Deterministic 12-digit body -> valid 13-digit GS1 In-Store EAN-13 barcode (prefix 200..299)
  function computeEan13CheckDigit(twelveDigits) {
    const clean = String(twelveDigits).replace(/\D/g, '').padStart(12, '0').slice(0, 12);
    let sum = 0;
    for (let i = 0; i < 12; i++) {
      const digit = Number(clean[i]);
      sum += i % 2 === 0 ? digit : digit * 3;
    }
    return (10 - (sum % 10)) % 10;
  }

  function isValidEan13(code) {
    const clean = String(code || '').replace(/\D/g, '');
    if (clean.length !== 13) return false;
    return computeEan13CheckDigit(clean.slice(0, 12)) === Number(clean[12]);
  }

  function generateEan13Barcode(seedStr, storePrefix) {
    const prefix = String(storePrefix || '200').replace(/\D/g, '').padStart(3, '2').slice(0, 3);
    // Simple deterministic FNV-1a 32-bit hash -> 9 digits
    let hash = 2166136261;
    const input = String(seedStr || Date.now());
    for (let i = 0; i < input.length; i++) {
      hash ^= input.charCodeAt(i);
      hash = Math.imul(hash, 16777619);
    }
    const body9 = String((hash >>> 0) % 1000000000).padStart(9, '0');
    const first12 = prefix + body9;
    return first12 + String(computeEan13CheckDigit(first12));
  }

  function validateAttributeDefinition(attr) {
    if (!attr || !String(attr.name || '').trim()) {
      throw new Error('يرجى إدخال اسم الخاصية');
    }
    const createVariant = attr.create_variant || 'always';
    const displayType = attr.display_type || 'pills';
    if (!VALID_CREATE_MODES.includes(createVariant)) {
      throw new Error('نوع المخزون غير صالح: ' + createVariant);
    }
    if (!VALID_DISPLAY_TYPES.includes(displayType)) {
      throw new Error('طريقة العرض غير صالحة: ' + displayType);
    }
    if (displayType === 'multi' && createVariant !== 'no_variant') {
      throw new Error('اختيار أكثر من إضافة يعمل فقط مع الخيارات بدون مخزون (no_variant)');
    }
    return { ...attr, create_variant: createVariant, display_type: displayType };
  }

  function buildCombinationIndices(ptavIds) {
    if (!Array.isArray(ptavIds) || ptavIds.length === 0) return '';
    return [...new Set(ptavIds.map(String))].sort().join(',');
  }

  function isCombinationExcluded(exclusions, ptavIds) {
    const selected = new Set((ptavIds || []).map(String));
    for (const rule of exclusions || []) {
      if (selected.has(String(rule.ptav_id))) {
        for (const exId of rule.excluded_ptav_ids || []) {
          if (selected.has(String(exId))) return true;
        }
      }
    }
    return false;
  }

  function calculateCombinationPrice(basePrice, ptavList, selectedPtavIds) {
    const selected = new Set((selectedPtavIds || []).map(String));
    let extra = 0;
    for (const ptav of ptavList || []) {
      if (ptav.ptav_active !== false && selected.has(String(ptav.id))) {
        extra += Number(ptav.price_extra || 0);
      }
    }
    return Math.max(0, Number((Number(basePrice || 0) + extra).toFixed(3)));
  }

  function shortHash(str) {
    let h = 2166136261;
    const s = String(str || '');
    for (let i = 0; i < s.length; i++) {
      h ^= s.charCodeAt(i);
      h = Math.imul(h, 16777619);
    }
    return (h >>> 0).toString(36).toUpperCase().padStart(4, '0').slice(-4);
  }

  function buildUniqueSku(codePrefix, ids, usedSkus) {
    const cleanPrefix = String(codePrefix || 'PRD').replace(/[^A-Za-z0-9-]/g, '').toUpperCase().slice(0, 8) || 'PRD';
    const rawSuffix = (ids || []).map((x) => String(x).replace(/^pt_/, '').replace(/[^A-Za-z0-9]/g, '').slice(-3).toUpperCase()).join('-') || '01';
    let candidate = `${cleanPrefix}-${rawSuffix}`;
    if (!usedSkus.has(candidate)) {
      usedSkus.add(candidate);
      return candidate;
    }
    const tag = shortHash((ids || []).join(','));
    candidate = `${cleanPrefix}-${rawSuffix}-${tag}`;
    let seq = 2;
    while (usedSkus.has(candidate)) {
      candidate = `${cleanPrefix}-${rawSuffix}-${tag}${seq}`;
      seq++;
    }
    usedSkus.add(candidate);
    return candidate;
  }

  function syncProductVariants(product, attributesById, lines, ptavList, exclusions, existingVariants) {
    const alwaysLines = (lines || [])
      .filter((l) => l.is_active !== false && attributesById[l.attribute_id] && attributesById[l.attribute_id].create_variant === 'always')
      .sort((a, b) => (a.sequence || 10) - (b.sequence || 10));

    let combos = [[]];
    for (const line of alwaysLines) {
      const activePtavs = (ptavList || []).filter(
        (p) => p.attribute_line_id === line.id && p.ptav_active !== false
      );
      if (activePtavs.length === 0) {
        combos = [];
        break;
      }
      const next = [];
      for (const c of combos) {
        for (const p of activePtavs) {
          next.push([...c, p]);
        }
      }
      combos = next;
    }

    const byKey = new Map();
    for (const v of existingVariants || []) {
      if (v.combination_indices) byKey.set(v.combination_indices, { ...v });
    }

    const usedSkus = new Set();
    for (const v of existingVariants || []) {
      if (v && v.sku) usedSkus.add(String(v.sku).toUpperCase());
    }
    const activeKeys = new Set();
    const result = [];
    let created = 0;
    let reactivated = 0;
    let archived = 0;

    for (const combo of combos) {
      if (combo.length === 0) continue;
      const ids = combo.map((p) => p.id);
      if (isCombinationExcluded(exclusions, ids)) continue;

      const key = buildCombinationIndices(ids);
      activeKeys.add(key);
      const priceExtra = combo.reduce((s, p) => s + Number(p.price_extra || 0), 0);
      const finalPrice = Math.max(0, Number((Number(product.base_price || 0) + priceExtra).toFixed(3)));

      if (byKey.has(key)) {
        const existing = byKey.get(key);
        existing.is_active = true;
        existing.price_extra = priceExtra;
        existing.price = finalPrice;
        if (!existing.barcode) {
          existing.barcode = generateEan13Barcode(`${product.id}:${key}`, product.barcode_prefix || '200');
        }
        result.push(existing);
        reactivated++;
      } else {
        const codePrefix = String(product.slug || product.id || 'PRD').toUpperCase().slice(0, 8);
        const newSku = buildUniqueSku(codePrefix, ids, usedSkus);
        const defaultCost = Number(product.default_cost || 0);
        const newVar = {
          id: 'var_' + product.id + '_' + key.replace(/,/g, '_'),
          product_id: product.id,
          sku: newSku,
          barcode: generateEan13Barcode(`${product.id}:${key}`, product.barcode_prefix || '200'),
          combination_indices: key,
          ptav_ids: ids,
          price_extra: priceExtra,
          price: finalPrice,
          cost_price: defaultCost,
          moving_avg_cost: defaultCost,
          stock_qty: 0,
          is_active: true,
          is_dynamic: false
        };
        result.push(newVar);
        created++;
      }
    }

    for (const v of existingVariants || []) {
      if (!v.is_dynamic && v.combination_indices && !activeKeys.has(v.combination_indices)) {
        const archivedVar = { ...v, is_active: false };
        result.push(archivedVar);
        if (v.is_active !== false) archived++;
      }
    }

    return { variants: result, stats: { created, reactivated, archived } };
  }

  function resolveOrCreateDynamicVariant(product, attributesById, ptavList, exclusions, existingVariants, selectedPtavIds) {
    if (!Array.isArray(selectedPtavIds) || selectedPtavIds.length === 0) {
      throw new Error('يرجى اختيار مواصفات الصنف أولاً');
    }
    if (isCombinationExcluded(exclusions, selectedPtavIds)) {
      throw new Error('هذه التركيبة غير متوفرة حالياً');
    }

    const variantCreatingIds = (ptavList || [])
      .filter((p) => {
        if (p.ptav_active === false || !selectedPtavIds.includes(p.id)) return false;
        const attr = attributesById[p.attribute_id];
        return attr && (attr.create_variant === 'always' || attr.create_variant === 'dynamic');
      })
      .map((p) => p.id);

    const key = buildCombinationIndices(variantCreatingIds);
    const existing = (existingVariants || []).find((v) => v.combination_indices === key);
    if (existing) return { variant: existing, created: false };

    const priceExtra = (ptavList || [])
      .filter((p) => variantCreatingIds.includes(p.id))
      .reduce((s, p) => s + Number(p.price_extra || 0), 0);

    const codePrefix = String(product.slug || product.id || 'PRD').toUpperCase().slice(0, 8);
    const suffix = variantCreatingIds.map((x) => String(x).replace(/^pt_/, '').slice(0, 3).toUpperCase()).join('-');
    const variant = {
      id: 'dyn_' + key.replace(/,/g, '_'),
      product_id: product.id,
      sku: `${codePrefix}-DYN-${suffix || '01'}`,
      barcode: generateEan13Barcode(`${product.id}:DYN:${key}`, product.barcode_prefix || '200'),
      combination_indices: key,
      ptav_ids: variantCreatingIds,
      price_extra: priceExtra,
      price: Math.max(0, Number((Number(product.base_price || 0) + priceExtra).toFixed(3))),
      stock_qty: 999,
      is_active: true,
      is_dynamic: true
    };
    return { variant, created: true };
  }

  function safeDeleteOrArchiveVariant(variant, orderItems) {
    const referenced = (orderItems || []).some((it) => it.variant_id === variant.id);
    if (referenced) {
      return { action: 'archived', variant: { ...variant, is_active: false } };
    }
    return { action: 'deleted', variant: null };
  }

  return {
    ARABIC_LABELS,
    computeEan13CheckDigit,
    isValidEan13,
    generateEan13Barcode,
    buildUniqueSku,
    validateAttributeDefinition,
    buildCombinationIndices,
    isCombinationExcluded,
    calculateCombinationPrice,
    syncProductVariants,
    resolveOrCreateDynamicVariant,
    safeDeleteOrArchiveVariant
  };
});
