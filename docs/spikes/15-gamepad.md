# Spike 15 — SDL3 with only its gamepad code

Roadmap item [15](../roadmap/15-gamepad.md). Decisions affected: [D1](../decisions.md#d1-language-and-toolchain--zig-pinned-by-mise), [D9](../decisions.md#d9-input--kitty-keyboard-protocol-windows-console-input-sdl3-gamepads). Run on 2026-12-30 with SDL 3.4.22 and Zig 0.17.1. What came of it is in [`vendor/sdl3/`](../../vendor/sdl3/README.md) and `src/gamepad/`; the spike's code wasn't kept.

## Summary

- **`zig build` compiles SDL's gamepad code for all six targets from macOS, without patching SDL.** It takes one config header in place of the one CMake generates, and stubs for about 35 calls into SDL's video, sensor and tray code.
- **Linux needs no library beyond glibc.** Without udev or dbus, SDL reads `/dev/input` itself and watches it for new devices.
- **macOS must link IOKit, CoreFoundation and ForceFeedback.** SDL can't load them at run time, as miniaudio does with its frameworks. That adds about 0.9 ms to every start of a small test program (1.8 → 2.8 ms).
- **SDL can run on a thread of its own,** macOS included, so a slow driver can't hold up the first frame or the keyboard.

## Measured

| | macOS aarch64 | Linux aarch64 (VM) |
|---|--:|--:|
| Starting SDL | 4–12 ms | 0.4 ms |
| One poll, no gamepad connected | about 1 µs or less | about 1 µs or less |

These two targets ran the spike, without a gamepad. The other four were only built.

## Answers to the seed's questions

- **Does Linux need udev or dbus?** No, neither to link nor to run.
- **Can the list of known gamepads be updated from a file?** Yes: `gamecontrollerdb.txt` beside `config.lua`, in SDL's own format.
- **What if a target can't build it?** All six can.

## Found later, while building item 15

- **Real targets:** the tests run SDL with virtual gamepads on Linux and Windows (x86_64 and aarch64) and on macOS x86_64 in CI ([run](https://github.com/jnschurig/remoo/actions/runs/53020709467)), and on macOS aarch64 locally. CI's macOS aarch64 runner wasn't available.
- **Real gamepads, macOS only:** a DualSense over USB, a DualShock 4 over Bluetooth, and an Xbox One S gamepad over both work, and macOS asks for no permission. It takes the Guide button for itself, so no function is bound to it by default.
- **Wired Xbox One gamepads on macOS** sent nothing until SDL's GIP driver was turned off. macOS cuts their reports to 18 bytes, which that driver discards as too short; SDL's Xbox One driver accepts them.
- **SDL's Linux driver can't be turned off,** unlike the others. In tests, remoo ignores every gamepad there that isn't virtual.
- **Not tried:** any real gamepad on Linux or Windows, and a wired Xbox Series X.

What gamepads cost in remoo itself is in [bench/15-gamepad.md](../bench/15-gamepad.md).
