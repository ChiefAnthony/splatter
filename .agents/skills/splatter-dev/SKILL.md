---
name: splatter-dev
description: Develop, verify, extend, and drive Splatter on macOS with Blood 0.0.21, Psychoscript plugins, and the live control socket.
---

# Splatter development and self-modification

Use this skill when editing Splatter source code, creating Psychoscript plugins, or driving and verifying a running Splatter instance.

## Architecture map

- `packages/splatter/src/main.blood`: desktop runner loop, event dispatch, control socket integration, OpenCode completion handling, and CLI modes (`--ctl`, `--snapshot`, `--smoke`).
- `packages/splatter/src/panel.blood`: launcher state machine, keyboard bindings, inline Ask AI view, and Blood-lang UI rendering.
- `packages/splatter/src/core_runtime.blood`: catalog assembly, inline math and AI intent injection, frecency persistence, and action execution.
- `packages/splatter/src/agent.blood`: AI prefix detection, OpenCode prompt builders, and response wrapping.
- `packages/splatter/src/control.blood`: typed JSON control protocol and CLI argument builder.
- `packages/splatter/c/control_bridge.m`: owner-only `AF_UNIX` control server and client bridge.
- `packages/splatter/c/agent_bridge.m`: non-blocking `opencode run` subprocess bridge with cancellation and ANSI stripping.
- `packages/splatter/c/plugin_bridge.m`: out-of-process `splatter-worker` bridge.
- `packages/splatter/c/splatter_mac.m`: macOS AppKit, CoreGraphics, clipboard, bundle metadata, and floating panel hardening.
- `packages/plugin_worker/src/plugins_host.blood`: Psychoscript host bindings and plugin capability enforcement.

## Blood 0.0.21 conventions

- Use `blood test` during iteration, then run `blood check`, `blood lint`, `./scripts/verify-worker.sh`, and `./scripts/bundle-app.sh` before finishing.
- Keep comments focused on external OS or ABI constraints.
- In Blood 0.0.21, use `if value is .Some(x)` instead of `if let`, avoid `let mut`, and use `Set<str>` when checking membership against a slice.
- Do not add `pub fn` helpers that have no production caller, because `blood lint` checks `unwired_export`.

## Live control protocol

Splatter accepts newline-delimited JSON requests on `$HOME/.local/share/splatter/control.sock` or `$SPLATTER_CTL_SOCK`.
Every response returns `{"ok":bool,"error":str,"path":str,"state":{...}}`.

Supported CLI commands via `./scripts/splatter-ctl`:

- `state`: inspect visibility, focus, query, selection, results, loaded plugins, AI state, and config.
- `show`, `hide`, `toggle`: control panel visibility.
- `query <text>`: set the search query and refresh results and plugin search.
- `select <index>` and `activate [index]`: choose or run a result or AI action row.
- `pin [item_id]`, `hide-item [item_id]`, `reset-hidden`: manage favorites and hidden items.
- `reload`: rescan applications and reload all plugins.
- `settings [open|close]` and `menu`: open or close settings or toggle the actions menu.
- `set-config <key> <value>`: update `liquid_glass`, `compact_mode`, `corner_radius`, `glass_opacity`, `max_results`, `hotkey`, `plugins_dir`, `agent_cmd`, or `agent_model` and persist `config.toml`.
- `setup [open|next|back|close]`: open or step through first-run setup.
- `screenshot <path> [launcher|settings|setup]`: save a PNG of a live window.
- `ask <prompt>`, `create-plugin <desc>`, `modify <request>`, `cancel-ai`, `clear-ai`: drive inline OpenCode workflows.
- `revoke-plugin <id>`: take back a plugin's approval. Approving is refused here and only works in Settings.
- `raw <json>`: send a raw JSON object directly.

## Psychoscript plugin contract

User plugins live in `$HOME/.config/splatter/plugins/<plugin-id>/` or the configured `plugins_dir`.
Each plugin directory contains `plugin.toml` and `index.ts`.

Example `plugin.toml`:

```toml
id = "unix-time"
name = "Unix Time"
description = "Convert Unix timestamps and ISO dates"
entry = "index.ts"
keyword = "ts"
commands = "ts epoch"
timeout_ms = 80

[caps]
clipboard_read = false
clipboard_write = false
storage = false
open_url = false
```

Rules for `index.ts`:

- No `import` statements, no Node or Bun APIs, and no network access.
- Available globals: `splatter_query`, `splatter_mode` (`"query"` or `"action"`), `splatter_action_id`, and `splatter_payload`.
- Optional capability-gated host functions: `splatter_read_clipboard()`, `splatter_storage_get(key)`, and `splatter_storage_set(key, value)`.
- The final expression is the return value:
  - In `"query"` mode, return an array of `{ id, title, subtitle?, keywords?, action }`.
  - In `"action"` mode, return a single `action` object.
- Valid `action` objects:
  - `{ kind: "copy", text: string }`
  - `{ kind: "open_url", url: "https://..." }` when `open_url = true`
  - `{ kind: "run", actionId: string, payload?: string }`

After creating or editing a plugin, run `./scripts/splatter-ctl reload` or `Reload Applications` in Splatter, then verify the plugin appears in `./scripts/splatter-ctl state` and returns results for its trigger query.
