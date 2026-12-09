-- ============================================================================
-- Orbit Boutique — Pure Women's Fashion Store Schema (PostgreSQL / Supabase)
-- Clean E-Commerce Edition: No restaurant, menu, table, or KDS entities.
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS "pgcrypto";

-- 1. Stores (Single or Multi-Boutique Brand + Hero & Theme Configuration)
CREATE TABLE IF NOT EXISTS public.stores (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  owner_id        UUID REFERENCES auth.users(id) ON DELETE SET NULL,
  slug            TEXT UNIQUE NOT NULL,
  name            TEXT NOT NULL DEFAULT 'أوربت بوتيك',
  currency        TEXT NOT NULL DEFAULT 'د.ل',
  delivery_fee    NUMERIC(10, 2) NOT NULL DEFAULT 15,
  storefront_hero JSONB NOT NULL DEFAULT '{"heroStyle":"runway","theme":"ivory","ctaText":"استكشف التشكيلة","slides":[]}'::jsonb,
  is_active       BOOLEAN NOT NULL DEFAULT true,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- 2. Products (Women's Fashion Catalog: Abayas, Dresses, Suits, Handbags)
CREATE TABLE IF NOT EXISTS public.products (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  store_id        UUID NOT NULL REFERENCES public.stores(id) ON DELETE CASCADE,
  category        TEXT NOT NULL,
  name            TEXT NOT NULL,
  short_name      TEXT NOT NULL DEFAULT '',
  description     TEXT NOT NULL DEFAULT '',
  display_mode    TEXT NOT NULL DEFAULT 'portrait' CHECK (display_mode IN ('portrait', 'cutout')),
  discount_label  TEXT NOT NULL DEFAULT '',
  size_guide      TEXT NOT NULL DEFAULT '',
  images          JSONB NOT NULL DEFAULT '[]'::jsonb,
  is_active       BOOLEAN NOT NULL DEFAULT true,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- 3. Product Variants (SKUs: Sizes 52-58 / 36-42 / S-XL, Colors + color_hex, Stock)
CREATE TABLE IF NOT EXISTS public.product_variants (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  store_id        UUID NOT NULL REFERENCES public.stores(id) ON DELETE CASCADE,
  product_id      UUID NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  sku             TEXT NOT NULL,
  size            TEXT NOT NULL DEFAULT '',
  color           TEXT NOT NULL DEFAULT '',
  color_hex       TEXT NOT NULL DEFAULT '#221B17',
  price           NUMERIC(10, 2) NOT NULL CHECK (price >= 0),
  cost_price      NUMERIC(10, 2) NOT NULL DEFAULT 0,
  stock_qty       INTEGER NOT NULL DEFAULT 0 CHECK (stock_qty >= 0),
  is_active       BOOLEAN NOT NULL DEFAULT true,
  UNIQUE (store_id, sku)
);

-- 4. Promo Codes
CREATE TABLE IF NOT EXISTS public.promo_codes (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  store_id        UUID NOT NULL REFERENCES public.stores(id) ON DELETE CASCADE,
  code            TEXT NOT NULL,
  discount_type   TEXT NOT NULL CHECK (discount_type IN ('percent', 'fixed', 'freeship')),
  discount_value  NUMERIC(10, 2) NOT NULL DEFAULT 0,
  min_order       NUMERIC(10, 2) NOT NULL DEFAULT 0,
  is_active       BOOLEAN NOT NULL DEFAULT true,
  UNIQUE (store_id, code)
);

-- 5. Orders & Order Items
CREATE TABLE IF NOT EXISTS public.orders (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  store_id        UUID NOT NULL REFERENCES public.stores(id) ON DELETE CASCADE,
  order_code      TEXT NOT NULL,
  customer_name   TEXT NOT NULL,
  customer_phone  TEXT NOT NULL,
  city_address    TEXT NOT NULL DEFAULT '',
  payment_method  TEXT NOT NULL DEFAULT 'COD',
  status          TEXT NOT NULL DEFAULT 'جديد',
  subtotal        NUMERIC(10, 2) NOT NULL DEFAULT 0,
  discount_amount NUMERIC(10, 2) NOT NULL DEFAULT 0,
  delivery_fee    NUMERIC(10, 2) NOT NULL DEFAULT 0,
  total_amount    NUMERIC(10, 2) NOT NULL DEFAULT 0,
  promo_code      TEXT DEFAULT '',
  created_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.order_items (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id        UUID NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  variant_id      UUID REFERENCES public.product_variants(id) ON DELETE SET NULL,
  product_name    TEXT NOT NULL,
  variant_label   TEXT NOT NULL DEFAULT '',
  unit_price      NUMERIC(10, 2) NOT NULL,
  quantity        INTEGER NOT NULL CHECK (quantity > 0)
);

-- Row Level Security (RLS)
ALTER TABLE public.stores           ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.products         ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.product_variants ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.promo_codes      ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.orders           ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.order_items      ENABLE ROW LEVEL SECURITY;

CREATE POLICY public_read_stores   ON public.stores   FOR SELECT USING (is_active = true);
CREATE POLICY public_read_products ON public.products FOR SELECT USING (is_active = true);
CREATE POLICY public_read_variants ON public.product_variants FOR SELECT USING (is_active = true);
CREATE POLICY owner_manage_stores  ON public.stores   FOR ALL USING (owner_id = auth.uid());
