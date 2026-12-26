interface SwatchSpec {
  label: string;
  hex: string;
}

interface DetailField {
  label: string;
  value: string;
}

interface PluginDetail {
  heading?: string;
  hero?: string;
  body?: string;
  swatch?: string;
  swatches?: SwatchSpec[];
  fields?: DetailField[];
}

interface PluginAction {
  kind: "copy" | "open_form" | "run" | "toast";
  text?: string;
  title?: string;
  submitLabel?: string;
  actionId?: string;
  payload?: string;
  message?: string;
  fields?: Array<{
    key: string;
    label: string;
    kind?: string;
    placeholder?: string;
    defaultValue?: string;
    options?: string[];
    required?: boolean;
  }>;
}

interface PluginItem {
  id: string;
  title: string;
  subtitle?: string;
  keywords?: string;
  badge?: string;
  layout?: string;
  swatch?: string;
  action: PluginAction;
  actions?: Array<{ label: string; hint?: string; action: PluginAction }>;
  detail?: PluginDetail;
}

const NAMED: Record<string, string> = {
  blood: "#DC1F3A",
  crimson: "#DC1F3A",
  stamp: "#E62641",
  bone: "#EFEEE9",
  gold: "#D1BC8C",
  obsidian: "#10161D",
  amber: "#E09F3E",
  cyan: "#38BDF8",
  emerald: "#10B981",
  violet: "#8B5CF6",
  coral: "#FB7185",
};

function clampByte(n: number): number {
  const r = Math.round(n);
  if (r < 0) return 0;
  if (r > 255) return 255;
  return r;
}

function toHex2(n: number): string {
  const h = clampByte(n).toString(16).toUpperCase();
  return h.length === 1 ? "0" + h : h;
}

function rgbToHex(r: number, g: number, b: number): string {
  return "#" + toHex2(r) + toHex2(g) + toHex2(b);
}

function parseHex(raw: string): [number, number, number] | null {
  let s = raw.trim().toLowerCase();
  if (NAMED[s] !== undefined) s = NAMED[s].toLowerCase();
  if (s.startsWith("#")) s = s.slice(1);
  if (s.length === 3) {
    s = s[0] + s[0] + s[1] + s[1] + s[2] + s[2];
  }
  if (s.length !== 6) return null;
  for (let i = 0; i < 6; i += 1) {
    const c = s.charCodeAt(i);
    const ok = (c >= 48 && c <= 57) || (c >= 97 && c <= 102);
    if (!ok) return null;
  }
  return [parseInt(s.slice(0, 2), 16), parseInt(s.slice(2, 4), 16), parseInt(s.slice(4, 6), 16)];
}

function mixRgb(a: [number, number, number], b: [number, number, number], t: number): [number, number, number] {
  return [
    clampByte(a[0] + (b[0] - a[0]) * t),
    clampByte(a[1] + (b[1] - a[1]) * t),
    clampByte(a[2] + (b[2] - a[2]) * t),
  ];
}

function rgbToHsl(r: number, g: number, b: number): [number, number, number] {
  const rn = r / 255;
  const gn = g / 255;
  const bn = b / 255;
  const max = Math.max(rn, gn, bn);
  const min = Math.min(rn, gn, bn);
  const l = (max + min) / 2;
  let h = 0;
  let s = 0;
  if (max !== min) {
    const d = max - min;
    s = l > 0.5 ? d / (2 - max - min) : d / (max + min);
    if (max === rn) h = (gn - bn) / d + (gn < bn ? 6 : 0);
    else if (max === gn) h = (bn - rn) / d + 2;
    else h = (rn - gn) / d + 4;
    h *= 60;
  }
  return [Math.round(h), Math.round(s * 100), Math.round(l * 100)];
}

function relLum(r: number, g: number, b: number): number {
  const ch = [r / 255, g / 255, b / 255];
  for (let i = 0; i < 3; i += 1) {
    ch[i] = ch[i] <= 0.03928 ? ch[i] / 12.92 : Math.pow((ch[i] + 0.055) / 1.055, 2.4);
  }
  return 0.2126 * ch[0] + 0.7152 * ch[1] + 0.0722 * ch[2];
}

function contrastRatio(a: [number, number, number], b: [number, number, number]): string {
  const l1 = relLum(a[0], a[1], a[2]);
  const l2 = relLum(b[0], b[1], b[2]);
  const ratio = (Math.max(l1, l2) + 0.05) / (Math.min(l1, l2) + 0.05);
  return (Math.round(ratio * 100) / 100).toString() + ":1";
}

function buildSwatchItem(
  id: string,
  title: string,
  rgb: [number, number, number],
  palette: SwatchSpec[],
): PluginItem {
  const hex = rgbToHex(rgb[0], rgb[1], rgb[2]);
  const rgbText = "rgb(" + rgb[0] + ", " + rgb[1] + ", " + rgb[2] + ")";
  const hsl = rgbToHsl(rgb[0], rgb[1], rgb[2]);
  const hslText = "hsl(" + hsl[0] + ", " + hsl[1] + "%, " + hsl[2] + "%)";
  const onDark = contrastRatio(rgb, [16, 15, 14]);
  const onBone = contrastRatio(rgb, [239, 238, 233]);
  return {
    id,
    title,
    subtitle: hex,
    keywords: "color hex palette " + hex,
    layout: "grid",
    swatch: hex,
    action: { kind: "copy", text: hex },
    actions: [
      { label: "copy rgb", hint: "", action: { kind: "copy", text: rgbText } },
      { label: "copy hsl", hint: "", action: { kind: "copy", text: hslText } },
    ],
    detail: {
      heading: title,
      hero: hex,
      swatch: hex,
      swatches: palette,
      fields: [
        { label: "RGB", value: rgbText },
        { label: "HSL", value: hslText },
        { label: "ON DARK", value: onDark },
        { label: "ON BONE", value: onBone },
      ],
    },
  };
}

const raw = splatter_query.trim();
let body = raw;
if (raw.startsWith("color ")) body = raw.slice(6).trim();
else if (raw.startsWith("hex ")) body = raw.slice(4).trim();
else if (raw.startsWith("palette ")) body = raw.slice(8).trim();
else if (raw === "color" || raw === "hex" || raw === "palette") body = splatter_read_clipboard().trim();

const base = parseHex(body) ?? [220, 31, 58];
const light2 = mixRgb(base, [239, 238, 233], 0.55);
const light1 = mixRgb(base, [239, 238, 233], 0.25);
const dark1 = mixRgb(base, [16, 15, 14], 0.35);
const dark2 = mixRgb(base, [16, 15, 14], 0.65);
const comp: [number, number, number] = [255 - base[0], 255 - base[1], 255 - base[2]];

const strip: SwatchSpec[] = [
  { label: "L2", hex: rgbToHex(light2[0], light2[1], light2[2]) },
  { label: "L1", hex: rgbToHex(light1[0], light1[1], light1[2]) },
  { label: "BASE", hex: rgbToHex(base[0], base[1], base[2]) },
  { label: "D1", hex: rgbToHex(dark1[0], dark1[1], dark1[2]) },
  { label: "D2", hex: rgbToHex(dark2[0], dark2[1], dark2[2]) },
  { label: "COMP", hex: rgbToHex(comp[0], comp[1], comp[2]) },
];

const items: PluginItem[] = [
  buildSwatchItem("color-studio:base", "Base", base, strip),
  buildSwatchItem("color-studio:light1", "Tint 25%", light1, strip),
  buildSwatchItem("color-studio:light2", "Tint 55%", light2, strip),
  buildSwatchItem("color-studio:dark1", "Shade 35%", dark1, strip),
  buildSwatchItem("color-studio:dark2", "Shade 65%", dark2, strip),
  buildSwatchItem("color-studio:comp", "Complement", comp, strip),
];

items
