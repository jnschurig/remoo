const std = @import("std");
const layout = @import("layout.zig");
const CellPx = @import("../term/caps.zig").CellPx;

const Rect = layout.Rect;

pub const Filter = enum { sharp, nearest, smooth };

pub const Scale = union(enum) {
    fill,
    auto,
    times: u8,

    pub fn parse(text: []const u8) ?Scale {
        if (std.mem.eql(u8, text, "fill")) return .fill;
        if (std.mem.eql(u8, text, "auto")) return .auto;
        const digits = if (std.mem.endsWith(u8, text, "x")) text[0 .. text.len - 1] else text;
        if (digits.len != 1 or digits[0] < '1' or digits[0] > '9') return null;
        return .{ .times = digits[0] - '0' };
    }

    pub fn format(s: Scale, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (s) {
            .fill, .auto => try w.writeAll(@tagName(s)),
            .times => |n| try w.print("{d}x", .{n}),
        }
    }
};

pub const Look = struct {
    filter: Filter = .sharp,
    scale: Scale = .fill,

    pub fn with(l: Look, change: Change) Look {
        return switch (change) {
            .filter => |f| .{ .filter = f, .scale = l.scale },
            .scale => |s| .{ .filter = l.filter, .scale = s },
        };
    }
};

pub const Change = union(enum) { filter: Filter, scale: Scale };
pub const Part = std.meta.Tag(Change);

pub const expected_scale = "fill, auto or 1x to 9x";
pub const expected_filter = "sharp, nearest or smooth";

pub const Told = struct {
    part: Part,
    look: Look,
    plan: ?Plan = null,
    ignored: ?[]const u8 = null,

    pub fn format(t: Told, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (t.part) {
            .filter => try w.print("filter {t}", .{t.look.filter}),
            .scale => try w.print("scale {f}", .{t.look.scale}),
        }
        if (t.ignored) |why| return w.print("; {s}", .{why});
        const p = t.plan orelse return;
        switch (t.part) {
            .filter => try t.filterShown(p, w),
            .scale => try t.scaleShown(p, w),
        }
    }

    fn filterShown(t: Told, p: Plan, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (p.limits.contains(.cap)) {
            if (p.filter != t.look.filter) try w.print(", shown as {t}", .{p.filter});
            return w.print("; capped at {d}x{d}, and the terminal stretches the rest", .{ p.x.size / p.x.src, p.y.size / p.y.src });
        }
        if (p.filter != t.look.filter) try w.print(", shown as {t}: the picture is smaller than the game's frame", .{p.filter});
    }

    fn scaleShown(t: Told, p: Plan, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const n = p.times orelse {
            if (t.look.scale != .fill) try w.writeAll(", shown as fill: the window is too small for 1x");
            return;
        };
        switch (t.look.scale) {
            .fill => {},
            .auto => try w.print(", shown at {d}x", .{n}),
            .times => |wanted| if (n != wanted) try w.print(", shown at {d}x: the window is too small", .{n}),
        }
    }
};

pub const Cap = struct {
    px: u64 = std.math.maxInt(u64),
    factor: u32 = std.math.maxInt(u32),

    pub fn format(cap: Cap, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const none: Cap = .{};
        if (cap.px == none.px and cap.factor == none.factor) return w.writeAll("none");
        if (cap.px != none.px) try w.print("{d} px", .{cap.px});
        if (cap.px != none.px and cap.factor != none.factor) try w.writeAll(" and ");
        if (cap.factor != none.factor) try w.print("{d}x per axis", .{cap.factor});
    }
};

pub const max_side_px = 10_000;
pub const max_rgba_row_px = std.compress.flate.history_len / 4;

pub const Limit = enum { cap, window, assumed_cell };

pub const Input = struct {
    rect: Rect,
    cell: CellPx,
    cell_known: bool = true,
    width: u32,
    height: u32,
    usual_lines: ?u32 = null,
    aspect: f32,
    look: Look = .{},
    cap: Cap = .{},
    factors: ?[2]u32 = null,
};

pub const Axis = struct {
    src: u32,
    size: u32,
    before: u32 = 0,
    after: u32 = 0,

    pub fn total(a: Axis) u32 {
        return a.before + a.size + a.after;
    }

    pub fn edge(a: Axis, i: u32) u32 {
        const src: u64 = a.src;
        return @intCast((2 * @as(u64, i) * a.size + src) / (2 * src));
    }

    pub fn block(a: Axis, i: u32) u32 {
        return a.edge(i + 1) - a.edge(i);
    }

    pub fn factor(a: Axis) ?u32 {
        return if (a.size % a.src == 0) a.size / a.src else null;
    }

    pub fn under(a: Axis, cells: u32, from: u32, to: u32) [2]u32 {
        const total_px: u64 = a.total();
        const first = @min(from * total_px / cells -| a.before, a.size);
        const last = @min((to * total_px + cells - 1) / cells -| a.before, a.size);
        return .{ @intCast(first * a.src / a.size), @intCast((last * a.src + a.size - 1) / a.size) };
    }

    fn scaled(src: u32, size: u32, span: Span) Axis {
        const box: f64 = @floatFromInt(span.box);
        const shown: f64 = @floatFromInt(span.shown);
        const px: f64 = @floatFromInt(size);
        const all = @max(size, round(box * px / shown));
        const middle = (@as(f64, @floatFromInt(span.before)) + shown / 2) * @as(f64, @floatFromInt(all)) / box;
        const before = @min(round(@max(0, middle - px / 2)), all - size);
        return .{ .src = src, .size = size, .before = before, .after = all - size - before };
    }
};

pub const Plan = struct {
    box: Rect,
    x: Axis,
    y: Axis,
    filter: Filter,
    times: ?u32,
    largest: u32,
    limits: std.EnumSet(Limit),

    pub fn padded(p: Plan) bool {
        return p.x.total() != p.x.size or p.y.total() != p.y.size;
    }

    pub fn pixels(p: Plan) u64 {
        return @as(u64, p.x.total()) * p.y.total();
    }

    pub fn format(p: Plan, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{t} {d:.2}x{d:.2}, {d}x{d} to {d}x{d} px", .{ p.filter, ratio(p.x), ratio(p.y), p.x.src, p.y.src, p.x.size, p.y.size });
        if (p.padded()) try w.print(" in {d}x{d}", .{ p.x.total(), p.y.total() });
        if (p.times) |n| try w.print(", shown at {d}x", .{n});
        var it = p.limits.iterator();
        var before: []const u8 = ", limited by ";
        while (it.next()) |limit| {
            try w.print("{s}{s}", .{ before, switch (limit) {
                .cap => "cap",
                .window => "window",
                .assumed_cell => "assumed cell size",
            } });
            before = " and ";
        }
    }

    fn ratio(a: Axis) f64 {
        return @as(f64, @floatFromInt(a.size)) / @as(f64, @floatFromInt(a.src));
    }

    fn rowTooLong(p: Plan) bool {
        return p.x.total() > @as(u32, if (p.padded()) max_rgba_row_px else max_side_px);
    }

    fn within(p: Plan, cap: Cap) bool {
        return !p.rowTooLong() and p.y.total() <= max_side_px and p.pixels() <= cap.px and
            p.x.size <= @as(u64, p.x.src) *| cap.factor and p.y.size <= @as(u64, p.y.src) *| cap.factor;
    }
};

const Span = struct { box: u32, before: u32, shown: u32 };

const Place = struct { box: Rect, x: Span, y: Span, times: ?u32 };

pub fn plan(in: Input) ?Plan {
    if (in.width == 0 or in.height == 0) return null;
    const filled = layout.fit(in.rect, in.cell, in.aspect);
    if (filled.isEmpty()) return null;

    const lines = @max(1, in.usual_lines orelse in.height);
    var limits: std.EnumSet(Limit) = .empty;
    const largest = if (in.cell_known) largestFit(in, lines) else 0;
    if (!in.cell_known) limits.insert(.assumed_cell);

    const wanted: ?u32 = if (!in.cell_known) null else switch (in.look.scale) {
        .fill => null,
        .auto => @max(1, largest),
        .times => |n| @max(1, n),
    };
    if (wanted) |n| if (n > largest) limits.insert(.window);
    const times: ?u32 = if (wanted) |n| (if (largest > 0) @min(n, largest) else null) else null;
    const place = if (times) |n| exactly(in, n, lines) else filling(in, filled);

    var p: Plan = .{
        .box = place.box,
        .x = undefined,
        .y = undefined,
        .filter = if (in.cell_known) in.look.filter else .smooth,
        .times = place.times,
        .largest = largest,
        .limits = limits,
    };
    if (p.filter == .nearest) {
        if (place.x.shown >= in.width and place.y.shown >= in.height) {
            p.x = .scaled(in.width, place.x.shown, place.x);
            p.y = .scaled(in.height, place.y.shown, place.y);
            if (p.within(in.cap)) return p;
            p.limits.insert(.cap);
        }
        p.filter = .sharp;
    }

    var fx: u32 = 1;
    var fy: u32 = 1;
    if (p.filter == .sharp) {
        fx = @max(1, place.x.shown / in.width);
        fy = @max(1, place.y.shown / in.height);
        if (in.factors) |forced| fx, fy = forced;
    }
    while (true) {
        p.x = .scaled(in.width, in.width * fx, place.x);
        p.y = .scaled(in.height, in.height * fy, place.y);
        if (p.within(in.cap) or (fx == 1 and fy == 1)) return p;
        p.limits.insert(.cap);
        if (fy == 1 or (fx > 1 and (p.rowTooLong() or fx >= fy))) fx -= 1 else fy -= 1;
    }
}

fn filling(in: Input, box: Rect) Place {
    const w = box.cols * in.cell.w;
    const h = box.rows * in.cell.h;
    return .{
        .box = box,
        .x = .{ .box = w, .before = 0, .shown = w },
        .y = .{ .box = h, .before = 0, .shown = h },
        .times = null,
    };
}

fn exactly(in: Input, n: u32, lines: u32) Place {
    const x = centred(in.rect.cols, in.cell.w, widthOf(n * lines, in.aspect));
    const y = centred(in.rect.rows, in.cell.h, n * lines);
    return .{
        .box = .{ .col = in.rect.col + x.first, .row = in.rect.row + y.first, .cols = x.cells, .rows = y.cells },
        .x = x.span,
        .y = y.span,
        .times = n,
    };
}

fn centred(cells: u32, cell: u32, shown: u32) struct { first: u32, cells: u32, span: Span } {
    const start = (cells * cell - shown) / 2;
    const first = start / cell;
    const end = std.math.divCeil(u32, start + shown, cell) catch unreachable;
    return .{
        .first = first,
        .cells = end - first,
        .span = .{ .box = (end - first) * cell, .before = start % cell, .shown = shown },
    };
}

fn largestFit(in: Input, lines: u32) u32 {
    const w = in.rect.cols * in.cell.w;
    const h = in.rect.rows * in.cell.h;
    const by_width = (@as(f64, @floatFromInt(w)) + 1) / (@as(f64, @floatFromInt(lines)) * in.aspect);
    var n = @min(h / lines, round(@min(by_width + 1, std.math.maxInt(u32))));
    while (n > 0 and widthOf(n * lines, in.aspect) > w) n -= 1;
    return n;
}

fn widthOf(height: u32, aspect: f32) u32 {
    return @max(1, round(@min(@as(f64, @floatFromInt(height)) * aspect, std.math.maxInt(u32))));
}

fn round(v: f64) u32 {
    return @trunc(v + 0.5);
}

const testing = std.testing;

const ghostty: CellPx = .{ .w = 14, .h = 32 };
const rex: CellPx = .{ .w = 15, .h = 29 };
const low_dpi: CellPx = .{ .w = 8, .h = 16 };
const snes_aspect: f32 = 1.306;

fn snes(cols: u32, rows: u32, look: Look) Input {
    return .{ .rect = .{ .cols = cols, .rows = rows }, .cell = ghostty, .width = 256, .height = 224, .aspect = snes_aspect, .look = look };
}

fn expectSize(w: u32, h: u32, p: Plan) !void {
    try testing.expectEqual([2]u32{ w, h }, .{ p.x.size, p.y.size });
}

const Shown = struct { start: f64, size: f64 };

fn shownOn(a: Axis, box_px: u32) Shown {
    const stretch = @as(f64, @floatFromInt(box_px)) / @as(f64, @floatFromInt(a.total()));
    return .{ .start = @as(f64, @floatFromInt(a.before)) * stretch, .size = @as(f64, @floatFromInt(a.size)) * stretch };
}

test "fill: the box of layout.fit, whole factors per axis, no padding" {
    const cases = [_]struct { cell: CellPx, cols: u32, rows: u32, w: u32, h: u32, aspect: f32, fx: u32, fy: u32 }{
        .{ .cell = ghostty, .cols = 246, .rows = 65, .w = 256, .h = 224, .aspect = snes_aspect, .fx = 10, .fy = 9 },
        .{ .cell = rex, .cols = 230, .rows = 74, .w = 256, .h = 240, .aspect = 1.219, .fx = 10, .fy = 8 },
        .{ .cell = rex, .cols = 100, .rows = 40, .w = 160, .h = 144, .aspect = 160.0 / 144.0, .fx = 8, .fy = 8 },
        .{ .cell = low_dpi, .cols = 80, .rows = 24, .w = 256, .h = 224, .aspect = snes_aspect, .fx = 1, .fy = 1 },
        .{ .cell = low_dpi, .cols = 200, .rows = 60, .w = 160, .h = 144, .aspect = 160.0 / 144.0, .fx = 6, .fy = 6 },
    };
    for (cases) |c| {
        const rect: Rect = .{ .col = 3, .row = 2, .cols = c.cols, .rows = c.rows };
        const p = plan(.{ .rect = rect, .cell = c.cell, .width = c.w, .height = c.h, .aspect = c.aspect }).?;
        try testing.expectEqual(layout.fit(rect, c.cell, c.aspect), p.box);
        try expectSize(c.w * c.fx, c.h * c.fy, p);
        try testing.expectEqual([2]?u32{ c.fx, c.fy }, .{ p.x.factor(), p.y.factor() });
        try testing.expect(!p.padded());
        try testing.expectEqual(null, p.times);
        try testing.expect(p.limits.eql(.empty));
    }
}

test "what the log says about a plan, a scale and a cap" {
    var buf: [256]u8 = undefined;
    const print = std.mem.print;
    try testing.expectEqualStrings("sharp 5.00x4.00, 256x224 to 1280x896 px", try print(&buf, "{f}", .{plan(snes(100, 32, .{})).?}));
    var in = snes(100, 40, .{ .scale = .{ .times = 9 } });
    in.cap = .{ .factor = 2 };
    try testing.expectEqualStrings(
        "sharp 2.00x2.00, 256x224 to 512x448 px in 515x448, shown at 4x, limited by cap and window",
        try print(&buf, "{f}", .{plan(in).?}),
    );
    in.cell_known = false;
    try testing.expectEqualStrings("smooth 1.00x1.00, 256x224 to 256x224 px, limited by assumed cell size", try print(&buf, "{f}", .{plan(in).?}));
    try testing.expectEqualStrings("fill auto 3x", try print(&buf, "{f} {f} {f}", .{ @as(Scale, .fill), @as(Scale, .auto), Scale{ .times = 3 } }));
    try testing.expectEqualStrings("none", try print(&buf, "{f}", .{Cap{}}));
    try testing.expectEqualStrings("100 px and 2x per axis", try print(&buf, "{f}", .{Cap{ .px = 100, .factor = 2 }}));
}

test "what is told of a filter and a scale, and why one isn't applied in full" {
    const small: Cap = .{ .factor = 2 };
    const Case = struct { look: Look, rows: u32 = 40, width: u32 = 256, cap: Cap = .{}, filter: []const u8, scale: []const u8 };
    for ([_]Case{
        .{ .look = .{}, .filter = "filter sharp", .scale = "scale fill" },
        .{ .look = .{ .filter = .smooth, .scale = .auto }, .cap = small, .filter = "filter smooth", .scale = "scale auto, shown at 4x" },
        .{ .look = .{ .filter = .nearest, .scale = .{ .times = 3 } }, .filter = "filter nearest", .scale = "scale 3x" },
        .{ .look = .{ .scale = .{ .times = 9 } }, .cap = small, .filter = "filter sharp; capped at 2x2, and the terminal stretches the rest", .scale = "scale 9x, shown at 4x: the window is too small" },
        .{ .look = .{ .filter = .nearest }, .cap = small, .filter = "filter nearest, shown as sharp; capped at 2x2, and the terminal stretches the rest", .scale = "scale fill" },
        .{ .look = .{ .filter = .nearest }, .width = 2048, .filter = "filter nearest, shown as sharp: the picture is smaller than the game's frame", .scale = "scale fill" },
        .{ .look = .{ .scale = .auto }, .rows = 5, .filter = "filter sharp", .scale = "scale auto, shown as fill: the window is too small for 1x" },
    }) |c| {
        errdefer std.debug.print("{any}\n", .{c.look});
        var in = snes(100, c.rows, c.look);
        in.width = c.width;
        in.cap = c.cap;
        const p = plan(in).?;
        try testing.expectFmt(c.filter, "{f}", .{Told{ .part = .filter, .look = c.look, .plan = p }});
        try testing.expectFmt(c.scale, "{f}", .{Told{ .part = .scale, .look = c.look, .plan = p }});
        try testing.expectFmt("filter sharp; no effect", "{f}", .{Told{ .part = .filter, .look = .{}, .plan = p, .ignored = "no effect" }});
    }
    try testing.expectFmt("scale 5x", "{f}", .{Told{ .part = .scale, .look = .{ .scale = .{ .times = 5 } } }});
}

test "fill: smooth uploads the native frame, nearest the box's own pixels" {
    const smooth = plan(snes(100, 40, .{ .filter = .smooth })).?;
    try expectSize(256, 224, smooth);
    const near = plan(snes(100, 40, .{ .filter = .nearest })).?;
    try testing.expectEqual(smooth.box, near.box);
    try expectSize(near.box.cols * ghostty.w, near.box.rows * ghostty.h, near);
    try testing.expectEqual(Filter.nearest, near.filter);
    try testing.expectEqual(null, near.y.factor());
}

test "nearest: falls back to sharp when either axis is smaller than the frame" {
    var in = snes(100, 40, .{ .filter = .nearest });
    in.width = 2048;
    const p = plan(in).?;
    try testing.expectEqual(Filter.sharp, p.filter);
    try expectSize(2048, 224 * 4, p);
    try testing.expect(p.limits.eql(.empty));
}

test "times: exact pixels, padded to whole cells and centred" {
    const p = plan(snes(100, 40, .{ .filter = .nearest, .scale = .{ .times = 2 } })).?;
    try expectSize(585, 448, p);
    try testing.expectEqual(2, p.times.?);
    try testing.expectEqual(2, p.y.factor().?);
    try testing.expectEqual(p.box.cols * ghostty.w, p.x.total());
    try testing.expectEqual(p.box.rows * ghostty.h, p.y.total());
    try testing.expectEqual((100 * 14 - 585) / 2, (p.box.col - 1) * ghostty.w + p.x.before);
    try testing.expectEqual((40 * 32 - 448) / 2, (p.box.row - 1) * ghostty.h + p.y.before);

    const sharp = plan(snes(100, 40, .{ .scale = .{ .times = 2 } })).?;
    try testing.expectEqual(p.box, sharp.box);
    try testing.expectEqual(p.y, sharp.y);
    try expectSize(512, 448, sharp);
    try testing.expectApproxEqAbs(585, shownOn(sharp.x, sharp.box.cols * ghostty.w).size, 1);
}

test "auto and times: the window decides at each boundary" {
    const cell: CellPx = .{ .w = 1, .h = 1 };
    const width_of_3 = widthOf(3 * 224, snes_aspect);
    const cases = [_]struct { w: u32, h: u32, scale: Scale, times: ?u32, short: bool }{
        .{ .w = 4000, .h = 672, .scale = .auto, .times = 3, .short = false },
        .{ .w = 4000, .h = 671, .scale = .auto, .times = 2, .short = false },
        .{ .w = width_of_3, .h = 4000, .scale = .auto, .times = 3, .short = false },
        .{ .w = width_of_3 - 1, .h = 4000, .scale = .auto, .times = 2, .short = false },
        .{ .w = 4000, .h = 672, .scale = .{ .times = 3 }, .times = 3, .short = false },
        .{ .w = 4000, .h = 672, .scale = .{ .times = 1 }, .times = 1, .short = false },
        .{ .w = 4000, .h = 671, .scale = .{ .times = 5 }, .times = 2, .short = true },
        .{ .w = 9000, .h = 2688, .scale = .auto, .times = 12, .short = false },
        .{ .w = 4000, .h = 224, .scale = .auto, .times = 1, .short = false },
        .{ .w = 4000, .h = 223, .scale = .auto, .times = null, .short = true },
        .{ .w = 4000, .h = 223, .scale = .{ .times = 1 }, .times = null, .short = true },
        .{ .w = 292, .h = 4000, .scale = .{ .times = 1 }, .times = null, .short = true },
        .{ .w = 293, .h = 4000, .scale = .{ .times = 1 }, .times = 1, .short = false },
    };
    for (cases) |c| {
        errdefer std.debug.print("{any}\n", .{c});
        var in = snes(c.w, c.h, .{ .scale = c.scale });
        in.cell = cell;
        const p = plan(in).?;
        try testing.expectEqual(c.times, p.times);
        try testing.expectEqual(c.short, p.limits.contains(.window));
        if (c.times == null) try testing.expectEqual(layout.fit(in.rect, cell, snes_aspect), p.box);
    }
}

test "under: the source pixels a range of cells touches, to within one" {
    const axes = [_]Axis{
        .{ .src = 256, .size = 256 },
        .{ .src = 256, .size = 768 },
        .{ .src = 256, .size = 585, .before = 7, .after = 8 },
        .{ .src = 224, .size = 448, .before = 13, .after = 3 },
        .{ .src = 1, .size = 5, .before = 9, .after = 1 },
    };
    for (axes) |a| for ([_]u32{ 1, 7, 40 }) |cells| for (0..cells) |from| for (from + 1..cells + 1) |to| {
        errdefer std.debug.print("{any}, cells {d} to {d} of {d}\n", .{ a, from, to, cells });
        const first, const last = a.under(cells, @intCast(from), @intCast(to));
        try testing.expect(last <= a.src);
        var touched: u32 = 0;
        var end_at: u32 = 0;
        for (0..a.src) |i| {
            const start = (a.before * a.src + i * a.size) * cells;
            const end = start + a.size * cells;
            if (end <= from * a.total() * a.src or start >= to * a.total() * a.src) continue;
            touched += 1;
            end_at = @intCast(i + 1);
        }
        if (touched == 0) {
            try testing.expect(last <= first + 1);
            continue;
        }
        const start_at = end_at - touched;
        try testing.expect(first <= start_at and first + 1 >= start_at);
        try testing.expect(last >= end_at and last <= end_at + 1);
    };
}

test "times: twice the usual lines gives the same box" {
    for ([_]Filter{ .sharp, .nearest, .smooth }) |filter| for (1..6) |n| {
        var in = snes(200, 60, .{ .filter = filter, .scale = .{ .times = @intCast(n) } });
        in.usual_lines = 224;
        const low = plan(in).?;
        in.width = 512;
        in.height = 448;
        const high = plan(in).?;
        try testing.expectEqual(low.box, high.box);
        try testing.expectEqual(n, high.times.?);
        try testing.expectEqual(low.largest, high.largest);
    };
}

test "an assumed cell size gives the native frame at fill" {
    var in = snes(200, 60, .{ .filter = .nearest, .scale = .{ .times = 2 } });
    in.cell_known = false;
    const p = plan(in).?;
    try testing.expectEqual(Filter.smooth, p.filter);
    try expectSize(256, 224, p);
    try testing.expectEqual(layout.fit(in.rect, in.cell, in.aspect), p.box);
    try testing.expect(p.limits.eql(.initOne(.assumed_cell)));
}

test "cap: the larger factor steps down, and the picture keeps its box" {
    var in = snes(246, 65, .{});
    const free = plan(in).?;
    try testing.expectEqual([2]?u32{ 10, 9 }, .{ free.x.factor(), free.y.factor() });
    const cases = [_]struct { cap: Cap, fx: u32, fy: u32 }{
        .{ .cap = .{ .px = 2560 * 2016 }, .fx = 10, .fy = 9 },
        .{ .cap = .{ .px = 2560 * 2016 - 1 }, .fx = 9, .fy = 9 },
        .{ .cap = .{ .px = 2304 * 2016 - 1 }, .fx = 8, .fy = 9 },
        .{ .cap = .{ .factor = 2 }, .fx = 2, .fy = 2 },
        .{ .cap = .{ .px = 1 }, .fx = 1, .fy = 1 },
    };
    for (cases) |c| {
        in.cap = c.cap;
        const p = plan(in).?;
        try testing.expectEqual([2]?u32{ c.fx, c.fy }, .{ p.x.factor(), p.y.factor() });
        try testing.expectEqual(free.box, p.box);
        try testing.expectEqual(c.fx * c.fy != 90, p.limits.contains(.cap));
    }

    in.look.filter = .nearest;
    in.cap = .{ .factor = 2 };
    const near = plan(in).?;
    try testing.expectEqual(Filter.sharp, near.filter);
    try testing.expectEqual([2]?u32{ 2, 2 }, .{ near.x.factor(), near.y.factor() });
    try testing.expect(near.limits.contains(.cap));
}

test "forced factors replace sharp's own, in the same box" {
    var in = snes(246, 65, .{});
    const free = plan(in).?;
    for ([_][2]u32{ .{ 1, 1 }, .{ 3, 2 }, .{ 11, 9 }, .{ 14, 12 } }) |factors| {
        in.factors = factors;
        const p = plan(in).?;
        try testing.expectEqual(free.box, p.box);
        try expectSize(256 * factors[0], 224 * factors[1], p);
    }
}

test "a scale's name parses back" {
    for ([_]Scale{ .fill, .auto, .{ .times = 1 }, .{ .times = 9 } }) |s| {
        var buf: [8]u8 = undefined;
        try testing.expectEqual(s, Scale.parse(try std.mem.print(&buf, "{f}", .{s})).?);
    }
    try testing.expectEqual(Scale{ .times = 2 }, Scale.parse("2").?);
    for ([_][]const u8{ "", "x", "0", "0x", "10x", "2xx", "-1", "Fill", "2.5x" }) |bad| try testing.expectEqual(null, Scale.parse(bad));
}

test "cap: a row stays inside deflate's window and the terminals' largest side" {
    var in: Input = .{ .rect = .{ .cols = 12_000, .rows = 1000 }, .cell = .{ .w = 1, .h = 1 }, .width = 1000, .height = 50, .aspect = 12 };
    var p = plan(in).?;
    try testing.expect(!p.padded());
    try expectSize(10_000, 1000, p);
    try testing.expect(p.limits.contains(.cap));

    in.look.scale = .{ .times = 18 };
    in.cell = .{ .w = 7, .h = 7 };
    in.rect = .{ .cols = 1700, .rows = 143 };
    p = plan(in).?;
    try testing.expect(p.padded());
    try testing.expect(p.x.total() <= max_rgba_row_px and p.x.size > max_rgba_row_px - 1001);
}

test "a one-cell rect shows the whole frame, shrunk by the terminal" {
    for ([_]Filter{ .sharp, .nearest, .smooth }) |filter| for ([_]Scale{ .fill, .auto, .{ .times = 2 } }) |scale| {
        const p = plan(snes(1, 1, .{ .filter = filter, .scale = scale })).?;
        try testing.expectEqual(Rect{ .cols = 1, .rows = 1 }, p.box);
        try expectSize(256, 224, p);
        try testing.expect(!p.padded());
        try testing.expectEqual(0, p.largest);
        try testing.expectEqual(scale != .fill, p.limits.contains(.window));
    };
}

test "an empty or degenerate input has no plan" {
    const good = snes(10, 10, .{});
    var in = good;
    in.rect.cols = 0;
    try testing.expectEqual(null, plan(in));
    in = good;
    in.height = 0;
    try testing.expectEqual(null, plan(in));
    in = good;
    in.aspect = 0;
    try testing.expectEqual(null, plan(in));
    in = good;
    in.cell = .{ .w = 0, .h = 0 };
    try testing.expectEqual(null, plan(in));
}

fn checkAxis(a: Axis) !void {
    try testing.expectEqual(0, a.edge(0));
    try testing.expectEqual(a.size, a.edge(a.src));
    const least = a.size / a.src;
    for (0..a.src) |i| {
        const b = a.block(@intCast(i));
        try testing.expect(b == least or (b == least + 1 and a.factor() == null));
    }
}

test "sweep: the box stays inside, exact plans are exact, others are within one frame line" {
    var prng: std.Random.DefaultPrng = .init(24);
    const r = prng.random();
    const sizes = [_]struct { w: u32, h: u32, usual: u32, aspect: f32 }{
        .{ .w = 256, .h = 224, .usual = 224, .aspect = snes_aspect },
        .{ .w = 256, .h = 239, .usual = 239, .aspect = 1.2251 },
        .{ .w = 512, .h = 448, .usual = 224, .aspect = snes_aspect },
        .{ .w = 256, .h = 240, .usual = 240, .aspect = 1.219 },
        .{ .w = 160, .h = 144, .usual = 144, .aspect = 160.0 / 144.0 },
        .{ .w = 1, .h = 1, .usual = 1, .aspect = 1 },
    };
    const caps = [_]Cap{ .{}, .{ .px = 2816 * 2016 }, .{ .px = 500_000 }, .{ .factor = 2 }, .{ .factor = 1 } };
    for (0..20_000) |_| {
        const f = sizes[r.uintLessThan(usize, sizes.len)];
        const in: Input = .{
            .rect = .{ .col = r.intRangeAtMost(u32, 1, 9), .row = r.intRangeAtMost(u32, 1, 9), .cols = r.intRangeAtMost(u32, 1, 300), .rows = r.intRangeAtMost(u32, 1, 90) },
            .cell = .{ .w = r.intRangeAtMost(u32, 5, 20), .h = r.intRangeAtMost(u32, 10, 40) },
            .width = f.w,
            .height = f.h,
            .usual_lines = f.usual,
            .aspect = f.aspect,
            .look = .{ .filter = r.enumValue(Filter), .scale = switch (r.uintLessThan(u8, 3)) {
                0 => .fill,
                1 => .auto,
                else => .{ .times = r.intRangeAtMost(u8, 1, 9) },
            } },
            .cap = caps[r.uintLessThan(usize, caps.len)],
        };
        const p = plan(in).?;
        errdefer std.debug.print("{any}\n{any}\n", .{ in, p });

        try testing.expect(!p.box.isEmpty() and p.box.col >= in.rect.col and p.box.row >= in.rect.row);
        try testing.expect(p.box.col + p.box.cols <= in.rect.col + in.rect.cols);
        try testing.expect(p.box.row + p.box.rows <= in.rect.row + in.rect.rows);
        try testing.expect(p.within(in.cap) or (p.x.factor() == 1 and p.y.factor() == 1));
        try checkAxis(p.x);
        try checkAxis(p.y);

        const n = p.times orelse {
            try testing.expectEqual(layout.fit(in.rect, in.cell, in.aspect), p.box);
            try testing.expect(!p.padded());
            continue;
        };
        const high = n * f.usual;
        const wide = widthOf(high, f.aspect);
        const box_w = p.box.cols * in.cell.w;
        const box_h = p.box.rows * in.cell.h;
        const left = (in.rect.cols * in.cell.w - wide) / 2 - (p.box.col - in.rect.col) * in.cell.w;
        const top = (in.rect.rows * in.cell.h - high) / 2 - (p.box.row - in.rect.row) * in.cell.h;
        if (p.y.size == high) {
            try testing.expectEqual(box_h, p.y.total());
            try testing.expectEqual(top, p.y.before);
        }
        if (p.filter != .smooth and !p.limits.contains(.cap) and high % f.h == 0) try testing.expectEqual(high, p.y.size);
        if (p.filter == .nearest) try testing.expectEqual(.{ wide, left, box_w }, .{ p.x.size, p.x.before, p.x.total() });

        for ([_]Axis{ p.x, p.y }, [_]u32{ box_w, box_h }, [_]u32{ left, top }, [_]u32{ wide, high }) |a, box_px, start, size| {
            const on = shownOn(a, box_px);
            const from: f64 = @floatFromInt(start);
            const len: f64 = @floatFromInt(size);
            const line = @max(1, len / @as(f64, @floatFromInt(a.src)));
            try testing.expect(@abs(on.start - from) < line);
            try testing.expect(@abs(on.start + on.size - from - len) < line);
            if (a.size * 2 > size) try testing.expect(@abs(on.size - len) <= 1);
        }
    }
}
