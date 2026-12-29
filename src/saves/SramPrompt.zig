const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Os = std.Target.Os.Tag;
const keys = @import("../term/keys.zig");
const text = @import("../term/text.zig");
const fs_path = @import("../fs/path.zig");
const leader = @import("../ui/leader.zig");
const common = @import("../ui/common.zig");
const keytable = @import("../ui/keytable.zig");
const effects = @import("../ui/effects.zig");
const Listing = @import("../browse/Listing.zig");
const PathPrompt = @import("../browse/PathPrompt.zig");

const log = std.log.scoped(.saves);

const SramPrompt = @This();

pub const Config = struct {
    leader: leader.Key = .space,
    home: ?[]const u8 = null,
    os: Os,
};

pub const Export = struct { path: []const u8, replace: bool };

pub const Effect = union(enum) {
    redraw,
    read_dir: []const u8,
    abandon_read,
    @"export": Export,
    import: []const u8,
    closed,
    handoff: keys.Event,
};

pub const Effects = effects.Effects(Effect, 8);

const Action = enum { type, backspace, delete_word, clear, complete, complete_back, accept, back, ctrl_c };

const Keys = keytable.KeyTable(Action);

const prompt_keys = [_]Keys.Binding{
    .{ .keys = &.{.{ .ctrl = 'c' }}, .label = "close, and quit (twice)", .action = .ctrl_c },
    .{ .keys = &.{.printable}, .label = "type", .action = .type },
    .{ .keys = &.{.{ .named = .backspace }}, .label = "delete a character", .action = .backspace },
    .{ .keys = &.{.{ .ctrl = 'w' }}, .label = "delete a path component", .action = .delete_word },
    .{ .keys = &.{.{ .ctrl = 'u' }}, .label = "clear", .action = .clear },
    .{ .keys = &.{.{ .shift_named = .tab }}, .label = "previous completion", .action = .complete_back },
    .{ .keys = &.{.{ .named = .tab }}, .label = "complete / next completion", .action = .complete },
    .{ .keys = &.{.{ .named = .enter }}, .label = "export / import", .action = .accept },
    .{ .keys = &.{.{ .named = .escape }}, .label = "close", .action = .back },
};

gpa: Allocator,
config: Config,
is_open: bool = false,
mode: common.StateDir = .save,
prompt: PathPrompt = .{},
base: []u8 = &.{},
target: []u8 = &.{},
asks: bool = false,
reading: ?PathPrompt.Request = null,

pub fn init(gpa: Allocator, config: Config) SramPrompt {
    return .{ .gpa = gpa, .config = config };
}

pub fn deinit(x: *SramPrompt) void {
    x.dropReading();
    x.prompt.deinit(x.gpa);
    x.gpa.free(x.base);
    x.gpa.free(x.target);
    x.* = undefined;
}

pub fn open(x: *SramPrompt, mode: common.StateDir, file: []const u8, out: *Effects) Allocator.Error!void {
    const dir = if (fs_path.parent(file, x.config.os)) |p| p.dir else file;
    const base = try x.gpa.dupe(u8, dir);
    x.gpa.free(x.base);
    x.base = base;
    try x.prompt.set(x.gpa, file);
    x.dropReading();
    x.asks = false;
    x.mode = mode;
    x.is_open = true;
    log.info("{s} opened at {f}", .{ x.verb(), text.escaped(file) });
    out.push(.redraw);
}

fn verb(x: *const SramPrompt) []const u8 {
    return switch (x.mode) {
        .save => "SRAM export",
        .load => "SRAM import",
    };
}

pub fn close(x: *SramPrompt, out: *Effects) void {
    x.stopReading(out);
    x.is_open = false;
    x.asks = false;
    log.info("{s} closed", .{x.verb()});
    out.push(.closed);
}

pub fn exists(x: *SramPrompt, out: *Effects) void {
    x.asks = true;
    out.push(.redraw);
}

pub fn failed(x: *SramPrompt, why: []const u8, out: *Effects) Allocator.Error!void {
    try x.prompt.say(x.gpa, "{s}", .{why});
    out.push(.redraw);
}

pub fn writeQuestion(x: *const SramPrompt, w: *Writer, name_cells: usize) Writer.Error!void {
    const name = std.Io.Dir.path.basename(x.target);
    try w.writeAll(switch (x.mode) {
        .save => "Replace ",
        .load => "Import ",
    });
    _ = try text.writeEscaped(w, name, name_cells, .{});
    try w.writeAll(switch (x.mode) {
        .save => "?",
        .load => " and reset the game?",
    });
}

pub fn handle(x: *SramPrompt, input: keys.Input, out: *Effects) Allocator.Error!void {
    const e = switch (input) {
        .focus, .paste => return,
        .key => |e| e,
    };
    if (e.kind == .release or e.isModifierKey()) return;
    const a = Keys.actionFor(&prompt_keys, e);
    if (a == .ctrl_c) {
        if (e.kind != .press) return;
        x.close(out);
        return out.push(.{ .handoff = e });
    }
    const lead = x.config.leader;
    if (leader.matches(lead, e) and (x.asks or !leader.printable(lead))) {
        if (e.kind == .press) x.close(out);
        return;
    }
    if (x.asks) return if (e.kind == .press) x.answer(e, out);
    const action = a orelse return;
    if (e.kind == .repeat) switch (action) {
        .type, .backspace, .delete_word => {},
        else => return,
    };
    switch (action) {
        .type => {
            try x.prompt.typeChar(x.gpa, e.produced().?);
            out.push(.redraw);
        },
        .backspace => x.edit(.backspace, out),
        .delete_word => x.edit(.delete_word, out),
        .clear => x.edit(.clear, out),
        .complete => try x.complete(.forward, out),
        .complete_back => try x.complete(.back, out),
        .accept => try x.accept(out),
        .back => if (x.reading != null) x.stopReading(out) else x.close(out),
        .ctrl_c => unreachable,
    }
}

fn edit(x: *SramPrompt, e: PathPrompt.Edit, out: *Effects) void {
    if (x.prompt.apply(x.gpa, e, x.config.os)) out.push(.redraw);
}

fn accept(x: *SramPrompt, out: *Effects) Allocator.Error!void {
    const typed = x.prompt.text.items;
    if (typed.len == 0) return x.failed("type a file name", out);
    if (fs_path.isSeparator(typed[typed.len - 1], x.config.os)) return x.failed("that is a directory: add a file name", out);
    const target = try fs_path.expandHome(x.gpa, typed, x.config.home, x.config.os);
    defer x.gpa.free(target);
    const full = try fs_path.join(x.gpa, x.base, target, x.config.os);
    x.gpa.free(x.target);
    x.target = full;
    x.stopReading(out);
    x.prompt.edited(x.gpa);
    out.push(.redraw);
    switch (x.mode) {
        .save => out.push(.{ .@"export" = .{ .path = full, .replace = false } }),
        .load => x.asks = true,
    }
}

fn answer(x: *SramPrompt, e: keys.Event, out: *Effects) void {
    x.asks = false;
    out.push(.redraw);
    if (e.key != .named or e.key.named != .enter or e.mods.chord()) return log.info("{s} cancelled", .{x.verb()});
    out.push(switch (x.mode) {
        .save => .{ .@"export" = .{ .path = x.target, .replace = true } },
        .load => .{ .import = x.target },
    });
}

fn complete(x: *SramPrompt, dir: @import("../browse/pathinput.zig").Cycle.Direction, out: *Effects) Allocator.Error!void {
    out.push(.redraw);
    if (try x.prompt.step(x.gpa, dir)) return;
    x.prompt.edited(x.gpa);
    const req = try x.prompt.request(x.gpa, x.base, x.config.home, x.config.os);
    x.stopReading(out);
    x.reading = req;
    out.push(.{ .read_dir = req.dir });
}

pub fn listingReady(x: *SramPrompt, listing: *const Listing, out: *Effects) Allocator.Error!void {
    const req = x.reading orelse return;
    defer x.dropReading();
    out.push(.redraw);
    if (!std.mem.eql(u8, x.prompt.text.items, req.text)) return;
    try x.prompt.complete(x.gpa, req.text, req.prefix_len, listing, x.config.os);
}

pub fn readFailed(x: *SramPrompt, why: []const u8, out: *Effects) Allocator.Error!void {
    x.dropReading();
    try x.failed(why, out);
}

fn stopReading(x: *SramPrompt, out: *Effects) void {
    if (x.reading == null) return;
    x.dropReading();
    out.push(.abandon_read);
    out.push(.redraw);
}

fn dropReading(x: *SramPrompt) void {
    if (x.reading) |r| r.free(x.gpa);
    x.reading = null;
}

const testing = std.testing;

const Harness = struct {
    x: SramPrompt,
    out: Effects = .{},

    fn init(mode: common.StateDir, file: []const u8) !Harness {
        var h: Harness = .{ .x = .init(testing.allocator, .{ .home = "/home/u", .os = .linux }) };
        try h.x.open(mode, file, &h.out);
        return h;
    }

    fn press(h: *Harness, e: keys.Event) !void {
        h.out.clear();
        try h.x.handle(.{ .key = e }, &h.out);
    }

    fn typed(h: *Harness, s: []const u8) !void {
        for (s) |c| try h.press(.char(c));
    }

    fn retype(h: *Harness, s: []const u8) !void {
        try h.press(.{ .key = .{ .char = 'u' }, .mods = .{ .ctrl = true } });
        try h.typed(s);
    }

    fn sent(h: *const Harness) ?Effect {
        for (h.out.slice()) |e| switch (e) {
            .@"export", .import => return e,
            else => {},
        };
        return null;
    }

    fn expectExport(h: *const Harness, path: []const u8, replace: bool) !void {
        const e = h.sent().?.@"export";
        try testing.expectEqualStrings(path, e.path);
        try testing.expectEqual(replace, e.replace);
    }
};

test "export: the normal file at once, another after asking when it exists; paths are relative to the normal one" {
    var h: Harness = try .init(.save, "/s/saves/snes/Zelda.srm");
    defer h.x.deinit();
    try testing.expectEqualStrings("/s/saves/snes/Zelda.srm", h.x.prompt.text.items);
    try h.press(.named(.enter));
    try h.expectExport("/s/saves/snes/Zelda.srm", false);

    try h.retype("back up");
    try h.press(.named(.enter));
    try h.expectExport("/s/saves/snes/back up", false);
    h.x.exists(&h.out);
    var buf: [64]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try h.x.writeQuestion(&w, 40);
    try testing.expectEqualStrings("Replace back up?", w.buffered());
    try h.press(.named(.escape));
    try testing.expect(h.sent() == null and h.x.is_open and !h.x.asks);
    try testing.expectEqualStrings("back up", h.x.prompt.text.items);

    try h.press(.named(.enter));
    h.x.exists(&h.out);
    try h.press(.named(.enter));
    try h.expectExport("/s/saves/snes/back up", true);

    try h.retype("~/../x.srm");
    try h.press(.named(.enter));
    try h.expectExport("/home/x.srm", false);
}

test "import asks first; only Enter goes on, and a failure is told until the next edit" {
    var h: Harness = try .init(.load, "/s/a.srm");
    defer h.x.deinit();
    try h.press(.named(.enter));
    try testing.expect(h.sent() == null and h.x.asks);
    try h.press(.char('y'));
    try testing.expect(h.sent() == null and !h.x.asks and h.x.is_open);
    try h.press(.named(.enter));
    try h.press(.named(.enter));
    try testing.expectEqualStrings("/s/a.srm", h.sent().?.import);
    try h.x.failed("there is no such file", &h.out);
    try testing.expectEqualStrings("there is no such file", h.x.prompt.msg.?);
    try h.press(.named(.backspace));
    try testing.expectEqual(null, h.x.prompt.msg);
}

test "no name and a directory are refused; Esc, a leader that isn't text and Ctrl-C close it" {
    var h: Harness = try .init(.save, "/s/a.srm");
    defer h.x.deinit();
    for ([_][]const u8{ "", "/s/" }) |t| {
        try h.retype(t);
        try h.press(.named(.enter));
        try testing.expect(h.sent() == null and h.x.prompt.msg != null);
    }
    try h.typed(" ");
    try testing.expectEqualStrings("/s/ ", h.x.prompt.text.items);
    try h.press(.named(.escape));
    try testing.expect(!h.x.is_open and h.out.slice()[0] == .closed);

    h.x.config.leader = .{ .function = 1 };
    try h.x.open(.save, "/s/a.srm", &h.out);
    try h.press(.named(.f1));
    try testing.expect(!h.x.is_open);

    try h.x.open(.save, "/s/a.srm", &h.out);
    try h.press(.{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } });
    try testing.expect(!h.x.is_open and h.out.slice()[0] == .closed and h.out.slice()[1] == .handoff);
}

test "Tab reads the directory and completes any file; Esc stops a read before it closes the prompt" {
    var t: Listing.TestTree = try .init();
    defer t.deinit();
    try t.files(&.{ "game.srm", "game.old", "other" });
    var listing = try t.read(.{ .include_hidden = true, .all_files = true });
    defer listing.deinit();
    var h: Harness = try .init(.load, "/s/a.srm");
    defer h.x.deinit();

    try h.retype("sub/ga");
    try h.press(.named(.tab));
    try testing.expectEqualStrings("/s/sub", h.out.slice()[h.out.len - 1].read_dir);
    try h.x.listingReady(&listing, &h.out);
    try testing.expectEqualStrings("sub/game.", h.x.prompt.text.items);
    try testing.expectEqual(2, h.x.prompt.candidates().?.items.len);
    try h.press(.named(.tab));
    try testing.expectEqualStrings("sub/game.old", h.x.prompt.text.items);

    try h.retype("o");
    try h.press(.named(.tab));
    try h.press(.named(.escape));
    try testing.expect(h.x.is_open and h.x.reading == null and h.out.slice()[0] == .abandon_read);
    try h.press(.named(.tab));
    try h.typed("t");
    try h.x.listingReady(&listing, &h.out);
    try testing.expectEqualStrings("ot", h.x.prompt.text.items);
    try h.press(.named(.tab));
    try h.x.readFailed("no such directory", &h.out);
    try testing.expect(h.x.reading == null);
    try testing.expectEqualStrings("no such directory", h.x.prompt.msg.?);
}
