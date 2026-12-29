const std = @import("std");
const Writer = std.Io.Writer;
const sgr = @import("../render/sgr.zig");
const text = @import("../term/text.zig");
const boxes = @import("../ui/boxes.zig");
const common = @import("../ui/common.zig");
const panel = @import("../ui/panel.zig");
const client = @import("../control/client.zig");
const ls = @import("../control/ls.zig");
const Sessions = @import("Sessions.zig");

const View = @This();

const Column = enum {
    who,
    rom,
    state,
    speed,
    fps,
    done,
    uptime,
    attached,

    fn title(c: Column) []const u8 {
        return switch (c) {
            .who => "name",
            .rom => "ROM",
            else => @tagName(c),
        };
    }
};

const first_dropped = [_]Column{ .uptime, .fps, .done, .speed, .attached, .state };
const gap = 2;
const enough_for_rom = 16;
const max_who = 16;
const cell_len = 64;

const Widths = std.EnumArray(Column, usize);

frame: panel.Frame,
game: []const u8 = "",
only: ?[]const u8 = null,
notice: ?[]const u8 = null,
help_buf: [panel.help_buf_len]u8 = undefined,
help_lines: [panel.max_help_lines][]const u8 = undefined,
box_buf: [512]u8 = undefined,
box_lines: [3][]const u8 = undefined,

pub fn init(frame: panel.Frame) View {
    return .{ .frame = frame };
}

pub fn draw(v: *View, w: *Writer, s: *Sessions) Writer.Error!void {
    if (try v.frame.drawTooSmall(w)) return;
    const g = v.frame.geom();
    const rows = g.bodyRows();
    s.cursor.setRows(rows -| 1, s.items().len);
    var header = try v.frame.beginHeader(w);
    try header.plain("─ Sessions ");
    if (v.only) |name| {
        try header.plain("of ");
        try header.escaped(name, header.cols -| 16, false);
        try header.plain(" ");
    }
    try v.frame.endHeader(&header);
    const widths = fit(natural(s), g.inner() -| 2);
    for (0..rows) |r| {
        var l: panel.Line = try .body(w, g, g.firstRow() + @as(u32, @intCast(r)));
        try row(&l, s, &widths, r, if (v.only == null) Sessions.none_text else Sessions.none_left_text);
        try l.end();
    }
    try v.frame.drawBottom(w);
    const overflow = try v.drawOverlay(w, s);
    try v.drawStatus(w, s, overflow);
}

fn natural(s: *const Sessions) Widths {
    var widths: Widths = .initFill(0);
    for (s.items()) |*item| for (std.enums.values(Column)) |c| {
        var buf: [cell_len]u8 = undefined;
        const n_cells = text.escapedWidth(cell(&buf, s, item, c), .{});
        widths.set(c, @max(widths.get(c), if (c == .who) @min(n_cells, max_who) else n_cells));
    };
    for (std.enums.values(Column)) |c| {
        const n = widths.getPtr(c);
        if (n.* > 0) n.* = @max(n.*, c.title().len);
    }
    return widths;
}

fn fit(from: Widths, room: usize) Widths {
    var widths = from;
    const wanted = @min(from.get(.rom), enough_for_rom);
    for (first_dropped) |c| {
        if (besideRom(&widths) + wanted <= room) break;
        widths.set(c, 0);
    }
    widths.set(.rom, @min(from.get(.rom), room -| besideRom(&widths)));
    return widths;
}

fn besideRom(widths: *const Widths) usize {
    var total: usize = 0;
    for (std.enums.values(Column)) |c| {
        if (c != .rom and widths.get(c) > 0) total += widths.get(c) + gap;
    }
    return total;
}

fn row(l: *panel.Line, s: *const Sessions, widths: *const Widths, r: usize, none: []const u8) Writer.Error!void {
    const all = s.items();
    if (all.len == 0) {
        if (r > 0) return;
        try l.plain(" ");
        return l.plain(if (s.listing == null) Sessions.looking_text else none);
    }
    if (r == 0) {
        try l.w.writeAll(sgr.dim);
        try cells(l, s, null, widths);
        return l.w.writeAll(sgr.no_dim);
    }
    const i = s.cursor.scroll + r - 1;
    if (i >= all.len) return;
    if (i == s.cursor.sel) try l.w.writeAll(sgr.reverse);
    try cells(l, s, &all[i], widths);
}

fn cells(l: *panel.Line, s: *const Sessions, item: ?*const client.Listed, widths: *const Widths) Writer.Error!void {
    var at: usize = 1;
    for (std.enums.values(Column)) |c| {
        const width = widths.get(c);
        if (width == 0) continue;
        try l.padTo(at);
        var buf: [cell_len]u8 = undefined;
        try l.escaped(if (item) |x| cell(&buf, s, x, c) else c.title(), width, false);
        at += width + gap;
    }
}

fn cell(buf: *[cell_len]u8, s: *const Sessions, item: *const client.Listed, c: Column) []const u8 {
    const m = item.meta;
    switch (c) {
        .who => return m.name orelse m.id,
        .rom => return std.Io.Dir.path.stem(m.rom),
        .state => if (m.ending) return "ending",
        else => {},
    }
    const i = switch (item.state) {
        .info => |*i| i,
        .unresponsive => return if (c == .state) "no answer" else "",
        .busy => return if (c == .state) "busy" else "",
        .other_protocol => return if (c == .state) "other version" else "",
    };
    var w: Writer = .fixed(buf);
    (switch (c) {
        .who, .rom => unreachable,
        .state => w.writeAll(ls.stateText(i)),
        .speed => w.print("{f}", .{ls.SpeedText{ .speed = i.speed.value }}),
        .fps => w.print("{d:.1}", .{i.fps}),
        .done => if (i.progress) |p| w.print("{d}%", .{@as(u8, @trunc(std.math.clamp(p, 0, 1) * 100))}) else {},
        .uptime => w.print("{f}", .{ls.Uptime{ .seconds = i.uptime }}),
        .attached => attached(&w, s.isHere(m), Sessions.clientsOf(item)),
    }) catch {};
    return w.buffered();
}

fn attached(w: *Writer, here: bool, clients: u32) Writer.Error!void {
    if (!here) return if (clients > 0) w.writeAll("elsewhere") else w.writeAll("-");
    try w.writeAll("here");
    if (clients > 1) try w.print(" +{d}", .{clients - 1});
}

fn drawOverlay(v: *View, w: *Writer, s: *Sessions) Writer.Error![]const []const u8 {
    const area = v.frame.boxArea();
    switch (s.overlay orelse return &.{}) {
        .help => {
            const all = panel.helpText(&Sessions.help_sections, s.lead, &v.help_buf, &v.help_lines);
            return panel.drawScrolled(w, all, area, s, v.frame.basic_color);
        },
        .confirm => {
            var bw: Writer = .fixed(&v.box_buf);
            s.writeConfirm(&bw) catch {};
            const asked = bw.end;
            s.writeOthers(&bw) catch {};
            v.box_lines = .{ v.box_buf[0..asked], bw.buffered()[asked..], common.confirm_hint };
            if (bw.end == asked) v.box_lines[1] = common.confirm_hint;
            const lines = v.box_lines[0..if (bw.end == asked) 2 else 3];
            const r = boxes.layout(lines, .center, area) orelse return lines;
            try boxes.draw(w, r, lines, v.frame.basic_color);
            return &.{};
        },
    }
}

fn drawStatus(v: *View, w: *Writer, s: *const Sessions, overflow: []const []const u8) Writer.Error!void {
    var one: [1][]const u8 = undefined;
    const said: []const []const u8 = if (overflow.len > 0) overflow else if (s.message() orelse v.notice) |m| said: {
        one[0] = m;
        break :said &one;
    } else &.{};
    try v.frame.drawStatus(w, .{ .mode = .sessions, .leader = s.lead, .message = said }, v.game);
}

const testing = std.testing;
const keys = @import("../term/keys.zig");
const TestScreen = @import("../testing/TestScreen.zig");

const Harness = struct {
    s: Sessions = .{ .lead = .space },
    v: View,
    out: Sessions.Effects = .{},
    screen: TestScreen,
    line_buf: [1024]u8 = undefined,

    fn init(cols: u32, rows: u32) Harness {
        return .{ .v = .init(.{ .cols = cols, .rows = rows }), .screen = .init(cols, rows) };
    }

    fn list(h: *Harness, fakes: []const Sessions.Fake) !void {
        h.out.clear();
        if (!h.s.is_open) h.s.open(&h.out);
        h.s.setListing(try Sessions.fakeForTest(fakes), &h.out);
        try h.render();
    }

    fn key(h: *Harness, e: keys.Event) !void {
        h.out.clear();
        h.s.handle(.{ .key = e }, &h.out);
        try h.render();
    }

    fn render(h: *Harness) !void {
        var bytes: Writer.Allocating = .init(testing.allocator);
        defer bytes.deinit();
        try h.v.draw(&bytes.writer, &h.s);
        try h.screen.feed(bytes.written());
    }

    fn expectLine(h: *Harness, at: u32, want: []const u8) !void {
        try testing.expectEqualStrings(want, std.mem.trimEnd(u8, h.screen.line(&h.line_buf, at), " "));
    }

    fn has(h: *Harness, want: []const u8) bool {
        for (1..h.screen.rows + 1) |r| if (std.mem.find(u8, h.screen.line(&h.line_buf, @intCast(r)), want) != null) return true;
        return false;
    }
};

const several = [_]Sessions.Fake{
    .{ .id = "aaaaaa", .rom = "/r/Super Mario World.sfc", .state = .{ .info = .{ .paused = true, .clients = 2 } } },
    .{ .id = "bbbbbb", .name = "bot", .rom = "/r/a\x1b.nes", .state = .{ .info = .{ .speed = 4, .fps = 240, .frame = 599, .frame_limit = 1000, .uptime = 7384 } } },
    .{ .id = "cccccc", .state = .{ .info = .{ .clients = 1 } } },
    .{ .id = "dddddd", .state = .unresponsive },
    .{ .id = "eeeeee", .state = .other_protocol },
    .{ .id = "ffffff", .ending = true },
};

test "every column in a wide window: names, states, progress, and where each is attached" {
    var h: Harness = .init(100, 12);
    defer h.s.deinit();
    h.s.here = "aaaaaa".*;
    try h.list(&several);
    try h.expectLine(2, " name    ROM                state          speed  fps    done  uptime  attached");
    try h.expectLine(3, " aaaaaa  Super Mario World  paused         1x     60.1         1m 05s  here +1");
    try h.expectLine(4, " bot     a\\e                running        4x     240.0  59%   2h 03m  -");
    try h.expectLine(5, " cccccc  mario              running        1x     60.1         1m 05s  elsewhere");
    try h.expectLine(6, " dddddd  mario              no answer");
    try h.expectLine(7, " eeeeee  mario              other version");
    try testing.expect(std.mem.startsWith(u8, h.screen.line(&h.line_buf, 8), " ffffff  mario              ending "));
    try testing.expect(h.screen.at(3, 100).bg and !h.screen.at(4, 1).bg);
    try testing.expect(h.screen.at(2, 2).dim and !h.screen.at(3, 2).dim);
    try testing.expect(std.mem.startsWith(u8, h.screen.line(&h.line_buf, 12), " SESSIONS  ?: help  Esc: back"));
}

test "the state: a pause shows also under a panel, a panel alone doesn't read as one" {
    var h: Harness = .init(100, 12);
    defer h.s.deinit();
    try h.list(&.{
        .{ .id = "aaaaaa", .state = .{ .info = .{ .paused = true, .covered = true, .stopped = true } } },
        .{ .id = "bbbbbb", .state = .{ .info = .{ .paused = true, .covered = true, .stopped = false } } },
        .{ .id = "cccccc", .state = .{ .info = .{ .paused = true, .stopped = true } } },
    });
    for ([_][]const u8{ " aaaaaa  mario  paused ", " bbbbbb  mario  in menu ", " cccccc  mario  paused " }, 3..) |want, at|
        try testing.expect(std.mem.startsWith(u8, h.screen.line(&h.line_buf, @intCast(at)), want));
}

test "a narrow window keeps the ROM and the state, and drops the uptime and the fps first" {
    var h: Harness = .init(56, 10);
    defer h.s.deinit();
    try h.list(several[0..3]);
    try h.expectLine(2, " name    ROM                state    speed  attached");
    h.v.frame.resize(30, 10);
    h.screen = .init(30, 10);
    try h.render();
    try testing.expect(h.has("Super Mario") and !h.has("speed"));
    for ([_][2]u32{ .{ 6, 4 }, .{ 1, 3 }, .{ 0, 0 } }) |size| {
        h.v.frame.resize(size[0], size[1]);
        var bytes: Writer.Allocating = .init(testing.allocator);
        defer bytes.deinit();
        try h.v.draw(&bytes.writer, &h.s);
    }
}

test "before the first list, without sessions, the question and help" {
    var h: Harness = .init(70, 14);
    defer h.s.deinit();
    h.s.open(&h.out);
    try h.render();
    try h.expectLine(2, " " ++ Sessions.looking_text);
    try h.list(&.{});
    try h.expectLine(2, " " ++ Sessions.none_text);
    try h.list(several[0..1]);
    try h.key(.char('x'));
    try testing.expect(h.has("End Super Mario World (aaaaaa)?") and h.has("2 clients show it.") and h.has(common.confirm_hint));
    try h.key(.char('n'));
    try h.key(.char('?'));
    try testing.expect(h.has("attach: show it here") and h.has(panel.more_below));
    try h.key(.named(.escape));
    h.v.notice = "Ended mario";
    try h.render();
    try testing.expect(h.has("Ended mario"));
}

test "the sessions of one ROM say whose they are, also when none is left" {
    var h: Harness = .init(70, 14);
    defer h.s.deinit();
    h.v.only = "mario";
    try h.list(several[2..3]);
    try testing.expect(h.has("Sessions of mario"));
    try h.list(&.{});
    try h.expectLine(2, " " ++ Sessions.none_left_text);
}
