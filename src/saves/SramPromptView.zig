const std = @import("std");
const Writer = std.Io.Writer;
const boxes = @import("../ui/boxes.zig");
const common = @import("../ui/common.zig");
const panel = @import("../ui/panel.zig");
const BrowserView = @import("../browse/View.zig");
const SramPrompt = @import("SramPrompt.zig");

const View = @This();

const prefix = "File: ";
pub const reading_text = "Reading the directory… (Esc cancels)";

frame: panel.Frame,
game: []const u8 = "",
notice: ?[]const u8 = null,
reading: bool = false,
box_buf: [512]u8 = undefined,
box_lines: [2][]const u8 = undefined,

pub fn init(frame: panel.Frame) View {
    return .{ .frame = frame };
}

fn title(mode: common.StateDir) []const u8 {
    return switch (mode) {
        .save => "Export SRAM",
        .load => "Import SRAM",
    };
}

fn explanation(mode: common.StateDir) []const u8 {
    return switch (mode) {
        .save => "Writes the game's own save (SRAM) to a file.",
        .load => "Replaces the game's own save (SRAM), and resets.",
    };
}

fn hint(mode: common.StateDir) []const u8 {
    return switch (mode) {
        .save => "Enter: export  Tab: complete  Esc: close",
        .load => "Enter: import  Tab: complete  Esc: close",
    };
}

pub fn draw(v: *View, w: *Writer, x: *const SramPrompt) Writer.Error!void {
    if (try v.frame.drawTooSmall(w)) return;
    const g = v.frame.geom();
    var header = try v.frame.beginHeader(w);
    try header.plain("─ ");
    try header.plain(title(x.mode));
    try header.plain(" ");
    try v.frame.endHeader(&header);
    const rows = g.bodyRows() -| 1;
    for (0..rows) |r| {
        var l: panel.Line = try .body(w, g, g.firstRow() + @as(u32, @intCast(r)));
        try v.bodyRow(&l, x, r, rows);
        try l.end();
    }
    if (g.bodyRows() > 0) try panel.drawPrompt(w, g, g.firstRow() + rows, prefix, x.prompt.text.items, null);
    try v.frame.drawBottom(w);
    const overflow = try v.drawQuestion(w, x);
    var one: [1][]const u8 = .{v.notice orelse hint(x.mode)};
    try v.frame.drawStatus(w, .{
        .mode = .sram,
        .leader = x.config.leader,
        .message = if (overflow.len > 0) overflow else &one,
    }, v.game);
}

fn bodyRow(v: *const View, l: *panel.Line, x: *const SramPrompt, r: usize, rows: usize) Writer.Error!void {
    if (x.prompt.candidates()) |c| return BrowserView.candidateRow(l, c, r, rows, x.config.os);
    const said: ?[]const u8 = if (v.reading and x.reading != null) reading_text else x.prompt.msg;
    const said_row = @min(2, rows - 1);
    if (r == said_row) if (said) |s| {
        try l.plain(" ");
        return l.escaped(s, l.cols -| 2, true);
    };
    if (r != 0) return;
    try l.plain(" ");
    try l.plain(explanation(x.mode));
}

fn drawQuestion(v: *View, w: *Writer, x: *const SramPrompt) Writer.Error![]const []const u8 {
    if (!x.asks) return &.{};
    const area = v.frame.boxArea();
    var bw: Writer = .fixed(&v.box_buf);
    x.writeQuestion(&bw, @max(8, area.cols -| 40)) catch {};
    v.box_lines = .{ bw.buffered(), common.confirm_hint };
    const rect = boxes.layout(&v.box_lines, .center, area) orelse return &v.box_lines;
    try boxes.draw(w, rect, &v.box_lines, v.frame.basic_color);
    return &.{};
}

const testing = std.testing;
const keys = @import("../term/keys.zig");
const Listing = @import("../browse/Listing.zig");
const TestScreen = @import("../testing/TestScreen.zig");

const Harness = struct {
    x: SramPrompt,
    view: View,
    out: SramPrompt.Effects = .{},
    term: TestScreen,
    bytes: std.Io.Writer.Allocating,
    line_buf: [1024]u8 = undefined,

    fn create(cols: u32, rows: u32, mode: common.StateDir, file: []const u8) !*Harness {
        const h = try testing.allocator.create(Harness);
        h.* = .{
            .x = .init(testing.allocator, .{ .os = .linux }),
            .view = .init(.{ .cols = cols, .rows = rows }),
            .term = .init(cols, rows),
            .bytes = .init(testing.allocator),
        };
        try h.x.open(mode, file, &h.out);
        return h;
    }

    fn destroy(h: *Harness) void {
        h.x.deinit();
        h.bytes.deinit();
        testing.allocator.destroy(h);
    }

    fn press(h: *Harness, e: keys.Event) !void {
        h.out.clear();
        try h.x.handle(.{ .key = e }, &h.out);
    }

    fn render(h: *Harness) !void {
        h.bytes.clearRetainingCapacity();
        try h.view.draw(&h.bytes.writer, &h.x);
        try h.term.feed(h.bytes.written());
    }

    fn row(h: *Harness, r: u32) []const u8 {
        return std.mem.trimEnd(u8, h.term.line(&h.line_buf, r), " ");
    }

    fn expectSomewhere(h: *Harness, needle: []const u8) !void {
        for (1..h.term.rows + 1) |r| if (std.mem.find(u8, h.row(@intCast(r)), needle) != null) return;
        std.debug.print("not on the screen: {s}\n", .{needle});
        return error.TestExpectedText;
    }
};

test "the path, what it does, a failure, the candidates and the question" {
    var h = try Harness.create(60, 12, .load, "/s/a.srm");
    defer h.destroy();
    try h.render();
    try testing.expect(std.mem.startsWith(u8, h.row(1), "─ Import SRAM ──"));
    try testing.expectEqualStrings(" " ++ comptime explanation(.load), h.row(2));
    try testing.expectEqualStrings(prefix ++ "/s/a.srm", h.row(11));
    try testing.expect(h.term.at(11, prefix.len + "/s/a.srm".len + 1).bg);
    try testing.expectEqualStrings(" SRAM  " ++ comptime hint(.load), h.row(12));

    try h.x.failed("there is no such file", &h.out);
    try h.render();
    try testing.expectEqualStrings(" there is no such file", h.row(4));

    try h.press(.named(.enter));
    try h.render();
    try h.expectSomewhere("Import a.srm and reset the game?");
    try h.expectSomewhere(common.confirm_hint);
    try h.press(.named(.escape));

    try h.press(.{ .key = .{ .char = 'w' }, .mods = .{ .ctrl = true } });
    try h.press(.named(.tab));
    h.view.reading = true;
    try h.render();
    try testing.expectEqualStrings(" " ++ reading_text, h.row(4));
    var t: Listing.TestTree = try .init();
    defer t.deinit();
    try t.dirs(&.{"old"});
    try t.files(&.{"b.srm"});
    var listing = try t.read(.{ .all_files = true });
    defer listing.deinit();
    try h.x.listingReady(&listing, &h.out);
    try h.render();
    try testing.expectEqualStrings(" old/", h.row(2));
    try testing.expectEqualStrings(" b.srm", h.row(3));
    try testing.expectEqualStrings("", h.row(4));
}

test "a long path shows its end; a narrow window and a small one" {
    var h = try Harness.create(30, 6, .save, "/a/very/long/directory/of/saves/Zelda.srm");
    defer h.destroy();
    try h.render();
    try testing.expect(std.mem.endsWith(u8, h.row(5), "of/saves/Zelda.srm"));

    var s = try Harness.create(30, 3, .save, "/s/a.srm");
    defer s.destroy();
    try s.render();
    try testing.expectEqualStrings(prefix ++ "/s/a.srm", s.row(2));

    var n = try Harness.create(30, 2, .save, "/s/a.srm");
    defer n.destroy();
    try n.render();
    try testing.expectEqualStrings(panel.too_small_text, n.row(1));
}
