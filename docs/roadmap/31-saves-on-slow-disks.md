# 31 · Saves on slow disks

> Seed prompt for `/spec-and-dev docs/roadmap/31-saves-on-slow-disks.md`. remoo is a single-binary, dependency-free, terminal-based libretro frontend written in Zig. Read [decisions.md](../decisions.md) first; this seed refers to decisions by number (D1–D15) and only summarizes the parts it needs. If a summary here disagrees with `decisions.md`, `decisions.md` wins. Tier: **next**. Roadmap: [roadmap.md](../roadmap.md).

## Goal
A slow disk costs neither a save when a session ends, nor a session that fails to start because others hold the registry.

Item 13 did the first part of this: a session that is told to end by a signal has 1 s inside the core and 10 s otherwise, so a save that is only slow isn't cut off.

## Context
- D5, D11 (since 13): the session does the saving, in a process of its own, so a closed terminal or a SIGTERM to the client doesn't cut it short: the client passes it on as leaving. A signal to the session itself has the limits above (`onHeadlessAlarm` in `src/term/session.zig`). It writes `resume.state`, then SRAM.
- On Windows there is no such signal: the client waits 10 s and then terminates the session (D5).
- Every file is written atomically (temp file, fsync, rename), so a cut-off save leaves the earlier file, not a broken one. What is lost is the resume state and the SRAM changes since the last autosave (every 10 s by default, D11), or all of them if autosave is off.
- SRAM is written last, so it is the first to be lost, although it is the player's real save.
- `registry.zig`: publishing an entry fsyncs `<id>.json` while it holds the registry's lock, and the others wait at most 2 s for that lock (`RegistryBusy`). The entry means nothing once its process has ended, so it doesn't need the fsync.

## Observed (2026-12-24, during 29, before 13)
- In the Linux VM, with fsyncs of about 0.5 s instead of 10 ms, 5 of 20 stress runs failed. `main` failed in the same way with a disk and CPU kept busy on purpose; with a quiet disk neither did.
- The tests that failed:
  - `a signal that comes while a run saves at its end doesn't cut the saving short`
  - `SIGINT and SIGTERM end a run gracefully: saved, unregistered, and the status names the signal`
  - `play: SIGTERM writes the resume state and SRAM, prints the summary, then ends by the signal`
  - `play: the terminal going away (SIGHUP) still writes the resume state and SRAM`
  - `claims at once from many threads`
- To reproduce: run these in a loop beside a few `dd if=/dev/zero of=load bs=1M count=256 conv=fsync` loops and some busy loops.

## In scope
- Repeat the runs above on 13's sessions first, and drop what no longer fails.
- Write SRAM before the resume state on these exits, or show why the order has to stay.
- No fsync for registry entries, or at least none under the lock.
- Whether 10 s is enough, and what the player is told when it isn't.
- Tests that slow the writes down on purpose, so they don't depend on the machine's disk (D14). 13 has a hook for it: `Writer.before_write_in_tests`.

## Out of scope
- Dropping the fsync for saves: it is what keeps a crash or power loss from leaving a broken file.
- Saving after SIGKILL or a power loss.

## Acceptance sketch
- With every fsync slowed to 1 s, SIGTERM, SIGHUP and a headless Ctrl-C leave both the SRAM file and `resume.state` complete.
- With a core that hangs, the session still ends about 1 s after the signal.
- With fsyncs slowed in the same way, many instances started at once all register.
- `scripts/stress-tests.sh` passes in the Linux VM while the disk is kept busy.

## Depends on
- [25](./25-persistence.md): saves and the graceful exit.
- [12](./12-control-protocol-and-registry.md): the registry and headless saves.
- [13](./13-attach-detach-viewer.md): sessions, and their limits at the end.

## Open questions for the cycle's interview
- Is 10 s the right limit? Service managers and an OS shutting down send SIGKILL after a delay of their own, and Windows ends a process some seconds after its console closes.
- Is SRAM first safe with the rule that the resume state and SRAM are loaded together (D11)?
