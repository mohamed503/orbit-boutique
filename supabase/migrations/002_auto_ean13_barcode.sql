-- ============================================================================
-- Orbit Suite — Migration 002: Automatic GS1 In-Store EAN-13 Barcode Generator
-- Generates valid 13-digit EAN-13 barcodes (prefix 200..299 + Mod-10 check digit)
-- automatically whenever a variant is created without a factory barcode.
-- Hardened in S01: collision-safe retry loop against (restaurant_id, barcode/sku).
-- ============================================================================

BEGIN;

CREATE OR REPLACE FUNCTION public.generate_ean13_barcode(
  p_seed   TEXT,
  p_prefix TEXT DEFAULT '200'
)
RETURNS TEXT
LANGUAGE plpgsql
IMMUTABLE
SET search_path = public
AS $$
DECLARE
  v_prefix   TEXT;
  v_hash_num BIGINT;
  v_body9    TEXT;
  v_first12  TEXT;
  v_sum      INTEGER := 0;
  v_digit    INTEGER;
  v_check    INTEGER;
  i          INTEGER;
BEGIN
  v_prefix := lpad(regexp_replace(COALESCE(p_prefix, '200'), '\D', '', 'g'), 3, '2');
  v_prefix := left(v_prefix, 3);

  -- Deterministic 9-digit numeric body derived from MD5 hash
  v_hash_num := abs(('x' || left(md5(COALESCE(p_seed, 'orbit-default-seed')), 12))::bit(48)::bigint);
  v_body9 := lpad((v_hash_num % 1000000000)::text, 9, '0');
  v_first12 := v_prefix || v_body9;

  FOR i IN 1..12 LOOP
    v_digit := substr(v_first12, i, 1)::integer;
    IF (i % 2) = 1 THEN
      v_sum := v_sum + v_digit;
    ELSE
      v_sum := v_sum + (v_digit * 3);
    END IF;
  END LOOP;

  v_check := (10 - (v_sum % 10)) % 10;
  RETURN v_first12 || v_check::text;
END;
$$;

CREATE OR REPLACE FUNCTION public.trg_auto_variant_sku_and_barcode()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_attempt       INTEGER := 0;
  v_candidate_sku TEXT;
  v_candidate_bar TEXT;
  v_base_seed     TEXT;
BEGIN
  -- 1. Auto-generate collision-safe SKU when missing
  IF NEW.sku IS NULL OR btrim(NEW.sku) = '' THEN
    v_base_seed := COALESCE(NEW.product_id::text, '') || ':' || COALESCE(NULLIF(NEW.combination_indices, ''), gen_random_uuid()::text);
    LOOP
      v_attempt := v_attempt + 1;
      v_candidate_sku := 'ORB-' || upper(left(md5(v_base_seed || CASE WHEN v_attempt = 1 THEN '' ELSE ':' || v_attempt::text END), 8));
      EXIT WHEN NOT EXISTS (
        SELECT 1 FROM public.product_variants pv
        WHERE pv.restaurant_id = NEW.restaurant_id
          AND pv.sku = v_candidate_sku
          AND pv.id IS DISTINCT FROM NEW.id
      );
      IF v_attempt >= 12 THEN
        RAISE EXCEPTION 'Unable to generate unique SKU after 12 attempts';
      END IF;
    END LOOP;
    NEW.sku := v_candidate_sku;
  END IF;

  -- 2. Auto-generate collision-safe GS1 In-Store EAN-13 barcode when missing
  IF NEW.barcode IS NULL OR btrim(NEW.barcode) = '' THEN
    v_attempt := 0;
    v_base_seed := COALESCE(NEW.restaurant_id::text, '') || ':' || COALESCE(NEW.product_id::text, '') || ':' || NEW.sku;
    LOOP
      v_attempt := v_attempt + 1;
      v_candidate_bar := public.generate_ean13_barcode(
        v_base_seed || CASE WHEN v_attempt = 1 THEN '' ELSE ':retry:' || v_attempt::text END,
        '200'
      );
      EXIT WHEN NOT EXISTS (
        SELECT 1 FROM public.product_variants pv
        WHERE pv.restaurant_id = NEW.restaurant_id
          AND pv.barcode = v_candidate_bar
          AND pv.id IS DISTINCT FROM NEW.id
      );
      IF v_attempt >= 12 THEN
        RAISE EXCEPTION 'Unable to generate unique EAN-13 barcode after 12 attempts';
      END IF;
    END LOOP;
    NEW.barcode := v_candidate_bar;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_product_variants_auto_codes ON public.product_variants;
CREATE TRIGGER trg_product_variants_auto_codes
  BEFORE INSERT OR UPDATE ON public.product_variants
  FOR EACH ROW EXECUTE FUNCTION public.trg_auto_variant_sku_and_barcode();

COMMIT;
