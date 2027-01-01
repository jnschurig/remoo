# SDL3 (vendored, gamepad code only)

Reads gamepads (D9). SDL's drivers and its mapping database handle the
differences between gamepads. `src/gamepad/sdl.zig` is the only Zig code that
calls it, partly through `src/gamepad/sdl_shim.c`.

zlib license (see [LICENSE.txt](LICENSE.txt)). `src/hidapi/` offers a choice of
licenses; remoo uses it under the BSD-style one
([LICENSE-bsd.txt](src/hidapi/LICENSE-bsd.txt)), never the GPL.

| | |
|---|---|
| Upstream | https://github.com/libsdl-org/SDL |
| Release | 3.4.22 (`release-3.4.22`, commit `4efb4a0d9`) |
| Fetched | 2026-12-31 |
| Tarball SHA-256 | `60311d7eb782ba4db8dcf29c01c25e04071973a464a31dd96016dcdbe3ec9427` (`SDL3-3.4.22.tar.gz` from the GitHub release) |

The files are unmodified. They are the 105 `.c` files that `build.zig` compiles
and every SDL file those include, on any of the three systems. The list was
made on 2026-12-30 by running `zig cc -E` on each `.c` file for each system and
collecting the paths in the output.

## Build options

`src/gamepad/SDL_build_config.h` replaces the header that SDL's CMake build
generates:

| Option | Why |
|---|---|
| `SDL_VIDEO_DISABLED`, `SDL_AUDIO_DISABLED`, `SDL_RENDER_DISABLED`, … | remoo uses only the gamepad subsystem and the event queue it needs. |
| `SDL_JOYSTICK_HIDAPI`, `SDL_JOYSTICK_IOKIT` (macOS) | Apple's GameController framework is left out, and so are wired Xbox 360 gamepads. |
| `SDL_JOYSTICK_HIDAPI`, `SDL_JOYSTICK_XINPUT`, `SDL_JOYSTICK_DINPUT` (Windows) | |
| `SDL_JOYSTICK_LINUX`, `SDL_HIDAPI_DISABLED` (Linux) | evdev only. Without udev or dbus, SDL reads `/dev/input` itself and watches it with inotify. |
| `SDL_JOYSTICK_VIRTUAL` | Virtual gamepads, for the tests. |

SDL's joystick and event code calls into its video, sensor, tray and
file-system code. `src/gamepad/sdl_stubs.c` answers those calls, with SDL's own
headers included so that a changed signature fails to compile. It also holds a
driver that finds nothing, in place of the GameController one that SDL always
lists on macOS.

`-fno-sanitize=undefined` is set as SDL isn't written to pass Zig's checks.

macOS binaries link IOKit, CoreFoundation and ForceFeedback, which SDL can't
load at run time.

## Measured

On macOS aarch64, ReleaseSafe, 2026-12-31:

- Size: 621,024 bytes more (4,346,504 → 4,967,528).
- `remoo --version`: 1.2 ms longer (median of 200 runs, 3.2 → 4.4 ms), though it
  never starts SDL. Loading the frameworks accounts for about 0.9 ms of that in
  a small test program.

## Updating

```sh
V=3.4.22   # the new release
curl -fsSLO "https://github.com/libsdl-org/SDL/releases/download/release-$V/SDL3-$V.tar.gz"
shasum -a 256 "SDL3-$V.tar.gz"   # compare with the digest on the release page
tar -xzf "SDL3-$V.tar.gz"
(cd vendor/sdl3 && find LICENSE.txt include src -type f) |
  while read -r f; do cp "SDL3-$V/$f" "vendor/sdl3/$f"; done
```

`cp` names a file that the new release no longer has. A missing header or an
undefined symbol in `zig build cross` names what it added: copy the file, and
add a `.c` file to the `sdl3_*` lists in `build.zig` or a stub to
`sdl_stubs.c`. `zig build test` links and runs SDL, so run it on each system.

Then update the release, commit, date and SHA-256 above, check that both
licenses are unchanged, and compare `SDL_build_config.h` with the release's
`include/build_config/SDL_build_config.h.cmake` for new options.
