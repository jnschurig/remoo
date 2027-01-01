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
const localtime = @import("../saves/localtime.zig");
const panel = @import("../ui/panel.zig");
const statusline = @import("../ui/statusline.zig");
const Messages = @import("Messages.zig");

const log = std.log.scoped(.play);

const View = @This();

const folded_rows = 5;
const copy_start = "\x1b]52;c;";
const copy_end = "\x1b\\";
const none_text = "No messages yet";
const no_matches_text = "no matches";
const title = "─ Messages ";

const Action = enum { down, up, page_down, page_up, first, last, fold, raw, copy_line, copy_block, search, command, help, close, back, ctrl_c, type, backspace, clear, accept };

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
    .{ .keys = &.{.{ .char = '/' }}, .label = "search", .action = .search },
    .{ .keys = &.{.{ .char = ':' }}, .label = "command", .action = .command },
    .{ .keys = &.{.{ .char = '?' }}, .label = "help", .action = .help },
    .{ .keys = &.{.{ .named = .escape }}, .label = "clear the filter / close", .action = .back },
    .{ .keys = &.{.leader}, .label = "close", .action = .close },
};

const search_keys = [_]Keys.Binding{
    .{ .keys = &.{.printable}, .label = "type (Space separates terms)", .action = .type },
    .{ .keys = &.{.{ .named = .backspace }}, .label = "delete a character", .action = .backspace },
    .{ .keys = &.{.{ .ctrl = 'u' }}, .label = "clear", .action = .clear },
    .{ .keys = &.{.{ .named = .enter }}, .label = "keep the filter", .action = .accept },
    .{ .keys = &.{.{ .named = .escape }}, .label = "clear the filter", .action = .back },
    .{ .keys = &.{.{ .named = .down }}, .label = "down", .action = .down },
    .{ .keys = &.{.{ .named = .up }}, .label = "up", .action = .up },
    .{ .keys = &.{.{ .named = .page_down }}, .label = "page down", .action = .page_down },
    .{ .keys = &.{.{ .named = .page_up }}, .label = "page up", .action = .page_up },
};

const common_keys = [_]Keys.Binding{
    .{ .keys = &.{.{ .ctrl = 'c' }}, .label = "quit (twice)", .action = .ctrl_c },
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
    .{ .title = "Search (/)", .bindings = &search_keys },
    .{ .title = "Help (?)", .bindings = &help_keys },
};

pub const Did = struct {
    closed: bool = false,
    command: bool = false,
    said: ?[]const u8 = null,
    handoff: ?keys.Event = null,
};

const bracket_cols = 2;
const clock_cols = 1 + @typeInfo(localtime.ClockBuf).array.len;
const min_cols_with_clock = 36;

fn clockCols(cols: usize) usize {
    return if (cols < min_cols_with_clock) 0 else clock_cols;
}

const CountBuf = [16]u8;

fn countText(buf: *CountBuf, times: u32) []const u8 {
    return std.mem.print(buf, "  ×{d}", .{times}) catch unreachable;
}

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
    counted: bool = false,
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
filter: std.ArrayList(u8) = .empty,
searching: bool = false,
before_search: Target = .newest,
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
    v.filter.deinit(v.gpa);
    v.gpa.free(v.clip);
    v.* = undefined;
}

pub fn open(v: *View, m: *Messages, at: ?Messages.Id) void {
    if (!v.is_open) log.info("messages opened", .{});
    v.is_open = true;
    v.help = false;
    v.searching = false;
    v.filter.clearRetainingCapacity();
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
    if (leader.matches(v.lead, e) and !(v.searching and leader.printable(v.lead))) {
        if (e.kind != .press) return .{};
        v.close();
        return .{ .closed = true };
    }
    if (v.help) {
        v.helpKey(e);
        return .{};
    }
    const a = (if (v.searching) Keys.actionFor(&search_keys, e) else Keys.actionFor(&list_keys, e)) orelse return .{};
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
        .search => search: {
            v.searching = true;
            v.before_search = v.here();
            break :search true;
        },
        .type => try v.typeChar(e.produced().?),
        .backspace => v.cutFilter(text.lastCodePointStart(v.filter.items)),
        .clear => v.cutFilter(0),
        .accept => accept: {
            v.searching = false;
            break :accept true;
        },
        .command => return .{ .command = true },
        .help => help: {
            v.help = true;
            v.help_scroll = 0;
            break :help true;
        },
        .back => back: {
            if (!v.searching and v.filter.items.len == 0) {
                v.close();
                return .{ .closed = true };
            }
            v.target = if (v.searching) v.before_search else v.here();
            v.searching = false;
            v.filter.clearRetainingCapacity();
            break :back true;
        },
        .close, .ctrl_c => unreachable,
    };
    if (moved) v.dirty = true;
    return .{};
}

fn repeats(a: Action) bool {
    return switch (a) {
        .down, .up, .page_down, .page_up, .type, .backspace => true,
        else => false,
    };
}

fn here(v: *const View) Target {
    return if (v.selected()) |r| .{ .spot = .of(r) } else .newest;
}

fn typeChar(v: *View, c: u21) Allocator.Error!bool {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(c, &buf) catch return false;
    try v.filter.appendSlice(v.gpa, buf[0..n]);
    v.refilter();
    return true;
}

fn cutFilter(v: *View, keep: usize) bool {
    if (keep == v.filter.items.len) return false;
    v.filter.shrinkRetainingCapacity(keep);
    v.refilter();
    return true;
}

fn refilter(v: *View) void {
    v.target = if (v.selected() == null) v.before_search else v.here();
}

fn shows(v: *const View, e: *const Messages.Entry) bool {
    const c = &(e.command orelse return text.matches(v.filter.items, e.head));
    return text.matchesIn(v.filter.items, &.{ e.head, c.text, e.answer() });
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

fn listRows(v: *const View, g: panel.Geom) u32 {
    return g.bodyRows() -| @intFromBool(v.searching);
}

fn arrange(v: *View, m: *const Messages) Allocator.Error!void {
    const g = v.geom();
    const now: Arranged = .{ .version = m.version, .last_id = m.last_id, .cols = g.inner() };
    if (v.target != null or !std.meta.eql(v.arranged, @as(?Arranged, now))) {
        const target = v.target orelse v.stay(m);
        const above = v.cursor.sel - v.cursor.scroll;
        v.arranged = null;
        v.rows.clearRetainingCapacity();
        for (m.entries.items) |*e| if (v.shows(e)) try v.addEntry(e, now.cols);
        v.arranged = now;
        v.target = null;
        v.cursor.sel = v.find(target);
        v.cursor.scroll = if (target == .answer) v.cursor.sel else v.cursor.sel -| above;
    }
    v.cursor.setRows(v.listRows(g), v.rows.items.len);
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
    if (e.times > 1) try v.addCount(e, cols);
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

fn addCount(v: *View, e: *const Messages.Entry, cols: usize) Allocator.Error!void {
    var buf: CountBuf = undefined;
    const last = &v.rows.items[v.rows.items.len - 1];
    const used = text.escapedWidth(e.head[last.start..last.end], .{}) + text.width(countText(&buf, e.times));
    if (used <= roomFor(.head, cols)) {
        last.counted = true;
    } else try v.rows.append(v.gpa, .{ .id = e.id, .part = .head, .start = e.head.len, .end = e.head.len, .counted = true });
}

fn roomFor(part: Part, cols: usize) usize {
    return @max(cols -| (clockCols(cols) + part.column()), 1);
}

fn wrap(v: *View, id: Messages.Id, part: Part, line: []const u8, start: usize, cols: usize) Allocator.Error!void {
    const room = roomFor(part, cols);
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
    const above = v.cursor.scroll > 0;
    const below = v.cursor.scroll + v.listRows(g) < v.rows.items.len;
    try v.drawHeader(w, if (above and below and !g.framed)
        panel.more_both
    else if (above)
        panel.more_above
    else if (below and !g.framed)
        panel.more_below
    else
        "");
    const clock = clockCols(g.inner());
    for (0..v.listRows(g)) |r| {
        var l: panel.Line = try .body(w, g, g.firstRow() + @as(u32, @intCast(r)));
        const i = v.cursor.scroll + r;
        if (i < v.rows.items.len) {
            if (i == v.cursor.sel) try w.writeAll(sgr.reverse);
            const e = m.get(v.rows.items[i].id).?;
            if (clock > 0 and v.rows.items[i].part == .head and v.rows.items[i].start == 0) try drawClock(&l, e.at);
            try v.drawBracket(&l, i, clock);
            try v.drawRow(&l, e, v.rows.items[i], clock);
        } else if (i == 0) {
            try l.padTo(clock + bracket_cols + 1);
            try l.plain(if (v.filter.items.len > 0) no_matches_text else none_text);
        }
        try l.end();
    }
    if (v.searching) try panel.drawPrompt(w, g, g.firstRow() + g.bodyRows() - 1, "/", v.filter.items, null);
    try v.frame.drawBottomWith(w, if (below) panel.more_below else "");
    var said: []const []const u8 = if (v.notice) |*n| @as(*const [1][]const u8, n) else &.{};
    if (v.help) {
        const all = panel.helpText(&help_sections, v.lead, &v.help_buf, &v.help_lines);
        const overflow = try panel.drawScrolled(w, all, v.frame.boxArea(), v, v.frame.basic_color);
        if (overflow.len > 0) said = overflow;
    }
    try v.frame.drawStatus(w, .{ .mode = if (v.searching) .search else .messages, .leader = v.lead, .message = said }, v.game);
}

fn drawHeader(v: *const View, w: *Writer, more: []const u8) Writer.Error!void {
    var l = try v.frame.beginHeader(w);
    try l.plain(title);
    const kept: []const u8 = if (v.searching) "" else v.filter.items;
    const more_cells = if (more.len > 0) text.width(more) + 2 else 0;
    const room = l.cols -| (text.width(title) + more_cells + 1);
    const kept_cells = if (kept.len > 0) @min(text.escapedWidth(kept, .{}) + 3, room) else 0;
    try l.padTo(l.cols -| (kept_cells + more_cells + 1));
    if (kept_cells > 3) {
        try l.plain(" /");
        try l.escaped(kept, kept_cells - 3, false);
        try l.plain(" ");
    }
    if (more.len > 0) {
        try l.plain(" ");
        try l.plain(more);
        try l.plain(" ");
    }
    try v.frame.endHeader(&l);
}

fn drawClock(l: *panel.Line, at: i96) Writer.Error!void {
    var buf: localtime.ClockBuf = undefined;
    const unix_s = std.math.lossyCast(i64, @divFloor(at, std.time.ns_per_s));
    try l.padTo(1);
    try l.w.writeAll(sgr.dim);
    try l.plain(localtime.clock(&buf, unix_s));
    try l.w.writeAll(sgr.no_dim);
}

fn drawBracket(v: *const View, l: *panel.Line, i: usize, clock: usize) Writer.Error!void {
    const all = v.rows.items;
    const id = all[i].id;
    const starts = i == 0 or all[i - 1].id != id;
    const ends = i + 1 == all.len or all[i + 1].id != id;
    if (starts and ends) return;
    const faint = v.selected().?.id != id;
    try l.padTo(clock + bracket_cols - 1);
    if (faint) try l.w.writeAll(sgr.dim);
    try l.plain(if (starts) "┌" else if (ends) "└" else "│");
    if (faint) try l.w.writeAll(sgr.no_dim);
}

fn drawRow(v: *const View, l: *panel.Line, e: *const Messages.Entry, r: Row, clock: usize) Writer.Error!void {
    const has_icon = r.start == 0 and r.part == if (e.command == null) Part.head else Part.answer;
    if (has_icon) if (e.level()) |level| {
        try l.padTo(clock + r.part.column() - 2);
        if (!v.frame.basic_color) try l.w.writeAll(color(level));
        try l.plain(icon(level, v.frame.icons));
        if (!v.frame.basic_color) try l.w.writeAll(sgr.default_fg);
    };
    try l.padTo(clock + r.part.column());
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
    if (r.counted) {
        var buf: CountBuf = undefined;
        try l.w.writeAll(sgr.dim);
        try l.plain(countText(&buf, e.times));
        try l.w.writeAll(sgr.no_dim);
    }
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
            .m = .initForTest(null),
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
        const left: u32 = @intCast(clockCols(g.inner()) + bracket_cols);
        const line = h.screen.span(&h.line_buf, g.firstRow() + @as(u32, @intCast(r)), g.col() + left, g.inner() - left);
        return std.mem.trimEnd(u8, line, " ");
    }

    fn expectBrackets(h: *const Harness, want: []const u8, bright: []const usize) !void {
        const g = h.v.frame.geom();
        var it = (try std.unicode.Utf8View.init(want)).iterator();
        var r: u32 = 0;
        while (it.nextCodepoint()) |cp| : (r += 1) {
            errdefer std.debug.print("row {d}\n", .{r});
            const cell = h.screen.at(g.firstRow() + r, g.col() + @as(u32, @intCast(clockCols(g.inner()))) + bracket_cols - 1);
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
    try h.m.say(.news, "Ended mario", .{});
    try h.m.say(.warning, "unknown key x", .{});
    try h.m.say(.news, "Saved slot 3", .{});
    _ = try h.answer("pause @bot", .{ .ok = true, .text = "paused", .session = "bot" });
    _ = try h.answer("speed 2", .{ .ok = false, .text = "the session is ending", .session = "bot" });
    _ = try h.m.command("step 900", "bot");
    try h.render();
    const shown = [_][]const u8{
        " i Ended mario",
        " ! unknown key x",
        " i Saved slot 3",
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
    try h.expectBody(&(.{ " \u{F02FC} Ended mario", " \u{F0026} unknown key x", " \u{F02FC} Saved slot 3" } ++ shown[3..6].* ++ .{"   \u{F0159} the session is ending"}));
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

    for (0..30) |i| try h.m.say(.news, "news {d}", .{i});
    try h.open(first);
    try h.expectBody(&.{ "   :ls", "     1", "     2", "     3", "     4", "     5", "     6" });
    try testing.expectEqual(0, h.v.cursor.sel);
}

test "r switches an answer between text and raw JSON, which is folded too" {
    var h: Harness = .init(60, 24);
    defer h.deinit();
    _ = try h.answer("pause", .{ .ok = true, .text = "paused", .reply = "{\"id\":1,\"ok\":true}" });
    try h.m.say(.news, "news", .{});
    try h.open(null);
    _ = try h.key(.char('r'));
    try h.expectBody(&.{ "   :pause", "     paused", " i news" });
    _ = try h.key(.char('k'));
    _ = try h.key(.char('r'));
    try h.expectBody(&.{ "   :pause", "     {\"id\":1,\"ok\":true}", " i news" });
    try testing.expectEqual(1, h.v.cursor.sel);
    _ = try h.key(.char('r'));
    try h.expectBody(&.{ "   :pause", "     paused", " i news" });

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
    try h.m.say(.news, "Saved slot 3", .{});
    _ = try h.answer("pause", .{ .ok = true, .text = "paused" });
    try h.m.say(.news, "a notice that is much too long to fit into one line of the box", .{});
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
    try h.m.say(.news, "Saved slot 3", .{});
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
    try h.m.say(.err, "Can't reach the session because it crashed", .{});
    try h.m.say(.news, "a\x1b[2Jb\nc\x07", .{});
    _ = try h.answer("raw", .{ .ok = true, .text = "aaaaaaaaaabbbbbbbbbbccccccccccdddddddddd\n\nend\x1b]0;t\x07" });
    try h.open(null);
    try h.expectBody(&.{
        " x Can't reach the session",
        "   because it crashed",
        " i a\\e[2Jb\\nc\\x07",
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
        try h.m.say(.news, "message {d} is long enough to be wrapped when narrow", .{i});
    }
    try h.open(null);
    try testing.expectEqual(40, h.v.cursor.sel + 1 - (h.v.rows.items.len - 40));
    try h.m.say(.news, "newest", .{});
    try h.render();
    try testing.expectEqual(h.v.rows.items.len - 1, h.v.cursor.sel);
    try testing.expectEqualStrings(" i newest", h.body(h.v.cursor.rows - 1));

    _ = try h.key(.named(.page_up));
    const at = h.v.selected().?.id;
    try h.m.say(.news, "even newer", .{});
    try h.render();
    try testing.expectEqual(at, h.v.selected().?.id);
    for ([_][2]u32{ .{ 34, 14 }, .{ 20, 5 }, .{ 160, 30 } }) |size| {
        try h.resize(size[0], size[1]);
        try testing.expectEqual(at, h.v.selected().?.id);
    }
    _ = try h.key(.char('G'));
    try testing.expectEqualStrings(" i even newer", h.body(h.v.cursor.rows - 1));
    _ = try h.key(.named(.home));
    try testing.expect(std.mem.startsWith(u8, h.body(0), " i message 0 "));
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

fn expectClock(h: *Harness, r: usize, at_s: ?i64) !void {
    const g = h.v.frame.geom();
    var buf: localtime.ClockBuf = undefined;
    var line_buf: [64]u8 = undefined;
    const got = h.screen.span(&line_buf, g.firstRow() + @as(u32, @intCast(r)), g.col() + 1, clock_cols - 1);
    try testing.expectEqualStrings(if (at_s) |t| localtime.clock(&buf, t) else "     ", got);
    if (at_s != null) try testing.expect(h.screen.at(g.firstRow() + @as(u32, @intCast(r)), g.col() + 1).dim);
}

test "each message and command shows when it happened, in the order they came, also past midnight" {
    var h: Harness = .init(80, 24);
    defer h.deinit();
    var clock: @import("../time.zig").FakeClock = .{};
    h.m.clock = clock.clock();
    const start = 1_800_000_000;
    const day = 24 * 60 * 60;
    const times = [_]i64{ start, start + day - 60, start + day + 60, start - 3600 };
    for (times, 0..) |t, i| {
        clock.t = @as(i96, t) * std.time.ns_per_s;
        try h.m.say(.news, "message {d}", .{i});
    }
    clock.t = @as(i96, start) * std.time.ns_per_s;
    _ = try h.answer("pause", .{ .ok = true, .text = "paused" });
    try h.open(null);
    try h.expectBody(&.{ " i message 0", " i message 1", " i message 2", " i message 3", "   :pause", "     paused" });
    for (times, 0..) |t, i| try expectClock(&h, i, t);
    try expectClock(&h, 4, start);
    try expectClock(&h, 5, null);
}

test "a wrapped line goes on under its text, and a narrow window has no times" {
    var h: Harness = .init(60, 24);
    defer h.deinit();
    try h.m.say(.news, "a message that is much too long to fit into one line of the box", .{});
    try h.open(null);
    try h.expectBody(&.{ " i a message that is much too long", "   to fit into one line of the box", "" });
    try expectClock(&h, 0, 0);
    try expectClock(&h, 1, null);
    try h.resize(42, 24);
    const g = h.v.frame.geom();
    try testing.expect(g.inner() < min_cols_with_clock);
    try testing.expectEqual('i', h.screen.at(g.firstRow(), g.col() + bracket_cols + 1).cp);
}

test "a repeated message shows how often it came, and copying leaves the count and the time out" {
    var h: Harness = .init(60, 24);
    defer h.deinit();
    for (0..5) |_| try h.m.say(.warning, "Can't save", .{});
    try h.open(null);
    try h.expectBody(&.{ " ! Can't save  ×5", "" });
    for ([_]u8{ 'y', 'Y' }) |c| try h.expectCopied(c, "Can't save");
    try h.m.say(.warning, "Can't save", .{});
    try h.render();
    try h.expectBody(&.{ " ! Can't save  ×6", "" });

    const g = h.v.frame.geom();
    const full: [64]u8 = @splat('x');
    const fits = full[0..roomFor(.head, g.inner())];
    for (0..2) |_| try h.m.say(.news, "{s}", .{fits});
    try h.render();
    try testing.expectEqualStrings("     ×2", h.body(2));
    try testing.expectEqual(2, h.v.cursor.sel);
    try h.expectCopied('y', fits);
}

fn topRow(h: *Harness) []const u8 {
    return h.screen.line(&h.line_buf, h.v.frame.geom().outer.row);
}

fn bottomRow(h: *Harness) []const u8 {
    const g = h.v.frame.geom();
    return h.screen.line(&h.line_buf, g.outer.row + g.outer.rows - 1);
}

test "the frame says when there is more above or below" {
    var h: Harness = .init(80, 24);
    defer h.deinit();
    try h.m.say(.news, "first", .{});
    try h.open(null);
    try testing.expect(std.mem.find(u8, topRow(&h), "more") == null and std.mem.find(u8, bottomRow(&h), "more") == null);
    for (0..60) |i| try h.m.say(.news, "news {d}", .{i});
    try h.render();
    try testing.expect(std.mem.find(u8, topRow(&h), "─ " ++ panel.more_above ++ " ─┐") != null);
    try testing.expect(std.mem.find(u8, bottomRow(&h), "more") == null);
    _ = try h.key(.named(.page_up));
    _ = try h.key(.named(.page_up));
    try testing.expect(std.mem.find(u8, topRow(&h), panel.more_above) != null);
    try testing.expect(std.mem.find(u8, bottomRow(&h), "─ " ++ panel.more_below ++ " ─┘") != null);
    _ = try h.key(.char('g'));
    try testing.expect(std.mem.find(u8, topRow(&h), "more") == null);
    try testing.expect(std.mem.find(u8, bottomRow(&h), panel.more_below) != null);

    try h.resize(24, 8);
    try testing.expect(!h.v.frame.geom().framed);
    try testing.expect(std.mem.find(u8, h.screen.line(&h.line_buf, 1), " " ++ panel.more_below ++ " ─") != null);
    for (0..10) |_| _ = try h.key(.char('j'));
    try testing.expect(std.mem.find(u8, h.screen.line(&h.line_buf, 1), " " ++ panel.more_both ++ " ─") != null);
    _ = try h.key(.char('G'));
    try testing.expect(std.mem.find(u8, h.screen.line(&h.line_buf, 1), " " ++ panel.more_above ++ " ─") != null);
}

fn search(h: *Harness, typed: []const u8) !void {
    _ = try h.key(.char('/'));
    for (typed) |c| _ = try h.key(.char(c));
}

test "a search shows whole messages and whole commands, and messages that come meanwhile" {
    var h: Harness = .init(80, 24);
    defer h.deinit();
    try h.m.say(.news, "Saved slot 3", .{});
    _ = try h.answer("info", .{ .ok = true, .text = "id 7\nslots 2\nspeed 1", .session = "bot" });
    try h.m.say(.news, "Reset", .{});
    _ = try h.answer("pause", .{ .ok = true, .text = "paused" });
    try h.open(null);
    try search(&h, "SLOT");
    try testing.expect(std.mem.startsWith(u8, h.status(), " SEARCH "));
    const found = [_][]const u8{ " i Saved slot 3", "   :info  · bot", "     id 7", "     slots 2", "     speed 1", "" };
    try h.expectBody(&found);
    const g = h.v.frame.geom();
    try testing.expect(std.mem.find(u8, h.screen.line(&h.line_buf, g.firstRow() + g.bodyRows() - 1), "│/SLOT ") != null);

    try h.m.say(.news, "Saved mario", .{});
    try h.m.say(.news, "Loaded slot 1", .{});
    try h.render();
    try h.expectBody(&(found[0..5].* ++ .{ " i Loaded slot 1", "" }));

    for (" bot") |c| _ = try h.key(.char(c));
    try h.expectBody(&(found[1..5].* ++ .{""}));
    _ = try h.key(.char('z'));
    try h.expectBody(&.{ " " ++ no_matches_text, "" });
    _ = try h.key(.named(.backspace));
    try h.expectBody(&(found[1..5].* ++ .{""}));
    _ = try h.key(.{ .key = .{ .char = 'u' }, .mods = .{ .ctrl = true } });
    try testing.expect(h.v.searching);
    try testing.expectEqualStrings(" i Saved slot 3", h.body(0));
    try testing.expectEqualStrings(" i Reset", h.body(5));
}

test "Enter keeps the filter, Esc clears it and keeps the selection, and Esc again closes" {
    var h: Harness = .init(80, 24);
    defer h.deinit();
    for (0..60) |i| {
        try h.m.say(.news, "news {d}", .{i});
        if (i % 20 == 0) try h.m.say(.news, "Saved slot {d}", .{i});
    }
    try h.open(null);
    try search(&h, "saved");
    _ = try h.key(.named(.enter));
    try testing.expect(!h.v.searching);
    try h.expectBody(&.{ " i Saved slot 0", " i Saved slot 20", " i Saved slot 40", "" });
    try testing.expect(std.mem.find(u8, topRow(&h), " /saved ─┐") != null);
    try h.m.say(.news, "other", .{});
    try h.m.say(.news, "Saved slot 9", .{});
    try h.render();
    try testing.expectEqualStrings(" i Saved slot 9", h.body(3));

    _ = try h.key(.char('k'));
    _ = try h.key(.char('k'));
    const at = h.v.selected().?.id;
    try testing.expect(!(try h.key(.named(.escape))).closed);
    try testing.expectEqual(at, h.v.selected().?.id);
    try testing.expectEqual(65, h.v.rows.items.len);
    try testing.expectEqualStrings(" i Saved slot 20", h.body(h.v.cursor.sel - h.v.cursor.scroll));
    try testing.expect((try h.key(.named(.escape))).closed);

    try h.open(null);
    _ = try h.key(.char('g'));
    const before = h.v.selected().?.id;
    try search(&h, "40");
    try testing.expect(h.v.selected().?.id != before);
    try testing.expect(!(try h.key(.named(.escape))).closed);
    try testing.expectEqual(before, h.v.selected().?.id);

    try search(&h, "saved");
    try h.open(null);
    try testing.expectEqual(65, h.v.rows.items.len);
}

test "a printable leader is typed in a search, and another one closes the view" {
    var h: Harness = .init(80, 24);
    defer h.deinit();
    try h.m.say(.news, "Saved slot 3", .{});
    try h.open(null);
    try search(&h, "slot saved");
    try testing.expectEqualStrings("slot saved", h.v.filter.items);
    try testing.expectEqualStrings(" i Saved slot 3", h.body(0));
    h.v.lead = .{ .ctrl = 'g' };
    try testing.expect((try h.key(leader.event(h.v.lead))).closed);
}

test "a search in any window size, down to none" {
    var h: Harness = .init(80, 24);
    defer h.deinit();
    for (0..30) |i| try h.m.say(.news, "news {d}", .{i});
    try h.open(null);
    try search(&h, "a filter that is longer than most windows are wide");
    for ([_][2]u32{ .{ 46, 10 }, .{ 24, 8 }, .{ 20, 3 }, .{ 6, 4 }, .{ 1, 3 }, .{ 0, 0 } }) |size| {
        try h.resize(size[0], size[1]);
        _ = try h.key(.named(.enter));
        _ = try h.key(.char('/'));
        _ = try h.key(.named(.page_up));
    }
}
