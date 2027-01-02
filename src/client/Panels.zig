const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const dirs = @import("../fs/dirs.zig");
const time = @import("../time.zig");
const caps = @import("../term/caps.zig");
const keys = @import("../term/keys.zig");
const text = @import("../term/text.zig");
const common = @import("../ui/common.zig");
const panel = @import("../ui/panel.zig");
const keyname = @import("../config/keyname.zig");
const map = @import("../controls/map.zig");
const Input = @import("../gamepad/input.zig").Input;
const Ports = @import("../gamepad/Ports.zig");
const Host = @import("../controls/Host.zig");
const Store = @import("../controls/Store.zig");
const Explorer = @import("../saves/Explorer.zig");
const ExplorerView = @import("../saves/ExplorerView.zig");
const Modes = @import("../play/Modes.zig");
const proto = @import("../control/proto.zig");
const SameSaves = @import("../control/SameSaves.zig");
const fs_reason = @import("../fs/reason.zig");
const Link = @import("Link.zig");
const Messages = @import("Messages.zig");
const MessagesView = @import("MessagesView.zig");
const Remote = @import("Remote.zig");
const Roms = @import("Roms.zig");
const Player = @import("Player.zig");
const SessionsPanel = @import("SessionsPanel.zig");
const SramPanel = @import("SramPanel.zig");

const log = std.log.scoped(.play);
const app_log = std.log.scoped(.app);

const Panels = @This();

pub const Done = struct {
    closed: bool = false,
    handoff: ?keys.Event = null,
    controls: bool = false,
    sessions: bool = false,
    command: bool = false,
    said: ?[]const u8 = null,
    leave: ?Player.Leave = null,
    show_reset: bool = false,
};

pub const Under = struct { behind: panel.Behind, seq: u64 = 0, aspect: ?f64 = null, live: bool = false, paused: bool = true };

const Waiting = struct {
    ticket: Link.Ticket,
    what: union(enum) { listing: common.StateDir, exists, relisting, sram_export, sram_import },
};

const Shown = struct { seq: u64, aspect: ?f64 };

gpa: Allocator,
controls: Host,
states: Explorer,
states_view: ExplorerView,
sram: SramPanel,
roms: ?*Roms = null,
sessions: SessionsPanel,
messages: Messages,
messages_view: MessagesView,
fx: Explorer.Effects = .{},
waiting: ?Waiting = null,
deleting: ?Link.Ticket = null,
shown: ?Shown = null,
stale: bool = false,
dirty: bool = false,
uncovered: bool = false,
palette: ?u64 = null,
was_running: bool = false,
out: Io.Writer.Allocating,

pub fn init(p: *Panels, gpa: Allocator, io: Io, env: ?dirs.Env, controls: Store, reserved: keyname.Reserved, frame: panel.Frame) void {
    p.* = .{
        .gpa = gpa,
        .controls = undefined,
        .states = .init(gpa, reserved),
        .states_view = .init(frame),
        .sram = .init(gpa, io, env, reserved.leader, frame),
        .sessions = .init(gpa, io, env, reserved.leader, frame),
        .messages = .init(gpa, time.real(io)),
        .messages_view = .init(gpa, reserved.leader, frame),
        .out = .init(gpa),
    };
    p.controls.init(gpa, io, controls, reserved, frame);
}

pub fn deinit(p: *Panels) void {
    p.controls.deinit();
    p.states.deinit();
    p.sram.deinit();
    p.sessions.deinit();
    p.messages_view.deinit();
    p.messages.deinit();
    p.out.deinit();
}

pub fn cover(p: *const Panels) bool {
    return p.states.is_open or p.sram.isOpen() or p.controls.isOpen() or p.sessions.isOpen() or p.romsOpen() or p.messages_view.is_open;
}

pub fn isOpen(p: *const Panels) bool {
    return p.cover() or p.waiting != null;
}

pub fn holdsPause(p: *const Panels) bool {
    return p.isOpen() and !p.messages_view.is_open;
}

pub fn romsOpen(p: *const Panels) bool {
    return if (p.roms) |r| r.is_open else false;
}

pub fn showRoms(p: *Panels, roms: *Roms) void {
    roms.view = .init(p.states_view.frame);
    p.roms = roms;
}

pub fn openRoms(p: *Panels, now: i96) Allocator.Error!void {
    const roms = p.roms.?;
    app_log.info("to the ROM explorer{s}", .{if (p.was_running) ": game paused" else ""});
    try roms.show(now);
    p.redrawAll();
}

pub fn sessionChanged(p: *Panels) void {
    p.stopWaiting();
    p.states.is_open = false;
    p.sram.close();
    if (p.controls.isOpen()) p.controls.gameGone();
    p.sessions.view.game = "";
    p.messages_view.game = "";
    p.was_running = false;
    p.uncovered = true;
    p.redrawAll();
}

pub fn openMessages(p: *Panels, at: ?Messages.Id) void {
    p.messages_view.open(&p.messages, at);
    p.redrawAll();
}

pub fn closeMessages(p: *Panels) void {
    if (!p.messages_view.is_open) return;
    p.messages_view.close();
    p.uncovered = true;
    p.redrawAll();
}

pub fn openSessions(p: *Panels, game: []const u8, only: ?SameSaves.Place, now: i96) void {
    p.sessions.open(game, only, now);
    p.redrawAll();
}

pub fn tick(p: *Panels, now: i96) Allocator.Error!Done {
    try p.sessions.tick(&p.messages, now);
    try p.sram.tick(now);
    if (p.controls.takeSaveError()) |err| try p.messages.say(.err, "controls.lua not saved ({s})", .{fs_reason.of(err)});
    const roms = p.roms orelse return .{};
    return p.romsDid(try roms.tick(now));
}

pub fn nextDeadline(p: *const Panels, now: i96) ?i96 {
    const own = time.earliest(p.sessions.nextDeadline(now), p.sram.nextDeadline(now));
    return time.earliest(own, if (p.roms) |r| r.nextDeadline(now) else null);
}

pub fn hearRoms(p: *Panels) Allocator.Error!void {
    const browser = &p.roms.?.browser;
    for (browser.news.items) |n| try p.messages.say(n.kind, "{s}", .{n.text});
    browser.dropNews();
}

fn romsDid(p: *Panels, did: Roms.Did) Allocator.Error!Done {
    try p.hearRoms();
    if (did.closed) {
        app_log.info("back to the {s}", .{if (p.roms.?.browser.loaded == null) "empty screen" else if (p.was_running) "game, running" else "game, paused"});
        p.uncovered = true;
    }
    return .{ .closed = did.closed, .leave = if (did.quit) .quit else null, .controls = did.controls, .sessions = did.sessions };
}

pub fn openControls(p: *Panels, origin: Host.Origin, name: []const u8, system: map.System) void {
    const opened = p.controls.open(origin, .{ .running = p.was_running, .name = name, .system = system });
    std.debug.assert(opened.closed == null);
    p.redrawAll();
}

pub fn bindsPads(p: *const Panels) bool {
    return p.controls.isOpen() and !p.messages_view.is_open;
}

pub fn padPressed(p: *Panels, port: ?u8, i: Input) void {
    if (p.controls.padPressed(port, i).redraw) p.dirty = true;
}

pub fn padReleased(p: *Panels, port: ?u8, i: Input) void {
    p.controls.padReleased(port, i);
}

pub fn padGone(p: *Panels, port: ?u8) void {
    p.controls.padGone(port);
}

pub fn setGamepad(p: *Panels, port: u8, identity: ?Ports.Identity) void {
    p.controls.setGamepad(port, identity);
    p.dirty = true;
}

pub fn openStates(p: *Panels, r: *Remote, dir: common.StateDir, name: []const u8) Allocator.Error!void {
    p.states_view.game = name;
    const ticket = (try r.askKnown(.{ .list_states = .{} })).?;
    p.waiting = .{ .ticket = ticket, .what = .{ .listing = dir } };
}

pub fn openSram(p: *Panels, dir: common.StateDir, file: []const u8, name: []const u8) Allocator.Error!void {
    try p.sram.open(dir, file, name);
    p.redrawAll();
}

fn applySram(p: *Panels, r: *Remote, did: SramPanel.Did) Allocator.Error!Done {
    if (did.@"export") |e| if (try r.askKnown(.{ .export_sram = .{ .path = e.path, .replace = e.replace } })) |ticket| {
        p.waiting = .{ .ticket = ticket, .what = .sram_export };
    };
    if (did.import) |file| if (try r.askKnown(.{ .import_sram = .{ .path = file } })) |ticket| {
        p.waiting = .{ .ticket = ticket, .what = .sram_import };
    };
    if (did.closed) p.uncovered = true;
    return .{ .closed = did.closed, .handoff = did.handoff };
}

fn sramAnswered(p: *Panels, result: Link.Reply.Result) Allocator.Error!Done {
    switch (result) {
        .ok => |ok| {
            p.sram.close();
            p.uncovered = true;
            return .{ .closed = true, .show_reset = ok == .import_sram };
        },
        .failed => |f| if (f.known() == .exists) p.sram.exists() else try p.sram.failed(f.message),
    }
    return .{};
}

pub fn stopWaiting(p: *Panels) void {
    p.waiting = null;
    p.deleting = null;
}

pub fn handle(p: *Panels, r: ?*Remote, in: keys.Input, now: i96) Allocator.Error!Done {
    if (p.messages_view.is_open) {
        const did = try p.messages_view.handle(&p.messages, in);
        if (did.closed) p.uncovered = true;
        return .{ .handoff = did.handoff, .command = did.command, .said = did.said };
    }
    if (p.controls.isOpen()) {
        const o = p.controls.handle(in);
        if (o.redraw) p.dirty = true;
        if (o.closed == null) return .{ .handoff = o.handoff };
        return p.closedOver(o.handoff, now);
    }
    if (p.sessions.isOpen()) {
        const did = try p.sessions.handle(in);
        if (did.closed) return p.closedOver(did.handoff, now);
        if (!did.to_game) return .{ .leave = did.leave };
        if (p.roms) |roms| roms.close();
        p.uncovered = true;
        return .{ .closed = true };
    }
    if (p.sram.isOpen()) return p.applySram(r.?, try p.sram.handle(in));
    if (!p.states.is_open) return p.romsDid(try p.roms.?.handle(in, now));
    p.fx.clear();
    p.states.handle(in, &p.fx) catch p.outOfMemory();
    return p.applyStates(r.?);
}

fn closedOver(p: *Panels, handoff: ?keys.Event, now: i96) Allocator.Error!Done {
    if (!p.romsOpen()) {
        p.uncovered = true;
        return .{ .closed = true, .handoff = handoff };
    }
    p.redrawAll();
    const e = handoff orelse return .{};
    return p.romsDid(try p.roms.?.handle(.{ .key = e }, now));
}

pub fn take(p: *Panels, r: *Remote, reply: Link.Reply) Allocator.Error!Done {
    if (p.deleting != null and p.deleting.? == reply.ticket) {
        const name = if (p.states.selected()) |s| s.name else "";
        switch (reply.result) {
            .ok => try p.messages.say(.result, "Deleted '{s}'", .{name}),
            .failed => |f| try p.messages.say(.err, "'{s}': not deleted ({s})", .{ name, f.message }),
        }
        return .{};
    }
    const w = p.waiting orelse return .{};
    if (w.ticket != reply.ticket) return .{};
    p.waiting = null;
    p.fx.clear();
    switch (w.what) {
        .listing => |dir| return p.show(dir, reply.result),
        .exists => p.states.checked(switch (reply.result) {
            .ok => |ok| ok.find_state.exists,
            .failed => true,
        }, &p.fx),
        .relisting => p.relist(reply.result),
        .sram_export, .sram_import => return p.sramAnswered(reply.result),
    }
    return p.applyStates(r);
}

fn show(p: *Panels, dir: common.StateDir, result: Link.Reply.Result) Allocator.Error!Done {
    const why = switch (result) {
        .ok => |ok| why: {
            if (!ok.list_states.supported) {
                try p.messages.say(.err, "States unsupported by core", .{});
                return .{ .closed = true };
            }
            p.openListing(dir, ok.list_states.named) catch {
                p.states.is_open = false;
                break :why "out of memory";
            };
            p.redrawAll();
            log.info("saves: {t} explorer opened{s}", .{ dir, if (p.was_running) ": game paused" else "" });
            return .{};
        },
        .failed => |f| f.message,
    };
    try p.messages.say(.err, "Can't {t}: {s}", .{ dir, why });
    return .{ .closed = true };
}

fn openListing(p: *Panels, dir: common.StateDir, named: []const proto.StateList.Named) Allocator.Error!void {
    try p.states.open(dir, try p.entries(named), null, &p.fx);
}

fn entries(p: *Panels, named: []const proto.StateList.Named) Allocator.Error![]Explorer.Entry {
    const all = try p.gpa.alloc(Explorer.Entry, named.len);
    var n: usize = 0;
    errdefer {
        for (all[0..n]) |e| p.gpa.free(e.name);
        p.gpa.free(all);
    }
    while (n < named.len) : (n += 1) all[n] = .{ .name = try p.gpa.dupe(u8, named[n].name), .time = named[n].time };
    return all;
}

fn relist(p: *Panels, result: Link.Reply.Result) void {
    p.deleting = null;
    switch (result) {
        .ok => |ok| if (p.entries(ok.list_states.named)) |all| {
            p.states.setListing(all, &p.fx) catch p.outOfMemory();
        } else |_| p.outOfMemory(),
        .failed => |f| log.warn("no list of the named states: {s}", .{f.message}),
    }
}

fn outOfMemory(p: *Panels) void {
    log.warn("named states: out of memory", .{});
    p.dirty = true;
}

fn applyStates(p: *Panels, r: *Remote) Allocator.Error!Done {
    var done: Done = .{};
    var i: usize = 0;
    while (i < p.fx.len) : (i += 1) switch (p.fx.buf[i]) {
        .redraw => p.dirty = true,
        .check => |name| if (try r.askKnown(.{ .find_state = .{ .name = name } })) |ticket| {
            p.waiting = .{ .ticket = ticket, .what = .exists };
        } else p.states.checked(true, &p.fx),
        .save => |name| _ = try r.askKnown(.{ .save_state = .{ .name = name } }),
        .load => |name| _ = try r.askKnown(.{ .load_state = .{ .name = name } }),
        .delete => |name| if (try r.askKnown(.{ .delete_state = .{ .name = name } })) |ticket| {
            p.deleting = ticket;
            p.waiting = .{ .ticket = (try r.askKnown(.{ .list_states = .{} })).?, .what = .relisting };
        },
        .closed => {
            log.info("saves: explorer closed", .{});
            done.closed = true;
            p.uncovered = true;
        },
        .handoff => |e| done.handoff = e,
    };
    return done;
}

pub fn redrawAll(p: *Panels) void {
    p.shown = null;
    p.dirty = true;
}

pub fn resize(p: *Panels, cols: u32, rows: u32) void {
    p.controls.resize(cols, rows);
    p.states_view.frame.resize(cols, rows);
    p.sessions.view.frame.resize(cols, rows);
    p.sram.view.frame.resize(cols, rows);
    p.messages_view.frame.resize(cols, rows);
    if (p.roms) |r| r.view.frame.resize(cols, rows);
    p.redrawAll();
}

pub fn draw(p: *Panels, under: Under, v: Modes.View, ws: ?caps.WinSize) !?[]const u8 {
    const frame, const notice = if (p.messages_view.is_open)
        .{ &p.messages_view.frame, &p.messages_view.notice }
    else if (p.controls.isOpen())
        .{ &p.controls.view.frame, &p.controls.view.notice }
    else if (p.states.is_open)
        .{ &p.states_view.frame, &p.states_view.notice }
    else if (p.sram.isOpen())
        .{ &p.sram.view.frame, &p.sram.view.notice }
    else if (p.sessions.isOpen())
        .{ &p.sessions.view.frame, &p.sessions.view.notice }
    else
        .{ &p.roms.?.view.frame, &p.roms.?.view.notice };
    if (p.messages_view.is_open) {
        if (p.messages_view.outdated(&p.messages) or frame.game_runs == under.paused) p.dirty = true;
        frame.game_runs = !under.paused;
    }
    if (p.sessions.dirty) {
        p.sessions.dirty = false;
        p.dirty = true;
    }
    if (p.sram.dirty) {
        p.sram.dirty = false;
        p.dirty = true;
    }
    if (p.roms) |r| if (r.dirty) {
        r.dirty = false;
        p.dirty = true;
    };
    if (frame.flag != v.flag or !std.meta.eql(notice.*, v.notice)) p.dirty = true;
    frame.flag = v.flag;
    notice.* = v.notice;
    const drawn = if (p.shown) |s| s.seq else 0;
    const now: Shown = .{ .seq = if (under.live and drawn > 0) drawn else under.seq, .aspect = under.aspect };
    if (!std.meta.eql(p.shown, @as(?Shown, now))) {
        p.shown = now;
        p.stale = true;
        p.controls.backdrop_stale = true;
        p.dirty = true;
    }
    const palette = if (v.palette) |x| x.version else null;
    if (p.palette != palette) p.dirty = true;
    p.palette = palette;
    if (!p.dirty) return null;
    p.dirty = false;
    if (p.controls.isOpen() and !p.messages_view.is_open) return try p.controls.draw(under.behind, ws);
    try frame.place(under.behind, ws, &p.stale);
    p.out.clearRetainingCapacity();
    const w = &p.out.writer;
    if (p.messages_view.is_open) {
        try p.messages_view.draw(w, &p.messages);
    } else if (p.states.is_open) {
        try p.states_view.draw(w, &p.states);
    } else if (p.sram.isOpen()) {
        try p.sram.view.draw(w, &p.sram.prompt);
    } else if (p.sessions.isOpen()) {
        try p.sessions.view.draw(w, &p.sessions.list);
    } else try p.roms.?.view.draw(w, &p.roms.?.browser);
    if (v.palette) |x| if (frame.rows > 0) {
        if (x.place(frame.boxArea())) |r| try x.draw(w, r, frame.basic_color) else try x.drawOnRow(w, frame.rows, frame.cols, frame.basic_color);
    };
    return p.out.written();
}
