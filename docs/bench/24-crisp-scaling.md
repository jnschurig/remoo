# Item 24 — What enlarged frames cost

Roadmap item [24](../roadmap/24-crisp-scaling.md). Decisions: [D7](../decisions.md#d7-rendering--one-renderer-interface-three-backends-auto-selected), [D14](../decisions.md#d14-testing--an-in-repo-test-core-golden-images-benchmarks).

Early runs on 2026-12-29, which the caps rest on. Built-in display of an M2 Max, fullscreen, `scroll` at 60 fps, aspect 1.306, one 10 s run per case. Rex app 1.0.2 at 225×68 cells of 15×29 px, Ghostty 1.4.0 at 245×67 cells of 14×32 px.

## Caps

| Transport | Largest upload | Why |
|---|---|---|
| shm | 2816×2016 px | Holds 60 fps in Ghostty and costs it little |
| Inline zlib, local | 2816×2016 px | Holds 60 fps in both, and its cost barely grows with the size |
| File | 2× per axis | About 5 ms per frame at 2816×2016 without a terminal, with stalls up to 159 ms |
| Inline zlib, inline-only | 2× per axis | Usually SSH, where bytes matter most |

2816×2016 is 11×9 for SNES, what a 4K window needs. The largest size run in a terminal is 2560×2016.

## Terminals

Pass is at least 60 fps in every 1 s window and a p99 frame interval of at most 25 ms. The acknowledgement time runs from sending a frame to the terminal's reply. CPU is the terminal's, per frame.

| Terminal, transport | Uploaded | Min fps | p99 interval | p99 acknowledgement | CPU |
|---|---|--:|--:|--:|--:|
| Rex, zlib | 1280×896 | 60 | 21.3 ms | 8.5 ms | 14.8 ms |
| | 1792×1344 | 60 | 24.7 ms | 10.5 ms | 17.2 ms |
| | 2560×1792 | 60 | 23.5 ms | 10.8 ms | 18.1 ms |
| Rex, shm | 1280×896 | 60 | 20.2 ms | 7.5 ms | 27.2 ms |
| | 1792×1344 | 60 | 20.7 ms | 10.7 ms | 52.7 ms |
| | 2560×1792 | **56** | 21.7 ms | **148 ms** | 93.6 ms |
| Ghostty, shm | 1280×896 | 60 | 20.2 ms | 1.5 ms | 5.3 ms |
| | 1792×1344 | 60 | 19.8 ms | 1.6 ms | 5.2 ms |
| | 2560×2016 | 60 | 20.0 ms | 2.8 ms | 7.1 ms |
| Ghostty, zlib | 1280×896 | 60 | 20.2 ms | 4.7 ms | 6.4 ms |
| | 1792×1344 | 60 | 20.1 ms | 5.0 ms | 7.8 ms |
| | 2560×2016 | 60 | 20.3 ms | 5.0 ms | 10.2 ms |

With `smooth`, which uploads 256×224, the p99 acknowledgement is about 1 ms, except 6 ms for shm in Rex.

## Rex keeps inline zlib at every size

shm costs Rex 1.8 to 5.2 times the CPU of zlib, more the larger the frame, and misses 60 fps at 2560×1792. So there is no size above which Rex should switch to shm. shm needs no cap of its own in Rex either, because zlib comes first there and never falls back to shm.
