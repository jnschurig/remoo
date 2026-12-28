# Item 13 — What a session of its own costs

Roadmap item [13](../roadmap/13-attach-detach-viewer.md). Decisions: [D6](../decisions.md#d6-control-protocol--versioned-ndjson-over-a-local-unix-socket), [D8](../decisions.md#d8-timing-and-speed--decoupled-emulation-and-presentation), [D10](../decisions.md#d10-audio--miniaudio-one-audible-client-per-session). Raw data: [`13-data/`](13-data/).

## Summary

- **Playing through a client is not slower.** From a key press to the drawn frame, the median is 9.64 ms without sound (10.17 before) and 9.73 ms with it (17.03 before). Sound adds nothing measurable.
- **The sound buffer's defaults are 24 ms and a 5 ms period,** where they were 64 and 10. The average sound delay falls from about 82 to 37 ms. The smallest buffer without underruns in two minutes was 12 ms, idle and with 8 busy processes; the rest is margin.
- **A session nobody watches costs nothing extra,** within the noise.

## Baseline: key press to drawn frame

| `play`, 60 fps, in ms | Min | Median | p95 | Max | Medians of the 5 rounds |
|---|--:|--:|--:|--:|---|
| `--no-audio` | 0.16 | **10.17** | 16.38 | 18.41 | 9.18 to 10.17 |
| With audio | 6.92 | **17.03** | 25.55 | 27.69 | 15.94 to 17.65 |

Sound costs about 7 ms today. With sound the game is paced by the audio buffer, and drawing by a timer of its own, so a finished frame can wait for that timer.

Item 13's limit: the median through a client is at most 2 ms higher, and sound adds nothing measurable.

## `play` as a client: key press to drawn frame

| `play`, 60 fps, in ms | Min | Median | p95 | Max | Medians of the 5 rounds |
|---|--:|--:|--:|--:|---|
| `--no-audio` | 0.36 | **9.58** | 16.70 | 18.51 | 9.54 to 9.73 |
| With audio | 0.53 | **9.74** | 16.79 | 18.62 | 8.80 to 9.83 |

The limit holds: neither median is higher than before. With sound it is 7 ms lower, because the session runs on the wall clock and a frame is drawn as soon as it arrives. Measured on 2026-12-26 on the same machine ([`delay-client.txt`](13-data/delay-client.txt)).

At the end of item 13, with the new sound defaults ([`delay-after.txt`](13-data/delay-after.txt)):

| `play`, 60 fps, in ms | Min | Median | p95 | Max | Medians of the 5 rounds |
|---|--:|--:|--:|--:|---|
| `--no-audio` | 0.56 | **9.64** | 16.81 | 18.27 | 8.59 to 9.73 |
| With audio | 0.33 | **9.73** | 16.85 | 19.01 | 9.60 to 10.00 |

## The sound buffer

Each cell is one `play` of the test core with silent samples. The first 10 s don't count: the buffer starts too full and takes 6 to 8 s to settle, which hides underruns. Several cells run at once.

**11 s per cell, idle** ([`sweep-idle.jsonl`](13-data/sweep-idle.jsonl)), underruns:

| `period_ms` | 2 ms | 4 ms | 6 ms | 8 ms | 12 ms | 16 ms |
|--:|--:|--:|--:|--:|--:|--:|
| 3 | 6 | 1 | 1 | 1 | 0 | 0 |
| 5 | 5 | 2 | 2 | 1 | 1 | 0 |
| 10 | 10 | 0 | 0 | 0 | 0 | 0 |

**113 s per cell,** `buffer_ms` 12, 16, 20, 24, 32 and 40, each with `period_ms` 5 and 10: **0 underruns in all 12 cells,** both idle ([`sweep-long-idle.jsonl`](13-data/sweep-long-idle.jsonl)) and with 8 busy processes on the 12 CPUs ([`sweep-long-busy.jsonl`](13-data/sweep-long-busy.jsonl)).

- **Sound delay** is the buffer, plus half a frame, plus the device's period, to within 1 ms: 25 ms at 12/5, 37 ms at 24/5, 42 ms at 24/10. It leaves out what the device and the OS add after that.
- **Key to drawn frame** doesn't depend on either setting: medians from 9.3 to 9.7 ms in the long runs.
- **24 and 5** are twice the smallest buffer that was clean for two minutes, because the short runs show that rare hiccups do reach 12 ms.
- Measured only on this Mac. A device may take another period than the one asked for, and a slower machine may need a larger buffer: the exit summary says so when there were underruns.

### Ten minutes at the defaults

[`long.sh`](13-data/long.sh), half-block renderer, both at the same time ([`long.txt`](13-data/long.txt)):

| Core | Frames | fps | Underruns | Overruns | Delay after 10 s | First minute | Last minute |
|---|--:|--:|--:|--:|--:|--:|--:|
| Test core, silent samples | 36001 | 60.00 | 0 | 0 | 36 to 37 ms | 37.0 ms | 37.0 ms |
| snes9x, Final Fantasy III, volume 0 | 36060 | 60.10 | 0 | 0 | 36 to 38 ms | 37.0 ms | 36.9 ms |

### By ear

The same script on 2026-12-28 in Rex 1.1.0-preview.3 with the kitty renderer, one run at a time, with James listening. **No crackle or gaps in either.**

| Core | Device | Frames | Time | fps | Underruns | Overruns | Delay after 10 s | First minute | Last minute |
|---|---|--:|--:|--:|--:|--:|--:|--:|--:|
| Test core, 440 Hz tone | Pixel USB-C earbuds, then another | 22496 | 375 s | 60.00 | 0 | 82 | 35 to 66 ms | 37.0 ms | 37.0 ms |
| snes9x, Final Fantasy III, played | External headphones | 36060 | 600 s | 60.10 | 0 | 0 | 36 to 38 ms | 37.0 ms | 37.0 ms |

The tone was stopped after 375 s. macOS moved its sound to another device twice, 13 s apart, about three minutes in. All 82 overruns and the 66 ms fall in those seconds: sound kept arriving while no device took it. The delay was back at 37 ms 5 s after the second move, by the client's own correction.

## The control server

`temui-bench control` [before](13-data/control-before.txt) and [after](13-data/control-after.txt), for the check that a session nobody watches costs nothing extra. Time per frame against a run with no server, median of 5 rounds:

| | Before | After | Target |
|---|--:|--:|--:|
| No server, a second time (the noise) | 0.13 % | −0.13 % | |
| Server, no clients | 0.21 % | −0.05 % | ≤ 1 % |
| One viewer, 60 fps | 0.24 % | 0.23 % | ≤ 5 % |
| One viewer, 240 fps | 0.42 % | 0.71 % | |
| One watcher | 0.81 % | 2.00 % | |
| Watching memory at 60 fps, of a CPU | 0.02 % | 0.16 % | ≤ 1 % |

Unthrottled, a session ran 10163 frames/s with no server, against 9352 before.

At 60 fps a session with no watcher took 2.2 % of a CPU, where the baseline says 0.68 %. That is the machine, not temui: the baseline's code (`8c89ddb`), run again on the same day, took 2.1 to 2.4 % in three runs, and 0.16 to 0.23 % for the watcher.

## Method

| | |
|---|---|
| Machine | Apple M2 Max, macOS 27.3 |
| Build | `zig build bench` (ReleaseFast, temui and the test core too), temui as of `df1533c` |
| Core | The in-repo test core, 60 fps, silent samples |
| Date | Baseline 2026-12-24, the rest 2026-12-26 |

`temui-bench delay` runs `temui play` on a pty of its own, with the ascii renderer and the kitty keyboard protocol. The test core fills the picture with one color while A is held (`temui_test_flash`). The time runs from just before the key is written to the pty until the first bytes in that color have been read from it. It leaves out the terminal and the screen, which are the same before and after.

The presses are spread evenly over the phases of a frame, because a press just after a frame waits longest. Runs with and without sound take turns.

**Reproduce**, on an otherwise idle machine and one after the other:

```sh
zig build bench
zig-out/bin/temui-bench delay --out delay.jsonl       # about a minute and a half
zig-out/bin/temui-bench control --out control.jsonl   # about two minutes
docs/bench/13-data/sweep.sh sweep.jsonl               # about a minute
```

The long sweeps are `PRESSES=1800 JOBS=12 PERIODS="5 10" BUFFERS="12 16 20 24 32 40" docs/bench/13-data/sweep.sh`, with `BUSY=8` for the busy one.

`--temui <path>` measures another build, such as one from before item 13, on the same day and machine.
