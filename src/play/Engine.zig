const std = @import("std");
const time = @import("../time.zig");
const host = @import("../libretro/host.zig");
const Pacer = @import("Pacer.zig");
const Stats = @import("Stats.zig");
const InputQueue = @import("../control/InputQueue.zig");

const log = std.log.scoped(.play);

pub const Speed = Pacer.Speed;

const Engine = @This();

pub const Config = struct {
    speed: Speed = .normal,
    paused: bool = false,
};

pub const Command = union(enum) {
    pause,
    @"resume",
    step,
    step_n: u64,
    set_speed: Speed,
    faster,
    slower,
    reset_speed,
    reset,
};

pub const Hook = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque, ran: Ran) void,
};

pub const Ran = struct {
    number: u64,
    samples: []const i16,
    position: u64,
};

const fallback_fps = 60;

clock: time.Clock,
pacer: Pacer,
stats_: Stats,
frame_seq: u64 = 0,
frame_number: u64 = 0,
frame_limit: ?u64 = null,
socket_input: InputQueue.Ports = @splat(@splat(false)),
client_input: InputQueue.Ports = @splat(@splat(false)),
queue: ?*InputQueue = null,
after_frame: ?Hook = null,
sound_position: u64 = 0,

pub fn init(clock: time.Clock, config: Config) Engine {
    const now = clock.now();
    var fps = host.avInfo().timing.fps;
    if (!(fps > 0) or !std.math.isFinite(fps)) {
        log.warn("core reports {d} fps; pacing at {d}", .{ fps, fallback_fps });
        fps = fallback_fps;
    }
    return .{
        .clock = clock,
        .pacer = .init(fps, config.speed, config.paused, now),
        .stats_ = .init(now),
    };
}

pub fn apply(e: *Engine, cmd: Command, now: i96) void {
    const p = &e.pacer;
    switch (cmd) {
        .pause => p.pause(),
        .@"resume" => p.resumeAt(now),
        .step => p.stepN(1),
        .step_n => |n| p.stepN(n),
        .set_speed => |s| p.setSpeed(s, now),
        .faster => p.setSpeed(p.speed.faster(), now),
        .slower => p.setSpeed(p.speed.slower(), now),
        .reset_speed => p.setSpeed(.normal, now),
        .reset => {
            log.info("reset", .{});
            host.reset();
        },
    }
}

pub fn tick(e: *Engine, now: i96, budget_ns: u64) error{OutOfMemory}!u64 {
    const rebases = e.pacer.rebases;
    const due = @min(e.pacer.due(now), e.framesLeft());
    if (e.pacer.rebases != rebases) {
        e.stats_.rebased();
        log.info("fell more than {d} ms behind; schedule re-based ({d} so far)", .{
            @divTrunc(Pacer.max_lag_ns, std.time.ns_per_ms), e.pacer.rebases,
        });
    }
    var ran: u64 = 0;
    var end = now;
    while (ran < due) {
        try e.runOne();
        ran += 1;
        end = e.clock.now();
        if (end - now >= @as(i96, budget_ns)) break;
    }
    e.pacer.ran(ran);
    if (ran > 0) e.stats_.emulated(end, ran);
    return ran;
}

fn framesLeft(e: *const Engine) u64 {
    const limit = e.frame_limit orelse return std.math.maxInt(u64);
    return limit -| e.frame_number;
}

pub fn limitReached(e: *const Engine) bool {
    return e.framesLeft() == 0;
}

fn runOne(e: *Engine) error{OutOfMemory}!void {
    if (e.queue) |q| q.take(e.frame_number + 1, &e.socket_input);
    const samples = try e.runCore();
    e.frame_number += 1;
    if (e.after_frame) |h| h.run(h.ctx, .{ .number = e.frame_number, .samples = samples, .position = e.sound_position });
    e.sound_position += samples.len / 2;
}

fn runCore(e: *Engine) error{OutOfMemory}![]const i16 {
    for (e.socket_input, e.client_input, 0..) |socket, clients, port| {
        var b = socket;
        for (&b, clients) |*down, held| down.* = down.* or held;
        host.setInput(@intCast(port), b);
    }
    try host.runFrame();
    e.frame_seq += 1;
    return host.drainAudio();
}

pub fn preview(e: *Engine) error{OutOfMemory}!void {
    _ = try e.runCore();
}

pub fn nextDeadline(e: *const Engine, now: i96) ?i96 {
    if (e.limitReached()) return null;
    if (e.pacer.step_credit > 0) return now;
    return e.pacer.nextDeadline();
}

pub fn frame(_: *const Engine) host.Frame {
    return host.frame();
}

pub fn frameSeq(e: *const Engine) u64 {
    return e.frame_seq;
}

pub fn aspect(_: *const Engine) ?f64 {
    const a: f64 = host.avInfo().geometry.aspect_ratio;
    return if (a > 0 and std.math.isFinite(a)) a else null;
}

pub fn stats(e: *Engine) *Stats {
    return &e.stats_;
}

pub fn speed(e: *const Engine) Speed {
    return e.pacer.speed;
}

pub fn paused(e: *const Engine) bool {
    return e.pacer.paused;
}

const testing = std.testing;
const ns_per_s = std.time.ns_per_s;

const FakeClock = time.FakeClock;

const testcore = @import("testcore_spec");
const lr = @import("libretro");

fn coreFrames() u32 {
    return testcore.sramFrames(host.memory(lr.RETRO_MEMORY_SAVE_RAM).?);
}

pub fn coreButtons(port: u1) u16 {
    return testcore.sramButtons(host.memory(lr.RETRO_MEMORY_SAVE_RAM).?, port);
}

pub const no_budget = std.math.maxInt(u64);

test "N steps while paused advance the core's frame counter by exactly N" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var fc: FakeClock = .{};
    var e: Engine = .init(fc.clock(), .{ .paused = true });
    try testing.expectEqual(0, try e.tick(fc.t, no_budget));
    const before = coreFrames();
    for (0..7) |_| {
        e.apply(.step, fc.t);
        try testing.expectEqual(1, try e.tick(fc.t, no_budget));
        try testing.expectEqual(0, try e.tick(fc.t, no_budget));
    }
    try testing.expectEqual(before + 7, coreFrames());
    try testing.expectEqual(7, e.frameSeq());
    try testing.expectEqual(null, e.nextDeadline(fc.t));
}

test "reset starts the test core over from its SRAM and keeps the pause" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var fc: FakeClock = .{};
    var e: Engine = .init(fc.clock(), .{ .paused = true });
    for (0..5) |_| {
        e.apply(.step, fc.t);
        _ = try e.tick(fc.t, no_budget);
    }
    const before = coreFrames();
    try testing.expect(before >= 5);
    testcore.setSramFrames(host.memory(lr.RETRO_MEMORY_SAVE_RAM).?, 40);
    e.apply(.reset, fc.t);
    try testing.expect(e.paused());
    e.apply(.step, fc.t);
    try testing.expectEqual(1, try e.tick(fc.t, no_budget));
    try testing.expectEqual(41, coreFrames());
    try testing.expect(e.paused());
}

test "one simulated second at 1x runs 60 frames" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var fc: FakeClock = .{ .t = 10 * ns_per_s };
    var e: Engine = .init(fc.clock(), .{});
    const end = fc.t + ns_per_s;
    var now = fc.t;
    while (now < end) {
        _ = try e.tick(now, no_budget);
        now = e.nextDeadline(now).?;
    }
    try testing.expectEqual(60, e.frameSeq());
    try testing.expectEqual(60, e.stats().totals.emulated);
    try testing.expectEqual(0, e.stats().rebases);
    try testing.expectEqual(null, e.aspect());
}

test "unthrottled stops at the budget" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var fc: FakeClock = .{ .per_read = std.time.ns_per_ms };
    var e: Engine = .init(fc.clock(), .{ .speed = .max });
    try testing.expectEqual(null, e.nextDeadline(fc.t));
    try testing.expectEqual(16, try e.tick(fc.t, 16 * std.time.ns_per_ms));
}

test "a catch-up burst cut by the budget goes on in the next tick" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var fc: FakeClock = .{};
    var e: Engine = .init(fc.clock(), .{});
    _ = try e.tick(fc.t, no_budget);
    fc.per_read = std.time.ns_per_ms;
    const now = e.nextDeadline(fc.t).? + 90 * std.time.ns_per_ms;
    fc.t = now;
    try testing.expectEqual(3, try e.tick(now, 3 * std.time.ns_per_ms));
    try testing.expectEqual(3, try e.tick(fc.t, no_budget));
    try testing.expectEqual(0, e.stats().rebases);
}

test "pause runs nothing; a long stall is counted as a re-base" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var fc: FakeClock = .{};
    var e: Engine = .init(fc.clock(), .{});
    _ = try e.tick(0, no_budget);
    e.apply(.pause, 0);
    try testing.expect(e.paused());
    try testing.expectEqual(0, try e.tick(5 * ns_per_s, no_budget));
    e.apply(.@"resume", 5 * ns_per_s);
    try testing.expectEqual(1, try e.tick(5 * ns_per_s, no_budget));
    try testing.expectEqual(0, e.stats().rebases);
    try testing.expectEqual(1, try e.tick(5 * ns_per_s + 200 * std.time.ns_per_ms, no_budget));
    try testing.expectEqual(1, e.stats().rebases);
}

test "speed commands walk the ladder" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var fc: FakeClock = .{};
    var e: Engine = .init(fc.clock(), .{ .speed = .{ .x = 3 } });
    e.apply(.faster, 0);
    try testing.expect(e.speed().eql(.{ .x = 4 }));
    e.apply(.slower, 0);
    e.apply(.slower, 0);
    try testing.expect(e.speed().eql(.{ .x = 1 }));
    e.apply(.{ .set_speed = .max }, 0);
    try testing.expect(e.speed().eql(.max));
    e.apply(.reset_speed, 0);
    try testing.expect(e.speed().eql(.normal));
}

test "clients' buttons reach their port on the next frame and stay until changed" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var fc: FakeClock = .{};
    var e: Engine = .init(fc.clock(), .{ .paused = true });
    const a = lr.RETRO_DEVICE_ID_JOYPAD_A;
    const up = lr.RETRO_DEVICE_ID_JOYPAD_UP;
    e.client_input[0][a] = true;
    e.client_input[0][up] = true;
    for (0..2) |_| {
        try testing.expectEqual(bit(a) | bit(up), try stepOnce(&e));
        try testing.expectEqual(0, coreButtons(1));
    }
    e.client_input = @splat(@splat(false));
    e.client_input[1][a] = true;
    try testing.expectEqual(0, try stepOnce(&e));
    try testing.expectEqual(bit(a), coreButtons(1));
    e.client_input = @splat(@splat(false));
    _ = try stepOnce(&e);
    try testing.expectEqual(0, coreButtons(1));
}

fn bit(id: u4) u16 {
    return @as(u16, 1) << id;
}

fn pressed(id: u4) host.Buttons {
    var b: host.Buttons = @splat(false);
    b[id] = true;
    return b;
}

fn stepOnce(e: *Engine) !u16 {
    e.apply(.step, 0);
    try testing.expectEqual(1, try e.tick(0, no_budget));
    return coreButtons(0);
}

test "queued input reaches the core on its frame, not before, whatever the order it came in" {
    const gpa = testing.allocator;
    try host.loadTestCore(&.{});
    defer host.unload();
    var fc: FakeClock = .{};
    var e: Engine = .init(fc.clock(), .{ .paused = true });
    var q: InputQueue = .{};
    defer q.deinit(gpa);
    e.queue = &q;
    const a = lr.RETRO_DEVICE_ID_JOYPAD_A;
    const b = lr.RETRO_DEVICE_ID_JOYPAD_B;
    try q.put(gpa, e.frame_number, 0, @splat(false), 6);
    try q.put(gpa, e.frame_number, 0, pressed(a), 3);
    try q.put(gpa, e.frame_number, 0, pressed(b), 5);
    for ([_]u16{ 0, 0, bit(a), bit(a), bit(b), 0, 0 }, 1..) |want, n| {
        try testing.expectEqual(want, try stepOnce(&e));
        try testing.expectEqual(n, e.frame_number);
    }
    try testing.expectError(error.FrameInPast, q.put(gpa, e.frame_number, 0, pressed(a), 7));
}

test "the clients' and the script's buttons add up; neither clears the other" {
    const gpa = testing.allocator;
    try host.loadTestCore(&.{});
    defer host.unload();
    var fc: FakeClock = .{};
    var e: Engine = .init(fc.clock(), .{ .paused = true });
    var q: InputQueue = .{};
    defer q.deinit(gpa);
    e.queue = &q;
    const a = lr.RETRO_DEVICE_ID_JOYPAD_A;
    const up = lr.RETRO_DEVICE_ID_JOYPAD_UP;
    e.client_input[0] = pressed(up);
    try q.put(gpa, 0, 0, pressed(a), null);
    try testing.expectEqual(bit(a) | bit(up), try stepOnce(&e));
    e.client_input[0] = @splat(false);
    try testing.expectEqual(bit(a), try stepOnce(&e));
    e.client_input[0] = pressed(up);
    try q.put(gpa, e.frame_number, 0, @splat(false), null);
    try testing.expectEqual(bit(up), try stepOnce(&e));
}

test "preview counts no frame and leaves queued input for the next one" {
    const gpa = testing.allocator;
    try host.loadTestCore(&.{});
    defer host.unload();
    var fc: FakeClock = .{};
    var e: Engine = .init(fc.clock(), .{ .paused = true });
    var q: InputQueue = .{};
    defer q.deinit(gpa);
    e.queue = &q;
    const a = lr.RETRO_DEVICE_ID_JOYPAD_A;
    _ = try stepOnce(&e);
    try q.put(gpa, e.frame_number, 0, pressed(a), null);
    const seq = e.frameSeq();
    try e.preview();
    try testing.expectEqual(0, coreButtons(0));
    try testing.expectEqual(seq + 1, e.frameSeq());
    try testing.expectEqual(1, e.frame_number);
    try testing.expectEqual(1, q.len());
    try testing.expectEqual(bit(a), try stepOnce(&e));
}

test "a reset and loading a state leave the frame number" {
    const gpa = testing.allocator;
    try host.loadTestCore(&.{});
    defer host.unload();
    var fc: FakeClock = .{};
    var e: Engine = .init(fc.clock(), .{ .paused = true });
    _ = try stepOnce(&e);
    const state = try gpa.alloc(u8, host.serializeSize());
    defer gpa.free(state);
    try host.serialize(state);
    for (0..3) |_| _ = try stepOnce(&e);
    try host.unserialize(state);
    try testing.expectEqual(4, e.frame_number);
    e.apply(.reset, 0);
    try testing.expectEqual(4, e.frame_number);
}

test "a step cut by the budget is due now until its credit is used" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var fc: FakeClock = .{ .per_read = ms };
    var e: Engine = .init(fc.clock(), .{ .paused = true });
    try testing.expectEqual(null, e.nextDeadline(fc.t));
    e.apply(.{ .step_n = 10 }, fc.t);
    var ticks: usize = 0;
    while (e.nextDeadline(fc.t)) |at| : (ticks += 1) {
        try testing.expectEqual(fc.t, at);
        try testing.expect(try e.tick(fc.t, 4 * ms) > 0);
    }
    try testing.expectEqual(3, ticks);
    try testing.expectEqual(10, e.frame_number);
    try testing.expect(e.paused());

    e.apply(.{ .step_n = 10 }, fc.t);
    _ = try e.tick(fc.t, 4 * ms);
    e.apply(.pause, fc.t);
    try testing.expectEqual(null, e.nextDeadline(fc.t));
    try testing.expectEqual(14, e.frame_number);
}

test "nothing runs past the frame limit: unthrottled, at 1x, or stepping" {
    try host.loadTestCore(&.{});
    defer host.unload();
    const configs = [_]Config{ .{ .speed = .max }, .{}, .{ .paused = true } };
    for (configs) |cfg| {
        var fc: FakeClock = .{};
        var e: Engine = .init(fc.clock(), cfg);
        e.frame_limit = 5;
        if (cfg.paused) e.apply(.{ .step_n = 100 }, 0);
        var ran: u64 = 0;
        for (0..20) |_| {
            try testing.expectEqual(ran == 5, e.limitReached());
            ran += try e.tick(fc.t, no_budget);
            fc.t += 16_666_667;
        }
        try testing.expectEqual(5, ran);
        try testing.expectEqual(5, e.frame_number);
        try testing.expect(e.limitReached());
        try testing.expectEqual(null, e.nextDeadline(fc.t));
    }
}

const HookLog = struct {
    calls: u64 = 0,
    in_step: bool = true,
    core_offset: u32 = 0,
    position: u64 = 0,

    fn hook(l: *HookLog) Hook {
        return .{ .ctx = l, .run = note };
    }

    fn note(ctx: *anyopaque, ran: Ran) void {
        const l: *HookLog = @ptrCast(@alignCast(ctx));
        l.calls += 1;
        if (ran.number != l.calls or coreFrames() != ran.number + l.core_offset) l.in_step = false;
        if (ran.position != l.position or ran.samples.len != 2 * testcore.audio_frames) l.in_step = false;
        l.position += ran.samples.len / 2;
    }

    fn expectFrames(l: *const HookLog, n: u64) !void {
        try testing.expectEqual(n, l.calls);
        try testing.expect(l.in_step);
    }
};

test "the after-frame hook runs once per frame, before the next: 1x, unthrottled and by step" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var fc: FakeClock = .{};
    var l: HookLog = .{ .core_offset = coreFrames() };
    var e: Engine = .init(fc.clock(), .{});
    e.after_frame = l.hook();
    while (fc.t < ns_per_s) {
        _ = try e.tick(fc.t, no_budget);
        fc.t = e.nextDeadline(fc.t).?;
    }
    try l.expectFrames(60);

    e.apply(.{ .set_speed = .max }, fc.t);
    fc.per_read = ms;
    try testing.expectEqual(16, try e.tick(fc.t, 16 * ms));
    try l.expectFrames(76);

    fc.per_read = 0;
    e.apply(.pause, fc.t);
    _ = try e.tick(fc.t, no_budget);
    try l.expectFrames(76);
    e.apply(.{ .step_n = 5 }, fc.t);
    try testing.expectEqual(5, try e.tick(fc.t, no_budget));
    try l.expectFrames(81);
    try testing.expectEqual(81, e.frame_number);
}

test "preview doesn't run the after-frame hook" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var fc: FakeClock = .{};
    var l: HookLog = .{ .core_offset = coreFrames() };
    var e: Engine = .init(fc.clock(), .{ .paused = true });
    e.after_frame = l.hook();
    _ = try stepOnce(&e);
    try e.preview();
    try l.expectFrames(1);
    l.core_offset += 1;
    _ = try stepOnce(&e);
    try l.expectFrames(2);
}

const ms = std.time.ns_per_ms;
