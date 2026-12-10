/* Orbit Suite — Zero-CDN Local OOXML Excel (.xlsx) Export & Dry-Run Import Engine (AUD-08)
 * Strict CSP-compliant (zero external CDN, zero eval, native RTL + 0.000 LYD number format).
 */
(function (global) {
  'use strict';

  // ---------------- CRC-32 for Standard ZIP (OOXML .xlsx) ----------------
  const CRC_TABLE = new Uint32Array(256);
  for (let i = 0; i < 256; i++) {
    let c = i;
    for (let k = 0; k < 8; k++) {
      c = (c & 1) ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
    }
    CRC_TABLE[i] = c >>> 0;
  }

  function crc32(bytes) {
    let c = 0xffffffff;
    for (let i = 0; i < bytes.length; i++) {
      c = CRC_TABLE[(c ^ bytes[i]) & 0xff] ^ (c >>> 8);
    }
    return (c ^ 0xffffffff) >>> 0;
  }

  function utf8Bytes(str) {
    if (typeof TextEncoder !== 'undefined') {
      return new TextEncoder().encode(String(str));
    }
    const s = unescape(encodeURIComponent(String(str)));
    const out = new Uint8Array(s.length);
    for (let i = 0; i < s.length; i++) out[i] = s.charCodeAt(i);
    return out;
  }

  function escXml(val) {
    return String(val == null ? '' : val)
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;')
      .replace(/'/g, '&apos;');
  }

  function sanitizeCellText(val) {
    let s = String(val == null ? '' : val);
    const trimmed = s.replace(/^[\s\u0000-\u001F]+/, '');
    if (/^[=+@]/.test(trimmed) || (/^-/.test(trimmed) && !/^-\d+(\.\d+)?$/.test(trimmed))) {
      s = "'" + s;
    }
    return s;
  }

  function colLetter(colIdx) {
    let n = colIdx + 1;
    let out = '';
    while (n > 0) {
      const rem = (n - 1) % 26;
      out = String.fromCharCode(65 + rem) + out;
      n = Math.floor((n - 1) / 26);
    }
    return out;
  }

  function sanitizeSheetName(name, fallbackIdx) {
    const cleaned = String(name || `Sheet${fallbackIdx + 1}`)
      .replace(/[\\/?*[\]:]/g, ' ')
      .trim()
      .slice(0, 31);
    return cleaned || `Sheet${fallbackIdx + 1}`;
  }

  function buildZipStore(entries) {
    const localParts = [];
    const centralParts = [];
    let offset = 0;

    entries.forEach((entry) => {
      const nameBytes = utf8Bytes(entry.name);
      const dataBytes = entry.bytes instanceof Uint8Array ? entry.bytes : utf8Bytes(entry.bytes);
      const crc = crc32(dataBytes);
      const size = dataBytes.length;

      const localHeader = new Uint8Array(30 + nameBytes.length);
      const lv = new DataView(localHeader.buffer);
      lv.setUint32(0, 0x04034b50, true);
      lv.setUint16(4, 20, true);
      lv.setUint16(6, 0x0800, true); // UTF-8 flag
      lv.setUint16(8, 0, true);      // Store (no compression)
      lv.setUint16(10, 0, true);
      lv.setUint16(12, 0, true);
      lv.setUint32(14, crc, true);
      lv.setUint32(18, size, true);
      lv.setUint32(22, size, true);
      lv.setUint16(26, nameBytes.length, true);
      lv.setUint16(28, 0, true);
      localHeader.set(nameBytes, 30);

      localParts.push(localHeader, dataBytes);

      const centralHeader = new Uint8Array(46 + nameBytes.length);
      const cv = new DataView(centralHeader.buffer);
      cv.setUint32(0, 0x02014b50, true);
      cv.setUint16(4, 20, true);
      cv.setUint16(6, 20, true);
      cv.setUint16(8, 0x0800, true);
      cv.setUint16(10, 0, true);
      cv.setUint16(12, 0, true);
      cv.setUint16(14, 0, true);
      cv.setUint32(16, crc, true);
      cv.setUint32(20, size, true);
      cv.setUint32(24, size, true);
      cv.setUint16(28, nameBytes.length, true);
      cv.setUint16(30, 0, true);
      cv.setUint16(32, 0, true);
      cv.setUint16(34, 0, true);
      cv.setUint16(36, 0, true);
      cv.setUint32(38, 0, true);
      cv.setUint32(42, offset, true);
      centralHeader.set(nameBytes, 46);

      centralParts.push(centralHeader);
      offset += localHeader.length + size;
    });

    const centralSize = centralParts.reduce((s, p) => s + p.length, 0);
    const eocd = new Uint8Array(22);
    const ev = new DataView(eocd.buffer);
    ev.setUint32(0, 0x06054b50, true);
    ev.setUint16(4, 0, true);
    ev.setUint16(6, 0, true);
    ev.setUint16(8, entries.length, true);
    ev.setUint16(10, entries.length, true);
    ev.setUint32(12, centralSize, true);
    ev.setUint32(16, offset, true);
    ev.setUint16(20, 0, true);

    const totalLen = offset + centralSize + eocd.length;
    const out = new Uint8Array(totalLen);
    let pos = 0;
    localParts.forEach((p) => { out.set(p, pos); pos += p.length; });
    centralParts.forEach((p) => { out.set(p, pos); pos += p.length; });
    out.set(eocd, pos);
    return out;
  }

  function buildWorksheetXml(sheet) {
    const headers = Array.isArray(sheet.headers) ? sheet.headers : [];
    const rows = Array.isArray(sheet.rows) ? sheet.rows : [];
    const moneyCols = new Set(Array.isArray(sheet.moneyCols) ? sheet.moneyCols : []);
    const allRows = headers.length ? [headers].concat(rows) : rows;
    const colCount = allRows.reduce((m, r) => Math.max(m, Array.isArray(r) ? r.length : 0), 1);

    const colWidths = new Array(colCount).fill(14);
    allRows.forEach((r) => {
      if (!Array.isArray(r)) return;
      r.forEach((cell, ci) => {
        const len = String(cell == null ? '' : cell).length;
        if (len + 4 > colWidths[ci]) colWidths[ci] = Math.min(44, len + 4);
      });
    });

    const colsXml = `<cols>${colWidths.map((w, i) => `<col min="${i + 1}" max="${i + 1}" width="${w}" customWidth="1"/>`).join('')}</cols>`;

    const rowsXml = allRows.map((row, rIdx) => {
      const rNum = rIdx + 1;
      const isHeader = headers.length > 0 && rIdx === 0;
      const cells = (Array.isArray(row) ? row : []).map((val, cIdx) => {
        const ref = `${colLetter(cIdx)}${rNum}`;
        if (isHeader) {
          return `<c r="${ref}" t="inlineStr" s="1"><is><t>${escXml(sanitizeCellText(val))}</t></is></c>`;
        }
        if (typeof val === 'number' && Number.isFinite(val)) {
          const styleIdx = moneyCols.has(cIdx) ? 2 : 3;
          return `<c r="${ref}" s="${styleIdx}"><v>${val}</v></c>`;
        }
        if (moneyCols.has(cIdx) && val !== '' && val != null && Number.isFinite(Number(val))) {
          return `<c r="${ref}" s="2"><v>${Number(val)}</v></c>`;
        }
        return `<c r="${ref}" t="inlineStr" s="0"><is><t>${escXml(sanitizeCellText(val))}</t></is></c>`;
      }).join('');
      return `<row r="${rNum}">${cells}</row>`;
    }).join('');

    return `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <sheetViews>
    <sheetView workbookViewId="0" rightToLeft="1">
      ${headers.length ? '<pane ySplit="1" topLeftCell="A2" activePane="bottomLeft" state="frozen"/>' : ''}
    </sheetView>
  </sheetViews>
  <sheetFormatPr defaultRowHeight="20"/>
  ${colsXml}
  <sheetData>${rowsXml}</sheetData>
</worksheet>`;
  }

  function buildXlsxBytes(sheetsInput) {
    const sheets = (Array.isArray(sheetsInput) && sheetsInput.length ? sheetsInput : [{ name: 'Report', headers: [], rows: [] }])
      .map((s, idx) => Object.assign({}, s, { safeName: sanitizeSheetName(s.name, idx) }));

    const contentTypes = `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
  <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
  <Default Extension="xml" ContentType="application/xml"/>
  <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>
  <Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>
  ${sheets.map((_, i) => `<Override PartName="/xl/worksheets/sheet${i + 1}.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>`).join('\n  ')}
</Types>`;

    const rootRels = `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>
</Relationships>`;

    const workbookXml = `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
  <sheets>
    ${sheets.map((s, i) => `<sheet name="${escXml(s.safeName)}" sheetId="${i + 1}" r:id="rId${i + 1}"/>`).join('\n    ')}
  </sheets>
</workbook>`;

    const workbookRels = `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  ${sheets.map((_, i) => `<Relationship Id="rId${i + 1}" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet${i + 1}.xml"/>`).join('\n  ')}
  <Relationship Id="rId${sheets.length + 1}" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>
</Relationships>`;

    // Styles: s=0 default, s=1 bold header, s=2 LYD 3-decimal (#,##0.000), s=3 integer/general number
    const stylesXml = `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <numFmts count="1">
    <numFmt numFmtId="164" formatCode="#,##0.000"/>
  </numFmts>
  <fonts count="2">
    <font><sz val="11"/><name val="Readex Pro"/></font>
    <font><b/><sz val="11"/><color rgb="FFFFFFFF"/><name val="Readex Pro"/></font>
  </fonts>
  <fills count="3">
    <fill><patternFill patternType="none"/></fill>
    <fill><patternFill patternType="gray125"/></fill>
    <fill><patternFill patternType="solid"><fgColor rgb="FF2B1F27"/><bgColor indexed="64"/></patternFill></fill>
  </fills>
  <borders count="1">
    <border><left/><right/><top/><bottom/><diagonal/></border>
  </borders>
  <cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>
  <cellXfs count="4">
    <xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>
    <xf numFmtId="0" fontId="1" fillId="2" borderId="0" xfId="0" applyFont="1" applyFill="1"/>
    <xf numFmtId="164" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>
    <xf numFmtId="1" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>
  </cellXfs>
</styleSheet>`;

    const entries = [
      { name: '[Content_Types].xml', bytes: contentTypes },
      { name: '_rels/.rels', bytes: rootRels },
      { name: 'xl/workbook.xml', bytes: workbookXml },
      { name: 'xl/_rels/workbook.xml.rels', bytes: workbookRels },
      { name: 'xl/styles.xml', bytes: stylesXml }
    ];
    sheets.forEach((s, i) => {
      entries.push({ name: `xl/worksheets/sheet${i + 1}.xml`, bytes: buildWorksheetXml(s) });
    });
    return buildZipStore(entries);
  }

  function downloadXlsx(filename, sheets) {
    const bytes = buildXlsxBytes(sheets);
    const blob = new Blob([bytes], { type: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet' });
    const a = document.createElement('a');
    a.href = URL.createObjectURL(blob);
    a.download = filename.endsWith('.xlsx') ? filename : `${filename}.xlsx`;
    document.body.appendChild(a);
    a.click();
    a.remove();
    setTimeout(() => URL.revokeObjectURL(a.href), 1500);
    return bytes.length;
  }

  // ---------------- Local Zero-CDN .xlsx & .csv Parser ----------------
  function parseCsvRows(text) {
    const clean = String(text || '').replace(/^\uFEFF/, '');
    const rows = [];
    let cur = [];
    let field = '';
    let inQuotes = false;
    for (let i = 0; i < clean.length; i++) {
      const ch = clean[i];
      if (inQuotes) {
        if (ch === '"' && clean[i + 1] === '"') { field += '"'; i++; }
        else if (ch === '"') inQuotes = false;
        else field += ch;
      } else {
        if (ch === '"') inQuotes = true;
        else if (ch === ',') { cur.push(field.trim()); field = ''; }
        else if (ch === '\n' || ch === '\r') {
          if (ch === '\r' && clean[i + 1] === '\n') i++;
          cur.push(field.trim());
          if (cur.some((c) => c !== '')) rows.push(cur);
          cur = [];
          field = '';
        } else field += ch;
      }
    }
    if (field.length || cur.length) {
      cur.push(field.trim());
      if (cur.some((c) => c !== '')) rows.push(cur);
    }
    return rows;
  }

  async function inflateRawBytes(compressed) {
    if (typeof DecompressionStream === 'undefined') {
      throw new Error('المتصفح لا يدعم فك ضغط deflate-raw؛ يرجى حفظ الملف بصيغة CSV أو تحديث المتصفح.');
    }
    const ds = new DecompressionStream('deflate-raw');
    const writer = ds.writable.getWriter();
    writer.write(compressed);
    writer.close();
    const res = new Response(ds.readable);
    const buf = await res.arrayBuffer();
    return new Uint8Array(buf);
  }

  async function unzipEntries(arrayBuffer) {
    const bytes = new Uint8Array(arrayBuffer);
    const view = new DataView(arrayBuffer);
    let eocdOff = -1;
    for (let i = bytes.length - 22; i >= Math.max(0, bytes.length - 65558); i--) {
      if (view.getUint32(i, true) === 0x06054b50) { eocdOff = i; break; }
    }
    if (eocdOff < 0) throw new Error('ملف .xlsx غير صالح (تعذر قراءة فهرس ZIP)');
    const cdCount = view.getUint16(eocdOff + 10, true);
    let pos = view.getUint32(eocdOff + 16, true);
    const decoder = new TextDecoder('utf-8');
    const out = {};

    for (let i = 0; i < cdCount; i++) {
      if (view.getUint32(pos, true) !== 0x02014b50) break;
      const method = view.getUint16(pos + 10, true);
      const compSize = view.getUint32(pos + 20, true);
      const nameLen = view.getUint16(pos + 28, true);
      const extraLen = view.getUint16(pos + 30, true);
      const commentLen = view.getUint16(pos + 32, true);
      const localOff = view.getUint32(pos + 42, true);
      const name = decoder.decode(bytes.subarray(pos + 46, pos + 46 + nameLen));
      pos += 46 + nameLen + extraLen + commentLen;

      const lNameLen = view.getUint16(localOff + 26, true);
      const lExtraLen = view.getUint16(localOff + 28, true);
      const dataStart = localOff + 30 + lNameLen + lExtraLen;
      const rawSlice = bytes.subarray(dataStart, dataStart + compSize);
      if (method === 0) out[name] = rawSlice;
      else if (method === 8) out[name] = await inflateRawBytes(rawSlice);
    }
    return out;
  }

  function colRefToIndex(ref) {
    const letters = String(ref || '').replace(/[^A-Z]/gi, '').toUpperCase();
    let idx = 0;
    for (let i = 0; i < letters.length; i++) {
      idx = idx * 26 + (letters.charCodeAt(i) - 64);
    }
    return Math.max(0, idx - 1);
  }

  async function parseXlsxBuffer(arrayBuffer) {
    const files = await unzipEntries(arrayBuffer);
    const decoder = new TextDecoder('utf-8');
    const parser = new DOMParser();

    const sharedStrings = [];
    if (files['xl/sharedStrings.xml']) {
      const ssDoc = parser.parseFromString(decoder.decode(files['xl/sharedStrings.xml']), 'application/xml');
      Array.from(ssDoc.getElementsByTagName('si')).forEach((si) => {
        const parts = Array.from(si.getElementsByTagName('t')).map((t) => t.textContent || '');
        sharedStrings.push(parts.join(''));
      });
    }

    const sheetKey = Object.keys(files).find((k) => /^xl\/worksheets\/sheet1\.xml$/i.test(k))
      || Object.keys(files).find((k) => /^xl\/worksheets\/sheet\d+\.xml$/i.test(k));
    if (!sheetKey) throw new Error('لم يتم العثور على ورقة عمل داخل ملف Excel');

    const wsDoc = parser.parseFromString(decoder.decode(files[sheetKey]), 'application/xml');
    const rows = [];
    Array.from(wsDoc.getElementsByTagName('row')).forEach((rowEl) => {
      const rowArr = [];
      Array.from(rowEl.getElementsByTagName('c')).forEach((cEl) => {
        const ref = cEl.getAttribute('r') || '';
        const idx = ref ? colRefToIndex(ref) : rowArr.length;
        const type = cEl.getAttribute('t') || '';
        let val = '';
        if (type === 'inlineStr') {
          val = Array.from(cEl.getElementsByTagName('t')).map((t) => t.textContent || '').join('');
        } else {
          const vEl = cEl.getElementsByTagName('v')[0];
          const raw = vEl ? (vEl.textContent || '') : '';
          if (type === 's') val = sharedStrings[Number(raw)] || '';
          else val = raw;
        }
        rowArr[idx] = String(val).trim();
      });
      if (rowArr.some((x) => x !== undefined && x !== '')) rows.push(rowArr);
    });
    return rows;
  }

  async function parseSpreadsheetFile(file) {
    if (!file) throw new Error('لم يتم اختيار ملف');
    const name = String(file.name || '').toLowerCase();
    if (name.endsWith('.csv') || file.type === 'text/csv') {
      const txt = await file.text();
      return parseCsvRows(txt);
    }
    const buf = await file.arrayBuffer();
    return parseXlsxBuffer(buf);
  }

  // ---------------- Dry-Run Import Validator (Per-Row Error Report) ----------------
  function normalizeHeaderKey(h) {
    const s = String(h || '').trim().toLowerCase();
    if (/^(name|اسم|الاسم|اسم المنتج|اسم المورد|الصنف)$/.test(s)) return 'name';
    if (/^(sku|الكود|كود|رمز|sku_prefix)$/.test(s)) return 'sku';
    if (/^(price|السعر|سعر البيع|sale_price)$/.test(s)) return 'price';
    if (/^(cost|cost_price|التكلفة|سعر التكلفة|unit_cost)$/.test(s)) return 'cost_price';
    if (/^(qty|stock|stock_qty|الكمية|المخزون)$/.test(s)) return 'stock_qty';
    if (/^(phone|الهاتف|رقم الهاتف|هاتف)$/.test(s)) return 'phone';
    return s;
  }

  function validateImportRows(entityType, rawRows, existingState) {
    const rows = Array.isArray(rawRows) ? rawRows : [];
    if (rows.length < 2) {
      return {
        entityType,
        totalRows: 0,
        validRows: [],
        errorRows: [{ rowNum: 1, errors: ['الملف يجب أن يحتوي على صف عناوين وصف بيانات واحد على الأقل'] }]
      };
    }
    const headerKeys = rows[0].map(normalizeHeaderKey);
    const existingSkus = new Set(((existingState && existingState.variants) || []).map((v) => String(v.sku || '').toUpperCase()));
    const seenSkus = new Set();
    const validRows = [];
    const errorRows = [];

    for (let i = 1; i < rows.length; i++) {
      const r = rows[i] || [];
      const rec = {};
      headerKeys.forEach((k, idx) => { rec[k] = r[idx] != null ? String(r[idx]).trim() : ''; });
      const errs = [];
      const rowNum = i + 1;

      if (entityType === 'products') {
        const name = rec.name || '';
        const sku = (rec.sku || '').toUpperCase();
        const price = Number(rec.price);
        const cost = rec.cost_price === '' ? 0 : Number(rec.cost_price);
        const qty = rec.stock_qty === '' ? 0 : Number(rec.stock_qty);
        if (!name) errs.push('اسم المنتج مفقود');
        if (!sku) errs.push('رمز SKU مفقود');
        else if (seenSkus.has(sku)) errs.push(`رمز SKU مكرر داخل الملف (${sku})`);
        else if (existingSkus.has(sku)) errs.push(`رمز SKU موجود مسبقاً في الكتالوج (${sku})`);
        if (!Number.isFinite(price) || price <= 0) errs.push('سعر البيع يجب أن يكون رقماً أكبر من 0');
        if (!Number.isFinite(cost) || cost < 0) errs.push('سعر التكلفة لا يمكن أن يكون سالباً');
        if (!Number.isFinite(qty) || qty < 0 || !Number.isInteger(qty)) errs.push('الكمية يجب أن تكون عدداً صحيحاً >= 0');
        if (!errs.length) {
          seenSkus.add(sku);
          validRows.push({ rowNum, name, sku, price: Math.round(price * 1000) / 1000, cost_price: Math.round(cost * 1000) / 1000, stock_qty: qty });
        }
      } else if (entityType === 'suppliers') {
        const name = rec.name || '';
        const phone = rec.phone || '';
        if (!name) errs.push('اسم المورد مفقود');
        if (!errs.length) validRows.push({ rowNum, name, phone });
      } else {
        const sku = (rec.sku || '').toUpperCase();
        const qty = Number(rec.stock_qty);
        const cost = Number(rec.cost_price);
        if (!sku) errs.push('رمز SKU مفقود');
        if (!Number.isFinite(qty) || qty < 0) errs.push('الكمية غير صالحة');
        if (!Number.isFinite(cost) || cost < 0) errs.push('التكلفة غير صالحة');
        if (!errs.length) validRows.push({ rowNum, sku, stock_qty: Math.round(qty), cost_price: Math.round(cost * 1000) / 1000 });
      }

      if (errs.length) errorRows.push({ rowNum, raw: rec, errors: errs });
    }

    return { entityType, totalRows: rows.length - 1, validRows, errorRows };
  }

  global.OrbitXlsxEngine = {
    buildXlsxBytes,
    downloadXlsx,
    parseCsvRows,
    parseXlsxBuffer,
    parseSpreadsheetFile,
    validateImportRows
  };
})(typeof window !== 'undefined' ? window : globalThis);
