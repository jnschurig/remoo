const map = @import("../controls/map.zig");
const Input = @import("../gamepad/input.zig").Input;

const layout = [_]struct { Input, map.Button }{
    .{ .dpup, .up }, .{ .dpleft, .left }, .{ .dpdown, .down }, .{ .dpright, .right },
    .{ .east, .a },  .{ .south, .b },     .{ .north, .x },     .{ .west, .y },
    .{ .l1, .l },    .{ .r1, .r },        .{ .start, .start }, .{ .select, .select },
};

pub const lua = "{ up = 'dpup', left = 'dpleft', down = 'dpdown', right = 'dpright', a = 'east', b = 'south', x = 'north', y = 'west', l = 'l1', r = 'r1', start = 'start', select = 'select' }";

pub fn mapping(s: map.System) map.Mapping {
    var m = s.defaults();
    bindAll(&m);
    return m;
}

pub fn bindAll(m: *map.Mapping) void {
    @setEvalBranchQuota(10_000);
    for (m.controllers[0..m.len]) |*c| {
        c.pad = .initFill(null);
        for (layout) |l| if (m.system.has(l[1])) c.pad.set(l[1], l[0]);
    }
}
