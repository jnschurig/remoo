const std = @import("std");
const Axis = @import("scale.zig").Axis;

const flate = std.compress.flate;

const min_match = 3;
const max_match = 258;
const adler_mod = 65521;

const header = [2]u8{ 0x78, 0x01 };
const adler_len = 4;
const put_len = 8;
const end_of_block = 256;
const litlen_symbols = 288;
const distance_symbols = 30;
const fixed_distance_bits = 5;
const max_code_bits = 14;
const max_literal_bits = 9;
const max_match_bits = 13 + 18;

pub fn bytesPerPixel(x: Axis, y: Axis) u32 {
    return if (x.total() != x.size or y.total() != y.size) 4 else 3;
}

pub fn maxLen(x: Axis, y: Axis) usize {
    const bpp: usize = bytesPerPixel(x, y);
    const stride = x.total() * bpp;
    const lines = @as(usize, y.src) + 2;
    const segments = @as(usize, x.src) + 2;
    const drawn = lines * (segments * (bpp * max_literal_bits + max_match_bits) + (stride / max_match + 1) * max_match_bits);
    const repeated = (stride * y.total() / max_match + lines) * max_match_bits;
    const block_bits = 3 + drawn + repeated + fixed_lengths[end_of_block];
    return header.len + block_bits / 8 + 1 + adler_len + put_len;
}

pub const Token = packed struct(u64) {
    px: u32,
    match: u31,
    run: bool,
};

pub fn maxTokens(x: Axis, y: Axis) usize {
    return (@as(usize, y.src) + 2) * (@as(usize, x.src) + 3) + 1;
}

const Kind = enum { fixed, dynamic };

pub fn encode(rgb: []const u8, x: Axis, y: Axis, tokens: []Token, out: []u8) []const u8 {
    std.debug.assert(out.len >= maxLen(x, y));
    return encodeWith(null, rgb, x, y, tokens, out);
}

fn encodeWith(kind: ?Kind, rgb: []const u8, x: Axis, y: Axis, tokens: []Token, out: []u8) []const u8 {
    std.debug.assert(rgb.len == @as(usize, x.src) * y.src * 3);
    std.debug.assert(x.size >= x.src and y.size >= y.src);
    std.debug.assert(tokens.len >= maxTokens(x, y));
    return switch (bytesPerPixel(x, y)) {
        3 => encodeAs(3, kind, rgb, x, y, tokens, out),
        4 => encodeAs(4, kind, rgb, x, y, tokens, out),
        else => unreachable,
    };
}

fn encodeAs(comptime bpp: u32, kind: ?Kind, rgb: []const u8, x: Axis, y: Axis, tokens: []Token, out: []u8) []const u8 {
    var s: Scan(bpp) = .init(x, tokens);

    const row_len = @as(usize, x.src) * 3;
    var above: ?Line = null;
    if (y.before > 0) {
        const line: Line = .{ .row = rgb[0..row_len], .alpha = 0 };
        s.draw(line, above, y.before);
        above = line;
    }
    for (0..y.src) |i| {
        const line: Line = .{ .row = rgb[i * row_len ..][0..row_len], .alpha = 255 };
        s.draw(line, above, y.block(@intCast(i)));
        above = line;
    }
    if (y.after > 0) s.draw(.{ .row = rgb[rgb.len - row_len ..], .alpha = 0 }, above, y.after);
    s.flush();

    const counts = s.counts.symbols();
    const near = distance(bpp);
    const far = distance(s.stride);
    const dynamic: Dynamic = .init(&counts, near.code, far.code);
    const fixed_bits = cost(&counts, &fixed_lengths) + s.counts.matches() * fixed_distance_bits;
    const use = kind orelse if (dynamic.bits + s.counts.matches() < fixed_bits) Kind.dynamic else .fixed;

    out[0..header.len].* = header;
    var bits: Bits = .{ .out = out, .at = header.len };
    switch (use) {
        .fixed => {
            bits.put(0b011, 3);
            const codes: Codes = .init(&fixed_lengths, near.sym(reversed(near.code, 5), 5), far.sym(reversed(far.code, 5), 5));
            codes.write(bpp, s.tokens[0..s.len], &bits);
        },
        .dynamic => {
            bits.put(0b101, 3);
            dynamic.writeHeader(&bits);
            const codes: Codes = .init(&dynamic.lengths, dynamic.distanceSym(near), dynamic.distanceSym(far));
            codes.write(bpp, s.tokens[0..s.len], &bits);
        },
    }
    const at = bits.byteAlign();
    std.mem.writeInt(u32, out[at..][0..adler_len], @intCast((s.b << 16) | s.a), .big);
    return out[0 .. at + adler_len];
}

const Line = struct {
    row: []const u8,
    alpha: u8,

    fn pixel(l: Line, i: usize) *const [3]u8 {
        return l.row[i * 3 ..][0..3];
    }
};

fn Scan(comptime bpp: u32) type {
    return struct {
        const Self = @This();

        x: Axis,
        whole: ?u32,
        stride: u32,
        tokens: []Token,
        len: usize = 0,
        counts: Counts = .{},
        pending: usize = 0,
        a: u64 = 1,
        b: u64 = 0,

        fn init(x: Axis, tokens: []Token) Self {
            const stride = x.total() * bpp;
            std.debug.assert(stride <= flate.history_len);
            return .{
                .x = x,
                .whole = x.factor(),
                .stride = stride,
                .tokens = tokens,
            };
        }

        inline fn edge(s: *const Self, i: usize) u32 {
            const at: u32 = @intCast(i);
            return if (s.whole) |f| at * f else s.x.edge(at);
        }

        inline fn draw(s: *Self, line: Line, above: ?Line, times: u32) void {
            const w: usize = s.x.src;
            const same_alpha = if (above) |ab| ab.alpha == line.alpha else false;
            if (s.x.before > 0) s.pad(line, above, 0, s.x.before);
            var i: usize = 0;
            while (i < w) {
                var e = i;
                if (same_alpha) while (e < w and same(line.pixel(e), above.?.pixel(e))) : (e += 1) {};
                if (e > i) {
                    s.pending += (s.edge(e) - s.edge(i)) * bpp;
                } else {
                    const px = line.pixel(i);
                    e = i + 1;
                    while (e < w and same(line.pixel(e), px)) e += 1;
                    s.run(px, line.alpha, s.edge(e) - s.edge(i));
                }
                i = e;
            }
            if (s.x.after > 0) s.pad(line, above, w - 1, s.x.after);
            s.pending += @as(usize, s.stride) * (times - 1);
            s.checksum(line, times);
        }

        inline fn pad(s: *Self, line: Line, above: ?Line, i: usize, pixels: u32) void {
            if (above) |ab| if (same(line.pixel(i), ab.pixel(i))) {
                s.pending += pixels * bpp;
                return;
            };
            s.run(line.pixel(i), 0, pixels);
        }

        inline fn run(s: *Self, px: *const [3]u8, alpha: u8, pixels: u32) void {
            s.flush();
            const bytes = px.* ++ [1]u8{alpha};
            for (bytes[0..bpp], 0..) |byte, k| s.counts.literals[k][byte] += 1;
            const len = (pixels - 1) * bpp;
            if (len > 0) s.counts.match(len);
            s.push(.{ .px = @bitCast(bytes), .match = @intCast(len), .run = true });
        }

        inline fn flush(s: *Self) void {
            if (s.pending == 0) return;
            s.counts.match(s.pending);
            s.push(.{ .px = 0, .match = @intCast(s.pending), .run = false });
            s.pending = 0;
        }

        inline fn push(s: *Self, token: Token) void {
            s.tokens[s.len] = token;
            s.len += 1;
        }

        inline fn checksum(s: *Self, line: Line, times: u32) void {
            var sum: u64 = 0;
            var weighted: u64 = 0;
            const Add = struct {
                fn add(sum_: *u64, weighted_: *u64, px: *const [3]u8, alpha: u8, left: u64, pixels: u64) void {
                    const bytes = px.* ++ [1]u8{alpha};
                    var all: u64 = 0;
                    var offset: u64 = 0;
                    for (bytes[0..bpp], 0..) |byte, k| {
                        all += byte;
                        offset += byte * @as(u64, k);
                    }
                    sum_.* += all * pixels;
                    weighted_.* += all * (pixels * left - bpp * (pixels * (pixels - 1) / 2)) - offset * pixels;
                }
            };
            var left: u64 = s.stride;
            if (s.x.before > 0) {
                Add.add(&sum, &weighted, line.pixel(0), 0, left, s.x.before);
                left -= s.x.before * bpp;
            }
            var from: u32 = 0;
            for (0..s.x.src) |i| {
                const to = s.edge(i + 1);
                Add.add(&sum, &weighted, line.pixel(i), line.alpha, left, to - from);
                left -= (to - from) * bpp;
                from = to;
            }
            if (s.x.after > 0) Add.add(&sum, &weighted, line.pixel(s.x.src - 1), 0, left, s.x.after);
            sum %= adler_mod;
            weighted %= adler_mod;
            for (0..times) |_| {
                s.b = (s.b + s.stride * s.a + weighted) % adler_mod;
                s.a = (s.a + sum) % adler_mod;
            }
        }
    };
}

fn same(a: *const [3]u8, b: *const [3]u8) bool {
    return a[0] == b[0] and a[1] == b[1] and a[2] == b[2];
}

const Split = struct {
    longest: usize,
    middle: usize,
    last: usize,

    inline fn of(total: usize) Split {
        std.debug.assert(total >= min_match);
        const longest = (total - min_match) / max_match;
        const left = total - longest * max_match;
        const middle: usize = if (left > max_match) max_match - min_match else 0;
        return .{ .longest = longest, .middle = middle, .last = left - middle };
    }
};

const Counts = struct {
    literals: [4][256]u32 = @splat(@splat(0)),
    lengths: [max_match + 1]u32 = @splat(0),

    inline fn match(c: *Counts, total: usize) void {
        const parts: Split = .of(total);
        c.lengths[max_match] += @intCast(parts.longest);
        if (parts.middle > 0) c.lengths[parts.middle] += 1;
        c.lengths[parts.last] += 1;
    }

    fn matches(c: *const Counts) u64 {
        var n: u64 = 0;
        for (c.lengths) |count| n += count;
        return n;
    }

    fn symbols(c: *const Counts) [litlen_symbols]u32 {
        var all: [litlen_symbols]u32 = @splat(0);
        for (c.literals) |channel| for (channel, all[0..256]) |count, *to| {
            to.* += count;
        };
        all[end_of_block] = 1;
        for (c.lengths[min_match..], length_parts[min_match..]) |count, part| all[part.symbol] += count;
        return all;
    }
};

const Sym = struct { bits: u32, n: u5 };

const Codes = struct {
    literals: [256]Sym,
    lengths: [max_match + 1]Sym,
    end: Sym,
    near: Sym,
    far: Sym,

    fn init(code_lengths: *const [litlen_symbols]u4, near: Sym, far: Sym) Codes {
        const syms = canonical(litlen_symbols, code_lengths);
        var c: Codes = .{ .literals = syms[0..256].*, .lengths = undefined, .end = syms[end_of_block], .near = near, .far = far };
        for (c.lengths[min_match..], length_parts[min_match..]) |*to, part| {
            const code = syms[part.symbol];
            to.* = .{ .bits = code.bits | @as(u32, part.extra) << code.n, .n = code.n + part.extra_bits };
        }
        return c;
    }

    fn write(c: *const Codes, comptime bpp: u32, tokens: []const Token, out: *Bits) void {
        var bits = out.*;
        for (tokens) |token| {
            if (!token.run) {
                bits.match(c, token.match, c.far);
                continue;
            }
            const bytes: [4]u8 = @bitCast(token.px);
            var v: u64 = 0;
            var n: u6 = 0;
            for (bytes[0..bpp]) |byte| {
                const sym = c.literals[byte];
                v |= @as(u64, sym.bits) << n;
                n += sym.n;
            }
            bits.put(v, n);
            if (token.match > 0) bits.match(c, token.match, c.near);
        }
        bits.put(c.end.bits, c.end.n);
        out.* = bits;
    }
};

const Dynamic = struct {
    lengths: [litlen_symbols]u4,
    distances: [2]u5,
    ops: [litlen_symbols + distance_symbols]Op = undefined,
    len: usize = 0,
    op_lengths: [op_symbols]u4 = undefined,
    bits: u64 = 0,

    const Op = struct { symbol: u5, extra: u7 = 0 };
    const op_symbols = 19;
    const op_order = [op_symbols]u5{ 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 };
    const max_op_bits = 7;

    fn init(counts: *const [litlen_symbols]u32, near: u5, far: u5) Dynamic {
        const second: u5 = if (near == far) 0 else far;
        var d: Dynamic = .{
            .lengths = limitedLengths(litlen_symbols, max_code_bits, counts),
            .distances = .{ @min(near, second), @max(near, second) },
        };
        std.debug.assert(d.distances[0] != d.distances[1]);
        var all: [litlen_symbols + distance_symbols]u4 = @splat(0);
        const n = d.litlens();
        @memcpy(all[0..n], d.lengths[0..n]);
        for (d.distances) |code| all[n + code] = 1;
        d.repeat(all[0 .. n + d.distances[1] + 1]);

        var op_counts: [op_symbols]u32 = @splat(0);
        for (d.ops[0..d.len]) |op| op_counts[op.symbol] += 1;
        d.op_lengths = limitedLengths(op_symbols, max_op_bits, &op_counts);
        d.bits = 5 + 5 + 4 + 3 * @as(u64, d.opLengths()) + cost(counts, &d.lengths);
        for (d.ops[0..d.len]) |op| d.bits += @as(u64, d.op_lengths[op.symbol]) + extraBits(op.symbol);
        return d;
    }

    fn distanceSym(d: *const Dynamic, dist: Distance) Sym {
        return dist.sym(@intFromBool(dist.code == d.distances[1]), 1);
    }

    fn litlens(d: *const Dynamic) usize {
        var n: usize = litlen_symbols;
        while (d.lengths[n - 1] == 0) n -= 1;
        return n;
    }

    fn opLengths(d: *const Dynamic) usize {
        var n: usize = op_symbols;
        while (n > 4 and d.op_lengths[op_order[n - 1]] == 0) n -= 1;
        return n;
    }

    fn repeat(d: *Dynamic, all: []const u4) void {
        var i: usize = 0;
        while (i < all.len) {
            const value = all[i];
            var n: usize = 1;
            while (i + n < all.len and all[i + n] == value) n += 1;
            i += n;
            if (value != 0) {
                d.push(.{ .symbol = value });
                n -= 1;
            }
            while (n >= 3) {
                const take = @min(n, @as(usize, if (value == 0) 138 else 6));
                d.push(if (value != 0)
                    .{ .symbol = 16, .extra = @intCast(take - 3) }
                else if (take <= 10)
                    .{ .symbol = 17, .extra = @intCast(take - 3) }
                else
                    .{ .symbol = 18, .extra = @intCast(take - 11) });
                n -= take;
            }
            for (0..n) |_| d.push(.{ .symbol = value });
        }
    }

    fn push(d: *Dynamic, op: Op) void {
        d.ops[d.len] = op;
        d.len += 1;
    }

    fn extraBits(symbol: u5) u5 {
        return switch (symbol) {
            16 => 2,
            17 => 3,
            18 => 7,
            else => 0,
        };
    }

    fn writeHeader(d: *const Dynamic, out: *Bits) void {
        const n = d.opLengths();
        out.put(d.litlens() - 257, 5);
        out.put(d.distances[1], 5);
        out.put(n - 4, 4);
        for (op_order[0..n]) |symbol| out.put(d.op_lengths[symbol], 3);
        const syms = canonical(op_symbols, &d.op_lengths);
        for (d.ops[0..d.len]) |op| {
            const sym = syms[op.symbol];
            out.put(sym.bits | @as(u32, op.extra) << sym.n, @as(u6, sym.n) + extraBits(op.symbol));
        }
    }
};

fn cost(counts: *const [litlen_symbols]u32, code_lengths: *const [litlen_symbols]u4) u64 {
    var bits: u64 = 0;
    for (counts, code_lengths) |count, len| bits += @as(u64, count) * len;
    return bits;
}

fn limitedLengths(comptime symbols: usize, comptime limit: usize, counts: *const [symbols]u32) [symbols]u4 {
    comptime std.debug.assert(symbols <= 1 << limit);
    const Leaf = struct {
        count: u32,
        symbol: u16,

        fn before(_: void, a: @This(), b: @This()) bool {
            return if (a.count == b.count) a.symbol < b.symbol else a.count < b.count;
        }
    };
    var buf: [symbols]Leaf = undefined;
    var n: usize = 0;
    for (counts, 0..) |count, symbol| {
        if (count == 0) continue;
        buf[n] = .{ .count = count, .symbol = @intCast(symbol) };
        n += 1;
    }
    std.debug.assert(n >= 2);
    const leaves = buf[0..n];
    std.mem.sortUnstable(Leaf, leaves, {}, Leaf.before);

    var is_leaf: [limit][2 * symbols]bool = undefined;
    var weights: [2][2 * symbols]u64 = undefined;
    var below: usize = 0;
    for (&is_leaf, 0..) |*level, depth| {
        const from = &weights[depth % 2];
        const to = &weights[(depth + 1) % 2];
        const pairs = below / 2;
        var leaf: usize = 0;
        var pair: usize = 0;
        while (leaf + pair < n + pairs) {
            const packed_weight = if (pair < pairs) from[2 * pair] + from[2 * pair + 1] else std.math.maxInt(u64);
            const take_leaf = leaf < n and leaves[leaf].count <= packed_weight;
            level[leaf + pair] = take_leaf;
            to[leaf + pair] = if (take_leaf) leaves[leaf].count else packed_weight;
            if (take_leaf) leaf += 1 else pair += 1;
        }
        below = n + pairs;
    }

    var out: [symbols]u4 = @splat(0);
    var take = 2 * n - 2;
    var depth: usize = limit;
    while (depth > 0 and take > 0) {
        depth -= 1;
        const chosen = std.mem.countScalar(bool, is_leaf[depth][0..take], true);
        for (leaves[0..chosen]) |leaf| out[leaf.symbol] += 1;
        take = 2 * (take - chosen);
    }
    return out;
}

fn canonical(comptime symbols: usize, code_lengths: *const [symbols]u4) [symbols]Sym {
    var next: [17]u32 = @splat(0);
    for (code_lengths) |len| next[@as(usize, len) + 1] += 1;
    next[1] = 0;
    for (next[2..], 1..) |*first, i| first.* = (first.* + next[i]) << 1;
    var out: [symbols]Sym = undefined;
    for (&out, code_lengths) |*sym, len| {
        sym.* = if (len == 0) .{ .bits = 0, .n = 0 } else .{ .bits = reversed(next[len], len), .n = len };
        next[len] += 1;
    }
    return out;
}

const Bits = struct {
    out: []u8,
    at: usize = 0,
    acc: u64 = 0,
    n: u6 = 0,

    inline fn put(b: *Bits, v: u64, n: u6) void {
        b.acc |= v << b.n;
        b.n += n;
        std.mem.writeInt(u64, b.out[b.at..][0..put_len], b.acc, .little);
        const whole = b.n >> 3;
        b.at += whole;
        b.acc >>= whole * 8;
        b.n &= 7;
    }

    inline fn match(b: *Bits, c: *const Codes, total: usize, dist: Sym) void {
        const parts: Split = .of(total);
        if (parts.longest > 0) {
            const longest = pair(c.lengths[max_match], dist);
            for (0..parts.longest) |_| b.put(longest.bits, longest.n);
        }
        if (parts.middle > 0) {
            const middle = pair(c.lengths[parts.middle], dist);
            b.put(middle.bits, middle.n);
        }
        const last = pair(c.lengths[parts.last], dist);
        b.put(last.bits, last.n);
    }

    inline fn pair(len: Sym, dist: Sym) struct { bits: u64, n: u6 } {
        return .{ .bits = @as(u64, len.bits) | @as(u64, dist.bits) << len.n, .n = @as(u6, len.n) + dist.n };
    }

    fn byteAlign(b: *Bits) usize {
        if (b.n > 0) b.at += 1;
        b.acc = 0;
        b.n = 0;
        return b.at;
    }
};

fn reversed(v: u32, n: u5) u32 {
    return @bitReverse(v) >> @intCast(32 - @as(u6, n));
}

const fixed_lengths: [litlen_symbols]u4 = blk: {
    var t: [litlen_symbols]u4 = @splat(8);
    @memset(t[144..256], 9);
    @memset(t[256..280], 7);
    break :blk t;
};

const LengthPart = struct { symbol: u16 = 0, extra: u5 = 0, extra_bits: u5 = 0 };

const length_parts: [max_match + 1]LengthPart = blk: {
    @setEvalBranchQuota(100_000);
    const base = [_]u32{ 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258 };
    const extra = [_]u5{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0 };
    var t: [max_match + 1]LengthPart = @splat(.{});
    for (min_match..max_match + 1) |len| {
        var k: usize = 0;
        while (k + 1 < base.len and base[k + 1] <= len) k += 1;
        t[len] = .{ .symbol = 257 + k, .extra = len - base[k], .extra_bits = extra[k] };
    }
    break :blk t;
};

const Distance = struct {
    code: u5,
    extra: u32 = 0,
    extra_bits: u5 = 0,

    fn sym(d: Distance, code_bits: u32, n: u5) Sym {
        return .{ .bits = code_bits | d.extra << n, .n = n + d.extra_bits };
    }
};

fn distance(d: u32) Distance {
    std.debug.assert(d >= 1 and d <= flate.history_len);
    const v = d - 1;
    if (v < 4) return .{ .code = @intCast(v) };
    const top: u5 = @intCast(31 - @clz(v));
    const extra = top - 1;
    return .{
        .code = @intCast(2 * @as(u32, top) + ((v >> extra) & 1)),
        .extra = v & ((@as(u32, 1) << extra) - 1),
        .extra_bits = extra,
    };
}

const testing = std.testing;
const golden = @import("golden.zig");
const scale = @import("scale.zig");

fn blocks(src: u32, size: u32) Axis {
    return .{ .src = src, .size = size };
}

fn sourceOf(a: Axis, i: u32) struct { index: u32, inside: bool } {
    if (i < a.before) return .{ .index = 0, .inside = false };
    if (i >= a.before + a.size) return .{ .index = a.src - 1, .inside = false };
    var s: u32 = 0;
    while (a.edge(s + 1) <= i - a.before) s += 1;
    return .{ .index = s, .inside = true };
}

fn enlarged(gpa: std.mem.Allocator, rgb: []const u8, x: Axis, y: Axis) ![]u8 {
    const bpp = bytesPerPixel(x, y);
    const out = try gpa.alloc(u8, @as(usize, x.total()) * y.total() * bpp);
    errdefer gpa.free(out);
    const columns = try gpa.alloc(@TypeOf(sourceOf(x, 0)), x.total());
    defer gpa.free(columns);
    for (columns, 0..) |*column, i| column.* = sourceOf(x, @intCast(i));
    var at: usize = 0;
    for (0..y.total()) |j| {
        const line = sourceOf(y, @intCast(j));
        for (columns) |column| {
            const px = rgb[(@as(usize, line.index) * x.src + column.index) * 3 ..][0..3].*;
            const rgba = px ++ [1]u8{if (line.inside and column.inside) 255 else 0};
            @memcpy(out[at..][0..bpp], rgba[0..bpp]);
            at += bpp;
        }
    }
    return out;
}

const dynamic_header_len = 400;

fn expectRoundTrip(rgb: []const u8, x: Axis, y: Axis) !void {
    errdefer std.debug.print("x {any}\ny {any}\n", .{ x, y });
    const gpa = testing.allocator;
    const buf = try gpa.alloc(u8, maxLen(x, y) + dynamic_header_len);
    defer gpa.free(buf);
    const tokens = try gpa.alloc(Token, maxTokens(x, y));
    defer gpa.free(tokens);
    const want = try enlarged(gpa, rgb, x, y);
    defer gpa.free(want);

    var smallest: usize = std.math.maxInt(usize);
    for (std.enums.values(Kind)) |kind| {
        const z = encodeWith(kind, rgb, x, y, tokens, buf);
        try expectInflates(z, want);
        smallest = @min(smallest, z.len);
    }
    const z = encode(rgb, x, y, tokens, buf);
    try testing.expectEqual(smallest, z.len);
    try testing.expect(z.len <= maxLen(x, y));
}

fn expectInflates(z: []const u8, want: []const u8) !void {
    const gpa = testing.allocator;
    var r: std.Io.Reader = .fixed(z);
    var window: [flate.max_window_len]u8 = undefined;
    var d: flate.Decompress = .init(&r, .zlib, &window);
    const back = try d.reader.allocRemaining(gpa, .unlimited);
    defer gpa.free(back);
    try testing.expectEqual(z.len, r.seek);
    try testing.expect(std.mem.eql(u8, want, back));
    try testing.expectEqual(std.hash.Adler32.hash(want), std.mem.readInt(u32, z[z.len - adler_len ..][0..adler_len], .big));
}

const Fill = enum { flat, noise, bright_noise, two_colours, half_repeated };

fn fill(r: std.Random, kind: Fill, w: usize, rgb: []u8) void {
    r.bytes(rgb);
    switch (kind) {
        .noise => {},
        .flat => for (rgb, 0..) |*byte, i| {
            byte.* = rgb[i % 3];
        },
        .bright_noise => for (rgb) |*byte| {
            byte.* |= 0x90;
        },
        .two_colours => for (0..rgb.len / 3) |i| {
            rgb[i * 3 ..][0..3].* = if (r.boolean()) .{ 0, 0, 0 } else .{ 255, 200, 1 };
        },
        .half_repeated => for (w..@max(w, rgb.len / 3)) |i| {
            if (r.boolean()) rgb[i * 3 ..][0..3].* = rgb[(i - w) * 3 ..][0..3].*;
        },
    }
}

test "the test-core frame, for the plans of real windows" {
    const gpa = testing.allocator;
    const frame = try golden.loadFrame60(gpa);
    defer gpa.free(frame.rgb);
    const cells = [_]scale.Input{
        .{ .rect = .{ .cols = 246, .rows = 65 }, .cell = .{ .w = 14, .h = 32 }, .width = 0, .height = 0, .aspect = 1.306 },
        .{ .rect = .{ .cols = 100, .rows = 40 }, .cell = .{ .w = 15, .h = 29 }, .width = 0, .height = 0, .aspect = 1.306 },
    };
    for (cells) |base| for (std.enums.values(scale.Filter)) |filter| for ([_]scale.Scale{ .fill, .auto, .{ .times = 2 } }) |size| {
        var in = base;
        in.width = @intCast(frame.width);
        in.height = @intCast(frame.height);
        in.look = .{ .filter = filter, .scale = size };
        const p = scale.plan(in).?;
        try testing.expectEqual(@as(u32, if (p.padded()) 4 else 3), bytesPerPixel(p.x, p.y));
        try expectRoundTrip(frame.rgb, p.x, p.y);
    };
}

test "every kind of frame, at even, uneven and padded sizes, down to one pixel" {
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(24);
    const r = prng.random();
    const sizes = [_][2]u32{ .{ 1, 1 }, .{ 1, 40 }, .{ 40, 1 }, .{ 37, 23 } };
    for (sizes) |size| for (std.enums.values(Fill)) |kind| {
        const w, const h = size;
        const rgb = try gpa.alloc(u8, w * h * 3);
        defer gpa.free(rgb);
        fill(r, kind, w, rgb);
        const xs = [_]Axis{ blocks(w, w), blocks(w, w * 5), blocks(w, w * 2 + w / 2), .{ .src = w, .size = w * 3, .before = 1, .after = 9 } };
        const ys = [_]Axis{ blocks(h, h), blocks(h, h * 4), blocks(h, h + h / 3), .{ .src = h, .size = h * 2, .before = 7, .after = 1 }, .{ .src = h, .size = h, .after = 3 } };
        for (xs) |x| for (ys) |y| try expectRoundTrip(rgb, x, y);
    };
}

test "a frame with every byte value, and one with none repeated" {
    var rgb: [256 * 3]u8 = undefined;
    for (&rgb, 0..) |*byte, i| byte.* = @truncate(i * 7);
    try expectRoundTrip(&rgb, blocks(256, 256), blocks(1, 1));
    try expectRoundTrip(&rgb, blocks(256, 256 * 11), blocks(1, 9));
    try expectRoundTrip(&rgb, blocks(16, 16 * 11), blocks(16, 16 * 9));
}

test "code lengths fill the code space, stay within the limit and are the shortest there" {
    try testing.expectEqual([_]u4{ 3, 0, 3, 2, 1 }, limitedLengths(5, 7, &.{ 1, 0, 1, 2, 4 }));
    try testing.expectEqual([_]u4{ 2, 0, 2, 2, 2 }, limitedLengths(5, 3, &.{ 3, 0, 3, 3, 4 }));
    try testing.expectEqual([_]u4{ 1, 0, 0, 0, 1 }, limitedLengths(5, 3, &.{ 1, 0, 0, 0, 900 }));

    var fibonacci: [40]u32 = undefined;
    fibonacci[0..2].* = .{ 1, 1 };
    for (2..fibonacci.len) |i| fibonacci[i] = fibonacci[i - 1] + fibonacci[i - 2];
    const steep = limitedLengths(fibonacci.len, max_code_bits, &fibonacci);
    var filled: u32 = 0;
    for (steep) |len| {
        try testing.expect(len >= 1 and len <= max_code_bits);
        filled += @as(u32, 1) << (max_code_bits - len);
    }
    try testing.expectEqual(1 << max_code_bits, filled);
    try testing.expect(std.sort.isSorted(u4, &steep, {}, std.sort.desc(u4)));
}

test "the longest rows deflate and the plan allow" {
    var prng: std.Random.DefaultPrng = .init(3);
    var rgb: [1000 * 3 * 3]u8 = undefined;
    fill(prng.random(), .half_repeated, 1000, &rgb);
    const y = blocks(3, 6);
    try expectRoundTrip(&rgb, blocks(1000, scale.max_side_px), y);
    try expectRoundTrip(&rgb, blocks(1000, flate.history_len / 3), y);
    try expectRoundTrip(&rgb, .{ .src = 1000, .size = 8000, .before = 100, .after = scale.max_rgba_row_px - 8100 }, y);
    try expectRoundTrip(rgb[0..3], blocks(1, scale.max_side_px), blocks(1, 50));
}

test "random frames, blocks and padding, with a fixed seed" {
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(2024);
    const r = prng.random();
    for (0..400) |_| {
        const w = r.intRangeAtMost(u32, 1, 48);
        const h = r.intRangeAtMost(u32, 1, 32);
        const rgb = try gpa.alloc(u8, w * h * 3);
        defer gpa.free(rgb);
        fill(r, r.enumValue(Fill), w, rgb);
        const padded = r.boolean();
        var axes: [2]Axis = undefined;
        for (&axes, [_]u32{ w, h }) |*a, src| a.* = .{
            .src = src,
            .size = if (r.boolean()) src * r.intRangeAtMost(u32, 1, 11) else r.intRangeAtMost(u32, src, src * 7),
            .before = if (padded) r.uintLessThan(u32, 20) else 0,
            .after = if (padded) r.uintLessThan(u32, 20) else 0,
        };
        try expectRoundTrip(rgb, axes[0], axes[1]);
    }
}

test "noise never exceeds maxLen, at every length of match" {
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(5);
    const w = 64;
    const h = 48;
    var rgb: [w * h * 3]u8 = undefined;
    for ([_]Fill{ .noise, .bright_noise, .half_repeated }) |kind| {
        fill(prng.random(), kind, w, &rgb);
        for (1..125) |f| for ([_]u32{ 0, 5 }) |pad| {
            const x: Axis = .{ .src = w, .size = @intCast(w * f), .before = pad, .after = pad };
            const y: Axis = .{ .src = h, .size = h, .before = pad, .after = pad };
            const buf = try gpa.alloc(u8, maxLen(x, y));
            defer gpa.free(buf);
            const tokens = try gpa.alloc(Token, maxTokens(x, y));
            defer gpa.free(tokens);
            const z = encodeWith(.fixed, &rgb, x, y, tokens, buf);
            try testing.expect(z.len + put_len <= buf.len);
        };
    }
}
