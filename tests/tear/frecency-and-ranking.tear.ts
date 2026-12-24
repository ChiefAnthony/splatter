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
  query: string;
  results: ResultItem[];
  config: { compact_mode: boolean; max_results: number };
}

interface CtlReply { ok: boolean; error: string; state: LauncherState }

type Act =
  | { cmd: "record_use"; id: string }
  | { cmd: "reload_frecency" }
  | { cmd: "advance_day" }
  | { cmd: "pin"; id: string }
  | { cmd: "hide_item"; id: string }
  | { cmd: "reset_hidden" }
  | { cmd: "query"; query: string };

interface State {
  usedNotes: boolean;
  hiddenNotes: boolean;
  hiddenTerm: boolean;
  favNotes: boolean;
  favTerm: boolean;
}

const APP_SAFARI = "app:/Applications/Safari.app";
const APP_NOTES = "app:/Applications/Notes.app";
const APP_TERM = "app:/Applications/Terminal.app";

class FrecencyHarness {
  proc: ReturnType<typeof Bun.spawn>;
  reader: ReadableStreamDefaultReader<Uint8Array>;
  buf = "";
  decoder = new TextDecoder();
  homeDir: string;
  lastState: LauncherState | null = null;

  constructor() {
    this.homeDir = mkdtempSync(join(tmpdir(), "splatter-tear-freq-"));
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

const app = host<FrecencyHarness, Act, CtlReply, LauncherState>({
  open: () => new FrecencyHarness(),
  act: (h, a) => h.send(a),
  observe: async (h) => h.lastState ?? (await h.send({ cmd: "state" })).state,
  close: (h) => h.close(),
});

const GROUP_RANK: Record<string, number> = {
  favorites: 0,
  suggestions: 1,
  running: 2,
  apps: 3,
};

export default test<Act, State, { app: typeof app }>({
  id: "frecency-ranking-and-math",
  maxSteps: 18,
  hosts: { app },
  state: () => ({ usedNotes: false, hiddenNotes: false, hiddenTerm: false, favNotes: false, favTerm: false }),
  choices(): Choice<Act>[] {
    return [
      choice<Act>({ cmd: "record_use", id: APP_NOTES }, 3),
      choice<Act>({ cmd: "record_use", id: APP_SAFARI }, 1),
      choice<Act>({ cmd: "reload_frecency" }, 3),
      choice<Act>({ cmd: "advance_day" }, 2),
      choice<Act>({ cmd: "pin", id: APP_NOTES }, 1),
      choice<Act>({ cmd: "pin", id: APP_TERM }, 1),
      choice<Act>({ cmd: "hide_item", id: APP_NOTES }, 1),
      choice<Act>({ cmd: "hide_item", id: APP_TERM }, 1),
      choice<Act>({ cmd: "reset_hidden" }, 2),
      choice<Act>({ cmd: "query", query: "" }, 4),
      choice<Act>({ cmd: "query", query: "1e308 * 10" }, 1),
      choice<Act>({ cmd: "query", query: "1 / 0" }, 1),
      choice<Act>({ cmd: "query", query: "0 / 0" }, 1),
      choice<Act>({ cmd: "query", query: "1 % 0" }, 1),
      choice<Act>({ cmd: "query", query: "= -0" }, 1),
      choice<Act>({ cmd: "query", query: "((((((((((((((((((((1+1))))))))))))))))))))" }, 1),
      choice<Act>({ cmd: "query", query: "999999999999999999999 * 999999999999999999999" }, 1),
      choice<Act>({ cmd: "query", query: "((1+2)" }, 1),
    ];
  },
  act(w, a) {
    if (a.cmd === "record_use" && a.id === APP_NOTES) {
      w.state.usedNotes = true;
    } else if (a.cmd === "pin") {
      if (a.id === APP_NOTES) w.state.favNotes = !w.state.favNotes;
      if (a.id === APP_TERM) w.state.favTerm = !w.state.favTerm;
    } else if (a.cmd === "hide_item") {
      if (a.id === APP_NOTES) { w.state.hiddenNotes = true; w.state.favNotes = false; }
      if (a.id === APP_TERM) { w.state.hiddenTerm = true; w.state.favTerm = false; }
    } else if (a.cmd === "reset_hidden") {
      w.state.hiddenNotes = false;
      w.state.hiddenTerm = false;
    }
    w.hosts.app.send(a);
  },
  check(w) {
    const s = w.snapshots.app;
    if (s.query.trim() === "") {
      let prevRank = -1;
      for (const r of s.results) {
        const rank = GROUP_RANK[r.group] ?? 99;
        assert(rank >= prevRank, "empty-view-groups-monotonic", `group ${r.group} followed rank ${prevRank}`);
        prevRank = rank;
      }
      if (w.state.usedNotes && !w.state.hiddenNotes) {
        const notesRow = s.results.find((r) => r.id === APP_NOTES);
        assert(notesRow !== undefined, "used-app-persists-after-kv-reload");
        assert(
          notesRow!.group === "suggestions" || notesRow!.group === "favorites",
          "used-app-promoted-to-suggestions",
          `Notes in group=${notesRow!.group}`,
        );
        if (!w.state.favNotes && !w.state.favTerm && !w.state.hiddenTerm) {
          const notesIx = s.results.findIndex((r) => r.id === APP_NOTES);
          const termIx = s.results.findIndex((r) => r.id === APP_TERM);
          if (termIx >= 0) {
            assert(notesIx < termIx, "frecency-outranks-unused", `notes=${notesIx} term=${termIx}`);
          }
        }
      }
    }
    for (const r of s.results) {
      if (r.id === "builtin:calc") {
        assert(
          r.title !== "NaN" && r.title !== "inf" && r.title !== "-inf" && r.title !== "Infinity" && r.title !== "-0",
          "math-output-always-clean-finite",
          `bad calc title: ${r.title} for query ${s.query}`,
        );
      }
    }
  },
});
