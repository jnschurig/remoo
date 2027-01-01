const std = @import("std");
const keys = @import("../term/keys.zig");

pub const Mode = enum { game, tui };

pub const Flag = enum { none, legacy, game_disabled, gamepad_only, no_game_keys };

pub const Level = enum { info, warning, err };

pub const Kind = enum {
    news,
    result,
    warning,
    err,

    pub fn level(k: Kind) Level {
        return switch (k) {
            .news, .result => .info,
            .warning => .warning,
            .err => .err,
        };
    }
};

pub const StateDir = enum { save, load };

pub const confirm_hint = "Enter to confirm";

pub const quit_prompt_text = [_][]const u8{"Quit? Enter or q to confirm"};

pub fn confirmsQuit(e: keys.Event) bool {
    if (e.mods.chord()) return false;
    return switch (e.key) {
        .named => |n| n == .enter,
        .char => if (e.produced()) |c| keys.lower(c) == 'q' else false,
    };
}

pub const Running = enum { attach, another, cancel };

pub const running_choices = struct {
    pub const one = [_][]const u8{ "a  attach", another };
    pub const several = [_][]const u8{ "a  choose one", another };
    const another = "s  start another, which saves by hand only";
};

pub fn runningChoice(e: keys.Event) Running {
    if (e.mods.chord()) return .cancel;
    return switch (e.key) {
        .named => |n| if (n == .enter) .attach else .cancel,
        .char => switch (keys.lower(e.produced() orelse return .cancel)) {
            'a' => .attach,
            's' => .another,
            else => .cancel,
        },
    };
}

pub fn writeRunning(w: *std.Io.Writer, name: []const u8, sessions: usize) std.Io.Writer.Error!void {
    try w.print("{s} is already running", .{name});
    if (sessions > 1) try w.print(" in {d} sessions", .{sessions});
}

pub const ctrl_c_text = [_][]const u8{"Press Ctrl-C again to quit"};

pub const ctrl_c_window_ns: i96 = 3 * std.time.ns_per_s;
