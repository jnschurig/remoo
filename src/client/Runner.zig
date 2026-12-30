const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const cli = @import("../cli.zig");
const time = @import("../time.zig");
const schema = @import("../config/schema.zig");
const command = @import("../control/command.zig");
const client = @import("../control/client.zig");
const ls = @import("../control/ls.zig");
const proto = @import("../control/proto.zig");
const registry = @import("../control/registry.zig");
const rundir = @import("../control/rundir.zig");
const dirs = @import("../fs/dirs.zig");
const reason = @import("../fs/reason.zig");
const text = @import("../term/text.zig");

const log = std.log.scoped(.client);

const Runner = @This();

pub const poll_ns: i96 = 5 * std.time.ns_per_ms;
const slow_poll_ns: i96 = 50 * std.time.ns_per_ms;
const slow_after_ns: i96 = std.time.ns_per_s;

const look_timeout: Io.Duration = .fromSeconds(5);

const max_kib = 256;
pub const max_text = max_kib * 1024;
const cut_note = std.fmt.comptimePrint("(cut at {d} KiB)", .{max_kib});

pub const Ticket = u32;

pub const Request = union(enum) {
    control: Control,
    ls,
    spawn: []const []const u8,
    attach: []const u8,
    look: Look,

    pub const Control = struct {
        command: command.Command,
        shown: ?registry.Id = null,
    };
};

pub const Look = union(enum) {
    sessions,
    states: []const u8,
    spaces: []const u8,

    pub fn eql(a: Look, b: Look) bool {
        if (std.meta.activeTag(a) != b) return false;
        return switch (a) {
            .sessions => true,
            .states => |s| std.mem.eql(u8, s, b.states),
            .spaces => |s| std.mem.eql(u8, s, b.spaces),
        };
    }

    pub fn dupe(l: Look, arena: Allocator) Allocator.Error!Look {
        return switch (l) {
            .sessions => .sessions,
            .states => |s| .{ .states = try arena.dupe(u8, s) },
            .spaces => |s| .{ .spaces = try arena.dupe(u8, s) },
        };
    }
};

pub const Found = struct {
    sessions: []const registry.Entry = &.{},
    states: []const proto.StateList.Named = &.{},
    spaces: []const proto.SpaceInfo = &.{},
};

pub const Result = struct {
    arena: std.heap.ArenaAllocator,
    ticket: Ticket,
    ok: bool,
    text: []const u8,
    reply: []const u8,
    session: ?registry.Metadata,
    is_shown: bool,
    found: Found = .{},

    pub fn deinit(r: *Result) void {
        r.arena.deinit();
        r.* = undefined;
    }
};

pub const Spawning = struct {
    exe: ?[]const u8 = null,
    environ: ?*const std.process.Environ.Map = null,
};

thread_safe_gpa: Allocator,
io: Io,
env: dirs.Env,
spawning: Spawning = .{},
jobs: std.ArrayList(*Job) = .empty,
last_ticket: Ticket = 0,

var orphans_alive: std.atomic.Value(u32) = .init(0);

const State = enum(u8) { running, finished, orphaned };

pub fn init(thread_safe_gpa: Allocator, io: Io, env: dirs.Env) Runner {
    return .{ .thread_safe_gpa = thread_safe_gpa, .io = io, .env = env };
}

pub fn deinit(r: *Runner) void {
    for (r.jobs.items) |job| job.orphan();
    r.jobs.deinit(r.thread_safe_gpa);
    r.* = undefined;
}

pub fn newArena(r: *const Runner) std.heap.ArenaAllocator {
    return .init(r.thread_safe_gpa);
}

pub fn start(r: *Runner, arena: *std.heap.ArenaAllocator, request: Request, now: i96) Allocator.Error!Ticket {
    try r.jobs.ensureUnusedCapacity(r.thread_safe_gpa, 1);
    const job = try r.thread_safe_gpa.create(Job);
    r.last_ticket += 1;
    job.* = .{
        .gpa = r.thread_safe_gpa,
        .io = r.io,
        .env = r.env,
        .spawning = r.spawning,
        .arena = arena.*,
        .request = request,
        .ticket = r.last_ticket,
        .started_at = now,
    };
    arena.* = undefined;
    r.jobs.appendAssumeCapacity(job);
    if (std.Thread.spawn(.{}, Job.run, .{job})) |t| t.detach() else |err| {
        log.warn("can't start a thread for a command: {t}", .{err});
        job.outcome = .{ .text = "can't start a thread" };
        job.state.store(.finished, .release);
    }
    return r.last_ticket;
}

pub fn take(r: *Runner) ?Result {
    for (r.jobs.items, 0..) |job, i| if (job.isFinished()) {
        _ = r.jobs.orderedRemove(i);
        defer job.gpa.destroy(job);
        const o = &job.outcome;
        return .{
            .arena = job.arena,
            .ticket = job.ticket,
            .ok = o.ok,
            .text = o.text,
            .reply = o.details.reply,
            .session = if (o.details.session) |m| m.* else null,
            .is_shown = o.details.is_shown,
            .found = o.found,
        };
    };
    return null;
}

pub fn forget(r: *Runner, ticket: Ticket) void {
    for (r.jobs.items, 0..) |job, i| if (job.ticket == ticket) {
        _ = r.jobs.orderedRemove(i);
        return job.orphan();
    };
}

pub fn nextDeadline(r: *const Runner, now: i96) ?i96 {
    var at: ?i96 = null;
    for (r.jobs.items) |job| {
        const wait_ns = if (job.isFinished()) 0 else if (now - job.started_at < slow_after_ns) poll_ns else slow_poll_ns;
        at = time.earliest(at, now + wait_ns);
    }
    return at;
}

pub fn anyOrphaned() bool {
    return orphans_alive.load(.acquire) > 0;
}

const Outcome = struct {
    ok: bool = false,
    text: []const u8 = "",
    details: command.Details = .{},
    found: Found = .{},
};

const Job = struct {
    gpa: Allocator,
    io: Io,
    env: dirs.Env,
    spawning: Spawning,
    arena: std.heap.ArenaAllocator,
    request: Request,
    ticket: Ticket,
    started_at: i96,
    state: std.atomic.Value(State) = .init(.running),
    outcome: Outcome = .{},

    fn run(job: *Job) void {
        job.work() catch |err| {
            job.outcome.ok = false;
            job.outcome.text = reason.of(err);
        };
        if (job.state.cmpxchgStrong(.running, .finished, .acq_rel, .acquire) == null) return;
        job.destroy();
        _ = orphans_alive.fetchSub(1, .release);
    }

    fn work(job: *Job) !void {
        const arena = job.arena.allocator();
        const o = &job.outcome;
        var out: Io.Writer.Allocating = .init(arena);
        var err: Io.Writer.Allocating = .init(arena);
        const code = switch (job.request) {
            .control => |*c| code: {
                o.details.shown = c.shown;
                break :code try command.run(arena, job.io, job.env, &c.command, &o.details, &out.writer, &err.writer);
            },
            .ls => try ls.run(job.gpa, job.io, job.env, false, &out.writer, &err.writer),
            .attach => |session| try command.reach(arena, job.io, job.env, session, &o.details, &err.writer),
            .spawn => |args| try job.spawn(arena, args, &out.writer, &err.writer),
            .look => |what| {
                o.found = try job.look(arena, what);
                o.ok = true;
                return;
            },
        };
        try addPlain(&out.writer, err.written());
        o.text = try cutLines(arena, std.mem.trimEnd(u8, out.written(), "\n"));
        o.details.reply = try cutLine(arena, o.details.reply);
        o.ok = code == 0;
    }

    fn look(job: *Job, arena: Allocator, what: Look) !Found {
        var dir = switch (try rundir.open(arena, job.io, job.env)) {
            .ok => |d| d.dir,
            .err => return .{},
        };
        defer dir.close(job.io);
        const l = try registry.list(arena, job.io, dir);
        const session = switch (what) {
            .sessions => return .{ .sessions = l.entries },
            .states, .spaces => |s| s,
        };
        const e = switch (try registry.resolve(arena, l.entries, session)) {
            .one => |e| e,
            .none, .many => return .{},
        };
        var c: client.Conn = try .open(arena, &e.meta, look_timeout);
        defer c.close();
        switch (what) {
            .sessions => unreachable,
            .states => switch (try c.call(.list_states, arena, .{})) {
                .ok => |all| return .{ .states = all.named },
                .failed => return .{},
            },
            .spaces => switch (try c.call(.memory, arena, .{})) {
                .ok => |all| return .{ .spaces = all.spaces },
                .failed => return .{},
            },
        }
    }

    fn spawn(job: *Job, arena: Allocator, args: []const []const u8, out: *Io.Writer, err: *Io.Writer) !u8 {
        const exe = job.spawning.exe orelse try std.process.executablePathAlloc(job.io, arena);
        const r = std.process.run(arena, job.io, .{
            .argv = try std.mem.concat(arena, []const u8, &.{ &.{exe}, args }),
            .environ_map = job.spawning.environ,
        }) catch |e| {
            try err.print("can't start {f}: {s}", .{ text.escaped(exe), reason.of(e) });
            return 1;
        };
        try err.writeAll(r.stderr);
        if (r.term != .exited) {
            try err.print("spawn ended before the session listened: {any}", .{r.term});
            return 1;
        }
        const id = std.mem.trimEnd(u8, r.stdout, "\r\n");
        if (r.term.exited == 0) try out.print("started session {s}\n", .{id});
        return r.term.exited;
    }

    fn isFinished(job: *const Job) bool {
        return job.state.load(.acquire) == .finished;
    }

    fn orphan(job: *Job) void {
        _ = orphans_alive.fetchAdd(1, .acq_rel);
        if (job.state.cmpxchgStrong(.running, .orphaned, .acq_rel, .acquire) == null) return;
        _ = orphans_alive.fetchSub(1, .acq_rel);
        job.destroy();
    }

    fn destroy(job: *Job) void {
        const gpa = job.gpa;
        job.arena.deinit();
        gpa.destroy(job);
    }
};

fn addPlain(w: *Io.Writer, said: []const u8) Io.Writer.Error!void {
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, said, "\r\n"), '\n');
    while (lines.next()) |with_return| {
        const line = std.mem.trimEnd(u8, with_return, "\r");
        if (std.mem.eql(u8, line, cli.try_help)) continue;
        try w.print("{s}\n", .{std.mem.cutPrefix(u8, line, "remoo: ") orelse line});
    }
}

fn cutLines(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (s.len <= max_text) return s;
    const kept = text.utf8Cut(s, max_text);
    const end = std.mem.findScalarLast(u8, kept, '\n') orelse kept.len;
    return arena.print("{s}\n" ++ cut_note, .{kept[0..end]});
}

fn cutLine(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (s.len <= max_text) return s;
    return arena.print("{s} " ++ cut_note, .{text.utf8Cut(s, max_text)});
}

pub const SpawnArgs = union(enum) {
    ok: []const []const u8,
    err: cli.Error,
};

pub fn spawnArgs(arena: Allocator, given: []const [:0]const u8, own: *const cli.Options) Allocator.Error!SpawnArgs {
    const typed = try std.mem.concat(arena, [:0]const u8, &.{ &.{"spawn"}, given });
    const asked = switch (cli.parse(typed)) {
        .ok => |o| o,
        .err => |e| return .{ .err = e },
    };
    if (asked.command != .run) return .{ .err = .{ .kind = .command_line_only, .arg = if (asked.command == .help) "--help" else "--version" } };
    for (asked.sets()) |s| if (std.mem.eql(u8, s.flag, "--verbose")) return .{ .err = .{ .kind = .command_line_only, .arg = s.flag } };

    var args: std.ArrayList([]const u8) = .empty;
    try args.append(arena, "spawn");
    if (asked.config_path == null and !asked.no_config) {
        if (own.no_config) try args.append(arena, "--no-config");
        if (own.config_path) |p| try args.appendSlice(arena, &.{ "--config", p });
    }
    for (own.sets()) |s| {
        if (!schema.keys[s.key].usedByRun(asked.run.playable)) continue;
        const given_too = for (asked.sets()) |theirs| {
            if (theirs.key == s.key) break true;
        } else false;
        if (!given_too) try args.appendSlice(arena, &.{ try arena.print("--{s}", .{schema.keys[s.key].path}), s.text });
    }
    for (given) |a| try args.append(arena, a);
    return .{ .ok = args.items };
}

const testing = std.testing;
const words = @import("../control/words.zig");
const wait = @import("../testing/wait.zig");
const Instances = @import("../testing/Instances.zig");
const test_options = @import("test_options");
const rom = test_options.testcore_rom;

fn testNow() i96 {
    return Io.Clock.awake.now(testing.io).nanoseconds;
}

fn startTyped(r: *Runner, line: []const u8, shown: ?registry.Id) !Ticket {
    var arena = r.newArena();
    errdefer arena.deinit();
    const typed = try words.split(arena.allocator(), line, null, .linux);
    const name = std.meta.stringToEnum(command.Name, typed.words[0].value).?;
    const parsed = (try command.parsePalette(arena.allocator(), name, typed.words[1..])).ok;
    return r.start(&arena, .{ .control = .{ .command = parsed.command, .shown = shown } }, testNow());
}

fn waitResult(r: *Runner) !Result {
    const d: wait.Deadline = .start(testing.io, "a command to end");
    while (true) {
        if (r.take()) |result| return result;
        try d.tick();
    }
}

pub fn waitNoOrphans() !void {
    const d: wait.Deadline = .start(testing.io, "the orphaned commands to end");
    while (anyOrphaned()) try d.tick();
}

fn expectResult(r: *Runner, ticket: Ticket, ok: bool, part: []const u8) !void {
    var result = try waitResult(r);
    defer result.deinit();
    errdefer std.debug.print("{d}, {any}: {s}\n", .{ result.ticket, result.ok, result.text });
    try testing.expectEqual(ticket, result.ticket);
    try testing.expectEqual(ok, result.ok);
    try testing.expect(std.mem.find(u8, result.text, part) != null);
}

fn waitStepping(r: *Runner) !void {
    const d: wait.Deadline = .start(testing.io, "the step to begin");
    while (true) {
        const info = try startTyped(r, "info @bot", null);
        var result = try waitResult(r);
        defer result.deinit();
        try testing.expectEqual(info, result.ticket);
        if (std.mem.find(u8, result.text, "\nframe    0\n") == null) return;
        try d.tick();
    }
}

test "a command, a refusal, and a session that isn't there" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const id = try in.start(&.{ "--rom", rom, "--paused", "--name", "bot" });
    var r: Runner = .init(testing.allocator, testing.io, in.env());
    defer r.deinit();
    try testing.expectEqual(null, r.nextDeadline(0));
    try testing.expect(r.take() == null);

    const stepped = try startTyped(&r, "step @bot 5", null);
    {
        var result = try waitResult(&r);
        defer result.deinit();
        try testing.expect(result.ok and !result.is_shown);
        try testing.expectEqual(stepped, result.ticket);
        try testing.expectEqualStrings("frame 5", result.text);
        try testing.expectEqualStrings("{\"id\":2,\"ok\":true,\"result\":{\"frame\":5}}", result.reply);
        try testing.expectEqualStrings(&id, result.session.?.id);
        try testing.expectEqualStrings("bot", result.session.?.name.?);
    }
    {
        _ = try startTyped(&r, "save-state @bot 1", null);
        var result = try waitResult(&r);
        defer result.deinit();
        try testing.expect(!result.ok);
        try testing.expectStringStartsWith(result.text, &id);
        try testing.expect(std.mem.find(u8, result.text, "no save directory") != null);
        try testing.expect(std.mem.find(u8, result.reply, "\"ok\":false") != null);
    }
    const missing = try startTyped(&r, "info @gone", null);
    try expectResult(&r, missing, false, "no instance 'gone'; running: ");

    var arena = r.newArena();
    const listed = try r.start(&arena, .ls, testNow());
    try expectResult(&r, listed, true, "bot");
    arena = r.newArena();
    const reached = try r.start(&arena, .{ .attach = "bot" }, testNow());
    {
        var result = try waitResult(&r);
        defer result.deinit();
        try testing.expect(result.ok);
        try testing.expectEqual(reached, result.ticket);
        try testing.expectEqualStrings(&id, result.session.?.id);
    }
    arena = r.newArena();
    const unreached = try r.start(&arena, .{ .attach = "gone" }, testNow());
    try expectResult(&r, unreached, false, "no instance 'gone'");
}

test "kill leaves the session shown to the caller, and ends any other" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const id = try in.start(&.{ "--rom", rom, "--paused", "--name", "bot" });
    var r: Runner = .init(testing.allocator, testing.io, in.env());
    defer r.deinit();
    {
        _ = try startTyped(&r, "kill @bot", id);
        var result = try waitResult(&r);
        defer result.deinit();
        try testing.expect(result.ok and result.is_shown);
        try testing.expectEqualStrings("", result.text);
    }
    const alive = try startTyped(&r, "info @bot", id);
    try expectResult(&r, alive, true, "paused");
    const killed = try startTyped(&r, "kill @bot", "zzzzzz".*);
    try expectResult(&r, killed, true, "killed at frame 0");
    try in.waitForNone();
    const gone = try startTyped(&r, "info @bot", null);
    try expectResult(&r, gone, false, "no instance 'bot': none are running");
}

test "a long step holds up no other command, and a pause ends it" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    _ = try in.start(&.{ "--rom", rom, "--paused", "--name", "bot" });
    var r: Runner = .init(testing.allocator, testing.io, in.env());
    defer r.deinit();
    const step = try startTyped(&r, "step @bot 1000000", null);
    try waitStepping(&r);
    const pause = try startTyped(&r, "pause @bot", null);
    var seen: [2]bool = @splat(false);
    for (0..2) |_| {
        var result = try waitResult(&r);
        defer result.deinit();
        const is_step = result.ticket == step;
        try testing.expect(is_step or result.ticket == pause);
        seen[@intFromBool(is_step)] = true;
        try testing.expectEqual(!is_step, result.ok);
        if (is_step) try testing.expect(std.mem.find(u8, result.text, "paused again before the step's last frame") != null);
    }
    try testing.expectEqual([2]bool{ true, true }, seen);
}

test "a step ends when its session does" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    _ = try in.start(&.{ "--rom", rom, "--paused", "--name", "bot" });
    var r: Runner = .init(testing.allocator, testing.io, in.env());
    defer r.deinit();
    const step = try startTyped(&r, "step @bot 1000000", null);
    try waitStepping(&r);
    in.killAll();
    try expectResult(&r, step, false, "exits before the step's last frame");
}

test "a command still running is left to free itself; the look for its result slows down" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    _ = try in.start(&.{ "--rom", rom, "--paused", "--name", "bot" });
    {
        var r: Runner = .init(testing.allocator, testing.io, in.env());
        defer r.deinit();
        const step = try startTyped(&r, "step @bot 1000000", null);
        const from = r.jobs.items[0].started_at;
        try testing.expectEqual(from + poll_ns, r.nextDeadline(from).?);
        try testing.expectEqual(from + slow_after_ns + slow_poll_ns, r.nextDeadline(from + slow_after_ns).?);
        r.forget(step);
        try testing.expectEqual(null, r.nextDeadline(from));
        try testing.expect(anyOrphaned());
        _ = try startTyped(&r, "step @bot 1000000", null);
    }
    try testing.expect(anyOrphaned());
    in.killAll();
    try waitNoOrphans();
}

test "spawn starts a session, and says why it can't" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    var environ = try in.environ();
    defer environ.deinit();
    var r: Runner = .init(testing.allocator, testing.io, in.env());
    defer r.deinit();
    r.spawning = .{ .exe = test_options.remoo_exe, .environ = &environ };
    const own: cli.Options = .{ .no_config = true };
    const core = try testing.allocator.dupeSentinel(u8, test_options.test_core_path, 0);
    defer testing.allocator.free(core);
    const game = try testing.allocator.dupeSentinel(u8, rom, 0);
    defer testing.allocator.free(game);
    const args = [_][:0]const u8{ "--core", core, "--paused", "--name", "bot", "--rom", game };

    var arena = r.newArena();
    const started = try r.start(&arena, .{ .spawn = (try spawnArgs(arena.allocator(), &args, &own)).ok }, testNow());
    {
        var result = try waitResult(&r);
        defer result.deinit();
        errdefer std.debug.print("{s}\n", .{result.text});
        try testing.expectEqual(started, result.ticket);
        try testing.expect(result.ok);
        var l = try in.list();
        defer l.deinit();
        try testing.expectEqual(1, l.entries.len);
        const said = "started session ".* ++ l.entries[0].id;
        try testing.expectStringStartsWith(result.text, &said);
    }
    arena = r.newArena();
    const again = try r.start(&arena, .{ .spawn = (try spawnArgs(arena.allocator(), &args, &own)).ok }, testNow());
    var result = try waitResult(&r);
    defer result.deinit();
    try testing.expectEqual(again, result.ticket);
    try testing.expect(!result.ok);
    try testing.expectStringEndsWith(result.text, "\nanother instance is already named 'bot'");
}

fn expectSpawn(own: []const [:0]const u8, given: []const [:0]const u8, expected: []const []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const opts = cli.parse(own).ok;
    const got = (try spawnArgs(arena.allocator(), given, &opts)).ok;
    try testing.expectEqual(expected.len, got.len);
    for (expected, got) |e, g| try testing.expectEqualStrings(e, g);
}

test "spawnArgs: passes on what this remoo was started with, unless it is given" {
    try expectSpawn(&.{}, &.{ "--rom", "g" }, &.{ "spawn", "--rom", "g" });
    const own = [_][:0]const u8{ "--saves.dir", "/s", "--saves.resume=false", "--cores.buildbot_url", "http://x", "-v", "--config", "c.lua", "--audio.volume", "5", "--speed", "2" };
    try expectSpawn(&own, &.{ "--rom", "g" }, &.{ "spawn", "--config", "c.lua", "--saves.dir", "/s", "--cores.buildbot_url", "http://x", "--log.level", "debug", "--rom", "g" });
    try expectSpawn(&own, &.{ "--rom", "g", "--playable", "--log.level", "warn", "--no-config" }, &.{
        "spawn",      "--saves.dir", "/s",   "--saves.resume", "false", "--cores.buildbot_url", "http://x", "--rom", "g",
        "--playable", "--log.level", "warn", "--no-config",
    });
    try expectSpawn(&.{ "play", "x", "--no-config" }, &.{ "--rom", "g" }, &.{ "spawn", "--no-config", "--rom", "g" });
    try expectSpawn(&.{"--no-config"}, &.{ "--rom", "g", "--config", "d.lua" }, &.{ "spawn", "--rom", "g", "--config", "d.lua" });
}

test "spawnArgs: mistakes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { []const [:0]const u8, []const u8 }{
        .{ &.{}, "spawn requires '--rom'" },
        .{ &.{ "--rom", "g", "--help" }, "'--help' is only for the command line" },
        .{ &.{ "--rom", "g", "-v" }, "'--verbose' is only for the command line" },
        .{ &.{ "--rom", "g", "--overlay" }, "option '--overlay' is only valid with 'play', 'attach' or bare 'remoo'" },
        .{ &.{ "--rom", "g", "bot" }, "unexpected argument 'bot'" },
    }) |c| {
        const got = try spawnArgs(arena.allocator(), c[0], &.{});
        var buf: [256]u8 = undefined;
        var w: Io.Writer = .fixed(&buf);
        try got.err.message(&w);
        try testing.expectEqualStrings(c[1], w.buffered());
    }
}

test "what the command line says, without what only fits there" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try addPlain(&out.writer, "remoo: warning: x\r\nplain\nremoo: no\n" ++ cli.try_help ++ "\n");
    try testing.expectEqualStrings("warning: x\nplain\nno\n", out.written());
    out.clearRetainingCapacity();
    try addPlain(&out.writer, "");
    try testing.expectEqualStrings("", std.mem.trimEnd(u8, out.written(), "\n"));
}

test "a long answer is cut, and says so" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const line = "0123456789abcde\n";
    const long = try arena.alloc(u8, max_text + line.len);
    for (long, 0..) |*c, i| c.* = line[i % line.len];
    const whole = long[0..max_text];
    try testing.expectEqualStrings(whole, try cutLines(arena, whole));
    const cut = try cutLines(arena, long);
    try testing.expectStringEndsWith(cut, "e\n(cut at 256 KiB)");
    try testing.expect(cut.len <= max_text + cut_note.len + 1);
    @memset(long, 'x');
    try testing.expectStringEndsWith(try cutLines(arena, long), "x\n(cut at 256 KiB)");
    try testing.expectStringEndsWith(try cutLine(arena, long), "x (cut at 256 KiB)");
}
