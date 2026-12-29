const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Pinned = @import("../Pinned.zig");
const dirs = @import("../fs/dirs.zig");
const text = @import("../term/text.zig");
const client = @import("client.zig");
const proto = @import("proto.zig");
const registry = @import("registry.zig");
const rundir = @import("rundir.zig");

const log = std.log.scoped(.control);

const Lister = @This();

pub const poll_ns: i96 = 5 * std.time.ns_per_ms;

pub const Listed = union(enum) {
    listing: client.Listing,
    failed: text.Message(256),
};

pub const Outcome = union(enum) {
    ended,
    gone,
    in_use: u32,
    refused: text.Message(256),
    no_answer,
};

pub const Ended = struct { id: registry.Id, outcome: Outcome };

pub const Toggle = union(enum) {
    paused,
    resumed,
    gone,
    refused: text.Message(256),
    no_answer,
};

pub const Toggled = struct { id: registry.Id, outcome: Toggle };

gpa: Allocator,
io: Io,
env: ?dirs.Env,
timeout: Io.Duration = .fromMilliseconds(400),
answer_timeout: Io.Duration = .fromSeconds(2),
listing: Task(ListJob) = .{},
ending: Task(EndJob) = .{},
toggling: Task(ToggleJob) = .{},

pub fn init(gpa: Allocator, io: Io, env: ?dirs.Env) Lister {
    return .{ .gpa = gpa, .io = io, .env = env };
}

pub fn deinit(l: *Lister) void {
    if (l.listing.finish()) |job| switch (job.result) {
        .listing => |*got| got.deinit(),
        .failed => {},
    };
    if (l.ending.finish()) |job| job.arena.deinit();
    if (l.toggling.finish()) |job| job.arena.deinit();
    l.* = undefined;
}

pub fn working(l: *const Lister) bool {
    return l.listing.busy or l.ending.busy or l.toggling.busy;
}

pub fn list(l: *Lister) void {
    if (l.listing.busy) return;
    l.listing.start(.{ .gpa = l.gpa, .io = l.io, .env = l.env, .timeout = l.timeout });
}

pub fn takeListing(l: *Lister) ?Listed {
    const job = l.listing.take() orelse return null;
    return job.result;
}

pub fn end(l: *Lister, meta: *const registry.Metadata, force: bool) Allocator.Error!bool {
    if (l.ending.busy) return false;
    var arena: std.heap.ArenaAllocator = .init(l.gpa);
    errdefer arena.deinit();
    const own = try meta.dupe(arena.allocator());
    l.ending.start(.{ .gpa = l.gpa, .arena = arena, .meta = own, .force = force, .timeout = l.answer_timeout });
    return true;
}

pub fn takeEnded(l: *Lister) ?Ended {
    const job = l.ending.take() orelse return null;
    defer job.arena.deinit();
    return .{ .id = job.meta.id[0..registry.id_len].*, .outcome = job.result };
}

pub fn togglePause(l: *Lister, meta: *const registry.Metadata) Allocator.Error!bool {
    if (l.toggling.busy) return false;
    var arena: std.heap.ArenaAllocator = .init(l.gpa);
    errdefer arena.deinit();
    const own = try meta.dupe(arena.allocator());
    l.toggling.start(.{ .gpa = l.gpa, .arena = arena, .meta = own, .timeout = l.answer_timeout });
    return true;
}

pub fn takeToggled(l: *Lister) ?Toggled {
    const job = l.toggling.take() orelse return null;
    defer job.arena.deinit();
    return .{ .id = job.meta.id[0..registry.id_len].*, .outcome = job.result };
}

fn Task(Job: type) type {
    return struct {
        const Self = @This();

        job: Job = undefined,
        busy: bool = false,
        done: std.atomic.Value(bool) = .init(false),
        thread: ?std.Thread = null,
        pinned: Pinned = .{},

        fn start(t: *Self, job: Job) void {
            t.job = job;
            t.busy = true;
            t.done = .init(false);
            t.pinned.pin();
            t.thread = std.Thread.spawn(.{}, run, .{t}) catch |err| failed: {
                log.warn("sessions: can't start a thread: {t}", .{err});
                t.job.noThread();
                t.done.store(true, .release);
                break :failed null;
            };
        }

        fn run(t: *Self) void {
            t.job.work();
            t.done.store(true, .release);
        }

        fn take(t: *Self) ?*Job {
            if (!t.busy or !t.done.load(.acquire)) return null;
            return t.finish();
        }

        fn finish(t: *Self) ?*Job {
            if (!t.busy) return null;
            t.pinned.assertNotMoved();
            if (t.thread) |thread| thread.join();
            t.thread = null;
            t.busy = false;
            return &t.job;
        }
    };
}

const ListJob = struct {
    gpa: Allocator,
    io: Io,
    env: ?dirs.Env,
    timeout: Io.Duration,
    result: Listed = undefined,

    fn noThread(j: *ListJob) void {
        j.fail("can't start a thread", .{});
    }

    fn fail(j: *ListJob, comptime fmt: []const u8, args: anytype) void {
        j.result = .{ .failed = .{} };
        j.result.failed.set(fmt, args);
    }

    fn work(j: *ListJob) void {
        j.look() catch |err| {
            log.warn("sessions: can't list them: {t}", .{err});
            j.fail("{t}", .{err});
        };
    }

    fn look(j: *ListJob) !void {
        const env = j.env orelse return j.fail("no runtime directory", .{});
        var dir = switch (try rundir.open(j.gpa, j.io, env)) {
            .ok => |d| d,
            .err => |f| {
                defer f.deinit(j.gpa);
                return j.fail("{f}", .{f});
            },
        };
        defer dir.deinit(j.gpa, j.io);
        j.result = .{ .listing = try client.list(j.gpa, j.io, dir.dir, j.timeout, null) };
    }
};

const EndJob = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    meta: registry.Metadata,
    force: bool,
    timeout: Io.Duration,
    result: Outcome = undefined,

    fn noThread(j: *EndJob) void {
        j.result = .no_answer;
    }

    fn work(j: *EndJob) void {
        j.result = j.kill() catch |err| switch (err) {
            error.Disconnected, error.ConnectionRefused, error.FileNotFound => .gone,
            else => failed: {
                log.warn("instance {s} doesn't end: {t}", .{ j.meta.id, err });
                break :failed .no_answer;
            },
        };
    }

    fn kill(j: *EndJob) client.Conn.OpenError!Outcome {
        var c: client.Conn = try .open(j.gpa, &j.meta, j.timeout);
        defer c.close();
        switch (try c.call(.kill, j.arena.allocator(), .{ .force = j.force })) {
            .ok => return .ended,
            .failed => |f| {
                if (f.known() == .in_use) return .{ .in_use = f.viewers orelse 1 };
                var why: Outcome = .{ .refused = .{} };
                why.refused.set("{s}", .{f.message});
                return why;
            },
        }
    }
};

const ToggleJob = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    meta: registry.Metadata,
    timeout: Io.Duration,
    result: Toggle = undefined,

    fn noThread(j: *ToggleJob) void {
        j.result = .no_answer;
    }

    fn work(j: *ToggleJob) void {
        j.result = j.toggle() catch |err| switch (err) {
            error.Disconnected, error.ConnectionRefused, error.FileNotFound => .gone,
            else => failed: {
                log.warn("instance {s} doesn't pause or resume: {t}", .{ j.meta.id, err });
                break :failed .no_answer;
            },
        };
    }

    fn toggle(j: *ToggleJob) client.Conn.OpenError!Toggle {
        const arena = j.arena.allocator();
        var c: client.Conn = try .open(j.gpa, &j.meta, j.timeout);
        defer c.close();
        const info = switch (try c.call(.info, arena, .{})) {
            .ok => |i| i,
            .failed => |f| return refused(f),
        };
        return switch (info.toggled()) {
            .pause => |a| switch (try c.call(.pause, arena, a)) {
                .ok => .paused,
                .failed => |f| refused(f),
            },
            .@"resume" => |a| switch (try c.call(.@"resume", arena, a)) {
                .ok => .resumed,
                .failed => |f| refused(f),
            },
            else => unreachable,
        };
    }

    fn refused(f: proto.Refusal) Toggle {
        var why: Toggle = .{ .refused = .{} };
        why.refused.set("{s}", .{f.message});
        return why;
    }
};

const testing = std.testing;
const wait = @import("../testing/wait.zig");
const logs = @import("../testing/logs.zig");
const Instances = @import("../testing/Instances.zig");
const ControlClient = @import("../testing/ControlClient.zig");
const rom = @import("test_options").testcore_rom;

fn listed(l: *Lister) !Listed {
    l.list();
    const d: wait.Deadline = .start(testing.io, "the list of sessions");
    while (true) : (try d.tick()) return l.takeListing() orelse continue;
}

fn ended(l: *Lister) !Ended {
    const d: wait.Deadline = .start(testing.io, "a session's answer");
    while (true) : (try d.tick()) return l.takeEnded() orelse continue;
}

test "sessions are listed and ended off the caller's thread; one that others show only by force" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const id = try in.start(&.{ "--playable", "--paused", "--rom", rom, "--name", "mine" });
    var l: Lister = .init(testing.allocator, testing.io, in.env());
    defer l.deinit();
    l.timeout = wait.default_timeout;
    l.answer_timeout = wait.default_timeout;

    var got = (try listed(&l)).listing;
    defer got.deinit();
    try testing.expectEqual(1, got.items.len);
    try testing.expectEqualStrings("mine", got.items[0].meta.name.?);
    try testing.expectEqual(0, got.items[0].state.info.clients.?);

    var other: ControlClient = try .remote(got.items[0].meta.socket);
    defer other.close();
    try other.send("{\"id\":1,\"cmd\":\"join\"}\n");
    _ = try other.line();
    try testing.expect(try l.end(got.items[0].meta, false));
    try testing.expect(!try l.end(got.items[0].meta, false));
    try testing.expectEqualDeep(Ended{ .id = id, .outcome = .{ .in_use = 1 } }, try ended(&l));
    try testing.expect(try l.end(got.items[0].meta, true));
    try testing.expectEqualDeep(Ended{ .id = id, .outcome = .ended }, try ended(&l));
    try in.waitForNone();
    try testing.expect(try l.end(got.items[0].meta, true));
    try testing.expectEqualDeep(Ended{ .id = id, .outcome = .gone }, try ended(&l));
    var none = (try listed(&l)).listing;
    defer none.deinit();
    try testing.expectEqual(0, none.items.len);
}

fn toggled(l: *Lister, meta: *const registry.Metadata) !Toggle {
    try testing.expect(try l.togglePause(meta));
    const d: wait.Deadline = .start(testing.io, "a session's answer");
    while (true) : (try d.tick()) return (l.takeToggled() orelse continue).outcome;
}

test "a session is paused and resumed without attaching, also under a panel, where the pause shows" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    _ = try in.start(&.{ "--playable", "--rom", rom, "--speed", "1" });
    var l: Lister = .init(testing.allocator, testing.io, in.env());
    defer l.deinit();
    l.timeout = wait.default_timeout;
    l.answer_timeout = wait.default_timeout;
    var got = (try listed(&l)).listing;
    defer got.deinit();
    const meta = got.items[0].meta;
    try testing.expect(!got.items[0].state.info.staysPaused());

    try testing.expectEqual(Toggle.paused, try toggled(&l, meta));
    try testing.expectEqual(Toggle.resumed, try toggled(&l, meta));

    var other: ControlClient = try .remote(meta.socket);
    defer other.close();
    try testing.expectEqual(Toggle.paused, try toggled(&l, meta));
    try other.send("{\"id\":0,\"cmd\":\"step\",\"n\":1000000}\n");
    const stepping: wait.Deadline = .start(testing.io, "the step to begin");
    while (true) : (try stepping.tick()) {
        var now = (try listed(&l)).listing;
        defer now.deinit();
        if (now.items[0].state.info.stepping.?) break;
    }
    try testing.expectEqual(Toggle.paused, try toggled(&l, meta));
    try testing.expect(std.mem.find(u8, (try other.line()).?, "the game was paused again") != null);
    try testing.expectEqual(Toggle.resumed, try toggled(&l, meta));
    try other.send("{\"id\":1,\"cmd\":\"join\"}\n");
    _ = try other.line();
    try other.send("{\"id\":2,\"cmd\":\"panel\",\"open\":true}\n");
    _ = try other.line();
    for ([_]Toggle{ .paused, .resumed }) |want| {
        try testing.expectEqual(want, try toggled(&l, meta));
        var now = (try listed(&l)).listing;
        defer now.deinit();
        const info = now.items[0].state.info;
        try testing.expect(info.covered and info.paused);
        try testing.expectEqual(want == .paused, info.staysPaused());
    }
    in.killAll();
    try in.waitForNone();
    try testing.expectEqual(Toggle.gone, try toggled(&l, meta));
}

test "without a usable runtime directory the list says why; one still being made is dropped" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var l: Lister = .init(testing.allocator, testing.io, .{ .temui_runtime_dir = "relative" });
    defer l.deinit();
    const got = try listed(&l);
    try testing.expect(got.failed.message().len > 0);
    l.list();
}
