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
const client = @import("../control/client.zig");
const SameSaves = @import("../control/SameSaves.zig");
const Messages = @import("Messages.zig");
const Player = @import("Player.zig");

const SessionsPanel = @This();

const every_ns: i96 = 500 * std.time.ns_per_ms;

pub const Target = struct {
    arena: std.heap.ArenaAllocator,
    meta: registry.Metadata,

    pub fn of(gpa: Allocator, meta: *const registry.Metadata) Allocator.Error!Target {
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
only: ?SameSaves.Place = null,
list_failed: bool = false,

pub fn init(gpa: Allocator, io: Io, env: ?dirs.Env, lead: leader.Key, frame: panel.Frame) SessionsPanel {
    return .{ .gpa = gpa, .list = .{ .lead = lead }, .view = .init(frame), .lister = .init(gpa, io, env) };
}

pub fn deinit(p: *SessionsPanel) void {
    if (p.takeTarget()) |t| {
        var unused = t;
        unused.deinit();
    }
    p.show(null);
    p.lister.deinit();
    p.list.deinit();
}

fn show(p: *SessionsPanel, only: ?SameSaves.Place) void {
    if (p.only) |old| old.free(p.gpa);
    p.only = only;
    p.view.only = if (only) |o| Io.Dir.path.stem(o.rom) else null;
}

pub fn isOpen(p: *const SessionsPanel) bool {
    return p.list.is_open;
}

pub fn open(p: *SessionsPanel, game: []const u8, only: ?SameSaves.Place, now: i96) void {
    p.show(only);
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

pub fn tick(p: *SessionsPanel, messages: *Messages, now: i96) Allocator.Error!void {
    p.fx.clear();
    if (p.lister.takeEnded()) |ended| {
        if (p.isOpen()) {
            if (p.list.ended(ended, &p.fx)) |n| try messages.sayResult(n.level, "{s}", .{n.text});
        }
        p.next_at = now;
    }
    if (p.lister.takeToggled()) |toggled| {
        if (p.isOpen()) if (p.list.toggled(toggled, &p.fx)) |n| try messages.sayResult(n.level, "{s}", .{n.text});
        p.next_at = now;
    }
    if (p.lister.takeListing()) |got| switch (got) {
        .listing => |l| {
            var listing = l;
            p.list_failed = false;
            if (p.isOpen()) {
                errdefer listing.deinit();
                if (p.only) |place| try keepOnly(&listing, place);
                p.list.setListing(listing, &p.fx);
            } else listing.deinit();
        },
        .failed => |why| if (p.isOpen()) {
            p.list.listFailed(why.message(), &p.fx);
            if (!p.list_failed) try messages.say(.err, "{s}", .{p.list.message().?});
            p.list_failed = true;
        },
    };
    if (p.isOpen() and now >= p.next_at and !p.lister.listing.busy) {
        p.lister.list();
        p.next_at = now + every_ns;
    }
    const did = try p.apply();
    std.debug.assert(std.meta.eql(did, Did{}));
}

fn keepOnly(l: *client.Listing, place: SameSaves.Place) Allocator.Error!void {
    var kept: std.ArrayList(client.Listed) = .empty;
    for (l.items) |item| if (place.isOf(item.meta)) try kept.append(l.entries.arena.allocator(), item);
    l.items = kept.items;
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
        .toggle_pause => |meta| if (!try p.lister.togglePause(meta)) p.list.stillToggling(),
        .end_here => |how| did.leave = if (how.force) .end_for_all else .end,
        .detach => did.leave = .detach,
        .closed => did.closed = true,
        .handoff => |key| did.handoff = key,
    };
    return did;
}
