/* Orbit Suite — Phase 4: Orders, Atomic Stock Movements, Per-Item Returns/Exchange & 80mm Receipt Engine
 * Mirrors supabase/migrations/003_orders_stock_returns_odoo.sql 1-to-1.
 */
(function (root, factory) {
  if (typeof module === 'object' && module.exports) {
    module.exports = factory();
  } else {
    root.OrbitOrdersReturnsEngine = factory();
  }
})(typeof globalThis !== 'undefined' ? globalThis : this, function () {
  'use strict';

  function createOrderWithVariants(storeState, Engine, orderInput) {
    if (!orderInput || !Array.isArray(orderInput.items) || orderInput.items.length === 0) {
      throw new Error('يجب إضافة صنف واحد على الأقل للطلب');
    }

    const orderId = 'ORD-' + Date.now();
    const orderNumber = 'ST-' + Math.floor(1000 + Math.random() * 9000);
    const createdItems = [];
    const movements = [];
    let subtotal = 0;

    // Validate stock for all items before mutating (atomic semantics)
    for (const item of orderInput.items) {
      const qty = Math.max(1, Number(item.qty || 1));
      if (item.variant_id) {
        const v = storeState.variants.find((x) => x.id === item.variant_id && x.is_active !== false);
        if (!v) throw new Error('المتغير المطلوب غير متاح');
        if (!v.is_dynamic && v.stock_qty < qty) {
          throw new Error(`الكمية غير كافية للصنف ${v.sku} (المتوفر: ${v.stock_qty})`);
        }
      }
    }

    const attrById = Object.fromEntries((storeState.attributes || []).map((a) => [a.id, a]));

    for (let idx = 0; idx < orderInput.items.length; idx++) {
      const item = orderInput.items[idx];
      const qty = Math.max(1, Number(item.qty || 1));
      let variant = item.variant_id
        ? storeState.variants.find((x) => x.id === item.variant_id)
        : null;

      if (!variant && Array.isArray(item.selected_ptav_ids)) {
        const dyn = Engine.resolveOrCreateDynamicVariant(
          storeState.product,
          attrById,
          storeState.ptavs,
          storeState.exclusions,
          storeState.variants,
          item.selected_ptav_ids
        );
        variant = dyn.variant;
        if (dyn.created) storeState.variants.push(variant);
      }

      const allPtavs = [...(item.selected_ptav_ids || []), ...(item.no_variant_ptav_ids || [])];
      const unitPrice = allPtavs.length > 0
        ? Engine.calculateCombinationPrice(storeState.product.base_price, storeState.ptavs, allPtavs)
        : Number(variant.price || 0);

      if (!variant.is_dynamic) {
        variant.stock_qty -= qty;
        const mov = {
          id: 'mov_' + Date.now() + '_' + idx,
          variant_id: variant.id,
          sku: variant.sku,
          movement_type: 'SALE',
          qty_delta: -qty,
          balance_after: variant.stock_qty,
          ref_order_id: orderId,
          note: `بيع طلب ${orderNumber}`,
          created_at: new Date().toISOString()
        };
        storeState.stockMovements = storeState.stockMovements || [];
        storeState.stockMovements.unshift(mov);
        movements.push(mov);
      }

      const lineTotal = Number((unitPrice * qty).toFixed(3));
      subtotal += lineTotal;

      const oi = {
        id: 'oi_' + Date.now() + '_' + idx,
        order_id: orderId,
        product_id: variant.product_id,
        variant_id: variant.id,
        sku: variant.sku,
        barcode: variant.barcode,
        name: item.product_name || storeState.product.name,
        variant_label: item.variant_label || variant.label || '',
        qty,
        returned_qty: 0,
        unit_price: unitPrice,
        line_total: lineTotal,
        no_variant_ptav_ids: item.no_variant_ptav_ids || [],
        custom_values: item.custom_values || {}
      };
      createdItems.push(oi);
    }

    const deliveryFee = Math.max(0, Number(orderInput.delivery_fee || 0));
    const total = Number((subtotal + deliveryFee).toFixed(3));
    const depositPaid = Math.min(total, Math.max(0, Number(orderInput.deposit_paid || 0)));
    const codDue = Number((total - depositPaid).toFixed(3));

    const order = {
      id: orderId,
      order_number: orderNumber,
      customer_name: orderInput.customer_name || '',
      customer_phone: orderInput.customer_phone || '',
      customer_whatsapp: orderInput.customer_whatsapp || orderInput.customer_phone || '',
      delivery_zone: orderInput.delivery_zone || '',
      delivery_address: orderInput.delivery_address || '',
      gps_lat: orderInput.gps_lat ?? null,
      gps_lng: orderInput.gps_lng ?? null,
      status: 'pending',
      subtotal,
      delivery_fee: deliveryFee,
      total,
      deposit_paid: depositPaid,
      cod_due: codDue,
      note: orderInput.note || '',
      items: createdItems,
      created_at: new Date().toISOString()
    };

    storeState.orders = storeState.orders || [];
    storeState.orders.unshift(order);
    storeState.orderItems = storeState.orderItems || [];
    storeState.orderItems.push(...createdItems);

    return { order, movements };
  }

  function processItemReturnOrExchange(storeState, input) {
    const { order_item_id, mode, qty, restock = true, exchange_variant_id = null, reason = '' } = input || {};
    if (!['return', 'exchange'].includes(mode)) throw new Error('نوع العملية غير صالح');
    const q = Number(qty || 0);
    if (q < 1) throw new Error('الكمية يجب أن تكون 1 على الأقل');

    const oi = (storeState.orderItems || []).find((x) => x.id === order_item_id);
    if (!oi) throw new Error('بند الطلب غير موجود');

    const remaining = oi.qty - (oi.returned_qty || 0);
    if (q > remaining) {
      throw new Error(`لا يمكن إرجاع ${q} قطعة؛ المتبقي القابل للإرجاع هو ${remaining}`);
    }

    storeState.stockMovements = storeState.stockMovements || [];
    storeState.auditLogs = storeState.auditLogs || [];

    const retVar = storeState.variants.find((v) => v.id === oi.variant_id);
    let refundAmount = 0;
    let priceDiff = 0;

    if (mode === 'exchange') {
      if (!exchange_variant_id || exchange_variant_id === oi.variant_id) {
        throw new Error('يرجى اختيار مقاس/متغير مختلف للاستبدال');
      }
      const excVar = storeState.variants.find((v) => v.id === exchange_variant_id && v.is_active !== false);
      if (!excVar) throw new Error('المتغير البديل غير متاح');
      if (!excVar.is_dynamic && excVar.stock_qty < q) {
        throw new Error(`الكمية غير كافية في البديل ${excVar.sku}`);
      }

      if (restock && retVar && !retVar.is_dynamic) {
        retVar.stock_qty += q;
        storeState.stockMovements.unshift({
          id: 'mov_ex_in_' + Date.now(),
          variant_id: retVar.id,
          movement_type: 'EXCHANGE_IN',
          qty_delta: q,
          balance_after: retVar.stock_qty,
          ref_order_id: oi.order_id,
          note: reason || 'استبدال مقاس — وارد'
        });
      }
      if (!excVar.is_dynamic) {
        excVar.stock_qty -= q;
        storeState.stockMovements.unshift({
          id: 'mov_ex_out_' + Date.now(),
          variant_id: excVar.id,
          movement_type: 'EXCHANGE_OUT',
          qty_delta: -q,
          balance_after: excVar.stock_qty,
          ref_order_id: oi.order_id,
          note: reason || 'استبدال مقاس — صادر'
        });
      }
      priceDiff = Number(((excVar.price - oi.unit_price) * q).toFixed(3));
    } else {
      if (restock && retVar && !retVar.is_dynamic) {
        retVar.stock_qty += q;
        storeState.stockMovements.unshift({
          id: 'mov_ret_' + Date.now(),
          variant_id: retVar.id,
          movement_type: 'RETURN_RESTOCK',
          qty_delta: q,
          balance_after: retVar.stock_qty,
          ref_order_id: oi.order_id,
          note: reason || 'مرتجع عميل'
        });
      }
      refundAmount = Number((oi.unit_price * q).toFixed(3));
    }

    oi.returned_qty = (oi.returned_qty || 0) + q;

    storeState.auditLogs.unshift({
      id: 'aud_' + Date.now(),
      entity_table: 'order_items',
      entity_id: oi.id,
      action: 'RETURN',
      mode,
      qty: q,
      restock,
      refund_amount: refundAmount,
      price_diff: priceDiff,
      reason,
      created_at: new Date().toISOString()
    });

    return {
      order_item_id: oi.id,
      mode,
      qty: q,
      restocked: restock,
      refund_amount: refundAmount,
      price_diff: priceDiff
    };
  }

  function escHtml(s) {
    return String(s == null ? '' : s)
      .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;').replace(/'/g, '&#39;');
  }

  const DEFAULT_EXCHANGE_POLICY = 'يُسمح بالاستبدال خلال 3 أيام من الاستلام بحالة القطعة الأصلية مع البطاقة والفاتورة.';

  // Zero-dependency Local QR Code Model 2 SVG Generator (AUD-09: Version 8-L, 49x49, up to 192 UTF-8 bytes)
  const QR_GF_EXP = new Uint8Array(512);
  const QR_GF_LOG = new Uint8Array(256);
  (function initQrGf() {
    let x = 1;
    for (let i = 0; i < 255; i++) {
      QR_GF_EXP[i] = x;
      QR_GF_LOG[x] = i;
      x <<= 1;
      if (x & 0x100) x ^= 0x11d;
    }
    for (let i = 255; i < 512; i++) QR_GF_EXP[i] = QR_GF_EXP[i - 255];
  })();

  function qrGfMul(a, b) {
    if (a === 0 || b === 0) return 0;
    return QR_GF_EXP[QR_GF_LOG[a] + QR_GF_LOG[b]];
  }

  function qrRsRemainder(data, ecCount) {
    let gen = [1];
    for (let i = 0; i < ecCount; i++) {
      const next = new Array(gen.length + 1).fill(0);
      const factor = QR_GF_EXP[i];
      for (let j = 0; j < gen.length; j++) {
        next[j] ^= gen[j];
        next[j + 1] ^= qrGfMul(gen[j], factor);
      }
      gen = next;
    }
    const rem = new Array(ecCount).fill(0);
    for (let i = 0; i < data.length; i++) {
      const coef = data[i] ^ rem[0];
      rem.shift();
      rem.push(0);
      if (coef !== 0) {
        for (let j = 0; j < ecCount; j++) {
          rem[j] ^= qrGfMul(gen[j + 1], coef);
        }
      }
    }
    return rem;
  }

  function encodeQrMatrixV8L(text) {
    const rawStr = String(text || '?track=ORBIT');
    const bytes = typeof TextEncoder !== 'undefined'
      ? Array.from(new TextEncoder().encode(rawStr)).slice(0, 192)
      : Array.from(rawStr).map((ch) => ch.charCodeAt(0) & 0xff).slice(0, 192);

    // ISO/IEC 18004 Version 8-L: 2 blocks x (97 data cw + 24 EC cw) = 194 data cw + 48 EC cw = 242 total cw
    const DATA_CW = 194;
    const BLOCK_DATA_CW = 97;
    const BLOCK_EC_CW = 24;
    const bits = [];
    const pushBits = (val, len) => {
      for (let i = len - 1; i >= 0; i--) bits.push((val >>> i) & 1);
    };
    pushBits(0b0100, 4); // Byte mode
    pushBits(bytes.length, 8);
    bytes.forEach((b) => pushBits(b, 8));
    const maxBits = DATA_CW * 8;
    pushBits(0, Math.min(4, maxBits - bits.length));
    while (bits.length % 8 !== 0) bits.push(0);
    const padBytes = [0xec, 0x11];
    let pIdx = 0;
    while (bits.length < maxBits) {
      pushBits(padBytes[pIdx % 2], 8);
      pIdx++;
    }
    const codewords = [];
    for (let i = 0; i < bits.length; i += 8) {
      let b = 0;
      for (let j = 0; j < 8; j++) b = (b << 1) | bits[i + j];
      codewords.push(b);
    }

    const blk1 = codewords.slice(0, BLOCK_DATA_CW);
    const blk2 = codewords.slice(BLOCK_DATA_CW, BLOCK_DATA_CW * 2);
    const ec1 = qrRsRemainder(blk1, BLOCK_EC_CW);
    const ec2 = qrRsRemainder(blk2, BLOCK_EC_CW);

    const allCw = [];
    for (let i = 0; i < BLOCK_DATA_CW; i++) {
      allCw.push(blk1[i], blk2[i]);
    }
    for (let i = 0; i < BLOCK_EC_CW; i++) {
      allCw.push(ec1[i], ec2[i]);
    }
    const allBits = [];
    allCw.forEach((cw) => {
      for (let i = 7; i >= 0; i--) allBits.push((cw >>> i) & 1);
    });

    const N = 49; // Version 8 (4*8 + 17)
    const grid = Array.from({ length: N }, () => new Int8Array(N).fill(-1));
    const isFunc = Array.from({ length: N }, () => new Uint8Array(N));

    const setMod = (r, c, v, fn) => {
      if (r < 0 || c < 0 || r >= N || c >= N) return;
      grid[r][c] = v ? 1 : 0;
      if (fn) isFunc[r][c] = 1;
    };

    const drawFinder = (r0, c0) => {
      for (let dr = -1; dr <= 7; dr++) {
        for (let dc = -1; dc <= 7; dc++) {
          const r = r0 + dr;
          const c = c0 + dc;
          if (r < 0 || c < 0 || r >= N || c >= N) continue;
          const inBox = dr >= 0 && dr <= 6 && dc >= 0 && dc <= 6;
          const dark = inBox && (
            dr === 0 || dr === 6 || dc === 0 || dc === 6 ||
            (dr >= 2 && dr <= 4 && dc >= 2 && dc <= 4)
          );
          setMod(r, c, dark ? 1 : 0, true);
        }
      }
    };
    drawFinder(0, 0);
    drawFinder(0, N - 7);
    drawFinder(N - 7, 0);

    // Version 8 Alignment patterns at [6, 24, 42] excluding finder overlaps
    const alignCoords = [6, 24, 42];
    alignCoords.forEach((ar) => {
      alignCoords.forEach((ac) => {
        if ((ar === 6 && ac === 6) || (ar === 6 && ac === 42) || (ar === 42 && ac === 6)) return;
        for (let dr = -2; dr <= 2; dr++) {
          for (let dc = -2; dc <= 2; dc++) {
            const dark = Math.max(Math.abs(dr), Math.abs(dc)) !== 1;
            setMod(ar + dr, ac + dc, dark ? 1 : 0, true);
          }
        }
      });
    });

    // Timing patterns
    for (let i = 8; i < N - 8; i++) {
      if (!isFunc[6][i]) setMod(6, i, i % 2 === 0 ? 1 : 0, true);
      if (!isFunc[i][6]) setMod(i, 6, i % 2 === 0 ? 1 : 0, true);
    }

    // Version 8 Information Bits (18-bit BCH: 0x085BC)
    const verBits = 0x085bc;
    for (let i = 0; i < 18; i++) {
      const bit = (verBits >>> i) & 1;
      const r = Math.floor(i / 3);
      const c = N - 11 + (i % 3);
      setMod(r, c, bit, true);
      setMod(c, r, bit, true);
    }

    // Dark module + format info (ECC-L + Mask 0)
    setMod(N - 8, 8, 1, true);
    const fmtBits = 0b111011111000100;
    const fmtAt = (idx) => (fmtBits >>> idx) & 1;
    for (let i = 0; i <= 5; i++) setMod(8, i, fmtAt(14 - i), true);
    setMod(8, 7, fmtAt(8), true);
    setMod(8, 8, fmtAt(7), true);
    setMod(7, 8, fmtAt(6), true);
    for (let i = 9; i < 15; i++) setMod(14 - i, 8, fmtAt(14 - i), true);
    for (let i = 0; i < 8; i++) setMod(8, N - 1 - i, fmtAt(i), true);
    for (let i = 0; i < 7; i++) setMod(N - 7 + i, 8, fmtAt(14 - i), true);

    // Place data bits (Mask 0: (r + c) % 2 === 0)
    let bi = 0;
    let upward = true;
    for (let right = N - 1; right >= 1; right -= 2) {
      if (right === 6) right = 5;
      for (let step = 0; step < N; step++) {
        const r = upward ? (N - 1 - step) : step;
        for (let dx = 0; dx < 2; dx++) {
          const c = right - dx;
          if (!isFunc[r][c]) {
            const bit = bi < allBits.length ? allBits[bi++] : 0;
            const masked = ((r + c) % 2 === 0) ? (bit ^ 1) : bit;
            grid[r][c] = masked;
          }
        }
      }
      upward = !upward;
    }
    return grid;
  }

  function buildQrSvg(text, opts) {
    const grid = encodeQrMatrixV8L(text);
    const N = grid.length;
    const quiet = 2;
    const size = Number((opts && opts.size) || 96);
    const total = N + quiet * 2;
    let rects = `<rect width="${total}" height="${total}" fill="#ffffff"/>`;
    for (let r = 0; r < N; r++) {
      for (let c = 0; c < N; c++) {
        if (grid[r][c] === 1) {
          rects += `<rect x="${c + quiet}" y="${r + quiet}" width="1" height="1" fill="#000000"/>`;
        }
      }
    }
    return `<svg class="qr-svg" xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${total} ${total}" width="${size}" height="${size}" shape-rendering="crispEdges" role="img" aria-label="QR ${escHtml(text)}">${rects}</svg>`;
  }

  function buildTrackUrl(order, storeMeta) {
    const meta = storeMeta || {};
    const code = order.tracking_code || order.order_number || order.display_number || 'ORDER';
    const base = String(meta.storefrontUrl || '').replace(/\/+$/, '');
    return base ? `${base}/?track=${encodeURIComponent(code)}` : `?track=${encodeURIComponent(code)}`;
  }

  function buildCourierWhatsAppManifest(storeName, courier, orders, storeMeta) {
    const meta = storeMeta || {};
    const title = meta.name || storeName || 'أوربت بوتيك النسائي';
    const list = Array.isArray(orders) ? orders : [];
    const dt = new Date().toLocaleDateString('en-CA', { timeZone: 'Africa/Tripoli' });
    let grandCod = 0;
    const lines = [
      `كشف توصيل اليوم — ${title}`,
      `التاريخ: ${dt}`,
      `المندوب: ${(courier && courier.name) || '—'}`,
      `عدد الشحنات: ${list.length}`,
      '----------------'
    ];
    list.forEach((o, idx) => {
      const tot = Number(o.total || o.total_amount || 0);
      const dep = Number(o.deposit_paid || 0);
      const ret = Number(o.returned_amount || 0);
      const due = o.cod_due != null
        ? Math.max(0, Number(o.cod_due))
        : (o.cod_receivable_adjustment != null
          ? Math.max(0, tot - dep + Number(o.cod_receivable_adjustment || 0))
          : Math.max(0, tot - dep - ret));
      const ordAddr = o.delivery_address || o.address || '';
      grandCod += due;
      lines.push(`${idx + 1}) ${o.order_number || '—'} | ${o.customer_name || '—'} (${o.customer_phone || '—'})`);
      lines.push(`   ${o.delivery_zone || '—'}${ordAddr ? ' — ' + ordAddr : ''} | تحصيل: ${n3(due)} د.ل`);
    });
    if (!list.length) lines.push('لا توجد شحنات مفتوحة حالياً.');
    lines.push('----------------');
    lines.push(`إجمالي العهدة للتحصيل: ${n3(grandCod)} د.ل`);
    const text = lines.join('\n');
    let phone = String((courier && courier.phone) || '').replace(/\D/g, '');
    if (phone.startsWith('00218')) phone = phone.slice(2);
    else if (phone.startsWith('09')) phone = '218' + phone.slice(1);
    else if (phone.length === 9 && phone.startsWith('9')) phone = '218' + phone;
    else if (phone && !phone.startsWith('218')) phone = '218' + phone.replace(/^0+/, '');
    const url = phone ? `https://wa.me/${phone}?text=${encodeURIComponent(text)}` : `https://wa.me/?text=${encodeURIComponent(text)}`;
    return { phone, text, url, totalCod: Number(grandCod.toFixed(3)), count: list.length };
  }

  function n3(v) {
    return (Number(v) || 0).toFixed(3);
  }

  function buildThermalReceipt80mm(storeName, order, storeMeta) {
    const meta = storeMeta || {};
    const title = meta.name || storeName || 'المتجر';
    const sub = Number(order.subtotal || 0);
    const disc = Number(order.discount || order.discount_amount || 0);
    const deliv = Number(order.delivery_fee || 0);
    const tot = Number(order.total || order.total_amount || Math.max(0, sub + deliv - disc));
    const dep = Number(order.deposit_paid || 0);
    const ret = Number(order.returned_amount || 0);
    const codDue = order.cod_due != null
      ? Number(order.cod_due)
      : (order.cod_receivable_adjustment != null
        ? Math.max(0, tot - dep + Number(order.cod_receivable_adjustment || 0))
        : Math.max(0, tot - dep - ret));
    const dt = String(order.created_at || new Date().toISOString()).slice(0, 16).replace('T', ' ');

    const policy = meta.exchangePolicy || meta.exchange_policy || DEFAULT_EXCHANGE_POLICY;
    const trackUrl = buildTrackUrl(order, meta);
    const monogram = meta.monogram || 'OW';
    const lines = [
      `================================`,
      `   [ ${monogram} ] ${title}`,
      meta.phone ? `هاتف: ${meta.phone}` : '',
      meta.address ? `العنوان: ${meta.address}` : '',
      `================================`,
      order.invoice_number ? `فاتورة رسمية: ${order.invoice_number}` : '',
      `رقم الطلب: ${order.order_number || order.display_number || '—'}`,
      order.tracking_code ? `كود التتبع: ${order.tracking_code}` : '',
      `التاريخ: ${dt}`,
      `الزبون: ${order.customer_name || '—'} (${order.customer_phone || '—'})`,
      order.delivery_zone ? `المنطقة: ${order.delivery_zone}` : '',
      order.delivery_address ? `العنوان: ${order.delivery_address}` : '',
      '--------------------------------',
      ...(order.items || []).map((it) => {
        const lineTot = Number(it.line_total != null ? it.line_total : (Number(it.unit_price || 0) * Number(it.qty || 1)));
        const customStr = it.custom_values && Object.keys(it.custom_values).length
          ? '\n  * ' + Object.entries(it.custom_values).map(([k, v]) => `${k}: ${v}`).join(' | ')
          : '';
        return `${it.name || it.dish_name || 'صنف'} (${it.variant_label || ''}) x${it.qty || 1} = ${n3(lineTot)} د.ل\n  SKU: ${it.sku || '—'}${it.barcode ? ' | BAR: ' + it.barcode : ''}${customStr}`;
      }),
      '--------------------------------',
      `المجموع الفرعي: ${n3(sub)} د.ل`,
      disc > 0 ? `خصم الكوبون${order.promo_code ? ' (' + order.promo_code + ')' : ''}: -${n3(disc)} د.ل` : '',
      `رسوم التوصيل: ${n3(deliv)} د.ل`,
      `الإجمالي الصافي: ${n3(tot)} د.ل`,
      dep > 0 ? `العربون المدفوع: -${n3(dep)} د.ل` : '',
      ret > 0 ? `المرتجعات: -${n3(ret)} د.ل` : '',
      `المتبقي عند الاستلام (COD): ${n3(codDue)} د.ل`,
      `================================`,
      `تتبع الطلب: ${trackUrl}`,
      `سياسة الاستبدال: ${policy}`,
      `شكراً لتسوقك من ${title}`
    ].filter(Boolean);
    return lines.join('\n');
  }

  function buildA4OfficialInvoiceHtml(storeName, order, storeMeta) {
    const meta = storeMeta || {};
    const title = meta.name || storeName || 'المتجر';
    const sub = Number(order.subtotal || 0);
    const disc = Number(order.discount || order.discount_amount || 0);
    const deliv = Number(order.delivery_fee || 0);
    const tot = Number(order.total || order.total_amount || Math.max(0, sub + deliv - disc));
    const dep = Number(order.deposit_paid || 0);
    const ret = Number(order.returned_amount || 0);
    const codDue = order.cod_due != null
      ? Number(order.cod_due)
      : (order.cod_receivable_adjustment != null
        ? Math.max(0, tot - dep + Number(order.cod_receivable_adjustment || 0))
        : Math.max(0, tot - dep - ret));
    const dt = String(order.created_at || new Date().toISOString()).slice(0, 10);

    const rows = (order.items || []).map((it, idx) => {
      const qty = Number(it.qty || 1);
      const unitP = Number(it.unit_price || 0);
      const lineTot = Number(it.line_total != null ? it.line_total : unitP * qty);
      return `<tr>
        <td>${idx + 1}</td>
        <td><strong>${escHtml(it.name || it.dish_name || 'صنف')}</strong><div class="sub">${escHtml(it.variant_label || '')}</div></td>
        <td class="mono">${escHtml(it.sku || '—')}</td>
        <td class="mono">${qty}</td>
        <td class="mono">${n3(unitP)}</td>
        <td class="mono">${n3(lineTot)}</td>
      </tr>`;
    }).join('');

    return `<!doctype html>
<html lang="ar" dir="rtl"><head><meta charset="utf-8" />
<title>فاتورة ${escHtml(order.invoice_number || order.order_number || '')}</title>
<style>
  @font-face { font-family: 'Readex Pro'; src: url('assets/fonts/readex-pro-arabic-400.woff2') format('woff2'); font-weight: 400; font-display: swap; }
  @font-face { font-family: 'Readex Pro'; src: url('assets/fonts/readex-pro-arabic-600.woff2') format('woff2'); font-weight: 600; font-display: swap; }
  @font-face { font-family: 'Readex Pro'; src: url('assets/fonts/readex-pro-arabic-700.woff2') format('woff2'); font-weight: 700; font-display: swap; }
  @font-face { font-family: 'JetBrains Mono'; src: url('assets/fonts/jetbrains-mono-latin-500.woff2') format('woff2'); font-weight: 500; font-display: swap; }
  @page { size: A4; margin: 14mm; }
  body { font-family: 'Readex Pro', Tahoma, Arial, sans-serif; color: #111; margin: 0; padding: 20px; line-height: 1.55; -webkit-print-color-adjust: exact; print-color-adjust: exact; }
  thead { display: table-header-group; }
  tr, .totals, .foot-grid, .sign, .meta { break-inside: avoid; page-break-inside: avoid; }
  @media print { body { padding: 0; } table { page-break-inside: auto; } }
  .head { display: flex; justify-content: space-between; border-bottom: 2px solid #111; padding-bottom: 12px; margin-bottom: 18px; }
  .h1 { font-size: 20px; font-weight: 700; margin: 0; }
  .sub { font-size: 12px; color: #555; }
  .meta { display: grid; grid-template-columns: 1fr 1fr; gap: 12px; margin-bottom: 18px; background: #f8f8f8; padding: 12px; border-radius: 6px; font-size: 13px; }
  table { width: 100%; border-collapse: collapse; margin-bottom: 18px; font-size: 13px; }
  th, td { border: 1px solid #ddd; padding: 8px; text-align: right; }
  th { background: #f0f0f0; }
  .mono { font-family: monospace; direction: ltr; text-align: left; }
  .totals { width: 320px; margin-right: auto; font-size: 13.5px; }
  .totals div { display: flex; justify-content: space-between; padding: 4px 0; border-bottom: 1px solid #eee; }
  .totals .grand { font-weight: 700; font-size: 15px; border-top: 2px solid #111; border-bottom: 2px solid #111; margin-top: 4px; padding: 8px 0; }
  .brand-row { display: flex; align-items: center; gap: 12px; }
  .logo-slot { width: 54px; height: 54px; border-radius: 10px; border: 1.5px solid #111; display: flex; align-items: center; justify-content: center; overflow: hidden; flex-shrink: 0; background: #faf7f5; }
  .logo-slot img { width: 100%; height: 100%; object-fit: cover; }
  .logo-crest { font-weight: 800; font-size: 18px; letter-spacing: 0.08em; color: #111; }
  .foot-grid { display: flex; justify-content: space-between; align-items: center; gap: 18px; margin-top: 22px; padding-top: 14px; border-top: 1px solid #ddd; }
  .policy-box { flex: 1; background: #f8f8f8; border: 1px solid #e0e0e0; border-radius: 6px; padding: 10px 12px; font-size: 12px; color: #333; }
  .qr-box { text-align: center; flex-shrink: 0; }
  .qr-box .sub { font-size: 10.5px; margin-top: 4px; }
  .sign { display: flex; justify-content: space-between; margin-top: 28px; font-size: 13px; }
  .sign div { width: 42%; border-top: 1px dashed #666; padding-top: 8px; text-align: center; }
</style></head><body>
  <div class="head">
    <div class="brand-row">
      <div class="logo-slot" data-invoice-logo="true">
        ${meta.logoUrl ? `<img src="${escHtml(meta.logoUrl)}" alt="${escHtml(title)}" width="54" height="54" loading="lazy" decoding="async" />` : `<span class="logo-crest">${escHtml(meta.monogram || 'OW')}</span>`}
      </div>
      <div>
        <div class="h1">${escHtml(title)}</div>
        ${meta.phone ? `<div class="sub">هاتف: ${escHtml(meta.phone)}</div>` : ''}
        ${meta.address ? `<div class="sub">العنوان: ${escHtml(meta.address)}</div>` : ''}
      </div>
    </div>
    <div style="text-align:left">
      <div class="h1">فاتورة مبيعات رسمية (A4)</div>
      <div class="sub mono">رقم الفاتورة: ${escHtml(order.invoice_number || 'مسودة — غير مرحّلة')}</div>
      <div class="sub mono">رقم الطلب: ${escHtml(order.order_number || '')} · التاريخ: ${escHtml(dt)}</div>
    </div>
  </div>
  <div class="meta">
    <div><strong>بيانات الزبونة:</strong><br/>الاسم: ${escHtml(order.customer_name || '—')}<br/>الهاتف: <span class="mono">${escHtml(order.customer_phone || '—')}</span></div>
    <div><strong>بيانات التوصيل:</strong><br/>المنطقة: ${escHtml(order.delivery_zone || '—')}<br/>العنوان: ${escHtml(order.delivery_address || '—')}</div>
  </div>
  <table>
    <thead><tr><th>#</th><th>الصنف والمواصفات</th><th>SKU</th><th>الكمية</th><th>سعر الوحدة (د.ل)</th><th>الإجمالي (د.ل)</th></tr></thead>
    <tbody>${rows || '<tr><td colspan="6" style="text-align:center">لا توجد بنود</td></tr>'}</tbody>
  </table>
  <div class="totals">
    <div><span>المجموع الفرعي</span><span class="mono">${n3(sub)} د.ل</span></div>
    ${disc > 0 ? `<div><span>خصم الكوبون ${escHtml(order.promo_code || '')}</span><span class="mono">-${n3(disc)} د.ل</span></div>` : ''}
    <div><span>رسوم التوصيل</span><span class="mono">${n3(deliv)} د.ل</span></div>
    <div class="grand"><span>الإجمالي النهائي</span><span class="mono">${n3(tot)} د.ل</span></div>
    ${dep > 0 ? `<div><span>العربون المدفوع مسبقاً</span><span class="mono">-${n3(dep)} د.ل</span></div>` : ''}
    ${ret > 0 ? `<div><span>قيمة المرتجعات</span><span class="mono">-${n3(ret)} د.ل</span></div>` : ''}
    <div class="grand"><span>المتبقي للتحصيل (COD)</span><span class="mono">${n3(codDue)} د.ل</span></div>
  </div>
  <div class="foot-grid">
    <div class="policy-box" data-exchange-policy="true">
      <strong>سياسة الاستبدال والاسترجاع:</strong><br/>
      ${escHtml(meta.exchangePolicy || meta.exchange_policy || DEFAULT_EXCHANGE_POLICY)}
    </div>
    <div class="qr-box" data-track-qr="true">
      ${buildQrSvg(buildTrackUrl(order, meta), { size: 108 })}
      <div class="sub mono">${escHtml(buildTrackUrl(order, meta))}</div>
    </div>
  </div>
  <div class="sign">
    <div>توقيع وختم المتجر</div>
    <div>توقيع المستلم</div>
  </div>
</body></html>`;
  }

  function buildCourierHandoverVoucherHtml(storeName, courier, orders, storeMeta) {
    const meta = storeMeta || {};
    const title = meta.name || storeName || 'المتجر';
    const dt = new Date().toISOString().slice(0, 10);
    const list = Array.isArray(orders) ? orders : [];
    let grandCod = 0;
    const rows = list.map((o, idx) => {
      const sub = Number(o.subtotal || 0);
      const disc = Number(o.discount || o.discount_amount || 0);
      const deliv = Number(o.delivery_fee || 0);
      const tot = Number(o.total || o.total_amount || Math.max(0, sub + deliv - disc));
      const dep = Number(o.deposit_paid || 0);
      const ret = Number(o.returned_amount || 0);
      const due = o.cod_due != null
        ? Number(o.cod_due)
        : (o.cod_receivable_adjustment != null
          ? Math.max(0, tot - dep + Number(o.cod_receivable_adjustment || 0))
          : Math.max(0, tot - dep - ret));
      grandCod += due;
      return `<tr>
        <td>${idx + 1}</td>
        <td class="mono">${escHtml(o.order_number || '')}</td>
        <td>${escHtml(o.customer_name || '')}</td>
        <td class="mono">${escHtml(o.customer_phone || '')}</td>
        <td>${escHtml(o.delivery_zone || '—')}</td>
        <td class="mono"><strong>${n3(due)}</strong></td>
        <td></td>
      </tr>`;
    }).join('');

    return `<!doctype html>
<html lang="ar" dir="rtl"><head><meta charset="utf-8" />
<title>سند تسليم عهدة مندوب — ${escHtml((courier && courier.name) || '')}</title>
<style>
  @page { size: A4; margin: 15mm; }
  body { font-family: Tahoma, Arial, sans-serif; color: #111; margin: 0; padding: 24px; line-height: 1.5; }
  .head { display: flex; justify-content: space-between; border-bottom: 2px solid #111; padding-bottom: 10px; margin-bottom: 16px; }
  .h1 { font-size: 19px; font-weight: 700; }
  .sub { font-size: 12px; color: #555; }
  table { width: 100%; border-collapse: collapse; font-size: 12.5px; margin-bottom: 18px; }
  th, td { border: 1px solid #ccc; padding: 7px; text-align: right; }
  th { background: #f2f2f2; }
  .mono { font-family: monospace; direction: ltr; text-align: left; }
  .summary { font-size: 15px; font-weight: 700; text-align: left; margin-bottom: 36px; }
  .sign { display: flex; justify-content: space-between; margin-top: 40px; font-size: 13px; }
  .sign div { width: 42%; border-top: 1px dashed #666; padding-top: 8px; text-align: center; }
</style></head><body>
  <div class="head">
    <div>
      <div class="h1">${escHtml(title)}</div>
      <div class="sub">سند تسليم عهدة وتحصيل مندوب توصيل (COD Handover)</div>
    </div>
    <div style="text-align:left">
      <div class="sub">المندوب: <strong>${escHtml((courier && courier.name) || '—')}</strong> (${escHtml((courier && courier.phone) || '—')})</div>
      <div class="sub mono">التاريخ: ${escHtml(dt)} · عدد الشحنات: ${list.length}</div>
    </div>
  </div>
  <table>
    <thead><tr><th>#</th><th>رقم الطلب</th><th>الزبون</th><th>الهاتف</th><th>المنطقة</th><th>المطلوب تحصيله (د.ل)</th><th>ملاحظة / توقيع</th></tr></thead>
    <tbody>${rows || '<tr><td colspan="7" style="text-align:center">لا توجد شحنات مفتوحة مسندة لهذا المندوب</td></tr>'}</tbody>
  </table>
  <div class="summary">إجمالي العهدة المالية المطلوب تحصيلها: <span class="mono">${n3(grandCod)} د.ل</span></div>
  <div class="sign">
    <div>توقيع أمين المخزن / الإدارة</div>
    <div>توقيع المندوب بالاستلام (${escHtml((courier && courier.name) || '')})</div>
  </div>
</body></html>`;
  }

  return {
    DEFAULT_EXCHANGE_POLICY,
    createOrderWithVariants,
    processItemReturnOrExchange,
    buildQrSvg, encodeQrMatrixV8L, QR_MAX_BYTES: 192,
    buildTrackUrl,
    buildThermalReceipt80mm,
    buildA4OfficialInvoiceHtml,
    buildCourierHandoverVoucherHtml,
    buildCourierWhatsAppManifest
  };
});
