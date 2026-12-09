# تأمين إشعارات تليجرام الخلفية (Server-Side Database Webhook)

تعمل إشعارات الطلبات الجديدة **100% من جهة الخادم** دون أي استدعاء أو مفتاح أو أثر في متصفح الزبون (`index.html`).

## 1. ضبط الأسرار في Supabase Secrets
```bash
supabase secrets set \
  TELEGRAM_BOT_TOKEN="123456789:AA..." \
  TELEGRAM_CHAT_ID="-1001234567890" \
  TELEGRAM_WEBHOOK_SECRET="$(openssl rand -hex 32)" \
  STORE_DISPLAY_NAME="أوربت بوتيك النسائي"
```

## 2. نشر الدالة
```bash
supabase functions deploy telegram-notify --no-verify-jwt
```
> يُستخدم `--no-verify-jwt` لأن المُستدعي هو Supabase Database Webhook وليس متصفح الزبون؛ وتقوم الدالة بالتحقق الإلزامي من ترويسة `x-webhook-secret` باستخدام مقارنة زمنية ثابتة (SHA-256 Constant-Time) وترفض أي طلب غير مصرح به برمز `401`.

## 3. إعداد Database Webhook من لوحة Supabase
من **Database → Webhooks → Create a new hook**:
- **Name:** `notify-owner-new-order`
- **Table:** `public.orders`
- **Events:** `INSERT` فقط
- **Type:** `HTTP Request` (`POST`)
- **URL:** `https://<project-ref>.supabase.co/functions/v1/telegram-notify`
- **HTTP Headers:**
  - `Content-Type`: `application/json`
  - `x-webhook-secret`: نفس قيمة `TELEGRAM_WEBHOOK_SECRET` المضبوطة أعلاه

عند تأكيد أي طلب عبر `create_odoo_store_order`، يُدرج الصف في `public.orders` فيُطلق Supabase Webhook تلقائياً ويصل إشعار فوري لصاحب المتجر على تليجرام بصمت تام دون أن يرى الزبون أي أثر.
