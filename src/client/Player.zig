const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const pick = @import("../control/pick.zig");
const proto = @import("../control/proto.zig");
const registry = @import("../control/registry.zig");
const keys = @import("../term/keys.zig");
const map = @import("../controls/map.zig");
const ControlsHost = @import("../controls/Host.zig");
const Sync = @import("../control/Sync.zig");
const SameSaves = @import("../control/SameSaves.zig");
const States = @import("../saves/States.zig");
const text = @import("../term/text.zig");
const time = @import("../time.zig");
const dirs = @import("../fs/dirs.zig");
const fs_path = @import("../fs/path.zig");
const common = @import("../ui/common.zig");
const Modes = @import("../play/Modes.zig");
const scale = @import("../render/scale.zig");
const Input = @import("../gamepad/input.zig").Input;
const Reader = @import("../gamepad/Reader.zig");
const Commands = @import("Commands.zig");
const Completer = @import("Completer.zig");
const Link = @import("Link.zig");
const Messages = @import("Messages.zig");
const Palette = @import("Palette.zig");
const Panels = @import("Panels.zig");
const Remote = @import("Remote.zig");

const log = std.log.scoped(.play);
const os = @import("builtin").os.tag;

const Player = @This();

pub const Leave = enum { quit, end, end_for_all, detach };

pub const Outcome = struct {
    leave: ?Leave = null,
    recheck_keyboard: bool = false,
    toggle_stats: bool = false,
    force_present: bool = false,
    redraw: bool = false,
    audio: ?Modes.AudioCmd = null,
    look: ?scale.Change = null,
    running: ?common.Running = null,
};

const max_notice = 512;
const max_early = 512;
const catch_up_ns = std.time.ns_per_s;

const Asked = struct { ticket: Link.Ticket, paused: bool };
const CatchingUp = struct { ticket: Link.Ticket, again: bool, until: i96 };

modes: Modes,
fx: Modes.Effects = .{},
panels: *Panels,
palette: Palette,
commands: Commands,
completer: Completer,
sync: Sync,
early: [max_early]keys.Input = undefined,
early_len: usize = 0,
key_pressed: bool = false,
paused_before: bool = false,
asked: ?Asked = null,
catching_up: ?CatchingUp = null,
answered: ?bool = null,
passed_over: bool = false,
panel_elsewhere: ?bool = null,
slots: [9]States.Slot = @splat(.empty),
shown: [max_notice]u8 = undefined,
flashed: u64 = 0,
redraw: bool = false,

pub fn init(modes: Modes.Config, panels: *Panels, commands: Commands, sync: Sync, env: ?dirs.Env) Player {
    const palette: Palette.Config = .{
        .leader = modes.keys.leader,
        .home = if (env) |e| dirs.homeDir(os, e) else null,
        .os = os,
    };
    const runner = &commands.runner;
    var config = modes;
    config.global = panels.controls.global();
    return .{
        .modes = .init(config),
        .panels = panels,
        .palette = .init(panels.gpa, palette),
        .commands = commands,
        .completer = .init(.init(runner.thread_safe_gpa, runner.io, runner.env), palette.home, os),
        .sync = sync,
    };
}

pub fn deinit(p: *Player) void {
    p.commands.deinit();
    p.completer.deinit();
    p.palette.deinit();
    p.sync.deinit();
}

pub fn begin(p: *Player) void {
    if (!p.palette.running) p.early_len = 0;
    p.key_pressed = false;
    p.forget();
    p.modes.beginSession();
}

pub fn end(p: *Player) void {
    p.forget();
    p.modes.endSession();
}

fn forget(p: *Player) void {
    p.paused_before = false;
    p.asked = null;
    p.catching_up = null;
    p.answered = null;
    p.passed_over = false;
    p.panel_elsewhere = null;
    p.slots = @splat(.empty);
    p.panels.sessionChanged();
}

pub fn take(p: *Player, r: *Remote, event: Remote.Event, now: i96) Allocator.Error!void {
    switch (event) {
        .ready => {
            const system = systemOf(r);
            p.modes.config.mapping = p.panels.controls.mapping(system);
            p.modes.config.game_name = Io.Dir.path.stem(r.session.rom);
            p.panels.messages_view.game = p.modes.config.game_name;
            p.panels.dirty = true;
            log.info("controls: {t}", .{system});
            if (r.watchOnly()) p.modes.watch();
            if (!r.joined) _ = p.follow(r, null);
        },
        .status => {
            p.answered = null;
            if (p.asked == null) try p.tell(p.follow(r, null), now) else p.passed_over = true;
        },
        .reply => |reply| {
            if (reply.cmd == .list_states) p.takeSlots(reply.result);
            if (p.catching_up) |c| if (c.ticket == reply.ticket) {
                p.catching_up = null;
                if (c.again) try p.catchUp(r, false, now);
            };
            _ = try p.afterPanel(r, try p.panels.take(r, reply), now);
            const asked = p.asked orelse return;
            if (reply.ticket != asked.ticket) return;
            p.asked = null;
            defer p.passed_over = false;
            var mode: ?proto.Mode = null;
            if (reply.result == .ok) switch (reply.result.ok) {
                .set_mode => |d| {
                    p.answered = d.paused;
                    mode = d.mode;
                },
                .panel => |d| p.answered = d.paused,
                else => p.answered = asked.paused,
            };
            if (mode == null and !p.passed_over and reply.result == .ok) return;
            const news = p.follow(r, mode);
            if (reply.result == .ok) try p.tell(news, now);
        },
        else => {},
    }
}

pub fn systemOf(r: *const Remote) map.System {
    return .named(r.session.system);
}

fn takeSlots(p: *Player, result: Link.Reply.Result) void {
    p.slots = @splat(.empty);
    const list = switch (result) {
        .ok => |ok| ok.list_states,
        .failed => return,
    };
    for (list.slots) |s| if (s.slot == .n and s.slot.n >= 1 and s.slot.n <= p.slots.len) {
        p.slots[s.slot.n - 1] = if (s.time) |t| .{ .saved = t } else .unreadable;
    };
}

pub fn say(p: *Player, kind: common.Kind, comptime fmt: []const u8, args: anytype, now: i96) Allocator.Error!void {
    try p.panels.messages.say(kind, fmt, args);
    p.flashNew(now);
}

pub fn relay(p: *Player, st: *const proto.Status, now: i96) Allocator.Error!void {
    const said = st.notice orelse return;
    try p.say(st.kind(), "{s}", .{said}, now);
}

pub fn sayAndHold(p: *Player, kind: common.Kind, said: []const u8, now: i96) Allocator.Error!void {
    try p.say(kind, "{s}", .{said}, now);
    p.modes.holdNotice(kind.level(), p.keepShown(said));
}

fn flashNew(p: *Player, now: i96) void {
    const m = &p.panels.messages;
    if (p.flashed == m.said) return;
    var new = m.after(p.flashed);
    p.flashed = m.said;
    while (new.next()) |e| {
        if (e.kind.? == .news and p.modes.showsProblem()) continue;
        p.flash(e.kind.?.level(), e.head, now);
    }
}

fn flash(p: *Player, level: common.Level, said: []const u8, now: i96) void {
    if (p.modes.holdsNotice()) return;
    p.modes.showNotice(level, p.keepShown(said), now);
}

fn keepShown(p: *Player, said: []const u8) []const u8 {
    const cut = text.utf8Cut(said, p.shown.len);
    @memcpy(p.shown[0..cut.len], cut);
    p.panels.dirty = true;
    p.redraw = true;
    return p.shown[0..cut.len];
}

const News = enum { none, game_mode, tui_mode, panel };

fn tell(p: *Player, news: News, now: i96) Allocator.Error!void {
    const said = switch (news) {
        .none => return,
        .game_mode => "Other client: game mode",
        .tui_mode => "Other client: TUI mode",
        .panel => "Other client: panel open",
    };
    try p.say(.news, "{s}", .{said}, now);
}

fn follow(p: *Player, r: *const Remote, newer: ?proto.Mode) News {
    const st = r.status orelse return .none;
    const first = p.panel_elsewhere == null;
    const opened = st.panel_elsewhere and p.panel_elsewhere == false;
    p.panel_elsewhere = st.panel_elsewhere;
    const held = if (newer != null and !p.passed_over) p.modes.held_pause else st.paused_by == .pause;
    const switched = p.modes.follow(newer orelse st.mode orelse p.modes.mode, held);
    if (first) return .none;
    if (switched) return if (p.modes.mode == .game) .game_mode else .tui_mode;
    return if (opened) .panel else .none;
}

pub fn paused(p: *const Player, r: ?*const Remote) bool {
    if (p.asked) |a| return a.paused;
    if (p.answered) |was| return was;
    return if (r) |x| if (x.status) |s| s.paused else false else false;
}

pub fn view(p: *const Player) Modes.View {
    var v = p.modes.view();
    if (!p.palette.is_open) return v;
    v.palette = &p.palette;
    v.menu = null;
    v.box = null;
    v.help = false;
    return v;
}

pub fn handle(p: *Player, r: ?*Remote, in: keys.Input, now: i96) Allocator.Error!Outcome {
    const ctrl_c = in == .key and in.key.isCtrlC();
    if (in == .key and in.key.kind == .press) p.key_pressed = true;
    if (r) |x| if (x.status == null and !ctrl_c) {
        p.keep(in);
        return .{};
    };
    if (p.palette.is_open) {
        if (p.palette.holds(in)) {
            p.keep(in);
            return .{};
        }
        if (p.commands.isSwitching()) return .{};
        const waited = p.palette.running;
        if (waited) p.early_len = 0;
        const did = try p.palette.handle(in);
        if (waited and !p.palette.running) try p.commands.cancelAttach(&p.panels.messages);
        const shown = if (r) |x| x.session.id else null;
        switch (did) {
            .nothing, .closed => return .{},
            .complete, .highlight => |dir| {
                try p.completer.follow(&p.palette, shown, now);
                try p.completer.complete(&p.palette, shown, if (did == .highlight) .highlight else .complete, dir, now);
                return .{};
            },
            .run => |name| {
                p.completer.drop();
                return p.run(r, name, now);
            },
            .handoff => {},
        }
    }
    if (p.catching_up != null) {
        if (!ctrl_c or in.key.kind != .press) {
            p.keep(in);
            return .{};
        }
        p.early_len = 0;
        p.catching_up = null;
    }
    if (p.panels.waiting != null) {
        if (!ctrl_c or in.key.kind != .press) {
            p.keep(in);
            return .{};
        }
        p.early_len = 0;
        p.panels.stopWaiting();
        if (!p.panels.cover()) try p.uncover(r);
    }
    if (p.panels.cover()) return p.afterPanel(r, try p.panels.handle(r, in, now), now);
    p.modes.handle(in, now, p.paused(r), &p.fx);
    return p.apply(r, now);
}

pub fn takesPads(p: *const Player, r: ?*const Remote) bool {
    return p.playsPads(r) or p.bindsPads();
}

fn bindsPads(p: *const Player) bool {
    return p.panels.bindsPads() and !p.palette.is_open and p.modes.padsCanAct();
}

fn playsPads(p: *const Player, r: ?*const Remote) bool {
    const x = r orelse return false;
    return x.status != null and p.catching_up == null and !p.palette.is_open and !p.panels.isOpen() and p.modes.takesPads();
}

pub fn padInput(p: *Player, r: ?*Remote, port: ?u8, i: Input, change: Reader.Event.Change, now: i96) Allocator.Error!Outcome {
    if (change == .pressed and !p.playsPads(r)) {
        if (p.bindsPads()) p.panels.padPressed(port, i);
        return .{};
    }
    if (change == .released) p.panels.padReleased(port, i);
    p.modes.padInput(port, i, change, now, p.paused(r), &p.fx);
    return p.apply(r, now);
}

pub fn padConnected(p: *Player, r: ?*Remote, at_start: bool, now: i96) Allocator.Error!Outcome {
    const status = if (r) |x| x.status else null;
    const mode = if (status) |s| s.mode else null;
    p.modes.padConnected(mode orelse .game, at_start and !p.key_pressed, &p.fx);
    return p.apply(r, now);
}

pub fn padGone(p: *Player, r: ?*Remote, port: ?u8, any_left: bool, now: i96) Allocator.Error!Outcome {
    p.panels.padGone(port);
    p.modes.padGone(port, any_left, &p.fx);
    return p.apply(r, now);
}

fn run(p: *Player, r: ?*Remote, name: Palette.Name, now: i96) Allocator.Error!Outcome {
    const shown: ?pick.Named = if (r) |x| .{ .id = x.session.id, .name = x.session.name } else null;
    switch (try p.commands.start(&p.panels.messages, &p.palette, name, shown, now)) {
        .running => p.palette.wait(),
        .mistake => |why| try p.refuse(why),
        .messages => {
            p.palette.close();
            p.showMessages(null);
            return p.apply(r, now);
        },
    }
    return .{};
}

fn finish(p: *Player, r: ?*Remote, now: i96) Allocator.Error!void {
    while (try p.commands.take(&p.panels.messages)) |taken| {
        var done = taken;
        defer done.deinit();
        try p.settle(r, &done, now);
    }
}

fn settle(p: *Player, r: ?*Remote, done: *Commands.Finished, now: i96) Allocator.Error!void {
    const shown = if (r) |x| x.session.id else null;
    if (done.awaited and p.palette.running) {
        if (!done.result.ok) return p.refuse(done.result.text);
        p.palette.close();
        if (shown != null and done.isFor(shown.?)) try p.catchUp(r.?, true, now);
        if (done.isLong()) return p.showMessages(done.entry);
    }
    p.flash(if (done.result.ok) .info else .err, try done.notice(shown), now);
    p.fx.push(.layers_changed);
}

pub fn nextOrder(p: *Player, r: ?*Remote, shown: ?registry.Id, now: i96) Allocator.Error!?Commands.Order {
    var order = p.commands.nextOrder();
    const id: registry.Id = switch (order) {
        .attach => |*t| t.meta.id[0..registry.id_len].*,
        .detach => |id| id,
        .kill => |k| k.id,
        .look, .tell_look => return order,
    };
    const is_shown = shown != null and std.mem.eql(u8, &shown.?, &id);
    switch (order) {
        .attach => |*t| {
            if (!is_shown) return order;
            defer t.deinit();
            try p.conclude(r, true, "Already shown", &t.meta, now);
        },
        .detach => {
            if (is_shown) return order;
            try p.conclude(r, true, "Session not shown", null, now);
        },
        .kill => |k| {
            if (is_shown) return order;
            try p.commands.killUnshown(k, now);
        },
        .look, .tell_look => unreachable,
    }
    return null;
}

pub fn conclude(p: *Player, r: ?*Remote, ok: bool, said: []const u8, session: ?*const registry.Metadata, now: i96) Allocator.Error!void {
    var done = try p.commands.conclude(&p.panels.messages, ok, said, session);
    defer done.deinit();
    try p.settle(r, &done, now);
}

fn catchUp(p: *Player, r: *Remote, again: bool, now: i96) Allocator.Error!void {
    const ticket = try r.askKnown(.{ .info = .{} }) orelse return;
    p.catching_up = .{ .ticket = ticket, .again = again, .until = now + catch_up_ns };
}

fn refuse(p: *Player, why: []const u8) Allocator.Error!void {
    p.early_len = 0;
    try p.palette.fail(why);
}

fn keep(p: *Player, in: keys.Input) void {
    if (in == .paste and !p.palette.running) return;
    if (p.early_len == p.early.len) return log.warn("too many keys while waiting; one is dropped", .{});
    p.early[p.early_len] = in;
    p.early_len += 1;
}

pub fn nextEarly(p: *Player, r: ?*const Remote) ?keys.Input {
    if (p.early_len == 0 or p.palette.running or p.catching_up != null or p.panels.waiting != null) return null;
    if (r) |x| if (x.status == null) return null;
    const in = p.early[0];
    p.early_len -= 1;
    @memmove(p.early[0..p.early_len], p.early[1..][0..p.early_len]);
    return in;
}

fn afterPanel(p: *Player, r: ?*Remote, done: Panels.Done, now: i96) Allocator.Error!Outcome {
    p.flashNew(now);
    if (done.said) |s| p.flash(.info, s, now);
    if (done.closed or done.leave == .detach) try p.uncover(r);
    if (done.show_reset and p.paused_before) if (r) |x| {
        _ = try x.askKnown(.{ .step = .{ .n = 1 } });
    };
    if (done.leave) |how| return .{ .leave = how };
    if (done.controls) p.showControls(r, .browser);
    if (done.sessions) p.showSessions(null, now);
    if (done.command) p.palette.open();
    const e = done.handoff orelse return .{};
    p.modes.handle(.{ .key = e }, now, p.paused(r), &p.fx);
    return p.apply(r, now);
}

fn cover(p: *Player, r: ?*Remote) Allocator.Error!void {
    p.paused_before = p.paused(r);
    p.panels.was_running = r != null and !p.paused_before;
    if (p.modes.watching) return;
    try p.askPause(r, .{ .panel = .{ .open = true } }, true);
}

fn uncover(p: *Player, r: ?*Remote) Allocator.Error!void {
    if (p.modes.watching) return;
    try p.askPause(r, .{ .panel = .{ .open = false } }, p.paused_before);
}

fn openStates(p: *Player, r: *Remote, dir: common.StateDir, now: i96) Allocator.Error!void {
    if (!r.has(.list_states)) return p.say(.err, "States unsupported by session", .{}, now);
    try p.cover(r);
    try p.panels.openStates(r, dir, p.modes.config.game_name);
}

fn openSram(p: *Player, r: *Remote, dir: common.StateDir, now: i96) Allocator.Error!void {
    if (!r.has(if (dir == .save) .export_sram else .import_sram)) return p.say(.err, "SRAM unsupported by session", .{}, now);
    const gpa = p.panels.gpa;
    const file = if (r.session.saves) |own| try gpa.dupe(u8, own) else file: {
        const in = if (fs_path.parent(r.session.rom, os)) |at| at.dir else "";
        break :file try gpa.print("{s}{c}{s}.srm", .{ in, fs_path.separator(os), Io.Dir.path.stem(r.session.rom) });
    };
    defer gpa.free(file);
    try p.cover(r);
    try p.panels.openSram(dir, file, p.modes.config.game_name);
}

fn openControls(p: *Player, r: ?*Remote) Allocator.Error!void {
    try p.cover(r);
    p.showControls(r, if (r == null) .browser else if (p.modes.mode == .game) .game_mode else .tui_mode);
}

fn showControls(p: *Player, r: ?*const Remote, origin: ControlsHost.Origin) void {
    p.panels.openControls(origin, p.modes.config.game_name, if (r) |x| systemOf(x) else .retropad);
}

fn openSessions(p: *Player, r: ?*Remote, now: i96) Allocator.Error!void {
    try p.cover(r);
    p.showSessions(null, now);
}

pub fn chooseSession(p: *Player, place: SameSaves.Place, now: i96) Allocator.Error!void {
    p.showSessions(try place.dupe(p.panels.gpa), now);
}

fn showSessions(p: *Player, only: ?SameSaves.Place, now: i96) void {
    p.panels.openSessions(if (p.modes.watching) "" else p.modes.config.game_name, only, now);
}

fn showMessages(p: *Player, at: ?Messages.Id) void {
    p.modes.releaseButtons(&p.fx);
    p.panels.openMessages(at);
}

pub fn askRunning(p: *Player, name: []const u8, sessions: usize) void {
    p.modes.askRunning(name, sessions, &p.fx);
}

pub fn askEndForAll(p: *Player, others: u32) void {
    if (p.panels.sessions.isOpen()) p.panels.sessions.askEnd(others) else p.modes.askEndForAll(others, &p.fx);
}

pub fn openRoms(p: *Player, r: ?*Remote, now: i96) Allocator.Error!void {
    try p.cover(r);
    try p.panels.openRoms(now);
}

pub fn hearRoms(p: *Player, now: i96) Allocator.Error!void {
    try p.panels.hearRoms();
    p.flashNew(now);
}

pub fn tick(p: *Player, r: ?*Remote, now: i96) Allocator.Error!Outcome {
    p.sync.start(false);
    if (p.sync.take()) |result| {
        try p.say(if (result.failed > 0 or result.alone) .warning else .result, "{f}", .{result}, now);
    }
    const done = try p.panels.tick(now);
    p.flashNew(now);
    if (done.closed or done.leave != null or done.controls or done.sessions) return p.afterPanel(r, done, now);
    if (p.catching_up) |c| if (now >= c.until) {
        p.catching_up = null;
    };
    try p.finish(r, now);
    if (try p.completer.tick(&p.palette, if (r) |x| x.session.id else null, now)) p.fx.push(.layers_changed);
    p.modes.tick(now, p.paused(r), &p.fx);
    return p.apply(r, now);
}

pub fn nextDeadline(p: *const Player, now: i96) ?i96 {
    var at = time.earliest(p.modes.nextDeadline(), if (p.sync.working()) now + Sync.poll_ns else null);
    if (p.catching_up) |c| at = time.earliest(at, c.until);
    at = time.earliest(at, p.commands.nextDeadline(now));
    at = time.earliest(at, if (p.completer.isBehind(&p.palette)) now else p.completer.nextDeadline(now));
    return time.earliest(at, p.panels.nextDeadline(now));
}

pub fn apply(p: *Player, remote: ?*Remote, now: i96) Allocator.Error!Outcome {
    defer p.fx.clear();
    defer p.redraw = false;
    const r = remote orelse return p.applyEmpty(now);
    var out: Outcome = .{};
    for (p.fx.slice()) |e| switch (e) {
        .engine => |cmd| switch (cmd) {
            .pause => try p.askPause(r, .{ .pause = .{} }, true),
            .@"resume" => try p.askPause(r, .{ .@"resume" = .{} }, false),
            .step => _ = try r.askKnown(.{ .step = .{ .n = 1 } }),
            .faster => _ = try r.askKnown(.{ .set_speed = .{ .step = .faster } }),
            .slower => _ = try r.askKnown(.{ .set_speed = .{ .step = .slower } }),
            .reset_speed => _ = try r.askKnown(.{ .set_speed = .{ .speed = .{ .value = .{ .x = 1 } } } }),
            .reset => _ = try r.askKnown(.{ .reset = .{} }),
            .step_n, .set_speed => unreachable,
        },
        .hold => |in| _ = try r.askKnown(.{ .hold = .{ .port = in.port, .buttons = .{ .down = in.buttons } } }),
        .set_mode => |m| try p.askPause(r, .{ .set_mode = .{ .mode = m.mode, .stay_paused = m.stay_paused } }, m.mode == .tui or p.modes.held_pause),
        .can_play => |can| {
            r.can_play = can;
            if (r.has(.join)) _ = try r.askKnown(.{ .join = .{ .can_play = can } });
            const alone = if (r.status) |s| s.clients <= 1 else false;
            const stopped = if (p.panels.holdsPause()) p.paused_before else p.paused(r);
            if (!can and alone and !r.watchOnly() and !stopped) {
                p.paused_before = true;
                try p.askPause(r, .{ .pause = .{} }, true);
            }
        },
        .no_releases => try p.say(.warning, Modes.no_releases_text, .{}, now),
        .releases_lost => try p.say(.warning, Modes.releases_lost_text, .{}, now),
        .layers_changed => out.redraw = true,
        .toggle_stats => out.toggle_stats = true,
        .force_present => out.force_present = true,
        .recheck_keyboard => out.recheck_keyboard = true,
        .quit => out.leave = .quit,
        .end_session => out.leave = .end,
        .end_for_all => out.leave = .end_for_all,
        .detach => out.leave = .detach,
        .state => |cmd| switch (cmd) {
            .save_slot => |n| _ = try r.askKnown(.{ .save_state = .{ .slot = .{ .n = n } } }),
            .load_slot => |n| _ = try r.askKnown(.{ .load_state = .{ .slot = .{ .n = n } } }),
            .quick_save => _ = try r.askKnown(.{ .save_state = .{ .slot = .{ .named = .quick } } }),
            .quick_load => _ = try r.askKnown(.{ .load_state = .{ .slot = .{ .named = .quick } } }),
            .read_slots => _ = try r.askKnown(.{ .list_states = .{} }),
            .open_explorer => |dir| try p.openStates(r, dir, now),
            .open_sram => |dir| try p.openSram(r, dir, now),
        },
        .audio => |cmd| out.audio = cmd,
        .look => |change| out.look = change,
        .running => |answer| out.running = answer,
        .sync => |op| p.sync.push(op),
        .open_controls => try p.openControls(r),
        .open_palette => p.palette.open(),
        .open_browser => try p.openRoms(r, now),
        .open_sessions => try p.openSessions(r, now),
    };
    if (p.redraw) out.redraw = true;
    return out;
}

fn applyEmpty(p: *Player, now: i96) Allocator.Error!Outcome {
    var out: Outcome = .{};
    for (p.fx.slice()) |e| switch (e) {
        .quit => out.leave = .quit,
        .running => |answer| out.running = answer,
        .open_browser => try p.openRoms(null, now),
        .open_controls => try p.openControls(null),
        .open_palette => p.palette.open(),
        .open_sessions => try p.openSessions(null, now),
        else => {},
    };
    return out;
}

fn askPause(p: *Player, remote: ?*Remote, args: proto.Args, then_paused: bool) Allocator.Error!void {
    const r = remote orelse return;
    const ticket = try r.askKnown(args) orelse return;
    p.asked = .{ .ticket = ticket, .paused = then_paused };
}

const testing = std.testing;
const pad_layout = @import("../testing/pad_layout.zig");
const wait = @import("../testing/wait.zig");
const Instances = @import("../testing/Instances.zig");
const Roms = @import("Roms.zig");
const caps = @import("../term/caps.zig");
const panel = @import("../ui/panel.zig");
const Rect = @import("../render/layout.zig").Rect;
const client = @import("../control/client.zig");
const Driven = @import("../testing/Driven.zig");
const ControlClient = @import("../testing/ControlClient.zig");
const Config = @import("../config/Config.zig");
const testcore = @import("testcore_spec");
const rep = @import("../testing/strings.zig").rep;
const rom = @import("test_options").testcore_rom;

const Rig = struct {
    in: Instances,
    entries: @import("../control/registry.zig").List,
    r: Remote,
    d: Driven,
    cfg: Config,
    controls_path: []u8,
    panels: Panels,
    tl: Messages.TestLog,
    p: Player,

    fn init(f: *Rig, args: []const []const u8) !void {
        f.in = try .init();
        errdefer f.in.deinit();
        errdefer f.in.killAll();
        _ = try f.in.start(args);
        f.entries = try f.in.list();
        errdefer f.entries.deinit();
        f.r = try .open(testing.allocator, &f.entries.entries[0].meta, true, wait.default_timeout, Io.Clock.awake.now(testing.io).nanoseconds);
        errdefer f.r.deinit();
        f.d = try .init(&f.r);
        f.cfg = try .init(testing.allocator);
        errdefer f.cfg.deinit();
        f.cfg.controls.retropad = pad_layout.mapping(.retropad);
        f.controls_path = try Io.Dir.path.join(testing.allocator, &.{ Io.Dir.path.dirname(f.in.path).?, "controls.lua" });
        f.panels.init(testing.allocator, testing.io, f.in.env(), .init(&f.cfg, f.controls_path), .{}, .{ .cols = 80, .rows = 24 });
        f.tl = .{};
        f.panels.messages.to_log = f.tl.log();
        f.p = .init(.{ .path = .kitty }, &f.panels, .init(testing.allocator, .init(testing.allocator, testing.io, f.in.env()), &.{ .no_config = true }), .init(testing.allocator, testing.io, f.in.env()), f.in.env());
        f.p.sync.timeout = wait.default_timeout;
        f.p.completer.patience_ns = std.math.maxInt(i64);
    }

    fn deinit(f: *Rig) void {
        f.p.deinit();
        f.panels.deinit();
        testing.allocator.free(f.controls_path);
        f.cfg.deinit();
        f.d.deinit();
        f.r.deinit();
        f.entries.deinit();
        f.in.killAll();
        f.in.deinit();
    }

    fn next(f: *Rig) !Remote.Event {
        const e = try f.d.next();
        try f.took(e);
        return e;
    }

    fn took(f: *Rig, e: Remote.Event) !void {
        try f.p.take(&f.r, e, 0);
        if (e == .status) try f.p.relay(&e.status, 0);
        while (f.p.nextEarly(&f.r)) |in| _ = try f.p.handle(&f.r, in, 0);
    }

    fn settle(f: *Rig) !void {
        while (f.p.panels.waiting != null or f.p.asked != null) _ = try f.next();
    }

    fn synced(f: *Rig, want: []const u8) !void {
        const d: wait.Deadline = .start(testing.io, want);
        while (f.p.sync.working()) : (try d.tick()) {
            _ = try f.p.tick(&f.r, 0);
            f.r.link.service(Io.Clock.awake.now(testing.io).nanoseconds);
            while (try f.r.next()) |e| try f.took(e);
        }
        try testing.expectEqualStrings(want, f.p.modes.view().notice.?);
    }

    fn listed(f: *Rig, what: []const u8, ctx: anytype, comptime ok: fn (@TypeOf(ctx), []const client.Listed) bool) !void {
        const d: wait.Deadline = .start(testing.io, what);
        while (!ok(ctx, f.panels.sessions.list.items())) : (try d.tick()) {
            _ = try f.p.tick(&f.r, Io.Clock.awake.now(testing.io).nanoseconds);
            f.r.link.service(Io.Clock.awake.now(testing.io).nanoseconds);
            while (try f.r.next()) |e| try f.took(e);
        }
    }

    fn pump(f: *Rig) !void {
        const now = Io.Clock.awake.now(testing.io).nanoseconds;
        _ = try f.p.tick(&f.r, now);
        f.r.link.service(now);
        while (try f.r.next()) |e| try f.took(e);
        while (f.p.nextEarly(&f.r)) |in| _ = try f.p.handle(&f.r, in, 0);
    }

    fn enter(f: *Rig, line: []const u8) !void {
        if (!f.p.palette.is_open) f.p.palette.open();
        _ = try f.key(.{ .key = .{ .char = 'u' }, .mods = .{ .ctrl = true } });
        _ = try f.typed(line);
        _ = try f.key(.named(.enter));
    }

    fn ran(f: *Rig, line: []const u8) !void {
        try f.enter(line);
        const d: wait.Deadline = .start(testing.io, line);
        while (f.p.palette.running or f.p.catching_up != null) : (try d.tick()) try f.pump();
    }

    fn untilOrder(f: *Rig) !void {
        const d: wait.Deadline = .start(testing.io, "a command to be handed over");
        while (!f.p.commands.hasOrder()) : (try d.tick()) try f.pump();
    }

    fn asked(f: *const Rig, n: usize) *const Messages.Entry {
        var i: usize = 0;
        for (f.panels.messages.entries.items) |*e| if (e.command != null) {
            if (i == n) return e;
            i += 1;
        };
        unreachable;
    }

    fn expectRefused(f: *Rig, line: []const u8, why: []const u8) !void {
        try f.ran(line);
        try testing.expect(f.p.palette.is_open);
        try testing.expectEqualStrings(line, f.p.palette.typed.items);
        errdefer std.debug.print("{s}: {s}\n", .{ line, f.p.palette.said.? });
        try testing.expect(std.mem.find(u8, f.p.palette.said.?, why) != null);
    }

    fn expectSaid(f: *Rig, line: []const u8, said: []const u8) !void {
        f.p.modes.notice = null;
        try f.ran(line);
        errdefer std.debug.print("{s}: '{s}', '{s}'\n", .{ line, f.p.palette.said orelse "", f.p.modes.view().notice orelse "" });
        try testing.expect(!f.p.palette.is_open and !f.panels.cover());
        try testing.expectEqualStrings(said, f.p.modes.view().notice.?);
    }

    fn until(f: *Rig, comptime field: []const u8, want: @FieldType(proto.Status, field)) !void {
        const d: wait.Deadline = .start(testing.io, "the status's " ++ field);
        while (f.r.status == null or f.p.asked != null or !std.meta.eql(@field(f.r.status.?, field), want)) {
            _ = try f.next();
            if (d.expired()) return error.TestTimeout;
        }
    }

    fn untilNotice(f: *Rig, want: []const u8) !void {
        const d: wait.Deadline = .start(testing.io, want);
        while (!std.mem.eql(u8, f.p.modes.view().notice orelse "", want)) {
            const e = (if (d.expired()) error.TestTimeout else f.next()) catch |err| {
                std.debug.print("waiting for '{s}', shown is '{s}'\n", .{ want, f.p.modes.view().notice orelse "" });
                return err;
            };
            try testing.expect(e != .ended);
        }
        f.p.modes.notice = null;
    }

    fn untilReply(f: *Rig, cmd: proto.Command) !Link.Reply.Result {
        while (true) switch (try f.next()) {
            .reply => |reply| if (reply.cmd == cmd) return reply.result,
            else => {},
        };
    }

    fn typed(f: *Rig, s: []const u8) !Outcome {
        var last: Outcome = .{};
        for (s) |c| last = try f.key(.char(c));
        return last;
    }

    fn counter(f: *Rig) !u32 {
        _ = try f.r.ask(.{ .read_ram = .{ .space = "save_ram", .addr = 0, .len = 4 } });
        return testcore.sramFrames((try f.untilReply(.read_ram)).ok.read_ram.data.bytes);
    }

    fn stepOnce(f: *Rig) !u64 {
        _ = try f.key(.char('.'));
        return (try f.untilReply(.step)).ok.step.frame;
    }

    fn startPaused(f: *Rig, tmp: *testing.TmpDir, dir: []const u8, extra: []const []const u8) !void {
        const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(root);
        const saves = try Io.Dir.path.join(testing.allocator, &.{ root, dir });
        defer testing.allocator.free(saves);
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(testing.allocator);
        try args.appendSlice(testing.allocator, &.{ "--playable", "--paused", "--rom", rom, "--saves.dir", saves });
        try args.appendSlice(testing.allocator, extra);
        try f.init(args.items);
        errdefer f.deinit();
        try f.until("paused", true);
        _ = try f.stepOnce();
    }

    fn key(f: *Rig, e: keys.Event) !Outcome {
        return f.p.handle(&f.r, .{ .key = e }, 0);
    }
};

test "gamepads press nothing before the first status, in the palette or behind a panel; releases always arrive" {
    var f: Rig = undefined;
    try f.init(&.{ "--playable", "--rom", rom });
    defer f.deinit();
    try testing.expect(!f.p.takesPads(null) and !f.p.takesPads(&f.r));
    while (f.r.status == null) _ = try f.next();
    try f.settle();
    try testing.expect(f.p.takesPads(&f.r));

    const down = struct {
        fn get(p: *const Player) bool {
            return std.mem.findScalar(bool, &p.modes.sent[0], true) != null;
        }
    }.get;
    _ = try f.p.padInput(&f.r, 0, .south, .pressed, 0);
    try testing.expect(down(&f.p));
    f.p.palette.open();
    try testing.expect(!f.p.takesPads(&f.r));
    _ = try f.p.padInput(&f.r, 0, .south, .released, 0);
    try testing.expect(!down(&f.p));
    _ = try f.p.padInput(&f.r, 0, .south, .pressed, 0);
    try testing.expect(!down(&f.p));
    f.p.palette.close();

    f.p.showMessages(null);
    try testing.expect(!f.p.takesPads(&f.r));
    _ = try f.p.padInput(&f.r, 0, .south, .pressed, 0);
    try testing.expect(!down(&f.p));
    f.panels.closeMessages();

    _ = try f.p.padInput(&f.r, 0, .south, .pressed, 0);
    try testing.expect(down(&f.p));
    _ = try f.p.padGone(&f.r, 0, false, 0);
    try testing.expect(!down(&f.p));
}

test "a player's switches and pauses reach the session, and the session's reach the player" {
    var f: Rig = undefined;
    try f.init(&.{ "--playable", "--rom", rom });
    defer f.deinit();
    try f.until("mode", .game);
    _ = try f.key(.named(.escape));
    try testing.expect(f.p.paused(&f.r));
    _ = try f.key(.char('p'));
    try f.until("paused_by", .pause);
    try testing.expect(f.p.modes.view().mode == .tui and f.p.modes.view().held_pause);
    _ = try f.key(.char('p'));
    _ = try f.key(.char('i'));
    try testing.expect(!f.p.paused(&f.r));
    try f.until("mode", .game);
    try testing.expect(!f.r.status.?.paused and f.p.modes.view().mode == .game);

    try f.in.expectCommand(&.{"pause"}, 0, "");
    try f.until("paused_by", .pause);
    try testing.expect(f.p.modes.view().held_pause and f.p.paused(&f.r));
    const before = f.r.status.?.stats.frame;
    _ = try f.key(.char('.'));
    while (f.r.status.?.stats.frame == before) _ = try f.next();
    try testing.expectEqual(before + 1, f.r.status.?.stats.frame);
}

test "keys typed before the session answers act once it has, in their order" {
    var f: Rig = undefined;
    try f.init(&.{ "--playable", "--rom", rom });
    defer f.deinit();
    try testing.expectEqual(null, f.r.status);
    try testing.expectEqual(Outcome{}, try f.key(.named(.escape)));
    try testing.expectEqual(Outcome{}, try f.key(.char(' ')));
    try testing.expectEqual(null, f.p.nextEarly(&f.r));
    try testing.expectEqual(2, f.p.early_len);
    try f.until("mode", .tui);
    try testing.expectEqual(0, f.p.early_len);
    try testing.expect(f.p.modes.view().menu != null);
}

test "a terminal that stops reporting key releases pauses the game of its only client" {
    const logs = @import("../testing/logs.zig");
    const lv = logs.quiet();
    defer logs.restore(lv);
    var f: Rig = undefined;
    try f.init(&.{ "--playable", "--rom", rom });
    defer f.deinit();
    try f.until("mode", .game);
    f.p.modes.switchToDisabled(&f.p.fx);
    _ = try f.p.apply(&f.r, 0);
    try f.until("paused_by", .pause);
    try testing.expectEqual(proto.Mode.game, f.r.status.?.mode.?);
    try testing.expectEqual(proto.Mode.tui, f.p.modes.view().mode);
}

test "without key releases, a gamepad found at the start plays at once, unless a key was pressed or the session is in TUI mode" {
    const logs = @import("../testing/logs.zig");
    const lv = logs.quiet();
    defer logs.restore(lv);
    const Case = struct { at_start: bool = true, key: ?u8 = null, in_tui: bool = false, want: proto.Mode };
    for ([_]Case{
        .{ .want = .game },
        .{ .key = 'd', .want = .tui },
        .{ .at_start = false, .want = .tui },
        .{ .in_tui = true, .want = .tui },
    }) |c| {
        errdefer std.debug.print("{any}\n", .{c});
        var f: Rig = undefined;
        try f.init(&.{ "--playable", "--rom", rom });
        defer f.deinit();
        f.p.modes = .init(.{ .path = .disabled });
        f.r.can_play = false;
        f.p.begin();
        if (c.in_tui) {
            var other: ControlClient = try .remote(f.entries.entries[0].meta.socket);
            defer other.close();
            try other.send("{\"id\":1,\"cmd\":\"join\"}\n{\"id\":2,\"cmd\":\"set_mode\",\"mode\":\"tui\"}\n");
            try other.expect("\"clients\":");
            try other.expect("\"mode\":\"tui\"");
        }
        const session: proto.Mode = if (c.in_tui) .tui else .game;
        try f.until("mode", session);
        try testing.expectEqual(proto.Mode.tui, f.p.modes.view().mode);
        if (c.key) |k| _ = try f.key(.char(k));
        _ = try f.p.padConnected(&f.r, c.at_start, 0);
        try testing.expectEqual(c.want, f.p.modes.view().mode);
        try testing.expect((try f.untilReply(.join)) == .ok);
        try testing.expectEqual(session, f.r.status.?.mode.?);

        _ = try f.key(.char('i'));
        try f.settle();
        try f.until("mode", .game);
        try testing.expectEqual(proto.Mode.game, f.p.modes.view().mode);
        _ = try f.p.padInput(&f.r, 0, .south, .pressed, 0);
        try testing.expect((try f.untilReply(.hold)) == .ok);
    }
}

test "the save and load menus: a slot restores its exact frame, and the menus know when it was saved" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var f: Rig = undefined;
    try f.startPaused(&tmp, "saves", &.{});
    defer f.deinit();
    _ = try f.typed(" s");
    try testing.expect((try f.untilReply(.list_states)) == .ok);
    for (f.p.slots) |s| try testing.expect(s == .empty);
    const saved = try f.counter();
    _ = try f.typed("3");
    try testing.expect(f.p.modes.view().menu == null);
    try f.untilNotice("Saved slot 3");
    _ = try f.stepOnce();
    try testing.expectEqual(saved + 1, try f.counter());

    _ = try f.typed(" l");
    try testing.expect((try f.untilReply(.list_states)) == .ok);
    try testing.expect(f.p.slots[2] == .saved and f.p.slots[3] == .empty);
    _ = try f.typed("3");
    try f.untilNotice("Loaded slot 3");
    try testing.expectEqual(saved, try f.counter());
    try testing.expect(f.p.paused(&f.r));
    _ = try f.stepOnce();
    try testing.expectEqual(saved + 1, try f.counter());
    _ = try f.typed(" l4");
    try f.untilNotice("State not found");
}

test "the quick keys: nothing saved yet, then saved and loaded" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var f: Rig = undefined;
    try f.startPaused(&tmp, "saves", &.{});
    defer f.deinit();
    const ctrl_s: keys.Event = .{ .key = .{ .char = 's' }, .mods = .{ .ctrl = true } };
    const ctrl_l: keys.Event = .{ .key = .{ .char = 'l' }, .mods = .{ .ctrl = true } };
    _ = try f.key(ctrl_l);
    try f.untilNotice("State not found");
    const saved = try f.counter();
    _ = try f.key(ctrl_s);
    try f.untilNotice("Quick saved");
    _ = try f.stepOnce();
    _ = try f.key(ctrl_l);
    try f.untilNotice("Quick loaded");
    try testing.expectEqual(saved, try f.counter());
}

test "a core without save states, and saving that is off, say so" {
    const cases = [_]struct { dir: []const u8, option: []const u8, why: []const u8 }{
        .{ .dir = "saves", .option = testcore.serialize_key ++ "=off", .why = "States unsupported by core" },
        .{ .dir = "file/saves", .option = testcore.serialize_key ++ "=on", .why = "Saving disabled" },
    };
    for (cases) |c| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "file", .data = "" });
        var f: Rig = undefined;
        try f.startPaused(&tmp, c.dir, &.{ "--option", c.option });
        defer f.deinit();
        for ([_][]const u8{ " s1", " l1" }) |typed| {
            _ = try f.typed(typed);
            try f.untilNotice(c.why);
        }
    }
}

test "reset asks first, writes the SRAM, and shows a paused game's first frame" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var f: Rig = undefined;
    try f.startPaused(&tmp, "saves", &.{});
    defer f.deinit();
    const frame = try f.stepOnce();
    const before = try f.counter();
    _ = try f.typed(" r");
    try testing.expect(f.p.modes.view().box.?.modal);
    _ = try f.key(.named(.enter));
    try testing.expect((try f.untilReply(.reset)) == .ok);
    try testing.expectEqual(frame + 1, (try f.untilReply(.step)).ok.step.frame);
    try testing.expect(f.p.paused(&f.r));
    const d: wait.Deadline = .start(testing.io, "the SRAM to be written");
    while (true) : (try d.tick()) {
        const sram = tmp.dir.readFileAlloc(testing.io, "saves/saves/other/testcore.srm", testing.allocator, .limited(1 << 20)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |e| return e,
        };
        defer testing.allocator.free(sram);
        if (testcore.sramFrames(sram) == before) break;
    }
}

test "the framerate menu stays open: speed, pause and step; the audio and video menus' keys stay with the client" {
    var f: Rig = undefined;
    try f.init(&.{ "--playable", "--rom", rom });
    defer f.deinit();
    try f.until("mode", .game);
    _ = try f.typed(" f+");
    try f.until("speed", .{ .value = .{ .x = 2 } });
    _ = try f.typed("p");
    try f.until("paused_by", .pause);
    const frame = f.r.status.?.stats.frame;
    try testing.expectEqual(frame + 1, try f.stepOnce());
    _ = try f.typed("0p");
    try f.until("paused", false);
    try testing.expect(f.r.status.?.speed.value.eql(.normal));
    try testing.expectEqualStrings("framerate", f.p.modes.view().menu_title.?);
    _ = try f.key(.named(.escape));
    try testing.expectEqual(Modes.AudioCmd.volume_up, (try f.typed(" ak")).audio.?);
    try testing.expectEqual(Modes.AudioCmd.toggle_mute, (try f.typed("m")).audio.?);
    try testing.expect(f.p.modes.view().audio_menu);
    _ = try f.key(.named(.escape));
    try testing.expectEqual(scale.Change{ .scale = .auto }, (try f.typed(" va")).look.?);
    try testing.expectEqual(scale.Change{ .filter = .nearest }, (try f.typed("n")).look.?);
    try testing.expect(f.p.modes.view().video_menu and !f.p.paused(&f.r));
}

test "controls that couldn't be saved are told" {
    var a: Alone = undefined;
    try a.init();
    defer a.deinit();
    a.panels.controls.save_error = error.AccessDenied;
    for (0..2) |_| _ = try a.p.tick(null, 0);
    try a.expectShown("controls.lua not saved (permission denied)");
    try testing.expectEqualStrings("err: controls.lua not saved (permission denied)\n", a.tl.written());
}

const Alone = struct {
    cfg: Config,
    panels: Panels,
    tl: Messages.TestLog,
    p: Player,

    fn init(a: *Alone) !void {
        a.cfg = try .init(testing.allocator);
        a.panels.init(testing.allocator, testing.io, null, .init(&a.cfg, null), .{}, .{ .cols = 80, .rows = 24 });
        a.tl = .{};
        a.panels.messages.to_log = a.tl.log();
        a.p = .init(.{ .path = .kitty }, &a.panels, .init(testing.allocator, .init(testing.allocator, testing.io, .{}), &.{}), .init(testing.allocator, testing.io, null), null);
    }

    fn deinit(a: *Alone) void {
        a.p.deinit();
        a.panels.deinit();
        a.cfg.deinit();
    }

    fn behind(a: *Alone) panel.Behind {
        return .{ .ctx = a, .drawFn = struct {
            fn nothing(_: *anyopaque, _: ?Rect, _: ?caps.WinSize) anyerror!void {}
        }.nothing };
    }

    fn expectShown(a: *const Alone, want: ?[]const u8) !void {
        const shown = a.p.modes.view().notice;
        if (want) |w| try testing.expectEqualStrings(w, shown orelse "(nothing)") else try testing.expectEqual(null, shown);
    }

    fn expectListed(a: *const Alone, want: []const []const u8) !void {
        const all = a.panels.messages.entries.items;
        try testing.expectEqual(want.len, all.len);
        for (want, all) |w, e| try testing.expectEqualStrings(w, e.head);
    }
};

test "every message is listed and logged; the status line keeps a problem over news but not over results, and a held one over all" {
    var a: Alone = undefined;
    try a.init();
    defer a.deinit();
    const p = &a.p;
    try p.say(.news, "Saved slot {d}", .{1}, 0);
    try a.expectShown("Saved slot 1");
    try p.say(.warning, "Saving is off", .{}, 0);
    try a.expectShown("Saving is off");
    try p.say(.news, "Resumed", .{}, 0);
    try a.expectShown("Saving is off");
    try p.say(.result, "Saved slot 2", .{}, 0);
    try a.expectShown("Saved slot 2");
    try p.say(.err, "Can't load", .{}, 0);
    try p.say(.warning, "Sound stopped", .{}, 0);
    try a.expectShown("Sound stopped");

    _ = try p.tick(null, Modes.status_notice_ns);
    try a.expectShown(null);
    try p.say(.news, "Saved slot 3", .{}, Modes.status_notice_ns);
    try a.expectShown("Saved slot 3");

    try p.sayAndHold(.news, "Saving…", 0);
    try p.say(.err, "Can't pause", .{}, 0);
    try p.say(.result, "Reset", .{}, 0);
    p.flash(.info, "frame 60", 0);
    _ = try p.tick(null, 10 * Modes.status_notice_ns);
    try a.expectShown("Saving…");
    try a.expectListed(&.{ "Saved slot 1", "Saving is off", "Resumed", "Saved slot 2", "Can't load", "Sound stopped", "Saved slot 3", "Saving…", "Can't pause", "Reset" });
    try testing.expectEqualStrings(
        \\info: Saved slot 1
        \\warning: Saving is off
        \\info: Resumed
        \\info: Saved slot 2
        \\err: Can't load
        \\warning: Sound stopped
        \\info: Saved slot 3
        \\info: Saving…
        \\err: Can't pause
        \\info: Reset
        \\
    , a.tl.written());
}

test "a quick save shows over the warning that autosave is off, in every client; the warning stays listed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var f: Rig = undefined;
    try f.startPaused(&tmp, "saves", &.{});
    defer f.deinit();
    var other: ControlClient = try .remote(f.entries.entries[0].meta.socket);
    defer other.close();
    try other.send("{\"id\":1,\"cmd\":\"join\"}\n");
    try f.until("clients", 2);
    const root = try tmp.dir.realPathFileAlloc(testing.io, "saves", testing.allocator);
    defer testing.allocator.free(root);
    _ = try f.in.start(&.{ "--playable", "--paused", "--rom", rom, "--saves.dir", root });
    const off = "Autosave off: this game has another session";
    const d: wait.Deadline = .start(testing.io, off);
    while (!std.mem.eql(u8, f.p.modes.view().notice orelse "", off)) : (try d.tick()) try f.pump();

    _ = try f.key(.{ .key = .{ .char = 's' }, .mods = .{ .ctrl = true } });
    try f.untilNotice("Quick saved");
    try other.expect("\"ok\":true");
    other.statuses = true;
    while (std.mem.find(u8, (try other.line()).?, "\"notice\":\"Quick saved\",\"notice_level\":\"info\",\"notice_result\":true") == null) {}
    const all = f.panels.messages.entries.items;
    try testing.expectEqualStrings(off, all[all.len - 2].head);
    try testing.expectEqualStrings("Quick saved", all[all.len - 1].head);
}

test "a repeated message is shown again, and a long one is cut between characters" {
    var a: Alone = undefined;
    try a.init();
    defer a.deinit();
    const p = &a.p;
    try p.say(.news, "Reset", .{}, 0);
    _ = try p.tick(null, Modes.status_notice_ns);
    try a.expectShown(null);
    try p.say(.news, "Reset", .{}, Modes.status_notice_ns);
    try a.expectShown("Reset");
    try a.expectListed(&.{"Reset"});
    try p.say(.news, "{s}", .{rep("ü", 400)}, 0);
    try testing.expect(std.unicode.utf8ValidateSlice(p.modes.view().notice.?));
}

test "what a panel reports is listed, logged and shown in its status line" {
    var a: Alone = undefined;
    try a.init();
    defer a.deinit();
    var roms: Roms = .init(testing.allocator, testing.io, .{ .env = undefined, .store = undefined, .browser = .{}, .core = "", .cores_path = null, .buildbot_url = null, .first = null, .cwd = "/" });
    defer roms.deinit();
    a.panels.showRoms(&roms);
    roms.is_open = true;
    try roms.browser.tell(.warning, "Still reading", .{});
    try roms.browser.tell(.warning, "No ROM directory", .{});
    _ = try a.p.tick(null, 0);
    try a.expectListed(&.{ "Still reading", "No ROM directory" });
    try testing.expectEqualStrings("warning: Still reading\nwarning: No ROM directory\n", a.tl.written());
    const drawn = (try a.panels.draw(.{ .behind = a.behind() }, a.p.view(), null)).?;
    try testing.expect(std.mem.find(u8, drawn, "No ROM directory") != null);
}

test "named states from game mode: keys typed before the session answers count; a name saves that frame" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var f: Rig = undefined;
    try f.startPaused(&tmp, "saves", &.{});
    defer f.deinit();
    _ = try f.typed(" p");
    try f.until("paused", false);

    _ = try f.typed(" seboss");
    try testing.expect(f.panels.isOpen() and !f.panels.cover() and f.p.paused(&f.r));
    try f.settle();
    try testing.expect(f.panels.cover());
    try testing.expectEqualStrings("boss", f.panels.states.name.items);
    try f.until("paused_by", .panel);
    const saved = try f.counter();
    _ = try f.key(.named(.enter));
    try f.settle();
    try testing.expect(!f.panels.isOpen() and f.panels.uncovered);
    try f.untilNotice("Saved 'boss'");
    try f.until("paused", false);
    try testing.expectEqual(proto.Mode.game, f.p.modes.view().mode);

    _ = try f.typed(" p");
    try f.until("paused_by", .pause);
    try testing.expect(try f.counter() > saved);
    _ = try f.typed(" le");
    try f.settle();
    try testing.expectEqual(1, f.panels.states.entries.len);
    _ = try f.key(.named(.enter));
    try testing.expect(!f.panels.isOpen());
    try f.untilNotice("Loaded 'boss'");
    try testing.expectEqual(saved, try f.counter());
    try f.settle();
    try testing.expect(f.p.paused(&f.r));

    _ = try f.typed(" seboss");
    _ = try f.key(.named(.enter));
    try f.settle();
    try testing.expect(f.panels.states.overlay.? == .confirm);
}

test "named states from TUI mode: the game stays paused; delete; Ctrl-C reaches the quit prompt" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var f: Rig = undefined;
    try f.startPaused(&tmp, "saves", &.{});
    defer f.deinit();
    for ([_][]const u8{ "boss", "alpha" }) |name| {
        _ = try f.typed(" se");
        _ = try f.typed(name);
        _ = try f.key(.named(.enter));
        try f.settle();
    }
    _ = try f.typed(" p");
    _ = try f.key(.named(.escape));
    try f.until("paused_by", .mode);

    _ = try f.typed(" le");
    try f.settle();
    try testing.expectEqual(2, f.panels.states.entries.len);
    const first = try testing.allocator.dupe(u8, f.panels.states.selected().?.name);
    defer testing.allocator.free(first);
    _ = try f.typed("d");
    _ = try f.key(.named(.enter));
    try f.settle();
    try testing.expectEqual(1, f.panels.states.entries.len);
    try testing.expect(!std.mem.eql(u8, first, f.panels.states.entries[0].name));
    const deleted = try testing.allocator.print("Deleted '{s}'", .{first});
    defer testing.allocator.free(deleted);
    try testing.expectEqualStrings(deleted, f.p.modes.view().notice.?);
    _ = try f.key(.named(.escape));
    try testing.expect(!f.panels.isOpen());
    try f.until("paused_by", .mode);
    try testing.expectEqual(proto.Mode.tui, f.p.modes.view().mode);

    const ctrl_c: keys.Event = .{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } };
    _ = try f.typed(" se");
    try f.settle();
    _ = try f.key(ctrl_c);
    try testing.expect(!f.panels.isOpen() and f.p.modes.view().box != null);
    f.p.modes.transient = null;

    _ = try f.typed(" sex");
    try testing.expect(!f.panels.cover());
    _ = try f.key(ctrl_c);
    try testing.expect(!f.panels.isOpen() and f.p.modes.view().box != null);
    try f.until("paused_by", .mode);
    try testing.expect(!f.panels.isOpen() and f.p.early_len == 0);
}

test "named states that can't be opened leave the game running, with a notice" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var f: Rig = undefined;
    try f.startPaused(&tmp, "saves", &.{ "--option", testcore.serialize_key ++ "=off" });
    defer f.deinit();
    _ = try f.typed(" p");
    try f.until("paused", false);
    _ = try f.typed(" se");
    try f.untilNotice("States unsupported by core");
    try testing.expect(!f.panels.isOpen());
    try f.until("paused", false);
}

test "named states without the memory to open leave the game running, and free the listing once" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var f: Rig = undefined;
    try f.startPaused(&tmp, "saves", &.{});
    defer f.deinit();
    _ = try f.typed(" seboss");
    _ = try f.key(.named(.enter));
    try f.untilNotice("Saved 'boss'");
    var none: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    f.panels.states.gpa = none.allocator();
    _ = try f.typed(" le");
    try f.untilNotice("Can't load: out of memory");
    try testing.expect(none.has_induced_failure and !f.panels.isOpen());
    f.panels.states.gpa = testing.allocator;
    _ = try f.typed(" le");
    try f.settle();
    try testing.expect(f.panels.cover());
}

test "SRAM is exported and imported by path; Esc at each prompt changes nothing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var f: Rig = undefined;
    try f.startPaused(&tmp, "saves", &.{});
    defer f.deinit();
    const ctrl_w: keys.Event = .{ .key = .{ .char = 'w' }, .mods = .{ .ctrl = true } };
    const prompt = &f.panels.sram.prompt;
    const exported = try f.counter();
    _ = try f.typed(" ss");
    try f.settle();
    try f.until("paused_by", .panel);
    try testing.expectEqualStrings(f.r.session.saves.?, prompt.prompt.text.items);
    _ = try f.key(.named(.enter));
    try f.settle();
    try testing.expect(!f.panels.isOpen());
    try f.untilNotice("Saved SRAM");

    _ = try f.typed(" ss");
    _ = try f.key(ctrl_w);
    _ = try f.typed("my game.sav");
    _ = try f.key(.named(.enter));
    try f.settle();
    try f.untilNotice("Exported SRAM to my game.sav");
    for (0..3) |_| _ = try f.stepOnce();

    _ = try f.typed(" ss");
    _ = try f.key(ctrl_w);
    _ = try f.typed("my game.sav");
    _ = try f.key(.named(.enter));
    try f.settle();
    try testing.expect(prompt.asks);
    _ = try f.key(.named(.escape));
    try testing.expect(!prompt.asks and f.panels.sram.isOpen());
    _ = try f.key(.named(.escape));
    try f.settle();
    try testing.expect(!f.panels.isOpen());

    _ = try f.typed(" ls");
    _ = try f.key(ctrl_w);
    _ = try f.typed("none");
    _ = try f.key(.named(.enter));
    _ = try f.key(.named(.enter));
    try f.settle();
    try testing.expect(std.mem.endsWith(u8, prompt.prompt.msg.?, "none: file not found"));
    _ = try f.key(ctrl_w);
    _ = try f.typed("my");
    _ = try f.key(.named(.tab));
    const d: wait.Deadline = .start(testing.io, "the completion");
    while (!std.mem.endsWith(u8, prompt.prompt.text.items, "my game.sav")) : (try d.tick()) {
        _ = try f.p.tick(&f.r, Io.Clock.awake.now(testing.io).nanoseconds);
    }
    _ = try f.key(.named(.enter));
    _ = try f.key(.named(.escape));
    try testing.expectEqual(exported + 3, try f.counter());

    _ = try f.key(.named(.enter));
    _ = try f.key(.named(.enter));
    try testing.expect((try f.untilReply(.step)) == .ok);
    try testing.expect(!f.panels.isOpen());
    try testing.expectEqual(exported + 1, try f.counter());
    try testing.expect(f.p.paused(&f.r));
}

test "the quick keys in the list of named states act on the game; it stays open" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var f: Rig = undefined;
    try f.startPaused(&tmp, "saves", &.{});
    defer f.deinit();
    _ = try f.typed(" le");
    try f.settle();
    _ = try f.key(.{ .key = .{ .char = 's' }, .mods = .{ .ctrl = true } });
    try f.untilNotice("Quick saved");
    try testing.expect(f.panels.cover());
}

test "the controls screen pauses the game; a rebind is saved, and reaches the core once it closes" {
    var f: Rig = undefined;
    try f.init(&.{ "--playable", "--rom", rom });
    defer f.deinit();
    try f.until("mode", .game);
    _ = try f.typed(" c");
    try testing.expect(f.panels.controls.isOpen());
    try f.until("paused_by", .panel);
    const screen = &f.panels.controls.screen;
    try testing.expectEqual(map.Section.retropad, screen.section);
    screen.row = @intCast(std.mem.findScalar(map.Button, screen.section.system().?.buttons(), .a).?);
    _ = try f.key(.named(.enter));
    _ = try f.typed("m");
    const saved = try f.in.tmp.dir.readFileAlloc(testing.io, "controls.lua", testing.allocator, .limited(1 << 16));
    defer testing.allocator.free(saved);
    try testing.expect(std.mem.find(u8, saved, "a = \"m\"") != null);
    _ = try f.typed(" ");
    try testing.expect(!f.panels.isOpen());
    try f.until("paused", false);
    _ = try f.typed("m");
    try testing.expect(f.p.modes.buttons(0)[@import("libretro").RETRO_DEVICE_ID_JOYPAD_A]);
    try testing.expect((try f.untilReply(.hold)) == .ok);
}

test "the controls screen binds new gamepad presses only: not a stick already held, nor without the focus or under the palette" {
    var f: Rig = undefined;
    try f.init(&.{ "--playable", "--rom", rom });
    defer f.deinit();
    try f.until("mode", .game);
    _ = try f.typed(" c");
    _ = try f.p.padInput(&f.r, 0, .rstick_up, .pressed, 0);
    _ = try f.key(.named(.enter));
    const screen = &f.panels.controls.screen;
    const up: map.Slot = .{ .port = 0, .button = .up };
    _ = try f.p.padInput(&f.r, 0, .rstick_left, .already_held, 0);
    f.p.modes.setFocus(false);
    try testing.expect(!f.p.takesPads(&f.r));
    _ = try f.p.padInput(&f.r, 0, .r3, .pressed, 0);
    f.p.modes.setFocus(true);
    f.p.palette.open();
    _ = try f.p.padInput(&f.r, 0, .r3, .pressed, 0);
    f.p.palette.close();
    try testing.expect(screen.overlay.? == .prompt);
    try testing.expectEqual(.dpup, screen.mapping().getPad(up));
    try testing.expect(f.p.takesPads(&f.r));
    _ = try f.p.padInput(&f.r, null, .r3, .pressed, 0);
    try testing.expectEqual(null, screen.overlay);
    try testing.expectEqual(.r3, screen.mapping().getPad(up));
}

test "binding every button in turn waits until the whole gamepad is released" {
    var f: Rig = undefined;
    try f.init(&.{ "--playable", "--rom", rom });
    defer f.deinit();
    try f.until("mode", .game);
    _ = try f.typed(" cb");
    const screen = &f.panels.controls.screen;
    _ = try f.p.padInput(&f.r, 0, .r3, .pressed, 0);
    _ = try f.p.padInput(&f.r, 0, .l3, .pressed, 0);
    _ = try f.p.padInput(&f.r, 0, .r3, .released, 0);
    _ = try f.p.padInput(&f.r, 0, .l3, .released, 0);
    try testing.expectEqual(1, screen.row);
    _ = try f.p.padInput(&f.r, 0, .l3, .pressed, 0);
    _ = try f.p.padGone(&f.r, 0, false, 0);
    _ = try f.p.padInput(&f.r, 0, .l2, .pressed, 0);
    try testing.expectEqual(3, screen.row);
    for ([_]map.Button{ .up, .down, .left }, [_]Input{ .r3, .l3, .l2 }) |b, i|
        try testing.expectEqual(i, screen.mapping().getPad(.{ .port = 0, .button = b }));
}

test "another client's switches and panels are told, this one's own and those before it aren't" {
    var f: Rig = undefined;
    try f.init(&.{ "--playable", "--rom", rom });
    defer f.deinit();
    var other: ControlClient = try .remote(f.entries.entries[0].meta.socket);
    defer other.close();
    try other.send("{\"id\":1,\"cmd\":\"join\"}\n{\"id\":2,\"cmd\":\"set_mode\",\"mode\":\"tui\"}\n");
    try other.expect("\"clients\":1");
    try other.expect("\"mode\":\"tui\"");
    try f.until("mode", .tui);
    try f.until("clients", 2);
    try testing.expectEqual(null, f.p.modes.view().notice);
    _ = try f.key(.char('i'));
    try f.settle();
    try f.until("mode", .game);
    try testing.expectEqual(null, f.p.modes.view().notice);

    try other.send("{\"id\":3,\"cmd\":\"set_mode\",\"mode\":\"tui\"}\n");
    try f.untilNotice("Other client: TUI mode");
    try testing.expectEqual(proto.Mode.tui, f.p.modes.view().mode);
    try other.send("{\"id\":4,\"cmd\":\"set_mode\",\"mode\":\"game\"}\n");
    try f.untilNotice("Other client: game mode");
    try testing.expect(!f.p.paused(&f.r));
    try other.send("{\"id\":5,\"cmd\":\"panel\",\"open\":true}\n");
    try f.untilNotice("Other client: panel open");
    try other.send("{\"id\":6,\"cmd\":\"panel\",\"open\":false}\n");
    try f.until("panel_elsewhere", false);
    try testing.expectEqual(null, f.p.modes.view().notice);

    f.p.modes.holdNotice(.info, "Saving…");
    try other.send("{\"id\":7,\"cmd\":\"set_mode\",\"mode\":\"tui\"}\n");
    try f.until("mode", .tui);
    try testing.expectEqualStrings("Saving…", f.p.modes.view().notice.?);
}

test "a panel says so to the other clients, and its pause ends with its client" {
    var f: Rig = undefined;
    try f.init(&.{ "--playable", "--rom", rom });
    defer f.deinit();
    try f.until("mode", .game);
    {
        var other: ControlClient = try .remote(f.entries.entries[0].meta.socket);
        defer other.close();
        try other.send("{\"id\":1,\"cmd\":\"join\"}\n{\"id\":2,\"cmd\":\"panel\",\"open\":true}\n");
        try f.until("panel_elsewhere", true);
        try testing.expect(f.p.paused(&f.r));
        _ = try f.typed(" c");
        try f.settle();
        _ = try f.typed(" ");
        try f.settle();
        try testing.expect(f.p.paused(&f.r));
    }
    try f.until("panel_elsewhere", false);
    try f.until("paused", false);
}

test "the message view leaves the game running, with its buttons released, and is no panel to the others" {
    var f: Rig = undefined;
    try f.init(&.{ "--playable", "--rom", rom });
    defer f.deinit();
    try f.until("mode", .game);
    var other: ControlClient = try .remote(f.entries.entries[0].meta.socket);
    defer other.close();
    try other.send("{\"id\":1,\"cmd\":\"join\"}\n");
    try f.until("clients", 2);
    _ = try f.typed("l");
    try testing.expect(f.p.modes.buttons(0)[@import("libretro").RETRO_DEVICE_ID_JOYPAD_A]);
    try testing.expect((try f.untilReply(.hold)) == .ok);

    f.p.showMessages(null);
    _ = try f.p.apply(&f.r, 0);
    try testing.expect(f.panels.cover() and f.p.asked == null);
    const released = f.p.modes.buttons(0);
    try testing.expectEqual(null, std.mem.findScalar(bool, &released, true));
    try testing.expect((try f.untilReply(.hold)) == .ok);
    const before = f.r.status.?.stats.frame;
    while (f.r.status.?.stats.frame == before) _ = try f.next();
    try testing.expect(!f.p.paused(&f.r) and f.r.status.?.panel_elsewhere == false);

    try f.in.expectCommand(&.{ "save-state", "3" }, 1, "saving is off");
    const said = "Saving disabled";
    try f.untilNotice(said);
    const all = f.panels.messages.entries.items;
    const e = all[all.len - 1];
    try testing.expectEqualStrings(said, e.head);
    try testing.expectEqual(.err, e.kind.?);

    _ = try f.key(.named(.escape));
    try testing.expect(!f.panels.isOpen() and f.panels.uncovered and f.p.asked == null);
    try testing.expectEqual(proto.Mode.game, f.p.modes.view().mode);
    try testing.expect(!f.p.paused(&f.r));
}

test "the sync menu drives this session as one among the others" {
    var f: Rig = undefined;
    try f.init(&.{ "--playable", "--rom", rom });
    defer f.deinit();
    try f.until("mode", .game);
    try f.untilNotice("Saving disabled: can't use the save directory");
    _ = try f.in.start(&.{ "--rom", rom, "--speed", "1", "--name", "other" });
    _ = try f.typed(" fs=");
    try f.synced("Sync: faster on 2 instances");
    try f.until("speed", .{ .value = .{ .x = 2 } });
    _ = try f.typed("p");
    try f.synced("Sync: paused 2 instances");
    try f.until("paused_by", .pause);
    try testing.expect(f.p.modes.view().held_pause and f.p.modes.view().menu != null);
    const at = f.r.status.?.stats.frame;
    _ = try f.typed("...");
    try f.synced("Sync: stepped 2 instances");
    while (f.r.status.?.stats.frame != at + 3) _ = try f.next();

    _ = try f.typed("p");
    _ = try f.key(.named(.escape));
    _ = try f.key(.named(.escape));
    _ = try f.typed(" c");
    try f.settle();
    try f.synced("Sync: resumed 1 instance, 1 skipped");
    _ = try f.typed(" ");
    try f.settle();
    try testing.expect(f.p.paused(&f.r));
}

fn thisMany(n: usize, items: []const client.Listed) bool {
    return items.len == n;
}

test "the session explorer pauses the game while it is open; sessions appear and go; ending and detaching this one are the app's" {
    var f: Rig = undefined;
    try f.init(&.{ "--playable", "--rom", rom });
    defer f.deinit();
    try f.until("mode", .game);
    f.panels.sessions.list.here = f.entries.entries[0].id;
    f.panels.sessions.lister.timeout = wait.default_timeout;
    _ = try f.typed(" qs");
    try testing.expect(f.panels.sessions.isOpen() and f.panels.cover());
    try f.until("paused_by", .panel);
    try f.listed("this session", @as(usize, 1), thisMany);
    try Instances.waitForNextSecond();
    const other = try f.in.start(&.{ "--rom", rom, "--speed", "1", "--name", "other" });
    try f.listed("the other session", @as(usize, 2), thisMany);

    _ = try f.typed("x");
    try testing.expect(f.panels.sessions.list.overlay.? == .confirm);
    try testing.expectEqual(Leave.end, (try f.key(.named(.enter))).leave.?);
    f.p.askEndForAll(2);
    try testing.expectEqual(2, f.panels.sessions.list.overlay.?.confirm.others);
    try testing.expectEqual(Leave.end_for_all, (try f.key(.named(.enter))).leave.?);
    try testing.expect(f.panels.sessions.isOpen());

    f.panels.sessions.list.cursor.sel = 1;
    _ = try f.typed("x");
    try testing.expectEqual(null, (try f.key(.named(.enter))).leave);
    try f.listed("the other session to end", @as(usize, 1), thisMany);
    const told: wait.Deadline = .start(testing.io, "the message that it ended");
    while (std.mem.find(u8, f.tl.written(), "info: Ended ") == null) : (try told.tick()) try f.pump();
    const all = f.panels.messages.entries.items;
    try testing.expectStringStartsWith(all[all.len - 1].head, "Ended ");
    try testing.expectStringStartsWith(f.p.modes.view().notice.?, "Ended ");

    const again = try f.in.start(&.{ "--rom", rom, "--speed", "1" });
    try testing.expect(!std.mem.eql(u8, &other, &again));
    try f.listed("the next session", @as(usize, 2), thisMany);
    f.panels.sessions.list.cursor.sel = 1;
    _ = try f.typed("a");
    try testing.expect(!f.panels.isOpen());
    var target = f.panels.sessions.takeTarget().?;
    defer target.deinit();
    try testing.expectEqualStrings(&again, target.meta.id);
    try f.settle();
    try f.until("paused", false);

    _ = try f.typed(" qs");
    try f.until("paused_by", .panel);
    try testing.expectEqual(Leave.detach, (try f.typed("d")).leave.?);
    try f.until("paused", false);
    try testing.expect(f.panels.sessions.isOpen());
}

test "p in the session explorer pauses the game shown and resumes it, which shows once the explorer is closed" {
    const stays = struct {
        fn ok(want: bool, items: []const client.Listed) bool {
            return items.len == 1 and items[0].state == .info and items[0].state.info.covered and items[0].state.info.staysPaused() == want;
        }
    }.ok;
    var f: Rig = undefined;
    try f.init(&.{ "--playable", "--rom", rom });
    defer f.deinit();
    try f.until("mode", .game);
    f.panels.sessions.list.here = f.entries.entries[0].id;
    f.panels.sessions.lister.timeout = wait.default_timeout;
    f.panels.sessions.lister.answer_timeout = wait.default_timeout;
    for ([_]bool{ true, false }) |want| {
        _ = try f.typed(" qs");
        try f.listed("the session, in a menu", !want, stays);
        _ = try f.typed("p");
        try f.listed("the pause to change", want, stays);
        _ = try f.key(.named(.escape));
        try testing.expect(!f.panels.isOpen());
        try f.settle();
        try f.until("paused", want);
    }
}

test "the session explorer over a run that is only watched doesn't pause it, and a stuck session doesn't hold up the list" {
    const logs = @import("../testing/logs.zig");
    const lv = logs.quiet();
    defer logs.restore(lv);
    var f: Rig = undefined;
    try f.init(&.{ "--rom", rom, "--speed", "1" });
    defer f.deinit();
    while (f.r.status == null) _ = try f.next();
    try testing.expect(f.p.modes.watching);
    try Instances.waitForNextSecond();
    _ = try f.in.start(&.{ "--rom", rom, "--speed", "1", "--option", testcore.hang_key ++ "=1" });
    _ = try f.typed(" qs");
    const one_stuck = struct {
        fn ok(_: void, items: []const client.Listed) bool {
            return items.len == 2 and items[0].state == .info and items[1].state == .unresponsive;
        }
    }.ok;
    try f.listed("a session that answers and one that doesn't", {}, one_stuck);
    try testing.expect(!f.p.paused(&f.r) and !f.r.status.?.paused);
    const before = f.r.status.?.stats.frame;
    while (f.r.status.?.stats.frame == before) _ = try f.next();
    _ = try f.typed(" ");
    try testing.expect(!f.panels.isOpen());
}

test "the prompt changes neither the mode nor the pause, is no panel, and has the keys to itself" {
    var f: Rig = undefined;
    try f.init(&.{ "--playable", "--rom", rom });
    defer f.deinit();
    try f.until("mode", .game);
    _ = try f.typed("l ");
    _ = try f.typed(":");
    const pal = &f.p.palette;
    try testing.expect(pal.is_open and f.p.view().palette == pal and f.p.asked == null);
    const released = f.p.modes.buttons(0);
    try testing.expectEqual(null, std.mem.findScalar(bool, &released, true));
    try testing.expect(f.p.view().mode == .game and f.p.view().menu == null and !f.panels.isOpen());
    const before = f.r.status.?.stats.frame;
    while (f.r.status.?.stats.frame == before) _ = try f.next();
    _ = try f.typed("l :i");
    try testing.expectEqualStrings("l :i", pal.typed.items);
    try testing.expectEqual(released, f.p.modes.buttons(0));
    _ = try f.key(.named(.escape));
    try testing.expect(!pal.is_open and f.p.view().palette == null and f.p.view().mode == .game);
    try testing.expect(!f.p.paused(&f.r) and f.r.status.?.panel_elsewhere == false);

    _ = try f.key(.named(.escape));
    try f.until("mode", .tui);
    _ = try f.typed(":");
    const ctrl_c: keys.Event = .{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } };
    try testing.expectEqual(null, (try f.key(ctrl_c)).leave);
    try testing.expect(!pal.is_open and f.p.view().box != null and f.p.view().mode == .tui);
    try testing.expectEqual(Leave.quit, (try f.key(ctrl_c)).leave.?);
}

test "keys typed while a command runs act once it has succeeded, and are dropped when it fails or Esc closes the prompt" {
    var f: Rig = undefined;
    try f.init(&.{ "--playable", "--paused", "--rom", rom });
    defer f.deinit();
    try f.until("paused", true);
    _ = try f.key(.named(.escape));
    try f.until("mode", .tui);
    const pal = &f.p.palette;
    const Ends = enum { succeeds, fails, escaped };
    for ([_]Ends{ .succeeds, .fails, .escaped }) |ends| {
        _ = try f.typed(":pause");
        pal.wait();
        _ = try f.typed(" :s");
        try testing.expectEqual(null, f.p.nextEarly(&f.r));
        switch (ends) {
            .succeeds => pal.close(),
            .fails => try f.p.refuse("no"),
            .escaped => _ = try f.key(.named(.escape)),
        }
        while (f.p.nextEarly(&f.r)) |in| _ = try f.p.handle(&f.r, in, 0);
        try testing.expectEqualStrings(switch (ends) {
            .succeeds => "s",
            .fails => "pause",
            .escaped => "",
        }, pal.typed.items);
        try testing.expectEqual(ends != .escaped, pal.is_open);
        if (pal.is_open) _ = try f.key(.named(.escape));
    }
}

test "the prompt over the message view: ':' opens it there, and Esc goes back to the view" {
    var f: Rig = undefined;
    try f.init(&.{ "--rom", rom, "--speed", "1" });
    defer f.deinit();
    while (f.r.status == null) _ = try f.next();
    try testing.expect(f.p.modes.watching);
    _ = try f.typed(":messages");
    _ = try f.key(.named(.enter));
    try testing.expect(f.panels.messages_view.is_open and !f.p.palette.is_open);
    _ = try f.typed(":pa");
    try testing.expect(f.p.palette.is_open and f.panels.messages_view.is_open);

    var screen: @import("../testing/TestScreen.zig") = .init(80, 24);
    const Nothing = struct {
        fn draw(_: *anyopaque, _: ?@import("../render/layout.zig").Rect, _: ?@import("../term/caps.zig").WinSize) anyerror!void {}
    };
    const under: Panels.Under = .{ .behind = .{ .ctx = &screen, .drawFn = Nothing.draw }, .live = true };
    try screen.feed((try f.panels.draw(under, f.p.view(), null)).?);
    var buf: [512]u8 = undefined;
    const g = f.panels.messages_view.frame.geom();
    try testing.expect(std.mem.find(u8, screen.line(&buf, g.firstRow() + g.bodyRows() - 2), "│ :pa ") != null);
    try testing.expectEqual(null, try f.panels.draw(under, f.p.view(), null));
    _ = try f.typed("u");
    try testing.expect((try f.panels.draw(under, f.p.view(), null)) != null);

    _ = try f.key(.named(.escape));
    try testing.expect(!f.p.palette.is_open and f.panels.messages_view.is_open);
    screen = .init(80, 24);
    try screen.feed((try f.panels.draw(under, f.p.view(), null)).?);
    try testing.expect(std.mem.find(u8, screen.line(&buf, g.firstRow() + g.bodyRows() - 2), ":pau") == null);
    _ = try f.key(.named(.escape));
    try testing.expect(!f.panels.isOpen());
}

test "commands from the prompt: an answer is a notice or opens the view, and a mistake or a refusal stays" {
    var f: Rig = undefined;
    try f.init(&.{ "--playable", "--paused", "--name", "bot", "--rom", rom });
    defer f.deinit();
    try f.until("paused", true);
    try f.expectSaid("step 5", "frame 5");
    try f.expectSaid("speed 2", "speed 2x");
    const id = f.r.session.id;
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings(try std.mem.print(&buf, ":step 5  \u{b7} {s} (bot)", .{id}), f.asked(0).head);
    try testing.expectEqualStrings("frame 5", f.asked(0).answer());

    try f.enter("input a b");
    const d: wait.Deadline = .start(testing.io, "the input");
    while (f.p.palette.running) : (try d.tick()) try f.pump();
    try testing.expectStringEndsWith(f.p.modes.view().notice.?, "; held until `input none`");
    try f.ran("input none");
    try testing.expect(std.mem.find(u8, f.p.modes.view().notice.?, "held") == null);

    try f.expectSaid(" step  5  ", "frame 10");
    try testing.expectStringStartsWith(f.asked(4).head, ":step  5  \u{b7} ");

    try f.expectRefused("speed 2\\ ", "must be");
    try f.expectRefused("step x", "<n> must be 1 to ");
    try f.expectRefused("save-state 1", "saving is off");
    try f.expectRefused("info @gone", "Session unknown: gone");
    try f.expectRefused("pause bot", "write 'pause @bot'");
    try f.expectRefused("ls @bot", "'ls' takes no session");
    try f.expectRefused("messages @bot", "'messages' takes no session");
    try f.expectRefused("spawn @bot", "'spawn' takes no session");
    try f.expectRefused("messages x", "unexpected argument 'x'");
    try f.expectRefused("ls --json", "'--json' is only for the command line");
    try f.expectRefused("raw", "'raw' is only for the command line");
    try f.expectRefused("spawn --playable", "spawn requires '--rom'");
    _ = try f.key(.named(.escape));

    try f.ran("info");
    try testing.expect(!f.p.palette.is_open and f.panels.messages_view.is_open);
    const all = f.panels.messages.entries.items;
    try testing.expect(!all[all.len - 1].command.?.folded);
    try testing.expectStringStartsWith(all[all.len - 1].answer(), "id       ");
    _ = try f.key(.named(.escape));
    try f.ran("messages");
    try testing.expect(f.panels.messages_view.is_open);
}

test "a key typed right after a command acts on what the command did" {
    var f: Rig = undefined;
    try f.init(&.{ "--playable", "--rom", rom });
    defer f.deinit();
    try f.until("mode", .game);
    for (0..10) |_| {
        _ = try f.typed(" :pause");
        _ = try f.key(.named(.enter));
        _ = try f.typed(".");
        try testing.expect(f.p.palette.running and f.p.early_len == 1);
        const d: wait.Deadline = .start(testing.io, "the pause");
        while (f.p.early_len > 0) : (try d.tick()) try f.pump();
        try testing.expect(f.p.paused(&f.r));
        try testing.expect((try f.untilReply(.step)) == .ok);
        try f.ran("pause");
        try testing.expect(!f.p.paused(&f.r));
    }
}

test "after Esc a command goes on: its answer is a notice, and a long one is in the messages" {
    var f: Rig = undefined;
    try f.init(&.{ "--playable", "--paused", "--rom", rom });
    defer f.deinit();
    try f.until("paused", true);
    for ([_][2][]const u8{ .{ "step 3", "frame 3" }, .{ "info", "info: answer in :messages" } }) |c| {
        f.p.modes.notice = null;
        try f.enter(c[0]);
        _ = try f.key(.named(.escape));
        try testing.expect(!f.p.palette.is_open);
        const d: wait.Deadline = .start(testing.io, c[0]);
        while (f.p.modes.view().notice == null) : (try d.tick()) try f.pump();
        try testing.expectEqualStrings(c[1], f.p.modes.view().notice.?);
        try testing.expect(!f.panels.cover());
    }

    try f.enter("step 1000000");
    _ = try f.key(.named(.escape));
    try testing.expectEqualStrings(Messages.running_text, f.asked(2).answer());
    const d: wait.Deadline = .start(testing.io, "the step to begin");
    while (f.r.status.?.stats.frame < 10) : (try d.tick()) try f.pump();
    try f.ran("pause");
    while (f.asked(2).command.?.running) : (try d.tick()) try f.pump();
    try testing.expectEqual(.err, f.asked(2).kind.?);
    try testing.expect(std.mem.find(u8, f.asked(2).answer(), "paused again before the step's last frame") != null);
}

test "a command for another session names it and leaves the one shown alone" {
    var f: Rig = undefined;
    try f.init(&.{ "--playable", "--paused", "--rom", rom });
    defer f.deinit();
    try f.until("paused", true);
    const other = try f.in.start(&.{ "--rom", rom, "--paused", "--name", "bot" });
    var buf: [128]u8 = undefined;
    try f.expectSaid("step @bot 7", try std.mem.print(&buf, "{s} (bot): frame 7", .{&other}));
    try f.expectRefused("save-state @bot 1", " (bot): ");
    try testing.expectEqual(0, f.r.status.?.stats.frame);
    try testing.expectEqualStrings(try std.mem.print(&buf, ":step @bot 7  \u{b7} {s} (bot)", .{&other}), f.asked(0).head);
}

test "Tab and '@' complete in the prompt, and Enter runs only what the text says" {
    var f: Rig = undefined;
    try f.init(&.{ "--playable", "--paused", "--name", "bot", "--rom", rom });
    defer f.deinit();
    try f.until("paused", true);
    _ = try f.in.start(&.{ "--rom", rom, "--paused", "--name", "9th" });
    const pal = &f.p.palette;
    pal.open();
    _ = try f.typed("st");
    _ = try f.key(.named(.tab));
    try testing.expectEqualStrings("step ", pal.typed.items);
    _ = try f.typed("@");
    const d: wait.Deadline = .start(testing.io, "the sessions");
    while (pal.offers == null) : (try d.tick()) try f.pump();
    try testing.expectEqual(2, pal.offers.?.items.len);
    try testing.expectEqualStrings("@bot", pal.offers.?.items[0].name);
    try testing.expectEqualStrings("step @", pal.typed.items);
    _ = try f.key(.named(.enter));
    try testing.expect(!pal.running and pal.said != null);
    try testing.expectEqualStrings("step @", pal.typed.items);
    _ = try f.typed("9");
    try testing.expectEqual(0, f.p.nextDeadline(0));
    try f.pump();
    try testing.expectEqualStrings("@9th", pal.offers.?.items[0].name);
    _ = try f.key(.named(.tab));
    try testing.expectEqualStrings("step @9th ", pal.typed.items);
    _ = try f.typed("4");
    _ = try f.key(.named(.enter));
    while (pal.running) : (try d.tick()) try f.pump();
    try testing.expectStringEndsWith(f.p.modes.view().notice.?, " (9th): frame 4");
    try testing.expectEqual(0, f.r.status.?.stats.frame);

    pal.open();
    _ = try f.typed("read-ram sa");
    _ = try f.key(.named(.tab));
    try testing.expectEqualStrings("read-ram sa", pal.typed.items);
    try testing.expect(f.p.nextDeadline(0) != null);
    while (f.p.completer.pending != null) : (try d.tick()) try f.pump();
    try testing.expectEqualStrings("read-ram save_ram ", pal.typed.items);

    pal.open();
    try f.pump();
    const looked_at = f.p.completer.version;
    _ = try f.p.handle(&f.r, .{ .paste = .start }, 0);
    for ("step @9") |c| {
        _ = try f.p.handle(&f.r, .{ .paste = .{ .char = c } }, 0);
        try testing.expectEqual(looked_at, f.p.completer.version);
    }
    while (pal.offers == null) : (try d.tick()) try f.pump();
    try testing.expectEqualStrings("@9th", pal.offers.?.items[0].name);
}

test "on the empty screen a command needs a session, and works with one" {
    var f: Rig = undefined;
    try f.init(&.{ "--paused", "--name", "bot", "--rom", rom });
    defer f.deinit();
    f.p.end();
    for ([_][2][]const u8{ .{ "step 4", "no session is shown; name one, as in 'step @<session>'" }, .{ "step @bot 4", "" } }) |c| {
        _ = try f.p.handle(null, .{ .key = .char(':') }, 0);
        for (c[0]) |x| _ = try f.p.handle(null, .{ .key = .char(x) }, 0);
        _ = try f.p.handle(null, .{ .key = .named(.enter) }, 0);
        const d: wait.Deadline = .start(testing.io, c[0]);
        while (f.p.palette.running) : (try d.tick()) _ = try f.p.tick(null, Io.Clock.awake.now(testing.io).nanoseconds);
        if (c[1].len == 0) break;
        try testing.expectStringStartsWith(f.p.palette.said.?, c[1]);
        _ = try f.p.handle(null, .{ .key = .named(.escape) }, 0);
    }
    try testing.expect(!f.p.palette.is_open);
    try testing.expectStringEndsWith(f.p.modes.view().notice.?, " (bot): frame 4");
}

test "scale and filter are handed over, with a session or without; a wrong value stays in the prompt" {
    var f: Rig = undefined;
    try f.init(&.{ "--playable", "--paused", "--name", "bot", "--rom", rom });
    defer f.deinit();
    try f.until("paused", true);
    const id = f.r.session.id[0..registry.id_len].*;
    for ([_]struct { []const u8, scale.Change }{
        .{ "scale fill", .{ .scale = .fill } },
        .{ "scale auto", .{ .scale = .auto } },
        .{ "scale 2", .{ .scale = .{ .times = 2 } } },
        .{ "scale 9x", .{ .scale = .{ .times = 9 } } },
        .{ "filter sharp", .{ .filter = .sharp } },
        .{ "filter nearest", .{ .filter = .nearest } },
        .{ "filter smooth", .{ .filter = .smooth } },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        try f.enter(c[0]);
        try testing.expect(f.p.palette.running);
        try testing.expectEqual(c[1], (try f.p.nextOrder(&f.r, id, 0)).?.look);
        f.p.modes.notice = null;
        try f.p.conclude(&f.r, true, "done", null, 0);
        try testing.expect(!f.p.palette.is_open);
        try testing.expectEqualStrings("done", f.p.modes.view().notice.?);
    }
    try f.enter("scale");
    try testing.expectEqual(scale.Part.scale, (try f.p.nextOrder(&f.r, id, 0)).?.tell_look);
    try f.p.conclude(&f.r, true, "scale fill", null, 0);
    try f.enter("filter");
    try testing.expectEqual(scale.Part.filter, (try f.p.nextOrder(null, null, 0)).?.tell_look);
    try f.p.conclude(null, true, "filter sharp", null, 0);

    try f.expectRefused("scale 0", "<scale> must be fill, auto or 1x to 9x; got '0'");
    try f.expectRefused("scale 10x", "<scale> must be fill, auto or 1x to 9x; got '10x'");
    try f.expectRefused("filter blurry", "<filter> must be sharp, nearest or smooth; got 'blurry'");
    try f.expectRefused("filter 2x", "<filter> must be ");
    try f.expectRefused("scale 2 x", "unexpected argument 'x'");
    try f.expectRefused("scale --json", "'--json' is only for the command line");
    try f.expectRefused("scale @bot", "'scale' takes no session");
    try testing.expect(!f.p.commands.hasOrder());
}

test "attach, detach and kill of the session shown are handed over, and a session shown no longer is killed by itself" {
    var f: Rig = undefined;
    try f.init(&.{ "--playable", "--paused", "--name", "bot", "--rom", rom });
    defer f.deinit();
    try f.until("paused", true);
    const id = f.r.session.id[0..registry.id_len].*;
    try f.expectRefused("attach", "attach requires '@<session>'");
    try f.expectRefused("attach bot", "write 'attach @bot'");
    try f.expectRefused("attach @", "@<session> must be an id");
    try f.expectRefused("attach @bot x", "unexpected argument 'x'");
    try f.expectRefused("attach @gone", "Session unknown: gone");
    try f.expectRefused("detach @bot", "'detach' takes no session");
    try f.expectRefused("detach x", "unexpected argument 'x'");

    try f.enter("attach @bot");
    try f.untilOrder();
    try testing.expectEqual(null, try f.p.nextOrder(&f.r, id, 0));
    try testing.expect(!f.p.palette.is_open);
    try testing.expectStringStartsWith(f.p.modes.view().notice.?, "Already shown");

    try f.enter("attach @bot");
    _ = try f.key(.named(.escape));
    try testing.expect(!f.p.commands.willAttach() and !f.p.palette.is_open);
    try testing.expectEqualStrings("cancelled", f.panels.messages.entries.items[f.panels.messages.entries.items.len - 1].answer());

    try f.enter("detach");
    try testing.expectEqual(id, (try f.p.nextOrder(&f.r, id, 0)).?.detach);
    try f.p.conclude(&f.r, true, "detached", null, 0);
    try f.enter("kill --force");
    try testing.expectEqual(Commands.Order.Kill{ .id = id, .force = true }, (try f.p.nextOrder(&f.r, id, 0)).?.kill);
    try f.p.conclude(&f.r, false, "no", null, 0);
    try testing.expect(f.p.palette.is_open and !f.p.palette.running);

    try f.enter("kill @bot --force");
    try f.untilOrder();
    try testing.expectEqual(null, try f.p.nextOrder(&f.r, null, 0));
    const d: wait.Deadline = .start(testing.io, "the kill");
    while (f.p.palette.running) : (try d.tick()) _ = try f.p.tick(null, Io.Clock.awake.now(testing.io).nanoseconds);
    try testing.expectEqualStrings("Ended testcore (session bot): killed @ 0", f.p.modes.view().notice.?);
    try f.in.waitForNone();
}
