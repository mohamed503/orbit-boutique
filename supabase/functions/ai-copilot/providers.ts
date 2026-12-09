// ============================================================================
// Orbit Boutique Women — Multi-Provider LLM Factory (Vercel AI SDK)
// Supports Google Gemini, OpenAI (ChatGPT), and Anthropic (Claude) — free or
// paid tiers — plus Whisper audio transcription for OpenAI voice mode.
// ============================================================================

import { base64ToBytes, redactSecrets } from "./vault.ts";

export type AiProvider = "gemini" | "openai" | "claude";
export type VoiceMode = "native_audio" | "whisper" | "browser_stt";

export const SUPPORTED_PROVIDERS: readonly AiProvider[] = ["gemini", "openai", "claude"] as const;
export const SUPPORTED_VOICE_MODES: readonly VoiceMode[] = ["native_audio", "whisper", "browser_stt"] as const;

export const DEFAULT_MODELS: Record<AiProvider, string> = {
  gemini: "gemini-2.5-flash",
  openai: "gpt-4o-mini",
  claude: "claude-3-5-sonnet-latest",
};

export const PROVIDER_PRESETS: Record<AiProvider, readonly string[]> = {
  gemini: ["gemini-2.5-flash", "gemini-2.5-pro", "gemini-2.0-flash"],
  openai: ["gpt-4o-mini", "gpt-4o", "gpt-4.1-mini"],
  claude: ["claude-3-5-sonnet-latest", "claude-3-5-haiku-latest", "claude-sonnet-4-20250514"],
};

export interface ProviderConfig {
  provider: AiProvider;
  model: string;
  apiKey: string;
}

export interface ProviderSdkFactories {
  createGoogleGenerativeAI?: (opts: { apiKey: string }) => (modelId: string) => unknown;
  createOpenAI?: (opts: { apiKey: string }) => (modelId: string) => unknown;
  createAnthropic?: (opts: { apiKey: string }) => (modelId: string) => unknown;
  generateText?: (opts: Record<string, unknown>) => Promise<{ text?: string }>;
}

const MODEL_NAME_REGEX = /^[A-Za-z0-9._:/-]{1,120}$/;

export function normalizeProviderConfig(input: {
  provider: string;
  model?: string | null;
  apiKey: string;
}): ProviderConfig {
  const provider = String(input.provider || "").trim().toLowerCase() as AiProvider;
  if (!SUPPORTED_PROVIDERS.includes(provider)) {
    throw new Error(`INVALID_PROVIDER: المزود (${input.provider}) غير مدعوم — اختر gemini أو openai أو claude`);
  }

  const rawModel = String(input.model || "").trim();
  const model = rawModel || DEFAULT_MODELS[provider];
  if (!MODEL_NAME_REGEX.test(model)) {
    throw new Error(`INVALID_MODEL: اسم النموذج (${model}) غير صالح`);
  }

  const apiKey = String(input.apiKey || "").trim();
  if (apiKey.length < 8) {
    throw new Error("INVALID_API_KEY: مفتاح API غير صالح أو فارغ");
  }

  return { provider, model, apiKey };
}

export function normalizeVoiceMode(mode?: string | null, provider?: AiProvider): VoiceMode {
  const cleaned = String(mode || "").trim().toLowerCase() as VoiceMode;
  if (SUPPORTED_VOICE_MODES.includes(cleaned)) {
    return cleaned;
  }
  if (provider === "gemini") return "native_audio";
  if (provider === "openai") return "whisper";
  return "browser_stt";
}

export async function createLanguageModel(
  rawConfig: { provider: string; model?: string | null; apiKey: string },
  factories?: ProviderSdkFactories
): Promise<{ provider: AiProvider; modelId: string; model: unknown }> {
  const cfg = normalizeProviderConfig(rawConfig);

  if (cfg.provider === "gemini") {
    const createGoogle =
      factories?.createGoogleGenerativeAI ??
      (await import("npm:@ai-sdk/google")).createGoogleGenerativeAI;
    const googleProvider = createGoogle({ apiKey: cfg.apiKey });
    return {
      provider: cfg.provider,
      modelId: cfg.model,
      model: googleProvider(cfg.model),
    };
  }

  if (cfg.provider === "openai") {
    const createOpenAI =
      factories?.createOpenAI ??
      (await import("npm:@ai-sdk/openai")).createOpenAI;
    const openaiProvider = createOpenAI({ apiKey: cfg.apiKey });
    return {
      provider: cfg.provider,
      modelId: cfg.model,
      model: openaiProvider(cfg.model),
    };
  }

  const createAnthropic =
    factories?.createAnthropic ??
    (await import("npm:@ai-sdk/anthropic")).createAnthropic;
  const anthropicProvider = createAnthropic({ apiKey: cfg.apiKey });
  return {
    provider: cfg.provider,
    modelId: cfg.model,
    model: anthropicProvider(cfg.model),
  };
}

export async function testProviderConnection(
  rawConfig: { provider: string; model?: string | null; apiKey: string },
  factories?: ProviderSdkFactories
): Promise<{
  ok: boolean;
  provider: AiProvider;
  model: string;
  latency_ms: number;
  preview?: string;
  error?: string;
}> {
  const started = Date.now();
  const cfg = normalizeProviderConfig(rawConfig);

  try {
    const { model } = await createLanguageModel(cfg, factories);
    const generateTextFn =
      factories?.generateText ??
      ((await import("npm:ai")).generateText as unknown as (
        opts: Record<string, unknown>
      ) => Promise<{ text?: string }>);

    const controller = new AbortController();
    const timeoutId = setTimeout(() => controller.abort(), 15_000);
    let res: { text?: string };
    try {
      res = await generateTextFn({
        model,
        prompt: "Reply with OK only.",
        maxTokens: 8,
        temperature: 0,
        abortSignal: controller.signal,
      });
    } finally {
      clearTimeout(timeoutId);
    }

    return {
      ok: true,
      provider: cfg.provider,
      model: cfg.model,
      latency_ms: Date.now() - started,
      preview: String(res?.text || "OK").trim().slice(0, 40),
    };
  } catch (err) {
    const message = err instanceof Error ? err.message : String(err);
    return {
      ok: false,
      provider: cfg.provider,
      model: cfg.model,
      latency_ms: Date.now() - started,
      error: redactSecrets(message, [cfg.apiKey]),
    };
  }
}

export async function transcribeAudioWithWhisper(
  audioBase64: string,
  mimeType: string,
  apiKey: string,
  fetchImpl: typeof fetch = fetch
): Promise<string> {
  const cleanKey = String(apiKey || "").trim();
  if (!cleanKey) {
    throw new Error("WHISPER_API_KEY_REQUIRED: مفتاح OpenAI مطلوب للتحويل الصوتي عبر Whisper");
  }

  const audioBytes = base64ToBytes(audioBase64);
  if (audioBytes.byteLength === 0 || audioBytes.byteLength > 10 * 1024 * 1024) {
    throw new Error("INVALID_AUDIO_SIZE: حجم الملف الصوتي غير صالح (الحد الأقصى 10MB)");
  }

  const safeMime = (mimeType || "audio/webm").split(";")[0].trim().toLowerCase();
  const ext = safeMime.includes("mp4") || safeMime.includes("m4a")
    ? "m4a"
    : safeMime.includes("ogg")
    ? "ogg"
    : safeMime.includes("wav")
    ? "wav"
    : safeMime.includes("mpeg") || safeMime.includes("mp3")
    ? "mp3"
    : "webm";

  const form = new FormData();
  form.append("file", new Blob([audioBytes], { type: safeMime }), `voice.${ext}`);
  form.append("model", "whisper-1");
  form.append("language", "ar");

  const controller = new AbortController();
  const timeoutId = setTimeout(() => controller.abort(), 18000);
  try {
    const resp = await fetchImpl("https://api.openai.com/v1/audio/transcriptions", {
      method: "POST",
      headers: {
        Authorization: `Bearer ${cleanKey}`,
      },
      body: form,
      signal: controller.signal,
    });
    if (!resp.ok) {
      const errText = await resp.text().catch(() => "");
      throw new Error(
        `WHISPER_HTTP_${resp.status}: ${redactSecrets(errText.slice(0, 200), [cleanKey])}`
      );
    }
    const data = (await resp.json()) as { text?: string };
    return String(data?.text || "").trim();
  } finally {
    clearTimeout(timeoutId);
  }
}

export interface ProviderModelItem {
  id: string;
  label: string;
}

export async function listProviderModels(
  rawConfig: { provider: string; apiKey: string },
  fetchImpl: typeof fetch = fetch
): Promise<{
  ok: boolean;
  provider: AiProvider;
  models: ProviderModelItem[];
  error?: string;
}> {
  const provider = String(rawConfig.provider || "").trim().toLowerCase() as AiProvider;
  if (!SUPPORTED_PROVIDERS.includes(provider)) {
    throw new Error(`INVALID_PROVIDER: المزود (${rawConfig.provider}) غير مدعوم — اختر gemini أو openai أو claude`);
  }
  const cleanKey = String(rawConfig.apiKey || "").trim();
  if (cleanKey.length < 8) {
    throw new Error("INVALID_API_KEY: مفتاح API غير صالح أو فارغ");
  }

  const controller = new AbortController();
  const timeoutId = setTimeout(() => controller.abort(), 15000);
  try {
    if (provider === "gemini") {
      const resp = await fetchImpl(
        "https://generativelanguage.googleapis.com/v1beta/models?pageSize=200",
        {
          method: "GET",
          headers: { "x-goog-api-key": cleanKey, Accept: "application/json" },
          signal: controller.signal,
        }
      );
      if (!resp.ok) {
        const errText = await resp.text().catch(() => "");
        throw new Error(`GEMINI_MODELS_HTTP_${resp.status}: ${redactSecrets(errText.slice(0, 200), [cleanKey])}`);
      }
      const data = (await resp.json()) as {
        models?: Array<{
          name?: string;
          displayName?: string;
          supportedGenerationMethods?: string[];
        }>;
      };
      const rawModels = Array.isArray(data?.models) ? data.models : [];
      const models: ProviderModelItem[] = rawModels
        .filter((m) => {
          const methods = Array.isArray(m.supportedGenerationMethods) ? m.supportedGenerationMethods : [];
          if (!methods.includes("generateContent")) return false;
          const id = String(m.name || "").replace(/^models\//, "").toLowerCase();
          if (!id) return false;
          return !/(embedding|aqa|imagen|veo|tts|robotics)/.test(id);
        })
        .map((m) => {
          const id = String(m.name || "").replace(/^models\//, "");
          const dn = String(m.displayName || "").trim();
          return { id, label: dn && dn !== id ? `${id} — ${dn}` : id };
        })
        .sort((a, b) => b.id.localeCompare(a.id));

      return { ok: true, provider, models };
    }

    if (provider === "openai") {
      const resp = await fetchImpl("https://api.openai.com/v1/models", {
        method: "GET",
        headers: { Authorization: `Bearer ${cleanKey}`, Accept: "application/json" },
        signal: controller.signal,
      });
      if (!resp.ok) {
        const errText = await resp.text().catch(() => "");
        throw new Error(`OPENAI_MODELS_HTTP_${resp.status}: ${redactSecrets(errText.slice(0, 200), [cleanKey])}`);
      }
      const data = (await resp.json()) as {
        data?: Array<{ id?: string; created?: number }>;
      };
      const rawModels = Array.isArray(data?.data) ? data.data : [];
      const models: ProviderModelItem[] = rawModels
        .filter((m) => {
          const id = String(m.id || "").toLowerCase();
          if (!id) return false;
          if (!/^(gpt-|o1|o3|o4|chatgpt-)/.test(id)) return false;
          return !/(embedding|whisper|tts|dall-e|moderation|realtime|transcribe|audio|image)/.test(id);
        })
        .sort((a, b) => (Number(b.created || 0) - Number(a.created || 0)) || String(a.id).localeCompare(String(b.id)))
        .map((m) => {
          const id = String(m.id || "");
          return { id, label: id };
        });

      return { ok: true, provider, models };
    }

    // Anthropic (Claude)
    const resp = await fetchImpl("https://api.anthropic.com/v1/models?limit=100", {
      method: "GET",
      headers: {
        "x-api-key": cleanKey,
        "anthropic-version": "2023-06-01",
        Accept: "application/json",
      },
      signal: controller.signal,
    });
    if (!resp.ok) {
      const errText = await resp.text().catch(() => "");
      throw new Error(`CLAUDE_MODELS_HTTP_${resp.status}: ${redactSecrets(errText.slice(0, 200), [cleanKey])}`);
    }
    const data = (await resp.json()) as {
      data?: Array<{ id?: string; display_name?: string }>;
    };
    const rawModels = Array.isArray(data?.data) ? data.data : [];
    const models: ProviderModelItem[] = rawModels
      .filter((m) => Boolean(m && m.id))
      .map((m) => {
        const id = String(m.id || "");
        const dn = String(m.display_name || "").trim();
        return { id, label: dn && dn !== id ? `${id} — ${dn}` : id };
      });

    return { ok: true, provider, models };
  } catch (err) {
    const message = err instanceof Error ? err.message : String(err);
    return {
      ok: false,
      provider,
      models: [],
      error: redactSecrets(message, [cleanKey]),
    };
  } finally {
    clearTimeout(timeoutId);
  }
}
