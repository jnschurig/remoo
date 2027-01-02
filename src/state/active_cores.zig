const std = @import("std");
const catalog = @import("../cores/catalog.zig");
const Console = catalog.Console;
const CoreName = catalog.CoreName;

const log = std.log.scoped(.state);

pub const ActiveCores = struct {
    snes: ?CoreName = null,
    nes: ?CoreName = null,
    gb: ?CoreName = null,

    pub const sample: ActiveCores = .{ .nes = name("nestopia"), .gb = name("sameboy") };

    fn name(comptime n: []const u8) CoreName {
        return comptime CoreName.init(n) catch unreachable;
    }

    pub fn get(a: *const ActiveCores, console: Console) ?CoreName {
        return switch (console) {
            inline else => |c| @field(a, @tagName(c)),
        };
    }

    pub fn set(a: *ActiveCores, console: Console, core: ?CoreName) void {
        switch (console) {
            inline else => |c| @field(a, @tagName(c)) = core,
        }
    }

    pub fn check(a: ActiveCores) ?[]const u8 {
        for (std.enums.values(Console)) |c| {
            const core = a.get(c) orelse continue;
            if (!catalog.validCoreName(core.slice())) return "a core name isn't valid";
        }
        return null;
    }

    pub fn jsonParseFromValue(_: std.mem.Allocator, v: std.json.Value, _: std.json.ParseOptions) !ActiveCores {
        if (v != .object) return error.UnexpectedToken;
        var a: ActiveCores = .{};
        for (std.enums.values(Console)) |c| {
            const core = v.object.get(@tagName(c)) orelse continue;
            if (core == .string) if (CoreName.init(core.string)) |n| {
                a.set(c, n);
                continue;
            } else |_| {};
            log.warn("ignoring the active core for {t}: {f} isn't a core name", .{ c, std.json.fmt(core, .{}) });
        }
        return a;
    }
};
