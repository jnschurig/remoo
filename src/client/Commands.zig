const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const cli = @import("../cli.zig");
const command = @import("../control/command.zig");
const pick = @import("../control/pick.zig");
const registry = @import("../control/registry.zig");
const words = @import("../control/words.zig");
const scale = @import("../render/scale.zig");
const text = @import("../term/text.zig");
const Messages = @import("Messages.zig");
const Palette = @import("Palette.zig");
const Runner = @import("Runner.zig");
const SessionsPanel = @import("SessionsPanel.zig");

const log = std.log.scoped(.play);

const Commands = @This();

const held_note = "; held until `input none`";

pub const Started = union(enum) {
    running,
    messages,
    mistake: []const u8,
};

pub const Finished = struct {
    result: Runner.Result,
    name: Palette.Name,
    entry: Messages.Id,
    awaited: bool,

    pub fn deinit(f: *Finished) void {
        f.result.deinit();
        f.* = undefined;
    }

    pub fn isLong(f: *const Finished) bool {
        return std.mem.findScalar(u8, f.result.text, '\n') != null;
    }

    pub fn isFor(f: *const Finished, session: []const u8) bool {
        const s = f.result.session orelse return false;
        return std.mem.eql(u8, s.id, session);
    }

    pub fn notice(f: *Finished, shown: ?[]const u8) Allocator.Error![]const u8 {
        const r = &f.result;
        const arena = r.arena.allocator();
        const said = if (!f.isLong())
            r.text
        else if (r.ok)
            try arena.print("{s}: answer in :messages", .{f.name.string()})
        else
            try arena.print("{s}; more in :messages", .{r.text[0..std.mem.findScalar(u8, r.text, '\n').?]});
        const s = if (r.session) |*s| s else return said;
        if (shown != null and f.isFor(shown.?)) return said;
        if (std.mem.find(u8, said, s.id) != null) return said;
        if (std.mem.find(u8, said, try arena.print("{f}", .{pick.Title{ .meta = s }})) != null) return said;
        return arena.print("{f}: {s}", .{ pick.Which{ .meta = s }, said });
    }
};

pub const Order = union(enum) {
    attach: SessionsPanel.Target,
    detach: registry.Id,
    kill: Kill,
    look: scale.Change,
    tell_look: scale.Part,

    pub const Kill = struct { id: registry.Id, force: bool };

    pub fn deinit(o: *Order) void {
        switch (o.*) {
            .attach => |*t| t.deinit(),
            .detach, .kill, .look, .tell_look => {},
        }
        o.* = undefined;
    }
};

const Known = struct {
    name: Palette.Name,
    entry: Messages.Id,
    holds: bool = false,
    force: bool = false,

    fn attaches(k: *const Known) bool {
        return k.name == .own and k.name.own == .attach;
    }

    fn kills(k: *const Known) bool {
        return k.name == .control and k.name.control == .kill;
    }
};

const Pending = struct { ticket: Runner.Ticket, known: Known };
const Queued = struct { order: Order, known: Known };

runner: Runner,
own: *const cli.Options,
pending: std.ArrayList(Pending) = .empty,
orders: std.ArrayList(Queued) = .empty,
doing: ?Known = null,
awaited: ?Messages.Id = null,
said: Io.Writer.Allocating,

pub fn init(thread_safe_gpa: Allocator, runner: Runner, own: *const cli.Options) Commands {
    return .{ .runner = runner, .own = own, .said = .init(thread_safe_gpa) };
}

pub fn deinit(c: *Commands) void {
    for (c.orders.items) |*q| q.order.deinit();
    c.orders.deinit(c.said.allocator);
    c.pending.deinit(c.said.allocator);
    c.said.deinit();
    c.runner.deinit();
    c.* = undefined;
}

pub fn start(c: *Commands, m: *Messages, palette: *const Palette, name: Palette.Name, shown: ?pick.Named, now: i96) Allocator.Error!Started {
    var arena = c.runner.newArena();
    var handed_over = false;
    defer if (!handed_over) arena.deinit();
    const a = arena.allocator();
    const line = (try words.split(a, palette.typed.items, palette.config.home, palette.config.os)).words;
    const typed = palette.typed.items[line[0].start..line[line.len - 1].end];
    const args = line[1..];

    var session: ?[]const u8 = null;
    var known: Known = .{ .name = name, .entry = undefined };
    const asks: union(enum) { job: Runner.Request, order: Order } = switch (name) {
        .control => |n| control: {
            var asked = switch (try command.parsePalette(a, n, args)) {
                .ok => |p| p.command,
                .err => |e| return c.mistake(e),
            };
            const here: ?registry.Id = if (shown) |s| s.id[0..registry.id_len].* else null;
            known.force = asked.action == .ask and asked.action.ask == .kill and asked.action.ask.kill.force;
            if (asked.session.len == 0) {
                const s = shown orelse return c.mistake(.{ .kind = .no_session, .arg = @tagName(n) });
                asked.session = try a.dupe(u8, s.id);
                session = try a.print("{f}", .{s});
                if (n == .kill) break :control .{ .order = .{ .kill = .{ .id = here.?, .force = known.force } } };
            }
            known.holds = asked.action == .ask and asked.action.ask == .set_input and
                std.mem.findScalar(bool, &asked.action.ask.set_input.buttons.down, true) != null;
            break :control .{ .job = .{ .control = .{ .command = asked, .shown = here } } };
        },
        .own => |o| own: {
            if (o != .attach and args.len > 0 and args[0].at) return c.mistake(.{ .kind = .no_session_taken, .arg = @tagName(o) });
            switch (o) {
                .spawn => {
                    const given = try a.alloc([:0]const u8, args.len);
                    for (given, args) |*g, w| g.* = try a.dupeSentinel(u8, w.value, 0);
                    break :own switch (try Runner.spawnArgs(a, given, c.own)) {
                        .ok => |all| .{ .job = .{ .spawn = all } },
                        .err => |e| return c.mistake(e),
                    };
                },
                .ls, .messages => {
                    if (args.len > 0) return c.mistake(extra(args[0].value));
                    if (o == .messages) return .messages;
                    break :own .{ .job = .ls };
                },
                .attach => {
                    if (args.len == 0) return c.mistake(.{ .kind = .missing_required, .arg = "@<session>", .value = "attach" });
                    const given = args[0].value;
                    if (!args[0].at) return c.mistake(if (registry.validName(given))
                        .{ .kind = .session_without_at, .arg = given, .value = "attach" }
                    else
                        extra(given));
                    if (given.len == 1) return c.mistake(command.unnamed_session);
                    if (args.len > 1) return c.mistake(extra(args[1].value));
                    break :own .{ .job = .{ .attach = given[1..] } };
                },
                inline .scale, .filter => |part| {
                    const tag = @field(scale.Part, @tagName(part));
                    if (args.len == 0) break :own .{ .order = .{ .tell_look = tag } };
                    const given = args[0].value;
                    if (std.mem.startsWith(u8, given, "-")) return c.mistake(extra(given));
                    if (args.len > 1) return c.mistake(extra(args[1].value));
                    const change: ?scale.Change = switch (tag) {
                        .scale => if (scale.Scale.parse(given)) |s| .{ .scale = s } else null,
                        .filter => if (std.meta.stringToEnum(scale.Filter, given)) |f| .{ .filter = f } else null,
                    };
                    break :own .{ .order = .{ .look = change orelse return c.mistake(.{
                        .kind = .invalid_value,
                        .arg = "<" ++ @tagName(tag) ++ ">",
                        .value = given,
                        .wants = if (tag == .scale) scale.expected_scale else scale.expected_filter,
                    }) } };
                },
                .detach => {
                    if (args.len > 0) return c.mistake(extra(args[0].value));
                    const s = shown orelse return .{ .mistake = "Session not shown" };
                    session = try a.print("{f}", .{s});
                    break :own .{ .order = .{ .detach = s.id[0..registry.id_len].* } };
                },
            }
        },
    };

    try c.pending.ensureUnusedCapacity(c.said.allocator, 1);
    try c.orders.ensureUnusedCapacity(c.said.allocator, 1);
    known.entry = try m.command(typed, session);
    switch (asks) {
        .job => |request| {
            const ticket = try c.runner.start(&arena, request, now);
            handed_over = true;
            c.pending.appendAssumeCapacity(.{ .ticket = ticket, .known = known });
        },
        .order => |order| c.orders.appendAssumeCapacity(.{ .order = order, .known = known }),
    }
    c.awaited = known.entry;
    log.info("command {d}: {f}", .{ known.entry, text.escaped(typed) });
    return .running;
}

fn extra(arg: []const u8) cli.Error {
    for ([_][]const u8{ "-h", "--help", "-v", "--verbose", "--json", "--log-file" }) |shell_only| {
        if (std.mem.eql(u8, arg, shell_only)) return .{ .kind = .command_line_only, .arg = arg };
    }
    return .{ .kind = if (std.mem.startsWith(u8, arg, "-")) .unknown_option else .unexpected_argument, .arg = arg };
}

fn mistake(c: *Commands, e: cli.Error) Allocator.Error!Started {
    c.said.clearRetainingCapacity();
    e.message(&c.said.writer) catch return error.OutOfMemory;
    return .{ .mistake = c.said.written() };
}

pub fn take(c: *Commands, m: *Messages) Allocator.Error!?Finished {
    while (c.runner.take()) |taken| {
        var result = taken;
        errdefer result.deinit();
        const known = for (c.pending.items, 0..) |p, i| {
            if (p.ticket == result.ticket) break c.pending.orderedRemove(i).known;
        } else unreachable;
        const attaches = result.ok and known.attaches();
        if (!attaches and !result.is_shown) return try c.finished(m, known, result);
        try c.orders.ensureUnusedCapacity(c.said.allocator, 1);
        const s = &result.session.?;
        c.orders.appendAssumeCapacity(.{ .known = known, .order = if (attaches)
            .{ .attach = try .of(c.said.allocator, s) }
        else
            .{ .kill = .{ .id = s.id[0..registry.id_len].*, .force = known.force } } });
        result.deinit();
    }
    return null;
}

fn finished(c: *const Commands, m: *Messages, known: Known, from: Runner.Result) Allocator.Error!Finished {
    var result = from;
    const arena = result.arena.allocator();
    if (known.kills() and result.ok) if (result.session) |*s| if (std.mem.cutPrefix(u8, result.text, "killed at frame ")) |frame| {
        result.text = try arena.print("Ended {f}: killed @ {s}", .{ pick.Title{ .meta = s }, frame });
    };
    if (known.holds and result.ok) result.text = try arena.print("{s}" ++ held_note, .{result.text});
    try m.answered(known.entry, .{
        .ok = result.ok,
        .text = result.text,
        .reply = result.reply,
        .session = if (result.session) |*s| try arena.print("{f}", .{pick.Which{ .meta = s }}) else null,
    });
    const first = result.text[0 .. std.mem.findScalar(u8, result.text, '\n') orelse result.text.len];
    log.info("command {d} {s}: {f}", .{ known.entry, if (result.ok) "succeeded" else "failed", text.escaped(first) });
    return .{ .result = result, .name = known.name, .entry = known.entry, .awaited = c.awaited == known.entry };
}

pub fn hasOrder(c: *const Commands) bool {
    return c.orders.items.len > 0;
}

pub fn nextOrder(c: *Commands) Order {
    std.debug.assert(c.doing == null);
    const q = c.orders.orderedRemove(0);
    c.doing = q.known;
    return q.order;
}

pub fn conclude(c: *Commands, m: *Messages, ok: bool, said: []const u8, session: ?*const registry.Metadata) Allocator.Error!Finished {
    const known = c.doing.?;
    c.doing = null;
    var arena = c.runner.newArena();
    errdefer arena.deinit();
    const own = try arena.allocator().dupe(u8, said);
    const meta = if (session) |s| try s.dupe(arena.allocator()) else null;
    return c.finished(m, known, .{ .arena = arena, .ticket = 0, .ok = ok, .text = own, .reply = "", .session = meta, .is_shown = false });
}

pub fn killUnshown(c: *Commands, kill: Order.Kill, now: i96) Allocator.Error!void {
    try c.pending.ensureUnusedCapacity(c.said.allocator, 1);
    var arena = c.runner.newArena();
    errdefer arena.deinit();
    const ticket = try c.runner.start(&arena, .{ .control = .{ .command = .{
        .session = try arena.allocator().dupe(u8, &kill.id),
        .action = .{ .ask = .{ .kill = .{ .force = kill.force } } },
    } } }, now);
    c.pending.appendAssumeCapacity(.{ .ticket = ticket, .known = c.doing.? });
    c.doing = null;
}

pub fn isSwitching(c: *const Commands) bool {
    return if (c.doing) |*k| k.attaches() else false;
}

pub fn willAttach(c: *const Commands) bool {
    for (c.pending.items) |*p| if (p.known.attaches()) return true;
    for (c.orders.items) |*q| if (q.known.attaches()) return true;
    return false;
}

pub fn cancelAttach(c: *Commands, m: *Messages) Allocator.Error!void {
    const entry = c.awaited orelse return;
    const found = for (c.pending.items, 0..) |*p, i| {
        if (p.known.entry != entry or !p.known.attaches()) continue;
        c.runner.forget(p.ticket);
        _ = c.pending.orderedRemove(i);
        break true;
    } else for (c.orders.items, 0..) |*q, i| {
        if (q.known.entry != entry or !q.known.attaches()) continue;
        q.order.deinit();
        _ = c.orders.orderedRemove(i);
        break true;
    } else false;
    if (!found) return;
    try m.answered(entry, .{ .ok = true, .text = "cancelled" });
    log.info("command {d} cancelled", .{entry});
}

pub fn nextDeadline(c: *const Commands, now: i96) ?i96 {
    return c.runner.nextDeadline(now);
}
