const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Config = @import("../config/Config.zig");
const Events = @import("../play/Events.zig");
const Input = @import("../gamepad/input.zig").Input;
const Ports = @import("../gamepad/Ports.zig");
const Reader = @import("../gamepad/Reader.zig");
const Warnings = @import("../gamepad/Warnings.zig");
const mappings = @import("../gamepad/mappings.zig");
const map = @import("../controls/map.zig");
const sdl = @import("../gamepad/sdl.zig");
const fs_reason = @import("../fs/reason.zig");
const text = @import("../term/text.zig");

const log = std.log.scoped(.gamepad);

const Gamepads = @This();

reader: ?Reader = null,
known: Known = .{},
scanned: bool = false,
failed: ?Warnings.Text = null,

pub const Options = struct {
    config: Config.Gamepad,
    source: Reader.Source,
    config_dir: ?[]const u8,
    waker: Events.Waker,
};

pub const News = union(enum) {
    connected: Pad,
    disconnected: Pad,
    input: struct { port: ?u8, input: Input, change: Reader.Event.Change },
    first_scan_done,
    warning: Warnings.Text,
};

pub const Pad = struct {
    identity: Ports.Identity,
    port: ?u8,
};

pub fn start(gpa: Allocator, io: Io, opts: Options) Allocator.Error!Gamepads {
    if (!opts.config.enabled) {
        log.info("off (input.gamepad.enabled)", .{});
        return .{};
    }
    const path = if (opts.config_dir) |d| try Io.Dir.path.join(gpa, &.{ d, mappings.file_name }) else null;
    defer if (path) |p| gpa.free(p);
    const reader = Reader.start(gpa, io, .{
        .source = opts.source,
        .thresholds = opts.config.thresholds(),
        .mappings_path = path,
        .waker = opts.waker,
    }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => {
            var failed: Warnings.Text = .{};
            failed.set("Gamepads are off: {s}", .{fs_reason.of(err)});
            return .{ .failed = failed };
        },
    };
    return .{ .reader = reader };
}

pub fn stop(g: *Gamepads) void {
    if (g.reader) |r| r.stop();
    g.* = undefined;
}

pub fn setActive(g: *const Gamepads, active: bool) void {
    if (g.reader) |r| r.setActive(active);
}

pub fn next(g: *Gamepads) ?News {
    if (g.failed) |w| {
        g.failed = null;
        return .{ .warning = w };
    }
    const r = g.reader orelse return null;
    while (r.next()) |e| if (g.known.take(e)) |news| {
        if (news == .first_scan_done) g.scanned = true;
        return news;
    };
    return null;
}

pub fn anyConnected(g: *const Gamepads) bool {
    for (&g.known.pads) |*slot| if (slot.* != null) return true;
    return false;
}

pub const Notice = struct {
    pad: *const Pad,
    what: enum { connected, disconnected },
    mapping: ?*const map.Mapping,

    pub fn format(n: Notice, w: *Io.Writer) Io.Writer.Error!void {
        const name = n.pad.identity.name.slice();
        try w.print("{f}", .{text.escaped(if (name.len > 0) name else "Gamepad")});
        const port = n.pad.port orelse return switch (n.what) {
            .connected => w.print(": not used, {d} gamepads at most", .{map.max_controllers}),
            .disconnected => w.writeAll(" disconnected"),
        };
        switch (n.what) {
            .connected => try w.print(": controller {d}", .{port + 1}),
            .disconnected => return w.print(" disconnected (controller {d})", .{port + 1}),
        }
        const m = n.mapping orelse return;
        if (port < m.len) return;
        const most = m.system.maxCount();
        if (port >= most) return w.print(", but this system has only {d}", .{most});
        try w.writeAll(", not set up");
    }
};

const Known = struct {
    ports: Ports = .{},
    pads: [Reader.max_pads]?Entry = @splat(null),

    const Entry = struct { id: sdl.Id, pad: Pad };

    fn take(k: *Known, event: Reader.Event) ?News {
        switch (event) {
            .connected => |c| {
                const pad: Pad = .{ .identity = c.identity, .port = k.ports.connect(c.identity) };
                const slot = for (&k.pads) |*slot| {
                    if (slot.* == null) break slot;
                } else unreachable;
                slot.* = .{ .id = c.pad, .pad = pad };
                return .{ .connected = pad };
            },
            .disconnected => |id| {
                const slot = k.find(id);
                const pad = slot.*.?.pad;
                slot.* = null;
                if (pad.port) |n| k.ports.disconnect(n);
                return .{ .disconnected = pad };
            },
            .input => |i| return .{ .input = .{ .port = k.find(i.pad).*.?.pad.port, .input = i.input, .change = i.change } },
            .first_scan_done => return .first_scan_done,
            .warning => |w| return .{ .warning = w },
        }
    }

    fn find(k: *Known, id: sdl.Id) *?Entry {
        for (&k.pads) |*slot| if (slot.*) |*e| if (e.id == id) return slot;
        unreachable;
    }
};

const testing = std.testing;

fn connect(k: *Known, id: u32, name: []const u8) Pad {
    return k.take(.{ .connected = .{ .pad = @fromBackingInt(@intCast(id)), .identity = .init(.{ .name = name }) } }).?.connected;
}

fn portOf(k: *Known, id: u32) ?u8 {
    return k.take(.{ .input = .{ .pad = @fromBackingInt(@intCast(id)), .input = .south, .change = .pressed } }).?.input.port;
}

test "inputs carry the controller number their gamepad got, also after it reconnects" {
    var k: Known = .{};
    try testing.expectEqual(0, connect(&k, 11, "One").port);
    try testing.expectEqual(1, connect(&k, 12, "Two").port);
    try testing.expectEqual(1, portOf(&k, 12));
    const gone = k.take(.{ .disconnected = @fromBackingInt(@intCast(11)) }).?.disconnected;
    try testing.expectEqual(0, gone.port);
    try testing.expectEqual(1, portOf(&k, 12));
    try testing.expectEqual(0, connect(&k, 13, "One").port);
    try testing.expectEqual(0, portOf(&k, 13));
}

test "as many gamepads as the reader opens fit, those past the last controller without a number" {
    var k: Known = .{};
    for (0..Reader.max_pads) |i| {
        const want: ?u8 = if (i < map.max_controllers) @intCast(i) else null;
        try testing.expectEqual(want, connect(&k, @intCast(i + 1), "Same").port);
        try testing.expectEqual(want, portOf(&k, @intCast(i + 1)));
    }
    try testing.expectEqual(null, k.take(.{ .disconnected = @fromBackingInt(@intCast(Reader.max_pads)) }).?.disconnected.port);
}

test "notices name the gamepad and its controller, and say when it can't play" {
    const Case = struct { []const u8, ?u8, @FieldType(Notice, "what"), ?map.System, []const u8 };
    for ([_]Case{
        .{ "DualSense", 0, .connected, .snes, "DualSense: controller 1" },
        .{ "DualSense", 1, .connected, .snes, "DualSense: controller 2" },
        .{ "DualSense", 4, .connected, .snes, "DualSense: controller 5, not set up" },
        .{ "DualSense", 5, .connected, .snes, "DualSense: controller 6, but this system has only 5" },
        .{ "DualSense", 1, .connected, .gb, "DualSense: controller 2, not set up" },
        .{ "DualSense", 2, .connected, .gb, "DualSense: controller 3, but this system has only 2" },
        .{ "DualSense", 2, .connected, null, "DualSense: controller 3" },
        .{ "DualSense", null, .connected, .snes, "DualSense: not used, 8 gamepads at most" },
        .{ "DualSense", 2, .disconnected, .gb, "DualSense disconnected (controller 3)" },
        .{ "DualSense", null, .disconnected, null, "DualSense disconnected" },
        .{ "", 0, .connected, null, "Gamepad: controller 1" },
    }) |c| {
        const pad: Pad = .{ .identity = .init(.{ .name = c[0] }), .port = c[1] };
        const mapping: ?map.Mapping = if (c[3]) |s| s.defaults() else null;
        try testing.expectFmt(c[4], "{f}", .{Notice{ .pad = &pad, .what = c[2], .mapping = if (mapping) |*m| m else null }});
    }
}

test "a controller added in the controls screen needs no caveat" {
    var m = map.System.gb.defaults();
    try m.addController();
    const pad: Pad = .{ .identity = .init(.{ .name = "DualSense" }), .port = 1 };
    try testing.expectFmt("DualSense: controller 2", "{f}", .{Notice{ .pad = &pad, .what = .connected, .mapping = &m }});
}
