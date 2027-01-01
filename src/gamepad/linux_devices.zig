const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const Warnings = @import("Warnings.zig");
const text = @import("../term/text.zig");

const log = std.log.scoped(.gamepad);

const max_devices = 1024;
const event_prefix = "event";

pub const Watch = struct {
    io: Io,
    warnings: *Warnings,
    class_path: []const u8 = "/sys/class/input",
    dev_path: []const u8 = "/dev/input",
    changed: ?i96 = null,
    scan_at: ?i96 = null,
    reported: std.bit_set.Static(max_devices) = .empty,

    const time_for_udev_to_set_permissions = std.time.ns_per_s;

    pub fn check(w: *Watch, now_ns: i96) void {
        const stat = Io.Dir.cwd().statFile(w.io, w.dev_path, .{}) catch return;
        const changed = stat.mtime.nanoseconds;
        if (w.changed == null) {
            w.scan_at = now_ns;
        } else if (w.changed != changed) {
            w.scan_at = now_ns + time_for_udev_to_set_permissions;
        }
        w.changed = changed;
        const at = w.scan_at orelse return;
        if (now_ns < at) return;
        w.scan_at = null;
        w.scan() catch |err| log.warn("cannot check the devices in {s}: {t}", .{ w.class_path, err });
    }

    fn scan(w: *Watch) !void {
        var class = Io.Dir.cwd().openDir(w.io, w.class_path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer class.close(w.io);
        var dev = try Io.Dir.cwd().openDir(w.io, w.dev_path, .{});
        defer dev.close(w.io);

        var unreadable: std.bit_set.Static(max_devices) = .empty;
        var it = class.iterate();
        while (try it.next(w.io)) |entry| {
            const digits = std.mem.cutPrefix(u8, entry.name, event_prefix) orelse continue;
            const number = std.fmt.parseUnsigned(usize, digits, 10) catch continue;
            if (number >= max_devices or !isGamepad(w.io, class, entry.name)) continue;
            const err = if (dev.access(w.io, entry.name, .{ .read = true })) continue else |err| err;
            switch (err) {
                error.AccessDenied, error.PermissionDenied => {},
                else => continue,
            }
            unreadable.set(number);
            if (w.reported.isSet(number)) continue;
            var name_buf: [256]u8 = undefined;
            w.warnings.add("Can't open {f}: no permission for {s}/{s}", .{
                text.escaped(attribute(w.io, class, entry.name, "name", &name_buf) orelse "gamepad"),
                w.dev_path,
                entry.name,
            });
        }
        w.reported = unreadable;
    }
};

fn isGamepad(io: Io, class: Io.Dir, event: []const u8) bool {
    var buf: [1024]u8 = undefined;
    return hasGamepadButtons(attribute(io, class, event, "capabilities/key", &buf) orelse return false);
}

fn attribute(io: Io, class: Io.Dir, event: []const u8, name: []const u8, buf: []u8) ?[]const u8 {
    var path_buf: [128]u8 = undefined;
    const path = std.mem.print(&path_buf, "{s}/device/{s}", .{ event, name }) catch return null;
    return std.mem.trim(u8, class.readFile(io, path, buf) catch return null, " \n");
}

fn hasGamepadButtons(bitmap: []const u8) bool {
    const btn_joystick = 0x120;
    const btn_gamepad_last = 0x13e;
    var words = std.mem.splitBackwardsScalar(u8, bitmap, ' ');
    var first_bit: usize = 0;
    while (words.next()) |digits| : (first_bit += 64) {
        const word = std.fmt.parseUnsigned(u64, digits, 16) catch return false;
        var bits: std.bit_set.Integer(64) = .{ .mask = word };
        while (bits.toggleFirstSet()) |bit| {
            const code = first_bit + bit;
            if (code >= btn_joystick and code <= btn_gamepad_last) return true;
        }
    }
    return false;
}

const testing = std.testing;
const tmp_path = @import("../testing/tmp.zig");
const logs = @import("../testing/logs.zig");

const xbox_keys = "7cdb000000000000 0 0 0 0\n";
const keyboard_keys = "402000000 3803078f800d001 feffffdfffefffff fffffffffffffffe";

test "gamepad and joystick buttons are told from keys and mouse buttons" {
    try testing.expect(hasGamepadButtons("7cdb000000000000 0 0 0 0"));
    try testing.expect(hasGamepadButtons("fff00000000 0 0 0 0"));
    try testing.expect(!hasGamepadButtons(keyboard_keys));
    try testing.expect(!hasGamepadButtons("1f0000 0 0 0 0"));
    try testing.expect(!hasGamepadButtons("0"));
    try testing.expect(!hasGamepadButtons(""));
}

const Devices = struct {
    tmp: testing.TmpDir,
    class_buf: tmp_path.PathBuf = undefined,
    dev_buf: tmp_path.PathBuf = undefined,

    fn add(d: *Devices, event: []const u8, keys: []const u8) !void {
        var buf: [128]u8 = undefined;
        const caps = try std.mem.print(&buf, "class/{s}/device/capabilities", .{event});
        try d.tmp.dir.createDirPath(testing.io, caps);
        var file_buf: [128]u8 = undefined;
        try d.tmp.dir.writeFile(testing.io, .{ .sub_path = try std.mem.print(&file_buf, "{s}/key", .{caps}), .data = keys });
        try d.tmp.dir.writeFile(testing.io, .{ .sub_path = try std.mem.print(&file_buf, "dev/{s}", .{event}), .data = "" });
    }

    fn allow(d: *Devices, event: []const u8, mode: std.c.mode_t) !void {
        var buf: [128]u8 = undefined;
        try d.tmp.dir.setFilePermissions(testing.io, try std.mem.print(&buf, "dev/{s}", .{event}), .fromMode(mode), .{});
    }

    fn watch(d: *Devices, warnings: *Warnings) Watch {
        return .{
            .io = testing.io,
            .warnings = warnings,
            .class_path = tmp_path.tmpPath(&d.class_buf, &d.tmp, "class"),
            .dev_path = tmp_path.tmpPath(&d.dev_buf, &d.tmp, "dev"),
        };
    }
};

test "only gamepads that can't be read are reported, once, and again after they could be" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    const level = logs.quiet();
    defer logs.restore(level);
    var d: Devices = .{ .tmp = testing.tmpDir(.{}) };
    defer d.tmp.cleanup();
    try d.tmp.dir.createDirPath(testing.io, "dev");
    try d.add("event1", keyboard_keys);
    try d.add("event2", xbox_keys);
    try d.add("event3", xbox_keys);
    for ([_][]const u8{ "event1", "event2" }) |e| try d.allow(e, 0);

    var warnings: Warnings = .{};
    var w = d.watch(&warnings);
    w.check(0);
    try testing.expectEqual(1, warnings.len);
    try testing.expectStringStartsWith(warnings.first().?.message(), "Can't open gamepad: no permission for ");
    try testing.expectStringEndsWith(warnings.first().?.message(), "/event2");
    try w.scan();
    try testing.expectEqual(1, warnings.len);
    try testing.expectEqual(1, w.reported.count());
    try testing.expect(w.reported.isSet(2));

    try d.allow("event2", 0o600);
    try w.scan();
    try testing.expectEqual(0, w.reported.count());
}

test "a change is scanned only after udev had time to set permissions" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var d: Devices = .{ .tmp = testing.tmpDir(.{}) };
    defer d.tmp.cleanup();
    try d.tmp.dir.createDirPath(testing.io, "dev");
    var warnings: Warnings = .{};
    var w = d.watch(&warnings);
    w.check(0);
    try testing.expectEqual(null, w.scan_at);
    w.changed.? -= 1;
    w.check(10);
    try testing.expectEqual(10 + std.time.ns_per_s, w.scan_at);
    w.check(10 + std.time.ns_per_s);
    try testing.expectEqual(null, w.scan_at);
}

test "without the directories there is nothing to report" {
    var warnings: Warnings = .{};
    var w: Watch = .{ .io = testing.io, .warnings = &warnings, .class_path = "no/such/class", .dev_path = "no/such/dev" };
    w.check(0);
    try testing.expectEqual(null, w.changed);
}
