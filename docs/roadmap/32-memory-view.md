# 32 · Memory view

> Seed prompt for `/spec-and-dev docs/roadmap/32-memory-view.md`. temui is a single-binary, dependency-free, terminal-based libretro frontend written in Zig. Read [decisions.md](../decisions.md) first; this seed refers to decisions by number (D1–D15) and only summarizes the parts it needs. If a summary here disagrees with `decisions.md`, `decisions.md` wins. Tier: **next**. Roadmap: [roadmap.md](../roadmap.md).

## Goal
Watch chosen memory addresses of a running session in a terminal of its own, beside the game or anywhere else.

## Context
- D5 — temui has no splits. So this is a client that attaches to a session in a memory view mode and fills its terminal. The terminal, a multiplexer or the Rex plugin ([30](./30-rex-plugin.md)) puts it beside the game.
- D6 — `watch_ram` sends chosen places after every frame, in any memory space: one watch per connection, at most 256 places and 64 KiB. A slow watcher misses events and never slows the game. A watching connection is neither a viewer nor a client that joined.
- `temui watch-ram <session>` prints the same values, one line per frame. (It is `temui ctl <session> watch-ram` until 14 puts the command first.)
- Mesen 2's watch window is a model for behavior: one row per entry, updated in place, changed values in another color, each entry shown as hex, signed, unsigned or binary in 1 to 4 bytes. It is GPL, so none of its code is used.

## In scope
- A way to start it from the command line, such as `temui attach <session> --memory`, with the places to watch.
- Two layouts, pivoted with a key that keeps the places, their formats and everything recorded:
  - **Addresses as rows** (the default), for current values, updated in place. Columns: the address, `now`, and `n-1`, `n-2`, ... up to the number of earlier values asked for (3 by default, 0 to 8). `n-1` is the last value that differed from `now`; an address that hasn't changed since it was watched shows only `now`. With 0 there is a single column of values, for many addresses.
  - **Addresses as columns**, for a log that scrolls as a terminal does: one row per frame, the newest at the bottom, or only the frames in which something changed (`--on-change`). Scrolled back, it stands still while new rows arrive.
- A value that has just changed is marked, and not by color alone. Dropped events are counted.
- Formats per place: 1 to 4 bytes as hex, unsigned, signed or binary, little-endian; longer places as hex bytes.
- Adding and removing places while it runs.
- Width that follows from what is shown, so that a narrow pane is enough: what doesn't fit is cut, with a count of what is hidden.
- Stepping a paused session.
- What `watch-ram` does in the command palette (14).

## Out of scope
- Splits inside temui (D5).
- Marking bytes as read or executed: libretro cores don't report memory accesses, so only changes can be seen.
- A hex view of a whole memory space, editing and freezing ([33](./33-memory-editor.md)).

## Acceptance sketch
- With a game in one terminal, a second one shows chosen addresses changing as it is played, in both layouts.
- Opening and closing the view changes nothing about the game: not its pause, its mode, its sound or its automatic saving, and closing it never ends the session.
- When the session ends, the last values stay readable until the view is closed.
- A session at full speed with many places watched isn't slowed down.

## Depends on
- [12](./12-control-protocol-and-registry.md) — protocol and registry.
- [13](./13-attach-detach-viewer.md) — clients.
- [14](./14-sessions-and-command-palette.md) — the command palette and the message view.
- [29](./29-memory-bus-addressing.md) — memory by bus address, and `watch_ram`.

## Open questions for the cycle's interview
- How is it opened from inside temui: does `watch-ram` in the palette turn this client into a memory view, and back?
- Are the watched places remembered per ROM, and can they have names?
- Should `ls` and the session browser show that a session has a memory view open?
