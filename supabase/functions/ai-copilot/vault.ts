// ============================================================================
// Orbit Boutique Women — AI Copilot BYOK Vault (AES-256-GCM via Web Crypto)
// Encrypts/decrypts merchant LLM API keys using AI_VAULT_SECRET.
// Pure Web Crypto API — works identically in Deno Edge Functions & Node 18+.
// ============================================================================

const MIN_SECRET_LENGTH = 16;
const IV_LENGTH_BYTES = 12;

export interface EncryptedKeyPayload {
  encrypted_api_key: string;
  key_iv: string;
  key_last4: string;
}

export function bytesToBase64(bytes: Uint8Array): string {
  let binary = "";
  for (let i = 0; i < bytes.length; i++) {
    binary += String.fromCharCode(bytes[i]);
  }
  return btoa(binary);
}

export function base64ToBytes(b64: string): Uint8Array {
  const clean = String(b64 || "").trim();
  if (!clean) {
    throw new Error("VAULT_INVALID_BASE64: Empty base64 payload");
  }
  const binary = atob(clean);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) {
    bytes[i] = binary.charCodeAt(i);
  }
  return bytes;
}

export function resolveVaultSecret(explicitSecret?: string): string {
  let secret = explicitSecret;
  if (!secret) {
    const g = globalThis as unknown as {
      Deno?: { env?: { get?: (key: string) => string | undefined } };
      process?: { env?: Record<string, string | undefined> };
    };
    secret = g.Deno?.env?.get?.("AI_VAULT_SECRET") ?? g.process?.env?.AI_VAULT_SECRET;
  }
  const trimmed = String(secret || "").trim();
  if (trimmed.length < MIN_SECRET_LENGTH) {
    throw new Error(
      `VAULT_SECRET_MISSING: AI_VAULT_SECRET must be configured with at least ${MIN_SECRET_LENGTH} characters`
    );
  }
  return trimmed;
}

async function deriveAes256Key(secret: string, usages: KeyUsage[]): Promise<CryptoKey> {
  const enc = new TextEncoder();
  const keyMaterial = await globalThis.crypto.subtle.digest("SHA-256", enc.encode(secret));
  return globalThis.crypto.subtle.importKey(
    "raw",
    keyMaterial,
    { name: "AES-GCM", length: 256 },
    false,
    usages
  );
}

export function maskApiKeyLast4(rawKey: string): string {
  const clean = String(rawKey || "").trim();
  if (clean.length < 4) return "";
  return clean.slice(-4);
}

export async function encryptApiKey(
  plaintextKey: string,
  explicitSecret?: string
): Promise<EncryptedKeyPayload> {
  const cleanKey = String(plaintextKey || "").trim();
  if (cleanKey.length < 8) {
    throw new Error("VAULT_INVALID_API_KEY: API key is empty or too short");
  }

  const secret = resolveVaultSecret(explicitSecret);
  const cryptoKey = await deriveAes256Key(secret, ["encrypt"]);
  const iv = globalThis.crypto.getRandomValues(new Uint8Array(IV_LENGTH_BYTES));
  const encoded = new TextEncoder().encode(cleanKey);

  const cipherBuffer = await globalThis.crypto.subtle.encrypt(
    { name: "AES-GCM", iv },
    cryptoKey,
    encoded
  );

  return {
    encrypted_api_key: bytesToBase64(new Uint8Array(cipherBuffer)),
    key_iv: bytesToBase64(iv),
    key_last4: maskApiKeyLast4(cleanKey),
  };
}

export async function decryptApiKey(
  encryptedApiKey: string,
  keyIv: string,
  explicitSecret?: string
): Promise<string> {
  const secret = resolveVaultSecret(explicitSecret);
  const cryptoKey = await deriveAes256Key(secret, ["decrypt"]);
  const cipherBytes = base64ToBytes(encryptedApiKey);
  const ivBytes = base64ToBytes(keyIv);

  if (ivBytes.length !== IV_LENGTH_BYTES) {
    throw new Error("VAULT_INVALID_IV: AES-GCM IV must be 12 bytes");
  }

  try {
    const plainBuffer = await globalThis.crypto.subtle.decrypt(
      { name: "AES-GCM", iv: ivBytes },
      cryptoKey,
      cipherBytes
    );
    return new TextDecoder().decode(plainBuffer);
  } catch {
    throw new Error("VAULT_DECRYPT_FAILED: Unable to decrypt API key with current AI_VAULT_SECRET");
  }
}

export function redactSecrets(input: string, secrets: string[] = []): string {
  let out = String(input || "");
  for (const s of secrets) {
    if (s && s.length >= 6) {
      out = out.split(s).join("[REDACTED]");
    }
  }
  out = out.replace(/\b(sk-[A-Za-z0-9_-]{8,}|AIza[0-9A-Za-z_-]{12,}|sk-ant-[A-Za-z0-9_-]{8,})\b/g, "[REDACTED_KEY]");
  return out;
}
