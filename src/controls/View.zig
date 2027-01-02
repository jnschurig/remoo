const std = @import("std");
const Writer = std.Io.Writer;
const sgr = @import("../render/sgr.zig");
const boxes = @import("../ui/boxes.zig");
const common = @import("../ui/common.zig");
const panel = @import("../ui/panel.zig");
const text = @import("../term/text.zig");
const Line = panel.Line;
const map = @import("map.zig");
const Screen = @import("Screen.zig");
const gamepad = @import("../gamepad/input.zig");
const Color = @import("../gamepad/labels.zig").Color;

const View = @This();

const title = "Controls";
const system_header = "System";
const unbound_text = "unbound";

const no_gamepad = "Gamepad: none";
const covered_mark = "*";
const covered_text = "* used by Global, not by the game";

const systems_cols = 10;
const pad_cols = 1 + gamepad.longest_label + covered_mark.len;

const Cols = struct {
    name: usize,
    key: usize,

    fn of(l: *const Line, s: *const Screen) Cols {
        const room = l.cols -| (systems_cols + 1);
        const wide: Cols, const narrow: Cols = if (s.section == .global)
            .{ .{ .name = 13, .key = 15 }, .{ .name = 13, .key = 0 } }
        else
            .{ .{ .name = 8, .key = 13 }, .{ .name = 7, .key = 8 } };
        return if (wide.name + wide.key + pad_cols <= room) wide else narrow;
    }
};

frame: panel.Frame,
game: []const u8 = "",
notice: ?[]const u8 = null,
help_buf: [panel.help_buf_len]u8 = undefined,
help_lines: [panel.max_help_lines][]const u8 = undefined,
overflow_buf: [1024]u8 = undefined,
overflow_lines: [4][]const u8 = undefined,
overflow_len: usize = 0,

pub fn init(frame: panel.Frame) View {
    return .{ .frame = frame };
}

pub fn draw(v: *View, w: *Writer, s: *Screen) Writer.Error!void {
    if (try v.frame.drawTooSmall(w)) return;
    try drawHeader(w, v.frame);
    try drawBody(w, v.frame, s);
    try v.frame.drawBottom(w);
    const overflow = try v.drawOverlay(w, s);
    try v.drawStatus(w, s, overflow);
}

fn drawHeader(w: *Writer, frame: panel.Frame) Writer.Error!void {
    var l = try frame.beginHeader(w);
    try l.plain("─ " ++ title ++ " ");
    try frame.endHeader(&l);
}

fn drawBody(w: *Writer, frame: panel.Frame, s: *Screen) Writer.Error!void {
    const g = frame.geom();
    const total = g.bodyRows();
    var row = g.firstRow();
    const last = row + total;
    var notes: [3][]const u8 = undefined;
    var n_notes: usize = 0;
    if (s.warning()) |t| {
        notes[n_notes] = t;
        n_notes += 1;
    }
    if (s.store.overridden(s.section)) {
        notes[n_notes] = Screen.overridden_text;
        n_notes += 1;
    }
    if (s.layer == .view and s.anyCovered()) {
        notes[n_notes] = covered_text;
        n_notes += 1;
    }
    for (notes[0..n_notes]) |t| {
        if (row >= last) return;
        var l: Line = try .body(w, g, row);
        try l.plain(" ");
        try l.plain(t);
        try l.end();
        row += 1;
    }
    const list_rows = (last -| row) -| 2;
    const sections = std.enums.values(map.Section);
    const section_scroll = scrollFor(@backingInt(s.section), list_rows);
    const row_scroll = scrollFor(s.row, list_rows -| 1);
    var i: usize = 0;
    while (row < last) : ({
        row += 1;
        i += 1;
    }) {
        var l: Line = try .body(w, g, row);
        switch (i) {
            0 => try l.plain(" " ++ system_header),
            1 => {
                l.pad = "─";
                try l.padTo(systems_cols);
                l.pad = " ";
            },
            else => {
                const at = section_scroll + i - 2;
                if (at < sections.len) try sectionCell(&l, s, sections[at]);
            },
        }
        try l.padTo(systems_cols);
        if (s.layer == .view) switch (i) {
            0 => try tabsRow(&l, s),
            1 => try ruleRow(&l, s),
            2 => {
                try l.plain("│");
                try headerRow(&l, s);
            },
            else => {
                try l.plain("│");
                const at = row_scroll + i - 3;
                if (at < s.rowCount()) try bindingRow(&l, s, at, frame.basic_color);
            },
        } else try l.plain(if (i == 1) "┤" else "│");
        try l.end();
    }
}

fn scrollFor(sel: usize, rows: u32) usize {
    if (rows == 0) return sel;
    return if (sel >= rows) sel + 1 - rows else 0;
}

fn sectionCell(l: *Line, s: *const Screen, sec: map.Section) Writer.Error!void {
    const sel = sec == s.section;
    if (sel) try l.w.writeAll(sgr.reverse);
    try l.plain(" ");
    try l.plain(Screen.sectionLabel(sec));
    try l.padTo(systems_cols);
    if (sel) try l.w.writeAll(sgr.no_reverse);
}

fn tabCells(l: *const Line, s: *const Screen) usize {
    const n = s.mapping().len;
    const room = l.cols -| (systems_cols + 1);
    const long = " Controller 1 ".len + 1;
    return if (n * long <= room) long - 1 else 3;
}

fn tabLabel(buf: []u8, cells: usize, i: usize) []const u8 {
    return if (cells == 3)
        std.mem.print(buf, " {d} ", .{i + 1}) catch unreachable
    else
        std.mem.print(buf, " Controller {d} ", .{i + 1}) catch unreachable;
}

fn tabsRow(l: *Line, s: *const Screen) Writer.Error!void {
    if (s.section == .global) return l.plain("│ Any gamepad, every system");
    const cells = tabCells(l, s);
    try l.plain("│");
    for (0..s.mapping().len) |i| {
        var buf: [16]u8 = undefined;
        if (i == s.tab) try l.w.writeAll(sgr.reverse);
        try l.plain(tabLabel(&buf, cells, i));
        if (i == s.tab) try l.w.writeAll(sgr.no_reverse);
        try l.plain("│");
    }
}

fn ruleRow(l: *Line, s: *const Screen) Writer.Error!void {
    try l.plain("┼");
    if (s.section == .global) {
        l.pad = "─";
        return;
    }
    const cells = tabCells(l, s);
    for (0..s.mapping().len) |_| {
        for (0..cells) |_| try l.plain("─");
        try l.plain("┴");
    }
    l.pad = "─";
}

fn headerRow(l: *Line, s: *const Screen) Writer.Error!void {
    const cols: Cols = .of(l, s);
    const base = l.at;
    try l.w.writeAll(sgr.dim);
    if (cols.key > 0) {
        try l.padTo(base + cols.name);
        try l.plain(if (s.section == .global) " Keyboard" else " Key");
    }
    try l.padTo(base + cols.name + cols.key);
    try l.plain(" ");
    if (s.section == .global) {
        try l.plain("Gamepad");
    } else if (s.gamepads[s.tab]) |*id| {
        const name = id.name.slice();
        const prefix = "Gamepad: ";
        if (prefix.len + text.escapedWidth(name, .{}) <= l.cols - l.at) try l.plain(prefix);
        try l.escaped(name, l.cols, false);
    } else try l.plain(no_gamepad);
    try l.w.writeAll(sgr.no_dim);
}

fn bindingRow(l: *Line, s: *const Screen, at: usize, basic_color: bool) Writer.Error!void {
    const cols: Cols = .of(l, s);
    const selected = at == s.row;
    const base = l.at;
    const t = s.targetAt(at);
    if (selected) try l.w.writeAll(sgr.reverse);
    try l.plain(" ");
    try l.plain(switch (t) {
        .button => |sl| Screen.buttonLabel(sl.button),
        .function => |f| Screen.functionLabel(f),
    });
    try l.padTo(base + cols.name);
    if (selected) try l.w.writeAll(sgr.no_reverse);

    if (cols.key > 0) {
        var buf: [32]u8 = undefined;
        var kw: Writer = .fixed(&buf);
        const bound = switch (t) {
            .button => |sl| if (s.mapping().get(sl)) |k| bound: {
                Screen.writeKey(k, &kw) catch unreachable;
                break :bound true;
            } else false,
            .function => |f| bound: {
                s.writeFunctionKeys(f, &kw) catch {};
                break :bound true;
            },
        };
        try cell(l, .{
            .text = if (bound) kw.buffered() else unbound_text,
            .dim = !bound or t == .function,
            .selected = selected and t == .button and s.column == .key,
            .cols = cols.key,
        });
    }
    const covered = t == .button and s.coveredBy(t.button) != null;
    var buf: [gamepad.longest_label + covered_mark.len]u8 = undefined;
    const input = s.padOf(t);
    try cell(l, .{
        .text = if (input) |i| std.mem.print(&buf, "{s}{s}", .{ s.padLabel(t, i), if (covered) covered_mark else "" }) catch unreachable else unbound_text,
        .dim = input == null or covered,
        .selected = selected and (t == .function or s.column == .pad),
        .color = if (input == null or covered or basic_color) null else s.labelsFor(t).color(input.?),
        .cols = pad_cols,
    });
}

const Cell = struct {
    text: []const u8,
    dim: bool,
    selected: bool,
    color: ?Color = null,
    cols: usize,
};

fn colorCode(c: Color) []const u8 {
    return switch (c) {
        .blue => sgr.info_fg,
        .red => sgr.warning_fg,
        .pink => sgr.pink_fg,
        .green => sgr.green_fg,
        .yellow => sgr.caution_fg,
    };
}

fn cell(l: *Line, c: Cell) Writer.Error!void {
    const base = l.at;
    if (c.selected) try l.w.writeAll(sgr.reverse);
    try l.plain(" ");
    if (c.dim) try l.w.writeAll(sgr.dim);
    const color = if (c.selected) null else c.color;
    if (color) |k| try l.w.writeAll(colorCode(k));
    try l.escaped(c.text, c.cols - 1, false);
    if (color != null) try l.w.writeAll(sgr.default_fg);
    if (c.dim) try l.w.writeAll(sgr.no_dim);
    try l.padTo(base + c.cols);
    if (c.selected) try l.w.writeAll(sgr.no_reverse);
}

fn drawOverlay(v: *View, w: *Writer, s: *Screen) Writer.Error![]const []const u8 {
    const area = v.frame.boxArea();
    const o = s.overlay orelse return &.{};
    var buf: [512]u8 = undefined;
    var lines_buf: [8][]const u8 = undefined;
    const lines: []const []const u8 = switch (o) {
        .help => {
            s.setPageRows(area.rows -| 3);
            const all = panel.helpText(&Screen.help_sections, s.config.leader, &v.help_buf, &v.help_lines);
            return panel.drawScrolled(w, all, area, s, v.frame.basic_color);
        },
        .err => s.errLines(),
        .prompt => blk: {
            var bw: Writer = .fixed(&buf);
            s.writePrompt(&bw) catch {};
            var n: usize = 0;
            var asked = std.mem.splitScalar(u8, bw.buffered(), '\n');
            while (asked.next()) |line| : (n += 1) lines_buf[n] = line;
            var rest = s.message() orelse "";
            while (rest.len > 0 and n < lines_buf.len) : (n += 1) {
                const cut = text.wrapFit(rest, @max(area.cols -| boxes.frame_cols, 1));
                lines_buf[n] = rest[0..cut];
                rest = rest[cut..];
            }
            break :blk lines_buf[0..n];
        },
        .confirm => blk: {
            var bw: Writer = .fixed(&buf);
            s.writeConfirm(&bw) catch {};
            lines_buf[0..2].* = .{ bw.buffered(), common.confirm_hint };
            break :blk lines_buf[0..2];
        },
    };
    const r = boxes.layout(lines, .center, area) orelse {
        v.overflow_len = 0;
        var ow: Writer = .fixed(&v.overflow_buf);
        for (lines, 0..) |line, i| {
            if (i == v.overflow_lines.len) break;
            const start = ow.end;
            ow.writeAll(line) catch {};
            v.overflow_lines[i] = ow.buffered()[start..];
            v.overflow_len = i + 1;
        }
        return v.overflow_lines[0..v.overflow_len];
    };
    try boxes.draw(w, r, lines, v.frame.basic_color);
    return &.{};
}

fn drawStatus(v: *View, w: *Writer, s: *const Screen, overflow: []const []const u8) Writer.Error!void {
    var notice: [1][]const u8 = undefined;
    const in_prompt = if (s.overlay) |o| o == .prompt else false;
    const own = if (in_prompt) null else s.message();
    const message: []const []const u8 = if (overflow.len > 0) overflow else if (own orelse v.notice) |m| blk: {
        notice[0] = m;
        break :blk &notice;
    } else &.{};
    try v.frame.drawStatus(w, .{
        .mode = .controls,
        .leader = s.config.leader,
        .message = message,
    }, v.game);
}

const testing = std.testing;
const keys = @import("../term/keys.zig");
const TestScreen = @import("../testing/TestScreen.zig");

const Harness = struct {
    ctl: Screen.Harness = .{},
    view: View = undefined,
    term: TestScreen = undefined,
    bytes: std.Io.Writer.Allocating = undefined,
    line_buf: [1024]u8 = undefined,

    fn create(cols: u32, rows: u32) !*Harness {
        const h = try testing.allocator.create(Harness);
        h.* = .{};
        h.ctl.init(.{});
        h.view = .init(.{ .cols = cols, .rows = rows });
        h.term = .init(cols, rows);
        h.bytes = .init(testing.allocator);
        return h;
    }

    fn destroy(h: *Harness) void {
        h.bytes.deinit();
        testing.allocator.destroy(h);
    }

    fn char(h: *Harness, c: u21) void {
        _ = h.ctl.char(c);
    }

    fn named(h: *Harness, n: keys.Named) void {
        _ = h.ctl.named(n);
    }

    fn openAt(h: *Harness, at: ?map.System) void {
        h.ctl.openAt(at);
    }

    fn render(h: *Harness) !void {
        h.bytes.clearRetainingCapacity();
        try h.view.draw(&h.bytes.writer, &h.ctl.screen);
        try h.term.feed(h.bytes.written());
    }

    fn line(h: *Harness, row: u32) []const u8 {
        return h.term.line(&h.line_buf, row);
    }

    fn trimmed(h: *Harness, row: u32) []const u8 {
        return std.mem.trimEnd(u8, h.line(row), " ");
    }

    fn lineHas(h: *Harness, row: u32, needle: []const u8) bool {
        return std.mem.find(u8, h.line(row), needle) != null;
    }

    fn rowSelected(h: *const Harness, row: u32, from: u32, to: u32) bool {
        for (from..to + 1) |c| if (!h.term.at(row, @intCast(c)).bg) return false;
        return true;
    }
};

fn isTitleRule(line: []const u8) bool {
    const head = "─ " ++ title ++ " ";
    if (!std.mem.startsWith(u8, line, head)) return false;
    const rest = line[head.len..];
    if (rest.len == 0 or rest.len % "─".len != 0) return false;
    var i: usize = 0;
    while (i < rest.len) : (i += "─".len) if (!std.mem.eql(u8, rest[i..][0.."─".len], "─")) return false;
    return true;
}

test "system list: a pane of system names, the selection; the status line" {
    var h = try Harness.create(80, 10);
    defer h.destroy();
    h.openAt(null);
    try h.render();
    try testing.expect(isTitleRule(h.line(1)));
    try testing.expectEqualStrings(" System   │", h.trimmed(2));
    try testing.expectEqualStrings("──────────┤", h.trimmed(3));
    try testing.expectEqualStrings(" Global   │", h.trimmed(4));
    try testing.expectEqualStrings(" SNES     │", h.trimmed(5));
    try testing.expectEqualStrings(" NES      │", h.trimmed(6));
    try testing.expectEqualStrings(" Game Boy │", h.trimmed(7));
    try testing.expectEqualStrings(" RetroPad │", h.trimmed(8));
    try testing.expectEqualStrings("          │", h.trimmed(9));
    try testing.expect(h.rowSelected(5, 1, 10));
    try testing.expect(!h.term.at(5, 11).bg);
    try testing.expect(!h.rowSelected(4, 1, 10));
    try testing.expect(std.mem.startsWith(u8, h.line(10), " CONTROLS  ?: help  Esc: back  Space: close"));

    h.char('j');
    h.char('j');
    try h.render();
    try testing.expect(h.rowSelected(7, 1, 10));
    try testing.expect(!h.rowSelected(5, 1, 10));

    const gb = h.ctl.store.systems.getPtr(.gb);
    gb.source = .config;
    gb.config_sets = true;
    gb.saved = map.System.gb.defaults();
    try h.render();
    try testing.expectEqualStrings(" " ++ Screen.overridden_text, h.trimmed(2));
    try testing.expectEqualStrings(" System   │", h.trimmed(3));
    h.char('k');
    try h.render();
    try testing.expectEqualStrings(" System   │", h.trimmed(2));
}

test "system view: the systems pane stays, a divider, tabs, button rows, the selection" {
    var h = try Harness.create(50, 16);
    defer h.destroy();
    h.ctl.bindPads(.nes);
    h.openAt(.nes);
    try h.render();
    try testing.expect(isTitleRule(h.line(1)));
    try testing.expectEqualStrings(" System   │ Controller 1 │ Controller 2 │", h.trimmed(2));
    try testing.expectEqualStrings("──────────┼──────────────┴──────────────┴─────────", h.trimmed(3));
    try testing.expectEqualStrings(" Global   │         Key          Gamepad: none", h.trimmed(4));
    try testing.expectEqualStrings(" SNES     │ Up      e            D-pad up", h.trimmed(5));
    try testing.expectEqualStrings(" NES      │ Down    d            D-pad down", h.trimmed(6));
    try testing.expectEqualStrings(" Game Boy │ Left    s            D-pad left", h.trimmed(7));
    try testing.expectEqualStrings(" RetroPad │ Right   f            D-pad right", h.trimmed(8));
    try testing.expectEqualStrings("          │ Select  g            Select", h.trimmed(12));
    try testing.expectEqualStrings("          │", h.trimmed(13));
    try testing.expect(h.rowSelected(6, 1, 10));
    try testing.expect(!h.term.at(6, 11).bg);
    try testing.expect(h.term.at(2, 13).bg and !h.term.at(2, 28).bg);
    try testing.expect(h.rowSelected(5, 12, 32));
    try testing.expect(!h.term.at(5, 11).bg and !h.term.at(5, 33).bg);
    h.char('l');
    try h.render();
    try testing.expect(h.rowSelected(5, 12, 19) and h.rowSelected(5, 33, 47));
    try testing.expect(!h.term.at(5, 20).bg and !h.term.at(5, 32).bg);
    h.char('h');

    h.char('L');
    h.char('j');
    try h.render();
    try testing.expect(h.term.at(2, 28).bg and !h.term.at(2, 13).bg);
    try testing.expectEqualStrings(" NES      │ Down    unbound      D-pad down", h.trimmed(6));
    try testing.expect(h.term.at(6, 21).dim and !h.term.at(6, 13).dim);
    try testing.expect(h.rowSelected(6, 12, 32));
    try testing.expect(!h.term.at(5, 13).bg);

    h.char('H');
    h.named(.enter);
    h.named(.up);
    h.char('j');
    h.named(.backspace);
    try h.render();
    try testing.expectEqualStrings(" NES      │ Down    ↑            D-pad down", h.trimmed(6));
    try testing.expectEqualStrings(" Game Boy │ Left    unbound      D-pad left", h.trimmed(7));

    h.char('h');
    try h.render();
    try testing.expectEqualStrings(" System   │", h.trimmed(2));
    try testing.expectEqualStrings("──────────┤", h.trimmed(3));
    try testing.expectEqualStrings(" NES      │", h.trimmed(6));
    try testing.expectEqualStrings(" RetroPad │", h.trimmed(8));
    try testing.expectEqualStrings("          │", h.trimmed(9));
    try testing.expect(h.rowSelected(6, 1, 10));
}

test "an unbound gamepad button is shown like an unbound key, on every controller" {
    var h = try Harness.create(50, 16);
    defer h.destroy();
    h.openAt(.nes);
    try h.render();
    try testing.expectEqualStrings(" SNES     │ Up      e            unbound", h.trimmed(5));
    h.char('L');
    try h.render();
    try testing.expectEqualStrings(" SNES     │ Up      unbound      unbound", h.trimmed(5));
    try testing.expect(h.term.at(5, 21).dim and h.term.at(5, 34).dim);
}

test "system view: short tab labels when the long ones don't fit" {
    var h = try Harness.create(40, 16);
    defer h.destroy();
    h.openAt(.snes);
    h.char('a');
    try h.render();
    try testing.expectEqualStrings(" System   │ 1 │ 2 │ 3 │", h.trimmed(2));
    try testing.expectEqualStrings("──────────┼───┴───┴───┴─────────────────", h.trimmed(3));
}

test "system view scrolls to keep the selected row in view" {
    var h = try Harness.create(40, 9);
    defer h.destroy();
    h.ctl.bindPads(.snes);
    h.openAt(.snes);
    for (0..11) |_| h.char('j');
    try h.render();
    try testing.expectEqualStrings(" System   │ 1 │ 2 │", h.trimmed(2));
    try testing.expectEqualStrings(" RetroPad │ Select g       Select", h.trimmed(8));
    try testing.expect(h.rowSelected(8, 12, 26));
    try testing.expectEqualStrings(" Global   │        Key     Gamepad: none", h.trimmed(4));
    try testing.expectEqualStrings(" SNES     │ L      a       L1", h.trimmed(5));
}

test "the prompt box: the question, a refusal under it, and the move question" {
    var h = try Harness.create(80, 16);
    defer h.destroy();
    h.openAt(.snes);
    h.named(.enter);
    try h.render();
    try h.term.expectReads("Press a key or gamepad button for controller 1 Up · Esc cancels");

    h.char(' ');
    try h.render();
    try h.term.expectReads("for controller 1 Up · Esc cancels Space key reserved as leader");
    try testing.expect(!h.lineHas(16, "reserved as"));

    h.char('k');
    try h.render();
    try h.term.expectReads("\"k\" is controller 1 B. Enter: move it here · Esc: cancel");
}

test "the prompt of a run fits in 40 columns, with its progress and the row it is on" {
    var h = try Harness.create(40, 20);
    defer h.destroy();
    h.openAt(.snes);
    h.char('b');
    for (0..11) |_| h.named(.escape);
    try h.render();
    try h.term.expectReads("12/12: Press a key or gamepad button for controller 1 Select · Esc skips");
    try testing.expect(h.rowSelected(16, 12, 18));
    h.char('e');
    try h.render();
    try h.term.expectReads("12/12: \"e\" is controller 1 Up. Enter: move it here · Esc: skip");
}

test "confirmation, error and help boxes; a message on the status line" {
    var h = try Harness.create(80, 14);
    defer h.destroy();
    h.openAt(.snes);
    h.char('R');
    try h.render();
    try h.term.expectReads("Reset SNES to defaults? " ++ common.confirm_hint);
    h.named(.enter);
    try h.render();
    try testing.expect(!h.term.reads("Reset SNES"));

    h.ctl.out.clear();
    h.ctl.screen.showError(&.{ "could not save controls.lua: AccessDenied", "kept until remoo quits" }, &h.ctl.out);
    try h.render();
    try h.term.expectReads("could not save controls.lua: AccessDenied kept until remoo quits");
    h.char('x');

    h.char('?');
    try h.render();
    try testing.expect(h.lineHas(2, "Systems"));
    try testing.expect(h.lineHas(12, panel.more_below));
    h.char('G');
    try h.render();
    try testing.expect(h.lineHas(2, panel.more_above));
    try testing.expect(h.lineHas(12, "close help"));
    h.named(.escape);
    try h.render();
    try testing.expect(!h.lineHas(2, "Systems"));
}

test "warnings: not saved, not required, and the override note in the view" {
    var h = try Harness.create(100, 18);
    defer h.destroy();
    h.ctl.store.path = null;
    h.openAt(null);
    try h.render();
    try testing.expectEqualStrings(" " ++ Screen.not_saved_text, h.trimmed(2));
    try testing.expectEqualStrings(" System   │", h.trimmed(3));

    h.ctl.store.path = "/x/controls.lua";
    h.ctl.store.required = false;
    try h.render();
    try testing.expectEqualStrings(" " ++ Screen.not_required_text, h.trimmed(2));

    h.ctl.store.required = true;
    const s = h.ctl.store.systems.getPtr(.snes);
    s.config_sets = true;
    s.saved = map.System.snes.defaults();
    h.named(.enter);
    try h.render();
    try testing.expectEqualStrings(" " ++ Screen.overridden_text, h.trimmed(2));
    try testing.expect(std.mem.endsWith(u8, h.trimmed(3), "│ Controller 1 │ Controller 2 │"));
}

test "too small, a box with no room on the status line, and a panel over a game" {
    var s = try Harness.create(30, 2);
    defer s.destroy();
    s.openAt(null);
    try s.render();
    try testing.expectEqualStrings(panel.too_small_text, s.trimmed(1));

    var n = try Harness.create(18, 8);
    defer n.destroy();
    n.openAt(.snes);
    n.char('R');
    try n.render();
    try testing.expectEqualStrings(" CONTROLS  Reset S", n.line(8));

    const hashes: [80]u8 = @splat('#');
    var h = try Harness.create(80, 24);
    defer h.destroy();
    const p = panel.panelFor(80, 24).?;
    h.view.frame.panel = p;
    h.view.game = "Zel\x1bda";
    h.ctl.bindPads(.nes);
    for (1..24) |r| {
        var buf: [16]u8 = undefined;
        try h.term.feed(try std.mem.print(&buf, "\x1b[{d};1H", .{r}));
        try h.term.feed(&hashes);
    }
    h.openAt(.nes);
    try h.render();
    try testing.expectEqualStrings(&hashes, h.line(1));
    try testing.expectEqualStrings(&hashes, h.line(p.row + p.rows));
    try testing.expect(std.mem.startsWith(u8, h.line(p.row), hashes[0..10] ++ "┌─ Controls ──"));
    try testing.expect(std.mem.endsWith(u8, h.line(p.row), "──┐" ++ hashes[0..10]));
    try testing.expect(std.mem.startsWith(u8, h.line(p.row + 1), hashes[0..10] ++ "│ System   │ Controller 1 │ Controller 2 │ "));
    try testing.expect(std.mem.endsWith(u8, h.line(p.row + 1), "│" ++ hashes[0..10]));
    try testing.expect(std.mem.startsWith(u8, h.line(p.row + 2), hashes[0..10] ++ "│──────────┼──────────────┴"));
    try testing.expect(std.mem.endsWith(u8, h.line(p.row + 2), "─│" ++ hashes[0..10]));
    try testing.expect(std.mem.startsWith(u8, h.line(p.row + 3), hashes[0..10] ++ "│ Global   │         Key          Gamepad: none"));
    try testing.expect(std.mem.startsWith(u8, h.line(p.row + 4), hashes[0..10] ++ "│ SNES     │ Up      e            D-pad up"));
    try testing.expect(h.rowSelected(p.row + 4, p.col + 12, p.col + 32));
    try testing.expect(h.rowSelected(p.row + 5, p.col + 1, p.col + 10));
    try testing.expect(std.mem.startsWith(u8, h.line(p.row + p.rows - 1), hashes[0..10] ++ "└──"));
    try testing.expect(h.lineHas(24, "Zel\\eda · paused"));
    h.char('?');
    try h.render();
    try testing.expectEqualStrings(&hashes, h.line(p.row + p.rows));
    try testing.expectEqualStrings(&hashes, h.line(p.row - 1));
}

test "the gamepad column names the controller's gamepad, and marks what Global covers" {
    var h = try Harness.create(60, 18);
    defer h.destroy();
    h.ctl.bindPads(.snes);
    h.ctl.screen.gamepads[0] = .init(.{ .name = "DualSense" });
    h.ctl.screen.gamepads[1] = .init(.{ .name = "Xbox Series X\x1b Controller" });
    h.ctl.store.global.mapping.pad.set(.mute, .south);
    h.openAt(.snes);
    try h.render();
    try testing.expect(std.mem.startsWith(u8, h.line(2), " * used by Global, not by the game"));
    try testing.expectEqualStrings(" Global   │         Key          Gamepad: DualSense", h.trimmed(5));
    try testing.expectEqualStrings("          │ B       k            South*", h.trimmed(11));
    try testing.expect(h.term.at(11, 34).dim and !h.term.at(10, 34).dim);
    h.char('L');
    try h.render();
    try testing.expect(h.lineHas(5, "Key          Xbox Series X"));
    h.char('L');
    h.ctl.store.global.mapping.pad.set(.mute, .r3);
    try h.render();
    try testing.expectEqualStrings(" System   │ Controller 1 │ Controller 2 │", h.trimmed(2));
}

test "Global: its functions, their keys for reference, and in a narrow window without them" {
    var h = try Harness.create(60, 18);
    defer h.destroy();
    h.ctl.store.global.mapping.pad.set(.pause, .rstick_right);
    h.ctl.openGlobal();
    h.char('j');
    try h.render();
    try testing.expectEqualStrings(" System   │ Any gamepad, every system", h.trimmed(2));
    try testing.expectEqualStrings(" Global   │              Keyboard       Gamepad", h.trimmed(4));
    try testing.expectEqualStrings(" SNES     │ TUI mode     Esc            unbound", h.trimmed(5));
    try testing.expectEqualStrings(" NES      │ Pause        Space p        R-stick right", h.trimmed(6));
    try testing.expectEqualStrings("          │ Quick save   Ctrl-S         unbound", h.trimmed(11));
    try testing.expectEqualStrings("          │ Volume down  Space a j      unbound", h.trimmed(15));
    try testing.expect(h.term.at(6, 26).dim and h.rowSelected(6, 12, 24) and h.rowSelected(6, 40, 54) and !h.term.at(6, 30).bg);

    var n = try Harness.create(40, 18);
    defer n.destroy();
    n.ctl.store.global.mapping.pad.set(.normal_speed, .rstick_right);
    n.ctl.openGlobal();
    try n.render();
    try testing.expectEqualStrings(" Global   │              Gamepad", n.trimmed(4));
    try testing.expectEqualStrings("          │ Normal speed R-stick right", n.trimmed(9));
}

test "every key and gamepad label is readable in 40 columns" {
    var h = try Harness.create(40, 20);
    defer h.destroy();
    h.ctl.bindPads(.snes);
    h.ctl.screen.gamepads[0] = .init(.{ .name = "Wireless Controller" });
    h.openAt(.snes);
    h.named(.backspace);
    h.char('j');
    h.named(.enter);
    _ = h.ctl.pad(.rstick_right);
    h.char('j');
    h.named(.enter);
    h.named(.left_shift);
    try h.render();
    try testing.expect(h.lineHas(4, "Key     Wireless"));
    try testing.expectEqualStrings(" SNES     │ Up     unbound D-pad up", h.trimmed(5));
    try testing.expectEqualStrings(" NES      │ Down   d       R-stick right", h.trimmed(6));
    try testing.expect(h.lineHas(7, "Left   Left"));
    try testing.expect(h.lineHas(7, " D-pad left"));

    h.ctl.store.global.mapping.pad.set(.normal_speed, .r3);
    h.named(.enter);
    _ = h.ctl.pad(.r3);
    try h.render();
    try h.term.expectReads("for controller 1 Left · Esc cancels R3 reserved as Normal speed (Global)");
}

const labels = @import("../gamepad/labels.zig");

fn gamepadOf(name: []const u8, model: labels.Model) @import("../gamepad/Ports.zig").Identity {
    return .init(.{ .name = name, .labels = labels.for_tests.sample(model) });
}

test "the gamepad column shows what is printed on the controller's own gamepad, also after it is gone" {
    var h = try Harness.create(60, 18);
    defer h.destroy();
    h.ctl.bindPads(.snes);
    h.ctl.screen.label_style = .symbols;
    h.ctl.screen.setGamepad(0, gamepadOf("DualSense", .ps5));
    h.ctl.screen.setGamepad(1, gamepadOf("Odd Pad", .unknown));
    h.openAt(.snes);
    try h.render();
    try testing.expectEqualStrings(" SNES     │ Up      e            D-pad ↑", h.trimmed(5));
    try testing.expectEqualStrings("          │ B       k            ✕", h.trimmed(10));
    try testing.expectEqualStrings("          │ X       i            △", h.trimmed(11));
    h.ctl.screen.setGamepad(0, null);
    try h.render();
    try testing.expect(h.lineHas(4, "Gamepad: none"));
    try testing.expectEqualStrings("          │ B       k            ✕", h.trimmed(10));
    h.ctl.screen.setGamepad(0, gamepadOf("Xbox", .xbox));
    try h.render();
    try testing.expectEqualStrings("          │ B       k            A", h.trimmed(10));
    h.ctl.screen.label_style = .words;
    h.ctl.screen.setGamepad(0, gamepadOf("DualSense", .ps5));
    try h.render();
    try testing.expectEqualStrings("          │ B       k            Cross", h.trimmed(10));
    h.char('L');
    try h.render();
    try testing.expectEqualStrings("          │ B       unbound      j01", h.trimmed(10));
    try testing.expectEqualStrings(" SNES     │ Up      unbound      D-pad up", h.trimmed(5));
}

test "symbols have their brand's color, but not when selected, covered or in basic colors" {
    var h = try Harness.create(60, 18);
    defer h.destroy();
    h.ctl.bindPads(.snes);
    h.ctl.screen.label_style = .symbols;
    h.ctl.screen.setGamepad(0, gamepadOf("DualSense", .ps5));
    h.openAt(.snes);
    try h.render();
    try testing.expectEqual(75, h.term.at(10, 34).fg);
    try testing.expectEqual(114, h.term.at(11, 34).fg);
    try testing.expectEqual(null, h.term.at(10, 22).fg);
    try testing.expectEqual(null, h.term.at(5, 34).fg);
    h.ctl.screen.column = .pad;
    for (0..5) |_| h.char('j');
    try h.render();
    try testing.expect(h.term.at(10, 34).bg);
    try testing.expectEqual(null, h.term.at(10, 34).fg);
    h.view.frame.basic_color = true;
    try h.render();
    try testing.expectEqual(null, h.term.at(11, 34).fg);
    h.view.frame.basic_color = false;
    h.ctl.store.global.mapping.pad.set(.mute, .north);
    try h.render();
    try testing.expect(h.lineHas(12, "△*"));
    try testing.expectEqual(null, h.term.at(12, 34).fg);
}

test "Global shows the labels of the connected gamepad with the lowest number" {
    var h = try Harness.create(60, 18);
    defer h.destroy();
    h.ctl.screen.label_style = .symbols;
    h.ctl.store.global.mapping.pad.set(.pause, .south);
    h.ctl.openGlobal();
    try h.render();
    try testing.expect(h.lineHas(6, " South"));
    h.ctl.screen.setGamepad(3, gamepadOf("DualSense", .ps5));
    try h.render();
    try testing.expect(h.lineHas(6, " ✕"));
    h.ctl.screen.setGamepad(1, gamepadOf("Pro Controller", .nintendo_switch));
    try h.render();
    try testing.expect(h.lineHas(6, " B"));
    h.ctl.screen.setGamepad(1, null);
    try h.render();
    try testing.expect(h.lineHas(6, " ✕"));
}

test "every model's labels fit in 40 columns" {
    for (std.enums.values(labels.Model)) |m| for ([_]labels.Style{ .symbols, .words }) |style| {
        var h = try Harness.create(40, 24);
        defer h.destroy();
        h.ctl.screen.label_style = style;
        h.ctl.screen.setGamepad(0, gamepadOf("Pad", m));
        h.openAt(.retropad);
        const buttons = map.System.retropad.buttons();
        const inputs = std.enums.values(gamepad.Input);
        var from: usize = 0;
        while (from < inputs.len) : (from += buttons.len) {
            const some = inputs[from..@min(from + buttons.len, inputs.len)];
            const pad = &h.ctl.store.systems.getPtr(.retropad).mapping.controllers[0].pad;
            pad.* = .initFill(null);
            for (some, buttons[0..some.len]) |i, b| pad.set(b, i);
            try h.render();
            for (some, 0..) |i, n| try testing.expect(std.mem.endsWith(u8, h.trimmed(@intCast(5 + n)), h.ctl.screen.padLabel(.{ .button = .{ .port = 0, .button = .a } }, i)));
        }
    };
}
