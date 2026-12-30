const std = @import("std");
const replies = @import("replies.zig");

pub const Backend = enum { kitty, halfblock, ascii };

pub const Transport = enum { shm, file, zlib };

pub const AsciiColor = enum { truecolor, ansi256, none };

pub const CellPx = struct { w: u32, h: u32 };

pub const assumed_cell_px: CellPx = .{ .w = 10, .h = 20 };

pub const WinSize = struct {
    cols: u32,
    rows: u32,
    px_w: u32 = 0,
    px_h: u32 = 0,

    pub fn cellPx(ws: WinSize) ?CellPx {
        if (ws.cols == 0 or ws.rows == 0 or ws.px_w < ws.cols or ws.px_h < ws.rows) return null;
        return .{ .w = ws.px_w / ws.cols, .h = ws.px_h / ws.rows };
    }

    pub fn cellPxFrom(ws: WinSize, reported: ?CellPx) ?CellPx {
        const divided = ws.cellPx() orelse return null;
        const old = reported orelse return divided;
        return if (explains(old.w, ws.cols, ws.px_w) and explains(old.h, ws.rows, ws.px_h)) old else divided;
    }

    fn explains(cell: u32, cells: u32, px: u32) bool {
        return px >= cells * cell and px - cells * cell < cell;
    }
};

pub const Capabilities = struct {
    is_tty: bool = false,
    da1: bool = false,
    xtversion: ?[]const u8 = null,
    term: ?[]const u8 = null,
    term_program: ?[]const u8 = null,
    colorterm: ?[]const u8 = null,
    kitty_graphics: bool = false,
    kitty_keyboard_flags: ?u32 = null,
    truecolor_decrqss: bool = false,
    cell_px_reply: ?CellPx = null,
    winsize: ?WinSize = null,
    transports_ok: std.EnumSet(Transport) = .empty,

    pub fn terminalName(c: Capabilities) ?[]const u8 {
        const v = c.xtversion orelse return null;
        var it = std.mem.tokenizeAny(u8, v, " (");
        return it.next();
    }

    pub fn truecolor(c: Capabilities) bool {
        if (c.truecolor_decrqss) return true;
        const ct = c.colorterm orelse return false;
        return std.mem.eql(u8, ct, "truecolor") or std.mem.eql(u8, ct, "24bit");
    }

    pub const CellPxSource = enum { reply, winsize, assumed };

    pub fn cellPx(c: Capabilities) struct { px: CellPx, source: CellPxSource } {
        if (c.cell_px_reply) |px| if (px.w > 0 and px.h > 0) return .{ .px = px, .source = .reply };
        if (c.winsize) |ws| if (ws.cellPx()) |px| return .{ .px = px, .source = .winsize };
        return .{ .px = assumed_cell_px, .source = .assumed };
    }

    pub fn record(c: *Capabilities, arena: std.mem.Allocator, e: replies.Event) !void {
        switch (e.kind) {
            .da1 => c.da1 = true,
            .kitty_graphics => c.kitty_graphics = c.kitty_graphics or e.kittyOk(),
            .kitty_keyboard => c.kitty_keyboard_flags = e.keyboardFlags(),
            .decrqss => c.truecolor_decrqss = c.truecolor_decrqss or (e.decrqssValid() and
                (std.mem.find(u8, e.body, "1:2:3") != null or std.mem.find(u8, e.body, "1;2;3") != null)),
            .cell_px => if (e.dims()) |hw| {
                c.cell_px_reply = .{ .w = hw[1], .h = hw[0] };
            },
            .xtversion => c.xtversion = try arena.dupe(u8, e.body),
            else => {},
        }
    }
};

pub const Order = struct {
    buf: [3]Transport = undefined,
    len: u8 = 0,

    pub fn init(ts: []const Transport) Order {
        var o: Order = .{};
        for (ts) |t| o.append(t);
        return o;
    }

    pub fn slice(o: *const Order) []const Transport {
        return o.buf[0..o.len];
    }

    pub fn jsonStringify(o: Order, jw: anytype) !void {
        try jw.write(o.buf[0..o.len]);
    }

    pub fn append(o: *Order, t: Transport) void {
        o.buf[o.len] = t;
        o.len += 1;
    }

    pub fn contains(o: Order, t: Transport) bool {
        return std.mem.findScalar(Transport, o.buf[0..o.len], t) != null;
    }
};

fn preferenceOrder(name: ?[]const u8) [3]Transport {
    if (name) |n| if (std.ascii.eqlIgnoreCase(n, "rex")) return .{ .zlib, .shm, .file };
    return .{ .shm, .file, .zlib };
}

pub const default_overlay_z: i32 = -1_073_741_825;

pub const Choice = struct {
    backend: Backend,
    transports: Order = .{},
    kitty_z: i32 = 0,
    ascii_color: AsciiColor,
    cell_px: CellPx,
    cell_px_known: bool = true,
};

pub const Os = enum { posix, windows };

pub fn osOf(tag: std.Target.Os.Tag) Os {
    return if (tag == .windows) .windows else .posix;
}

pub fn select(c: Capabilities, override: ?Backend, os: Os) Choice {
    const ascii_color: AsciiColor = if (!c.is_tty)
        .none
    else if (os == .windows or c.truecolor())
        .truecolor
    else if (c.term != null and std.mem.find(u8, c.term.?, "256color") != null)
        .ansi256
    else
        .none;

    const backend: Backend = override orelse if (!c.is_tty)
        .ascii
    else if (os == .windows)
        .halfblock
    else if (c.kitty_graphics)
        .kitty
    else if (c.truecolor())
        .halfblock
    else
        .ascii;

    const cell = c.cellPx();
    var choice: Choice = .{ .backend = backend, .ascii_color = ascii_color, .cell_px = cell.px, .cell_px_known = cell.source != .assumed };
    if (backend == .kitty) {
        if (os == .posix) {
            for (preferenceOrder(c.terminalName())) |t| {
                if (t == .zlib or c.transports_ok.contains(t)) choice.transports.append(t);
            }
        }
        if (!choice.transports.contains(.zlib)) choice.transports.append(.zlib);
        choice.kitty_z = default_overlay_z;
    }
    return choice;
}

const testing = std.testing;

fn fromReplies(arena: std.mem.Allocator, base: Capabilities, bytes: []const u8, ok: []const Transport) !Capabilities {
    var c = base;
    var p: replies.Parser = .{};
    for (bytes) |b| if (p.feed(b)) |e| try c.record(arena, e);
    for (ok) |t| c.transports_ok.insert(t);
    return c;
}

fn expectOrder(want: []const Transport, got: Choice) !void {
    try testing.expectEqualSlices(Transport, want, got.transports.slice());
}

const rex_replies = "\x1b_Gi=31;OK\x1b\\\x1b[?0u\x1bP1$r0;48:2::1:2:3m\x1b\\\x1b[4;1972;3375t\x1b[6;29;15t\x1bP>|rex 0.1.0-preview.19\x1b\\\x1b[?62;22c";
const ghostty_replies = "\x1b_Gi=31;OK\x1b\\\x1b[?0u\x1bP1$r0;48:2::1:2:3m\x1b\\\x1b[4;2080;3430t\x1b[6;32;14t\x1bP>|ghostty 1.4.0\x1b\\\x1b[?62;22;52c";
const kitty_replies = "\x1b_Gi=31;OK\x1b\\\x1b[?0u\x1bP1$r0;48:2:1:2:3m\x1b\\\x1b[4;1200;1600t\x1b[6;20;10t\x1bP>|kitty(0.39.1)\x1b\\\x1b[?62;c";
const wezterm_replies = "\x1b_Gi=31;OK\x1b\\\x1b[?0u\x1bP1$r48:2::1:2:3m\x1b\\\x1b[4;1200;1600t\x1b[6;20;10t\x1bP>|WezTerm 20240203-110809-5046fc22\x1b\\\x1b[?65;4;6;18;22c";
const tmux_replies = "\x1bP>|tmux 3.5a\x1b\\\x1b[?1;2;4c";
const plain_truecolor_replies = "\x1bP1$r0;48:2:1:2:3m\x1b\\\x1b[?62;22c";

const local_env: Capabilities = .{ .is_tty = true, .term = "xterm-256color", .colorterm = "truecolor" };

test "rex: kitty, inline zlib first" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const c = try fromReplies(a.allocator(), local_env, rex_replies, &.{ .shm, .file, .zlib });
    try testing.expectEqualStrings("rex", c.terminalName().?);
    try testing.expect(c.da1 and c.kitty_graphics and c.truecolor_decrqss);
    try testing.expectEqual(@as(?u32, 0), c.kitty_keyboard_flags);
    const ch = select(c, null, .posix);
    try testing.expectEqual(Backend.kitty, ch.backend);
    try expectOrder(&.{ .zlib, .shm, .file }, ch);
    try testing.expectEqual(default_overlay_z, ch.kitty_z);
    try testing.expectEqual(CellPx{ .w = 15, .h = 29 }, ch.cell_px);
    try testing.expectEqual(AsciiColor.truecolor, ch.ascii_color);
}

test "ghostty: kitty, shm first" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const c = try fromReplies(a.allocator(), .{ .is_tty = true, .term = "xterm-ghostty", .colorterm = "truecolor" }, ghostty_replies, &.{ .shm, .file, .zlib });
    const ch = select(c, null, .posix);
    try testing.expectEqual(Backend.kitty, ch.backend);
    try expectOrder(&.{ .shm, .file, .zlib }, ch);
    try testing.expectEqual(CellPx{ .w = 14, .h = 32 }, ch.cell_px);
}

test "kitty: name parsed from kitty(version)" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const c = try fromReplies(a.allocator(), .{ .is_tty = true, .term = "xterm-kitty" }, kitty_replies, &.{ .shm, .file, .zlib });
    try testing.expectEqualStrings("kitty", c.terminalName().?);
    try testing.expect(c.truecolor_decrqss);
    const ch = select(c, null, .posix);
    try testing.expectEqual(Backend.kitty, ch.backend);
    try expectOrder(&.{ .shm, .file, .zlib }, ch);
}

test "wezterm: kitty, default order" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const c = try fromReplies(a.allocator(), local_env, wezterm_replies, &.{ .shm, .file, .zlib });
    try testing.expectEqualStrings("WezTerm", c.terminalName().?);
    const ch = select(c, null, .posix);
    try testing.expectEqual(Backend.kitty, ch.backend);
    try expectOrder(&.{ .shm, .file, .zlib }, ch);
}

test "remote (ssh): shm and file probes fail, zlib only" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const c = try fromReplies(a.allocator(), local_env, ghostty_replies, &.{.zlib});
    try expectOrder(&.{.zlib}, select(c, null, .posix));
}

test "file ok but shm not: order keeps preference among survivors" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const c = try fromReplies(a.allocator(), local_env, ghostty_replies, &.{.file});
    try expectOrder(&.{ .file, .zlib }, select(c, null, .posix));
}

test "tmux: no kitty reply, truecolor from env → half-block" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const c = try fromReplies(a.allocator(), .{ .is_tty = true, .term = "tmux-256color", .colorterm = "truecolor", .winsize = .{ .cols = 80, .rows = 24, .px_w = 800, .px_h = 480 } }, tmux_replies, &.{});
    try testing.expect(!c.kitty_graphics and !c.truecolor_decrqss);
    try testing.expectEqualStrings("tmux", c.terminalName().?);
    const ch = select(c, null, .posix);
    try testing.expectEqual(Backend.halfblock, ch.backend);
    try testing.expectEqual(CellPx{ .w = 10, .h = 20 }, ch.cell_px);
    try testing.expectEqual(Capabilities.CellPxSource.winsize, c.cellPx().source);
}

test "plain truecolor terminal (DECRQSS only) → half-block" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const c = try fromReplies(a.allocator(), .{ .is_tty = true, .term = "xterm" }, plain_truecolor_replies, &.{});
    try testing.expect(c.truecolor_decrqss);
    const ch = select(c, null, .posix);
    try testing.expectEqual(Backend.halfblock, ch.backend);
    try testing.expectEqual(AsciiColor.truecolor, ch.ascii_color);
}

test "dumb terminal: nothing answers → ASCII, mono, assumed cell" {
    const c: Capabilities = .{ .is_tty = true, .term = "dumb" };
    const ch = select(c, null, .posix);
    try testing.expectEqual(Backend.ascii, ch.backend);
    try testing.expectEqual(AsciiColor.none, ch.ascii_color);
    try testing.expectEqual(assumed_cell_px, ch.cell_px);
    try testing.expectEqual(@as(u8, 0), ch.transports.len);
    try testing.expectEqual(@as(i32, 0), ch.kitty_z);
}

test "256-colour terminal without truecolor → ASCII with 256 colours" {
    const ch = select(.{ .is_tty = true, .term = "screen-256color" }, null, .posix);
    try testing.expectEqual(Backend.ascii, ch.backend);
    try testing.expectEqual(AsciiColor.ansi256, ch.ascii_color);
}

test "COLORTERM=24bit counts as truecolor" {
    try testing.expectEqual(Backend.halfblock, select(.{ .is_tty = true, .colorterm = "24bit" }, null, .posix).backend);
}

test "override: forced kitty on a silent terminal uses inline zlib" {
    const ch = select(.{ .is_tty = true, .term = "dumb" }, .kitty, .posix);
    try testing.expectEqual(Backend.kitty, ch.backend);
    try expectOrder(&.{.zlib}, ch);
}

test "override: half-block and ASCII on a kitty terminal" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const c = try fromReplies(a.allocator(), local_env, ghostty_replies, &.{ .shm, .file, .zlib });
    try testing.expectEqual(Backend.halfblock, select(c, .halfblock, .posix).backend);
    const ch = select(c, .ascii, .posix);
    try testing.expectEqual(Backend.ascii, ch.backend);
    try testing.expectEqual(@as(u8, 0), ch.transports.len);
}

test "windows: half-block by default, kitty override is zlib only" {
    const c: Capabilities = .{ .is_tty = true, .transports_ok = .full };
    const ch = select(c, null, .windows);
    try testing.expectEqual(Backend.halfblock, ch.backend);
    try testing.expectEqual(AsciiColor.truecolor, ch.ascii_color);
    try expectOrder(&.{.zlib}, select(c, .kitty, .windows));
    try testing.expectEqual(Backend.ascii, select(c, .ascii, .windows).backend);
}

test "not a tty: auto is ASCII without colour, overrides still honoured" {
    const c: Capabilities = .{ .is_tty = false, .term = "xterm-256color", .colorterm = "truecolor" };
    const ch = select(c, null, .posix);
    try testing.expectEqual(Backend.ascii, ch.backend);
    try testing.expectEqual(AsciiColor.none, ch.ascii_color);
    try testing.expectEqual(Backend.halfblock, select(c, .halfblock, .posix).backend);
}

test "cell size fallbacks" {
    try testing.expectEqual(Capabilities.CellPxSource.reply, (Capabilities{ .cell_px_reply = .{ .w = 9, .h = 18 } }).cellPx().source);
    const no_px: Capabilities = .{ .winsize = .{ .cols = 80, .rows = 24 } };
    try testing.expectEqual(Capabilities.CellPxSource.assumed, no_px.cellPx().source);
    try testing.expectEqual(assumed_cell_px, no_px.cellPx().px);
    try testing.expect(!select(no_px, .kitty, .posix).cell_px_known);
    try testing.expect(select(.{ .cell_px_reply = .{ .w = 9, .h = 18 } }, .kitty, .posix).cell_px_known);
    try testing.expect(select(.{ .winsize = .{ .cols = 80, .rows = 24, .px_w = 800, .px_h = 480 } }, .kitty, .posix).cell_px_known);
}

test "cell size after a resize: the reported one stays while it explains the window" {
    const ghostty: CellPx = .{ .w = 14, .h = 32 };
    const rex: CellPx = .{ .w = 15, .h = 29 };
    const cases = [_]struct { ws: WinSize, reported: ?CellPx, want: ?CellPx }{
        .{ .ws = .{ .cols = 38, .rows = 6, .px_w = 542, .px_h = 200 }, .reported = ghostty, .want = ghostty },
        .{ .ws = .{ .cols = 38, .rows = 6, .px_w = 542, .px_h = 200 }, .reported = null, .want = .{ .w = 14, .h = 33 } },
        .{ .ws = .{ .cols = 246, .rows = 65, .px_w = 3456, .px_h = 2104 }, .reported = .{ .w = 14, .h = 33 }, .want = ghostty },
        .{ .ws = .{ .cols = 214, .rows = 57, .px_w = 3430, .px_h = 2080 }, .reported = ghostty, .want = .{ .w = 16, .h = 36 } },
        .{ .ws = .{ .cols = 285, .rows = 74, .px_w = 3430, .px_h = 2080 }, .reported = ghostty, .want = .{ .w = 12, .h = 28 } },
        .{ .ws = .{ .cols = 53, .rows = 8, .px_w = 795, .px_h = 232 }, .reported = rex, .want = rex },
        .{ .ws = .{ .cols = 80, .rows = 24 }, .reported = rex, .want = null },
        .{ .ws = .{ .cols = 0, .rows = 0, .px_w = 9, .px_h = 9 }, .reported = rex, .want = null },
    };
    for (cases) |c| {
        errdefer std.debug.print("{any}\n", .{c});
        try testing.expectEqual(c.want, c.ws.cellPxFrom(c.reported));
    }
}

test "overlay z-index" {
    try testing.expect(default_overlay_z < -1_073_741_824);
    try testing.expectEqual(default_overlay_z, select(.{ .is_tty = true }, .kitty, .posix).kitty_z);
}

test "preference order" {
    try testing.expectEqual([3]Transport{ .zlib, .shm, .file }, preferenceOrder("Rex"));
    try testing.expectEqual([3]Transport{ .shm, .file, .zlib }, preferenceOrder("ghostty"));
    try testing.expectEqual([3]Transport{ .shm, .file, .zlib }, preferenceOrder(null));
}
