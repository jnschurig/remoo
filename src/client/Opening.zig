const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Output = @import("../audio/Output.zig");

const Opening = @This();

pub const OpenFn = *const fn (Allocator, Output.Config, *Output.Reason) error{ NoAudio, OutOfMemory }!*Output;

pub const Result = union(enum) {
    opened: *Output,
    none: Output.Reason,
    out_of_memory,
};

const State = enum(u8) { running, finished, orphaned };

gpa: Allocator,
io: Io,
openFn: OpenFn,
cfg: Output.Config,
state: std.atomic.Value(State) = .init(.running),
result: Result = undefined,

var orphans_alive: std.atomic.Value(u32) = .init(0);

pub fn start(gpa: Allocator, io: Io, openFn: OpenFn, cfg: Output.Config) Allocator.Error!*Opening {
    const o = try gpa.create(Opening);
    o.* = .{ .gpa = gpa, .io = io, .openFn = openFn, .cfg = cfg };
    if (std.Thread.spawn(.{}, run, .{o})) |t| t.detach() else |_| run(o);
    return o;
}

fn run(o: *Opening) void {
    var why: Output.Reason = undefined;
    o.result = if (o.openFn(o.gpa, o.cfg, &why)) |output| .{ .opened = output } else |err| switch (err) {
        error.NoAudio => .{ .none = why },
        error.OutOfMemory => .out_of_memory,
    };
    if (o.state.cmpxchgStrong(.running, .finished, .acq_rel, .acquire) == null) return;
    o.discard();
    _ = orphans_alive.fetchSub(1, .release);
}

fn discard(o: *Opening) void {
    if (o.result == .opened) o.result.opened.close(o.gpa, o.io);
    o.gpa.destroy(o);
}

pub fn take(o: *Opening) ?Result {
    if (o.state.load(.acquire) != .finished) return null;
    const result = o.result;
    o.gpa.destroy(o);
    return result;
}

pub fn abandon(o: *Opening) void {
    _ = orphans_alive.fetchAdd(1, .acq_rel);
    if (o.state.cmpxchgStrong(.running, .orphaned, .acq_rel, .acquire) == null) return;
    _ = orphans_alive.fetchSub(1, .acq_rel);
    o.discard();
}

pub fn anyOrphaned() bool {
    return orphans_alive.load(.acquire) > 0;
}
