<h1><img src="docs/images/hero.png" width="100%" alt="Splatter, a Mac launcher written in Blood."></h1>

<img src="docs/images/launcher.png" width="100%" alt="The panel before typing: three favorite apps, then the running apps, with Calendar selected in red.">

## Features

- Fuzzy app search, ranked by what you open most
- Calculator that copies the answer on Return
- Web search with `g`, `gh`, `bl` and `mdn`
- Scratch notes saved on your Mac
- Favorites, and a way to hide apps you never open
- Ask AI through a managed headless OpenCode engine with streaming replies and model/effort selection
- Sign into Claude Agent, OpenAI / ChatGPT, Google AI, OpenCode, Anthropic, Gemini, and GitHub Copilot inside Settings > AI
- AI requests keep running after you close the panel
- Have OpenCode write plugins with `create plugin <description>`
- TypeScript plugins that run in a sandbox
- Compact mode that shows only the search bar
- A solid or glass look
- Scriptable through `./scripts/splatter-ctl`

<p>
<img src="docs/images/search.png" width="49%" alt="Results for &quot;se&quot; grouped into applications, web and commands, with the matching letters in red.">
<img src="docs/images/calculator-web.png" width="49%" alt="1840 * 1.0825 answered with 1991.8 in a large red block, above a GitHub search for &quot;blood&quot;.">
</p>

<p>
<img src="docs/images/ask.png" width="49%" alt="Two panels. The top one shows the question &quot;why is the sky blue&quot;, a red heartbeat trace, and rows for going back to search and cancelling the request. The bottom one shows the answer and a row to copy it.">
<img src="docs/images/models.png" width="49%" alt="The model list with DeepSeek V4.1 Flash selected, and an effort row reading low, high and max with high selected.">
</p>

<img src="docs/images/actions.png" width="100%" alt="The actions menu for Calendar: open, remove from favorites, hide from results.">

<img src="docs/images/settings.png" width="100%" alt="Settings, with the general tab on the left and the appearance tab on the right.">

## Install

Requires macOS 15 or later on Apple Silicon. Web links open in Google Chrome. AI features use [OpenCode](https://opencode.ai); you can install its headless engine and sign into your providers directly from **Settings > AI** (`Cmd+,`).

### Homebrew

```sh
brew install --cask ChiefAnthony/splatter/splatter
```

Homebrew asks you to confirm trusting the cask the first time. Installs `Splatter.app` into `/Applications` and links the `splatter` CLI into your Homebrew `bin` directory.

### Shell installer

```sh
curl -fsSL https://raw.githubusercontent.com/ChiefAnthony/splatter/master/scripts/install.sh | sh
```

Downloads the latest release, verifies its SHA-256 checksum, installs `Splatter.app`, links the `splatter` CLI, and opens the app.

### Direct download

Download `Splatter-0.2.0-macos-arm64.dmg` from [GitHub Releases](https://github.com/ChiefAnthony/splatter/releases/latest) and drag `Splatter.app` into Applications. Because releases are ad-hoc signed, run `xattr -dr com.apple.quarantine /Applications/Splatter.app` if macOS Gatekeeper blocks the first launch.

### Build from source

You need [Blood](https://github.com/anomalyco/blood) 0.0.21 and the Xcode command line tools.

```sh
git clone https://github.com/ChiefAnthony/splatter.git
cd splatter
./scripts/install-app.sh
```

OpenCode runs with `--auto`, so it can edit files and run commands without asking.

## Keys

| Key | Does |
| --- | --- |
| Option+Space | show or hide |
| Up / Down | move |
| Return | open or copy |
| Tab | ask AI or reopen a request |
| Shift+Tab | pick model and effort, in ask mode |
| Cmd+. | cancel request |
| Cmd+1 to Cmd+9 | open that row |
| Cmd+K | actions |
| Cmd+P | toggle favorite |
| Cmd+Delete | hide app |
| Cmd+Shift+C | compact mode |
| Cmd+, | Settings |
| Esc | back or hide |

## Plugins

A plugin is a folder with a `plugin.toml` and an `index.ts` in `~/.config/splatter/plugins`. See the bundled ones in [plugins](plugins).

Known issue: Text Tools shows nothing yet and Dev IDs & Converters shows only some of its results.

## Development

```sh
blood check
blood test
blood lint
./scripts/verify-worker.sh
```

See [AGENTS.md](AGENTS.md).

## License

[MIT](LICENSE). The bundled OpenMono font is under the [SIL Open Font License](assets/fonts/OpenMono-OFL.txt). Not an official Blood project.
