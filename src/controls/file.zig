const std = @import("std");
const Writer = std.Io.Writer;
const map = @import("map.zig");
const keyname = @import("../config/keyname.zig");
const lua = @import("../config/lua.zig");
const inputs = @import("../gamepad/input.zig");
const Input = inputs.Input;

pub const name = "controls.lua";

pub const header =
    \\-- controls.lua: game controls remapped in remoo's controls screen.
    \\--
    \\-- remoo writes this file. config.lua loads it with
    \\--
    \\--   controls = require "controls"
    \\--
    \\-- and removing that line stops these remaps from applying. You can edit
    \\-- the values by hand, but comments other than this header are lost when
    \\-- remoo saves.
    \\
;

pub fn write(w: *Writer, saved: *const map.Saved) Writer.Error!void {
    try w.writeAll(header);
    try w.writeByte('\n');
    if (saved.empty()) return w.writeAll("return {}\n");
    try w.writeAll("return {\n");
    if (saved.global) |*g| {
        try w.writeAll("  global = ");
        try writeGlobal(w, g);
        try w.writeAll(",\n");
    }
    for (std.enums.values(map.System)) |s| if (saved.get(s)) |*m| try writeSystem(w, "", s, m);
    try w.writeAll("}\n");
}

const pad_example =
    \\--   pad = { up = "dpup", down = "dpdown", left = "dpleft", right = "dpright",
    \\--           a = "east", b = "south", x = "north", y = "west",
    \\--           l = "l1", r = "r1", start = "start", select = "select" }
    \\
;

pub fn template(w: *Writer, leader: keyname.Key, mode_key: keyname.Key) Writer.Error!void {
    try w.writeAll(header);
    try w.writeAll(
        \\
        \\-- Each system is a list of controllers (controller 1 is the first), each
        \\-- with a `keys` table of button = key. A system given here replaces its
        \\-- defaults wholesale: a button left out is unbound. Systems and how many
        \\-- controllers each can have:
        \\
    );
    for (std.enums.values(map.System)) |s| {
        try w.print("--   {t}: 1 to {d} (", .{ s, s.maxCount() });
        for (s.buttons(), 0..) |b, i| try w.print("{s}{t}", .{ if (i == 0) "" else " ", b });
        try w.writeAll(")\n");
    }
    try w.print(
        \\--
        \\-- Key names: one character ("k", ";"), space, enter, tab, backspace, up,
        \\-- down, left, right, home, end, pageup, pagedown, insert, delete, f1 to
        \\-- f12, lshift, rshift. Reserved, never bound: esc, ctrl-c, the leader
        \\-- (input.leader, {f} by default), the mode key (input.mode_key, {f} by
        \\-- default) and the speed keys + = - 0.
        \\--
        \\-- A controller can also have a `pad` table of button = gamepad input, each
        \\-- input on one button. No gamepad button is bound until you bind it, such as
        \\--
        \\
    , .{ leader, mode_key });
    try w.writeAll(pad_example);
    try w.writeAll(
        \\--
        \\-- A left stick direction that isn't bound acts as the d-pad's. Gamepad
        \\-- inputs, named by position, so they mean the same on every brand:
        \\--
        \\
    );
    try writeWrapped(w, inputs.positions);
    try w.writeAll(
        \\--
        \\-- On a gamepad that remoo has no layout for: j01 to j32 for its buttons,
        \\-- axis1- and axis1+ to axis8+, and hat1-up, -right, -down and -left to
        \\-- hat4-left. Those numbers fit only that model, on this operating system.
        \\--
        \\-- `global` gives gamepad inputs to remoo's own functions, for every system.
        \\-- They win over game buttons. None is bound until you bind it, such as
        \\--
        \\--   global = { pad = { mode = "r3", pause = "l3" } },
        \\--
        \\-- where `mode` switches between game mode and TUI mode. Functions:
        \\--
        \\
    );
    try writeWrapped(w, std.enums.values(map.Function));
    try w.writeAll(
        \\--
        \\-- Every system's defaults, commented out: uncomment one to start from it.
        \\return {
        \\
    );
    for (std.enums.values(map.System), 0..) |s, i| {
        if (i > 0) try w.writeAll("\n");
        const d = s.defaults();
        try writeSystem(w, "-- ", s, &d);
    }
    try w.writeAll("}\n");
}

fn writeWrapped(w: *Writer, all: anytype) Writer.Error!void {
    const width = 76;
    var col: usize = 0;
    for (all) |v| {
        const n = if (@TypeOf(v) == Input) v.configName() else @tagName(v);
        if (col + 1 + n.len > width) {
            try w.writeByte('\n');
            col = 0;
        }
        try w.print("{s}{s}", .{ if (col == 0) "--   " else " ", n });
        col += n.len + @as(usize, if (col == 0) 5 else 1);
    }
    try w.writeByte('\n');
}

fn writeSystem(w: *Writer, comment: []const u8, s: map.System, m: *const map.Mapping) Writer.Error!void {
    try w.print("  {s}{t} = {{\n", .{ comment, s });
    for (0..m.len) |port| {
        try w.print("  {s}  ", .{comment});
        try writeController(w, m, @intCast(port));
        try w.writeAll(",\n");
    }
    try w.print("  {s}}},\n", .{comment});
}

pub fn writeController(w: *Writer, m: *const map.Mapping, port: u8) Writer.Error!void {
    const c = &m.controllers[port];
    try w.writeAll("{ keys = ");
    try writeTable(w, m.system.buttons(), &c.keys);
    if (c.padBound()) {
        try w.writeAll(", pad = ");
        try writeTable(w, m.system.buttons(), &c.pad);
    }
    try w.writeAll(" }");
}

pub fn writeGlobal(w: *Writer, g: *const map.Global) Writer.Error!void {
    try w.writeAll("{ pad = ");
    try writeTable(w, std.enums.values(map.Function), &g.pad);
    try w.writeAll(" }");
}

fn writeTable(w: *Writer, names: anytype, values: anytype) Writer.Error!void {
    for (names) |n| {
        if (values.get(n) != null) break;
    } else return w.writeAll("{}");
    try w.writeByte('{');
    try writeEntries(w, names, values);
    try w.writeAll(" }");
}

fn writeEntries(w: *Writer, names: anytype, values: anytype) Writer.Error!void {
    var sep: []const u8 = "";
    for (names) |n| {
        const v = values.get(n) orelse continue;
        try w.print("{s} {t} = ", .{ sep, n });
        if (@TypeOf(v) == Input) try lua.writeString(w, v.configName()) else try writeKey(w, v);
        sep = ",";
    }
}

fn writeKey(w: *Writer, k: @import("../term/keys.zig").Key) Writer.Error!void {
    var buf: [16]u8 = undefined;
    var bw: Writer = .fixed(&buf);
    keyname.formatGame(k, &bw) catch unreachable;
    try lua.writeString(w, bw.buffered());
}

const testing = std.testing;
const Config = @import("../config/Config.zig");
const schema = @import("../config/schema.zig");

pub fn readBack(arena: std.mem.Allocator, source: []const u8) !map.Saved {
    const res = try lua.run(testing.io, arena, .{ .source = source, .name = name });
    const v = switch (res.outcome) {
        .value => |v| v,
        .failed => |m| {
            std.debug.print("controls.lua failed: {s}\n{s}\n", .{ m, source });
            return error.TestUnexpectedResult;
        },
    };
    var cfg: Config = .{};
    const report = try schema.validateControlsLua(&cfg, arena, v, .{});
    for (report.errors) |e| std.debug.print("error: {s}\n", .{e});
    try testing.expectEqual(0, report.errors.len);
    return cfg.controls_lua.?;
}

fn render(gpa: std.mem.Allocator, saved: *const map.Saved) ![]u8 {
    var aw: Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    try write(&aw.writer, saved);
    return aw.toOwnedSlice();
}

test "empty: the header and return {}" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const saved: map.Saved = .{};
    const got = try render(arena.allocator(), &saved);
    try testing.expect(std.mem.startsWith(u8, got, header));
    try testing.expect(std.mem.endsWith(u8, got, "\nreturn {}\n"));
    const back = try readBack(arena.allocator(), got);
    try testing.expect(back.empty());
}

test "template: valid as written (empty), and the built-in defaults uncommented" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var aw: Writer.Allocating = .init(a);
    try template(&aw.writer, .space, .ctrl_bracket);
    const t = aw.written();
    try testing.expect(std.mem.startsWith(u8, t, header));
    try testing.expect(std.mem.find(u8, t, "(input.leader, space by default), the mode key (input.mode_key, ctrl-] by") != null);
    try testing.expect(std.mem.find(u8, t, "--   nes: 1 to 4 (up down left right a b start select)\n") != null);
    const as_is = try readBack(a, t);
    try testing.expect(as_is.empty());
    try testing.expect(std.mem.find(u8, t, "--   global = { pad = { mode = \"r3\", pause = \"l3\" } },\n") != null);
    for (inputs.positions) |i| try testing.expect(std.mem.find(u8, t, i.configName()) != null);
    for (std.enums.values(map.Function)) |f| try testing.expect(std.mem.find(u8, t, @tagName(f)) != null);
    var all_lines = std.mem.splitScalar(u8, t[0..std.mem.find(u8, t, "\nreturn {\n").?], '\n');
    while (all_lines.next()) |line| try testing.expect(line.len <= 80);

    var un: std.ArrayList(u8) = .empty;
    const body = t[std.mem.find(u8, t, "\nreturn {\n").?..];
    try un.appendSlice(a, t[0 .. t.len - body.len]);
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "  -- ")) {
            try un.appendSlice(a, "  ");
            try un.appendSlice(a, line["  -- ".len..]);
        } else try un.appendSlice(a, line);
        try un.append(a, '\n');
    }
    const back = try readBack(a, un.items);
    for (std.enums.values(map.System)) |s| try testing.expect(s.defaults().eql(&back.get(s).?));

    const example = try std.mem.replaceOwned(u8, a, pad_example, "--", "");
    const with_pad = try readBack(a, try a.print("return {{ retropad = {{ {{ {s} }} }} }}", .{example}));
    for (map.System.retropad.buttons()) |b| try testing.expect(with_pad.get(.retropad).?.getPad(.{ .port = 0, .button = b }) != null);
}

test "round-trip: every system, unbound controllers, escaped and named keys" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var saved: map.Saved = .{};
    for (std.enums.values(map.System)) |s| saved.set(s, s.defaults());
    var snes = map.System.snes.defaults();
    _ = snes.bind(.{ .port = 1, .button = .a }, .{ .char = '"' });
    _ = snes.bind(.{ .port = 1, .button = .b }, .{ .char = '\\' });
    _ = snes.bind(.{ .port = 1, .button = .up }, .{ .named = .up });
    _ = snes.bind(.{ .port = 1, .button = .x }, .{ .char = ' ' });
    _ = snes.bind(.{ .port = 1, .button = .y }, .{ .named = .right_shift });
    try snes.addController();
    saved.set(.snes, snes);
    var gb = map.System.gb.defaults();
    gb.clear(.{ .port = 0, .button = .start });
    saved.set(.gb, gb);
    saved.set(.nes, null);

    const got = try render(arena.allocator(), &saved);
    try testing.expect(std.mem.find(u8, got, "a = \"\\\"\"") != null);
    try testing.expect(std.mem.find(u8, got, "b = \"\\\\\"") != null);
    try testing.expect(std.mem.find(u8, got, "{ keys = {} },") != null);
    const back = try readBack(arena.allocator(), got);
    for (std.enums.values(map.System)) |s| {
        const want = saved.get(s) orelse {
            try testing.expectEqual(null, back.get(s));
            continue;
        };
        try testing.expect(want.eql(&back.get(s).?));
    }
}

test "round-trip: gamepad inputs and global, written only for a controller that has some" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var saved: map.Saved = .{ .global = .{} };
    _ = saved.global.?.bind(.mode, .r3);
    _ = saved.global.?.bind(.volume_up, .rstick_up);
    var nes = map.System.nes.defaults();
    _ = nes.bindPad(.{ .port = 1, .button = .a }, .lstick_left);
    _ = nes.bindPad(.{ .port = 1, .button = .start }, .start);
    try nes.addController();
    saved.set(.nes, nes);

    const got = try render(a, &saved);
    const want =
        \\return {
        \\  global = { pad = { mode = "r3", volume_up = "rstick-up" } },
        \\  nes = {
        \\    { keys = { up = "e", down = "d", left = "s", right = "f", a = "l", b = "k", start = "h", select = "g" } },
        \\    { keys = {}, pad = { a = "lstick-left", start = "start" } },
        \\    { keys = {} },
        \\  },
        \\}
        \\
    ;
    try testing.expectEqualStrings(want, got[header.len + 1 ..]);
    const back = try readBack(a, got);
    try testing.expect(back.global.?.eql(&saved.global.?));
    try testing.expect(back.get(.nes).?.eql(&nes));
    try testing.expectEqualStrings(got, try render(a, &back));

    const unbound: map.Saved = .{ .global = .{} };
    const none = try render(a, &unbound);
    try testing.expect(std.mem.endsWith(u8, none, "\nreturn {\n  global = { pad = {} },\n}\n"));
    try testing.expect((try readBack(a, none)).global.?.eql(&.{}));
}

test "round-trip: numbered inputs of a gamepad without a layout" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var saved: map.Saved = .{ .global = .{} };
    _ = saved.global.?.bind(.pause, .j32);
    var gb = map.System.gb.defaults();
    _ = gb.bindPad(.{ .port = 0, .button = .a }, .j03);
    _ = gb.bindPad(.{ .port = 0, .button = .up }, .@"axis2-");
    _ = gb.bindPad(.{ .port = 0, .button = .down }, .hat1_down);
    saved.set(.gb, gb);
    const got = try render(a, &saved);
    try testing.expect(std.mem.find(u8, got, "pad = { up = \"axis2-\", down = \"hat1-down\", a = \"j03\" }") != null);
    const back = try readBack(a, got);
    try testing.expect(back.global.?.eql(&saved.global.?));
    try testing.expect(back.get(.gb).?.eql(&gb));
}

test "a controls.lua without gamepad buttons is written back unchanged, and has none" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const old = header ++
        \\
        \\return {
        \\  snes = {
        \\    { keys = { up = "e", a = "m" } },
        \\    { keys = {} },
        \\  },
        \\}
        \\
    ;
    const back = try readBack(arena.allocator(), old);
    try testing.expectEqualStrings(old, try render(arena.allocator(), &back));
    for (0..2) |port| try testing.expect(!back.get(.snes).?.controllers[port].padBound());
}
