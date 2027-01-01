const std = @import("std");
const keys = @import("keys.zig");
const replies = @import("replies.zig");
const CellPx = @import("caps.zig").CellPx;
const text = @import("text.zig");
const time = @import("../time.zig");

const Event = keys.Event;
const Input = keys.Input;
const Mods = keys.Mods;
const Named = keys.Named;

pub const Mode = enum { kitty, legacy };

pub const stale_ns: i96 = 100 * std.time.ns_per_ms;

pub const paste_idle_ns: i96 = 500 * std.time.ns_per_ms;

pub const query_timeout_ns: i96 = 2 * std.time.ns_per_s;

pub const unfinished_ns: i96 = 2 * std.time.ns_per_s;

pub const trust_ns: i96 = std.time.ns_per_s;

pub const Answer = enum { active, inactive };

const Query = struct {
    sent_ns: ?i96,
    flags: ?u32 = null,
};

const Held = struct {
    const capacity = 1024;

    inputs: [capacity]Input = undefined,
    len: usize = 0,
    taken: usize = 0,
    state: union(enum) { empty, waiting: i96, releasing: enum { all, key_codes } } = .empty,

    fn push(h: *Held, in: Input) void {
        if (h.len == capacity) return log.warn("more than {d} inputs while waiting for the terminal's answer; dropping one", .{capacity});
        h.inputs[h.len] = in;
        h.len += 1;
    }

    fn take(h: *Held) ?Input {
        if (h.state != .releasing) return null;
        while (h.taken < h.len) {
            const in = h.inputs[h.taken];
            h.taken += 1;
            if (h.state.releasing == .all or !isPlain(in)) return in;
        }
        h.len = 0;
        h.taken = 0;
        h.state = .empty;
        return null;
    }

    fn release(h: *Held, active: bool) void {
        if (h.state != .waiting) return;
        log.debug("{s} {d} held inputs", .{ if (active) "releasing" else "dropping the plain characters of", h.len });
        h.state = .{ .releasing = if (active) .all else .key_codes };
    }
};

fn isPlain(in: Input) bool {
    return in == .key and in.key.no_release;
}

const paste_end = "\x1b[201~";

const log = std.log.scoped(.input);

const Paste = struct {
    bytes: usize = 0,
    matched: u8 = 0,
    owed: u8 = 0,
    paid: u8 = 0,

    fn expects(p: *const Paste, b: u8) bool {
        return b == paste_end[p.matched];
    }

    fn payOwed(p: *Paste) ?Input {
        if (p.paid == p.owed) return null;
        defer p.paid += 1;
        return .{ .paste = .{ .char = paste_end[p.paid] } };
    }
};

pub const Decoder = struct {
    mode: Mode,
    parser: replies.Parser = .{},
    last_ns: ?i96 = null,
    query: ?Query = null,
    answer: ?Answer = null,
    cell_px: ?CellPx = null,
    suspect: bool = false,
    utf8: [4]u8 = undefined,
    utf8_len: u3 = 0,
    utf8_need: u3 = 0,
    utf8_alt: bool = false,
    queued: ?Input = null,
    paste: ?Paste = null,
    held: Held = .{},
    now_ns: i96 = 0,
    active_ns: ?i96 = null,

    pub fn init(mode: Mode) Decoder {
        return .{ .mode = mode, .query = if (mode == .kitty) .{ .sent_ns = null } else null };
    }

    pub fn wantsQuery(d: *const Decoder) bool {
        return d.suspect;
    }

    pub fn querySent(d: *Decoder, now_ns: i96) void {
        d.suspect = false;
        d.query = .{ .sent_ns = now_ns };
    }

    pub fn takeAnswer(d: *Decoder) ?Answer {
        defer d.answer = null;
        return d.answer;
    }

    pub fn takeCellPx(d: *Decoder) ?CellPx {
        defer d.cell_px = null;
        return d.cell_px;
    }

    pub fn switchToLegacy(d: *Decoder) void {
        d.mode = .legacy;
        d.suspect = false;
    }

    pub fn switchToKitty(d: *Decoder) void {
        d.mode = .kitty;
        d.suspect = false;
    }

    pub fn feed(d: *Decoder, bytes: []const u8, now_ns: i96) Iterator {
        d.now_ns = now_ns;
        if (bytes.len > 0) {
            if (d.paste != null) {
                d.expirePaste();
            } else if (d.last_ns) |last| if (now_ns - last >= d.patience(bytes[0])) {
                d.queued = d.takeStale();
            };
            d.last_ns = now_ns;
        }
        return .{ .d = d, .rest = bytes };
    }

    fn patience(d: *const Decoder, next: u8) i96 {
        if (d.mode == .legacy) return stale_ns;
        return if (d.parser.pendingLoneEsc() and !replies.introducesSequence(next)) stale_ns else unfinished_ns;
    }

    pub fn deadline(d: *const Decoder) ?i96 {
        return time.earliest(time.earliest(d.queryDeadline(), d.heldDeadline()), d.inputDeadline());
    }

    fn queryDeadline(d: *const Decoder) ?i96 {
        const q = d.query orelse return null;
        return (q.sent_ns orelse return null) + query_timeout_ns;
    }

    fn heldDeadline(d: *const Decoder) ?i96 {
        return if (d.held.state == .waiting) d.held.state.waiting + query_timeout_ns else null;
    }

    fn inputDeadline(d: *const Decoder) ?i96 {
        const last = d.last_ns orelse return null;
        if (d.paste != null) return last + paste_idle_ns;
        if (!d.parser.pendingLoneEsc()) return null;
        if (d.mode == .kitty and (d.query != null or d.suspect)) return null;
        return last + stale_ns;
    }

    pub fn expire(d: *Decoder, now_ns: i96) ?Input {
        d.now_ns = now_ns;
        d.expireQuery();
        if (d.heldDeadline()) |hd| if (now_ns >= hd) d.held.release(false);
        if (d.held.take()) |in| return in;
        const dl = d.inputDeadline() orelse return null;
        if (now_ns < dl) return null;
        if (d.paste != null) {
            d.expirePaste();
            return null;
        }
        if (d.mode == .kitty) {
            d.suspectLegacy();
            return null;
        }
        return d.takeStale();
    }

    fn expireQuery(d: *Decoder) void {
        const qd = d.queryDeadline() orelse return;
        if (d.now_ns < qd) return;
        log.warn("no answer to the kitty keyboard query in {d} ms; taking the protocol as inactive", .{@divTrunc(query_timeout_ns, std.time.ns_per_ms)});
        if (d.mode == .kitty and d.parser.pendingLoneEsc()) d.parser = .{};
        d.answered(.inactive);
    }

    fn expirePaste(d: *Decoder) void {
        if (d.now_ns < d.last_ns.? + paste_idle_ns) return;
        log.warn("paste: no end marker after {d} bytes; taking it as ended", .{d.paste.?.bytes});
        d.endPaste();
    }

    fn answered(d: *Decoder, answer: Answer) void {
        d.query = null;
        d.answer = answer;
        d.active_ns = if (answer == .active) d.now_ns else null;
        d.held.release(answer == .active);
    }

    fn startPaste(d: *Decoder) Input {
        d.paste = .{};
        d.utf8_need = 0;
        return .{ .paste = .start };
    }

    fn endPaste(d: *Decoder) void {
        d.paste = null;
        d.utf8_need = 0;
    }

    fn pasteByte(d: *Decoder, b: u8) ?Input {
        const p = &d.paste.?;
        p.bytes += 1;
        if (p.expects(b)) {
            p.matched += 1;
            if (p.matched == paste_end.len) {
                log.debug("paste: {d} bytes", .{p.bytes - paste_end.len});
                d.endPaste();
            }
            return null;
        }
        if (b >= 0x80) return .{ .paste = .{ .char = d.utf8Next(b) orelse return null } };
        d.utf8_need = 0;
        return .{ .paste = .{ .char = b } };
    }

    fn takeStale(d: *Decoder) ?Input {
        const esc = d.parser.pendingLoneEsc();
        d.parser = .{};
        d.utf8_need = 0;
        return if (esc) d.plain(.named(.escape)) else null;
    }

    fn plain(d: *const Decoder, e: Event) Input {
        var ev = e;
        ev.no_release = d.mode == .kitty;
        return .{ .key = ev };
    }

    fn suspectLegacy(d: *Decoder) void {
        if (d.mode == .kitty and d.query == null) d.suspect = true;
    }

    fn isTrusted(d: *const Decoder) bool {
        return d.now_ns - (d.active_ns orelse return false) < trust_ns;
    }

    fn admit(d: *Decoder, in: Input) ?Input {
        if (in == .key and in.key.kind == .press and in.key.isCtrlC()) return in;
        if (isPlain(in)) {
            if (d.answer == .inactive) return null;
            if (d.held.state == .empty) {
                if (d.isTrusted()) return in;
                d.held.state = .{ .waiting = d.now_ns };
            }
            d.suspectLegacy();
        } else if (d.held.state == .empty) return in;
        d.held.push(in);
        return null;
    }

    pub const Iterator = struct {
        d: *Decoder,
        rest: []const u8,

        pub fn next(it: *Iterator) ?Input {
            const d = it.d;
            while (true) {
                if (d.held.take()) |in| return in;
                if (it.decoded()) |in| {
                    if (d.admit(in)) |admitted| return admitted;
                } else if (d.held.state != .releasing) return null;
            }
        }

        fn decoded(it: *Iterator) ?Input {
            const d = it.d;
            if (d.queued) |q| {
                d.queued = null;
                return q;
            }
            while (it.rest.len > 0 and d.held.state != .releasing) {
                const b = it.rest[0];
                if (d.paste) |*p| {
                    if (p.payOwed()) |in| return in;
                    if (p.matched > 0 and !p.expects(b)) {
                        p.owed = p.matched;
                        p.paid = 0;
                        p.matched = 0;
                        continue;
                    }
                } else if (b == 0x1b and d.mode == .kitty and d.parser.pendingLoneEsc()) return d.takeStale();
                it.rest = it.rest[1..];
                if (d.paste != null) {
                    if (d.pasteByte(b)) |in| return in;
                    continue;
                }
                if (b == 0x03) {
                    d.parser = .{};
                    d.utf8_need = 0;
                    if (!d.isTrusted()) d.suspectLegacy();
                    return .{ .key = .{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } } };
                }
                const e = d.parser.feed(b) orelse continue;
                if (d.decode(e)) |in| return in;
            }
            return null;
        }
    };

    fn decode(d: *Decoder, e: replies.Event) ?Input {
        switch (e.kind) {
            .byte => return d.byte(e.raw[0], false),
            .kitty_keyboard => {
                if (d.query) |*q| q.flags = e.keyboardFlags() orelse 0;
                return null;
            },
            .da1 => {
                if (d.query) |q| d.answered(if ((q.flags orelse 0) != 0) .active else .inactive);
                return null;
            },
            .cell_px => {
                if (e.dims()) |hw| if (hw[0] > 0 and hw[1] > 0) {
                    d.cell_px = .{ .w = hw[1], .h = hw[0] };
                };
                return null;
            },
            .other => {},
            else => return null,
        }
        const raw = e.raw;
        if (raw.len < 2 or raw[0] != 0x1b) return null;
        return switch (raw[1]) {
            '[' => if (raw.len >= 3) d.csi(raw[2 .. raw.len - 1], raw[raw.len - 1]) else null,
            'O' => if (raw.len == 3) d.ss3(raw[2]) else null,
            'P', '_', ']', 'X', '^' => null,
            else => if (raw.len == 2) d.byte(raw[1], true) else null,
        };
    }

    fn byte(d: *Decoder, b: u8, alt: bool) ?Input {
        if (b >= 0x80) return d.utf8Byte(b, alt);
        d.utf8_need = 0;
        var ev = legacyByte(b);
        if (alt) ev.mods.alt = true;
        return d.plain(ev);
    }

    fn utf8Byte(d: *Decoder, b: u8, alt: bool) ?Input {
        if (d.utf8_need == 0 or b & 0xc0 != 0x80) d.utf8_alt = alt;
        var ev: Event = .char(d.utf8Next(b) orelse return null);
        ev.mods.alt = d.utf8_alt;
        return d.plain(ev);
    }

    fn utf8Next(d: *Decoder, b: u8) ?u21 {
        if (d.utf8_need > 0 and b & 0xc0 == 0x80) {
            d.utf8[d.utf8_len] = b;
            d.utf8_len += 1;
            if (d.utf8_len < d.utf8_need) return null;
            d.utf8_need = 0;
            return text.decodeCodePoint(d.utf8[0..d.utf8_len]);
        }
        const n = std.unicode.utf8ByteSequenceLength(b) catch {
            d.utf8_need = 0;
            return null;
        };
        d.utf8[0] = b;
        d.utf8_len = 1;
        d.utf8_need = n;
        return null;
    }

    fn ss3(d: *Decoder, final: u8) ?Input {
        const n = letterKey(final) orelse return null;
        return d.plain(.named(n));
    }

    fn csi(d: *Decoder, params: []const u8, final: u8) ?Input {
        if (params.len > 0 and (params[0] < '0' or params[0] > '9') and params[0] != ';' and params[0] != ':') return null;
        var fields: [3][]const u8 = .{ "", "", "" };
        var it = std.mem.splitScalar(u8, params, ';');
        for (&fields) |*f| f.* = it.next() orelse break;
        switch (final) {
            'I', 'O' => return if (params.len == 0) .{ .focus = final == 'I' } else null,
            'u' => return kittyKey(fields),
            'Z' => return d.plain(.{ .key = .{ .named = .tab }, .mods = .{ .shift = true } }),
            '~' => {
                const num = parseNum(sub(fields[0], 0)) orelse return null;
                if (num == 27) return modifyOtherKeys(fields);
                if (std.mem.eql(u8, params, "200")) return d.startPaste();
                if (num == 200 or num == 201) return null;
                const n = tildeKey(num) orelse return null;
                return withEventMods(.named(n), fields[1]);
            },
            else => {
                const n = letterKey(final) orelse return null;
                if (fields[0].len > 0 and !std.mem.eql(u8, sub(fields[0], 0), "1")) return null;
                return withEventMods(.named(n), fields[1]);
            },
        }
    }
};

fn modifyOtherKeys(fields: [3][]const u8) ?Input {
    const code = parseNum(fields[2]) orelse return null;
    var ev = codeKey(code) orelse return null;
    ev.mods = parseMods(fields[1]) orelse return null;
    return .{ .key = ev };
}

fn kittyKey(fields: [3][]const u8) ?Input {
    const code = parseNum(sub(fields[0], 0)) orelse return null;
    var ev = codeKey(code) orelse return null;
    if (ev.key == .char) {
        if (parseNum(sub(fields[0], 1))) |s| if (s >= 0x20 and s <= 0x10ffff) {
            ev.shifted = @intCast(s);
        };
    }
    return withEventMods(ev, fields[1]);
}

fn withEventMods(ev0: Event, field: []const u8) ?Input {
    var ev = ev0;
    const m = parseMods(sub(field, 0)) orelse return null;
    ev.mods.shift = ev.mods.shift or m.shift;
    ev.mods.alt = m.alt;
    ev.mods.ctrl = m.ctrl;
    ev.mods.super = m.super;
    ev.kind = switch (parseNum(sub(field, 1)) orelse 1) {
        1 => .press,
        2 => .repeat,
        3 => .release,
        else => return null,
    };
    return .{ .key = ev };
}

fn parseMods(s: []const u8) ?Mods {
    if (s.len == 0) return Mods.none;
    const v = parseNum(s) orelse return null;
    if (v == 0) return null;
    const bits = v - 1;
    return .{
        .shift = bits & 1 != 0,
        .alt = bits & 2 != 0,
        .ctrl = bits & 4 != 0,
        .super = bits & (8 | 16 | 32) != 0,
    };
}

fn codeKey(code: u32) ?Event {
    const named: ?Named = switch (code) {
        27 => .escape,
        13 => .enter,
        9 => .tab,
        127, 8 => .backspace,
        57358 => .caps_lock,
        57414 => .enter,
        57417 => .left,
        57418 => .right,
        57419 => .up,
        57420 => .down,
        57421 => .page_up,
        57422 => .page_down,
        57423 => .home,
        57424 => .end,
        57425 => .insert,
        57426 => .delete,
        57441 => .left_shift,
        57442 => .left_ctrl,
        57443 => .left_alt,
        57444 => .left_super,
        57447 => .right_shift,
        57448 => .right_ctrl,
        57449 => .right_alt,
        57450 => .right_super,
        else => null,
    };
    if (named) |n| return .named(n);
    const kp: ?u21 = switch (code) {
        57399...57408 => @intCast('0' + (code - 57399)),
        57409 => '.',
        57410 => '/',
        57411 => '*',
        57412 => '-',
        57413 => '+',
        57415 => '=',
        57416 => ',',
        else => null,
    };
    if (kp) |c| return .char(c);
    if (code >= 0xe000 and code <= 0xf8ff) return null;
    if (code < 0x20 or code > 0x10ffff) return null;
    const c: u21 = @intCast(code);
    var ev: Event = .char(keys.lower(c));
    if (c != ev.key.char) {
        ev.shifted = c;
        ev.mods.shift = true;
    }
    return ev;
}

fn letterKey(final: u8) ?Named {
    return switch (final) {
        'A' => .up,
        'B' => .down,
        'C' => .right,
        'D' => .left,
        'H' => .home,
        'F' => .end,
        'P' => .f1,
        'Q' => .f2,
        'R' => .f3,
        'S' => .f4,
        else => null,
    };
}

fn tildeKey(n: u32) ?Named {
    return switch (n) {
        1, 7 => .home,
        2 => .insert,
        3 => .delete,
        4, 8 => .end,
        5 => .page_up,
        6 => .page_down,
        11...15 => Named.f(@intCast(n - 11)),
        17...21 => Named.f(@intCast(n - 17 + 5)),
        23, 24 => Named.f(@intCast(n - 23 + 10)),
        else => null,
    };
}

fn legacyByte(b: u8) Event {
    const c: Mods = .{ .ctrl = true };
    return switch (b) {
        '\r', '\n' => .named(.enter),
        '\t' => .named(.tab),
        0x7f, 0x08 => .named(.backspace),
        0x00 => .{ .key = .{ .char = ' ' }, .mods = c },
        0x01...0x07, 0x0b, 0x0c, 0x0e...0x1a => .{ .key = .{ .char = 'a' + @as(u21, b) - 1 }, .mods = c },
        0x1b => .named(.escape),
        0x1c => .{ .key = .{ .char = '\\' }, .mods = c },
        0x1d => .{ .key = .{ .char = ']' }, .mods = c },
        0x1e => .{ .key = .{ .char = '^' }, .mods = c },
        0x1f => .{ .key = .{ .char = '_' }, .mods = c },
        'A'...'Z' => .{ .key = .{ .char = keys.lower(b) }, .shifted = b, .mods = .{ .shift = true } },
        else => .char(b),
    };
}

fn sub(field: []const u8, i: usize) []const u8 {
    var it = std.mem.splitScalar(u8, field, ':');
    var k: usize = 0;
    while (it.next()) |part| : (k += 1) if (k == i) return part;
    return "";
}

fn parseNum(s: []const u8) ?u32 {
    if (s.len == 0) return null;
    return std.fmt.parseInt(u32, s, 10) catch null;
}

const testing = std.testing;
const logs = @import("../testing/logs.zig");

fn collect(d: *Decoder, input: []const u8, chunk: usize, out: []Input) ![]Input {
    var n: usize = 0;
    var i: usize = 0;
    while (i < input.len) : (i += chunk) {
        var it = d.feed(input[i..@min(i + chunk, input.len)], 0);
        while (it.next()) |in| {
            if (n == out.len) return error.TooManyInputs;
            out[n] = in;
            n += 1;
        }
    }
    return out[0..n];
}

fn expectInputsEql(want: []const Input, got: []const Input) !void {
    errdefer {
        std.debug.print("want:\n", .{});
        for (want) |w| printInput(w);
        std.debug.print("got:\n", .{});
        for (got) |g| printInput(g);
    }
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        switch (w) {
            .focus => |f| try testing.expect(g == .focus and g.focus == f),
            .key => |k| try testing.expect(g == .key and k.eql(g.key)),
            .paste => |p| try testing.expect(g == .paste and std.meta.eql(p, g.paste)),
        }
    }
}

fn printInput(in: Input) void {
    switch (in) {
        .focus => |f| std.debug.print("  focus {}\n", .{f}),
        .key => |k| std.debug.print("  {f} shifted={?d}\n", .{ k, k.shifted }),
        .paste => |p| std.debug.print("  paste {any}\n", .{p}),
    }
}

fn expectDecode(mode: Mode, input: []const u8, want: []const Input) !void {
    var buf: [64]Input = undefined;
    var chunk: usize = 1;
    while (chunk <= @max(input.len, 1)) : (chunk += 1) {
        var d: Decoder = .init(mode);
        d.query = null;
        try expectInputsEql(want, try collect(&d, input, chunk, &buf));
    }
}

fn key(k: keys.Key, mods: Mods, kind: keys.Kind) Input {
    return .{ .key = .{ .key = k, .mods = mods, .kind = kind } };
}

fn ch(c: u21) keys.Key {
    return .{ .char = c };
}

fn nm(n: Named) keys.Key {
    return .{ .named = n };
}

const none: Mods = .none;
const ctrl: Mods = .{ .ctrl = true };
const shift: Mods = .{ .shift = true };

test "kitty: press, repeat, release of a letter, split at every boundary" {
    try expectDecode(.kitty, "\x1b[101u\x1b[101;1:2u\x1b[101;1:3u", &.{
        key(ch('e'), none, .press),
        key(ch('e'), none, .repeat),
        key(ch('e'), none, .release),
    });
}

test "kitty: modifiers, alternate keys and Ctrl-C" {
    try expectDecode(.kitty, "\x1b[122:90;2u" ++
        "\x1b[61:43;2u" ++
        "\x1b[99;5u" ++
        "\x1b[93;5u" ++
        "\x1b[101;3u" ++
        "\x1b[101;65u" ++
        "\x1b[101;9u", &.{
        .{ .key = .{ .key = ch('z'), .shifted = 'Z', .mods = shift } },
        .{ .key = .{ .key = ch('='), .shifted = '+', .mods = shift } },
        key(ch('c'), ctrl, .press),
        key(ch(']'), ctrl, .press),
        key(ch('e'), .{ .alt = true }, .press),
        key(ch('e'), none, .press),
        key(ch('e'), .{ .super = true }, .press),
    });
}

test "kitty: named and functional keys" {
    try expectDecode(.kitty, "\x1b[27u\x1b[13u\x1b[9u\x1b[127u\x1b[32u" ++
        "\x1b[A\x1b[1;5B\x1b[1;1:3C\x1b[1;2:2D\x1b[H\x1b[F" ++
        "\x1b[2~\x1b[3;5~\x1b[5~\x1b[6;1:3~\x1b[P\x1b[1;2Q\x1b[13~\x1b[S\x1b[15~\x1b[24;1:2~" ++
        "\x1b[57441;2u\x1b[57441;1:3u\x1b[57399u\x1b[57414u\x1b[57428u", &.{
        key(nm(.escape), none, .press),
        key(nm(.enter), none, .press),
        key(nm(.tab), none, .press),
        key(nm(.backspace), none, .press),
        key(ch(' '), none, .press),
        key(nm(.up), none, .press),
        key(nm(.down), ctrl, .press),
        key(nm(.right), none, .release),
        key(nm(.left), shift, .repeat),
        key(nm(.home), none, .press),
        key(nm(.end), none, .press),
        key(nm(.insert), none, .press),
        key(nm(.delete), ctrl, .press),
        key(nm(.page_up), none, .press),
        key(nm(.page_down), none, .release),
        key(nm(.f1), none, .press),
        key(nm(.f2), shift, .press),
        key(nm(.f3), none, .press),
        key(nm(.f4), none, .press),
        key(nm(.f5), none, .press),
        key(nm(.f12), none, .repeat),
        key(nm(.left_shift), shift, .press),
        key(nm(.left_shift), none, .release),
        key(ch('0'), none, .press),
        key(nm(.enter), none, .press),
    });
}

test "kitty: text field and unknown sequences are tolerated" {
    try expectDecode(.kitty, "\x1b[97;1;97u\x1b[?1049h\x1b[12;40R\x1b[201~\x1b[5;5x", &.{
        key(ch('a'), none, .press),
    });
}

test "kitty: late detection replies are swallowed" {
    const late =
        "\x1b[?62;22;52c" ++
        "\x1bP>|qterm p.1\x1b\\" ++
        "\x1b_Gi=31;OK\x1b\\" ++
        "\x1b]11;rgb:0000/0000/0000\x07" ++
        "\x1bP1$rq\x1b\\" ++
        "\x1b[6;20;10t";
    try expectDecode(.kitty, "\x1b[112u" ++ late ++ "\x1b[113u", &.{
        key(ch('p'), none, .press),
        key(ch('q'), none, .press),
    });
    try expectDecode(.legacy, "p" ++ late ++ "q", &.{
        key(ch('p'), none, .press),
        key(ch('q'), none, .press),
    });
}

test "recorded: Rex, kitty flags 15" {
    try expectDecode(.kitty, "\x1b[?15u\x1b[?62;22c" ++
        "\x1b[101u\x1b[101;1:3u" ++
        "\x1b[27u\x1b[27;1:3u" ++
        "\x1b[46u\x1b[46;1:3u" ++
        "\x1b[93;5u\x1b[93;5:3u" ++
        "\x1b[13u\x1b[13;1:3u" ++
        "\x1b[99;5u\x1b[99;5:3u" ++
        "\x1b[32u\x1b[32;1:3u\x1b[113u\x1b[113;1:3u" ++
        "\x1b[O\x1b[O\x1b[I", &.{
        key(ch('e'), none, .press),     key(ch('e'), none, .release),
        key(nm(.escape), none, .press), key(nm(.escape), none, .release),
        key(ch('.'), none, .press),     key(ch('.'), none, .release),
        key(ch(']'), ctrl, .press),     key(ch(']'), ctrl, .release),
        key(nm(.enter), none, .press),  key(nm(.enter), none, .release),
        key(ch('c'), ctrl, .press),     key(ch('c'), ctrl, .release),
        key(ch(' '), none, .press),     key(ch(' '), none, .release),
        key(ch('q'), none, .press),     key(ch('q'), none, .release),
        .{ .focus = false },            .{ .focus = false },
        .{ .focus = true },
    });
}

test "recorded: Ghostty, kitty flags 15" {
    try expectDecode(.kitty, "\x1b[I\x1b[?15u\x1b[?62;22;52c" ++
        "\x1b[101u\x1b[101;1:3u" ++
        "\x1b[102;1:2u\x1b[107u" ++
        "\x1b[106;5:2u" ++
        "\x1b[57441;2u\x1b[92:124;2u\x1b[92;2:3u\x1b[57441;1:3u" ++
        "\x1b[57448;5u\x1b[93;5u\x1b[93;5:3u" ++
        "\x1b[57448;1:3u\x1b[O" ++
        "\x1b[99;5u\x1b[99;5:3u" ++
        "\x1b[200~printf '\\033[<u' > /dev/ttys008\x1b[201~", &[_]Input{
        .{ .focus = true },
        key(ch('e'), none, .press),
        key(ch('e'), none, .release),
        key(ch('f'), none, .repeat),
        key(ch('k'), none, .press),
        key(ch('j'), ctrl, .repeat),
        key(nm(.left_shift), shift, .press),
        .{ .key = .{ .key = ch('\\'), .shifted = '|', .mods = shift } },
        key(ch('\\'), shift, .release),
        key(nm(.left_shift), none, .release),
        key(nm(.right_ctrl), ctrl, .press),
        key(ch(']'), ctrl, .press),
        key(ch(']'), ctrl, .release),
        key(nm(.right_ctrl), none, .release),
        .{ .focus = false },
        key(ch('c'), ctrl, .press),
        key(ch('c'), ctrl, .release),
    } ++ (comptime pasted(ascii("printf '\\033[<u' > /dev/ttys008"))));
}

test "recorded: Rex through screen, legacy" {
    try expectDecode(.legacy, "i\x0d\x1d \x03", &.{
        key(ch('i'), none, .press),
        key(nm(.enter), none, .press),
        key(ch(']'), ctrl, .press),
        key(ch(' '), none, .press),
        key(ch('c'), ctrl, .press),
    });
}

test "focus reports on both paths" {
    for ([_]Mode{ .kitty, .legacy }) |m| try expectDecode(m, "\x1b[O\x1b[I", &.{ .{ .focus = false }, .{ .focus = true } });
}

test "legacy: bytes" {
    try expectDecode(.legacy, "aZ+;\r\n\t\x7f\x08\x05\x1d\x1c\x1e\x00 ", &.{
        key(ch('a'), none, .press),
        .{ .key = .{ .key = ch('z'), .shifted = 'Z', .mods = shift } },
        key(ch('+'), none, .press),
        key(ch(';'), none, .press),
        key(nm(.enter), none, .press),
        key(nm(.enter), none, .press),
        key(nm(.tab), none, .press),
        key(nm(.backspace), none, .press),
        key(nm(.backspace), none, .press),
        key(ch('e'), ctrl, .press),
        key(ch(']'), ctrl, .press),
        key(ch('\\'), ctrl, .press),
        key(ch('^'), ctrl, .press),
        key(ch(' '), ctrl, .press),
        key(ch(' '), none, .press),
    });
}

test "legacy: UTF-8, Alt, navigation keys" {
    try expectDecode(.legacy, "\xc3\xa9\xe2\x82\xac\x1be\x1bZ\x1b\x7f\x1b[A\x1bOB\x1b[1;5C\x1bOP\x1b[15;2~\x1b[Z\x1b\xc3\xa9", &.{
        key(ch(0xe9), none, .press),
        key(ch(0x20ac), none, .press),
        key(ch('e'), .{ .alt = true }, .press),
        .{ .key = .{ .key = ch('z'), .shifted = 'Z', .mods = .{ .shift = true, .alt = true } } },
        key(nm(.backspace), .{ .alt = true }, .press),
        key(nm(.up), none, .press),
        key(nm(.down), none, .press),
        key(nm(.right), ctrl, .press),
        key(nm(.f1), none, .press),
        key(nm(.f5), shift, .press),
        key(nm(.tab), shift, .press),
        key(ch(0xe9), .{ .alt = true }, .press),
    });
}

test "legacy: modifyOtherKeys form" {
    try expectDecode(.legacy, "\x1b[27;5;93~\x1b[27;2;65~", &.{
        key(ch(']'), ctrl, .press),
        .{ .key = .{ .key = ch('a'), .shifted = 'A', .mods = shift } },
    });
}

fn feedAll(d: *Decoder, bytes: []const u8, now_ns: i96, out: []Input) []Input {
    var n: usize = 0;
    var it = d.feed(bytes, now_ns);
    while (it.next()) |in| : (n += 1) out[n] = in;
    return out[0..n];
}

test "legacy: a lone ESC goes stale into Esc, by expire or by the next input" {
    var buf: [8]Input = undefined;
    var d: Decoder = .init(.legacy);
    try expectInputsEql(&.{}, feedAll(&d, "\x1b", 0, &buf));
    try testing.expectEqual(@as(?i96, stale_ns), d.deadline());
    try testing.expectEqual(@as(?Input, null), d.expire(stale_ns - 1));
    try expectInputsEql(&.{key(nm(.escape), none, .press)}, &.{d.expire(stale_ns).?});
    try testing.expectEqual(@as(?i96, null), d.deadline());

    d = .init(.legacy);
    try expectInputsEql(&.{}, feedAll(&d, "\x1b", 0, &buf));
    try expectInputsEql(&.{ key(nm(.escape), none, .press), key(ch('e'), none, .press) }, feedAll(&d, "e", stale_ns, &buf));

    d = .init(.legacy);
    try expectInputsEql(&.{}, feedAll(&d, "\x1b", 0, &buf));
    try expectInputsEql(&.{key(ch('e'), .{ .alt = true }, .press)}, feedAll(&d, "e", stale_ns - 1, &buf));

    d = .init(.legacy);
    try expectInputsEql(&.{}, feedAll(&d, "\x1b]", 0, &buf));
    try testing.expectEqual(@as(?i96, null), d.deadline());
    try expectInputsEql(&.{key(ch('q'), none, .press)}, feedAll(&d, "q", stale_ns, &buf));
}

test "Ctrl-C resets inside any unfinished sequence, on both paths" {
    for ([_]Mode{ .kitty, .legacy }) |m| {
        for ([_][]const u8{ "\x1b", "\x1b[1;", "\x1bO", "\x1b]11;", "\x1bP>|", "\x1b_G", "\x1bP>|x\x1b", "\xc3" }) |prefix| {
            var d: Decoder = .init(m);
            var buf: [4]Input = undefined;
            try expectInputsEql(&.{}, feedAll(&d, prefix, 0, &buf));
            try expectInputsEql(&.{key(ch('c'), ctrl, .press)}, feedAll(&d, "\x03", 0, &buf));
        }
    }
}

fn plainKey(k: keys.Key, mods: Mods) Input {
    return .{ .key = .{ .key = k, .mods = mods, .no_release = true } };
}

fn typed(c: u21) Input {
    return plainKey(ch(c), none);
}

const yes = "\x1b[?15u\x1b[?62;22c";
const no = "\x1b[?0u\x1b[?62;22c";

test "kitty: what is typed while the query at enter is out waits for its answer; Ctrl-C doesn't" {
    var buf: [8]Input = undefined;
    for ([_]struct { []const u8, Answer, []const Input }{
        .{ yes, .active, &.{ typed('x'), plainKey(nm(.up), none), key(ch('e'), none, .press) } },
        .{ no, .inactive, &.{key(ch('e'), none, .press)} },
    }) |c| {
        var d: Decoder = .init(.kitty);
        try expectInputsEql(&.{key(ch('c'), ctrl, .press)}, feedAll(&d, "x\x1bOA\x03\x1b[101u", 0, &buf));
        try testing.expect(!d.wantsQuery());
        try testing.expectEqual(null, d.takeAnswer());
        try expectInputsEql(c[2], feedAll(&d, c[0], 0, &buf));
        try testing.expectEqual(c[1], d.takeAnswer().?);
        try testing.expectEqual(null, d.takeAnswer());
        try testing.expectEqual(null, d.deadline());
    }
}

test "kitty: a query at enter that is never answered drops the plain characters after 2 s, and decides nothing" {
    var buf: [8]Input = undefined;
    var d: Decoder = .init(.kitty);
    try expectInputsEql(&.{}, feedAll(&d, "x\x1b[101uy", 5, &buf));
    try testing.expectEqual(@as(?i96, 5 + query_timeout_ns), d.deadline());
    try testing.expectEqual(null, d.expire(4 + query_timeout_ns));
    try testing.expectEqual(key(ch('e'), none, .press), d.expire(5 + query_timeout_ns).?);
    try testing.expectEqual(null, d.expire(5 + query_timeout_ns));
    try testing.expectEqual(null, d.takeAnswer());
    try testing.expectEqual(null, d.deadline());
}

fn askedAt(d: *Decoder, now_ns: i96) !void {
    try testing.expect(d.wantsQuery());
    d.querySent(now_ns);
    try testing.expect(!d.wantsQuery());
}

test "kitty: an on-screen keyboard like the iPad's in Rex: letters are plain, Enter and Ctrl-C key codes, without releases" {
    const sent = "xY \x1b[13u\x7f\x1b[200~hi\x1b[201~\x1b[Oz\x1b[99;5u";
    const want = [_]Input{
        typed('x'),
        .{ .key = .{ .key = ch('y'), .shifted = 'Y', .mods = shift, .no_release = true } },
        typed(' '),
        key(nm(.enter), none, .press),
        plainKey(nm(.backspace), none),
        .{ .paste = .start },
        .{ .paste = .{ .char = 'h' } },
        .{ .paste = .{ .char = 'i' } },
        .{ .focus = false },
        typed('z'),
    };
    var buf: [32]Input = undefined;
    for (1..sent.len + 1) |chunk| {
        var d: Decoder = .init(.kitty);
        d.query = null;
        try expectInputsEql(&.{key(ch('c'), ctrl, .press)}, try collect(&d, sent, chunk, &buf));
        try askedAt(&d, 0);
        try expectInputsEql(&want, try collect(&d, yes, chunk, &buf));
        try testing.expectEqual(Answer.active, d.takeAnswer().?);
    }
}

test "kitty: inputs in the same read as the answer come after the held ones" {
    var buf: [8]Input = undefined;
    var d: Decoder = .init(.kitty);
    d.query = null;
    try expectInputsEql(&.{}, feedAll(&d, "a", 0, &buf));
    try askedAt(&d, 0);
    try expectInputsEql(&.{ typed('a'), typed('b'), key(ch('e'), none, .press), typed('c') }, feedAll(&d, "b" ++ yes ++ "\x1b[101uc", 1, &buf));
}

test "kitty: for 1 s after a yes characters pass at once, then the terminal is asked again" {
    var buf: [8]Input = undefined;
    var d: Decoder = .init(.kitty);
    _ = feedAll(&d, yes, 10, &buf);
    try expectInputsEql(&.{typed('a')}, feedAll(&d, "a", 9 + trust_ns, &buf));
    try testing.expect(!d.wantsQuery());
    try expectInputsEql(&.{}, feedAll(&d, "b", 10 + trust_ns, &buf));
    try askedAt(&d, 10 + trust_ns);
    try expectInputsEql(&.{typed('b')}, feedAll(&d, yes, 11 + trust_ns, &buf));
}

test "kitty: the answer no drops the plain characters only, also those read before it is acted on" {
    var buf: [8]Input = undefined;
    var d: Decoder = .init(.kitty);
    d.query = null;
    try expectInputsEql(&.{}, feedAll(&d, "a\x1b[101u\x1b[O", 0, &buf));
    try askedAt(&d, 0);
    try expectInputsEql(&.{ key(ch('e'), none, .press), .{ .focus = false }, .{ .focus = true } }, feedAll(&d, no ++ "b\x1b[I", 1, &buf));
    try testing.expectEqual(Answer.inactive, d.takeAnswer().?);
    try testing.expect(!d.wantsQuery());
    d.switchToLegacy();
    try expectInputsEql(&.{key(ch('c'), none, .press)}, feedAll(&d, "c", 2, &buf));
}

test "kitty: no answer drops the plain characters and is taken as no" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var buf: [8]Input = undefined;
    var d: Decoder = .init(.kitty);
    d.query = null;
    try expectInputsEql(&.{}, feedAll(&d, "a\x1b[101u\x1b[102u", 0, &buf));
    try askedAt(&d, 0);
    try testing.expectEqual(key(ch('e'), none, .press), d.expire(query_timeout_ns).?);
    try testing.expectEqual(key(ch('f'), none, .press), d.expire(query_timeout_ns).?);
    try testing.expectEqual(null, d.expire(query_timeout_ns));
    try testing.expectEqual(Answer.inactive, d.takeAnswer().?);
    try testing.expectEqual(null, d.deadline());
}

test "kitty: a paste that ends by time doesn't lose what was held" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var buf: [8]Input = undefined;
    var d: Decoder = .init(.kitty);
    d.query = null;
    try expectInputsEql(&.{}, feedAll(&d, "a\x1b[101u\x1b[200~", 0, &buf));
    try askedAt(&d, 0);
    try expectInputsEql(&.{ typed('a'), key(ch('e'), none, .press), .{ .paste = .start } }, feedAll(&d, yes, paste_idle_ns, &buf));
}

test "kitty: more held inputs than there is room for are dropped, the first ones kept" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var buf: [Held.capacity + 1]Input = undefined;
    var d: Decoder = .init(.kitty);
    try expectInputsEql(&.{}, feedAll(&d, "a", 0, &buf));
    const more: [Held.capacity + 5]u8 = @splat('b');
    try expectInputsEql(&.{}, feedAll(&d, &more, 0, &buf));
    const got = feedAll(&d, yes, 1, &buf);
    try testing.expectEqual(Held.capacity, got.len);
    try expectInputsEql(&.{ typed('a'), typed('b') }, got[0..2]);
    try expectInputsEql(&.{typed('z')}, feedAll(&d, "z", 2, &buf));
}

test "kitty: the answer is active for nonzero flags, inactive for zero flags or DA1 alone" {
    var buf: [8]Input = undefined;
    const cases = [_]struct { reply: []const u8, want: Answer }{
        .{ .reply = "\x1b[?15u\x1b[?62;22c", .want = .active },
        .{ .reply = "\x1b[?0u\x1b[?62c", .want = .inactive },
        .{ .reply = "\x1b[?62;22c", .want = .inactive },
    };
    for (cases) |c| {
        var d: Decoder = .init(.kitty);
        _ = feedAll(&d, c.reply, 0, &buf);
        try testing.expectEqual(c.want, d.takeAnswer().?);
        _ = feedAll(&d, c.reply, 0, &buf);
        try testing.expectEqual(null, d.takeAnswer());
    }
}

test "a cell size reply is kept, the latest one, and never read as a key" {
    var buf: [8]Input = undefined;
    for ([_]Mode{ .kitty, .legacy }) |mode| {
        var d: Decoder = .init(mode);
        try testing.expectEqual(null, d.takeCellPx());
        try expectInputsEql(&.{}, feedAll(&d, "\x1b[6;32;14t\x1b[6;46", 0, &buf));
        try expectInputsEql(&.{}, feedAll(&d, ";20t\x1b[6;0;0t\x1b[6;9t", 1, &buf));
        try testing.expect(!d.wantsQuery());
        try testing.expectEqual(CellPx{ .w = 20, .h = 46 }, d.takeCellPx().?);
        try testing.expectEqual(null, d.takeCellPx());
    }
}

test "kitty: key codes ask for no query; a plain Ctrl-C does, and holds nothing" {
    var buf: [8]Input = undefined;
    var d: Decoder = .init(.kitty);
    d.query = null;
    try expectInputsEql(&.{ key(ch('e'), none, .press), key(nm(.up), none, .press), key(nm(.up), ctrl, .release) }, feedAll(&d, "\x1b[101u\x1b[A\x1b[1;5:3A", 0, &buf));
    try testing.expect(!d.wantsQuery());
    try expectInputsEql(&.{key(ch('c'), ctrl, .press)}, feedAll(&d, "\x03", 0, &buf));
    try testing.expect(d.wantsQuery());
    d.querySent(10);
    try testing.expect(!d.wantsQuery());
    try testing.expectEqual(@as(?i96, 10 + query_timeout_ns), d.deadline());
    try expectInputsEql(&.{key(ch('f'), none, .press)}, feedAll(&d, "\x1b[102u", 20, &buf));
    try testing.expect(!d.wantsQuery());
    try expectInputsEql(&.{}, feedAll(&d, yes, 30, &buf));
    try testing.expectEqual(Answer.active, d.takeAnswer().?);
    try testing.expectEqual(null, d.deadline());
}

test "kitty: a key code split at every byte by a pause is completed, never typed" {
    var buf: [8]Input = undefined;
    const code = "\x1b[101;5:3u";
    for (1..code.len) |cut| {
        var d: Decoder = .init(.kitty);
        d.query = null;
        try expectInputsEql(&.{}, feedAll(&d, code[0..cut], 0, &buf));
        try testing.expectEqual(null, d.expire(stale_ns));
        try testing.expectEqual(cut == 1, d.wantsQuery());
        if (cut == 1) d.querySent(stale_ns);
        try expectInputsEql(&.{key(ch('e'), ctrl, .release)}, feedAll(&d, code[cut..], unfinished_ns - 1, &buf));
        try testing.expectEqual(null, d.held.take());
        try testing.expect(!d.wantsQuery());
    }
    var d: Decoder = .init(.kitty);
    try expectInputsEql(&.{}, feedAll(&d, "\x1b[10", 0, &buf));
    try testing.expectEqual(null, d.deadline());
    try expectInputsEql(&.{key(ch('e'), none, .press)}, feedAll(&d, "\x1b[101u", unfinished_ns, &buf));
    try expectInputsEql(&.{}, feedAll(&d, "\x1b[10", unfinished_ns, &buf));
    try expectInputsEql(&.{}, feedAll(&d, "é"[0..1], 2 * unfinished_ns, &buf));
    try expectInputsEql(&.{}, feedAll(&d, "é"[1..], 2 * unfinished_ns + stale_ns, &buf));
    try expectInputsEql(&.{typed('é')}, feedAll(&d, yes, 2 * unfinished_ns + stale_ns, &buf));
}

test "kitty: a plain Esc is told from a key code's first byte by the terminal's answer" {
    var buf: [8]Input = undefined;
    const esc = plainKey(nm(.escape), none);
    var d: Decoder = .init(.kitty);
    _ = feedAll(&d, yes, 0, &buf);
    try expectInputsEql(&.{}, feedAll(&d, "\x1b", 0, &buf));
    try testing.expectEqual(@as(?i96, stale_ns), d.deadline());
    try testing.expectEqual(null, d.expire(stale_ns));
    try askedAt(&d, stale_ns);
    try testing.expectEqual(@as(?i96, stale_ns + query_timeout_ns), d.deadline());
    try expectInputsEql(&.{esc}, feedAll(&d, yes, stale_ns + 1, &buf));
    try testing.expectEqual(null, d.deadline());

    d = .init(.kitty);
    d.query = null;
    try expectInputsEql(&.{}, feedAll(&d, "\x1b", 0, &buf));
    try expectInputsEql(&.{}, feedAll(&d, "x", stale_ns, &buf));
    try askedAt(&d, stale_ns);
    try expectInputsEql(&.{ esc, typed('x') }, feedAll(&d, yes, stale_ns + 1, &buf));

    for ([_]?[]const u8{ no, null }) |answer| {
        const lv = logs.quiet();
        defer logs.restore(lv);
        d = .init(.kitty);
        d.query = null;
        try expectInputsEql(&.{}, feedAll(&d, "\x1b", 0, &buf));
        try testing.expectEqual(null, d.expire(stale_ns));
        try askedAt(&d, stale_ns);
        if (answer) |a| try expectInputsEql(&.{}, feedAll(&d, a, stale_ns + 1, &buf)) else try testing.expectEqual(null, d.expire(stale_ns + query_timeout_ns));
        try testing.expectEqual(Answer.inactive, d.takeAnswer().?);
        d.switchToLegacy();
        try testing.expectEqual(null, d.deadline());
    }
}

test "a query unanswered for query_timeout_ns is answered inactive" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var d: Decoder = .init(.legacy);
    d.querySent(0);
    try testing.expectEqual(@as(?i96, query_timeout_ns), d.deadline());
    try testing.expectEqual(null, d.expire(query_timeout_ns - 1));
    try testing.expectEqual(null, d.takeAnswer());
    try testing.expectEqual(null, d.expire(query_timeout_ns));
    try testing.expectEqual(Answer.inactive, d.takeAnswer().?);
    try testing.expectEqual(null, d.deadline());
}

test "legacy: a recheck finds the protocol; then kitty mode's rule applies" {
    var buf: [8]Input = undefined;
    var d: Decoder = .init(.legacy);
    d.querySent(0);
    try expectInputsEql(&.{key(ch('i'), none, .press)}, feedAll(&d, "i", 1, &buf));
    _ = feedAll(&d, "\x1b[?15u\x1b[?62c", 2, &buf);
    try testing.expectEqual(Answer.active, d.takeAnswer().?);
    d.switchToKitty();
    try expectInputsEql(&.{key(ch('e'), none, .press)}, feedAll(&d, "\x1b[101u", 3, &buf));
    try expectInputsEql(&.{typed('x')}, feedAll(&d, "x", 4, &buf));
    try expectInputsEql(&.{}, feedAll(&d, "x", 2 + trust_ns, &buf));
    try testing.expect(d.wantsQuery());
}

fn pasted(comptime chars: []const u21) []const Input {
    comptime {
        var out: [chars.len + 1]Input = undefined;
        out[0] = .{ .paste = .start };
        for (chars, out[1..]) |c, *o| o.* = .{ .paste = .{ .char = c } };
        const done = out;
        return &done;
    }
}

fn ascii(comptime s: []const u8) []const u21 {
    comptime {
        var out: [s.len]u21 = undefined;
        for (s, &out) |b, *o| o.* = b;
        const done = out;
        return &done;
    }
}

test "paste: its own input in both modes, split at any boundary; a key after it is decoded" {
    const inside = "hello q\r\x03\x1d\x1b[A\x1b[201\x1b[20x\x1b[112u\x1b";
    const paste = "\x1b[200~" ++ inside ++ paste_end;
    const e = [_]Input{key(ch('e'), none, .press)};
    const q = [_]Input{key(ch('q'), none, .press)};
    try expectDecode(.kitty, "\x1b[101u" ++ paste ++ "\x1b[113u", &e ++ (comptime pasted(ascii(inside))) ++ &q);
    try expectDecode(.legacy, "e" ++ paste ++ "q", &e ++ (comptime pasted(ascii(inside))) ++ &q);
    var d: Decoder = .init(.kitty);
    d.query = null;
    var buf: [64]Input = undefined;
    for (try collect(&d, paste, 1, &buf)) |in| try testing.expect(in == .paste);
    try testing.expect(!d.wantsQuery());
    try testing.expectEqual(@as(?Paste, null), d.paste);
}

test "paste: UTF-8 is decoded, and what isn't UTF-8 is left out" {
    try expectDecode(.kitty, "\x1b[200~é\xff\xc3x世\xe4\xb8" ++ paste_end ++ "\x1b[113u", (comptime pasted(&.{ 'é', 'x', '世' })) ++ &[_]Input{key(ch('q'), none, .press)});
}

test "paste: a start marker with no end is ended after 500 ms without a byte" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    const ms = std.time.ns_per_ms;
    var d: Decoder = .init(.kitty);
    d.query = null;
    var buf: [8]Input = undefined;
    try expectInputsEql(comptime pasted(ascii("abc")), feedAll(&d, "\x1b[200~abc", 0, &buf));
    try testing.expectEqual(@as(?i96, 500 * ms), d.deadline());
    for (1..5) |i| {
        const at = @as(i96, @intCast(i)) * 400 * ms;
        try expectInputsEql(comptime pasted(ascii("x\x03"))[1..], feedAll(&d, "x\x03", at, &buf));
    }
    try testing.expectEqual(@as(?i96, 2100 * ms), d.deadline());
    try testing.expectEqual(null, d.expire(2099 * ms));
    try testing.expect(d.paste != null);
    try testing.expectEqual(null, d.expire(2100 * ms));
    try testing.expectEqual(@as(?Paste, null), d.paste);
    try testing.expectEqual(@as(?i96, null), d.deadline());
    var it = d.feed("\x1b[113u", 2200 * ms);
    try testing.expectEqual(key(ch('q'), none, .press), it.next().?);

    d = .init(.legacy);
    try expectInputsEql(comptime pasted(ascii("abc")), feedAll(&d, "\x1b[200~abc", 0, &buf));
    it = d.feed("q", 600 * ms);
    try testing.expectEqual(key(ch('q'), none, .press), it.next().?);
}
