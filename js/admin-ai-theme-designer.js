/* ============================================================================
 * Orbit Boutique Women — v8.4.0-P4 AI Store Designer & 21st.dev Prompt Studio
 * - 100% CSP-Safe Vanilla JS | Zero Inline Handlers | Zero External CDNs
 * - Dual-Mode: works offline in Local Preview & integrates with AI Copilot
 * - Strict WCAG 2.1 AA Contrast Guard (>= 4.5:1) before applying any AI draft
 * - Generates Dual-Output Prompts:
 *     1) 6-Layer Cinematic Photography / Video Poster Prompt (Imagen/Veo/Runway)
 *     2) 21st.dev Design-Engineer Motion Spec Prompt (GSAP + ScrollTrigger + Lenis)
 * ============================================================================ */
(function initOrbitAiStoreDesigner() {
  'use strict';

  const HEX_RE = /^#([0-9a-fA-F]{6})$/;

  function isHex6(v) {
    return typeof v === 'string' && HEX_RE.test(v.trim());
  }

  function hexToRgb(hex) {
    const c = hex.trim().slice(1);
    return [parseInt(c.slice(0, 2), 16), parseInt(c.slice(2, 4), 16), parseInt(c.slice(4, 6), 16)];
  }

  function luminance(hex) {
    const rgb = hexToRgb(hex).map((v) => {
      const s = v / 255;
      return s <= 0.03928 ? s / 12.92 : Math.pow((s + 0.055) / 1.055, 2.4);
    });
    return 0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2];
  }

  function wcagContrastRatio(hexA, hexB) {
    if (!isHex6(hexA) || !isHex6(hexB)) return 0;
    const l1 = luminance(hexA);
    const l2 = luminance(hexB);
    return Math.round(((Math.max(l1, l2) + 0.05) / (Math.min(l1, l2) + 0.05)) * 100) / 100;
  }

  function validateThemeColors(colors) {
    const c = colors || {};
    const canvas = isHex6(c.canvas) ? c.canvas : '#F7F4EF';
    const ink = isHex6(c.ink) ? c.ink : '#221B17';
    const accent = isHex6(c.accent) ? c.accent : '#C7A77E';
    const accentInk = isHex6(c.accentInk) ? c.accentInk : '#1B1613';
    const inkOnCanvas = wcagContrastRatio(ink, canvas);
    const accentInkOnAccent = wcagContrastRatio(accentInk, accent);
    const warnings = [];
    if (inkOnCanvas < 4.5) warnings.push(`تباين النص مع الخلفية (${inkOnCanvas}:1) أقل من معيار WCAG AA (4.5:1)`);
    if (accentInkOnAccent < 4.5) warnings.push(`تباين الزر مع اللون المميز (${accentInkOnAccent}:1) أقل من معيار WCAG AA (4.5:1)`);
    return { inkOnCanvas, accentInkOnAccent, passesAA: warnings.length === 0, warnings };
  }

  function buildPosterPrompts(opts) {
    const o = opts || {};
    const brand = String(o.brandName || 'ORBIT BOUTIQUE').trim().slice(0, 60);
    const mode = o.heroMode || 'runway';
    const archetype = o.archetype || 'editorial_photo';
    const defaultSubjects = {
      women: 'عباية حرير شامبين فاخرة بانسيابية معمارية',
      men: 'بدلة رجالية كلاسيكية مفصّلة بقماش صوف فاخر',
      electronics: 'جهاز ذكي بتصميم معدني عصري وإضاءة استوديو',
      default: 'المنتج الرئيسي للعلامة بتكوين استوديو احترافي'
    };
    const fallbackSubject = defaultSubjects[o.presetKey] || defaultSubjects.default;
    const subject = String(o.focalSubject || fallbackSubject).trim().slice(0, 140);
    const c = o.colors || {};
    const heroBg = isHex6(c.heroBg) ? c.heroBg : '#1B1613';
    const accent = isHex6(c.accent) ? c.accent : '#C7A77E';
    const canvas = isHex6(c.canvas) ? c.canvas : '#F7F4EF';

    const framingMap = {
      runway: 'Full-bleed 9:16 mobile & 16:9 desktop editorial frame with generous clean negative space in the lower third for Arabic RTL headline & single pill CTA',
      arch: 'Centered vertical editorial portrait composed cleanly for a rounded architectural archway mask (border-radius 210px 210px 28px 28px)',
      dive: 'Isolated sculptural 3D studio hero product centered on a deep obsidian spotlight stage with warm golden rim light and soft floating drop shadow'
    };

    const motionLine = archetype === 'cinema_video'
      ? 'Shot on 50mm f/1.4 cinema prime, 24fps, ultra-slow 6-second dolly push-in with subtle natural silk wind drift and soft golden dust motes.'
      : 'Shot on medium-format 85mm f/1.8 lens, crisp woven fabric micro-texture, subtle Vogue editorial film grain.';

    const visualPrompt = [
      `[1. SUBJECT & MATERIAL] High-fashion luxury editorial campaign showcasing ${subject} for ${brand}, refined fabric drape, authentic specular highlights.`,
      `[2. COMPOSITION & RTL SPACE] ${framingMap[mode] || framingMap.runway}. Zero background clutter.`,
      `[3. LIGHTING] Warm golden-hour directional chiaroscuro lighting through limestone travertine arches, soft diffused fill, shallow depth of field.`,
      `[4. CAMERA & MOTION] ${motionLine}`,
      `[5. PALETTE GRADING] Anchored strictly to live store palette: shadow ${heroBg}, highlight accent ${accent}, ivory surface ${canvas}.`,
      `[6. CONSTRAINTS] Clean composition, 100% text-free, no logos, no UI overlays, no watermarks.`
    ].join('\n');

    const motion21stPrompt = [
      `Build a 21st.dev-grade Arabic RTL full-bleed luxury hero poster for "${brand}" (${mode.toUpperCase()} mode).`,
      `• Viewport & Purity: min-height: 100svh edge-to-edge poster (zero top bar collision, zero mobile bottom dock over hero); ultra-minimal header with Brand (right) + single Bag icon (left).`,
      `• Grounded Palette: --hero-bg: ${heroBg}; --accent: ${accent}; --canvas: ${canvas}; WCAG 2.1 AA contrast >= 4.5:1 via layered atmospheric scrim.`,
      `• Typography & 1-CTA: 'Readex Pro' headline (clamp(34px,5.2vw,66px), weight 700) + concise 1-line subtitle + single high-contrast pill CTA.`,
      `• Motion Stack (GSAP 3 + ScrollTrigger + Lenis):`,
      `  - Gate all motion in gsap.matchMedia() respecting (prefers-reduced-motion: reduce).`,
      `  - Staggered entrance (y: 22, autoAlpha: 0 -> 1, duration: 0.8s, stagger: 0.09, ease: "power3.out").`,
      `  - GPU-only Ken Burns / scroll parallax (scale 1.03 -> 1.09, will-change: transform).`,
      `  - Mobile-native rules: touch-action: manipulation, -webkit-tap-highlight-color: transparent, hover inside @media (hover: hover) and (pointer: fine).`
    ].join('\n');

    return { archetype, heroMode: mode, visualPrompt, motion21stPrompt };
  }

  function proposeThemeFromBrief(brief, currentDraft) {
    const q = String(brief || '').toLowerCase();
    const base = currentDraft || {};
    let summary = 'تصميم بوتيك أزياء نسائية فاخر باللون العاجي الدافئ والذهبي الشامبين';
    let heroStyle = 'runway';
    let posterMotion = 'ken_burns';
    let colors = {
      canvas: '#F7F4EF', surface: '#FFFFFF', soft: '#EFECE6',
      ink: '#221B17', accent: '#C7A77E', accentInk: '#1B1613', heroBg: '#1B1613'
    };
    let labels = Object.assign({}, (base.labels || {}), {
      brandName: 'ORBIT',
      brandSub: 'BOUTIQUE WOMEN',
      heroTitle: 'أناقة هادئة لكل مناسبة',
      heroSub: 'عبايات وفساتين سهرة فاخرة بتفاصيل ناعمة — توصيل سريع في ليبيا.',
      heroCta: 'اكتشفي التشكيلة',
      secCats: 'تسوّقي حسب الفئة',
      secBrands: 'تسوّقي حسب الدار'
    });

    if (/(داكن|مخمل|أسود|ليلي|ملكي|velvet|dark|black)/.test(q)) {
      summary = 'هوية مخملية داكنة فاخرة مع لمسات ذهبية دافئة وتأثير Arch معماري';
      heroStyle = 'arch';
      posterMotion = 'parallax';
      colors = {
        canvas: '#15110F', surface: '#201A17', soft: '#2A221E',
        ink: '#F6EFE7', accent: '#D7B88E', accentInk: '#15110F', heroBg: '#100D0B'
      };
    } else if (/(عطور|عطر|تجميل|برغندي|وردي|perfume|rose|plum)/.test(q)) {
      summary = 'هوية بوتيك عطور وتجميل فاخرة بدرجات العاجي الوردي والبرغندي العميق';
      heroStyle = 'arch';
      colors = {
        canvas: '#FAF6F5', surface: '#FFFFFF', soft: '#F3EAE8',
        ink: '#2A181B', accent: '#883A4B', accentInk: '#FFFFFF', heroBg: '#231115'
      };
      labels = Object.assign(labels, {
        brandName: 'VELOUR',
        brandSub: 'PARFUMS & BEAUTY',
        heroTitle: 'نفحات فاخرة تبقى في الذاكرة',
        heroSub: 'تشكيلة حصرية من العطور الشرقية والفرنسية المختارة بعناية.',
        heroCta: 'اكتشفي العطور',
        secCats: 'تسوّقي حسب العائلة العطرية',
        secBrands: 'تسوّقي حسب دار العطور'
      });
    } else if (/(رجال|رجالي|بدلات|بليزر|كحلي|men|suit)/.test(q)) {
      summary = 'هوية متجر أزياء رجالية كلاسيكية بدرجات الكحلي والفحمي الهادئ';
      heroStyle = 'runway';
      colors = {
        canvas: '#F4F5F7', surface: '#FFFFFF', soft: '#E9ECF0',
        ink: '#111827', accent: '#1E3A5F', accentInk: '#FFFFFF', heroBg: '#0F172A'
      };
      labels = Object.assign(labels, {
        brandName: 'MONARCH',
        brandSub: 'MENSWEAR HOUSE',
        heroTitle: 'تفاصيل كلاسيكية لحضور واثق',
        heroSub: 'بدلات وبليزرات رجالية بقصّات دقيقة وخامات فاخرة.',
        heroCta: 'تصفّح التشكيلة',
        secCats: 'تسوّق حسب القسم',
        secBrands: 'تسوّق حسب الماركة'
      });
    } else if (/(إلكترون|تقن|هواتف|أجهزة|ساعات|tech|electronics)/.test(q)) {
      summary = 'هوية متجر تقنية وإلكترونيات عصرية داكنة بأزرق كهربائي وواجهة Dive ثلاثية الأبعاد';
      heroStyle = 'dive';
      posterMotion = 'parallax';
      colors = {
        canvas: '#0B0F19', surface: '#131A2A', soft: '#1A2338',
        ink: '#F1F5F9', accent: '#38BDF8', accentInk: '#082F49', heroBg: '#060913'
      };
      labels = Object.assign(labels, {
        brandName: 'NOVA TECH',
        brandSub: 'SMART DEVICES',
        heroTitle: 'تقنية الجيل القادم بين يديك',
        heroSub: 'أحدث الأجهزة الذكية والملحقات الأصلية بضمان معتمد في ليبيا.',
        heroCta: 'استكشف الأجهزة',
        secCats: 'تصفّح حسب الفئة',
        secBrands: 'تسوّق حسب العلامة'
      });
    }

    const wcag = validateThemeColors(colors);
    const prompts = buildPosterPrompts({
      brandName: labels.brandName,
      heroMode: heroStyle,
      archetype: 'editorial_photo',
      colors
    });

    return {
      summary,
      heroStyle,
      colors,
      labels,
      posterMotion,
      wcag,
      prompts
    };
  }

  window.OrbitAiStoreDesigner = {
    wcagContrastRatio,
    validateThemeColors,
    buildPosterPrompts,
    proposeThemeFromBrief
  };
})();
