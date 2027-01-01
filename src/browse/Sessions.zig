const std = @import("std");
const Writer = std.Io.Writer;
const keys = @import("../term/keys.zig");
const common = @import("../ui/common.zig");
const text = @import("../term/text.zig");
const leader = @import("../ui/leader.zig");
const keytable = @import("../ui/keytable.zig");
const ListCursor = @import("../ui/ListCursor.zig");
const effects = @import("../ui/effects.zig");
const client = @import("../control/client.zig");
const registry = @import("../control/registry.zig");
const Lister = @import("../control/Lister.zig");

const log = std.log.scoped(.browse);

const Sessions = @This();

const Id = registry.Id;
const Metadata = registry.Metadata;

pub const looking_text = "Looking for sessions…";
pub const none_text = "No sessions are running";
pub const none_left_text = "None of its sessions are running any more";

const max_name = 32;

pub const Effect = union(enum) {
    redraw,
    attach: *const Metadata,
    back_to_game,
    end: End,
    end_here: struct { force: bool },
    toggle_pause: *const Metadata,
    detach,
    closed,
    handoff: keys.Event,
};

pub const End = struct { meta: *const Metadata, force: bool };

pub const Effects = effects.Effects(Effect, 8);

const Action = enum { down, up, page_down, page_up, first, last, attach, toggle_pause, end, detach, help, close, back, ctrl_c };

const Keys = keytable.KeyTable(Action);
pub const HelpSection = Keys.HelpSection;

const list_keys = [_]Keys.Binding{
    .{ .keys = &.{ .{ .char = 'j' }, .{ .named = .down } }, .label = "down", .action = .down },
    .{ .keys = &.{ .{ .char = 'k' }, .{ .named = .up } }, .label = "up", .action = .up },
    .{ .keys = &.{ .{ .char = 'g' }, .{ .named = .home } }, .label = "first", .action = .first },
    .{ .keys = &.{ .{ .char = 'G' }, .{ .named = .end } }, .label = "last", .action = .last },
    .{ .keys = &.{ .{ .named = .page_down }, .{ .ctrl = 'd' } }, .label = "page down", .action = .page_down },
    .{ .keys = &.{ .{ .named = .page_up }, .{ .ctrl = 'u' } }, .label = "page up", .action = .page_up },
    .{ .keys = &.{ .{ .char = 'a' }, .{ .named = .enter } }, .label = "attach: show it here", .action = .attach },
    .{ .keys = &.{.{ .char = 'p' }}, .label = "pause / resume", .action = .toggle_pause },
    .{ .keys = &.{.{ .char = 'x' }}, .label = "end the session", .action = .end },
    .{ .keys = &.{.{ .char = 'd' }}, .label = "detach the one shown here", .action = .detach },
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

pub const help_sections = [_]HelpSection{
    .{ .title = "Sessions", .bindings = &(list_keys ++ common_keys) },
    .{ .title = "Help (?)", .bindings = &help_keys },
};

pub const News = struct { level: common.Level, text: []const u8 };

const Confirm = struct { id: Id, others: u32 };

pub const Overlay = union(enum) { confirm: Confirm, help };

lead: leader.Key,
is_open: bool = false,
here: ?Id = null,
listing: ?client.Listing = null,
cursor: ListCursor = .{},
overlay: ?Overlay = null,
help_scroll: usize = 0,
msg: text.Message(256) = .{},
news: text.Message(256) = .{},

pub fn deinit(s: *Sessions) void {
    s.dropListing();
    s.* = undefined;
}

pub fn open(s: *Sessions, out: *Effects) void {
    s.dropListing();
    s.is_open = true;
    s.cursor.reset();
    s.overlay = null;
    s.msg.clear();
    log.info("session explorer opened", .{});
    out.push(.redraw);
}

fn close(s: *Sessions, out: *Effects) void {
    s.hide();
    log.info("session explorer closed", .{});
    out.push(.closed);
}

fn hide(s: *Sessions) void {
    s.is_open = false;
    s.overlay = null;
}

pub fn setListing(s: *Sessions, listing: client.Listing, out: *Effects) void {
    const first = s.listing == null;
    const kept: ?Id = if (s.selected()) |e| idOf(e.meta) else if (first) s.here else null;
    s.dropListing();
    s.listing = listing;
    if (kept) |id| if (s.indexOf(id)) |i| {
        s.cursor.sel = i;
    };
    s.cursor.clamp(s.items().len);
    if (s.overlay) |o| if (o == .confirm and s.indexOf(o.confirm.id) == null) {
        s.overlay = null;
        s.msg.set("That session has ended", .{});
    };
    out.push(.redraw);
}

pub fn listFailed(s: *Sessions, why: []const u8, out: *Effects) void {
    s.msg.set("Can't list the sessions: {s}", .{why});
    out.push(.redraw);
}

pub fn ended(s: *Sessions, e: Lister.Ended, out: *Effects) ?News {
    out.push(.redraw);
    s.msg.clear();
    switch (e.outcome) {
        .ended, .gone => {
            if (s.indexOf(e.id)) |i| {
                s.news.set("Ended {f}", .{Title{ .meta = s.items()[i].meta }});
            } else s.news.set("Ended {s}", .{e.id});
            return .{ .level = .info, .text = s.news.message() };
        },
        .in_use => |n| {
            s.askEnd(e.id, n, out);
            return null;
        },
        .refused => |why| {
            s.news.set("Can't end {s}: {s}", .{ e.id, why.message() });
            return .{ .level = .err, .text = s.news.message() };
        },
        .no_answer => {
            s.news.set("{s} doesn't answer, so it may still be running", .{e.id});
            return .{ .level = .warning, .text = s.news.message() };
        },
    }
}

pub fn toggled(s: *Sessions, t: Lister.Toggled, out: *Effects) ?News {
    out.push(.redraw);
    switch (t.outcome) {
        .paused, .resumed => return null,
        .gone => {
            s.news.set("That session has ended", .{});
            return .{ .level = .info, .text = s.news.message() };
        },
        .refused => |why| {
            s.news.set("Can't pause or resume {s}: {s}", .{ t.id, why.message() });
            return .{ .level = .err, .text = s.news.message() };
        },
        .no_answer => {
            s.news.set("{s} doesn't answer", .{t.id});
            return .{ .level = .warning, .text = s.news.message() };
        },
    }
}

pub fn stillToggling(s: *Sessions) void {
    s.msg.set("Still waiting for the last pause or resume; try again in a moment", .{});
}

pub fn stillEnding(s: *Sessions) void {
    s.msg.set("Another session is still ending; try again in a moment", .{});
}

pub fn askEnd(s: *Sessions, id: Id, others: u32, out: *Effects) void {
    if (s.indexOf(id) == null) return;
    s.overlay = .{ .confirm = .{ .id = id, .others = others } };
    out.push(.redraw);
}

pub fn items(s: *const Sessions) []const client.Listed {
    return if (s.listing) |*l| l.items else &.{};
}

pub fn selected(s: *const Sessions) ?*const client.Listed {
    const all = s.items();
    return if (s.cursor.sel < all.len) &all[s.cursor.sel] else null;
}

pub fn isHere(s: *const Sessions, meta: *const Metadata) bool {
    return if (s.here) |id| std.mem.eql(u8, meta.id, &id) else false;
}

pub fn message(s: *const Sessions) ?[]const u8 {
    return if (s.msg.len > 0) s.msg.message() else null;
}

pub fn clampHelpScroll(s: *Sessions, max: usize) void {
    s.help_scroll = @min(s.help_scroll, max);
}

pub fn writeConfirm(s: *const Sessions, w: *Writer) Writer.Error!void {
    const c = s.overlay.?.confirm;
    const meta = s.items()[s.indexOf(c.id).?].meta;
    try w.print("End {f}?", .{Title{ .meta = meta }});
}

pub fn writeOthers(s: *const Sessions, w: *Writer) Writer.Error!void {
    const c = s.overlay.?.confirm;
    if (c.others == 0) return;
    const other = if (s.isHere(s.items()[s.indexOf(c.id).?].meta)) "other " else "";
    try w.print("{d} {s}client{s} it.", .{ c.others, other, if (c.others == 1) " shows" else "s show" });
}

const Title = struct {
    meta: *const Metadata,

    pub fn format(t: Title, w: *Writer) Writer.Error!void {
        const stem = std.Io.Dir.path.stem(t.meta.rom);
        const cut = text.utf8Cut(stem, max_name);
        try w.print("{f}{s} ({s})", .{ text.escaped(cut), if (cut.len < stem.len) "…" else "", t.meta.name orelse t.meta.id });
    }
};

pub fn handle(s: *Sessions, input: keys.Input, out: *Effects) void {
    if (!s.is_open) return;
    const e = switch (input) {
        .focus, .paste => return,
        .key => |e| e,
    };
    if (e.kind == .release or e.isModifierKey()) return;
    if (Keys.actionFor(&common_keys, e) != null) {
        if (e.kind != .press) return;
        s.close(out);
        return out.push(.{ .handoff = e });
    }
    if (e.kind == .press and s.msg.len > 0) {
        s.msg.clear();
        out.push(.redraw);
    }
    if (leader.matches(s.lead, e)) {
        if (e.kind == .press) s.close(out);
        return;
    }
    if (s.overlay) |o| switch (o) {
        .help => return s.helpKey(e, out),
        .confirm => |c| return if (e.kind == .press) s.confirmKey(c, e, out),
    };
    const a = Keys.actionFor(&list_keys, e) orelse return;
    if (e.kind == .repeat and !repeats(a)) return;
    const page: isize = @intCast(s.cursor.rows);
    const n = s.items().len;
    switch (a) {
        .down => if (s.cursor.moveBy(n, 1)) out.push(.redraw),
        .up => if (s.cursor.moveBy(n, -1)) out.push(.redraw),
        .page_down => if (s.cursor.moveBy(n, page)) out.push(.redraw),
        .page_up => if (s.cursor.moveBy(n, -page)) out.push(.redraw),
        .first => if (s.cursor.moveTo(n, 0)) out.push(.redraw),
        .last => if (s.cursor.moveTo(n, n -| 1)) out.push(.redraw),
        .attach => s.attach(out),
        .toggle_pause => if (s.answering(out)) |item| out.push(.{ .toggle_pause = item.meta }),
        .end => s.end(out),
        .detach => if (s.here != null) out.push(.detach) else s.say("No session is shown here", out),
        .help => {
            s.help_scroll = 0;
            s.overlay = .help;
            out.push(.redraw);
        },
        .close => s.close(out),
        .back, .ctrl_c => unreachable,
    }
}

fn repeats(a: Action) bool {
    return switch (a) {
        .down, .up, .page_down, .page_up => true,
        else => false,
    };
}

fn say(s: *Sessions, msg: []const u8, out: *Effects) void {
    s.msg.set("{s}", .{msg});
    out.push(.redraw);
}

fn attach(s: *Sessions, out: *Effects) void {
    const item = s.selected() orelse return;
    if (s.isHere(item.meta)) {
        s.hide();
        return out.push(.back_to_game);
    }
    if (s.answering(out) == null) return;
    log.info("attach {s}", .{item.meta.id});
    s.hide();
    out.push(.{ .attach = item.meta });
}

fn answering(s: *Sessions, out: *Effects) ?*const client.Listed {
    const item = s.selected() orelse return null;
    s.say(if (item.meta.ending) "That session is ending" else switch (item.state) {
        .info => return item,
        .unresponsive => "That session doesn't answer",
        .busy => "That session has as many clients as it takes",
        .other_protocol => "That session is of another remoo version",
    }, out);
    return null;
}

fn end(s: *Sessions, out: *Effects) void {
    const item = s.selected() orelse return;
    if (item.meta.ending) return s.say("That session is ending already", out);
    if (item.state == .other_protocol) return s.say("That session is of another remoo version", out);
    const shown_by = clientsOf(item);
    s.askEnd(idOf(item.meta), if (s.isHere(item.meta)) shown_by -| 1 else shown_by, out);
}

pub fn clientsOf(item: *const client.Listed) u32 {
    return switch (item.state) {
        .info => |i| i.clients orelse i.viewers,
        else => 0,
    };
}

fn confirmKey(s: *Sessions, c: Confirm, e: keys.Event, out: *Effects) void {
    s.overlay = null;
    out.push(.redraw);
    if (e.key != .named or e.key.named != .enter or e.mods.chord()) return log.info("the session goes on", .{});
    const meta = s.items()[s.indexOf(c.id).?].meta;
    log.info("end {s}", .{meta.id});
    const force = c.others > 0;
    if (s.isHere(meta)) return out.push(.{ .end_here = .{ .force = force } });
    s.msg.set("Ending {f}…", .{Title{ .meta = meta }});
    out.push(.{ .end = .{ .meta = meta, .force = force } });
}

fn helpKey(s: *Sessions, e: keys.Event, out: *Effects) void {
    const a = Keys.actionFor(&help_keys, e) orelse return;
    if (e.kind == .repeat and !repeats(a)) return;
    const old = s.help_scroll;
    switch (a) {
        .down => s.help_scroll +|= 1,
        .up => s.help_scroll -|= 1,
        .page_down => s.help_scroll +|= s.cursor.rows,
        .page_up => s.help_scroll -|= s.cursor.rows,
        .first => s.help_scroll = 0,
        .last => s.help_scroll = std.math.maxInt(usize),
        .back => {
            s.overlay = null;
            return out.push(.redraw);
        },
        else => unreachable,
    }
    if (s.help_scroll != old) out.push(.redraw);
}

fn indexOf(s: *const Sessions, id: Id) ?usize {
    for (s.items(), 0..) |*item, i| if (std.mem.eql(u8, item.meta.id, &id)) return i;
    return null;
}

fn idOf(meta: *const Metadata) Id {
    return meta.id[0..registry.id_len].*;
}

fn dropListing(s: *Sessions) void {
    if (s.listing) |*l| l.deinit();
    s.listing = null;
}

const testing = std.testing;

pub const Fake = struct {
    id: *const Id,
    name: ?[]const u8 = null,
    rom: []const u8 = "/roms/mario.nes",
    ending: bool = false,
    state: union(enum) {
        info: struct { paused: bool = false, covered: bool = false, stopped: ?bool = null, speed: f64 = 1, fps: f64 = 60.1, uptime: f64 = 65, frame: u64 = 0, frame_limit: ?u64 = null, clients: ?u32 = 0, viewers: u32 = 0 },
        unresponsive,
        busy,
        other_protocol,
    } = .{ .info = .{} },
};

pub fn fakeForTest(fakes: []const Fake) !client.Listing {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const metas = try a.alloc(Metadata, fakes.len);
    const all = try a.alloc(client.Listed, fakes.len);
    for (fakes, metas, all) |f, *m, *item| {
        const fake: Metadata = .{ .id = f.id, .name = f.name, .pid = 1, .kind = .run, .ending = f.ending, .protocol = 1, .remoo = "", .rom = f.rom, .core = "", .started = 0, .socket = "" };
        m.* = try fake.dupe(a);
        item.* = .{ .meta = m, .state = switch (f.state) {
            .info => |i| .{ .info = .{
                .id = m.id,
                .name = m.name,
                .pid = 1,
                .kind = .run,
                .detached = true,
                .rom = m.rom,
                .core = "",
                .system = null,
                .frame = i.frame,
                .frame_limit = i.frame_limit,
                .progress = if (i.frame_limit) |n| @as(f64, @floatFromInt(i.frame)) / @as(f64, @floatFromInt(n)) else null,
                .paused = i.paused,
                .covered = i.covered,
                .stopped = i.stopped,
                .speed = .{ .value = .{ .x = i.speed } },
                .fps = i.fps,
                .uptime = i.uptime,
                .viewers = i.viewers,
                .you_attached = false,
                .persist = null,
                .spaces = &.{},
                .transports = &.{},
                .clients = i.clients,
            } },
            .unresponsive => .unresponsive,
            .busy => .busy,
            .other_protocol => .other_protocol,
        } };
    }
    return .{ .entries = .{ .arena = arena, .entries = &.{} }, .arenas = &.{}, .items = all };
}

const Harness = struct {
    s: Sessions = .{ .lead = .space },
    out: Effects = .{},

    fn opened(here: ?*const Id, fakes: []const Fake) !Harness {
        var h: Harness = .{};
        h.s.here = if (here) |id| id.* else null;
        h.s.open(&h.out);
        try h.list(fakes);
        return h;
    }

    fn list(h: *Harness, fakes: []const Fake) !void {
        h.out.clear();
        h.s.setListing(try fakeForTest(fakes), &h.out);
    }

    fn key(h: *Harness, e: keys.Event) []const Effect {
        h.out.clear();
        h.s.handle(.{ .key = e }, &h.out);
        return h.out.slice();
    }

    fn expectSelected(h: *const Harness, id: *const Id) !void {
        try testing.expectEqualStrings(id, h.s.selected().?.meta.id);
    }

    fn expectMessage(h: *const Harness, want: []const u8) !void {
        try testing.expectEqualStrings(want, h.s.message() orelse "");
    }

    fn expectConfirm(h: *const Harness, want: []const u8) !void {
        var buf: [256]u8 = undefined;
        var w: Writer = .fixed(&buf);
        try h.s.writeConfirm(&w);
        try w.writeByte('|');
        try h.s.writeOthers(&w);
        try testing.expectEqualStrings(want, w.buffered());
    }
};

const enter: keys.Event = .named(.enter);

test "it opens on the session shown here; the selection follows its id as others come and go" {
    var h: Harness = try .opened("bbbbbb", &.{ .{ .id = "aaaaaa" }, .{ .id = "bbbbbb" }, .{ .id = "cccccc" } });
    defer h.s.deinit();
    try h.expectSelected("bbbbbb");
    _ = h.key(.char('j'));
    try h.expectSelected("cccccc");
    try h.list(&.{ .{ .id = "cccccc" }, .{ .id = "dddddd" } });
    try h.expectSelected("cccccc");
    try h.list(&.{.{ .id = "dddddd" }});
    try h.expectSelected("dddddd");
    try h.list(&.{});
    try testing.expectEqual(null, h.s.selected());
    for ([_]keys.Event{ .char('j'), .char('G'), .char('a'), .char('p'), .char('x'), enter }) |e| try testing.expectEqual(0, h.key(e).len);
}

test "attach: another session, the one shown here, and those that can't be" {
    var h: Harness = try .opened("aaaaaa", &.{
        .{ .id = "aaaaaa" },
        .{ .id = "bbbbbb" },
        .{ .id = "cccccc", .state = .unresponsive },
        .{ .id = "dddddd", .state = .busy },
        .{ .id = "eeeeee", .state = .other_protocol },
        .{ .id = "ffffff", .ending = true },
    });
    defer h.s.deinit();
    for ([_][]const u8{ "That session doesn't answer", "That session has as many clients as it takes", "That session is of another remoo version", "That session is ending" }, 2..) |want, i| {
        h.s.cursor.sel = i;
        try testing.expect(!Effects.hasTag(h.key(enter), .attach));
        try h.expectMessage(want);
        try testing.expect(h.s.is_open);
    }
    h.s.cursor.sel = 0;
    try testing.expect(Effects.hasTag(h.key(.char('a')), .back_to_game));
    try testing.expect(!h.s.is_open);
    h.s.is_open = true;
    h.s.cursor.sel = 1;
    const fx = h.key(enter);
    try testing.expectEqualStrings("bbbbbb", fx[fx.len - 1].attach.id);
    try testing.expect(!h.s.is_open);
}

test "p pauses or resumes the selected session, shown here or not, and says why when it can't" {
    var h: Harness = try .opened("aaaaaa", &.{
        .{ .id = "aaaaaa", .state = .{ .info = .{ .paused = true, .covered = true, .stopped = false } } },
        .{ .id = "bbbbbb" },
        .{ .id = "cccccc", .state = .unresponsive },
        .{ .id = "dddddd", .ending = true },
    });
    defer h.s.deinit();
    for ([_][]const u8{ "aaaaaa", "bbbbbb" }, 0..) |id, i| {
        h.s.cursor.sel = i;
        const fx = h.key(.char('p'));
        try testing.expectEqualStrings(id, fx[fx.len - 1].toggle_pause.id);
        try testing.expect(h.s.is_open and h.s.overlay == null);
    }
    for ([_][]const u8{ "That session doesn't answer", "That session is ending" }, 2..) |want, i| {
        h.s.cursor.sel = i;
        try testing.expect(!Effects.hasTag(h.key(.char('p')), .toggle_pause));
        try h.expectMessage(want);
    }
    h.out.clear();
    const news = h.s.toggled(.{ .id = "bbbbbb".*, .outcome = .no_answer }, &h.out).?;
    try testing.expectEqual(.warning, news.level);
    try testing.expectEqualStrings("bbbbbb doesn't answer", news.text);
}

test "x asks first, and names those who show it; only Enter ends it" {
    var h: Harness = try .opened("aaaaaa", &.{
        .{ .id = "aaaaaa", .state = .{ .info = .{ .clients = 2, .viewers = 2 } } },
        .{ .id = "bbbbbb", .name = "bot" },
        .{ .id = "cccccc", .state = .{ .info = .{ .clients = 2 } } },
    });
    defer h.s.deinit();
    _ = h.key(.char('x'));
    try h.expectConfirm("End mario (aaaaaa)?|1 other client shows it.");
    try testing.expect(!Effects.hasTag(h.key(.named(.escape)), .end_here));
    try testing.expect(h.s.is_open and h.s.overlay == null);
    _ = h.key(.char('x'));
    try testing.expect(Effects.has(h.key(enter), .{ .end_here = .{ .force = true } }));

    _ = h.key(.char('j'));
    _ = h.key(.char('x'));
    try h.expectConfirm("End mario (bot)?|");
    var fx = h.key(enter);
    try testing.expectEqualStrings("bbbbbb", fx[fx.len - 1].end.meta.id);
    try testing.expect(!fx[fx.len - 1].end.force);
    try h.expectMessage("Ending mario (bot)…");

    _ = h.key(.char('G'));
    _ = h.key(.char('x'));
    try h.expectConfirm("End mario (cccccc)?|2 clients show it.");
    fx = h.key(enter);
    try testing.expect(fx[fx.len - 1].end.force);
}

test "what became of an end: asked again when someone shows it by now; a session that is gone closes the question" {
    var h: Harness = try .opened(null, &.{ .{ .id = "aaaaaa" }, .{ .id = "bbbbbb" } });
    defer h.s.deinit();
    h.out.clear();
    try testing.expectEqual(null, h.s.ended(.{ .id = "aaaaaa".*, .outcome = .{ .in_use = 1 } }, &h.out));
    try h.expectConfirm("End mario (aaaaaa)?|1 client shows it.");
    try h.list(&.{.{ .id = "bbbbbb" }});
    try testing.expectEqual(null, h.s.overlay);
    try h.expectMessage("That session has ended");
    h.out.clear();
    try testing.expectEqual(null, h.s.ended(.{ .id = "aaaaaa".*, .outcome = .{ .in_use = 1 } }, &h.out));
    try testing.expectEqual(null, h.s.overlay);
    const silent = h.s.ended(.{ .id = "bbbbbb".*, .outcome = .no_answer }, &h.out).?;
    try testing.expectEqual(.warning, silent.level);
    try testing.expectEqualStrings("bbbbbb doesn't answer, so it may still be running", silent.text);
    const over = h.s.ended(.{ .id = "bbbbbb".*, .outcome = .ended }, &h.out).?;
    try testing.expectEqual(.info, over.level);
    try testing.expectEqualStrings("Ended mario (bbbbbb)", over.text);
    try h.expectMessage("");
}

test "d detaches only a session shown here; help, the leader, Esc and Ctrl-C" {
    var h: Harness = try .opened(null, &.{.{ .id = "aaaaaa" }});
    defer h.s.deinit();
    try testing.expect(!Effects.hasTag(h.key(.char('d')), .detach));
    try h.expectMessage("No session is shown here");
    h.s.here = "aaaaaa".*;
    try testing.expect(Effects.hasTag(h.key(.char('d')), .detach));
    try testing.expect(h.s.is_open);

    _ = h.key(.char('?'));
    _ = h.key(.char('j'));
    try testing.expectEqual(1, h.s.help_scroll);
    _ = h.key(.named(.escape));
    try testing.expect(h.s.is_open and h.s.overlay == null);
    for ([_]keys.Event{ .named(.escape), .char(' ') }) |e| {
        try testing.expect(Effects.hasTag(h.key(e), .closed));
        try testing.expect(!h.s.is_open);
        h.s.is_open = true;
    }
    const ctrl_c: keys.Event = .{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } };
    _ = h.key(.char('x'));
    const fx = h.key(ctrl_c);
    try testing.expect(fx[0] == .closed and fx[1] == .handoff);
}
