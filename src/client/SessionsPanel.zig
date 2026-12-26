const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const time = @import("../time.zig");
const dirs = @import("../fs/dirs.zig");
const keys = @import("../term/keys.zig");
const leader = @import("../ui/leader.zig");
const panel = @import("../ui/panel.zig");
const Sessions = @import("../browse/Sessions.zig");
const View = @import("../browse/SessionsView.zig");
const Lister = @import("../control/Lister.zig");
const registry = @import("../control/registry.zig");
const Player = @import("Player.zig");

const SessionsPanel = @This();

const every_ns: i96 = 500 * std.time.ns_per_ms;

pub const Target = struct {
    arena: std.heap.ArenaAllocator,
    meta: registry.Metadata,

    fn of(gpa: Allocator, meta: *const registry.Metadata) Allocator.Error!Target {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const own = try meta.dupe(arena.allocator());
        return .{ .arena = arena, .meta = own };
    }

    pub fn deinit(t: *Target) void {
        t.arena.deinit();
    }
};

pub const Did = struct {
    closed: bool = false,
    to_game: bool = false,
    leave: ?Player.Leave = null,
    handoff: ?keys.Event = null,
};

gpa: Allocator,
list: Sessions,
view: View,
lister: Lister,
fx: Sessions.Effects = .{},
dirty: bool = false,
next_at: i96 = 0,
target: ?Target = null,

pub fn init(gpa: Allocator, io: Io, env: ?dirs.Env, lead: leader.Key, frame: panel.Frame) SessionsPanel {
    return .{ .gpa = gpa, .list = .{ .lead = lead }, .view = .init(frame), .lister = .init(gpa, io, env) };
}

pub fn deinit(p: *SessionsPanel) void {
    if (p.takeTarget()) |t| {
        var unused = t;
        unused.deinit();
    }
    p.lister.deinit();
    p.list.deinit();
}

pub fn isOpen(p: *const SessionsPanel) bool {
    return p.list.is_open;
}

pub fn open(p: *SessionsPanel, game: []const u8, now: i96) void {
    p.view.game = game;
    p.next_at = now;
    p.fx.clear();
    p.list.open(&p.fx);
    p.dirty = true;
}

pub fn takeTarget(p: *SessionsPanel) ?Target {
    defer p.target = null;
    return p.target;
}

pub fn askEnd(p: *SessionsPanel, others: u32) void {
    p.fx.clear();
    if (p.list.here) |id| p.list.askEnd(id, others, &p.fx);
    p.dirty = true;
}

pub fn handle(p: *SessionsPanel, in: keys.Input) Allocator.Error!Did {
    p.fx.clear();
    p.list.handle(in, &p.fx);
    return p.apply();
}

pub fn tick(p: *SessionsPanel, now: i96) Allocator.Error!void {
    p.fx.clear();
    if (p.lister.takeEnded()) |ended| {
        if (p.isOpen()) p.list.ended(ended, &p.fx);
        p.next_at = now;
    }
    if (p.lister.takeListing()) |got| switch (got) {
        .listing => |l| {
            var listing = l;
            if (p.isOpen()) p.list.setListing(listing, &p.fx) else listing.deinit();
        },
        .failed => |why| if (p.isOpen()) p.list.listFailed(why.message(), &p.fx),
    };
    if (p.isOpen() and now >= p.next_at and !p.lister.listing.busy) {
        p.lister.list();
        p.next_at = now + every_ns;
    }
    const did = try p.apply();
    std.debug.assert(std.meta.eql(did, Did{}));
}

pub fn nextDeadline(p: *const SessionsPanel, now: i96) ?i96 {
    const polled: ?i96 = if (p.lister.working()) now + Lister.poll_ns else null;
    const refresh: ?i96 = if (p.isOpen() and !p.lister.listing.busy) p.next_at else null;
    return time.earliest(polled, refresh);
}

fn apply(p: *SessionsPanel) Allocator.Error!Did {
    var did: Did = .{};
    for (p.fx.slice()) |e| switch (e) {
        .redraw => p.dirty = true,
        .attach => |meta| {
            std.debug.assert(p.target == null);
            p.target = try .of(p.gpa, meta);
            did.to_game = true;
        },
        .back_to_game => did.to_game = true,
        .end => |what| if (!try p.lister.end(what.meta, what.force)) p.list.stillEnding(),
        .end_here => |how| did.leave = if (how.force) .end_for_all else .end,
        .detach => did.leave = .detach,
        .closed => did.closed = true,
        .handoff => |key| did.handoff = key,
    };
    return did;
}
