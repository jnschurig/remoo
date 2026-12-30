# 35 · Desktop app

> Seed prompt for `/spec-and-dev docs/roadmap/35-desktop-app.md`. temui is a single-binary, dependency-free, terminal-based libretro frontend written in Zig. Read [decisions.md](../decisions.md) first; this seed refers to decisions by number (D1–D15) and only summarizes the parts it needs. If a summary here disagrees with `decisions.md`, `decisions.md` wins. Tier: **later**. Roadmap: [roadmap.md](../roadmap.md).

## Goal
Start temui from a desktop icon, in a window of its own, without a terminal installed or open. The terminal application and the command line stay as they are.

## Before anything else: recheck libghostty
libghostty is young and changes quickly. Before the requirements interview, compare the baseline below with the current release, update it here, and bring the differences to the interview.

### Baseline (2026-12-30, from the [Ghostty repository](https://github.com/ghostty-org/ghostty))
- **`libghostty-vt`** is the part meant for other programs: 1.0.0 on 2026-11-06, 1.1.0 on 2026-12-10. MIT, C and Zig APIs, for macOS, Linux and Windows. 1.1.0 needs Zig 0.17, which matches our pin.
- It parses the terminal stream, keeps the screen state, encodes keys (with the kitty keyboard protocol) and mouse events, and stores kitty images, with shared memory as an optional transport.
- **It opens no window, draws nothing and handles no fonts.** The program that embeds it does all three.
- The full embedding API (`ghostty.h`: surfaces, GPU drawing) calls itself internal. The macOS app is its only consumer, and its only platforms are macOS and iOS.
- [Ghostling](https://github.com/ghostty-org/ghostling) is a minimal terminal on `libghostty-vt`, in one C file with Raylib. Its key handling is incomplete because Raylib's input lacks detail. [TildaZ](https://github.com/ensky0/tildaz) is a terminal in Zig on `libghostty-vt` for all three OSes.

## Context
- D5 — every game is a session, and a terminal is a client that shows one. The window is one more place for a client to run: sessions, protocol and save files don't change, and a session started in the window can be attached from a terminal, and the other way around.
- D7, D9 — temui already draws with kitty graphics and reads the kitty keyboard protocol. A window that supports both can show the same interface without a second one to maintain.
- D1 — SDL3 is linked for gamepads only (15). It also does windows, keyboard events with releases, and GPU drawing, so it is the first candidate for the window. Using it amends D1.
- D12 — releases are bare binaries. A desktop app needs a macOS `.app` bundle, a Windows executable with an icon that opens no console window, and a Linux `.desktop` entry with an icon.
- Project-wide — "nothing beyond the OS, a terminal, and network access" becomes "a terminal or a desktop".
- An app started from an icon has no terminal, no arguments, few environment variables and `/` or the home folder as its working directory.

## In scope
- **Spike first:** a window that runs today's temui through `libghostty-vt`, on macOS, Linux and Windows. Measure the frame rate, the CPU per frame and the delay from key to picture against Ghostty, and the growth of the binary. The results go to `docs/spikes/` and decide the rest; if they are bad, the alternatives are in the open questions.
- **The window:** the ROM explorer, games, menus and panels as in a terminal, with key releases, kitty graphics, gamepads and sound. Resizing, fullscreen, high-density screens, and an embedded font whose license allows it.
- **Desktop packages** for the three OSes, with an icon, built by the release pipeline (16) and signed as in 20.
- **Starting it:** the icon opens the ROM explorer. A command does the same from a terminal.
- **Closing the window** counts as closing a terminal: D15's rules decide what happens to the session.
- Errors before the window opens are shown in a dialog, since there is no terminal to print them to.
- The terminal application and the command line behave as before, and still work on a machine without a display.
- D1, D7, D9 and D12, the terminal support tiers and the project-wide constraints amended.

## Out of scope
- A general terminal emulator: no shell, tabs, splits or terminal settings (D5).
- A second, native interface with its own menus and widgets.
- Shaders and hardware-rendered cores (D3).
- Mobile and web versions, app stores.
- Automatic updates of the app.

## Acceptance sketch
- On a clean machine of each OS, installing the package and opening the icon shows the ROM explorer, and a game plays at 60 fps with sound, held keys and a gamepad. No terminal window appears.
- A game started in the window is listed by `temui ls` and can be attached from a terminal.
- The same config, saves and cores are used in the window and in a terminal.
- `temui`, `temui play` and `temui run --headless` work in a terminal and over SSH as before, also on a Linux machine without X11 or Wayland.
- On macOS, the downloaded app passes Gatekeeper.

## Depends on
- [08](./08-tui-shell-and-rom-browser.md) — the ROM explorer, the app's first screen.
- [13](./13-attach-detach-viewer.md) — sessions and clients.
- [15](./15-gamepad.md) — SDL3 built for all six targets.
- [16](./16-release-pipeline.md) — the release pipeline.
- [20](./20-packaging.md) — signing and notarization.

## Open questions for the cycle's interview
- Is this one cycle, or two: the window first, then the desktop packages?
- One binary that can open a window, or a second one for the app beside the command line? The first keeps the single binary, but every server install then carries the window code. On Windows, one executable is either a console or a windowed program.
- `libghostty-vt`, or no terminal in between: the window as a fourth renderer (D7) that draws temui's cells and frames itself? The second skips encoding and parsing, but needs its own input path and may make libghostty unnecessary.
- If `libghostty-vt`: does temui run in the window's process, or as a child on a pseudoterminal? On Windows, do kitty graphics and key releases get through ConPTY at all?
- SDL3 for the window, or each OS's own toolkit? Who draws the text, and with which font library?
- Would starting an installed Ghostty from an icon be enough as a first step? It is cheap, but needs Ghostty and doesn't cover Windows.
- Does the app put `temui` on the `PATH`, and do Homebrew and Scoop install the app, the command line or both?
- Should opening a ROM file from the desktop start it in temui, and for which file types? `.bin` and `.zip` belong to other programs too.
- One window per game, or one window with the session explorer to switch between games?
- Which settings does the window need (font size, starting size, fullscreen), and do they belong in `config.lua`?
- Is windows-aarch64 included, where cores come only from a local path (D4)?
- How is the window tested in CI, where runners may have no display (D14)?
