const std = @import("std");
const testing = std.testing;
const Attached = @import("../testing/Attached.zig");
const ControlClient = @import("../testing/ControlClient.zig");
const Instances = @import("../testing/Instances.zig");
const pty = @import("../testing/pty.zig");
const rom = @import("test_options").testcore_rom;

const Keys = Attached.Keys;
const first_picture = Attached.first_picture;
const is_windows = @import("builtin").os.tag == .windows;
const enter = "\x1b[13u";
const ctrl_c = "\x1b[99;5u";
const quit_asked = "Press Ctrl-C again to quit";

fn text(comptime s: []const u8) []const u8 {
    comptime var keys: []const u8 = "";
    inline for (s) |c| keys = keys ++ comptime Keys.typed(c);
    return keys;
}

fn line(comptime s: []const u8) []const u8 {
    return comptime text(":" ++ s) ++ enter;
}

fn overGame(comptime s: []const u8) []const u8 {
    return comptime Keys.space ++ line(s);
}

const Bare = struct {
    in: Instances,

    fn run(b: *const Bare, script: []const pty.Step) !pty.Run {
        const gpa = testing.allocator;
        const root = std.Io.Dir.path.dirname(b.in.path).?;
        const log_path = try gpa.printSentinel("{s}/bare.log", .{root}, 0);
        defer gpa.free(log_path);
        const cwd = try gpa.dupeSentinel(u8, root, 0);
        defer gpa.free(cwd);
        var env: [4][:0]const u8 = undefined;
        var n: usize = 0;
        defer for (env[0..n]) |e| gpa.free(e);
        for ([_][]const u8{ "HOME", "XDG_STATE_HOME", "XDG_CONFIG_HOME" }) |name| {
            env[n] = try gpa.printSentinel("{s}={s}", .{ name, root }, 0);
            n += 1;
        }
        env[n] = try gpa.printSentinel("TEMUI_RUNTIME_DIR={s}", .{b.in.path}, 0);
        n += 1;
        return pty.runTemui(gpa, .{
            .args = &.{ "--renderer", "ascii", "--no-audio", "--no-config", "--keyboard", "kitty", "--log-file", log_path },
            .log_path = log_path,
            .env = &env,
            .cwd = cwd,
        }, script);
    }
};

test "palette: attach, detach and kill in bare temui, also from the message view, which closes" {
    if (is_windows) return error.SkipZigTest;
    var b: Bare = .{ .in = try .init() };
    defer b.in.deinit();
    defer b.in.killAll();
    const id = try b.in.start(&.{ "--playable", "--speed", "1", "--rom", rom, "--name", "bot" });
    var r = try b.run(&.{
        .{ .bytes = line("messages"), .out = "e: ROM browser" },
        .{ .bytes = line("attach @bot"), .log = "messages opened" },
        .{ .bytes = overGame("detach"), .log = first_picture },
        .{ .bytes = line("attach @bot"), .out = "it keeps running" },
        .{ .bytes = overGame("kill"), .log = first_picture },
        .{ .bytes = ctrl_c, .out = "killed at frame " },
        .{ .bytes = ctrl_c, .out = quit_asked },
    });
    defer r.deinit(testing.allocator);
    try r.expectExit(0);
    try pty.expectCount(r.log_text, &("info(app): attached to ".* ++ id), 2);
    try pty.expectCount(r.log_text, "messages closed", 1);
    try pty.expectContains(r.log_text, &("succeeded: detached from session ".* ++ id));
    try pty.expectContains(r.log_text, "succeeded: killed at frame ");
    try b.in.expectNone();
}

test "palette: kill, then Esc and an attach elsewhere before it answers: the first ends, and the second is shown" {
    if (is_windows) return error.SkipZigTest;
    for ([_][]const u8{ overGame("kill"), overGame("kill @first") }) |kill| {
        errdefer std.debug.print("{f}\n", .{std.ascii.hexEscape(kill, .lower)});
        var in: Instances = try .init();
        defer in.deinit();
        defer in.killAll();
        const first = try in.start(&.{ "--playable", "--speed", "1", "--rom", rom, "--name", "first" });
        const second = try in.start(&.{ "--playable", "--speed", "1", "--rom", rom, "--name", "second" });
        const typed = try testing.allocator.print("{s}{s}{s}", .{ kill, Keys.esc, overGame("attach @second") });
        defer testing.allocator.free(typed);
        var a: Attached = try .run(&in, &first, Attached.quiet_kitty, &([_]pty.Step{
            .{ .bytes = typed, .log = first_picture },
        } ++ Attached.sessionMenuThen(Keys.typed('d'))));
        defer a.deinit();
        try a.expectEnd(0, "(second); it keeps running");
        try Attached.waitUntilUnlisted(&in, &first);
        try Attached.expectRunsOn(&in, &second);
    }
}

test "palette: kill is refused while others show the session, and works with --force" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const id = try in.start(&.{ "--playable", "--rom", rom });
    const socket = try in.waitForOne();
    defer testing.allocator.free(socket);
    var other: ControlClient = try .remote(socket);
    defer other.close();
    try other.send("{\"id\":1,\"cmd\":\"join\"}\n");
    var a: Attached = try .run(&in, &id, Attached.quiet_kitty, &.{
        .{ .bytes = overGame("kill"), .log = first_picture },
        .{ .bytes = comptime text(" --force") ++ enter, .out = "1 other client is watching " },
    });
    defer a.deinit();
    try a.r.expectExit(0);
    try testing.expect(std.mem.find(u8, a.r.out.items, "End it for everyone?") == null);
    try in.waitForNone();
}
