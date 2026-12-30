# 34 · Core explorer

> Seed prompt for `/spec-and-dev docs/roadmap/34-core-explorer.md`. temui is a single-binary, dependency-free, terminal-based libretro frontend written in Zig. Read [decisions.md](../decisions.md) first; this seed refers to decisions by number (D1–D15) and only summarizes the parts it needs. If a summary here disagrees with `decisions.md`, `decisions.md` wins. Tier: **next**. Roadmap: [roadmap.md](../roadmap.md).

## Goal
See, console by console, which cores are available, which are downloaded and which one is active, and manage them without leaving temui.

## Context
- D4 — a built-in map gives each system a default core and at most one alternative. A launch without `--core` uses the default, or the first alternative installed if the default isn't. There is no way to prefer the alternative while both are installed. This item adds that choice: the **active** core of a console.
- D4 — `temui core install|update|list|remove` manage pinned cores, and the ROM explorer installs a missing core on launch, on a worker thread with progress and Esc to cancel (08). The explorer uses the same code, with the same signature check, post-install check and pin.
- `temui core update --check` already finds updates without changing anything. On signed platforms it reads only the small `.sig` file. On macOS, which has none, it downloads the whole core to compare it.
- D11 — a save state loads only in the core that wrote it, and `resume.state` is one file per ROM. After a change of core the game starts without its resume state, and the next quit replaces that file, keeping the old one as `.bak`. SRAM is shared by all cores of a system.
- D15 — the controls screen (11) is the model for the layout: a tree that goes from the system list to a system view, and opens at the game's system when there is a game.
- `roms.open_last` launches the last ROM with the core file it was last played with, not with the console's choice.
- Checked on 2026-12-30: the buildbot's `.index-extended` lists every core of a platform (256 on macos-aarch64) but not its console. libretro's core info files do (`https://buildbot.libretro.com/assets/frontend/info.zip`: `systemid`, `display_name`, `license`, `supported_extensions`). They name about 20 cores for SNES and 10 each for NES and GB, not all of them built for every platform. Some names (`mesen-s`, `bsnes-jg`, `DoubleCherryGB`) break temui's rule for core names (`[a-z0-9_]`).

## In scope
- **Core explorer:** a panel with a tree like the controls screen's, and the same keys to move through it:
  - **Console list**, the root: every console temui supports, with its active core and how many of its cores are downloaded.
  - **Console view**, opened from the list: the console's cores, each marked available, downloaded or active, and not by color alone. For a downloaded core also its version, build date, `signed` or `unsigned`, and whether its file is modified, missing or broken. The actions below are here. Esc goes back to the list.
- **Active core:** exactly one per console, remembered across restarts. It starts as D4's default. Every launch without `--core` uses it, from the ROM explorer and from `temui play`, and so does a system name given as `--core snes`.
- **`--core <name|path>`** still runs any core, for that run only, and never changes the active one.
- **Checking for updates:** an action in the console view that checks that console's downloaded cores and changes nothing. Each core then says whether it is up to date, has an update (with the pinned and the offered build dates) or couldn't be checked, and why.
- **Updating:** any one downloaded core at a time, never as a side effect of checking or launching (D4). D4's refusal of older builds applies.
- **Other actions:** make active, download and remove. Removing asks first.
- Checks, downloads and updates show progress, can be cancelled and report errors as in 08.
- The active core in `temui core list`, and a command to set it, so that scripts can too.
- Running sessions keep the core they started with; a new choice counts from the next launch.
- D4 and D15 amended.

## Out of scope
- New consoles ([21](./21-more-systems.md)); they appear in the explorer once they are in the map.
- Core options (the settings a core offers).
- Swapping the core of a running game.
- Several versions of one core side by side, and going back to an earlier one.
- Hardware-rendered cores (D3).

## Acceptance sketch
- With fceumm and nestopia downloaded, making nestopia active starts the next NES game in it, from the ROM explorer and from `temui play`, also after a restart. fceumm is then no longer active.
- `temui play game.nes --core fceumm` runs fceumm, and nestopia is still active afterwards.
- A core downloaded, updated or removed in the explorer shows the same in `temui core list`, and the other way around.
- Checking NES finds an update for fceumm and none for nestopia, and changes neither. Updating fceumm then replaces only fceumm, and doesn't change which core is active.
- Cancelling a download leaves nothing installed and the active core unchanged; cancelling an update leaves the old build in place.
- Without a network the explorer opens and shows what is downloaded and active.
- On windows-aarch64 it shows D4's local-path message and offers no download.

## Depends on
- [07](./07-core-acquisition.md) — core acquisition.
- [08](./08-tui-shell-and-rom-browser.md) — the TUI shell, and installing on launch.
- [14](./14-sessions-and-command-palette.md) — the command palette.

## Open questions for the cycle's interview
- What does "available" cover: only cores temui has tested and mapped, or every core libretro lists for the console on this platform? The second needs the info files, a cache, and a rule for untested cores.
- Is the active core kept in `state.json`, in `config.lua`, or in both, and which wins?
- Can a core that isn't downloaded be made active: refused, downloaded first, or asked for at the next launch?
- What happens when the active core is removed: does another downloaded core take over, as D4's fallback does now, or the default?
- Are GB and GBC one console here, or two with a choice each?
- Does `roms.open_last` follow the active core, or keep the one last used?
- Should changing the active core warn about resume and save states made with the old one, or should those be kept per core?
- Can a local core file be added to a console and made active? On windows-aarch64 that is the only way to have one.
- Does an update found by a check stay marked after the explorer is closed, and for how long?
- Can a core be updated while a session is running it, on Windows too, where a loaded library can't simply be replaced?
- Which key opens it, and does it open over a game as well as from the ROM explorer?
