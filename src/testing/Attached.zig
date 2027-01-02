const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const registry = @import("../control/registry.zig");
const Deadline = @import("wait.zig").Deadline;
const Instances = @import("Instances.zig");
const pty = @import("pty.zig");
const TestScreen = @import("TestScreen.zig");

const Attached = @This();

pub const first_picture = "info(client): first picture: frame ";
pub const menu_shown = "quit / sessions";
pub const session_menu_shown = "end the session";
pub const quiet_kitty: []const [:0]const u8 = &.{ "--no-audio", "--keyboard", "kitty" };

pub const Keys = struct {
    pub const esc = "\x1b[27u";
    pub const space = "\x1b[32u";
    pub const a_down = "\x1b[108u";
    pub const a_up = "\x1b[108;1:3u";

    pub fn typed(comptime c: u8) []const u8 {
        return std.fmt.comptimePrint("\x1b[{d}u", .{c});
    }
};

in: *const Instances,
r: pty.Run,

pub fn run(in: *const Instances, id: *const registry.Id, extra: []const [:0]const u8, script: []const pty.Step) !Attached {
    return runWith(in, id, .{ .extra = extra }, script);
}

pub const Options = struct {
    name: []const u8 = "attach",
    extra: []const [:0]const u8 = &.{},
    env: []const [:0]const u8 = &.{},
};

pub fn runWith(in: *const Instances, id: *const registry.Id, opts: Options, script: []const pty.Step) !Attached {
    const gpa = testing.allocator;
    const log_path = try gpa.printSentinel("{s}/{s}.log", .{ Io.Dir.path.dirname(in.path).?, opts.name }, 0);
    defer gpa.free(log_path);
    const runtime = try gpa.printSentinel("REMOO_RUNTIME_DIR={s}", .{in.path}, 0);
    defer gpa.free(runtime);
    const home = try gpa.printSentinel("HOME={s}", .{Io.Dir.path.dirname(in.path).?}, 0);
    defer gpa.free(home);
    const ref = try gpa.dupeSentinel(u8, id, 0);
    defer gpa.free(ref);
    var envs: std.ArrayList([:0]const u8) = .empty;
    defer envs.deinit(gpa);
    try envs.append(gpa, runtime);
    try envs.append(gpa, home);
    try envs.appendSlice(gpa, opts.env);
    var args: std.ArrayList([:0]const u8) = .empty;
    defer args.deinit(gpa);
    try args.appendSlice(gpa, &.{ "attach", ref, "--renderer", "ascii", "--log-file", log_path });
    const names_config = for (opts.extra) |x| {
        if (std.mem.eql(u8, x, "--config")) break true;
    } else false;
    if (!names_config) try args.append(gpa, "--no-config");
    try args.appendSlice(gpa, opts.extra);
    return .{ .in = in, .r = try pty.runRemoo(gpa, .{ .args = args.items, .log_path = log_path, .env = envs.items }, script) };
}

pub fn deinit(a: *Attached) void {
    a.r.deinit(testing.allocator);
}

pub fn expectEnd(a: *const Attached, code: u8, message: []const u8) !void {
    try a.r.expectExit(code);
    const leave = try a.r.leaveAt();
    try pty.expectBetween(a.r.out.items, leave, a.r.out.items.len, message);
}

pub fn screenAt(out: []const u8, end: usize) !TestScreen {
    var screen: TestScreen = .init(80, 24);
    try screen.feed(out[std.mem.find(u8, out, "\x1b[?1049h").?..end]);
    return screen;
}

pub fn sessionMenuThen(comptime last: []const u8) [3]pty.Step {
    return .{
        .{ .bytes = Keys.space, .log = first_picture },
        .{ .bytes = Keys.typed('q'), .out = menu_shown },
        .{ .bytes = last, .out = session_menu_shown },
    };
}

const Info = struct { frame: u64, paused: bool, speed: f64 };

pub fn info(in: *const Instances, id: *const registry.Id) !Info {
    const r = try in.run(&.{ "info", id, "--json" });
    defer r.deinit();
    const got = try std.json.parseFromSlice(struct { result: Info }, testing.allocator, r.stdout, .{ .ignore_unknown_fields = true });
    defer got.deinit();
    return got.value.result;
}

pub fn isListed(in: *const Instances, id: *const registry.Id) !bool {
    var l = try in.list();
    defer l.deinit();
    for (l.entries) |*e| if (std.mem.eql(u8, &e.id, id)) return true;
    return false;
}

pub fn waitUntilUnlisted(in: *const Instances, id: *const registry.Id) !void {
    const d: Deadline = .start(testing.io, "the session to end");
    while (try isListed(in, id)) try d.tick();
}

pub fn expectRunsOn(in: *const Instances, id: *const registry.Id) !void {
    const before = (try info(in, id)).frame;
    const d: Deadline = .start(testing.io, "the session to run on");
    while ((try info(in, id)).frame <= before) try d.tick();
}
