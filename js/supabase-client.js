/* Orbit Suite — Lightweight Zero-CDN Supabase REST/Auth/RPC Client (CSP-Safe) */
(function (global) {
  'use strict';

  const PROFILE = global.ORBIT_STORE_PROFILE || {
    key: 'women',
    stateStorageKey: 'orbit_women_erp_state_v2'
  };

  const CLOUD_KEY = `orbit_${PROFILE.key || 'women'}_cloud_v1`;
  const SESSION_KEY = `orbit_${PROFILE.key || 'women'}_sb_session_v1`;
  const STOREFRONT_CACHE_TTL_MS = 90 * 1000;
  const STOREFRONT_CACHE_VER_KEY = `orbit_${PROFILE.key || 'women'}_sf_cache_ver_v1`;
  const STOREFRONT_MUTABLE_TABLES = new Set([
    'products',
    'product_variants',
    'product_attributes',
    'product_attribute_values',
    'product_template_attribute_lines',
    'product_template_attribute_values',
    'product_attribute_exclusions',
    'delivery_zones',
    'restaurants'
  ]);
  const storefrontBundleCache = new Map();

  function getStorefrontCacheVersion() {
    try {
      return (global.localStorage && global.localStorage.getItem(STOREFRONT_CACHE_VER_KEY)) || '0';
    } catch (_) {
      return '0';
    }
  }

  function invalidateStorefrontCache() {
    storefrontBundleCache.clear();
    try {
      if (global.localStorage) {
        global.localStorage.setItem(STOREFRONT_CACHE_VER_KEY, String(Date.now()));
      }
    } catch (verErr) {
      if (typeof console !== 'undefined' && console.debug) console.debug('[OrbitCache] Version bump skipped:', verErr && verErr.message ? verErr.message : verErr);
    }
  }

  // Strictly public columns for storefront anon queries (NEVER includes cost_price or reorder_level)
  const PUBLIC_VARIANT_COLUMNS = [
    'id', 'product_id', 'restaurant_id', 'sku', 'barcode',
    'combination_indices', 'size', 'color', 'color_hex',
    'price', 'price_extra', 'image_url', 'stock_qty',
    'is_active', 'is_dynamic', 'sort_order'
  ].join(',');

  function getFetch() {
    if (typeof global.fetch === 'function') return global.fetch.bind(global);
    throw new Error('Fetch API غير متوفر في هذه البيئة');
  }

  function normalizeUrl(raw) {
    const s = String(raw || '').trim().replace(/\/+$/, '');
    if (!s) return '';
    try {
      const u = new URL(s);
      if (u.protocol === 'https:') return u.origin + u.pathname.replace(/\/+$/, '');
      if (u.protocol === 'http:' && (u.hostname === '127.0.0.1' || u.hostname === 'localhost')) {
        return u.origin + u.pathname.replace(/\/+$/, '');
      }
    } catch (_) {
      return '';
    }
    return '';
  }

  function readStorageJson(storage, key, fallback) {
    try {
      if (!storage) return fallback;
      const raw = storage.getItem(key);
      return raw ? JSON.parse(raw) : fallback;
    } catch (_) {
      return fallback;
    }
  }

  function writeStorageJson(storage, key, val) {
    try {
      if (!storage) return;
      if (val === null || val === undefined) storage.removeItem(key);
      else storage.setItem(key, JSON.stringify(val));
    } catch (stErr) {
      if (typeof console !== 'undefined' && console.debug) console.debug('[OrbitStorage] Write skipped:', stErr && stErr.message ? stErr.message : stErr);
    }
  }

  function getConfig() {
    if (global.ORBIT_SUPABASE_CONFIG && global.ORBIT_SUPABASE_CONFIG.url && global.ORBIT_SUPABASE_CONFIG.anonKey) {
      return {
        url: normalizeUrl(global.ORBIT_SUPABASE_CONFIG.url),
        anonKey: String(global.ORBIT_SUPABASE_CONFIG.anonKey || '').trim(),
        restaurantId: String(global.ORBIT_SUPABASE_CONFIG.restaurantId || '').trim(),
        storeSlug: String(global.ORBIT_SUPABASE_CONFIG.storeSlug || '').trim(),
        whatsapp: String(global.ORBIT_SUPABASE_CONFIG.whatsapp || '').trim()
      };
    }

    const erpState = readStorageJson(global.localStorage, PROFILE.stateStorageKey, null);
    const fromErp = erpState && erpState.cloud ? erpState.cloud : null;
    const fromCloud = readStorageJson(global.localStorage, CLOUD_KEY, null);
    const src = (fromErp && fromErp.url && fromErp.anonKey) ? fromErp : (fromCloud || fromErp || {});

    return {
      url: normalizeUrl(src.url),
      anonKey: String(src.anonKey || '').trim(),
      restaurantId: String(src.restaurantId || '').trim(),
      storeSlug: String(src.storeSlug || '').trim(),
      whatsapp: String(src.whatsapp || '').trim()
    };
  }

  function saveConfig(cfg) {
    const clean = {
      url: normalizeUrl(cfg && cfg.url),
      anonKey: String((cfg && cfg.anonKey) || '').trim(),
      restaurantId: String((cfg && cfg.restaurantId) || '').trim(),
      storeSlug: String((cfg && cfg.storeSlug) || '').trim(),
      whatsapp: String((cfg && cfg.whatsapp) || '').trim()
    };
    writeStorageJson(global.localStorage, CLOUD_KEY, clean);
    return clean;
  }

  function isConfigured() {
    const cfg = getConfig();
    return Boolean(cfg.url && cfg.anonKey);
  }

  function getSession() {
    const sess = readStorageJson(global.sessionStorage, SESSION_KEY, null);
    if (!sess || !sess.access_token) return null;
    if (sess.expires_at) {
      const rawExp = Number(sess.expires_at);
      const expMs = Number.isFinite(rawExp) && rawExp > 0 ? (rawExp < 1e12 ? rawExp * 1000 : rawExp) : 0;
      if (expMs > 0 && Date.now() >= expMs - 15000) {
        return null;
      }
    }
    return sess;
  }

  function getRawSession() {
    return readStorageJson(global.sessionStorage, SESSION_KEY, null);
  }

  function setSession(tokenResp) {
    if (!tokenResp || !tokenResp.access_token) {
      writeStorageJson(global.sessionStorage, SESSION_KEY, null);
      return null;
    }
    const expiresInSec = Number(tokenResp.expires_in || 3600);
    const sess = {
      access_token: tokenResp.access_token,
      refresh_token: tokenResp.refresh_token || '',
      token_type: tokenResp.token_type || 'bearer',
      expires_at: tokenResp.expires_at
        ? (tokenResp.expires_at > 1e12 ? tokenResp.expires_at : tokenResp.expires_at * 1000)
        : Date.now() + expiresInSec * 1000,
      user: tokenResp.user || null
    };
    writeStorageJson(global.sessionStorage, SESSION_KEY, sess);
    return sess;
  }

  function clearSession() {
    writeStorageJson(global.sessionStorage, SESSION_KEY, null);
  }

  function buildQueryString(params) {
    if (!params) return '';
    if (typeof params === 'string') return params.replace(/^\?/, '');
    const sp = new URLSearchParams();
    Object.keys(params).forEach((k) => {
      if (params[k] !== undefined && params[k] !== null && params[k] !== '') {
        sp.append(k, String(params[k]));
      }
    });
    return sp.toString();
  }

  async function request(path, options) {
    const opts = options || {};
    const cfg = getConfig();
    if (!cfg.url || !cfg.anonKey) {
      throw new Error('إعدادات Supabase غير مكتملة');
    }

    const headers = Object.assign({
      'apikey': cfg.anonKey,
      'Accept': 'application/json'
    }, opts.headers || {});

    if (opts.body !== undefined && !headers['Content-Type']) {
      headers['Content-Type'] = 'application/json';
    }

    const authMode = opts.auth || 'auto'; // 'anon' | 'user' | 'staff' | 'auto'
    let bearer = cfg.anonKey;
    if (authMode === 'user' || authMode === 'staff') {
      let sess = getSession();
      if (!sess) {
        sess = await refreshSession();
      }
      if (!sess || !sess.access_token) {
        const authErr = new Error('يجب تسجيل الدخول بحساب معتمد أولاً');
        authErr.code = 'AUTH_REQUIRED';
        authErr.status = 401;
        throw authErr;
      }
      bearer = sess.access_token;
    } else if (authMode === 'auto') {
      const sess = getSession();
      if (sess && sess.access_token) bearer = sess.access_token;
    } else if (authMode !== 'anon') {
      const modeErr = new Error(`وضع مصادقة غير معروف: ${authMode}`);
      modeErr.code = 'INVALID_AUTH_MODE';
      throw modeErr;
    }
    headers['Authorization'] = `Bearer ${bearer}`;

    if (typeof navigator !== 'undefined' && navigator.onLine === false) {
      const offErr = new Error('لا يوجد اتصال بالإنترنت حالياً');
      offErr.code = 'OFFLINE';
      throw offErr;
    }

    const fetchFn = getFetch();
    const timeoutMs = Number(opts.timeoutMs) > 0 ? Number(opts.timeoutMs) : 15000;
    const ctrl = typeof AbortController !== 'undefined' ? new AbortController() : null;
    const timer = ctrl ? setTimeout(() => ctrl.abort(), timeoutMs) : null;
    let res;
    try {
      res = await fetchFn(cfg.url + path, {
        method: opts.method || 'GET',
        headers,
        body: opts.body !== undefined ? JSON.stringify(opts.body) : undefined,
        signal: ctrl ? ctrl.signal : undefined
      });
    } catch (netErr) {
      if (netErr && netErr.name === 'AbortError') {
        const toErr = new Error('انتهت مهلة الاتصال بالخادم (قد يكون الخادم في وضع السكون أو الشبكة بطيئة)');
        toErr.code = 'NETWORK_TIMEOUT';
        throw toErr;
      }
      throw netErr;
    } finally {
      if (timer) clearTimeout(timer);
    }

    const text = await res.text();
    let data = null;
    if (text) {
      try {
        data = JSON.parse(text);
      } catch (_) {
        data = { raw: text };
      }
    }

    if (!res.ok) {
      let msg = (data && (data.msg || data.error_description || data.message || data.error)) || `HTTP ${res.status}`;
      // v8.5.1 F-14/F-15: authority errors raised as "CODE: رسالة عربية" are shown
      // without the technical prefix; the code stays on err.code for callers.
      let code = '';
      const coded = /^(DISCOUNT_LIMIT_EXCEEDED|DISCOUNT_POLICY_OWNER_ONLY|INVALID_DISCOUNT_PCT|CUSTOM_LINE_FORBIDDEN|PRICE_OVERRIDE_FORBIDDEN):\s*(.+)$/.exec(String(msg));
      if (coded) { code = coded[1]; msg = coded[2]; }
      const err = new Error(msg);
      if (code) err.code = code;
      err.status = res.status;
      err.payload = data;
      throw err;
    }

    if (opts.returnMeta) {
      return {
        data,
        contentRange: (res.headers && res.headers.get && res.headers.get('content-range')) || ''
      };
    }

    return data;
  }

  function parseContentRangeTotal(contentRange, fallbackLen) {
    const m = /\/(\d+)$/.exec(String(contentRange || ''));
    return m ? Number(m[1]) : Number(fallbackLen || 0);
  }

  // ---------------- AUTH API (/auth/v1/) ----------------
  async function signInWithPassword(email, password) {
    const cleanEmail = String(email || '').trim().toLowerCase();
    const cleanPassword = String(password || '');
    if (!cleanEmail || !cleanPassword) {
      throw new Error('يرجى إدخال البريد الإلكتروني وكلمة المرور');
    }
    const data = await request('/auth/v1/token?grant_type=password', {
      method: 'POST',
      auth: 'anon',
      body: { email: cleanEmail, password: cleanPassword }
    });
    return setSession(data);
  }

  let refreshInFlight = null;

  async function refreshSession() {
    if (refreshInFlight) return refreshInFlight;
    const raw = getRawSession();
    if (!raw || !raw.refresh_token) return null;
    refreshInFlight = (async () => {
      try {
        const data = await request('/auth/v1/token?grant_type=refresh_token', {
          method: 'POST',
          auth: 'anon',
          body: { refresh_token: raw.refresh_token }
        });
        return setSession(data);
      } catch (err) {
        const status = Number(err && err.status);
        if (status === 400 || status === 401 || status === 403) {
          clearSession();
        }
        return null;
      } finally {
        refreshInFlight = null;
      }
    })();
    return refreshInFlight;
  }

  async function getUser() {
    return request('/auth/v1/user', { method: 'GET', auth: 'user' });
  }

  async function signOut() {
    const sess = getSession();
    try {
      if (sess && sess.access_token && isConfigured()) {
        await request('/auth/v1/logout', { method: 'POST', auth: 'user' });
      }
    } catch (_) {
      // Ignore network/logout error and still clear local session
    } finally {
      clearSession();
    }
  }

  // ---------------- REST & RPC API (/rest/v1/) ----------------
  async function select(table, params, opts) {
    const qs = buildQueryString(params);
    return request(`/rest/v1/${encodeURIComponent(table)}${qs ? '?' + qs : ''}`, Object.assign({ method: 'GET' }, opts || {}));
  }

  async function insert(table, rows, opts) {
    const o = Object.assign({ method: 'POST', body: rows }, opts || {});
    o.headers = Object.assign({ Prefer: 'return=representation' }, o.headers || {});
    return request(`/rest/v1/${encodeURIComponent(table)}`, o);
  }

  async function update(table, matchParams, patch, opts) {
    const qs = buildQueryString(matchParams);
    const o = Object.assign({ method: 'PATCH', body: patch }, opts || {});
    o.headers = Object.assign({ Prefer: 'return=representation' }, o.headers || {});
    return request(`/rest/v1/${encodeURIComponent(table)}${qs ? '?' + qs : ''}`, o);
  }

  async function rpc(fnName, args, opts) {
    return request(`/rest/v1/rpc/${encodeURIComponent(fnName)}`, Object.assign({
      method: 'POST',
      body: args || {}
    }, opts || {}));
  }

  // ---------------- RBAC VERIFICATION ----------------
  async function verifyStaffRole(restaurantIdOrSlug, allowedRoles) {
    const roles = Array.isArray(allowedRoles) && allowedRoles.length
      ? allowedRoles
      : ['owner', 'manager', 'cashier'];

    const sess = getSession() || await refreshSession();
    if (!sess || !sess.access_token) {
      return { ok: false, error: 'لا توجد جلسة مصادقة نشطة' };
    }

    let user = sess.user;
    try {
      const freshUser = await getUser();
      if (freshUser && freshUser.id) user = freshUser;
    } catch (err) {
      // AUD-10 (P2): Only clear session on explicit auth rejection (401/403);
      // preserve session on transient network/5xx/timeout errors.
      const st = err && typeof err.status === 'number' ? err.status : 0;
      if (st === 401 || st === 403) {
        clearSession();
        return { ok: false, error: 'انتهت صلاحية الجلسة — يرجى تسجيل الدخول مجدداً' };
      }
      return { ok: false, transient: true, error: 'تعذر الاتصال بالخادم للتحقق من الجلسة — يرجى المحاولة مجدداً' };
    }

    if (!user || !user.id) {
      clearSession();
      return { ok: false, error: 'تعذر التحقق من هوية المستخدم' };
    }

    const cfg = getConfig();
    const targetRef = String(restaurantIdOrSlug || cfg.restaurantId || cfg.storeSlug || '').trim();
    const isUuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(targetRef);

    // 1. Resolve target restaurant (if specified) or owned/assigned restaurant without selecting owner_id
    let restaurant = null;
    if (targetRef) {
      const q = isUuid
        ? { select: 'id,name,slug,is_active', id: `eq.${targetRef}`, limit: 1 }
        : { select: 'id,name,slug,is_active', slug: `eq.${targetRef.toLowerCase()}`, limit: 1 };
      const rows = await select('restaurants', q, { auth: 'user' });
      restaurant = Array.isArray(rows) ? rows[0] : null;
    }

    const roleCtx = await rpc('resolve_my_restaurant_role', {
      p_target_ref: targetRef || null
    }, { auth: 'user' }).catch(() => null);

    if (roleCtx && roleCtx.ok && roleCtx.is_owner && roles.includes('owner')) {
      return {
        ok: true,
        role: 'owner',
        restaurantId: roleCtx.restaurant_id,
        restaurantName: roleCtx.restaurant_name,
        storeSlug: roleCtx.store_slug,
        user
      };
    }

    // 2. Check restaurant_staff RBAC table
    const staffQuery = {
      select: 'restaurant_id,role,display_name,is_active',
      user_id: `eq.${user.id}`,
      is_active: 'eq.true',
      limit: '20'
    };
    if (restaurant && restaurant.id) {
      staffQuery.restaurant_id = `eq.${restaurant.id}`;
    }

    const staffRows = await select('restaurant_staff', staffQuery, { auth: 'user' });
    const match = (Array.isArray(staffRows) ? staffRows : []).find((s) => roles.includes(s.role));

    if (!match) {
      return {
        ok: false,
        error: 'هذا الحساب لا يملك صلاحية الوصول للوحة الإدارة (RBAC)'
      };
    }

    let finalRestName = restaurant ? restaurant.name : '';
    let finalSlug = restaurant ? restaurant.slug : '';
    if (!restaurant && match.restaurant_id) {
      const rRows = await select('restaurants', {
        select: 'id,name,slug',
        id: `eq.${match.restaurant_id}`,
        limit: 1
      }, { auth: 'user' });
      if (Array.isArray(rRows) && rRows[0]) {
        finalRestName = rRows[0].name;
        finalSlug = rRows[0].slug;
      }
    }

    return {
      ok: true,
      role: match.role,
      displayName: match.display_name || user.email || '',
      restaurantId: match.restaurant_id,
      restaurantName: finalRestName,
      storeSlug: finalSlug,
      user
    };
  }

  // ---------------- STOREFRONT PUBLIC FETCHERS (ZERO COST LEAK) ----------------
  function stripSensitiveFields(row) {
    if (!row || typeof row !== 'object') return row;
    const clean = Object.assign({}, row);
    delete clean.cost;
    delete clean.cost_price;
    delete clean.reorder_level;
    return clean;
  }

  async function resolvePublicRestaurant(restaurantIdOrSlug) {
    const cfg = getConfig();
    const ref = String(restaurantIdOrSlug || cfg.restaurantId || cfg.storeSlug || '').trim();
    const isUuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(ref);
    const q = {
      select: 'id,slug,name,phone,address,currency_code,whatsapp_phone,theme_config,is_active',
      is_active: 'eq.true',
      limit: 1
    };
    if (ref) {
      if (isUuid) q.id = `eq.${ref}`;
      else q.slug = `eq.${ref.toLowerCase()}`;
    }
    const rows = await select('restaurants', q, { auth: 'anon' });
    return Array.isArray(rows) ? rows[0] || null : null;
  }

  // V7.1-1.1 (P0-1): Live stock_qty check bypassing the 90s catalog cache.
  // NOTE: product_variants.reserved_qty is revoked from anon AND migration 013 defines
  // stock_qty as net available-to-sell units (reserved_qty is informational only).
  async function fetchLiveVariantStock(variantIds, restaurantId) {
    const cleanIds = Array.from(new Set(
      (Array.isArray(variantIds) ? variantIds : [])
        .map((id) => String(id || '').trim())
        .filter((id) => /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(id))
    )).slice(0, 50);
    if (!cleanIds.length) return {};
    const q = {
      select: 'id,stock_qty,is_active,is_dynamic',
      id: `in.(${cleanIds.join(',')})`,
      limit: String(cleanIds.length)
    };
    if (restaurantId && /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(String(restaurantId))) {
      q.restaurant_id = `eq.${restaurantId}`;
    }
    const rows = await select('product_variants', q, { auth: 'anon' });
    const map = {};
    (Array.isArray(rows) ? rows : []).forEach((r) => {
      const stockQty = Number(r.stock_qty || 0);
      map[r.id] = {
        id: r.id,
        stock_qty: stockQty,
        available_qty: Math.max(0, stockQty),
        is_active: r.is_active !== false,
        is_dynamic: Boolean(r.is_dynamic)
      };
    });
    return map;
  }

  async function fetchStorefrontBundle(restaurantIdOrSlug, opts) {
    const cfg = getConfig();
    const ref = String(restaurantIdOrSlug || cfg.restaurantId || cfg.storeSlug || '').trim() || null;
    const forceRefresh = Boolean(opts && opts.forceRefresh);
    const cacheKey = `${cfg.url || ''}::${ref || '__default__'}`;
    const cacheVer = getStorefrontCacheVersion();

    if (!forceRefresh) {
      const cached = storefrontBundleCache.get(cacheKey);
      if (cached && cached.ver === cacheVer && (Date.now() - cached.ts) < STOREFRONT_CACHE_TTL_MS) {
        return cached.data;
      }
    }

    // R4.1 + V6-3.2 Speed-Engineer: single-RPC bounded bundle + 90s client TTL cache
    try {
      const single = await rpc('get_storefront_bundle', { p_restaurant_ref: ref }, { auth: 'anon' });
      if (single && single.ok && single.restaurant) {
        const bundle = {
          restaurant: single.restaurant,
          categories: Array.isArray(single.categories) ? single.categories : [],
          brands: Array.isArray(single.brands) ? single.brands : [],
          products: (Array.isArray(single.products) ? single.products : []).map(stripSensitiveFields),
          attributes: Array.isArray(single.attributes) ? single.attributes : [],
          values: Array.isArray(single.values) ? single.values : [],
          lines: Array.isArray(single.lines) ? single.lines : [],
          ptavs: Array.isArray(single.ptavs) ? single.ptavs : [],
          exclusions: Array.isArray(single.exclusions) ? single.exclusions : [],
          variants: (Array.isArray(single.variants) ? single.variants : []).map(stripSensitiveFields),
          zones: Array.isArray(single.zones) ? single.zones : []
        };
        storefrontBundleCache.set(cacheKey, { ts: Date.now(), ver: cacheVer, data: bundle });
        return bundle;
      }
    } catch (bundleErr) {
      if (bundleErr && (bundleErr.code === 'OFFLINE' || bundleErr.status === 429)) {
        throw bundleErr;
      }
      if (typeof console !== 'undefined' && console.warn) {
        console.warn('[OrbitStorefront] get_storefront_bundle RPC failed, falling back to REST:', bundleErr && bundleErr.message ? bundleErr.message : bundleErr);
      }
    }
    const restaurant = await resolvePublicRestaurant(restaurantIdOrSlug);
    if (!restaurant) {
      throw new Error('لم يتم العثور على متجر نشط في Supabase');
    }
    const rid = restaurant.id;

    const [
      categories,
      brands,
      products,
      attributes,
      values,
      lines,
      ptavs,
      exclusions,
      variants,
      zones
    ] = await Promise.all([
      select('categories', {
        select: 'id,restaurant_id,parent_id,level,name,slug,image_url,icon_key,backdrop_key,show_in_nav,sort_order,is_active',
        restaurant_id: `eq.${rid}`,
        is_active: 'eq.true',
        order: 'level.asc,sort_order.asc',
        limit: '200'
      }, { auth: 'anon' }),
      select('brands', {
        select: 'id,restaurant_id,name,slug,logo_url,description,is_own_brand,sort_order,is_active',
        restaurant_id: `eq.${rid}`,
        is_active: 'eq.true',
        order: 'sort_order.asc,name.asc',
        limit: '200'
      }, { auth: 'anon' }),
      select('products', {
        select: 'id,restaurant_id,category_id,brand_id,name,slug,description,short_description,fabric_type,care_instructions,display_mode,images,size_guide,base_price,compare_at_price,show_in_storefront,is_featured,is_new,is_on_sale,is_active,sort_order',
        restaurant_id: `eq.${rid}`,
        is_active: 'eq.true',
        show_in_storefront: 'eq.true',
        order: 'sort_order.asc',
        limit: '200'
      }, { auth: 'anon' }),
      select('product_attributes', {
        select: 'id,restaurant_id,name,create_variant,display_type,sequence,is_active',
        restaurant_id: `eq.${rid}`,
        is_active: 'eq.true',
        order: 'sequence.asc',
        limit: '50'
      }, { auth: 'anon' }),
      select('product_attribute_values', {
        select: 'id,restaurant_id,attribute_id,name,html_color,image_url,default_extra_price,is_custom,sequence,is_active',
        restaurant_id: `eq.${rid}`,
        is_active: 'eq.true',
        order: 'sequence.asc',
        limit: '500'
      }, { auth: 'anon' }),
      select('product_template_attribute_lines', {
        select: 'id,restaurant_id,product_id,attribute_id,sequence,is_active',
        restaurant_id: `eq.${rid}`,
        is_active: 'eq.true',
        order: 'sequence.asc',
        limit: '1000'
      }, { auth: 'anon' }),
      select('product_template_attribute_values', {
        select: 'id,restaurant_id,product_id,attribute_line_id,attribute_id,attribute_value_id,price_extra,ptav_active',
        restaurant_id: `eq.${rid}`,
        ptav_active: 'eq.true',
        limit: '2000'
      }, { auth: 'anon' }),
      select('product_attribute_exclusions', {
        select: 'id,restaurant_id,product_id,ptav_id,excluded_ptav_ids',
        restaurant_id: `eq.${rid}`,
        limit: '500'
      }, { auth: 'anon' }),
      select('product_variants', {
        select: PUBLIC_VARIANT_COLUMNS,
        restaurant_id: `eq.${rid}`,
        is_active: 'eq.true',
        order: 'sort_order.asc',
        limit: '1000'
      }, { auth: 'anon' }),
      select('delivery_zones', {
        select: 'id,restaurant_id,name,fee,free_threshold,min_order,eta_mins,is_active,sort_order',
        restaurant_id: `eq.${rid}`,
        is_active: 'eq.true',
        order: 'sort_order.asc',
        limit: '100'
      }, { auth: 'anon' })
    ]);

    const fallbackBundle = {
      restaurant,
      categories: Array.isArray(categories) ? categories : [],
      brands: Array.isArray(brands) ? brands : [],
      products: (Array.isArray(products) ? products : []).map(stripSensitiveFields),
      attributes: Array.isArray(attributes) ? attributes : [],
      values: Array.isArray(values) ? values : [],
      lines: Array.isArray(lines) ? lines : [],
      ptavs: Array.isArray(ptavs) ? ptavs : [],
      exclusions: Array.isArray(exclusions) ? exclusions : [],
      variants: (Array.isArray(variants) ? variants : []).map(stripSensitiveFields),
      zones: Array.isArray(zones) ? zones : []
    };
    storefrontBundleCache.set(cacheKey, { ts: Date.now(), ver: cacheVer, data: fallbackBundle });
    return fallbackBundle;
  }

  async function trackOrderPublic(restaurantId, trackingCode, phoneLast4) {
    const cleanLast4 = String(phoneLast4 || '').replace(/\D/g, '').slice(-4);
    return rpc('track_order_public', {
      p_restaurant_id: restaurantId,
      p_tracking_code: String(trackingCode || '').trim().toUpperCase(),
      p_phone_last4: cleanLast4 || null
    }, { auth: 'anon' });
  }

  async function getOpenTasksInbox(restaurantId) {
    return rpc('get_open_tasks_inbox', {
      p_restaurant_id: restaurantId
    }, { auth: 'staff' });
  }

  async function computeCodRiskScore(restaurantId, phone, total, zoneId) {
    return rpc('compute_cod_risk_score', {
      p_restaurant_id: restaurantId,
      p_phone: String(phone || '').trim(),
      p_total: Number(Number(total || 0).toFixed(3)),
      p_zone_id: zoneId || null
    }, { auth: 'staff' });
  }

  async function lookupCustomerByPhone(restaurantId, phone) {
    return rpc('lookup_customer_by_phone', {
      p_restaurant_id: restaurantId,
      p_phone: String(phone || '').trim()
    }, { auth: 'staff' });
  }

  // ---------------- v8.1-P2: WAITLIST & ABANDONED CARTS ----------------
  async function joinVariantWaitlist(restaurantId, variantId, customerPhone, customerName) {
    return rpc('join_variant_waitlist', {
      p_restaurant_id: restaurantId,
      p_variant_id: variantId,
      p_customer_phone: String(customerPhone || '').trim(),
      p_customer_name: customerName ? String(customerName).trim() : null
    }, { auth: 'anon' });
  }

  async function listRestockedWaitlistMatches(restaurantId, includeAllWaiting) {
    return rpc('list_restocked_waitlist_matches', {
      p_restaurant_id: restaurantId,
      p_include_all_waiting: Boolean(includeAllWaiting)
    }, { auth: 'staff' });
  }

  async function markWaitlistEntryStatus(restaurantId, waitlistId, status, convertedOrderId) {
    return rpc('mark_waitlist_entry_status', {
      p_restaurant_id: restaurantId,
      p_waitlist_id: waitlistId,
      p_status: String(status || '').trim(),
      p_converted_order_id: convertedOrderId || null
    }, { auth: 'staff' });
  }

  async function upsertAbandonedCart(payload) {
    const d = payload || {};
    return rpc('upsert_abandoned_cart', {
      p_restaurant_id: d.restaurant_id || d.restaurantId,
      p_session_token: String(d.session_token || d.sessionToken || '').trim(),
      p_customer_phone: String(d.customer_phone || d.customerPhone || '').trim(),
      p_customer_name: d.customer_name || d.customerName ? String(d.customer_name || d.customerName).trim() : null,
      p_items: Array.isArray(d.items) ? d.items : [],
      p_subtotal: Number(Number(d.subtotal || 0).toFixed(3)),
      p_campaign_code: d.campaign_code || d.campaignCode ? String(d.campaign_code || d.campaignCode).trim() : null
    }, { auth: 'anon' });
  }

  async function markAbandonedCartStatus(restaurantId, cartId, status, recoveredOrderId) {
    return rpc('mark_abandoned_cart_status', {
      p_restaurant_id: restaurantId,
      p_cart_id: cartId,
      p_status: String(status || '').trim(),
      p_recovered_order_id: recoveredOrderId || null
    }, { auth: 'staff' });
  }

  async function listAbandonedCartsQueue(restaurantId, status) {
    return rpc('list_abandoned_carts_queue', {
      p_restaurant_id: restaurantId,
      p_status: status ? String(status).trim() : null
    }, { auth: 'staff' });
  }

  async function getGeneralLedgerPaginated(restaurantId, accountCode, fromDate, toDate, limit, offset) {
    return rpc('get_general_ledger_paginated', {
      p_restaurant_id: restaurantId,
      p_account_code: accountCode,
      p_from_date: fromDate || null,
      p_to_date: toDate || null,
      p_limit: Number(limit || 50),
      p_offset: Number(offset || 0)
    }, { auth: 'staff' });
  }

  async function validatePromoCode(restaurantId, code, subtotal) {
    return rpc('validate_promo_code', {
      p_restaurant_id: restaurantId,
      p_code: String(code || '').trim(),
      p_subtotal: Number(subtotal || 0)
    }, { auth: 'anon' });
  }

  async function createOdooStoreOrder(payload, opts) {
    const authMode = (opts && opts.auth === 'staff') ? 'staff' : 'anon';
    const normItems = (Array.isArray(payload.items) ? payload.items : []).map((it) => ({
      ...it,
      qty: Number(it && (it.qty != null ? it.qty : it.quantity) || 1)
    }));
    return rpc('create_odoo_store_order', {
      p_restaurant_id: payload.restaurant_id,
      p_customer_name: payload.customer_name,
      p_customer_phone: payload.customer_phone,
      p_customer_whatsapp: payload.customer_whatsapp || payload.customer_phone || '',
      p_delivery_address: payload.delivery_address || '',
      p_gps_lat: payload.gps_lat ?? null,
      p_gps_lng: payload.gps_lng ?? null,
      p_delivery_fee: Number(payload.delivery_fee || 0),
      p_deposit_paid: 0, // V7-1.1/1.3: Deposits are posted strictly via record_customer_deposit_accounting (GL 2120)
      p_order_note: payload.order_note || '',
      p_items: normItems,
      p_delivery_zone_id: payload.delivery_zone_id || null,
      p_promo_code: payload.promo_code || null,
      p_idempotency_key: payload.idempotency_key || null,
      p_fbclid: payload.fbclid || null,
      p_fbc: payload.fbc || null,
      p_fbp: payload.fbp || null,
      p_utm_source: payload.utm_source || null,
      p_utm_medium: payload.utm_medium || null,
      p_utm_campaign: payload.utm_campaign || null
    }, { auth: authMode });
  }

  // ---------------- ADMIN AUTHENTICATED RPCs ----------------
  async function setOrderStatus(orderId, status, cancelReason) {
    return rpc('set_order_status', {
      p_order_id: orderId,
      p_status: status,
      p_cancel_reason: cancelReason || null
    }, { auth: 'user' });
  }

  async function syncProductVariants(productId) {
    const res = await rpc('sync_product_variants', {
      p_product_id: productId
    }, { auth: 'user' });
    invalidateStorefrontCache();
    return res;
  }

  async function safeDeleteOrArchiveVariant(variantId, reason) {
    const res = await rpc('safe_delete_or_archive_variant', {
      p_variant_id: variantId,
      p_reason: reason || ''
    }, { auth: 'user' });
    invalidateStorefrontCache();
    return res;
  }

  async function fetchAdminOrders(restaurantId, opts) {
    const lim = Math.min(Math.max(1, Number(opts && opts.limit) || 20), 100);
    const off = Math.max(0, Number(opts && opts.offset) || 0);
    const withCount = Boolean(opts && opts.withCount);
    const reqOpts = { auth: 'staff' };
    if (withCount) {
      reqOpts.headers = { 'Prefer': 'count=estimated' };
      reqOpts.returnMeta = true;
    }
    const params = {
      select: 'id,display_number,tracking_code,invoice_number,status,payment_method,payment_status,customer_name,customer_phone,delivery_zone_name,delivery_address,subtotal_amount,promo_code,discount_amount,delivery_fee,total_amount,deposit_paid,returned_amount,cod_receivable_adjustment,cod_settled,courier_id,sales_journal_entry_id,general_notes,cod_risk_score,cod_risk_reasons,fbclid,utm_source,utm_campaign,created_at,order_items(id,product_id:dish_id,variant_id,sku,variant_label,dish_name,unit_price,quantity,returned_qty,line_total)',
      restaurant_id: `eq.${restaurantId}`,
      order: 'created_at.desc,id.desc',
      limit: lim,
      offset: off
    };
    const rawStatus = String((opts && opts.status) || '').trim().toLowerCase();
    if (rawStatus && rawStatus !== 'all') {
      const statusMap = { confirmed: 'accepted', shipped: 'out_for_delivery' };
      params.status = `eq.${statusMap[rawStatus] || rawStatus}`;
    }
    const rawSearch = String((opts && opts.search) || '').trim().replace(/[,()*%]/g, '').slice(0, 80);
    if (rawSearch) {
      params.or = `(customer_name.ilike.*${rawSearch}*,customer_phone.ilike.*${rawSearch}*,tracking_code.ilike.*${rawSearch}*,delivery_zone_name.ilike.*${rawSearch}*)`;
    }
    const res = await select('orders', params, reqOpts);
    if (withCount) {
      const rows = Array.isArray(res && res.data) ? res.data : [];
      return {
        rows,
        total: parseContentRangeTotal(res && res.contentRange, off + rows.length)
      };
    }
    return Array.isArray(res) ? res : [];
  }

  // V7.1-2.5 (P1-4): Fetch ALL unsettled delivered posted COD orders for a courier directly from cloud
  // (bypasses the 20-row paginated Admin orders buffer so no orders are missed during COD settlement).
  async function fetchCourierUnsettledOrders(restaurantId, courierId) {
    if (!restaurantId || !courierId) return [];
    const rows = await select('orders', {
      select: 'id,display_number,subtotal_amount,delivery_fee,discount_amount,deposit_paid,cod_receivable_adjustment,total_amount',
      restaurant_id: `eq.${restaurantId}`,
      courier_id: `eq.${courierId}`,
      cod_settled: 'eq.false',
      status: 'eq.delivered',
      payment_method: 'eq.cod',
      sales_journal_entry_id: 'not.is.null',
      order: 'created_at.asc,id.asc',
      limit: 500
    }, { auth: 'staff' });
    return Array.isArray(rows) ? rows : [];
  }

  async function fetchDailyExecutiveSummary(restaurantId, dateIso) {
    return rpc('get_daily_executive_summary', {
      p_restaurant_id: restaurantId,
      p_date: dateIso || null
    }, { auth: 'staff' });
  }

  async function recordZReportClose(restaurantId, dateIso, note) {
    return rpc('record_zreport_close', {
      p_restaurant_id: restaurantId,
      p_report_date: dateIso || null,
      p_note: note || ''
    }, { auth: 'staff' });
  }

  const ADMIN_CORE_HYDRATION_KEYS = Object.freeze([
    'orders',
    'restaurant',
    'dailySummary',
    'variants',
    'deliveryZones',
    'couriers',
    'treasuries',
    'paymentMethods',
    'cashierShifts'
  ]);

  const ADMIN_TAB_HYDRATION_KEYS = Object.freeze({
    overview: Object.freeze(['orders', 'dailySummary', 'variants', 'expenses', 'couriers', 'treasuries', 'paymentMethods', 'cashierShifts']),
    orders: Object.freeze(['orders', 'products', 'variants', 'deliveryZones', 'couriers', 'customerWallets', 'treasuries', 'paymentMethods', 'cashierShifts']),
    catalog: Object.freeze(['products', 'variants', 'categories', 'brands', 'stockMovements', 'nrvWritedowns']),
    treasuries: Object.freeze(['treasuries', 'paymentMethods', 'treasuryTransfers', 'fixedAssets', 'expenses']),
    purchases: Object.freeze(['suppliers', 'purchaseInvoices', 'supplierAdvances', 'purchaseLandedCosts', 'variants', 'treasuries', 'paymentMethods']),
    inventory: Object.freeze(['variants', 'stockMovements', 'nrvWritedowns']),
    reports: Object.freeze(['expenses', 'purchaseInvoices', 'couriers', 'treasuries', 'paymentMethods', 'treasuryTransfers', 'fixedAssets']),
    shipping: Object.freeze(['orders', 'deliveryZones', 'couriers', 'treasuries', 'paymentMethods']),
    returns: Object.freeze(['orders', 'variants', 'stockMovements', 'customerWallets', 'treasuries', 'paymentMethods']),
    marketing: Object.freeze(['promoCodes']),
    campaigns: Object.freeze(['promoCodes']),
    recovery: Object.freeze(['promoCodes']),
    appearance: Object.freeze(['restaurant', 'products', 'categories', 'brands']),
    system: Object.freeze(['restaurant', 'auditLogs', 'staffMembers'])
  });

  const CASHIER_RESTRICTED_HYDRATION_KEYS = new Set([
    'suppliers',
    'purchaseInvoices',
    'supplierAdvances',
    'purchaseLandedCosts',
    'stockMovements',
    'nrvWritedowns',
    'treasuryTransfers',
    'fixedAssets',
    'expenses',
    'staffMembers',
    'auditLogs'
  ]);

  function buildAdminHydrationQueryMap(restaurantId, opts) {
    const orderLim = Number(opts && opts.orderLimit) || 20;
    const orderOff = Number(opts && opts.orderOffset) || 0;
    return {
      orders: { key: 'orders', label: 'الطلبات', fallback: { rows: [], total: 0 }, fn: () => fetchAdminOrders(restaurantId, { limit: orderLim, offset: orderOff, withCount: true, status: opts && opts.orderStatus, search: opts && opts.orderSearch }) },
      products: { key: 'products', label: 'المنتجات', fallback: [], fn: () => select('products', { select: 'id,restaurant_id,category_id,brand_id,name,slug,description,short_description,fabric_type,care_instructions,display_mode,images,size_guide,base_price,compare_at_price,show_in_storefront,is_featured,is_new,is_on_sale,is_active,sort_order,created_at', restaurant_id: `eq.${restaurantId}`, order: 'created_at.asc', limit: '200' }, { auth: 'staff' }) },
      categories: { key: 'categories', label: 'الأقسام', fallback: [], fn: () => select('categories', { select: 'id,restaurant_id,parent_id,level,name,slug,image_url,icon_key,backdrop_key,show_in_nav,sort_order,is_active,created_at', restaurant_id: `eq.${restaurantId}`, order: 'level.asc,sort_order.asc', limit: '200' }, { auth: 'staff' }) },
      brands: { key: 'brands', label: 'البراندات', fallback: [], fn: () => select('brands', { select: 'id,restaurant_id,name,slug,logo_url,description,is_own_brand,sort_order,is_active,created_at', restaurant_id: `eq.${restaurantId}`, order: 'sort_order.asc,name.asc', limit: '200' }, { auth: 'staff' }) },
      variants: { key: 'variants', label: 'المتغيرات والمخزون', fallback: [], fn: () => rpc('get_admin_product_variants', { p_restaurant_id: restaurantId, p_limit: 500 }, { auth: 'staff' }) },
      deliveryZones: { key: 'deliveryZones', label: 'مناطق التوصيل', fallback: [], fn: () => select('delivery_zones', { select: 'id,name,fee,free_threshold,min_order,eta_mins,is_active,sort_order,delivery_fee_mode,courier_cost', restaurant_id: `eq.${restaurantId}`, order: 'name.asc', limit: '100' }, { auth: 'staff' }) },
      couriers: { key: 'couriers', label: 'المناديب', fallback: [], fn: () => select('couriers', { select: 'id,full_name,phone,vehicle_type,is_available,is_active,created_at', restaurant_id: `eq.${restaurantId}`, order: 'created_at.asc', limit: '100' }, { auth: 'staff' }) },
      promoCodes: { key: 'promoCodes', label: 'الكوبونات', fallback: [], fn: () => select('promo_codes', { select: 'id,code,discount_type,discount_value,min_order_amount,expires_at,max_uses,used_count,is_active,created_at', restaurant_id: `eq.${restaurantId}`, order: 'created_at.desc', limit: '100' }, { auth: 'staff' }) },
      expenses: { key: 'expenses', label: 'المصروفات', fallback: [], fn: () => select('operating_expenses', { select: 'id,expense_number,category,amount,note,expense_date,payment_method,payment_method_id,treasury_id,account_system_key,is_accrued,payment_status,paid_amount,balance_due,due_date,vendor_name,created_at', restaurant_id: `eq.${restaurantId}`, order: 'expense_date.desc', limit: '100' }, { auth: 'staff' }) },
      suppliers: { key: 'suppliers', label: 'الموردون', fallback: [], fn: () => fetchSuppliers(restaurantId) },
      purchaseInvoices: { key: 'purchaseInvoices', label: 'فواتير المشتريات', fallback: [], fn: () => fetchPurchaseInvoices(restaurantId) },
      supplierAdvances: { key: 'supplierAdvances', label: 'سلف الموردين', fallback: [], fn: () => fetchSupplierAdvances(restaurantId) },
      purchaseLandedCosts: { key: 'purchaseLandedCosts', label: 'المصاريف التكميلية', fallback: [], fn: () => fetchPurchaseLandedCosts(restaurantId) },
      stockMovements: { key: 'stockMovements', label: 'حركات المخزون', fallback: [], fn: () => fetchStockMovements(restaurantId) },
      nrvWritedowns: { key: 'nrvWritedowns', label: 'هبوط المخزون NRV', fallback: [], fn: () => fetchInventoryNrvWritedowns(restaurantId) },
      treasuries: { key: 'treasuries', label: 'الخزائن', fallback: [], fn: () => fetchTreasuries(restaurantId) },
      paymentMethods: { key: 'paymentMethods', label: 'طرق الدفع', fallback: [], fn: () => fetchPaymentMethods(restaurantId) },
      treasuryTransfers: { key: 'treasuryTransfers', label: 'تحويلات الخزائن', fallback: [], fn: () => fetchTreasuryTransfers(restaurantId) },
      cashierShifts: { key: 'cashierShifts', label: 'ورديات الكاشير', fallback: [], fn: () => fetchCashierShifts(restaurantId) },
      customerWallets: { key: 'customerWallets', label: 'محافظ العملاء', fallback: [], fn: () => fetchCustomerWallets(restaurantId) },
      fixedAssets: { key: 'fixedAssets', label: 'الأصول الثابتة', fallback: [], fn: () => fetchFixedAssets(restaurantId) },
      auditLogs: { key: 'auditLogs', label: 'سجل التدقيق', fallback: [], fn: () => select('audit_logs', { select: 'id,actor_user_id,entity_table,entity_id,action,reason,ip_address,user_agent,session_id,created_at', restaurant_id: `eq.${restaurantId}`, order: 'created_at.desc', limit: '100' }, { auth: 'staff' }) },
      restaurant: { key: 'restaurant', label: 'بيانات المتجر', fallback: [], fn: () => select('restaurants', { select: 'id,name,slug,phone,address,currency_code,theme_config,cashier_max_discount_pct', id: `eq.${restaurantId}`, limit: '1' }, { auth: 'staff' }) },
      dailySummary: { key: 'dailySummary', label: 'ملخص اليوم', fallback: null, fn: () => fetchDailyExecutiveSummary(restaurantId, null) },
      staffMembers: { key: 'staffMembers', label: 'فريق العمل', fallback: [], fn: () => fetchStaffMembers(restaurantId) }
    };
  }

  async function fetchAdminHydrationSlice(restaurantId, keys, opts) {
    const queryMap = buildAdminHydrationQueryMap(restaurantId, opts);
    const role = String((opts && opts.role) || '').toLowerCase();
    const requested = Array.from(new Set(
      (Array.isArray(keys) ? keys : []).filter((k) => {
        if (!queryMap[k]) return false;
        if (role === 'cashier' && CASHIER_RESTRICTED_HYDRATION_KEYS.has(k)) return false;
        return true;
      })
    ));
    const specs = requested.map((k) => queryMap[k]);
    const settled = await Promise.allSettled(specs.map((q) => q.fn()));
    const errors = [];
    const loadedKeys = [];
    const failedKeys = [];
    const result = {
      scope: (opts && opts.scope) || 'slice',
      loadedKeys,
      failedKeys,
      errors
    };

    settled.forEach((res, idx) => {
      const spec = specs[idx];
      if (res && res.status === 'rejected') {
        const reason = res.reason;
        failedKeys.push(spec.key);
        errors.push({
          key: spec.key,
          label: spec.label,
          message: (reason && reason.message) ? String(reason.message) : 'تعذر تحميل البيانات'
        });
        if (spec.key === 'orders') {
          result.orders = [];
          result.ordersTotal = 0;
        } else if (spec.key === 'restaurant') {
          result.restaurant = null;
        } else {
          result[spec.key] = spec.fallback;
        }
        return;
      }

      loadedKeys.push(spec.key);
      const rawVal = (res && res.value != null) ? res.value : spec.fallback;
      if (spec.key === 'orders') {
        const ordPage = rawVal && typeof rawVal === 'object' ? rawVal : { rows: [], total: 0 };
        result.orders = Array.isArray(ordPage.rows) ? ordPage.rows : [];
        result.ordersTotal = Number(ordPage.total || 0);
      } else if (spec.key === 'restaurant') {
        result.restaurant = (Array.isArray(rawVal) ? rawVal[0] : rawVal) || null;
      } else {
        result[spec.key] = rawVal;
      }
    });

    return result;
  }

  async function fetchAdminHydrationBundle(restaurantId, opts) {
    const o = opts || {};
    const scope = o.scope || (Array.isArray(o.keys) ? 'slice' : 'full');
    let targetKeys;
    if (Array.isArray(o.keys) && o.keys.length > 0) {
      targetKeys = o.keys;
    } else if (scope === 'core') {
      const tabExtras = (o.tab && ADMIN_TAB_HYDRATION_KEYS[o.tab]) ? ADMIN_TAB_HYDRATION_KEYS[o.tab] : [];
      targetKeys = ADMIN_CORE_HYDRATION_KEYS.concat(tabExtras);
    } else if (scope === 'tab') {
      targetKeys = (o.tab && ADMIN_TAB_HYDRATION_KEYS[o.tab]) ? ADMIN_TAB_HYDRATION_KEYS[o.tab] : [];
    } else {
      targetKeys = Object.keys(buildAdminHydrationQueryMap(restaurantId, o));
    }
    return fetchAdminHydrationSlice(restaurantId, targetKeys, Object.assign({}, o, { scope }));
  }

  function assertNoBase64Images(payload) {
    if (!payload || typeof payload !== 'object') return;
    const raw = JSON.stringify(payload);
    if (/data:image\//i.test(raw)) {
      throw new Error('يُمنع حفظ صور Base64 داخل قاعدة البيانات؛ يجب رفع الصورة إلى Supabase Storage أولاً.');
    }
  }

  async function uploadProductImage(blob, opts) {
    const cfg = getConfig();
    if (!cfg.url || !cfg.anonKey) throw new Error('إعدادات Supabase غير مكتملة');
    let session = getSession();
    if (!session) session = await refreshSession();
    if (!session || !session.access_token) throw new Error('يرجى تسجيل الدخول بحساب مالك/مدير لرفع الصور');
    if (!blob || !blob.size) throw new Error('ملف الصورة فارغ');
    if (blob.size > 204800) throw new Error('حجم الصورة يتجاوز الحد المسموح (200KB)');
    if (typeof navigator !== 'undefined' && navigator.onLine === false) {
      const offErr = new Error('لا يوجد اتصال بالإنترنت حالياً');
      offErr.code = 'OFFLINE';
      throw offErr;
    }

    const restaurantId = String((opts && opts.restaurantId) || cfg.restaurantId || '').trim();
    if (!restaurantId) throw new Error('معرّف المتجر غير محدد لرفع الصورة');
    const folder = (opts && opts.folder === 'swatches') ? 'swatches' : 'products';
    const entityId = String((opts && opts.entityId) || 'item').replace(/[^a-zA-Z0-9_-]/g, '').slice(0, 64) || 'item';
    const basePath = `${restaurantId}/${folder}/${entityId}/${Date.now()}`;
    const objectPath = `${basePath}.webp`;
    const bucket = 'product-images';
    const cacheControl = 'public, max-age=31536000, immutable';

    const fetchFn = getFetch();
    const timeoutMs = Number(opts && opts.timeoutMs) > 0 ? Number(opts.timeoutMs) : 20000;
    const ctrl = typeof AbortController !== 'undefined' ? new AbortController() : null;
    const timer = ctrl ? setTimeout(() => ctrl.abort(), timeoutMs) : null;
    let res;
    try {
      res = await fetchFn(`${cfg.url}/storage/v1/object/${bucket}/${objectPath}`, {
        method: 'POST',
        headers: {
          'apikey': cfg.anonKey,
          'Authorization': 'Bearer ' + session.access_token,
          'Content-Type': blob.type || 'image/webp',
          'x-upsert': 'true',
          'cache-control': cacheControl
        },
        body: blob,
        signal: ctrl ? ctrl.signal : undefined
      });
    } catch (netErr) {
      if (netErr && netErr.name === 'AbortError') {
        const toErr = new Error('انتهت مهلة رفع الصورة إلى الخادم');
        toErr.code = 'NETWORK_TIMEOUT';
        throw toErr;
      }
      throw netErr;
    } finally {
      if (timer) clearTimeout(timer);
    }

    if (!res.ok) {
      let msg = `فشل رفع الصورة (${res.status})`;
      try {
        const j = await res.json();
        if (j && (j.message || j.error)) msg = j.message || j.error;
      } catch (parseErr) {
        if (typeof console !== 'undefined' && console.debug) console.debug('[OrbitStorage] Error response parse skipped:', parseErr && parseErr.message ? parseErr.message : parseErr);
      }
      throw new Error(msg);
    }
    const publicUrl = `${cfg.url}/storage/v1/object/public/${bucket}/${objectPath}`;
    let thumbUrl = '';
    let thumbPath = '';
    if (opts && opts.thumbBlob && opts.thumbBlob.size && opts.thumbBlob.size <= 65536) {
      const candidateThumbPath = `${basePath}_thumb.webp`;
      const thumbCtrl = typeof AbortController !== 'undefined' ? new AbortController() : null;
      const thumbTimer = thumbCtrl ? setTimeout(() => thumbCtrl.abort(), timeoutMs) : null;
      try {
        const thumbRes = await fetchFn(`${cfg.url}/storage/v1/object/${bucket}/${candidateThumbPath}`, {
          method: 'POST',
          headers: {
            'apikey': cfg.anonKey,
            'Authorization': 'Bearer ' + session.access_token,
            'Content-Type': opts.thumbBlob.type || 'image/webp',
            'x-upsert': 'true',
            'cache-control': cacheControl
          },
          body: opts.thumbBlob,
          signal: thumbCtrl ? thumbCtrl.signal : undefined
        });
        if (thumbRes && thumbRes.ok) {
          thumbPath = candidateThumbPath;
          thumbUrl = `${cfg.url}/storage/v1/object/public/${bucket}/${candidateThumbPath}`;
        }
      } catch (_thumbErr) {
        thumbUrl = '';
        thumbPath = '';
      } finally {
        if (thumbTimer) clearTimeout(thumbTimer);
      }
    }
    return {
      bucket,
      path: objectPath,
      url: publicUrl,
      publicUrl,
      thumbPath,
      thumbUrl,
      sizeBytes: blob.size,
      cacheControl
    };
  }

  async function uploadStoreFont(file, opts) {
    if (!isConfigured()) throw new Error('Supabase غير مهيأ لرفع الخطوط');
    if (!file || !(file instanceof Blob)) throw new Error('ملف الخط غير صالح');
    const maxBytes = 2097152;
    if (file.size > maxBytes) throw new Error('حجم ملف الخط يتجاوز الحد الأقصى (2MB)');
    const rawName = String((opts && opts.fileName) || file.name || 'custom-font.woff2');
    const extMatch = rawName.toLowerCase().match(/\.(woff2|woff|ttf|otf)$/);
    if (!extMatch) throw new Error('صيغة الخط غير مدعومة — يُسمح فقط بـ woff2 أو woff أو ttf أو otf');
    const ext = extMatch[1];
    const mimeMap = { woff2: 'font/woff2', woff: 'font/woff', ttf: 'font/ttf', otf: 'font/otf' };
    const cfg = getConfig();
    let session = getSession();
    if (!session) session = await refreshSession();
    if (!session || !session.access_token) throw new Error('يلزم تسجيل الدخول لرفع ملف الخط');
    if (typeof navigator !== 'undefined' && navigator.onLine === false) {
      const offErr = new Error('لا يوجد اتصال بالإنترنت حالياً');
      offErr.code = 'OFFLINE';
      throw offErr;
    }
    const restaurantId = String((opts && opts.restaurantId) || cfg.restaurantId || '').trim();
    if (!restaurantId) throw new Error('معرّف المتجر غير محدد لرفع الخط');
    const safeSlug = rawName.replace(/\.[^.]+$/, '').replace(/[^a-zA-Z0-9_-]/g, '_').slice(0, 48) || 'font';
    const objectPath = `${restaurantId}/fonts/${safeSlug}_${Date.now()}.${ext}`;
    const bucket = 'store-fonts';
    const cacheControl = 'public, max-age=31536000, immutable';
    const fetchFn = getFetch();
    const timeoutMs = Number(opts && opts.timeoutMs) > 0 ? Number(opts.timeoutMs) : 25000;
    const ctrl = typeof AbortController !== 'undefined' ? new AbortController() : null;
    const timer = ctrl ? setTimeout(() => ctrl.abort(), timeoutMs) : null;
    let res;
    try {
      res = await fetchFn(`${cfg.url}/storage/v1/object/${bucket}/${objectPath}`, {
        method: 'POST',
        headers: {
          'apikey': cfg.anonKey,
          'Authorization': 'Bearer ' + session.access_token,
          'Content-Type': file.type || mimeMap[ext] || 'application/octet-stream',
          'x-upsert': 'true',
          'cache-control': cacheControl
        },
        body: file,
        signal: ctrl ? ctrl.signal : undefined
      });
    } finally {
      if (timer) clearTimeout(timer);
    }
    if (!res.ok) {
      let msg = `فشل رفع ملف الخط (${res.status})`;
      try {
        const j = await res.json();
        if (j && (j.message || j.error)) msg = j.message || j.error;
      } catch (_e) {}
      throw new Error(msg);
    }
    return {
      publicUrl: `${cfg.url}/storage/v1/object/public/${bucket}/${objectPath}`,
      objectPath,
      bucket,
      sizeBytes: file.size
    };
  }

  async function deleteProductImage(objectPath, opts) {
    const cfg = getConfig();
    if (!cfg.url || !cfg.anonKey) return false;
    let session = getSession();
    if (!session) session = await refreshSession();
    if (!session || !session.access_token) return false;
    const cleanPath = String(objectPath || '').replace(/^\/+/, '');
    if (!cleanPath) return false;
    if (typeof navigator !== 'undefined' && navigator.onLine === false) return false;

    const fetchFn = getFetch();
    const timeoutMs = Number(opts && opts.timeoutMs) > 0 ? Number(opts.timeoutMs) : 15000;
    const ctrl = typeof AbortController !== 'undefined' ? new AbortController() : null;
    const timer = ctrl ? setTimeout(() => ctrl.abort(), timeoutMs) : null;
    try {
      const res = await fetchFn(`${cfg.url}/storage/v1/object/product-images/${cleanPath}`, {
        method: 'DELETE',
        headers: {
          'apikey': cfg.anonKey,
          'Authorization': 'Bearer ' + session.access_token
        },
        signal: ctrl ? ctrl.signal : undefined
      });
      return res.ok;
    } catch (err) {
      if (typeof console !== 'undefined' && console.warn) {
        console.warn('[OrbitStorage] deleteProductImage failed:', err && err.message ? err.message : err);
      }
      return false;
    } finally {
      if (timer) clearTimeout(timer);
    }
  }

  async function insertStaffRow(table, row) {
    assertNoBase64Images(row);
    const res = await insert(table, row, { auth: 'staff' });
    if (STOREFRONT_MUTABLE_TABLES.has(table)) invalidateStorefrontCache();
    return res;
  }

  async function updateStaffRow(table, id, patch) {
    assertNoBase64Images(patch);
    const res = await request(`/rest/v1/${encodeURIComponent(table)}?id=eq.${encodeURIComponent(id)}`, {
      method: 'PATCH',
      auth: 'staff',
      headers: { 'Prefer': 'return=representation' },
      body: patch
    });
    if (STOREFRONT_MUTABLE_TABLES.has(table)) invalidateStorefrontCache();
    return res;
  }

  async function deleteStaffRow(table, id) {
    const res = await request(`/rest/v1/${encodeURIComponent(table)}?id=eq.${encodeURIComponent(id)}`, {
      method: 'DELETE',
      auth: 'staff',
      headers: { 'Prefer': 'return=representation' }
    });
    if (STOREFRONT_MUTABLE_TABLES.has(table)) invalidateStorefrontCache();
    return res;
  }

  async function recordCustomerDepositAccounting(payload) {
    return rpc('record_customer_deposit_accounting', {
      p_restaurant_id: payload.restaurant_id,
      p_order_id: payload.order_id,
      p_amount: Number(payload.amount || 0),
      p_treasury_account_code: payload.treasury_account_code || '1110',
      p_deposit_date: payload.deposit_date || null,
      p_note: payload.note || '',
      p_idempotency_key: payload.idempotency_key || null
    }, { auth: 'staff' });
  }

  async function refundCustomerDepositAccounting(payload) {
    return rpc('refund_customer_deposit_accounting', {
      p_restaurant_id: payload.restaurant_id,
      p_order_id: payload.order_id,
      p_treasury_account_code: payload.treasury_account_code || '1110',
      p_refund_date: payload.refund_date || null,
      p_reason: payload.reason || '',
      p_idempotency_key: payload.idempotency_key || null
    }, { auth: 'staff' });
  }

  async function recordFailedDeliveryAccounting(payload) {
    return rpc('record_failed_delivery_accounting', {
      p_restaurant_id: payload.restaurant_id,
      p_order_id: payload.order_id,
      p_delivery_fee_bearer: payload.delivery_fee_bearer || 'store',
      p_post_date: payload.post_date || null,
      p_note: payload.note || '',
      p_idempotency_key: payload.idempotency_key || null
    }, { auth: 'staff' });
  }

  async function reverseJournalEntry(journalEntryId, reason, reversalDate) {
    return rpc('reverse_journal_entry', {
      p_journal_entry_id: journalEntryId,
      p_reversal_date: reversalDate || null,
      p_reason: reason || ''
    }, { auth: 'staff' });
  }

  async function seedLibyanBankAccounts(restaurantId) {
    return rpc('seed_libyan_bank_accounts', { p_restaurant_id: restaurantId }, { auth: 'staff' });
  }

  async function postOwnerEquityTransaction(payload) {
    return rpc('post_owner_equity_transaction', {
      p_restaurant_id: payload.restaurant_id,
      p_type: payload.type,
      p_amount: Number(payload.amount || 0),
      p_treasury_account_code: payload.treasury_account_code || '1110',
      p_tx_date: payload.tx_date || null,
      p_note: payload.note || '',
      p_idempotency_key: payload.idempotency_key || null,
      p_treasury_id: payload.treasury_id || null,
      p_payment_method_id: payload.payment_method_id || null
    }, { auth: 'staff' });
  }

  async function closeFiscalYearToRetainedEarnings(restaurantId, year) {
    return rpc('close_fiscal_year_to_retained_earnings', {
      p_restaurant_id: restaurantId,
      p_year: Number(year)
    }, { auth: 'staff' });
  }

  async function getJournalEntriesPaginated(restaurantId, opts) {
    return rpc('get_journal_entries_paginated', {
      p_restaurant_id: restaurantId,
      p_from_date: (opts && opts.fromDate) || null,
      p_to_date: (opts && opts.toDate) || null,
      p_entry_type: (opts && opts.entryType) || null,
      p_limit: Number((opts && opts.limit) || 50),
      p_offset: Number((opts && opts.offset) || 0)
    }, { auth: 'staff' });
  }

  async function fetchFiscalPeriods(restaurantId) {
    return select('fiscal_periods', {
      select: 'id,name,period_type,start_date,end_date,status,closed_at',
      restaurant_id: `eq.${restaurantId}`,
      order: 'start_date.desc',
      limit: '24'
    }, { auth: 'staff' });
  }

  async function closeFiscalPeriod(periodId, lockHard) {
    return rpc('close_fiscal_period', {
      p_period_id: periodId,
      p_lock: Boolean(lockHard)
    }, { auth: 'staff' });
  }

  // ---------------- S05 & S06 ACCOUNTING / ERP RPC WRAPPERS ----------------
  async function seedDefaultCoa(restaurantId) {
    return rpc('seed_default_coa', { p_restaurant_id: restaurantId }, { auth: 'staff' });
  }

  async function postOpeningBalances(payload) {
    return rpc('post_opening_balances', {
      p_restaurant_id: payload.restaurant_id,
      p_posting_date: payload.posting_date,
      p_cash_amount: Number(payload.cash_amount || 0),
      p_bank_amount: Number(payload.bank_amount || 0),
      p_inventory_lines: payload.inventory_lines || [],
      p_description: payload.description || 'قيد الأرصدة الافتتاحية وبضاعة أول المدة',
      p_idempotency_key: payload.idempotency_key || null,
      p_treasury_balances: payload.treasury_balances || [],
      p_extra_lines: payload.extra_lines || [],
      p_ppe_assets: payload.ppe_assets || []
    }, { auth: 'staff' });
  }

  async function postPurchaseInvoice(payload) {
    return rpc('post_purchase_invoice', {
      p_restaurant_id: payload.restaurant_id,
      p_supplier_id: payload.supplier_id,
      p_invoice_date: payload.invoice_date,
      p_payment_method: payload.payment_method || 'credit',
      p_lines: payload.lines || [],
      p_freight_cost: Number(payload.freight_cost || 0),
      p_discount_amount: Number(payload.discount_amount || 0),
      p_paid_now: Number(payload.paid_now || 0),
      p_supplier_invoice_no: payload.supplier_invoice_no || '',
      p_due_date: payload.due_date || null,
      p_notes: payload.notes || '',
      p_idempotency_key: payload.idempotency_key || null,
      p_currency_code: payload.currency_code || 'LYD',
      p_exchange_rate: Number(payload.exchange_rate || 1),
      p_payment_method_id: payload.payment_method_id || null,
      p_treasury_id: payload.treasury_id || null,
      p_payment_splits: payload.payment_splits || null,
      p_apply_advance_amount: Number(payload.apply_advance_amount || 0)
    }, { auth: 'staff' });
  }

  async function postPurchaseReturn(payload) {
    return rpc('post_purchase_return', {
      p_restaurant_id: payload.restaurant_id,
      p_supplier_id: payload.supplier_id,
      p_return_date: payload.return_date,
      p_refund_method: payload.refund_method || 'credit',
      p_lines: payload.lines || [],
      p_original_invoice_id: payload.original_invoice_id || null,
      p_reason: payload.reason || '',
      p_idempotency_key: payload.idempotency_key || null
    }, { auth: 'staff' });
  }

  async function recordSupplierPayment(payload) {
    return rpc('record_supplier_payment', {
      p_restaurant_id: payload.restaurant_id,
      p_supplier_id: payload.supplier_id,
      p_payment_date: payload.payment_date,
      p_payment_method: payload.payment_method || 'cash',
      p_amount: Number(payload.amount || 0),
      p_purchase_invoice_id: payload.purchase_invoice_id || null,
      p_reference_no: payload.reference_no || '',
      p_notes: payload.notes || '',
      p_idempotency_key: payload.idempotency_key || null,
      p_cash_discount: Number(payload.cash_discount || 0),
      p_payment_method_id: payload.payment_method_id || null,
      p_treasury_id: payload.treasury_id || null,
      p_payment_splits: payload.payment_splits || null
    }, { auth: 'staff' });
  }

  async function postOrderSaleAccounting(orderId, postingDate, collectionChannel, extraOpts) {
    const ext = extraOpts || {};
    return rpc('post_order_sale_accounting', {
      p_order_id: orderId,
      p_posting_date: postingDate || null,
      p_collection_channel: collectionChannel || null,
      p_payments: ext.payments || null,
      p_delivery_fee_mode: ext.delivery_fee_mode || null,
      p_courier_delivery_cost: ext.courier_delivery_cost != null ? Number(ext.courier_delivery_cost) : null,
      p_shift_id: ext.shift_id || null,
      p_ar_due_date: ext.ar_due_date || null
    }, { auth: 'staff' });
  }

  async function postReturnOrExchangeAccounting(payload) {
    return rpc('post_return_or_exchange_accounting', {
      p_order_item_id: payload.order_item_id,
      p_mode: payload.mode || 'return',
      p_qty: Number(payload.qty || 1),
      p_restock: payload.restock !== false,
      p_exchange_variant_id: payload.exchange_variant_id || null,
      p_refund_method: payload.refund_method || 'cash',
      p_reason: payload.reason || '',
      p_posting_date: payload.posting_date || null,
      p_idempotency_key: payload.idempotency_key || null,
      p_item_condition: payload.item_condition || (payload.restock === false ? 'damaged' : 'restockable'),
      p_refund_payment_method_id: payload.refund_payment_method_id || null,
      p_refund_treasury_id: payload.refund_treasury_id || null
    }, { auth: 'staff' });
  }

  async function settleCourierCodAccounting(payload) {
    return rpc('settle_courier_cod_accounting', {
      p_restaurant_id: payload.restaurant_id,
      p_courier_id: payload.courier_id,
      p_order_ids: payload.order_ids || [],
      p_payment_method: payload.payment_method || 'cash',
      p_settlement_date: payload.settlement_date || null,
      p_notes: payload.notes || '',
      p_idempotency_key: payload.idempotency_key || null,
      p_payment_method_id: payload.payment_method_id || null,
      p_treasury_id: payload.treasury_id || null,
      p_deduct_courier_payable: Boolean(payload.deduct_courier_payable)
    }, { auth: 'staff' });
  }

  async function postOperatingExpense(payload) {
    return rpc('post_operating_expense', {
      p_restaurant_id: payload.restaurant_id,
      p_category: payload.category || 'عام',
      p_amount: Number(payload.amount || 0),
      p_payment_method: payload.payment_method || 'cash',
      p_expense_date: payload.expense_date || null,
      p_account_system_key: payload.account_system_key || 'OPEX_GENERAL',
      p_note: payload.note || '',
      p_idempotency_key: payload.idempotency_key || null,
      p_payment_method_id: payload.payment_method_id || null,
      p_treasury_id: payload.treasury_id || null,
      p_is_accrued: Boolean(payload.is_accrued),
      p_expense_account_id: payload.expense_account_id || null,
      p_due_date: payload.due_date || null,
      p_vendor_name: payload.vendor_name || ''
    }, { auth: 'staff' });
  }

  async function postInventoryAdjustment(payload) {
    return rpc('post_inventory_adjustment', {
      p_restaurant_id: payload.restaurant_id,
      p_variant_id: payload.variant_id,
      p_counted_qty: Number(payload.counted_qty),
      p_adjustment_date: payload.adjustment_date || null,
      p_reason: payload.reason || '',
      p_idempotency_key: payload.idempotency_key || null
    }, { auth: 'staff' });
  }

  async function fetchSuppliers(restaurantId) {
    return select('suppliers', {
      select: 'id,code,name,phone,email,city,payment_terms_days,notes,is_active,created_at',
      restaurant_id: 'eq.' + restaurantId,
      order: 'name.asc',
      limit: 200
    }, { auth: 'staff' });
  }

  async function createSupplier(row) {
    return insert('suppliers', row, { auth: 'staff' });
  }

  async function fetchPurchaseInvoices(restaurantId) {
    return select('purchase_invoices', {
      select: 'id,invoice_number,supplier_id,supplier_invoice_no,invoice_date,due_date,status,payment_method,subtotal,freight_cost,discount_amount,total_amount,paid_amount,balance_due,currency_code,exchange_rate,foreign_total,notes,created_at',
      restaurant_id: 'eq.' + restaurantId,
      order: 'invoice_date.desc,created_at.desc',
      limit: 50
    }, { auth: 'staff' });
  }

  async function fetchStockMovements(restaurantId) {
    return select('stock_movements', {
      select: 'id,variant_id,movement_type,qty_delta,balance_after,unit_cost,total_cost,avg_cost_after,ref_order_id,note,created_at',
      restaurant_id: 'eq.' + restaurantId,
      order: 'created_at.desc',
      limit: 100
    }, { auth: 'staff' });
  }


  // --- S08 IFRS Financial Statements & Reconciliation RPCs (owner/manager only) ---
  async function fetchChartOfAccounts(restaurantId) {
    return select('chart_of_accounts', {
      select: 'id,code,name_ar,account_type,normal_balance,system_key,is_group',
      restaurant_id: 'eq.' + restaurantId,
      is_group: 'eq.false',
      order: 'code.asc',
      limit: 500
    }, { auth: 'staff' });
  }

  async function getTrialBalance(restaurantId, fromDate, toDate) {
    return rpc('get_trial_balance', {
      p_restaurant_id: restaurantId,
      p_from_date: fromDate || null,
      p_to_date: toDate || null
    }, { auth: 'staff' });
  }

  async function getGeneralLedger(restaurantId, accountCode, fromDate, toDate) {
    return rpc('get_general_ledger', {
      p_restaurant_id: restaurantId,
      p_account_code: accountCode,
      p_from_date: fromDate || null,
      p_to_date: toDate || null
    }, { auth: 'staff' });
  }

  async function getIncomeStatement(restaurantId, fromDate, toDate) {
    return rpc('get_income_statement', {
      p_restaurant_id: restaurantId,
      p_from_date: fromDate || null,
      p_to_date: toDate || null
    }, { auth: 'staff' });
  }

  async function getBalanceSheet(restaurantId, asOfDate) {
    return rpc('get_balance_sheet', {
      p_restaurant_id: restaurantId,
      p_as_of_date: asOfDate || null
    }, { auth: 'staff' });
  }

  async function getCashFlowStatement(restaurantId, fromDate, toDate) {
    return rpc('get_cash_flow_statement', {
      p_restaurant_id: restaurantId,
      p_from_date: fromDate || null,
      p_to_date: toDate || null
    }, { auth: 'staff' });
  }

  async function createDraftOrder(restaurantId, items, opts) {
    const o = opts || {};
    return rpc('create_draft_order', {
      p_restaurant_id: restaurantId,
      p_items: items || [],
      p_customer_name: o.customerName || null,
      p_customer_phone: o.customerPhone || null,
      p_order_type: o.orderType || 'store_delivery',
      p_payment_method: o.paymentMethod || 'cash',
      p_delivery_fee: o.deliveryFee != null ? Number(o.deliveryFee) : 0,
      p_discount_amount: o.discountAmount != null ? Number(o.discountAmount) : 0,
      p_general_notes: o.generalNotes || ''
    }, { auth: 'staff' });
  }

  // v8.5.1 F-14: owner-only cap on the order-level discount a cashier may give (% of subtotal)
  async function setCashierDiscountPolicy(restaurantId, maxDiscountPct) {
    return rpc('set_cashier_discount_policy', {
      p_restaurant_id: restaurantId,
      p_max_discount_pct: Number(maxDiscountPct)
    }, { auth: 'staff' });
  }

  async function deleteDraftOrder(orderId, reason) {
    return rpc('delete_draft_order', {
      p_order_id: orderId,
      p_reason: reason || 'حذف مسودة طلب غير معتمدة'
    }, { auth: 'staff' });
  }

  async function confirmDraftOrder(orderId) {
    return rpc('confirm_draft_order', {
      p_order_id: orderId
    }, { auth: 'staff' });
  }

  async function creditNoteFullOrder(orderId, opts) {
    const o = opts || {};
    return rpc('credit_note_full_order', {
      p_order_id: orderId,
      p_refund_method: o.refundMethod || 'cash',
      p_reason: o.reason || 'إشعار دائن كامل للفاتورة',
      p_posting_date: o.postingDate || null,
      p_idempotency_key: o.idempotencyKey || null,
      p_restock: o.restock !== undefined ? Boolean(o.restock) : true,
      p_item_condition: o.itemCondition || 'restockable',
      p_refund_payment_method_id: o.refundPaymentMethodId || null,
      p_refund_treasury_id: o.refundTreasuryId || null
    }, { auth: 'staff' });
  }

  async function getReconciliationReport(restaurantId, asOfDate) {
    return rpc('get_reconciliation_report', {
      p_restaurant_id: restaurantId,
      p_as_of_date: asOfDate || null
    }, { auth: 'staff' });
  }

  // ---------------- v8.0.0 DYNAMIC TREASURIES, IAS 2, POS SHIFTS, IAS 16 & RECONCILIATION ----------------
  async function seedDefaultTreasuriesAndPaymentMethods(restaurantId) {
    return rpc('seed_default_treasuries_and_payment_methods', {
      p_restaurant_id: restaurantId
    }, { auth: 'staff' });
  }

  async function fetchTreasuries(restaurantId) {
    return select('treasuries', {
      select: 'id,restaurant_id,code,name_ar,name_en,treasury_type,gl_account_id,is_default,is_active,created_at,updated_at',
      restaurant_id: `eq.${restaurantId}`,
      order: 'code.asc',
      limit: '100'
    }, { auth: 'staff' });
  }

  async function fetchPaymentMethods(restaurantId) {
    return select('payment_methods', {
      select: 'id,restaurant_id,code,name_ar,name_en,method_type,treasury_id,use_clearing_account,clearing_account_id,fee_percent,fee_min,fee_max,requires_reference,show_in_pos,show_in_storefront,show_in_purchases,show_in_expenses,show_in_settlements,sort_order,is_active,created_at,updated_at',
      restaurant_id: `eq.${restaurantId}`,
      order: 'sort_order.asc,code.asc',
      limit: '100'
    }, { auth: 'staff' });
  }

  async function fetchTreasuryTransfers(restaurantId) {
    return select('treasury_transfers', {
      select: 'id,transfer_number,transfer_date,from_treasury_id,to_treasury_id,amount,transfer_type,received_by_name,reference_no,notes,journal_entry_id,created_at',
      restaurant_id: `eq.${restaurantId}`,
      order: 'transfer_date.desc,created_at.desc',
      limit: '100'
    }, { auth: 'staff' });
  }

  async function fetchSupplierAdvances(restaurantId) {
    return select('supplier_advances', {
      select: 'id,advance_number,supplier_id,advance_date,payment_method,payment_method_id,treasury_id,amount,applied_amount,remaining_amount,status,reference_no,notes,created_at',
      restaurant_id: `eq.${restaurantId}`,
      order: 'advance_date.desc,created_at.desc',
      limit: '100'
    }, { auth: 'staff' });
  }

  async function fetchPurchaseLandedCosts(restaurantId) {
    return select('purchase_landed_costs', {
      select: 'id,landed_cost_number,purchase_invoice_id,cost_date,cost_category,allocation_method,vendor_supplier_id,payment_method,payment_method_id,treasury_id,total_cost,capitalized_total,cogs_expensed_total,paid_amount,balance_due,reference_no,notes,created_at',
      restaurant_id: `eq.${restaurantId}`,
      order: 'cost_date.desc,created_at.desc',
      limit: '100'
    }, { auth: 'staff' });
  }

  async function fetchCashierShifts(restaurantId) {
    return select('cashier_shifts', {
      select: 'id,shift_number,cashier_name,status,opening_float,expected_cash,counted_cash,variance,drawer_treasury_id,sweep_treasury_id,cash_sales_total,non_cash_sales_total,ar_cash_collections,cash_refunds_total,sweep_amount,closing_float_retained,notes,opened_at,closed_at',
      restaurant_id: `eq.${restaurantId}`,
      order: 'opened_at.desc',
      limit: '50'
    }, { auth: 'staff' });
  }

  async function fetchCustomerWallets(restaurantId) {
    return select('customer_wallets', {
      select: 'id,customer_phone,customer_name,balance,created_at,updated_at',
      restaurant_id: `eq.${restaurantId}`,
      order: 'updated_at.desc',
      limit: '100'
    }, { auth: 'staff' });
  }

  async function fetchFixedAssets(restaurantId) {
    return select('fixed_assets', {
      select: 'id,asset_code,name_ar,name_en,category,asset_gl_account_id,acquisition_date,in_service_date,acquisition_cost,salvage_value,useful_life_months,depreciation_method,accumulated_depreciation,net_book_value,status,disposal_date,disposal_proceeds,disposal_gain_loss,notes,created_at',
      restaurant_id: `eq.${restaurantId}`,
      order: 'acquisition_date.desc,created_at.desc',
      limit: '100'
    }, { auth: 'staff' });
  }

  async function fetchInventoryNrvWritedowns(restaurantId) {
    return select('inventory_nrv_writedowns', {
      select: 'id,writedown_number,writedown_date,variant_id,qty_on_hand,old_unit_cost,new_nrv_unit_cost,old_total_value,new_total_value,writedown_amount,reason,created_at',
      restaurant_id: `eq.${restaurantId}`,
      order: 'writedown_date.desc,created_at.desc',
      limit: '100'
    }, { auth: 'staff' });
  }

  async function upsertTreasury(payload) {
    return rpc('upsert_treasury', {
      p_restaurant_id: payload.restaurant_id,
      p_code: payload.code,
      p_name_ar: payload.name_ar,
      p_name_en: payload.name_en || '',
      p_treasury_type: payload.treasury_type || 'bank',
      p_gl_account_id: payload.gl_account_id || null,
      p_is_default: Boolean(payload.is_default),
      p_is_active: payload.is_active !== false,
      p_treasury_id: payload.treasury_id || null
    }, { auth: 'staff' });
  }

  async function upsertPaymentMethod(payload) {
    return rpc('upsert_payment_method', {
      p_restaurant_id: payload.restaurant_id,
      p_code: payload.code,
      p_name_ar: payload.name_ar,
      p_name_en: payload.name_en || '',
      p_method_type: payload.method_type || 'wallet',
      p_treasury_id: payload.treasury_id || null,
      p_use_clearing_account: Boolean(payload.use_clearing_account),
      p_clearing_account_id: payload.clearing_account_id || null,
      p_fee_percent: Number(payload.fee_percent || 0),
      p_fee_min: Number(payload.fee_min || 0),
      p_fee_max: payload.fee_max != null && payload.fee_max !== '' ? Number(payload.fee_max) : null,
      p_requires_reference: Boolean(payload.requires_reference),
      p_show_in_pos: payload.show_in_pos !== false,
      p_show_in_storefront: Boolean(payload.show_in_storefront),
      p_show_in_purchases: payload.show_in_purchases !== false,
      p_show_in_expenses: payload.show_in_expenses !== false,
      p_show_in_settlements: payload.show_in_settlements !== false,
      p_sort_order: Number(payload.sort_order || 100),
      p_is_active: payload.is_active !== false,
      p_payment_method_id: payload.payment_method_id || null
    }, { auth: 'staff' });
  }

  async function postTreasuryTransfer(payload) {
    return rpc('post_treasury_transfer', {
      p_restaurant_id: payload.restaurant_id,
      p_from_treasury_id: payload.from_treasury_id,
      p_to_treasury_id: payload.to_treasury_id,
      p_amount: Number(payload.amount || 0),
      p_transfer_date: payload.transfer_date || null,
      p_transfer_type: payload.transfer_type || 'internal_transfer',
      p_received_by_name: payload.received_by_name || '',
      p_reference_no: payload.reference_no || '',
      p_notes: payload.notes || '',
      p_idempotency_key: payload.idempotency_key || null
    }, { auth: 'staff' });
  }

  async function settleClearingAccount(payload) {
    return rpc('settle_clearing_account', {
      p_restaurant_id: payload.restaurant_id,
      p_clearing_account_id: payload.clearing_account_id,
      p_target_treasury_id: payload.target_treasury_id,
      p_amount: Number(payload.amount || 0),
      p_settlement_date: payload.settlement_date || null,
      p_reference_no: payload.reference_no || '',
      p_notes: payload.notes || '',
      p_idempotency_key: payload.idempotency_key || null
    }, { auth: 'staff' });
  }

  async function postPurchaseLandedCost(payload) {
    return rpc('post_purchase_landed_cost', {
      p_restaurant_id: payload.restaurant_id,
      p_purchase_invoice_id: payload.purchase_invoice_id,
      p_cost_date: payload.cost_date,
      p_total_cost: Number(payload.total_cost || 0),
      p_payment_method: payload.payment_method || 'cash',
      p_cost_category: payload.cost_category || 'freight',
      p_allocation_method: payload.allocation_method || 'value',
      p_vendor_supplier_id: payload.vendor_supplier_id || null,
      p_payment_method_id: payload.payment_method_id || null,
      p_treasury_id: payload.treasury_id || null,
      p_reference_no: payload.reference_no || '',
      p_notes: payload.notes || '',
      p_idempotency_key: payload.idempotency_key || null
    }, { auth: 'staff' });
  }

  async function recordSupplierAdvance(payload) {
    return rpc('record_supplier_advance', {
      p_restaurant_id: payload.restaurant_id,
      p_supplier_id: payload.supplier_id,
      p_advance_date: payload.advance_date,
      p_payment_method: payload.payment_method || 'cash',
      p_amount: Number(payload.amount || 0),
      p_payment_method_id: payload.payment_method_id || null,
      p_treasury_id: payload.treasury_id || null,
      p_reference_no: payload.reference_no || '',
      p_notes: payload.notes || '',
      p_idempotency_key: payload.idempotency_key || null
    }, { auth: 'staff' });
  }

  async function applySupplierAdvance(payload) {
    return rpc('apply_supplier_advance', {
      p_restaurant_id: payload.restaurant_id,
      p_supplier_advance_id: payload.supplier_advance_id,
      p_purchase_invoice_id: payload.purchase_invoice_id,
      p_amount: Number(payload.amount || 0),
      p_application_date: payload.application_date || null,
      p_notes: payload.notes || '',
      p_idempotency_key: payload.idempotency_key || null
    }, { auth: 'staff' });
  }

  async function recordCustomerArPayment(payload) {
    return rpc('record_customer_ar_payment', {
      p_restaurant_id: payload.restaurant_id,
      p_order_id: payload.order_id,
      p_amount: Number(payload.amount || 0),
      p_payment_method: payload.payment_method || 'cash',
      p_payment_date: payload.payment_date || null,
      p_payment_method_id: payload.payment_method_id || null,
      p_treasury_id: payload.treasury_id || null,
      p_shift_id: payload.shift_id || null,
      p_reference_no: payload.reference_no || '',
      p_notes: payload.notes || '',
      p_idempotency_key: payload.idempotency_key || null
    }, { auth: 'staff' });
  }

  async function getArAgingReport(restaurantId, asOfDate) {
    return rpc('get_ar_aging_report', {
      p_restaurant_id: restaurantId,
      p_as_of_date: asOfDate || null
    }, { auth: 'staff' });
  }

  async function openCashierShift(payload) {
    return rpc('open_cashier_shift', {
      p_restaurant_id: payload.restaurant_id,
      p_cashier_name: payload.cashier_name || '',
      p_opening_float: Number(payload.opening_float || 0),
      p_drawer_treasury_id: payload.drawer_treasury_id || null,
      p_notes: payload.notes || '',
      p_idempotency_key: payload.idempotency_key || null
    }, { auth: 'staff' });
  }

  async function closeCashierShift(payload) {
    return rpc('close_cashier_shift', {
      p_shift_id: payload.shift_id,
      p_counted_cash: Number(payload.counted_cash || 0),
      p_closing_float_retained: Number(payload.closing_float_retained || 0),
      p_sweep_treasury_id: payload.sweep_treasury_id || null,
      p_closing_date: payload.closing_date || null,
      p_received_by_name: payload.received_by_name || '',
      p_notes: payload.notes || '',
      p_idempotency_key: payload.idempotency_key || null
    }, { auth: 'staff' });
  }

  async function redeemOrRefundCustomerWallet(payload) {
    return rpc('redeem_or_refund_customer_wallet', {
      p_restaurant_id: payload.restaurant_id,
      p_customer_phone: payload.customer_phone,
      p_mode: payload.mode || 'cash_refund',
      p_amount: Number(payload.amount || 0),
      p_order_id: payload.order_id || null,
      p_payment_method: payload.payment_method || 'cash',
      p_payment_method_id: payload.payment_method_id || null,
      p_treasury_id: payload.treasury_id || null,
      p_tx_date: payload.tx_date || null,
      p_notes: payload.notes || '',
      p_idempotency_key: payload.idempotency_key || null
    }, { auth: 'staff' });
  }

  async function getCustomerWalletReconciliation(restaurantId, asOfDate) {
    return rpc('get_customer_wallet_reconciliation', {
      p_restaurant_id: restaurantId,
      p_as_of_date: asOfDate || null
    }, { auth: 'staff' });
  }

  async function postInventoryNrvWritedown(payload) {
    return rpc('post_inventory_nrv_writedown', {
      p_restaurant_id: payload.restaurant_id,
      p_variant_id: payload.variant_id,
      p_new_nrv_unit_cost: Number(payload.new_nrv_unit_cost || 0),
      p_writedown_date: payload.writedown_date || null,
      p_reason: payload.reason || '',
      p_idempotency_key: payload.idempotency_key || null
    }, { auth: 'staff' });
  }

  async function recordOperatingExpenseAccounting(payload) {
    return rpc('record_operating_expense_accounting', {
      p_restaurant_id: payload.restaurant_id,
      p_category: payload.category || 'عام',
      p_amount: Number(payload.amount || 0),
      p_payment_method: payload.payment_method || 'cash',
      p_expense_date: payload.expense_date || null,
      p_account_system_key: payload.account_system_key || 'OPEX_GENERAL',
      p_note: payload.note || '',
      p_idempotency_key: payload.idempotency_key || null,
      p_payment_method_id: payload.payment_method_id || null,
      p_treasury_id: payload.treasury_id || null,
      p_is_accrued: Boolean(payload.is_accrued),
      p_expense_account_id: payload.expense_account_id || null,
      p_due_date: payload.due_date || null,
      p_vendor_name: payload.vendor_name || ''
    }, { auth: 'staff' });
  }

  async function settleAccruedExpense(payload) {
    return rpc('settle_accrued_expense', {
      p_restaurant_id: payload.restaurant_id,
      p_expense_id: payload.expense_id,
      p_amount: Number(payload.amount || 0),
      p_payment_method: payload.payment_method || 'cash',
      p_payment_method_id: payload.payment_method_id || null,
      p_treasury_id: payload.treasury_id || null,
      p_settlement_date: payload.settlement_date || null,
      p_notes: payload.notes || '',
      p_idempotency_key: payload.idempotency_key || null
    }, { auth: 'staff' });
  }

  async function registerFixedAsset(payload) {
    return rpc('register_fixed_asset', {
      p_restaurant_id: payload.restaurant_id,
      p_name_ar: payload.name_ar,
      p_category: payload.category || 'equipment',
      p_acquisition_cost: Number(payload.acquisition_cost || 0),
      p_salvage_value: Number(payload.salvage_value || 0),
      p_useful_life_months: Number(payload.useful_life_months || 60),
      p_acquisition_date: payload.acquisition_date || null,
      p_payment_method: payload.payment_method || 'bank',
      p_payment_method_id: payload.payment_method_id || null,
      p_treasury_id: payload.treasury_id || null,
      p_supplier_id: payload.supplier_id || null,
      p_asset_gl_account_id: payload.asset_gl_account_id || null,
      p_name_en: payload.name_en || '',
      p_notes: payload.notes || '',
      p_idempotency_key: payload.idempotency_key || null
    }, { auth: 'staff' });
  }

  async function postMonthlyDepreciation(payload) {
    return rpc('post_monthly_depreciation', {
      p_restaurant_id: payload.restaurant_id,
      p_period_year: Number(payload.period_year),
      p_period_month: Number(payload.period_month),
      p_posting_date: payload.posting_date || null,
      p_asset_id: payload.asset_id || null,
      p_idempotency_key: payload.idempotency_key || null
    }, { auth: 'staff' });
  }

  async function disposeFixedAsset(payload) {
    return rpc('dispose_fixed_asset', {
      p_restaurant_id: payload.restaurant_id,
      p_fixed_asset_id: payload.fixed_asset_id,
      p_disposal_date: payload.disposal_date || null,
      p_proceeds: Number(payload.proceeds || 0),
      p_payment_method: payload.payment_method || 'cash',
      p_payment_method_id: payload.payment_method_id || null,
      p_treasury_id: payload.treasury_id || null,
      p_notes: payload.notes || '',
      p_idempotency_key: payload.idempotency_key || null
    }, { auth: 'staff' });
  }

  async function runExactReconciliationAudit(restaurantId, asOfDate) {
    return rpc('run_exact_reconciliation_audit', {
      p_restaurant_id: restaurantId,
      p_as_of_date: asOfDate || null
    }, { auth: 'staff' });
  }

  async function testConnection() {
    const cfg = getConfig();
    if (!cfg.url || !cfg.anonKey) {
      return { ok: false, error: 'أدخل رابط Supabase ومفتاح Anon أولاً' };
    }
    try {
      const rows = await select('restaurants', {
        select: 'id,name,slug',
        is_active: 'eq.true',
        limit: 1
      }, { auth: 'anon' });
      return {
        ok: true,
        restaurant: Array.isArray(rows) ? rows[0] || null : null
      };
    } catch (err) {
      return { ok: false, error: err.message || 'فشل الاتصال بـ Supabase' };
    }
  }

  async function createCourier(payload) {
    const res = await rpc('create_courier', {
      p_restaurant_id: payload.restaurant_id,
      p_full_name: payload.full_name,
      p_phone: payload.phone,
      p_pin: payload.pin,
      p_vehicle_type: payload.vehicle_type || 'bike'
    }, { auth: 'user' });
    if (res && res.ok === false) {
      throw new Error(res.error || 'تعذر إضافة المندوب');
    }
    return res;
  }

  async function assignCourier(orderId, courierId) {
    const res = await rpc('assign_courier', {
      p_order_id: orderId,
      p_courier_id: courierId
    }, { auth: 'user' });
    if (res && res.ok === false) {
      throw new Error(res.error || 'تعذر تعيين المندوب');
    }
    return res;
  }

  async function fetchStaffMembers(restaurantId) {
    return select('restaurant_staff', `restaurant_id=eq.${encodeURIComponent(restaurantId)}&select=id,user_id,display_name,email,role,is_active,created_at&order=created_at.desc&limit=100`, { auth: 'staff' });
  }

  async function addStaffMember(payload) {
    assertNoBase64Images(payload);
    const row = {
      restaurant_id: payload.restaurant_id,
      user_id: payload.user_id,
      display_name: String(payload.display_name || payload.full_name || '').trim(),
      email: String(payload.email || '').trim().toLowerCase(),
      role: payload.role || 'cashier',
      is_active: payload.is_active !== false
    };
    return insert('restaurant_staff', row, { auth: 'staff' });
  }

  async function toggleStaffActive(staffId, isActive) {
    return updateStaffRow('restaurant_staff', staffId, { is_active: Boolean(isActive) });
  }

  function subscribeNewOrders(restaurantId, onNewOrder) {
    const cfg = getConfig();
    if (!cfg.url || !cfg.anonKey || !restaurantId || typeof WebSocket === 'undefined') {
      return { close: function () {} };
    }
    let closed = false;
    let hbTimer = null;
    let tokenRefreshTimer = null;
    let reconnectTimer = null;
    let attempt = 0;
    let ws = null;
    let activeToken = null;
    const REALTIME_TOKEN_FALLBACK_REFRESH_MS = 45 * 60 * 1000; // Fallback when no session expiry is known
    const REALTIME_TOKEN_MIN_REFRESH_MS = 60 * 1000; // Floor to avoid tight refresh loops
    const REALTIME_TOKEN_REFRESH_LEAD_MS = 5 * 60 * 1000; // Refresh 5 minutes before JWT expiry
    const topic = `realtime:public:orders:restaurant_id=eq.${restaurantId}`;
    const wsBase = cfg.url.replace(/^https:/i, 'wss:').replace(/^http:/i, 'ws:').replace(/\/$/, '');
    const wsUrl = `${wsBase}/realtime/v1/websocket?apikey=${encodeURIComponent(cfg.anonKey)}&vsn=1.0.0`;
    let ref = 1;

    function clearTimers() {
      if (hbTimer) { clearInterval(hbTimer); hbTimer = null; }
      if (tokenRefreshTimer) { clearTimeout(tokenRefreshTimer); tokenRefreshTimer = null; }
      if (reconnectTimer) { clearTimeout(reconnectTimer); reconnectTimer = null; }
    }

    function getSessionExpiryMs(sess) {
      const rawExp = Number((sess && sess.expires_at) || 0);
      if (!Number.isFinite(rawExp) || rawExp <= 0) return 0;
      return rawExp < 1e12 ? rawExp * 1000 : rawExp;
    }

    function computeTokenRefreshDelayMs(sess) {
      const expiresAtMs = getSessionExpiryMs(sess);
      if (expiresAtMs > 0) {
        return Math.max(REALTIME_TOKEN_MIN_REFRESH_MS, expiresAtMs - Date.now() - REALTIME_TOKEN_REFRESH_LEAD_MS);
      }
      return REALTIME_TOKEN_FALLBACK_REFRESH_MS;
    }

    function scheduleReconnect() {
      if (closed || reconnectTimer) return;
      const delayMs = Math.min(30000, 1000 * Math.pow(2, attempt));
      attempt = Math.min(attempt + 1, 5);
      reconnectTimer = setTimeout(() => {
        reconnectTimer = null;
        if (closed) return;
        if (typeof navigator !== 'undefined' && navigator.onLine === false) {
          scheduleReconnect();
          return;
        }
        connect();
      }, delayMs);
    }

    async function resolveAccessToken(forceRefresh) {
      let sess = getSession();
      const expiresAtMs = getSessionExpiryMs(sess);
      const nearExpiry = expiresAtMs > 0 && (expiresAtMs - Date.now()) < REALTIME_TOKEN_REFRESH_LEAD_MS;
      if (forceRefresh || !sess || nearExpiry) {
        try {
          sess = await refreshSession();
        } catch (err) {
          if (typeof console !== 'undefined' && console.debug) {
            console.debug('[OrbitRealtime] Token refresh skipped:', err && err.message ? err.message : err);
          }
        }
      }
      return (sess && sess.access_token) || null;
    }

    async function pushFreshAccessToken() {
      if (closed || !ws || ws.readyState !== 1) return;
      const nextToken = await resolveAccessToken(true);
      if (closed || !ws || ws.readyState !== 1) return;
      if (!nextToken) {
        clearTimers();
        try { ws.close(); } catch (closeErr) {
          if (typeof console !== 'undefined' && console.debug) console.debug('[OrbitRealtime] Auth-lost close error:', closeErr);
        }
        return;
      }
      if (nextToken !== activeToken) {
        activeToken = nextToken;
        ws.send(JSON.stringify({
          topic,
          event: 'access_token',
          payload: { access_token: nextToken },
          ref: String(ref++)
        }));
      }
    }

    function scheduleTokenRefresh() {
      if (tokenRefreshTimer) {
        clearTimeout(tokenRefreshTimer);
        tokenRefreshTimer = null;
      }
      if (closed || !ws || ws.readyState !== 1) return;
      const sess = getSession() || getRawSession();
      const delayMs = computeTokenRefreshDelayMs(sess);
      tokenRefreshTimer = setTimeout(() => {
        tokenRefreshTimer = null;
        if (closed || !ws || ws.readyState !== 1) return;
        pushFreshAccessToken()
          .catch((err) => {
            if (typeof console !== 'undefined' && console.debug) {
              console.debug('[OrbitRealtime] Dynamic JWT refresh error:', err && err.message ? err.message : err);
            }
          })
          .finally(() => {
            if (!closed && ws && ws.readyState === 1) {
              scheduleTokenRefresh();
            }
          });
      }, delayMs);
    }

    async function connect() {
      if (closed) return;
      clearTimers();
      const accessToken = await resolveAccessToken(false);
      if (closed) return;
      if (!accessToken) {
        if (typeof console !== 'undefined' && console.warn) {
          console.warn('[OrbitRealtime] No valid staff access token; scheduling reconnect');
        }
        if (getRawSession()) {
          scheduleReconnect();
        }
        return;
      }
      try {
        ws = new WebSocket(wsUrl);
        ws.addEventListener('open', () => {
          if (closed) return;
          attempt = 0;
          activeToken = accessToken;
          const joinMsg = {
            topic,
            event: 'phx_join',
            payload: {
              config: {
                broadcast: { self: false },
                presence: { key: '' },
                postgres_changes: [{ event: 'INSERT', schema: 'public', table: 'orders', filter: `restaurant_id=eq.${restaurantId}` }]
              },
              access_token: accessToken
            },
            ref: String(ref++)
          };
          ws.send(JSON.stringify(joinMsg));
          hbTimer = setInterval(() => {
            if (ws && ws.readyState === 1) {
              ws.send(JSON.stringify({ topic: 'phoenix', event: 'heartbeat', payload: {}, ref: String(ref++) }));
            }
          }, 25000);
          scheduleTokenRefresh();
        });
        ws.addEventListener('message', (ev) => {
          try {
            const msg = JSON.parse(ev.data);
            if (msg && (
              msg.event === 'phx_error' ||
              msg.event === 'phx_close' ||
              (msg.event === 'phx_reply' && msg.payload && msg.payload.status === 'error')
            )) {
              if (typeof console !== 'undefined' && console.warn) {
                console.warn('[OrbitRealtime] Channel error/close received:', msg.event, msg.payload || '');
              }
              if (ws && ws.readyState < 2) {
                try { ws.close(); } catch (closeErr) {
                  if (typeof console !== 'undefined' && console.debug) console.debug('[OrbitRealtime] Error-close failed:', closeErr);
                }
              }
              return;
            }
            if (msg && msg.event === 'postgres_changes' && msg.payload && msg.payload.data) {
              if (typeof onNewOrder === 'function') onNewOrder(msg.payload.data.record || msg.payload.data);
            }
          } catch (frameErr) {
            if (typeof console !== 'undefined' && console.debug) {
              console.debug('[OrbitRealtime] Ignored malformed frame:', frameErr && frameErr.message ? frameErr.message : frameErr);
            }
          }
        });
        ws.addEventListener('close', () => {
          clearTimers();
          if (!closed) scheduleReconnect();
        });
        ws.addEventListener('error', () => {
          if (ws && ws.readyState < 2) {
            try { ws.close(); } catch (closeErr) {
              if (typeof console !== 'undefined' && console.debug) console.debug('[OrbitRealtime] Socket close error:', closeErr);
            }
          }
        });
      } catch (wsErr) {
        if (typeof console !== 'undefined' && console.debug) {
          console.debug('[OrbitRealtime] Connect error, scheduling backoff:', wsErr && wsErr.message ? wsErr.message : wsErr);
        }
        scheduleReconnect();
      }
    }

    connect();
    return {
      close: function () {
        closed = true;
        clearTimers();
        if (ws && ws.readyState < 2) {
          try { ws.close(); } catch (closeErr) {
            if (typeof console !== 'undefined' && console.debug) console.debug('[OrbitRealtime] Cleanup close error:', closeErr);
          }
        }
      }
    };
  }


  // ---------------- AI COPILOT EDGE FUNCTION (v7.8.0) ----------------
  const AI_PROVIDER_SETTINGS_PUBLIC_COLUMNS = [
    'restaurant_id', 'provider', 'model', 'key_last4', 'voice_mode', 'is_enabled', 'updated_at'
  ].join(',');

  async function invokeAiCopilot(payload, opts) {
    const body = Object.assign({}, payload || {});
    if (!body.restaurant_id) {
      const cfg = getConfig();
      if (cfg.restaurantId) body.restaurant_id = cfg.restaurantId;
    }
    const timeoutMs = Number(opts && opts.timeoutMs) > 0 ? Number(opts.timeoutMs) : 45000;
    return request('/functions/v1/ai-copilot', {
      method: 'POST',
      auth: 'user',
      timeoutMs,
      body
    });
  }

  async function fetchAiProviderSettings(restaurantId) {
    const rid = restaurantId || getConfig().restaurantId;
    if (!rid) return null;
    const rows = await select('ai_provider_settings', {
      select: AI_PROVIDER_SETTINGS_PUBLIC_COLUMNS,
      restaurant_id: `eq.${rid}`,
      limit: 1
    }, { auth: 'user' });
    return Array.isArray(rows) && rows.length ? rows[0] : null;
  }


  // =========================================================================
  // v8.2-P1: Meta CAPI (Confirmed-COD Only), Meta Catalog Feed & Campaigns
  // =========================================================================
  async function saveMetaCapiSettings(payload) {
    return rpc('save_meta_capi_settings', {
      p_restaurant_id: payload.restaurant_id,
      p_meta_pixel_id: payload.meta_pixel_id !== undefined ? payload.meta_pixel_id : null,
      p_capi_token: payload.capi_token !== undefined ? payload.capi_token : null,
      p_test_event_code: payload.test_event_code !== undefined ? payload.test_event_code : null,
      p_capi_enabled: payload.capi_enabled !== undefined ? Boolean(payload.capi_enabled) : null,
      p_catalog_feed_enabled: payload.catalog_feed_enabled !== undefined ? Boolean(payload.catalog_feed_enabled) : null,
      p_default_store_url: payload.default_store_url !== undefined ? payload.default_store_url : null
    }, { auth: 'staff' });
  }

  async function getMetaCapiSettings(restaurantId) {
    return rpc('get_meta_capi_settings', {
      p_restaurant_id: restaurantId
    }, { auth: 'staff' });
  }

  async function getMetaCapiOrderPayload(restaurantId, orderId) {
    return rpc('get_meta_capi_order_payload', {
      p_restaurant_id: restaurantId,
      p_order_id: orderId
    }, { auth: 'staff' });
  }

  async function recordMetaCapiDispatch(payload) {
    return rpc('record_meta_capi_dispatch', {
      p_restaurant_id: payload.restaurant_id,
      p_order_id: payload.order_id,
      p_event_id: payload.event_id,
      p_order_status: payload.order_status,
      p_value_lyd: Number(payload.value_lyd || 0),
      p_dispatch_status: payload.dispatch_status,
      p_http_status: payload.http_status != null ? Number(payload.http_status) : null,
      p_response_summary: payload.response_summary || {}
    }, { auth: 'staff' });
  }

  async function exportMetaOfflineConversionsCsv(restaurantId, dateFrom, dateTo, onlyDelivered) {
    return rpc('export_meta_offline_conversions_csv', {
      p_restaurant_id: restaurantId,
      p_date_from: dateFrom || null,
      p_date_to: dateTo || null,
      p_only_delivered: Boolean(onlyDelivered)
    }, { auth: 'staff' });
  }

  async function getMetaCatalogFeedRows(restaurantId, baseUrl) {
    return rpc('get_meta_catalog_feed_rows', {
      p_restaurant_id: restaurantId,
      p_base_url: baseUrl || ''
    }, { auth: 'anon' });
  }

  async function upsertMarketingCampaign(payload) {
    return rpc('upsert_marketing_campaign', {
      p_restaurant_id: payload.restaurant_id,
      p_code: payload.code,
      p_name: payload.name,
      p_utm_campaign: payload.utm_campaign || null,
      p_utm_source: payload.utm_source || 'facebook',
      p_utm_medium: payload.utm_medium || 'paid_social',
      p_auto_coupon_id: payload.auto_coupon_id || null,
      p_budget_limit_lyd: Number(payload.budget_limit_lyd || 0),
      p_ad_spend_lyd: Number(payload.ad_spend_lyd || 0),
      p_ad_spend_usd: Number(payload.ad_spend_usd || 0),
      p_fx_rate_lyd: Number(payload.fx_rate_lyd || 1),
      p_is_active: payload.is_active !== false,
      p_notes: payload.notes || null
    }, { auth: 'staff' });
  }

  async function resolveCampaignLanding(restaurantId, campaignCode) {
    return rpc('resolve_campaign_landing', {
      p_restaurant_id: restaurantId,
      p_campaign_code: campaignCode
    }, { auth: 'anon' });
  }

  async function recordProductFunnelEvent(restaurantId, productId, eventType) {
    return rpc('record_product_funnel_event', {
      p_restaurant_id: restaurantId,
      p_product_id: productId,
      p_event_type: eventType
    }, { auth: 'anon' });
  }

  async function getCampaignProfitabilityReport(restaurantId, dateFrom, dateTo) {
    return rpc('get_campaign_profitability_report', {
      p_restaurant_id: restaurantId,
      p_date_from: dateFrom || null,
      p_date_to: dateTo || null
    }, { auth: 'staff' });
  }

  async function getProductFunnel30d(restaurantId, days) {
    return rpc('get_product_funnel_30d', {
      p_restaurant_id: restaurantId,
      p_days: Number(days || 30)
    }, { auth: 'staff' });
  }

  async function dispatchMetaCapiEdge(restaurantId, orderId, forceResend) {
    const cfg = getConfig();
    const sess = getSession();
    if (!cfg || !cfg.url || !sess || !sess.access_token) {
      return { ok: false, error: 'غير متصل بالسحابة أو الجلسة منتهية' };
    }
    const base = String(cfg.url).replace(/\/+$/, '');
    const res = await fetch(`${base}/functions/v1/meta-capi-dispatch`, {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        apikey: cfg.anonKey,
        Authorization: `Bearer ${sess.access_token}`
      },
      body: JSON.stringify({
        restaurant_id: restaurantId,
        order_id: orderId,
        force_resend: Boolean(forceResend)
      })
    });
    const text = await res.text();
    try { return JSON.parse(text); } catch { return { ok: res.ok, raw: text }; }
  }

  async function dispatchMetaFunnelEvent(payload) {
    const cfg = getConfig();
    if (!cfg || !cfg.url || !payload || !payload.restaurantId || !payload.eventName) {
      return { ok: false, skipped: true };
    }
    const base = String(cfg.url).replace(/\/+$/, '');
    const eventId = String(payload.eventId || `${String(payload.eventName).toLowerCase()}_${Date.now()}_${Math.random().toString(36).slice(2, 8)}`);
    try {
      const res = await fetch(`${base}/functions/v1/meta-capi-dispatch`, {
        method: 'POST',
        keepalive: true,
        headers: {
          'Content-Type': 'application/json',
          apikey: cfg.anonKey
        },
        body: JSON.stringify({
          restaurant_id: payload.restaurantId,
          event_name: payload.eventName,
          event_id: eventId,
          value: Number(payload.value || 0),
          currency: payload.currency || 'LYD',
          content_ids: Array.isArray(payload.contentIds) ? payload.contentIds : [],
          content_name: payload.contentName || undefined,
          content_category: payload.contentCategory || undefined,
          num_items: payload.numItems || undefined,
          fbc: payload.fbc || undefined,
          fbp: payload.fbp || undefined,
          event_source_url: payload.eventSourceUrl || (typeof location !== 'undefined' ? location.href : undefined)
        })
      });
      const text = await res.text();
      try { return JSON.parse(text); } catch { return { ok: res.ok, event_id: eventId }; }
    } catch (_e) {
      return { ok: false, skipped: true, event_id: eventId };
    }
  }

  function getMetaCatalogFeedUrl(restaurantId, format, baseUrl) {
    const cfg = getConfig();
    if (!cfg || !cfg.url || !restaurantId) return '';
    const base = String(cfg.url).replace(/\/+$/, '');
    const qs = new URLSearchParams({
      restaurant_id: String(restaurantId),
      format: format === 'xml' ? 'xml' : 'csv'
    });
    if (baseUrl) qs.set('base_url', String(baseUrl));
    return `${base}/functions/v1/meta-catalog-feed?${qs.toString()}`;
  }

  // ============================================================================
  // v8.2-P2: RFM Customer Intelligence, Market Basket & SEO/GEO Readiness (048)
  // ============================================================================
  async function getCustomerRfmSegments(restaurantId, lookbackDays = 365, limit = 200) {
    return rpc('get_customer_rfm_segments', {
      p_restaurant_id: restaurantId,
      p_lookback_days: Number(lookbackDays || 365),
      p_limit: Number(limit || 200)
    }, { auth: true });
  }

  async function exportRfmMetaAudienceCsv(restaurantId, segment = 'all', lookbackDays = 365) {
    return rpc('export_rfm_meta_audience_csv', {
      p_restaurant_id: restaurantId,
      p_segment: String(segment || 'all'),
      p_lookback_days: Number(lookbackDays || 365)
    }, { auth: true });
  }

  async function getMarketBasketPairs(restaurantId, lookbackDays = 180, minCoOccurrences = 2, limit = 25) {
    return rpc('get_market_basket_pairs', {
      p_restaurant_id: restaurantId,
      p_lookback_days: Number(lookbackDays || 180),
      p_min_co_occurrences: Number(minCoOccurrences || 2),
      p_limit: Number(limit || 25)
    }, { auth: true });
  }

  async function upsertStorePoliciesAndSeo(payload) {
    const d = payload || {};
    return rpc('upsert_store_policies_and_seo', {
      p_restaurant_id: d.restaurant_id,
      p_store_tagline: d.store_tagline || null,
      p_meta_description: d.meta_description || null,
      p_store_city: d.store_city || null,
      p_canonical_url: d.canonical_url || null,
      p_whatsapp_public: d.whatsapp_public || null,
      p_delivery_policy: d.delivery_policy || null,
      p_return_exchange_policy: d.return_exchange_policy || null,
      p_privacy_policy: d.privacy_policy || null,
      p_payment_methods_summary: d.payment_methods_summary || null,
      p_llms_custom_notes: d.llms_custom_notes || null,
      p_llms_enabled: d.llms_enabled !== false,
      p_jsonld_enabled: d.jsonld_enabled !== false
    }, { auth: true });
  }

  async function getPublicStoreSeoAndPolicies(restaurantId) {
    return rpc('get_public_store_seo_and_policies', {
      p_restaurant_id: restaurantId
    }, { auth: false });
  }

  async function getLlmsTxtPayload(restaurantId, baseUrl = '') {
    return rpc('get_llms_txt_payload', {
      p_restaurant_id: restaurantId,
      p_base_url: String(baseUrl || '')
    }, { auth: false });
  }

  function getLlmsTxtUrl(restaurantId, baseUrl) {
    const cfg = getConfig();
    if (!cfg || !cfg.url || !restaurantId) return '';
    const base = String(cfg.url).replace(/\/+$/, '');
    const qs = new URLSearchParams({
      restaurant_id: String(restaurantId)
    });
    if (baseUrl) qs.set('base_url', String(baseUrl));
    return `${base}/functions/v1/llms-txt?${qs.toString()}`;
  }

  // ---------------- v8.4.0-P1: CATEGORIES, BRANDS & THEME SYNC ----------------
  async function upsertStoreCategory(restaurantId, payload) {
    const d = payload || {};
    assertNoBase64Images(d);
    const res = await rpc('upsert_store_category', {
      p_restaurant_id: restaurantId,
      p_category_id: d.id || null,
      p_parent_id: d.parent_id || null,
      p_name: d.name ? String(d.name).trim() : null,
      p_slug: d.slug ? String(d.slug).trim() : null,
      p_image_url: d.image_url || null,
      p_icon_key: d.icon_key || null,
      p_backdrop_key: d.backdrop_key || 'cream',
      p_show_in_nav: d.show_in_nav !== false,
      p_sort_order: Number(d.sort_order || 0),
      p_is_active: d.is_active !== false
    }, { auth: 'staff' });
    invalidateStorefrontCache();
    return res;
  }

  async function upsertStoreBrand(restaurantId, payload) {
    const d = payload || {};
    assertNoBase64Images(d);
    const res = await rpc('upsert_store_brand', {
      p_restaurant_id: restaurantId,
      p_brand_id: d.id || null,
      p_name: d.name ? String(d.name).trim() : null,
      p_slug: d.slug ? String(d.slug).trim() : null,
      p_logo_url: d.logo_url || null,
      p_description: d.description || null,
      p_is_own_brand: Boolean(d.is_own_brand),
      p_sort_order: Number(d.sort_order || 0),
      p_is_active: d.is_active !== false
    }, { auth: 'staff' });
    invalidateStorefrontCache();
    return res;
  }

  async function updateRestaurantThemeConfig(restaurantId, themeConfig) {
    const clean = themeConfig && typeof themeConfig === 'object' ? themeConfig : {};
    assertNoBase64Images(clean);
    const res = await update('restaurants', { theme_config: clean }, { id: `eq.${restaurantId}` }, { auth: 'staff' });
    invalidateStorefrontCache();
    return res;
  }


  // Phase 4 (AUD-03): Cloud Backup & Atomic Restore with SHA-256 + Auto Reconciliation
  async function exportRestaurantCloudBackup(restaurantId) {
    return rpc('export_restaurant_cloud_backup', { p_restaurant_id: restaurantId }, { auth: true });
  }

  async function restoreRestaurantCloudBackup(restaurantId, backupPayload, expectedSha256) {
    return rpc('restore_restaurant_cloud_backup', {
      p_restaurant_id: restaurantId,
      p_backup_payload: backupPayload,
      p_expected_sha256: expectedSha256 || null
    }, { auth: true });
  }

  async function listCloudBackupSnapshots(restaurantId, limit) {
    const lim = Math.max(1, Math.min(20, Number(limit) || 10));
    return select('cloud_backup_snapshots', {
      select: 'id,restaurant_id,schema_version,sha256_checksum,payload_bytes,record_counts,created_at',
      restaurant_id: `eq.${restaurantId}`,
      order: 'created_at.desc',
      limit: String(lim)
    }, { auth: true });
  }

  const OrbitSupabaseClient = {
    PUBLIC_VARIANT_COLUMNS,
    getConfig,
    saveConfig,
    isConfigured,
    getSession,
    clearSession,
    signInWithPassword,
    refreshSession,
    getUser,
    signOut,
    verifyStaffRole,
    select,
    insert,
    update,
    rpc,
    resolvePublicRestaurant,
    fetchStorefrontBundle,
    fetchLiveVariantStock,
    invalidateStorefrontCache,
    upsertStoreCategory,
    upsertStoreBrand,
    updateRestaurantThemeConfig,
    validatePromoCode,
    trackOrderPublic,
    getOpenTasksInbox,
    computeCodRiskScore,
    lookupCustomerByPhone,
    joinVariantWaitlist,
    listRestockedWaitlistMatches,
    markWaitlistEntryStatus,
    upsertAbandonedCart,
    markAbandonedCartStatus,
    listAbandonedCartsQueue,
    saveMetaCapiSettings,
    getMetaCapiSettings,
    getMetaCapiOrderPayload,
    recordMetaCapiDispatch,
    exportMetaOfflineConversionsCsv,
    getMetaCatalogFeedRows,
    upsertMarketingCampaign,
    resolveCampaignLanding,
    recordProductFunnelEvent,
    getCampaignProfitabilityReport,
    getProductFunnel30d,
    dispatchMetaCapiEdge,
    dispatchMetaFunnelEvent,
    getMetaCatalogFeedUrl,
    getCustomerRfmSegments,
    exportRfmMetaAudienceCsv,
    getMarketBasketPairs,
    upsertStorePoliciesAndSeo,
    getPublicStoreSeoAndPolicies,
    getLlmsTxtPayload,
    getLlmsTxtUrl,
    getGeneralLedgerPaginated,
    createOdooStoreOrder,
    setOrderStatus,
    syncProductVariants,
    safeDeleteOrArchiveVariant,
    fetchAdminOrders,
    fetchDailyExecutiveSummary,
    recordZReportClose,
    ADMIN_CORE_HYDRATION_KEYS,
    ADMIN_TAB_HYDRATION_KEYS,
    fetchAdminHydrationSlice,
    fetchAdminHydrationBundle,
    uploadProductImage,
    uploadStoreFont,
    deleteProductImage,
    insertStaffRow,
    updateStaffRow,
    deleteStaffRow,
    recordCustomerDepositAccounting,
    refundCustomerDepositAccounting,
    recordFailedDeliveryAccounting,
    reverseJournalEntry,
    seedLibyanBankAccounts,
    postOwnerEquityTransaction,
    closeFiscalYearToRetainedEarnings,
    getJournalEntriesPaginated,
    fetchFiscalPeriods,
    closeFiscalPeriod,
    seedDefaultCoa,
    postOpeningBalances,
    postPurchaseInvoice,
    postPurchaseReturn,
    recordSupplierPayment,
    postOrderSaleAccounting,
    postReturnOrExchangeAccounting,
    fetchCourierUnsettledOrders,
    settleCourierCodAccounting,
    postOperatingExpense,
    postInventoryAdjustment,
    fetchSuppliers,
    createSupplier,
    fetchPurchaseInvoices,
    fetchStockMovements,
    fetchChartOfAccounts,
    getTrialBalance,
    getGeneralLedger,
    getIncomeStatement,
    getBalanceSheet,
    getCashFlowStatement,
    createDraftOrder,
    setCashierDiscountPolicy,
    deleteDraftOrder,
    confirmDraftOrder,
    creditNoteFullOrder,
    getReconciliationReport,
    seedDefaultTreasuriesAndPaymentMethods,
    fetchTreasuries,
    fetchPaymentMethods,
    fetchTreasuryTransfers,
    fetchSupplierAdvances,
    fetchPurchaseLandedCosts,
    fetchCashierShifts,
    fetchCustomerWallets,
    fetchFixedAssets,
    fetchInventoryNrvWritedowns,
    upsertTreasury,
    upsertPaymentMethod,
    postTreasuryTransfer,
    settleClearingAccount,
    postPurchaseLandedCost,
    recordSupplierAdvance,
    applySupplierAdvance,
    recordCustomerArPayment,
    getArAgingReport,
    openCashierShift,
    closeCashierShift,
    redeemOrRefundCustomerWallet,
    getCustomerWalletReconciliation,
    postInventoryNrvWritedown,
    recordOperatingExpenseAccounting,
    settleAccruedExpense,
    registerFixedAsset,
    postMonthlyDepreciation,
    disposeFixedAsset,
    runExactReconciliationAudit,
    exportRestaurantCloudBackup,
    restoreRestaurantCloudBackup,
    listCloudBackupSnapshots,
    createCourier,
    assignCourier,
    fetchStaffMembers,
    addStaffMember,
    toggleStaffActive,
    subscribeNewOrders,
    testConnection,
    invokeAiCopilot,
    fetchAiProviderSettings
  };

  if (typeof module === 'object' && module.exports) {
    module.exports = OrbitSupabaseClient;
  } else {
    global.OrbitSupabaseClient = OrbitSupabaseClient;
  }
})(typeof window !== 'undefined' ? window : globalThis);
