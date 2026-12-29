const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const sgr = @import("../render/sgr.zig");
const Rect = @import("../render/layout.zig").Rect;
const caps = @import("../term/caps.zig");
const session = @import("../term/session.zig");
const boxes = @import("../ui/boxes.zig");
const leader = @import("../ui/leader.zig");
const panel = @import("../ui/panel.zig");
const statusline = @import("../ui/statusline.zig");
const Modes = @import("../play/Modes.zig");

const Empty = @This();

const wipe = sgr.reset ++ "\x1b[2J";
const line_len = 64;
const max_lines = Modes.empty_items.len + 3;

pub const Config = struct {
    window: caps.WinSize,
    basic_color: bool = false,
    layout: statusline.Layout = statusline.default_layout,
    icons: statusline.Icons = .ascii,
    browser: bool = true,
};

cfg: Config,
stale: bool = true,
out: Io.Writer.Allocating,
shown: Io.Writer.Allocating,

pub fn init(gpa: Allocator, cfg: Config) Empty {
    return .{ .cfg = cfg, .out = .init(gpa), .shown = .init(gpa) };
}

pub fn deinit(e: *Empty) void {
    e.out.deinit();
    e.shown.deinit();
    e.* = undefined;
}

pub fn resize(e: *Empty, window: caps.WinSize) void {
    e.cfg.window = window;
    e.stale = true;
}

pub fn behind(e: *Empty) panel.Behind {
    return .{ .ctx = e, .drawFn = drawBehind };
}

fn drawBehind(ctx: *anyopaque, _: ?Rect, _: ?caps.WinSize) anyerror!void {
    const e: *Empty = @ptrCast(@alignCast(ctx));
    e.stale = true;
    try session.writeOut(wipe);
}

pub fn draw(e: *Empty, v: Modes.View) Io.Writer.Error!?[]const u8 {
    e.out.clearRetainingCapacity();
    try e.write(&e.out.writer, v);
    if (!e.stale and std.mem.eql(u8, e.out.written(), e.shown.written())) return null;
    e.stale = false;
    std.mem.swap(Io.Writer.Allocating, &e.out, &e.shown);
    return e.shown.written();
}

fn write(e: *const Empty, w: *Io.Writer, v: Modes.View) Io.Writer.Error!void {
    const c = &e.cfg;
    try w.writeAll(wipe);
    if (c.window.rows == 0 or c.window.cols == 0) return;
    const area: Rect = .{ .col = 1, .row = 1, .cols = c.window.cols, .rows = c.window.rows - 1 };
    var text: [max_lines][line_len]u8 = undefined;
    var lines: [max_lines][]const u8 = undefined;
    if (v.menu) |items| {
        for (items, text[0..items.len], lines[0..items.len]) |item, *buf, *out| out.* = std.mem.print(buf, "{c}  {s}", .{ item.key, item.label }) catch unreachable;
        if (boxes.layout(lines[0..items.len], .bottom, area)) |r| try boxes.draw(w, r, lines[0..items.len], c.basic_color);
    }
    var overflow: []const []const u8 = &.{};
    const box = if (v.help) help(Modes.emptyItems(c.browser), v.leader, &text, &lines) else if (v.box) |b| b.lines else &.{};
    if (boxes.layout(box, .center, area)) |r| try boxes.draw(w, r, box, c.basic_color) else overflow = box;
    if (v.help and overflow.len > 0) overflow = &.{"Help needs a bigger window"};

    var row_buf: [statusline.max_len]u8 = undefined;
    const row = statusline.format(&row_buf, .{
        .mode = .empty,
        .flag = v.flag,
        .leader = v.leader,
        .message = if (overflow.len > 0) overflow else if (v.box != null and v.box.?.modal) v.box.?.lines[0..1] else if (v.notice) |*n| @as(*const [1][]const u8, n) else &.{},
        .icons = c.icons,
        .browser = c.browser,
    }, c.layout, c.window.cols);
    try statusline.draw(w, c.window.rows, row, c.basic_color);
    if (v.palette) |p| {
        if (p.place(area)) |r| try p.draw(w, r, c.basic_color) else try p.drawOnRow(w, c.window.rows, c.window.cols, c.basic_color);
    }
}

fn help(items: []const Modes.MenuItem, lead: leader.Key, text: *[max_lines][line_len]u8, lines: *[max_lines][]const u8) []const []const u8 {
    var n: usize = 0;
    var keys_len: usize = 0;
    for (items) |item| {
        var key: [line_len]u8 = undefined;
        keys_len = @max(keys_len, keysOf(&key, item, lead).len);
    }
    for (items) |item| {
        var key: [line_len]u8 = undefined;
        lines[n] = line(&text[n], keysOf(&key, item, lead), keys_len, item.label);
        n += 1;
    }
    var key: [line_len]u8 = undefined;
    lines[n] = line(&text[n], std.mem.print(&key, "{f}", .{leader.fmt(lead)}) catch unreachable, keys_len, "menu");
    lines[n + 1] = line(&text[n + 1], "Ctrl-C", keys_len, "quit (twice)");
    return lines[0 .. n + 2];
}

fn keysOf(buf: *[line_len]u8, item: Modes.MenuItem, lead: leader.Key) []const u8 {
    if (item.direct) return std.mem.print(buf, "{c}", .{item.key}) catch unreachable;
    return std.mem.print(buf, "{f} {c}", .{ leader.fmt(lead), item.key }) catch unreachable;
}

fn line(buf: *[line_len]u8, key: []const u8, keys_len: usize, label: []const u8) []const u8 {
    var w: Io.Writer = .fixed(buf);
    w.writeAll(key) catch unreachable;
    w.splatByteAll(' ', @max(keys_len, "Ctrl-C".len) + 2 - key.len) catch unreachable;
    w.writeAll(label) catch unreachable;
    return w.buffered();
}

const testing = std.testing;
const keys = @import("../term/keys.zig");
const TestScreen = @import("../testing/TestScreen.zig");
const Palette = @import("Palette.zig");

const Shown = struct {
    e: Empty,
    m: Modes,
    fx: Modes.Effects = .{},
    screen: TestScreen,

    fn init(cols: u32, rows: u32) Shown {
        var s: Shown = .{
            .e = .init(testing.allocator, .{ .window = .{ .cols = cols, .rows = rows, .px_w = 0, .px_h = 0 } }),
            .m = .init(.{ .path = .kitty, .browser = true }),
            .screen = .init(cols, rows),
        };
        s.m.endSession();
        return s;
    }

    fn key(s: *Shown, c: u21) !bool {
        s.fx.clear();
        s.m.handle(.{ .key = keys.Event.char(c) }, 0, false, &s.fx);
        return s.drawn();
    }

    fn drawn(s: *Shown) !bool {
        try s.screen.feed(try s.e.draw(s.m.view()) orelse return false);
        return true;
    }

    fn has(s: *const Shown, want: []const u8) bool {
        var buf: [512]u8 = undefined;
        for (1..s.screen.rows + 1) |row| if (std.mem.find(u8, s.screen.line(&buf, @intCast(row)), want) != null) return true;
        return false;
    }
};

test "only the status line, with the keys; drawn again only when something changed" {
    var s: Shown = .init(80, 24);
    defer s.e.deinit();
    try testing.expect(try s.drawn());
    var buf: [512]u8 = undefined;
    for (1..24) |row| try testing.expectEqualStrings("", std.mem.trim(u8, s.screen.line(&buf, @intCast(row)), " "));
    try testing.expect(std.mem.find(u8, s.screen.line(&buf, 24), "e: explore ROMs  ?: help  Space: menu") != null);
    try testing.expect(!try s.drawn());
    s.m.showNotice("Ended mario", 0);
    try testing.expect(try s.drawn());
    try testing.expect(s.has("Ended mario"));
    s.e.stale = true;
    try testing.expect(try s.drawn());
}

test "the menu, and help that names every key" {
    var s: Shown = .init(80, 24);
    defer s.e.deinit();
    try testing.expect(try s.key(' '));
    try testing.expect(s.has("e  explore ROMs") and s.has(":  command") and s.has("q  quit"));
    try testing.expect(try s.key('?'));
    for ([_][]const u8{ "e        explore ROMs", "Space c  controls", "Space    menu", "Ctrl-C   quit (twice)" }) |want| try testing.expect(s.has(want));
    try testing.expect(try s.key('x'));
    try testing.expect(!s.has("Space c"));

    s.e.cfg.browser = false;
    try testing.expect(try s.drawn());
    try testing.expect(s.has("?: help  Space: menu") and !s.has("explore ROMs"));
    try testing.expect(try s.key('?'));
    try testing.expect(s.has("Space c  controls") and !s.has("explore ROMs"));
}

test "the prompt lies over it, or on the status line of a small window" {
    var s: Shown = .init(60, 24);
    defer s.e.deinit();
    var p: Palette = .init(testing.allocator, .{ .os = .linux });
    defer p.deinit();
    p.open();
    for ("spa") |c| _ = try p.handle(.{ .key = .char(c) });
    var v = s.m.view();
    v.palette = &p;
    try s.screen.feed((try s.e.draw(v)).?);
    try testing.expect(s.has("spawn  ") and s.has("│ :spa ") and s.has("e: explore ROMs"));
    try testing.expectEqual(null, try s.e.draw(v));
    s.e.resize(.{ .cols = 60, .rows = 3, .px_w = 0, .px_h = 0 });
    s.screen = .init(60, 3);
    try s.screen.feed((try s.e.draw(v)).?);
    try testing.expect(s.has(" :spa ") and !s.has("explore ROMs"));
    for ([_][2]u16{ .{ 60, 1 }, .{ 1, 1 }, .{ 0, 0 } }) |size| {
        s.e.resize(.{ .cols = size[0], .rows = size[1], .px_w = 0, .px_h = 0 });
        _ = try s.e.draw(v);
    }
}

test "windows too small for a box, or for anything" {
    var s: Shown = .init(60, 3);
    defer s.e.deinit();
    try testing.expect(try s.key('?'));
    try testing.expect(s.has("Help needs a bigger window") or s.has("explore ROMs"));
    for ([_][2]u16{ .{ 60, 1 }, .{ 1, 1 }, .{ 0, 0 } }) |size| {
        s.e.resize(.{ .cols = size[0], .rows = size[1], .px_w = 0, .px_h = 0 });
        _ = try s.e.draw(s.m.view());
    }
}
