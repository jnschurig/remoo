# remoo

A single-binary, dependency-free, terminal-based [libretro](https://www.libretro.com/) frontend, written in Zig.

- Play SNES, NES and Game Boy games in your terminal, using kitty graphics where the terminal supports it and half-block or ASCII rendering everywhere else.
- Detach a game and come back to it, or show and play it in several terminals at once.
- Run headless instances that bots and agents can speed up, slow down and script over a local control socket.

The name is short for **r**etro **emu**lator, and is pronounced "ree-moo".

## About

This section describes the design; see [Status](#status) for what works today.

remoo is an emulator frontend: it doesn't emulate consoles itself. It loads [libretro cores](https://docs.libretro.com/guides/core-list/) (the emulators that RetroArch also uses) at runtime and drives them through the libretro C API. On first use it downloads the core it needs from the libretro buildbot, then keeps that version until you update it explicitly.

Everything else happens in the terminal:

- **Video:** each frame is drawn with the best method the terminal supports: kitty graphics, Unicode half-blocks, or ASCII. The method is chosen automatically and can be overridden. With kitty graphics, pixels keep hard edges at any window size (see [Picture](#picture)).
- **Input:** the keyboard (via the kitty keyboard protocol where available, or the Windows console) and gamepads.
- **Audio:** audio plays through the system's sound output, with no extra libraries to install.
- **Modes:** in game mode, every key goes to the game. A mode key switches to TUI mode, which uses vim-style keys and a Space-leader menu. Running `remoo` with no arguments opens an empty screen, where `o` opens a searchable ROM explorer.
- **Sessions:** each game runs in a background process of its own, and your terminal shows it. You can detach it, leave it running and attach to it later (see [Sessions](#sessions)). There is no daemon. A `:` [command palette](#command-palette) drives any of them from the TUI. Scripts and AI agents can drive any instance through a versioned JSON protocol over a local socket.

It ships as one binary for Linux, macOS and Windows on x86_64 and aarch64, with nothing else to install.

## Status

Pre-alpha: remoo can download and pin a core (see [Cores](#cores)), browse your ROMs and launch them (see [Exploring ROMs](#exploring-roms)), and play a game in the terminal with the keyboard or a gamepad, and sound (see [Playing a game](#playing-a-game) and [Gamepads](#gamepads)). It can detach a game, attach to it again, and show it in several terminals (see [Sessions](#sessions)). A command palette runs the session commands from inside the TUI (see [Command palette](#command-palette)). It keeps game saves and save states, and resumes a game where you quit it (see [Saves and states](#saves-and-states)). It also remembers the audio level, the last ROM, the last launch directory and the controls you remap (see [Controls](#controls)). Settings live in a Lua config file (see [Configuration](#configuration)). The ROM explorer offers to install a missing core; `play` doesn't. It can also run a core headless and dump frames to image files (see [Running a core headless](#running-a-core-headless)).

- [Architecture decisions](docs/decisions.md): what was chosen and why (D1–D15).
- [Roadmap](docs/roadmap.md): ordered work items, each with a seed prompt in [`docs/roadmap/`](docs/roadmap/).

## Building

The Zig version is pinned in [`mise.toml`](mise.toml); install it with [mise](https://mise.jdx.dev/).

```sh
mise install                              # install the pinned Zig and linters
zig build                                 # native binary: zig-out/bin/remoo
zig build test                            # unit tests, several processes at once (-Dtest-shards=N)
zig build cross -Doptimize=ReleaseSafe    # all six targets: zig-out/<os>-<arch>/ (macOS host)
zig build cross-linux cross-windows -Doptimize=ReleaseSafe   # the four that build on any host
zig build lint                            # every linter; comments are banned, except a lone URL
zig build bench                           # benchmarks: zig-out/bin/remoo-bench
zig build bench-control                   # what the control server costs (about two minutes)
zig build bench-memory                    # what reads by bus address cost (seconds)
zig build bench-delay                     # key press to drawn frame (about a minute and a half; -- --input gamepad)
```

The two macOS targets need the macOS SDK (for Core Audio's headers, used by miniaudio, and the frameworks SDL links), so they build only on a Mac; `cross-macos` builds just those. Linux and Windows build from any host.

`remoo-bench encode` times each renderer backend without a terminal; `remoo-bench live` draws in the current terminal at a paced 60 fps and reports frame rate, frame-interval p99 and CPU ([enlarged frames](docs/bench/24-crisp-scaling.md)); `remoo-bench control` measures what the control server costs a headless run ([results](docs/bench/12-control.md)); `remoo-bench memory` times reads by bus address ([results](docs/bench/29-memory.md)). `remoo-bench --help` lists the options.

## Cores

remoo downloads [libretro cores](https://docs.libretro.com/guides/core-list/) from the libretro buildbot's nightly channel and **pins** each one by SHA-256: it keeps the version you installed until you run `remoo core update`.

```sh
remoo core install snes gb            # systems or core names: snes9x, fceumm, nestopia, gambatte, sameboy, ...
remoo core list                       # installed cores, rechecking each hash
remoo core update                     # every installed core (or name some)
remoo core update --check             # change nothing; exit 10 if an update is available
remoo core remove gambatte
remoo core use nes nestopia           # make an installed core the active one for a console
```

| System | Default core | Alternative |
| --- | --- | --- |
| `snes` | snes9x | — |
| `nes` | fceumm | nestopia |
| `gb`, `gbc` | gambatte | sameboy (not on linux-aarch64) |

**The active core.** Each console (`snes`, `nes`, and `gb` for Game Boy and Color together) has one active core, which the ROM explorer, `remoo play` and `remoo run --playable` use. Until you choose one it is the default core, or the alternative if only that is installed. `remoo core use` changes it from the next launch on, and `remoo core list` shows it. `--core <name|path>` uses another core for one launch and doesn't change it. If the active core is gone, remoo says so instead of using another; `core remove` of an active core goes back to the default. Any other `remoo run` ignores your choice and uses the default, so that it can't change a script.

Save states load only in the core that made them, while game saves are shared by all cores of a system.

Installing a core that is already installed does nothing and makes no network request. `install` prints the core, its version and build date, whether it was signed, and the start of its SHA-256. `list` shows each core's status: `ok`, `modified` (the library no longer matches its pin), `missing` (a record without a library) or `broken record`. `update` is the only command that changes an installed core, and it also repairs a `modified`, `missing` or broken one. It refuses a signed build older than the one pinned unless you pass `--allow-downgrade`. With several names, each is handled in turn and the exit status is 1 if any failed.

**Signatures.** On linux-x86_64, linux-aarch64 and windows-x86_64 the buildbot signs every core, and remoo checks the signature against libretro's public keys before installing. A signature that is present but doesn't verify always stops the install. If the buildbot publishes no signature for a core, `install` and `update` refuse it unless you pass `--allow-unsigned`, which records it as `unsigned`.

**macOS cores are not signed by libretro.** remoo trusts the first download (protected only by HTTPS) and pins it by hash, so later changes are detected. Install says so each time.

**windows-aarch64:** the buildbot publishes no cores for it, and an x64 DLL can't load into an ARM64 process. `core install` and `core update` fail with a message; supply an ARM64 core yourself and pass `--core <path>`.

Cores live in the per-user data directory (`remoo --help` shows it), beside one `<core>.json` pin record each:

| OS | Directory |
| --- | --- |
| Linux | `$XDG_DATA_HOME/remoo/cores` (default `~/.local/share/remoo/cores`) |
| macOS | `~/Library/Application Support/remoo/cores` |
| Windows | `%LOCALAPPDATA%\remoo\cores` |

**Network.** HTTPS uses the system's certificate store, with no fallback to unverified TLS. `https_proxy`, `HTTPS_PROXY` and `all_proxy` are honored; `NO_PROXY` is not. The config key `cores.buildbot_url` replaces the base URL (default `https://buildbot.libretro.com/nightly`) for a mirror, and `REMOO_BUILDBOT_URL` overrides it; it must be `https://`, and signatures are still checked. Connecting times out after 15 s, and a download stalled for 30 s fails. When stderr is a terminal, a progress line shows while downloading.

## Exploring ROMs

Run `remoo` with no arguments in a terminal: it opens an empty screen with a status line. There `o` opens the ROM explorer, `?` shows the keys, Space opens the menu (`c` [controls](#controls), `q` quit), and Ctrl-C twice quits. The ROM explorer is a panel, and takes the whole window only when that is too small for one. It shows one directory at a time, its subdirectories and then its ROM files (`.sfc`/`.smc`, `.nes`, `.gb`, `.gbc`, each shown with its system), and starts in the directory you last launched a ROM from, else `roms.dir` from the [config](#configuration), else the working directory. With `roms.open_last = true` it launches the last ROM you played straight into game mode instead (a ROM or core that's gone opens the ROM explorer in its directory, with a notice saying why).

```sh
remoo                                     # explore ROMs, starting in the last launch directory
remoo --core ./snes9x_libretro.dylib      # use this core for every launch
remoo --renderer halfblock --mode-key ctrl-g
```

It takes `--core`, `--renderer`, `--filter`, `--scale`, `--keyboard`, `--mode-key`, `--overlay` and `--no-audio` as `play` does. Options for one ROM (`--speed`, `--paused`, `--duration`, …) belong to `play`.

| Key | |
| --- | --- |
| `j` `k`, ↓ ↑ | Down, up |
| `g` `G`, Home End | First, last entry |
| PgDn PgUp, Ctrl-D Ctrl-U | A page down, up |
| `l`, → | Into the directory |
| `h`, ← | The parent directory, with the one you left selected |
| Enter | Into the directory, or launch the ROM |
| `/` | Search: type to filter (Space separates terms); Enter keeps the filter, Esc clears it |
| `:` | Go to a path (absolute, relative or `~`): Tab and Shift-Tab complete, Enter goes there or launches the ROM |
| `~` | Go to `roms.dir` (a notice says how to set one if it isn't) |
| `R` | Re-read the directory |
| `i` | Back to the loaded game (Esc too, once nothing is left to close) |
| `?` | Help (in a prompt, `?` is typed instead) |
| Space (the leader) | The menu: these actions, `v` [video](#picture), `c` [controls](#controls), "back to game" when a game is loaded, and `q` quit |

Enter on a ROM launches it with its console's [active core](#cores). If that core isn't installed, remoo asks, then installs it as `remoo core install` does (see [Cores](#cores)), showing progress; Esc cancels. Once a game is running, `o` in TUI mode goes back to the ROM explorer and pauses the game, which stays loaded. The ROM explorer then opens as a panel over the game, which shows dimmed around it (and, with kitty graphics, darker still behind the list). `i`, or Esc once nothing is left to close, returns to it, resuming it only if it was running. With no game loaded, Esc returns to the empty screen. Launching a different ROM asks first; the game you leave gets its resume state and save written (see [Saves and states](#saves-and-states)), so launching it again picks up where you were. If the ROM already has a session running, remoo asks whether to attach to it or start another. Quitting works as in `play`.

Directories are read in the background, so a slow network mount never freezes remoo: after a moment a "Reading…" notice appears, and Esc gives up on it. If the remembered directory (or `roms.dir`) is gone or doesn't answer within 3 s, the ROM explorer opens the working directory instead and says so. The last launch directory is remembered in `state.json` (see [Configuration](#configuration)).

Names are shown as they are, except that control characters, invalid UTF-8 and bidi overrides are shown escaped and dimmed (`\e`, `\x8f`, `\u{202E}`), so a file name can't disturb the screen. Hidden files and other file types (including `.zip`) aren't listed.

Browsing, launching, switching between snes9x and gambatte in one process, installing a missing core and a stuck network mount were verified in Rex ([results](docs/bench/08-browser.md)).

## Playing a game

`remoo play` loads a core and a ROM and draws the game in the current terminal, using the renderer `remoo detect` would pick, and plays its sound on the system's default output device. A wall-clock timer paces the game, and the sound's rate is corrected by a tiny amount so that it neither drifts nor crackles; about 24 ms of it is kept buffered (`audio.buffer_ms`). Each frame is drawn as soon as it has run. Drawing is decoupled from emulation, so at high speed remoo emulates every frame but draws at most `--present-fps` of them.

```sh
remoo play game.sfc                       # the active core for .sfc (snes)
remoo play game.sfc --core snes9x --speed 4 --present-fps 30 --overlay
remoo play game.sfc --core ./snes9x_libretro.dylib
remoo play testdata/testcore.rom --core zig-out/lib/remoo_test_libretro.dylib --renderer halfblock
```

| Option | |
| --- | --- |
| `--core <name\|path>` | The core: an installed core or system (`snes9x`, `snes`), or a library path (anything containing `/` or `\`, or ending in `.so`, `.dylib` or `.dll`), used as is. A system means its console's [active core](#cores). Default: the system for the ROM's extension (`.sfc`/`.smc`, `.nes`, `.gb`, `.gbc`). An installed core is checked against its pinned hash before it loads |
| `--speed <x>` | Starting speed: a multiple such as `0.25` or `4`, or `max` for unthrottled (default 1) |
| `--present-fps <f>` | Draw at most `<f>` frames per second (default: the core's fps) |
| `--overlay` | Start with the detailed stats in the status line: presented fps, bytes/s, encode and write time per second, lag, and the estimated sound delay with its underrun and overrun counts |
| `--no-audio` | Don't open an audio device: play silently |
| `--paused` | Start paused, showing the first frame |
| `--duration <s>` | Quit after `<s>` seconds |
| `--state <state>` | Start in this save state instead of the resume state: `1`–`9` (a slot), `quick`, `resume`, a named state, or an absolute path to a state file (see [Saves and states](#saves-and-states)) |
| `--renderer <name>` | `kitty`, `halfblock`, `ascii` or `auto` (default) |
| `--filter <name>` | How kitty graphics enlarge the picture: `sharp` (default), `nearest` or `smooth` (see [Picture](#picture)) |
| `--scale <s>` | The picture's size with kitty graphics: `fill` (default), `auto`, or `1x` to `9x` (or `1` to `9`) |
| `--keyboard <mode>` | `auto` (default: the kitty keyboard protocol if the terminal reports it, else game input is disabled), `kitty` (push the protocol even if detection didn't see it) or `legacy` (game input without releases, for automation: see below). Ignored on Windows, which always uses console input |
| `--mode-key <chord>` | The Ctrl chord that switches between game mode and TUI mode (default `ctrl-]`): `ctrl-a`…`ctrl-z` (not `ctrl-c`), `ctrl-[`, `ctrl-]`, `ctrl-\`, `ctrl-^`, `ctrl-tab`, `ctrl-enter`, `ctrl-backspace` or `ctrl-esc` (`ctrl+` works too) |
| `--option`, `--system-dir`, `--save-dir` | As for `run` |

The bottom row is a status line: the mode (`GAME` or `TUI`, plus a flag: `LEGACY` with `--keyboard legacy`, `GAME MODE DISABLED` in white on red, `GAMEPAD ONLY` where only a [gamepad](#gamepads) can play, or a yellow 󰌐, `NO GAME KEYS` without Nerd Font icons, once a game key is pressed on a keyboard that doesn't report key releases, such as an on-screen one; `:messages` says why), the ROM and core (or the detailed stats, toggled with `d`), then the audio (`vol 80%`; `mute 80%` with the kept volume struck through; or `no audio` when there is no sound; 󰕾 `80%` and 󰖁 `80%` with Nerd Font icons) and the emulated fps and speed. The audio item shows the setting, so it still reads `vol 80%` while paused or fast-forwarding. A narrow window cuts the right end first, so the fps and speed go before the audio.

### Keys

remoo is modal, like vim. `play` starts in **game mode** (vim's insert mode), where keys go to the game. The **mode key** switches to **TUI mode** (normal mode), where the game pauses, dimmed so it's clear it isn't taking input, and keys control remoo. The mode key is Esc where the terminal reports key releases (the kitty keyboard protocol, the Windows console), and Ctrl-] everywhere, and it toggles: pressed in TUI mode, it goes back to the game. With the menu or a prompt open, Esc closes that first. Space (the leader, `input.leader` in the [config](#configuration)) opens the leader menu in either mode; in game mode the game stays bright and in game mode, its buttons released until the menu closes.

Game mode, controller 1's default keys (see [Controls](#controls) to change them):

| Key | NES, Game Boy | SNES, RetroPad |
| --- | --- | --- |
| `e` `s` `d` `f` | Up, Left, Down, Right | same |
| `l` `k` | A, B | same |
| `i` `j` | — | X, Y (a SNES diamond: X top, Y left, B bottom, A right) |
| `a` `;` | — | L, R |
| `h` `g` | Start, Select | same |
| `+` or `=`, `-`, `0` | Faster, slower, normal speed, as in TUI mode (not buttons) | same |
| Space | The leader menu, staying in game mode (not a button) | same |
| Ctrl-S, Ctrl-L | Quick save, quick load (not buttons; see [Saves and states](#saves-and-states)) | same |
| `.` | Step one frame, while paused (Space `p`); a button held meanwhile applies to the stepped frame | same |

Keys are matched by the character they type, with Shift ignored, and never with Ctrl, Alt or Super held. On a non-US layout, Ctrl-] may be awkward to type or not reach the terminal at all: pick another chord with `--mode-key` (`input.mode_key` in the config).

TUI mode:

| Key | |
| --- | --- |
| `p` | Stay paused when you go back to the game (the status line says `paused (p)`); `p` again undoes it |
| `.` | Step one frame; hold it to step at the key-repeat rate |
| `+` or `=`, `-`, `0` | Faster, slower, normal speed (0.25×, 0.5×, 1×, 2×, 4×, 8×, max) |
| `d` | Show / hide the detailed stats |
| `i`, Enter, the mode key | Back to the game |
| `o` | Back to the ROM explorer, pausing the game (only when started from the ROM explorer) |
| `:` | The [command palette](#command-palette); Space `:` in game mode |
| Space | The leader menu: `p`, `.`, `d`, `i`, `o` and `:` as here, `f` framerate, `a` audio, `v` [video](#picture), `c` [controls](#controls), `s` save state, `l` load state, `r` reset and `q` quit / sessions; Space or Esc closes it |

**Framerate.** Space `f` opens the framerate menu, for this game: `+` or `=`, `-` and `0` change its speed, `p` pauses or resumes, and `.` steps one frame while paused. Its `s` opens the sync menu, whose same keys act on **every running remoo**, headless runs included: `+` and `-` move each one step from its own speed, `0` sets them all to 1×, `p` pauses them all if any is running and otherwise resumes them all, and `.` steps those that are paused. Both menus stay open after each key, so `p` then `.` `.` `.` walks through frames; Esc or Space goes back one menu. A notice says how many instances changed, were skipped (running, for `.`; covered by another screen, for `.` and resuming) or failed.

**Audio.** Sound plays at 1× only: pausing, stepping, other speeds and the ROM explorer are silent, and every change fades in or out over a few milliseconds, so there are no pops. Space `a` opens the audio menu, which shows the volume: `m` mutes or unmutes, `k` (or ↑) raises the volume by 20 points (`audio.step`), `j` (or ↓) lowers it (either one also unmutes, stepping from the volume kept while muted), and Esc or Space closes it. The volume and mute are remembered between runs (100 %, unmuted, the first time); `audio.volume = 60` starts at 60 % instead. With no device, or one that stops, the game goes on silently and the menu and the log say why. Audio plays on the machine remoo runs on, so over SSH it plays on the remote host. Ten minutes of sound at the default buffer were verified in Rex ([results](docs/bench/13-sessions.md)).

The game runs only in game mode: TUI mode pauses it, and Space `p` in game mode pauses or resumes it there. While it is paused, `.` steps one frame in either mode, so you can step through a game frame by frame, holding its buttons as you go. If game input is disabled (below), TUI mode doesn't pause, and `p` pauses and resumes the game.

Space `r` presses the console's reset button, after a confirmation (progress since the last in-game save is lost). The game's save is written first. The game keeps its paused or running state.

Space `q` opens the quit menu: `q` quits remoo, `x` ends the game, `d` detaches, and `s` opens the session explorer (see [Sessions](#sessions)). When remoo was started with no arguments, `x` and `d` go back to the empty screen, as does a game that ends by itself, with a message saying what happened. Ctrl-C twice within 3 s also quits, from anywhere (the first shows a prompt; the game keeps running meanwhile). Quitting or closing writes a resume state, and the next launch picks up there (see [Saves and states](#saves-and-states)). If remoo stops responding (a core stuck in a loop, or a terminal that stopped reading), two Ctrl-Cs quit at once with exit code 130.

**Game input needs key releases.** Holding a button means knowing when the key goes up, and only the [kitty keyboard protocol](https://sw.kovidgoyal.net/kitty/keyboard-protocol/) (Ghostty, kitty, WezTerm, Rex, foot) and the Windows console report releases. Elsewhere (tmux, Terminal.app, a terminal reached over a slow link) only a [gamepad](#gamepads) can play, and without one game input is **disabled**: `play` starts in TUI mode with a red `GAME MODE DISABLED` flag, and `i`, Enter and the mode key ask the terminal for the protocol again: if it is there, game mode starts; if not, a notice says why. Everything else (pause, speed, stats, the menu, quitting) works. If your terminal has the protocol but detection missed it, try `--keyboard kitty`. If the protocol stops working mid-game (keys start arriving without releases), remoo asks the terminal whether the protocol is still on. If it is not, remoo releases every button, pauses, and says so in a box; `i` checks again later.

**On-screen keyboards,** such as an iPad's in Rex, send letters without releases even where the protocol is on. They work in the ROM explorer, TUI mode, menus, prompts and the command palette, and in game mode for the leader and the speed keys, but they never press a game button. The first one that would have puts the yellow 󰌐 in the status line.

**`--keyboard legacy`** is for automation, such as scripted key presses into a pty: game input works without releases, each key press holding its button for a fixed 100 ms. To keep holding, resend the key within 100 ms (a held key's auto-repeat does this, but only for the last key pressed, and only after the repeat delay). A `LEGACY` flag shows in the status line. Esc isn't the mode key on this path; use Ctrl-].

**Pasting** does nothing on macOS and Linux: remoo turns on bracketed paste and discards whatever is pasted, so pasted text never reads as key presses. The exception is the [command palette](#command-palette)'s prompt, which takes the text up to its first line break and never runs it by itself. On Windows a paste arrives as ordinary key events: it does act on the game, and in the prompt a line break in it runs what precedes the break.

Holding and releasing keys was verified in Ghostty and Rex, and game input disabled in Terminal.app and under GNU screen ([results](docs/bench/06-keyboard.md)). kitty and WezTerm are covered by the protocol tests only.

On exit remoo prints a summary (`N frames in S s: emu X fps, presented Y fps`, then an audio line with the device rate and the underrun and overrun counts). Resizing the terminal refits the picture. Anything a core prints to stdout or stderr goes to the log (as `core: stdio: …`), never to the screen; snes9x, for example, prints `Map_HiROMMap` while loading a HiROM game. Pacing and decoupling were measured in Ghostty and Rex: see [the verification results](docs/bench/05-play-loop.md).

**Windows:** `play` is built and tested in CI only, not run in a real console. Pacing uses a high-resolution waitable timer, resizes come from console window events, and keys are read as console key events with real releases. Output that a core writes to stdout or stderr is **not** contained on Windows yet and can corrupt the display.

## Gamepads

Connect a gamepad, before or while remoo runs. A message names it and its controller (`DualSense: controller 1`). No gamepad button is bound at first: bind them in the [controls screen](#controls) or in the [config](#configuration), for each system. Keys and gamepads work at the same time.

**Names.** The controls screen shows each button as it is printed on your gamepad: ✕ ○ □ △ on a PlayStation one, A B X Y on an Xbox one, and likewise for Switch, GameCube, SNES, NES, N64 and Genesis ones. A model remoo doesn't know shows button numbers, such as `j01`. With `status_line.icons = "ascii"` symbols are words ("Cross"). With no gamepad connected, the names of the last one stay, or positions if there was none.

Files name the buttons by position, so a mapping means the same on every brand: `south` (Xbox A, PlayStation ✕), `east` (B, ○), `west` (X, □), `north` (Y, △), `l1`, `r1`, `start`, `select`, `dpup` and so on. Sticks and triggers act as buttons. A left stick direction that isn't bound acts as the d-pad's.

Until 2027 every controller started with built-in gamepad buttons. Ones saved in `controls.lua` or `config.lua` still work; a controller that relied on the built-in ones is now unbound.

**Controller numbers.** Each gamepad takes the lowest free number, and gets it back when it reconnects if it is still free. One beyond the system's controllers does nothing in games, and its notice says so: Game Boy starts with one controller, SNES and NES with two, and `a` in the [controls screen](#controls) adds more. Disconnecting releases its buttons, and the game runs on.

**remoo's own functions.** A gamepad button can also switch to TUI mode and back, pause, step a frame, change the speed, quick save and load, or change the volume, in every system and in game and TUI mode. None is bound at first: bind them under **Global** in the controls screen. A button bound there no longer reaches games. Don't count on the Guide button (Xbox, PS): macOS takes it for itself, and Steam may too while it runs.

**Without key releases** (Terminal.app, tmux) a gamepad still plays. The status line shows `GAMEPAD ONLY`, and keys bound to game buttons do nothing. A game starts in game mode if a gamepad is connected at the start and you haven't pressed a key yet. If you connect one later, press `i` to play.

**Focus.** A gamepad acts only while remoo's terminal has focus. With `input.gamepad.accept_background_input = true` it always acts, in **every** open remoo at once: one press plays each one's game, and a button bound to TUI mode switches each one's mode. On Windows, a gamepad that only DirectInput supports works in one remoo at a time.

**Unknown gamepads.** remoo knows the gamepads in SDL's built-in list. To add others, put a `gamecontrollerdb.txt` in SDL's format, such as the [community's](https://github.com/mdqinc/SDL_GameControllerDB), beside `config.lua`. It is read at the start. A message counts its bad lines, and the log names each.

Any other gamepad or joystick works too, but remoo doesn't know where its buttons are, so they have numbers: `j01` to `j32`, `axis1-` and `axis1+` to `axis8+` for sticks, and `hat1-up`, `hat1-right`, `hat1-down` and `hat1-left` to `hat4-left` for d-pads. It gets a controller number when one of its buttons is first pressed, since some other devices also report themselves as joysticks. Numbers fit one model only: another one may number its buttons differently, and so may another operating system.

**Limits.**
- **SSH:** a gamepad must be connected to the machine remoo runs on, not to the one you sit at. One paired with an iPad doesn't reach remoo either.
- **Linux:** you need permission to read `/dev/input/event*`, which a desktop login normally gives for gamepads. A message names a gamepad that can't be read.
- **macOS:** wired Xbox 360 gamepads don't work.
- Gamepads don't move through menus, the ROM explorer or panels, and there is no rumble.

The symbols of Switch, GameCube, SNES, NES, N64 and Genesis gamepads come from SDL's source and haven't been checked on real ones.

Tried by hand on macOS: a DualSense over USB, a DualShock 4 over Bluetooth, and an Xbox One S gamepad over both. On Linux and Windows only the automated tests have run, with virtual gamepads; no real one has been tried there. A press is drawn about 1 ms later than a key's ([results](docs/bench/15-gamepad.md)).

## Picture

With kitty graphics, remoo enlarges the picture itself, because terminals blur what they enlarge. The picture always keeps the console's aspect ratio. Two settings decide how it looks; half-block and ASCII ignore both and fill the window.

**Filter:** how the picture is enlarged.

| Filter | |
| --- | --- |
| `sharp` (default) | Each pixel becomes a hard-edged block of whole screen pixels. The terminal stretches the rest, which softens edges slightly |
| `nearest` | The exact size, every edge hard. Pixel widths can differ by one screen pixel |
| `smooth` | The terminal does all the enlarging and blends the pixels. This sends the least data |

**Scale:** how big the picture is.

| Scale | |
| --- | --- |
| `fill` (default) | As large as the window allows |
| `1x` to `9x` | That many screen pixels per line of the game, exactly. On a HiDPI screen these are the small physical pixels. If the window is too small, the picture is shown as `auto` until it fits again |
| `auto` | The largest whole number that fits, at any window size |

Set them with `--filter` and `--scale`, with `video.filter` and `video.scale` in the [config](#configuration), or while playing:

- Space `v` opens the video menu: `f` fill, `a` auto integer, `1`–`9` a whole number, `s` sharp, `n` nearest and `m` smooth. It marks what is chosen, shows sizes that don't fit faint, and stays open so you can compare; Esc or Space closes it.
- `:filter <name>` and `:scale <s>` in the [command palette](#command-palette) do the same. Without a value, they say what is on and what limits it.

A choice made while playing applies to this terminal only, until remoo exits.

**Slow links.** Over SSH, remoo usually has to send every frame through the terminal's input, so it enlarges at most 2× and the terminal does the rest. That is still about twice the data of the original frame; use `--filter smooth` if the link is slow.

If the terminal doesn't report its cell size, remoo can't tell how large the picture is, so both settings are ignored. The video menu and the log say so.

## Sessions

Every game you start with `play` or the ROM explorer is a **session**: a background process that outlives the terminal showing it. If you only play and quit, you won't notice.

```sh
remoo play game.sfc                       # Space q d detaches: the game goes on without you
remoo ls                                  # what is running
remoo attach ab                           # show it again: an id, the start of one, a name or a pid
```

Attaching and detaching change nothing about the game: a running one goes on running, a paused one stays paused, and the speed and mode are as they were. `--fps N` limits how often `attach` draws, `--no-audio` leaves the sound alone, and `--renderer`, `--filter` and `--scale` choose how it draws, as for `play`. The keys are those of `play`.

**Leaving.** Space `q` `q`, Ctrl-C twice and closing the window end the session, once it has saved, unless another terminal shows it too. Space `q` `d` detaches it, and the game runs on without a terminal. If remoo itself crashes or is killed, the session goes on.

**The session explorer.** Space `q` `s`, over a game or on the empty screen, lists every running session, headless runs included. Sessions that start or end elsewhere appear and disappear by themselves. The state says `paused` for a game that stays paused when nothing is open over it, and `in menu` for one that only waits for an explorer, the controls or the named states to close, as the game shown does while this list is open.

| Key | |
| --- | --- |
| `j` `k`, ↓ ↑ | Down, up |
| `a`, Enter | Attach the selected session; the one shown is detached |
| `p` | Pause or resume the selected session, without attaching to it |
| `d` | Detach the session shown here |
| `x` | End the selected session (asks first) |
| `?` | Help |
| Esc | Close |

**Several terminals** can show and play one session, each with its own renderer, size and frame rate. The status line then says how many (`2 clients`). A button is down while any of them holds it, and switching between game and TUI mode switches it for all. While one has an explorer or the controls open, the game is paused, and the others say so. Each plays the sound, with its own volume and mute; two on one machine are heard slightly apart, so mute one (Space `a` `m`) if that bothers you. Space `q` `x` ends the session for everyone, and asks first.

**Saving.** A detached session is saved once, as you detach it, and then only by hand until you attach it again, so that a forgotten one can't overwrite newer progress (see [Saves and states](#saves-and-states)).

A `run --headless` started without `--playable` can only be watched: it takes speed, pause and end from you, but no buttons.

## Command palette

`:` opens a prompt that runs the session commands of the command line (`remoo --help` lists them), on the game shown or on any other running session. It works in TUI mode, on the empty screen and in a watch-only session; in game mode, use Space `:`. In the ROM explorer `:` is the path prompt.

```
:step 60                                  the session shown
:save-state "before the boss"
:pause @bot                               another one: an id, the start of one, a name or a pid
:spawn --rom ~/roms/game.sfc --playable --name mine
:attach @mine
```

A session is always written with `@`, right after the command; without one, the command acts on the session shown. Apart from that, `:step @bot 60` is `remoo step bot 60`, with the same arguments, options and defaults. Only `raw` and `watch-ram` are missing, and `:pause` also resumes a paused game (it ends a `step` under way), where `remoo pause` only pauses. `:speed +` and `:speed -` go one step faster or slower, as `+` and `-` do. remoo adds a few commands of its own:

| Command | |
| --- | --- |
| `spawn` | Start a game in the background, as `remoo spawn` does: watch-only and saving nothing, unless you add `--playable`. It takes over the config and the `--saves.*` flags this remoo was started with |
| `ls` | List the running sessions |
| `attach @<session>` | Show another session; the one shown runs on |
| `detach` | Stop showing this session, as Space `q` `d` does |
| `messages` | Show what has happened in this remoo |
| `filter [sharp\|nearest\|smooth]`, `scale [fill\|auto\|1x..9x]` | Change the [picture](#picture) in this terminal; without a value, say what is on |

Nothing asks for confirmation: `reset`, `kill`, `delete-state` and `import-sram` act at once. `input` holds its buttons until the next `input`; `input none` lets go.

| Key | |
| --- | --- |
| Tab, Shift-Tab | Complete commands, options, sessions, states, files, buttons, memory spaces, speeds, filters and scales; again for the next or previous match |
| ↓ ↑ | Highlight the next or previous match and fill it in; the list scrolls, and the slider beside it shows how far down you are |
| Ctrl-P, Ctrl-N | The commands run before, since remoo started |
| Ctrl-W, Ctrl-U | Delete the last word, or everything |
| Enter | Run the text shown |
| Esc | Close. A command that is still running goes on, and a notice gives its result; only `attach` is cancelled |

A short answer appears in the status line and a longer one in the message view. An error stays in the prompt, so you can correct the text.

**Quoting.** Words are split as in a shell: put a name with spaces in single or double quotes. A leading `~` is your home directory, and relative paths count from the directory remoo was started in. There are no variables, globs or pipes. On macOS and Linux a backslash makes the next character literal (`before\ the\ boss`); on Windows it is an ordinary character, so `C:\roms\game.sfc` needs no quotes.

**The message view** (`:messages`) lists everything remoo has told you since it started, each with its time and an icon for information, a warning or an error, and the commands you ran with their answers, newest last. A message that repeats is listed once, with a count (`×5`). Each one also appears in the status line for a moment and is written to the log. The game runs on behind the view. It is kept in memory only, up to 10,000 lines.

| Key | |
| --- | --- |
| `j` `k`, ↓ ↑, `g` `G`, Home End, PgDn PgUp, Ctrl-D Ctrl-U | Move |
| Enter | Unfold or fold a long answer |
| `r` | Switch an answer between text and the session's raw JSON |
| `/` | Show only the messages, and commands with their answers, that match. Enter keeps the filter, Esc clears it |
| `y`, `Y` | Copy the selected line, or its block, as it is before wrapping and folding, without the time. A block is a command with its answer, or a message; a bracket on the left joins its lines, brighter for the selected one. This needs a terminal that lets programs set the clipboard (OSC 52) |
| `:` | The prompt |
| `?` | Help |
| Esc | Clear the filter, or close |
| Space (the leader) | Close |

## Saves and states

remoo keeps a game's own save (its battery-backed SRAM) and save states for you, so quitting never loses your place.

**Game saves** load when the game starts and are written within 10 s of the game changing them (`saves.autosave_interval`), and again on reset, on switching ROMs and on quitting. So killing remoo loses at most those few seconds of in-game saving. The files are raw `.srm`, the same as RetroArch's, so they copy in and out. A `.srm` beside the ROM isn't used: to bring one in, run `remoo saves import game.sfc` (or `remoo saves import game.sfc old/game.srm`); it says where saves now live, and asks before replacing a save there (`--force` doesn't ask).

**Save states** freeze the whole console. Space `s` opens the save menu and Space `l` the load menu, in game or TUI mode: `1`–`9` save to or load that slot (each line shows when it was saved, or `empty`), and `e` opens the named states. Saving into a slot replaces what was there without asking. Ctrl-S quick-saves and Ctrl-L quick-loads, at once (`input.quick_save`, `input.quick_load`; each must be a Ctrl chord or a function key, and isn't sent to the game). The menus don't pause the game, so for an exact frame, pause first (Space `p`, or TUI mode) and step with `.`. A state is refused, with a notice, if it is from another ROM or another core, or the file is damaged; the game is left as it was.

**Named states.** `e` in either menu opens a list of the game's named states, newest first, over the paused game:

| Key | |
| --- | --- |
| `j` `k`, ↓ ↑, `g` `G`, Home End, PgDn PgUp, Ctrl-D Ctrl-U | Move |
| `/` | Filter; Enter keeps it, Esc clears it |
| Enter | Load the selected state (load menu), or save over it after asking (save menu) |
| `n` | Type a new name (save menu) |
| `d` | Delete the selected state (asks first) |
| `?` | Help |
| Esc, Space (the leader) | Close |

From the save menu it opens with a name prompt: type a name and press Enter (it asks before replacing a state of that name). Tab completes the name from the list and pressing it again cycles through the matches (Shift-Tab backwards); ↑ ↓ move the selection; Esc leaves the prompt for the list. Names are up to 64 characters, and can't contain `/ \ : * ? " < > |`, start with `.`, or end with a space or `.`. Whether `Boss` and `boss` are one state is up to the filesystem (usually one on macOS and Windows, two on Linux).

**SRAM export and import.** `s` in the save menu writes the game's own save (its SRAM) to a file, and `s` in the load menu replaces it with a file's, over the paused game. The path starts out as the game's normal `.srm`, and any file name works; a path that isn't absolute counts from that file's directory, and `~` is your home directory.

| Key | |
| --- | --- |
| Ctrl-W, Ctrl-U | Delete the last part of the path, or all of it |
| Tab, Shift-Tab | Complete the path; again for the next or previous match |
| Enter | Export (asks before replacing a file other than the game's normal save), or import (always asks) |
| Esc | Stop reading a directory, or close |

Exporting to the normal `.srm` is how you save SRAM by hand; `.srm.bak` still holds the save from before this session first wrote it. Importing resets the game. If the file has another size than the game's SRAM, as much as fits is used and a notice says so. `remoo export-sram <session> <file>` and `remoo import-sram <session> <file>` do the same from a script.

**Resume.** Quitting a game (Space `q` `q`, Ctrl-C twice, closing the terminal window, `kill`) or ending it (Space `q` `x`) saves its state as `resume.state` and its game save, and the next time you open that ROM (`play`, the ROM explorer, `roms.open_last`) it starts there with a "Resumed" notice. Switching to another ROM in the ROM explorer does the same for the one you leave. `saves.resume = false` turns this off. `--state` starts somewhere else for one launch, leaving the resume state alone:

```sh
remoo play game.sfc --state 3             # slot 3
remoo play game.sfc --state boss          # the named state "boss"
remoo play game.sfc --state ~/states/x.state
remoo run --headless --rom game.sfc --frames 60 --state quick
```

A missing or refused state is an error (exit 1), never a silent fresh start.

**Where they live.** Under `saves.dir` if you set it, else the data directory:

| OS | Directory |
| --- | --- |
| Linux | `$XDG_DATA_HOME/remoo` (default `~/.local/share/remoo`) |
| macOS | `~/Library/Application Support/remoo` |
| Windows | `%APPDATA%\remoo` |

```
saves/<system>/<rom>.srm                  the game save (system: snes, nes, gb, gbc; rom: the file name without its extension)
states/<system>/<rom>/slot1.state …       slot1–slot9, quick, resume
states/<system>/<rom>/named/<name>.state
```

Each file is written whole (to a temporary file, then renamed) on a background thread, so saving never stutters the game, and the file it replaces is kept beside it as `.bak` (`game.srm.bak` holds the save as it was when you started playing). To undo a save or a load, copy the `.bak` back by hand.

Things to know:
- Game saves are keyed by system and ROM file name, as in RetroArch: two ROMs with the same name share one.
- A save state includes the game save. Loading an older state takes the game save back to that point too, and it is then written. After a crash, the next launch resumes from the last time you *quit*, so in-game saves made since then are replaced (`.srm.bak` still has them).
- A ROM that already has a session: `play` and the ROM explorer ask whether to attach to it (`a` or Enter), start another (`s`), or cancel (any other key). While two sessions of a ROM run, neither saves by itself (a red glyph in the status line says so), so they can't overwrite each other's progress. Once only one is left, a save by hand (Ctrl-S, for example) turns its automatic saving on again.

## Controls

Each system has its own controls: `snes`, `nes`, `gb` (Game Boy and Game Boy Color) and `retropad`, the full RetroPad, for a ROM whose extension remoo doesn't know, played with a core given as a path (the test core, for one). The system comes from `--core` when it names a system or a known core, else from the ROM's extension. A system has one or more **controllers**; controller 1 is the core's first port, controller 2 its second, and so on. Each button of a controller has at most one key and one gamepad input. A key is bound to at most one button of a system, and a gamepad input to at most one button of a controller, since each controller has its own [gamepad](#gamepads).

| System | Buttons | Controllers (default, max) |
| --- | --- | --- |
| `snes` | Up, Down, Left, Right, A, B, X, Y, L, R, Start, Select | 2, 5 (multitap) |
| `nes` | Up, Down, Left, Right, A, B, Start, Select | 2, 4 (Four Score) |
| `gb` | the same as `nes` | 1, 2 (SameBoy's link mode; with gambatte controller 2 does nothing) |
| `retropad` | the same as `snes` | 1, 8 |

Controller 1 starts with the keys above; the other controllers start without keys, and none has [gamepad buttons](#gamepads). A controller beyond the console's own count reaches the core's port, but whether the core reads it (snes9x's multitap, for one) is the core's choice: remoo doesn't select port devices yet.

**The controls screen.** Space `c` opens it, from the ROM explorer (at the list of systems) or over a game (at the game's system), drawn like the ROM explorer: a panel over a loaded game, which pauses while it is open and resumes on close if it was running. Closing it returns where it was opened. Each button has a **Key** and a **Gamepad** column, and the view names the gamepad connected to that controller. The list starts with **Global**, which binds gamepad buttons to remoo's own functions; it shows their keys too, which can't be changed there. Every change applies at once, to the running game too, and is saved at once.

| Key | |
| --- | --- |
| `j` `k`, ↓ ↑ | Down, up |
| `l`, →, Enter | Open the system or Global (in the list) |
| `l`, → and `h`, ← | The Gamepad column, the Key column (in a system) |
| `H` `L`, Shift-Tab Tab | The previous, next controller (tabs across the top) |
| Enter | Bind the selected button: press a key or a gamepad button, and it goes in its own column. Esc cancels |
| `b` | Bind every button of the controller in turn. Esc skips one; the last one ends it (not in Global). A key or gamepad button that belongs to one further down moves without asking, so skipping that one leaves it unbound |
| Backspace, Delete | Unbind the selected key or gamepad button |
| `a` | Add a controller, with nothing bound (up to the system's maximum) |
| `d` | Remove the last controller (asks first when it has bindings; at least one stays) |
| `R` | Reset the system to its default keys and no gamepad buttons, or Global to nothing bound, taking it out of `controls.lua` (asks first) |
| `h`, ← | Back to the list of systems (from the Key column) |
| `?` | Help |
| Esc | Back one layer; closes the screen from the list |
| Space (the leader) | Close the screen, from anywhere but the binding prompt |

In the binding prompt, a key that can't be bound is refused with the reason, and the prompt waits for another. Bindable: printable characters, Space (when it isn't the leader), Enter, Tab, Backspace, the arrows, Home, End, PgUp, PgDn, Insert, Delete, F1–F12, and Left and Right Shift. Not: Esc, Ctrl-C, the leader, the mode key, the speed keys (`+`, `=`, `-`, `0`), Ctrl, Alt, Super or Caps Lock alone, or a chord (a key with Ctrl, Alt or Super). A leader or mode key that is a Ctrl chord arriving as a plain key without the kitty keyboard protocol (Ctrl-I as Tab, Ctrl-M as Enter, …) also reserves that key. A key already bound to another button asks to move it there, leaving that button unbound. Left and Right Shift can be captured only where the terminal reports a modifier pressed alone (the kitty keyboard protocol, the Windows console), not on `--keyboard legacy`.

Only the gamepad connected as that controller answers the prompt; if there is none, or in Global, any does. A button or stick already held when it opens counts only once released and pressed again. One bound to another button of that controller asks to move it, and one that Global uses is refused. Binding a button in Global that games use is allowed: it is then marked `*` in those systems, which no longer get it.

**`controls.lua`.** remoo saves the remaps to `controls.lua` beside the config in use (`config.lua`'s directory, or `--config`'s), a Lua module returning a table of the same shape as the config's `controls` section. `config.lua` loads it with `controls = require "controls"`; with no `config.lua` at all, remoo loads it itself. With `--no-config`, remaps last only until remoo quits, and the screen says so; it also warns when `config.lua` doesn't require `"controls"`, and marks a system whose `config.lua` value overrides `controls.lua`'s. remoo rewrites the file whole on each change, through a temporary file and a rename, keeping the values you edit by hand but not your comments. A save that fails (a read-only directory, a full disk) keeps the change for the session and says so in a box. Two remoo processes saving at once: the last write wins.

## Configuration

remoo reads one config file when it starts, `config.lua`: a [Lua](https://www.lua.org/) file that returns a table. Every key is optional, and with no file remoo uses its defaults. Changes apply at the next start. remoo never writes `config.lua`; the controls you remap go in `controls.lua` beside it, which `config.lua` loads (see [Controls](#controls)).

```sh
remoo config init                 # write config.lua and controls.lua templates (--force: replace them)
remoo config check                # validate it (exit 1 on errors); or check another file
remoo config path                 # print the path and whether it exists
remoo --no-config                 # ignore it for this run
remoo play game.sfc --config ~/remoo-demo.lua
```

| OS | Path |
| --- | --- |
| Linux, macOS | `$XDG_CONFIG_HOME/remoo/config.lua` (default `~/.config/remoo/config.lua`) |
| Windows | `%APPDATA%\remoo\config.lua` |

```lua
return {
  controls = require "controls",  -- the remaps made in the controls screen
  roms = { dir = "~/roms", open_last = true },
  input = { leader = ",", mode_key = "ctrl-g" },
  audio = { volume = "last", step = 10 },
  video = { renderer = { default = "auto", wezterm = "halfblock" } },
  status_line = {
    icons = "nerdfont",
    game = { right = { "saving", "audio", "basic_stats" } },
  },
  log = { level = os.getenv("REMOO_DEBUG") and "debug" or "info" },
}
```

| Key | Default | |
| --- | --- | --- |
| `roms.dir` | none | The ROM explorer's home: it starts there when no ROM has been launched yet, and `~` jumps there. `~` is expanded; a relative path is relative to the working directory |
| `roms.open_last` | `false` | Bare `remoo` launches the last ROM played (by the ROM explorer or `play`) in game mode. A ROM on the command line wins |
| `input.leader` | `"space"` | The key that opens the menu, in every mode. It always wins over other bindings, and any binding it shadows is named in a notice at startup. A key name: `space`, one printable character (`,`), `f1`–`f12`, `ctrl-<key>` or `ctrl-tab`, `ctrl-enter`, `ctrl-backspace`, `ctrl-esc`; not Esc, Enter, Ctrl-C or the mode key |
| `input.mode_key` | `"ctrl-]"` | The Ctrl chord that switches between game mode and TUI mode: `ctrl-a`…`ctrl-z` (not `ctrl-c`), `ctrl-[`, `ctrl-]`, `ctrl-\`, `ctrl-^`, `ctrl-tab`, `ctrl-enter`, `ctrl-backspace` or `ctrl-esc` (`ctrl+` works too). A chord with `i`, `h`, `j`, `m`, `[`, Tab, Enter, Backspace or Esc may already be a hotkey of your terminal or OS (Ctrl-Tab often switches tabs), or arrive as the plain key in terminals without the kitty keyboard protocol |
| `input.quick_save`, `input.quick_load` | `"ctrl-s"`, `"ctrl-l"` | Quick save and quick load, in game and TUI mode: a Ctrl chord or `f1`–`f12`, different from the leader, the mode key and each other |
| `input.gamepad.enabled` | `true` | `false`: [gamepads](#gamepads) are never looked for |
| `input.gamepad.accept_background_input` | `false` | `true`: gamepads also act while the terminal doesn't have focus, in every open remoo at once |
| `input.gamepad.stick_threshold` | `50` | How far a stick must be pushed to count as pressed, in percent, 10–90. Raise it if a worn stick presses by itself |
| `input.gamepad.trigger_threshold` | `25` | How far L2 or R2 must be pulled to count as pressed, in percent, 10–90 |
| `audio.volume` | `"last"` | `"last"`: the volume and mute from the last run. A number 0–100: start there, unmuted (changes are still remembered, for `"last"`) |
| `audio.step` | `20` | Percent per volume up or down press, 1–100; the volume stops at 0 and 100 |
| `audio.buffer_ms` | `24` | Milliseconds of sound kept buffered, 1–200. Less is a shorter delay; more survives longer hiccups. If the detailed stats count underruns, raise it. Below about half of `audio.period_ms` the sound can't play without gaps |
| `audio.period_ms` | `5` | Milliseconds of sound the device is asked to take at a time, 1–20; it may take another amount |
| `video.renderer` | `"auto"` | `kitty`, `halfblock`, `ascii` or `auto`; or a table of terminal = renderer with an optional `default`, matched case-insensitively on the terminal's name (XTVERSION, else `TERM_PROGRAM`) |
| `video.filter` | `"sharp"` | How kitty graphics enlarge the [picture](#picture): `"sharp"`, `"nearest"` or `"smooth"` |
| `video.scale` | `"fill"` | The [picture](#picture)'s size with kitty graphics: `"fill"`, `"auto"`, or `"1x"` to `"9x"` (or a number, 1 to 9) |
| `video.present_fps` | the core's fps | Draw at most this many frames per second: a number, or a table of system = number (`snes`, `nes`, `gb`, `retropad`) with an optional `default`, such as `{ snes = 60.1, nes = 60.1 }` |
| `emulation.speed` | `1` | Starting speed: a multiple such as `0.25` or `4`, or `"max"` |
| `status_line.icons` | `"auto"` | `"nerdfont"` (󰕾/󰖁 for the audio), `"ascii"`, or `"auto"`: Nerd Font icons in Ghostty, Rex, kitty 0.36+ and WezTerm, which ship the symbols |
| `status_line.game`, `status_line.browser` | the layouts shown by `config init` | Component lists for `left`, `center` and `right` (a segment left out keeps its default): `mode`, `flags`, `clients` (how many terminals show the session, when it is more than one), `hint`, `game`, `saving` (whether progress is saved automatically), `audio`, `counts`, `detailed_stats`, `basic_stats` |
| `controls.snes`, `controls.nes`, `controls.gb`, `controls.retropad` | the [defaults](#controls) | The system's controllers, a list of `{ keys = { button = key }, pad = { button = gamepad input } }` (see below) |
| `controls.global` | none bound | Gamepad inputs for remoo's own functions: `{ pad = { function = gamepad input } }` (see below) |
| `saves.dir` | the data directory | Where game saves and save states live (see [Saves and states](#saves-and-states)). `~` is expanded; it must be absolute |
| `saves.autosave_interval` | `10` | Seconds between checks that write a changed game save, 0–86400; `0`: only on reset, switching ROMs and quitting |
| `saves.resume` | `true` | Quitting saves the game's state, and its next launch resumes there; quitting then needs no confirmation |
| `log.level` | `"info"` | `debug`, `info`, `warn` or `err` |
| `cores.buildbot_url` | the libretro nightly buildbot | Where cores are downloaded from (see [Cores](#cores)); `REMOO_BUILDBOT_URL` overrides it |

**Controls.** Each `controls.<system>` key replaces that system's controls wholesale: the list's length is the controller count (1 to the system's maximum), and a button a controller leaves out is unbound. Buttons are `up`, `down`, `left`, `right`, `a`, `b`, `x`, `y`, `l`, `r`, `start` and `select` (the ones the system has). Keys are `space`, one printable character, `f1`–`f12`, `enter`, `tab`, `backspace`, `up`, `down`, `left`, `right`, `home`, `end`, `pageup`, `pagedown`, `insert`, `delete` and `lshift`, `rshift` (case-insensitive; a letter is the same key either case). A reserved key (the leader, the mode key, a speed key, Esc), a key that can't be bound, or one key on two buttons is an error naming the key path (`controls.snes[2].keys.a: …`, or `controls.lua: snes[2].keys.a: …` for the file remoo writes). A reserved key in `controls.lua` is only a warning, since the reserved key acts first and the binding does nothing: it gets there when the leader changes after a remap was saved, or covers a default key. A shifted US symbol (`!`, `:`, …) is a warning: it matches only where the terminal reports that character itself. To combine the screen's remaps with your own, change the table `require` returns:

```lua
local controls = require "controls"
controls.nes = controls.nes or {
  { keys = { up = "e", down = "d", left = "s", right = "f", a = "l", b = "k", start = "h", select = "g" } },
  { keys = { up = "up", down = "down", left = "left", right = "right", a = "m", b = "n" } },
}
return { controls = controls }
```

**Gamepad buttons** go in a controller's `pad` table, beside `keys`. A button it leaves out is unbound. A left stick direction that isn't bound acts as the d-pad's. `controls.global.pad` binds remoo's functions: `mode` (TUI mode and back), `pause`, `faster`, `slower`, `normal_speed`, `step`, `quick_save`, `quick_load`, `mute`, `volume_up` and `volume_down`; holding `step` or a volume button repeats it.

```lua
local controls = require "controls"
controls.global = controls.global or { pad = { mode = "r3", pause = "l3" } }
controls.gb = controls.gb or {
  {
    keys = { up = "e", down = "d", left = "s", right = "f", a = "l", b = "k", start = "h", select = "g" },
    pad = { up = "dpup", down = "dpdown", left = "dpleft", right = "dpright", a = "south", b = "west", start = "start", select = "select" },
  },
}
return { controls = controls }
```

The inputs are `south`, `east`, `west`, `north`, `dpup`, `dpdown`, `dpleft`, `dpright`, `l1`, `r1`, `l2`, `r2`, `l3`, `r3` (the sticks pressed in), `start`, `select`, `guide`, `lstick-up`, `lstick-down`, `lstick-left`, `lstick-right`, the same four for `rstick`, `paddle1`–`paddle4`, `touchpad`, `misc` and `misc2`. An unknown name, or one input on two buttons of a controller or on two functions, is an error naming the key path. An input that `config.lua` binds in `global` and that a game button also uses gives a warning.

**`config init`** writes two files: `config.lua`, with every key at its default commented out and `controls = require "controls"` in effect, and `controls.lua`, with every system's defaults commented out and the reserved keys listed. If either exists, on a terminal it names them and asks once (`y` replaces, anything else changes nothing and exits 1); without a terminal it refuses (exit 1) unless you pass `--force`. Replacing renames each existing file to a backup first (`config.lua.bak`, or the first free `config.lua.1.bak`, `config.lua.2.bak`, …), so no backup is overwritten, and prints each backup's path.

**On the command line,** every key with a simple value is also a flag named by its path, which beats the file for that run: `remoo --emulation.speed 2`, `remoo play game.sfc --audio.volume=40 --input.leader f1`. Booleans take a value (`--roms.open_last true`). `play` and bare `remoo` take every key; `run` and `saves` take only `--log.level`, `--cores.buildbot_url` and `--saves.dir` (`run --playable` all of `saves.*`), and `core` only the first two. The older flags still work: `--speed`, `--present-fps`, `--renderer`, `--mode-key` and `--verbose` (`--log.level debug`). `remoo --help` lists the keys. Order of precedence: flags, then the file, then the defaults; the log records each value and where it came from.

**Errors.** A config with a syntax or runtime error (shown as `file:line: message`), or a value of the wrong type (`input.leader: expected a key name …, got 42`), stops remoo before it touches the terminal, with every error listed on stderr and exit code 2. A key remoo doesn't know is only a warning, with the nearest known key suggested: it goes to the log, `remoo config check` and a notice in the status line, so a config written for a newer remoo still loads. On the command line an unknown key is an error. `remoo run` checks the whole file but uses only `log.level`, `cores.buildbot_url` and `saves.dir` (to find a `--state`) from it, so your config can't change a scripted run; `run --playable` also uses the rest of `saves.*`.

**Lua.** The standard libraries are available (it is your own code, as in Neovim or WezTerm), so a config can compute values and read the environment (`os.getenv`). `require("keys")` loads `keys.lua` or `keys/init.lua` from the config's own directory, and nowhere else; C modules can't be loaded. `require "controls"` returns `{}` while there is no `controls.lua`, so a config can load it before the first remap. A `controls.lua` with errors stops remoo as `config.lua` would (exit 2), even when `config.lua` doesn't require it, and is never overwritten. `print` and `io.write` go to the log, never the screen. A config that runs longer than 1 s is stopped with an error naming the line. What that can't stop (a blocking call such as `os.execute` or `io.popen`, a finalizer, a very slow pattern) has 10 s, then remoo exits with an error; a command the config started may keep running. One limit: files a config opens itself (`io.open`, `dofile`) go through C's `fopen`, so a path with non-ASCII characters may fail on Windows.

**State.** What remoo remembers by itself (the last launch directory, the last ROM played and its core, the audio level and mute, the [active cores](#cores)) goes in `state.json`, never in `config.lua`, in the per-user state directory: `$XDG_STATE_HOME/remoo` (default `~/.local/state/remoo`), `~/Library/Application Support/remoo`, or `%LOCALAPPDATA%\remoo`. It is safe to delete. Several remoos can run at once and keep each other's changes. `remoo run` never writes it, and only `run --playable` reads it, for the active cores. An older `browser-state.json` there is still read for the directory, and left in place.

## Running a core headless

`remoo run --headless` runs a game without a display, sound or keyboard, as fast as possible unless `--speed` says otherwise (unthrottled, it keeps one CPU core busy; try `--speed 1`). With `--frames N` it ends after N frames, else it runs until it is killed or interrupted (Ctrl-C). It can write frames out as PPM images. `--core` works as for `play`, except that without `--playable` a system means its default core, not the active one.

```sh
remoo run --headless --core snes9x --rom game.sfc --frames 600 \
    --dump-ppm frames/ --dump-every 60 --option snes9x_region=ntsc
```

While it runs it listens on a control socket in a per-user runtime directory (`--name` gives it a name there, `--paused` starts it before the first frame, `--no-server` turns this off). Without a usable runtime directory it warns and runs on; a name that another live instance has is an error.

`--playable` makes it a game for a person: it runs at 1× unless `--speed` says otherwise, and loads and saves as `play` does. `remoo attach` shows either kind in a terminal (see [Sessions](#sessions)).

```sh
remoo run --headless --detach --playable --name mine --rom game.sfc
remoo attach mine
```

Without `--playable` it saves nothing by default. `--persist <name|dir>` (or `REMOO_PERSIST`) gives it saves of its own, in a directory or in `runs/<name>` under the save directory: it loads and saves SRAM there, and writes a resume state when it ends. It resumes only with `--state resume`, so that runs start alike. `--state <state>` starts it in a save state, as for `play`; without `--persist` it finds yours by name, and never writes them.

It prints one summary line (core name and version, frames run, final geometry, pixel format). `remoo --help` lists every option. `zig build` also builds a small test core, `zig-out/lib/remoo_test_libretro.{dylib,so}` (`zig-out/bin/remoo_test_libretro.dll` on Windows), which runs with `--rom testdata/testcore.rom`.

## Detecting the terminal

`remoo detect` asks the terminal what it supports (kitty graphics and which of its transports work, truecolor, cell size) and prints the renderer remoo would use: kitty graphics, half-block, or ASCII. `--json` prints the same as JSON. `--renderer kitty|halfblock|ascii|auto` overrides the choice (`detect`, `play` and `attach` accept it).

```sh
remoo detect
remoo detect --json --renderer halfblock
```

The terminal is in raw mode only while the queries run (at most about a second, usually a millisecond). When stdin or stdout isn't a terminal, nothing is sent and `auto` picks ASCII without colour. Windows consoles aren't queried: remoo uses half-block there.

If remoo is killed with `SIGKILL` (`kill -9`) while it owns the screen, it can't restore the terminal. Run `reset` to recover. Other signals (`SIGINT`, `SIGTERM`, `SIGHUP`) and crashes restore it automatically. `SIGTERM` and `SIGHUP` (closing the terminal window) end the game as quitting does: its session saves it and the resume state in the background, with 10 s to do so (1 s if the core is stuck).

## Logs

remoo never logs to stdout (it carries the terminal graphics). Each process writes its own file, `remoo-<UTC start>-<pid>.log`, so a game's session has one and the terminal showing it another. They go into:

| OS | Directory |
| --- | --- |
| Linux | `$XDG_STATE_HOME/remoo/logs` (default `~/.local/state/remoo/logs`) |
| macOS | `~/Library/Logs/remoo` |
| Windows | `%LOCALAPPDATA%\remoo\logs` |

Files roll over at 5 MB, and the newest 20 (up to 50 MB in total) are kept. The level is `log.level` in the [config](#configuration) (`info` by default); `--verbose` (`--log.level debug`) logs at debug level; `--log-file <path>` appends to one file instead (and the session to `<path>.session`). `remoo --help` shows the directory.

## License

[MIT](LICENSE). remoo never bundles or links libretro cores; they are downloaded separately (`remoo core install`) and keep their own licenses.
