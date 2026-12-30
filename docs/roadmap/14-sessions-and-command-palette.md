# 14 · Command palette

> Seed prompt for `/spec-and-dev docs/roadmap/14-sessions-and-command-palette.md`. remoo is a single-binary, dependency-free, terminal-based libretro frontend written in Zig. Read [decisions.md](../decisions.md) first; this seed refers to decisions by number (D1–D15) and only summarizes the parts it needs. If a summary here disagrees with `decisions.md`, `decisions.md` wins. Tier: **next**. Roadmap: [roadmap.md](../roadmap.md).

## Goal
Run any control command from the TUI, with the same power as `remoo <command> <session>`. Works in every terminal.

The session list planned here was built in item 13, as the session explorer (Space `q` `e`, D15).

## Context
- D5 — every game is a session in a process of its own, and the terminal a client that shows one. Splits and layout belong to the terminal or multiplexer.
- D6 — the palette sends the same protocol commands as the command line. The client already has a connection to the session it shows (`src/client/Link.zig`, `Remote.zig`), and `src/control/client.zig` reaches the others.
- D15 — the modal keys, the leader menu, and panels that pause the game while they are open. In the ROM explorer `:` is the path prompt.

## In scope
- A command palette with completion, sending protocol commands; every palette command has an equivalent on the command line.
- On the empty screen: the commands that need no session shown, such as `spawn`.
- In a watch-only session: the commands it takes.

## Out of scope
- Splits, a grid, tiles and layouts inside remoo (D5).
- The Rex plugin (item 30).
- Broadcasting input to several sessions (item 22).

## Acceptance sketch
- Every palette command maps 1:1 to a command of the command line (checked by a test).
- From the palette alone: spawn a session, attach it, pause it, step it, save a state, and end it.
- A refused command shows the session's message, and leaves what was typed.

## Depends on
- [08](./08-tui-shell-and-rom-browser.md) — TUI shell.
- [12](./12-control-protocol-and-registry.md) — protocol and registry.
- [13](./13-attach-detach-viewer.md) — clients, panels and the session explorer.

## Open questions for the cycle's interview
- Palette syntax: free text like the command line, or a structured picker?
- Which key opens it? `:` is taken in the ROM explorer, and `;` is a default game key.
- Does it act on the session shown only, or can it name another, as the command line does?
- Is the game paused while it is open, as with the other panels? `step` and `resume` are refused then (D6).
- Should the session explorer also start sessions, and act on the selected one's pause and speed? Both were planned here, and left out of 13. Pausing and resuming was added in this item (`p`).
