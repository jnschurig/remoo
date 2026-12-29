const std = @import("std");
const Allocator = std.mem.Allocator;
const Level = @import("../ui/common.zig").Level;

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

pub const Entry = struct {
    id: Id,
    level: ?Level = null,
    head: []u8,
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
entries: std.ArrayList(Entry) = .empty,
lines: usize = 0,
last_id: Id = 0,
version: u64 = 0,

pub fn init(gpa: Allocator) Messages {
    return .{ .gpa = gpa };
}

pub fn deinit(m: *Messages) void {
    for (m.entries.items) |*e| e.free(m.gpa);
    m.entries.deinit(m.gpa);
    m.* = undefined;
}

pub fn notice(m: *Messages, level: ?Level, said: []const u8) Allocator.Error!void {
    const head = try m.gpa.dupe(u8, said);
    errdefer m.gpa.free(head);
    _ = try m.add(.{ .id = undefined, .level = level, .head = head });
}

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

fn repeated(part: []const u8, n: usize) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer w.deinit();
    for (0..n) |_| try w.writer.writeAll(part);
    return w.toOwnedSlice();
}

test "a command is running until it is answered, and then names its session" {
    var m: Messages = .init(testing.allocator);
    defer m.deinit();
    const step = try m.command("step 60", null);
    try m.notice(.info, "Saved slot 3");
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
    var m: Messages = .init(testing.allocator);
    defer m.deinit();
    const running = try m.command("step 100000", null);
    try m.notice(.warning, "first");
    for (0..max_lines - 3) |_| try m.notice(null, "news");
    try testing.expectEqual(max_lines, m.lines);
    try testing.expect(m.get(2) != null);
    try m.notice(null, "one more");
    try testing.expectEqual(max_lines, m.lines);
    try testing.expect(m.get(2) == null and m.get(running) != null);

    const long = try repeated("line\n", 5000);
    defer testing.allocator.free(long);
    try m.answered(running, .{ .ok = true, .text = long });
    try testing.expect(m.lines <= max_lines);
    try testing.expect(m.get(running) != null);
    try testing.expectEqualStrings("one more", m.entries.items[m.entries.items.len - 1].head);
    try m.notice(null, "and more");
    try testing.expect(m.get(running) == null);
}

test "an answer of too many lines is cut, with a note" {
    var m: Messages = .init(testing.allocator);
    defer m.deinit();
    const id = try m.command("read-ram", null);
    const long = try repeated("x\n", max_lines);
    defer testing.allocator.free(long);
    try m.answered(id, .{ .ok = true, .text = long });
    const said = m.get(id).?.answer();
    try testing.expect(std.mem.endsWith(u8, said, "x\n" ++ cut_note));
    try testing.expectEqual(max_lines / 2 + 1, countLines(said));
}
