import { assert, choice, expect, host, test, type Choice } from "@anomaly/tear/mbt";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

const REPO_ROOT = fileURLToPath(new URL("../..", import.meta.url));
const BIN = join(REPO_ROOT, "build/Splatter.app/Contents/MacOS/splatter");

interface ResultItem {
  index: number; id: string; title: string; subtitle: string;
  source: string; group: string; is_favorite: boolean; is_running: boolean;
}

interface LauncherState {
  visible: boolean; window_focused: boolean; query: string; selected: number;
  menu_open: boolean; settings_open: boolean; results: ResultItem[];
  ai: { active: boolean; mode: string; status: string; prompt: string; answer: string; error: string; selected_action: number };
  config: {
    liquid_glass: boolean; compact_mode: boolean; corner_radius: number; glass_opacity: number;
    max_results: number; hotkey: string; plugins_dir: string; agent_cmd: string; agent_model: string;
    repo_dir: string; favorites_count: number; hidden_count: number;
  };
}

interface CtlReply { ok: boolean; error: string; path: string; state: LauncherState }

type Act =
  | { cmd: "query"; query: string }
  | { cmd: "move_up" }
  | { cmd: "move_down" }
  | { cmd: "select"; index: number }
  | { cmd: "toggle_menu" }
  | { cmd: "pin"; id: string }
  | { cmd: "hide_item"; id: string }
  | { cmd: "reset_hidden" }
  | { cmd: "toggle_compact" }
  | { cmd: "set_config"; key: string; value: string }
  | { cmd: "open_settings" }
  | { cmd: "close_settings" }
  | { cmd: "show" }
  | { cmd: "hide" }
  | { cmd: "toggle" }
  | { cmd: "dismiss" }
  | { cmd: "tab" }
  | { cmd: "leave_ask" }
  | { cmd: "focus_true" }
  | { cmd: "focus_false" }
  | { cmd: "reload_config" };

interface ModelState {
  hiddenApps: string[];
  configSaved: boolean;
}

class LauncherHarness {
  proc: ReturnType<typeof Bun.spawn>;
  reader: ReadableStreamDefaultReader<Uint8Array>;
  buf = "";
  decoder = new TextDecoder();
  homeDir: string;
  lastState: LauncherState | null = null;

  constructor() {
    this.homeDir = mkdtempSync(join(tmpdir(), "splatter-tear-launcher-"));
    this.proc = Bun.spawn([BIN, "--ctl-stdio"], {
      stdin: "pipe", stdout: "pipe", stderr: "pipe",
      env: { ...process.env, HOME: this.homeDir, SPLATTER_AGENT_CMD: "/nonexistent/opencode" },
    });
    this.reader = (this.proc.stdout as ReadableStream<Uint8Array>).getReader();
  }

  async send(payload: Record<string, unknown>): Promise<CtlReply> {
    const stdin = this.proc.stdin as { write: (s: string) => void; flush: () => void };
    stdin.write(JSON.stringify(payload) + "\n");
    stdin.flush();
    while (true) {
      const nl = this.buf.indexOf("\n");
      if (nl >= 0) {
        const line = this.buf.slice(0, nl);
        this.buf = this.buf.slice(nl + 1);
        const parsed = JSON.parse(line) as CtlReply;
        this.lastState = parsed.state;
        return parsed;
      }
      const chunk = await this.reader.read();
      if (chunk.done) throw new Error("splatter --ctl-stdio exited unexpectedly");
      this.buf += this.decoder.decode(chunk.value, { stream: true });
    }
  }

  close() {
    try { this.reader.cancel(); } catch {}
    try { this.proc.kill(); } catch {}
    rmSync(this.homeDir, { recursive: true, force: true });
  }
}

const app = host<LauncherHarness, Act, CtlReply, LauncherState>({
  open: () => new LauncherHarness(),
  act: (h, a) => h.send(a),
  observe: async (h) => h.lastState ?? (await h.send({ cmd: "state" })).state,
  close: (h) => h.close(),
});

const APP_SAFARI = "app:/Applications/Safari.app";
const APP_NOTES = "app:/Applications/Notes.app";
const APP_UTIL = "app:/System/Applications/Utilities/Activity Monitor.app";

export default test<Act, ModelState, { app: typeof app }>({
  id: "launcher-core-invariants",
  maxSteps: 22,
  hosts: { app },
  state: () => ({ hiddenApps: [], configSaved: false }),
  choices(): Choice<Act>[] {
    return [
      choice<Act>({ cmd: "query", query: "" }, 3),
      choice<Act>({ cmd: "query", query: "saf" }, 2),
      choice<Act>({ cmd: "query", query: "128 * 64" }, 2),
      choice<Act>({ cmd: "query", query: "= (10 + 5) / 0" }, 1),
      choice<Act>({ cmd: "query", query: "? what is blood" }, 2),
      choice<Act>({ cmd: "query", query: "create plugin uuid" }, 1),
      choice<Act>({ cmd: "query", query: "zzqqxx" }, 2),
      choice<Act>({ cmd: "move_up" }, 2),
      choice<Act>({ cmd: "move_down" }, 2),
      choice<Act>({ cmd: "select", index: 0 }, 1),
      choice<Act>({ cmd: "select", index: 5 }, 1),
      choice<Act>({ cmd: "toggle_menu" }, 3),
      choice<Act>({ cmd: "pin", id: APP_SAFARI }, 1),
      choice<Act>({ cmd: "pin", id: "" }, 1),
      choice<Act>({ cmd: "hide_item", id: APP_NOTES }, 1),
      choice<Act>({ cmd: "hide_item", id: "builtin:reset_hidden" }, 1),
      choice<Act>({ cmd: "hide_item", id: "builtin:calc" }, 1),
      choice<Act>({ cmd: "hide_item", id: "" }, 2),
      choice<Act>({ cmd: "reset_hidden" }, 1),
      choice<Act>({ cmd: "toggle_compact" }, 2),
      choice<Act>({ cmd: "set_config", key: "max_results", value: "3" }, 1),
      choice<Act>({ cmd: "set_config", key: "max_results", value: "9" }, 1),
      choice<Act>({ cmd: "set_config", key: "liquid_glass", value: "true" }, 1),
      choice<Act>({ cmd: "set_config", key: "corner_radius", value: "99" }, 1),
      choice<Act>({ cmd: "set_config", key: "corner_radius", value: "NaN" }, 1),
      choice<Act>({ cmd: "set_config", key: "glass_opacity", value: "NaN" }, 1),
      choice<Act>({ cmd: "set_config", key: "hotkey", value: "cmd+space" }, 1),
      choice<Act>({ cmd: "set_config", key: "hotkey", value: "invalid" }, 1),
      choice<Act>({ cmd: "set_config", key: "agent_model", value: "openai/gpt-5" }, 1),
      choice<Act>({ cmd: "open_settings" }, 1),
      choice<Act>({ cmd: "close_settings" }, 1),
      choice<Act>({ cmd: "show" }, 2),
      choice<Act>({ cmd: "hide" }, 1),
      choice<Act>({ cmd: "toggle" }, 2),
      choice<Act>({ cmd: "dismiss" }, 2),
      choice<Act>({ cmd: "tab" }, 2),
      choice<Act>({ cmd: "leave_ask" }, 1),
      choice<Act>({ cmd: "focus_true" }, 2),
      choice<Act>({ cmd: "focus_false" }, 2),
      choice<Act>({ cmd: "reload_config" }, 2),
    ];
  },
  act(w, a) {
    if (a.cmd === "hide_item") {
      if (a.id === APP_NOTES && !w.state.hiddenApps.includes(APP_NOTES)) {
        w.state.hiddenApps.push(APP_NOTES);
        w.state.configSaved = true;
      } else if (a.id === "") {
        const sel = w.snapshots.app.results[w.snapshots.app.selected];
        if (sel && sel.source === "app" && !w.state.hiddenApps.includes(sel.id)) {
          w.state.hiddenApps.push(sel.id);
          w.state.configSaved = true;
        }
      }
    } else if (a.cmd === "reset_hidden") {
      w.state.hiddenApps = [];
      w.state.configSaved = true;
    } else if (a.cmd === "pin" && a.id !== "") {
      w.state.hiddenApps = w.state.hiddenApps.filter((x) => x !== a.id);
      w.state.configSaved = true;
    } else if (
      a.cmd === "toggle_compact" ||
      (a.cmd === "set_config" && a.value !== "invalid" && a.value !== "NaN")
    ) {
      w.state.configSaved = true;
    }
    w.hosts.app.send(a);
  },
  reply(w, sent, raw) {
    const r = raw as CtlReply;
    if (sent.action.cmd === "reload_config" && w.state.configSaved) {
      assert(r.ok, "config-toml-roundtrip", `config mismatch: ${r.error}`);
    }
    if (sent.action.cmd === "set_config" && (sent.action.value === "invalid" || sent.action.value === "NaN")) {
      assert(!r.ok, "invalid-config-rejected", `accepted ${sent.action.key}=${sent.action.value}`);
    }
  },
  check(w) {
    const s = w.snapshots.app;
    if (s.results.length === 0) {
      expect(s.selected, "selected-zero-when-empty").toEqual(0);
    } else {
      assert(s.selected < s.results.length, "selected-in-bounds", `selected=${s.selected} len=${s.results.length}`);
    }

    const ids = s.results.map((r) => r.id);
    assert(new Set(ids).size === ids.length, "no-duplicate-result-ids", `dups in ${JSON.stringify(ids)}`);
    assert(s.results.length <= s.config.max_results && s.results.length <= 9, "respects-max-results");

    if (s.menu_open) {
      assert(s.visible, "menu-closed-when-panel-hidden");
      assert(!s.ai.active, "menu-closed-when-ai-active");
      assert(s.results.length > 0, "menu-closed-when-no-results");
    }

    if (!s.visible) {
      assert(!s.menu_open, "hidden-panel-has-no-menu");
      assert(!s.window_focused, "hidden-panel-not-focused");
    }

    for (const h of w.state.hiddenApps) {
      assert(!ids.includes(h), "hidden-item-excluded", `${h} appeared in ${JSON.stringify(ids)}`);
    }

    if (s.query.trim() === "") {
      if (s.config.compact_mode) {
        for (const r of s.results) {
          assert(r.is_favorite, "compact-empty-shows-only-favorites");
        }
      }
      const utilItem = s.results.find((r) => r.id === APP_UTIL);
      if (utilItem) assert(utilItem.is_favorite, "no-utility-clutter-in-empty-view");
    }

    if (s.query.trim() === "128 * 64") {
      assert(s.results.length > 0 && s.results[0].id === "builtin:calc" && s.results[0].title === "8192", "calc-always-first");
    }
    if (s.query.trim() === "? what is blood") {
      assert(s.results.length > 0 && s.results[0].id === "builtin:ai:ask", "ask-intent-first");
    }
    if (s.query.trim() === "create plugin uuid") {
      assert(s.results.length > 0 && s.results[0].id === "builtin:ai:create_plugin", "plugin-intent-first");
    }
  },
});
