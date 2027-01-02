const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Analog = @import("Analog.zig");
const Events = @import("../play/Events.zig");
const Numbered = @import("Numbered.zig");
const Ports = @import("Ports.zig");
const VirtualPad = @import("VirtualPad.zig");
const Warnings = @import("Warnings.zig");
const input = @import("input.zig");
const linux_devices = @import("linux_devices.zig");
const mappings = @import("mappings.zig");
const sdl = @import("sdl.zig");
const text = @import("../term/text.zig");

const log = std.log.scoped(.gamepad);

const Reader = @This();

job: *Job,

const fast_poll: Io.Duration = .fromMilliseconds(2);
const unused_poll: Io.Duration = .fromMilliseconds(16);
const slow_poll: Io.Duration = .fromMilliseconds(250);
const settle_time: Io.Duration = .fromMilliseconds(250);
const devices_check_ns = std.time.ns_per_s;
const reopen_time: Io.Duration = .fromSeconds(2);
pub const max_pads = 16;

var orphans_alive: std.atomic.Value(u32) = .init(0);

pub const Source = union(enum) {
    hardware,
    none,
    fifo: []const u8,

    pub const env_name = "REMOO_TEST_GAMEPADS";
    pub const default: Source = if (builtin.is_test) .none else .hardware;

    pub fn fromEnv(value: ?[]const u8) Source {
        const v = value orelse return default;
        if (v.len == 0) return default;
        return if (std.mem.eql(u8, v, "none")) .none else .{ .fifo = v };
    }
};

pub const Options = struct {
    source: Source = .default,
    thresholds: Analog.Thresholds = .{},
    mappings_path: ?[]const u8 = null,
    waker: ?Events.Waker = null,
    active: bool = false,
    settle: ?Io.Duration = null,
    queue_len: usize = 256,
    stop_within: Io.Duration = .fromMilliseconds(250),
    startFn: *const fn (sdl.Hardware) sdl.Error!void = sdl.start,
    reopen: Io.Duration = reopen_time,
    openFn: OpenFn = sdl.Device.open,
};

const OpenFn = *const fn (sdl.Found) sdl.Error!sdl.Device;

pub const Event = union(enum) {
    connected: struct { pad: sdl.Id, identity: Ports.Identity },
    disconnected: sdl.Id,
    input: InputEvent,
    first_scan_done,
    warning: Warnings.Text,

    pub const InputEvent = struct {
        pad: sdl.Id,
        input: input.Input,
        change: Change,
    };

    pub const Change = enum {
        pressed,
        already_held,
        released,
    };
};

pub fn start(thread_safe_gpa: Allocator, io: Io, opts: Options) (Allocator.Error || std.Thread.SpawnError)!Reader {
    const job = try thread_safe_gpa.create(Job);
    errdefer thread_safe_gpa.destroy(job);
    var arena: std.heap.ArenaAllocator = .init(thread_safe_gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const events = try a.alloc(Event, opts.queue_len);
    const mappings_path = if (opts.mappings_path) |p| try a.dupe(u8, p) else null;
    const fifo_path = if (opts.source == .fifo) try a.dupeSentinel(u8, opts.source.fifo, 0) else null;
    job.* = .{
        .gpa = thread_safe_gpa,
        .io = io,
        .arena = arena,
        .hardware = if (opts.source == .hardware) .real else .virtual_only,
        .fifo_path = fifo_path,
        .thresholds = opts.thresholds,
        .mappings_path = mappings_path,
        .settle_ns = (opts.settle orelse if (opts.source == .hardware) settle_time else Io.Duration.zero).nanoseconds,
        .stop_within = opts.stop_within,
        .startFn = opts.startFn,
        .reopen_ns = opts.reopen.nanoseconds,
        .openFn = opts.openFn,
        .active = .init(opts.active),
        .queue = .{ .events = events },
        .waker = opts.waker,
    };
    job.thread = try std.Thread.spawn(.{}, Job.run, .{job});
    return .{ .job = job };
}

pub fn setActive(r: Reader, active: bool) void {
    if (r.job.active.swap(active, .acq_rel) == active) return;
    if (!active) r.job.paused.store(true, .release);
    r.job.nudge.set(r.job.io);
}

pub fn next(r: Reader) ?Event {
    r.job.mutex.lockUncancelable(r.job.io);
    defer r.job.mutex.unlock(r.job.io);
    return r.job.queue.pop();
}

pub fn stop(r: Reader) void {
    const job = r.job;
    job.mutex.lockUncancelable(job.io);
    job.waker = null;
    job.mutex.unlock(job.io);
    job.stopping.store(true, .release);
    job.nudge.set(job.io);
    job.ended.waitTimeout(job.io, .{ .duration = .{ .raw = job.stop_within, .clock = .awake } }) catch {};
    const thread = job.thread;
    if (!job.ended.isSet()) {
        _ = orphans_alive.fetchAdd(1, .acq_rel);
        if (job.state.cmpxchgStrong(.running, .orphaned, .acq_rel, .acquire) == null) {
            log.warn("the gamepad thread is stuck; leaving it behind", .{});
            thread.detach();
            return;
        }
        _ = orphans_alive.fetchSub(1, .acq_rel);
    }
    thread.join();
    job.destroy();
}

pub fn anyOrphaned() bool {
    return orphans_alive.load(.acquire) > 0;
}

const Queue = struct {
    events: []Event,
    first: usize = 0,
    len: usize = 0,

    fn push(q: *Queue, event: Event) error{Full}!void {
        if (q.len == q.events.len) return error.Full;
        q.events[(q.first + q.len) % q.events.len] = event;
        q.len += 1;
    }

    fn pop(q: *Queue) ?Event {
        if (q.len == 0) return null;
        const event = q.events[q.first];
        q.first = (q.first + 1) % q.events.len;
        q.len -= 1;
        return event;
    }
};

const State = enum(u8) { running, finished, orphaned };

const Job = struct {
    gpa: Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    hardware: sdl.Hardware,
    fifo_path: ?[:0]const u8,
    thresholds: Analog.Thresholds,
    mappings_path: ?[]const u8,
    settle_ns: i96,
    stop_within: Io.Duration,
    startFn: *const fn (sdl.Hardware) sdl.Error!void,
    reopen_ns: i96,
    openFn: OpenFn,
    thread: std.Thread = undefined,

    active: std.atomic.Value(bool),
    paused: std.atomic.Value(bool) = .init(false),
    stopping: std.atomic.Value(bool) = .init(false),
    nudge: Io.Event = .unset,
    ended: Io.Event = .unset,
    state: std.atomic.Value(State) = .init(.running),

    mutex: Io.Mutex = .init,
    queue: Queue,
    waker: ?Events.Waker,
    warnings: Warnings = .{},

    fn run(job: *Job) void {
        job.work();
        job.ended.set(job.io);
        if (job.state.cmpxchgStrong(.running, .finished, .acq_rel, .acquire) == null) return;
        job.destroy();
        _ = orphans_alive.fetchSub(1, .release);
    }

    fn destroy(job: *Job) void {
        const gpa = job.gpa;
        job.arena.deinit();
        gpa.destroy(job);
    }

    fn now(job: *const Job) i96 {
        return Io.Clock.awake.now(job.io).nanoseconds;
    }

    fn work(job: *Job) void {
        const began = job.now();
        defer sdl.stop();
        job.startFn(job.hardware) catch {
            job.warnings.add("Gamepads are off: {s}", .{sdl.lastError()});
            return job.deliver(null);
        };
        log.debug("SDL started in {d} us", .{@divFloor(job.now() - began, std.time.ns_per_us)});
        if (job.stopping.load(.acquire)) return;
        if (job.mappings_path) |p| mappings.load(job.io, job.gpa, p, &job.warnings);
        var fifo: ?VirtualPad.Fifo = if (job.fifo_path) |p| VirtualPad.Fifo.open(p) catch blk: {
            log.warn("test gamepads: cannot open {s}", .{p});
            break :blk null;
        } else null;
        defer if (fifo) |*f| f.close();
        if (fifo) |*f| _ = f.runLine();
        job.poll(&fifo);
    }

    fn poll(job: *Job, fifo: *?VirtualPad.Fifo) void {
        var pads: Pads = .{ .thresholds = job.thresholds, .settle_ns = job.settle_ns, .reopen_ns = job.reopen_ns, .openFn = job.openFn, .warnings = &job.warnings };
        defer pads.close();
        var devices: linux_devices.Watch = .{ .io = job.io, .warnings = &job.warnings };
        var devices_at: i96 = job.now();
        var was_active = false;
        while (!job.stopping.load(.acquire)) {
            job.nudge.reset();
            const paused = job.paused.swap(false, .acq_rel);
            const active = !paused and job.active.load(.acquire);
            const becomes_active = active and !was_active;
            if (was_active and !active) log.debug("inactive: inputs are released", .{});
            was_active = active;
            if (becomes_active) log.debug("active: new presses count from now on", .{});
            const ran_line = if (fifo.*) |*f| !becomes_active and f.runLine() else false;

            sdl.poll();
            const t = job.now();
            {
                sdl.lock();
                defer sdl.unlock();
                pads.refresh(t);
                pads.read(t, .{ .active = active, .becomes_active = becomes_active });
            }
            job.deliver(&pads);

            if (builtin.os.tag == .linux and job.hardware == .real and t >= devices_at) {
                devices.check(t);
                devices_at = t + devices_check_ns;
            }
            if (ran_line or paused or job.stopping.load(.acquire)) continue;
            const use = if (active) pads.use() else .none;
            if (use == .playing) {
                sdl.delay(fast_poll);
            } else {
                const pause = if (use == .unused) unused_poll else slow_poll;
                job.nudge.waitTimeout(job.io, .{ .duration = .{ .raw = pause, .clock = .awake } }) catch {};
            }
        }
    }

    fn deliver(job: *Job, pads: ?*Pads) void {
        job.mutex.lockUncancelable(job.io);
        defer job.mutex.unlock(job.io);
        const before = job.queue.len;
        job.deliverTo(pads) catch |err| switch (err) {
            error.Full => {},
        };
        if (job.queue.len > before) if (job.waker) |w| w.wake();
    }

    fn deliverTo(job: *Job, pads: ?*Pads) error{Full}!void {
        while (job.warnings.first()) |w| {
            try job.queue.push(.{ .warning = w.* });
            job.warnings.dropFirst();
        }
        if (pads) |p| try p.deliver(&job.queue);
    }
};

const Pads = struct {
    thresholds: Analog.Thresholds,
    settle_ns: i96,
    reopen_ns: i96,
    openFn: OpenFn,
    warnings: *Warnings,
    slots: [max_pads]?Pad = @splat(null),
    first_scan_told: bool = false,

    const Mode = struct { active: bool, becomes_active: bool };

    fn close(p: *Pads) void {
        for (&p.slots) |*slot| if (slot.*) |*pad| pad.close();
    }

    const Use = enum { none, unused, playing };

    fn use(p: *const Pads) Use {
        var most: Use = .none;
        for (&p.slots) |*slot| if (slot.*) |*pad| {
            if (pad.device == null) continue;
            if (pad.in_use) return .playing;
            most = .unused;
        };
        return most;
    }

    fn refresh(p: *Pads, t: i96) void {
        var buf: [max_pads]sdl.Found = undefined;
        const all = sdl.list(&buf);
        for (&p.slots) |*slot| if (slot.*) |*pad| {
            if (!isIn(all, pad.found.id)) {
                pad.disconnected();
            } else if (pad.device == null and !pad.gone and t >= pad.reopen_at) {
                p.open(pad, t) catch log.debug("still cannot open a {t}: {s}", .{ pad.found.kind, sdl.lastError() });
            }
        };
        for (all) |found| {
            if (p.has(found.id)) continue;
            const slot = p.freeSlot() orelse return;
            slot.* = .{ .found = found };
            p.open(&slot.*.?, t) catch switch (found.kind) {
                .gamepad => p.warnings.add("Can't use {f}: {s}", .{ text.escaped(found.name()), sdl.lastError() }),
                .joystick => log.info("cannot open the joystick {f}: {s}", .{ text.escaped(found.name()), sdl.lastError() }),
            };
        }
    }

    fn isIn(all: []const sdl.Found, id: sdl.Id) bool {
        for (all) |found| if (found.id == id) return true;
        return false;
    }

    fn open(p: *const Pads, pad: *Pad, t: i96) sdl.Error!void {
        pad.reopen_at = t + p.reopen_ns;
        pad.opened(try p.openFn(pad.found), t + p.settle_ns);
    }

    fn has(p: *const Pads, id: sdl.Id) bool {
        for (&p.slots) |*slot| if (slot.*) |*pad| if (pad.found.id == id) return true;
        return false;
    }

    fn freeSlot(p: *Pads) ?*?Pad {
        for (&p.slots) |*slot| if (slot.* == null) return slot;
        return null;
    }

    fn read(p: *Pads, t: i96, mode: Mode) void {
        for (&p.slots) |*slot| if (slot.*) |*pad| {
            if (mode.becomes_active) pad.fresh = true;
            if (mode.active) pad.read(t, p.thresholds) else pad.rest();
        };
    }

    fn deliver(p: *Pads, queue: *Queue) error{Full}!void {
        for (&p.slots) |*slot| if (slot.*) |*pad| {
            if (!pad.gone) continue;
            if (pad.told) try queue.push(.{ .disconnected = pad.found.id });
            slot.* = null;
        };
        for (&p.slots) |*slot| if (slot.*) |*pad| try pad.deliver(queue);
        if (p.first_scan_told) return;
        try queue.push(.first_scan_done);
        p.first_scan_told = true;
    }
};

const Pad = struct {
    found: sdl.Found,
    device: ?sdl.Device = null,
    identity: Ports.Identity = .init(.{ .name = "" }),
    settled_at: i96 = 0,
    reopen_at: i96 = 0,
    analog: Analog = .{},
    numbered: Numbered = .{},
    down: input.Set = .empty,
    held_before: input.Set = .empty,
    delivered: input.Set = .empty,
    fresh: bool = true,
    in_use: bool = false,
    told: bool = false,
    gone: bool = false,

    fn opened(pad: *Pad, device: sdl.Device, settled_at: i96) void {
        pad.device = device;
        pad.settled_at = settled_at;
        pad.identity = switch (device) {
            inline else => |d| .init(.{
                .name = d.name(),
                .vendor = d.vendor(),
                .product = d.product(),
                .serial = d.serial(),
                .labels = d.labels(),
            }),
        };
        switch (device) {
            .gamepad => pad.use(),
            .joystick => |j| {
                log.info("found {f}, which SDL has no layout for; it connects once a button is pressed", .{pad.identity});
                const n = j.counts();
                if (n.buttons > input.max_buttons or n.axes > input.max_axes or n.hats > input.max_hats)
                    log.info("{f} has {d} buttons, {d} axes and {d} hats; those past {d}, {d} and {d} are ignored", .{ pad.identity, n.buttons, n.axes, n.hats, input.max_buttons, input.max_axes, input.max_hats });
            },
        }
    }

    fn use(pad: *Pad) void {
        pad.in_use = true;
        log.info("connected: {f}", .{pad.identity});
    }

    fn close(pad: *Pad) void {
        if (pad.device) |d| d.close();
        pad.device = null;
    }

    fn disconnected(pad: *Pad) void {
        if (pad.device != null) log.info("disconnected: {f}", .{pad.identity});
        pad.close();
        pad.gone = true;
    }

    fn read(pad: *Pad, t: i96, thresholds: Analog.Thresholds) void {
        pad.down = switch (pad.device orelse return) {
            .gamepad => |g| down: {
                const state = g.read();
                break :down input.fromButtons(state).unionWith(pad.analog.update(state, thresholds));
            },
            .joystick => |j| pad.numbered.update(j.read(), thresholds.stick),
        };
        const all_count_as_held = pad.fresh or t < pad.settled_at;
        pad.held_before = if (all_count_as_held) pad.down else pad.held_before.intersectWith(pad.down);
        pad.fresh = false;
        if (!pad.in_use and pad.anyButtonPressed()) pad.use();
    }

    fn anyButtonPressed(pad: *const Pad) bool {
        var pressed = pad.down.differenceWith(pad.held_before).iterator();
        while (pressed.next()) |i| if (input.isNumberedButton(i)) return true;
        return false;
    }

    fn rest(pad: *Pad) void {
        pad.down = .empty;
        pad.analog = .{};
        pad.numbered = .{};
    }

    fn deliver(pad: *Pad, queue: *Queue) error{Full}!void {
        if (pad.device == null or !pad.in_use) return;
        if (!pad.told) {
            try queue.push(.{ .connected = .{ .pad = pad.found.id, .identity = pad.identity } });
            pad.told = true;
        }
        var released = pad.delivered.differenceWith(pad.down).iterator();
        while (released.next()) |i| {
            try queue.push(.{ .input = .{ .pad = pad.found.id, .input = i, .change = .released } });
            pad.delivered.remove(i);
        }
        var pressed = pad.down.differenceWith(pad.delivered).iterator();
        while (pressed.next()) |i| {
            const change: Event.Change = if (pad.held_before.contains(i)) .already_held else .pressed;
            try queue.push(.{ .input = .{ .pad = pad.found.id, .input = i, .change = change } });
            pad.delivered.insert(i);
        }
    }
};

const testing = std.testing;
const Deadline = @import("../testing/wait.zig").Deadline;
const logs = @import("../testing/logs.zig");
const tmp_path = @import("../testing/tmp.zig");

fn nextEvent(r: Reader, what: []const u8) !Event {
    const d: Deadline = .start(testing.io, what);
    while (true) {
        if (r.next()) |e| return e;
        try d.tick();
    }
}

fn expectInput(r: Reader, i: input.Input, change: Event.Change) !void {
    const e = try nextEvent(r, "an input");
    try testing.expectEqual(i, e.input.input);
    try testing.expectEqual(change, e.input.change);
}

fn waitQueued(r: Reader, n: usize) !void {
    const d: Deadline = .start(testing.io, "the queue to fill");
    while (true) {
        r.job.mutex.lockUncancelable(testing.io);
        const len = r.job.queue.len;
        r.job.mutex.unlock(testing.io);
        if (len == n) return;
        try d.tick();
    }
}

fn started(opts: Options) !Reader {
    const r: Reader = try .start(testing.allocator, testing.io, opts);
    errdefer r.stop();
    try testing.expectEqual(Event.first_scan_done, try nextEvent(r, "the first scan"));
    return r;
}

fn connected(r: Reader) !VirtualPad {
    const pad: VirtualPad = try .connect(.{ .name = "Test Pad", .vendor = 0x1234, .product = 0x5678 });
    const e = try nextEvent(r, "the gamepad to connect");
    try testing.expectEqual(pad.virtual.id, e.connected.pad);
    try testing.expectFmt("Test Pad (1234:5678)", "{f}", .{e.connected.identity});
    return pad;
}

test "connect, press, release, disconnect, connect again" {
    const r = try started(.{ .active = true });
    defer r.stop();
    for (0..2) |_| {
        const pad = try connected(r);
        for ([_]input.Input{ .south, .l2, .lstick_left }) |i| {
            try pad.set(i, true);
            try expectInput(r, i, .pressed);
            try pad.set(i, false);
            try expectInput(r, i, .released);
        }
        try pad.disconnect();
        try testing.expectEqual(Event{ .disconnected = pad.virtual.id }, try nextEvent(r, "the gamepad to disconnect"));
    }
}

test "a gamepad that disconnects with a button down needs no release first" {
    const r = try started(.{ .active = true });
    defer r.stop();
    const pad = try connected(r);
    try pad.set(.south, true);
    try expectInput(r, .south, .pressed);
    try pad.disconnect();
    try testing.expectEqual(Event{ .disconnected = pad.virtual.id }, try nextEvent(r, "the gamepad to disconnect"));
}

test "a press that ends before the loop looks is delivered whole" {
    const r = try started(.{ .active = true });
    defer r.stop();
    const pad = try connected(r);
    try pad.set(.east, true);
    try waitQueued(r, 1);
    try pad.set(.east, false);
    try waitQueued(r, 2);
    try expectInput(r, .east, .pressed);
    try expectInput(r, .east, .released);
}

test "a full queue delays events but loses none" {
    const r = try started(.{ .active = true, .queue_len = 1 });
    defer r.stop();
    const pad = try connected(r);
    const some: input.Set = .initMany(&.{ .south, .north, .dpup, .r2, .start });
    for ([_]Event.Change{ .pressed, .released }) |change| {
        var it = some.iterator();
        while (it.next()) |i| try pad.set(i, change == .pressed);
        try waitQueued(r, 1);
        var got: input.Set = .empty;
        while (!got.eql(some)) {
            const e = try nextEvent(r, "the rest of the inputs");
            try testing.expectEqual(change, e.input.change);
            try testing.expect(!got.contains(e.input.input));
            got.insert(e.input.input);
        }
    }
    try testing.expectEqual(null, r.next());
}

test "the reader stops while its queue is full" {
    const r = try started(.{ .active = true, .queue_len = 1 });
    const pad = try connected(r);
    try pad.set(.south, true);
    try pad.set(.east, true);
    try waitQueued(r, 1);
    r.stop();
    try testing.expect(!anyOrphaned());
}

test "a gamepad that can't be opened at first is tried again" {
    const level = logs.quiet();
    defer logs.restore(level);
    const Busy = struct {
        var refusals: std.atomic.Value(u32) = .init(0);

        fn open(found: sdl.Found) sdl.Error!sdl.Device {
            if (refusals.load(.acquire) == 0) return .open(found);
            _ = refusals.fetchSub(1, .acq_rel);
            return error.Sdl;
        }
    };
    Busy.refusals.store(2, .release);
    const r = try started(.{ .active = true, .reopen = .zero, .openFn = Busy.open });
    defer r.stop();
    const pad: VirtualPad = try .connect(.{ .name = "Test Pad" });
    const warning = (try nextEvent(r, "the warning")).warning;
    try testing.expectStringStartsWith(warning.message(), "Can't use Test Pad: ");
    try testing.expectEqual(pad.virtual.id, (try nextEvent(r, "the gamepad to connect")).connected.pad);
    try testing.expectEqual(0, Busy.refusals.load(.acquire));
    try pad.set(.south, true);
    try expectInput(r, .south, .pressed);
}

test "inputs count as held while a gamepad settles after it connects" {
    const r = try started(.{ .active = true, .settle = .fromSeconds(3600) });
    defer r.stop();
    const pad = try connected(r);
    try pad.set(.south, true);
    try expectInput(r, .south, .already_held);
    try pad.set(.south, false);
    try expectInput(r, .south, .released);
}

fn joystickFound(r: Reader) !VirtualPad {
    const pad: VirtualPad = try .connectJoystick(odd_pad);
    const later = try connected(r);
    try later.disconnect();
    try testing.expectEqual(Event{ .disconnected = later.virtual.id }, try nextEvent(r, "the later gamepad to disconnect"));
    return pad;
}

fn joystickConnected(r: Reader, pad: VirtualPad) !void {
    const e = try nextEvent(r, "the joystick to connect");
    try testing.expectEqual(pad.virtual.id, e.connected.pad);
    try testing.expectFmt("Odd Pad (1234:5679)", "{f}", .{e.connected.identity});
}

const odd_pad: sdl.Virtual.Identity = .{ .name = "Odd Pad", .vendor = 0x1234, .product = 0x5679 };

test "a joystick without a layout connects at its first button, which counts, and then plays by number" {
    const r = try started(.{ .active = true });
    defer r.stop();
    for (0..2) |_| {
        const pad = try joystickFound(r);
        try pad.set(.j03, true);
        try joystickConnected(r, pad);
        try expectInput(r, .j03, .pressed);
        try pad.set(.j03, false);
        try expectInput(r, .j03, .released);
        for ([_]input.Input{ .@"axis1-", .@"axis2+", .hat1_up, .j32 }) |i| {
            try pad.set(i, true);
            try expectInput(r, i, .pressed);
            try pad.set(i, false);
            try expectInput(r, i, .released);
        }
        try pad.disconnect();
        try testing.expectEqual(Event{ .disconnected = pad.virtual.id }, try nextEvent(r, "the joystick to disconnect"));
    }
}

test "a joystick whose buttons are never pressed is never announced" {
    const r = try started(.{ .active = true });
    defer r.stop();
    const odd = try joystickFound(r);
    try odd.set(.@"axis1+", true);
    try odd.set(.hat1_up, true);
    try odd.virtual.setNumberedButton(input.max_buttons, true);
    const pad = try connected(r);
    for (0..3) |_| {
        try pad.set(.south, true);
        try expectInput(r, .south, .pressed);
        try pad.set(.south, false);
        try expectInput(r, .south, .released);
    }
    try odd.disconnect();
    try pad.disconnect();
    try testing.expectEqual(Event{ .disconnected = pad.virtual.id }, try nextEvent(r, "the gamepad to disconnect"));
    try testing.expectEqual(null, r.next());
}

test "a button held as a joystick is found doesn't announce it; the next press does" {
    const r = try started(.{});
    defer r.stop();
    const pad: VirtualPad = try .connectJoystick(odd_pad);
    try pad.set(.j01, true);
    r.setActive(true);
    const other = try connected(r);
    try other.set(.south, true);
    try expectInput(r, .south, .pressed);
    try pad.set(.j02, true);
    try joystickConnected(r, pad);
    try expectInput(r, .j01, .already_held);
    try expectInput(r, .j02, .pressed);
}

test "inactive gamepads release their inputs, and those down on the way back count as held" {
    const r = try started(.{ .active = true });
    defer r.stop();
    const pad = try connected(r);
    try pad.set(.south, true);
    try expectInput(r, .south, .pressed);
    r.setActive(false);
    try expectInput(r, .south, .released);

    try pad.set(.dpleft, true);
    r.setActive(true);
    var held: input.Set = .empty;
    for (0..2) |_| {
        const e = try nextEvent(r, "the held inputs");
        try testing.expectEqual(Event.Change.already_held, e.input.change);
        held.insert(e.input.input);
    }
    try testing.expectEqual(input.Set.initMany(&.{ .south, .dpleft }), held);
    try pad.set(.south, false);
    try expectInput(r, .south, .released);
    try pad.set(.south, true);
    try expectInput(r, .south, .pressed);
}

test "a pause too short for a poll still releases the inputs, which then count as held" {
    const r = try started(.{ .active = true });
    defer r.stop();
    const pad = try connected(r);
    try pad.set(.south, true);
    try expectInput(r, .south, .pressed);
    for (0..20) |_| {
        r.setActive(false);
        r.setActive(true);
        try expectInput(r, .south, .released);
        try expectInput(r, .south, .already_held);
    }
}

test "events wake the loop, and a stopped reader doesn't touch it" {
    var ev: Events = try .init(testing.io, .{ .in = null, .out = undefined });
    const r: Reader = try .start(testing.allocator, testing.io, .{ .waker = ev.gamepadWaker() });
    while (!(try ev.wait(null)).gamepad) {}
    try testing.expectEqual(Event.first_scan_done, r.next());
    r.stop();
    ev.deinit();
}

test "if SDL can't start, the thread says so and ends" {
    const level = logs.quiet();
    defer logs.restore(level);
    const Broken = struct {
        fn start(_: sdl.Hardware) sdl.Error!void {
            return error.Sdl;
        }
    };
    const r: Reader = try .start(testing.allocator, testing.io, .{ .startFn = Broken.start });
    r.job.ended.waitUncancelable(testing.io);
    try testing.expectStringStartsWith(r.next().?.warning.message(), "Gamepads are off: ");
    try testing.expectEqual(null, r.next());
    r.stop();
    try testing.expect(!anyOrphaned());
}

test "a driver that hangs is left behind, and frees itself once it ends" {
    const level = logs.quiet();
    defer logs.restore(level);
    const Slow = struct {
        var gate: Io.Event = .unset;

        fn start(_: sdl.Hardware) sdl.Error!void {
            gate.waitUncancelable(testing.io);
            return error.Sdl;
        }
    };
    const r: Reader = try .start(testing.allocator, testing.io, .{ .startFn = Slow.start, .stop_within = .fromMilliseconds(1) });
    r.stop();
    try testing.expect(anyOrphaned());
    Slow.gate.set(testing.io);
    const d: Deadline = .start(testing.io, "the thread left behind to end");
    while (anyOrphaned()) try d.tick();
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "a FIFO connects and presses virtual gamepads, one line at a time" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const level = logs.quiet();
    defer logs.restore(level);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: tmp_path.PathBuf = undefined;
    const path = tmp_path.tmpPath(&buf, &tmp, "pads");
    const path_z = try testing.allocator.dupeSentinel(u8, path, 0);
    defer testing.allocator.free(path_z);
    try testing.expectEqual(0, mkfifo(path_z, 0o600));

    const r = try started(.{ .active = true, .source = .{ .fifo = path } });
    defer r.stop();
    const file = try Io.Dir.cwd().openFile(testing.io, path, .{ .mode = .write_only });
    defer file.close(testing.io);
    try file.writeStreamingAll(testing.io, "connect 2 My Pad\nnonsense\npress 2 lstick-up\nrelease 2 lstick-up\npress 2 a\npress 1 south\ndisconnect 2\njoystick 3 Odd Pad\npress 3 j02\n");
    const e = try nextEvent(r, "the gamepad to connect");
    try testing.expectFmt("My Pad (1209:0002)", "{f}", .{e.connected.identity});
    try expectInput(r, .lstick_up, .pressed);
    try expectInput(r, .lstick_up, .released);
    try testing.expectEqual(e.connected.pad, (try nextEvent(r, "the gamepad to disconnect")).disconnected);
    try testing.expectFmt("Odd Pad (1209:0003)", "{f}", .{(try nextEvent(r, "the joystick to connect")).connected.identity});
    try expectInput(r, .j02, .pressed);
}

test "a mapping file is read before the first scan" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = mappings.file_name, .data = "# nothing\n" });
    var buf: tmp_path.PathBuf = undefined;
    const r = try started(.{ .mappings_path = tmp_path.tmpPath(&buf, &tmp, mappings.file_name) });
    r.stop();
}

test "the test variable names no gamepads or a FIFO" {
    try testing.expectEqual(Source.default, Source.fromEnv(null));
    try testing.expectEqual(Source.default, Source.fromEnv(""));
    try testing.expectEqual(Source.none, Source.fromEnv("none"));
    try testing.expectEqualStrings("/tmp/pads", Source.fromEnv("/tmp/pads").fifo);
}
