const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const proto = @import("../control/proto.zig");
const keys = @import("../term/keys.zig");
const map = @import("../controls/map.zig");
const Store = @import("../controls/Store.zig");
const States = @import("../saves/States.zig");
const text = @import("../term/text.zig");
const Modes = @import("../play/Modes.zig");
const Link = @import("Link.zig");
const Remote = @import("Remote.zig");

const log = std.log.scoped(.client);

const Player = @This();

pub const Leave = enum { quit, end, end_for_all, detach };

pub const Outcome = struct {
    leave: ?Leave = null,
    recheck_keyboard: bool = false,
    toggle_stats: bool = false,
    force_present: bool = false,
    redraw: bool = false,
    audio: ?Modes.AudioCmd = null,
    unavailable: bool = false,
};

const max_notice = 512;

const Asked = struct { ticket: Link.Ticket, paused: bool };

modes: Modes,
fx: Modes.Effects = .{},
controls: *const Store,
asked: ?Asked = null,
answered: ?bool = null,
passed_over: bool = false,
slots: [9]States.Slot = @splat(.empty),
shown: [max_notice]u8 = undefined,

pub fn init(modes: Modes.Config, controls: *const Store) Player {
    var cfg = modes;
    cfg.of_session = true;
    return .{ .modes = .init(cfg), .controls = controls };
}

pub fn take(p: *Player, r: *const Remote, event: Remote.Event) void {
    switch (event) {
        .ready => {
            const system: map.System = .named(r.session.system);
            p.modes.config.mapping = p.controls.mapping(system);
            p.modes.config.game_name = Io.Dir.path.stem(r.session.rom);
            log.info("controls: {t}", .{system});
            if (r.watchOnly()) p.modes.watch();
            if (!r.joined) p.follow(r, null);
        },
        .status => {
            p.answered = null;
            if (p.asked == null) p.follow(r, null) else p.passed_over = true;
        },
        .reply => |reply| {
            if (reply.cmd == .list_states) return p.takeSlots(reply.result);
            const asked = p.asked orelse return;
            if (reply.ticket != asked.ticket) return;
            p.asked = null;
            defer p.passed_over = false;
            const done: ?@FieldType(proto.Result, "set_mode") = if (reply.result == .ok and reply.result.ok == .set_mode) reply.result.ok.set_mode else null;
            if (reply.result == .ok) p.answered = if (done) |d| d.paused else asked.paused;
            const mode: ?proto.Mode = if (done) |d| d.mode else null;
            if (mode != null or p.passed_over or reply.result == .failed) p.follow(r, mode);
        },
        else => {},
    }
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

pub fn showNotice(p: *Player, notice: []const u8, now: i96) void {
    var w: Io.Writer = .fixed(&p.shown);
    if (p.modes.notice) |old| {
        const at = @intFromPtr(old.text.ptr);
        const ours = at >= @intFromPtr(&p.shown) and at < @intFromPtr(&p.shown) + p.shown.len;
        if (!ours) w.print("{s}; ", .{text.utf8Cut(old.text, p.shown.len / 2)}) catch unreachable;
    }
    w.writeAll(text.utf8Cut(notice, p.shown.len - w.end)) catch unreachable;
    p.modes.showNotice(w.buffered(), now);
}

fn follow(p: *Player, r: *const Remote, newer: ?proto.Mode) void {
    const st = r.status orelse return;
    const held = if (newer != null and !p.passed_over) p.modes.held_pause else st.paused_by == .pause;
    p.modes.follow(newer orelse st.mode orelse p.modes.mode, held);
}

pub fn paused(p: *const Player, r: *const Remote) bool {
    if (p.asked) |a| return a.paused;
    if (p.answered) |was| return was;
    return if (r.status) |s| s.paused else false;
}

pub fn handle(p: *Player, r: *Remote, in: keys.Input, now: i96) Allocator.Error!Outcome {
    if (r.status == null and !(in == .key and in.key.isCtrlC())) return .{};
    p.modes.handle(in, now, p.paused(r), &p.fx);
    return p.apply(r);
}

pub fn tick(p: *Player, r: *Remote, now: i96) Allocator.Error!Outcome {
    p.modes.tick(now, &p.fx);
    return p.apply(r);
}

pub fn apply(p: *Player, r: *Remote) Allocator.Error!Outcome {
    defer p.fx.clear();
    var out: Outcome = .{};
    for (p.fx.slice()) |e| switch (e) {
        .engine => |cmd| switch (cmd) {
            .set_input => |in| _ = try ask(r, .{ .hold = .{ .port = in.port, .buttons = .{ .down = in.buttons } } }),
            .pause => try p.askPause(r, .{ .pause = .{} }, true),
            .@"resume" => try p.askPause(r, .{ .@"resume" = .{} }, false),
            .step => _ = try ask(r, .{ .step = .{ .n = 1 } }),
            .faster => _ = try ask(r, .{ .set_speed = .{ .step = .faster } }),
            .slower => _ = try ask(r, .{ .set_speed = .{ .step = .slower } }),
            .reset_speed => _ = try ask(r, .{ .set_speed = .{ .speed = .{ .value = .{ .x = 1 } } } }),
            .reset => _ = try ask(r, .{ .reset = .{} }),
            else => unreachable,
        },
        .set_mode => |m| try p.askPause(r, .{ .set_mode = .{ .mode = m.mode, .stay_paused = m.stay_paused } }, m.mode == .tui or p.modes.held_pause),
        .can_play => |can| {
            r.can_play = can;
            if (r.has(.join)) _ = try ask(r, .{ .join = .{ .can_play = can } });
            const alone = if (r.status) |s| s.clients <= 1 else false;
            if (!can and alone and !r.watchOnly() and !p.paused(r)) try p.askPause(r, .{ .pause = .{} }, true);
        },
        .layers_changed => out.redraw = true,
        .toggle_stats => out.toggle_stats = true,
        .force_present => out.force_present = true,
        .recheck_keyboard => out.recheck_keyboard = true,
        .quit => out.leave = .quit,
        .end_session => out.leave = .end,
        .end_for_all => out.leave = .end_for_all,
        .detach => out.leave = .detach,
        .state => |cmd| switch (cmd) {
            .save_slot => |n| _ = try ask(r, .{ .save_state = .{ .slot = .{ .n = n } } }),
            .load_slot => |n| _ = try ask(r, .{ .load_state = .{ .slot = .{ .n = n } } }),
            .quick_save => _ = try ask(r, .{ .save_state = .{ .slot = .{ .named = .quick } } }),
            .quick_load => _ = try ask(r, .{ .load_state = .{ .slot = .{ .named = .quick } } }),
            .read_slots => _ = try ask(r, .{ .list_states = .{} }),
            .open_explorer => out.unavailable = true,
        },
        .audio => |cmd| out.audio = cmd,
        .sync, .open_controls => out.unavailable = true,
        .open_browser, .close_game => unreachable,
    };
    return out;
}

fn askPause(p: *Player, r: *Remote, args: proto.Args, then_paused: bool) Allocator.Error!void {
    const ticket = try ask(r, args) orelse return;
    p.asked = .{ .ticket = ticket, .paused = then_paused };
}

fn ask(r: *Remote, args: proto.Args) Allocator.Error!?Link.Ticket {
    return r.ask(args) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Unsupported => {
            log.warn("the session doesn't know {t}", .{@as(proto.Command, args)});
            return null;
        },
    };
}

const testing = std.testing;
const wait = @import("../testing/wait.zig");
const Instances = @import("../testing/Instances.zig");
const Driven = @import("../testing/Driven.zig");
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
    controls: Store,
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
        f.controls = .init(&f.cfg, null);
        f.p = .init(.{ .path = .kitty }, &f.controls);
    }

    fn deinit(f: *Rig) void {
        f.cfg.deinit();
        f.d.deinit();
        f.r.deinit();
        f.entries.deinit();
        f.in.killAll();
        f.in.deinit();
    }

    fn next(f: *Rig) !Remote.Event {
        const e = try f.d.next();
        f.p.take(&f.r, e);
        if (e == .status) if (e.status.notice) |n| f.p.showNotice(n, 0);
        return e;
    }

    fn until(f: *Rig, comptime field: []const u8, want: @FieldType(proto.Status, field)) !void {
        while (f.r.status == null or f.p.asked != null or !std.meta.eql(@field(f.r.status.?, field), want)) _ = try f.next();
    }

    fn untilNotice(f: *Rig, want: []const u8) !void {
        while (!std.mem.eql(u8, f.p.modes.view().notice orelse "", want)) {
            const e = f.next() catch |err| {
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

test "a player's switches and pauses reach the session, and the session's reach the player" {
    var f: Rig = undefined;
    try f.init(&.{ "--playable", "--rom", rom });
    defer f.deinit();
    try testing.expectEqual(Outcome{}, try f.key(.named(.escape)));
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

    try f.in.expectCtl(&.{"pause"}, 0, "");
    try f.until("paused_by", .pause);
    try testing.expect(f.p.modes.view().held_pause and f.p.paused(&f.r));
    const before = f.r.status.?.stats.frame;
    _ = try f.key(.char('.'));
    while (f.r.status.?.stats.frame == before) f.p.take(&f.r, try f.d.next());
    try testing.expectEqual(before + 1, f.r.status.?.stats.frame);
}

test "a terminal that stops reporting key releases pauses the game of its only client" {
    const logs = @import("../testing/logs.zig");
    const lv = logs.quiet();
    defer logs.restore(lv);
    var f: Rig = undefined;
    try f.init(&.{ "--playable", "--rom", rom });
    defer f.deinit();
    try f.until("mode", .game);
    f.p.modes.switchToDisabled(f.p.paused(&f.r), &f.p.fx);
    _ = try f.p.apply(&f.r);
    try f.until("paused_by", .pause);
    try testing.expectEqual(proto.Mode.game, f.r.status.?.mode.?);
    try testing.expectEqual(proto.Mode.tui, f.p.modes.view().mode);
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
    try f.untilNotice("slot 4 is empty");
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
    try f.untilNotice("no quick save");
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
        .{ .dir = "saves", .option = testcore.serialize_key ++ "=off", .why = "this core doesn't support save states" },
        .{ .dir = "file/saves", .option = testcore.serialize_key ++ "=on", .why = "saving is off (see the log)" },
    };
    for (cases) |c| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "file", .data = "" });
        var f: Rig = undefined;
        try f.startPaused(&tmp, c.dir, &.{ "--option", c.option });
        defer f.deinit();
        for ([_][]const u8{ "save", "load" }) |verb| {
            var buf: [96]u8 = undefined;
            _ = try f.typed(if (verb[0] == 's') " s1" else " l1");
            try f.untilNotice(try std.mem.print(&buf, "Can't {s}: {s}", .{ verb, c.why }));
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

test "the framerate menu stays open: speed, pause and step; the audio menu's keys stay with the client" {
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
}

test "a notice is shown after one that isn't the session's, and replaces one that is" {
    var cfg: Config = try .init(testing.allocator);
    defer cfg.deinit();
    const controls: Store = .init(&cfg, null);
    var p: Player = .init(.{ .path = .kitty }, &controls);
    p.modes.showNotice("config.lua: unknown key x", 0);
    p.showNotice("first", 0);
    try testing.expectEqualStrings("config.lua: unknown key x; first", p.modes.view().notice.?);
    p.showNotice("second", 0);
    try testing.expectEqualStrings("second", p.modes.view().notice.?);
    p.modes.showNotice(rep("é", 400), 0);
    p.showNotice(rep("ü", 400), 0);
    try testing.expect(std.unicode.utf8ValidateSlice(p.modes.view().notice.?));
}
