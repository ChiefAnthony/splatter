import { assert, choice, expect, host, test, type Choice } from "@anomaly/tear/mbt";
import { mkdtempSync, rmSync, writeFileSync, mkdirSync, unlinkSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

const REPO_ROOT = fileURLToPath(new URL("../..", import.meta.url));
const WORKER_BIN = join(REPO_ROOT, "build/Splatter.app/Contents/MacOS/splatter-worker");
const PLUGINS_DIR = join(REPO_ROOT, "plugins");

interface WorkerResponse {
  serial: number;
  errors: string[];
  reply:
    | { Results: { items: Array<{ id: string; title: string; subtitle: string; action: Record<string, unknown> }> } }
    | { Follow: { action: Record<string, unknown> } };
}

type Act =
  | { op: "add_note"; text: string }
  | { op: "clear_notes" }
  | { op: "query_notes" }
  | { op: "switch_storage"; slot: "A" | "B" }
  | { op: "restart" }
  | { op: "bump_session" }
  | { op: "query_dynamic"; value: string }
  | { op: "edit_hot"; ver: "v1" | "v2" | "broken" | "deleted" }
  | { op: "query_hot" }
  | { op: "query_bundled"; query: string; clipboard: string };

interface State {
  notesBySlot: { A: string[]; B: string[] };
  dynBySlot: { A: string; B: string };
  slot: "A" | "B";
  hotDisk: "v1" | "v2" | "broken" | "deleted";
  hotLoaded: "v1" | "v2" | null;
  hotNeedsReload: boolean;
}

class WorkerHarness {
  proc: ReturnType<typeof Bun.spawn> | null = null;
  reader: ReadableStreamDefaultReader<Uint8Array> | null = null;
  buf = "";
  decoder = new TextDecoder();
  tmpRoot: string;
  storageA: string;
  storageB: string;
  storageSlot: "A" | "B" = "A";
  dynamicDir: string;
  hotDir: string;
  serial = 0;
  session = 1;

  constructor() {
    this.tmpRoot = mkdtempSync(join(tmpdir(), "splatter-tear-worker-"));
    this.storageA = join(this.tmpRoot, "store-a");
    this.storageB = join(this.tmpRoot, "store-b");
    this.dynamicDir = join(this.tmpRoot, "dyn-plugin");
    this.hotDir = join(this.tmpRoot, "hot-plugin");
    mkdirSync(this.storageA, { recursive: true });
    mkdirSync(this.storageB, { recursive: true });
    mkdirSync(this.dynamicDir, { recursive: true });
    mkdirSync(this.hotDir, { recursive: true });
    writeFileSync(
      join(this.dynamicDir, "plugin.toml"),
      `id = "dyn"\nname = "Dyn"\ndescription = "Dynamic"\nentry = "index.ts"\nkeyword = "dyn"\ntimeout_ms = 80\n\n[caps]\nstorage = true\n`,
    );
    writeFileSync(
      join(this.dynamicDir, "index.ts"),
      `const raw = splatter_query.trim();\n` +
        `if (raw.startsWith("dyn set ")) { splatter_storage_set("k", raw.slice(8)); }\n` +
        `const cur = splatter_storage_get("k") || "";\n` +
        `[{ id: "dyn:val", title: "val:" + cur, subtitle: cur, action: { kind: "copy", text: cur } }]\n`,
    );
    writeFileSync(
      join(this.hotDir, "plugin.toml"),
      `id = "hot"\nname = "Hot"\ndescription = "Hot"\nentry = "index.ts"\nkeyword = "hot"\ntimeout_ms = 80\n`,
    );
    this.writeHot("v1");
    this.spawnWorker();
  }

  writeHot(ver: "v1" | "v2" | "broken" | "deleted") {
    const file = join(this.hotDir, "index.ts");
    if (ver === "deleted") {
      try { unlinkSync(file); } catch {}
      return;
    }
    const code =
      ver === "broken"
        ? `const x = (((;`
        : `[{ id: "hot:ver", title: "${ver}", subtitle: "ok", action: { kind: "copy", text: "${ver}" } }]\n`;
    writeFileSync(file, code);
  }

  spawnWorker() {
    this.killWorker();
    this.buf = "";
    this.proc = Bun.spawn([WORKER_BIN], { stdin: "pipe", stdout: "pipe", stderr: "pipe" });
    this.reader = (this.proc.stdout as ReadableStream<Uint8Array>).getReader();
  }

  killWorker() {
    if (this.reader) { try { this.reader.cancel(); } catch {} this.reader = null; }
    if (this.proc) { try { this.proc.kill(); } catch {} this.proc = null; }
  }

  routeFor(id: string) {
    if (id === "scratch-notes") {
      return {
        dir: join(PLUGINS_DIR, "scratch-notes"),
        manifest: {
          id: "scratch-notes", name: "Scratch Notes", description: "Notes", entry: "index.ts",
          keyword: "note", commands: "", timeout_ms: 80, max_heap_bytes: 8388608,
          caps: { clipboard_read: false, clipboard_write: false, storage: true, open_url: false },
        },
      };
    }
    if (id === "dyn") {
      return {
        dir: this.dynamicDir,
        manifest: {
          id: "dyn", name: "Dyn", description: "Dynamic", entry: "index.ts",
          keyword: "dyn", commands: "", timeout_ms: 80, max_heap_bytes: 8388608,
          caps: { clipboard_read: false, clipboard_write: false, storage: true, open_url: false },
        },
      };
    }
    if (id === "hot") {
      return {
        dir: this.hotDir,
        manifest: {
          id: "hot", name: "Hot", description: "Hot", entry: "index.ts",
          keyword: "hot", commands: "", timeout_ms: 80, max_heap_bytes: 8388608,
          caps: { clipboard_read: false, clipboard_write: false, storage: false, open_url: false },
        },
      };
    }
    if (id === "text-tools") {
      return {
        dir: join(PLUGINS_DIR, "text-tools"),
        manifest: {
          id: "text-tools", name: "Text Tools", description: "Text", entry: "index.ts",
          keyword: "txt", commands: "", timeout_ms: 80, max_heap_bytes: 8388608,
          caps: { clipboard_read: true, clipboard_write: false, storage: false, open_url: false },
        },
      };
    }
    if (id === "dev-ids") {
      return {
        dir: join(PLUGINS_DIR, "dev-ids"),
        manifest: {
          id: "dev-ids", name: "Dev IDs", description: "Dev", entry: "index.ts",
          keyword: "", commands: "token id slug", timeout_ms: 80, max_heap_bytes: 8388608,
          caps: { clipboard_read: false, clipboard_write: false, storage: false, open_url: false },
        },
      };
    }
    return {
      dir: join(PLUGINS_DIR, "quick-search"),
      manifest: {
        id: "quick-search", name: "Quick Search", description: "Web", entry: "index.ts",
        keyword: "", commands: "g google chrome gh bl mdn", timeout_ms: 80, max_heap_bytes: 8388608,
        caps: { clipboard_read: false, clipboard_write: false, storage: false, open_url: true },
      },
    };
  }

  async send(job: Record<string, unknown>, routeIds: string[], clipboard = ""): Promise<WorkerResponse> {
    if (!this.proc || !this.reader) this.spawnWorker();
    this.serial += 1;
    const req = {
      serial: this.serial,
      session: this.session,
      storage_dir: this.storageSlot === "A" ? this.storageA : this.storageB,
      routes: routeIds.map((id) => this.routeFor(id)),
      clipboard,
      job,
    };
    const stdin = this.proc!.stdin as { write: (s: string) => void; flush: () => void };
    stdin.write(JSON.stringify(req) + "\n");
    stdin.flush();
    while (true) {
      const nl = this.buf.indexOf("\n");
      if (nl >= 0) {
        const line = this.buf.slice(0, nl);
        this.buf = this.buf.slice(nl + 1);
        return JSON.parse(line) as WorkerResponse;
      }
      const chunk = await this.reader!.read();
      if (chunk.done) throw new Error("splatter-worker exited unexpectedly");
      this.buf += this.decoder.decode(chunk.value, { stream: true });
    }
  }

  close() {
    this.killWorker();
    rmSync(this.tmpRoot, { recursive: true, force: true });
  }
}

const worker = host<WorkerHarness, Act, WorkerResponse | null, { alive: boolean }>({
  open: () => new WorkerHarness(),
  async act(h, a) {
    switch (a.op) {
      case "add_note":
        return h.send({ Run: { plugin_id: "scratch-notes", action_id: "add", payload: a.text } }, ["scratch-notes"]);
      case "clear_notes":
        return h.send({ Run: { plugin_id: "scratch-notes", action_id: "clear", payload: "" } }, ["scratch-notes"]);
      case "query_notes":
        return h.send({ Search: { query: "note" } }, ["scratch-notes"]);
      case "switch_storage":
        h.storageSlot = a.slot;
        return null;
      case "restart":
        h.spawnWorker();
        return null;
      case "bump_session":
        h.session += 1;
        return null;
      case "query_dynamic":
        return h.send({ Search: { query: a.value ? `dyn set ${a.value}` : "dyn" } }, ["dyn"]);
      case "edit_hot":
        h.writeHot(a.ver);
        return null;
      case "query_hot":
        return h.send({ Search: { query: "hot" } }, ["hot"]);
      case "query_bundled":
        return h.send({ Search: { query: a.query } }, ["quick-search", "text-tools", "dev-ids"], a.clipboard);
    }
  },
  observe: (h) => ({ alive: h.proc !== null }),
  close: (h) => h.close(),
});

export default test<Act, State, { worker: typeof worker }>({
  id: "plugin-worker-storage-reload-and-isolation",
  maxSteps: 16,
  hosts: { worker },
  state: () => ({
    notesBySlot: { A: [], B: [] },
    dynBySlot: { A: "", B: "" },
    slot: "A",
    hotDisk: "v1",
    hotLoaded: null,
    hotNeedsReload: false,
  }),
  choices(w): Choice<Act>[] {
    return [
      choice<Act>({ op: "add_note", text: "milk" }, 2),
      choice<Act>({ op: "add_note", text: "a\tb\nc\rd\\e" }, 2),
      choice<Act>({ op: "add_note", text: "" }, 1),
      choice<Act>({ op: "add_note", text: "   " }, 1),
      choice<Act>({ op: "clear_notes" }, 1),
      choice<Act>({ op: "query_notes" }, 3),
      choice<Act>({ op: "switch_storage", slot: w.state.slot === "A" ? "B" : "A" }, 2),
      choice<Act>({ op: "restart" }, 2),
      choice<Act>({ op: "bump_session" }, 2),
      choice<Act>({ op: "query_dynamic", value: "alpha" }, 2),
      choice<Act>({ op: "query_dynamic", value: "beta" }, 1),
      choice<Act>({ op: "query_dynamic", value: "" }, 3),
      choice<Act>({ op: "edit_hot", ver: "v2" }, 1),
      choice<Act>({ op: "edit_hot", ver: "v1" }, 1),
      choice<Act>({ op: "edit_hot", ver: "broken" }, 1),
      choice<Act>({ op: "edit_hot", ver: "deleted" }, 1),
      choice<Act>({ op: "query_hot" }, 2),
      choice<Act>({ op: "query_bundled", query: "txt hello world", clipboard: "clip" }, 1),
      choice<Act>({ op: "query_bundled", query: "slug Hello, World! 2026", clipboard: "" }, 1),
      choice<Act>({ op: "query_bundled", query: "gh blood/lang?a=1&b=2", clipboard: "" }, 1),
    ];
  },
  act(w, a) {
    if (a.op === "add_note") {
      if (a.text.trim().length > 0) {
        w.state.notesBySlot[w.state.slot] = [a.text, ...w.state.notesBySlot[w.state.slot]].slice(0, 50);
      }
    } else if (a.op === "clear_notes") {
      w.state.notesBySlot[w.state.slot] = [];
    } else if (a.op === "switch_storage") {
      w.state.slot = a.slot;
      w.state.hotLoaded = null;
      w.state.hotNeedsReload = false;
    } else if (a.op === "restart") {
      w.state.hotLoaded = null;
      w.state.hotNeedsReload = false;
    } else if (a.op === "query_dynamic" && a.value) {
      w.state.dynBySlot[w.state.slot] = a.value;
    } else if (a.op === "edit_hot") {
      w.state.hotDisk = a.ver;
    } else if (a.op === "bump_session") {
      w.state.hotNeedsReload = true;
    }
    w.hosts.worker.send(a);
  },
  reply(w, sent, raw) {
    if (!raw) return;
    const r = raw as WorkerResponse;
    if (sent.action.op === "query_notes") {
      expect(r.errors, "notes-no-errors").toEqual([]);
      const items = "Results" in r.reply ? r.reply.Results.items : [];
      const titles = items.filter((i) => i.id !== "scratch-notes:clear").map((i) => i.title);
      expect(titles, "notes-isolated-and-persistent").toEqual(w.state.notesBySlot[w.state.slot]);
    }
    if (sent.action.op === "query_dynamic") {
      expect(r.errors, "dyn-no-errors").toEqual([]);
      const items = "Results" in r.reply ? r.reply.Results.items : [];
      assert(items.length === 1, "dyn-returns-one-item");
      expect(items[0].subtitle, "query-storage-persists-and-isolates").toEqual(w.state.dynBySlot[w.state.slot]);
    }
    if (sent.action.op === "query_bundled") {
      expect(r.errors, "bundled-plugins-never-error").toEqual([]);
      const items = "Results" in r.reply ? r.reply.Results.items : [];
      assert(items.length > 0, "bundled-returns-results");
    }
    if (sent.action.op === "query_hot") {
      const items = "Results" in r.reply ? r.reply.Results.items : [];
      if (w.state.hotDisk === "v1" || w.state.hotDisk === "v2") {
        if (w.state.hotLoaded === null || w.state.hotNeedsReload) {
          expect(r.errors, "hot-reloads-cleanly").toEqual([]);
          assert(items.length === 1 && items[0].title === w.state.hotDisk, "hot-matches-disk-version",
            `expected ${w.state.hotDisk}, got ${items[0]?.title ?? "none"}`);
          w.state.hotLoaded = w.state.hotDisk;
        }
      }
      w.state.hotNeedsReload = false;
    }
  },
  check(w) {
    assert(w.snapshots.worker.alive, "worker-stays-alive");
  },
});
