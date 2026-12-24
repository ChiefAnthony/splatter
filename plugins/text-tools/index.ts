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

const B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

function utf8Encode(text: string): number[] {
  const out: number[] = [];
  let i = 0;
  while (i < text.length) {
    let cp = text.charCodeAt(i);
    i += 1;
    if (cp >= 0xd800 && cp <= 0xdbff && i < text.length) {
      const low = text.charCodeAt(i);
      if (low >= 0xdc00 && low <= 0xdfff) {
        cp = 0x10000 + ((cp - 0xd800) << 10) + (low - 0xdc00);
        i += 1;
      }
    }
    if (cp < 0x80) {
      out.push(cp);
    } else if (cp < 0x800) {
      out.push(0xc0 | (cp >> 6));
      out.push(0x80 | (cp & 0x3f));
    } else if (cp < 0x10000) {
      out.push(0xe0 | (cp >> 12));
      out.push(0x80 | ((cp >> 6) & 0x3f));
      out.push(0x80 | (cp & 0x3f));
    } else {
      out.push(0xf0 | (cp >> 18));
      out.push(0x80 | ((cp >> 12) & 0x3f));
      out.push(0x80 | ((cp >> 6) & 0x3f));
      out.push(0x80 | (cp & 0x3f));
    }
  }
  return out;
}

function utf8Decode(bytes: number[]): string {
  let out = "";
  let i = 0;
  while (i < bytes.length) {
    const b0 = bytes[i];
    if (b0 < 0x80) {
      out += String.fromCharCode(b0);
      i += 1;
    } else if ((b0 & 0xe0) === 0xc0 && i + 1 < bytes.length) {
      const cp = ((b0 & 0x1f) << 6) | (bytes[i + 1] & 0x3f);
      out += String.fromCharCode(cp);
      i += 2;
    } else if ((b0 & 0xf0) === 0xe0 && i + 2 < bytes.length) {
      const cp = ((b0 & 0x0f) << 12) | ((bytes[i + 1] & 0x3f) << 6) | (bytes[i + 2] & 0x3f);
      out += String.fromCharCode(cp);
      i += 3;
    } else if ((b0 & 0xf8) === 0xf0 && i + 3 < bytes.length) {
      const cp = ((b0 & 0x07) << 18) | ((bytes[i + 1] & 0x3f) << 12) | ((bytes[i + 2] & 0x3f) << 6) | (bytes[i + 3] & 0x3f);
      const v = cp - 0x10000;
      out += String.fromCharCode(0xd800 + (v >> 10)) + String.fromCharCode(0xdc00 + (v & 0x3ff));
      i += 4;
    } else {
      out += "\ufffd";
      i += 1;
    }
  }
  return out;
}

function base64Encode(text: string): string {
  const bytes = utf8Encode(text);
  let out = "";
  let i = 0;
  while (i + 2 < bytes.length) {
    const n = (bytes[i] << 16) | (bytes[i + 1] << 8) | bytes[i + 2];
    out += B64[(n >> 18) & 63] + B64[(n >> 12) & 63] + B64[(n >> 6) & 63] + B64[n & 63];
    i += 3;
  }
  if (i < bytes.length) {
    const b0 = bytes[i];
    const b1 = i + 1 < bytes.length ? bytes[i + 1] : 0;
    const n = (b0 << 16) | (b1 << 8);
    out += B64[(n >> 18) & 63] + B64[(n >> 12) & 63];
    if (i + 1 < bytes.length) {
      out += B64[(n >> 6) & 63] + "=";
    } else {
      out += "==";
    }
  }
  return out;
}

function base64Decode(text: string): string {
  const clean = text.trim();
  if (clean.length === 0) return "";
  let bits = 0;
  let count = 0;
  const bytes: number[] = [];
  for (let i = 0; i < clean.length; i += 1) {
    const ch = clean.charAt(i);
    if (ch === "=") break;
    const idx = B64.indexOf(ch);
    if (idx < 0) return "";
    bits = (bits << 6) | idx;
    count += 6;
    if (count >= 8) {
      count -= 8;
      bytes.push((bits >> count) & 0xff);
      bits = bits & ((1 << count) - 1);
    }
  }
  return utf8Decode(bytes);
}

function titleCase(text: string): string {
  const parts = text.split(" ");
  const out: string[] = [];
  for (let i = 0; i < parts.length; i += 1) {
    const w = parts[i];
    if (w.length === 0) {
      out.push(w);
    } else {
      out.push(w.slice(0, 1).toUpperCase() + w.slice(1).toLowerCase());
    }
  }
  return out.join(" ");
}

function wordCount(text: string): number {
  const spaced = text.split("\n").join(" ").split("\t").join(" ").trim();
  if (spaced.length === 0) return 0;
  const words = spaced.split(" ");
  let count = 0;
  for (let i = 0; i < words.length; i += 1) {
    if (words[i].length > 0) count += 1;
  }
  return count;
}

function safeUrlDecode(text: string): string {
  try {
    return decodeURIComponent(text);
  } catch (e) {
    return "";
  }
}

function copyItem(id: string, title: string, subtitle: string, text: string): PluginItem {
  return { id, title, subtitle, action: { kind: "copy", text } };
}

const raw = splatter_query.trim();
let text = raw;
if (raw.startsWith("txt ")) {
  text = raw.slice(4);
} else if (raw === "" || raw === "txt") {
  text = splatter_read_clipboard();
}

const upper = text.toUpperCase();
const lower = text.toLowerCase();
const title = titleCase(text);
const bytes = utf8Encode(text).length;
const counts = wordCount(text) + " words / " + text.length + " chars / " + bytes + " bytes";
const encoded = base64Encode(text);
const decoded = base64Decode(text);
const urlEncoded = encodeURIComponent(text);
const urlDecoded = safeUrlDecode(text);

const items: PluginItem[] = [
  copyItem("text-tools:uppercase", "UPPERCASE", upper, upper),
  copyItem("text-tools:lowercase", "lowercase", lower, lower),
  copyItem("text-tools:titlecase", "Title Case", title, title),
  copyItem("text-tools:counts", "Word / Char / UTF-8 Byte count", counts, counts),
  copyItem("text-tools:base64-encode", "Base64 Encode", encoded, encoded),
  copyItem("text-tools:base64-decode", "Base64 Decode", decoded.length > 0 ? decoded : "(invalid Base64)", decoded),
  copyItem("text-tools:url-encode", "URL Encode", urlEncoded, urlEncoded),
  copyItem("text-tools:url-decode", "URL Decode", urlDecoded.length > 0 ? urlDecoded : "(invalid URL encoding)", urlDecoded),
];

items
