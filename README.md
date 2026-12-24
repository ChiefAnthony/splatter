<h1><img src="docs/images/hero.png" width="100%" alt="Splatter, written in Blood. Opens on Option+Space, does the math, then gets out of your way."></h1>

Splatter is a launcher for macOS, written in [Blood](https://github.com/anomalyco/blood). Press Option+Space, type a few letters and press Return to open what you were looking for. It is at version 0.1.0 and there is no prebuilt download, so you [build it yourself](#install).

<img src="docs/images/launcher.png" width="100%" alt="The panel before typing: three favorite apps, then the running apps, with Calendar selected in red.">

Before you type, the panel lists your favorites, then the apps you use often and recently, then whatever is running. A small line under an icon means the app is running.

## Search

<p>
<img src="docs/images/search.png" width="49%" alt="Results for &quot;se&quot; grouped into applications, web and commands, with the matching letters in red.">
<img src="docs/images/calculator-web.png" width="49%" alt="1840 * 1.0825 answered with 1991.8 in a large red block, above a GitHub search for &quot;blood&quot;.">
</p>

Typing runs a fuzzy search over your apps and the built-in commands. Matching letters show up in red, and on the selected row they are underlined. Splatter groups results into applications, web and commands. It ranks them partly by how often and how recently you opened each one.

## Calculator

Type arithmetic and the answer replaces the result list. It handles `+ - * / %` and parentheses. Return copies the result.

## Web search and notes

Start a query with one of these keywords to choose where it goes.

| Keyword | Searches |
| --- | --- |
| `g` | Google |
| `gh` | GitHub |
| `bl` | the Blood docs |
| `mdn` | MDN |

Other text gets a Google search result too. Links open in Google Chrome, which has to be in `/Applications`.

For a scratch note, type `note buy milk` and pick the "Save note" row. Splatter saves it on your Mac. Type `note` to list your notes, then pick one to copy it. It keeps the latest 50.

## Actions

<img src="docs/images/actions.png" width="100%" alt="The actions menu for Calendar: open, remove from favorites, hide from results.">

Cmd+K lists what you can do with the selected result. For an app you can open it, add it to favorites or remove it, or hide it from results. The app survives that last one.

## Ask AI and plugin authoring

Splatter can pass a query to [OpenCode](https://opencode.ai) from the search bar.

- Type `? <question>`, `ask <question>`, or `ai <question>`, or press `Tab` on any query to ask OpenCode inline.
- Type `create plugin <description>`, `new plugin <description>`, or `plugin <description>` to have OpenCode
  write a Psychoscript plugin into `~/.config/splatter/plugins/` and reload plugins automatically.
- Type `modify splatter <request>` or `edit splatter <request>` to have OpenCode modify your local Splatter
  checkout using `AGENTS.md` and `.agents/skills/splatter-dev/SKILL.md`.

Optional `~/.config/splatter/config.toml` keys:

```toml
agent_cmd = ""      # optional path to opencode binary
agent_model = ""    # optional provider/model override
repo_dir = ""       # optional path to your Splatter checkout for self-modification
```

## Compact mode

<img src="docs/images/compact.png" width="100%" alt="Compact mode, showing only the search bar.">

Compact mode shrinks the empty panel to the search bar. Toggle it with Cmd+Shift+C.

## Settings

<img src="docs/images/settings.png" width="100%" alt="Settings, with the general tab on the left and the appearance tab on the right.">

Press `Cmd+,` to open Settings. You can change the shortcut, the number of results, the corner radius and compact mode, and pick a solid or glass surface. Settings also has your hidden apps and the list of plugins. Splatter saves it all in `~/.config/splatter/config.toml`.

To open Splatter with Cmd+Space, first turn off the Spotlight shortcut in System Settings > Keyboard > Keyboard Shortcuts. Then set the shortcut in Splatter's settings.

## Install

You need [Blood](https://github.com/anomalyco/blood) 0.0.21 and the Xcode command line tools.

```sh
git clone https://github.com/ChiefAnthony/splatter.git
cd splatter
./scripts/install-app.sh
```

The script builds Splatter, copies it to `~/Applications` and opens it. Option+Space shows and hides the panel while Splatter is running.

To build, sign and smoke-test `build/Splatter.app` without installing it, run `./scripts/bundle-app.sh`. Add `--minimal` to build `build/Splatter Core.app`, which has no plugins.

## Keys

| Key | Does |
| --- | --- |
| Option+Space | show or hide the panel |
| Up / Down | move the selection |
| Return | open the selected result, or copy it |
| Tab | ask OpenCode AI inline (or start a `? ` prompt when empty) |
| Cmd+1 to Cmd+9 | open that row |
| Cmd+K | list actions for the selected result |
| Cmd+P | add or remove a favorite |
| Cmd+Delete | hide an app from results |
| Cmd+Shift+C | toggle compact mode |
| Cmd+, | open Settings |
| Esc | close |

## Plugins

A plugin is a folder with a `plugin.toml` and an `index.ts`. Put it in `~/.config/splatter/plugins`. This one copies your text in capitals.

`plugin.toml`

```toml
id = "shout"
name = "Shout"
description = "Copies text in capitals"
entry = "index.ts"
keyword = "shout"
timeout_ms = 80
```

`index.ts`

```ts
const text = splatter_query.trim().slice(5).trim();
[{ id: "shout:copy", title: "shout " + text, subtitle: "Copy in capitals", action: { kind: "copy", text: text.toUpperCase() } }]
```

Plugins run in a separate process on [Psychoscript](https://github.com/anomalyco/psychoscript). The process starts on the first plugin query and exits after 30 idle seconds. Each plugin has a time limit. To read the clipboard, use storage or open links, a plugin has to declare that access in `plugin.toml`.

A plugin with an empty `keyword` receives every query except calculations and the start of an app name. To receive those queries too, list words in `commands`, such as `commands = "gh mdn"`.

Splatter ships with Quick Search, Scratch Notes, Dev IDs & Converters and Text Tools.

**Known issue.** The launcher filters plugin results by matching each title against the full query. Because of this, Text Tools shows nothing yet and Dev IDs & Converters shows only some of its results. The example above avoids it by starting the title with `shout`.

## Agent control

A running Splatter instance exposes an owner-only local Unix socket at `~/.local/share/splatter/control.sock`
or `$SPLATTER_CTL_SOCK`. Agents and scripts can inspect state, drive queries, reload plugins, change config,
and capture live PNG screenshots with `./scripts/splatter-ctl` or `Splatter --ctl`:

```sh
./scripts/splatter-ctl state
./scripts/splatter-ctl query "128 * 64"
./scripts/splatter-ctl screenshot /tmp/splatter.png
./scripts/splatter-ctl reload
```

## Development

The app is Blood, with a small Objective-C layer that calls the macOS APIs. The repo vendors Psychoscript in `packages/psychoscript/`, including the TypeScript compiler changes and tests.

To check the workspace and run the tests:

```sh
blood check
blood test
blood lint
./scripts/verify-worker.sh
```

To draw every screen to PNG files without opening a window, run `splatter --snapshot DIR` from the checkout.

## License

Splatter is under the [MIT license](LICENSE). The bundled OpenMono font is under the [SIL Open Font License](assets/fonts/OpenMono-OFL.txt).

[blood-lang.org](https://blood-lang.org) inspired the look. Splatter is not an official Blood project.
