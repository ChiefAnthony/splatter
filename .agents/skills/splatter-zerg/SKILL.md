---
name: splatter-zerg
description: Mandatory Blood 0.0.21 contract, domain types, visual tokens, file-ownership fences, and verification lever for Splatter Zerg workers and Helium Queens.
---

# Splatter Zerg Contract

You are building **Splatter**, a native macOS launcher and command palette written in **Blood `0.0.21`** (`/Users/anthony/.blood/bin/blood`) with an embedded pure-Blood **Psychoscript** plugin VM, Liquid Glass + Blood-lang aesthetic (toggleable live), `Option+Space` global hotkey, instant app indexing, GPU icon atlas, KV frecency, and zero subscription clutter.

## 1. Non-Negotiable Fences

- **Own ONLY the exact files named in your task prompt.** Never edit files outside your assigned slice.
- `packages/splatter/src/model.blood`, `workspace.blood`, `package.lock`, and `opencode.json` are **frozen contracts** (only a Queen or explicit manifest task may touch `package.blood` if a new FFI symbol is required).
- Always prepend `/Users/anthony/.blood/bin` to `PATH` when running `blood`.
- **No AI slop comments:** Blood rejects `/* */`. Do NOT write explanatory `//` comments restating what code does. Keep `//` ONLY for non-obvious external macOS/ABI constraints.

## 2. Blood `0.0.21` Syntax Laws (CRITICAL — Do Not Write Rust!)

- Every file in `packages/splatter/src/` starts with `namespace splatter` (no semicolon!). Every item is visible across sibling files in `splatter`; export public APIs with `pub`.
- **NO `import` or `use` statements!** Reference stdlib and dependencies by qualified namespace: `fuzzy.Matcher`, `ui.Window`, `ui.app.Runner`, `kv.KvDb`, `toml.parse`, `walk.Walk`, `watch.Watch`, `ps.run_pure_compiled_cached`. Prelude (`Vec`, `Option`, `Result`, `Map`, `Set`, `Ordering`, `NotFound`) resolves bare.
- **No `let mut`!** All `let` bindings can be mutated locally (`let i: u64 = 0`, `i += 1`), and mutation across function calls uses explicit `mut` on parameter and call site: `fn push_item(mut xs: Vec<str>, move s: str)` called as `push_item(mut list, move item)` or `list.push(move item)` (dot-call `mut` is automatic!).
- **NEVER write `@derive(Clone)`!** Non-linear structs/enums in Blood `0.0.21` implement `Clone` automatically; `@derive(Clone)` is rejected by the compiler. Use `@derive(Eq, Show)` or `@derive(Copy, Eq, Show)`.
- **Ownership modes:** bare parameter borrows (`x: T`), `mut x: T` borrows exclusively, `move x: T` takes ownership.
- **Enums & Options & Results:** write `.Some(v)`, `.None`, `.Ok(v)`, `.Err(e)`. Pattern match with `let .Some(v) = opt else { return }` or `if opt is .Some(v) { ... }`. Nullish fallback: `opt ?? default_val`. Error propagation: `fn foo() -> str needs { std.sys.Fs } fails { std.sys.IoError }` (`needs` and `fails` go **AFTER** `-> ReturnType`!).
- **Closures:** `{ x => x + 1 }`, `{ mut v => ... }` (NEVER Rust `|x|`). Note closures are second-class (cannot be stored in struct fields).
- **Strings & Arrays:** `s.len()` (method, NOT `.len`), `"hello $name (${count + 1})"` (NO `+` operator on `str`; use `s.push(other)` or interpolation!), `x.to_u64()` / `x.to_i64()` / `x.to_f32()` (NO `as` casts!). Indexing `v[i]` traps out of bounds; prefer `v.get_view(i)` or `v.get_cloned(i)` or bounds check `i < v.len()`.
- **Tests:** Put unit tests in `<module>_tests.blood` (`namespace splatter`, `test "behavior name" { assert ... }`). Use `provide { std.sys.MemFs } { ... }` or `std.r#test.TempDir.with_prefix("splatter_")` for filesystem/KV tests. Remember `blood test` exits `2` if zero tests match, so always include real behavioral `test` blocks!

## 3. Blood-Lang + Liquid Glass Visual Tokens (`blood-lang.org`)

- Obsidian ground (opaque mode): `0x0A0A0A` (`#0a0a0a`), macOS window surface `0x191816` (`#191816`), structural hairline border `0x383531` (`#383531`), subtle card/input container `0x141414` (`#141414`).
- Signature Blood crimson accent: `0xDC1F3A` (`#dc1f3a`), lit kick crimson `0xE8324C` (`#e8324c`), deep burgundy tint `0x3A0D16` / `0x5A2236`.
- Typography ink: primary `#F2F2F2` (`0xF2F2F2`), warm source ivory `#E3E1DD` (`0xE3E1DD`), secondary `#8A8A8A` (`0x8A8A8A`), muted shortcut hint `#686868` (`0x686868`).
- **Liquid Glass mode (`cfg.liquid_glass == true`)**: `ui.Window.set_glass(mut win, knobs)` with `ui.GlassKnobs { glass_opacity: cfg.glass_opacity, frost_opacity: cfg.frost_opacity, tint_alpha: cfg.glass_tint_alpha, corner_radius: cfg.corner_radius, tint_rgb: cfg.glass_tint_rgb, style: ui.GlassStyle.Regular, appearance: ui.GlassAppearance.Dark }` and transparent/translucent root surface so native `NSGlassEffectView` / `NSVisualEffectView` shines through with a subtle Blood-burgundy sheen.
- **Opaque Blood mode (`cfg.liquid_glass == false`)**: `ui.Window.set_glass(mut win, ui.GlassKnobs.off())` and solid `#191816` / `#0A0A0A` root container with `#383531` 1pt border and `#DC1F3A` active accent bar.

## 4. Verification & Completion Protocol (MANDATORY)

Before finishing your task:
1. Run `/Users/anthony/projects/splatter/scripts/verify-slice.sh <your-file.blood> <your-file_tests.blood>` inside your worktree and fix all compiler/test errors until exit code is `0`.
2. Check `git status --short` to verify ONLY your assigned files were added/modified.
3. Commit cleanly on your worktree branch: `git add <your-files> && git commit -m "<concise imperative message>"`.
4. Notify your Helium XHigh Queen sub-orchestrator immediately:
   `rex-graph done --note "Committed <branch>: <files> verified green with verify-slice.sh (<N> tests passed)."`
