const std = @import("std");
const Allocator = std.mem.Allocator;
const Level = @import("../ui/common.zig").Level;
const text = @import("../term/text.zig");
const time = @import("../time.zig");

const log = std.log.scoped(.messages);

const Messages = @This();

pub const max_lines = 10_000;
const cut_note = std.fmt.comptimePrint("(cut at {d} lines)", .{max_lines / 2});

pub const Id = u32;

pub const Answer = struct {
    ok: bool,
    text: []const u8,
    reply: []const u8 = "",
    session: ?[]const u8 = null,
};

pub const Log = struct {
    ctx: ?*anyopaque = null,
    writeFn: *const fn (?*anyopaque, Level, []const u8) void = toLogFile,

    fn toLogFile(_: ?*anyopaque, level: Level, said: []const u8) void {
        switch (level) {
            .info => log.info("{f}", .{text.escaped(said)}),
            .warning => log.warn("{f}", .{text.escaped(said)}),
            .err => log.err("{f}", .{text.escaped(said)}),
        }
    }
};

pub const Entry = struct {
    id: Id,
    level: ?Level = null,
    result: bool = false,
    head: []u8,
    at: i96 = 0,
    times: u32 = 1,
    said: u64 = 0,
    command: ?Command = null,

    pub fn answer(e: *const Entry) []const u8 {
        const c = &(e.command orelse return "");
        if (c.running) return running_text;
        return if (c.raw) c.reply else c.text;
    }

    fn lines(e: *const Entry) usize {
        const c = &(e.command orelse return 1);
        return 1 + countLines(if (c.running) running_text else c.text);
    }

    fn free(e: *Entry, gpa: Allocator) void {
        gpa.free(e.head);
        if (e.command) |*c| {
            gpa.free(c.typed);
            gpa.free(c.text);
            gpa.free(c.reply);
        }
        e.* = undefined;
    }
};

pub const Command = struct {
    typed: []u8,
    text: []u8 = &.{},
    reply: []u8 = &.{},
    running: bool = true,
    folded: bool = true,
    raw: bool = false,
};

pub const running_text = "running…";

gpa: Allocator,
clock: time.Clock,
to_log: Log = .{},
entries: std.ArrayList(Entry) = .empty,
lines: usize = 0,
last_id: Id = 0,
version: u64 = 0,
said: u64 = 0,

pub fn init(gpa: Allocator, clock: time.Clock) Messages {
    return .{ .gpa = gpa, .clock = clock };
}

pub fn deinit(m: *Messages) void {
    for (m.entries.items) |*e| e.free(m.gpa);
    m.entries.deinit(m.gpa);
    m.* = undefined;
}

pub fn say(m: *Messages, level: Level, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
    return m.addSaid(level, false, fmt, args);
}

pub fn sayResult(m: *Messages, level: Level, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
    return m.addSaid(level, true, fmt, args);
}

fn addSaid(m: *Messages, level: Level, result: bool, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
    const head = try m.gpa.print(fmt, args);
    if (m.lastIf(level, head)) |last| {
        m.gpa.free(head);
        last.times += 1;
        last.at = m.clock.now();
        last.result = result;
        last.said = m.said + 1;
        m.version += 1;
    } else {
        errdefer m.gpa.free(head);
        _ = try m.add(.{ .id = undefined, .level = level, .result = result, .head = head, .said = m.said + 1 });
    }
    m.said += 1;
    m.to_log.writeFn(m.to_log.ctx, level, m.entries.items[m.entries.items.len - 1].head);
}

fn lastIf(m: *const Messages, level: Level, head: []const u8) ?*Entry {
    if (m.entries.items.len == 0) return null;
    const last = &m.entries.items[m.entries.items.len - 1];
    return if (last.command == null and last.level == level and std.mem.eql(u8, last.head, head)) last else null;
}

pub fn after(m: *const Messages, said: u64) After {
    return .{ .entries = m.entries.items, .said = said };
}

pub const After = struct {
    entries: []const Entry,
    said: u64,

    pub fn next(a: *After) ?*const Entry {
        while (a.entries.len > 0) {
            const e = &a.entries[0];
            a.entries = a.entries[1..];
            if (e.said > a.said) return e;
        }
        return null;
    }
};

pub fn command(m: *Messages, typed: []const u8, session: ?[]const u8) Allocator.Error!Id {
    const own = try m.gpa.dupe(u8, typed);
    errdefer m.gpa.free(own);
    const head = try m.headOf(typed, session);
    errdefer m.gpa.free(head);
    return m.add(.{ .id = undefined, .head = head, .command = .{ .typed = own } });
}

pub fn answered(m: *Messages, id: Id, a: Answer) Allocator.Error!void {
    const e = m.find(id) orelse return;
    const c = &e.command.?;
    std.debug.assert(c.running);
    const said = try m.cut(a.text);
    errdefer m.gpa.free(said);
    const reply = try m.gpa.dupe(u8, a.reply);
    errdefer m.gpa.free(reply);
    if (a.session) |s| {
        const head = try m.headOf(c.typed, s);
        m.gpa.free(e.head);
        e.head = head;
    }
    m.lines -= e.lines();
    c.running = false;
    c.text = said;
    c.reply = reply;
    if (!a.ok) e.level = .err;
    m.lines += e.lines();
    m.trim(id);
    m.version += 1;
}

fn headOf(m: *const Messages, typed: []const u8, session: ?[]const u8) Allocator.Error![]u8 {
    return if (session) |s| m.gpa.print(":{s}  · {s}", .{ typed, s }) else m.gpa.print(":{s}", .{typed});
}

fn cut(m: *const Messages, said: []const u8) Allocator.Error![]u8 {
    if (countLines(said) < max_lines) return m.gpa.dupe(u8, said);
    var it = std.mem.splitScalar(u8, said, '\n');
    for (0..max_lines / 2) |_| _ = it.next();
    return m.gpa.print("{s}" ++ cut_note, .{said[0..it.index.?]});
}

fn countLines(said: []const u8) usize {
    return if (said.len == 0) 0 else 1 + std.mem.countScalar(u8, said, '\n');
}

fn add(m: *Messages, entry: Entry) Allocator.Error!Id {
    try m.entries.ensureUnusedCapacity(m.gpa, 1);
    m.last_id += 1;
    m.version += 1;
    var e = entry;
    e.id = m.last_id;
    e.at = m.clock.now();
    m.entries.appendAssumeCapacity(e);
    m.lines += e.lines();
    m.trim(e.id);
    return e.id;
}

fn trim(m: *Messages, newest: Id) void {
    var i: usize = 0;
    while (m.lines > max_lines and i < m.entries.items.len) {
        const e = &m.entries.items[i];
        const running = if (e.command) |*c| c.running else false;
        if (running or e.id == newest) {
            i += 1;
            continue;
        }
        m.lines -= e.lines();
        e.free(m.gpa);
        _ = m.entries.orderedRemove(i);
    }
}

pub fn get(m: *const Messages, id: Id) ?*const Entry {
    return m.find(id);
}

fn find(m: *const Messages, id: Id) ?*Entry {
    const i = std.sort.binarySearch(Entry, m.entries.items, id, compareId) orelse return null;
    return &m.entries.items[i];
}

fn compareId(id: Id, e: Entry) std.math.Order {
    return std.math.order(id, e.id);
}

pub fn fold(m: *Messages, id: Id, folded: bool) void {
    const e = m.find(id) orelse return;
    const c = if (e.command) |*c| c else return;
    c.folded = folded;
    m.version += 1;
}

pub fn switchRaw(m: *Messages, id: Id) bool {
    const e = m.find(id) orelse return false;
    const c = if (e.command) |*c| c else return false;
    if (c.reply.len == 0) return false;
    c.raw = !c.raw;
    m.version += 1;
    return true;
}

const testing = std.testing;

pub const TestLog = struct {
    buf: [4096]u8 = undefined,
    len: usize = 0,

    pub fn log(t: *TestLog) Log {
        return .{ .ctx = t, .writeFn = write };
    }

    fn write(ctx: ?*anyopaque, level: Level, said: []const u8) void {
        const t: *TestLog = @ptrCast(@alignCast(ctx.?));
        const line = std.mem.print(t.buf[t.len..], "{t}: {s}\n", .{ level, said }) catch return;
        t.len += line.len;
    }

    pub fn written(t: *const TestLog) []const u8 {
        return t.buf[0..t.len];
    }
};

pub fn initForTest(to_log: ?*TestLog) Messages {
    var m: Messages = .init(testing.allocator, testClock());
    m.to_log = if (to_log) |t| t.log() else .{ .writeFn = struct {
        fn ignore(_: ?*anyopaque, _: Level, _: []const u8) void {}
    }.ignore };
    return m;
}

fn testClock() time.Clock {
    return .{ .custom = .{ .nowFn = struct {
        fn zero(_: ?*anyopaque) i96 {
            return 0;
        }
    }.zero } };
}

fn repeated(part: []const u8, n: usize) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer w.deinit();
    for (0..n) |_| try w.writer.writeAll(part);
    return w.toOwnedSlice();
}

test "a command is running until it is answered, and then names its session" {
    var m: Messages = .initForTest(null);
    defer m.deinit();
    const step = try m.command("step 60", null);
    try m.say(.info, "Saved slot 3", .{});
    const pause = try m.command("pause @bot", "bot");
    try testing.expectEqualStrings(":step 60", m.get(step).?.head);
    try testing.expectEqualStrings(running_text, m.get(step).?.answer());
    try m.answered(pause, .{ .ok = false, .text = "no session 'bot'" });
    try testing.expectEqual(.err, m.get(pause).?.level.?);
    try testing.expect(!m.switchRaw(pause) and !m.switchRaw(2));
    try m.answered(step, .{ .ok = true, .text = "frame 60", .reply = "{\"id\":1}", .session = "abcdef" });
    try testing.expectEqualStrings(":step 60  · abcdef", m.get(step).?.head);
    try testing.expectEqual(null, m.get(step).?.level);
    try testing.expectEqualStrings("frame 60", m.get(step).?.answer());
    try testing.expect(m.switchRaw(step));
    try testing.expectEqualStrings("{\"id\":1}", m.get(step).?.answer());
    try testing.expectEqual(5, m.lines);
}

test "the oldest lines go first, but not a command that still runs" {
    var m: Messages = .initForTest(null);
    defer m.deinit();
    const running = try m.command("step 100000", null);
    try m.say(.warning, "first", .{});
    for (0..max_lines - 3) |i| try m.say(.info, "news {d}", .{i});
    try testing.expectEqual(max_lines, m.lines);
    try testing.expect(m.get(2) != null);
    try m.say(.info, "one more", .{});
    try testing.expectEqual(max_lines, m.lines);
    try testing.expect(m.get(2) == null and m.get(running) != null);

    const long = try repeated("line\n", 5000);
    defer testing.allocator.free(long);
    try m.answered(running, .{ .ok = true, .text = long });
    try testing.expect(m.lines <= max_lines);
    try testing.expect(m.get(running) != null);
    try testing.expectEqualStrings("one more", m.entries.items[m.entries.items.len - 1].head);
    try m.say(.info, "and more", .{});
    try testing.expect(m.get(running) == null);
}

test "an answer of too many lines is cut, with a note" {
    var m: Messages = .initForTest(null);
    defer m.deinit();
    const id = try m.command("read-ram", null);
    const long = try repeated("x\n", max_lines);
    defer testing.allocator.free(long);
    try m.answered(id, .{ .ok = true, .text = long });
    const said = m.get(id).?.answer();
    try testing.expect(std.mem.endsWith(u8, said, "x\n" ++ cut_note));
    try testing.expectEqual(max_lines / 2 + 1, countLines(said));
}

test "a message has its level and time, and is logged; the same one again only counts" {
    var tl: TestLog = .{};
    var clock: time.FakeClock = .{ .t = 100 };
    var m: Messages = .init(testing.allocator, clock.clock());
    defer m.deinit();
    m.to_log = tl.log();
    try m.say(.warning, "Saving is off: {s}", .{"disk full"});
    clock.t = 200;
    try m.say(.warning, "Saving is off: disk full", .{});
    try testing.expectEqual(1, m.entries.items.len);
    const e = &m.entries.items[0];
    try testing.expectEqual(2, e.times);
    try testing.expectEqual(200, e.at);
    try testing.expectEqual(.warning, e.level.?);
    try testing.expectEqual(1, m.lines);

    try m.say(.err, "Saving is off: disk full", .{});
    try m.say(.warning, "Saving is off: disk full", .{});
    _ = try m.command("pause", null);
    try m.say(.warning, "Saving is off: disk full", .{});
    try testing.expectEqual(5, m.entries.items.len);
    try testing.expectEqual(1, m.entries.items[4].times);
    try testing.expectEqualStrings(
        \\warning: Saving is off: disk full
        \\warning: Saving is off: disk full
        \\err: Saving is off: disk full
        \\warning: Saving is off: disk full
        \\warning: Saving is off: disk full
        \\
    , tl.written());

    var new = m.after(3);
    try testing.expectEqual(4, new.next().?.said);
    try testing.expectEqual(5, new.next().?.said);
    try testing.expectEqual(null, new.next());
}
