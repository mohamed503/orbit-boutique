/* ============================================================================
 * Orbit Boutique Women — AI Copilot Admin UI (v7.8.0 Phase 4)
 * 100% CSP-Compliant Vanilla JS | Zero Inline Handlers | Zero External CDNs
 * Arabic RTL Dark/Light Mode | Owner BYOK Settings | HITL Proposal Cards |
 * Custom Report Exporter (Formula-Injection Safe CSV) | Voice Mic (ar-LY)
 * ============================================================================ */
(function (global) {
  'use strict';

  const PROVIDER_META = {
    gemini: {
      label: 'Google Gemini',
      defaultModel: 'gemini-2.5-flash',
      defaultVoice: 'native_audio',
      presets: [
        { id: 'gemini-2.5-flash', label: 'gemini-2.5-flash (موصى به — مجاني/سريع)' },
        { id: 'gemini-2.5-pro', label: 'gemini-2.5-pro (تحليل متقدم)' },
        { id: 'gemini-2.0-flash', label: 'gemini-2.0-flash (اقتصادي)' }
      ]
    },
    openai: {
      label: 'OpenAI (ChatGPT)',
      defaultModel: 'gpt-4o-mini',
      defaultVoice: 'whisper',
      presets: [
        { id: 'gpt-4o-mini', label: 'gpt-4o-mini (سريع واقتصادي)' },
        { id: 'gpt-4o', label: 'gpt-4o (متقدم)' },
        { id: 'gpt-4.1-mini', label: 'gpt-4.1-mini (حديث)' }
      ]
    },
    claude: {
      label: 'Anthropic (Claude)',
      defaultModel: 'claude-3-5-sonnet-latest',
      defaultVoice: 'browser_stt',
      presets: [
        { id: 'claude-3-5-sonnet-latest', label: 'claude-3-5-sonnet-latest (متوازن)' },
        { id: 'claude-3-5-haiku-latest', label: 'claude-3-5-haiku-latest (سريع)' },
        { id: 'claude-sonnet-4-20250514', label: 'claude-sonnet-4-20250514 (متقدم)' }
      ]
    }
  };

  const VOICE_MODE_LABELS = {
    native_audio: 'صوت مباشر (Gemini)',
    whisper: 'Whisper (OpenAI)',
    browser_stt: 'المتصفح (عربي/ليبي)'
  };

  const QUICK_PROMPTS = [
    'ملخص مبيعات المتجر اليوم',
    'ما هي المنتجات قريبة النفاد حالياً؟',
    'أفضل 5 منتجات مبيعاً هذا الشهر',
    'عرض أرصدة الموردين المستحقة',
    'اقترح تصميم فاخر لمتجر عبايات بألوان داكنة',
    'ولّد برومبت بوستر سينمائي بأسلوب 21st.dev'
  ];

  // ---------------- PURE HELPERS (EXPORTED FOR UNIT TESTS) ----------------
  function canAccessCopilot(role) {
    const r = String(role || '').trim().toLowerCase();
    return r === 'owner' || r === 'manager';
  }

  function canManageAiSettings(role) {
    const r = String(role || '').trim().toLowerCase();
    return r === 'owner';
  }

  function escapeHtml(value) {
    return String(value == null ? '' : value)
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;')
      .replace(/'/g, '&#39;');
  }

  function formatLyd3(value) {
    const n = Number(value);
    if (!Number.isFinite(n)) return '0.000 د.ل';
    const fixed = (Math.round(n * 1000) / 1000).toFixed(3);
    return `${fixed} د.ل`;
  }

  function isLikelyMoneyColumn(colName) {
    const s = String(colName || '').toLowerCase();
    return /(amount|total|price|cost|lyd|debit|credit|balance|revenue|profit|cogs|expense|subtotal|discount|fee|paid|due|مبلغ|إجمالي|سعر|تكلفة|مدين|دائن|رصيد|ربح|مبيعات)/.test(s);
  }

  /**
   * Strict CSV formula-injection neutralization (OWASP / Excel / LibreOffice / Sheets):
   * Prefixes any cell starting with =, +, -, @, \t, or \r (including after leading spaces)
   * with a single quote (') so spreadsheet apps treat it strictly as literal text.
   */
  function sanitizeCsvCell(value) {
    if (value === null || value === undefined) return '';
    let str = typeof value === 'object' ? JSON.stringify(value) : String(value);
    if (/^[\s]*[=+\-@\t\r]/.test(str)) {
      str = "'" + str;
    }
    if (/[",\r\n]/.test(str) || str.startsWith("'")) {
      return '"' + str.replace(/"/g, '""') + '"';
    }
    return str;
  }

  function buildCsvContent(columns, rows) {
    const cols = Array.isArray(columns) ? columns : [];
    const dataRows = Array.isArray(rows) ? rows : [];
    const headerLine = cols.map((c) => {
      const label = (c && typeof c === 'object') ? (c.label || c.key || '') : c;
      return sanitizeCsvCell(label);
    }).join(',');

    const bodyLines = dataRows.map((row) => {
      if (Array.isArray(row)) {
        return row.map((cell) => sanitizeCsvCell(cell)).join(',');
      }
      return cols.map((c) => {
        const key = (c && typeof c === 'object') ? (c.key || c.label) : c;
        return sanitizeCsvCell(row ? row[key] : '');
      }).join(',');
    });

    return '\uFEFF' + [headerLine].concat(bodyLines).join('\r\n');
  }

  function formatCountdown(expiresAtIso, nowMs) {
    const exp = Date.parse(String(expiresAtIso || ''));
    if (!Number.isFinite(exp)) return { expired: false, text: '' };
    const diffSec = Math.floor((exp - (nowMs || Date.now())) / 1000);
    if (diffSec <= 0) return { expired: true, text: 'منتهي الصلاحية' };
    const mins = Math.floor(diffSec / 60);
    const secs = diffSec % 60;
    return {
      expired: false,
      text: `ينتهي خلال ${String(mins).padStart(2, '0')}:${String(secs).padStart(2, '0')}`
    };
  }

  // ---------------- RUNTIME STATE ----------------
  const state = {
    ctx: null,
    isOpen: false,
    isSending: false,
    settingsLoadedFor: null,
    liveModelsByProvider: {},
    lastFetchedModelSig: '',
    settings: {
      provider: 'gemini',
      model: 'gemini-2.5-flash',
      key_last4: '',
      voice_mode: 'native_audio',
      is_enabled: false,
      updated_at: null
    },
    messages: [],
    proposalsById: {},
    reportsById: {},
    reportSeq: 0,
    countdownTimer: null,
    // Voice recording state
    isRecording: false,
    mediaRecorder: null,
    mediaStream: null,
    audioChunks: [],
    recordTimeout: null,
    speechRec: null,
    drawerBound: false
  };

  function getGuard() {
    if (state.ctx && state.ctx.guard && typeof state.ctx.guard.withButtonLock === 'function') {
      return state.ctx.guard;
    }
    return {
      withButtonLock: async function (btn, fn) {
        if (btn && btn.disabled) return;
        if (btn) btn.disabled = true;
        try { return await fn(); } finally { if (btn) btn.disabled = false; }
      }
    };
  }

  function notify(msg, type) {
    if (state.ctx && typeof state.ctx.toast === 'function') {
      state.ctx.toast(msg, type || 'info');
    }
  }

  function getCurrentRole() {
    return (state.ctx && state.ctx.uiState && state.ctx.uiState.role) || '';
  }

  function isCloudReady() {
    if (!state.ctx) return false;
    const isCloud = typeof state.ctx.isCloudStaff === 'function' ? state.ctx.isCloudStaff() : false;
    const rid = state.ctx.uiState && state.ctx.uiState.restaurantId;
    const validUuid = typeof state.ctx.isUuid === 'function' ? state.ctx.isUuid(rid) : Boolean(rid);
    return Boolean(isCloud && validUuid && state.ctx.Supabase && typeof state.ctx.Supabase.invokeAiCopilot === 'function');
  }

  async function loadSettingsMetadata(force) {
    if (!isCloudReady()) return state.settings;
    const rid = state.ctx.uiState.restaurantId;
    if (!force && state.settingsLoadedFor === rid) return state.settings;
    try {
      const row = await state.ctx.Supabase.fetchAiProviderSettings(rid);
      if (row) {
        state.settings = {
          provider: PROVIDER_META[row.provider] ? row.provider : 'gemini',
          model: row.model || PROVIDER_META[row.provider || 'gemini'].defaultModel,
          key_last4: row.key_last4 || '',
          voice_mode: VOICE_MODE_LABELS[row.voice_mode] ? row.voice_mode : 'native_audio',
          is_enabled: Boolean(row.is_enabled),
          updated_at: row.updated_at || null
        };
      }
      state.settingsLoadedFor = rid;
      updateDrawerHeaderMeta();
    } catch (_) {
      // Non-fatal: settings may not be configured yet
    }
    return state.settings;
  }

  // ---------------- OWNER AI SETTINGS SECTION (SYSTEM TAB) ----------------
  function renderOwnerSettingsSection(role) {
    if (!canManageAiSettings(role)) return '';

    const s = state.settings;
    const pMeta = PROVIDER_META[s.provider] || PROVIDER_META.gemini;
    const presetIds = pMeta.presets.map((p) => p.id);
    const isCustomModel = Boolean(s.model && !presetIds.includes(s.model));
    const selectedPreset = isCustomModel ? '__custom__' : (s.model || pMeta.defaultModel);

    const providerOptions = Object.keys(PROVIDER_META).map((key) => {
      const selected = key === s.provider ? ' selected' : '';
      return `<option value="${escapeHtml(key)}"${selected}>${escapeHtml(PROVIDER_META[key].label)}</option>`;
    }).join('');

    const modelOptions = pMeta.presets.map((p) => {
      const selected = selectedPreset === p.id ? ' selected' : '';
      return `<option value="${escapeHtml(p.id)}"${selected}>${escapeHtml(p.label)}</option>`;
    }).join('') + `<option value="__custom__"${isCustomModel ? ' selected' : ''}>نموذج مخصص (Custom Model ID)...</option>`;

    const voiceOptions = Object.keys(VOICE_MODE_LABELS).map((vKey) => {
      const selected = vKey === s.voice_mode ? ' selected' : '';
      return `<option value="${escapeHtml(vKey)}"${selected}>${escapeHtml(VOICE_MODE_LABELS[vKey])}</option>`;
    }).join('');

    const keyBadge = s.key_last4
      ? `<span class="ai-key-badge ai-key-badge--set" id="aiKeyLast4Badge">مُعدّ مسبقاً: ••••${escapeHtml(s.key_last4)}</span>`
      : `<span class="ai-key-badge ai-key-badge--empty" id="aiKeyLast4Badge">غير مضبوط بعد</span>`;

    return `
      <div class="card ai-settings-card" id="ownerAiSettingsCard">
        <div class="card-head">
          <div>
            <h3>إعدادات مساعد المتجر الذكي (AI Copilot — BYOK)</h3>
            <p class="card-sub">حصري لمالك المتجر — يُشفّر مفتاح API داخل خزنة الخادم (AES-256-GCM) ولا يظهر في المتصفح مطلقاً.</p>
          </div>
          ${keyBadge}
        </div>

        <div class="form-grid" style="display:grid;grid-template-columns:repeat(auto-fit,minmax(220px,1fr));gap:12px;margin-top:12px;">
          <div class="field">
            <label class="field-label" for="aiProviderSelect">مزود الذكاء الاصطناعي</label>
            <select class="inp" id="aiProviderSelect">${providerOptions}</select>
          </div>

          <div class="field">
            <div style="display:flex;align-items:center;justify-content:space-between;gap:8px;margin-bottom:4px;">
              <label class="field-label" for="aiModelSelect" style="margin:0;">النموذج (Model)</label>
              <button type="button" class="btn-ghost btn-sm" id="aiRefreshModelsBtn" style="padding:2px 8px;font-size:.75rem;">تحديث النماذج</button>
            </div>
            <select class="inp" id="aiModelSelect">${modelOptions}</select>
            <small id="aiModelsSourceHint" style="display:block;margin-top:4px;font-size:.74rem;color:var(--muted,#94a3b8);">تُحدّث القائمة تلقائياً بجميع النماذج المتاحة لمفتاحك (مجانية أو مدفوعة) عند إدخال المفتاح أو حفظه.</small>
          </div>

          <div class="field" id="aiCustomModelField" style="${isCustomModel ? '' : 'display:none;'}">
            <label class="field-label" for="aiModelCustomInput">معرّف النموذج المخصص</label>
            <input class="inp mono" id="aiModelCustomInput" type="text" value="${escapeHtml(isCustomModel ? s.model : '')}" placeholder="مثال: gemini-2.5-flash" dir="ltr" />
          </div>

          <div class="field">
            <label class="field-label" for="aiVoiceModeSelect">وضع الإدخال الصوتي</label>
            <select class="inp" id="aiVoiceModeSelect">${voiceOptions}</select>
          </div>

          <div class="field" style="grid-column:1 / -1;">
            <label class="field-label" for="aiApiKeyInput">مفتاح API (اتركه فارغاً للإبقاء على المفتاح المشفّر الحالي)</label>
            <input class="inp mono" id="aiApiKeyInput" type="password" autocomplete="new-password" placeholder="أدخل مفتاح API الجديد هنا..." dir="ltr" />
          </div>
        </div>

        <div class="ai-settings-footer" style="display:flex;flex-wrap:wrap;align-items:center;justify-content:space-between;gap:12px;margin-top:14px;">
          <label class="ai-toggle-label" style="display:inline-flex;align-items:center;gap:8px;cursor:pointer;">
            <input id="aiEnabledToggle" type="checkbox"${s.is_enabled ? ' checked' : ''} />
            <span>تفعيل المساعد الذكي للمالك والمدير</span>
          </label>

          <div style="display:flex;flex-wrap:wrap;gap:8px;">
            <button type="button" class="btn-ghost" id="aiTestConnectionBtn">اختبار الاتصال</button>
            <button type="button" class="btn-accent" id="aiSaveSettingsBtn">حفظ الإعدادات</button>
          </div>
        </div>

        <div id="aiSettingsStatus" class="ai-settings-status" aria-live="polite" style="margin-top:10px;font-size:.85rem;"></div>
      </div>
    `;
  }

  function populateModelOptions(providerKey, preferredModel, liveModels) {
    const modelSel = document.getElementById('aiModelSelect');
    const customWrap = document.getElementById('aiCustomModelField');
    const customInp = document.getElementById('aiModelCustomInput');
    const hintEl = document.getElementById('aiModelsSourceHint');
    if (!modelSel) return;
    const pMeta = PROVIDER_META[providerKey] || PROVIDER_META.gemini;
    const list = (Array.isArray(liveModels) && liveModels.length)
      ? liveModels
      : (Array.isArray(state.liveModelsByProvider[providerKey]) && state.liveModelsByProvider[providerKey].length
        ? state.liveModelsByProvider[providerKey]
        : pMeta.presets);
    const isLive = list !== pMeta.presets;
    const listIds = list.map((p) => p.id);
    const targetModel = preferredModel || pMeta.defaultModel;
    const isCustom = Boolean(preferredModel && !listIds.includes(preferredModel));
    const selectedId = (!isCustom && listIds.includes(targetModel)) ? targetModel : (list[0] ? list[0].id : '');

    modelSel.innerHTML = list.map((p) => {
      const sel = (!isCustom && selectedId === p.id) ? ' selected' : '';
      return `<option value="${escapeHtml(p.id)}"${sel}>${escapeHtml(p.label || p.id)}</option>`;
    }).join('') + `<option value="__custom__"${isCustom ? ' selected' : ''}>نموذج مخصص (Custom Model ID)...</option>`;

    if (customWrap) customWrap.style.display = isCustom ? '' : 'none';
    if (customInp && isCustom) customInp.value = preferredModel;
    if (hintEl) {
      hintEl.textContent = isLive
        ? `تم جلب ${list.length} نموذج متاح مباشرة من API لمفتاحك (مجانية ومدفوعة).`
        : 'القائمة الافتراضية — أدخل مفتاح API أو اضغط «تحديث النماذج» لجلب كل النماذج المتاحة لمفتاحك تلقائياً.';
    }
  }

  async function fetchLiveModels(opts) {
    const silent = Boolean(opts && opts.silent);
    if (!isCloudReady()) return null;
    const vals = readSettingsFormValues();
    const provider = vals.provider;
    const typedKey = vals.api_key;
    const hasSavedForProvider = Boolean(state.settings.key_last4 && state.settings.provider === provider);
    if (!typedKey && !hasSavedForProvider) {
      if (!silent) {
        setSettingsStatus('أدخل مفتاح API لهذا المزود أولاً لجلب النماذج المتاحة تلقائياً.', 'info');
      }
      return null;
    }

    const sig = `${provider}:${typedKey ? typedKey.slice(-6) : 'saved'}`;
    if (silent && state.lastFetchedModelSig === sig && Array.isArray(state.liveModelsByProvider[provider]) && state.liveModelsByProvider[provider].length) {
      populateModelOptions(provider, vals.model, state.liveModelsByProvider[provider]);
      return state.liveModelsByProvider[provider];
    }

    const hintEl = document.getElementById('aiModelsSourceHint');
    if (hintEl) hintEl.textContent = 'جاري جلب النماذج المتاحة من API تلقائياً...';

    try {
      const payload = {
        action: 'list_models',
        restaurant_id: state.ctx.uiState.restaurantId,
        provider
      };
      if (typedKey) payload.api_key = typedKey;

      const res = await state.ctx.Supabase.invokeAiCopilot(payload, { timeoutMs: 25000 });
      if (res && res.ok && Array.isArray(res.models) && res.models.length) {
        state.liveModelsByProvider[provider] = res.models;
        state.lastFetchedModelSig = sig;
        populateModelOptions(provider, vals.model, res.models);
        if (!silent) {
          setSettingsStatus(`تم تحديث القائمة تلقائياً: ${res.models.length} نموذج متاح لحسابك.`, 'success');
        }
        return res.models;
      }
      if (!silent) {
        setSettingsStatus((res && res.error) || 'تعذر جلب النماذج — تم الإبقاء على القائمة الافتراضية.', 'error');
      }
      populateModelOptions(provider, vals.model);
      return null;
    } catch (err) {
      if (!silent) {
        setSettingsStatus(err.message || 'تعذر جلب النماذج من API — تم الإبقاء على القائمة الافتراضية.', 'error');
      }
      populateModelOptions(provider, vals.model);
      return null;
    }
  }

  function readSettingsFormValues() {
    const provider = (document.getElementById('aiProviderSelect')?.value || 'gemini').trim();
    const modelSelVal = (document.getElementById('aiModelSelect')?.value || '').trim();
    const customModelVal = (document.getElementById('aiModelCustomInput')?.value || '').trim();
    const pMeta = PROVIDER_META[provider] || PROVIDER_META.gemini;
    const model = modelSelVal === '__custom__'
      ? (customModelVal || pMeta.defaultModel)
      : (modelSelVal || pMeta.defaultModel);
    const voice_mode = (document.getElementById('aiVoiceModeSelect')?.value || pMeta.defaultVoice).trim();
    const api_key = (document.getElementById('aiApiKeyInput')?.value || '').trim();
    const is_enabled = Boolean(document.getElementById('aiEnabledToggle')?.checked);
    return { provider, model, voice_mode, api_key, is_enabled };
  }

  function setSettingsStatus(text, tone) {
    const el = document.getElementById('aiSettingsStatus');
    if (!el) return;
    el.textContent = text || '';
    el.className = 'ai-settings-status' + (tone ? ` ai-status--${tone}` : '');
  }

  function bindOwnerSettingsEvents() {
    if (!canManageAiSettings(getCurrentRole())) return;
    const card = document.getElementById('ownerAiSettingsCard');
    if (!card || card.dataset.bound === '1') return;
    card.dataset.bound = '1';

    const providerSel = document.getElementById('aiProviderSelect');
    const modelSel = document.getElementById('aiModelSelect');
    const voiceSel = document.getElementById('aiVoiceModeSelect');
    const customWrap = document.getElementById('aiCustomModelField');
    const saveBtn = document.getElementById('aiSaveSettingsBtn');
    const testBtn = document.getElementById('aiTestConnectionBtn');

    const refreshBtn = document.getElementById('aiRefreshModelsBtn');
    const keyInp = document.getElementById('aiApiKeyInput');

    if (providerSel) {
      providerSel.addEventListener('change', () => {
        const p = providerSel.value;
        const pMeta = PROVIDER_META[p] || PROVIDER_META.gemini;
        populateModelOptions(p, pMeta.defaultModel);
        if (voiceSel) voiceSel.value = pMeta.defaultVoice;
        fetchLiveModels({ silent: true });
      });
    }

    if (keyInp) {
      const onKeyReady = () => {
        const val = (keyInp.value || '').trim();
        if (val.length >= 12) {
          fetchLiveModels({ silent: false });
        }
      };
      keyInp.addEventListener('change', onKeyReady);
      keyInp.addEventListener('blur', onKeyReady);
    }

    if (refreshBtn) {
      refreshBtn.addEventListener('click', () => {
        getGuard().withButtonLock(refreshBtn, async () => {
          await fetchLiveModels({ silent: false });
        });
      });
    }

    if (modelSel && customWrap) {
      modelSel.addEventListener('change', () => {
        customWrap.style.display = modelSel.value === '__custom__' ? '' : 'none';
      });
    }

    if (saveBtn) {
      saveBtn.addEventListener('click', () => {
        getGuard().withButtonLock(saveBtn, async () => {
          if (!isCloudReady()) {
            setSettingsStatus('يجب الاتصال بالسحابة بحساب المالك لحفظ إعدادات الذكاء الاصطناعي.', 'error');
            return;
          }
          const vals = readSettingsFormValues();
          if (!vals.api_key && !state.settings.key_last4) {
            setSettingsStatus('يرجى إدخال مفتاح API قبل الحفظ لأول مرة.', 'error');
            return;
          }
          setSettingsStatus('جاري تشفير وحفظ الإعدادات...', 'info');
          try {
            const payload = {
              action: 'save_settings',
              restaurant_id: state.ctx.uiState.restaurantId,
              provider: vals.provider,
              model: vals.model,
              voice_mode: vals.voice_mode,
              is_enabled: vals.is_enabled
            };
            if (vals.api_key) payload.api_key = vals.api_key;

            const res = await state.ctx.Supabase.invokeAiCopilot(payload, { timeoutMs: 30000 });
            state.settings = {
              provider: res.provider || vals.provider,
              model: res.model || vals.model,
              key_last4: res.key_last4 || state.settings.key_last4,
              voice_mode: res.voice_mode || vals.voice_mode,
              is_enabled: res.is_enabled !== undefined ? Boolean(res.is_enabled) : vals.is_enabled,
              updated_at: new Date().toISOString()
            };
            const keyInput = document.getElementById('aiApiKeyInput');
            if (keyInput) keyInput.value = '';
            const badge = document.getElementById('aiKeyLast4Badge');
            if (badge && state.settings.key_last4) {
              badge.textContent = `مُعدّ مسبقاً: ••••${state.settings.key_last4}`;
              badge.className = 'ai-key-badge ai-key-badge--set';
            }
            updateDrawerHeaderMeta();
            setSettingsStatus(`تم حفظ الإعدادات بنجاح (${PROVIDER_META[state.settings.provider]?.label || state.settings.provider} — ${state.settings.model}).`, 'success');
            notify('تم حفظ إعدادات المساعد الذكي بنجاح', 'success');
          } catch (err) {
            setSettingsStatus(err.message || 'تعذر حفظ إعدادات المساعد الذكي', 'error');
            notify(err.message || 'فشل حفظ الإعدادات', 'error');
          }
        });
      });
    }

    if (testBtn) {
      testBtn.addEventListener('click', () => {
        getGuard().withButtonLock(testBtn, async () => {
          if (!isCloudReady()) {
            setSettingsStatus('يجب الاتصال بالسحابة بحساب المالك لاختبار الاتصال.', 'error');
            return;
          }
          const vals = readSettingsFormValues();
          setSettingsStatus('جاري اختبار الاتصال بمزود الذكاء الاصطناعي...', 'info');
          try {
            const payload = {
              action: 'test_connection',
              restaurant_id: state.ctx.uiState.restaurantId,
              provider: vals.provider,
              model: vals.model
            };
            if (vals.api_key) payload.api_key = vals.api_key;
            const res = await state.ctx.Supabase.invokeAiCopilot(payload, { timeoutMs: 30000 });
            if (res && res.ok) {
              setSettingsStatus(`الاتصال ناجح مع ${res.provider || vals.provider} (${res.model || vals.model}) — زمن الاستجابة: ${res.latency_ms || 0}ms`, 'success');
              notify('اختبار الاتصال بالذكاء الاصطناعي ناجح', 'success');
            } else {
              setSettingsStatus((res && res.error) || 'فشل اختبار الاتصال', 'error');
            }
          } catch (err) {
            setSettingsStatus(err.message || 'فشل اختبار الاتصال بمزود الذكاء الاصطناعي', 'error');
            notify(err.message || 'فشل اختبار الاتصال', 'error');
          }
        });
      });
    }

    // Refresh metadata from cloud asynchronously and sync inputs if not dirty
    loadSettingsMetadata(false).then((s) => {
      if (!document.getElementById('ownerAiSettingsCard')) return;
      if (providerSel && providerSel.value !== s.provider) {
        providerSel.value = s.provider;
        populateModelOptions(s.provider, s.model);
      }
      if (voiceSel && s.voice_mode) voiceSel.value = s.voice_mode;
      const en = document.getElementById('aiEnabledToggle');
      if (en) en.checked = Boolean(s.is_enabled);
      const badge = document.getElementById('aiKeyLast4Badge');
      if (badge && s.key_last4) {
        badge.textContent = `مُعدّ مسبقاً: ••••${s.key_last4}`;
        badge.className = 'ai-key-badge ai-key-badge--set';
        fetchLiveModels({ silent: true });
      }
    });
  }

  // ---------------- COPILOT DRAWER RENDERING ----------------
  function updateDrawerHeaderMeta() {
    const metaEl = document.getElementById('aiCopilotModelBadge');
    if (!metaEl) return;
    const pLabel = PROVIDER_META[state.settings.provider]?.label || state.settings.provider || 'Gemini';
    metaEl.textContent = `${pLabel} • ${state.settings.model || 'gemini-2.5-flash'}`;
  }

  function renderProposalPreviewTable(preview) {
    if (!preview || typeof preview !== 'object') return '';
    const blocks = [];

    // 1. Journal lines (debit/credit)
    const lines = Array.isArray(preview.lines) ? preview.lines : (Array.isArray(preview.journal_lines) ? preview.journal_lines : null);
    if (lines && lines.length) {
      const rowsHtml = lines.map((ln) => `
        <tr>
          <td>${escapeHtml(ln.account_code || ln.account_id || '')} ${escapeHtml(ln.account_name || ln.name || '')}</td>
          <td class="num">${formatLyd3(ln.debit || 0)}</td>
          <td class="num">${formatLyd3(ln.credit || 0)}</td>
        </tr>
      `).join('');
      blocks.push(`
        <div class="ai-preview-table-wrap">
          <table class="ai-preview-table">
            <thead><tr><th>الحساب</th><th>مدين</th><th>دائن</th></tr></thead>
            <tbody>${rowsHtml}</tbody>
          </table>
        </div>
      `);
    }

    // 2. Invoice / Inventory items
    const items = Array.isArray(preview.items) ? preview.items : null;
    if (items && items.length) {
      const rowsHtml = items.map((it) => {
        const qty = Number(it.quantity ?? it.qty ?? it.delta ?? 0);
        const unitCost = it.unit_cost ?? it.unit_price ?? it.price ?? null;
        const lineTotal = it.line_total ?? (unitCost !== null ? qty * Number(unitCost) : null);
        return `
          <tr>
            <td>${escapeHtml(it.name || it.variant_name || it.sku || it.product_name || 'صنف')}</td>
            <td class="num">${escapeHtml(qty)}</td>
            <td class="num">${unitCost !== null ? formatLyd3(unitCost) : '—'}</td>
            <td class="num">${lineTotal !== null ? formatLyd3(lineTotal) : '—'}</td>
          </tr>
        `;
      }).join('');
      blocks.push(`
        <div class="ai-preview-table-wrap">
          <table class="ai-preview-table">
            <thead><tr><th>الصنف</th><th>الكمية</th><th>السعر</th><th>الإجمالي</th></tr></thead>
            <tbody>${rowsHtml}</tbody>
          </table>
        </div>
      `);
    }

    // 3. Key-value summary fields
    const skipKeys = new Set(['lines', 'journal_lines', 'items', 'rpc', 'payload', 'args']);
    const kvPairs = Object.keys(preview).filter((k) => !skipKeys.has(k) && preview[k] !== null && preview[k] !== undefined && typeof preview[k] !== 'object');
    if (kvPairs.length) {
      const kvRows = kvPairs.map((k) => {
        const rawVal = preview[k];
        const formatted = (typeof rawVal === 'number' && isLikelyMoneyColumn(k)) ? formatLyd3(rawVal) : String(rawVal);
        return `<tr><th>${escapeHtml(k)}</th><td>${escapeHtml(formatted)}</td></tr>`;
      }).join('');
      blocks.push(`
        <div class="ai-preview-table-wrap">
          <table class="ai-preview-table ai-preview-table--kv">
            <tbody>${kvRows}</tbody>
          </table>
        </div>
      `);
    }

    return blocks.join('');
  }

  function renderProposalCardHtml(proposal) {
    const pid = String(proposal.proposal_id || '');
    const status = proposal.status || 'pending';
    const cd = formatCountdown(proposal.expires_at);
    const isPending = status === 'pending' && !cd.expired;

    let badgeHtml = `<span class="ai-proposal-badge ai-proposal-badge--pending">بانتظار الاعتماد</span>`;
    if (status === 'executed') {
      badgeHtml = `<span class="ai-proposal-badge ai-proposal-badge--executed">✓ تم التنفيذ</span>`;
    } else if (status === 'cancelled') {
      badgeHtml = `<span class="ai-proposal-badge ai-proposal-badge--cancelled">✕ تم الإلغاء</span>`;
    } else if (status === 'failed') {
      badgeHtml = `<span class="ai-proposal-badge ai-proposal-badge--failed">فشل التنفيذ</span>`;
    } else if (cd.expired) {
      badgeHtml = `<span class="ai-proposal-badge ai-proposal-badge--cancelled">منتهي الصلاحية</span>`;
    }

    const actionsHtml = status === 'pending' ? `
      <div class="ai-proposal-actions">
        <button type="button" class="btn-accent btn-sm" data-ai-exec-proposal="${escapeHtml(pid)}"${cd.expired ? ' disabled' : ''}>اعتماد وتنفيذ</button>
        <button type="button" class="btn-ghost btn-sm" data-ai-cancel-proposal="${escapeHtml(pid)}">إلغاء</button>
        <span class="ai-proposal-timer" data-ai-expires="${escapeHtml(proposal.expires_at || '')}">${escapeHtml(cd.text)}</span>
      </div>
    ` : (proposal.result_note ? `<div class="ai-proposal-result">${escapeHtml(proposal.result_note)}</div>` : '');

    return `
      <div class="ai-proposal-card ai-proposal-card--${escapeHtml(status)}" data-proposal-id="${escapeHtml(pid)}">
        <div class="ai-proposal-head">
          <strong>${escapeHtml(proposal.summary_ar || proposal.tool_name || 'مقترح عملية')}</strong>
          ${badgeHtml}
        </div>
        ${renderProposalPreviewTable(proposal.dry_run_preview)}
        ${actionsHtml}
      </div>
    `;
  }

  function renderReportCardHtml(reportObj) {
    const rid = reportObj._id;
    const title = reportObj.title || reportObj.report_title || 'تقرير مخصص';
    const rows = Array.isArray(reportObj.rows) ? reportObj.rows : [];
    let columns = Array.isArray(reportObj.columns) ? reportObj.columns : [];
    if (!columns.length && rows.length && typeof rows[0] === 'object' && !Array.isArray(rows[0])) {
      columns = Object.keys(rows[0]).map((k) => ({ key: k, label: k }));
    }

    const thHtml = columns.map((c) => {
      const label = (c && typeof c === 'object') ? (c.label || c.key) : c;
      return `<th>${escapeHtml(label)}</th>`;
    }).join('');

    const tbodyHtml = rows.length ? rows.map((row) => {
      const cells = columns.map((c, idx) => {
        const key = (c && typeof c === 'object') ? (c.key || c.label) : c;
        const val = Array.isArray(row) ? row[idx] : (row ? row[key] : '');
        const isMoney = (c && c.format === 'lyd') || (typeof val === 'number' && isLikelyMoneyColumn(key));
        const text = isMoney ? formatLyd3(val) : (val == null ? '' : String(val));
        return `<td class="${isMoney ? 'num' : ''}">${escapeHtml(text)}</td>`;
      }).join('');
      return `<tr>${cells}</tr>`;
    }).join('') : `<tr><td colspan="${Math.max(columns.length, 1)}" style="text-align:center;">لا توجد بيانات مطابقة</td></tr>`;

    return `
      <div class="ai-report-card" data-report-id="${escapeHtml(rid)}">
        <div class="ai-report-head">
          <div>
            <strong>${escapeHtml(title)}</strong>
            <span class="ai-report-count">${rows.length} صف</span>
          </div>
          <div class="ai-report-actions">
            <button type="button" class="btn-ghost btn-sm" data-ai-export-csv="${escapeHtml(rid)}">تصدير CSV</button>
            <button type="button" class="btn-ghost btn-sm" data-ai-print-report="${escapeHtml(rid)}">طباعة</button>
          </div>
        </div>
        <div class="ai-report-table-wrap">
          <table class="ai-report-table">
            <thead><tr>${thHtml}</tr></thead>
            <tbody>${tbodyHtml}</tbody>
          </table>
        </div>
      </div>
    `;
  }

  function renderMessages() {
    const container = document.getElementById('aiCopilotMessages');
    if (!container) return;

    if (!state.messages.length) {
      const chipsHtml = QUICK_PROMPTS.map((q) =>
        `<button type="button" class="ai-quick-chip" data-ai-quick="${escapeHtml(q)}">${escapeHtml(q)}</button>`
      ).join('');
      container.innerHTML = `
        <div class="ai-empty-state">
          <div class="ai-empty-title">مرحباً بك في مساعد المتجر الذكي</div>
          <p class="ai-empty-sub">اطرح سؤالك بالكتابة أو بالصوت حول مبيعات المتجر، المخزون، الموردين، القيود المحاسبية، أو اطلب إنشاء فاتورة أو تقرير مخصص.</p>
          <div class="ai-quick-chips">${chipsHtml}</div>
        </div>
      `;
      return;
    }

    container.innerHTML = state.messages.map((msg) => {
      const roleCls = msg.role === 'user' ? 'ai-msg--user' : 'ai-msg--assistant';
      const voiceBadge = msg.fromVoice ? `<span class="ai-voice-badge">إدخال صوتي</span>` : '';
      const textHtml = escapeHtml(msg.content || '').replace(/\n/g, '<br>');
      const proposalsHtml = Array.isArray(msg.proposalIds)
        ? msg.proposalIds.map((pid) => state.proposalsById[pid] ? renderProposalCardHtml(state.proposalsById[pid]) : '').join('')
        : '';
      const reportsHtml = Array.isArray(msg.reportIds)
        ? msg.reportIds.map((rid) => state.reportsById[rid] ? renderReportCardHtml(state.reportsById[rid]) : '').join('')
        : '';
      const metaLine = msg.meta ? `<div class="ai-msg-meta">${escapeHtml(msg.meta)}</div>` : '';

      return `
        <div class="ai-msg ${roleCls}">
          <div class="ai-msg-bubble">
            ${voiceBadge}
            <div class="ai-msg-text">${textHtml}</div>
            ${proposalsHtml}
            ${reportsHtml}
            ${metaLine}
          </div>
        </div>
      `;
    }).join('');

    container.scrollTop = container.scrollHeight;
  }

  function startCountdownTick() {
    if (state.countdownTimer) return;
    state.countdownTimer = setInterval(() => {
      const timers = document.querySelectorAll('[data-ai-expires]');
      if (!timers.length) return;
      const now = Date.now();
      timers.forEach((el) => {
        const exp = el.getAttribute('data-ai-expires');
        const cd = formatCountdown(exp, now);
        el.textContent = cd.text;
        if (cd.expired) {
          const card = el.closest('.ai-proposal-card');
          const execBtn = card ? card.querySelector('[data-ai-exec-proposal]') : null;
          if (execBtn) execBtn.disabled = true;
        }
      });
    }, 1000);
  }

  // ---------------- REPORT EXPORT & PRINT ----------------
  function exportReportCsv(reportId) {
    const rep = state.reportsById[reportId];
    if (!rep) return;
    const rows = Array.isArray(rep.rows) ? rep.rows : [];
    let columns = Array.isArray(rep.columns) ? rep.columns : [];
    if (!columns.length && rows.length && typeof rows[0] === 'object' && !Array.isArray(rows[0])) {
      columns = Object.keys(rows[0]).map((k) => ({ key: k, label: k }));
    }
    const csv = buildCsvContent(columns, rows);
    const blob = new Blob([csv], { type: 'text/csv;charset=utf-8;' });
    const url = URL.createObjectURL(blob);
    const a = document.createElement('a');
    a.href = url;
    const safeName = String(rep.title || 'orbit-report').replace(/[^\u0600-\u06FFa-zA-Z0-9_-]+/g, '_').slice(0, 50);
    a.download = `${safeName}_${new Date().toISOString().slice(0, 10)}.csv`;
    document.body.appendChild(a);
    a.click();
    document.body.removeChild(a);
    setTimeout(() => URL.revokeObjectURL(url), 1000);
    notify('تم تصدير التقرير بصيغة CSV بأمان', 'success');
  }

  function printReport(reportId) {
    const rep = state.reportsById[reportId];
    if (!rep) return;
    const win = window.open('', '_blank', 'width=920,height=680');
    if (!win) {
      notify('يرجى السماح بالنوافذ المنبثقة لطباعة التقرير', 'error');
      return;
    }
    const rows = Array.isArray(rep.rows) ? rep.rows : [];
    let columns = Array.isArray(rep.columns) ? rep.columns : [];
    if (!columns.length && rows.length && typeof rows[0] === 'object' && !Array.isArray(rows[0])) {
      columns = Object.keys(rows[0]).map((k) => ({ key: k, label: k }));
    }

    const doc = win.document;
    doc.open();
    doc.write(`<!doctype html><html lang="ar" dir="rtl"><head><meta charset="utf-8"><title>${escapeHtml(rep.title || 'تقرير المتجر')}</title><style>body{font-family:Tahoma,Arial,sans-serif;padding:24px;color:#111}h1{font-size:18px;margin:0 0 8px}p{font-size:12px;color:#555;margin:0 0 16px}table{width:100%;border-collapse:collapse;font-size:13px}th,td{border:1px solid #ccc;padding:6px 8px;text-align:right}th{background:#f3f4f6}.num{direction:ltr;text-align:left}</style></head><body><h1>${escapeHtml(rep.title || 'تقرير مخصص — Orbit Boutique Women')}</h1><p>تاريخ الطباعة: ${escapeHtml(new Date().toLocaleString('ar-LY'))}</p><table><thead><tr>${columns.map((c) => `<th>${escapeHtml((c && typeof c === 'object') ? (c.label || c.key) : c)}</th>`).join('')}</tr></thead><tbody>${rows.map((r) => `<tr>${columns.map((c, idx) => { const k = (c && typeof c === 'object') ? (c.key || c.label) : c; const v = Array.isArray(r) ? r[idx] : (r ? r[k] : ''); const m = (c && c.format === 'lyd') || (typeof v === 'number' && isLikelyMoneyColumn(k)); return `<td class="${m ? 'num' : ''}">${escapeHtml(m ? formatLyd3(v) : (v == null ? '' : String(v)))}</td>`; }).join('')}</tr>`).join('')}</tbody></table></body></html>`);
    doc.close();
    win.focus();
    win.print();
  }

  // ---------------- CHAT & PROPOSAL EXECUTION ----------------
  function buildConversationHistory() {
    return state.messages
      .filter((m) => (m.role === 'user' || m.role === 'assistant') && m.content)
      .slice(-12)
      .map((m) => ({ role: m.role, content: String(m.content) }));
  }

  async function sendChatRequest({ message, audioBase64, audioMimeType, fromVoice }) {
    if (!canAccessCopilot(getCurrentRole())) return;
    if (!isCloudReady()) {
      notify('المساعد الذكي يتطلب تسجيل الدخول السحابي بصفة المالك أو المدير', 'error');
      return;
    }
    const cleanMsg = String(message || '').trim();
    if (!cleanMsg && !audioBase64) return;

    const history = buildConversationHistory();
    state.messages.push({
      role: 'user',
      content: cleanMsg || 'رسالة صوتية...',
      fromVoice: Boolean(fromVoice)
    });
    renderMessages();

    const typingEl = document.getElementById('aiCopilotTyping');
    if (typingEl) typingEl.hidden = false;
    state.isSending = true;

    try {
      const payload = {
        action: 'chat',
        restaurant_id: state.ctx.uiState.restaurantId,
        message: cleanMsg,
        history
      };
      if (audioBase64) {
        payload.audio_base64 = audioBase64;
        payload.audio_mime_type = audioMimeType || 'audio/webm';
      }

      const res = await state.ctx.Supabase.invokeAiCopilot(payload, { timeoutMs: 45000 });

      // If voice transcript came back, update the user bubble text cleanly
      if (res && res.transcript && !cleanMsg) {
        const lastUser = state.messages[state.messages.length - 1];
        if (lastUser && lastUser.role === 'user') {
          lastUser.content = res.transcript;
        }
      }

      const proposalIds = [];
      if (res && Array.isArray(res.proposals)) {
        res.proposals.forEach((p) => {
          if (p && p.proposal_id) {
            state.proposalsById[p.proposal_id] = Object.assign({ status: 'pending' }, p);
            proposalIds.push(p.proposal_id);
          }
        });
      }

      const reportIds = [];
      if (res && Array.isArray(res.custom_reports)) {
        res.custom_reports.forEach((rep) => {
          if (rep && typeof rep === 'object') {
            const rid = `rep_${++state.reportSeq}`;
            state.reportsById[rid] = Object.assign({ _id: rid }, rep);
            reportIds.push(rid);
          }
        });
      }

      const metaParts = [];
      if (res && res.provider) metaParts.push(res.provider);
      if (res && res.model) metaParts.push(res.model);
      if (res && res.latency_ms) metaParts.push(`${res.latency_ms}ms`);

      state.messages.push({
        role: 'assistant',
        content: (res && res.reply) || 'تمت المعالجة.',
        proposalIds,
        reportIds,
        meta: metaParts.join(' • ')
      });
      renderMessages();
      startCountdownTick();
    } catch (err) {
      state.messages.push({
        role: 'assistant',
        content: `تعذر إكمال الطلب: ${err.message || 'خطأ غير متوقع'}`
      });
      renderMessages();
      notify(err.message || 'فشل التواصل مع المساعد الذكي', 'error');
    } finally {
      state.isSending = false;
      if (typingEl) typingEl.hidden = true;
    }
  }

  async function handleProposalAction(proposalId, actionType, btn) {
    const proposal = state.proposalsById[proposalId];
    if (!proposal || !isCloudReady()) return;

    await getGuard().withButtonLock(btn, async () => {
      try {
        const res = await state.ctx.Supabase.invokeAiCopilot({
          action: actionType === 'execute' ? 'execute_proposal' : 'cancel_proposal',
          restaurant_id: state.ctx.uiState.restaurantId,
          proposal_id: proposalId
        }, { timeoutMs: 45000 });

        if (actionType === 'execute') {
          proposal.status = (res && res.status) || 'executed';
          proposal.result_note = '✓ تم التنفيذ واعتماد العملية في النظام بنجاح.';
          renderMessages();
          notify('تم اعتماد وتنفيذ العملية بنجاح', 'success');
          if (typeof state.ctx.hydrateAdminFromCloud === 'function') {
            await state.ctx.hydrateAdminFromCloud();
          }
          if (typeof state.ctx.renderAll === 'function') {
            state.ctx.renderAll();
          }
        } else {
          proposal.status = 'cancelled';
          proposal.result_note = 'تم إلغاء المقترح دون أي تعديل على البيانات.';
          renderMessages();
          notify('تم إلغاء المقترح', 'info');
        }
      } catch (err) {
        if (actionType === 'execute') {
          proposal.status = 'failed';
          proposal.result_note = `تعذر التنفيذ: ${err.message || 'خطأ غير متوقع'}`;
          renderMessages();
        }
        notify(err.message || 'تعذر تحديث حالة المقترح', 'error');
      }
    });
  }

  // ---------------- VOICE RECORDING (MediaRecorder + ar-LY SpeechRecognition) ----------------
  function setMicUiState(recording, statusText) {
    state.isRecording = recording;
    const micBtn = document.getElementById('aiCopilotMicBtn');
    const voiceStatus = document.getElementById('aiCopilotVoiceStatus');
    if (micBtn) {
      micBtn.classList.toggle('is-recording', recording);
      micBtn.setAttribute('aria-pressed', recording ? 'true' : 'false');
      micBtn.title = recording ? 'إيقاف التسجيل الصوتي' : 'تحدث بالصوت (عربي/ليبي)';
    }
    if (voiceStatus) {
      voiceStatus.textContent = statusText || '';
      voiceStatus.hidden = !statusText;
    }
  }

  function stopVoiceCapture() {
    if (state.recordTimeout) {
      clearTimeout(state.recordTimeout);
      state.recordTimeout = null;
    }
    if (state.mediaRecorder && state.mediaRecorder.state !== 'inactive') {
      try { state.mediaRecorder.stop(); } catch (_) {}
    }
    if (state.mediaStream) {
      state.mediaStream.getTracks().forEach((t) => { try { t.stop(); } catch (_) {} });
      state.mediaStream = null;
    }
    if (state.speechRec) {
      try { state.speechRec.stop(); } catch (_) {}
      state.speechRec = null;
    }
    setMicUiState(false, '');
  }

  function blobToBase64(blob) {
    return new Promise((resolve, reject) => {
      const reader = new FileReader();
      reader.onloadend = () => {
        const res = String(reader.result || '');
        const idx = res.indexOf(',');
        resolve(idx >= 0 ? res.slice(idx + 1) : res);
      };
      reader.onerror = () => reject(new Error('تعذر قراءة التسجيل الصوتي'));
      reader.readAsDataURL(blob);
    });
  }

  async function toggleVoiceCapture() {
    if (state.isRecording) {
      stopVoiceCapture();
      return;
    }

    const mode = state.settings.voice_mode || 'native_audio';
    const SpeechRec = global.SpeechRecognition || global.webkitSpeechRecognition;
    const canMediaRecord = Boolean(
      typeof navigator !== 'undefined' &&
      navigator.mediaDevices &&
      typeof navigator.mediaDevices.getUserMedia === 'function' &&
      typeof global.MediaRecorder !== 'undefined'
    );

    // Path 1: Browser SpeechRecognition (ar-LY) when chosen or when MediaRecorder is unavailable
    if (mode === 'browser_stt' || (!canMediaRecord && SpeechRec)) {
      if (!SpeechRec) {
        notify('المتصفح لا يدعم التعرف الصوتي — يمكنك الكتابة مباشرة', 'error');
        return;
      }
      const rec = new SpeechRec();
      rec.lang = 'ar-LY';
      rec.interimResults = true;
      rec.continuous = false;
      state.speechRec = rec;
      setMicUiState(true, 'جاري الاستماع (عربي/ليبي)... يمكنك تعديل النص قبل الإرسال');

      rec.onresult = (event) => {
        let transcript = '';
        for (let i = 0; i < event.results.length; i++) {
          transcript += event.results[i][0].transcript;
        }
        const input = document.getElementById('aiCopilotInput');
        if (input) input.value = transcript.trim();
      };
      rec.onerror = (event) => {
        setMicUiState(false, '');
        state.speechRec = null;
        notify(`تعذر التعرف الصوتي (${event.error || 'خطأ'})`, 'error');
      };
      rec.onend = () => {
        setMicUiState(false, '');
        state.speechRec = null;
      };
      try {
        rec.start();
      } catch (err) {
        setMicUiState(false, '');
        notify(err.message || 'تعذر تشغيل الميكروفون', 'error');
      }
      return;
    }

    // Path 2: Native MediaRecorder capture for Gemini / Whisper
    if (!canMediaRecord) {
      notify('التسجيل الصوتي غير مدعوم في هذا المتصفح', 'error');
      return;
    }

    try {
      const stream = await navigator.mediaDevices.getUserMedia({ audio: true });
      state.mediaStream = stream;
      state.audioChunks = [];
      const mimeType = global.MediaRecorder.isTypeSupported && global.MediaRecorder.isTypeSupported('audio/webm;codecs=opus')
        ? 'audio/webm;codecs=opus'
        : 'audio/webm';
      const recorder = new global.MediaRecorder(stream, { mimeType });
      state.mediaRecorder = recorder;

      recorder.ondataavailable = (ev) => {
        if (ev.data && ev.data.size > 0) state.audioChunks.push(ev.data);
      };

      recorder.onstop = async () => {
        const chunks = state.audioChunks.slice();
        state.audioChunks = [];
        if (state.mediaStream) {
          state.mediaStream.getTracks().forEach((t) => { try { t.stop(); } catch (_) {} });
          state.mediaStream = null;
        }
        setMicUiState(false, '');
        if (!chunks.length) return;
        try {
          const blob = new Blob(chunks, { type: mimeType });
          const base64 = await blobToBase64(blob);
          const input = document.getElementById('aiCopilotInput');
          const typedMsg = input ? input.value.trim() : '';
          if (input) input.value = '';
          await sendChatRequest({
            message: typedMsg,
            audioBase64: base64,
            audioMimeType: mimeType.split(';')[0],
            fromVoice: true
          });
        } catch (err) {
          notify(err.message || 'فشل إرسال الرسالة الصوتية', 'error');
        }
      };

      recorder.start();
      setMicUiState(true, 'جاري التسجيل الصوتي... اضغط زر الميكروفون مجدداً للإرسال');
      state.recordTimeout = setTimeout(() => {
        if (state.isRecording) stopVoiceCapture();
      }, 60000);
    } catch (err) {
      setMicUiState(false, '');
      notify('تعذر الوصول إلى الميكروفون — يرجى السماح بالصلاحية من المتصفح', 'error');
    }
  }

  // ---------------- DRAWER MOUNT & LIFECYCLE ----------------
  function openDrawer() {
    if (!canAccessCopilot(getCurrentRole())) return;
    const drawer = document.getElementById('aiCopilotDrawer');
    if (!drawer) return;
    state.isOpen = true;
    drawer.hidden = false;
    drawer.classList.add('is-open');
    loadSettingsMetadata(false);
    renderMessages();
    const input = document.getElementById('aiCopilotInput');
    if (input) setTimeout(() => input.focus(), 60);
  }

  function closeDrawer() {
    stopVoiceCapture();
    const drawer = document.getElementById('aiCopilotDrawer');
    state.isOpen = false;
    if (drawer) {
      drawer.classList.remove('is-open');
      drawer.hidden = true;
    }
  }

  function bindDrawerOnce() {
    if (state.drawerBound) return;
    const toggleBtn = document.getElementById('aiCopilotToggleBtn');
    const drawer = document.getElementById('aiCopilotDrawer');
    if (!toggleBtn || !drawer) return;
    state.drawerBound = true;

    toggleBtn.addEventListener('click', () => {
      if (!canAccessCopilot(getCurrentRole())) return;
      if (state.isOpen) closeDrawer();
      else openDrawer();
    });

    const closeBtn = document.getElementById('aiCopilotCloseBtn');
    if (closeBtn) closeBtn.addEventListener('click', closeDrawer);

    const backdrop = document.getElementById('aiCopilotBackdrop');
    if (backdrop) backdrop.addEventListener('click', closeDrawer);

    const clearBtn = document.getElementById('aiCopilotClearBtn');
    if (clearBtn) {
      clearBtn.addEventListener('click', () => {
        state.messages = [];
        renderMessages();
      });
    }

    const sendBtn = document.getElementById('aiCopilotSendBtn');
    const input = document.getElementById('aiCopilotInput');
    const triggerSend = () => {
      if (!input || state.isSending) return;
      const text = input.value.trim();
      if (!text) return;
      input.value = '';
      getGuard().withButtonLock(sendBtn, () => sendChatRequest({ message: text, fromVoice: false }));
    };

    if (sendBtn) sendBtn.addEventListener('click', triggerSend);
    if (input) {
      input.addEventListener('keydown', (ev) => {
        if (ev.key === 'Enter' && !ev.shiftKey) {
          ev.preventDefault();
          triggerSend();
        }
      });
    }

    const micBtn = document.getElementById('aiCopilotMicBtn');
    if (micBtn) micBtn.addEventListener('click', () => toggleVoiceCapture());

    // Delegated click handler inside messages container (zero inline onclick)
    const msgWrap = document.getElementById('aiCopilotMessages');
    if (msgWrap) {
      msgWrap.addEventListener('click', (ev) => {
        const target = ev.target && ev.target.closest ? ev.target.closest('button') : null;
        if (!target) return;

        const quickText = target.getAttribute('data-ai-quick');
        if (quickText) {
          if (input) input.value = quickText;
          triggerSend();
          return;
        }

        const execPid = target.getAttribute('data-ai-exec-proposal');
        if (execPid) {
          handleProposalAction(execPid, 'execute', target);
          return;
        }

        const cancelPid = target.getAttribute('data-ai-cancel-proposal');
        if (cancelPid) {
          handleProposalAction(cancelPid, 'cancel', target);
          return;
        }

        const csvRid = target.getAttribute('data-ai-export-csv');
        if (csvRid) {
          exportReportCsv(csvRid);
          return;
        }

        const printRid = target.getAttribute('data-ai-print-report');
        if (printRid) {
          printReport(printRid);
        }
      });
    }
  }

  function syncUi(ctx) {
    state.ctx = ctx;
    const role = getCurrentRole();
    const allowed = canAccessCopilot(role);

    const toggleBtn = document.getElementById('aiCopilotToggleBtn');
    if (toggleBtn) {
      toggleBtn.hidden = !allowed;
      toggleBtn.style.display = allowed ? '' : 'none';
    }

    if (!allowed) {
      closeDrawer();
      return;
    }

    bindDrawerOnce();
    if (ctx && ctx.uiState && ctx.uiState.tab === 'system' && canManageAiSettings(role)) {
      bindOwnerSettingsEvents();
    }
  }

  const OrbitAdminAiCopilot = {
    PROVIDER_META,
    VOICE_MODE_LABELS,
    canAccessCopilot,
    canManageAiSettings,
    escapeHtml,
    formatLyd3,
    sanitizeCsvCell,
    buildCsvContent,
    formatCountdown,
    renderOwnerSettingsSection,
    bindOwnerSettingsEvents,
    syncUi,
    openDrawer,
    closeDrawer
  };

  if (typeof module === 'object' && module.exports) {
    module.exports = OrbitAdminAiCopilot;
  } else {
    global.OrbitAdminAiCopilot = OrbitAdminAiCopilot;
  }
})(typeof window !== 'undefined' ? window : globalThis);
