import { assert, choice, host, test, type Choice } from "@anomaly/tear/mbt";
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
  config: {
    liquid_glass: boolean; compact_mode: boolean; corner_radius: number; glass_opacity: number;
    max_results: number; hotkey: string; plugins_dir: string; agent_cmd: string; agent_model: string;
    repo_dir: string; favorites_count: number; hidden_count: number;
  };
}

interface CtlReply { ok: boolean; error: string; state: LauncherState }

type Act =
  | { cmd: "pin"; id: string }
  | { cmd: "hide_item"; id: string }
  | { cmd: "reset_hidden" }
  | { cmd: "query"; query: string }
  | { cmd: "set_config"; key: string; value: string }
  | { cmd: "reload_config" };

const APP_SAFARI = "app:/Applications/Safari.app";
const APP_NOTES = "app:/Applications/Notes.app";

class CfgHarness {
  proc: ReturnType<typeof Bun.spawn>;
  reader: ReadableStreamDefaultReader<Uint8Array>;
  buf = "";
  decoder = new TextDecoder();
  homeDir: string;
  lastState: LauncherState | null = null;

  constructor() {
    this.homeDir = mkdtempSync(join(tmpdir(), "splatter-tear-cfg-"));
    this.proc = Bun.spawn([BIN, "--ctl-stdio"], {
      stdin: "pipe", stdout: "pipe", stderr: "pipe",
      env: { ...process.env, HOME: this.homeDir },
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

const app = host<CfgHarness, Act, CtlReply, LauncherState>({
  open: () => new CfgHarness(),
  act: (h, a) => h.send(a),
  observe: async (h) => h.lastState ?? (await h.send({ cmd: "state" })).state,
  close: (h) => h.close(),
});

export default test<Act, { configSaved: boolean }, { app: typeof app }>({
  id: "config-favorites-hidden-and-bounds",
  maxSteps: 14,
  hosts: { app },
  state: () => ({ configSaved: false }),
  choices(): Choice<Act>[] {
    return [
      choice<Act>({ cmd: "pin", id: APP_SAFARI }, 2),
      choice<Act>({ cmd: "pin", id: APP_NOTES }, 2),
      choice<Act>({ cmd: "hide_item", id: APP_SAFARI }, 2),
      choice<Act>({ cmd: "hide_item", id: APP_NOTES }, 2),
      choice<Act>({ cmd: "reset_hidden" }, 1),
      choice<Act>({ cmd: "query", query: "" }, 3),
      choice<Act>({ cmd: "set_config", key: "max_results", value: "0" }, 1),
      choice<Act>({ cmd: "set_config", key: "max_results", value: "100" }, 1),
      choice<Act>({ cmd: "set_config", key: "corner_radius", value: "-5" }, 1),
      choice<Act>({ cmd: "set_config", key: "glass_opacity", value: "-1" }, 1),
      choice<Act>({ cmd: "set_config", key: "glass_opacity", value: "2.5" }, 1),
      choice<Act>({ cmd: "set_config", key: "plugins_dir", value: `/tmp/"quoted"\\dir` }, 1),
      choice<Act>({ cmd: "set_config", key: "agent_cmd", value: `"/bin/echo" --x` }, 1),
      choice<Act>({ cmd: "reload_config" }, 2),
    ];
  },
  act(w, a) {
    if (a.cmd !== "query" && a.cmd !== "reload_config") {
      w.state.configSaved = true;
    }
    w.hosts.app.send(a);
  },
  reply(w, sent, raw) {
    const r = raw as CtlReply;
    if (sent.action.cmd === "reload_config" && w.state.configSaved) {
      assert(r.ok, "config-toml-roundtrips-special-chars", `mismatch: ${r.error}`);
    }
  },
  check(w) {
    const s = w.snapshots.app;
    assert(s.config.corner_radius >= 0 && s.config.corner_radius <= 24, "corner-radius-clamped");
    assert(s.config.glass_opacity >= 0 && s.config.glass_opacity <= 1, "glass-opacity-clamped");
    assert(s.config.max_results >= 3 && s.config.max_results <= 9, "max-results-clamped");

    if (s.query.trim() === "") {
      const visibleFavs = s.results.filter((r) => r.group === "favorites").length;
      assert(
        visibleFavs === s.config.favorites_count,
        "all-favorites-visible-not-shadowed-by-hidden",
        `favorites_count=${s.config.favorites_count} but visible favorites=${visibleFavs}`,
      );
    }
  },
});
