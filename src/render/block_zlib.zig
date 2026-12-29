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
    const block_bits = 3 + drawn + repeated + litlen(end_of_block).n;
    return header.len + block_bits / 8 + 1 + adler_len + put_len;
}

pub fn encode(rgb: []const u8, x: Axis, y: Axis, out: []u8) []const u8 {
    std.debug.assert(rgb.len == @as(usize, x.src) * y.src * 3);
    std.debug.assert(x.size >= x.src and y.size >= y.src);
    std.debug.assert(out.len >= maxLen(x, y));
    return switch (bytesPerPixel(x, y)) {
        3 => encodeAs(3, rgb, x, y, out),
        4 => encodeAs(4, rgb, x, y, out),
        else => unreachable,
    };
}

fn encodeAs(comptime bpp: u32, rgb: []const u8, x: Axis, y: Axis, out: []u8) []const u8 {
    out[0..header.len].* = header;
    var s: Stream(bpp) = .init(x, out);
    s.bits.at = header.len;
    s.bits.put(0b011, 3);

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
    return s.finish();
}

const Line = struct {
    row: []const u8,
    alpha: u8,

    fn pixel(l: Line, i: usize) *const [3]u8 {
        return l.row[i * 3 ..][0..3];
    }
};

fn Stream(comptime bpp: u32) type {
    return struct {
        const Self = @This();

        x: Axis,
        whole: ?u32,
        stride: u32,
        far: Sym,
        near: Sym,
        bits: Bits,
        pending: usize = 0,
        a: u64 = 1,
        b: u64 = 0,

        fn init(x: Axis, out: []u8) Self {
            const stride = x.total() * bpp;
            std.debug.assert(stride <= flate.history_len);
            return .{
                .x = x,
                .whole = x.factor(),
                .stride = stride,
                .far = distance(stride),
                .near = distance(bpp),
                .bits = .{ .out = out },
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
            var bits: u64 = 0;
            var n: u6 = 0;
            const bytes = px.* ++ [1]u8{alpha};
            for (bytes[0..bpp]) |byte| {
                const sym = literals[byte];
                bits |= @as(u64, sym.bits) << n;
                n += sym.n;
            }
            s.bits.put(bits, n);
            if (pixels > 1) s.bits.match((pixels - 1) * bpp, s.near);
        }

        inline fn flush(s: *Self) void {
            if (s.pending > 0) s.bits.match(s.pending, s.far);
            s.pending = 0;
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

        inline fn finish(s: *Self) []const u8 {
            s.flush();
            const end = litlen(end_of_block);
            s.bits.put(end.bits, end.n);
            const at = s.bits.byteAlign();
            std.mem.writeInt(u32, s.bits.out[at..][0..adler_len], @intCast((s.b << 16) | s.a), .big);
            return s.bits.out[0 .. at + adler_len];
        }
    };
}

fn same(a: *const [3]u8, b: *const [3]u8) bool {
    return a[0] == b[0] and a[1] == b[1] and a[2] == b[2];
}

const Sym = struct { bits: u32, n: u5 };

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

    inline fn match(b: *Bits, total: usize, dist: Sym) void {
        std.debug.assert(total >= min_match);
        var left = total;
        const longest = pair(max_match, dist);
        while (left >= max_match + min_match) : (left -= max_match) b.put(longest.bits, longest.n);
        if (left > max_match) {
            const most = pair(max_match - min_match, dist);
            b.put(most.bits, most.n);
            left -= max_match - min_match;
        }
        const last = pair(left, dist);
        b.put(last.bits, last.n);
    }

    inline fn pair(len: usize, dist: Sym) struct { bits: u64, n: u6 } {
        const sym = lengths[len];
        return .{ .bits = @as(u64, sym.bits) | @as(u64, dist.bits) << sym.n, .n = @as(u6, sym.n) + dist.n };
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

fn litlen(s: u32) Sym {
    if (s < 144) return .{ .bits = reversed(0x30 + s, 8), .n = 8 };
    if (s < 256) return .{ .bits = reversed(0x190 + s - 144, 9), .n = 9 };
    if (s < 280) return .{ .bits = reversed(s - 256, 7), .n = 7 };
    return .{ .bits = reversed(0xC0 + s - 280, 8), .n = 8 };
}

const literals: [256]Sym = blk: {
    @setEvalBranchQuota(10_000);
    var t: [256]Sym = undefined;
    for (&t, 0..) |*sym, i| sym.* = litlen(i);
    break :blk t;
};

const lengths: [max_match + 1]Sym = blk: {
    @setEvalBranchQuota(100_000);
    const base = [_]u32{ 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258 };
    const extra = [_]u5{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0 };
    var t: [max_match + 1]Sym = @splat(.{ .bits = 0, .n = 0 });
    for (min_match..max_match + 1) |len| {
        var k: usize = 0;
        while (k + 1 < base.len and base[k + 1] <= len) k += 1;
        const code = litlen(257 + k);
        t[len] = .{ .bits = code.bits | (len - base[k]) << code.n, .n = code.n + extra[k] };
    }
    break :blk t;
};

fn distance(d: u32) Sym {
    std.debug.assert(d >= 1 and d <= flate.history_len);
    const v = d - 1;
    if (v < 4) return .{ .bits = reversed(v, 5), .n = 5 };
    const top: u5 = @intCast(31 - @clz(v));
    const extra = top - 1;
    const code = 2 * @as(u32, top) + ((v >> extra) & 1);
    return .{ .bits = reversed(code, 5) | (v & ((@as(u32, 1) << extra) - 1)) << 5, .n = 5 + extra };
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

fn expectRoundTrip(rgb: []const u8, x: Axis, y: Axis) !void {
    errdefer std.debug.print("x {any}\ny {any}\n", .{ x, y });
    const gpa = testing.allocator;
    const buf = try gpa.alloc(u8, maxLen(x, y));
    defer gpa.free(buf);
    const z = encode(rgb, x, y, buf);
    try testing.expect(z.len <= maxLen(x, y));

    const want = try enlarged(gpa, rgb, x, y);
    defer gpa.free(want);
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
            const z = encode(&rgb, x, y, buf);
            try testing.expect(z.len + put_len <= buf.len);
        };
    }
}
