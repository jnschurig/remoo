# Item 15 — What gamepads cost

Roadmap item [15](../roadmap/15-gamepad.md). Decisions: [D1](../decisions.md#d1-language-and-toolchain--zig-pinned-by-mise), [D9](../decisions.md#d9-input--kitty-keyboard-protocol-windows-console-input-sdl3-gamepads). Raw data: [`15-data/`](15-data/).

Measured on 2026-12-31 on an M2 Max, macOS 27.3, `-Doptimize=fast`, test core at 60 fps, `ascii` renderer on a pty, no sound. `main` is 46e8ad6, the commit before item 15.

## Summary

- **A gamepad press is drawn 1.2 ms later than a key press** (median), within the 2 ms allowed. That is about what polling every 2 ms costs.
- **Without a gamepad, CPU use is the same as before,** within the noise. A connected one adds about 1 % of a CPU core while it can act, and nothing measurable without focus.
- **`play` shows its first picture about 5 ms later.** Turning gamepads off doesn't help: the time goes into loading the macOS frameworks that SDL needs, not into SDL.

So the polling stays as it is: every 2 ms while a gamepad can act, else every 250 ms.

## Press to drawn frame

`remoo-bench delay --input key` and `--input gamepad`, both at the same time ([key](15-data/delay-key.txt), [gamepad](15-data/delay-gamepad.txt)):

| `play`, 60 fps, in ms | Min | Median | p95 | Max | Medians of the 5 rounds |
|---|--:|--:|--:|--:|---|
| Key | 0.53 | **9.71** | 16.75 | 19.39 | 9.37 to 9.71 |
| Gamepad | 0.89 | **10.88** | 18.15 | 30.15 | 10.49 to 11.52 |

Most of either is the wait for the next frame.

## CPU use of the client

[`cost.py cpu`](15-data/cost.py), six clients at the same time, 3 rounds of 15 s ([`cpu.jsonl`](15-data/cpu.jsonl)). 100 % is one core. The session process isn't included; item 15 doesn't change it.

| | CPU (range of the rounds) | Million instructions per s |
|---|--:|--:|
| `main` | 1.93 % (1.89 to 1.95) | 79.8 |
| `input.gamepad.enabled = false` | 1.86 % (1.67 to 1.96) | 80.3 |
| No gamepad connected | 1.79 % (1.63 to 1.96) | 80.4 |
| One connected, no focus | 1.79 % (1.65 to 1.88) | 80.4 |
| One connected, idle | 2.82 % (2.68 to 2.92) | 107.9 |
| One in play, 10 presses or releases per s | 3.10 % (2.97 to 3.19) | 110.0 |

### A joystick without a layout

Added on 2027-01-01, same machine: [`cost.py joystick`](15-data/cost.py), four clients at the same time, 3 rounds of 12 s ([`joystick.jsonl`](15-data/joystick.jsonl)). remoo also reads joysticks that SDL has no layout for. Until one of its buttons is pressed, it is polled every 16 ms instead of every 2 ms, since it may be another kind of device.

| | CPU (range of the rounds) | Million instructions per s |
|---|--:|--:|
| No gamepad connected | 2.85 % (2.79 to 2.86) | 80.3 |
| Joystick, not pressed yet | 3.04 % (2.91 to 3.08) | 83.6 |
| Joystick, pressed once, idle | 3.98 % (3.94 to 4.06) | 105.9 |
| Gamepad, idle | 4.22 % (4.07 to 4.22) | 107.9 |

An unused one costs about 0.2 % of a core, and one in use about as much as a gamepad. CPU percentages are higher than in the table above for the same number of instructions, so compare them only within one table.

## Start time

[`cost.py start`](15-data/cost.py), the variants in turn ([`start.jsonl`](15-data/start.jsonl)), medians in ms:

| | `main` | Item 15 | Item 15, gamepads off |
|---|--:|--:|--:|
| `remoo --version` (200 runs) | 3.17 | 4.31 | |
| `play` to its first picture (30 runs) | 529.0 | 533.6 | 537.4 |

- About 500 ms of the `play` times is the wait for the terminal to answer, which this pty never does. A real terminal answers within a few ms.
- `play` starts two processes, the client and its session, and both load the frameworks. SDL itself takes about 12 ms to start, on its own thread, and holds nothing up.
- Without the variable `__CF_USER_TEXT_ENCODING`, which macOS terminals set, each process takes another 1 ms.

## Not measured

- Real gamepads: these are SDL's virtual ones, so the time over USB or Bluetooth and the cost of reading the device are left out.
- Linux and Windows.
