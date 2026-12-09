# Orbit Boutique Women — `ai-copilot` Edge Function (`v7.8.0`)

Multi-Provider Hybrid AI Copilot powered by **Vercel AI SDK** (`Gemini`, `OpenAI`, `Claude`) with BYOK server-side `AES-256-GCM` encryption, strict RBAC (`owner` / `manager` only), native audio / Whisper voice support, and tenant-isolated custom SQL analytics via `public.run_ai_readonly_report`.

## 1. Required Supabase Secrets

Generate a strong 64-character random secret for `AI_VAULT_SECRET` and configure it in Supabase (never commit it to Git):

```bash
# Example using OpenSSL:
openssl rand -hex 32

# Set secrets on your Supabase project:
supabase secrets set AI_VAULT_SECRET="<your-64-hex-secret>"

# Optional: restrict CORS origins in production (comma-separated)
supabase secrets set ALLOWED_ORIGINS="https://your-store.pages.dev"
```

> `SUPABASE_URL`, `SUPABASE_ANON_KEY`, and `SUPABASE_SERVICE_ROLE_KEY` are injected automatically by Supabase Edge Runtime.

## 2. Deploy the Function

```bash
supabase functions deploy ai-copilot
```

> Verify that migration `039_v78_ai_copilot_foundation.sql` has been applied to your Supabase PostgreSQL 15 database before deploying.

## 3. Supported Actions (`POST /functions/v1/ai-copilot`)

All requests require `Authorization: Bearer <staff_jwt>`.

| Action | Allowed Roles | Description |
| :--- | :--- | :--- |
| `save_settings` | `owner` ONLY | Encrypts the merchant's LLM API key with `AES-256-GCM` (`AI_VAULT_SECRET`), stores `key_last4`, and saves provider/model/voice settings to `public.ai_provider_settings`. |
| `test_connection` | `owner` ONLY | Runs a lightweight 1-token (`maxTokens: 8`) connectivity check against the selected provider and model. |
| `chat` | `owner`, `manager` | Runs a multi-step tool-calling loop (`maxSteps: 6`) over all 6 IFRS financial report RPCs, 6 ERP search tools, and `run_custom_report` (`public.run_ai_readonly_report`). Supports text, Gemini native audio (`audio_base64`), and OpenAI Whisper transcription. |

## 4. Security Invariants

- `anon`, `cashier`, and `kitchen` callers are rejected with `401`/`403` at both the Edge Function and PostgreSQL layers.
- `encrypted_api_key` and `key_iv` are never readable by `anon` or `authenticated` roles (column-level `REVOKE`/`GRANT`) and are redacted from all logs and error messages.
- Every read and custom-report tool executes using the caller's own Supabase JWT so PostgreSQL RLS and `has_restaurant_role` checks remain the authoritative guard.
- Every interaction is recorded in `public.ai_action_logs` (protected by `IMMUTABLE_AI_LOG` trigger).
