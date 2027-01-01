const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const text = @import("../term/text.zig");
const registry = @import("registry.zig");

pub const Which = struct {
    meta: *const registry.Metadata,

    pub fn format(w: Which, out: *Io.Writer) Io.Writer.Error!void {
        try (Named{ .id = w.meta.id, .name = w.meta.name }).format(out);
    }
};

pub const Title = struct {
    meta: *const registry.Metadata,

    pub fn format(t: Title, out: *Io.Writer) Io.Writer.Error!void {
        try out.print("{f} (session {f})", .{ Game{ .rom = t.meta.rom }, text.escaped(t.meta.name orelse t.meta.id) });
    }
};

pub const Game = struct {
    rom: []const u8,

    const max_len = 32;

    pub fn format(g: Game, out: *Io.Writer) Io.Writer.Error!void {
        const stem = Io.Dir.path.stem(g.rom);
        const cut = text.utf8Cut(stem, max_len);
        try out.print("{f}{s}", .{ text.escaped(cut), if (cut.len < stem.len) "…" else "" });
    }
};

pub const Named = struct {
    id: []const u8,
    name: ?[]const u8,

    pub fn format(s: Named, out: *Io.Writer) Io.Writer.Error!void {
        try out.writeAll(s.id);
        if (s.name) |n| try out.print(" ({f})", .{text.escaped(n)});
    }
};

pub fn one(arena: Allocator, entries: []const registry.Entry, ref: []const u8, what: []const u8, stderr: *Io.Writer) (Allocator.Error || Io.Writer.Error)!?*const registry.Entry {
    const named = text.escaped(ref);
    switch (try registry.resolve(arena, entries, ref)) {
        .one => |e| return e,
        .many => |many| {
            try stderr.print("remoo: '{f}' could be ", .{named});
            for (many, 0..) |e, i| try stderr.print("{s}{f}", .{ if (i > 0) " or " else "", Which{ .meta = &e.meta } });
        },
        .none => if (entries.len == 0) {
            try stderr.print("remoo: no {s} '{f}': none are running", .{ what, named });
        } else {
            try stderr.print("remoo: no {s} '{f}'; running: ", .{ what, named });
            for (entries, 0..) |*e, i| try stderr.print("{s}{f}", .{ if (i > 0) ", " else "", Which{ .meta = &e.meta } });
        },
    }
    try stderr.writeByte('\n');
    return null;
}

test "a title names the game, then the session by its name or id; a long game is cut" {
    const testing = std.testing;
    var meta: registry.Metadata = .{ .id = "abcdef", .pid = 1, .kind = .run, .protocol = 1, .remoo = "", .rom = "/roms/mario.nes", .core = "", .started = 0, .socket = "" };
    try testing.expectFmt("mario (session abcdef)", "{f}", .{Title{ .meta = &meta }});
    meta.name = "bot";
    meta.rom = "/roms/a game with a name that is much too long.nes";
    try testing.expectFmt("a game with a name that is much … (session bot)", "{f}", .{Title{ .meta = &meta }});
}

test "one: found, unknown and ambiguous" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const meta: registry.Metadata = .{ .id = "abcdef", .name = "bot", .pid = 1, .kind = .run, .protocol = 1, .remoo = "", .rom = "", .core = "", .started = 0, .socket = "" };
    var other = meta;
    other.id = "abcxyz";
    other.name = null;
    const entries = [_]registry.Entry{ .{ .id = "abcdef".*, .meta = meta }, .{ .id = "abcxyz".*, .meta = other } };
    var buf: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try testing.expectEqual(&entries[0], (try one(arena.allocator(), &entries, "bot", "session", &w)).?);
    try testing.expectEqualStrings("", w.buffered());
    const cases = [_]struct { []const registry.Entry, []const u8, []const u8 }{
        .{ &entries, "abc", "remoo: 'abc' could be abcdef (bot) or abcxyz\n" },
        .{ &entries, "zz9", "remoo: no session 'zz9'; running: abcdef (bot), abcxyz\n" },
        .{ &.{}, "zz9", "remoo: no session 'zz9': none are running\n" },
    };
    for (cases) |c| {
        w = .fixed(&buf);
        try testing.expectEqual(null, try one(arena.allocator(), c[0], c[1], "session", &w));
        try testing.expectEqualStrings(c[2], w.buffered());
    }
}
