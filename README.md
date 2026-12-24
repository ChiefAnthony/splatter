# Build Splatter on macOS

Install [Blood](https://github.com/anomalyco/blood) 0.0.21 and the Xcode command line tools.
Run `./scripts/bundle-app.sh` to build, sign, and smoke-test `build/Splatter.app`.

Run `./scripts/install-app.sh` to build it, copy it to `~/Applications` and open it. Option+Space shows and
hides the panel while Splatter is running. Press ⌘, in the panel to
open Settings, where you can change the shortcut, the surface and the corner radius. For ⌘Space, first turn
off the Spotlight shortcut in System Settings > Keyboard > Keyboard Shortcuts. ⌘K lists the actions for the
selected result.

To draw every screen to PNG files without opening a window, run `splatter --snapshot DIR` from the checkout.

To check the workspace and run the tests:

```sh
blood check
blood test
./scripts/verify-worker.sh
```

## Plugins

App search, the calculator and built-in commands run in the launcher. Plugins run in a separate
`splatter-worker` process, which starts on the first plugin query and exits after 30 idle seconds.
A plugin with an empty `keyword` receives every query except calculations and the start of an app name.
List words in `commands` (for example `commands = "gh mdn"`) to receive those queries as well.

Run `./scripts/bundle-app.sh --minimal` to build `build/Splatter Core.app` without plugins.

Splatter vendors [Psychoscript](https://github.com/anomalyco/psychoscript) in
`packages/psychoscript/`, including the TypeScript compiler changes and tests.
