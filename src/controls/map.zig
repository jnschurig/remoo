const std = @import("std");
const keys = @import("../term/keys.zig");
const catalog = @import("../cores/catalog.zig");
const Input = @import("../gamepad/input.zig").Input;

pub const Button = enum(u4) {
    b = 0,
    y = 1,
    select = 2,
    start = 3,
    up = 4,
    down = 5,
    left = 6,
    right = 7,
    a = 8,
    x = 9,
    l = 10,
    r = 11,
    l2 = 12,
    r2 = 13,
    l3 = 14,
    r3 = 15,
};

pub const max_controllers = 8;

pub const System = enum {
    snes,
    nes,
    gb,
    retropad,

    const eight = [_]Button{ .up, .down, .left, .right, .a, .b, .start, .select };
    const twelve = [_]Button{ .up, .down, .left, .right, .a, .b, .x, .y, .l, .r, .start, .select };

    pub fn buttons(s: System) []const Button {
        return switch (s) {
            .nes, .gb => &eight,
            .snes, .retropad => &twelve,
        };
    }

    pub fn has(s: System, b: Button) bool {
        return std.mem.findScalar(Button, s.buttons(), b) != null;
    }

    pub fn mostLines(s: System) ?u32 {
        return switch (s) {
            .snes => 256,
            .nes, .gb, .retropad => null,
        };
    }

    pub fn defaultCount(s: System) u8 {
        return switch (s) {
            .snes, .nes => 2,
            .gb, .retropad => 1,
        };
    }

    pub fn maxCount(s: System) u8 {
        return switch (s) {
            .snes => 5,
            .nes => 4,
            .gb => 2,
            .retropad => max_controllers,
        };
    }

    pub fn fromCatalog(c: catalog.System) System {
        return switch (c) {
            .snes => .snes,
            .nes => .nes,
            .gb, .gbc => .gb,
        };
    }

    pub fn named(name: ?[]const u8) System {
        return fromCatalog(std.meta.stringToEnum(catalog.System, name orelse return .retropad) orelse return .retropad);
    }

    pub fn forRom(rom: []const u8, core_arg: []const u8) System {
        return if (catalog.placeRom(rom, core_arg)) |c| fromCatalog(c) else .retropad;
    }

    pub fn defaults(s: System) Mapping {
        @setEvalBranchQuota(10_000);
        var m: Mapping = .{ .system = s, .len = s.defaultCount() };
        for (layout) |l| if (s.has(l[1])) m.controllers[0].keys.set(l[1], .{ .char = l[0] });
        for (m.controllers[0..m.len]) |*c| c.pad = s.defaultPad();
        return m;
    }

    pub fn defaultPad(s: System) Pad {
        var pad: Pad = .initFill(null);
        for (pad_layout) |l| if (s.has(l[1])) pad.set(l[1], l[0]);
        return pad;
    }
};

const layout = [_]struct { u21, Button }{
    .{ 'e', .up }, .{ 's', .left }, .{ 'd', .down },  .{ 'f', .right },
    .{ 'l', .a },  .{ 'k', .b },    .{ 'i', .x },     .{ 'j', .y },
    .{ 'a', .l },  .{ ';', .r },    .{ 'h', .start }, .{ 'g', .select },
};

const pad_layout = [_]struct { Input, Button }{
    .{ .dpup, .up }, .{ .dpleft, .left }, .{ .dpdown, .down }, .{ .dpright, .right },
    .{ .east, .a },  .{ .south, .b },     .{ .north, .x },     .{ .west, .y },
    .{ .l1, .l },    .{ .r1, .r },        .{ .start, .start }, .{ .select, .select },
};

pub const Pad = std.EnumArray(Button, ?Input);

pub const Controller = struct {
    keys: std.EnumArray(Button, ?keys.Key) = .initFill(null),
    pad: Pad = .initFill(null),

    pub fn eql(a: *const Controller, b: *const Controller) bool {
        return std.meta.eql(a.*, b.*);
    }

    pub fn bound(c: *const Controller) bool {
        for (std.enums.values(Button)) |btn| if (c.keys.get(btn) != null) return true;
        return false;
    }
};

pub const Slot = struct {
    port: u8,
    button: Button,
};

pub const Mapping = struct {
    system: System,
    len: u8,
    controllers: [max_controllers]Controller = @splat(.{}),

    pub fn slice(m: *const Mapping) []const Controller {
        return m.controllers[0..m.len];
    }

    pub fn lookup(m: *const Mapping, e: keys.Event) ?Slot {
        if (e.mods.chord()) return null;
        return m.find(e.key);
    }

    pub fn find(m: *const Mapping, k: keys.Key) ?Slot {
        const want = normalize(k);
        for (m.slice(), 0..) |*c, port| {
            for (m.system.buttons()) |btn| {
                const have = c.keys.get(btn) orelse continue;
                if (normalize(have).eql(want)) return .{ .port = @intCast(port), .button = btn };
            }
        }
        return null;
    }

    pub fn get(m: *const Mapping, s: Slot) ?keys.Key {
        return m.controllers[s.port].keys.get(s.button);
    }

    pub fn bind(m: *Mapping, s: Slot, k: keys.Key) ?Slot {
        std.debug.assert(s.port < m.len and m.system.has(s.button));
        const displaced = m.find(k);
        if (displaced) |d| m.clear(d);
        m.controllers[s.port].keys.set(s.button, normalize(k));
        return if (displaced) |d| (if (d.port == s.port and d.button == s.button) null else d) else null;
    }

    pub fn clear(m: *Mapping, s: Slot) void {
        m.controllers[s.port].keys.set(s.button, null);
    }

    pub fn padButton(m: *const Mapping, port: u8, i: Input) ?Button {
        if (port >= m.len) return null;
        return m.findPad(port, i) orelse m.findPad(port, dpadFor(i) orelse return null);
    }

    pub fn findPad(m: *const Mapping, port: u8, i: Input) ?Button {
        for (m.system.buttons()) |btn| if (m.controllers[port].pad.get(btn) == i) return btn;
        return null;
    }

    pub fn getPad(m: *const Mapping, s: Slot) ?Input {
        return m.controllers[s.port].pad.get(s.button);
    }

    pub fn bindPad(m: *Mapping, s: Slot, i: Input) ?Button {
        std.debug.assert(s.port < m.len and m.system.has(s.button));
        const had = m.findPad(s.port, i);
        if (had) |b| m.clearPad(.{ .port = s.port, .button = b });
        m.controllers[s.port].pad.set(s.button, i);
        return if (had == s.button) null else had;
    }

    pub fn clearPad(m: *Mapping, s: Slot) void {
        m.controllers[s.port].pad.set(s.button, null);
    }

    pub fn hasDefaultPad(m: *const Mapping, port: u8) bool {
        return std.meta.eql(m.controllers[port].pad, m.system.defaultPad());
    }

    pub fn customized(m: *const Mapping, port: u8) bool {
        return m.controllers[port].bound() or !m.hasDefaultPad(port);
    }

    pub const AddError = error{AtMaximum};
    pub const RemoveError = error{AtMinimum};

    pub fn addController(m: *Mapping) AddError!void {
        if (m.len >= m.system.maxCount()) return error.AtMaximum;
        m.controllers[m.len] = .{ .pad = m.system.defaultPad() };
        m.len += 1;
    }

    pub fn removeLast(m: *Mapping) RemoveError!void {
        if (m.len <= 1) return error.AtMinimum;
        m.len -= 1;
        m.controllers[m.len] = .{};
    }

    pub fn eql(a: *const Mapping, b: *const Mapping) bool {
        if (a.system != b.system or a.len != b.len) return false;
        for (a.slice(), b.slice()) |*x, *y| if (!x.eql(y)) return false;
        return true;
    }
};

pub const Mappings = std.EnumArray(System, Mapping);

pub fn defaultMappings() Mappings {
    var all: Mappings = undefined;
    for (std.enums.values(System)) |s| all.set(s, s.defaults());
    return all;
}

fn dpadFor(i: Input) ?Input {
    return switch (i) {
        .lstick_up => .dpup,
        .lstick_down => .dpdown,
        .lstick_left => .dpleft,
        .lstick_right => .dpright,
        else => null,
    };
}

pub const Function = enum {
    mode,
    pause,
    faster,
    slower,
    normal_speed,
    step,
    quick_save,
    quick_load,
    mute,
    volume_up,
    volume_down,
};

pub const Global = struct {
    pad: std.EnumArray(Function, ?Input) = .initFill(null),

    pub fn find(g: *const Global, i: Input) ?Function {
        for (std.enums.values(Function)) |f| if (g.pad.get(f) == i) return f;
        return null;
    }

    pub fn bind(g: *Global, f: Function, i: Input) ?Function {
        const had = g.find(i);
        if (had) |h| g.clear(h);
        g.pad.set(f, i);
        return if (had == f) null else had;
    }

    pub fn clear(g: *Global, f: Function) void {
        g.pad.set(f, null);
    }

    pub fn eql(a: *const Global, b: *const Global) bool {
        return std.meta.eql(a.*, b.*);
    }
};

pub const Section = enum {
    global,
    snes,
    nes,
    gb,
    retropad,

    pub fn of(s: System) Section {
        return switch (s) {
            inline else => |t| @field(Section, @tagName(t)),
        };
    }

    pub fn system(s: Section) ?System {
        return switch (s) {
            .global => null,
            inline else => |t| @field(System, @tagName(t)),
        };
    }
};

pub const Saved = struct {
    global: ?Global = null,
    systems: std.EnumArray(System, ?Mapping) = .initFill(null),

    pub fn get(s: *const Saved, sys: System) ?Mapping {
        return s.systems.get(sys);
    }

    pub fn set(s: *Saved, sys: System, m: ?Mapping) void {
        s.systems.set(sys, m);
    }

    pub fn has(s: *const Saved, sec: Section) bool {
        return if (sec.system()) |sys| s.get(sys) != null else s.global != null;
    }

    pub fn empty(s: *const Saved) bool {
        for (std.enums.values(Section)) |sec| if (s.has(sec)) return false;
        return true;
    }
};

pub fn normalize(k: keys.Key) keys.Key {
    return switch (k) {
        .char => |c| .{ .char = keys.lower(c) },
        .named => k,
    };
}

const testing = std.testing;

test "button numbers match libretro" {
    const c = @import("libretro");
    try testing.expectEqual(c.RETRO_DEVICE_ID_JOYPAD_B, @backingInt(Button.b));
    try testing.expectEqual(c.RETRO_DEVICE_ID_JOYPAD_SELECT, @backingInt(Button.select));
    try testing.expectEqual(c.RETRO_DEVICE_ID_JOYPAD_UP, @backingInt(Button.up));
    try testing.expectEqual(c.RETRO_DEVICE_ID_JOYPAD_A, @backingInt(Button.a));
    try testing.expectEqual(c.RETRO_DEVICE_ID_JOYPAD_R, @backingInt(Button.r));
    try testing.expectEqual(c.RETRO_DEVICE_ID_JOYPAD_R3, @backingInt(Button.r3));
}

test "systems: buttons and counts" {
    try testing.expectEqual(12, System.snes.buttons().len);
    try testing.expectEqual(12, System.retropad.buttons().len);
    try testing.expectEqual(8, System.nes.buttons().len);
    try testing.expectEqual(8, System.gb.buttons().len);
    try testing.expect(!System.nes.has(.x));
    try testing.expect(System.snes.has(.r));
    const counts = [_]struct { System, u8, u8 }{ .{ .snes, 2, 5 }, .{ .nes, 2, 4 }, .{ .gb, 1, 2 }, .{ .retropad, 1, 8 } };
    for (counts) |c| {
        try testing.expectEqual(c[1], c[0].defaultCount());
        try testing.expectEqual(c[2], c[0].maxCount());
        try testing.expectEqual(c[1], c[0].defaults().len);
        try testing.expect(c[0].maxCount() <= max_controllers);
    }
}

test "forRom: --core first, then the extension, else retropad" {
    try testing.expectEqual(System.snes, System.forRom("g.sfc", ""));
    try testing.expectEqual(System.snes, System.forRom("g.SMC", ""));
    try testing.expectEqual(System.nes, System.forRom("g.nes", ""));
    try testing.expectEqual(System.gb, System.forRom("g.gb", ""));
    try testing.expectEqual(System.gb, System.forRom("g.gbc", ""));
    try testing.expectEqual(System.nes, System.forRom("g.sfc", "nes"));
    try testing.expectEqual(System.gb, System.forRom("g.zip", "gbc"));
    try testing.expectEqual(System.gb, System.forRom("g.zip", "sameboy"));
    try testing.expectEqual(System.snes, System.forRom("g.sfc", "./x_libretro.so"));
    try testing.expectEqual(System.retropad, System.forRom("testcore.rom", "./remoo_test_libretro.so"));
    try testing.expectEqual(System.retropad, System.forRom("g.zip", "somecore"));
}

test "defaults: controller 1 is item 06's table; the rest unbound" {
    const table = [_]struct { u21, Button }{
        .{ 'e', .up }, .{ 's', .left }, .{ 'd', .down },  .{ 'f', .right },
        .{ 'l', .a },  .{ 'k', .b },    .{ 'i', .x },     .{ 'j', .y },
        .{ 'a', .l },  .{ ';', .r },    .{ 'h', .start }, .{ 'g', .select },
    };
    for (std.enums.values(System)) |s| {
        const m = s.defaults();
        for (table) |t| {
            const got = m.controllers[0].keys.get(t[1]);
            if (s.has(t[1])) try testing.expect(got.?.eql(.{ .char = t[0] })) else try testing.expect(got == null);
        }
        for (m.slice()[1..]) |*c| try testing.expect(!c.bound());
        for (std.enums.values(Button)) |b| if (!s.has(b)) try testing.expect(m.controllers[0].keys.get(b) == null);
    }
}

test "default gamepad inputs: every controller, only the buttons the system has" {
    const table = [_]struct { Input, Button }{
        .{ .dpup, .up }, .{ .dpdown, .down }, .{ .dpleft, .left }, .{ .dpright, .right },
        .{ .south, .b }, .{ .east, .a },      .{ .west, .y },      .{ .north, .x },
        .{ .l1, .l },    .{ .r1, .r },        .{ .start, .start }, .{ .select, .select },
    };
    for (std.enums.values(System)) |s| {
        var m = s.defaults();
        while (m.len < s.maxCount()) try m.addController();
        for (0..m.len) |port| {
            const p: u8 = @intCast(port);
            try testing.expect(m.hasDefaultPad(p));
            for (table) |t| {
                const want: ?Button = if (s.has(t[1])) t[1] else null;
                try testing.expectEqual(want, m.padButton(p, t[0]));
            }
            for ([_]Input{ .l2, .r2, .l3, .r3, .guide, .rstick_up, .paddle1, .touchpad, .misc }) |i| try testing.expectEqual(null, m.padButton(p, i));
        }
        try testing.expectEqual(null, m.padButton(m.len, .dpup));
        try testing.expectEqual(null, m.padButton(255, .dpup));
    }
}

test "the left stick acts as the d-pad where it isn't bound itself" {
    var m = System.snes.defaults();
    const sticks = [_]struct { Input, Button }{ .{ .lstick_up, .up }, .{ .lstick_down, .down }, .{ .lstick_left, .left }, .{ .lstick_right, .right } };
    for (sticks) |s| try testing.expectEqual(s[1], m.padButton(0, s[0]));
    _ = m.bindPad(.{ .port = 0, .button = .l }, .dpup);
    try testing.expectEqual(Button.l, m.padButton(0, .lstick_up));
    _ = m.bindPad(.{ .port = 0, .button = .x }, .lstick_up);
    try testing.expectEqual(Button.x, m.padButton(0, .lstick_up));
    try testing.expectEqual(Button.l, m.padButton(0, .dpup));
    try testing.expectEqual(Button.up, m.padButton(1, .lstick_up));
    m.clearPad(.{ .port = 0, .button = .down });
    try testing.expectEqual(null, m.padButton(0, .lstick_down));
}

test "bindPad keeps one input to one button of a controller" {
    var m = System.snes.defaults();
    const before = m;
    try testing.expectEqual(Button.b, m.bindPad(.{ .port = 0, .button = .a }, .south).?);
    try testing.expectEqual(null, m.getPad(.{ .port = 0, .button = .b }));
    try testing.expectEqual(Input.south, m.getPad(.{ .port = 0, .button = .a }).?);
    try testing.expectEqual(null, m.findPad(0, .east));
    try testing.expectEqual(Button.b, m.findPad(1, .south).?);
    try testing.expectEqual(null, m.bindPad(.{ .port = 0, .button = .a }, .south));
    try testing.expect(!m.eql(&before));
    try testing.expect(!m.hasDefaultPad(0) and m.hasDefaultPad(1));
    _ = m.bindPad(.{ .port = 0, .button = .b }, .south);
    _ = m.bindPad(.{ .port = 0, .button = .a }, .east);
    try testing.expect(m.eql(&before));
}

test "a controller is customized by a key or by other gamepad inputs" {
    var m = System.snes.defaults();
    try testing.expect(m.customized(0));
    try testing.expect(!m.customized(1));
    _ = m.bind(.{ .port = 1, .button = .a }, .{ .char = 'm' });
    try testing.expect(m.customized(1));
    m.clear(.{ .port = 1, .button = .a });
    try testing.expect(!m.customized(1));
    m.clearPad(.{ .port = 1, .button = .a });
    try testing.expect(m.customized(1));
    try m.removeLast();
    try m.addController();
    try testing.expect(!m.customized(1));
}

test "global: unbound by default; one input runs one function" {
    var g: Global = .{};
    for (std.enums.values(Input)) |i| try testing.expectEqual(null, g.find(i));
    try testing.expectEqual(null, g.bind(.mode, .r3));
    try testing.expectEqual(Function.mode, g.find(.r3).?);
    try testing.expectEqual(null, g.bind(.mode, .r3));
    try testing.expectEqual(Function.mode, g.bind(.pause, .r3).?);
    try testing.expectEqual(Function.pause, g.find(.r3).?);
    try testing.expect(!g.eql(&.{}));
    g.clear(.pause);
    try testing.expect(g.eql(&.{}));
}

test "sections: global, then every system" {
    const sections = std.enums.values(Section);
    try testing.expectEqual(std.enums.values(System).len + 1, sections.len);
    try testing.expectEqual(null, sections[0].system());
    for (std.enums.values(System), sections[1..]) |sys, sec| {
        try testing.expectEqual(sec, Section.of(sys));
        try testing.expectEqual(sys, sec.system().?);
    }
}

test "lookup: across controllers; shift and caps match, chords don't" {
    var m = System.snes.defaults();
    _ = m.bind(.{ .port = 1, .button = .a }, .{ .char = 'm' });
    _ = m.bind(.{ .port = 1, .button = .up }, .{ .named = .up });
    _ = m.bind(.{ .port = 1, .button = .b }, .{ .named = .left_shift });
    const s = struct {
        fn at(port: u8, b: Button) ?Slot {
            return .{ .port = port, .button = b };
        }
    }.at;
    try testing.expectEqual(s(0, .up), m.lookup(keys.Event.char('e')));
    try testing.expectEqual(s(0, .up), m.lookup(.typed('E')));
    try testing.expectEqual(s(0, .up), m.lookup(keys.Event.char('E')));
    try testing.expectEqual(s(0, .r), m.lookup(keys.Event.char(';')));
    try testing.expectEqual(s(0, .start), m.lookup(.{ .key = .{ .char = 'h' }, .kind = .release }));
    try testing.expectEqual(s(1, .a), m.lookup(keys.Event.char('m')));
    try testing.expectEqual(s(1, .up), m.lookup(keys.Event.named(.up)));
    try testing.expectEqual(s(1, .b), m.lookup(.{ .key = .{ .named = .left_shift }, .mods = .{ .shift = true } }));
    try testing.expectEqual(null, m.lookup(.{ .key = .{ .char = 'e' }, .mods = .{ .ctrl = true } }));
    try testing.expectEqual(null, m.lookup(.{ .key = .{ .char = 'e' }, .mods = .{ .alt = true } }));
    try testing.expectEqual(null, m.lookup(.{ .key = .{ .char = 'e' }, .mods = .{ .super = true } }));
    try testing.expectEqual(null, m.lookup(keys.Event.char(' ')));
    try testing.expectEqual(null, m.lookup(keys.Event.named(.down)));

    m.controllers[2].keys.set(.a, .{ .char = 'z' });
    try testing.expectEqual(null, m.lookup(keys.Event.char('z')));
}

test "bind keeps one key to one button" {
    var m = System.snes.defaults();
    try testing.expectEqual(Slot{ .port = 0, .button = .b }, m.bind(.{ .port = 1, .button = .a }, .{ .char = 'k' }).?);
    try testing.expect(m.get(.{ .port = 0, .button = .b }) == null);
    try testing.expect(m.get(.{ .port = 1, .button = .a }).?.eql(.{ .char = 'k' }));
    try testing.expectEqual(Slot{ .port = 0, .button = .up }, m.bind(.{ .port = 0, .button = .down }, .{ .char = 'E' }).?);
    try testing.expect(m.get(.{ .port = 0, .button = .down }).?.eql(.{ .char = 'e' }));
    try testing.expectEqual(null, m.bind(.{ .port = 0, .button = .down }, .{ .char = 'e' }));
    try testing.expectEqual(null, m.bind(.{ .port = 0, .button = .down }, .{ .char = 'q' }));
    try testing.expectEqual(null, m.find(.{ .char = 'e' }));

    m.clear(.{ .port = 0, .button = .down });
    try testing.expectEqual(null, m.find(.{ .char = 'q' }));
}

test "add and remove controllers within bounds" {
    var m = System.gb.defaults();
    try testing.expectError(error.AtMinimum, m.removeLast());
    try m.addController();
    try testing.expectEqual(2, m.len);
    try testing.expect(!m.controllers[1].bound());
    try testing.expectError(error.AtMaximum, m.addController());
    _ = m.bind(.{ .port = 1, .button = .a }, .{ .char = 'm' });
    try m.removeLast();
    try testing.expectEqual(1, m.len);
    try m.addController();
    try testing.expect(!m.controllers[1].bound());

    var r = System.retropad.defaults();
    for (1..max_controllers) |_| try r.addController();
    try testing.expectError(error.AtMaximum, r.addController());
}

test "eql" {
    var a = System.snes.defaults();
    var b = System.snes.defaults();
    try testing.expect(a.eql(&b));
    try testing.expect(!a.eql(&System.retropad.defaults()));
    _ = b.bind(.{ .port = 1, .button = .a }, .{ .char = 'm' });
    try testing.expect(!a.eql(&b));
    b.clear(.{ .port = 1, .button = .a });
    try testing.expect(a.eql(&b));
    try a.addController();
    try testing.expect(!a.eql(&b));
}
