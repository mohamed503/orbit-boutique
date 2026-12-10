// ============================================================================
// Orbit Boutique Women — v8.4.0-P4 AI Store Designer & 21st.dev Prompt Engine
// - Pure, deterministic WCAG 2.1 AA contrast validator (>= 4.5:1 guard)
// - Dual-output Cinematic Poster & 21st.dev Interactive Motion Prompt Generator
// - Zero direct DB mutations: returns a validated Draft `theme_config` proposal
// ============================================================================

export interface ThemeColors {
  canvas: string;
  surface: string;
  soft: string;
  ink: string;
  accent: string;
  accentInk: string;
  heroBg: string;
}

export interface PosterPromptInput {
  brandName?: string;
  industry?: string;
  heroMode?: "runway" | "arch" | "dive";
  archetype?: "editorial_photo" | "motion_21st" | "cinema_video" | "spotlight_3d";
  focalSubject?: string;
  colors?: Partial<ThemeColors>;
}

export interface WcagCheckResult {
  inkOnCanvas: number;
  accentInkOnAccent: number;
  passesAA: boolean;
  warnings: string[];
}

const HEX_RE = /^#([0-9a-fA-F]{6})$/;

export function isValidHex6(val: unknown): val is string {
  return typeof val === "string" && HEX_RE.test(val.trim());
}

function hexToRgb(hex: string): [number, number, number] {
  const clean = hex.trim().slice(1);
  return [
    parseInt(clean.slice(0, 2), 16),
    parseInt(clean.slice(2, 4), 16),
    parseInt(clean.slice(4, 6), 16),
  ];
}

function relativeLuminance(hex: string): number {
  const [r, g, b] = hexToRgb(hex).map((v) => {
    const c = v / 255;
    return c <= 0.03928 ? c / 12.92 : Math.pow((c + 0.055) / 1.055, 2.4);
  });
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

export function wcagContrastRatio(hexA: string, hexB: string): number {
  if (!isValidHex6(hexA) || !isValidHex6(hexB)) return 0;
  const l1 = relativeLuminance(hexA);
  const l2 = relativeLuminance(hexB);
  const lighter = Math.max(l1, l2);
  const darker = Math.min(l1, l2);
  return Math.round(((lighter + 0.05) / (darker + 0.05)) * 100) / 100;
}

export function validateThemeColors(colors: Partial<ThemeColors>): WcagCheckResult {
  const canvas = isValidHex6(colors.canvas) ? colors.canvas : "#F7F4EF";
  const ink = isValidHex6(colors.ink) ? colors.ink : "#221B17";
  const accent = isValidHex6(colors.accent) ? colors.accent : "#C7A77E";
  const accentInk = isValidHex6(colors.accentInk) ? colors.accentInk : "#1B1613";

  const inkOnCanvas = wcagContrastRatio(ink, canvas);
  const accentInkOnAccent = wcagContrastRatio(accentInk, accent);
  const warnings: string[] = [];

  if (inkOnCanvas < 4.5) {
    warnings.push(`تباين النص الأساسي مع الخلفية (${inkOnCanvas}:1) أقل من معيار WCAG AA (4.5:1)`);
  }
  if (accentInkOnAccent < 4.5) {
    warnings.push(`تباين نص الزر مع اللون المميز (${accentInkOnAccent}:1) أقل من معيار WCAG AA (4.5:1)`);
  }

  return {
    inkOnCanvas,
    accentInkOnAccent,
    passesAA: warnings.length === 0,
    warnings,
  };
}

export function buildCinematicPosterPrompts(input: PosterPromptInput) {
  const brand = String(input.brandName || "ORBIT BOUTIQUE").trim().slice(0, 60);
  const mode = input.heroMode || "runway";
  const archetype = input.archetype || "editorial_photo";
  const subject = String(input.focalSubject || "flowing champagne-ivory silk couture abaya dress").trim().slice(0, 140);
  const colors = input.colors || {};
  const heroBg = isValidHex6(colors.heroBg) ? colors.heroBg : "#1B1613";
  const accent = isValidHex6(colors.accent) ? colors.accent : "#C7A77E";
  const canvas = isValidHex6(colors.canvas) ? colors.canvas : "#F7F4EF";

  const framingByMode: Record<string, string> = {
    runway: "Full-bleed 9:16 mobile & 16:9 desktop editorial composition with generous clean negative space in the lower-right third for Arabic RTL headline lockup",
    arch: "Centered vertical architectural portrait framed to sit cleanly inside a rounded Roman archway mask (border-radius 210px 210px 28px 28px)",
    dive: "Isolated sculptural 3D studio hero product centered on a deep obsidian spotlight stage with soft golden rim lighting and floating shadow depth",
  };

  const visualPrompt = [
    `[SUBJECT & MATERIAL PHYSICS] Haute-couture luxury campaign showcasing ${subject} for ${brand}, ultra-fine fabric drape, crisp woven micro-texture, natural silk specular highlights.`,
    `[COMPOSITION & RTL NEGATIVE SPACE] ${framingByMode[mode] || framingByMode.runway}. Zero visual clutter around the focal silhouette.`,
    `[LIGHTING & ATMOSPHERE] Warm Mediterranean golden-hour directional chiaroscuro lighting through travertine stone arches, soft diffused bounce light, shallow depth of field.`,
    `[CAMERA & CINEMATOGRAPHY] Shot on medium-format 85mm f/1.8 prime lens, subtle editorial film grain, ${archetype === "cinema_video" ? "slow 6-second push-in dolly motion at 24fps with gentle silk wind drift" : "crisp still campaign frame"}.`,
    `[COLOR GRADING] Anchored strictly to brand palette: deep shadow ${heroBg}, warm champagne highlight ${accent}, ivory surface tone ${canvas}.`,
    `[STRICT CONSTRAINTS] Clean luxury editorial composition, completely text-free, no logos, no UI overlays, no watermarks.`,
  ].join("\n");

  const motion21stPrompt = [
    `Build a 21st.dev-grade Arabic RTL full-bleed luxury hero poster section for "${brand}" (${mode.toUpperCase()} mode).`,
    `1. Layout & Viewport: min-height: 100svh edge-to-edge poster (zero top announcement bar collision, zero mobile bottom dock over hero); ultra-minimal floating header with Brand lockup (right) + single Bag icon (left).`,
    `2. Palette Tokens: --hero-bg: ${heroBg}, --accent: ${accent}, --canvas: ${canvas}; enforce WCAG 2.1 AA >= 4.5:1 text contrast via layered atmospheric scrim (linear-gradient 180deg transparent 52% -> 94% dark).`,
    `3. Typography: 'Readex Pro' display headline (clamp(34px, 5.2vw, 66px), weight 700, tracking -0.02em) + concise 1-line subtitle + single high-contrast pill CTA button.`,
    `4. Motion Architecture (GSAP 3 + ScrollTrigger + Lenis):`,
    `   - Wrap all animations inside gsap.matchMedia() respecting (prefers-reduced-motion: reduce).`,
    `   - Staggered entrance (y: 22, autoAlpha: 0 -> 1, duration: 0.8s, stagger: 0.09, ease: "power3.out").`,
    `   - Continuous subtle Ken Burns / scroll parallax scale (1.03 -> 1.09, transform-only GPU composite, zero layout thrash).`,
    `   - Mobile-native polish: touch-action: manipulation, -webkit-tap-highlight-color: transparent, hover gated behind @media (hover: hover) and (pointer: fine).`,
  ].join("\n");

  return {
    archetype,
    heroMode: mode,
    visualPrompt,
    motion21stPrompt,
  };
}

export function proposeThemeDesignFromBrief(brief: string) {
  const q = String(brief || "").toLowerCase();

  let presetKey: "women" | "men" | "tech" | "perfume" | "velvet_dark" = "women";
  let colors: ThemeColors = {
    canvas: "#F7F4EF",
    surface: "#FFFFFF",
    soft: "#EFECE6",
    ink: "#221B17",
    accent: "#C7A77E",
    accentInk: "#1B1613",
    heroBg: "#1B1613",
  };
  let heroStyle: "runway" | "arch" | "dive" = "runway";
  let posterMotion: "ken_burns" | "runway_fade" | "parallax" = "ken_burns";
  let labels: Record<string, string> = {
    brandName: "ORBIT",
    brandSub: "BOUTIQUE WOMEN",
    heroTitle: "أناقة هادئة لكل مناسبة",
    heroSub: "عبايات وفساتين سهرة فاخرة بتفاصيل ناعمة — توصيل سريع في ليبيا.",
    heroCta: "اكتشفي التشكيلة",
    secCats: "تسوّقي حسب الفئة",
    secBrands: "تسوّقي حسب الدار",
  };

  if (/(داكن|مخمل|أسود|ليلي|ملكي|velvet|dark|black)/.test(q)) {
    presetKey = "velvet_dark";
    colors = {
      canvas: "#15110F",
      surface: "#201A17",
      soft: "#2A221E",
      ink: "#F6EFE7",
      accent: "#D7B88E",
      accentInk: "#15110F",
      heroBg: "#100D0B",
    };
    heroStyle = "arch";
    posterMotion = "parallax";
  } else if (/(عطور|عطر|تجميل|برغندي|وردي|perfume|rose|plum)/.test(q)) {
    presetKey = "perfume";
    colors = {
      canvas: "#FAF6F5",
      surface: "#FFFFFF",
      soft: "#F3EAE8",
      ink: "#2A181B",
      accent: "#883A4B",
      accentInk: "#FFFFFF",
      heroBg: "#231115",
    };
    heroStyle = "arch";
    labels = {
      brandName: "VELOUR",
      brandSub: "PARFUMS & BEAUTY",
      heroTitle: "نفحات فاخرة تبقى في الذاكرة",
      heroSub: "تشكيلة حصرية من العطور الشرقية والفرنسية المختارة بعناية.",
      heroCta: "اكتشفي العطور",
      secCats: "تسوّقي حسب العائلة العطرية",
      secBrands: "تسوّقي حسب دار العطور",
    };
  } else if (/(رجال|رجالي|بدلات|بليزر|كحلي|men|suit)/.test(q)) {
    presetKey = "men";
    colors = {
      canvas: "#F4F5F7",
      surface: "#FFFFFF",
      soft: "#E9ECF0",
      ink: "#111827",
      accent: "#1E3A5F",
      accentInk: "#FFFFFF",
      heroBg: "#0F172A",
    };
    heroStyle = "runway";
    labels = {
      brandName: "MONARCH",
      brandSub: "MENSWEAR HOUSE",
      heroTitle: "تفاصيل كلاسيكية لحضور واثق",
      heroSub: "بدلات وبليزرات رجالية بقصّات دقيقة وخامات فاخرة.",
      heroCta: "تصفّح التشكيلة",
      secCats: "تسوّق حسب القسم",
      secBrands: "تسوّق حسب الماركة",
    };
  } else if (/(إلكترون|تقن|هواتف|أجهزة|ساعات|tech|electronics)/.test(q)) {
    presetKey = "tech";
    colors = {
      canvas: "#0B0F19",
      surface: "#131A2A",
      soft: "#1A2338",
      ink: "#F1F5F9",
      accent: "#38BDF8",
      accentInk: "#082F49",
      heroBg: "#060913",
    };
    heroStyle = "dive";
    posterMotion = "parallax";
    labels = {
      brandName: "NOVA TECH",
      brandSub: "SMART DEVICES",
      heroTitle: "تقنية الجيل القادم بين يديك",
      heroSub: "أحدث الأجهزة الذكية والملحقات الأصلية بضمان معتمد في ليبيا.",
      heroCta: "استكشف الأجهزة",
      secCats: "تصفّح حسب الفئة",
      secBrands: "تسوّق حسب العلامة",
    };
  }

  const wcag = validateThemeColors(colors);
  const prompts = buildCinematicPosterPrompts({
    brandName: labels.brandName,
    heroMode: heroStyle,
    archetype: "editorial_photo",
    colors,
  });

  return {
    presetKey,
    heroStyle,
    theme_config: {
      colors,
      labels,
      sections: {
        showCats: true,
        showBrands: true,
        showOffers: true,
        showHowItWorks: true,
        posterMotion,
      },
    },
    wcag,
    prompts,
  };
}
