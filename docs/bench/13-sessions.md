# Item 13 — What a session of its own costs

Roadmap item [13](../roadmap/13-attach-detach-viewer.md). Decisions: [D6](../decisions.md#d6-control-protocol--versioned-ndjson-over-a-local-unix-socket), [D8](../decisions.md#d8-timing-and-speed--decoupled-emulation-and-presentation), [D10](../decisions.md#d10-audio--miniaudio-one-audible-client-per-session). Raw data: [`13-data/`](13-data/).

So far this holds the baseline, `play` as it was before item 13 with the game in its own process, and the key delay of `play` as a client.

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

## Baseline: the control server

[`control-before.txt`](13-data/control-before.txt) is `temui-bench control`, for the check that a session nobody watches costs nothing extra.

## Method

| | |
|---|---|
| Machine | Apple M2 Max, macOS 27.3 |
| Build | `zig build bench` (ReleaseFast, temui and the test core too), temui as of `df1533c` |
| Core | The in-repo test core, 60 fps, silent samples |
| Date | 2026-12-24 |

`temui-bench delay` runs `temui play` on a pty of its own, with the ascii renderer and the kitty keyboard protocol. The test core fills the picture with one color while A is held (`temui_test_flash`). The time runs from just before the key is written to the pty until the first bytes in that color have been read from it. It leaves out the terminal and the screen, which are the same before and after.

The presses are spread evenly over the phases of a frame, because a press just after a frame waits longest. Runs with and without sound take turns.

**Reproduce**, on an otherwise idle machine and one after the other:

```sh
zig build bench
zig-out/bin/temui-bench delay --out delay.jsonl       # about a minute and a half
zig-out/bin/temui-bench control --out control.jsonl   # about two minutes
```

`--temui <path>` measures another build, such as one from before item 13, on the same day and machine.
