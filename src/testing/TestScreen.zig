const std = @import("std");
const text = @import("../term/text.zig");
const Rect = @import("../render/layout.zig").Rect;
const TestScreen = @This();

pub const wide_tail: u21 = 0;

pub const Cell = struct {
    cp: u21 = ' ',
    bg: bool = false,
    dim: bool = false,
    fg: ?u8 = null,
};

pub const max_cells = 200 * 60;

cols: u32,
rows: u32,
cells: [max_cells]Cell = @splat(.{}),
row: u32 = 1,
col: u32 = 1,
bg_set: bool = false,
reverse: bool = false,
dim: bool = false,
fg: ?u8 = null,

pub fn init(cols: u32, rows: u32) TestScreen {
    std.debug.assert(cols * rows <= max_cells);
    return .{ .cols = cols, .rows = rows };
}

pub fn at(s: *const TestScreen, row: u32, col: u32) Cell {
    return s.cells[(row - 1) * s.cols + (col - 1)];
}

fn put(s: *TestScreen, cp: u21, bg: bool) void {
    if (s.row >= 1 and s.row <= s.rows and s.col >= 1 and s.col <= s.cols)
        s.cells[(s.row - 1) * s.cols + (s.col - 1)] = .{ .cp = cp, .bg = bg, .dim = s.dim, .fg = s.fg };
    s.col += 1;
}

fn putChar(s: *TestScreen, cp: u21, bg: bool) void {
    switch (text.displayWidth(cp)) {
        0 => {},
        2 => {
            s.put(cp, bg);
            s.put(wide_tail, bg);
        },
        else => s.put(cp, bg),
    }
}

pub fn feed(s: *TestScreen, bytes: []const u8) !void {
    var i: usize = 0;
    while (i < bytes.len) {
        if (bytes[i] == 0x1b) {
            if (i + 1 >= bytes.len) return error.TruncatedEscape;
            if (bytes[i + 1] == '_') {
                const st = std.mem.findPos(u8, bytes, i + 2, "\x1b\\") orelse return error.TruncatedEscape;
                i = st + 2;
                continue;
            }
            if (bytes[i + 1] != '[') return error.UnknownEscape;
            var j = i + 2;
            while (j < bytes.len and (bytes[j] < 0x40 or bytes[j] > 0x7e)) j += 1;
            if (j >= bytes.len) return error.TruncatedEscape;
            try s.csi(bytes[i + 2 .. j], bytes[j]);
            i = j + 1;
            continue;
        }
        const n = try std.unicode.utf8ByteSequenceLength(bytes[i]);
        const cp = text.decodeCodePoint(bytes[i .. i + n]) orelse return error.InvalidUtf8;
        s.putChar(cp, s.bg_set or s.reverse);
        i += n;
    }
}

fn csi(s: *TestScreen, params: []const u8, final: u8) !void {
    if (params.len > 0 and (params[0] < '0' or params[0] > ';')) return;
    var nums: [16]u32 = undefined;
    var n: usize = 0;
    var it = std.mem.splitAny(u8, params, ";:");
    while (it.next()) |p| : (n += 1) {
        if (n == nums.len) return error.TooManyParams;
        nums[n] = if (p.len == 0) 0 else try std.fmt.parseInt(u32, p, 10);
    }
    switch (final) {
        'H' => {
            s.row = if (n > 0 and nums[0] > 0) nums[0] else 1;
            s.col = if (n > 1 and nums[1] > 0) nums[1] else 1;
        },
        'X' => {
            const count = if (n > 0 and nums[0] > 0) nums[0] else 1;
            const c0 = s.col;
            for (0..count) |_| s.put(' ', s.bg_set);
            s.col = c0;
        },
        'J' => if (n > 0 and nums[0] == 2) {
            s.cells = @splat(.{});
        },
        'm' => {
            if (n == 0) n = 1;
            var k: usize = 0;
            while (k < n) : (k += 1) switch (nums[k]) {
                0 => {
                    s.bg_set = false;
                    s.reverse = false;
                    s.dim = false;
                    s.fg = null;
                },
                39 => s.fg = null,
                2 => s.dim = true,
                22 => s.dim = false,
                7 => s.reverse = true,
                27 => s.reverse = false,
                49 => s.bg_set = false,
                38, 48 => {
                    if (nums[k] == 48) s.bg_set = true;
                    if (nums[k] == 38 and k + 2 < n and nums[k + 1] == 5) s.fg = @intCast(nums[k + 2]);
                    if (k + 1 < n and nums[k + 1] == 5) k += 2 else if (k + 1 < n and nums[k + 1] == 2) k += 4;
                },
                else => {},
            };
        },
        else => {},
    }
}

pub fn line(s: *const TestScreen, buf: []u8, row: u32) []const u8 {
    return s.span(buf, row, 1, s.cols);
}

pub fn span(s: *const TestScreen, buf: []u8, row: u32, col: u32, cols: u32) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    for (col..col + cols) |c| {
        const cp = s.at(row, @intCast(c)).cp;
        if (cp == wide_tail) continue;
        var tmp: [4]u8 = undefined;
        const k = std.unicode.utf8Encode(cp, &tmp) catch unreachable;
        w.writeAll(tmp[0..k]) catch break;
    }
    return w.buffered();
}

pub fn reads(s: *const TestScreen, want: []const u8) bool {
    std.debug.assert(want.len > 0 and want[0] != ' ');
    for (1..s.rows + 1) |row| for (1..s.cols + 1) |col| {
        if (s.readsFrom(want, @intCast(row), @intCast(col))) return true;
    };
    return false;
}

const border = '│';

fn readsFrom(s: *const TestScreen, want: []const u8, first_row: u32, first_col: u32) bool {
    var left = first_col - 1;
    while (left > 0 and s.at(first_row, left).cp != border) left -= 1;
    var right = first_col + 1;
    while (right <= s.cols and s.at(first_row, right).cp != border) right += 1;

    var row = first_row;
    var col = first_col;
    var it: std.unicode.Utf8Iterator = .{ .bytes = want, .i = 0 };
    while (it.nextCodepoint()) |cp| {
        if (s.firstText(row, col, right) == null) {
            const is_full = col + 1 >= right;
            if (cp != ' ' and !is_full) return false;
            row += 1;
            if (row > s.rows) return false;
            if (left > 0 and s.at(row, left).cp != border) return false;
            if (right <= s.cols and s.at(row, right).cp != border) return false;
            col = s.firstText(row, left + 1, right) orelse return false;
            if (cp == ' ') continue;
        }
        if (s.at(row, col).cp != cp) return false;
        col += if (col + 1 < right and s.at(row, col + 1).cp == wide_tail) 2 else 1;
    }
    return true;
}

fn firstText(s: *const TestScreen, row: u32, from: u32, to: u32) ?u32 {
    for (from..@max(from, to)) |c| if (s.at(row, @intCast(c)).cp != ' ') return @intCast(c);
    return null;
}

pub fn expectReads(s: *const TestScreen, want: []const u8) !void {
    if (s.reads(want)) return;
    std.debug.print("not on the screen: {s}\n", .{want});
    var buf: [1024]u8 = undefined;
    for (1..s.rows + 1) |r| std.debug.print("{d:>3} {s}\n", .{ r, std.mem.trimEnd(u8, s.line(&buf, @intCast(r)), " ") });
    return error.TestExpectedText;
}

pub fn expectSolid(s: *const TestScreen, rect: Rect) !void {
    for (rect.row..rect.row + rect.rows) |r| for (rect.col..rect.col + rect.cols) |c| {
        if (!s.at(@intCast(r), @intCast(c)).bg) {
            std.debug.print("cell {d},{d} has the default background\n", .{ r, c });
            return error.TestUnexpectedResult;
        }
    };
}

pub fn expectSame(want: *const TestScreen, got: *const TestScreen, cols: u32, rows: u32) !void {
    for (1..rows + 1) |r| for (1..cols + 1) |c| {
        const a = want.at(@intCast(r), @intCast(c));
        const b = got.at(@intCast(r), @intCast(c));
        if (a.cp != b.cp or a.bg != b.bg) {
            std.debug.print("cell {d},{d}: want '{u}' bg {any}, got '{u}' bg {any}\n", .{ r, c, a.cp, a.bg, b.cp, b.bg });
            return error.TestUnexpectedResult;
        }
    };
}

test "CUP, SGR and ECH" {
    var s: TestScreen = .init(10, 3);
    try s.feed("\x1b[2;3Hab\x1b[48;5;236mc\x1b[0md\x1b[3;1H\x1b[7mx\x1b[0m\x1b[3;1H\x1b[2X");
    try std.testing.expect(!s.at(2, 3).bg);
    try std.testing.expect(s.at(2, 5).bg);
    try std.testing.expectEqual('c', s.at(2, 5).cp);
    try std.testing.expect(!s.at(2, 6).bg);
    try std.testing.expectEqual(' ', s.at(3, 1).cp);
    try std.testing.expect(!s.at(3, 1).bg);
}

test "wide characters, combining marks and dim" {
    var s: TestScreen = .init(10, 1);
    try s.feed("aド\x1b[2mb\x1b[22me\u{301}c");
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("aドbec    ", s.line(&buf, 1));
    try std.testing.expect(s.at(1, 4).dim);
    try std.testing.expect(!s.at(1, 5).dim);
}

test "reads: a text wherever it wraps, but only within its box" {
    var s: TestScreen = .init(30, 7);
    try s.feed("\x1b[1;1Hleft side  ┌───────────┐ right" ++
        "\x1b[2;1Hof it      │ R3 ド is  │ other" ++
        "\x1b[3;1H           │ reserved  │ words" ++
        "\x1b[4;1H           │ unbreakab │" ++
        "\x1b[5;1H           │ le        │" ++
        "\x1b[6;1H           └───────────┘" ++
        "\x1b[7;1Hlast");
    for ([_][]const u8{ "R3 ド is", "R3 ド is reserved", "is reserved unbreakable", "left side", "other words", "last" }) |want| try s.expectReads(want);
    for ([_][]const u8{ "R3 is", "R3 ド isreserved", "is other", "reserved words", "of it R3", "le last", "last one", "unbreakable!" }) |not| {
        try std.testing.expect(!s.reads(not));
    }
}
