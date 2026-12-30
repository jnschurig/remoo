const std = @import("std");
const Axis = @import("scale.zig").Axis;

pub fn write(comptime bpp: u32, rgb: []const u8, x: Axis, y: Axis, out: []u8) void {
    comptime std.debug.assert(bpp == 3 or bpp == 4);
    const row_len = @as(usize, x.src) * 3;
    const stride = @as(usize, x.total()) * bpp;
    std.debug.assert(rgb.len == row_len * y.src);
    std.debug.assert(out.len == stride * y.total());
    std.debug.assert(bpp == 4 or (x.total() == x.size and y.total() == y.size));

    var at: usize = 0;
    if (y.before > 0) at = rows(bpp, rgb[0..row_len], 0, x, y.before, out, at);
    for (0..y.src) |i| at = rows(bpp, rgb[i * row_len ..][0..row_len], 255, x, y.block(@intCast(i)), out, at);
    if (y.after > 0) at = rows(bpp, rgb[rgb.len - row_len ..], 0, x, y.after, out, at);
    std.debug.assert(at == out.len);
}

fn rows(comptime bpp: u32, src: []const u8, alpha: u8, x: Axis, times: u32, out: []u8, at: usize) usize {
    const stride = @as(usize, x.total()) * bpp;
    const px: [][bpp]u8 = @ptrCast(out[at..][0..stride]);
    @memset(px[0..x.before], pixel(bpp, src, 0, 0));
    const whole = x.factor();
    var from: u32 = 0;
    for (0..x.src) |i| {
        const to = if (whole) |f| from + f else x.edge(@intCast(i + 1));
        const p = pixel(bpp, src, i, alpha);
        for (px[x.before + from .. x.before + to]) |*d| d.* = p;
        from = to;
    }
    @memset(px[x.before + x.size ..], pixel(bpp, src, x.src - 1, 0));
    for (1..times) |n| @memcpy(out[at + n * stride ..][0..stride], out[at..][0..stride]);
    return at + times * stride;
}

fn pixel(comptime bpp: u32, src: []const u8, i: usize, alpha: u8) [bpp]u8 {
    const rgb = src[i * 3 ..][0..3].*;
    return if (bpp == 4) rgb ++ [1]u8{alpha} else rgb;
}

const testing = std.testing;
const block_zlib = @import("block_zlib.zig");

fn expectSameAsEncoder(comptime bpp: u32, rgb: []const u8, x: Axis, y: Axis) !void {
    const gpa = testing.allocator;
    const out = try gpa.alloc(u8, @as(usize, x.total()) * y.total() * bpp);
    defer gpa.free(out);
    write(bpp, rgb, x, y, out);
    const buf = try gpa.alloc(u8, block_zlib.maxLen(x, y));
    defer gpa.free(buf);
    const tokens = try gpa.alloc(block_zlib.Token, block_zlib.maxTokens(x, y));
    defer gpa.free(tokens);
    var r: std.Io.Reader = .fixed(block_zlib.encode(rgb, x, y, tokens, buf));
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var d: std.compress.flate.Decompress = .init(&r, .zlib, &window);
    const back = try d.reader.allocRemaining(gpa, .unlimited);
    defer gpa.free(back);
    try testing.expectEqualSlices(u8, back, out);
}

test "padding has the nearest pixel's colour at zero alpha" {
    const rgb = [_]u8{ 1, 2, 3, 4, 5, 6 };
    var out: [5 * 2 * 4]u8 = undefined;
    write(4, &rgb, .{ .src = 2, .size = 3, .before = 1, .after = 1 }, .{ .src = 1, .size = 1, .after = 1 }, &out);
    const a = [_]u8{ 1, 2, 3 };
    const b = [_]u8{ 4, 5, 6 };
    const on = [_]u8{255};
    const off = [_]u8{0};
    const drawn = a ++ off ++ a ++ on ++ a ++ on ++ b ++ on ++ b ++ off;
    const under = a ++ off ++ a ++ off ++ a ++ off ++ b ++ off ++ b ++ off;
    try testing.expectEqualSlices(u8, &(drawn ++ under), &out);
}

test "the pixels are those the encoder writes: whole and uneven blocks, padded or not" {
    var prng: std.Random.DefaultPrng = .init(4);
    const r = prng.random();
    for (0..200) |_| {
        const w = r.intRangeAtMost(u32, 1, 40);
        const h = r.intRangeAtMost(u32, 1, 30);
        var rgb: [40 * 30 * 3]u8 = undefined;
        for (&rgb) |*v| v.* = r.uintLessThan(u8, 3);
        const src = rgb[0 .. w * h * 3];
        var x: Axis = .{ .src = w, .size = w * r.intRangeAtMost(u32, 1, 5) };
        var y: Axis = .{ .src = h, .size = h * r.intRangeAtMost(u32, 1, 5) };
        if (r.boolean()) x.size += r.uintLessThan(u32, w);
        if (r.boolean()) y.size += r.uintLessThan(u32, h);
        try expectSameAsEncoder(3, src, x, y);
        x.before = r.uintLessThan(u32, 9);
        x.after = r.uintLessThan(u32, 9);
        y.before = r.uintLessThan(u32, 9);
        y.after = 1 + r.uintLessThan(u32, 9);
        try expectSameAsEncoder(4, src, x, y);
    }
}
