const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const keys = @import("../term/keys.zig");
const text = @import("../term/text.zig");
const sgr = @import("../render/sgr.zig");
const common = @import("../ui/common.zig");
const keytable = @import("../ui/keytable.zig");
const leader = @import("../ui/leader.zig");
const ListCursor = @import("../ui/ListCursor.zig");
const panel = @import("../ui/panel.zig");
const statusline = @import("../ui/statusline.zig");
const Messages = @import("Messages.zig");

const log = std.log.scoped(.play);

const View = @This();

const folded_rows = 5;
const copy_start = "\x1b]52;c;";
const copy_end = "\x1b\\";
const none_text = "No messages yet";

const Action = enum { down, up, page_down, page_up, first, last, fold, raw, copy_line, copy_block, command, help, close, back, ctrl_c };

const Keys = keytable.KeyTable(Action);

const list_keys = [_]Keys.Binding{
    .{ .keys = &.{ .{ .char = 'j' }, .{ .named = .down } }, .label = "down", .action = .down },
    .{ .keys = &.{ .{ .char = 'k' }, .{ .named = .up } }, .label = "up", .action = .up },
    .{ .keys = &.{ .{ .char = 'g' }, .{ .named = .home } }, .label = "first", .action = .first },
    .{ .keys = &.{ .{ .char = 'G' }, .{ .named = .end } }, .label = "last", .action = .last },
    .{ .keys = &.{ .{ .named = .page_down }, .{ .ctrl = 'd' } }, .label = "page down", .action = .page_down },
    .{ .keys = &.{ .{ .named = .page_up }, .{ .ctrl = 'u' } }, .label = "page up", .action = .page_up },
    .{ .keys = &.{.{ .named = .enter }}, .label = "fold or unfold the answer", .action = .fold },
    .{ .keys = &.{.{ .char = 'r' }}, .label = "the answer as text or raw JSON", .action = .raw },
    .{ .keys = &.{.{ .char = 'y' }}, .label = "copy the line", .action = .copy_line },
    .{ .keys = &.{.{ .char = 'Y' }}, .label = "copy the block", .action = .copy_block },
    .{ .keys = &.{.{ .char = ':' }}, .label = "command", .action = .command },
    .{ .keys = &.{.{ .char = '?' }}, .label = "help", .action = .help },
    .{ .keys = &.{ .leader, .{ .named = .escape } }, .label = "close", .action = .close },
};

const common_keys = [_]Keys.Binding{
    .{ .keys = &.{.{ .ctrl = 'c' }}, .label = "close, and quit (twice)", .action = .ctrl_c },
};

const help_keys = [_]Keys.Binding{
    .{ .keys = &.{ .{ .char = 'j' }, .{ .named = .down } }, .label = "scroll down", .action = .down },
    .{ .keys = &.{ .{ .char = 'k' }, .{ .named = .up } }, .label = "scroll up", .action = .up },
    .{ .keys = &.{ .{ .named = .page_down }, .{ .ctrl = 'd' } }, .label = "page down", .action = .page_down },
    .{ .keys = &.{ .{ .named = .page_up }, .{ .ctrl = 'u' } }, .label = "page up", .action = .page_up },
    .{ .keys = &.{ .{ .char = 'g' }, .{ .named = .home } }, .label = "top", .action = .first },
    .{ .keys = &.{ .{ .char = 'G' }, .{ .named = .end } }, .label = "bottom", .action = .last },
    .{ .keys = &.{ .{ .char = '?' }, .{ .named = .escape }, .{ .named = .enter } }, .label = "close help", .action = .back },
};

const help_sections = [_]Keys.HelpSection{
    .{ .title = "Messages", .bindings = &(list_keys ++ common_keys) },
    .{ .title = "Help (?)", .bindings = &help_keys },
};

pub const Did = struct {
    closed: bool = false,
    command: bool = false,
    said: ?[]const u8 = null,
    handoff: ?keys.Event = null,
};

const bracket_cols = 2;

const Part = enum {
    head,
    answer,
    more,

    fn column(p: Part) usize {
        return bracket_cols + @as(usize, if (p == .head) 3 else 5);
    }
};

const Row = struct {
    id: Messages.Id,
    part: Part,
    start: usize,
    end: usize = 0,
    hidden: usize = 0,
};

const Spot = struct {
    id: Messages.Id,
    in_answer: bool,
    start: usize,

    fn of(r: Row) Spot {
        return .{ .id = r.id, .in_answer = r.part != .head, .start = r.start };
    }

    fn isAfter(s: Spot, other: Spot) bool {
        if (s.id != other.id) return s.id > other.id;
        if (s.in_answer != other.in_answer) return s.in_answer;
        return s.start > other.start;
    }
};

const Target = union(enum) { newest, answer: Messages.Id, spot: Spot };

const Arranged = struct { version: u64, last_id: Messages.Id, cols: usize };

gpa: Allocator,
lead: leader.Key,
frame: panel.Frame,
game: []const u8 = "",
notice: ?[]const u8 = null,
is_open: bool = false,
dirty: bool = false,
rows: std.ArrayList(Row) = .empty,
arranged: ?Arranged = null,
target: ?Target = null,
clip: []u8 = &.{},
cursor: ListCursor = .{},
help: bool = false,
help_scroll: usize = 0,
help_buf: [panel.help_buf_len]u8 = undefined,
help_lines: [panel.max_help_lines][]const u8 = undefined,

pub fn init(gpa: Allocator, lead: leader.Key, frame: panel.Frame) View {
    return .{ .gpa = gpa, .lead = lead, .frame = frame };
}

pub fn deinit(v: *View) void {
    v.rows.deinit(v.gpa);
    v.gpa.free(v.clip);
    v.* = undefined;
}

pub fn open(v: *View, m: *Messages, at: ?Messages.Id) void {
    if (!v.is_open) log.info("messages opened", .{});
    v.is_open = true;
    v.help = false;
    v.dirty = true;
    v.target = if (at) |id| .{ .answer = id } else .newest;
    if (at) |id| m.fold(id, false);
}

pub fn close(v: *View) void {
    log.info("messages closed", .{});
    v.is_open = false;
    v.help = false;
    v.rows.clearAndFree(v.gpa);
    v.arranged = null;
}

pub fn outdated(v: *const View, m: *const Messages) bool {
    const a = v.arranged orelse return true;
    return v.dirty or a.version != m.version;
}

pub fn clampHelpScroll(v: *View, max: usize) void {
    v.help_scroll = @min(v.help_scroll, max);
}

pub fn handle(v: *View, m: *Messages, in: keys.Input) Allocator.Error!Did {
    const e = switch (in) {
        .focus, .paste => return .{},
        .key => |e| e,
    };
    if (e.kind == .release or e.isModifierKey()) return .{};
    if (Keys.actionFor(&common_keys, e) != null) {
        if (e.kind != .press) return .{};
        v.close();
        return .{ .closed = true, .handoff = e };
    }
    if (leader.matches(v.lead, e)) {
        if (e.kind != .press) return .{};
        v.close();
        return .{ .closed = true };
    }
    if (v.help) {
        v.helpKey(e);
        return .{};
    }
    const a = Keys.actionFor(&list_keys, e) orelse return .{};
    if (e.kind == .repeat and !repeats(a)) return .{};
    try v.arrange(m);
    const page: isize = @intCast(v.cursor.rows);
    const n = v.rows.items.len;
    const moved = switch (a) {
        .down => v.cursor.moveBy(n, 1),
        .up => v.cursor.moveBy(n, -1),
        .page_down => v.cursor.moveBy(n, page),
        .page_up => v.cursor.moveBy(n, -page),
        .first => v.cursor.moveTo(n, 0),
        .last => v.cursor.moveTo(n, n -| 1),
        .fold => v.switchFold(m),
        .raw => v.switchRaw(m),
        .copy_line => return .{ .said = if (try v.copy(m, .line)) "Line copied" else null },
        .copy_block => return .{ .said = if (try v.copy(m, .block)) "Block copied" else null },
        .command => return .{ .command = true },
        .help => help: {
            v.help = true;
            v.help_scroll = 0;
            break :help true;
        },
        .close => {
            v.close();
            return .{ .closed = true };
        },
        .back, .ctrl_c => unreachable,
    };
    if (moved) v.dirty = true;
    return .{};
}

fn repeats(a: Action) bool {
    return switch (a) {
        .down, .up, .page_down, .page_up => true,
        else => false,
    };
}

fn helpKey(v: *View, e: keys.Event) void {
    const a = Keys.actionFor(&help_keys, e) orelse return;
    if (e.kind == .repeat and !repeats(a)) return;
    v.dirty = true;
    switch (a) {
        .down => v.help_scroll +|= 1,
        .up => v.help_scroll -|= 1,
        .page_down => v.help_scroll +|= v.cursor.rows,
        .page_up => v.help_scroll -|= v.cursor.rows,
        .first => v.help_scroll = 0,
        .last => v.help_scroll = std.math.maxInt(usize),
        .back => v.help = false,
        else => unreachable,
    }
}

fn switchFold(v: *View, m: *Messages) bool {
    const id = (v.selected() orelse return false).id;
    var answer_rows: usize = 0;
    const folded = for (v.rows.items) |r| {
        if (r.id != id) continue;
        if (r.part == .more) break true;
        if (r.part == .answer) answer_rows += 1;
    } else false;
    if (!folded and answer_rows <= folded_rows) return false;
    m.fold(id, !folded);
    return true;
}

fn switchRaw(v: *View, m: *Messages) bool {
    const r = v.selected() orelse return false;
    if (!m.switchRaw(r.id)) return false;
    v.target = .{ .spot = .{ .id = r.id, .in_answer = r.part != .head, .start = 0 } };
    return true;
}

fn copy(v: *View, m: *const Messages, what: enum { line, block }) Allocator.Error!bool {
    const r = v.selected() orelse return false;
    const e = m.get(r.id).?;
    const answer = e.answer();
    const said = if (r.part == .head or what == .block) e.head else line: {
        const all = answer;
        const from = if (std.mem.findScalarLast(u8, all[0..r.start], '\n')) |at| at + 1 else 0;
        break :line all[from .. std.mem.findScalarPos(u8, all, r.start, '\n') orelse all.len];
    };
    var shown: Writer.Allocating = .init(v.gpa);
    defer shown.deinit();
    var lines = std.mem.splitScalar(u8, said, '\n');
    while (lines.next()) |line| {
        shown.writer.print("{f}{s}", .{ text.escaped(line), if (lines.peek() == null) "" else "\n" }) catch return error.OutOfMemory;
    }
    if (what == .block and answer.len > 0) {
        lines = std.mem.splitScalar(u8, answer, '\n');
        while (lines.next()) |line| shown.writer.print("\n{f}", .{text.escaped(line)}) catch return error.OutOfMemory;
    }
    const clip = try v.gpa.print(copy_start ++ "{b64}" ++ copy_end, .{shown.written()});
    v.gpa.free(v.clip);
    v.clip = clip;
    return true;
}

pub fn takeClip(v: *View) ?[]u8 {
    if (v.clip.len == 0) return null;
    defer v.clip = &.{};
    return v.clip;
}

fn selected(v: *const View) ?Row {
    return if (v.cursor.sel < v.rows.items.len) v.rows.items[v.cursor.sel] else null;
}

fn geom(v: *const View) panel.Geom {
    var f = v.frame;
    f.panel = panel.panelFor(f.cols, f.rows);
    return f.geom();
}

fn arrange(v: *View, m: *const Messages) Allocator.Error!void {
    const g = v.geom();
    const now: Arranged = .{ .version = m.version, .last_id = m.last_id, .cols = g.inner() };
    if (v.target != null or !std.meta.eql(v.arranged, @as(?Arranged, now))) {
        const target = v.target orelse v.stay(m);
        const above = v.cursor.sel - v.cursor.scroll;
        v.arranged = null;
        v.rows.clearRetainingCapacity();
        for (m.entries.items) |*e| try v.addEntry(e, now.cols);
        v.arranged = now;
        v.target = null;
        v.cursor.sel = v.find(target);
        v.cursor.scroll = if (target == .answer) v.cursor.sel else v.cursor.sel -| above;
    }
    v.cursor.setRows(g.bodyRows(), v.rows.items.len);
}

fn stay(v: *const View, m: *const Messages) Target {
    const r = v.selected() orelse return .newest;
    const on_last = v.cursor.sel + 1 == v.rows.items.len;
    if (on_last and v.arranged != null and v.arranged.?.last_id != m.last_id) return .newest;
    return .{ .spot = .of(r) };
}

fn find(v: *const View, target: Target) usize {
    const all = v.rows.items;
    const spot: Spot = switch (target) {
        .newest => return all.len -| 1,
        .answer => |id| .{ .id = id, .in_answer = false, .start = 0 },
        .spot => |s| s,
    };
    const after = for (all, 0..) |r, i| {
        if (Spot.of(r).isAfter(spot)) break i;
    } else all.len;
    return after -| 1;
}

fn addEntry(v: *View, e: *const Messages.Entry, cols: usize) Allocator.Error!void {
    try v.wrap(e.id, .head, e.head, 0, cols);
    const c = &(e.command orelse return);
    const answer = e.answer();
    if (answer.len == 0) return;
    const from = v.rows.items.len;
    var start: usize = 0;
    var lines = std.mem.splitScalar(u8, answer, '\n');
    while (lines.next()) |line| {
        try v.wrap(e.id, .answer, line, start, cols);
        start += line.len + 1;
    }
    const n = v.rows.items.len - from;
    if (!c.folded or n <= folded_rows) return;
    const first_hidden = v.rows.items[from + folded_rows];
    v.rows.shrinkRetainingCapacity(from + folded_rows);
    try v.rows.append(v.gpa, .{ .id = e.id, .part = .more, .start = first_hidden.start, .hidden = n - folded_rows });
}

fn wrap(v: *View, id: Messages.Id, part: Part, line: []const u8, start: usize, cols: usize) Allocator.Error!void {
    const room = @max(cols -| part.column(), 1);
    var at: usize = 0;
    while (true) {
        const n = text.wrapFit(line[at..], room);
        try v.rows.append(v.gpa, .{ .id = id, .part = part, .start = start + at, .end = start + at + n });
        at += n;
        if (at == line.len) return;
    }
}

pub fn draw(v: *View, w: *Writer, m: *const Messages) (Allocator.Error || Writer.Error)!void {
    v.dirty = false;
    try v.arrange(m);
    if (try v.frame.drawTooSmall(w)) return;
    const g = v.frame.geom();
    var header = try v.frame.beginHeader(w);
    try header.plain("─ Messages ");
    try v.frame.endHeader(&header);
    for (0..g.bodyRows()) |r| {
        var l: panel.Line = try .body(w, g, g.firstRow() + @as(u32, @intCast(r)));
        const i = v.cursor.scroll + r;
        if (i < v.rows.items.len) {
            if (i == v.cursor.sel) try w.writeAll(sgr.reverse);
            try v.drawBracket(&l, i);
            try v.drawRow(&l, m.get(v.rows.items[i].id).?, v.rows.items[i]);
        } else if (i == 0) {
            try l.padTo(bracket_cols + 1);
            try l.plain(none_text);
        }
        try l.end();
    }
    try v.frame.drawBottom(w);
    var said: []const []const u8 = if (v.notice) |*n| @as(*const [1][]const u8, n) else &.{};
    if (v.help) {
        const all = panel.helpText(&help_sections, v.lead, &v.help_buf, &v.help_lines);
        const overflow = try panel.drawScrolled(w, all, v.frame.boxArea(), v, v.frame.basic_color);
        if (overflow.len > 0) said = overflow;
    }
    try v.frame.drawStatus(w, .{ .mode = .messages, .leader = v.lead, .message = said }, v.game);
}

fn drawBracket(v: *const View, l: *panel.Line, i: usize) Writer.Error!void {
    const all = v.rows.items;
    const id = all[i].id;
    const starts = i == 0 or all[i - 1].id != id;
    const ends = i + 1 == all.len or all[i + 1].id != id;
    if (starts and ends) return;
    const faint = v.selected().?.id != id;
    try l.padTo(bracket_cols - 1);
    if (faint) try l.w.writeAll(sgr.dim);
    try l.plain(if (starts) "┌" else if (ends) "└" else "│");
    if (faint) try l.w.writeAll(sgr.no_dim);
}

fn drawRow(v: *const View, l: *panel.Line, e: *const Messages.Entry, r: Row) Writer.Error!void {
    const has_icon = r.start == 0 and r.part == if (e.command == null) Part.head else Part.answer;
    if (has_icon) if (e.level) |level| {
        try l.padTo(r.part.column() - 2);
        if (!v.frame.basic_color) try l.w.writeAll(color(level));
        try l.plain(icon(level, v.frame.icons));
        if (!v.frame.basic_color) try l.w.writeAll(sgr.default_fg);
    };
    try l.padTo(r.part.column());
    const faint = r.part == .more or r.part == .answer and e.command.?.running;
    if (faint) try l.w.writeAll(sgr.dim);
    switch (r.part) {
        .head => try l.escaped(e.head[r.start..r.end], l.cols, false),
        .answer => try l.escaped(e.answer()[r.start..r.end], l.cols, false),
        .more => {
            var buf: [64]u8 = undefined;
            try l.plain(std.mem.print(&buf, "… {d} more line{s} (Enter)", .{ r.hidden, if (r.hidden == 1) "" else "s" }) catch unreachable);
        },
    }
    if (faint) try l.w.writeAll(sgr.no_dim);
}

fn color(level: common.Level) []const u8 {
    return switch (level) {
        .info => sgr.info_fg,
        .warning => sgr.caution_fg,
        .err => sgr.warning_fg,
    };
}

fn icon(level: common.Level, icons: statusline.Icons) []const u8 {
    return switch (icons) {
        .ascii => switch (level) {
            .info => "i",
            .warning => "!",
            .err => "x",
        },
        .nerdfont => switch (level) {
            .info => "\u{F02FC}",
            .warning => "\u{F0026}",
            .err => "\u{F0159}",
        },
    };
}

const testing = std.testing;
const TestScreen = @import("../testing/TestScreen.zig");

const Harness = struct {
    m: Messages,
    v: View,
    screen: TestScreen,
    bytes: Writer.Allocating,
    line_buf: [1024]u8 = undefined,

    fn init(cols: u32, rows: u32) Harness {
        return .{
            .m = .init(testing.allocator),
            .v = .init(testing.allocator, .space, .{ .cols = cols, .rows = rows }),
            .screen = .init(cols, rows),
            .bytes = .init(testing.allocator),
        };
    }

    fn deinit(h: *Harness) void {
        h.bytes.deinit();
        h.v.deinit();
        h.m.deinit();
    }

    fn open(h: *Harness, at: ?Messages.Id) !void {
        h.v.open(&h.m, at);
        try h.render();
    }

    fn key(h: *Harness, e: keys.Event) !Did {
        const did = try h.v.handle(&h.m, .{ .key = e });
        if (h.v.is_open) try h.render();
        return did;
    }

    fn render(h: *Harness) !void {
        h.v.frame.panel = panel.panelFor(h.v.frame.cols, h.v.frame.rows);
        h.bytes.clearRetainingCapacity();
        try h.v.draw(&h.bytes.writer, &h.m);
        try h.screen.feed(h.bytes.written());
    }

    fn resize(h: *Harness, cols: u32, rows: u32) !void {
        h.v.frame.resize(cols, rows);
        h.screen = .init(cols, rows);
        try h.render();
    }

    fn expectCopied(h: *Harness, c: u8, want: []const u8) !void {
        try testing.expect((try h.key(.char(c))).said != null);
        const clip = h.v.takeClip().?;
        defer testing.allocator.free(clip);
        const coded = std.mem.cutSuffix(u8, std.mem.cutPrefix(u8, clip, copy_start).?, copy_end).?;
        const decoder = std.base64.standard.Decoder;
        const got = try testing.allocator.alloc(u8, try decoder.calcSizeForSlice(coded));
        defer testing.allocator.free(got);
        try decoder.decode(got, coded);
        try testing.expectEqualStrings(want, got);
    }

    fn body(h: *Harness, r: usize) []const u8 {
        const g = h.v.frame.geom();
        const line = h.screen.span(&h.line_buf, g.firstRow() + @as(u32, @intCast(r)), g.col() + bracket_cols, g.inner() - bracket_cols);
        return std.mem.trimEnd(u8, line, " ");
    }

    fn expectBrackets(h: *const Harness, want: []const u8, bright: []const usize) !void {
        const g = h.v.frame.geom();
        var it = (try std.unicode.Utf8View.init(want)).iterator();
        var r: u32 = 0;
        while (it.nextCodepoint()) |cp| : (r += 1) {
            errdefer std.debug.print("row {d}\n", .{r});
            const cell = h.screen.at(g.firstRow() + r, g.col() + bracket_cols - 1);
            try testing.expectEqual(cp, cell.cp);
            if (cp != ' ') try testing.expectEqual(std.mem.findScalar(usize, bright, r) == null, cell.dim);
        }
    }

    fn expectBody(h: *Harness, want: []const []const u8) !void {
        for (want, 0..) |line, r| try testing.expectEqualStrings(line, h.body(r));
    }

    fn status(h: *Harness) []const u8 {
        return h.screen.line(&h.line_buf, h.screen.rows);
    }

    fn answer(h: *Harness, typed: []const u8, a: Messages.Answer) !Messages.Id {
        const id = try h.m.command(typed, null);
        try h.m.answered(id, a);
        return id;
    }
};

const eight = "1\n2\n3\n4\n5\n6\n7\n8";

test "commands with their answers, notices with their icons, and what still runs" {
    var h: Harness = .init(80, 24);
    defer h.deinit();
    try h.open(null);
    try h.expectBody(&.{ " " ++ none_text, "" });
    try h.m.notice(.info, "Ended mario");
    try h.m.notice(.warning, "unknown key x");
    try h.m.notice(null, "Saved slot 3");
    _ = try h.answer("pause @bot", .{ .ok = true, .text = "paused", .session = "bot" });
    _ = try h.answer("speed 2", .{ .ok = false, .text = "the session is ending", .session = "bot" });
    _ = try h.m.command("step 900", "bot");
    try h.render();
    const shown = [_][]const u8{
        " i Ended mario",
        " ! unknown key x",
        "   Saved slot 3",
        "   :pause @bot  · bot",
        "     paused",
        "   :speed 2  · bot",
        "   x the session is ending",
        "   :step 900  · bot",
        "     " ++ Messages.running_text,
        "",
    };
    try h.expectBody(&shown);
    for ([_][]const u8{ sgr.info_fg, sgr.caution_fg, sgr.warning_fg }) |c| try testing.expect(std.mem.find(u8, h.bytes.written(), c) != null);

    h.v.frame.icons = .nerdfont;
    try h.render();
    try h.expectBody(&(.{ " \u{F02FC} Ended mario", " \u{F0026} unknown key x" } ++ shown[2..6].* ++ .{"   \u{F0159} the session is ending"}));
    h.v.frame.basic_color = true;
    try h.render();
    for ([_][]const u8{ sgr.info_fg, sgr.caution_fg, sgr.warning_fg }) |c| try testing.expect(std.mem.find(u8, h.bytes.written(), c) == null);
}

test "a long answer is folded unless the view was opened at it, and Enter switches" {
    var h: Harness = .init(80, 24);
    defer h.deinit();
    const first = try h.answer("ls", .{ .ok = true, .text = eight });
    _ = try h.answer("info", .{ .ok = true, .text = "1\n2\n3\n4\n5" });
    try h.open(null);
    try h.expectBody(&.{ "   :ls", "     1", "     2", "     3", "     4", "     5", "     … 3 more lines (Enter)", "   :info", "     1" });
    try testing.expectEqual(12, h.v.cursor.sel);
    _ = try h.key(.named(.enter));
    try testing.expectEqualStrings("     5", h.body(12));

    _ = try h.key(.char('g'));
    for (0..6) |_| _ = try h.key(.char('j'));
    _ = try h.key(.named(.enter));
    try h.expectBody(&.{ "   :ls", "     1", "     2", "     3", "     4", "     5", "     6", "     7", "     8", "   :info" });
    try testing.expectEqual(6, h.v.cursor.sel);
    _ = try h.key(.char('j'));
    _ = try h.key(.named(.enter));
    try testing.expectEqualStrings("     … 3 more lines (Enter)", h.body(6));
    try testing.expectEqual(6, h.v.cursor.sel);

    for (0..30) |_| try h.m.notice(null, "news");
    try h.open(first);
    try h.expectBody(&.{ "   :ls", "     1", "     2", "     3", "     4", "     5", "     6" });
    try testing.expectEqual(0, h.v.cursor.sel);
}

test "r switches an answer between text and raw JSON, which is folded too" {
    var h: Harness = .init(60, 24);
    defer h.deinit();
    _ = try h.answer("pause", .{ .ok = true, .text = "paused", .reply = "{\"id\":1,\"ok\":true}" });
    try h.m.notice(null, "news");
    try h.open(null);
    _ = try h.key(.char('r'));
    try h.expectBody(&.{ "   :pause", "     paused", "   news" });
    _ = try h.key(.char('k'));
    _ = try h.key(.char('r'));
    try h.expectBody(&.{ "   :pause", "     {\"id\":1,\"ok\":true}", "   news" });
    try testing.expectEqual(1, h.v.cursor.sel);
    _ = try h.key(.char('r'));
    try h.expectBody(&.{ "   :pause", "     paused", "   news" });

    var long: [1000]u8 = undefined;
    @memset(&long, 'f');
    _ = try h.answer("read-ram", .{ .ok = true, .text = "ff", .reply = &long });
    try h.open(null);
    _ = try h.key(.char('r'));
    try testing.expect(std.mem.startsWith(u8, h.body(9), "     … "));
}

test "a bracket joins the lines of a block, also one that scrolls, and the selected block's is brighter" {
    var h: Harness = .init(60, 24);
    defer h.deinit();
    _ = try h.answer("info", .{ .ok = true, .text = "1\n2" });
    try h.m.notice(.info, "Saved slot 3");
    _ = try h.answer("pause", .{ .ok = true, .text = "paused" });
    try h.m.notice(null, "a notice that is much too long to fit into one line of the box");
    try h.open(null);
    try h.expectBrackets("┌│└ ┌└┌└ ", &.{ 6, 7 });
    for (0..2) |_| _ = try h.key(.char('k'));
    try h.expectBrackets("┌│└ ┌└┌└ ", &.{ 4, 5 });
    _ = try h.key(.char('g'));
    try h.expectBrackets("┌│└ ┌└┌└ ", &.{ 0, 1, 2 });

    const long = try h.answer("ls", .{ .ok = true, .text = eight ++ "\n" ++ eight ++ "\n" ++ eight });
    try h.open(long);
    _ = try h.key(.char('G'));
    try testing.expect(h.v.cursor.scroll > 9);
    try h.expectBrackets("││", &.{ 0, 1 });
}

test "y copies the line and Y the block, unwrapped and unfolded, with control characters escaped" {
    var h: Harness = .init(40, 24);
    defer h.deinit();
    const long = "a line that is long enough to be wrapped\x1b";
    _ = try h.answer("ls", .{ .ok = true, .text = "1\n" ++ long ++ "\n3\n4\n5\n6\n7", .session = "bot" });
    try h.open(null);
    try testing.expectEqual(null, h.v.takeClip());
    try h.expectCopied('Y', ":ls  · bot\n1\na line that is long enough to be wrapped\\e\n3\n4\n5\n6\n7");
    _ = try h.key(.char('g'));
    try h.expectCopied('y', ":ls  · bot");
    for (0..3) |_| _ = try h.key(.char('j'));
    try h.expectCopied('y', "a line that is long enough to be wrapped\\e");
    try h.m.notice(.info, "Saved slot 3");
    try h.render();
    _ = try h.key(.char('G'));
    for ([_]u8{ 'y', 'Y' }) |c| try h.expectCopied(c, "Saved slot 3");

    var none: Harness = .init(40, 24);
    defer none.deinit();
    try none.open(null);
    try testing.expectEqual(null, (try none.key(.char('y'))).said);
    try testing.expectEqual(null, none.v.takeClip());
}

test "long lines wrap, at a space if there is one, and control characters are escaped" {
    var h: Harness = .init(42, 24);
    defer h.deinit();
    try h.m.notice(.err, "Can't reach the session because it crashed");
    try h.m.notice(null, "a\x1b[2Jb\nc\x07");
    _ = try h.answer("raw", .{ .ok = true, .text = "aaaaaaaaaabbbbbbbbbbccccccccccdddddddddd\n\nend\x1b]0;t\x07" });
    try h.open(null);
    try h.expectBody(&.{
        " x Can't reach the session",
        "   because it crashed",
        "   a\\e[2Jb\\nc\\x07",
        "   :raw",
        "     aaaaaaaaaabbbbbbbbbbccc",
        "     cccccccdddddddddd",
        "",
        "     end\\e]0;t\\x07",
    });
    for (h.bytes.written(), 0..) |b, i| {
        try testing.expect(b != 0x07 and b != '\n');
        if (b == 0x1b) try testing.expectEqual('[', h.bytes.written()[i + 1]);
    }
}

test "the cursor follows new messages from the last line only, and stays on its line in a new width" {
    var h: Harness = .init(60, 14);
    defer h.deinit();
    for (0..40) |i| {
        var buf: [64]u8 = undefined;
        try h.m.notice(null, try std.mem.print(&buf, "message {d} is long enough to be wrapped when narrow", .{i}));
    }
    try h.open(null);
    try testing.expectEqual(40, h.v.cursor.sel + 1 - (h.v.rows.items.len - 40));
    try h.m.notice(null, "newest");
    try h.render();
    try testing.expectEqual(h.v.rows.items.len - 1, h.v.cursor.sel);
    try testing.expectEqualStrings("   newest", h.body(h.v.cursor.rows - 1));

    _ = try h.key(.named(.page_up));
    const at = h.v.selected().?.id;
    try h.m.notice(null, "even newer");
    try h.render();
    try testing.expectEqual(at, h.v.selected().?.id);
    for ([_][2]u32{ .{ 34, 14 }, .{ 20, 5 }, .{ 160, 30 } }) |size| {
        try h.resize(size[0], size[1]);
        try testing.expectEqual(at, h.v.selected().?.id);
    }
    _ = try h.key(.char('G'));
    try testing.expectEqualStrings("   even newer", h.body(h.v.cursor.rows - 1));
    _ = try h.key(.named(.home));
    try testing.expect(std.mem.startsWith(u8, h.body(0), "   message 0 "));
}

test "a small window shows it full-screen, and one too small says so" {
    var h: Harness = .init(24, 8);
    defer h.deinit();
    _ = try h.answer("ls", .{ .ok = true, .text = eight });
    try h.open(null);
    try testing.expect(!h.v.frame.geom().framed);
    try testing.expect(std.mem.startsWith(u8, h.screen.line(&h.line_buf, 1), "─ Messages ─"));
    _ = try h.key(.char('g'));
    try testing.expectEqualStrings("   :ls", h.body(0));
    for ([_][2]u32{ .{ 6, 4 }, .{ 1, 3 }, .{ 20, 2 }, .{ 0, 0 } }) |size| {
        try h.resize(size[0], size[1]);
        for ([_]u21{ 'k', 'r', '?', '?', 'G' }) |c| _ = try h.key(.char(c));
    }
    try h.resize(20, 2);
    try testing.expect(std.mem.startsWith(u8, h.screen.line(&h.line_buf, 1), panel.too_small_text));
}

test "help, closing, and a status line that says paused only for a paused game" {
    var h: Harness = .init(100, 24);
    defer h.deinit();
    h.v.game = "mario";
    try h.open(null);
    try testing.expect(std.mem.find(u8, h.status(), "mario · paused") != null);
    h.v.frame.game_runs = true;
    try h.render();
    try testing.expect(std.mem.startsWith(u8, h.status(), " MESSAGES  ?: help  Esc: back"));
    try testing.expect(std.mem.find(u8, h.status(), "mario ") != null and std.mem.find(u8, h.status(), "paused") == null);

    _ = try h.key(.char('?'));
    try testing.expect(!(try h.key(.named(.escape))).closed and h.v.is_open);
    try testing.expect((try h.key(.named(.escape))).closed and !h.v.is_open);
    try h.open(null);
    try testing.expect((try h.key(.char(' '))).closed);
    try h.open(null);
    const did = try h.key(.{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } });
    try testing.expect(did.closed and did.handoff.?.isCtrlC());
}
