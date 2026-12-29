const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const cli = @import("../cli.zig");
const command = @import("../control/command.zig");
const pick = @import("../control/pick.zig");
const registry = @import("../control/registry.zig");
const words = @import("../control/words.zig");
const text = @import("../term/text.zig");
const Messages = @import("Messages.zig");
const Palette = @import("Palette.zig");
const Runner = @import("Runner.zig");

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
            try arena.print("{s} is done; its answer is in :messages", .{f.name.string()})
        else
            try arena.print("{s}; more in :messages", .{r.text[0..std.mem.findScalar(u8, r.text, '\n').?]});
        const s = if (r.session) |*s| s else return said;
        if (shown != null and f.isFor(shown.?)) return said;
        if (std.mem.find(u8, said, s.id) != null) return said;
        return arena.print("{f}: {s}", .{ pick.Which{ .meta = s }, said });
    }
};

const Pending = struct {
    ticket: Runner.Ticket,
    name: Palette.Name,
    entry: Messages.Id,
    holds: bool,
};

runner: Runner,
own: *const cli.Options,
pending: std.ArrayList(Pending) = .empty,
awaited: ?Runner.Ticket = null,
said: Io.Writer.Allocating,

pub fn init(thread_safe_gpa: Allocator, runner: Runner, own: *const cli.Options) Commands {
    return .{ .runner = runner, .own = own, .said = .init(thread_safe_gpa) };
}

pub fn deinit(c: *Commands) void {
    c.pending.deinit(c.said.allocator);
    c.said.deinit();
    c.runner.deinit();
    c.* = undefined;
}

pub fn start(c: *Commands, m: *Messages, palette: *const Palette, name: Palette.Name, shown: ?pick.Named, now: i96) Allocator.Error!Started {
    const typed = std.mem.trim(u8, palette.typed.items, " ");
    var arena = c.runner.newArena();
    var handed_over = false;
    defer if (!handed_over) arena.deinit();
    const a = arena.allocator();
    const args = (try words.split(a, typed, palette.config.home, palette.config.os)).words[1..];

    var session: ?[]const u8 = null;
    var holds = false;
    const request: Runner.Request = switch (name) {
        .control => |n| control: {
            var asked = switch (try command.parsePalette(a, n, args)) {
                .ok => |p| p.command,
                .err => |e| return c.mistake(e),
            };
            if (asked.session.len == 0) {
                const s = shown orelse return c.mistake(.{ .kind = .no_session, .arg = @tagName(n) });
                asked.session = try a.dupe(u8, s.id);
                session = try a.print("{f}", .{s});
            }
            holds = asked.action == .ask and asked.action.ask == .set_input and
                std.mem.findScalar(bool, &asked.action.ask.set_input.buttons.down, true) != null;
            break :control .{ .control = .{
                .command = asked,
                .shown = if (shown) |s| s.id[0..registry.id_len].* else null,
            } };
        },
        .own => |o| own: {
            if (o != .attach and args.len > 0 and args[0].at) return c.mistake(.{ .kind = .no_session_taken, .arg = @tagName(o) });
            switch (o) {
                .spawn => {
                    const given = try a.alloc([:0]const u8, args.len);
                    for (given, args) |*g, w| g.* = try a.dupeSentinel(u8, w.value, 0);
                    break :own switch (try Runner.spawnArgs(a, given, c.own)) {
                        .ok => |all| .{ .spawn = all },
                        .err => |e| return c.mistake(e),
                    };
                },
                .ls, .messages => {
                    if (args.len > 0) return c.mistake(extra(args[0].value));
                    if (o == .messages) return .messages;
                    break :own .ls;
                },
                .attach, .detach => return .{ .mistake = "not available yet" },
            }
        },
    };

    try c.pending.ensureUnusedCapacity(c.said.allocator, 1);
    const entry = try m.command(typed, session);
    handed_over = true;
    const ticket = c.runner.start(&arena, request, now) catch |err| {
        handed_over = false;
        return err;
    };
    c.pending.appendAssumeCapacity(.{ .ticket = ticket, .name = name, .entry = entry, .holds = holds });
    c.awaited = ticket;
    log.info("command {d}: {f}", .{ ticket, text.escaped(typed) });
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
    var result = c.runner.take() orelse return null;
    errdefer result.deinit();
    const p = for (c.pending.items, 0..) |p, i| {
        if (p.ticket == result.ticket) break c.pending.orderedRemove(i);
    } else unreachable;
    const arena = result.arena.allocator();
    if (p.holds and result.ok) result.text = try arena.print("{s}" ++ held_note, .{result.text});
    try m.answered(p.entry, .{
        .ok = result.ok,
        .text = result.text,
        .reply = result.reply,
        .session = if (result.session) |*s| try arena.print("{f}", .{pick.Which{ .meta = s }}) else null,
    });
    const first = result.text[0 .. std.mem.findScalar(u8, result.text, '\n') orelse result.text.len];
    log.info("command {d} {s}: {f}", .{ p.ticket, if (result.ok) "succeeded" else "failed", text.escaped(first) });
    return .{ .result = result, .name = p.name, .entry = p.entry, .awaited = c.awaited == p.ticket };
}

pub fn nextDeadline(c: *const Commands, now: i96) ?i96 {
    return c.runner.nextDeadline(now);
}
