/* Orbit Suite — Phase 3: Customer Storefront Variant Configurator
 * Powers product selection in Bakery, Men, and Women storefronts using clear Libyan Arabic UX.
 * Supports: color, pills, radio, select, multi, exclusions, live price/SKU/EAN-13/stock, is_custom text, and dynamic variant creation on cart add.
 */
(function (root, factory) {
  if (typeof module === 'object' && module.exports) {
    module.exports = factory();
  } else {
    root.OrbitVariantConfigurator = factory();
  }
})(typeof globalThis !== 'undefined' ? globalThis : this, function () {
  'use strict';

  function getOptionState(config, Engine, selectionByLine, candidateLineId, candidatePtavId) {
    // Build hypothetical selection if user taps this option
    const testIds = [];
    for (const [lineId, val] of Object.entries(selectionByLine || {})) {
      if (lineId === candidateLineId) continue;
      if (Array.isArray(val)) testIds.push(...val);
      else if (val) testIds.push(val);
    }
    testIds.push(candidatePtavId);

    const excluded = Engine.isCombinationExcluded(config.exclusions, testIds);
    return { excluded };
  }

  function resolveSelection(config, Engine, selectionByLine, customTexts) {
    const attrById = Object.fromEntries(config.attributes.map((a) => [a.id, a]));
    const allSelectedIds = [];
    const variantCreatingIds = [];
    const noVariantIds = [];

    for (const line of config.lines) {
      const attr = attrById[line.attribute_id];
      const val = selectionByLine[line.id];
      if (!attr || !val) continue;
      const ids = Array.isArray(val) ? val : [val];
      for (const id of ids) {
        if (!id) continue;
        allSelectedIds.push(id);
        if (attr.create_variant === 'no_variant') noVariantIds.push(id);
        else variantCreatingIds.push(id);
      }
    }

    const excluded = Engine.isCombinationExcluded(config.exclusions, allSelectedIds);
    const totalPrice = Engine.calculateCombinationPrice(config.product.base_price, config.ptavs, allSelectedIds);
    const combKey = Engine.buildCombinationIndices(variantCreatingIds);
    const matchedVariant = (config.variants || []).find(
      (v) => v.is_active !== false && v.combination_indices === combKey
    );

    const hasDynamicAttr = config.lines.some((l) => attrById[l.attribute_id] && attrById[l.attribute_id].create_variant === 'dynamic');

    let canAdd = !excluded;
    let statusText = 'متوفر وجاهز للطلب';
    let stockQty = matchedVariant ? matchedVariant.stock_qty : null;

    if (excluded) {
      canAdd = false;
      statusText = 'هذه التركيبة غير متوفرة حالياً';
    } else if (matchedVariant) {
      if (matchedVariant.stock_qty <= 0) {
        canAdd = false;
        statusText = 'نفدت الكمية لهذا الخيار';
      } else if (matchedVariant.stock_qty <= 5) {
        statusText = `متبقي ${matchedVariant.stock_qty} قطع فقط`;
      }
    } else if (hasDynamicAttr) {
      canAdd = true;
      statusText = 'يُجهّز خصيصاً لك عند الحجز';
    } else {
      canAdd = false;
      statusText = 'اختر جميع المواصفات المطلوبة';
    }

    return {
      allSelectedIds,
      variantCreatingIds,
      noVariantIds,
      customValues: { ...(customTexts || {}) },
      excluded,
      totalPrice,
      matchedVariant: matchedVariant || null,
      isDynamicPending: !matchedVariant && hasDynamicAttr && !excluded,
      stockQty,
      canAdd,
      statusText
    };
  }

  function buildCartLine(config, Engine, selectionByLine, customTexts, qty) {
    const resolved = resolveSelection(config, Engine, selectionByLine, customTexts);
    if (!resolved.canAdd) {
      throw new Error(resolved.statusText);
    }

    let variant = resolved.matchedVariant;
    let createdDynamic = false;
    if (!variant && resolved.isDynamicPending) {
      const attrById = Object.fromEntries(config.attributes.map((a) => [a.id, a]));
      const dyn = Engine.resolveOrCreateDynamicVariant(
        config.product,
        attrById,
        config.ptavs,
        config.exclusions,
        config.variants,
        resolved.allSelectedIds
      );
      variant = dyn.variant;
      createdDynamic = dyn.created;
      if (createdDynamic) config.variants.push(variant);
    }

    const valById = Object.fromEntries(config.values.map((v) => [v.id, v]));
    const ptavById = Object.fromEntries(config.ptavs.map((p) => [p.id, p]));
    const summaryLabels = resolved.allSelectedIds
      .map((id) => {
        const pt = ptavById[id];
        const val = pt ? valById[pt.attribute_value_id] : null;
        return val ? val.name : '';
      })
      .filter(Boolean);

    return {
      product_id: config.product.id,
      product_name: config.product.name,
      variant_id: variant.id,
      sku: variant.sku,
      barcode: variant.barcode,
      qty: Math.max(1, Number(qty || 1)),
      unit_price: resolved.totalPrice,
      line_total: Number((resolved.totalPrice * Math.max(1, Number(qty || 1))).toFixed(3)),
      variant_label: summaryLabels.join(' · '),
      no_variant_ptav_ids: resolved.noVariantIds,
      custom_values: resolved.customValues,
      created_dynamic: createdDynamic
    };
  }

  return {
    getOptionState,
    resolveSelection,
    buildCartLine
  };
});
