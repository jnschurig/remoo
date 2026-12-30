# Item 24 — What enlarged frames cost

Roadmap item [24](../roadmap/24-crisp-scaling.md). Decisions: [D7](../decisions.md#d7-rendering--one-renderer-interface-three-backends-auto-selected), [D14](../decisions.md#d14-testing--an-in-repo-test-core-golden-images-benchmarks).

Measured on 2026-12-29 with the finished encoder; earlier runs, which the caps were chosen from, agree. Built-in display of an M2 Max, fullscreen, `scroll` at 60 fps, aspect 1.306, one 10 s run per case. Rex app 1.0.2 (server 1.1.0-preview.3) at 225×68 cells of 15×29 px, Ghostty 1.4.0 at 245×65 cells of 14×32 px. Raw data: [`rex.jsonl`](24-data/rex.jsonl), [`ghostty.jsonl`](24-data/ghostty.jsonl).

## Caps

| Transport | Largest upload | Why |
|---|---|---|
| shm | 2816×2016 px | Holds 60 fps in Ghostty and costs it little |
| Inline zlib, local | 2816×2016 px | Holds 60 fps in both, and its cost barely grows with the size |
| File | 2× per axis | About 5 ms per frame at 2816×2016 without a terminal, with stalls up to 154 ms |
| Inline zlib, inline-only | 2× per axis | Usually SSH, where bytes matter most |

2816×2016 is 11×9 for SNES, what a 4K window needs. The largest size run in a terminal is 2560×2016, because the display has about 93 % of 4K's pixels.

## Terminals

Pass is at least 60 fps in every 1 s window and a p99 frame interval of at most 25 ms. The acknowledgement time runs from sending a frame to the terminal's reply. CPU is the terminal's, per frame.

| Terminal, transport | Uploaded | Min fps | p99 interval | p99 acknowledgement | CPU |
|---|---|--:|--:|--:|--:|
| Rex, zlib | 1280×896 | 60 | 21.2 ms | 7.0 ms | 13.4 ms |
| | 1792×1344 | 60 | 24.3 ms | 8.4 ms | 16.5 ms |
| | 2560×1792 | 60 | 24.1 ms | 9.1 ms | 17.9 ms |
| Rex, shm | 1280×896 | 60 | 20.2 ms | 7.3 ms | 26.2 ms |
| | 1792×1344 | 60 | 20.4 ms | 11.2 ms | 52.2 ms |
| | 2560×1792 | **54** | 22.7 ms | **151 ms** | 93.8 ms |
| Ghostty, shm | 1280×896 | 60 | 20.5 ms | 1.7 ms | 5.5 ms |
| | 1792×1344 | 60 | 20.9 ms | 1.8 ms | 5.0 ms |
| | 2560×2016 | 60 | 20.4 ms | 2.7 ms | 6.8 ms |
| Ghostty, zlib | 1280×896 | 60 | 22.3 ms | 5.7 ms | 5.6 ms |
| | 1792×1344 | 60 | 21.3 ms | 7.3 ms | 6.8 ms |
| | 2560×2016 | 60 | 20.1 ms | 4.9 ms | 9.6 ms |

With `smooth`, which uploads 256×224, the p99 acknowledgement is about 1 ms, except 6 ms for shm in Rex, and the terminal's CPU is 4.6 ms (Rex, zlib) and 3.5 ms (Ghostty, shm). The acknowledgement stands for the terminal's share of the delay from a key press to the picture, which `remoo-bench delay` can't see with kitty graphics. With the transports remoo picks, `sharp` adds at most 8 ms to it in Rex and 2 ms in Ghostty, less than a frame.

remoo itself takes 2.8 to 3.3 ms of CPU per frame in Rex (`smooth`: about 2.5 ms) and 1.2 to 2.1 ms in Ghostty (`smooth`: 0.5 ms).

## Rex keeps inline zlib at every size

shm costs Rex 2.0 to 5.2 times the CPU of zlib, more the larger the frame, and misses 60 fps at 2560×1792. So there is no size above which Rex should switch to shm. shm needs no cap of its own in Rex either, because zlib comes first there and never falls back to shm.

## Codes made for the frame

The encoder first used fixed Huffman codes. It now builds codes for each frame. At 2816×2016, without a terminal, `scroll` went from 463 KB and 0.60 ms per frame to 322 KB and 0.72 ms (before base64).

In Rex at 2560×1792, three 10 s runs of each, taken in turn:

| Encoder | Min fps | p99 interval | p99 acknowledgement | CPU | Sent per frame |
|---|--:|--:|--:|--:|--:|
| Fixed codes | 60 | 23.9 to 24.4 ms | 10.7 to 10.9 ms | 17.5 ms | 560 KB |
| Codes for the frame | 60 | 23.8 to 24.8 ms | 9.4 to 10.8 ms | 17.3 ms | 391 KB |

Rex takes about as long either way, so the smaller output doesn't allow a higher cap, and the cap stays. The margin is thin: one more run with the new codes, before these six, had a p99 interval of 25.7 ms, over the limit of 25 ms, while still holding 60 fps. `remoo-bench live` prints PASS from the fps alone, so the p99 interval has to be read separately.

## Encoding without a terminal

At 2816×2016, 120 frames per case. Sizes include base64. Raw data: `encode-*.jsonl` in [`24-data/`](24-data/).

| Scene | Block encoder | Sent | Zig's zlib | Sent | shm | File, slowest frame |
|---|--:|--:|--:|--:|--:|--:|
| `scroll` | 0.71 ms | 430 KB | 56.0 ms | 1717 KB | 1.77 ms | 154 ms |
| `sprites` | 0.70 ms | 416 KB | 55.5 ms | 1646 KB | 1.80 ms | 74 ms |
| `noise` | 0.74 ms | 454 KB | 56.8 ms | 1834 KB | 1.78 ms | 119 ms |
| `testcore` | 0.28 ms | 156 KB | 50.3 ms | 221 KB | 1.80 ms | 73 ms |

An inline-only session sends 25 KB per `scroll` frame at its cap of 2×, and 12 KB with `smooth`.

## Sound

`remoo play` with the test core, which produces silent samples, for 60 s per filter at the largest size: 0 underruns and 0 restarts with `smooth` and with `sharp`, in Rex (2048×1792, zlib) and Ghostty (2304×2016, shm).

## Not measured

- A 4K display, and 2816×2016 in a terminal.
- `nearest` and temp files in a terminal.
- kitty, WezTerm, tmux and SSH. They use the caps of their transport.

## Run it again

After `zig build bench`, in a fullscreen window, with the cell size in pixels:

```sh
docs/bench/24-data/measure.sh rex 15 29 10 out zlib shm
docs/bench/24-data/measure.sh ghostty 14 32 10 out shm zlib
zig-out/bin/remoo-bench encode --factors 11x9 --aspect 1.306 --cells 200x90 --frames 120
```
