# remoo — Roadmap

Work items are listed in dependency order. Each is sized for one `/spec-and-dev` cycle and has a seed prompt in [`roadmap/`](roadmap/). Decisions are referenced by number (D1–D15) from [decisions.md](decisions.md).

## How to run an item

1. Read [decisions.md](decisions.md).
2. Pick the first item below whose status is ☐ and whose dependencies are all ☑.
3. Run `/spec-and-dev docs/roadmap/NN-slug.md`. The seed becomes the starting prompt for Phase 1, and its open questions drive the requirements interview.
4. When the cycle finishes, change the item's status here from ☐ to ☑ (and add the date). If the cycle changed a decision, update `decisions.md` in the same commit.

A seed with a "Before anything else" section depends on something outside remoo that changes quickly: do that recheck before the interview, even if the seed looks current.

Spike items (02, and the spikes inside 07, 12 and 15) exist to retire risks before the work that depends on them. Their output can change a decision; if it does, amend `decisions.md` before starting the dependent item. Spike code is throwaway and lives in `spikes/`, which git ignores; the results are committed to `docs/spikes/`. A spike that needs CI is force-added (`git add -f`) on a branch that is never merged.

## Overview

| # | Item | Tier | Depends on | Status |
|---|---|---|---|---|
| 01 | [Scaffold and build matrix](roadmap/01-scaffold.md) | MVP | — | ☑ 2026-11-23 |
| 02 | [Spike: terminal graphics throughput](roadmap/02-spike-terminal-graphics.md) | MVP | 01 | ☑ 2026-11-24 |
| 03 | [libretro host and test core](roadmap/03-libretro-host-and-test-core.md) | MVP | 01 | ☑ 2026-11-24 |
| 04 | [Renderers](roadmap/04-renderers.md) | MVP | 02, 03 | ☑ 2026-11-24 |
| 05 | [Play loop](roadmap/05-play-loop.md) | MVP | 03, 04 | ☑ 2026-11-25 |
| 06 | [Keyboard input and modes](roadmap/06-keyboard-input-and-modes.md) | MVP | 05 | ☑ 2026-11-27 |
| 07 | [Core acquisition](roadmap/07-core-acquisition.md) | MVP | 01, 03 | ☑ 2026-11-29 |
| 08 | [TUI shell and ROM browser](roadmap/08-tui-shell-and-rom-browser.md) | MVP | 05, 06, 07 | ☑ |
| 09 | [Audio](roadmap/09-audio.md) | MVP | 05 | ☑ 2026-12-04 |
| 10 | [Config (Lua)](roadmap/10-config.md) | MVP | 05, 06, 08 | ☑ 2026-12-08 |
| 11 | [Game control mapping](roadmap/11-game-control-mapping.md) | MVP | 06, 10 | ☑ 2026-12-09 |
| 25 | [Persistence](roadmap/25-persistence.md) | MVP | 10 | ☑ 2026-12-12 |
| 12 | [Control protocol and registry](roadmap/12-control-protocol-and-registry.md) | next | 05 | ☑ 2026-12-22 |
| 13 | [Attach / detach viewer](roadmap/13-attach-detach-viewer.md) | next | 09, 12 | ☑ 2026-12-28 |
| 14 | [Command palette](roadmap/14-sessions-and-command-palette.md) | next | 08, 12, 13 | ☑ 2026-12-29 |
| 30 | [Rex plugin](roadmap/30-rex-plugin.md) | next | 12, 13 | ☐ |
| 15 | [Gamepad](roadmap/15-gamepad.md) | next | 11 | ☑ 2026-12-31 |
| 16 | [Release pipeline](roadmap/16-release-pipeline.md) | next | 01 | ☐ |
| 17 | [Sixel renderer](roadmap/17-sixel-renderer.md) | later | 04 | ☐ |
| 18 | [Python client](roadmap/18-python-client.md) | later | 12, 29 | ☐ |
| 19 | [libremoo embed](roadmap/19-libremoo-embed.md) | later | 12 | ☐ |
| 20 | [Packaging](roadmap/20-packaging.md) | later | 16 | ☐ |
| 21 | [More systems](roadmap/21-more-systems.md) | later | 03, 07, 11, 15 | ☐ |
| 22 | [Multi-instance input broadcast](roadmap/22-multi-instance-input-broadcast.md) | later | 12, 13, 14 | ☐ |
| 23 | [Zipped ROMs](roadmap/23-zipped-roms.md) | later | 08 | ☐ |
| 24 | [Crisp scaling](roadmap/24-crisp-scaling.md) | next | 04 | ☑ 2026-12-29 |
| 26 | [Status line truncation](roadmap/26-status-line-truncation.md) | next | 06 | ☐ |
| 27 | [Lua scripting API](roadmap/27-lua-scripting-api.md) | later | 10, 12, 29 | ☐ |
| 28 | [First-run config offer](roadmap/28-first-run-config-offer.md) | next | 10, 11 | ☐ |
| 29 | [Memory by bus address](roadmap/29-memory-bus-addressing.md) | next | 12 | ☑ 2026-12-24 |
| 31 | [Saves on slow disks](roadmap/31-saves-on-slow-disks.md) | next | 12, 25 | ☐ |
| 32 | [Memory view](roadmap/32-memory-view.md) | next | 12, 13, 14, 29 | ☐ |
| 33 | [Memory editor](roadmap/33-memory-editor.md) | later | 29, 32 | ☐ |
| 34 | [Core explorer](roadmap/34-core-explorer.md) | next | 07, 08, 14 | ☐ |
| 35 | [Desktop app](roadmap/35-desktop-app.md) | later | 08, 13, 15, 16, 20 | ☐ |

---

## MVP — playable SNES / NES / GB in a terminal

### 01 · Scaffold and build matrix
- **Goal:** a repo that builds an empty `remoo` binary for all six targets and runs tests in CI.
- **Scope:** `mise.toml` (Zig 0.17.1); `build.zig` + `build.zig.zon` with the 6-target matrix (glibc 2.28, `win10_rs4`); vendored `libretro.h`; file logging with `--verbose`; GitHub Actions using mise-action that cross-compiles every target and runs `zig build test` on native runners; `.gitignore`.
- **Decisions:** D1, D2, D12, D13, D14.
- **Acceptance sketch:** `mise install && zig build` succeeds locally. CI is green, with artifacts for all six targets. `remoo --version` runs. Logs go to the platform log path, never to stdout.
- **Seed:** [roadmap/01-scaffold.md](roadmap/01-scaffold.md)

### 02 · Spike: terminal graphics throughput
- **Goal:** numbers that confirm or revise D7 before the renderers are built.
- **Scope:** a throwaway benchmark of kitty graphics (inline, inline+zlib, temp file, shared memory) and half-block at 60 fps in Ghostty, kitty, WezTerm and Rex. Prototype terminal capability detection.
- **Decisions:** D7, D9 (keyboard-protocol detection).
- **Acceptance sketch:** a results table (fps achieved, CPU, bytes/s per terminal × transport) in `docs/spikes/02-terminal-graphics.md`, and a recommended default renderer per terminal. `decisions.md` is amended if the results disagree with D7.
- **Seed:** [roadmap/02-spike-terminal-graphics.md](roadmap/02-spike-terminal-graphics.md)

### 03 · libretro host and test core
- **Goal:** load a core, run it headless, and get correct pixels out.
- **Scope:** a Zig test core (pattern video, a tone, echoed input, SRAM, serialize); the host (`std.DynLib` load, a minimal set of environment callbacks, conversion of the three pixel formats); `remoo run --headless --frames N --dump-ppm`.
- **Decisions:** D3, D14.
- **Acceptance sketch:** the test core runs N frames and its PPM matches a golden image. Pixel-format unit tests pass. A real nightly snes9x core, loaded by local path, runs a ROM headless.
- **Seed:** [roadmap/03-libretro-host-and-test-core.md](roadmap/03-libretro-host-and-test-core.md)

### 04 · Renderers
- **Goal:** the production renderer interface with three backends.
- **Scope:** the renderer interface; automatic detection plus an override flag; kitty graphics, double-buffered, with a per-terminal transport order (default shared memory → file → inline zlib; inline zlib first in Rex); half-block that redraws only changed cells; ASCII. Golden-image tests and a throughput benchmark per renderer.
- **Decisions:** D7, D14.
- **Acceptance sketch:** each backend renders the test core correctly (golden output). Detection picks the expected backend in each tier-1 terminal. The benchmark meets the targets set by 02.
- **Seed:** [roadmap/04-renderers.md](roadmap/04-renderers.md)

### 05 · Play loop
- **Goal:** `remoo play <rom> --core <path>` shows a running game.
- **Scope:** wall-clock pacing; pause / fast-forward / slow motion / step; presentation decoupled from emulation (frameskip, per-viewer fps); resize handling; the stats overlay. No control socket yet (that comes in 12).
- **Decisions:** D5, D8, D13.
- **Acceptance sketch:** the test core holds 60.0 emulated fps at 1×. N× speed and unthrottled mode work. The overlay shows emulated fps, presented fps and bytes/s. Resizing the terminal doesn't crash or corrupt the display.
- **Seed:** [roadmap/05-play-loop.md](roadmap/05-play-loop.md)

### 06 · Keyboard input and modes
- **Goal:** play with the keyboard, and switch between game mode and TUI mode.
- **Scope:** the kitty keyboard protocol; Windows console input; timeout-based key-release fallback with a warning; the leader key (Esc with the kitty protocol, a configurable Ctrl key otherwise); hardcoded default game bindings (replaced in 11).
- **Decisions:** D9, D15.
- **Acceptance sketch:** held keys register as held in a game. The leader key enters TUI mode and returns to game mode. The fallback warning appears when key releases aren't reported.
- **Seed:** [roadmap/06-keyboard-input-and-modes.md](roadmap/06-keyboard-input-and-modes.md)

### 07 · Core acquisition
- **Goal:** `remoo core install snes` fetches a working core.
- **Scope:** per-core zips from the nightly buildbot over std TLS; `std.zip` extraction; per-user cache; pinning on first download and `core update`; investigating `.sig` verification; the system→core map; `remoo core install/list/update`; the local-path override; a clear message on windows-aarch64.
- **Decisions:** D2, D4.
- **Acceptance sketch:** install works on macOS, Linux and Windows CI runners (TLS certificates verified on each). A second install is a no-op. A changed upstream file requires `core update`. The `.sig` outcome is recorded in `decisions.md`.
- **Seed:** [roadmap/07-core-acquisition.md](roadmap/07-core-acquisition.md)

### 08 · TUI shell and ROM browser
- **Goal:** `remoo` with no arguments opens a browser and launches games.
- **Scope:** the TUI shell; a one-directory-at-a-time browser starting in the last launch directory; vim-style navigation; the `?` help overlay; `/` search; the `:` path prompt; launching a ROM with its mapped core (installing the core after asking); `e` back to the browser with the game paused (`o` since 2027-01); Space `r` reset.
- **Decisions:** D15, D4, D11.
- **Acceptance sketch:** pick a ROM with `j`/`k` and Enter, play it, press `e` in TUI mode, and return to the browser with the game paused. Search filters the list as you type. `?` lists the key bindings.
- **Seed:** [roadmap/08-tui-shell-and-rom-browser.md](roadmap/08-tui-shell-and-rom-browser.md)

### 09 · Audio
- **Goal:** sound at 1×, with audio-paced timing.
- **Scope:** miniaudio; resampling to the device rate; audio paces the loop at 1×; muted at other speeds; falls back to wall-clock pacing when no device is available.
- **Decisions:** D8, D10.
- **Acceptance sketch:** the test core's tone plays without crackle for 10 minutes. Switching speed mutes and unmutes audio cleanly. Headless runs are silent.
- **Seed:** [roadmap/09-audio.md](roadmap/09-audio.md)

### 10 · Config (Lua)
- **Goal:** settings live in a Lua config file, read at startup, with clear errors and command-line overrides.
- **Scope:** vendored PUC Lua behind a C shim; `config.lua` in the platform config directory (`--config`, `--no-config`); validation that reports every error with the file and line or key path; keys for the ROM directory, leader and mode keys, audio, renderer, speed, status line, log level and buildbot URL; dotted-key flags (`--emulation.speed 2`); `remoo config path/check/init`; remembered audio level and last ROM in `state.json`.
- **Decisions:** D1, D4, D11, D15.
- **Acceptance sketch:** the config is read from the standard path on each OS. A broken config gives a clear error before the terminal is touched. A flag beats the config. The audio level survives a restart.
- **Seed:** [roadmap/10-config.md](roadmap/10-config.md)

### 11 · Game control mapping
- **Goal:** sensible per-system keyboard controls that users can remap.
- **Scope:** per-system default keyboard → RetroPad maps; a remapping UI in TUI mode; mappings stored in config. Designed to take gamepad mappings in 15.
- **Decisions:** D9, D15, D11.
- **Acceptance sketch:** SNES, NES and GB each have defaults. A remap made in the UI persists across restarts. The hardcoded bindings from 06 are gone.
- **Seed:** [roadmap/11-game-control-mapping.md](roadmap/11-game-control-mapping.md)

### 25 · Persistence
- **Goal:** saves survive restarts, save states work, and quitting doesn't lose your place.
- **Scope:** SRAM autosave (atomic writes); save-state slots; save directories; resume-on-quit and relaxing the quit prompts.
- **Decisions:** D11, D15.
- **Acceptance sketch:** killing the process mid-game loses no more than the autosave interval. Slots save and load. Relaunching a ROM resumes where it left off.
- **Seed:** [roadmap/25-persistence.md](roadmap/25-persistence.md)

## Next — headless, multi-instance, gamepads, releases

### 12 · Control protocol and registry
- **Goal:** scripts and agents can drive instances.
- **Scope:** socket server; NDJSON v1; registry with 0700/0600 permissions and liveness checks; `run --detach`, `ls`, `ctl`; frame-numbered inputs; frame grab over shared memory. Includes the Windows AF_UNIX spike (fallback: named pipes).
- **Decisions:** D5, D6.
- **Acceptance sketch:** a scripted step/input sequence replays to identical frames. `ls` shows live instances and removes stale ones. Another user cannot connect. CI passes on Windows.
- **Seed:** [roadmap/12-control-protocol-and-registry.md](roadmap/12-control-protocol-and-registry.md)

### 13 · Attach / detach viewer
- **Goal:** every game is a background session, and the terminal a client that shows it, so any game can be detached and attached again.
- **Scope:** `remoo attach`; `play` and the ROM browser as clients; several clients on one session; sound streamed to the client; automatic saving that never overwrites newer progress; the empty screen; the session browser (moved here from 14); SRAM export and import.
- **Decisions:** D5, D6, D8, D9, D10, D11, D15.
- **Acceptance sketch:** detach and reattach: the game state persists. Two clients at different fps rates work at the same time. From key press to picture, at most 2 ms more than the in-process `play` before it.
- **Seed:** [roadmap/13-attach-detach-viewer.md](roadmap/13-attach-detach-viewer.md)

### 14 · Command palette
- **Goal:** do anything the session commands (`remoo <command> <session>`) can from the TUI, in every terminal.
- **Scope:** a command palette with completion that sends the same commands as the command line, where the command now comes first: `remoo kill bot`, not `remoo ctl bot kill`. The session list planned here was built in 13. No splits or grid (D5).
- **Decisions:** D5, D6, D15.
- **Acceptance sketch:** a session is spawned, attached, paused, stepped, saved and ended from the palette. Every palette command has an equivalent on the command line.
- **Seed:** [roadmap/14-sessions-and-command-palette.md](roadmap/14-sessions-and-command-palette.md)

### 30 · Rex plugin
- **Goal:** many sessions side by side in Rex's own panes, and games started from Rex's file browser.
- **Scope:** **first, recheck Rex's plugin API against the seed's baseline**, since it is new and changing; a Lua plugin in `integrations/rex/` that calls the `remoo` CLI; a session manager block that starts, attaches, detaches and kills sessions in splits; opening ROMs from the file browser.
- **Decisions:** D5, D6, D7.
- **Acceptance sketch:** the baseline is updated. Two sessions are started in splits, detached, reattached, balanced and killed from the session manager. A ROM selected in the file browser starts in remoo.
- **Seed:** [roadmap/30-rex-plugin.md](roadmap/30-rex-plugin.md)

### 15 · Gamepad
- **Goal:** play with a controller.
- **Scope:** SDL3 built statically with only the gamepad subsystem on all six targets (spike first); gamepad mappings added to 11's mapping system; hotplug.
- **Decisions:** D1, D9.
- **Acceptance sketch:** all six targets still cross-compile. A connected controller plays a game, and unplugging and replugging it works.
- **Seed:** [roadmap/15-gamepad.md](roadmap/15-gamepad.md)

### 16 · Release pipeline
- **Goal:** tagged releases users can download.
- **Scope:** pushing a tag publishes a GitHub Release with six archives and checksums, built with `ReleaseSafe` (D4); install docs; a note on macOS quarantine.
- **Decisions:** D12, D2, D4.
- **Acceptance sketch:** pushing `v0.1.0` produces a release whose checksums verify, and the downloaded binary runs on macOS and Linux.
- **Seed:** [roadmap/16-release-pipeline.md](roadmap/16-release-pipeline.md)

### 24 · Crisp scaling
- **Goal:** pixel-sharp kitty-graphics frames at any window size, instead of the blur from the terminal's linear scaling.
- **Scope:** remoo enlarges frames itself with `--filter sharp|nearest|smooth`; whole-number pixel copies plus a small terminal stretch by default; `--scale fill|auto|1x…9x` for the picture's size; both also in the config, a video menu and the command palette; a cap on the upload size that steps the factor down; fullscreen benchmarks per transport in Ghostty and Rex.
- **Decisions:** D7 (revisits "scaling in remoo").
- **Acceptance sketch:** hard pixel edges fullscreen in Ghostty and Rex; 60 fps at 4K, or a cap that keeps it; smooth mode unchanged; D7 amended with the measured costs.
- **Seed:** [roadmap/24-crisp-scaling.md](roadmap/24-crisp-scaling.md)

### 26 · Status line truncation
- **Goal:** a narrow status line loses its least useful text first: the center, then the inner edges of the left and right segments, so the text at each end goes last.
- **Decisions:** D15.
- **Acceptance sketch:** at every width, fps and speed are the last text to go.
- **Seed:** [roadmap/26-status-line-truncation.md](roadmap/26-status-line-truncation.md)

## Later

### 17 · Sixel renderer
- **Goal:** graphics in Windows Terminal, foot and xterm. **Decisions:** D7. **Acceptance sketch:** a sixel backend passes golden tests and is detected automatically. **Seed:** [roadmap/17-sixel-renderer.md](roadmap/17-sixel-renderer.md)

### 18 · Python client
- **Goal:** a Python client over the control protocol, plus an optional Gym wrapper. **Decisions:** D6. **Acceptance sketch:** a Gym env steps a headless instance deterministically. **Seed:** [roadmap/18-python-client.md](roadmap/18-python-client.md)

### 19 · libremoo embed
- **Goal:** the engine as a C-ABI library. **Decisions:** D5, D6. **Acceptance sketch:** a C program links libremoo and steps a core. **Seed:** [roadmap/19-libremoo-embed.md](roadmap/19-libremoo-embed.md)

### 20 · Packaging
- **Goal:** Homebrew, Scoop, and macOS signing/notarization. **Decisions:** D12. **Acceptance sketch:** `brew install` and `scoop install` work; a notarized binary passes Gatekeeper. **Seed:** [roadmap/20-packaging.md](roadmap/20-packaging.md)

### 21 · More systems
- **Goal:** GBA, Genesis, and software-rendered PS1 (handling BIOS files). **Decisions:** D3, D4. **Acceptance sketch:** each system has a mapped core, default keys, and BIOS handling where needed. **Seed:** [roadmap/21-more-systems.md](roadmap/21-more-systems.md)

### 22 · Multi-instance input broadcast
- **Goal:** game mode attached to N selected instances, sending each input to all of them at once. **Decisions:** D6, D15. **Acceptance sketch:** one keypress reaches every instance in the group, and the group is visible in the session list. **Seed:** [roadmap/22-multi-instance-input-broadcast.md](roadmap/22-multi-instance-input-broadcast.md)

### 23 · Zipped ROMs
- **Goal:** `.zip` ROMs listed in the browser by the system of their single ROM entry, and launchable (optional; deferred from 08). **Decisions:** D4. **Acceptance sketch:** a zip holding one `.sfc` is listed under SNES and plays; other zips are skipped and logged. **Seed:** [roadmap/23-zipped-roms.md](roadmap/23-zipped-roms.md)

### 27 · Lua scripting API
- **Goal:** Lua scripts that run alongside a game: frame and event hooks, memory access, input injection, overlays. **Decisions:** D6, D8. **Acceptance sketch:** a script shows a RAM value in an overlay each frame; a runaway script is stopped without freezing the game. **Seed:** [roadmap/27-lua-scripting-api.md](roadmap/27-lua-scripting-api.md)

### 28 · First-run config offer
- **Goal:** bare `remoo` without a config offers, once, to create one (remembered in `state.json`).
- **Decisions:** D11, D15.
- **Acceptance sketch:** shown once on a first start; declining sticks across restarts; accepting writes what `config init` writes; never in `play` or `run`.
- **Seed:** [roadmap/28-first-run-config-offer.md](roadmap/28-first-run-config-offer.md)

### 29 · Memory by bus address
- **Goal:** read and write memory by the console's CPU bus addresses, through the core's memory maps or a per-system fallback layout (split from 12). **Scope added 2026-12-23:** a read-only `rom` space, `batch_ram` (compare, read and write several places between two frames), and `watch_ram` (chosen addresses sent after every frame). **Decisions:** D6. **Acceptance sketch:** snes9x, fceumm and gambatte read the same bytes by `bus` as by `system_ram`. **Seed:** [roadmap/29-memory-bus-addressing.md](roadmap/29-memory-bus-addressing.md)

### 31 · Saves on slow disks
- **Goal:** a slow disk costs neither a save nor a session that fails to start (found in 29; 13 gave slow saves 10 s, and a stuck core 1 s).
- **Scope:** recheck on 13's sessions; SRAM before the resume state; no fsync under the registry's lock; tests that slow the writes on purpose.
- **Decisions:** D5, D11, D14.
- **Acceptance sketch:** with every fsync slowed to 1 s, SIGTERM and SIGHUP leave both files complete; a hung core still ends about 1 s after the signal.
- **Seed:** [roadmap/31-saves-on-slow-disks.md](roadmap/31-saves-on-slow-disks.md)

### 32 · Memory view
- **Goal:** watch chosen memory addresses of a running session in a terminal of its own, beside the game or anywhere else.
- **Scope:** a client that attaches to a session in a memory view mode, without splits in remoo; addresses as rows with their earlier values, or as columns in a scrolling log; formats per place; adding and removing places while it runs.
- **Decisions:** D5, D6.
- **Acceptance sketch:** chosen addresses change in one terminal as the game is played in another; opening and closing the view changes nothing about the game; many watched places don't slow a session at full speed.
- **Seed:** [roadmap/32-memory-view.md](roadmap/32-memory-view.md)

### 33 · Memory editor
- **Goal:** see a whole memory space of a running session as hex, change bytes in it, and freeze values so that the game can't change them.
- **Scope:** a hex view added to 32's memory view; typing over bytes; a new protocol command that holds a place at a value until it is released, for scripts and the palette too.
- **Decisions:** D5, D6.
- **Acceptance sketch:** a byte typed in the hex view is what the game reads in the next frame; a frozen value stays the same at any speed until released; read-only places refuse edits with the reason.
- **Seed:** [roadmap/33-memory-editor.md](roadmap/33-memory-editor.md)

### 34 · Core explorer
- **Goal:** see, console by console, which cores are available, which are downloaded and which one is active, and manage them without leaving remoo.
- **Scope:** a panel with a tree like the controls screen's, from the consoles to each one's cores and their details; exactly one active core per console, remembered and used by every launch without `--core`; download, check for updates, update and remove from the panel; the active core in `remoo core list`, and a command to set it.
- **Decisions:** D4, D11, D15.
- **Acceptance sketch:** making nestopia active starts the next NES game in it, also after a restart; `--core fceumm` runs fceumm once and leaves nestopia active; the explorer works offline for what is downloaded.
- **Seed:** [roadmap/34-core-explorer.md](roadmap/34-core-explorer.md)

### 35 · Desktop app
- **Goal:** start remoo from a desktop icon, in a window of its own, without a terminal. The terminal application and the command line stay as they are.
- **Scope:** a spike of a window built on `libghostty-vt`, which leaves the window, drawing and fonts to us; the same interface as in a terminal; packages with an icon for macOS, Windows and Linux.
- **Decisions:** D1, D5, D7, D9, D12, D15.
- **Acceptance sketch:** on a clean machine the icon opens the ROM explorer and a game plays at 60 fps with sound and held keys; `remoo ls` lists that game, and a terminal can attach to it; the command line still works without a display.
- **Seed:** [roadmap/35-desktop-app.md](roadmap/35-desktop-app.md)
