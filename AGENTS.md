# Splatter agent guide

Splatter is a native macOS launcher and command palette written in Blood 0.0.21 with an embedded Psychoscript plugin runtime.
Read `.agents/skills/splatter-dev/SKILL.md` when making code changes, authoring plugins, or driving a running Splatter instance.

## Workspace layout

- `packages/splatter`: macOS launcher UI, search ranking, frecency store, TOML config, settings window, OpenCode runner, and local Unix control server.
- `packages/plugin_api`: shared manifest parser, route discovery, and IPC message types.
- `packages/plugin_worker`: out-of-process `splatter-worker` binary that executes sandboxed Psychoscript plugins.
- `packages/psychoscript`: vendored pure-Blood TypeScript and JavaScript engine used for plugins.
- `plugins`: bundled first-party plugins copied into `Splatter.app/Contents/Resources/plugins`.
- `scripts`: build, bundle, install, snapshot, worker verification, and `splatter-ctl` helper scripts.

## Design and safety rules

- Keep the existing Blood-lang launcher aesthetic in `packages/splatter/src/panel.blood`, `theme.blood`, and `settings.blood` unless the user explicitly asks to change it.
- Keep plugins strictly sandboxed. Never permit `Action.RunAi`, `Action.LaunchApp`, or `Action.QuitApp` from plugin replies in `packages/splatter/src/plugin_client.blood`.
- Only a click in Settings may approve a plugin. Never add approval to the control socket, and keep Ask sandboxed away from Splatter's data, config and socket.
- Keep the local control socket owner-only (`0600`) and free of network listeners.
- Keep the repository clean for public use: no personal absolute paths, no machine-local MCP servers, and no secrets.

## Verification commands

Run these from the repository root with Blood 0.0.21 on `PATH` (default install location `$HOME/.blood/bin`):

```sh
blood check
blood test
blood lint
./scripts/verify-worker.sh
./scripts/verify-ask-sandbox.sh
./scripts/bundle-app.sh
```

Render offscreen UI PNGs without opening a desktop window:

```sh
blood run -- --snapshot /tmp/splatter-snapshots
```

## Driving a running instance

When `Splatter.app` is running, it listens on `$HOME/.local/share/splatter/control.sock` or `$SPLATTER_CTL_SOCK`.
Drive it with `./scripts/splatter-ctl`:

```sh
./scripts/splatter-ctl state
./scripts/splatter-ctl show
./scripts/splatter-ctl query "128 * 64"
./scripts/splatter-ctl select 0
./scripts/splatter-ctl activate
./scripts/splatter-ctl reload
./scripts/splatter-ctl screenshot /tmp/splatter.png
./scripts/splatter-ctl ask "what is blood?"
./scripts/splatter-ctl create-plugin "unix timestamp converter"
./scripts/splatter-ctl setup open
./scripts/splatter-ctl set-config liquid_glass true
```
