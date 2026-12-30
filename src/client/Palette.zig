const std = @import("std");
const Allocator = std.mem.Allocator;
const Os = std.Target.Os.Tag;
const Writer = std.Io.Writer;
const pathinput = @import("../browse/pathinput.zig");
const suggest = @import("../config/suggest.zig");
const command = @import("../control/command.zig");
const words = @import("../control/words.zig");
const fs_path = @import("../fs/path.zig");
const Rect = @import("../render/layout.zig").Rect;
const sgr = @import("../render/sgr.zig");
const keys = @import("../term/keys.zig");
const text = @import("../term/text.zig");
const boxes = @import("../ui/boxes.zig");
const keytable = @import("../ui/keytable.zig");
const leader = @import("../ui/leader.zig");
const panel = @import("../ui/panel.zig");

const log = std.log.scoped(.play);

const Palette = @This();

const max_body = 8;
const max_history = 1000;
const slider_text = "▐";
const running_text = "Running… (Esc: don't wait for it)";

pub const Own = enum { spawn, ls, attach, detach, messages, scale, filter };

const own: std.EnumArray(Own, command.About) = .init(.{
    .spawn = .{ .text = "Load a rom in the background, detached", .usage = "--rom <path> [--playable] [run options]" },
    .ls = .{ .text = "List running sessions" },
    .attach = .{ .text = "Attach to a session, rendering it here", .usage = "@<session>" },
    .detach = .{ .text = "Stop rendering a session without stopping it" },
    .messages = .{ .text = "Show log information" },
    .scale = .{ .text = "Set the picture's size here, or say what it is", .usage = "[fill|auto|1x..9x]", .args = &.{.scale} },
    .filter = .{ .text = "Set how the picture is enlarged here, or say how it is", .usage = "[sharp|nearest|smooth]", .args = &.{.filter} },
});

pub const Name = union(enum) {
    control: command.Name,
    own: Own,

    pub fn find(name: []const u8) ?Name {
        if (std.meta.stringToEnum(Own, name)) |o| return .{ .own = o };
        return if (std.meta.stringToEnum(command.Name, name)) |c| .{ .control = c } else null;
    }

    pub fn string(n: Name) []const u8 {
        return switch (n) {
            inline else => |x| @tagName(x),
        };
    }

    pub fn about(n: Name) *const command.About {
        return switch (n) {
            .control => |c| command.about.getPtrConst(c),
            .own => |o| own.getPtrConst(o),
        };
    }

    fn writeUsage(n: Name, w: *Writer) Writer.Error!void {
        const a = n.about();
        try w.writeAll(n.string());
        if (n == .control) try w.writeAll(" [@<session>]");
        if (a.usage.len > 0) try w.print(" {s}", .{a.usage});
        for (a.options) |o| {
            if (std.mem.find(u8, a.usage, o.name) != null) continue;
            try w.print(" [{s}", .{o.name});
            if (o.value) |v| try w.print(" <{t}>", .{v});
            try w.writeByte(']');
        }
    }
};

pub const names = blk: {
    var list: []const Name = &.{};
    for (std.enums.values(command.Name)) |c| {
        if (command.about.get(c).in_palette) list = list ++ &[_]Name{.{ .control = c }};
    }
    for (std.enums.values(Own)) |o| list = list ++ &[_]Name{.{ .own = o }};
    break :blk list;
};

const name_strings = blk: {
    var list: []const []const u8 = &.{};
    for (names) |n| list = list ++ &[_][]const u8{n.string()};
    break :blk list;
};

pub const name_width = blk: {
    var widest: usize = 0;
    for (name_strings) |s| widest = @max(widest, s.len);
    break :blk widest;
};

const Action = enum { type, backspace, delete_word, clear, complete, complete_back, up, down, older, newer, accept, back, ctrl_c };

const Keys = keytable.KeyTable(Action);

const prompt_keys = [_]Keys.Binding{
    .{ .keys = &.{.{ .ctrl = 'c' }}, .label = "close, and quit (twice)", .action = .ctrl_c },
    .{ .keys = &.{.printable}, .label = "type", .action = .type },
    .{ .keys = &.{.{ .named = .backspace }}, .label = "delete a character", .action = .backspace },
    .{ .keys = &.{.{ .ctrl = 'w' }}, .label = "delete a word", .action = .delete_word },
    .{ .keys = &.{.{ .ctrl = 'u' }}, .label = "clear", .action = .clear },
    .{ .keys = &.{.{ .shift_named = .tab }}, .label = "previous completion", .action = .complete_back },
    .{ .keys = &.{.{ .named = .tab }}, .label = "complete / next completion", .action = .complete },
    .{ .keys = &.{.{ .named = .up }}, .label = "highlight the previous match", .action = .up },
    .{ .keys = &.{.{ .named = .down }}, .label = "highlight the next match", .action = .down },
    .{ .keys = &.{.{ .ctrl = 'p' }}, .label = "previous command run", .action = .older },
    .{ .keys = &.{.{ .ctrl = 'n' }}, .label = "next command run", .action = .newer },
    .{ .keys = &.{.{ .named = .enter }}, .label = "run", .action = .accept },
    .{ .keys = &.{.{ .named = .escape }}, .label = "close", .action = .back },
};

pub const Config = struct {
    leader: leader.Key = .space,
    home: ?[]const u8 = null,
    os: Os,
};

pub const Did = union(enum) {
    nothing,
    closed,
    handoff,
    complete: Direction,
    highlight: Direction,
    run: Name,
};

pub const Direction = pathinput.Cycle.Direction;

pub const Offers = struct {
    arena: std.heap.ArenaAllocator,
    head: []const u8,
    items: []const Item,
    from_tab: bool,
    width: usize = 0,
    current: ?usize = null,

    pub const Item = struct {
        word: []const u8,
        name: []const u8,
        note: []const u8 = "",
    };
};

gpa: Allocator,
config: Config,
is_open: bool = false,
running: bool = false,
typed: std.ArrayList(u8) = .empty,
said: ?[]u8 = null,
offers: ?Offers = null,
prompt: u32 = 0,
history: std.ArrayList([]u8) = .empty,
history_at: ?usize = null,
draft: []u8 = &.{},
paste_over: bool = false,
version: u64 = 0,

pub fn init(gpa: Allocator, config: Config) Palette {
    return .{ .gpa = gpa, .config = config };
}

pub fn deinit(p: *Palette) void {
    p.typed.deinit(p.gpa);
    if (p.said) |s| p.gpa.free(s);
    if (p.offers) |*o| o.arena.deinit();
    for (p.history.items) |h| p.gpa.free(h);
    p.history.deinit(p.gpa);
    p.gpa.free(p.draft);
    p.* = undefined;
}

pub fn open(p: *Palette) void {
    p.reset();
    p.is_open = true;
    p.prompt += 1;
    log.info("command prompt opened", .{});
}

pub fn close(p: *Palette) void {
    p.reset();
    log.info("command prompt closed", .{});
}

fn reset(p: *Palette) void {
    p.is_open = false;
    p.running = false;
    p.typed.clearRetainingCapacity();
    p.leaveHistory();
    p.changed();
}

pub fn wait(p: *Palette) void {
    std.debug.assert(p.is_open);
    p.changed();
    p.running = true;
}

pub fn fail(p: *Palette, why: []const u8) Allocator.Error!void {
    p.running = false;
    try p.say("{s}", .{why});
}

pub fn say(p: *Palette, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
    const said = try p.gpa.print(fmt, args);
    p.changed();
    p.said = said;
}

fn changed(p: *Palette) void {
    if (p.said) |s| p.gpa.free(s);
    p.said = null;
    if (p.offers) |*o| o.arena.deinit();
    p.offers = null;
    p.version += 1;
}

pub fn offer(p: *Palette, offers: Offers) void {
    std.debug.assert(offers.items.len > 0);
    p.changed();
    p.offers = offers;
    for (offers.items) |i| p.offers.?.width = @max(p.offers.?.width, text.escapedWidth(i.name, .{}));
}

pub fn dropOffers(p: *Palette) void {
    p.changed();
}

pub fn step(p: *Palette, dir: Direction) Allocator.Error!void {
    const o = &p.offers.?;
    const n = o.items.len;
    const i = if (o.current) |at| switch (dir) {
        .forward => (at + 1) % n,
        .back => (at + n - 1) % n,
    } else switch (dir) {
        .forward => 0,
        .back => n - 1,
    };
    const word = o.items[i].word;
    try p.typed.ensureTotalCapacity(p.gpa, o.head.len + word.len);
    p.typed.clearRetainingCapacity();
    p.typed.appendSliceAssumeCapacity(o.head);
    p.typed.appendSliceAssumeCapacity(word);
    o.current = i;
    p.version += 1;
}

pub fn holds(p: *const Palette, in: keys.Input) bool {
    if (!p.running) return false;
    if (in != .key or in.key.kind != .press) return true;
    if (p.closesByLeader(in.key)) return false;
    const a = Keys.actionFor(&prompt_keys, in.key) orelse return true;
    return a != .back and a != .ctrl_c;
}

fn closesByLeader(p: *const Palette, e: keys.Event) bool {
    const lead = p.config.leader;
    return !leader.printable(lead) and leader.matches(lead, e);
}

pub fn handle(p: *Palette, in: keys.Input) Allocator.Error!Did {
    const e = switch (in) {
        .focus => return .nothing,
        .paste => |x| {
            try p.paste(x);
            return .nothing;
        },
        .key => |e| e,
    };
    if (e.kind == .release or e.isModifierKey()) return .nothing;
    if (p.closesByLeader(e)) {
        if (e.kind != .press) return .nothing;
        p.close();
        return .closed;
    }
    const a = Keys.actionFor(&prompt_keys, e) orelse return .nothing;
    if (e.kind == .repeat) switch (a) {
        .type, .backspace, .delete_word, .complete, .complete_back, .up, .down, .older, .newer => {},
        else => return .nothing,
    };
    switch (a) {
        .type => try p.typeChar(e.produced().?),
        .backspace => p.keep(text.lastCodePointStart(p.typed.items)),
        .delete_word => p.keep(wordStart(p.typed.items, p.config.os)),
        .clear => p.keep(0),
        .complete => return .{ .complete = .forward },
        .complete_back => return .{ .complete = .back },
        .up => return .{ .highlight = .back },
        .down => return .{ .highlight = .forward },
        .older => try p.older(),
        .newer => try p.newer(),
        .accept => return p.accept(),
        .back => {
            p.close();
            return .closed;
        },
        .ctrl_c => {
            p.close();
            return .handoff;
        },
    }
    return .nothing;
}

fn paste(p: *Palette, in: keys.Paste) Allocator.Error!void {
    switch (in) {
        .start => p.paste_over = false,
        .char => |c| {
            if (c == '\r' or c == '\n') p.paste_over = true;
            if (!p.paste_over and keytable.printable(c)) try p.typeChar(c);
        },
    }
}

fn typeChar(p: *Palette, c: u21) Allocator.Error!void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(c, &buf) catch return;
    try p.typed.appendSlice(p.gpa, buf[0..n]);
    p.changed();
}

fn keep(p: *Palette, n: usize) void {
    if (n == p.typed.items.len) return;
    p.typed.shrinkRetainingCapacity(n);
    p.changed();
}

fn wordStart(typed: []const u8, os: Os) usize {
    var i = typed.len;
    while (i > 0 and endsWord(typed[i - 1], os)) i -= 1;
    while (i > 0 and !endsWord(typed[i - 1], os)) i -= 1;
    return i;
}

fn endsWord(c: u8, os: Os) bool {
    return c == ' ' or fs_path.isSeparator(c, os);
}

pub fn show(p: *Palette, line: []const u8) Allocator.Error!void {
    try p.typed.ensureTotalCapacity(p.gpa, line.len);
    p.typed.clearRetainingCapacity();
    p.typed.appendSliceAssumeCapacity(line);
    p.changed();
}

fn older(p: *Palette) Allocator.Error!void {
    const at = p.history_at orelse p.history.items.len;
    if (at == 0) return;
    if (p.history_at == null) {
        const draft = try p.gpa.dupe(u8, p.typed.items);
        p.gpa.free(p.draft);
        p.draft = draft;
    }
    try p.show(p.history.items[at - 1]);
    p.history_at = at - 1;
}

fn newer(p: *Palette) Allocator.Error!void {
    const next = (p.history_at orelse return) + 1;
    if (next < p.history.items.len) {
        try p.show(p.history.items[next]);
        p.history_at = next;
    } else {
        try p.show(p.draft);
        p.leaveHistory();
    }
}

fn leaveHistory(p: *Palette) void {
    p.history_at = null;
    p.gpa.free(p.draft);
    p.draft = &.{};
}

fn remember(p: *Palette) Allocator.Error!void {
    p.leaveHistory();
    const all = &p.history;
    if (all.items.len > 0 and std.mem.eql(u8, all.items[all.items.len - 1], p.typed.items)) return;
    try all.ensureUnusedCapacity(p.gpa, 1);
    all.appendAssumeCapacity(try p.gpa.dupe(u8, p.typed.items));
    if (all.items.len > max_history) p.gpa.free(all.orderedRemove(0));
}

fn accept(p: *Palette) Allocator.Error!Did {
    var arena_state: std.heap.ArenaAllocator = .init(p.gpa);
    defer arena_state.deinit();
    const line = try words.split(arena_state.allocator(), p.typed.items, p.config.home, p.config.os);
    if (line.words.len == 0) {
        p.close();
        return .closed;
    }
    try p.remember();
    if (line.fault) |f| {
        try p.fail(f.message());
        return .nothing;
    }
    const first = line.words[0].value;
    if (Name.find(first)) |n| return .{ .run = n };
    if (suggest.nearest(first, name_strings)) |near| {
        try p.say("unknown command '{s}' (did you mean {s}?)", .{ first, near });
    } else try p.say("unknown command '{s}'", .{first});
    return .nothing;
}

const Row = union(enum) {
    command: Name,
    offer: usize,
    usage: Name,
    about: Name,
    said: []const u8,
    cut,
    running,
};

const Body = struct {
    rows: [max_body]Row = undefined,
    len: usize = 0,
    from: usize = 0,
    slider: ?Slider = null,

    const Slider = struct { at: usize, len: usize };

    fn add(b: *Body, r: Row) void {
        b.rows[b.len] = r;
        b.len += 1;
    }

    fn show(b: *Body, all: usize, at: usize, most: usize) void {
        b.len = @min(all, most);
        if (all <= most) return;
        b.from = @min(at -| most / 2, all - most);
        const len = @max(most * most / all, 1);
        b.slider = .{ .at = at * (most - len) / (all - 1), .len = len };
    }
};

fn body(p: *const Palette, cols: usize, room: usize) Body {
    var b: Body = .{};
    const most = @min(room, max_body);
    if (most == 0) return b;
    if (p.running) {
        b.add(.running);
        return b;
    }
    if (p.said) |said| {
        var lines = std.mem.splitScalar(u8, said, '\n');
        while (lines.next()) |line| {
            var rest = line;
            while (true) {
                if (b.len == most) {
                    b.rows[most - 1] = .cut;
                    return b;
                }
                const n = text.wrapFit(rest, cols);
                b.add(.{ .said = rest[0..n] });
                rest = rest[n..];
                if (rest.len == 0) break;
            }
        }
        return b;
    }
    if (p.offers) |*o| {
        const at = o.current orelse 0;
        b.show(o.items.len, at, most);
        for (b.rows[0..b.len], b.from..) |*r, i| r.* = .{ .offer = i };
        return b;
    }
    const typed = std.mem.trimStart(u8, p.typed.items, " ");
    const first = typed[0 .. std.mem.findScalar(u8, typed, ' ') orelse typed.len];
    if (Name.find(first)) |n| {
        if (!n.about().in_palette) return b;
        b.add(.{ .usage = n });
        if (most > 1) b.add(.{ .about = n });
        return b;
    }
    if (first.len < typed.len) return b;
    var found: usize = 0;
    for (names) |n| {
        if (!std.mem.startsWith(u8, n.string(), first)) continue;
        if (found < most) b.rows[found] = .{ .command = n };
        found += 1;
    }
    b.show(found, 0, most);
    return b;
}

pub fn place(p: *const Palette, area: Rect) ?Rect {
    if (area.cols < boxes.min_cols or area.rows < boxes.min_rows) return null;
    const rows: u32 = @intCast(boxes.min_rows + p.body(area.cols - boxes.frame_cols, area.rows - boxes.min_rows).len);
    return .{ .col = area.col, .row = area.row + area.rows - rows, .cols = area.cols, .rows = rows };
}

pub fn draw(p: *const Palette, w: *Writer, rect: Rect, basic_color: bool) Writer.Error!void {
    const inner = rect.cols - boxes.frame_cols;
    const b = p.body(inner, rect.rows - boxes.min_rows);
    try w.writeAll(boxes.style(basic_color));
    try sgr.cup(w, rect.row, rect.col);
    try boxes.drawEdge(w, rect.cols, .top);
    for (0..rect.rows - 2) |i| {
        try sgr.cup(w, rect.row + 1 + @as(u32, @intCast(i)), rect.col);
        try w.writeAll("│ ");
        var l: panel.Line = .{ .w = w, .cols = inner };
        if (i < b.len) try p.drawRow(&l, b.rows[i], basic_color) else if (i == rect.rows - 3) try p.drawTyped(&l, inner, basic_color);
        try l.padTo(inner);
        const slides = if (b.slider) |s| i >= s.at and i < s.at + s.len else false;
        try w.writeAll(if (slides) slider_text ++ "│" else " │");
    }
    try sgr.cup(w, rect.row + rect.rows - 1, rect.col);
    try boxes.drawEdge(w, rect.cols, .bottom);
    try w.writeAll(sgr.reset);
}

pub fn drawOnRow(p: *const Palette, w: *Writer, row: u32, cols: u32, basic_color: bool) Writer.Error!void {
    if (cols == 0) return;
    try sgr.cup(w, row, 1);
    try w.writeAll(boxes.style(basic_color));
    var l: panel.Line = .{ .w = w, .cols = cols };
    try l.plain(" ");
    const said = if (p.running) running_text else p.said orelse "";
    const kept = if (said.len == 0) 0 else @min(text.escapedWidth(said, .{}) + 2, cols / 2);
    try p.drawTyped(&l, cols - kept, basic_color);
    if (said.len > 0) {
        try l.plain("  ");
        try l.escaped(said, cols, false);
    }
    try l.padTo(cols);
    try w.writeAll(sgr.reset);
}

fn drawTyped(p: *const Palette, l: *panel.Line, to: usize, basic_color: bool) Writer.Error!void {
    try l.plain(":");
    try l.escaped(p.typed.items, to -| (l.at + 1), true);
    if (p.running or l.at >= to) return;
    try l.w.writeAll(if (basic_color) sgr.no_reverse else sgr.reverse);
    try l.plain(" ");
    try l.w.writeAll(if (basic_color) sgr.reverse else sgr.no_reverse);
}

fn drawRow(p: *const Palette, l: *panel.Line, r: Row, basic_color: bool) Writer.Error!void {
    const faint = !basic_color and (r == .about or r == .running);
    const warning = !basic_color and (r == .said or r == .cut);
    if (faint) try l.w.writeAll(sgr.dim);
    if (warning) try l.w.writeAll(sgr.warning_fg);
    switch (r) {
        .command => |n| {
            try l.padTo(2);
            try l.plain(n.string());
            try l.padTo(2 + name_width + 2);
            try l.plain(n.about().text);
        },
        .offer => |i| {
            const o = &p.offers.?;
            const item = o.items[i];
            try l.plain(if (o.current == i) "> " else "  ");
            if (item.note.len == 0) return l.escaped(item.name, l.cols - l.at, false);
            const width = @min(o.width, l.cols / 2);
            try l.escaped(item.name, width, false);
            try l.padTo(2 + width + 2);
            try l.escaped(item.note, l.cols -| l.at, false);
        },
        .usage => |n| {
            var buf: [256]u8 = undefined;
            var u: Writer = .fixed(&buf);
            n.writeUsage(&u) catch unreachable;
            try l.escaped(u.buffered(), l.cols, false);
        },
        .about => |n| try l.escaped(n.about().text, l.cols, false),
        .said => |s| try l.escaped(s, l.cols, false),
        .cut => try l.plain("…"),
        .running => try l.escaped(running_text, l.cols, false),
    }
    if (faint) try l.w.writeAll(sgr.no_dim);
    if (warning) try l.w.writeAll(boxes.style(basic_color));
}

const testing = std.testing;
const cli = @import("../cli.zig");
const TestScreen = @import("../testing/TestScreen.zig");

const Harness = struct {
    p: Palette,
    screen: TestScreen,
    line_buf: [1024]u8 = undefined,

    fn init(cols: u32, rows: u32) Harness {
        var h: Harness = .{
            .p = .init(testing.allocator, .{ .home = "/home/u", .os = .linux }),
            .screen = .init(cols, rows),
        };
        h.p.open();
        return h;
    }

    fn deinit(h: *Harness) void {
        h.p.deinit();
    }

    fn key(h: *Harness, e: keys.Event) !Did {
        return h.p.handle(.{ .key = e });
    }

    fn typeText(h: *Harness, s: []const u8) !void {
        for (s) |c| try testing.expectEqual(Did.nothing, try h.key(.typed(c)));
    }

    fn enter(h: *Harness, s: []const u8) !Did {
        _ = try h.key(ctrl('u'));
        try h.typeText(s);
        return h.key(.named(.enter));
    }

    fn pasteText(h: *Harness, s: []const u8) !void {
        _ = try h.p.handle(.{ .paste = .start });
        for (s) |c| _ = try h.p.handle(.{ .paste = .{ .char = c } });
    }

    fn expectTyped(h: *const Harness, want: []const u8) !void {
        try testing.expectEqualStrings(want, h.p.typed.items);
    }

    fn draw(h: *Harness, basic_color: bool) !?Rect {
        const s = &h.screen;
        s.* = .init(s.cols, s.rows);
        var buf: [16384]u8 = undefined;
        var w: Writer = .fixed(&buf);
        const rect = h.p.place(.{ .cols = s.cols, .rows = s.rows - 1 });
        if (rect) |r| try h.p.draw(&w, r, basic_color) else try h.p.drawOnRow(&w, s.rows, s.cols, basic_color);
        try s.feed(w.buffered());
        return rect;
    }

    fn row(h: *Harness, n: u32) []const u8 {
        return std.mem.trim(u8, h.screen.span(&h.line_buf, n, 3, h.screen.cols - 4), " ");
    }

    fn expectSlider(h: *const Harness, top: u32, want: []const u32) !void {
        for (0..h.screen.rows - top) |i| {
            const slides = h.screen.at(top + @as(u32, @intCast(i)), h.screen.cols - 1).cp == '▐';
            try testing.expectEqual(std.mem.findScalar(u32, want, @intCast(i)) != null, slides);
        }
    }

    fn statusRow(h: *Harness) []const u8 {
        return std.mem.trim(u8, h.screen.line(&h.line_buf, h.screen.rows), " ");
    }
};

fn ctrl(c: u21) keys.Event {
    return .{ .key = .{ .char = c }, .mods = .{ .ctrl = true } };
}

test "typing, and the editing keys; a printable leader is text" {
    var h: Harness = .init(80, 24);
    defer h.deinit();
    try h.typeText("save-state  B");
    try h.expectTyped("save-state  B");
    _ = try h.p.handle(.{ .key = .char(0xe9) });
    try h.expectTyped("save-state  B\u{e9}");
    _ = try h.key(.named(.backspace));
    try h.expectTyped("save-state  B");
    var held: keys.Event = .named(.backspace);
    held.kind = .repeat;
    _ = try h.key(held);
    held.kind = .release;
    _ = try h.key(held);
    try h.expectTyped("save-state  ");
    _ = try h.key(ctrl('w'));
    try h.expectTyped("");
    try h.typeText("export-sram @bot ~/a/b.srm");
    for ([_][]const u8{ "export-sram @bot ~/a/", "export-sram @bot ~/", "export-sram @bot ", "export-sram " }) |left| {
        _ = try h.key(ctrl('w'));
        try h.expectTyped(left);
    }
    _ = try h.key(ctrl('u'));
    _ = try h.key(ctrl('u'));
    try h.expectTyped("");
    _ = try h.key(.{ .key = .{ .char = 'x' }, .mods = .{ .alt = true } });
    try h.expectTyped("");
}

test "Esc and a leader that isn't text close it, Ctrl-C hands on, and so does nothing else" {
    var h: Harness = .init(80, 24);
    defer h.deinit();
    try h.typeText("pause");
    try testing.expectEqual(Did.closed, try h.key(.named(.escape)));
    try testing.expect(!h.p.is_open);
    h.p.open();
    try h.expectTyped("");
    try testing.expectEqual(Did.handoff, try h.key(ctrl('c')));
    try testing.expect(!h.p.is_open);
    h.p.open();
    h.p.config.leader = .{ .ctrl = 'g' };
    try testing.expectEqual(Did.closed, try h.key(ctrl('g')));
    h.p.open();
    try testing.expectEqual(Did.closed, try h.enter("  "));
    try testing.expectEqual(0, h.p.history.items.len);
}

test "Enter names the command typed; a mistake is said and the text stays" {
    var h: Harness = .init(80, 24);
    defer h.deinit();
    try testing.expectEqual(Did{ .run = .{ .control = .@"save-state" } }, try h.enter("save-state \"before the boss\""));
    try testing.expectEqual(Did{ .run = .{ .own = .messages } }, try h.enter(" messages "));
    for ([_][2][]const u8{
        .{ "save-state \"before", "a quote isn't closed" },
        .{ "save-state a\\", "nothing follows the backslash at the end" },
        .{ "pasue @bot", "unknown command 'pasue' (did you mean pause?)" },
        .{ "pau", "unknown command 'pau' (did you mean pause?)" },
        .{ "make-coffee", "unknown command 'make-coffee'" },
    }) |c| {
        try testing.expectEqual(Did.nothing, try h.enter(c[0]));
        try testing.expectEqualStrings(c[1], h.p.said.?);
        try h.expectTyped(c[0]);
    }
    _ = try h.key(.named(.backspace));
    try testing.expectEqual(null, h.p.said);
}

test "history: Ctrl-P and Ctrl-N fill in the text, back to what was being typed" {
    var h: Harness = .init(80, 24);
    defer h.deinit();
    _ = try h.key(ctrl('p'));
    _ = try h.key(ctrl('n'));
    try h.expectTyped("");
    for ([_][]const u8{ "pause", "step 60", "step 60", "nonsense" }) |line| _ = try h.enter(line);
    h.p.close();
    h.p.open();
    try h.typeText("sp");
    for ([_][]const u8{ "nonsense", "step 60", "pause", "pause" }) |want| {
        try testing.expectEqual(Did.nothing, try h.key(ctrl('p')));
        try h.expectTyped(want);
    }
    for ([_][]const u8{ "step 60", "nonsense", "sp", "sp" }) |want| {
        _ = try h.key(ctrl('n'));
        try h.expectTyped(want);
    }
    _ = try h.key(ctrl('p'));
    _ = try h.key(ctrl('p'));
    try testing.expectEqual(Did{ .run = .{ .control = .step } }, try h.key(.named(.enter)));
    _ = try h.key(ctrl('p'));
    try h.expectTyped("step 60");
}

test "a paste is typed up to its first line break and never runs" {
    var h: Harness = .init(80, 24);
    defer h.deinit();
    try h.typeText("s");
    try h.pasteText("tep\t \x03\x1b60\r\nkill --force\n");
    try h.expectTyped("step 60");
    try h.pasteText("0\n");
    try h.expectTyped("step 600");
    try testing.expect(h.p.is_open and h.p.history.items.len == 0);
}

test "while a command runs only Esc, Ctrl-C and a closing leader act" {
    var h: Harness = .init(80, 24);
    defer h.deinit();
    const enter: keys.Input = .{ .key = .named(.enter) };
    try testing.expect(!h.p.holds(enter));
    _ = try h.enter("step 60");
    h.p.wait();
    var released: keys.Event = .named(.escape);
    released.kind = .release;
    for ([_]keys.Input{ enter, .{ .key = .char('x') }, .{ .key = .named(.up) }, .{ .key = released }, .{ .focus = false }, .{ .paste = .start } }) |in| try testing.expect(h.p.holds(in));
    try testing.expect(!h.p.holds(.{ .key = .named(.escape) }) and !h.p.holds(.{ .key = ctrl('c') }));
    try h.p.fail("the session isn't paused");
    try testing.expect(!h.p.holds(enter) and h.p.is_open);
    try h.expectTyped("step 60");
    h.p.wait();
    try testing.expectEqual(null, h.p.said);
    try testing.expectEqual(Did.closed, try h.key(.named(.escape)));
    try testing.expect(!h.p.running);
}

test "every command is listed once, with what it does" {
    try testing.expectEqual(std.enums.values(command.Name).len - 2 + std.enums.values(Own).len, names.len);
    for (names, 0..) |n, i| {
        try testing.expect(n.about().text.len > 0 and n.about().in_palette);
        try testing.expectEqual(n, Name.find(n.string()).?);
        for (names[0..i]) |m| try testing.expect(!std.mem.startsWith(u8, n.string(), m.string()) and !std.mem.startsWith(u8, m.string(), n.string()));
        var buf: [256]u8 = undefined;
        var w: Writer = .fixed(&buf);
        try n.writeUsage(&w);
        try testing.expect(std.mem.startsWith(u8, w.buffered(), n.string()));
    }
}

test "the palette's commands are the command line's, but for the client's own and those only for a shell" {
    for (names) |n| {
        const given = [_][:0]const u8{ try testing.allocator.dupeSentinel(u8, n.string(), 0), "--help" };
        defer testing.allocator.free(given[0]);
        const only_here = n == .own and switch (n.own) {
            .detach, .messages, .scale, .filter => true,
            .spawn, .ls, .attach => false,
        };
        const parsed = cli.parse(&given);
        try testing.expectEqual(only_here, parsed == .err);
        if (!only_here) try testing.expect(parsed.ok.command == .help);
    }
    for (std.enums.values(command.Name)) |c| {
        const listed = for (names) |n| {
            if (n == .control and n.control == c) break true;
        } else false;
        try testing.expectEqual(c != .raw and c != .@"watch-ram", listed);
    }
}

test "drawn: the matching commands above the line, then the usage of the one typed" {
    for ([_]bool{ false, true }) |basic| {
        var h: Harness = .init(80, 24);
        defer h.deinit();
        var rect = (try h.draw(basic)).?;
        try testing.expectEqual(Rect{ .col = 1, .row = 13, .cols = 80, .rows = 11 }, rect);
        if (!basic) try h.screen.expectSolid(rect);
        try testing.expectEqualStrings("info          What is running and how it is performing", h.row(14));
        try testing.expect(std.mem.startsWith(u8, h.row(21), names[max_body - 1].string()));
        try h.expectSlider(14, &.{ 0, 1 });
        try testing.expectEqualStrings(":", h.row(22));

        try h.typeText("sp");
        rect = (try h.draw(basic)).?;
        try h.expectSlider(20, &.{});
        try testing.expectEqual(5, rect.rows);
        try testing.expectEqualStrings("speed         Set emulation speed. integer, max, +, -", h.row(20));
        try testing.expectEqualStrings("spawn         Load a rom in the background, detached", h.row(21));
        try testing.expectEqualStrings(":sp", h.row(22));

        try h.typeText("eed 2");
        _ = try h.draw(basic);
        try testing.expectEqualStrings("speed [@<session>] <x>", h.row(20));
        try testing.expectEqualStrings(":speed 2", h.row(22));
        _ = try h.enter("input a");
        _ = try h.draw(basic);
        try testing.expectEqualStrings("input [@<session>] <button>... [--port <number>] [--frame <number>]", h.row(20));
        _ = try h.enter("grab-frame");
        _ = try h.draw(basic);
        try testing.expectEqualStrings("grab-frame [@<session>] --out <file> [--inline]", h.row(20));

        _ = try h.key(ctrl('u'));
        try h.typeText("nope x");
        try testing.expectEqual(3, (try h.draw(basic)).?.rows);
        h.p.wait();
        _ = try h.draw(basic);
        try testing.expectEqualStrings(running_text, h.row(21));
    }
}

fn offerNames(p: *Palette, names_offered: []const []const u8, note: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    const items = try arena.allocator().alloc(Offers.Item, names_offered.len);
    for (items, names_offered) |*i, n| i.* = .{ .word = n, .name = n, .note = note };
    p.offer(.{ .arena = arena, .head = "kill ", .items = items, .from_tab = true });
}

test "Tab and the arrows ask for a completion; what is offered fills in the text until it is edited" {
    var h: Harness = .init(80, 24);
    defer h.deinit();
    try testing.expectEqual(Did{ .complete = .forward }, try h.key(.named(.tab)));
    try testing.expectEqual(Did{ .complete = .back }, try h.key(.{ .key = .{ .named = .tab }, .mods = .{ .shift = true } }));
    try testing.expectEqual(Did{ .highlight = .forward }, try h.key(.named(.down)));
    try testing.expectEqual(Did{ .highlight = .back }, try h.key(.named(.up)));
    try h.typeText("kill @");
    try offerNames(&h.p, &.{ "@a", "@bot", "@c" }, "");
    try h.p.step(.back);
    try h.expectTyped("kill @c");
    try h.p.step(.forward);
    try h.p.step(.forward);
    try h.expectTyped("kill @bot");
    try testing.expectEqual(Did{ .run = .{ .control = .kill } }, try h.key(.named(.enter)));
    try h.typeText(" ");
    try testing.expectEqual(null, h.p.offers);
    try h.expectTyped("kill @bot ");
    try offerNames(&h.p, &.{"@a"}, "");
    try h.p.fail("no");
    try testing.expectEqual(null, h.p.offers);
    try offerNames(&h.p, &.{"@a"}, "");
    try testing.expectEqual(null, h.p.said);
}

test "drawn: what is offered, the current one marked by a character, in a list that scrolls with it and a slider that shows where it is" {
    for ([_]bool{ false, true }) |basic| {
        var h: Harness = .init(60, 24);
        defer h.deinit();
        try h.typeText("kill @");
        try offerNames(&h.p, &.{ "@a", "@\x1b[2J" }, "a note");
        try testing.expectEqual(5, (try h.draw(basic)).?.rows);
        try testing.expectEqualStrings("@a      a note", h.row(20));
        try testing.expectEqualStrings("@\\e[2J  a note", h.row(21));
        try h.p.step(.back);
        _ = try h.draw(basic);
        try testing.expectEqualStrings("@a      a note", h.row(20));
        try testing.expectEqualStrings("> @\\e[2J  a note", h.row(21));

        try offerNames(&h.p, &.{ "0", "1", "2", "3", "4", "5", "6", "7", "8", "9" }, "");
        try testing.expectEqual(max_body + boxes.min_rows, (try h.draw(basic)).?.rows);
        try testing.expectStringStartsWith(h.row(14), "0");
        try testing.expectStringStartsWith(h.row(21), "7");
        try h.expectSlider(14, &.{ 0, 1, 2, 3, 4, 5 });
        for (0..6) |_| try h.p.step(.forward);
        _ = try h.draw(basic);
        try testing.expectStringStartsWith(h.row(14), "1");
        try testing.expectStringStartsWith(h.row(18), "> 5");
        try testing.expectStringStartsWith(h.row(21), "8");
        try h.expectSlider(14, &.{ 1, 2, 3, 4, 5, 6 });
        for (0..4) |_| try h.p.step(.forward);
        _ = try h.draw(basic);
        try testing.expectStringStartsWith(h.row(14), "2");
        try testing.expectStringStartsWith(h.row(21), "> 9");
        try h.expectSlider(14, &.{ 2, 3, 4, 5, 6, 7 });
    }
    var small: Harness = .init(30, 5);
    defer small.deinit();
    try offerNames(&small.p, &.{ "0", "1", "2" }, "a long note that doesn't fit in there");
    for ([_][]const u8{ "> 0", "> 1", "> 2" }) |want| {
        try small.p.step(.forward);
        try testing.expectEqual(4, (try small.draw(false)).?.rows);
        try testing.expectStringStartsWith(small.row(2), want);
    }
}

test "drawn: a long mistake wraps, a very long one is cut, and control characters are escaped" {
    var h: Harness = .init(40, 16);
    defer h.deinit();
    try h.typeText("save-state");
    try h.p.fail("the session said \x1b[2J something that is longer than a line\nand more");
    try testing.expectEqual(6, (try h.draw(false)).?.rows);
    try testing.expectEqualStrings("the session said \\e[2J something", h.row(11));
    try testing.expectEqualStrings("that is longer than a line", h.row(12));
    try testing.expectEqualStrings("and more", h.row(13));
    try testing.expectEqualStrings(":save-state", h.row(14));
    try h.p.fail("1\n2\n3\n4\n5\n6\n7\n8\n9");
    try testing.expectEqual(max_body + boxes.min_rows, (try h.draw(false)).?.rows);
    try testing.expectEqualStrings("7", h.row(12));
    try testing.expectEqualStrings("…", h.row(13));
}

test "drawn: the end of a long line stays in view, and a small window has it on the status line" {
    var h: Harness = .init(30, 5);
    defer h.deinit();
    try h.typeText("export-sram /a/very/long/path/to/a/file.srm");
    const rect = (try h.draw(false)).?;
    try testing.expectEqual(4, rect.rows);
    try testing.expect(std.mem.endsWith(u8, h.row(3), "/to/a/file.srm"));
    for ([_][2]u32{ .{ 60, 3 }, .{ 12, 24 }, .{ 40, 1 }, .{ 1, 1 } }) |size| {
        h.screen = .init(size[0], size[1]);
        for ([_]bool{ false, true }) |basic| {
            try testing.expectEqual(null, try h.draw(basic));
            for (1..size[0] + 1) |col| try testing.expect(basic or h.screen.at(size[1], @intCast(col)).bg);
        }
    }
    h.screen = .init(60, 3);
    _ = try h.enter("step x");
    try h.p.fail("<n> must be a number");
    _ = try h.draw(false);
    try testing.expectEqualStrings(":step x   <n> must be a number", h.statusRow());
    h.p.wait();
    _ = try h.draw(false);
    try testing.expect(std.mem.startsWith(u8, h.statusRow(), ":step x"));
}
