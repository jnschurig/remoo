const std = @import("std");
const Writer = std.Io.Writer;
const keys = @import("../term/keys.zig");
const text = @import("../term/text.zig");
const keyname = @import("../config/keyname.zig");
const leader = @import("../ui/leader.zig");
const keytable = @import("../ui/keytable.zig");
const effects = @import("../ui/effects.zig");
const map = @import("map.zig");
const Store = @import("Store.zig");
const gamepad = @import("../gamepad/input.zig");
const Input = gamepad.Input;
const Ports = @import("../gamepad/Ports.zig");
const labels = @import("../gamepad/labels.zig");

const log = std.log.scoped(.controls);

const Screen = @This();

pub const Config = keyname.Reserved;

pub const not_saved_text = "Remaps not saved: --no-config";
pub const not_required_text = "Remaps not saved: \"controls\" not in config.lua";
pub const overridden_text = "config.lua overrides controls.lua";
const chord_text = "Single keys only";

pub const Effect = union(enum) {
    redraw,
    changed: map.Section,
    closed,
    handoff: keys.Event,
};

pub const Effects = effects.Effects(Effect, 8);

pub const Action = enum {
    down,
    up,
    page_down,
    page_up,
    first,
    last,
    open,
    left,
    right,
    prev_tab,
    next_tab,
    bind,
    bind_all,
    clear,
    add,
    remove,
    reset,
    help,
    close,
    back,
    accept,
    ctrl_c,
};

const Keys = keytable.KeyTable(Action);
pub const Binding = Keys.Binding;
pub const HelpSection = Keys.HelpSection;
pub const actionFor = Keys.actionFor;

pub const common_keys = [_]Binding{
    .{ .keys = &.{.{ .ctrl = 'c' }}, .label = "quit (twice)", .action = .ctrl_c },
};

pub const list_keys = [_]Binding{
    .{ .keys = &.{ .{ .char = 'j' }, .{ .named = .down } }, .label = "down", .action = .down },
    .{ .keys = &.{ .{ .char = 'k' }, .{ .named = .up } }, .label = "up", .action = .up },
    .{ .keys = &.{ .{ .char = 'l' }, .{ .named = .right }, .{ .named = .enter } }, .label = "open", .action = .open },
    .{ .keys = &.{.{ .char = '?' }}, .label = "help", .action = .help },
    .{ .keys = &.{.leader}, .label = "close", .action = .close },
    .{ .keys = &.{.{ .named = .escape }}, .label = "close", .action = .back },
};

pub const view_keys = [_]Binding{
    .{ .keys = &.{ .{ .char = 'j' }, .{ .named = .down } }, .label = "down", .action = .down },
    .{ .keys = &.{ .{ .char = 'k' }, .{ .named = .up } }, .label = "up", .action = .up },
    .{ .keys = &.{ .{ .char = 'H' }, .{ .shift_named = .tab } }, .label = "previous controller", .action = .prev_tab },
    .{ .keys = &.{ .{ .char = 'L' }, .{ .named = .tab } }, .label = "next controller", .action = .next_tab },
    .{ .keys = &.{.{ .named = .enter }}, .label = "bind", .action = .bind },
    .{ .keys = &.{.{ .char = 'b' }}, .label = "bind every button in turn", .action = .bind_all },
    .{ .keys = &.{ .{ .named = .backspace }, .{ .named = .delete } }, .label = "unbind", .action = .clear },
    .{ .keys = &.{.{ .char = 'a' }}, .label = "add a controller", .action = .add },
    .{ .keys = &.{.{ .char = 'd' }}, .label = "remove the last controller", .action = .remove },
    .{ .keys = &.{.{ .char = 'R' }}, .label = "reset to defaults", .action = .reset },
    .{ .keys = &.{ .{ .char = 'l' }, .{ .named = .right } }, .label = "the gamepad column", .action = .right },
    .{ .keys = &.{ .{ .char = 'h' }, .{ .named = .left } }, .label = "key column, then systems", .action = .left },
    .{ .keys = &.{.{ .char = '?' }}, .label = "help", .action = .help },
    .{ .keys = &.{.leader}, .label = "close", .action = .close },
    .{ .keys = &.{.{ .named = .escape }}, .label = "the system list", .action = .back },
};

pub const prompt_keys = [_]Binding{
    .{ .keys = &.{.{ .named = .enter }}, .label = "move it here (when asked)", .action = .accept },
    .{ .keys = &.{.{ .named = .escape }}, .label = "cancel, or skip (in turn)", .action = .back },
};

pub const help_keys = [_]Binding{
    .{ .keys = &.{ .{ .char = 'j' }, .{ .named = .down } }, .label = "scroll down", .action = .down },
    .{ .keys = &.{ .{ .char = 'k' }, .{ .named = .up } }, .label = "scroll up", .action = .up },
    .{ .keys = &.{ .{ .named = .page_down }, .{ .ctrl = 'd' } }, .label = "page down", .action = .page_down },
    .{ .keys = &.{ .{ .named = .page_up }, .{ .ctrl = 'u' } }, .label = "page up", .action = .page_up },
    .{ .keys = &.{ .{ .char = 'g' }, .{ .named = .home } }, .label = "top", .action = .first },
    .{ .keys = &.{ .{ .char = 'G' }, .{ .named = .end } }, .label = "bottom", .action = .last },
    .{ .keys = &.{ .{ .char = '?' }, .{ .named = .escape }, .{ .named = .enter } }, .label = "close help", .action = .back },
};

pub const help_sections = [_]HelpSection{
    .{ .title = "Systems", .bindings = &(list_keys ++ common_keys) },
    .{ .title = "Controllers and Global", .bindings = &view_keys },
    .{ .title = "Binding", .bindings = &prompt_keys },
    .{ .title = "Help (?)", .bindings = &help_keys },
};

pub const Layer = enum { list, view };

pub const Confirm = enum {
    remove,
    reset,
};

pub const Column = enum { key, pad };

pub const Target = union(enum) {
    button: map.Slot,
    function: map.Function,
};

pub const Prompt = struct {
    target: Target,
    in_turn: bool = false,
    move: ?Move = null,

    const Move = union(enum) {
        key: struct { key: keys.Key, from: map.Slot },
        pad: struct { input: Input, from: Target },
    };
};

pub const Overlay = union(enum) {
    prompt: Prompt,
    confirm: Confirm,
    help,
    err,
};

const Holding = struct {
    port: ?u8,
    inputs: gamepad.Set,
};

const max_err_lines = 4;

config: Config,
store: *Store,
gamepads: [map.max_controllers]?Ports.Identity = @splat(null),
last_labels: [map.max_controllers]labels.Labels = @splat(.positions),
label_style: labels.Style = .words,
is_open: bool = false,
layer: Layer = .list,
section: map.Section = .snes,
column: Column = .key,
tab: u8 = 0,
row: u8 = 0,
overlay: ?Overlay = null,
holding: ?Holding = null,
help_scroll: usize = 0,
page_rows: usize = 1,
msg: text.Message(256) = .{},
err_buf: [1024]u8 = undefined,
err_lines: [max_err_lines][]const u8 = undefined,
err_len: usize = 0,

pub fn init(config: Config, store: *Store) Screen {
    return .{ .config = config, .store = store };
}

pub fn open(s: *Screen, at: ?map.System, out: *Effects) void {
    s.is_open = true;
    s.overlay = null;
    s.msg.clear();
    s.layer = .list;
    if (at) |sys| s.openSection(.of(sys));
    log.info("controls opened at {s}", .{if (at) |sys| @tagName(sys) else "the system list"});
    out.push(.redraw);
}

pub fn setGamepad(s: *Screen, port: u8, identity: ?Ports.Identity) void {
    s.gamepads[port] = identity;
    if (identity) |id| s.last_labels[port] = id.labels;
}

pub fn labelsFor(s: *const Screen, t: Target) *const labels.Labels {
    switch (t) {
        .button => |sl| return &s.last_labels[sl.port],
        .function => for (&s.gamepads) |*g| if (g.*) |*id| return &id.labels,
    }
    return &.positions;
}

pub fn padLabel(s: *const Screen, t: Target, i: Input) []const u8 {
    return s.labelsFor(t).text(i, s.label_style);
}

pub fn showError(s: *Screen, lines: []const []const u8, out: *Effects) void {
    var w: Writer = .fixed(&s.err_buf);
    var n: usize = 0;
    for (lines[0..@min(lines.len, max_err_lines)]) |l| {
        const start = w.end;
        const room = w.buffer.len - w.end;
        w.writeAll(text.utf8Cut(l, room)) catch unreachable;
        s.err_lines[n] = w.buffered()[start..];
        n += 1;
    }
    s.err_len = n;
    s.overlay = .err;
    out.push(.redraw);
}

pub fn setPageRows(s: *Screen, rows: usize) void {
    s.page_rows = @max(rows, 1);
}

pub fn clampHelpScroll(s: *Screen, max: usize) void {
    s.help_scroll = @min(s.help_scroll, max);
}

pub fn mapping(s: *const Screen) *const map.Mapping {
    return s.store.mapping(s.section.system().?);
}

pub fn global(s: *const Screen) *const map.Global {
    return &s.store.global.mapping;
}

fn target(s: *const Screen) Target {
    return s.targetAt(s.row);
}

pub fn targetAt(s: *const Screen, row: usize) Target {
    const sys = s.section.system() orelse return .{ .function = functions[row] };
    return .{ .button = .{ .port = s.tab, .button = sys.buttons()[row] } };
}

pub fn padOf(s: *const Screen, t: Target) ?Input {
    return switch (t) {
        .button => |sl| s.mapping().getPad(sl),
        .function => |f| s.global().pad.get(f),
    };
}

pub fn rowCount(s: *const Screen) usize {
    return if (s.section.system()) |sys| sys.buttons().len else functions.len;
}

pub fn coveredBy(s: *const Screen, sl: map.Slot) ?map.Function {
    return s.global().find(s.mapping().getPad(sl) orelse return null);
}

pub fn anyCovered(s: *const Screen) bool {
    const sys = s.section.system() orelse return false;
    for (sys.buttons()) |b| if (s.coveredBy(.{ .port = s.tab, .button = b }) != null) return true;
    return false;
}

pub fn message(s: *const Screen) ?[]const u8 {
    return if (s.msg.len > 0) s.msg.message() else null;
}

pub fn errLines(s: *const Screen) []const []const u8 {
    return s.err_lines[0..s.err_len];
}

pub fn warning(s: *const Screen) ?[]const u8 {
    if (s.store.path == null) return not_saved_text;
    if (!s.store.required) return not_required_text;
    return null;
}

pub fn writePrompt(s: *const Screen, w: *Writer) Writer.Error!void {
    const p = s.overlay.?.prompt;
    if (p.in_turn) try w.print("{d}/{d}: ", .{ s.row + 1, s.rowCount() });
    if (p.move) |m| {
        switch (m) {
            .key => |k| {
                try writeKeyQuoted(k.key, w);
                try w.writeAll(" is ");
                try writeSlot(k.from, w);
            },
            .pad => |i| {
                try w.print("{s} is ", .{s.padLabel(p.target, i.input)});
                try writeTarget(i.from, w);
            },
        }
        try w.writeAll(".\nEnter: move it here · Esc: ");
        return w.writeAll(if (p.in_turn) "skip" else "cancel");
    }
    try w.writeAll(if (p.target == .button) "Press a key or gamepad button\nfor " else "Press a gamepad button\nfor ");
    try writeTarget(p.target, w);
    try w.writeAll(if (p.in_turn) " · Esc skips" else " · Esc cancels");
}

pub fn writeConfirm(s: *const Screen, w: *Writer) Writer.Error!void {
    switch (s.overlay.?.confirm) {
        .remove => try w.print("Remove controller {d} and its bindings?", .{s.mapping().len}),
        .reset => try w.print("Reset {s} to defaults?", .{sectionLabel(s.section)}),
    }
}

pub fn sectionLabel(sec: map.Section) []const u8 {
    return switch (sec) {
        .global => "Global",
        .snes => "SNES",
        .nes => "NES",
        .gb => "Game Boy",
        .retropad => "RetroPad",
    };
}

pub fn buttonLabel(b: map.Button) []const u8 {
    return switch (b) {
        .up => "Up",
        .down => "Down",
        .left => "Left",
        .right => "Right",
        .a => "A",
        .b => "B",
        .x => "X",
        .y => "Y",
        .l => "L",
        .r => "R",
        .start => "Start",
        .select => "Select",
        .l2 => "L2",
        .r2 => "R2",
        .l3 => "L3",
        .r3 => "R3",
    };
}

const functions = std.enums.values(map.Function);

pub fn functionLabel(f: map.Function) []const u8 {
    return switch (f) {
        .mode => "TUI mode",
        .pause => "Pause",
        .faster => "Faster",
        .slower => "Slower",
        .normal_speed => "Normal speed",
        .step => "Step a frame",
        .quick_save => "Quick save",
        .quick_load => "Quick load",
        .mute => "Mute",
        .volume_up => "Volume up",
        .volume_down => "Volume down",
    };
}

pub const FunctionKeys = union(enum) {
    after_leader: []const u8,
    direct: u8,
    escape,
    reserved: keyname.Key,
};

pub fn functionKeys(f: map.Function, config: Config) FunctionKeys {
    return switch (f) {
        .mode => .escape,
        .pause => .{ .after_leader = "p" },
        .faster => .{ .direct = '+' },
        .slower => .{ .direct = '-' },
        .normal_speed => .{ .direct = '0' },
        .step => .{ .after_leader = "." },
        .quick_save => .{ .reserved = config.quick_save },
        .quick_load => .{ .reserved = config.quick_load },
        .mute => .{ .after_leader = "am" },
        .volume_up => .{ .after_leader = "ak" },
        .volume_down => .{ .after_leader = "aj" },
    };
}

pub fn writeFunctionKeys(s: *const Screen, f: map.Function, w: *Writer) Writer.Error!void {
    switch (functionKeys(f, s.config)) {
        .after_leader => |chars| {
            try w.print("{f}", .{leader.fmt(s.config.leader)});
            for (chars) |c| try w.print(" {c}", .{c});
        },
        .direct => |c| try w.writeByte(c),
        .escape => try w.writeAll(keytable.label(.escape)),
        .reserved => |k| try w.print("{f}", .{leader.fmt(k)}),
    }
}

fn writeTarget(t: Target, w: *Writer) Writer.Error!void {
    switch (t) {
        .button => |sl| try writeSlot(sl, w),
        .function => |f| try w.writeAll(functionLabel(f)),
    }
}

fn writeSlot(sl: map.Slot, w: *Writer) Writer.Error!void {
    try w.print("controller {d} {s}", .{ sl.port + 1, buttonLabel(sl.button) });
}

pub fn writeKey(k: keys.Key, w: *Writer) Writer.Error!void {
    switch (k) {
        .char => |c| if (c == ' ')
            try w.writeAll("Space")
        else if (keytable.printable(c))
            try w.print("{u}", .{c})
        else
            try w.print("U+{X:0>4}", .{c}),
        .named => |n| try w.writeAll(keytable.label(n)),
    }
}

fn writeKeyQuoted(k: keys.Key, w: *Writer) Writer.Error!void {
    if (k == .char and k.char != ' ') {
        try w.writeByte('"');
        try writeKey(k, w);
        return w.writeByte('"');
    }
    try writeKey(k, w);
}

pub fn padPressed(s: *Screen, from_port: ?u8, i: Input, out: *Effects) void {
    const o = s.overlay orelse return;
    if (!s.is_open or o != .prompt) return;
    const p = &s.overlay.?.prompt;
    if (!s.answers(from_port, p.target)) return;
    if (p.in_turn) {
        if (s.holding) |*h| if (h.port == from_port) return h.inputs.insert(i);
        s.holding = .{ .port = from_port, .inputs = .initOne(i) };
    }
    out.push(.redraw);
    p.move = null;
    s.msg.clear();
    const from: Target = switch (p.target) {
        .button => |sl| from: {
            if (s.global().find(i)) |f| return s.msg.set("{s} reserved as {s} (Global)", .{ s.padLabel(p.target, i), functionLabel(f) });
            break :from .{ .button = .{ .port = sl.port, .button = s.mapping().findPad(sl.port, i) orelse return s.bindPad(p.target, i, out) } };
        },
        .function => .{ .function = s.global().find(i) orelse return s.bindPad(p.target, i, out) },
    };
    if (std.meta.eql(from, p.target)) return s.answered();
    if (from == .button and s.isStillToCome(from.button)) return s.bindPad(p.target, i, out);
    p.move = .{ .pad = .{ .input = i, .from = from } };
}

pub fn padReleased(s: *Screen, port: ?u8, i: Input) void {
    const h = if (s.holding) |*h| h else return;
    if (h.port != port) return;
    h.inputs.remove(i);
    if (h.inputs.count() == 0) s.holding = null;
}

pub fn padGone(s: *Screen, port: ?u8) void {
    if (s.holding) |h| if (h.port == port) {
        s.holding = null;
    };
}

fn answers(s: *const Screen, from_port: ?u8, t: Target) bool {
    return switch (t) {
        .button => |sl| s.gamepads[sl.port] == null or from_port == sl.port,
        .function => true,
    };
}

pub fn handle(s: *Screen, input: keys.Input, out: *Effects) void {
    if (!s.is_open) return;
    const e = switch (input) {
        .focus, .paste => return,
        .key => |e| e,
    };
    if (e.kind == .release) return;

    if (actionFor(&common_keys, e)) |_| {
        if (e.kind == .press) s.ctrlC(e, out);
        return;
    }
    if (s.overlay) |o| if (o == .prompt) return s.promptKey(e, out);
    if (e.isModifierKey()) return;

    const had_msg = s.msg.len > 0;
    if (e.kind == .press) s.msg.clear();
    defer if (had_msg and s.msg.len == 0) out.push(.redraw);

    if (leader.matches(s.config.leader, e)) {
        if (e.kind == .press) s.close(out);
        return;
    }
    if (s.overlay) |o| switch (o) {
        .help => return s.helpKey(e, out),
        .confirm => |c| return if (e.kind == .press) s.confirmKey(c, e, out),
        .err => return if (e.kind == .press) s.closeOverlay(out),
        .prompt => unreachable,
    };
    const a = switch (s.layer) {
        .list => actionFor(&list_keys, e),
        .view => actionFor(&view_keys, e),
    } orelse return;
    if (e.kind == .repeat and !repeats(a)) return;
    s.run(a, out);
}

fn repeats(a: Action) bool {
    return switch (a) {
        .down, .up, .page_down, .page_up => true,
        else => false,
    };
}

fn run(s: *Screen, a: Action, out: *Effects) void {
    switch (a) {
        .down => s.move(1, out),
        .up => s.move(-1, out),
        .open => {
            s.openSection(s.section);
            out.push(.redraw);
        },
        .left => if (s.section != .global and s.column == .pad) {
            s.column = .key;
            out.push(.redraw);
        } else s.toList(out),
        .right => if (s.section != .global and s.column == .key) {
            s.column = .pad;
            out.push(.redraw);
        },
        .back => switch (s.layer) {
            .list => s.close(out),
            .view => s.toList(out),
        },
        .prev_tab => if (s.tab > 0) {
            s.tab -= 1;
            out.push(.redraw);
        },
        .next_tab => if (s.section != .global and s.tab + 1 < s.mapping().len) {
            s.tab += 1;
            out.push(.redraw);
        },
        .bind => {
            s.overlay = .{ .prompt = .{ .target = s.target() } };
            out.push(.redraw);
        },
        .bind_all => if (s.section != .global) {
            log.info("{t}: binding every button of controller {d}", .{ s.section, s.tab + 1 });
            s.row = 0;
            s.holding = null;
            s.overlay = .{ .prompt = .{ .target = s.target(), .in_turn = true } };
            out.push(.redraw);
        },
        .clear => s.clearSelected(out),
        .add => if (s.section != .global) s.add(out),
        .remove => if (s.section != .global) s.remove(out),
        .reset => {
            s.overlay = .{ .confirm = .reset };
            out.push(.redraw);
        },
        .help => {
            s.help_scroll = 0;
            s.overlay = .help;
            out.push(.redraw);
        },
        .close => s.close(out),
        .page_down, .page_up, .first, .last, .accept, .ctrl_c => unreachable,
    }
}

fn openSection(s: *Screen, sec: map.Section) void {
    if (s.layer != .view or s.section != sec) {
        s.tab = 0;
        s.row = 0;
        s.column = .key;
    }
    s.section = sec;
    s.layer = .view;
}

fn toList(s: *Screen, out: *Effects) void {
    s.layer = .list;
    out.push(.redraw);
}

fn close(s: *Screen, out: *Effects) void {
    s.is_open = false;
    s.overlay = null;
    s.msg.clear();
    log.info("controls closed", .{});
    out.push(.closed);
}

fn closeOverlay(s: *Screen, out: *Effects) void {
    s.overlay = null;
    out.push(.redraw);
}

fn ctrlC(s: *Screen, e: keys.Event, out: *Effects) void {
    log.info("controls closed (Ctrl-C)", .{});
    s.close(out);
    out.push(.{ .handoff = e });
}

fn move(s: *Screen, delta: i8, out: *Effects) void {
    switch (s.layer) {
        .list => {
            const n: i8 = @intCast(std.enums.values(map.Section).len);
            const i = std.math.clamp(@as(i8, @intCast(@backingInt(s.section))) + delta, 0, n - 1);
            const next: map.Section = @fromBackingInt(@intCast(i));
            if (next == s.section) return;
            s.section = next;
        },
        .view => {
            const n: i8 = @intCast(s.rowCount());
            const i = std.math.clamp(@as(i8, @intCast(s.row)) + delta, 0, n - 1);
            if (i == s.row) return;
            s.row = @intCast(i);
        },
    }
    out.push(.redraw);
}

fn helpKey(s: *Screen, e: keys.Event, out: *Effects) void {
    const a = actionFor(&help_keys, e) orelse return;
    if (e.kind == .repeat and !repeats(a)) return;
    const old = s.help_scroll;
    switch (a) {
        .down => s.help_scroll +|= 1,
        .up => s.help_scroll -|= 1,
        .page_down => s.help_scroll +|= s.page_rows,
        .page_up => s.help_scroll -|= s.page_rows,
        .first => s.help_scroll = 0,
        .last => s.help_scroll = std.math.maxInt(usize),
        .back => return s.closeOverlay(out),
        else => unreachable,
    }
    if (s.help_scroll != old) out.push(.redraw);
}

fn confirmKey(s: *Screen, c: Confirm, e: keys.Event, out: *Effects) void {
    s.overlay = null;
    out.push(.redraw);
    const enter = e.key == .named and e.key.named == .enter and !e.mods.chord();
    if (!enter) {
        log.info("{t} cancelled", .{c});
        return;
    }
    switch (c) {
        .remove => s.removeNow(out),
        .reset => s.resetNow(out),
    }
}

fn apply(s: *Screen, m: map.Mapping, out: *Effects) void {
    s.store.set(m.system, m);
    s.changed(out);
}

fn applyGlobal(s: *Screen, g: map.Global, out: *Effects) void {
    s.store.setGlobal(g);
    s.changed(out);
}

fn changed(s: *const Screen, out: *Effects) void {
    out.push(.{ .changed = s.section });
    out.push(.redraw);
}

fn clearSelected(s: *Screen, out: *Effects) void {
    const sl = switch (s.target()) {
        .button => |sl| sl,
        .function => |f| {
            if (s.global().pad.get(f) == null) return;
            var g = s.global().*;
            g.clear(f);
            log.info("global: {t} unbound", .{f});
            return s.applyGlobal(g, out);
        },
    };
    const bound = switch (s.column) {
        .key => s.mapping().get(sl) != null,
        .pad => s.mapping().getPad(sl) != null,
    };
    if (!bound) return;
    var m = s.mapping().*;
    switch (s.column) {
        .key => m.clear(sl),
        .pad => m.clearPad(sl),
    }
    log.info("{t}: controller {d} {t} unbound ({t})", .{ s.section, sl.port + 1, sl.button, s.column });
    s.apply(m, out);
}

fn add(s: *Screen, out: *Effects) void {
    var m = s.mapping().*;
    m.addController() catch {
        s.msg.set("{s} has at most {d} controllers", .{ sectionLabel(s.section), m.system.maxCount() });
        out.push(.redraw);
        return;
    };
    s.tab = m.len - 1;
    log.info("{t}: controller {d} added", .{ s.section, m.len });
    s.apply(m, out);
}

fn remove(s: *Screen, out: *Effects) void {
    const m = s.mapping();
    if (m.len <= 1) {
        s.msg.set("Controller 1 required", .{});
        out.push(.redraw);
        return;
    }
    if (m.controllers[m.len - 1].bound()) {
        s.overlay = .{ .confirm = .remove };
        out.push(.redraw);
        return;
    }
    s.removeNow(out);
}

fn removeNow(s: *Screen, out: *Effects) void {
    var m = s.mapping().*;
    m.removeLast() catch return;
    if (s.tab >= m.len) s.tab = m.len - 1;
    log.info("{t}: controller {d} removed", .{ s.section, m.len + 1 });
    s.apply(m, out);
}

fn resetNow(s: *Screen, out: *Effects) void {
    const config_sets = s.store.reset(s.section);
    if (s.section != .global and s.tab >= s.mapping().len) s.tab = s.mapping().len - 1;
    log.info("{t}: reset", .{s.section});
    if (config_sets)
        s.msg.set("config.lua sets {s} itself: its value applies from the next start", .{sectionLabel(s.section)})
    else
        s.msg.clear();
    s.changed(out);
}

fn promptKey(s: *Screen, e: keys.Event, out: *Effects) void {
    if (e.kind != .press) return;
    const p = &s.overlay.?.prompt;
    if (actionFor(&prompt_keys, e)) |a| switch (a) {
        .back => {
            s.msg.clear();
            s.answered();
            return out.push(.redraw);
        },
        .accept => if (p.move) |m| {
            s.msg.clear();
            return switch (m) {
                .key => |k| s.bindNow(p.target.button, k.key, out),
                .pad => |i| s.bindPad(p.target, i.input, out),
            };
        },
        else => unreachable,
    };
    s.capture(e, out);
}

fn capture(s: *Screen, e: keys.Event, out: *Effects) void {
    const p = &s.overlay.?.prompt;
    out.push(.redraw);
    p.move = null;
    s.msg.clear();
    const sl = switch (p.target) {
        .button => |sl| sl,
        .function => return s.msg.set("Only a gamepad button can be bound here", .{}),
    };
    const k = map.normalize(e.key);
    const modifier = e.isModifierKey();
    if (e.mods.chord() and !modifier) return s.msg.set(chord_text, .{});
    if (keyname.bindable(k)) |why| return s.msg.set("{f}: {s}", .{ quoted(k), why });
    if (keyname.reservedWhy(k, s.config)) |why| {
        const role = std.mem.cutPrefix(u8, why, "the ") orelse std.mem.cutPrefix(u8, why, "a ") orelse why;
        return s.msg.set("{f} key reserved as {s}", .{ quoted(k), role });
    }
    if (s.mapping().find(k)) |at| {
        if (std.meta.eql(at, sl)) return s.answered();
        if (s.isStillToCome(at)) return s.bindNow(sl, k, out);
        p.move = .{ .key = .{ .key = k, .from = at } };
        return;
    }
    s.bindNow(sl, k, out);
}

fn bindNow(s: *Screen, sl: map.Slot, k: keys.Key, out: *Effects) void {
    var m = s.mapping().*;
    const displaced = m.bind(sl, k);
    log.info("{t}: controller {d} {t} bound to {f}{s}", .{ s.section, sl.port + 1, sl.button, keyname.gameFmt(k), if (displaced != null) " (moved)" else "" });
    s.apply(m, out);
    s.answered();
}

fn answered(s: *Screen) void {
    const in_turn = s.overlay.?.prompt.in_turn;
    if (!in_turn or s.row + 1 >= s.rowCount()) {
        s.overlay = null;
        return;
    }
    s.row += 1;
    s.overlay = .{ .prompt = .{ .target = s.target(), .in_turn = true } };
}

fn isStillToCome(s: *const Screen, sl: map.Slot) bool {
    const p = s.overlay.?.prompt;
    const row = std.mem.findScalar(map.Button, s.section.system().?.buttons(), sl.button).?;
    return p.in_turn and sl.port == p.target.button.port and row > s.row;
}

fn bindPad(s: *Screen, t: Target, i: Input, out: *Effects) void {
    switch (t) {
        .button => |sl| {
            var m = s.mapping().*;
            const moved = m.bindPad(sl, i) != null;
            log.info("{t}: controller {d} {t} bound to gamepad {f}{s}", .{ s.section, sl.port + 1, sl.button, i, if (moved) " (moved)" else "" });
            s.apply(m, out);
        },
        .function => |f| {
            var g = s.global().*;
            const moved = g.bind(f, i) != null;
            log.info("global: {t} bound to gamepad {f}{s}", .{ f, i, if (moved) " (moved)" else "" });
            s.tellCovered(t, i);
            s.applyGlobal(g, out);
        },
    }
    s.answered();
}

fn tellCovered(s: *Screen, t: Target, i: Input) void {
    var buttons: std.EnumSet(map.Button) = .empty;
    for (std.enums.values(map.System)) |sys| {
        const m = s.store.mapping(sys);
        for (0..m.len) |port| if (m.padButton(@intCast(port), i)) |b| buttons.insert(b);
    }
    if (buttons.count() == 0) return;
    var buf: [128]u8 = undefined;
    var w: Writer = .fixed(&buf);
    var it = buttons.iterator();
    while (it.next()) |b| w.print("{s}{s}", .{ if (w.end > 0) ", " else "", buttonLabel(b) }) catch break;
    s.msg.set("{s} no longer presses {s} in games", .{ s.padLabel(t, i), w.buffered() });
}

fn quoted(k: keys.Key) std.fmt.Alt(keys.Key, writeKeyQuoted) {
    return .{ .data = k };
}

const testing = std.testing;
const ConfigFile = @import("../config/Config.zig");
const pad_layout = @import("../testing/pad_layout.zig");

pub const Harness = struct {
    cfg: ConfigFile = .{},
    store: Store = undefined,
    screen: Screen = undefined,
    out: Effects = .{},

    fn create(config: Config) !*Harness {
        const h = try testing.allocator.create(Harness);
        h.init(config);
        return h;
    }

    pub fn init(h: *Harness, config: Config) void {
        h.* = .{};
        h.store = .init(&h.cfg, "/nonexistent/controls.lua");
        h.store.required = true;
        h.screen = .init(config, &h.store);
    }

    fn destroy(h: *Harness) void {
        testing.allocator.destroy(h);
    }

    pub fn press(h: *Harness, e: keys.Event) []const Effect {
        h.out.clear();
        h.screen.handle(.{ .key = e }, &h.out);
        return h.out.slice();
    }

    pub fn char(h: *Harness, c: u21) []const Effect {
        return h.press(.typed(c));
    }

    pub fn named(h: *Harness, n: keys.Named) []const Effect {
        return h.press(keys.Event.named(n));
    }

    pub fn pad(h: *Harness, i: Input) []const Effect {
        return h.padFrom(0, i);
    }

    fn tap(h: *Harness, i: Input) []const Effect {
        defer h.screen.padReleased(0, i);
        return h.pad(i);
    }

    fn padFrom(h: *Harness, port: ?u8, i: Input) []const Effect {
        h.out.clear();
        h.screen.padPressed(port, i, &h.out);
        return h.out.slice();
    }

    pub fn bindPads(h: *Harness, sys: map.System) void {
        pad_layout.bindAll(&h.store.systems.getPtr(sys).mapping);
    }

    pub fn openGlobal(h: *Harness) void {
        h.openAt(null);
        for (std.enums.values(map.Section)) |_| _ = h.char('k');
        _ = h.named(.enter);
    }

    fn selectFunction(h: *Harness, f: map.Function) void {
        h.screen.row = @intCast(std.mem.findScalar(map.Function, functions, f).?);
    }

    fn getPad(h: *Harness, port: u8, b: map.Button) ?Input {
        return h.screen.mapping().getPad(.{ .port = port, .button = b });
    }

    pub fn openAt(h: *Harness, at: ?map.System) void {
        h.out.clear();
        h.screen.open(at, &h.out);
    }

    fn get(h: *Harness, port: u8, b: map.Button) ?keys.Key {
        return h.screen.mapping().get(.{ .port = port, .button = b });
    }

    fn msg(h: *Harness) []const u8 {
        return h.screen.message() orelse "";
    }

    fn promptText(h: *Harness) ![]const u8 {
        const S = struct {
            var buf: [256]u8 = undefined;
        };
        var w: Writer = .fixed(&S.buf);
        try h.screen.writePrompt(&w);
        return w.buffered();
    }

    fn selectRow(h: *Harness, b: map.Button) void {
        h.screen.row = @intCast(std.mem.findScalar(map.Button, h.screen.section.system().?.buttons(), b).?);
    }
};

const has = Effects.has;

test "opens at the system list or at a system; Esc backs out one layer, then closes" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.openAt(null);
    try testing.expect(h.screen.is_open);
    try testing.expectEqual(Layer.list, h.screen.layer);
    try testing.expect(has(h.out.slice(), .redraw));

    _ = h.char('j');
    try testing.expectEqual(map.Section.nes, h.screen.section);
    _ = h.named(.down);
    _ = h.named(.down);
    _ = h.named(.down);
    try testing.expectEqual(map.Section.retropad, h.screen.section);
    _ = h.char('k');
    _ = h.named(.up);
    try testing.expectEqual(map.Section.nes, h.screen.section);

    for (0..4) |_| _ = h.char('k');
    try testing.expectEqual(map.Section.global, h.screen.section);
    _ = h.char('j');
    _ = h.char('j');

    for ([_]keys.Event{ keys.Event.char('l'), keys.Event.named(.right), keys.Event.named(.enter) }) |e| {
        h.screen.layer = .list;
        _ = h.press(e);
        try testing.expectEqual(Layer.view, h.screen.layer);
    }
    _ = h.char('h');
    try testing.expectEqual(Layer.list, h.screen.layer);
    _ = h.named(.right);
    _ = h.named(.left);
    try testing.expectEqual(Layer.list, h.screen.layer);
    _ = h.named(.right);
    _ = h.named(.escape);
    try testing.expectEqual(Layer.list, h.screen.layer);
    try testing.expectEqual(map.Section.nes, h.screen.section);
    try testing.expect(has(h.named(.escape), .closed));
    try testing.expect(!h.screen.is_open);

    h.openAt(.gb);
    try testing.expectEqual(Layer.view, h.screen.layer);
    try testing.expectEqual(map.Section.gb, h.screen.section);
    try testing.expectEqual(0, h.screen.tab);
    try testing.expectEqual(0, h.screen.row);
    _ = h.named(.escape);
    try testing.expectEqual(Layer.list, h.screen.layer);
    try testing.expectEqual(map.Section.gb, h.screen.section);
    _ = h.named(.escape);
    try testing.expect(!h.screen.is_open);
    try testing.expectEqual(0, h.char('j').len);
}

test "view: rows and tabs move without wrapping; held keys repeat moves only" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.openAt(.snes);
    _ = h.char('k');
    try testing.expectEqual(0, h.screen.row);
    for (0..20) |_| _ = h.char('j');
    try testing.expectEqual(11, h.screen.row);
    _ = h.named(.up);
    try testing.expectEqual(10, h.screen.row);
    _ = h.press(.{ .key = .{ .char = 'k' }, .kind = .repeat });
    try testing.expectEqual(9, h.screen.row);

    _ = h.char('H');
    try testing.expectEqual(0, h.screen.tab);
    _ = h.char('L');
    try testing.expectEqual(1, h.screen.tab);
    _ = h.char('L');
    try testing.expectEqual(1, h.screen.tab);
    _ = h.press(.{ .key = .{ .named = .tab }, .mods = .{ .shift = true } });
    try testing.expectEqual(0, h.screen.tab);
    _ = h.named(.tab);
    try testing.expectEqual(1, h.screen.tab);
    _ = h.named(.escape);
    _ = h.char('j');
    _ = h.named(.enter);
    try testing.expectEqual(map.Section.nes, h.screen.section);
    try testing.expectEqual(0, h.screen.tab);
    try testing.expectEqual(0, h.screen.row);
    _ = h.press(.{ .key = .{ .named = .enter }, .kind = .repeat });
    try testing.expectEqual(null, h.screen.overlay);
}

test "prompt: a free key is bound, applied and saved" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.openAt(.snes);
    h.selectRow(.a);
    _ = h.named(.enter);
    try testing.expectEqualStrings("Press a key or gamepad button\nfor controller 1 A · Esc cancels", try h.promptText());
    _ = h.press(.{ .key = .{ .named = .enter }, .kind = .repeat });
    _ = h.press(.{ .key = .{ .named = .enter }, .kind = .release });
    try testing.expect(h.screen.overlay != null);

    const fx = h.char('M');
    try testing.expect(has(fx, .{ .changed = .snes }));
    try testing.expect(has(fx, .redraw));
    try testing.expectEqual(null, h.screen.overlay);
    try testing.expect(h.get(0, .a).?.eql(.{ .char = 'm' }));
    try testing.expectEqual(ConfigFile.ControlsFrom.@"controls.lua", h.store.get(.snes).source);
    try testing.expect(h.store.get(.snes).saved != null);

    _ = h.char('L');
    _ = h.named(.enter);
    _ = h.named(.up);
    try testing.expect(h.get(1, .a).?.eql(.{ .named = .up }));
    h.selectRow(.b);
    _ = h.named(.enter);
    _ = h.press(.{ .key = .{ .named = .left_shift }, .mods = .{ .shift = true } });
    try testing.expect(h.get(1, .b).?.eql(.{ .named = .left_shift }));
}

test "prompt: Esc cancels; the leader and ? are keys like any other" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.openAt(.snes);
    h.selectRow(.a);
    _ = h.named(.enter);
    const fx = h.named(.escape);
    try testing.expectEqual(null, h.screen.overlay);
    try testing.expect(!has(fx, .{ .changed = .snes }));
    try testing.expect(h.get(0, .a).?.eql(.{ .char = 'l' }));
    try testing.expect(h.screen.is_open);

    _ = h.named(.enter);
    _ = h.char(' ');
    try testing.expect(h.screen.is_open);
    try testing.expectEqualStrings("Space key reserved as leader", h.msg());
    _ = h.char('?');
    try testing.expectEqual(null, h.screen.overlay);
    try testing.expect(h.get(0, .a).?.eql(.{ .char = '?' }));
}

test "prompt: refusals keep it waiting and say why" {
    var h = try Harness.create(.{ .leader = .{ .char = ',' }, .mode_key = .{ .ctrl = 'i' } });
    defer h.destroy();
    h.openAt(.snes);
    h.selectRow(.a);
    _ = h.named(.enter);
    const cases = [_]struct { keys.Event, []const u8 }{
        .{ keys.Event.char(','), "\",\" key reserved as leader" },
        .{ keys.Event.named(.escape), "" },
        .{ keys.Event.char('+'), "\"+\" key reserved as speed key" },
        .{ keys.Event.char('0'), "\"0\" key reserved as speed key" },
        .{ keys.Event.named(.tab), "Tab key reserved as mode key, as it arrives without the kitty keyboard protocol" },
        .{ .{ .key = .{ .char = 'x' }, .mods = .{ .ctrl = true } }, chord_text },
        .{ .{ .key = .{ .char = 'x' }, .mods = .{ .alt = true } }, chord_text },
        .{ .{ .key = .{ .char = 'x' }, .mods = .{ .super = true } }, chord_text },
        .{ .{ .key = .{ .named = .left_ctrl }, .mods = .{ .ctrl = true } }, "Left Ctrl: Ctrl, Alt, Super and Caps Lock can't be bound: holding one turns every other key into a chord, which never reaches the game" },
        .{ keys.Event.named(.caps_lock), "Caps Lock: Ctrl, Alt, Super and Caps Lock can't be bound: holding one turns every other key into a chord, which never reaches the game" },
    };
    for (cases) |c| {
        if (h.screen.overlay == null) _ = h.named(.enter);
        const fx = h.press(c[0]);
        try testing.expect(!has(fx, .{ .changed = .snes }));
        if (c[1].len == 0) continue;
        try testing.expect(h.screen.overlay.? == .prompt);
        try testing.expectEqualStrings(c[1], h.msg());
    }
    var q = try Harness.create(.{ .quick_save = .{ .function = 5 }, .quick_load = .{ .ctrl = 'h' } });
    defer q.destroy();
    q.openAt(.snes);
    q.selectRow(.a);
    _ = q.named(.enter);
    _ = q.named(.f5);
    try testing.expectEqualStrings("F5 key reserved as quick-save key", q.msg());
    _ = q.named(.backspace);
    try testing.expectEqualStrings("Backspace key reserved as quick-load key, as it arrives without the kitty keyboard protocol", q.msg());

    _ = h.char(' ');
    try testing.expectEqual(null, h.screen.overlay);
    try testing.expectEqual(null, h.screen.message());
    try testing.expect(h.get(0, .a).?.eql(.{ .char = ' ' }));
}

test "prompt: a key bound elsewhere is moved after Enter, or left by Esc" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.openAt(.snes);
    _ = h.char('L');
    h.selectRow(.a);
    _ = h.named(.enter);
    const fx = h.char('k');
    try testing.expect(!has(fx, .{ .changed = .snes }));
    try testing.expectEqualStrings("\"k\" is controller 1 B.\nEnter: move it here · Esc: cancel", try h.promptText());
    _ = h.named(.escape);
    try testing.expectEqual(null, h.screen.overlay);
    try testing.expect(h.get(0, .b).?.eql(.{ .char = 'k' }));
    try testing.expectEqual(null, h.get(1, .a));

    _ = h.named(.enter);
    _ = h.char('k');
    _ = h.char('m');
    try testing.expect(h.get(1, .a).?.eql(.{ .char = 'm' }));
    try testing.expect(h.get(0, .b).?.eql(.{ .char = 'k' }));

    _ = h.named(.enter);
    _ = h.char('k');
    try testing.expect(has(h.named(.enter), .{ .changed = .snes }));
    try testing.expect(h.get(1, .a).?.eql(.{ .char = 'k' }));
    try testing.expectEqual(null, h.get(0, .b));

    _ = h.named(.enter);
    const same = h.char('k');
    try testing.expectEqual(null, h.screen.overlay);
    try testing.expect(!has(same, .{ .changed = .snes }));
}

test "Backspace and Delete unbind; an unbound row does nothing" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.openAt(.nes);
    h.selectRow(.a);
    try testing.expect(has(h.named(.backspace), .{ .changed = .nes }));
    try testing.expectEqual(null, h.get(0, .a));
    try testing.expect(!has(h.named(.delete), .{ .changed = .nes }));
    h.selectRow(.b);
    try testing.expect(has(h.named(.delete), .{ .changed = .nes }));
    try testing.expectEqual(null, h.get(0, .b));
}

test "a adds a controller up to the maximum, saying so" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.openAt(.gb);
    try testing.expect(has(h.char('a'), .{ .changed = .gb }));
    try testing.expectEqual(2, h.screen.mapping().len);
    try testing.expectEqual(1, h.screen.tab);
    const fx = h.char('a');
    try testing.expect(!has(fx, .{ .changed = .gb }));
    try testing.expectEqualStrings("Game Boy has at most 2 controllers", h.msg());
    try testing.expect(has(h.char('j'), .redraw));
    try testing.expectEqual(null, h.screen.message());
}

test "d removes the last controller: at once when unbound, after a confirmation when bound; refused at 1" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.openAt(.snes);
    _ = h.char('L');
    try testing.expect(has(h.char('d'), .{ .changed = .snes }));
    try testing.expectEqual(1, h.screen.mapping().len);
    try testing.expectEqual(0, h.screen.tab);
    try testing.expect(!has(h.char('d'), .{ .changed = .snes }));
    try testing.expectEqualStrings("Controller 1 required", h.msg());

    _ = h.char('a');
    _ = h.named(.enter);
    _ = h.char('m');
    _ = h.char('d');
    try testing.expectEqual(Confirm.remove, h.screen.overlay.?.confirm);
    var buf: [128]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try h.screen.writeConfirm(&w);
    try testing.expectEqualStrings("Remove controller 2 and its bindings?", w.buffered());
    try testing.expect(!has(h.char('y'), .{ .changed = .snes }));
    try testing.expectEqual(null, h.screen.overlay);
    try testing.expectEqual(2, h.screen.mapping().len);
    _ = h.char('d');
    try testing.expect(has(h.named(.enter), .{ .changed = .snes }));
    try testing.expectEqual(1, h.screen.mapping().len);
}

test "R resets after a confirmation, and says when config.lua sets the system" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.openAt(.snes);
    _ = h.named(.backspace);
    _ = h.char('L');
    _ = h.char('R');
    try testing.expectEqual(Confirm.reset, h.screen.overlay.?.confirm);
    _ = h.named(.escape);
    try testing.expectEqual(null, h.screen.overlay);
    try testing.expectEqual(null, h.get(0, .up));

    _ = h.char('R');
    try testing.expect(has(h.named(.enter), .{ .changed = .snes }));
    const def = map.System.snes.defaults();
    try testing.expect(h.screen.mapping().eql(&def));
    try testing.expectEqual(null, h.store.get(.snes).saved);
    try testing.expectEqualStrings("", h.msg());

    h.store.systems.getPtr(.nes).config_sets = true;
    _ = h.named(.escape);
    _ = h.char('j');
    _ = h.named(.enter);
    _ = h.char('a');
    _ = h.char('L');
    try testing.expectEqual(2, h.screen.tab);
    _ = h.char('R');
    _ = h.named(.enter);
    try testing.expectEqual(1, h.screen.tab);
    try testing.expectEqualStrings("config.lua sets NES itself: its value applies from the next start", h.msg());
}

test "the leader closes from every layer but the prompt" {
    var h = try Harness.create(.{});
    defer h.destroy();
    const Setup = enum { list, view, help, confirm, err };
    for (std.enums.values(Setup)) |setup| {
        h.openAt(null);
        switch (setup) {
            .list => {},
            .view => _ = h.named(.enter),
            .help => _ = h.char('?'),
            .confirm => {
                _ = h.named(.enter);
                _ = h.char('R');
            },
            .err => h.screen.showError(&.{"boom"}, &h.out),
        }
        const fx = h.char(' ');
        try testing.expect(has(fx, .closed));
        try testing.expect(!h.screen.is_open);
        try testing.expectEqual(null, h.screen.overlay);
    }
    h.openAt(null);
    try testing.expect(!has(h.press(.{ .key = .{ .char = ' ' }, .kind = .repeat }), .closed));
    var g = try Harness.create(.{ .leader = .{ .function = 1 } });
    defer g.destroy();
    g.openAt(.snes);
    try testing.expect(!has(g.char(' '), .closed));
    try testing.expect(has(g.named(.f1), .closed));
}

test "Ctrl-C closes from every layer, the prompt included, and is handed on" {
    var h = try Harness.create(.{});
    defer h.destroy();
    const ctrl_c: keys.Event = .{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } };
    const Setup = enum { list, view, prompt, move, help, confirm, err };
    for (std.enums.values(Setup)) |setup| {
        h.openAt(.snes);
        switch (setup) {
            .list => _ = h.named(.escape),
            .view => {},
            .prompt => _ = h.named(.enter),
            .move => {
                _ = h.named(.enter);
                _ = h.char('k');
            },
            .help => _ = h.char('?'),
            .confirm => _ = h.char('R'),
            .err => h.screen.showError(&.{"boom"}, &h.out),
        }
        const fx = h.press(ctrl_c);
        try testing.expectEqual(2, fx.len);
        try testing.expectEqual(Effect.closed, fx[0]);
        try testing.expect(fx[1].handoff.eql(ctrl_c));
        try testing.expect(!h.screen.is_open);
        try testing.expect(h.get(0, .up).?.eql(.{ .char = 'e' }));
    }
}

test "gamepad column: l and h move between the columns, then to the list; Backspace clears only the selected one" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.bindPads(.snes);
    h.openAt(.snes);
    h.selectRow(.a);
    _ = h.char('l');
    try testing.expectEqual(Column.pad, h.screen.column);
    try testing.expectEqual(0, h.named(.right).len);
    try testing.expect(has(h.named(.backspace), .{ .changed = .snes }));
    try testing.expectEqual(null, h.getPad(0, .a));
    try testing.expect(h.get(0, .a).?.eql(.{ .char = 'l' }));
    try testing.expect(!has(h.named(.backspace), .{ .changed = .snes }));
    _ = h.named(.left);
    try testing.expectEqual(Column.key, h.screen.column);
    _ = h.named(.delete);
    try testing.expectEqual(null, h.get(0, .a));
    _ = h.char('h');
    try testing.expectEqual(Layer.list, h.screen.layer);

    _ = h.char('l');
    _ = h.char('l');
    _ = h.named(.escape);
    try testing.expectEqual(Layer.list, h.screen.layer);
    _ = h.char('l');
    try testing.expectEqual(Column.key, h.screen.column);
}

test "prompt: a gamepad press binds, from either column and on that controller only; without a prompt it does nothing" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.bindPads(.snes);
    h.openAt(.snes);
    h.selectRow(.a);
    try testing.expectEqual(0, h.pad(.r3).len);
    for ([_]Input{ .r3, .l2 }) |i| {
        _ = h.named(.enter);
        try testing.expect(has(h.pad(i), .{ .changed = .snes }));
        try testing.expectEqual(null, h.screen.overlay);
        try testing.expectEqual(i, h.getPad(0, .a));
        _ = h.char('l');
    }
    try testing.expect(h.get(0, .a).?.eql(.{ .char = 'l' }));
    try testing.expectEqual(.east, h.getPad(1, .a));
    _ = h.named(.enter);
    try testing.expect(has(h.char('m'), .{ .changed = .snes }));
    try testing.expect(h.get(0, .a).?.eql(.{ .char = 'm' }));
    try testing.expectEqual(.l2, h.getPad(0, .a));
}

test "prompt: a gamepad button bound elsewhere on the controller is moved after Enter; its own closes the prompt" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.bindPads(.snes);
    h.openAt(.snes);
    h.selectRow(.a);
    _ = h.named(.enter);
    try testing.expect(!has(h.pad(.south), .{ .changed = .snes }));
    try testing.expectEqualStrings("South is controller 1 B.\nEnter: move it here · Esc: cancel", try h.promptText());
    _ = h.named(.escape);
    try testing.expectEqual(.south, h.getPad(0, .b));

    _ = h.named(.enter);
    _ = h.pad(.south);
    _ = h.char('k');
    try testing.expectEqualStrings("\"k\" is controller 1 B.\nEnter: move it here · Esc: cancel", try h.promptText());
    _ = h.pad(.south);
    try testing.expect(has(h.named(.enter), .{ .changed = .snes }));
    try testing.expectEqual(.south, h.getPad(0, .a));
    try testing.expectEqual(null, h.getPad(0, .b));
    try testing.expect(h.get(0, .b).?.eql(.{ .char = 'k' }));

    _ = h.named(.enter);
    try testing.expect(!has(h.pad(.south), .{ .changed = .snes }));
    try testing.expectEqual(null, h.screen.overlay);
}

test "prompt: only the controller's own gamepad answers; any does where it has none, and in Global" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.screen.gamepads[0] = .init(.{ .name = "One" });
    h.openAt(.snes);
    h.selectRow(.a);
    _ = h.named(.enter);
    for ([_]?u8{ 1, 5, null }) |other| try testing.expectEqual(0, h.padFrom(other, .r3).len);
    try testing.expect(h.screen.overlay.? == .prompt);
    try testing.expect(has(h.padFrom(0, .r3), .{ .changed = .snes }));
    try testing.expectEqual(.r3, h.getPad(0, .a));

    _ = h.char('L');
    for ([_]?u8{ 0, 1, null }, [_]Input{ .l3, .l2, .r2 }) |other, i| {
        _ = h.named(.enter);
        try testing.expect(has(h.padFrom(other, i), .{ .changed = .snes }));
        try testing.expectEqual(i, h.getPad(1, .a));
    }

    h.openGlobal();
    _ = h.named(.enter);
    try testing.expect(has(h.padFrom(3, .l1), .{ .changed = .global }));
}

test "R leaves no gamepad button, and a controller with only those asks before it goes" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.bindPads(.snes);
    h.openAt(.snes);
    _ = h.char('d');
    try testing.expectEqual(Confirm.remove, h.screen.overlay.?.confirm);
    _ = h.named(.escape);
    _ = h.char('R');
    try testing.expect(has(h.named(.enter), .{ .changed = .snes }));
    try testing.expect(h.screen.mapping().eql(&map.System.snes.defaults()));
    for (h.screen.mapping().slice()) |*c| try testing.expect(!c.padBound());
}

test "prompt: a gamepad button of Global is refused, naming its function" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.store.global.mapping.pad.set(.normal_speed, .r3);
    h.openAt(.snes);
    _ = h.named(.enter);
    try testing.expect(!has(h.pad(.r3), .{ .changed = .snes }));
    try testing.expectEqualStrings("R3 reserved as Normal speed (Global)", h.msg());
    try testing.expect(h.screen.overlay.? == .prompt);
    try testing.expect(has(h.pad(.l3), .{ .changed = .snes }));
    try testing.expectEqual(null, h.screen.message());
}

test "Global: only gamepad buttons bind; one a game uses says so; moving, clearing and resetting" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.bindPads(.snes);
    h.openGlobal();
    try testing.expectEqual(Layer.view, h.screen.layer);
    h.selectFunction(.pause);
    _ = h.named(.enter);
    try testing.expectEqualStrings("Press a gamepad button\nfor Pause · Esc cancels", try h.promptText());
    try testing.expect(!has(h.char('m'), .{ .changed = .global }));
    try testing.expectEqualStrings("Only a gamepad button can be bound here", h.msg());
    try testing.expect(has(h.pad(.r3), .{ .changed = .global }));
    try testing.expectEqual(null, h.screen.message());
    try testing.expectEqual(.r3, h.screen.global().pad.get(.pause));
    try testing.expectEqual(.r3, h.store.global.saved.?.pad.get(.pause));

    h.selectFunction(.mute);
    _ = h.named(.enter);
    _ = h.pad(.r3);
    try testing.expectEqualStrings("R3 is Pause.\nEnter: move it here · Esc: cancel", try h.promptText());
    try testing.expect(has(h.named(.enter), .{ .changed = .global }));
    try testing.expectEqual(null, h.screen.global().pad.get(.pause));
    try testing.expectEqual(.r3, h.screen.global().pad.get(.mute));

    _ = h.named(.enter);
    try testing.expect(has(h.pad(.south), .{ .changed = .global }));
    try testing.expectEqualStrings("South no longer presses B in games", h.msg());
    _ = h.named(.enter);
    _ = h.pad(.lstick_up);
    try testing.expectEqualStrings("L-stick up no longer presses Up in games", h.msg());

    for ([_]u21{ 'a', 'd', 'L', 'H', 'l' }) |c| try testing.expect(!has(h.char(c), .{ .changed = .global }));
    try testing.expectEqual(null, h.screen.overlay);
    try testing.expect(has(h.named(.backspace), .{ .changed = .global }));
    try testing.expect(!has(h.named(.backspace), .{ .changed = .global }));

    _ = h.named(.enter);
    _ = h.pad(.r3);
    _ = h.char('R');
    try testing.expect(has(h.named(.enter), .{ .changed = .global }));
    try testing.expect(h.screen.global().eql(&.{}));
    try testing.expectEqual(null, h.store.global.saved);
    try testing.expectEqualStrings("", h.msg());
    _ = h.char('h');
    try testing.expectEqual(Layer.list, h.screen.layer);
}

test "help: ? opens it, it scrolls and closes" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.openAt(.snes);
    h.screen.setPageRows(5);
    _ = h.char('?');
    try testing.expect(h.screen.overlay.? == .help);
    _ = h.char('j');
    _ = h.press(.{ .key = .{ .named = .down }, .kind = .repeat });
    try testing.expectEqual(2, h.screen.help_scroll);
    _ = h.named(.page_down);
    try testing.expectEqual(7, h.screen.help_scroll);
    _ = h.char('k');
    try testing.expectEqual(6, h.screen.help_scroll);
    _ = h.char('G');
    h.screen.clampHelpScroll(9);
    try testing.expectEqual(9, h.screen.help_scroll);
    _ = h.char('g');
    try testing.expectEqual(0, h.screen.help_scroll);
    _ = h.named(.backspace);
    try testing.expect(h.get(0, .up).?.eql(.{ .char = 'e' }));
    _ = h.named(.escape);
    for ([_]keys.Event{ keys.Event.char('?'), keys.Event.named(.escape), keys.Event.named(.enter) }) |e| {
        _ = h.char('?');
        _ = h.press(e);
        try testing.expectEqual(null, h.screen.overlay);
        try testing.expectEqual(Layer.view, h.screen.layer);
    }
}

test "help is generated from the tables" {
    var buf: [64]u8 = undefined;
    var w: Writer = .fixed(&buf);
    for (view_keys) |b| if (b.action == .close) try b.writeKeys(.{ .function = 2 }, &w);
    try testing.expectEqualStrings("F2", w.buffered());
    w = .fixed(&buf);
    try view_keys[2].writeKeys(.space, &w);
    try testing.expectEqualStrings("H Shift-Tab", w.buffered());
    var n: usize = 0;
    for (help_sections) |sec| n += sec.bindings.len;
    try testing.expect(n > 20);
}

test "an error box closes on any key" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.openAt(.snes);
    var long: [2000]u8 = @splat('x');
    h.screen.showError(&.{ "could not save controls.lua: AccessDenied", "kept until remoo quits", &long }, &h.out);
    try testing.expectEqual(3, h.screen.errLines().len);
    try testing.expectEqualStrings("kept until remoo quits", h.screen.errLines()[1]);
    try testing.expect(h.screen.errLines()[2].len < long.len);
    _ = h.char('j');
    try testing.expectEqual(null, h.screen.overlay);
    try testing.expectEqual(0, h.screen.row);
}

test "warnings: not saved, not required; none when both hold" {
    var h = try Harness.create(.{});
    defer h.destroy();
    try testing.expectEqual(null, h.screen.warning());
    h.store.required = false;
    try testing.expectEqualStrings(not_required_text, h.screen.warning().?);
    h.store.path = null;
    try testing.expectEqualStrings(not_saved_text, h.screen.warning().?);
}

test "key labels" {
    const cases = [_]struct { keys.Key, []const u8 }{
        .{ .{ .char = 'l' }, "l" },
        .{ .{ .char = ' ' }, "Space" },
        .{ .{ .char = ';' }, ";" },
        .{ .{ .named = .up }, "↑" },
        .{ .{ .named = .f5 }, "F5" },
        .{ .{ .named = .f12 }, "F12" },
        .{ .{ .named = .right_shift }, "Right Shift" },
        .{ .{ .named = .page_down }, "PgDn" },
    };
    for (cases) |c| {
        var buf: [32]u8 = undefined;
        var w: Writer = .fixed(&buf);
        try writeKey(c[0], &w);
        try testing.expectEqualStrings(c[1], w.buffered());
    }
}

test "prompts and messages name a button as it is printed on the gamepad" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.bindPads(.snes);
    h.screen.label_style = .symbols;
    h.screen.setGamepad(0, .init(.{ .name = "DualSense", .labels = labels.for_tests.sample(.ps5) }));
    h.store.global.mapping.pad.set(.pause, .start);
    h.openAt(.snes);
    h.selectRow(.a);
    _ = h.named(.enter);
    _ = h.pad(.south);
    try testing.expectEqualStrings("✕ is controller 1 B.\nEnter: move it here · Esc: cancel", try h.promptText());
    _ = h.pad(.start);
    try testing.expectEqualStrings("Options reserved as Pause (Global)", h.msg());
    _ = h.named(.escape);

    h.openGlobal();
    h.selectFunction(.mute);
    _ = h.named(.enter);
    _ = h.pad(.east);
    try testing.expectEqualStrings("○ no longer presses A in games", h.msg());
    h.screen.setGamepad(0, null);
    _ = h.named(.enter);
    _ = h.pad(.west);
    try testing.expectEqualStrings("West no longer presses Y in games", h.msg());
}

test "b asks for each button in turn: with keys, a gamepad or both; the last one ends it" {
    const Answer = enum { key, pad, mixed };
    const inputs = [_]Input{ .dpup, .dpdown, .dpleft, .dpright, .east, .south, .north, .west, .l1, .r1, .start, .select };
    for (std.enums.values(Answer)) |answer| {
        var h = try Harness.create(.{});
        defer h.destroy();
        h.openAt(.snes);
        _ = h.char('L');
        h.selectRow(.x);
        try testing.expect(has(h.char('b'), .redraw));
        const buttons = map.System.snes.buttons();
        for (buttons, inputs, 0..) |b, i, n| {
            var buf: [128]u8 = undefined;
            try testing.expectEqualStrings(
                try std.mem.print(&buf, "{d}/12: Press a key or gamepad button\nfor controller 2 {s} · Esc skips", .{ n + 1, buttonLabel(b) }),
                try h.promptText(),
            );
            try testing.expectEqual(n, h.screen.row);
            const f: keys.Named = @fromBackingInt(@intCast(@backingInt(keys.Named.f1) + n));
            const with_key = answer == .key or (answer == .mixed and n % 2 == 0);
            try testing.expect(has(if (with_key) h.named(f) else h.tap(i), .{ .changed = .snes }));
            if (with_key) try testing.expect(h.get(1, b).?.eql(.{ .named = f })) else try testing.expectEqual(i, h.getPad(1, b));
        }
        try testing.expectEqual(null, h.screen.overlay);
        try testing.expectEqual(Layer.view, h.screen.layer);
        try testing.expect(h.store.get(.snes).saved != null);
    }
}

test "b: Esc skips one button, and skipping all changes nothing" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.bindPads(.snes);
    const before = h.store.mapping(.snes).*;
    h.openAt(.snes);
    _ = h.char('b');
    for (0..12) |n| {
        try testing.expectEqual(n, h.screen.row);
        try testing.expect(h.screen.overlay.? == .prompt);
        try testing.expect(!has(h.named(.escape), .{ .changed = .snes }));
    }
    try testing.expectEqual(null, h.screen.overlay);
    try testing.expect(h.screen.is_open);
    try testing.expect(h.screen.mapping().eql(&before));
}

test "b: an input of a button still to come moves at once; one of an earlier button or another controller asks" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.bindPads(.snes);
    h.openAt(.snes);
    _ = h.char('b');
    try testing.expect(has(h.char('k'), .{ .changed = .snes }));
    try testing.expect(h.get(0, .up).?.eql(.{ .char = 'k' }));
    try testing.expectEqual(null, h.get(0, .b));
    try testing.expect(has(h.tap(.south), .{ .changed = .snes }));
    try testing.expectEqual(.south, h.getPad(0, .down));
    try testing.expectEqual(null, h.getPad(0, .b));

    try testing.expect(!has(h.char('k'), .{ .changed = .snes }));
    try testing.expectEqualStrings("3/12: \"k\" is controller 1 Up.\nEnter: move it here · Esc: skip", try h.promptText());
    try testing.expect(!has(h.tap(.south), .{ .changed = .snes }));
    try testing.expectEqualStrings("3/12: South is controller 1 Down.\nEnter: move it here · Esc: skip", try h.promptText());
    try testing.expect(has(h.named(.enter), .{ .changed = .snes }));
    try testing.expectEqual(.south, h.getPad(0, .left));
    try testing.expectEqual(null, h.getPad(0, .down));

    _ = h.char('k');
    try testing.expect(!has(h.named(.escape), .{ .changed = .snes }));
    try testing.expectEqual(4, h.screen.row);
    try testing.expect(h.get(0, .up).?.eql(.{ .char = 'k' }));

    try testing.expect(!has(h.char('l'), .{ .changed = .snes }));
    try testing.expectEqual(5, h.screen.row);
    try testing.expect(h.get(0, .a).?.eql(.{ .char = 'l' }));

    _ = h.press(.{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } });
    h.openAt(.snes);
    _ = h.char('L');
    _ = h.char('b');
    try testing.expect(!has(h.char('j'), .{ .changed = .snes }));
    try testing.expectEqualStrings("1/12: \"j\" is controller 1 Y.\nEnter: move it here · Esc: skip", try h.promptText());
}

test "b: an input Global uses or a key that can't be bound is refused, and the same button is asked for again" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.store.global.mapping.pad.set(.pause, .r3);
    h.openAt(.snes);
    _ = h.char('b');
    try testing.expect(!has(h.tap(.r3), .{ .changed = .snes }));
    try testing.expectEqualStrings("R3 reserved as Pause (Global)", h.msg());
    _ = h.char(' ');
    try testing.expectEqualStrings("Space key reserved as leader", h.msg());
    try testing.expectEqual(0, h.screen.row);
    try testing.expect(has(h.tap(.l3), .{ .changed = .snes }));
    try testing.expectEqual(.l3, h.getPad(0, .up));
    try testing.expectEqual(1, h.screen.row);
    try testing.expectEqual(null, h.screen.message());
}

test "b: nothing held falls through to the next button" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.openAt(.snes);
    _ = h.char('b');
    _ = h.char('m');
    _ = h.press(.{ .key = .{ .char = 'm' }, .kind = .repeat });
    _ = h.press(.{ .key = .{ .char = 'm' }, .kind = .release });
    try testing.expectEqual(1, h.screen.row);
    try testing.expectEqual(null, h.screen.overlay.?.prompt.move);

    _ = h.pad(.j07);
    try testing.expectEqual(2, h.screen.row);
    _ = h.pad(.@"axis5+");
    h.screen.padReleased(0, .j07);
    _ = h.pad(.j08);
    h.screen.padReleased(0, .@"axis5+");
    try testing.expectEqual(2, h.screen.row);
    h.screen.padReleased(0, .j08);
    _ = h.tap(.j08);
    try testing.expectEqual(.j08, h.getPad(0, .left));

    _ = h.pad(.j09);
    h.screen.padGone(0);
    _ = h.tap(.j10);
    try testing.expectEqual(.j10, h.getPad(0, .a));
}

test "b: Ctrl-C closes, keeping what was bound; in Global b does nothing" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.openAt(.snes);
    _ = h.char('b');
    _ = h.char('m');
    const ctrl_c: keys.Event = .{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } };
    const fx = h.press(ctrl_c);
    try testing.expectEqual(Effect.closed, fx[0]);
    try testing.expect(fx[1].handoff.eql(ctrl_c));
    try testing.expect(!h.screen.is_open);
    try testing.expect(h.get(0, .up).?.eql(.{ .char = 'm' }));

    h.openGlobal();
    try testing.expectEqual(0, h.char('b').len);
    try testing.expectEqual(null, h.screen.overlay);
}
