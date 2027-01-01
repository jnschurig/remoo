const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const proto = @import("../control/proto.zig");
const registry = @import("../control/registry.zig");
const Link = @import("Link.zig");

const log = std.log.scoped(.client);

const Remote = @This();

const Commands = std.EnumSet(proto.Command);
const for_playing: Commands = .initMany(&.{ .join, .leave, .set_mode, .hold, .panel });

pub const Session = struct {
    id: []const u8 = "",
    name: ?[]const u8 = null,
    rom: []const u8 = "",
    core: []const u8 = "",
    system: ?[]const u8 = null,
    playable: bool = false,
    saves: ?[]const u8 = null,
    pid: u32 = 0,
};

pub const Event = union(enum) {
    ready,
    status: proto.Status,
    frame: proto.ShmFrame,
    audio: proto.Audio,
    reply: Link.Reply,
    exit: proto.Exit,
    ended: Link.End,
};

link: Link,
can_play: bool,
kept: std.heap.ArenaAllocator,
session: Session = .{},
commands: Commands = .empty,
joined: bool = false,
status: ?proto.Status = null,

pub fn open(gpa: Allocator, meta: *const registry.Metadata, can_play: bool, timeout: Io.Duration, now: i96) error{ OutOfMemory, SystemResources }!Remote {
    return .{ .link = try .open(gpa, meta, timeout, now), .can_play = can_play, .kept = .init(gpa) };
}

pub fn deinit(r: *Remote) void {
    r.link.deinit();
    r.kept.deinit();
    r.* = undefined;
}

pub fn has(r: *const Remote, cmd: proto.Command) bool {
    return r.commands.contains(cmd);
}

pub fn watchOnly(r: *const Remote) bool {
    return !r.session.playable or !for_playing.subsetOf(r.commands);
}

pub fn ask(r: *Remote, args: proto.Args) error{ OutOfMemory, Unsupported }!Link.Ticket {
    if (!r.has(args)) return error.Unsupported;
    return r.link.request(args);
}

pub fn askKnown(r: *Remote, args: proto.Args) Allocator.Error!?Link.Ticket {
    return r.ask(args) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Unsupported => {
            log.warn("the session doesn't know {t}", .{@as(proto.Command, args)});
            return null;
        },
    };
}

pub fn next(r: *Remote) Allocator.Error!?Event {
    while (try r.link.next()) |d| switch (d) {
        .ended => |end| return .{ .ended = end },
        .event => |e| switch (e) {
            .status => |s| {
                r.status = s;
                r.status.?.notice = null;
                r.status.?.notice_level = null;
                r.status.?.notice_result = false;
                return .{ .status = s };
            },
            .frame => |f| return .{ .frame = f },
            .audio => |a| return .{ .audio = a },
            .exit => |x| return .{ .exit = x },
            .ram => {},
        },
        .reply => |reply| if (try r.greet(reply)) |e| return e,
    };
    return null;
}

fn greet(r: *Remote, reply: Link.Reply) Allocator.Error!?Event {
    if (r.joined or r.status != null) return .{ .reply = reply };
    switch (reply.result) {
        .ok => |result| switch (result) {
            .hello => |h| {
                try r.keep(&h);
                if (!r.has(.join)) return r.watchWithoutJoining();
                _ = try r.link.request(.{ .join = .{ .can_play = r.can_play } });
            },
            .join => {
                r.joined = true;
                return .ready;
            },
            .info => |i| {
                r.status = .{
                    .paused = i.paused,
                    .speed = i.speed,
                    .aspect_ratio = i.aspect_ratio,
                    .core_fps = i.core_fps orelse i.fps,
                    .clients = 0,
                    .panel_elsewhere = false,
                    .stats = .{ .frame = i.frame, .fps = i.fps, .rebases = 0 },
                };
                return .ready;
            },
            else => return .{ .reply = reply },
        },
        .failed => |f| {
            if (reply.cmd == .join and f.known() == .unsupported) return r.watchWithoutJoining();
            if (reply.cmd != .join and reply.cmd != .info) return .{ .reply = reply };
            log.warn("the session refused {t}: {s}", .{ reply.cmd, f.message });
            r.link.hangUp(.refused);
        },
    }
    return null;
}

fn watchWithoutJoining(r: *Remote) Allocator.Error!?Event {
    log.info("the session takes no clients: only watching it", .{});
    r.commands = r.commands.differenceWith(for_playing);
    _ = try r.link.request(.{ .info = .{} });
    return null;
}

fn keep(r: *Remote, h: *const proto.Hello) Allocator.Error!void {
    const arena = r.kept.allocator();
    const m = &h.instance;
    r.session = .{
        .id = try arena.dupe(u8, m.id),
        .name = if (m.name) |n| try arena.dupe(u8, n) else null,
        .rom = try arena.dupe(u8, m.rom),
        .core = try arena.dupe(u8, m.core),
        .system = if (m.system) |s| try arena.dupe(u8, s) else null,
        .playable = m.playable,
        .saves = if (m.saves) |p| try arena.dupe(u8, p) else null,
        .pid = m.pid,
    };
    for (h.commands) |name| if (std.meta.stringToEnum(proto.Command, name)) |cmd| r.commands.insert(cmd);
}

const testing = std.testing;
const wait = @import("../testing/wait.zig");
const logs = @import("../testing/logs.zig");
const Instances = @import("../testing/Instances.zig");
const Peer = @import("../testing/Peer.zig");
const Level = @import("../ui/common.zig").Level;
const Driven = @import("../testing/Driven.zig");
const rom = @import("test_options").testcore_rom;

test "a player's client of a real session, from joining to the end of it" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const id = try in.start(&.{ "--playable", "--rom", rom, "--name", "mine" });
    var entries = try in.list();
    defer entries.deinit();

    var r: Remote = try .open(testing.allocator, &entries.entries[0].meta, true, wait.default_timeout, Io.Clock.awake.now(testing.io).nanoseconds);
    defer r.deinit();
    var d: Driven = try .init(&r);
    defer d.deinit();
    try d.until(.ready);
    try testing.expectEqualStrings(&id, r.session.id);
    try testing.expectEqualStrings("mine", r.session.name.?);
    try testing.expect(r.joined and !r.watchOnly());
    _ = try d.until(.status);
    try testing.expectEqual(1, r.status.?.clients);
    try testing.expectEqual(proto.Mode.game, r.status.?.mode.?);

    try testing.expect((try d.reply(.{ .hold = .{ .port = 0, .buttons = .of(&.{.a}) } })) == .ok);
    try testing.expect((try d.reply(.{ .set_mode = .{ .mode = .tui } })).ok.set_mode.paused);
    try d.untilStatus("mode", .tui);
    try testing.expectEqual(proto.Status.PausedBy.mode, r.status.?.paused_by.?);
    try testing.expectEqual(proto.ErrorCode.invalid_state, (try d.reply(.{ .hold = .{ .port = 0, .buttons = .of(&.{}) } })).failed.known().?);

    _ = try r.ask(.{ .attach = .{ .fps = 60 } });
    _ = try r.ask(.{ .step = .{ .n = 1 } });
    const frame = try d.until(.frame);
    try testing.expect(frame.width > 0);

    try testing.expect((try d.reply(.{ .leave = .{ .end = true } })).ok.leave.ended);
    try testing.expectEqual(proto.ExitReason.quit, (try d.until(.exit)).reason);
    const end = while (true) switch (try d.next()) {
        .ended => |e| break e,
        else => {},
    };
    try testing.expectEqual(proto.ExitReason.quit, end.exit.reason);
    try testing.expectEqual(null, try r.next());
    try in.waitForNone();
}

const hello_start = "{\"id\":1,\"ok\":true,\"result\":{\"protocol\":1,\"remoo\":\"9\",\"instance\":{\"id\":\"abcdef\",\"pid\":7,\"kind\":\"run\",\"playable\":true,\"protocol\":1,\"remoo\":\"9\",\"rom\":\"/a\",\"core\":\"c\",\"started\":1,\"socket\":\"s\"},\"commands\":";
const info_reply = "\"ok\":true,\"result\":{\"id\":\"abcdef\",\"name\":null,\"pid\":7,\"kind\":\"run\",\"detached\":true,\"rom\":\"/a\",\"core\":\"c\",\"system\":null,\"frame\":5,\"frame_limit\":null,\"progress\":null,\"paused\":true,\"covered\":false,\"speed\":2,\"fps\":50,\"uptime\":1,\"viewers\":0,\"you_attached\":false,\"persist\":null,\"spaces\":[],\"transports\":[]}}\n";

test "a session without the player's commands is only watched" {
    var p: Peer = undefined;
    try p.init();
    defer p.deinit();
    var r: Remote = try .open(testing.allocator, &p.meta(), true, wait.default_timeout, 0);
    defer r.deinit();
    try p.accept(&r.link);
    try p.expect(&r.link, "\"cmd\":\"hello\"");
    try p.say(&r.link, hello_start ++ "[\"hello\",\"info\",\"attach\",\"later\"]}}\n");
    try testing.expectEqual(null, try r.next());
    try p.expect(&r.link, "{\"id\":2,\"cmd\":\"info\"}");
    try p.say(&r.link, "{\"id\":2," ++ info_reply);
    try testing.expectEqual(Event.ready, (try r.next()).?);
    try testing.expect(r.watchOnly() and !r.joined and r.session.playable);
    try testing.expect(r.status.?.paused);
    try testing.expectEqual(50, r.status.?.core_fps);
    try testing.expectError(error.Unsupported, r.ask(.{ .hold = .{ .port = 0, .buttons = .{} } }));
    try testing.expectEqual(3, try r.ask(.{ .attach = .{ .fps = 60 } }));
}

test "a session that takes no clients is only watched; one that is ending says so" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    const commands = "[\"hello\",\"info\",\"attach\",\"join\",\"leave\",\"set_mode\",\"hold\",\"panel\"]}}\n";
    for ([_][]const u8{ "unsupported", "invalid_state" }, 0..) |code, i| {
        var p: Peer = undefined;
        try p.init();
        defer p.deinit();
        var r: Remote = try .open(testing.allocator, &p.meta(), false, wait.default_timeout, 0);
        defer r.deinit();
        try p.accept(&r.link);
        try p.expect(&r.link, "\"cmd\":\"hello\"");
        try p.say(&r.link, hello_start ++ commands);
        try testing.expectEqual(null, try r.next());
        try p.expect(&r.link, "{\"id\":2,\"cmd\":\"join\",\"can_play\":false}");
        const refusal = try testing.allocator.print("{{\"id\":2,\"ok\":false,\"error\":{{\"code\":\"{s}\",\"message\":\"no\"}}}}\n", .{code});
        defer testing.allocator.free(refusal);
        try p.say(&r.link, refusal);
        if (i == 0) {
            try testing.expectEqual(null, try r.next());
            try p.expect(&r.link, "{\"id\":3,\"cmd\":\"info\"}");
            try testing.expect(r.watchOnly());
        } else try testing.expectEqual(Link.End.refused, (try r.next()).?.ended);
    }
}

test "a notice is passed on once, with a missing or unknown level as info and a missing result as none, and the kept status has none" {
    var p: Peer = undefined;
    try p.init();
    defer p.deinit();
    var r: Remote = try .open(testing.allocator, &p.meta(), true, wait.default_timeout, 0);
    defer r.deinit();
    try p.accept(&r.link);
    const levels = [_]struct { []const u8, Level, bool }{
        .{ "", .info, false },
        .{ "\"notice_result\":true,", .info, true },
        .{ "\"notice_level\":\"info\",\"notice_result\":false,", .info, false },
        .{ "\"notice_level\":null,", .info, false },
        .{ "\"notice_level\":\"info\",", .info, false },
        .{ "\"notice_level\":\"warning\",", .warning, false },
        .{ "\"notice_level\":\"error\",", .err, false },
        .{ "\"notice_level\":\"later\",", .info, false },
        .{ "\"notice_level\":[3],", .info, false },
    };
    for (levels) |l| {
        const line = try testing.allocator.print("{{\"event\":\"status\",\"mode\":\"tui\",\"paused\":true,\"paused_by\":\"mode\",\"speed\":\"max\",\"aspect_ratio\":1.5,\"core_fps\":60,\"clients\":2,\"panel_elsewhere\":true,\"sound\":\"elsewhere\",\"saving\":{{\"sram\":null,\"state\":true,\"off\":null}},\"notice\":\"Saved slot 3\",{s}\"stats\":{{\"frame\":9,\"fps\":60,\"rebases\":0}},\"later\":[1]}}\n", .{l[0]});
        defer testing.allocator.free(line);
        try p.say(&r.link, line);
        const s = (try r.next()).?.status;
        try testing.expectEqualStrings("Saved slot 3", s.notice.?);
        try testing.expectEqual(l[1], s.level());
        try testing.expectEqual(l[2], s.notice_result);
        try testing.expectEqual(null, r.status.?.notice);
        try testing.expectEqual(null, r.status.?.notice_level);
        try testing.expect(!r.status.?.notice_result);
    }
    try testing.expectEqual(proto.Status.SoundPlace.elsewhere, r.status.?.sound.?);
}
