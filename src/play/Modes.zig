const std = @import("std");
const term_text = @import("../term/text.zig");
const time = @import("../time.zig");
const keys = @import("../term/keys.zig");
const host = @import("../libretro/host.zig");
const map = @import("../controls/map.zig");
const Input = @import("../gamepad/input.zig").Input;
const Engine = @import("Engine.zig");
const FixedHold = @import("FixedHold.zig");
const PadInput = @import("PadInput.zig");
const Reader = @import("../gamepad/Reader.zig");
const leader = @import("../ui/leader.zig");
const keyname = @import("../config/keyname.zig");
const scale = @import("../render/scale.zig");
const common = @import("../ui/common.zig");
const effects = @import("../ui/effects.zig");
const Sync = @import("../control/Sync.zig");
const Palette = @import("../client/Palette.zig");

const log = std.log.scoped(.input);

const Modes = @This();

pub const Path = enum {
    kitty,
    console,
    legacy,
    disabled,

    pub fn hasReleases(p: Path) bool {
        return p == .kitty or p == .console;
    }
};

pub const Config = struct {
    path: Path,
    keys: keyname.Reserved = .{},
    mapping: *const map.Mapping = &default_mapping,
    global: *const map.Global = &default_global,
    background_pads: bool = false,
    game_name: []const u8 = "",
    browser: bool = false,
};

const default_mapping = map.System.retropad.defaults();
const default_global: map.Global = .{};

const Mode = common.Mode;
const Modal = enum { none, help, reset_prompt, end_prompt, running_prompt, input_lost };
const Transient = struct {
    kind: enum { ctrl_c, game_disabled },
    until: i96,
};

pub const notice_ns: i96 = 3 * std.time.ns_per_s;
pub const status_notice_ns: i96 = 8 * std.time.ns_per_s;

pub const Effect = union(enum) {
    engine: Engine.Command,
    hold: Hold,
    layers_changed,
    toggle_stats,
    quit,
    force_present,
    recheck_keyboard,
    open_browser,
    open_sessions,
    set_mode: SetMode,
    can_play: bool,
    no_releases,
    releases_lost,
    end_session,
    end_for_all,
    detach,
    open_controls,
    open_palette,
    running: common.Running,
    audio: AudioCmd,
    look: scale.Change,
    state: StateCmd,
    sync: Sync.Op,
};

pub const SetMode = struct { mode: Mode, stay_paused: ?bool = null };

pub const Hold = struct { port: u8, buttons: host.Buttons };

pub const AudioCmd = enum { toggle_mute, volume_up, volume_down };

const StateDir = common.StateDir;

pub const StateCmd = union(enum) {
    save_slot: u8,
    load_slot: u8,
    quick_save,
    quick_load,
    read_slots,
    open_explorer: StateDir,
    open_sram: StateDir,
};

pub const Effects = effects.Effects(Effect, map.max_controllers + 16);

pub const Action = enum { toggle_pause, step, faster, slower, reset_speed, toggle_stats, framerate_menu, sync_menu, audio_menu, video_menu, controls, save_menu, load_menu, game, browser, reset, quit_menu, quit, end_session, detach, sessions, mute, volume_up, volume_down, fill, auto, times, sharp, nearest, smooth, slot, named_states, sram, command, help };

const Menu = enum { leader, framerate, sync, audio, video, save, load, quit };

pub const MenuItem = struct {
    key: u8,
    label: []const u8,
    action: Action,
    direct: bool = true,
};

pub const all_items = [_]MenuItem{
    .{ .key = 'p', .label = "pause / resume", .action = .toggle_pause },
    .{ .key = '.', .label = "step one frame", .action = .step },
    .{ .key = 'f', .label = "framerate", .action = .framerate_menu, .direct = false },
    .{ .key = 'd', .label = "detailed stats", .action = .toggle_stats },
    .{ .key = 'a', .label = "audio", .action = .audio_menu, .direct = false },
    .{ .key = 'v', .label = "video", .action = .video_menu, .direct = false },
    .{ .key = 'c', .label = "controls", .action = .controls, .direct = false },
    .{ .key = 's', .label = "save state", .action = .save_menu, .direct = false },
    .{ .key = 'l', .label = "load state", .action = .load_menu, .direct = false },
    .{ .key = ':', .label = "command", .action = .command },
    .{ .key = 'i', .label = "back to game", .action = .game },
    .{ .key = 'o', .label = "open ROM", .action = .browser },
    .{ .key = 'r', .label = "reset", .action = .reset, .direct = false },
    .{ .key = 'q', .label = "quit / sessions", .action = .quit_menu, .direct = false },
};

fn menuFor(comptime browser: bool, comptime no_game_item: bool) []const MenuItem {
    comptime {
        var out: [all_items.len]MenuItem = undefined;
        var n: usize = 0;
        for (all_items) |item| {
            if (item.action == .browser and !browser) continue;
            if (item.action == .game and no_game_item) continue;
            out[n] = item;
            n += 1;
        }
        const final = out[0..n].*;
        return &final;
    }
}

pub const menu_items = menuFor(false, false)[0..].*;
pub const menu_items_disabled = menuFor(false, true)[0..].*;
const menu_items_browser = menuFor(true, false)[0..].*;
const menu_items_browser_disabled = menuFor(true, true)[0..].*;
const menu_items_watching = blk: {
    var out: [all_items.len]MenuItem = undefined;
    var n: usize = 0;
    for (all_items) |item| switch (item.action) {
        .toggle_pause, .step, .framerate_menu, .toggle_stats, .audio_menu, .video_menu, .command, .quit_menu => {
            out[n] = item;
            n += 1;
        },
        else => {},
    };
    break :blk out[0..n].*;
};
pub const empty_items = [_]MenuItem{
    .{ .key = 'o', .label = "open ROM", .action = .browser },
    .{ .key = 'c', .label = "controls", .action = .controls, .direct = false },
    .{ .key = ':', .label = "command", .action = .command },
    .{ .key = '?', .label = "help", .action = .help },
    .{ .key = 'q', .label = "quit / sessions", .action = .quit_menu, .direct = false },
};

pub fn emptyItems(browser: bool) []const MenuItem {
    comptime std.debug.assert(empty_items[0].action == .browser);
    return if (browser) &empty_items else empty_items[1..];
}

pub const sync_items = [_]MenuItem{
    .{ .key = '+', .label = "faster", .action = .faster, .direct = false },
    .{ .key = '-', .label = "slower", .action = .slower, .direct = false },
    .{ .key = '0', .label = "normal speed", .action = .reset_speed, .direct = false },
    .{ .key = 'p', .label = "pause / resume", .action = .toggle_pause, .direct = false },
    .{ .key = '.', .label = "step one frame", .action = .step, .direct = false },
};
pub const framerate_items = sync_items ++ [_]MenuItem{
    .{ .key = 's', .label = "sync all", .action = .sync_menu, .direct = false },
};
pub const audio_items = [_]MenuItem{
    .{ .key = 'm', .label = "mute / unmute", .action = .mute, .direct = false },
    .{ .key = 'k', .label = "volume up (or ↑)", .action = .volume_up, .direct = false },
    .{ .key = 'j', .label = "volume down (or ↓)", .action = .volume_down, .direct = false },
};
pub const video_items = blk: {
    var times: [9]MenuItem = undefined;
    for (&times, 1..) |*item, n| item.* = .{
        .key = '0' + n,
        .label = std.fmt.comptimePrint("{d}x", .{n}),
        .action = .times,
        .direct = false,
    };
    break :blk [_]MenuItem{
        .{ .key = 'f', .label = "fill the window", .action = .fill, .direct = false },
        .{ .key = 'a', .label = "auto integer", .action = .auto, .direct = false },
    } ++ times ++ [_]MenuItem{
        .{ .key = 's', .label = "sharp", .action = .sharp, .direct = false },
        .{ .key = 'n', .label = "nearest", .action = .nearest, .direct = false },
        .{ .key = 'm', .label = "smooth", .action = .smooth, .direct = false },
    };
};

pub fn lookOf(item: MenuItem) scale.Change {
    return switch (item.action) {
        .fill => .{ .scale = .fill },
        .auto => .{ .scale = .auto },
        .times => .{ .scale = .{ .times = item.key - '0' } },
        .sharp => .{ .filter = .sharp },
        .nearest => .{ .filter = .nearest },
        .smooth => .{ .filter = .smooth },
        else => unreachable,
    };
}

pub const save_items = stateItems("export SRAM…");
pub const load_items = stateItems("import SRAM…");
fn stateItems(comptime sram: []const u8) [11]MenuItem {
    var out: [11]MenuItem = undefined;
    for (out[0..9], 1..) |*item, n| item.* = .{
        .key = '0' + n,
        .label = std.fmt.comptimePrint("slot {d}", .{n}),
        .action = .slot,
        .direct = false,
    };
    out[9] = .{ .key = 'e', .label = "named states…", .action = .named_states, .direct = false };
    out[10] = .{ .key = 's', .label = sram, .action = .sram, .direct = false };
    return out;
}
const quit_item: MenuItem = .{ .key = 'q', .label = "quit remoo", .action = .quit, .direct = false };
const sessions_item: MenuItem = .{ .key = 's', .label = "sessions", .action = .sessions, .direct = false };
pub const quit_items = [_]MenuItem{ quit_item, sessions_item };
pub const session_items = [_]MenuItem{
    quit_item,
    .{ .key = 'x', .label = "end the session", .action = .end_session, .direct = false },
    .{ .key = 'd', .label = "detach", .action = .detach, .direct = false },
    sessions_item,
};
pub const max_menu_items = @max(all_items.len, framerate_items.len, audio_items.len, video_items.len, save_items.len, session_items.len);

const game_disabled_text = [_][]const u8{
    "Game input needs the kitty keyboard protocol",
    "(Ghostty, kitty, WezTerm, Rex, foot), Windows,",
    "or a gamepad.",
    "If yours has it, try --keyboard kitty.",
};
pub const releases_lost_text = "The terminal stopped reporting key releases: only gamepads play now";
pub const no_releases_text = "This keyboard can't control games: it doesn't send key release events. Use one that does, or a gamepad.";
const input_lost_text = [_][]const u8{
    "The terminal stopped reporting key releases,",
    "so game input is off.",
    "Press any key.",
};

pub const Box = struct {
    lines: []const []const u8,
    modal: bool,
};

const Notice = struct { level: common.Level, text: []const u8, until: ?i96 };

const Flag = common.Flag;

pub const View = struct {
    mode: Mode,
    flag: Flag = .none,
    menu: ?[]const MenuItem,
    menu_title: ?[]const u8 = null,
    audio_menu: bool = false,
    video_menu: bool = false,
    state_menu: ?StateDir = null,
    box: ?Box,
    leader: leader.Key = .space,
    notice: ?[]const u8 = null,
    held_pause: bool = false,
    watching: bool = false,
    empty: bool = false,
    help: bool = false,
    palette: ?*const Palette = null,
};

const max_held = 16;

config: Config,
path: Path,
mode: Mode = .game,
held_pause: bool = false,
menu_open: ?Menu = null,
modal: Modal = .none,
transient: ?Transient = null,
notice: ?Notice = null,
held: [max_held]keys.Key = undefined,
held_len: usize = 0,
hold: FixedHold = .{},
pads: PadInput = .{},
gamepad: bool = false,
aside: bool = false,
focused: bool = true,
sent: [map.max_controllers]host.Buttons = @splat(@splat(false)),
rechecking: bool = false,
no_releases: bool = false,
watching: bool = false,
empty: bool = false,
prompt_buf: [160]u8 = undefined,
prompt_lines: [3][]const u8 = undefined,

pub fn init(config: Config) Modes {
    var m: Modes = .{ .config = config, .path = config.path };
    if (config.path == .disabled) {
        m.mode = .tui;
        m.aside = true;
        log.warn("game input disabled: the terminal doesn't report key releases (no kitty keyboard protocol detected); if it has the protocol, try --keyboard kitty", .{});
    }
    return m;
}

pub fn beginSession(m: *Modes) void {
    const plays = m.hasControls();
    m.startOver(if (plays) .game else .tui);
    m.aside = !plays;
    m.empty = false;
    log.info("new game: {t} mode", .{m.mode});
}

pub fn hasControls(m: *const Modes) bool {
    return m.path != .disabled or m.gamepad;
}

fn canPlay(m: *const Modes) bool {
    return m.hasControls() or m.mode == .game;
}

pub fn endSession(m: *Modes) void {
    m.startOver(.tui);
    m.empty = true;
    m.config.game_name = "";
    if (m.notice) |n| if (n.until == null) {
        m.notice = null;
    };
}

fn startOver(m: *Modes, mode: Mode) void {
    m.mode = mode;
    m.watching = false;
    m.held_pause = false;
    m.menu_open = null;
    m.modal = .none;
    m.transient = null;
    m.releaseAll();
    m.sent = @splat(@splat(false));
}

pub fn watch(m: *Modes) void {
    m.watching = true;
    m.mode = .tui;
    m.releaseAll();
    m.sent = @splat(@splat(false));
}

pub fn follow(m: *Modes, mode: Mode, held_pause: bool) bool {
    m.held_pause = held_pause;
    if (m.watching or !m.canPlay()) return false;
    if (mode == .tui) m.aside = false;
    if (m.mode == mode or m.aside) return false;
    log.info("mode: {t}, as the session is", .{mode});
    m.mode = mode;
    m.aside = !m.canPlay();
    m.releaseAll();
    m.sent = @splat(@splat(false));
    return true;
}

pub fn switchToDisabled(m: *Modes, out: *Effects) void {
    if (!m.path.hasReleases()) return;
    const plays_on = m.gamepad and !m.watching and !m.empty;
    if (!plays_on) log.warn("the terminal stopped reporting key releases: game input disabled", .{});
    m.path = .disabled;
    m.no_releases = false;
    if (m.empty) return out.push(.layers_changed);
    if (plays_on) {
        m.releaseKeys();
        out.push(.releases_lost);
        out.push(.layers_changed);
        return m.syncButtons(out);
    }
    m.mode = .tui;
    m.aside = true;
    m.sent = @splat(@splat(false));
    out.push(.{ .can_play = false });
    if (m.watching) return m.releaseAll();
    const ctrl_c = if (m.transient) |t| t.kind == .ctrl_c else false;
    if (ctrl_c) {
        m.releaseAll();
        out.push(.layers_changed);
    } else m.openModal(.input_lost, out);
    m.syncButtons(out);
}

pub fn handle(m: *Modes, input: keys.Input, now: i96, paused: bool, out: *Effects) void {
    m.tick(now, paused, out);
    switch (input) {
        .focus => |gained| {
            if (!gained) {
                log.debug("focus lost: releasing every button", .{});
                m.releaseKeys();
            }
        },
        .key => |e| {
            log.debug("key: {f}", .{e});
            if (m.no_releases and e.kind == .release) {
                m.no_releases = false;
                out.push(.layers_changed);
            }
            m.handleKey(e, now, paused, out);
        },
        .paste => {},
    }
    m.syncButtons(out);
}

pub fn setFocus(m: *Modes, focused: bool) void {
    m.focused = focused;
    if (!m.padsCanAct()) m.pads.releaseAll();
}

pub fn padsCanAct(m: *const Modes) bool {
    return m.focused or m.config.background_pads;
}

pub fn takesPads(m: *const Modes) bool {
    return m.padsCanAct() and !m.empty and m.modal == .none and m.menu_open == null;
}

pub fn padInput(m: *Modes, port: ?u8, i: Input, change: Reader.Event.Change, now: i96, paused: bool, out: *Effects) void {
    m.tick(now, paused, out);
    log.debug("gamepad: controller {?d} {f} {t}", .{ if (port) |n| n + 1 else null, i, change });
    switch (change) {
        .pressed => m.padPressed(port, i, now, paused, out),
        .already_held => {},
        .released => m.pads.release(port, i),
    }
    m.syncButtons(out);
}

pub fn padConnected(m: *Modes, session: Mode, starts: bool, out: *Effects) void {
    const could_play = m.canPlay();
    m.gamepad = true;
    if (could_play) return;
    log.info("a gamepad is connected: game mode enabled", .{});
    out.push(.{ .can_play = true });
    out.push(.layers_changed);
    if (m.empty or m.watching or m.modal != .none) return;
    if (!starts and session == .game) return;
    m.aside = false;
    if (m.mode == session) return;
    log.info("mode: {t}, since a gamepad was found at the start", .{session});
    m.mode = session;
    m.menu_open = null;
    m.releaseAll();
}

pub fn padGone(m: *Modes, port: ?u8, any_left: bool, out: *Effects) void {
    m.gamepad = any_left;
    m.pads.releaseController(port);
    m.syncButtons(out);
    if (m.canPlay()) return;
    log.info("no gamepad is left: game mode disabled", .{});
    m.aside = true;
    out.push(.layers_changed);
}

fn padPressed(m: *Modes, port: ?u8, i: Input, now: i96, paused: bool, out: *Effects) void {
    if (!m.takesPads()) return;
    if (m.config.global.find(i)) |f| {
        m.runFunction(f, paused, out);
        return m.pads.repeat(f, port, i, now);
    }
    if (m.mode == .game) m.pads.hold(port orelse return, i);
}

fn runFunction(m: *Modes, f: map.Function, paused: bool, out: *Effects) void {
    log.debug("gamepad function: {t}", .{f});
    switch (f) {
        .mode => if (m.mode == .game) m.setMode(.tui, out) else m.enterGame(out),
        .pause => if (m.offers(.toggle_pause)) m.run(.toggle_pause, paused, out),
        .step => if (paused and m.offers(.step)) m.run(.step, paused, out),
        .faster => if (!m.empty) m.run(.faster, paused, out),
        .slower => if (!m.empty) m.run(.slower, paused, out),
        .normal_speed => if (!m.empty) m.run(.reset_speed, paused, out),
        .quick_save => if (m.canQuick()) quick(.quick_save, out),
        .quick_load => if (m.canQuick()) quick(.quick_load, out),
        .mute => if (m.offers(.audio_menu)) m.run(.mute, paused, out),
        .volume_up => if (m.offers(.audio_menu)) m.run(.volume_up, paused, out),
        .volume_down => if (m.offers(.audio_menu)) m.run(.volume_down, paused, out),
    }
}

fn offers(m: *const Modes, a: Action) bool {
    for (m.menu()) |item| if (item.action == a) return true;
    return false;
}

pub fn showNotice(m: *Modes, level: common.Level, text: []const u8, now: i96) void {
    m.notice = .{ .level = level, .text = text, .until = now + status_notice_ns };
}

pub fn holdNotice(m: *Modes, level: common.Level, text: []const u8) void {
    m.notice = .{ .level = level, .text = text, .until = null };
}

pub fn dropNotice(m: *Modes) void {
    m.notice = null;
}

pub fn holdsNotice(m: *const Modes) bool {
    return if (m.notice) |n| n.until == null else false;
}

pub fn showsProblem(m: *const Modes) bool {
    return if (m.notice) |n| n.level != .info else false;
}

pub fn askEndForAll(m: *Modes, others: u32, out: *Effects) void {
    var w: std.Io.Writer = .fixed(&m.prompt_buf);
    w.print("{d} other client{s} this session. End it for everyone?", .{ others, if (others == 1) " shows" else "s show" }) catch unreachable;
    m.prompt_lines[0..2].* = .{ w.buffered(), common.confirm_hint };
    m.openModal(.end_prompt, out);
}

pub fn askRunning(m: *Modes, name: []const u8, sessions: usize, out: *Effects) void {
    var w: std.Io.Writer = .fixed(&m.prompt_buf);
    common.writeRunning(&w, term_text.utf8Cut(name, m.prompt_buf.len - 64), sessions) catch unreachable;
    const choices = if (sessions > 1) common.running_choices.several else common.running_choices.one;
    m.prompt_lines = [_][]const u8{w.buffered()} ++ choices;
    m.openModal(.running_prompt, out);
}

pub fn asksRunning(m: *const Modes) bool {
    return m.modal == .running_prompt;
}

pub fn tick(m: *Modes, now: i96, paused: bool, out: *Effects) void {
    if (m.transient) |t| if (now >= t.until) {
        m.transient = null;
        out.push(.layers_changed);
    };
    if (m.notice) |n| if (n.until) |until| if (now >= until) {
        m.notice = null;
        out.push(.layers_changed);
    };
    if (m.path == .legacy and m.mode == .game) {
        var buf: [FixedHold.capacity]keys.Key = undefined;
        _ = m.hold.expire(now, &buf);
    }
    if (m.pads.due(now)) |f| m.runFunction(f, paused, out);
    m.syncButtons(out);
}

pub fn nextDeadline(m: *const Modes) ?i96 {
    const hold = if (m.path == .legacy and m.mode == .game) m.hold.nextDeadline() else null;
    const transient = if (m.transient) |t| t.until else null;
    const notice = if (m.notice) |n| n.until else null;
    return time.earliest(time.earliest(time.earliest(hold, transient), notice), m.pads.nextDeadline());
}

pub fn view(m: *const Modes) View {
    const box: ?Box = switch (m.modal) {
        .reset_prompt, .end_prompt => .{ .lines = m.prompt_lines[0..2], .modal = true },
        .running_prompt => .{ .lines = &m.prompt_lines, .modal = true },
        .input_lost => .{ .lines = &input_lost_text, .modal = true },
        .none, .help => if (m.transient) |t| .{
            .lines = switch (t.kind) {
                .ctrl_c => &common.ctrl_c_text,
                .game_disabled => &game_disabled_text,
            },
            .modal = false,
        } else null,
    };
    return .{
        .mode = m.mode,
        .flag = if (m.watching) .none else switch (m.path) {
            .kitty, .console => if (m.no_releases) .no_game_keys else .none,
            .legacy => .legacy,
            .disabled => if (m.canPlay()) .gamepad_only else .game_disabled,
        },
        .menu = if (m.menu_open) |k| switch (k) {
            .leader => m.menu(),
            .framerate => &framerate_items,
            .sync => &sync_items,
            .audio => &audio_items,
            .video => &video_items,
            .save => &save_items,
            .load => &load_items,
            .quit => m.quitItems(),
        } else null,
        .menu_title = if (m.menu_open) |k| switch (k) {
            .framerate => "framerate",
            .sync => "sync every instance",
            else => null,
        } else null,
        .audio_menu = m.menu_open == .audio,
        .video_menu = m.menu_open == .video,
        .state_menu = if (m.menu_open) |k| switch (k) {
            .save => .save,
            .load => .load,
            else => null,
        } else null,
        .box = box,
        .leader = m.config.keys.leader,
        .notice = if (m.notice) |n| n.text else null,
        .held_pause = m.held_pause and !m.watching,
        .watching = m.watching,
        .empty = m.empty,
        .help = m.modal == .help,
    };
}

pub fn buttons(m: *const Modes, port: u8) host.Buttons {
    return m.sent[port];
}

fn quitItems(m: *const Modes) []const MenuItem {
    return if (m.empty) &quit_items else &session_items;
}

fn menu(m: *const Modes) []const MenuItem {
    if (m.empty) return emptyItems(m.config.browser);
    if (m.watching) return &menu_items_watching;
    const no_game_item = !m.canPlay() or m.mode == .game;
    if (m.config.browser) return if (no_game_item) &menu_items_browser_disabled else &menu_items_browser;
    return if (no_game_item) &menu_items_disabled else &menu_items;
}

fn directItems(m: *const Modes) []const MenuItem {
    if (m.empty) return emptyItems(m.config.browser);
    if (m.watching) return &menu_items_watching;
    return if (m.config.browser) &menu_items_browser else &menu_items;
}

fn handleKey(m: *Modes, e: keys.Event, now: i96, paused: bool, out: *Effects) void {
    if (e.isModifierKey() and !m.gameModifier(e)) return;

    if (e.isCtrlC()) {
        if (e.kind == .press) m.ctrlC(now, out);
        return;
    }

    if (m.modal != .none) {
        if (e.kind == .press) m.dismissModal(e, paused, out);
        return;
    }

    if (m.menu_open) |k| {
        if (e.kind == .press and m.isLeader(e)) return m.backOut(out);
        const steps = e.kind == .repeat and isStepKey(e) and (k == .framerate or k == .sync);
        if (e.kind == .press or steps) switch (k) {
            .leader => m.listKey(m.menu(), e, paused, out),
            .framerate => m.framerateKey(e, paused, out),
            .sync => m.syncKey(e, out),
            .audio => m.audioKey(e, paused, out),
            .video => m.videoKey(e, out),
            .save => m.stateKey(.save, e, out),
            .load => m.stateKey(.load, e, out),
            .quit => m.listKey(m.quitItems(), e, paused, out),
        };
        return;
    }

    switch (m.mode) {
        .game => m.gameKey(e, now, paused, out),
        .tui => switch (e.kind) {
            .press => m.tuiKey(e, paused, out),
            .repeat => if (isStepKey(e) and !m.empty) m.run(.step, paused, out),
            .release => {},
        },
    }
}

fn gameModifier(m: *const Modes, e: keys.Event) bool {
    if (m.mode != .game or m.modal != .none or m.menu_open != null) return false;
    return m.config.mapping.lookup(e) != null or (e.kind == .release and m.heldIndex(e.key) != null);
}

fn ctrlC(m: *Modes, now: i96, out: *Effects) void {
    if (m.modal == .running_prompt) return m.answerRunning(.cancel, out);
    if (m.transient) |t| if (t.kind == .ctrl_c and now < t.until) {
        log.info("quit confirmed (second Ctrl-C)", .{});
        out.push(.quit);
        return;
    };
    if (m.modal == .input_lost or m.modal == .end_prompt or m.modal == .help) m.closeModal(out);
    m.menu_open = null;
    m.transient = .{ .kind = .ctrl_c, .until = now + common.ctrl_c_window_ns };
    log.info("Ctrl-C: press it again to quit", .{});
    out.push(.layers_changed);
}

fn dismissModal(m: *Modes, e: keys.Event, paused: bool, out: *Effects) void {
    const enter = e.key == .named and e.key.named == .enter and !e.mods.chord();
    switch (m.modal) {
        .none => unreachable,
        .reset_prompt => {
            m.closeModal(out);
            if (!enter) return log.info("reset cancelled", .{});
            log.info("reset confirmed", .{});
            out.push(.{ .engine = .reset });
            if (paused) {
                out.push(.{ .engine = .step });
                out.push(.force_present);
            }
        },
        .end_prompt => {
            m.closeModal(out);
            if (!enter) return log.info("the session goes on", .{});
            log.info("end the session for everyone", .{});
            out.push(.end_for_all);
        },
        .running_prompt => m.answerRunning(common.runningChoice(e), out),
        .input_lost, .help => m.closeModal(out),
    }
}

fn answerRunning(m: *Modes, answer: common.Running, out: *Effects) void {
    log.info("already running: {t}", .{answer});
    m.closeModal(out);
    out.push(.{ .running = answer });
}

fn gameKey(m: *Modes, e_in: keys.Event, now: i96, paused: bool, out: *Effects) void {
    var e = e_in;
    if (m.path == .legacy and e.mods.alt and !e.mods.ctrl and !e.mods.super) e.mods.alt = false;
    if (m.isLeader(e)) {
        if (e.kind == .press) m.openMenu(out);
        return;
    }
    if (m.isModeKey(e)) {
        if (e.kind == .press) m.setMode(.tui, out);
        return;
    }
    if (m.quickKey(e)) |cmd| {
        if (e.kind == .press) quick(cmd, out);
        return;
    }
    if (speedKey(e)) |a| {
        if (e.kind == .press) m.run(a, paused, out);
        return;
    }
    if (paused and e.kind != .release and isStepKey(e)) return m.run(.step, paused, out);
    switch (m.path) {
        .kitty, .console => {
            if (e.kind != .release and m.config.mapping.lookup(e) == null) return;
            if (e.no_release) {
                if (m.no_releases) return;
                m.no_releases = true;
                out.push(.no_releases);
                return out.push(.layers_changed);
            }
            switch (e.kind) {
                .press => if (m.heldIndex(e.key) == null and m.held_len < max_held) {
                    m.held[m.held_len] = normalized(e.key);
                    m.held_len += 1;
                },
                .repeat => {},
                .release => if (m.heldIndex(e.key)) |i| {
                    m.held[i] = m.held[m.held_len - 1];
                    m.held_len -= 1;
                },
            }
        },
        .legacy => {
            if (m.config.mapping.lookup(e) == null) return;
            m.hold.press(normalized(e.key), now);
        },
        .disabled => {},
    }
}

fn isStepKey(e: keys.Event) bool {
    return !e.mods.chord() and e.produced() == '.';
}

pub fn speedKey(e: keys.Event) ?Action {
    if (e.mods.chord()) return null;
    const c = e.produced() orelse return null;
    return switch (c) {
        '+', '=' => .faster,
        '-' => .slower,
        '0' => .reset_speed,
        else => null,
    };
}

fn tuiKey(m: *Modes, e: keys.Event, paused: bool, out: *Effects) void {
    if (m.isLeader(e)) return m.openMenu(out);
    if (m.isModeKey(e)) return m.enterGame(out);
    if (m.quickKey(e)) |cmd| return quick(cmd, out);
    if (!m.empty) if (speedKey(e)) |a| return m.run(a, paused, out);
    if (e.mods.chord()) return;
    switch (e.key) {
        .named => |n| switch (n) {
            .enter => m.enterGame(out),
            else => {},
        },
        .char => {
            const c = keys.lower(e.produced().?);
            const item = itemFor(m.directItems(), c) orelse return;
            if (item.direct) m.run(item.action, paused, out);
        },
    }
}

fn menuChar(m: *Modes, e: keys.Event, out: *Effects) ?u21 {
    if (e.mods.chord()) return null;
    switch (e.key) {
        .named => |n| {
            if (n == .escape) m.backOut(out);
            return null;
        },
        .char => return keys.lower(e.produced().?),
    }
}

fn listKey(m: *Modes, items: []const MenuItem, e: keys.Event, paused: bool, out: *Effects) void {
    const c = m.menuChar(e, out) orelse return;
    const item = itemFor(items, c) orelse return;
    m.closeMenu(out);
    m.run(item.action, paused, out);
}

fn framerateKey(m: *Modes, e: keys.Event, paused: bool, out: *Effects) void {
    const c = m.menuChar(e, out) orelse return;
    const item = itemFor(&framerate_items, c) orelse return;
    m.run(item.action, paused, out);
}

fn syncKey(m: *Modes, e: keys.Event, out: *Effects) void {
    const c = m.menuChar(e, out) orelse return;
    const item = itemFor(&sync_items, c) orelse return;
    const op: Sync.Op = switch (item.action) {
        .faster => .faster,
        .slower => .slower,
        .reset_speed => .normal_speed,
        .toggle_pause => .toggle_pause,
        .step => .step,
        else => unreachable,
    };
    log.info("sync: {t}", .{op});
    out.push(.{ .sync = op });
}

fn audioKey(m: *Modes, e: keys.Event, paused: bool, out: *Effects) void {
    if (!e.mods.chord() and e.key == .named) switch (e.key.named) {
        .up => return m.run(.volume_up, paused, out),
        .down => return m.run(.volume_down, paused, out),
        else => {},
    };
    const c = m.menuChar(e, out) orelse return;
    const item = itemFor(&audio_items, c) orelse return;
    m.run(item.action, paused, out);
}

fn videoKey(m: *Modes, e: keys.Event, out: *Effects) void {
    const c = m.menuChar(e, out) orelse return;
    const item = itemFor(&video_items, c) orelse return;
    log.info("video: {s}", .{item.label});
    out.push(.{ .look = lookOf(item) });
    out.push(.layers_changed);
}

fn stateKey(m: *Modes, dir: StateDir, e: keys.Event, out: *Effects) void {
    const c = m.menuChar(e, out) orelse return;
    const item = itemFor(if (dir == .save) &save_items else &load_items, c) orelse return;
    m.closeMenu(out);
    const n: u8 = @intCast(c - '0');
    out.push(.{ .state = switch (item.action) {
        .slot => if (dir == .save) .{ .save_slot = n } else .{ .load_slot = n },
        .named_states => .{ .open_explorer = dir },
        .sram => .{ .open_sram = dir },
        else => unreachable,
    } });
    log.info("state menu: {t} {u}", .{ dir, c });
}

fn quickKey(m: *const Modes, e: keys.Event) ?StateCmd {
    if (!m.canQuick()) return null;
    if (leader.matches(m.config.keys.quick_save, e)) return .quick_save;
    if (leader.matches(m.config.keys.quick_load, e)) return .quick_load;
    return null;
}

fn canQuick(m: *const Modes) bool {
    return !m.watching and !m.empty;
}

fn quick(cmd: StateCmd, out: *Effects) void {
    log.info("{t}", .{cmd});
    out.push(.{ .state = cmd });
    out.push(.layers_changed);
}

fn run(m: *Modes, a: Action, paused: bool, out: *Effects) void {
    log.debug("action: {t}", .{a});
    switch (a) {
        .toggle_pause => if (m.mode == .tui and !m.aside and !m.watching and paused) {
            m.held_pause = !m.held_pause;
            out.push(.{ .set_mode = .{ .mode = .tui, .stay_paused = m.held_pause } });
            log.info("pause {s} game mode", .{if (m.held_pause) "held into" else "released for"});
        } else {
            m.held_pause = !paused;
            out.push(.{ .engine = if (paused) .@"resume" else .pause });
        },
        .step => if (paused) {
            out.push(.{ .engine = .step });
            out.push(.force_present);
        },
        .faster => out.push(.{ .engine = .faster }),
        .slower => out.push(.{ .engine = .slower }),
        .reset_speed => out.push(.{ .engine = .reset_speed }),
        .toggle_stats => out.push(.toggle_stats),
        .framerate_menu, .sync_menu => {
            m.menu_open = if (a == .sync_menu) .sync else .framerate;
            log.info("{t} opened", .{a});
        },
        .audio_menu, .video_menu => {
            m.menu_open = if (a == .audio_menu) .audio else .video;
            log.info("{t} menu opened", .{m.menu_open.?});
        },
        .save_menu, .load_menu => {
            m.menu_open = if (a == .save_menu) .save else .load;
            log.info("{t} opened", .{a});
            out.push(.{ .state = .read_slots });
        },
        .slot, .named_states, .sram, .fill, .auto, .times, .sharp, .nearest, .smooth => unreachable,
        .mute => out.push(.{ .audio = .toggle_mute }),
        .volume_up => out.push(.{ .audio = .volume_up }),
        .volume_down => out.push(.{ .audio = .volume_down }),
        .controls => out.push(.open_controls),
        .command => {
            m.transient = null;
            m.releaseAll();
            out.push(.open_palette);
        },
        .game => m.enterGame(out),
        .browser => out.push(.open_browser),
        .sessions => out.push(.open_sessions),
        .help => m.openModal(.help, out),
        .reset => m.openResetPrompt(out),
        .quit_menu => {
            m.menu_open = .quit;
            log.info("quit menu opened", .{});
        },
        .quit => {
            log.info("quit", .{});
            out.push(.quit);
        },
        .end_session => {
            log.info("end the session", .{});
            out.push(.end_session);
        },
        .detach => {
            log.info("detach", .{});
            out.push(.detach);
        },
    }
    switch (a) {
        .game, .browser, .sessions, .help, .controls, .reset, .quit, .end_session, .detach => {},
        else => out.push(.layers_changed),
    }
}

fn itemFor(items: []const MenuItem, c: u21) ?MenuItem {
    for (items) |item| if (itemMatches(item, c)) return item;
    return null;
}

pub fn itemMatches(item: MenuItem, c: u21) bool {
    return item.key == if (c == '=') '+' else c;
}

pub fn labelOf(a: Action) []const u8 {
    for (all_items ++ framerate_items) |item| if (item.action == a) return item.label;
    unreachable;
}

fn isLeader(m: *const Modes, e: keys.Event) bool {
    return leader.matches(m.config.keys.leader, e);
}

fn isModeKey(m: *const Modes, e: keys.Event) bool {
    if (leader.matches(m.config.keys.mode_key, e)) return true;
    return m.path.hasReleases() and e.key == .named and e.key.named == .escape and !e.mods.chord();
}

fn enterGame(m: *Modes, out: *Effects) void {
    if (m.watching or m.empty) return;
    if (m.hasControls()) m.setMode(.game, out);
    if (m.path != .disabled or m.rechecking) return;
    log.info("game mode asked for: asking the terminal for the kitty keyboard protocol again", .{});
    m.rechecking = true;
    out.push(.recheck_keyboard);
}

pub fn recheckDone(m: *Modes, active: bool, now: i96, out: *Effects) void {
    if (!m.rechecking) return;
    m.rechecking = false;
    const could_play = m.canPlay();
    if (!active) return if (m.empty or could_play) {} else m.refuseGame(now, out);
    log.info("the kitty keyboard protocol is active: game input enabled", .{});
    m.path = .kitty;
    out.push(.layers_changed);
    if (m.empty or could_play) return;
    out.push(.{ .can_play = true });
    if (m.modal == .none) m.setMode(.game, out);
}

fn refuseGame(m: *Modes, now: i96, out: *Effects) void {
    if (m.transient) |t| if (t.kind == .ctrl_c) return;
    log.debug("game mode refused: game input disabled", .{});
    m.transient = .{ .kind = .game_disabled, .until = now + notice_ns };
    out.push(.layers_changed);
}

fn setMode(m: *Modes, mode: Mode, out: *Effects) void {
    if (m.mode == mode) return;
    m.releaseAll();
    m.mode = mode;
    m.aside = !m.canPlay();
    m.menu_open = null;
    log.info("mode: {t}", .{mode});
    m.sent = @splat(@splat(false));
    out.push(.{ .set_mode = .{ .mode = mode } });
    out.push(.layers_changed);
}

fn openResetPrompt(m: *Modes, out: *Effects) void {
    const name = if (m.config.game_name.len > 0) m.config.game_name else "the game";
    const suffix = "? Unsaved progress is lost.";
    const room = m.prompt_buf.len - "Reset ".len - suffix.len;
    var w: std.Io.Writer = .fixed(&m.prompt_buf);
    w.print("Reset {s}{s}", .{ term_text.utf8Cut(name, room), suffix }) catch unreachable;
    m.prompt_lines[0..2].* = .{ w.buffered(), common.confirm_hint };
    m.openModal(.reset_prompt, out);
}

fn openMenu(m: *Modes, out: *Effects) void {
    m.menu_open = .leader;
    m.releaseAll();
    log.info("menu opened ({t} mode)", .{m.mode});
    out.push(.layers_changed);
}

fn closeMenu(m: *Modes, out: *Effects) void {
    m.menu_open = null;
    out.push(.layers_changed);
}

fn backOut(m: *Modes, out: *Effects) void {
    if (m.menu_open != .sync) return m.closeMenu(out);
    m.menu_open = .framerate;
    out.push(.layers_changed);
}

fn openModal(m: *Modes, modal: Modal, out: *Effects) void {
    m.modal = modal;
    m.menu_open = null;
    m.transient = null;
    m.releaseAll();
    log.info("box: {t}", .{modal});
    out.push(.layers_changed);
}

fn closeModal(m: *Modes, out: *Effects) void {
    m.modal = .none;
    out.push(.layers_changed);
}

pub fn releaseButtons(m: *Modes, out: *Effects) void {
    m.releaseAll();
    m.syncButtons(out);
}

fn releaseAll(m: *Modes) void {
    m.releaseKeys();
    m.pads.releaseAll();
}

fn releaseKeys(m: *Modes) void {
    m.held_len = 0;
    m.hold.releaseAll();
}

fn heldIndex(m: *const Modes, k: keys.Key) ?usize {
    const n = normalized(k);
    for (m.held[0..m.held_len], 0..) |h, i| if (h.eql(n)) return i;
    return null;
}

fn syncButtons(m: *Modes, out: *Effects) void {
    comptime std.debug.assert(map.max_controllers <= host.max_ports);
    var b: PadInput.Buttons = @splat(@splat(false));
    if (m.mode == .game and m.modal == .none and m.menu_open == null) {
        switch (m.path) {
            .kitty, .console => for (m.held[0..m.held_len]) |k| m.pressInto(&b, k),
            .legacy => for (m.hold.heldKeys()) |h| m.pressInto(&b, h.key),
            .disabled => {},
        }
        m.pads.pressInto(m.config.mapping, &b);
    }
    for (&b, &m.sent, 0..) |*now, *was, port| {
        if (std.mem.eql(bool, now, was)) continue;
        was.* = now.*;
        out.push(.{ .hold = .{ .port = @intCast(port), .buttons = now.* } });
    }
}

fn pressInto(m: *const Modes, b: *PadInput.Buttons, k: keys.Key) void {
    if (m.config.mapping.lookup(.{ .key = k })) |s| b[s.port][@backingInt(s.button)] = true;
}

fn normalized(k: keys.Key) keys.Key {
    return switch (k) {
        .char => |c| .{ .char = keys.lower(c) },
        .named => k,
    };
}

const testing = std.testing;
const logs = @import("../testing/logs.zig");
const ControlsScreen = @import("../controls/Screen.zig");
const ms = std.time.ns_per_ms;
const Button = map.Button;

const Harness = struct {
    m: Modes,
    out: Effects = .{},
    paused: bool = false,
    t: i96 = 0,
    recheck: ?bool = false,

    fn init(config: Config) Harness {
        return .{ .m = .init(config) };
    }

    fn apply(h: *Harness) void {
        var i: usize = 0;
        while (i < h.out.len) : (i += 1) switch (h.out.buf[i]) {
            .engine => |c| switch (c) {
                .pause => h.paused = true,
                .@"resume" => h.paused = false,
                else => {},
            },
            .set_mode => |s| h.paused = s.mode == .tui or h.m.held_pause,
            .can_play => |can| if (!can) h.outside(true),
            .recheck_keyboard => if (h.recheck) |active| h.m.recheckDone(active, h.t, &h.out),
            else => {},
        };
    }

    fn outside(h: *Harness, paused: bool) void {
        h.paused = paused;
        _ = h.m.follow(h.m.mode, paused);
    }

    fn in(h: *Harness, input: keys.Input, t_ms: i96) []const Effect {
        h.t = t_ms * ms;
        h.out.clear();
        if (input == .focus) h.m.setFocus(input.focus);
        h.m.handle(input, h.t, h.paused, &h.out);
        h.apply();
        return h.out.slice();
    }

    fn key(h: *Harness, e: keys.Event, t_ms: i96) []const Effect {
        return h.in(.{ .key = e }, t_ms);
    }

    fn tickAt(h: *Harness, t_ms: i96) []const Effect {
        h.t = t_ms * ms;
        h.out.clear();
        h.m.tick(h.t, h.paused, &h.out);
        h.apply();
        return h.out.slice();
    }

    fn pad(h: *Harness, port: ?u8, i: Input, change: Reader.Event.Change, t_ms: i96) []const Effect {
        h.t = t_ms * ms;
        h.out.clear();
        h.m.padInput(port, i, change, h.t, h.paused, &h.out);
        h.apply();
        return h.out.slice();
    }

    fn connect(h: *Harness, session: Mode, starts: bool) []const Effect {
        h.out.clear();
        h.m.padConnected(session, starts, &h.out);
        h.apply();
        return h.out.slice();
    }

    fn disconnect(h: *Harness, any_left: bool) []const Effect {
        h.out.clear();
        h.m.padGone(0, any_left, &h.out);
        h.apply();
        return h.out.slice();
    }

    fn tap(h: *Harness, i: Input, t_ms: i96) []const Effect {
        _ = h.pad(0, i, .released, t_ms);
        return h.pad(0, i, .pressed, t_ms);
    }

    fn down(h: *const Harness, b: Button) bool {
        return h.downAt(0, b);
    }

    fn downAt(h: *const Harness, port: u8, b: Button) bool {
        return h.m.buttons(port)[@backingInt(b)];
    }

    fn anyDown(h: *const Harness) bool {
        for (0..map.max_controllers) |port| {
            if (std.mem.findScalar(bool, &h.m.buttons(@intCast(port)), true) != null) return true;
        }
        return false;
    }
};

fn press(c: u21) keys.Event {
    return keys.Event.char(c);
}

fn kind(c: u21, k: keys.Kind) keys.Event {
    return .{ .key = .{ .char = c }, .kind = k };
}

fn named(n: keys.Named) keys.Event {
    return keys.Event.named(n);
}

fn ctrl(c: u21) keys.Event {
    return ctrlAs(c, .press);
}

fn ctrlAs(c: u21, k: keys.Kind) keys.Event {
    return .{ .key = .{ .char = c }, .mods = .{ .ctrl = true }, .kind = k };
}

const has = Effects.has;

fn hasQuit(fx: []const Effect) bool {
    return has(fx, .quit);
}

test "kitty: press, hold and release drive the bound button" {
    var h: Harness = .init(.{ .path = .kitty });
    try testing.expectEqual(Mode.game, h.m.view().mode);
    try testing.expect(h.m.view().box == null);

    var fx = h.key(press('e'), 0);
    try testing.expect(h.down(.up));
    try testing.expectEqual(1, fx.len);
    try testing.expect(fx[0] == .hold);
    try testing.expectEqual(0, h.key(kind('e', .repeat), 400).len);
    _ = h.key(press('l'), 410);
    try testing.expect(h.down(.up) and h.down(.a));
    _ = h.key(kind('e', .release), 500);
    try testing.expect(!h.down(.up) and h.down(.a));
    _ = h.key(kind('l', .release), 510);
    try testing.expect(!h.anyDown());
    fx = h.key(press('z'), 600);
    try testing.expectEqual(0, fx.len);
    fx = h.key(named(.up), 601);
    try testing.expectEqual(0, fx.len);
    _ = h.key(.typed('E'), 700);
    try testing.expect(h.down(.up));
    _ = h.key(.{ .key = .{ .char = 'e' }, .mods = .{ .shift = true }, .kind = .release }, 710);
    try testing.expect(!h.anyDown());
    try testing.expectEqual(0, h.key(ctrl('e'), 720).len);
    try testing.expectEqual(0, h.key(named(.left_shift), 730).len);
}

test "controllers: each reaches its port; one hold per changed port" {
    var m = map.System.snes.defaults();
    _ = m.bind(.{ .port = 1, .button = .a }, .{ .char = 'm' });
    _ = m.bind(.{ .port = 1, .button = .up }, .{ .named = .up });
    var h: Harness = .init(.{ .path = .kitty, .mapping = &m });
    var fx = h.key(press('m'), 0);
    try testing.expect(has(fx, .{ .hold = .{ .port = 1, .buttons = blk: {
        var b: host.Buttons = @splat(false);
        b[@backingInt(Button.a)] = true;
        break :blk b;
    } } }));
    try testing.expectEqual(1, fx.len);
    try testing.expect(h.downAt(1, .a) and !h.down(.a));
    _ = h.key(press('e'), 1);
    _ = h.key(named(.up), 2);
    try testing.expect(h.down(.up) and h.downAt(1, .up) and h.downAt(1, .a));
    fx = h.key(press(' '), 3);
    var n: usize = 0;
    for (fx) |e| if (e == .hold) {
        n += 1;
        try testing.expect(std.mem.findScalar(bool, &e.hold.buttons, true) == null);
    };
    try testing.expectEqual(2, n);
    try testing.expect(!h.anyDown());

    _ = h.key(named(.escape), 4);
    _ = h.key(press('m'), 5);
    try testing.expect(h.downAt(1, .a));
    try m.removeLast();
    _ = h.key(press('z'), 6);
    try testing.expect(!h.downAt(1, .a));
}

test "kitty: a bound Left/Right Shift acts in game mode; unbound or elsewhere it doesn't" {
    var m = map.System.snes.defaults();
    _ = m.bind(.{ .port = 1, .button = .b }, .{ .named = .left_shift });
    var h: Harness = .init(.{ .path = .kitty, .mapping = &m });
    const shift: keys.Mods = .{ .shift = true };
    _ = h.key(.{ .key = .{ .named = .left_shift }, .mods = shift }, 0);
    try testing.expect(h.downAt(1, .b));
    _ = h.key(.typed('E'), 1);
    try testing.expect(h.down(.up));
    _ = h.key(.{ .key = .{ .named = .left_shift }, .kind = .release }, 2);
    try testing.expect(!h.downAt(1, .b) and h.down(.up));
    _ = h.key(kind('e', .release), 3);
    try testing.expectEqual(0, h.key(named(.right_shift), 4).len);
    _ = h.key(press(' '), 5);
    try testing.expectEqual(0, h.key(named(.left_shift), 6).len);
    try testing.expect(h.m.view().menu != null and !h.anyDown());
    _ = h.key(press(' '), 7);
    _ = h.key(named(.escape), 8);
    try testing.expectEqual(Mode.tui, h.m.view().mode);
    try testing.expectEqual(0, h.key(named(.left_shift), 9).len);
}

test "kitty: Esc enters TUI mode and releases everything; its release is swallowed" {
    var h: Harness = .init(.{ .path = .kitty });
    _ = h.key(press('e'), 0);
    const fx = h.key(named(.escape), 10);
    try testing.expectEqual(Mode.tui, h.m.view().mode);
    try testing.expect(!h.anyDown());
    try testing.expect(has(fx, .layers_changed));
    try testing.expect(has(fx, .{ .set_mode = .{ .mode = .tui } }) and !Effects.hasTag(fx, .engine) and h.paused);
    try testing.expectEqual(0, h.key(.{ .key = .{ .named = .escape }, .kind = .repeat }, 20).len);
    try testing.expectEqual(0, h.key(.{ .key = .{ .named = .escape }, .kind = .release }, 30).len);
    try testing.expectEqual(Mode.tui, h.m.view().mode);
}

test "kitty: a key held through the return to game mode stays released" {
    var h: Harness = .init(.{ .path = .kitty });
    _ = h.key(press('e'), 0);
    _ = h.key(named(.escape), 10);
    _ = h.key(press('i'), 20);
    try testing.expectEqual(Mode.game, h.m.view().mode);
    try testing.expectEqual(0, h.key(kind('i', .release), 25).len);
    try testing.expectEqual(0, h.key(kind('e', .repeat), 30).len);
    try testing.expect(!h.anyDown());
    try testing.expectEqual(0, h.key(kind('e', .release), 40).len);
    _ = h.key(press('e'), 50);
    try testing.expect(h.down(.up));
}

test "mode key chord on every path; Enter and i return; Esc in TUI toggles only where it is the mode key" {
    for ([_]Path{ .kitty, .console, .legacy }) |path| {
        var h: Harness = .init(.{ .path = path });
        _ = h.key(ctrl(']'), 1);
        try testing.expectEqual(Mode.tui, h.m.view().mode);
        if (path == .legacy) {
            try testing.expectEqual(0, h.key(named(.escape), 2).len);
            try testing.expectEqual(Mode.tui, h.m.view().mode);
        } else {
            _ = h.key(named(.escape), 2);
            try testing.expectEqual(Mode.game, h.m.view().mode);
            _ = h.key(named(.escape), 2);
            try testing.expectEqual(Mode.tui, h.m.view().mode);
        }
        _ = h.key(ctrl(']'), 3);
        try testing.expectEqual(Mode.game, h.m.view().mode);
        _ = h.key(ctrl(']'), 4);
        _ = h.key(named(.enter), 5);
        try testing.expectEqual(Mode.game, h.m.view().mode);
        _ = h.key(ctrl(']'), 6);
        _ = h.key(.typed('I'), 7);
        try testing.expectEqual(Mode.game, h.m.view().mode);
    }
}

fn toTui(h: *Harness) void {
    _ = h.key(named(.escape), 0);
    std.debug.assert(h.m.view().mode == .tui);
}

test "Esc toggles on a press only, and backs out of the menu and a box first" {
    var h: Harness = .init(.{ .path = .kitty });
    _ = h.key(named(.escape), 0);
    try testing.expectEqual(Mode.tui, h.m.view().mode);
    try testing.expectEqual(0, h.key(.{ .key = .{ .named = .escape }, .kind = .repeat }, 1).len);
    try testing.expectEqual(0, h.key(.{ .key = .{ .named = .escape }, .kind = .release }, 2).len);
    try testing.expectEqual(Mode.tui, h.m.view().mode);
    _ = h.key(press(' '), 3);
    _ = h.key(named(.escape), 4);
    try testing.expect(h.m.view().menu == null);
    try testing.expectEqual(Mode.tui, h.m.view().mode);
    _ = h.key(press(' '), 5);
    _ = h.key(press('r'), 6);
    try testing.expect(h.m.view().box != null);
    _ = h.key(named(.escape), 7);
    try testing.expect(h.m.view().box == null);
    try testing.expectEqual(Mode.tui, h.m.view().mode);
    _ = h.key(named(.escape), 8);
    try testing.expectEqual(Mode.game, h.m.view().mode);
    try testing.expectEqual(0, h.key(.{ .key = .{ .named = .escape }, .kind = .repeat }, 9).len);
    try testing.expectEqual(0, h.key(.{ .key = .{ .named = .escape }, .kind = .release }, 10).len);
    try testing.expectEqual(Mode.game, h.m.view().mode);
}

test "+ (or =), - and 0 change the speed in game mode too, once per press" {
    for ([_]Path{ .kitty, .console, .legacy }) |path| {
        var h: Harness = .init(.{ .path = path });
        try testing.expectEqual(Mode.game, h.m.view().mode);
        var fx = h.key(press('+'), 1);
        try testing.expect(has(fx, .{ .engine = .faster }) and has(fx, .layers_changed));
        try testing.expect(has(h.key(press('='), 2), .{ .engine = .faster }));
        try testing.expect(has(h.key(.{ .key = .{ .char = '=' }, .shifted = '+', .mods = .{ .shift = true } }, 3), .{ .engine = .faster }));
        try testing.expect(has(h.key(press('-'), 4), .{ .engine = .slower }));
        try testing.expect(has(h.key(press('0'), 4), .{ .engine = .reset_speed }));
        try testing.expectEqual(Mode.game, h.m.view().mode);
        if (path == .legacy) continue;
        try testing.expectEqual(0, h.key(kind('-', .repeat), 5).len);
        try testing.expectEqual(0, h.key(kind('-', .release), 6).len);
        try testing.expect(!h.anyDown());
        fx = h.key(ctrl('-'), 7);
        try testing.expect(!has(fx, .{ .engine = .slower }));
    }
}

test "--mode-key changes the chord; Ctrl-] then is just unbound" {
    var h: Harness = .init(.{ .path = .kitty, .keys = .{ .mode_key = .{ .ctrl = 'g' } } });
    _ = h.key(ctrl(']'), 0);
    try testing.expectEqual(Mode.game, h.m.view().mode);
    _ = h.key(ctrl('g'), 1);
    try testing.expectEqual(Mode.tui, h.m.view().mode);
}

test "a named mode key: Ctrl-Tab and Ctrl-Enter toggle, plain Tab and Enter don't" {
    const named_ctrl = struct {
        fn ev(n: keys.Named) keys.Event {
            return .{ .key = .{ .named = n }, .mods = .{ .ctrl = true } };
        }
    }.ev;
    for ([_]struct { leader.Key, keys.Named }{ .{ .{ .ctrl_named = .tab }, .tab }, .{ .{ .ctrl_named = .enter }, .enter } }) |c| {
        var h: Harness = .init(.{ .path = .kitty, .keys = .{ .mode_key = c[0] } });
        _ = h.key(named(c[1]), 0);
        _ = h.key(ctrl(']'), 1);
        try testing.expectEqual(Mode.game, h.m.view().mode);
        _ = h.key(named_ctrl(c[1]), 2);
        try testing.expectEqual(Mode.tui, h.m.view().mode);
        var rel = named_ctrl(c[1]);
        rel.kind = .release;
        try testing.expectEqual(0, h.key(rel, 3).len);
        _ = h.key(named_ctrl(c[1]), 4);
        try testing.expectEqual(Mode.game, h.m.view().mode);
    }
    var h: Harness = .init(.{ .path = .kitty, .keys = .{ .mode_key = .{ .ctrl_named = .tab } } });
    toTui(&h);
    _ = h.key(named(.tab), 1);
    try testing.expectEqual(Mode.tui, h.m.view().mode);
}

test "legacy: starts in game mode with no box; Esc does nothing in game mode; ESC+byte is the plain key" {
    var h: Harness = .init(.{ .path = .legacy });
    var v = h.m.view();
    try testing.expectEqual(Mode.game, v.mode);
    try testing.expectEqual(Flag.legacy, v.flag);
    try testing.expect(v.box == null);
    try testing.expect(!h.paused);
    try testing.expectEqual(0, h.key(named(.escape), 10).len);
    try testing.expectEqual(Mode.game, h.m.view().mode);
    _ = h.key(.{ .key = .{ .char = 'e' }, .mods = .{ .alt = true } }, 20);
    try testing.expect(h.down(.up));
    _ = h.key(ctrl(']'), 30);
    _ = h.key(press(' '), 40);
    v = h.m.view();
    try testing.expectEqual(menu_items.len, v.menu.?.len);
    _ = h.key(named(.escape), 50);
    try testing.expect(h.m.view().menu == null);
}

test "TUI direct keys" {
    var h: Harness = .init(.{ .path = .kitty });
    toTui(&h);
    try testing.expect(h.paused);
    var fx = h.key(press('p'), 1);
    try testing.expect(has(fx, .{ .set_mode = .{ .mode = .tui, .stay_paused = true } }) and !Effects.hasTag(fx, .engine) and has(fx, .layers_changed));
    try testing.expect(h.paused and h.m.view().held_pause);
    fx = h.key(press('.'), 2);
    try testing.expect(has(fx, .{ .engine = .step }) and has(fx, .force_present));
    fx = h.key(press('p'), 3);
    try testing.expect(has(fx, .{ .set_mode = .{ .mode = .tui, .stay_paused = false } }) and !Effects.hasTag(fx, .engine) and has(fx, .layers_changed));
    try testing.expect(h.paused and !h.m.view().held_pause);
    try testing.expect(has(h.key(press('.'), 4), .{ .engine = .step }));
    try testing.expect(has(h.key(press('+'), 5), .{ .engine = .faster }));
    try testing.expect(has(h.key(press('='), 6), .{ .engine = .faster }));
    try testing.expect(has(h.key(.{ .key = .{ .char = '=' }, .shifted = '+', .mods = .{ .shift = true } }, 7), .{ .engine = .faster }));
    try testing.expect(has(h.key(press('-'), 8), .{ .engine = .slower }));
    try testing.expect(has(h.key(press('0'), 9), .{ .engine = .reset_speed }));
    try testing.expect(has(h.key(press('d'), 10), .toggle_stats));
    try testing.expectEqual(0, h.key(press('q'), 11).len);
    try testing.expectEqual(0, h.key(kind('p', .repeat), 12).len);
    try testing.expectEqual(0, h.key(kind('p', .release), 13).len);
    try testing.expectEqual(0, h.key(press('e'), 14).len);
    try testing.expect(!h.anyDown());
}

test "leader menu: opens on Space, runs an entry and closes, ignores other keys" {
    var h: Harness = .init(.{ .path = .kitty });
    _ = h.key(named(.escape), 1);
    _ = h.key(press(' '), 2);
    const v = h.m.view();
    try testing.expectEqual(menu_items.len, v.menu.?.len);
    try testing.expect(v.box == null);
    try testing.expectEqual(0, h.key(press('z'), 3).len);
    try testing.expectEqual(0, h.key(named(.enter), 4).len);
    try testing.expect(h.m.view().menu != null);
    const fx = h.key(press('p'), 5);
    try testing.expect(h.m.view().held_pause and !has(fx, .{ .engine = .pause }));
    try testing.expect(h.m.view().menu == null);
    _ = h.key(press(' '), 6);
    _ = h.key(press(' '), 7);
    try testing.expect(h.m.view().menu == null);
    _ = h.key(press(' '), 8);
    _ = h.key(named(.escape), 9);
    try testing.expect(h.m.view().menu == null);
    try testing.expectEqual(Mode.tui, h.m.view().mode);
    _ = h.key(press(' '), 10);
    _ = h.key(press('i'), 11);
    try testing.expectEqual(Mode.game, h.m.view().mode);
    try testing.expect(h.m.view().menu == null);
    try testing.expect(h.paused);
}

test "quit menu: leader q opens it; q quits, Esc and the leader close it, other keys do nothing" {
    var h: Harness = .init(.{ .path = .kitty });
    toTui(&h);
    _ = h.key(press(' '), 1);
    _ = h.key(press('q'), 2);
    var v = h.m.view();
    try testing.expect(v.box == null);
    try testing.expectEqualSlices(MenuItem, &session_items, v.menu.?);
    try testing.expectEqual(Action.quit, v.menu.?[0].action);
    for ([_]keys.Event{ press('r'), kind('q', .repeat), kind('q', .release), ctrl('q'), press('z') }, 3..) |e, t|
        try testing.expect(!hasQuit(h.key(e, @intCast(t))));
    try testing.expect(h.m.view().menu != null);
    try testing.expect(hasQuit(h.key(press('q'), 10)));

    h = .init(.{ .path = .kitty });
    _ = h.key(press(' '), 0);
    _ = h.key(press('q'), 1);
    try testing.expect(!hasQuit(h.key(named(.escape), 2)));
    v = h.m.view();
    try testing.expect(v.menu == null and v.box == null);
    try testing.expectEqual(Mode.game, v.mode);
    _ = h.key(press(' '), 3);
    _ = h.key(press('q'), 4);
    _ = h.key(press(' '), 5);
    try testing.expect(h.m.view().menu == null);

    for ([_]struct { u21, Effect }{ .{ 'x', .end_session }, .{ 'd', .detach } }) |c| {
        h = .init(.{ .path = .kitty });
        _ = h.key(press(' '), 0);
        _ = h.key(press('q'), 1);
        const fx = h.key(press(c[0]), 2);
        try testing.expect(has(fx, c[1]) and !hasQuit(fx));
        try testing.expect(h.m.view().menu == null);
    }
}

test "Ctrl-C asks twice from anywhere: game mode, TUI mode, a menu, a prompt" {
    for ([_][]const keys.Event{ &.{}, &.{named(.escape)}, &.{ press(' '), press('a') }, &.{ press(' '), press('r') } }) |before| {
        var h: Harness = .init(.{ .path = .kitty });
        for (before) |e| _ = h.key(e, 0);
        try testing.expect(!hasQuit(h.key(ctrl('c'), 1)));
        try testing.expect(h.m.view().menu == null);
        try testing.expect(hasQuit(h.key(ctrl('c'), 2)));
    }
    var h: Harness = .init(.{ .path = .kitty });
    _ = h.key(ctrl('c'), 0);
    try testing.expectEqualStrings(common.ctrl_c_text[0], h.m.view().box.?.lines[0]);
}

test "Ctrl-C: transient prompt, second press within 3 s quits, then it starts over" {
    var h: Harness = .init(.{ .path = .kitty });
    _ = h.key(press('e'), 0);
    var fx = h.key(ctrl('c'), 1000);
    try testing.expect(!hasQuit(fx));
    const v = h.m.view();
    try testing.expect(!v.box.?.modal);
    try testing.expectEqualStrings(common.ctrl_c_text[0], v.box.?.lines[0]);
    try testing.expect(h.down(.up));
    _ = h.key(press('l'), 1100);
    try testing.expect(h.down(.a));
    try testing.expectEqual(@as(?i96, 4000 * ms), h.m.nextDeadline());
    try testing.expect(!hasQuit(h.key(ctrlAs('c', .release), 1200)));
    try testing.expect(hasQuit(h.key(ctrl('c'), 3999)));

    h = .init(.{ .path = .kitty });
    _ = h.key(ctrl('c'), 0);
    fx = h.tickAt(2999);
    try testing.expectEqual(0, fx.len);
    fx = h.tickAt(3000);
    try testing.expect(has(fx, .layers_changed));
    try testing.expect(h.m.view().box == null);
    fx = h.key(ctrl('c'), 3001);
    try testing.expect(!hasQuit(fx));
    try testing.expect(h.m.view().box != null);
    try testing.expect(!h.anyDown());
}

test "Ctrl-C from the menu closes it; from TUI mode it works too" {
    var h: Harness = .init(.{ .path = .kitty });
    toTui(&h);
    _ = h.key(press(' '), 1);
    _ = h.key(ctrl('c'), 2);
    const v = h.m.view();
    try testing.expect(v.menu == null and v.box != null);
    try testing.expect(has(h.key(press('p'), 3), .layers_changed) and h.m.view().held_pause);
    try testing.expect(hasQuit(h.key(ctrl('c'), 4)));
}

test "disabled: starts in TUI mode; no game key reaches the bindings" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = .init(.{ .path = .disabled });
    const v = h.m.view();
    try testing.expectEqual(Mode.tui, v.mode);
    try testing.expectEqual(Flag.game_disabled, v.flag);
    try testing.expect(v.box == null);
    try testing.expect(!h.paused);
    for ("esfljka;hg") |c| try testing.expectEqual(0, h.key(press(c), 1).len);
    try testing.expectEqual(0, h.key(named(.escape), 2).len);
    try testing.expect(!h.anyDown());
    try testing.expectEqual(Mode.tui, h.m.view().mode);
    try testing.expect(has(h.key(press('p'), 3), .{ .engine = .pause }));
}

test "disabled: i, Enter, the chord and the direct key show the notice for 3 s" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    const ways = [_]keys.Event{ press('i'), named(.enter), ctrl(']'), .typed('I') };
    for (ways) |way| {
        var h: Harness = .init(.{ .path = .disabled });
        const fx = h.key(way, 1000);
        try testing.expect(has(fx, .layers_changed));
        const v = h.m.view();
        try testing.expectEqual(Mode.tui, v.mode);
        try testing.expect(!v.box.?.modal);
        try testing.expectEqual(game_disabled_text.len, v.box.?.lines.len);
        try testing.expectEqualStrings("If yours has it, try --keyboard kitty.", v.box.?.lines[3]);
        try testing.expectEqual(@as(?i96, 4000 * ms), h.m.nextDeadline());
        try testing.expect(has(h.key(press('d'), 1500), .toggle_stats));
        try testing.expectEqual(0, h.tickAt(3999).len);
        try testing.expect(has(h.tickAt(4000), .layers_changed));
        try testing.expect(h.m.view().box == null);
    }
}

test "disabled: the menu has no i; Ctrl-C replaces the notice, and the notice doesn't replace the prompt" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = .init(.{ .path = .disabled });
    _ = h.key(press(' '), 0);
    const items = h.m.view().menu.?;
    try testing.expectEqual(menu_items.len - 1, items.len);
    for (items) |item| try testing.expect(item.action != .game);
    try testing.expectEqual(0, h.key(press('i'), 1).len);
    try testing.expect(h.m.view().menu != null);
    _ = h.key(press(' '), 2);

    _ = h.key(press('i'), 10);
    try testing.expectEqualStrings(game_disabled_text[0], h.m.view().box.?.lines[0]);
    _ = h.key(ctrl('c'), 20);
    try testing.expectEqualStrings(common.ctrl_c_text[0], h.m.view().box.?.lines[0]);
    _ = h.key(press('i'), 30);
    try testing.expectEqualStrings(common.ctrl_c_text[0], h.m.view().box.?.lines[0]);
    try testing.expect(hasQuit(h.key(ctrl('c'), 40)));

    h = .init(.{ .path = .disabled });
    _ = h.key(press('i'), 0);
    try testing.expect(!hasQuit(h.key(ctrl('c'), 10)));
}

test "disabled: a recheck that finds the protocol enables game input and enters game mode" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = .init(.{ .path = .disabled });
    h.recheck = null;
    try testing.expect(has(h.key(press('i'), 0), .recheck_keyboard));
    try testing.expect(h.m.view().box == null);
    try testing.expect(!has(h.key(named(.enter), 1), .recheck_keyboard));
    h.out.clear();
    h.m.recheckDone(true, 5 * ms, &h.out);
    var v = h.m.view();
    try testing.expectEqual(Mode.game, v.mode);
    try testing.expectEqual(Flag.none, v.flag);
    try testing.expect(v.box == null);
    _ = h.key(press('e'), 10);
    try testing.expect(h.down(.up));
    _ = h.key(kind('e', .release), 20);
    try testing.expect(!h.anyDown());
    _ = h.key(named(.escape), 30);
    try testing.expectEqual(Mode.tui, h.m.view().mode);

    h.out.clear();
    h.m.switchToDisabled(&h.out);
    h.apply();
    v = h.m.view();
    try testing.expectEqual(Flag.game_disabled, v.flag);
    _ = h.key(press('x'), 40);
    try testing.expect(has(h.key(press('i'), 50), .recheck_keyboard));
}

test "disabled: a recheck answered with a modal box open enables game input but stays in TUI mode" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = .init(.{ .path = .disabled });
    h.recheck = null;
    _ = h.key(press('i'), 0);
    _ = h.key(press(' '), 1);
    _ = h.key(press('r'), 2);
    try testing.expect(h.m.view().box.?.modal);
    h.out.clear();
    h.m.recheckDone(true, 3 * ms, &h.out);
    const v = h.m.view();
    try testing.expectEqual(Mode.tui, v.mode);
    try testing.expectEqual(Flag.none, v.flag);
    try testing.expect(v.box.?.modal);
}

test "legacy: the fixed hold through Modes" {
    var h: Harness = .init(.{ .path = .legacy });
    _ = h.key(press('e'), 1000);
    try testing.expect(h.down(.up));
    try testing.expectEqual(@as(?i96, 1100 * ms), h.m.nextDeadline());
    try testing.expectEqual(0, h.tickAt(1099).len);
    try testing.expect(h.down(.up));
    try testing.expect(has(h.tickAt(1100), .{ .hold = .{ .port = 0, .buttons = @splat(false) } }));

    var t: i96 = 2000;
    _ = h.key(press('f'), t);
    t += 33;
    while (t < 3000) : (t += 33) {
        try testing.expectEqual(0, h.key(press('f'), t).len);
        try testing.expect(h.down(.right));
    }
    const last = t - 33;
    _ = h.tickAt(last + 99);
    try testing.expect(h.down(.right));
    _ = h.tickAt(last + 100);
    try testing.expect(!h.anyDown());

    _ = h.key(press('e'), 4000);
    _ = h.key(press('l'), 4050);
    try testing.expect(h.down(.up) and h.down(.a));
    _ = h.tickAt(4100);
    try testing.expect(!h.down(.up) and h.down(.a));
    _ = h.tickAt(4150);
    try testing.expect(!h.anyDown());

    _ = h.key(press('z'), 5000);
    try testing.expectEqual(@as(?i96, null), h.m.nextDeadline());
}

test "legacy: a mode switch releases the fixed hold" {
    var h: Harness = .init(.{ .path = .legacy });
    _ = h.key(press('e'), 100);
    try testing.expect(h.down(.up));
    _ = h.key(ctrl(']'), 150);
    try testing.expect(!h.anyDown());
    try testing.expectEqual(@as(?i96, null), h.m.nextDeadline());
    _ = h.key(ctrl(']'), 160);
    try testing.expect(!h.anyDown());
    try testing.expect(!h.m.hold.isHeld(.{ .char = 'e' }));
}

test "kitty: keys held past the most that count do nothing" {
    var h: Harness = .init(.{ .path = .kitty });
    var many = map.System.snes.defaults();
    for (0..max_held + 1) |i| {
        const all = many.system.buttons();
        _ = many.bind(.{ .port = @intCast(i / all.len), .button = all[i % all.len] }, .{ .char = 'α' + @as(u21, @intCast(i)) });
    }
    h.m.config.mapping = &many;
    for (0..max_held + 1) |i| _ = h.key(press('α' + @as(u21, @intCast(i))), 0);
    try testing.expectEqual(max_held, h.m.held_len);
}

test "focus-out releases every button" {
    var h: Harness = .init(.{ .path = .console });
    _ = h.key(press('e'), 0);
    _ = h.key(press('l'), 1);
    try testing.expect(h.down(.up) and h.down(.a));
    _ = h.in(.{ .focus = false }, 2);
    try testing.expect(!h.anyDown());
    _ = h.in(.{ .focus = true }, 3);
    try testing.expectEqual(0, h.key(kind('e', .repeat), 4).len);
    try testing.expect(!h.anyDown());
}

test "switchToDisabled: releases, pauses, the box consumes its key, p resumes" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = .init(.{ .path = .kitty });
    _ = h.key(press('e'), 0);
    try testing.expect(h.down(.up));
    h.out.clear();
    h.m.switchToDisabled(&h.out);
    h.apply();
    try testing.expect(!h.anyDown());
    try testing.expect(h.paused);
    var v = h.m.view();
    try testing.expectEqual(Mode.tui, v.mode);
    try testing.expectEqual(Flag.game_disabled, v.flag);
    try testing.expect(v.box.?.modal);
    try testing.expectEqualStrings(input_lost_text[0], v.box.?.lines[0]);
    h.out.clear();
    h.m.switchToDisabled(&h.out);
    try testing.expectEqual(0, h.out.len);
    const fx = h.key(press('p'), 10);
    try testing.expect(!has(fx, .{ .engine = .@"resume" }));
    try testing.expect(h.paused);
    try testing.expect(h.m.view().box == null);
    try testing.expect(has(h.key(press('p'), 20), .{ .engine = .@"resume" }));
    _ = h.key(named(.escape), 30);
    _ = h.key(press('i'), 40);
    v = h.m.view();
    try testing.expectEqual(Mode.tui, v.mode);
    try testing.expectEqualStrings(game_disabled_text[0], v.box.?.lines[0]);
    _ = h.key(press('e'), 50);
    try testing.expect(!h.anyDown());
}

test "switchToDisabled while paused, from the menu; Ctrl-C replaces the box" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = .init(.{ .path = .kitty });
    toTui(&h);
    _ = h.key(press('p'), 1);
    _ = h.key(press(' '), 2);
    try testing.expect(h.paused);
    h.out.clear();
    h.m.switchToDisabled(&h.out);
    try testing.expect(!has(h.out.slice(), .{ .engine = .pause }));
    h.apply();
    try testing.expect(h.m.view().menu == null);
    const fx = h.key(ctrl('c'), 3);
    try testing.expect(!has(fx, .{ .engine = .@"resume" }));
    const v = h.m.view();
    try testing.expect(!v.box.?.modal);
    try testing.expectEqualStrings(common.ctrl_c_text[0], v.box.?.lines[0]);
    try testing.expect(hasQuit(h.key(ctrl('c'), 4)));
}

test "kitty: a release with a modifier held since the press still lets go" {
    var h: Harness = .init(.{ .path = .kitty });
    _ = h.key(press('f'), 0);
    try testing.expect(h.down(.right));
    _ = h.key(ctrlAs('f', .release), 1);
    try testing.expect(!h.anyDown());
    _ = h.key(.{ .key = .{ .char = 'f' }, .mods = .{ .alt = true } }, 2);
    try testing.expect(!h.anyDown());
}

test "switchToDisabled set off by Ctrl-C: the prompt stays, and the next Ctrl-C quits" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = .init(.{ .path = .kitty });
    _ = h.key(ctrl('c'), 0);
    h.out.clear();
    h.m.switchToDisabled(&h.out);
    h.apply();
    try testing.expect(h.paused);
    const v = h.m.view();
    try testing.expectEqual(Flag.game_disabled, v.flag);
    try testing.expectEqualStrings(common.ctrl_c_text[0], v.box.?.lines[0]);
    try testing.expect(hasQuit(h.key(ctrl('c'), 10)));
}

test "every menu item has a distinct key; only the menus other than the leader's and reset are menu-only" {
    for (all_items, 0..) |a, i| {
        for (all_items[0..i]) |b| try testing.expect(a.key != b.key);
        const menu_only = switch (a.action) {
            .quit_menu, .reset, .framerate_menu, .audio_menu, .video_menu, .controls, .save_menu, .load_menu => true,
            else => false,
        };
        try testing.expectEqual(!menu_only, a.direct);
    }
    for (framerate_items, 0..) |a, i| {
        for (framerate_items[0..i]) |b| try testing.expect(a.key != b.key);
        try testing.expect(!a.direct);
    }
    for (audio_items, 0..) |a, i| {
        for (audio_items[0..i]) |b| try testing.expect(a.key != b.key);
        try testing.expect(!a.direct);
    }
    for (video_items, 0..) |a, i| {
        for (video_items[0..i]) |b| try testing.expect(a.key != b.key);
        try testing.expect(!a.direct);
    }
    for (save_items, 0..) |a, i| {
        for (save_items[0..i]) |b| try testing.expect(a.key != b.key);
        try testing.expect(!a.direct);
    }
    for (session_items, 0..) |a, i| {
        for (session_items[0..i]) |b| try testing.expect(a.key != b.key);
        try testing.expect(!a.direct);
    }
}

test "framerate menu: its keys act on this game and leave it open; the leader menu has no speed keys" {
    for ([_]Path{ .kitty, .legacy }) |path| {
        var h = openInGame(path, false);
        for ("+=-0") |c| try testing.expectEqual(0, h.key(press(c), 10).len);
        for (h.m.view().menu.?) |item| switch (item.action) {
            .faster, .slower, .reset_speed => return error.TestUnexpectedResult,
            else => {},
        };
        _ = h.key(press('f'), 20);
        try testing.expectEqualSlices(MenuItem, &framerate_items, h.m.view().menu.?);
        try testing.expectEqualStrings("framerate", h.m.view().menu_title.?);
        for ([_]struct { u21, Effect }{
            .{ '+', .{ .engine = .faster } },
            .{ '=', .{ .engine = .faster } },
            .{ '-', .{ .engine = .slower } },
            .{ '0', .{ .engine = .reset_speed } },
            .{ 'p', .{ .engine = .pause } },
            .{ '.', .{ .engine = .step } },
            .{ '.', .{ .engine = .step } },
            .{ 'p', .{ .engine = .@"resume" } },
        }) |c| {
            try testing.expect(has(h.key(press(c[0]), 30), c[1]));
            try testing.expectEqualSlices(MenuItem, &framerate_items, h.m.view().menu.?);
        }
        try testing.expect(!has(h.key(press('.'), 40), .{ .engine = .step }));
        _ = h.key(press('p'), 50);
        try testing.expect(has(h.key(kind('.', .repeat), 60), .{ .engine = .step }));
        try testing.expectEqual(0, h.key(kind('+', .repeat), 60).len);
        try testing.expectEqual(0, h.key(kind('.', .release), 60).len);
        try testing.expectEqual(0, h.key(press('m'), 70).len);
        _ = h.key(press(' '), 80);
        try testing.expect(h.m.view().menu == null);
        try testing.expectEqual(Mode.game, h.m.view().mode);
    }
}

test "sync menu: the same keys for every instance; Esc and the leader back out one layer" {
    const backs = [_]keys.Event{ named(.escape), press(' ') };
    for (backs) |back| {
        var h = openInGame(.kitty, true);
        _ = h.key(press('f'), 10);
        _ = h.key(press('s'), 20);
        try testing.expectEqualSlices(MenuItem, &sync_items, h.m.view().menu.?);
        for ([_]struct { u21, Sync.Op }{
            .{ '0', .normal_speed },
            .{ '=', .faster },
            .{ '+', .faster },
            .{ '-', .slower },
            .{ 'p', .toggle_pause },
            .{ '.', .step },
        }) |c| {
            try testing.expectEqualSlices(Effect, &.{.{ .sync = c[1] }}, h.key(press(c[0]), 30));
            try testing.expectEqualSlices(MenuItem, &sync_items, h.m.view().menu.?);
        }
        try testing.expectEqualSlices(Effect, &.{.{ .sync = .step }}, h.key(kind('.', .repeat), 40));
        try testing.expectEqual(0, h.key(kind('p', .repeat), 40).len);
        try testing.expectEqual(0, h.key(press('s'), 40).len);

        _ = h.key(back, 50);
        try testing.expectEqualSlices(MenuItem, &framerate_items, h.m.view().menu.?);
        _ = h.key(back, 60);
        try testing.expect(h.m.view().menu == null);
        try testing.expectEqual(Mode.game, h.m.view().mode);
    }
}

test "audio menu: leader a opens it in place of the leader menu; m, k, j and the arrows act and leave it open" {
    var h: Harness = .init(.{ .path = .kitty });
    toTui(&h);
    try testing.expectEqual(0, h.key(press('a'), 1).len);
    try testing.expect(h.m.view().menu == null);
    _ = h.key(press(' '), 2);
    try testing.expect(!h.m.view().audio_menu);
    try testing.expect(has(h.key(press('a'), 3), .layers_changed));
    var v = h.m.view();
    try testing.expect(v.audio_menu);
    try testing.expectEqual(audio_items.len, v.menu.?.len);

    const cases = [_]struct { keys.Event, AudioCmd }{
        .{ press('m'), .toggle_mute }, .{ press('k'), .volume_up },     .{ press('j'), .volume_down },
        .{ named(.up), .volume_up },   .{ named(.down), .volume_down }, .{ press('M'), .toggle_mute },
    };
    for (cases, 4..) |c, t| {
        const fx = h.key(c[0], @intCast(t));
        try testing.expect(has(fx, .{ .audio = c[1] }));
        try testing.expect(h.m.view().audio_menu);
    }
    for ([_]u21{ 'p', 'q', 'r', 'o', 'z' }) |c| try testing.expectEqual(0, h.key(press(c), 20).len);
    try testing.expectEqual(0, h.key(ctrl('k'), 21).len);
    v = h.m.view();
    try testing.expect(v.audio_menu and v.box == null);
    try testing.expectEqual(Mode.tui, v.mode);

    _ = h.key(named(.escape), 22);
    v = h.m.view();
    try testing.expect(v.menu == null and !v.audio_menu);
    try testing.expectEqual(Mode.tui, v.mode);
    _ = h.key(press(' '), 23);
    _ = h.key(press('a'), 24);
    _ = h.key(press(' '), 25);
    try testing.expect(h.m.view().menu == null);
}

test "audio menu: Ctrl-C closes it for the prompt; a modal box closes it" {
    var h: Harness = .init(.{ .path = .kitty });
    toTui(&h);
    _ = h.key(press(' '), 1);
    _ = h.key(press('a'), 2);
    _ = h.key(ctrl('c'), 3);
    var v = h.m.view();
    try testing.expect(v.menu == null and !v.audio_menu and v.box != null);

    const lv = logs.quiet();
    defer logs.restore(lv);
    var d: Harness = .init(.{ .path = .kitty });
    toTui(&d);
    _ = d.key(press(' '), 1);
    _ = d.key(press('a'), 2);
    d.m.switchToDisabled(&d.out);
    v = d.m.view();
    try testing.expect(v.menu == null and v.box.?.modal);
}

test "audio and video menus: in every menu variant, watching and under the browser" {
    for ([_][]const MenuItem{ &menu_items, &menu_items_disabled, &menu_items_browser, &menu_items_browser_disabled, &menu_items_watching }) |items| {
        try testing.expect(menuHas(items, .audio_menu));
        try testing.expect(menuHas(items, .video_menu));
    }
    try testing.expect(!menuHas(&empty_items, .video_menu));
}

test "video menu: in both modes, watching and under the browser, each key chooses, leaves it open and pauses nothing" {
    const Case = struct { mode: Mode, path: Path = .kitty, browser: bool = false, watching: bool = false };
    for ([_]Case{
        .{ .mode = .game },
        .{ .mode = .game, .path = .legacy },
        .{ .mode = .game, .browser = true },
        .{ .mode = .tui },
        .{ .mode = .tui, .browser = true },
        .{ .mode = .tui, .watching = true },
    }) |case| {
        errdefer std.debug.print("{any}\n", .{case});
        for ([_]keys.Event{ named(.escape), press(' ') }) |close| {
            var h: Harness = .init(.{ .path = case.path, .browser = case.browser });
            if (case.watching) h.m.watch() else if (case.mode == .tui) toTui(&h);
            const paused = h.paused;
            _ = h.key(press(' '), 10);
            try testing.expect(has(h.key(press('v'), 20), .layers_changed));
            try testing.expect(h.m.view().video_menu and !h.m.view().audio_menu);
            try testing.expectEqual(video_items.len, h.m.view().menu.?.len);

            const Choice = struct { u21, scale.Change };
            for ([_]Choice{
                .{ 'f', .{ .scale = .fill } },
                .{ 'a', .{ .scale = .auto } },
                .{ '1', .{ .scale = .{ .times = 1 } } },
                .{ '9', .{ .scale = .{ .times = 9 } } },
                .{ 's', .{ .filter = .sharp } },
                .{ 'n', .{ .filter = .nearest } },
                .{ 'M', .{ .filter = .smooth } },
            }) |choice| {
                const fx = h.key(press(choice[0]), 30);
                try testing.expect(has(fx, .{ .look = choice[1] }) and has(fx, .layers_changed));
                try testing.expectEqual(2, fx.len);
                try testing.expect(h.m.view().video_menu);
            }
            for ([_]u21{ '0', 'p', 'q', 'v', '+', '.' }) |c| try testing.expectEqual(0, h.key(press(c), 40).len);
            try testing.expectEqual(0, h.key(ctrl('s'), 41).len);
            try testing.expect(!h.anyDown());
            try testing.expectEqual(paused, h.paused);

            _ = h.key(close, 50);
            const v = h.m.view();
            try testing.expect(v.menu == null and !v.video_menu);
            try testing.expectEqual(case.mode, v.mode);
        }
    }
}

fn menuHas(items: []const MenuItem, a: Action) bool {
    for (items) |item| if (item.action == a) return true;
    return false;
}

test "the keys that the menus used before do nothing" {
    var h: Harness = .init(.{ .path = .kitty, .browser = true });
    toTui(&h);
    for ([_]u21{ 'e', 'o' }, [_]Effect{ .open_browser, .toggle_stats }) |c, before| {
        try testing.expect(!has(h.key(press(c), 10), before));
        _ = h.key(press(' '), 20);
        try testing.expect(!has(h.key(press(c), 30), before));
        if (h.m.view().menu != null) _ = h.key(named(.escape), 40);
    }
    _ = h.key(press(' '), 50);
    _ = h.key(press('q'), 60);
    try testing.expectEqual(0, h.key(press('e'), 70).len);
    try testing.expectEqual(session_items.len, h.m.view().menu.?.len);

    var empty: Harness = .init(.{ .path = .kitty, .browser = true });
    empty.m.endSession();
    try testing.expectEqual(0, empty.key(press('e'), 0).len);
    _ = empty.key(press(' '), 1);
    try testing.expectEqual(0, empty.key(press('e'), 2).len);
    _ = empty.key(press('q'), 3);
    try testing.expectEqual(0, empty.key(press('e'), 4).len);
    try testing.expectEqual(quit_items.len, empty.m.view().menu.?.len);
}

test "menu variants: o only under the browser, i only with game input" {
    try testing.expect(!menuHas(&menu_items, .browser));
    try testing.expect(!menuHas(&menu_items_disabled, .browser));
    try testing.expect(menuHas(&menu_items_browser, .browser));
    try testing.expect(menuHas(&menu_items_browser_disabled, .browser));
    for ([_][]const MenuItem{ &menu_items, &menu_items_disabled, &menu_items_browser, &menu_items_browser_disabled }) |items| {
        try testing.expect(menuHas(items, .reset));
        try testing.expect(menuHas(items, .quit_menu));
        try testing.expect(items.len <= max_menu_items);
    }
    try testing.expect(menuHas(&menu_items, .game) and menuHas(&menu_items_browser, .game));
    try testing.expect(!menuHas(&menu_items_disabled, .game) and !menuHas(&menu_items_browser_disabled, .game));
}

test "reset: r alone does nothing; Space r asks; Enter resets a running game" {
    var h: Harness = .init(.{ .path = .kitty, .game_name = "Super Metroid" });
    try testing.expectEqual(0, h.key(press('r'), 10).len);
    try testing.expect(h.m.view().box == null);
    _ = h.key(press(' '), 20);
    _ = h.key(press('r'), 30);
    const box = h.m.view().box.?;
    try testing.expect(box.modal);
    try testing.expectEqualStrings("Reset Super Metroid? Unsaved progress is lost.", box.lines[0]);
    try testing.expectEqualStrings(common.confirm_hint, box.lines[1]);
    try testing.expect(h.m.view().menu == null);
    const fx = h.key(named(.enter), 40);
    try testing.expect(has(fx, .{ .engine = .reset }));
    try testing.expect(!has(fx, .{ .engine = .step }));
    try testing.expect(!has(fx, .force_present));
    try testing.expect(h.m.view().box == null);
    try testing.expectEqual(Mode.game, h.m.view().mode);
    try testing.expect(!h.paused);
}

test "reset: only Enter confirms" {
    var h: Harness = .init(.{ .path = .kitty });
    toTui(&h);
    _ = h.key(press(' '), 10);
    _ = h.key(press('r'), 20);
    try testing.expectEqualStrings("Reset the game? Unsaved progress is lost.", h.m.view().box.?.lines[0]);
    for ([_]keys.Event{ press('y'), named(.escape), press(' ') }, 0..) |e, i| {
        if (i > 0) {
            _ = h.key(press(' '), 30);
            _ = h.key(press('r'), 31);
        }
        const fx = h.key(e, 40);
        try testing.expect(!has(fx, .{ .engine = .reset }));
        try testing.expect(h.m.view().box == null);
    }
}

test "reset: a paused game is stepped once and presented, and stays paused" {
    var h: Harness = .init(.{ .path = .kitty });
    toTui(&h);
    h.paused = true;
    _ = h.key(press(' '), 10);
    _ = h.key(press('r'), 20);
    const fx = h.key(named(.enter), 30);
    try testing.expect(fx.len >= 3);
    var i: usize = 0;
    while (fx[i] != .engine or fx[i].engine != .reset) i += 1;
    try testing.expect(std.meta.eql(fx[i + 1], Effect{ .engine = .step }));
    try testing.expect(std.meta.eql(fx[i + 2], Effect.force_present));
    try testing.expect(!has(fx, .{ .engine = .@"resume" }));
    try testing.expect(h.paused);
}

test "reset: in the disabled path's menu too, which has no i" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = .init(.{ .path = .disabled });
    _ = h.key(press(' '), 0);
    const items = h.m.view().menu.?;
    try testing.expect(menuHas(items, .reset) and !menuHas(items, .game));
    _ = h.key(press('r'), 10);
    try testing.expect(has(h.key(named(.enter), 20), .{ .engine = .reset }));
}

test "reset: a long game name is cut without splitting a character" {
    var name_buf: [180]u8 = undefined;
    for (0..60) |i| @memcpy(name_buf[i * 3 ..][0..3], "ド");
    const name: []const u8 = &name_buf;
    var h: Harness = .init(.{ .path = .kitty, .game_name = name });
    toTui(&h);
    _ = h.key(press(' '), 10);
    _ = h.key(press('r'), 20);
    const line = h.m.view().box.?.lines[0];
    try testing.expect(std.unicode.utf8ValidateSlice(line));
    try testing.expect(std.mem.endsWith(u8, line, "? Unsaved progress is lost."));
}

test "browser: o opens it only with Config.browser, directly and from the menu" {
    var p: Harness = .init(.{ .path = .kitty });
    toTui(&p);
    try testing.expectEqual(0, p.key(press('o'), 10).len);
    _ = p.key(press(' '), 20);
    try testing.expect(!has(p.key(press('o'), 30), .open_browser));

    var h: Harness = .init(.{ .path = .kitty, .browser = true });
    toTui(&h);
    try testing.expect(has(h.key(press('o'), 10), .open_browser));
    _ = h.key(press(' '), 20);
    try testing.expect(menuHas(h.m.view().menu.?, .browser));
    try testing.expect(has(h.key(press('o'), 30), .open_browser));
    try testing.expect(h.m.view().menu == null);
}

test "controls: c opens it from the menu in every variant and both modes, never directly" {
    for ([_][]const MenuItem{ &menu_items, &menu_items_disabled, &menu_items_browser, &menu_items_browser_disabled }) |items|
        try testing.expect(menuHas(items, .controls));
    for ([_]bool{ false, true }) |browser| {
        var h: Harness = .init(.{ .path = .kitty, .browser = browser });
        toTui(&h);
        try testing.expectEqual(0, h.key(press('c'), 10).len);
        _ = h.key(press(' '), 20);
        var fx = h.key(press('c'), 30);
        try testing.expect(has(fx, .open_controls));
        try testing.expect(h.m.view().menu == null);
        try testing.expectEqual(Mode.tui, h.m.view().mode);

        var g: Harness = .init(.{ .path = .kitty, .browser = browser });
        _ = g.key(press('e'), 0);
        try testing.expect(g.down(.up));
        _ = g.key(press(' '), 10);
        try testing.expect(!g.anyDown());
        fx = g.key(press('c'), 20);
        try testing.expect(has(fx, .open_controls));
        try testing.expectEqual(Mode.game, g.m.view().mode);
        try testing.expect(g.m.view().menu == null and !g.anyDown());
        _ = g.key(kind('e', .repeat), 30);
        try testing.expect(!g.anyDown());
    }
}

test "beginSession: a fresh game in game mode, or TUI mode when disabled" {
    var h: Harness = .init(.{ .path = .kitty, .browser = true });
    toTui(&h);
    _ = h.key(press('p'), 5);
    _ = h.key(press(' '), 10);
    const nes = map.System.nes.defaults();
    h.m.config.mapping = &nes;
    h.m.beginSession();
    var v = h.m.view();
    try testing.expectEqual(Mode.game, v.mode);
    try testing.expect(v.menu == null and v.box == null and !v.held_pause);
    try testing.expect(!h.anyDown());
    try testing.expectEqual(0, h.key(press('i'), 22).len);

    const lv = logs.quiet();
    defer logs.restore(lv);
    var d: Harness = .init(.{ .path = .disabled, .browser = true });
    d.m.beginSession();
    v = d.m.view();
    try testing.expectEqual(Mode.tui, v.mode);
    try testing.expectEqual(Flag.game_disabled, v.flag);
}

test "beginSession keeps the path a recheck learned" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = .init(.{ .path = .disabled, .browser = true });
    h.recheck = true;
    _ = h.key(press('i'), 0);
    try testing.expectEqual(Path.kitty, h.m.path);
    _ = h.key(named(.escape), 10);
    h.m.beginSession();
    try testing.expectEqual(Mode.game, h.m.view().mode);
    try testing.expectEqual(Flag.none, h.m.view().flag);
}

fn openInGame(path: Path, browser: bool) Harness {
    var h: Harness = .init(.{ .path = path, .browser = browser });
    _ = h.key(press('e'), 0);
    std.debug.assert(h.down(.up));
    _ = h.key(press(' '), 10);
    return h;
}

test "game mode: Space opens the leader menu without leaving game mode, releases every button and hides i" {
    for ([_]Path{ .kitty, .console, .legacy }) |path| {
        var h: Harness = .init(.{ .path = path });
        _ = h.key(press('e'), 0);
        try testing.expect(h.down(.up));
        const fx = h.key(press(' '), 10);
        try testing.expect(has(fx, .layers_changed));
        try testing.expect(has(fx, .{ .hold = .{ .port = 0, .buttons = @splat(false) } }));
        const v = h.m.view();
        try testing.expectEqual(Mode.game, v.mode);
        try testing.expect(!v.audio_menu and v.box == null);
        try testing.expectEqual(menu_items_disabled.len, v.menu.?.len);
        try testing.expect(!menuHas(v.menu.?, .game));
        try testing.expect(!h.anyDown());
        try testing.expect(!h.paused);
        try testing.expectEqual(@as(?i96, null), h.m.nextDeadline());
    }
}

test "game mode menu: game keys press nothing; the Space release and repeats are swallowed" {
    var h = openInGame(.kitty, false);
    try testing.expectEqual(0, h.key(kind(' ', .repeat), 20).len);
    try testing.expectEqual(0, h.key(kind(' ', .release), 30).len);
    try testing.expect(h.m.view().menu != null);
    for ("jkh;g") |c| try testing.expectEqual(0, h.key(press(c), 40).len);
    try testing.expectEqual(0, h.key(kind('e', .repeat), 50).len);
    try testing.expect(!h.anyDown());
    try testing.expect(h.m.view().menu != null);
    try testing.expectEqual(0, h.key(press('i'), 60).len);
    try testing.expect(h.m.view().menu != null);
}

test "game mode menu: Space and Esc close it in game mode; a key held through it acts only once re-pressed" {
    for ([_]Path{ .kitty, .console, .legacy }) |path| {
        for ([_]keys.Event{ press(' '), named(.escape) }) |close| {
            var h = openInGame(path, false);
            try testing.expect(has(h.key(close, 20), .layers_changed));
            var v = h.m.view();
            try testing.expect(v.menu == null);
            try testing.expectEqual(Mode.game, v.mode);
            const rel: keys.Event = .{ .key = close.key, .kind = .release };
            if (path != .legacy) try testing.expectEqual(0, h.key(rel, 25).len);
            try testing.expectEqual(Mode.game, h.m.view().mode);
            if (path != .legacy) {
                try testing.expectEqual(0, h.key(kind('e', .repeat), 30).len);
                try testing.expect(!h.anyDown());
                try testing.expectEqual(0, h.key(kind('e', .release), 40).len);
            }
            _ = h.key(press('e'), 50);
            try testing.expect(h.down(.up));
            _ = h.key(named(.escape), 60);
            v = h.m.view();
            try testing.expectEqual(if (path == .legacy) Mode.game else Mode.tui, v.mode);
        }
    }
}

test "game mode menu, legacy: Esc then Space (Alt+Space) opens it; a named Esc closes it" {
    var h: Harness = .init(.{ .path = .legacy });
    _ = h.key(.{ .key = .{ .char = ' ' }, .mods = .{ .alt = true } }, 0);
    try testing.expect(h.m.view().menu != null);
    try testing.expectEqual(Mode.game, h.m.view().mode);
    _ = h.key(named(.escape), 10);
    try testing.expect(h.m.view().menu == null);
    try testing.expectEqual(Mode.game, h.m.view().mode);
}

test "game mode: Space with Ctrl or (kitty) Alt doesn't open the menu" {
    var h: Harness = .init(.{ .path = .kitty });
    _ = h.key(.{ .key = .{ .char = ' ' }, .mods = .{ .alt = true } }, 0);
    _ = h.key(ctrl(' '), 1);
    try testing.expect(h.m.view().menu == null);
}

test "game mode menu: the mode key chord does nothing; Ctrl-C closes it for the prompt" {
    var h = openInGame(.kitty, false);
    try testing.expectEqual(0, h.key(ctrl(']'), 20).len);
    var v = h.m.view();
    try testing.expect(v.menu != null);
    try testing.expectEqual(Mode.game, v.mode);
    _ = h.key(ctrl('c'), 30);
    v = h.m.view();
    try testing.expect(v.menu == null and v.box != null and !v.box.?.modal);
    try testing.expectEqualStrings(common.ctrl_c_text[0], v.box.?.lines[0]);
    try testing.expectEqual(Mode.game, v.mode);
    try testing.expect(hasQuit(h.key(ctrl('c'), 40)));
}

test "game mode menu: p, . and d act, close the menu and stay in game mode" {
    const cases = [_]struct { u21, Effect }{
        .{ 'p', .{ .engine = .pause } },
        .{ 'd', .toggle_stats },
    };
    for ([_]Path{ .kitty, .legacy }) |path| {
        for (cases) |c| {
            var h = openInGame(path, false);
            const fx = h.key(press(c[0]), 20);
            try testing.expect(has(fx, c[1]));
            const v = h.m.view();
            try testing.expect(v.menu == null);
            try testing.expectEqual(Mode.game, v.mode);
        }
        var h = openInGame(path, false);
        try testing.expect(!has(h.key(press('.'), 20), .{ .engine = .step }));
        h.paused = true;
        _ = h.key(press(' '), 30);
        try testing.expect(has(h.key(press('.'), 40), .{ .engine = .step }));
        try testing.expectEqual(Mode.game, h.m.view().mode);
    }
}

test "game mode menu: a opens the audio menu over game mode; Esc returns to game mode with no menu" {
    for ([_]Path{ .kitty, .legacy }) |path| {
        for ([_]keys.Event{ named(.escape), press(' ') }) |close| {
            var h = openInGame(path, false);
            _ = h.key(press('a'), 20);
            var v = h.m.view();
            try testing.expect(v.audio_menu);
            try testing.expectEqual(Mode.game, v.mode);
            try testing.expect(has(h.key(press('k'), 30), .{ .audio = .volume_up }));
            try testing.expect(has(h.key(press('m'), 40), .{ .audio = .toggle_mute }));
            try testing.expect(!h.anyDown());
            _ = h.key(close, 50);
            v = h.m.view();
            try testing.expect(v.menu == null and !v.audio_menu);
            try testing.expectEqual(Mode.game, v.mode);
            _ = h.key(press('l'), 60);
            try testing.expect(h.down(.a));
        }
    }
}

test "game mode menu: the quit menu and the reset prompt end in game mode with no menu" {
    var h = openInGame(.kitty, false);
    _ = h.key(press('q'), 20);
    try testing.expect(h.m.view().menu != null and h.m.view().box == null);
    try testing.expect(!hasQuit(h.key(press('z'), 30)));
    try testing.expect(!hasQuit(h.key(named(.escape), 35)));
    var v = h.m.view();
    try testing.expect(v.box == null and v.menu == null);
    try testing.expectEqual(Mode.game, v.mode);
    _ = h.key(press('e'), 40);
    try testing.expect(h.down(.up));

    h = openInGame(.legacy, false);
    _ = h.key(press('r'), 20);
    try testing.expect(h.m.view().box.?.modal);
    try testing.expect(has(h.key(named(.enter), 30), .{ .engine = .reset }));
    v = h.m.view();
    try testing.expect(v.box == null and v.menu == null);
    try testing.expectEqual(Mode.game, v.mode);

    h = openInGame(.kitty, false);
    _ = h.key(press('q'), 20);
    try testing.expect(!hasQuit(h.key(named(.enter), 30)));
    try testing.expect(hasQuit(h.key(press('q'), 31)));
}

test "game mode menu over a browser game: o opens the browser and stays in game mode" {
    var h = openInGame(.kitty, true);
    const items = h.m.view().menu.?;
    try testing.expect(menuHas(items, .browser) and !menuHas(items, .game));
    try testing.expectEqual(menu_items_browser_disabled.len, items.len);
    try testing.expect(has(h.key(press('o'), 20), .open_browser));
    const v = h.m.view();
    try testing.expect(v.menu == null);
    try testing.expectEqual(Mode.game, v.mode);
}

test "disabled: Space in TUI mode still opens the menu as before" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = .init(.{ .path = .disabled });
    _ = h.key(press(' '), 0);
    try testing.expectEqual(menu_items_disabled.len, h.m.view().menu.?.len);
    try testing.expectEqual(Mode.tui, h.m.view().mode);
}

test "leader: a configured leader opens and closes the menus in both modes, and Space reaches the game" {
    var table = default_mapping;
    try table.addController();
    _ = table.bind(.{ .port = 1, .button = .l }, .{ .char = ' ' });
    for ([_]leader.Key{ .{ .char = ',' }, .{ .function = 1 }, .{ .ctrl = 'g' }, .{ .ctrl_named = .tab } }) |lead| {
        var h: Harness = .init(.{ .path = .kitty, .keys = .{ .leader = lead }, .mapping = &table });
        const press_l = leader.event(lead);
        var release_l = press_l;
        release_l.kind = .release;

        _ = h.key(press_l, 1);
        try testing.expect(h.m.view().menu != null);
        try testing.expectEqual(Mode.game, h.m.view().mode);
        try testing.expectEqual(0, h.key(release_l, 2).len);
        _ = h.key(press_l, 3);
        try testing.expect(h.m.view().menu == null);
        _ = h.key(release_l, 4);
        _ = h.key(press(' '), 5);
        try testing.expect(h.downAt(1, .l));
        _ = h.key(kind(' ', .release), 6);
        try testing.expect(!h.downAt(1, .l));

        _ = h.key(ctrl(']'), 7);
        try testing.expectEqual(Mode.tui, h.m.view().mode);
        try testing.expectEqual(0, h.key(press(' '), 8).len);
        try testing.expect(h.m.view().menu == null);
        _ = h.key(press_l, 9);
        try testing.expect(h.m.view().menu != null);
        _ = h.key(press('a'), 10);
        try testing.expect(h.m.view().audio_menu);
        _ = h.key(press_l, 11);
        try testing.expect(h.m.view().menu == null);
        try testing.expectEqual(Mode.tui, h.m.view().mode);
    }
}

test "leader: it wins over a binding it shadows" {
    var h: Harness = .init(.{ .path = .kitty, .keys = .{ .leader = .{ .char = 'k' } } });
    _ = h.key(press('k'), 1);
    try testing.expect(h.m.view().menu != null);
    try testing.expect(!h.anyDown());
    _ = h.key(press('a'), 2);
    try testing.expect(has(h.key(named(.up), 3), .{ .audio = .volume_up }));
    const fx = h.key(press('k'), 4);
    try testing.expect(!has(fx, .{ .audio = .volume_up }));
    try testing.expect(h.m.view().menu == null);
}

test "notice: shows for its time and lets keys through" {
    var h: Harness = .init(.{ .path = .kitty });
    h.m.showNotice(.info, "Leader k shadows: b (game)", 0);
    try testing.expectEqualStrings("Leader k shadows: b (game)", h.m.view().notice.?);
    try testing.expectEqual(@as(?i96, status_notice_ns), h.m.nextDeadline());
    _ = h.key(press('e'), 1);
    try testing.expect(h.down(.up));
    try testing.expect(h.m.view().notice != null);
    try testing.expect(has(h.tickAt(@divExact(status_notice_ns, ms)), .layers_changed));
    try testing.expect(h.m.view().notice == null);
    try testing.expectEqual(@as(?i96, null), h.m.nextDeadline());
}

test "a switch asks the session for the mode, which pauses in TUI mode and goes on in game mode" {
    var h: Harness = .init(.{ .path = .kitty });
    var fx = h.key(named(.escape), 0);
    try testing.expect(has(fx, .{ .set_mode = .{ .mode = .tui } }) and !Effects.hasTag(fx, .engine));
    try testing.expect(h.paused and !h.m.view().held_pause);
    fx = h.key(named(.escape), 10);
    try testing.expectEqual(Mode.game, h.m.view().mode);
    try testing.expect(has(fx, .{ .set_mode = .{ .mode = .game } }) and !Effects.hasTag(fx, .engine) and !h.paused);
    _ = h.key(ctrl(']'), 20);
    try testing.expect(h.paused);
    _ = h.key(named(.enter), 30);
    try testing.expect(!h.paused);
    fx = h.key(press(' '), 40);
    try testing.expect(!Effects.hasTag(fx, .set_mode) and !Effects.hasTag(fx, .engine) and !h.paused);
}

test "p in TUI mode holds the pause into game mode; Space p in game mode toggles both" {
    var h: Harness = .init(.{ .path = .kitty });
    toTui(&h);
    _ = h.key(press('p'), 10);
    try testing.expect(h.m.view().held_pause);
    _ = h.key(named(.escape), 20);
    try testing.expectEqual(Mode.game, h.m.view().mode);
    try testing.expect(h.paused and h.m.view().held_pause);
    _ = h.key(press(' '), 30);
    var fx = h.key(press('p'), 40);
    try testing.expect(has(fx, .{ .engine = .@"resume" }) and !h.paused and !h.m.view().held_pause);
    _ = h.key(press(' '), 50);
    fx = h.key(press('p'), 60);
    try testing.expect(has(fx, .{ .engine = .pause }) and h.paused and h.m.view().held_pause);
    _ = h.key(named(.escape), 70);
    _ = h.key(named(.escape), 80);
    try testing.expect(h.paused and h.m.view().held_pause);
    toTui(&h);
    _ = h.key(press('p'), 90);
    try testing.expect(!h.m.view().held_pause);
    _ = h.key(named(.escape), 100);
    try testing.expect(!h.paused);
}

test "a pause or resume from outside shows in either mode, and holds on the return to game mode" {
    var h: Harness = .init(.{ .path = .kitty });
    h.outside(true);
    try testing.expect(h.m.view().held_pause);
    toTui(&h);
    _ = h.key(named(.escape), 10);
    try testing.expect(h.paused and h.m.view().held_pause);
    h.outside(false);
    try testing.expect(!h.m.view().held_pause);
    toTui(&h);
    h.outside(false);
    _ = h.key(named(.escape), 20);
    try testing.expectEqual(Mode.game, h.m.view().mode);
    try testing.expect(!h.paused and !h.m.view().held_pause);
    toTui(&h);
    h.outside(true);
    _ = h.key(named(.escape), 30);
    try testing.expect(h.paused and h.m.view().held_pause);
}

test "p in TUI mode pauses at once a game resumed from outside" {
    var h: Harness = .init(.{ .path = .kitty });
    toTui(&h);
    h.outside(false);
    const fx = h.key(press('p'), 10);
    try testing.expect(has(fx, .{ .engine = .pause }) and h.paused and h.m.view().held_pause);
}

test "p is never a direct key in game mode" {
    var h: Harness = .init(.{ .path = .kitty });
    const fx = h.key(press('p'), 0);
    try testing.expect(!has(fx, .{ .engine = .pause }) and !h.paused);
}

test "TUI mode: . steps on presses and repeats, not releases" {
    var h: Harness = .init(.{ .path = .kitty });
    toTui(&h);
    try testing.expect(has(h.key(press('.'), 10), .{ .engine = .step }));
    const fx = h.key(kind('.', .repeat), 20);
    try testing.expect(has(fx, .{ .engine = .step }) and has(fx, .force_present));
    try testing.expectEqual(0, h.key(kind('.', .release), 30).len);
    try testing.expectEqual(0, h.key(kind('+', .repeat), 40).len);
}

test "game mode, paused: . steps, held buttons apply to the stepped frame, . never reaches the game" {
    var m = map.System.retropad.defaults();
    _ = m.bind(.{ .port = 0, .button = .a }, .{ .char = '.' });
    var h: Harness = .init(.{ .path = .kitty, .mapping = &m });
    h.outside(true);
    var fx = h.key(press('e'), 0);
    try testing.expect(h.down(.up));
    fx = h.key(press('.'), 10);
    try testing.expect(has(fx, .{ .engine = .step }) and has(fx, .force_present));
    try testing.expect(h.down(.up) and !h.down(.a));
    fx = h.key(kind('.', .repeat), 20);
    try testing.expect(has(fx, .{ .engine = .step }) and !h.down(.a));
    try testing.expectEqual(0, h.key(kind('.', .release), 30).len);
    _ = h.key(kind('e', .release), 40);
    try testing.expect(!h.down(.up));
    _ = h.key(press(' '), 50);
    _ = h.key(press('p'), 60);
    try testing.expect(!h.paused);
    fx = h.key(press('.'), 70);
    try testing.expect(!has(fx, .{ .engine = .step }) and h.down(.a));
    _ = h.key(press(' '), 80);
    _ = h.key(press('p'), 90);
    try testing.expect(h.paused);
    _ = h.key(press('.'), 100);
    try testing.expect(!h.down(.a));
    _ = h.key(kind('.', .release), 110);
    try testing.expect(!h.anyDown());
}

test "game mode, running: an unbound . does nothing" {
    var h: Harness = .init(.{ .path = .kitty });
    try testing.expectEqual(0, h.key(press('.'), 0).len);
}

test "disabled: TUI mode doesn't pause; p pauses and resumes the engine; . steps" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = .init(.{ .path = .disabled });
    try testing.expect(!h.paused);
    var fx = h.key(press('p'), 0);
    try testing.expect(has(fx, .{ .engine = .pause }) and h.paused and h.m.view().held_pause);
    try testing.expect(has(h.key(press('.'), 10), .{ .engine = .step }));
    try testing.expect(has(h.key(kind('.', .repeat), 20), .{ .engine = .step }));
    fx = h.key(press('p'), 30);
    try testing.expect(has(fx, .{ .engine = .@"resume" }) and !h.paused and !h.m.view().held_pause);
    try testing.expect(!has(h.key(press('.'), 40), .{ .engine = .step }));
}

test "losing release events holds the pause; a recheck returns to game mode still paused" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = .init(.{ .path = .kitty });
    h.out.clear();
    h.m.switchToDisabled(&h.out);
    h.apply();
    try testing.expect(h.paused and h.m.view().held_pause);
    _ = h.key(press('x'), 10);
    h.recheck = true;
    _ = h.key(press('i'), 20);
    try testing.expectEqual(Mode.game, h.m.view().mode);
    try testing.expect(h.paused);
}

fn stateFx(fx: []const Effect) ?StateCmd {
    for (fx) |e| if (e == .state) return e.state;
    return null;
}

test "state menus: Space s and Space l open them in both modes; a slot key acts and returns to the mode" {
    for ([_]Mode{ .game, .tui }) |mode| for ([_]StateDir{ .save, .load }) |dir| {
        var h: Harness = .init(.{ .path = .kitty });
        if (mode == .tui) toTui(&h);
        const was_paused = h.paused;
        _ = h.key(press(' '), 10);
        var fx = h.key(press(if (dir == .save) 's' else 'l'), 20);
        try testing.expect(has(fx, .{ .state = .read_slots }) and has(fx, .layers_changed));
        var v = h.m.view();
        try testing.expectEqual(dir, v.state_menu.?);
        try testing.expectEqual(save_items.len, v.menu.?.len);
        try testing.expect(!v.audio_menu);
        try testing.expectEqual(was_paused, h.paused);
        fx = h.key(press('3'), 30);
        try testing.expectEqual(if (dir == .save) StateCmd{ .save_slot = 3 } else StateCmd{ .load_slot = 3 }, stateFx(fx).?);
        v = h.m.view();
        try testing.expect(v.menu == null and v.state_menu == null);
        try testing.expectEqual(mode, v.mode);
        try testing.expectEqual(was_paused, h.paused);
    };
}

test "state menus: e opens the explorer; other keys do nothing and leave the menu open" {
    var h: Harness = .init(.{ .path = .kitty });
    _ = h.key(press(' '), 0);
    _ = h.key(press('l'), 1);
    for ([_]keys.Event{ press('0'), press('p'), press('q'), ctrl('3'), named(.up) }) |e|
        try testing.expectEqual(0, h.key(e, 2).len);
    try testing.expectEqual(StateDir.load, h.m.view().state_menu.?);
    try testing.expectEqual(StateCmd{ .open_explorer = .load }, stateFx(h.key(press('e'), 3)).?);
    try testing.expect(h.m.view().menu == null);
    _ = h.key(press(' '), 4);
    _ = h.key(press('s'), 5);
    try testing.expectEqual(StateCmd{ .open_explorer = .save }, stateFx(h.key(press('E'), 6)).?);
}

test "state menus: s opens the SRAM prompt that fits the menu" {
    for ([_]StateDir{ .save, .load }) |dir| {
        var h: Harness = .init(.{ .path = .kitty });
        _ = h.key(press(' '), 0);
        _ = h.key(press(if (dir == .save) 's' else 'l'), 1);
        try testing.expectEqual(StateCmd{ .open_sram = dir }, stateFx(h.key(press('s'), 2)).?);
        try testing.expect(h.m.view().menu == null);
    }
}

test "state menus: Esc and the leader back out one layer; Ctrl-C closes them for the prompt" {
    for ([_]keys.Event{ named(.escape), press(' ') }) |back| {
        var h: Harness = .init(.{ .path = .kitty });
        toTui(&h);
        _ = h.key(press(' '), 10);
        _ = h.key(press('s'), 20);
        _ = h.key(back, 30);
        const v = h.m.view();
        try testing.expect(v.menu == null and v.state_menu == null);
        try testing.expectEqual(Mode.tui, v.mode);
    }
    var h: Harness = .init(.{ .path = .kitty });
    _ = h.key(press(' '), 0);
    _ = h.key(press('l'), 1);
    _ = h.key(ctrl('c'), 2);
    const v = h.m.view();
    try testing.expect(v.menu == null and v.state_menu == null and v.box != null);
}

test "state menus: s and l are menu-only, and in every menu variant" {
    var h: Harness = .init(.{ .path = .kitty });
    toTui(&h);
    try testing.expectEqual(0, h.key(press('s'), 10).len);
    try testing.expectEqual(0, h.key(press('l'), 20).len);
    try testing.expect(h.m.view().menu == null);
    for ([_][]const MenuItem{ &menu_items, &menu_items_disabled, &menu_items_browser, &menu_items_browser_disabled }) |items| {
        try testing.expect(menuHas(items, .save_menu) and menuHas(items, .load_menu));
    }
}

test "quick keys: act at once in game and TUI mode, on presses only, and never reach the game" {
    for ([_]Mode{ .game, .tui }) |mode| {
        var h: Harness = .init(.{ .path = .kitty });
        if (mode == .tui) toTui(&h);
        _ = h.key(press('e'), 5);
        var fx = h.key(ctrl('s'), 10);
        try testing.expectEqual(StateCmd.quick_save, stateFx(fx).?);
        try testing.expectEqual(mode == .game, h.down(.up));
        fx = h.key(ctrl('l'), 20);
        try testing.expectEqual(StateCmd.quick_load, stateFx(fx).?);
        try testing.expectEqual(0, h.key(ctrlAs('s', .repeat), 30).len);
        try testing.expectEqual(0, h.key(ctrlAs('s', .release), 40).len);
        try testing.expectEqual(mode, h.m.view().mode);
    }
}

test "quick keys: configurable; a modal box or an open menu takes them" {
    var h: Harness = .init(.{ .path = .kitty, .keys = .{ .quick_save = .{ .function = 5 }, .quick_load = .{ .function = 9 } } });
    try testing.expect(stateFx(h.key(ctrl('s'), 0)) == null);
    try testing.expectEqual(StateCmd.quick_save, stateFx(h.key(named(.f5), 1)).?);
    try testing.expectEqual(StateCmd.quick_load, stateFx(h.key(named(.f9), 2)).?);
    _ = h.key(press(' '), 3);
    _ = h.key(press('r'), 4);
    try testing.expect(stateFx(h.key(named(.f5), 5)) == null);
    try testing.expect(h.m.view().box == null);
    _ = h.key(press(' '), 6);
    try testing.expect(stateFx(h.key(named(.f5), 7)) == null);
    const lv = logs.quiet();
    defer logs.restore(lv);
    var d: Harness = .init(.{ .path = .disabled });
    try testing.expectEqual(StateCmd.quick_save, stateFx(d.key(ctrl('s'), 0)).?);
}

test "another client's switch releases the keys, which act once pressed again" {
    var h: Harness = .init(.{ .path = .kitty });
    _ = h.key(press('l'), 0);
    _ = h.m.follow(.tui, false);
    try testing.expectEqual(Mode.tui, h.m.view().mode);
    try testing.expect(!h.anyDown());
    _ = h.m.follow(.game, true);
    try testing.expect(h.m.view().mode == .game and h.m.view().held_pause);
    try testing.expectEqual(0, h.key(kind('l', .repeat), 1).len);
    try testing.expectEqual(0, h.key(kind('l', .release), 2).len);
    _ = h.key(press('l'), 3);
    try testing.expect(h.down(.a));
}

test "without key releases it stays in TUI mode, whatever the session's is" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = .init(.{ .path = .disabled });
    _ = h.m.follow(.game, false);
    try testing.expectEqual(Mode.tui, h.m.view().mode);
    try testing.expect(has(h.key(press('p'), 0), .{ .engine = .pause }));

    h = .init(.{ .path = .kitty });
    h.out.clear();
    h.m.switchToDisabled(&h.out);
    try testing.expect(has(h.out.slice(), .{ .can_play = false }) and !has(h.out.slice(), .{ .engine = .pause }));
    _ = h.key(press('z'), 1);
    h.recheck = true;
    const fx = h.key(press('i'), 2);
    try testing.expect(has(fx, .{ .can_play = true }) and has(fx, .{ .set_mode = .{ .mode = .game } }));
}

test "the prompt before ending a session that others show: only Enter ends it" {
    var h: Harness = .init(.{ .path = .kitty });
    for ([_]struct { keys.Event, bool }{ .{ named(.escape), false }, .{ press('x'), false }, .{ named(.enter), true } }) |c| {
        h.out.clear();
        h.m.askEndForAll(2, &h.out);
        const box = h.m.view().box.?;
        try testing.expectEqualStrings("2 other clients show this session. End it for everyone?", box.lines[0]);
        try testing.expect(box.modal);
        try testing.expectEqual(c[1], has(h.key(c[0], 0), .end_for_all));
        try testing.expect(h.m.view().box == null and h.m.view().mode == .game);
    }
    h.m.askEndForAll(1, &h.out);
    try testing.expectEqualStrings("1 other client shows this session. End it for everyone?", h.m.view().box.?.lines[0]);
    _ = h.key(ctrl('c'), 1);
    try testing.expectEqualStrings(common.ctrl_c_text[0], h.m.view().box.?.lines[0]);
}

test "a held notice stays until it is taken away" {
    var h: Harness = .init(.{ .path = .kitty });
    h.m.holdNotice(.info, "Saving…");
    try testing.expectEqual(null, h.m.nextDeadline());
    _ = h.tickAt(1000 * std.time.ms_per_s);
    try testing.expectEqualStrings("Saving…", h.m.view().notice.?);
    h.m.dropNotice();
    try testing.expectEqual(null, h.m.view().notice);
}

test "watching: no game mode, no key for the core, and only what applies in the menu" {
    var h: Harness = .init(.{ .path = .kitty });
    h.m.watch();
    _ = h.m.follow(.game, true);
    for ([_]keys.Event{ press('l'), press('i'), named(.enter), named(.escape), ctrl(']'), ctrl('s'), ctrl('l') }) |e| try testing.expectEqual(0, h.key(e, 0).len);
    try testing.expect(h.m.view().watching and !h.m.view().held_pause);
    try testing.expect(has(h.key(press('p'), 1), .{ .engine = .pause }));
    try testing.expect(has(h.key(press('p'), 2), .{ .engine = .@"resume" }));
    _ = h.key(press(' '), 3);
    try testing.expect(!h.paused);
    for (h.m.view().menu.?) |item| try testing.expect(item.action != .game and item.action != .controls and item.action != .save_menu and item.action != .reset);
    _ = h.key(press('q'), 4);
    try testing.expectEqual(session_items.len, h.m.view().menu.?.len);
    try testing.expect(has(h.key(press('x'), 5), .end_session));
    _ = h.key(press(' '), 6);
    _ = h.key(press('q'), 7);
    try testing.expect(has(h.key(press('d'), 8), .detach));
}

test "the empty screen: only what needs no game, and Ctrl-C twice" {
    var h: Harness = .init(.{ .path = .kitty, .browser = true });
    h.m.holdNotice(.info, "Saving…");
    h.m.endSession();
    try testing.expectEqual(null, h.m.view().notice);
    try testing.expect(h.m.view().empty and h.m.view().mode == .tui);
    for ([_]keys.Event{ press('l'), press('i'), press('p'), press('.'), press('d'), press('e'), press('+'), press('0'), press('c'), named(.enter), named(.escape), ctrl(']'), ctrl('s'), ctrl('l'), kind('.', .repeat) }) |e| try testing.expectEqual(0, h.key(e, 0).len);
    try testing.expect(has(h.key(press('o'), 1), .open_browser));
    _ = h.key(press(' '), 2);
    try testing.expectEqual(empty_items.len, h.m.view().menu.?.len);
    try testing.expect(has(h.key(press('c'), 3), .open_controls));
    _ = h.key(press('?'), 4);
    try testing.expect(h.m.view().help and h.m.view().menu == null);
    _ = h.key(press('e'), 5);
    try testing.expect(!h.m.view().help);
    _ = h.key(press('?'), 6);
    _ = h.key(ctrl('c'), 7);
    try testing.expect(!h.m.view().help and h.m.view().box != null);
    try testing.expect(hasQuit(h.key(ctrl('c'), 8)));
    _ = h.key(press(' '), 9);
    _ = h.key(press('q'), 10);
    try testing.expectEqual(quit_items.len, h.m.view().menu.?.len);
    try testing.expect(has(h.key(press('s'), 11), .open_sessions));
    _ = h.key(press(' '), 12);
    _ = h.key(press('q'), 13);
    try testing.expect(hasQuit(h.key(press('q'), 14)));

    var none: Harness = .init(.{ .path = .kitty });
    none.m.endSession();
    try testing.expectEqual(0, none.key(press('o'), 0).len);
    _ = none.key(press(' '), 1);
    try testing.expect(!menuHas(none.m.view().menu.?, .browser) and menuHas(none.m.view().menu.?, .command));
    try testing.expectEqual(0, none.key(press('o'), 2).len);
}

test "the empty screen follows what the terminal says about its keyboard, without a box or a mode" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = .init(.{ .path = .kitty });
    h.m.endSession();
    h.m.switchToDisabled(&h.out);
    try testing.expect(h.m.view().box == null and h.m.view().flag == .game_disabled);
    h.m.beginSession();
    try testing.expect(h.m.view().mode == .tui and !h.m.view().empty);
    h.m.rechecking = true;
    h.m.endSession();
    h.out.clear();
    h.m.recheckDone(true, 0, &h.out);
    try testing.expect(!Effects.hasTag(h.out.slice(), .set_mode));
    h.m.beginSession();
    try testing.expectEqual(Mode.game, h.m.view().mode);
}

test "a ROM that is running already: attach, start another, or cancel, also with Ctrl-C" {
    var h: Harness = .init(.{ .path = .kitty });
    h.m.endSession();
    for ([_]struct { keys.Event, common.Running }{
        .{ press('a'), .attach },
        .{ named(.enter), .attach },
        .{ press('s'), .another },
        .{ press('x'), .cancel },
        .{ named(.escape), .cancel },
        .{ ctrl('c'), .cancel },
    }) |c| {
        h.out.clear();
        h.m.askRunning("mario", 1, &h.out);
        try testing.expect(h.m.asksRunning());
        try testing.expectEqualStrings("mario is already running", h.m.view().box.?.lines[0]);
        try testing.expect(has(h.key(c[0], 0), .{ .running = c[1] }));
        try testing.expect(!h.m.asksRunning() and h.m.view().box == null);
    }
    h.m.askRunning("mario", 2, &h.out);
    try testing.expectEqualStrings("mario is already running in 2 sessions", h.m.view().box.?.lines[0]);
    try testing.expectEqualStrings("a  choose one to attach to", h.m.view().box.?.lines[1]);
}

test "the prompt: ':' in TUI mode, watching and on the empty screen, and in every menu; in game mode ':' is the game's" {
    var h: Harness = .init(.{ .path = .kitty });
    const typed: keys.Event = .{ .key = .{ .char = ';' }, .shifted = ':', .mods = .{ .shift = true } };
    _ = h.key(press('l'), 0);
    try testing.expect(!has(h.key(press(':'), 1), .open_palette) and !has(h.key(typed, 2), .open_palette));
    var fx = h.key(press(' '), 3);
    try testing.expect(!h.anyDown());
    fx = h.key(typed, 4);
    try testing.expect(has(fx, .open_palette) and !Effects.hasTag(fx, .set_mode) and !Effects.hasTag(fx, .engine));
    try testing.expect(h.m.view().menu == null and h.m.view().mode == .game and !h.paused);
    toTui(&h);
    for ([_]keys.Event{ typed, press(':') }) |e| try testing.expect(has(h.key(e, 5), .open_palette));
    try testing.expectEqual(0, h.key(kind(':', .repeat), 6).len);
    try testing.expect(h.m.view().mode == .tui and h.paused);
    _ = h.key(ctrl('c'), 7);
    _ = h.key(press(':'), 8);
    try testing.expect(!hasQuit(h.key(ctrl('c'), 9)));
    _ = h.tickAt(60_000);

    h.m.watch();
    try testing.expect(has(h.key(press(':'), 60_001), .open_palette));
    h.m.endSession();
    try testing.expect(has(h.key(press(':'), 60_002), .open_palette));
    const legacy: Harness = .init(.{ .path = .legacy });
    h = legacy;
    try testing.expect(!has(h.key(press(':'), 0), .open_palette));
    _ = h.key(press(' '), 1);
    try testing.expect(has(h.key(press(':'), 2), .open_palette));
    for ([_][]const MenuItem{ &menu_items, &menu_items_disabled, &menu_items_browser, &menu_items_browser_disabled, &menu_items_watching, &empty_items }) |items|
        try testing.expect(menuHas(items, .command));
}

test "gamepad: a key and a gamepad on one button, released in either order" {
    for ([_]bool{ true, false }) |key_first| {
        var h: Harness = .init(.{ .path = .kitty });
        try testing.expect(h.pad(0, .south, .pressed, 0)[0] == .hold);
        try testing.expect(h.down(.b));
        try testing.expectEqual(0, h.key(press('k'), 1).len);
        _ = if (key_first) h.key(kind('k', .release), 2) else h.pad(0, .south, .released, 2);
        try testing.expect(h.down(.b));
        _ = if (key_first) h.pad(0, .south, .released, 3) else h.key(kind('k', .release), 3);
        try testing.expect(!h.anyDown());
    }
}

test "gamepad: two controllers, one without a number, and one that disconnects" {
    const m = map.System.snes.defaults();
    var h: Harness = .init(.{ .path = .kitty, .mapping = &m });
    _ = h.pad(0, .south, .pressed, 0);
    _ = h.pad(1, .south, .pressed, 1);
    _ = h.pad(1, .lstick_left, .pressed, 2);
    try testing.expect(h.downAt(0, .b) and h.downAt(1, .b) and h.downAt(1, .left));
    try testing.expectEqual(0, h.pad(null, .east, .pressed, 3).len);
    try testing.expectEqual(0, h.pad(2, .east, .pressed, 4).len);
    h.out.clear();
    h.m.padGone(1, false, &h.out);
    try testing.expectEqual(1, h.out.len);
    try testing.expect(h.downAt(0, .b) and !h.downAt(1, .b) and !h.downAt(1, .left));
}

test "gamepad: the fixed hold of keys and a gamepad's real one, side by side" {
    var h: Harness = .init(.{ .path = .legacy });
    _ = h.pad(0, .south, .pressed, 0);
    _ = h.key(press('l'), 0);
    try testing.expect(h.down(.a) and h.down(.b));
    _ = h.tickAt(5000);
    try testing.expect(!h.down(.a) and h.down(.b));
}

test "gamepad: an input held through a mode switch, a menu or a box acts only once pressed again" {
    const Away = struct { away: keys.Event, back: keys.Event };
    for ([_]Away{
        .{ .away = named(.escape), .back = named(.enter) },
        .{ .away = press(' '), .back = named(.escape) },
    }) |c| {
        var h: Harness = .init(.{ .path = .kitty });
        _ = h.pad(0, .south, .pressed, 0);
        _ = h.key(c.away, 1);
        try testing.expect(!h.anyDown());
        _ = h.pad(0, .east, .pressed, 2);
        try testing.expect(!h.anyDown());
        _ = h.key(c.back, 3);
        try testing.expectEqual(Mode.game, h.m.view().mode);
        try testing.expect(!h.anyDown());
        _ = h.pad(0, .south, .already_held, 4);
        try testing.expect(!h.anyDown());
        _ = h.pad(0, .south, .released, 5);
        _ = h.pad(0, .south, .pressed, 6);
        try testing.expect(h.down(.b));
    }
}

test "gamepad: with focus only, unless background input is accepted" {
    var g: map.Global = .{};
    _ = g.bind(.mute, .r3);
    for ([_]bool{ false, true }) |background| {
        var h: Harness = .init(.{ .path = .kitty, .global = &g, .background_pads = background });
        _ = h.pad(0, .south, .pressed, 0);
        _ = h.key(press('l'), 1);
        try testing.expect(h.down(.b) and h.down(.a));
        _ = h.in(.{ .focus = false }, 2);
        try testing.expect(!h.down(.a));
        try testing.expectEqual(background, h.down(.b));
        _ = h.pad(0, .north, .pressed, 3);
        try testing.expectEqual(background, h.down(.x));
        try testing.expectEqual(background, has(h.pad(0, .r3, .pressed, 4), .{ .audio = .toggle_mute }));
        _ = h.in(.{ .focus = true }, 5);
        try testing.expectEqual(background, h.down(.x));
        _ = h.pad(0, .west, .pressed, 6);
        try testing.expect(h.down(.y));
    }
}

test "a key that reports no release controls remoo, but never presses a button; a bound one says why" {
    var h: Harness = .init(.{ .path = .kitty });
    const typed = struct {
        fn key(k: keys.Key) keys.Event {
            return .{ .key = k, .no_release = true };
        }
    };
    const a: keys.Key = .{ .char = 'l' };
    try testing.expectEqualSlices(Effect, &.{ .no_releases, .layers_changed }, h.key(typed.key(a), 0));
    try testing.expect(!h.anyDown());
    try testing.expectEqual(common.Flag.no_game_keys, h.m.view().flag);
    try testing.expectEqual(null, h.m.view().notice);
    try testing.expectEqual(0, h.key(typed.key(a), 0).len);
    _ = h.key(.{ .key = a }, 1);
    try testing.expect(h.down(.a));
    _ = h.key(typed.key(a), 2);
    try testing.expect(h.down(.a));
    try testing.expectEqual(common.Flag.no_game_keys, h.m.view().flag);
    _ = h.key(.{ .key = a, .kind = .release }, 3);
    try testing.expect(!h.anyDown());
    try testing.expectEqual(common.Flag.none, h.m.view().flag);

    try testing.expectEqual(Effect{ .engine = .faster }, h.key(typed.key(.{ .char = '+' }), 9000)[0]);
    _ = h.key(typed.key(.{ .char = ' ' }), 9001);
    try testing.expect(h.m.view().menu != null);
    _ = h.key(typed.key(.{ .named = .escape }), 9002);
    try testing.expect(h.m.view().menu == null);
    _ = h.key(typed.key(.{ .named = .escape }), 9003);
    try testing.expectEqual(Mode.tui, h.m.mode);
    _ = h.key(typed.key(.{ .char = 'i' }), 9004);
    try testing.expectEqual(Mode.game, h.m.mode);
    try testing.expectEqual(common.Flag.none, h.m.view().flag);
}

test "gamepad only: a game starts in game mode, where keys press nothing but still control remoo" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = .init(.{ .path = .disabled });
    h.m.endSession();
    try testing.expectEqual(Flag.game_disabled, h.m.view().flag);
    _ = h.connect(.game, true);
    try testing.expect(h.m.view().mode == .tui and h.m.view().flag == .gamepad_only and h.m.hasControls());
    h.m.beginSession();
    try testing.expect(h.m.view().mode == .game and h.m.view().flag == .gamepad_only);
    for ("esdfljk") |c| try testing.expectEqual(0, h.key(press(c), 0).len);
    _ = h.pad(0, .south, .pressed, 1);
    try testing.expect(h.down(.b));
    try testing.expect(has(h.key(press('+'), 2), .{ .engine = .faster }));
    try testing.expectEqual(StateCmd.quick_save, stateFx(h.key(ctrl('s'), 3)).?);
    try testing.expect(h.down(.b));
    _ = h.key(press(' '), 4);
    try testing.expect(h.m.view().menu != null and !h.anyDown());
    try testing.expect(!menuHas(h.m.view().menu.?, .game));
    _ = h.key(press(' '), 5);
    const fx = h.key(ctrl(']'), 6);
    try testing.expect(has(fx, .{ .set_mode = .{ .mode = .tui } }));
    try testing.expect(h.m.view().mode == .tui and h.m.view().flag == .gamepad_only);
    _ = h.key(press(' '), 7);
    try testing.expect(menuHas(h.m.view().menu.?, .game));
    _ = h.key(press(' '), 8);
    try testing.expect(has(h.key(press('p'), 9), .{ .set_mode = .{ .mode = .tui, .stay_paused = true } }));
}

test "gamepad only: one found at the start takes the session's mode, a later one waits for the player" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    for ([_]Mode{ .game, .tui }) |session| for ([_]bool{ true, false }) |starts| {
        var h: Harness = .init(.{ .path = .disabled });
        h.m.beginSession();
        _ = h.m.follow(session, false);
        h.paused = session == .tui;
        errdefer std.debug.print("session: {t}, starts: {}\n", .{ session, starts });
        const fx = h.connect(session, starts);
        try testing.expect(has(fx, .{ .can_play = true }) and !Effects.hasTag(fx, .set_mode));
        try testing.expectEqual(if (starts) session else .tui, h.m.view().mode);
        try testing.expectEqual(Flag.gamepad_only, h.m.view().flag);
        _ = h.m.follow(session, false);
        try testing.expectEqual(if (starts) session else .tui, h.m.view().mode);
        if (h.m.view().mode == .game) continue;
        try testing.expect(has(h.key(press('p'), 0), if (session == .tui) .{ .set_mode = .{ .mode = .tui, .stay_paused = true } } else .{ .engine = .pause }));
        try testing.expect(has(h.key(press('i'), 1), .{ .set_mode = .{ .mode = .game } }));
        try testing.expectEqual(Mode.game, h.m.view().mode);
        _ = h.m.follow(.tui, false);
        try testing.expectEqual(Mode.tui, h.m.view().mode);
        _ = h.m.follow(.game, false);
        try testing.expectEqual(Mode.game, h.m.view().mode);
    };
}

test "gamepad only: entering game mode asks for the keyboard protocol, and says nothing if it isn't there" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    for ([_]bool{ false, true }) |active| {
        var h: Harness = .init(.{ .path = .disabled });
        h.recheck = null;
        h.m.beginSession();
        _ = h.connect(.game, false);
        const fx = h.key(named(.enter), 0);
        try testing.expect(has(fx, .recheck_keyboard) and has(fx, .{ .set_mode = .{ .mode = .game } }));
        _ = h.pad(0, .south, .pressed, 1);
        h.out.clear();
        h.m.recheckDone(active, 2 * ms, &h.out);
        try testing.expect(!Effects.hasTag(h.out.slice(), .can_play) and !Effects.hasTag(h.out.slice(), .set_mode));
        try testing.expect(h.m.view().box == null and h.m.view().mode == .game and h.down(.b));
        try testing.expectEqual(if (active) Flag.none else .gamepad_only, h.m.view().flag);
        _ = h.key(press('l'), 3);
        try testing.expectEqual(active, h.down(.a));
    }
}

test "gamepad only: an answer that comes after leaving game mode doesn't go back to it" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = .init(.{ .path = .disabled });
    h.recheck = null;
    h.m.beginSession();
    _ = h.connect(.game, false);
    _ = h.key(press('i'), 0);
    _ = h.key(ctrl(']'), 1);
    h.out.clear();
    h.m.recheckDone(true, 2 * ms, &h.out);
    try testing.expect(h.m.view().mode == .tui and h.m.view().flag == .none);
}

test "gamepad only: without its gamepad game mode goes on until it is left; p still resumes, and one that reconnects plays" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    for ([_]bool{ false, true }) |by_other| {
        var h: Harness = .init(.{ .path = .disabled });
        h.m.beginSession();
        _ = h.connect(.game, true);
        _ = h.pad(0, .south, .pressed, 0);
        _ = h.disconnect(true);
        try testing.expect(!h.anyDown() and h.m.hasControls());
        _ = h.disconnect(false);
        try testing.expect(h.m.view().mode == .game and h.m.view().flag == .gamepad_only);
        _ = h.m.follow(.game, false);
        try testing.expectEqual(Mode.game, h.m.view().mode);
        try testing.expectEqual(0, h.connect(.game, false).len);
        _ = h.pad(0, .south, .pressed, 1);
        try testing.expect(h.down(.b));
        _ = h.disconnect(false);

        if (by_other) {
            _ = h.m.follow(.tui, false);
            h.paused = true;
        } else _ = h.key(ctrl(']'), 2);
        try testing.expect(h.paused);
        try testing.expect(h.m.view().mode == .tui and h.m.view().flag == .game_disabled);
        try testing.expect(has(h.key(press('p'), 3), .{ .engine = .@"resume" }));
        _ = h.key(press('i'), 4);
        try testing.expect(h.m.view().mode == .tui and h.m.view().box != null);
        _ = h.connect(.tui, false);
        try testing.expectEqual(Mode.tui, h.m.view().mode);
        _ = h.key(press('i'), 5);
        try testing.expectEqual(Mode.game, h.m.view().mode);
    }
}

test "gamepad only: the last gamepad gone in TUI mode, where a paused game resumes with p" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = .init(.{ .path = .disabled });
    h.m.beginSession();
    _ = h.connect(.game, true);
    _ = h.key(ctrl(']'), 0);
    try testing.expect(has(h.disconnect(false), .layers_changed));
    try testing.expectEqual(Flag.game_disabled, h.m.view().flag);
    try testing.expect(has(h.key(press('p'), 1), .{ .engine = .@"resume" }));
}

test "gamepad only: never in a watch-only session; with key releases a gamepad changes no mode" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = .init(.{ .path = .disabled });
    h.m.beginSession();
    h.m.watch();
    _ = h.connect(.game, true);
    _ = h.key(press('i'), 0);
    try testing.expect(h.m.view().mode == .tui and h.m.view().flag == .none);
    _ = h.disconnect(false);

    h = .init(.{ .path = .kitty });
    _ = h.key(named(.escape), 0);
    for ([_]bool{ true, false }) |starts| {
        try testing.expectEqual(0, h.connect(.game, starts).len);
        try testing.expectEqual(0, h.disconnect(false).len);
        try testing.expect(h.m.view().mode == .tui and h.m.view().flag == .none);
    }
    try testing.expect(has(h.key(press('p'), 1), .{ .set_mode = .{ .mode = .tui, .stay_paused = true } }));
}

test "gamepad only: key releases that stop coming leave the gamepad playing, and are reported" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = .init(.{ .path = .kitty });
    _ = h.connect(.game, true);
    _ = h.pad(0, .south, .pressed, 0);
    _ = h.key(press('l'), 1);
    try testing.expect(h.down(.a) and h.down(.b));
    h.out.clear();
    h.m.switchToDisabled(&h.out);
    try testing.expect(has(h.out.slice(), .releases_lost));
    h.apply();
    try testing.expect(!h.down(.a) and h.down(.b) and !h.paused);
    const v = h.m.view();
    try testing.expect(v.mode == .game and v.flag == .gamepad_only and v.box == null);
}

const every_function: map.Global = blk: {
    var g: map.Global = .{};
    const inputs = [_]Input{ .guide, .l3, .r3, .l2, .r2, .touchpad, .misc, .paddle1, .paddle2, .rstick_up, .rstick_down };
    for (std.enums.values(map.Function), inputs) |f, i| g.pad.set(f, i);
    break :blk g;
};

fn effectOf(f: map.Function, paused: bool) ?Effect {
    return switch (f) {
        .mode => null,
        .pause => .{ .engine = if (paused) .@"resume" else .pause },
        .step => if (paused) .{ .engine = .step } else null,
        .faster => .{ .engine = .faster },
        .slower => .{ .engine = .slower },
        .normal_speed => .{ .engine = .reset_speed },
        .quick_save => .{ .state = .quick_save },
        .quick_load => .{ .state = .quick_load },
        .mute => .{ .audio = .toggle_mute },
        .volume_up => .{ .audio = .volume_up },
        .volume_down => .{ .audio = .volume_down },
    };
}

test "gamepad functions: each once per press in game mode, running and paused" {
    for (std.enums.values(map.Function)) |f| for ([_]bool{ false, true }) |paused| {
        var h: Harness = .init(.{ .path = .kitty, .global = &every_function });
        h.outside(paused);
        const i = every_function.pad.get(f).?;
        const fx = h.pad(0, i, .pressed, 0);
        errdefer std.debug.print("{t}, paused: {}\n", .{ f, paused });
        if (effectOf(f, paused)) |want| try testing.expect(has(fx, want));
        if (f == .mode) try testing.expect(h.m.view().mode == .tui) else try testing.expect(h.m.view().mode == .game);
        if (f == .step and !paused) try testing.expectEqual(0, fx.len);
        try testing.expect(!h.anyDown());
        try testing.expectEqual(0, h.pad(0, i, .already_held, 1).len);
        try testing.expectEqual(0, h.pad(0, i, .released, 2).len);
    };
}

test "gamepad functions: in TUI mode, where p holds the pause and mode goes back to the game" {
    for (std.enums.values(map.Function)) |f| {
        var h: Harness = .init(.{ .path = .kitty, .global = &every_function });
        _ = h.key(named(.escape), 0);
        try testing.expect(h.paused);
        const fx = h.tap(every_function.pad.get(f).?, 1);
        errdefer std.debug.print("{t}\n", .{f});
        switch (f) {
            .mode => try testing.expectEqual(Mode.game, h.m.view().mode),
            .pause => try testing.expect(h.m.view().held_pause and has(fx, .{ .set_mode = .{ .mode = .tui, .stay_paused = true } })),
            else => try testing.expect(has(fx, effectOf(f, true).?)),
        }
    }
}

test "gamepad functions: watching and on the empty screen, only what the keys do there" {
    for (std.enums.values(map.Function)) |f| for ([_]bool{ false, true }) |empty| {
        var h: Harness = .init(.{ .path = .kitty, .global = &every_function });
        if (empty) h.m.endSession() else h.m.watch();
        h.paused = true;
        const fx = h.tap(every_function.pad.get(f).?, 0);
        const works = !empty and switch (f) {
            .mode, .quick_save, .quick_load => false,
            else => true,
        };
        errdefer std.debug.print("{t}, empty: {}\n", .{ f, empty });
        if (works) try testing.expect(has(fx, effectOf(f, true).?)) else try testing.expectEqual(0, fx.len);
        try testing.expectEqual(Mode.tui, h.m.view().mode);
        _ = h.pad(0, .south, .pressed, 1);
        try testing.expect(!h.anyDown());
    };
}

test "gamepad functions: none in a menu or a box; the menu stays as it is" {
    for ([_][]const u8{ " ", " a", " r" }) |typed| for (std.enums.values(map.Function)) |f| {
        var h: Harness = .init(.{ .path = .kitty, .global = &every_function });
        for (typed) |c| _ = h.key(press(c), 0);
        const before = h.m.view();
        try testing.expect(before.menu != null or before.box != null);
        try testing.expectEqual(0, h.tap(every_function.pad.get(f).?, 1).len);
        try testing.expectEqual(before.menu == null, h.m.view().menu == null);
        try testing.expectEqual(before.box == null, h.m.view().box == null);
    };
}

test "gamepad functions win over game buttons; the left stick doesn't trigger them" {
    var g: map.Global = .{};
    _ = g.bind(.mute, .south);
    _ = g.bind(.pause, .dpup);
    var h: Harness = .init(.{ .path = .kitty, .global = &g });
    try testing.expect(has(h.tap(.south, 0), .{ .audio = .toggle_mute }));
    try testing.expect(!h.anyDown());
    try testing.expect(!has(h.tap(.lstick_up, 1), .{ .engine = .pause }));
    try testing.expect(h.down(.up));
}

test "gamepad functions: step and volume repeat while held, the others don't" {
    for (std.enums.values(map.Function)) |f| {
        if (f == .mode) continue;
        var h: Harness = .init(.{ .path = .kitty, .global = &every_function });
        h.outside(true);
        const i = every_function.pad.get(f).?;
        _ = h.pad(0, i, .pressed, 0);
        errdefer std.debug.print("{t}\n", .{f});
        try testing.expectEqual(0, h.tickAt(399).len);
        const repeats = f == .step or f == .volume_up or f == .volume_down;
        try testing.expectEqual(@as(?i96, if (repeats) 400 * ms else null), h.m.nextDeadline());
        for ([_]i96{ 400, 480, 560 }) |t| {
            const fx = h.tickAt(t);
            if (repeats) try testing.expect(has(fx, effectOf(f, true).?)) else try testing.expectEqual(0, fx.len);
        }
        _ = h.pad(0, i, .released, 600);
        try testing.expectEqual(null, h.m.nextDeadline());
        try testing.expectEqual(0, h.tickAt(2000).len);
    }
}

test "gamepad functions: a menu, a mode switch, losing focus and disconnecting end a repeat" {
    const volume_up = every_function.pad.get(.volume_up).?;
    for (0..4) |n| {
        var h: Harness = .init(.{ .path = .kitty, .global = &every_function });
        _ = h.pad(null, volume_up, .pressed, 0);
        switch (n) {
            0 => _ = h.key(press(' '), 1),
            1 => _ = h.key(named(.escape), 1),
            2 => _ = h.in(.{ .focus = false }, 1),
            else => h.m.padGone(null, false, &h.out),
        }
        try testing.expect(!has(h.tickAt(1000), .{ .audio = .volume_up }));
    }
}

test "the keys the controls screen shows for Global's functions do the same" {
    const config: keyname.Reserved = .{};
    for (std.enums.values(map.Function)) |f| {
        var h: Harness = .init(.{ .path = .kitty });
        errdefer std.debug.print("{t}\n", .{f});
        if (f == .step) h.paused = true;
        const wanted = effectOf(f, h.paused);
        var fx: []const Effect = &.{};
        switch (ControlsScreen.functionKeys(f, config)) {
            .after_leader => |chars| {
                _ = h.key(leader.event(config.leader), 0);
                for (chars) |c| fx = h.key(press(c), 1);
            },
            .direct => |c| fx = h.key(press(c), 1),
            .escape => fx = h.key(named(.escape), 1),
            .reserved => |k| fx = h.key(leader.event(k), 1),
        }
        if (wanted) |want| try testing.expect(has(fx, want)) else try testing.expectEqual(Mode.tui, h.m.view().mode);
    }
}
