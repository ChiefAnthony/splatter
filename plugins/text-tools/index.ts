import { encode as base64Encode, decode as base64Decode } from "splatter/base64";
import { titleCase, wordCount, byteLength } from "splatter/text";
import { safeDecode as safeUrlDecode } from "splatter/url";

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

function copyItem(id: string, title: string, subtitle: string, text: string): PluginItem {
  return { id, title, subtitle, keywords: "txt text", action: { kind: "copy", text } };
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
const bytes = byteLength(text);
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
