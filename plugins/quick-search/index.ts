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

function urlItem(id: string, title: string, subtitle: string, url: string, keywords: string): PluginItem {
  return { id, title, subtitle, keywords, action: { kind: "open_url", url } };
}

const raw = splatter_query.trim();
const items: PluginItem[] = [];

if (raw.length === 0) {
  items.push(urlItem("quick-search:gh", "GitHub", "Open github.com or type gh <query>", "https://github.com", "gh github"));
  items.push(urlItem("quick-search:bl", "Blood docs", "Open blood-lang.org or type bl <query>", "https://blood-lang.org/", "bl blood docs"));
  items.push(urlItem("quick-search:mdn", "MDN", "Open developer.mozilla.org or type mdn <query>", "https://developer.mozilla.org/en-US/", "mdn web docs"));
  items.push(urlItem("quick-search:ddg", "DuckDuckGo", "Open duckduckgo.com or type ddg <query>", "https://duckduckgo.com/", "ddg web search"));
} else {
  const sp = raw.indexOf(" ");
  const key = sp > 0 ? raw.slice(0, sp) : raw;
  const body = sp > 0 ? raw.slice(sp + 1).trim() : "";
  if (key === "gh") {
    const url = body.length > 0 ? "https://github.com/search?q=" + encodeURIComponent(body) : "https://github.com";
    items.push(urlItem("quick-search:gh", body.length > 0 ? "GitHub search: " + body : "GitHub", body.length > 0 ? "Search GitHub for " + body : "Open GitHub", url, "gh github"));
  } else if (key === "bl") {
    const url = body.length > 0 ? "https://blood-lang.org/?q=" + encodeURIComponent(body) : "https://blood-lang.org/";
    items.push(urlItem("quick-search:bl", body.length > 0 ? "Blood docs: " + body : "Blood docs", body.length > 0 ? "Search Blood docs for " + body : "Open Blood docs", url, "bl blood docs"));
  } else if (key === "mdn") {
    const url = body.length > 0 ? "https://developer.mozilla.org/en-US/search?q=" + encodeURIComponent(body) : "https://developer.mozilla.org/en-US/";
    items.push(urlItem("quick-search:mdn", body.length > 0 ? "MDN search: " + body : "MDN", body.length > 0 ? "Search MDN for " + body : "Open MDN", url, "mdn web docs"));
  } else if (key === "ddg") {
    const url = body.length > 0 ? "https://duckduckgo.com/?q=" + encodeURIComponent(body) : "https://duckduckgo.com/";
    items.push(urlItem("quick-search:ddg", body.length > 0 ? "DuckDuckGo: " + body : "DuckDuckGo", body.length > 0 ? "Search the web for " + body : "Open DuckDuckGo", url, "ddg web search"));
  } else {
    const url = "https://duckduckgo.com/?q=" + encodeURIComponent(raw);
    items.push(urlItem("quick-search:ddg-query", "DuckDuckGo: " + raw, "Search the web", url, "ddg search"));
  }
}

items
