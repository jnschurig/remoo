# 33 · Memory editor

> Seed prompt for `/spec-and-dev docs/roadmap/33-memory-editor.md`. remoo is a single-binary, dependency-free, terminal-based libretro frontend written in Zig. Read [decisions.md](../decisions.md) first; this seed refers to decisions by number (D1–D15) and only summarizes the parts it needs. If a summary here disagrees with `decisions.md`, `decisions.md` wins. Tier: **later**. Roadmap: [roadmap.md](../roadmap.md).

## Goal
See a whole memory space of a running session as hex, change bytes in it, and freeze values so that the game can't change them.

## Context
- [32](./32-memory-view.md) — the memory view: a client that fills its own terminal and shows chosen addresses. This item adds a hex view to it.
- D5 — no splits in remoo; the terminal, a multiplexer or the Rex plugin ([30](./30-rex-plugin.md)) puts the view beside the game.
- D6 — `memory` lists the spaces and what is mapped, `read_ram` and `write_ram` work on any space, and `batch_ram` compares and writes between the same two frames. `rom` and parts of `bus` are read-only, and most of `bus` is unmapped.
- Nothing in the protocol freezes a value. A client that writes it back after each frame leaves the game a frame with the wrong one, so the session itself has to hold it. `Engine` has a hook that runs after every frame, which `watch_ram` uses.
- Mesen 2's hex viewer is a model for behavior: 16 bytes a row with their characters beside them, a list of memory types, bytes typed over in place, recently changed bytes fading, frozen bytes in a color of their own. It is GPL, so none of its code is used.

## In scope
- **Hex view:** a memory space as rows of an address, its bytes and their characters; choosing the space; going to an address; bytes that have just changed are marked, and not by color alone. Unmapped and read-only places look different.
- **Editing:** typing over bytes, in a running and in a paused game.
- **Freezing:** holding a place at a value until it is released, with a list of what is frozen. A new protocol command and its remoo command, so that scripts have it too (D6), and the palette (14).
- Adding a place from the hex view to the watched ones, and freezing or editing a watched one.

## Out of scope
- Marking bytes as read or executed: libretro cores don't report memory accesses, so only changes can be seen.
- Breakpoints, disassembly and other debugger features.
- Cheat code formats and cheat lists.

## Acceptance sketch
- A byte typed in the hex view is what the game reads in the next frame, and `remoo read-ram` shows it.
- A frozen value stays the same after every frame while the game writes to it, at any speed, and changes again once released.
- `rom` and read-only parts of `bus` refuse edits and freezes, with the reason.
- A session without anything frozen runs as fast as before.

## Depends on
- [29](./29-memory-bus-addressing.md) — memory by bus address.
- [32](./32-memory-view.md) — the memory view.

## Open questions for the cycle's interview
- Does a freeze end with the connection that made it, or stay until it is released or the session ends?
- What happens to frozen values when a state is loaded, or on a reset?
- Does freezing or editing affect automatic saving, given that it can change `save_ram`?
- Is searching memory for values, as in Mesen 2's memory search, part of this or an item of its own?
- Undo for edits?
