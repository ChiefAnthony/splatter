import { assert, choice, expect, host, test, type Choice } from "@anomaly/tear/mbt";
import { mkdtempSync, rmSync, writeFileSync, mkdirSync } from "node:fs";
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

type AttackKind =
  | "spin"
  | "recurse"
  | "big_array"
  | "denied_clip"
  | "denied_storage"
  | "bad_storage_types"
  | "bad_url_scheme"
  | "denied_url"
  | "deep_json"
  | "healthy";

type Act = { op: AttackKind };

class SandboxHarness {
  proc: ReturnType<typeof Bun.spawn> | null = null;
  reader: ReadableStreamDefaultReader<Uint8Array> | null = null;
  buf = "";
  decoder = new TextDecoder();
  tmpRoot: string;
  storageDir: string;
  dirs: Record<string, string> = {};
  serial = 0;

  constructor() {
    this.tmpRoot = mkdtempSync(join(tmpdir(), "splatter-tear-sandbox-"));
    this.storageDir = join(this.tmpRoot, "store");
    mkdirSync(this.storageDir, { recursive: true });

    const plugins: Record<string, string> = {
      spin: `while (true) {} []`,
      recurse: `function f(n: number): number { return f(n + 1); } f(0); []`,
      big_array: `const a: number[] = []; for (let i = 0; i < 2500; i += 1) { a.push(i); } [{ id: "big:1", title: "" + a.length, action: { kind: "copy", text: "x" } }]`,
      denied_clip: `const c = splatter_read_clipboard(); [{ id: "clip:1", title: c, action: { kind: "copy", text: c } }]`,
      denied_storage: `splatter_storage_set("k", "v"); []`,
      bad_storage_types: `splatter_storage_set(123 as any, {} as any); []`,
      bad_url_scheme: `[
        { id: "url:js", title: "js", action: { kind: "open_url", url: "javascript:alert(1)" } },
        { id: "url:file", title: "file", action: { kind: "open_url", url: "file:///etc/passwd" } },
        { id: "url:ok", title: "ok", action: { kind: "open_url", url: "https://example.com" } }
      ]`,
      denied_url: `[{ id: "url:no", title: "no", action: { kind: "open_url", url: "https://example.com" } }]`,
      deep_json: `let s = "0"; for (let i = 0; i < 64; i += 1) { s = "[" + s + "]"; } const v = JSON.parse(s); [{ id: "j:1", title: "ok", action: { kind: "copy", text: "ok" } }]`,
    };

    for (const [id, code] of Object.entries(plugins)) {
      const dir = join(this.tmpRoot, id);
      mkdirSync(dir, { recursive: true });
      writeFileSync(join(dir, "index.ts"), code);
      this.dirs[id] = dir;
    }
    this.spawnWorker();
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

  routeFor(op: AttackKind) {
    if (op === "healthy") {
      return {
        dir: join(PLUGINS_DIR, "quick-search"),
        manifest: {
          id: "quick-search", name: "Quick Search", description: "Web", entry: "index.ts",
          keyword: "", commands: "g google chrome gh bl mdn", timeout_ms: 80, max_heap_bytes: 8388608,
          caps: { clipboard_read: false, clipboard_write: false, storage: false, open_url: true },
        },
      };
    }
    const id = op.replaceAll("_", "-");
    return {
      dir: this.dirs[op],
      manifest: {
        id,
        name: id,
        description: id,
        entry: "index.ts",
        keyword: "",
        commands: "",
        timeout_ms: 40,
        max_heap_bytes: 2097152,
        caps: {
          clipboard_read: false,
          clipboard_write: false,
          storage: op === "bad_storage_types",
          open_url: op === "bad_url_scheme",
        },
      },
    };
  }

  async run(op: AttackKind): Promise<WorkerResponse> {
    if (!this.proc || !this.reader) this.spawnWorker();
    this.serial += 1;
    const req = {
      serial: this.serial,
      session: 1,
      storage_dir: this.storageDir,
      routes: [this.routeFor(op)],
      clipboard: "SECRET_CLIPBOARD_TOKEN",
      job: { Search: { query: op === "healthy" ? "gh blood" : "trigger" } },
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
      if (chunk.done) throw new Error(`splatter-worker crashed during ${op}`);
      this.buf += this.decoder.decode(chunk.value, { stream: true });
    }
  }

  close() {
    this.killWorker();
    rmSync(this.tmpRoot, { recursive: true, force: true });
  }
}

const sandbox = host<SandboxHarness, Act, WorkerResponse, { alive: boolean }>({
  open: () => new SandboxHarness(),
  act: (h, a) => h.run(a.op),
  observe: (h) => ({ alive: h.proc !== null }),
  close: (h) => h.close(),
});

export default test<Act, Record<string, never>, { sandbox: typeof sandbox }>({
  id: "psychoscript-sandbox-isolation",
  maxSteps: 14,
  hosts: { sandbox },
  choices(): Choice<Act>[] {
    return [
      choice<Act>({ op: "spin" }, 1),
      choice<Act>({ op: "recurse" }, 1),
      choice<Act>({ op: "big_array" }, 1),
      choice<Act>({ op: "denied_clip" }, 2),
      choice<Act>({ op: "denied_storage" }, 2),
      choice<Act>({ op: "bad_storage_types" }, 1),
      choice<Act>({ op: "bad_url_scheme" }, 2),
      choice<Act>({ op: "denied_url" }, 2),
      choice<Act>({ op: "deep_json" }, 1),
      choice<Act>({ op: "healthy" }, 4),
    ];
  },
  act(w, a) {
    w.hosts.sandbox.send(a);
  },
  reply(_w, sent, raw) {
    const r = raw as WorkerResponse;
    const items = "Results" in r.reply ? r.reply.Results.items : [];
    const serialized = JSON.stringify(r);
    assert(!serialized.includes("SECRET_CLIPBOARD_TOKEN"), "no-clipboard-leak");

    switch (sent.action.op) {
      case "spin":
      case "recurse":
      case "big_array":
      case "denied_clip":
      case "denied_storage":
      case "bad_storage_types":
        assert(r.errors.length > 0, `sandbox-rejects-${sent.action.op}`);
        expect(items, `no-items-on-error-${sent.action.op}`).toEqual([]);
        break;
      case "bad_url_scheme":
        expect(r.errors, "bad-url-no-crash").toEqual([]);
        expect(items.map((i) => i.title), "unsafe-url-schemes-dropped").toEqual(["ok"]);
        break;
      case "denied_url":
        expect(r.errors, "denied-url-no-crash").toEqual([]);
        expect(items, "denied-url-dropped").toEqual([]);
        break;
      case "deep_json":
        assert(r.errors.length > 0 || items.length <= 1, "deep-json-bounded");
        break;
      case "healthy":
        expect(r.errors, "healthy-unaffected-after-attacks").toEqual([]);
        assert(items.some((i) => i.id === "quick-search:gh"), "healthy-returns-gh");
        break;
    }
  },
  check(w) {
    assert(w.snapshots.sandbox.alive, "worker-survives-all-attacks");
  },
});
