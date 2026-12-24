interface PluginAction {
  kind: "copy" | "open_url" | "run";
  text?: string;
  url?: string;
  actionId?: string;
  payload?: string;
}

interface PluginItem {
  id: string;
  title: string;
  subtitle?: string;
  keywords?: string;
  action: PluginAction;
}

function isAllDigits(text: string): boolean {
  if (text.length === 0) return false;
  for (let i = 0; i < text.length; i += 1) {
    const code = text.charCodeAt(i);
    if (code < 48 || code > 57) return false;
  }
  return true;
}

function looksIso(text: string): boolean {
  if (text.length < 10) return false;
  if (text.charAt(4) !== "-" || text.charAt(7) !== "-") return false;
  return isAllDigits(text.slice(0, 4)) && isAllDigits(text.slice(5, 7)) && isAllDigits(text.slice(8, 10));
}

function slugify(text: string): string {
  let out = "";
  let pendingDash = false;
  for (let i = 0; i < text.length; i += 1) {
    const code = text.charCodeAt(i);
    const isLower = code >= 97 && code <= 122;
    const isUpper = code >= 65 && code <= 90;
    const isDigit = code >= 48 && code <= 57;
    if (isLower || isDigit) {
      out += text.charAt(i);
      pendingDash = false;
    } else if (isUpper) {
      if (out.length > 0 && !pendingDash) {
        out += "-";
        pendingDash = true;
      }
      out += text.charAt(i).toLowerCase();
      pendingDash = false;
    } else if (code === 32 || code === 45 || code === 95) {
      if (out.length > 0 && !pendingDash) {
        out += "-";
        pendingDash = true;
      }
    }
  }
  if (out.length > 0 && out.charAt(out.length - 1) === "-") {
    out = out.slice(0, out.length - 1);
  }
  return out;
}

function hex32(seed: number, text: string): string {
  let h = seed;
  for (let i = 0; i < text.length; i += 1) {
    h = h ^ text.charCodeAt(i);
    h = Math.imul(h, 0x01000193);
  }
  const hex = (h >>> 0).toString(16);
  return "00000000".slice(hex.length) + hex;
}

function tokenFor(text: string): string {
  return hex32(0x811c9dc5, text) + hex32(0x811c9dc5 ^ 0x9e3779b9, text + ":splatter");
}

function parseInteger(text: string): number | null {
  if (text.startsWith("0x") || text.startsWith("0X")) {
    if (text.length <= 2) return null;
    const body = text.slice(2);
    for (let i = 0; i < body.length; i += 1) {
      const c = body.charCodeAt(i);
      const ok = (c >= 48 && c <= 57) || (c >= 97 && c <= 102) || (c >= 65 && c <= 70);
      if (!ok) return null;
    }
    const v = parseInt(body, 16);
    return Number.isFinite(v) ? v : null;
  }
  if (text.startsWith("0b") || text.startsWith("0B")) {
    if (text.length <= 2) return null;
    const body = text.slice(2);
    for (let i = 0; i < body.length; i += 1) {
      const c = body.charCodeAt(i);
      if (c !== 48 && c !== 49) return null;
    }
    const v = parseInt(body, 2);
    return Number.isFinite(v) ? v : null;
  }
  if (isAllDigits(text) && text.length <= 15) {
    const v = parseInt(text, 10);
    return Number.isFinite(v) ? v : null;
  }
  return null;
}

function copyItem(id: string, title: string, subtitle: string, text: string): PluginItem {
  return { id, title, subtitle, action: { kind: "copy", text } };
}

const raw = splatter_query.trim();
const items: PluginItem[] = [];

if (raw.startsWith("slug ")) {
  const body = raw.slice(5).trim();
  const slug = slugify(body);
  const result = slug.length > 0 ? slug : "item";
  items.push(copyItem("dev-ids:slug", "Slug", result, result));
} else if (raw === "" || raw === "token" || raw === "id" || raw.startsWith("token ") || raw.startsWith("id ")) {
  let body = raw;
  if (raw.startsWith("token ")) {
    body = raw.slice(6).trim();
  } else if (raw.startsWith("id ")) {
    body = raw.slice(3).trim();
  } else if (raw === "token" || raw === "id") {
    body = "";
  }
  const token = tokenFor(body);
  const slug = slugify(body);
  const resultSlug = slug.length > 0 ? slug : "id-" + token.slice(0, 8);
  items.push(copyItem("dev-ids:token", "Token", token, token));
  items.push(copyItem("dev-ids:slug", "Slug", resultSlug, resultSlug));
} else {
  let matched = false;
  if (isAllDigits(raw) && (raw.length === 10 || raw.length === 13)) {
    const rawNum = parseInt(raw, 10);
    const ms = raw.length === 13 ? rawNum : rawNum * 1000;
    if (Number.isFinite(ms)) {
      matched = true;
      const iso = new Date(ms).toISOString();
      items.push(copyItem("dev-ids:iso", "ISO-8601 UTC", iso, iso));
    }
  }
  if (looksIso(raw)) {
    const ms = Date.parse(raw);
    if (Number.isFinite(ms)) {
      matched = true;
      const sec = String(Math.floor(ms / 1000));
      const msText = String(ms);
      const iso = new Date(ms).toISOString();
      items.push(copyItem("dev-ids:unix-sec", "Unix seconds", sec, sec));
      items.push(copyItem("dev-ids:unix-ms", "Unix milliseconds", msText, msText));
      items.push(copyItem("dev-ids:iso", "ISO-8601 UTC", iso, iso));
    }
  }
  const parsed = parseInteger(raw);
  if (parsed !== null) {
    matched = true;
    const dec = String(parsed);
    const hex = "0x" + parsed.toString(16);
    const bin = "0b" + parsed.toString(2);
    items.push(copyItem("dev-ids:hex", "Hex", hex, hex));
    items.push(copyItem("dev-ids:decimal", "Decimal", dec, dec));
    items.push(copyItem("dev-ids:binary", "Binary", bin, bin));
  }
  if (!matched) {
    const token = tokenFor(raw);
    const slug = slugify(raw);
    const resultSlug = slug.length > 0 ? slug : "id-" + token.slice(0, 8);
    items.push(copyItem("dev-ids:slug", "Slug", resultSlug, resultSlug));
    items.push(copyItem("dev-ids:token", "Token", token, token));
  }
}

items
