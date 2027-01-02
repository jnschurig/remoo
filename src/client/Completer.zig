const std = @import("std");
const Allocator = std.mem.Allocator;
const Os = std.Target.Os.Tag;
const cli = @import("../cli.zig");
const time = @import("../time.zig");
const Listing = @import("../browse/Listing.zig");
const Reader = @import("../browse/Reader.zig");
const pathinput = @import("../browse/pathinput.zig");
const command = @import("../control/command.zig");
const registry = @import("../control/registry.zig");
const words = @import("../control/words.zig");
const map = @import("../controls/map.zig");
const fs_path = @import("../fs/path.zig");
const reason = @import("../fs/reason.zig");
const Filter = @import("../render/scale.zig").Filter;
const Palette = @import("Palette.zig");
const Runner = @import("Runner.zig");

const Completer = @This();

const default_patience_ns: i96 = 400 * std.time.ns_per_ms;
const no_matches_text = "no matches";
const nothing: Runner.Found = .{};

const Source = enum { command, option, session, slot, @"resume", state, space, button, speed, scale, filter };

const Spot = struct {
    word: words.Word,
    lead: usize = 0,
    name: ?Palette.Name = null,
    session: ?[]const u8 = null,
    given: []const words.Word = &.{},
    from: From = .{ .listed = .empty },

    const From = union(enum) {
        listed: std.EnumSet(Source),
        file: Listing.Options,
    };

    fn typed(s: *const Spot) []const u8 {
        return s.word.value[s.lead..];
    }

    fn wants(s: *const Spot, source: Source) bool {
        return s.from == .listed and s.from.listed.contains(source);
    }

    fn isGiven(s: *const Spot, option: []const u8) bool {
        for (s.given) |g| {
            const rest = std.mem.cutPrefix(u8, g.value, option) orelse continue;
            if (rest.len == 0 or rest[0] == '=') return true;
        }
        return false;
    }
};

const any_file: Spot.From = .{ .file = .{ .include_hidden = true, .all_files = true } };
const rom_file: Spot.From = .{ .file = .{ .include_hidden = true } };

fn listed(sources: []const Source) Spot.From {
    return .{ .listed = .initMany(sources) };
}

fn fromArg(arg: command.Arg) Spot.From {
    return switch (arg) {
        .number, .hex => listed(&.{}),
        .speed => listed(&.{.speed}),
        .button => listed(&.{.button}),
        .state => listed(&.{ .slot, .state }),
        .state_or_resume => listed(&.{ .slot, .@"resume", .state }),
        .space => listed(&.{.space}),
        .file => any_file,
        .scale => listed(&.{.scale}),
        .filter => listed(&.{.filter}),
    };
}

fn isOwn(name: Palette.Name, which: Palette.Own) bool {
    return name == .own and name.own == which;
}

fn takesValue(name: Palette.Name, option: []const u8) bool {
    if (isOwn(name, .spawn)) {
        for (cli.spawn_options) |o| if (std.mem.eql(u8, o.name, option)) return o.valued;
        return false;
    }
    for (name.about().options) |o| if (std.mem.eql(u8, o.name, option)) return o.value != null;
    return false;
}

fn fromOption(name: Palette.Name, option: []const u8) Spot.From {
    if (isOwn(name, .spawn)) {
        if (std.mem.eql(u8, option, "--rom")) return rom_file;
        if (std.mem.eql(u8, option, "--core")) return any_file;
    }
    for (name.about().options) |o| if (std.mem.eql(u8, o.name, option)) {
        if (o.value) |v| return fromArg(v);
    };
    return listed(&.{});
}

fn find(arena: Allocator, line: []const u8, os: Os) Allocator.Error!Spot {
    const all = (try words.split(arena, line, null, os)).words;
    const touching = all.len > 0 and all[all.len - 1].end == line.len;
    const before = if (touching) all[0 .. all.len - 1] else all;
    var s: Spot = .{ .word = if (touching)
        all[all.len - 1]
    else
        .{ .value = "", .start = line.len, .end = line.len, .home = false, .at = false } };
    const typed = s.word.value;
    if (before.len == 0) {
        s.from = listed(&.{.command});
        return s;
    }
    const name = Palette.Name.find(before[0].value) orelse return s;
    const about = name.about();
    if (!about.in_palette) return s;
    s.name = name;

    var args = before[1..];
    const session_fits = args.len == 0 and (name == .control or name.own == .attach);
    if (session_fits and s.word.at) {
        s.from = listed(&.{.session});
        return s;
    }
    if (name == .control and args.len > 0 and args[0].at) {
        s.session = args[0].value[1..];
        args = args[1..];
    }
    s.given = args;

    var positional: usize = 0;
    var option: ?[]const u8 = null;
    for (args) |a| {
        if (option != null) {
            option = null;
        } else if (a.value.len > 1 and a.value[0] == '-') {
            if (takesValue(name, a.value)) option = a.value;
        } else positional += 1;
    }
    if (option) |o| {
        s.from = fromOption(name, o);
        return s;
    }
    const kinds = about.args;
    const slower = std.mem.eql(u8, typed, "-") and positional < kinds.len and kinds[positional] == .speed;
    if (typed.len > 0 and typed[0] == '-' and !slower) {
        if (std.mem.findScalar(u8, typed, '=')) |eq| {
            s.lead = eq + 1;
            s.from = fromOption(name, typed[0..eq]);
        } else s.from = listed(&.{.option});
        return s;
    }
    if (positional < kinds.len or (about.repeats and kinds.len > 0)) s.from = fromArg(kinds[positional % kinds.len]);
    if (s.wants(.button)) s.lead = if (std.mem.findScalarLast(u8, typed, ',')) |at| at + 1 else 0;
    if (typed.len == 0 and s.from == .listed and s.from.listed.count() == 0) {
        s.from.listed.insert(.option);
        if (session_fits) s.from.listed.insert(.session);
    }
    return s;
}

const Match = struct {
    value: []const u8,
    name: []const u8,
    note: []const u8 = "",
    ends: enum { word, session, dir } = .word,

    fn byValue(_: void, a: Match, b: Match) bool {
        return std.mem.lessThan(u8, a.value, b.value);
    }
};

const Matches = struct {
    arena: Allocator,
    spot: *const Spot,
    all: std.ArrayList(Match) = .empty,

    fn add(m: *Matches, value: []const u8, note: []const u8) Allocator.Error!void {
        if (!std.mem.startsWith(u8, value, m.spot.typed())) return;
        try m.all.append(m.arena, .{ .value = value, .name = value, .note = note });
    }

    fn addOptions(m: *Matches, name: Palette.Name) Allocator.Error!void {
        if (isOwn(name, .spawn)) {
            for (cli.spawn_options) |o| try m.add(o.name, if (o.valued) "<value>" else "");
            return;
        }
        for (name.about().options) |o| {
            if (m.spot.isGiven(o.name)) continue;
            try m.add(o.name, if (o.value) |v| try m.arena.print("<{t}>", .{v}) else "");
        }
    }

    fn addSessions(m: *Matches, all: []const registry.Entry, shown: ?[]const u8) Allocator.Error!void {
        for ([_]bool{ true, false }) |first| for (all) |*e| {
            const is_shown = shown != null and std.mem.eql(u8, shown.?, &e.id);
            if (is_shown != first or e.meta.ending) continue;
            const typed = m.spot.typed();
            const value = value: {
                if (e.meta.name) |n| if (!isId(all, n)) {
                    const named = try m.arena.print("@{s}", .{n});
                    if (std.mem.startsWith(u8, named, typed)) break :value named;
                };
                const id = try m.arena.print("@{s}", .{e.id});
                if (std.mem.startsWith(u8, id, typed)) break :value id;
                continue;
            };
            try m.all.append(m.arena, .{
                .value = value,
                .name = try m.arena.print("@{s}", .{e.meta.name orelse &e.id}),
                .note = try m.arena.print("{s}  {s}{s}", .{ e.id, std.Io.Dir.path.basename(e.meta.rom), if (is_shown) "  (shown)" else "" }),
                .ends = .session,
            });
        };
    }

    fn isId(all: []const registry.Entry, name: []const u8) bool {
        for (all) |*e| if (std.mem.eql(u8, &e.id, name)) return true;
        return false;
    }
};

const Asked = struct {
    look: Runner.Look,
    ticket: Runner.Ticket,
    until: i96,
    result: ?Runner.Result = null,
};

pub const How = enum { complete, highlight };

const Pending = struct {
    typed: []u8,
    how: How,
    dir: Palette.Direction,
    reads: bool = false,
};

runner: Runner,
reader: Reader,
home: ?[]const u8,
os: Os,
patience_ns: i96 = default_patience_ns,
prompt: u32 = 0,
version: u64 = 0,
asked: std.ArrayList(Asked) = .empty,
pending: ?Pending = null,

pub fn init(runner: Runner, home: ?[]const u8, os: Os) Completer {
    return .{ .runner = runner, .reader = .init(runner.io, runner.thread_safe_gpa), .home = home, .os = os };
}

pub fn deinit(c: *Completer) void {
    c.forget();
    c.asked.deinit(c.runner.thread_safe_gpa);
    c.reader.deinit();
    c.runner.deinit();
    c.* = undefined;
}

fn forget(c: *Completer) void {
    c.drop();
    for (c.asked.items) |*q| {
        if (q.result) |*r| r.deinit() else c.runner.forget(q.ticket);
    }
    c.asked.clearRetainingCapacity();
}

pub fn drop(c: *Completer) void {
    const w = c.pending orelse return;
    if (w.reads) c.reader.abandon();
    c.runner.thread_safe_gpa.free(w.typed);
    c.pending = null;
}

pub fn isBehind(c: *const Completer, p: *const Palette) bool {
    return p.is_open and p.version != c.version;
}

pub fn follow(c: *Completer, p: *Palette, shown: ?[]const u8, now: i96) Allocator.Error!void {
    if (!p.is_open or p.prompt != c.prompt) c.forget();
    c.prompt = p.prompt;
    if (!p.is_open) return;
    if (c.pending) |w| if (p.running or !std.mem.eql(u8, w.typed, p.typed.items)) c.drop();
    if (p.version == c.version) return;
    try c.list(p, shown, now);
}

fn list(c: *Completer, p: *Palette, shown: ?[]const u8, now: i96) Allocator.Error!void {
    c.version = p.version;
    if (p.running or p.said != null or p.offers != null) return;
    var arena: std.heap.ArenaAllocator = .init(p.gpa);
    var kept = false;
    defer if (!kept) arena.deinit();
    const spot = try find(arena.allocator(), p.typed.items, c.os);
    if (!spot.word.at or !spot.wants(.session)) return;
    const all = try c.gather(arena.allocator(), &spot, shown, now) orelse return;
    if (all.len == 0) return;
    const offers = try c.offersOf(&arena, p, &spot, all, false);
    kept = true;
    p.offer(offers);
    c.version = p.version;
}

pub fn complete(c: *Completer, p: *Palette, shown: ?[]const u8, how: How, dir: Palette.Direction, now: i96) Allocator.Error!void {
    if (p.offers) |*o| {
        const chosen = how == .complete and o.items.len == 1 and o.current != null;
        if (chosen) p.dropOffers() else if (o.from_tab or o.current != null or how == .highlight) return p.step(dir);
    }
    c.drop();
    c.pending = .{ .typed = try c.runner.thread_safe_gpa.dupe(u8, p.typed.items), .how = how, .dir = dir };
    try c.proceed(p, shown, now);
}

fn proceed(c: *Completer, p: *Palette, shown: ?[]const u8, now: i96) Allocator.Error!void {
    var arena: std.heap.ArenaAllocator = .init(p.gpa);
    var kept = false;
    defer if (!kept) arena.deinit();
    const a = arena.allocator();
    const spot = try find(a, p.typed.items, c.os);
    const all = switch (spot.from) {
        .listed => try c.gather(a, &spot, shown, now),
        .file => |opts| try c.files(a, p, &spot, opts),
    } orelse return;
    const how = c.pending.?.how;
    const dir = c.pending.?.dir;
    c.drop();
    if (all.len == 0) return p.say(no_matches_text, .{});
    if (how == .highlight) {
        const offers = try c.offersOf(&arena, p, &spot, all, true);
        kept = true;
        p.offer(offers);
        return p.step(dir);
    }
    if (all.len == 1) {
        const word = try c.written(a, &spot, all[0].value, all[0].ends);
        const space = if (all[0].ends == .dir) "" else " ";
        return p.show(try a.print("{s}{s}{s}", .{ p.typed.items[0..spot.word.start], word, space }));
    }
    const was_listed = p.offers != null or (spot.wants(.command) and p.said == null);
    const os: Os = if (spot.from == .file) c.os else .linux;
    const common = all[0].value[0..pathinput.commonPrefixLen(Match, "value", all, os)];
    const longer = if (common.len > spot.typed().len)
        try std.mem.concat(a, u8, &.{ p.typed.items[0..spot.word.start], try c.written(a, &spot, common, all[0].ends) })
    else
        null;
    const offers = try c.offersOf(&arena, p, &spot, all, true);
    if (longer) |typed| try p.show(typed);
    kept = true;
    p.offer(offers);
    if (longer == null and was_listed) try p.step(dir);
}

fn written(c: *const Completer, arena: Allocator, spot: *const Spot, value: []const u8, ends: @FieldType(Match, "ends")) Allocator.Error![]const u8 {
    if (ends == .session) return value;
    const whole = try std.mem.concat(arena, u8, &.{ spot.word.value[0..spot.lead], value });
    return words.quote(arena, whole, spot.word.home, c.os);
}

fn offersOf(c: *const Completer, arena: *std.heap.ArenaAllocator, p: *const Palette, spot: *const Spot, all: []const Match, from_tab: bool) Allocator.Error!Palette.Offers {
    const a = arena.allocator();
    const items = try a.alloc(Palette.Offers.Item, all.len);
    for (items, all) |*i, m| i.* = .{ .word = try c.written(a, spot, m.value, m.ends), .name = m.name, .note = m.note };
    const head = try a.dupe(u8, p.typed.items[0..spot.word.start]);
    const width = if (spot.wants(.command)) Palette.name_width else 0;
    return .{ .arena = arena.*, .head = head, .items = items, .from_tab = from_tab, .width = width };
}

fn gather(c: *Completer, arena: Allocator, spot: *const Spot, shown: ?[]const u8, now: i96) Allocator.Error!?[]const Match {
    var m: Matches = .{ .arena = arena, .spot = spot };
    const session = spot.session orelse shown;
    var sources = spot.from.listed.iterator();
    while (sources.next()) |source| switch (source) {
        .command => for (Palette.names) |n| try m.add(n.string(), n.about().text),
        .option => try m.addOptions(spot.name.?),
        .session => {
            const found = try c.ask(.sessions, now) orelse return null;
            try m.addSessions(found.sessions, shown);
        },
        .slot => for ([_][]const u8{ "1", "2", "3", "4", "5", "6", "7", "8", "9", "quick" }) |s| try m.add(s, ""),
        .@"resume" => try m.add("resume", ""),
        .state => if (session) |s| {
            const found = try c.ask(.{ .states = s }, now) orelse return null;
            const from = m.all.items.len;
            for (found.states) |n| try m.add(n.name, "");
            std.mem.sortUnstable(Match, m.all.items[from..], {}, Match.byValue);
        },
        .space => if (session) |s| {
            const found = try c.ask(.{ .spaces = s }, now) orelse return null;
            for (found.spaces) |n| try m.add(n.space, try arena.print("{d} bytes{s}", .{ n.size, if (n.read_only orelse false) ", read-only" else "" }));
        },
        .button => {
            for (@typeInfo(map.Button).@"enum".field_names) |b| try m.add(b, "");
            if (spot.lead == 0) try m.add("none", "");
        },
        .speed => {
            try m.add("max", "");
            try m.add("+", "faster");
            try m.add("-", "slower");
        },
        .scale => {
            try m.add("fill", "as large as the window allows");
            try m.add("auto", "the largest whole number that fits");
            for ([_][]const u8{ "1x", "2x", "3x", "4x", "5x", "6x", "7x", "8x", "9x" }) |s| try m.add(s, "");
        },
        .filter => for (@typeInfo(Filter).@"enum".field_names) |f| try m.add(f, ""),
    };
    return m.all.items;
}

fn ask(c: *Completer, look: Runner.Look, now: i96) Allocator.Error!?*const Runner.Found {
    for (c.asked.items) |*q| if (q.look.eql(look)) {
        if (q.result) |*r| return &r.found;
        return if (now >= q.until) &nothing else null;
    };
    try c.asked.ensureUnusedCapacity(c.runner.thread_safe_gpa, 1);
    var arena = c.runner.newArena();
    errdefer arena.deinit();
    const own = try look.dupe(arena.allocator());
    const ticket = try c.runner.start(&arena, .{ .look = own }, now);
    c.asked.appendAssumeCapacity(.{ .look = own, .ticket = ticket, .until = now + c.patience_ns });
    return null;
}

fn files(c: *Completer, arena: Allocator, p: *Palette, spot: *const Spot, opts: Listing.Options) Allocator.Error!?[]const Match {
    const typed = spot.typed();
    const at_home = spot.word.home;
    if (at_home and typed.len == 1) {
        const home = try arena.print("~{c}", .{fs_path.separator(c.os)});
        return try arena.dupe(Match, &.{.{ .value = home, .name = home, .ends = .dir }});
    }
    const cwd = std.process.currentPathAlloc(c.runner.io, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return c.unread(p, ".", reason.of(err)),
    };
    const at = try pathinput.completionDir(arena, typed, cwd, if (at_home) c.home else null, c.os);
    if (!c.pending.?.reads) {
        const started = c.reader.start(at.dir, opts) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return c.unread(p, at.dir, reason.of(err)),
        };
        if (started == .busy) return c.unread(p, at.dir, "other directories are still being read");
        c.pending.?.reads = true;
    }
    var listing = switch (c.reader.poll()) {
        .idle, .reading => return null,
        .failed => |err| return c.unread(p, at.dir, Listing.reason(err)),
        .done => |l| l,
    };
    defer listing.deinit();
    const found = try pathinput.complete(arena, typed, at.prefix, &listing, c.os);
    const all = try arena.alloc(Match, found.candidates.len);
    for (all, found.candidates, 0..) |*m, n, i| {
        const value = try found.candidateText(arena, i);
        m.* = .{ .value = value, .name = value[found.head.len..], .ends = if (n.is_dir) .dir else .word };
    }
    return all;
}

fn unread(c: *Completer, p: *Palette, dir: []const u8, why: []const u8) Allocator.Error!?[]const Match {
    c.drop();
    try p.say("Unreadable: {s} ({s})", .{ dir, why });
    return null;
}

pub fn tick(c: *Completer, p: *Palette, shown: ?[]const u8, now: i96) Allocator.Error!bool {
    const before = p.version;
    try c.follow(p, shown, now);
    var news = false;
    while (c.runner.take()) |result| {
        const asked = for (c.asked.items) |*q| {
            if (q.ticket == result.ticket) break q;
        } else unreachable;
        asked.result = result;
        news = true;
    }
    if (!p.is_open) return false;
    if (c.pending != null) try c.proceed(p, shown, now) else if (news) try c.list(p, shown, now);
    return p.version != before;
}

pub fn nextDeadline(c: *const Completer, now: i96) ?i96 {
    var at = c.runner.nextDeadline(now);
    const w = c.pending orelse return at;
    if (w.reads) at = time.earliest(at, now + Runner.poll_ns);
    for (c.asked.items) |q| if (q.result == null) {
        at = time.earliest(at, @max(q.until, now));
    };
    return at;
}

const testing = std.testing;
const native = @import("builtin").os.tag;
const wait = @import("../testing/wait.zig");
const client = @import("../control/client.zig");
const rundir = @import("../control/rundir.zig");
const Instances = @import("../testing/Instances.zig");
const rom = @import("test_options").testcore_rom;

const Rig = struct {
    p: Palette,
    c: Completer,
    shown: ?[]const u8 = null,

    fn init(env: @import("../fs/dirs.zig").Env, os: Os) Rig {
        var r: Rig = .{
            .p = .init(testing.allocator, .{ .os = os, .home = "/home/u" }),
            .c = .init(.init(testing.allocator, testing.io, env), "/home/u", os),
        };
        r.c.patience_ns = std.math.maxInt(i64);
        r.p.open();
        return r;
    }

    fn deinit(r: *Rig) void {
        r.c.deinit();
        r.p.deinit();
    }

    fn typed(r: *Rig, line: []const u8) !void {
        try r.p.show(line);
        try r.c.follow(&r.p, r.shown, 0);
    }

    fn tab(r: *Rig, dir: Palette.Direction) !void {
        return r.press(.complete, dir);
    }

    fn press(r: *Rig, how: How, dir: Palette.Direction) !void {
        try r.c.complete(&r.p, r.shown, how, dir, 0);
        const d: wait.Deadline = .start(testing.io, "the completion");
        while (r.c.pending != null) : (try d.tick()) _ = try r.c.tick(&r.p, r.shown, 0);
        try r.c.follow(&r.p, r.shown, 0);
    }

    fn answered(r: *Rig) !void {
        const d: wait.Deadline = .start(testing.io, "every answer");
        while (r.c.runner.nextDeadline(0) != null) : (try d.tick()) _ = try r.c.tick(&r.p, r.shown, 0);
    }

    fn expectLine(r: *const Rig, want: []const u8) !void {
        try testing.expectEqualStrings(want, r.p.typed.items);
    }

    fn expectTab(r: *Rig, line: []const u8, want: []const u8, offered: []const []const u8) !void {
        errdefer std.debug.print("Tab after '{s}': '{s}'\n", .{ line, r.p.typed.items });
        try r.typed(line);
        try r.tab(.forward);
        try r.expectLine(want);
        try r.expectOffered(offered);
    }

    fn expectOffered(r: *const Rig, want: []const []const u8) !void {
        const got = if (r.p.offers) |*o| o.items else &.{};
        errdefer for (got) |g| std.debug.print("offered: {s}\n", .{g.name});
        try testing.expectEqual(want.len, got.len);
        for (want, got) |w, g| try testing.expectEqualStrings(w, g.name);
    }
};

fn expectSpot(line: []const u8, value: []const u8, lead: usize, session: ?[]const u8, sources: []const Source) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    errdefer std.debug.print("in '{s}'\n", .{line});
    const s = try find(arena.allocator(), line, .linux);
    try testing.expectEqualStrings(value, s.word.value);
    try testing.expectEqual(lead, s.lead);
    try testing.expectEqualDeep(session, s.session);
    try testing.expectEqual(listed(sources), s.from);
}

fn expectFileSpot(line: []const u8, typed: []const u8, all_files: bool) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    errdefer std.debug.print("in '{s}'\n", .{line});
    const s = try find(arena.allocator(), line, .linux);
    try testing.expectEqualStrings(typed, s.typed());
    try testing.expectEqual(all_files, s.from.file.all_files);
}

test "what the word being typed can be" {
    try expectSpot("", "", 0, null, &.{.command});
    try expectSpot("  sa", "sa", 0, null, &.{.command});
    try expectSpot("nope ", "", 0, null, &.{});
    try expectSpot("raw ", "", 0, null, &.{});
    try expectSpot("pause ", "", 0, null, &.{ .option, .session });
    try expectSpot("pause @", "@", 0, null, &.{.session});
    try expectSpot("attach @b", "@b", 0, null, &.{.session});
    try expectSpot("attach ", "", 0, null, &.{ .option, .session });
    try expectSpot("ls @", "@", 0, null, &.{});
    try expectSpot("kill @bot ", "", 0, "bot", &.{.option});
    try expectSpot("kill @bot --f", "--f", 0, "bot", &.{.option});
    try expectSpot("save-state ", "", 0, null, &.{ .slot, .state });
    try expectSpot("save-state @bot 'the b", "the b", 0, "bot", &.{ .slot, .state });
    try expectSpot("save-state @bot @", "@", 0, "bot", &.{ .slot, .state });
    try expectSpot("load-state r", "r", 0, null, &.{ .slot, .@"resume", .state });
    try expectSpot("delete-state r", "r", 0, null, &.{ .slot, .state });
    try expectSpot("save-state a b", "b", 0, null, &.{});
    try expectSpot("read-ram s", "s", 0, null, &.{.space});
    try expectSpot("read-ram save_ram 1", "1", 0, null, &.{});
    try expectSpot("speed ", "", 0, null, &.{.speed});
    try expectSpot("input a b", "b", 0, null, &.{.button});
    try expectSpot("input a,st", "a,st", 2, null, &.{.button});
    try expectSpot("input --port ", "", 0, null, &.{});
    try expectSpot("input --port 1 ", "", 0, null, &.{.button});
    try expectSpot("input --port=1 s", "s", 0, null, &.{.button});
    try expectSpot("scale ", "", 0, null, &.{.scale});
    try expectSpot("scale 2x ", "", 0, null, &.{.option});
    try expectSpot("filter s", "s", 0, null, &.{.filter});
    try expectSpot("spawn --r", "--r", 0, null, &.{.option});
    try expectSpot("spawn --name ", "", 0, null, &.{});
    try expectSpot("spawn --playable ", "", 0, null, &.{.option});
    try expectFileSpot("export-sram ", "", true);
    try expectFileSpot("import-sram @bot ~/a", "~/a", true);
    try expectFileSpot("grab-frame --out a\\ b", "a b", true);
    try expectFileSpot("grab-frame --inline --out=x/y", "x/y", true);
    try expectFileSpot("spawn --rom g", "g", false);
    try expectFileSpot("spawn --playable --core ", "", true);
}

test "Tab completes to the common start, then goes through the matches; a single one is finished" {
    var r: Rig = .init(.{}, .linux);
    defer r.deinit();
    try r.expectTab("pa", "pause ", &.{});
    try r.expectTab("  exp", "  export-sram ", &.{});
    try r.expectTab("nope", "nope", &.{});
    try testing.expectEqualStrings(no_matches_text, r.p.said.?);

    try r.expectTab("re", "resume", &.{ "resume", "reset", "read-ram" });
    try testing.expectEqual(0, r.p.offers.?.current.?);
    for ([_][]const u8{ "reset", "read-ram", "resume" }) |want| {
        try r.tab(.forward);
        try r.expectLine(want);
    }
    for ([_][]const u8{ "read-ram", "reset" }) |want| {
        try r.tab(.back);
        try r.expectLine(want);
    }
    try r.typed("sav");
    try testing.expectEqual(null, r.p.offers);

    try r.expectTab("ex", "export-sram ", &.{});
    try r.expectTab("speed ", "speed ", &.{ "max", "+", "-" });
    try r.tab(.back);
    try r.expectLine("speed -");
    try r.expectTab("speed -", "speed - ", &.{});
    try r.expectTab("speed @bot -", "speed @bot - ", &.{});
    try r.expectTab("input a,sta", "input a,start ", &.{});
    try r.expectTab("input a no", "input a none ", &.{});
    try r.expectTab("input a,no", "input a,no", &.{});
    try r.expectTab("kill --f", "kill --force ", &.{});
    try r.expectTab("kill --force --f", "kill --force --f", &.{});
    try r.expectTab("grab-frame ", "grab-frame --", &.{ "--out", "--inline" });
    try r.expectTab("spawn --pl", "spawn --playable ", &.{});
    try r.expectTab("spawn --saves.d", "spawn --saves.dir ", &.{});
    try r.expectTab("load-state re", "load-state resume ", &.{});
    try r.expectTab("save-state re", "save-state re", &.{});
    try r.expectTab("save-state q", "save-state quick ", &.{});
    try r.expectTab("export-sram ~", "export-sram ~/", &.{});
}

test "the arrows highlight a match at once, without completing the common start, and Tab goes on from it" {
    var r: Rig = .init(.{}, .linux);
    defer r.deinit();
    try r.typed("re");
    for ([_][]const u8{ "resume", "reset", "read-ram", "resume" }) |want| {
        try r.press(.highlight, .forward);
        try r.expectLine(want);
    }
    try r.press(.highlight, .back);
    try r.expectLine("read-ram");
    try r.tab(.forward);
    try r.expectLine("resume");

    try r.typed("save-state ");
    try r.press(.highlight, .back);
    try r.expectLine("save-state quick");
    try r.typed("expo");
    try r.press(.highlight, .forward);
    try r.expectLine("export-sram");
    try r.tab(.forward);
    try r.expectLine("export-sram ");
    try r.typed("");
    try r.press(.highlight, .forward);
    try r.expectLine("info");
    try r.press(.highlight, .back);
    try r.expectLine("filter");
    try r.typed("nope");
    try r.press(.highlight, .forward);
    try testing.expectEqualStrings(no_matches_text, r.p.said.?);
}

test "the values of scale and filter are offered, and each is one they take" {
    var r: Rig = .init(.{}, .linux);
    defer r.deinit();
    try r.expectTab("sc", "scale ", &.{});
    try r.expectTab("scale ", "scale ", &.{ "fill", "auto", "1x", "2x", "3x", "4x", "5x", "6x", "7x", "8x", "9x" });
    for (r.p.offers.?.items) |i| try testing.expect(@import("../render/scale.zig").Scale.parse(i.word) != null);
    try r.expectTab("scale a", "scale auto ", &.{});
    try r.expectTab("filter ", "filter ", &.{ "sharp", "nearest", "smooth" });
    try r.expectTab("filter n", "filter nearest ", &.{});
    try r.expectTab("filter s", "filter s", &.{ "sharp", "smooth" });
}

test "every option that spawn is offered is one it takes" {
    for (cli.spawn_options) |o| {
        const given = try testing.allocator.dupeSentinel(u8, o.name, 0);
        defer testing.allocator.free(given);
        const parsed = cli.parse(&.{ "spawn", given });
        errdefer std.debug.print("{s}\n", .{o.name});
        if (parsed == .err) switch (parsed.err.kind) {
            .missing_value, .missing_required => {},
            else => return error.NotTaken,
        };
    }
}

test "files: directories stay open, hidden ones are asked for, and names are written for the OS" {
    var t: Listing.TestTree = try .init();
    defer t.deinit();
    try t.dirs(&.{ "my saves", "roms" });
    try t.files(&.{ "before.srm", "before the boss.srm", ".hidden", "roms/a.gb", "roms/a.txt", "my saves/x" });
    var r: Rig = .init(.{}, native);
    defer r.deinit();
    const sep = std.Io.Dir.path.sep_str;
    const windows = native == .windows;
    const Case = struct { []const u8, []const u8, []const []const u8, bool };
    for ([_]Case{
        .{ "ro", "roms" ++ sep, &.{}, false },
        .{ "bef", "before", &.{ "before the boss.srm", "before.srm" }, false },
        .{ ".h", ".hidden ", &.{}, false },
        .{ "", "", &.{ "my saves" ++ sep, "roms" ++ sep, "before the boss.srm", "before.srm" }, false },
        .{ "m", if (windows) "my saves\\" else "my\\ saves/", &.{}, true },
        .{ "roms/a", "roms/a.", &.{ "a.gb", "a.txt" }, false },
    }) |case| {
        const at = try testing.allocator.print("import-sram {s}{s}{s}", .{ t.path, sep, case[0] });
        defer testing.allocator.free(at);
        const quote = if (windows and case[3]) "\"" else "";
        const want = try testing.allocator.print("import-sram {s}{s}{s}{s}{s}", .{ quote, t.path, sep, case[1], quote });
        defer testing.allocator.free(want);
        try r.expectTab(at, want, case[2]);
    }
    const chosen = try testing.allocator.print("import-sram {s}{s}bef", .{ t.path, sep });
    defer testing.allocator.free(chosen);
    try r.typed(chosen);
    try r.tab(.forward);
    try r.tab(.forward);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const line = try words.split(arena.allocator(), r.p.typed.items, null, native);
    try testing.expectEqual(null, line.fault);
    try testing.expectEqual(2, line.words.len);
    try testing.expectEqualStrings("before the boss.srm", std.Io.Dir.path.basename(line.words[1].value));

    const only = try testing.allocator.print("import-sram {s}{s}ro", .{ t.path, sep });
    defer testing.allocator.free(only);
    const inside = try testing.allocator.print("{s}ms{s}", .{ only, sep });
    defer testing.allocator.free(inside);
    for ([_]Palette.Direction{ .forward, .back }) |dir| {
        try r.typed(only);
        try r.press(.highlight, .forward);
        try r.expectLine(inside);
        try r.expectOffered(&.{"roms" ++ sep});
        try r.tab(dir);
        try r.expectOffered(&.{ "a.gb", "a.txt" });
    }

    const game = try testing.allocator.print("spawn --rom {s}{s}roms{s}", .{ t.path, sep, sep });
    defer testing.allocator.free(game);
    const found = try testing.allocator.print("{s}a.gb ", .{game});
    defer testing.allocator.free(found);
    try r.expectTab(game, found, &.{});

    const gone = try testing.allocator.print("import-sram {s}{s}gone{s}", .{ t.path, sep, sep });
    defer testing.allocator.free(gone);
    try r.expectTab(gone, gone, &.{});
    try testing.expectStringStartsWith(r.p.said.?, "Unreadable: ");
    try testing.expectStringEndsWith(r.p.said.?, "gone (no such directory)");
}

test "an answer is dropped once the text it was asked for has changed" {
    var t: Listing.TestTree = try .init();
    defer t.deinit();
    try t.dirs(&.{"roms"});
    var r: Rig = .init(.{}, native);
    defer r.deinit();
    const line = try testing.allocator.print("import-sram {s}{s}r", .{ t.path, std.Io.Dir.path.sep_str });
    defer testing.allocator.free(line);
    for ([_]enum { edited, closed, run }{ .edited, .closed, .run }) |how| {
        try r.typed(line);
        try r.c.complete(&r.p, null, .complete, .forward, 0);
        const pending = r.c.pending != null;
        switch (how) {
            .edited => {
                try r.typed("import-sram x");
                try testing.expectEqual(null, r.c.pending);
            },
            .closed => {
                r.p.close();
                r.p.open();
            },
            .run => r.p.wait(),
        }
        const before = try testing.allocator.dupe(u8, r.p.typed.items);
        defer testing.allocator.free(before);
        const d: wait.Deadline = .start(testing.io, "the read to end");
        while (r.c.reader.pending()) : (try d.tick()) _ = try r.c.tick(&r.p, null, 0);
        _ = try r.c.tick(&r.p, null, 0);
        if (pending) try r.expectLine(before);
        try testing.expectEqual(null, r.c.pending);
        r.p.close();
        r.p.open();
    }
}

test "sessions are listed once '@' is typed, the one shown first, and narrowed as more is typed" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const bot = try in.start(&.{ "--rom", rom, "--paused", "--name", "bot-1" });
    try Instances.waitForNextSecond();
    const other = try in.start(&.{ "--rom", rom, "--paused", "--name", "bot-2" });
    try Instances.waitForNextSecond();
    const shown = try in.start(&.{ "--rom", rom, "--paused" });
    var r: Rig = .init(in.env(), native);
    defer r.deinit();
    r.shown = &shown;

    try r.typed("kill @");
    try testing.expectEqual(null, r.p.offers);
    try r.answered();
    const nameless = "@".* ++ shown;
    try r.expectOffered(&.{ &nameless, "@bot-1", "@bot-2" });
    try testing.expectStringStartsWith(r.p.offers.?.items[0].note, &shown);
    try testing.expectStringEndsWith(r.p.offers.?.items[0].note, "  (shown)");
    try testing.expect(std.mem.find(u8, r.p.offers.?.items[1].note, std.Io.Dir.path.basename(rom)) != null);
    try testing.expectStringStartsWith(r.p.offers.?.items[1].note, &bot);
    try r.expectLine("kill @");

    try r.typed("kill @bot-");
    try testing.expectEqual(null, r.c.runner.nextDeadline(0));
    try r.expectOffered(&.{ "@bot-1", "@bot-2" });
    try r.tab(.forward);
    try r.expectLine("kill @bot-1");
    try r.tab(.forward);
    try r.expectLine("kill @bot-2");
    try r.expectTab("kill @bot-2", "kill @bot-2 ", &.{});
    const by_id = try testing.allocator.print("attach @{s}", .{other[0..5]});
    defer testing.allocator.free(by_id);
    if (!std.mem.startsWith(u8, &bot, other[0..5]) and !std.mem.startsWith(u8, &shown, other[0..5])) {
        try r.expectTab(by_id, "attach @".* ++ other ++ " ", &.{});
    }
    try r.typed("kill @zz-");
    try testing.expectEqual(null, r.p.offers);

    try in.expectRun(&.{ "kill", "bot-1" }, 0, "killed at frame 0\n", "");
    try in.waitForCount(2, "the killed session to be gone");
    r.p.close();
    r.p.open();
    try r.typed("kill @bot-");
    try r.answered();
    try r.expectOffered(&.{"@bot-2"});
}

test "the states and memory spaces are those of the session the command is for, asked for once a prompt" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const root = std.Io.Dir.path.dirname(in.path).?;
    const saves = try std.Io.Dir.path.join(testing.allocator, &.{ root, "saves" });
    defer testing.allocator.free(saves);
    const bot = try in.start(&.{ "--rom", rom, "--paused", "--name", "bot", "--persist", saves });
    const bare = try in.start(&.{ "--rom", rom, "--paused", "--name", "bare" });
    for ([_][]const u8{ "before the boss", "it's over", "quest" }) |state| {
        const saved = try in.run(&.{ "save-state", "bot", state });
        defer saved.deinit();
        try testing.expectStringStartsWith(saved.stdout, "saved frame ");
    }
    var r: Rig = .init(in.env(), native);
    defer r.deinit();
    r.shown = &bot;
    const windows = native == .windows;
    try r.expectTab("save-state be", if (windows) "save-state \"before the boss\" " else "save-state before\\ the\\ boss ", &.{});
    try r.expectTab("save-state \"before t", if (windows) "save-state \"before the boss\" " else "save-state before\\ the\\ boss ", &.{});
    try r.expectTab("load-state @bot it", if (windows) "load-state @bot \"it's over\" " else "load-state @bot it\\'s\\ over ", &.{});
    try r.expectTab("save-state q", "save-state qu", &.{ "quick", "quest" });
    try r.expectTab("load-state ", "load-state ", &.{ "1", "2", "3", "4", "5", "6", "7", "8", "9", "quick", "resume", "before the boss", "it's over", "quest" });
    try r.expectTab("save-state @bare be", "save-state @bare be", &.{});
    try r.expectTab("read-ram s", "read-ram s", &.{ "save_ram", "system_ram" });
    try r.expectTab("read-ram @bare ro", "read-ram @bare rom ", &.{});
    try r.expectTab("read-ram @gone ro", "read-ram @gone ro", &.{});
    try testing.expectEqual(6, r.c.asked.items.len);
    r.shown = &bare;
    try r.expectTab("save-state be", "save-state be", &.{});
    r.shown = null;
    try r.expectTab("save-state q", "save-state quick ", &.{});
    r.p.close();
    try r.c.follow(&r.p, r.shown, 0);
    try testing.expectEqual(0, r.c.asked.items.len);
}

test "a session that doesn't answer is given up on, and what needs no answer is still offered" {
    var in: Instances = try .init();
    defer in.deinit();
    {
        var made = (try rundir.open(testing.allocator, testing.io, in.env())).ok;
        made.deinit(testing.allocator, testing.io);
    }
    var silent: client.Fake = undefined;
    try silent.init(&in, .{});
    var listening = true;
    defer if (listening) silent.deinit();
    {
        var r: Rig = .init(in.env(), native);
        defer r.deinit();
        r.shown = &silent.claim.id;
        r.c.patience_ns = 100;
        try r.typed("load-state ");
        try r.c.complete(&r.p, r.shown, .complete, .forward, 0);
        try testing.expect(!try r.c.tick(&r.p, r.shown, 99));
        try testing.expect(r.c.pending != null);
        try testing.expect(r.c.nextDeadline(99).? <= 100);
        try testing.expect(try r.c.tick(&r.p, r.shown, 100));
        try testing.expectEqual(11, r.p.offers.?.items.len);
        try r.typed("load-state qu");
        try r.c.complete(&r.p, r.shown, .complete, .forward, 101);
        try r.expectLine("load-state quick ");
        try testing.expectEqual(1, r.c.asked.items.len);
    }
    try testing.expect(Runner.anyOrphaned());
    silent.deinit();
    listening = false;
    try Runner.waitNoOrphans();
}
