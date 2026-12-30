const std = @import("std");
const time = @import("../time.zig");
const caps = @import("../term/caps.zig");
const text = @import("../term/text.zig");
const Renderer = @import("../render/Renderer.zig");
const scale = @import("../render/scale.zig");
const sgr = @import("../render/sgr.zig");
const Modes = @import("Modes.zig");
const common = @import("../ui/common.zig");
const Stats = @import("Stats.zig");
const boxes = @import("../ui/boxes.zig");
const stats_line = @import("stats_line.zig");
const statusline = @import("../ui/statusline.zig");
const States = @import("../saves/States.zig");
const localtime = @import("../saves/localtime.zig");

const Viewer = @This();

const Rect = Renderer.Rect;
const log = std.log.scoped(.play);

const status_period_ns: i96 = 250 * std.time.ns_per_ms;

const skipped_retry_ns: i96 = 4 * std.time.ns_per_ms;

const dim_level = 102;

const panel_dim_level = 92;

pub const Output = struct {
    ctx: ?*anyopaque = null,
    writeFn: *const fn (?*anyopaque, []const u8) error{WriteFailed}!void,

    fn write(o: Output, bytes: []const u8) error{WriteFailed}!void {
        return o.writeFn(o.ctx, bytes);
    }
};

pub const Config = struct {
    detailed_stats: bool = false,
    window: caps.WinSize,
    layout: statusline.Layout = statusline.default_layout,
    icons: statusline.Icons = .ascii,
    look: Renderer.Look = .{},
};

pub const Source = struct {
    frame: Renderer.Frame,
    seq: u64,
    aspect: ?f32,
    status: stats_line.State,
    view: Modes.View,
    game: []const u8 = "",
    audio: AudioStatus = .{ .on = .{ .volume = 100, .muted = false } },
    clients: u32 = 0,
    panel_elsewhere: bool = false,
    saving: statusline.Saving = .unsaid,
    slots: *const [9]States.Slot = &no_slots,
};

const no_slots: [9]States.Slot = @splat(.empty);

pub const AudioStatus = union(enum) {
    none: []const u8,
    unavailable,
    on: statusline.Volume,
};

const Layer = struct {
    rect: Rect,
    lines: []const []const u8,
    hash: u64,
    faint: boxes.LineSet = .empty,

    fn init(rect: Rect, lines: []const []const u8, faint: boxes.LineSet) Layer {
        var h: std.hash.Wyhash = .init(0);
        for (lines) |line| {
            h.update(line);
            h.update("\n");
        }
        return .{ .rect = rect, .lines = lines, .hash = h.final(), .faint = faint };
    }

    fn eql(a: ?Layer, b: ?Layer) bool {
        const x = a orelse return b == null;
        const y = b orelse return false;
        return std.meta.eql(x.rect, y.rect) and x.lines.len == y.lines.len and x.hash == y.hash and x.faint.eql(y.faint);
    }
};

const PaletteLayer = struct { rect: Rect, version: u64 };

const Layers = struct {
    menu: ?Layer = null,
    box: ?Layer = null,
    palette: ?PaletteLayer = null,
    overflow: []const []const u8 = &.{},

    fn eql(a: Layers, b: Layers) bool {
        return Layer.eql(a.menu, b.menu) and Layer.eql(a.box, b.box) and std.meta.eql(a.palette, b.palette) and
            a.overflow.ptr == b.overflow.ptr and a.overflow.len == b.overflow.len;
    }

    const max = 3;

    fn rects(l: *const Layers, buf: *[max]Rect) []const Rect {
        var n: usize = 0;
        if (l.menu) |m| {
            buf[n] = m.rect;
            n += 1;
        }
        if (l.box) |b| {
            buf[n] = b.rect;
            n += 1;
        }
        if (l.palette) |p| {
            buf[n] = p.rect;
            n += 1;
        }
        return buf[0..n];
    }
};

const menu_line_len = 48;
comptime {
    for (Modes.all_items ++ Modes.framerate_items ++ Modes.audio_items ++ Modes.video_items ++ Modes.save_items ++ Modes.load_items ++ Modes.session_items) |item| {
        std.debug.assert("k  ".len + item.label.len <= menu_line_len);
    }
}
const menu_header_len = 160;

gpa: std.mem.Allocator,
renderer: Renderer,
clock: time.Clock,
output: Output,
basic_color: bool,
rect: Rect,
status_row: ?u32,
window_cols: u32,
cell_px: caps.CellPx,
cell_px_known: bool,
look: scale.Look,
retry_at: ?i96 = null,
presented_seq: u64 = 0,
force: bool = true,
detailed_stats: bool,
status_layout: statusline.Layout,
icons: statusline.Icons,
status_buf: [statusline.max_len]u8 = undefined,
status_len: usize = 0,
status_stale: bool = true,
next_status_ns: i96 = 0,
drawn: ?Layers = null,
image: ?Rect = null,
menu_text: [Modes.max_menu_items][menu_line_len]u8 = undefined,
menu_lines: [Modes.max_menu_items + 1][]const u8,
menu_header: [menu_header_len]u8 = undefined,
dimmed: ?bool = null,
dim_buf: std.ArrayList(u8) = .empty,
buf: std.Io.Writer.Allocating,

pub fn init(gpa: std.mem.Allocator, io: std.Io, choice: caps.Choice, clock: time.Clock, output: Output, cfg: Config) !Viewer {
    var v: Viewer = .{
        .gpa = gpa,
        .renderer = try .init(gpa, io, choice, .{ .kitty = .{ .clock = clock, .look = cfg.look } }),
        .clock = clock,
        .output = output,
        .basic_color = choice.backend == .ascii and choice.ascii_color == .none,
        .rect = undefined,
        .status_row = undefined,
        .window_cols = undefined,
        .cell_px = choice.cell_px,
        .cell_px_known = choice.cell_px_known,
        .look = cfg.look,
        .detailed_stats = cfg.detailed_stats,
        .status_layout = cfg.layout,
        .icons = cfg.icons,
        .menu_lines = undefined,
        .buf = .init(gpa),
    };
    v.setWindow(cfg.window);
    return v;
}

const MenuText = struct {
    lines: []const []const u8,
    faint: boxes.LineSet = .empty,
};

fn menuLines(v: *Viewer, view: Modes.View, src: Source) MenuText {
    const items = view.menu.?;
    std.debug.assert(items.len < v.menu_lines.len);
    var n: usize = 0;
    var faint: boxes.LineSet = .empty;
    if (view.audio_menu) {
        v.menu_lines[0] = audioHeader(&v.menu_header, src.audio);
        n = 1;
    } else if (view.state_menu) |d| {
        v.menu_lines[0] = switch (d) {
            .save => "save state",
            .load => "load state",
        };
        n = 1;
    } else if (view.video_menu) {
        v.menu_lines[0] = v.lookIgnored() orelse "video";
        n = 1;
    } else if (view.menu_title) |t| {
        v.menu_lines[0] = t;
        n = 1;
    }
    const plan = if (view.video_menu) v.renderer.plan(src.frame, v.rect, src.aspect) else null;
    for (items, 0..) |item, i| {
        const buf = &v.menu_text[i];
        if (view.video_menu) {
            const change = Modes.lookOf(item);
            if (v.outOfReach(change, plan)) faint.set(n);
            v.menu_lines[n] = lookLine(buf, item, change, v.look, plan);
            n += 1;
            continue;
        }
        v.menu_lines[n] = if (view.state_menu != null and item.action == .slot) blk: {
            const slot = src.slots[item.key - '1'];
            if (slot == .empty and view.state_menu == .load) faint.set(n);
            break :blk slotLine(buf, item.key, slot);
        } else std.mem.print(buf, "{c}  {s}", .{ item.key, item.label }) catch unreachable;
        n += 1;
    }
    return .{ .lines = v.menu_lines[0..n], .faint = faint };
}

pub fn lookIgnored(v: *const Viewer) ?[]const u8 {
    return switch (v.renderer.backend()) {
        .halfblock => "no effect: half-block graphics",
        .ascii => "no effect: ASCII graphics",
        .kitty => if (v.cell_px_known) null else "no effect: the terminal reports no cell size",
    };
}

pub fn told(v: *const Viewer, part: scale.Part, frame: Renderer.Frame, aspect: ?f32) scale.Told {
    return .{ .part = part, .look = v.look, .plan = v.renderer.plan(frame, v.rect, aspect), .ignored = v.lookIgnored() };
}

fn outOfReach(v: *const Viewer, change: scale.Change, plan: ?scale.Plan) bool {
    if (v.lookIgnored() != null) return true;
    const p = plan orelse return false;
    return switch (change) {
        .scale => |s| switch (s) {
            .fill => false,
            .auto => p.largest == 0,
            .times => |n| n > p.largest,
        },
        .filter => false,
    };
}

fn lookLine(buf: *[menu_line_len]u8, item: Modes.MenuItem, change: scale.Change, look: scale.Look, plan: ?scale.Plan) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    const chosen = std.meta.eql(look, look.with(change));
    w.print("{c} {s} {s}", .{ item.key, if (chosen) "•" else " ", item.label }) catch unreachable;
    if (chosen) if (plan) |p| switch (change) {
        .filter => |f| if (f != p.filter) w.print(" ({t})", .{p.filter}) catch unreachable,
        .scale => |s| if (s != .fill) {
            const shown: scale.Scale = if (p.times) |n| .{ .times = @min(n, std.math.maxInt(u8)) } else .fill;
            if (!std.meta.eql(s, shown)) w.print(" ({f})", .{shown}) catch unreachable;
        },
    };
    return w.buffered();
}

fn slotLine(buf: *[menu_line_len]u8, key: u8, slot: States.Slot) []const u8 {
    var tb: localtime.Buf = undefined;
    const what = switch (slot) {
        .empty => "empty",
        .unreadable => "unreadable",
        .saved => |t| localtime.format(&tb, t),
    };
    return std.mem.print(buf, "{c}  {s}", .{ key, what }) catch unreachable;
}

fn audioHeader(buf: *[menu_header_len]u8, a: AudioStatus) []const u8 {
    return switch (a) {
        .on => |s| std.mem.print(buf, "volume {d} %{s}", .{ s.volume, if (s.muted) " · muted" else "" }) catch unreachable,
        .unavailable => "audio stream unavailable",
        .none => |why| blk: {
            const prefix = "no audio: ";
            const cut = text.utf8Cut(why, buf.len - prefix.len);
            @memcpy(buf[0..prefix.len], prefix);
            @memcpy(buf[prefix.len..][0..cut.len], cut);
            break :blk buf[0 .. prefix.len + cut.len];
        },
    };
}

pub fn deinit(v: *Viewer, stats: *Stats) void {
    v.buf.clearRetainingCapacity();
    const w = &v.buf.writer;
    blk: {
        if (v.drawn) |d| {
            var tmp: [Layers.max]Rect = undefined;
            for (d.rects(&tmp)) |r| sgr.clearRect(w, r) catch break :blk;
        }
        if (v.status_row) |row| if (!v.status_stale)
            sgr.clearRect(w, .{ .col = 1, .row = row, .cols = v.window_cols, .rows = 1 }) catch break :blk;
        v.renderer.clear(w) catch break :blk;
        v.flush(stats) catch |err| log.warn("final clear failed: {t}", .{err});
    }
    v.renderer.deinit();
    v.dim_buf.deinit(v.gpa);
    v.buf.deinit();
    v.* = undefined;
}

fn setWindow(v: *Viewer, ws: caps.WinSize) void {
    v.window_cols = ws.cols;
    if (ws.rows >= 2) {
        v.rect = .{ .col = 1, .row = 1, .cols = ws.cols, .rows = ws.rows - 1 };
        v.status_row = ws.rows;
    } else {
        v.rect = .{ .col = 1, .row = 1, .cols = ws.cols, .rows = ws.rows };
        v.status_row = null;
    }
}

pub fn nextDeadline(v: *const Viewer, src_seq: u64, now: i96) ?i96 {
    const present_at = @max(now, v.retry_at orelse now);
    if (v.force) return present_at;
    return time.earliest(
        if (src_seq == v.presented_seq) null else present_at,
        if (v.status_row != null) v.next_status_ns else null,
    );
}

pub fn forcePresent(v: *Viewer) void {
    v.force = true;
}

pub fn setLook(v: *Viewer, look: scale.Look) void {
    v.look = look;
    v.renderer.setLook(look);
    v.force = true;
}

pub fn toggleStats(v: *Viewer) void {
    v.detailed_stats = !v.detailed_stats;
    v.next_status_ns = 0;
}

pub fn statusChanged(v: *Viewer) void {
    v.next_status_ns = 0;
}

fn statsShown(v: *const Viewer) bool {
    return v.detailed_stats;
}

pub fn learnCellPx(v: *Viewer, px: caps.CellPx) bool {
    if (v.cell_px_known and std.meta.eql(v.cell_px, px)) return false;
    v.cell_px = px;
    v.cell_px_known = true;
    return true;
}

pub fn resize(v: *Viewer, ws: ?caps.WinSize, stats: *Stats) !void {
    v.buf.clearRetainingCapacity();
    const w = &v.buf.writer;
    try v.renderer.clear(w);
    try w.writeAll("\x1b[0m\x1b[2J");
    if (ws) |s| {
        v.setWindow(s);
        if (s.cellPxFrom(if (v.cell_px_known) v.cell_px else null)) |px| {
            v.cell_px = px;
            v.cell_px_known = true;
        }
        log.debug("resized to {d}x{d} cells, cell {d}x{d} px", .{ s.cols, s.rows, v.cell_px.w, v.cell_px.h });
    }
    v.renderer.resize(v.cell_px, v.cell_px_known);
    v.drawn = null;
    v.image = null;
    v.status_stale = true;
    v.next_status_ns = 0;
    v.force = true;
    try v.flush(stats);
}

fn place(v: *Viewer, src: Source, image: Rect) Layers {
    const view = src.view;
    var l: Layers = .{};
    if (view.menu != null) {
        const m = v.menuLines(view, src);
        if (boxes.layoutOver(m.lines, .bottom, image, v.rect)) |r| l.menu = .init(r, m.lines, m.faint);
    }
    if (view.box) |b| {
        if (boxes.layoutOver(b.lines, .center, image, v.rect)) |r| l.box = .init(r, b.lines, .empty) else l.overflow = b.lines;
    }
    if (view.palette) |p| if (v.status_row) |row| {
        if (p.place(.{ .cols = v.window_cols, .rows = row - 1 })) |r| l.palette = .{ .rect = r, .version = p.version };
    };
    return l;
}

pub fn update(v: *Viewer, src: Source, stats: *Stats, now: i96) !void {
    const new_frame = src.seq != v.presented_seq;
    const dim_wanted = src.view.mode == .tui and !src.view.watching;
    const dim_changed = if (v.dimmed) |d| d != dim_wanted else false;
    const image = v.renderer.fitted(src.frame, v.rect, src.aspect);
    const image_moved = if (v.image) |i| !std.meta.eql(i, image) else true;
    var present = new_frame or v.force or dim_changed or image_moved;
    const want = v.place(src, image);
    const layers_changed = image_moved or (if (v.drawn) |d| !d.eql(want) else true);
    const status_due = v.status_row != null and (layers_changed or v.status_stale or now >= v.next_status_ns);
    if (!present and !layers_changed and !status_due) return;

    v.buf.clearRetainingCapacity();
    const w = &v.buf.writer;
    var want_buf: [Layers.max]Rect = undefined;
    const want_rects = want.rects(&want_buf);
    if (layers_changed) if (v.drawn) |d| {
        var old_buf: [Layers.max]Rect = undefined;
        const old_rects = d.rects(&old_buf);
        if (!rectsEql(old_rects, want_rects)) {
            const kitty = v.renderer.backend() == .kitty;
            for (old_rects) |r| if (kitty or !within(r, image)) try sgr.clearRect(w, r);
            if (!kitty) present = true;
        }
    };

    const t0 = v.clock.now();
    if (present) {
        const frame = if (dim_wanted) try v.dimmedFrame(src.frame) else src.frame;
        switch (try v.renderer.present(w, frame, v.rect, .{ .aspect = src.aspect, .occlude = want_rects })) {
            .skipped => {
                v.retry_at = now + skipped_retry_ns;
                v.force = true;
            },
            .drawn => {
                v.retry_at = null;
                v.dimmed = dim_wanted;
                v.image = image;
                if (!image.isEmpty()) {
                    const t1 = v.clock.now();
                    stats.encoded(t1, @intCast(@max(t1 - t0, 0)));
                    stats.presented(now);
                }
                v.presented_seq = src.seq;
                v.force = false;
            },
        }
    }
    if (layers_changed) {
        if (want.menu) |m| try boxes.drawDimmed(w, m.rect, m.lines, v.basic_color, m.faint);
        if (want.box) |b| try boxes.draw(w, b.rect, b.lines, v.basic_color);
        if (want.palette) |p| try src.view.palette.?.draw(w, p.rect, v.basic_color);
        if (want.menu != null or want.box != null)
            log.debug("layers: menu {any}, box {any}", .{ want.menu != null, want.box != null });
    }
    v.drawn = want;
    if (status_due) {
        if (src.view.palette != null and want.palette == null) {
            try src.view.palette.?.drawOnRow(w, v.status_row.?, v.window_cols, v.basic_color);
            v.status_stale = true;
            v.next_status_ns = now + status_period_ns;
        } else try v.drawStatus(w, src, want.overflow, now);
    }
    try v.flush(stats);
}

pub fn backdrop(v: *Viewer, frame: Renderer.Frame, aspect: ?f32, panel: Rect, ws: ?caps.WinSize, stats: *Stats) !void {
    try v.resize(ws, stats);
    if (frame.isEmpty()) return;
    v.buf.clearRetainingCapacity();
    const f = try v.dimmedFrame(frame);
    if (v.renderer.placed(frame, v.rect, aspect)) |p| darkenUnder(v.dim_buf.items, p, panel);
    const presented = try v.renderer.present(&v.buf.writer, f, v.rect, .{ .aspect = aspect, .occlude = &.{panel} });
    std.debug.assert(presented == .drawn);
    v.dimmed = true;
    try v.flush(stats);
}

fn within(r: Rect, outer: Rect) bool {
    return r.col >= outer.col and r.col + r.cols <= outer.col + outer.cols and
        r.row >= outer.row and r.row + r.rows <= outer.row + outer.rows;
}

fn darkenUnder(rgb: []u8, p: Renderer.Placed, panel: Rect) void {
    const image = p.box;
    const c0 = @max(panel.col, image.col);
    const c1 = @min(panel.col + panel.cols, image.col + image.cols);
    const r0 = @max(panel.row, image.row);
    const r1 = @min(panel.row + panel.rows, image.row + image.rows);
    if (c0 >= c1 or r0 >= r1) return;
    const x0, const x1 = p.x.under(image.cols, c0 - image.col, c1 - image.col);
    const y0, const y1 = p.y.under(image.rows, r0 - image.row, r1 - image.row);
    if (x0 >= x1 or y0 >= y1) return;
    const width: usize = p.x.src;
    for (y0..y1) |y| {
        for (rgb[(y * width + x0) * 3 .. (y * width + x1) * 3]) |*b| b.* = @intCast((@as(u16, b.*) * panel_dim_level) >> 8);
    }
}

fn dimmedFrame(v: *Viewer, f: Renderer.Frame) !Renderer.Frame {
    try v.dim_buf.resize(v.gpa, f.rgb.len);
    dim(v.dim_buf.items, f.rgb);
    return .{ .width = f.width, .height = f.height, .rgb = v.dim_buf.items };
}

fn dim(dst: []u8, src: []const u8) void {
    for (dst, src) |*d, x| d.* = @intCast((@as(u16, x) * dim_level) >> 8);
}

fn drawStatus(v: *Viewer, w: *std.Io.Writer, src: Source, overflow: []const []const u8, now: i96) !void {
    const row = v.status_row.?;
    v.next_status_ns = now + status_period_ns;
    var tmp: [statusline.max_len]u8 = undefined;
    const row_text = statusline.format(&tmp, .{
        .mode = if (src.view.watching) .watching else .fromMode(src.view.mode),
        .flag = src.view.flag,
        .leader = src.view.leader,
        .message = if (overflow.len > 0) overflow else if (src.view.notice) |*n| @as(*const [1][]const u8, n) else &.{},
        .game = src.game,
        .detailed = v.detailed_stats,
        .stats = src.status,
        .held_pause = src.view.held_pause,
        .audio = switch (src.audio) {
            .none => .none,
            .unavailable => .unavailable,
            .on => |a| .{ .on = a },
        },
        .clients = src.clients,
        .panel_elsewhere = src.panel_elsewhere,
        .saving = src.saving,
        .icons = v.icons,
    }, v.status_layout, v.window_cols);
    const line = row_text.text;
    if (!v.status_stale and std.mem.eql(u8, line, v.status_buf[0..v.status_len])) return;
    @memcpy(v.status_buf[0..line.len], line);
    v.status_len = line.len;
    v.status_stale = false;
    try statusline.draw(w, row, row_text, v.basic_color);
}

fn rectsEql(a: []const Rect, b: []const Rect) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.meta.eql(x, y)) return false;
    return true;
}

fn flush(v: *Viewer, stats: *Stats) !void {
    const bytes = v.buf.written();
    if (bytes.len == 0) return;
    const t0 = v.clock.now();
    try v.output.write(bytes);
    const t1 = v.clock.now();
    stats.wrote(t1, bytes.len, @intCast(@max(t1 - t0, 0)));
}

const testing = std.testing;
const ms = std.time.ns_per_ms;

const TestScreen = @import("../testing/TestScreen.zig");
const Palette = @import("../client/Palette.zig");

const Harness = struct {
    out: std.ArrayList(u8) = .empty,
    snap: std.ArrayList(u8) = .empty,
    screen: TestScreen = .init(80, 24),
    cols: u32 = 40,
    t: i96 = 0,
    tick: i96 = 0,
    stats: Stats = .init(0),

    fn write(ctx: ?*anyopaque, bytes: []const u8) error{WriteFailed}!void {
        const h: *Harness = @ptrCast(@alignCast(ctx.?));
        h.out.appendSlice(testing.allocator, bytes) catch return error.WriteFailed;
        h.screen.feed(bytes) catch return error.WriteFailed;
    }

    fn read(ctx: ?*anyopaque) i96 {
        const h: *Harness = @ptrCast(@alignCast(ctx.?));
        defer h.t += h.tick;
        return h.t;
    }

    fn viewer(h: *Harness, detailed: bool) !Viewer {
        return h.viewerSized(detailed, 40, 12);
    }

    fn viewerSized(h: *Harness, detailed: bool, cols: u16, rows: u16) !Viewer {
        return h.viewerWith(.ascii, detailed, cols, rows);
    }

    fn viewerOn(h: *Harness, backend: caps.Backend, cols: u16, rows: u16) !Viewer {
        return h.viewerWith(backend, false, cols, rows);
    }

    fn viewerWith(h: *Harness, backend: caps.Backend, detailed: bool, cols: u16, rows: u16) !Viewer {
        h.cols = cols;
        return .init(testing.allocator, testing.io, .{
            .backend = backend,
            .transports = .init(&.{.zlib}),
            .ascii_color = .truecolor,
            .cell_px = .{ .w = 10, .h = 20 },
        }, .{ .custom = .{ .ctx = h, .nowFn = read } }, .{ .ctx = h, .writeFn = write }, .{
            .detailed_stats = detailed,
            .window = .{ .cols = cols, .rows = rows, .px_w = 0, .px_h = 0 },
        });
    }

    fn take(h: *Harness) []u8 {
        h.snap.clearRetainingCapacity();
        h.snap.appendSlice(testing.allocator, h.out.items) catch @panic("OOM");
        h.out.clearRetainingCapacity();
        return h.snap.items;
    }

    fn row(h: *const Harness, buf: []u8, r: u32) []const u8 {
        return h.screen.span(buf, r, 1, h.cols);
    }

    fn deinit(h: *Harness) void {
        h.out.deinit(testing.allocator);
        h.snap.deinit(testing.allocator);
    }
};

const test_rgb: [8 * 6 * 3]u8 = @splat(128);
const test_rgb2: [8 * 6 * 3]u8 = @splat(30);

const game_view: Modes.View = .{ .mode = .game, .menu = null, .box = null };
const menu_view: Modes.View = .{ .mode = .tui, .menu = &Modes.menu_items, .box = null };
const tui_view: Modes.View = .{ .mode = .tui, .menu = null, .box = null };
const quit_box: Modes.Box = .{ .lines = &common.quit_prompt_text, .modal = true };

fn testSource(seq: u64) Source {
    return viewSource(seq, game_view);
}

fn viewSource(seq: u64, view: Modes.View) Source {
    return .{
        .frame = .{ .width = 8, .height = 6, .rgb = if (seq >= 2) &test_rgb2 else &test_rgb },
        .seq = seq,
        .aspect = null,
        .status = .{ .rates = .{ .emulated_fps = 60, .presented_fps = 60 }, .speed = .normal, .paused = false, .rebases = 0 },
        .view = view,
        .game = "Test · core 1",
    };
}

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.find(u8, hay, needle) != null;
}

test "the first update presents; an unchanged frame is not re-sent" {
    var h: Harness = .{};
    defer h.deinit();
    var v = try h.viewer(false);
    defer v.deinit(&h.stats);
    try v.update(testSource(1), &h.stats, 0);
    try testing.expect(h.take().len > 0);
    try testing.expectEqual(1, h.stats.totals.presented);
    try v.update(testSource(1), &h.stats, 100 * ms);
    try testing.expectEqual(0, h.take().len);
    try testing.expectEqual(@as(?i96, 100 * ms), v.nextDeadline(2, 100 * ms));
    try v.update(testSource(2), &h.stats, 100 * ms);
    try testing.expectEqual(2, h.stats.totals.presented);
    try testing.expect(h.stats.totals.bytes > 0);
}

test "darkenUnder darkens only the pixels under the panel" {
    var rgb: [4 * 2 * 3]u8 = @splat(200);
    const plain: Renderer.Placed = .{ .box = .{ .col = 1, .row = 1, .cols = 4, .rows = 2 }, .x = .{ .src = 4, .size = 4 }, .y = .{ .src = 2, .size = 2 } };
    darkenUnder(&rgb, plain, .{ .col = 2, .row = 1, .cols = 2, .rows = 1 });
    const d: u8 = (200 * panel_dim_level) >> 8;
    for (0..4) |x| {
        const want: u8 = if (x == 1 or x == 2) d else 200;
        try testing.expectEqual(want, rgb[x * 3]);
        try testing.expectEqual(@as(u8, 200), rgb[(4 + x) * 3]);
    }
    var rgb2: [4 * 2 * 3]u8 = @splat(200);
    darkenUnder(&rgb2, plain, .{ .col = 9, .row = 9, .cols = 2, .rows = 2 });
    try testing.expectEqualSlices(u8, &@as([24]u8, @splat(200)), &rgb2);

    const padded: Renderer.Placed = .{ .box = plain.box, .x = .{ .src = 4, .size = 8, .before = 6, .after = 2 }, .y = .{ .src = 2, .size = 2 } };
    darkenUnder(&rgb2, padded, .{ .col = 1, .row = 1, .cols = 1, .rows = 2 });
    try testing.expectEqualSlices(u8, &@as([24]u8, @splat(200)), &rgb2);
    darkenUnder(&rgb2, padded, .{ .col = 1, .row = 1, .cols = 2, .rows = 1 });
    for (0..4) |x| try testing.expectEqual(if (x == 0) d else 200, rgb2[x * 3]);
}

test "the backdrop presents the dimmed frame and leaves the panel's cells alone" {
    var h: Harness = .{};
    defer h.deinit();
    var v = try h.viewer(false);
    defer v.deinit(&h.stats);
    const panel: Rect = .{ .col = 10, .row = 3, .cols = 20, .rows = 5 };
    const white: [test_rgb.len]u8 = @splat(255);
    const frame: Renderer.Frame = .{ .width = 8, .height = 6, .rgb = &white };
    try v.backdrop(frame, null, panel, null, &h.stats);
    try testing.expect(h.take().len > 0);
    try testing.expectEqual(@as(?bool, true), v.dimmed);
    const image = v.renderer.fitted(frame, v.rect, null);
    try testing.expect(h.screen.at(image.row, image.col).cp != ' ');
    try testing.expectEqual(@as(u21, ' '), h.screen.at(panel.row + 1, panel.col + 1).cp);
}

test "dim scales every channel to about 40 %" {
    var out: [5]u8 = undefined;
    dim(&out, &.{ 0, 1, 128, 200, 255 });
    try testing.expectEqualSlices(u8, &.{ 0, 0, 51, 79, 101 }, &out);
    dim(out[0..0], &.{});
}

test "TUI mode dims the picture, game mode restores it; a switch redraws a paused frame" {
    var h: Harness = .{};
    defer h.deinit();
    var v = try h.viewer(false);
    defer v.deinit(&h.stats);
    try v.update(testSource(1), &h.stats, 0);
    _ = h.take();
    try testing.expectEqual(@as(?bool, false), v.dimmed);
    const bright = h.screen.at(5, 20);
    try v.update(viewSource(1, tui_view), &h.stats, 1 * ms);
    try testing.expect(h.take().len > 0);
    try testing.expectEqual(2, h.stats.totals.presented);
    try testing.expectEqual(@as(?bool, true), v.dimmed);
    const dimmed = h.screen.at(5, 20);
    try testing.expect(!std.meta.eql(bright, dimmed));
    try v.update(viewSource(1, tui_view), &h.stats, 2 * ms);
    try testing.expectEqual(2, h.stats.totals.presented);
    try v.update(testSource(1), &h.stats, 3 * ms);
    try testing.expectEqual(3, h.stats.totals.presented);
    try testing.expectEqual(@as(?bool, false), v.dimmed);
    try testing.expect(std.meta.eql(bright, h.screen.at(5, 20)));
}

test "watching: the picture isn't dimmed, and the status line says so" {
    var h: Harness = .{};
    defer h.deinit();
    var v = try h.viewer(false);
    defer v.deinit(&h.stats);
    try v.update(viewSource(1, .{ .mode = .tui, .watching = true, .menu = null, .box = null }), &h.stats, 0);
    _ = h.take();
    try testing.expectEqual(@as(?bool, false), v.dimmed);
    var buf: [512]u8 = undefined;
    try testing.expect(std.mem.startsWith(u8, h.row(&buf, 12), " watching  Space: menu"));
}

test "the bottom row is the status line's" {
    var h: Harness = .{};
    defer h.deinit();
    var v = try h.viewerSized(false, 70, 12);
    defer v.deinit(&h.stats);
    try v.update(testSource(1), &h.stats, 0);
    try testing.expectEqual(Rect{ .col = 1, .row = 1, .cols = 70, .rows = 11 }, v.rect);
    const image = v.renderer.fitted(testSource(1).frame, v.rect, null);
    try testing.expect(image.row + image.rows - 1 <= 11);
    var buf: [512]u8 = undefined;
    const status = h.row(&buf, 12);
    try testing.expect(std.mem.startsWith(u8, status, " GAME "));
    try testing.expect(contains(status, "Test · core 1"));
    try testing.expect(std.mem.endsWith(u8, status, "  vol 100%  60.0 fps · 1× "));
    try testing.expect(h.screen.at(12, 1).bg and h.screen.at(12, 70).bg);
    for (1..12) |r| try testing.expect(!contains(h.row(&buf, @intCast(r)), "GAME"));
}

test "game input disabled: the flag is drawn white on red, the rest as usual" {
    var h: Harness = .{};
    defer h.deinit();
    var v = try h.viewer(false);
    defer v.deinit(&h.stats);
    try v.update(viewSource(1, .{ .mode = .tui, .flag = .game_disabled, .menu = null, .box = null }), &h.stats, 0);
    const out = h.take();
    const style = comptime boxes.style(false);
    try testing.expect(contains(out, style ++ " TUI  " ++ sgr.reset ++ sgr.alert_style ++ "GAME MODE DISABLED" ++ sgr.reset ++ style ++ "  Space: menu"));
    var buf: [512]u8 = undefined;
    try testing.expect(std.mem.startsWith(u8, h.row(&buf, 12), " TUI  GAME MODE DISABLED  Space: menu"));
}

test "the status line is rewritten only when its text changes" {
    var h: Harness = .{};
    defer h.deinit();
    var v = try h.viewer(false);
    defer v.deinit(&h.stats);
    try v.update(testSource(1), &h.stats, 0);
    _ = h.take();
    try testing.expectEqual(@as(?i96, status_period_ns), v.nextDeadline(1, 1));

    try v.update(testSource(1), &h.stats, status_period_ns);
    try testing.expectEqual(0, h.take().len);

    var src = testSource(1);
    src.status.rates.emulated_fps = 59;
    try v.update(src, &h.stats, status_period_ns + 1);
    try testing.expectEqual(0, h.take().len);
    try v.update(src, &h.stats, 2 * status_period_ns);
    try testing.expect(contains(h.take(), "59.0 fps"));
    try testing.expectEqual(1, h.stats.totals.presented);

    src.status.paused = true;
    v.statusChanged();
    try v.update(src, &h.stats, 2 * status_period_ns + 1);
    try testing.expect(contains(h.take(), "paused"));

    src.view.held_pause = true;
    v.statusChanged();
    try v.update(src, &h.stats, 2 * status_period_ns + 2);
    try testing.expect(contains(h.take(), "paused (p)"));
}

test "detailed stats toggle in the status line" {
    var h: Harness = .{};
    defer h.deinit();
    var v = try h.viewerSized(true, 70, 12);
    defer v.deinit(&h.stats);
    try v.update(testSource(1), &h.stats, 0);
    var buf: [512]u8 = undefined;
    try testing.expect(contains(h.row(&buf, 12), "pres 60.0"));
    try testing.expect(!contains(h.row(&buf, 12), "Test · core 1"));
    v.toggleStats();
    try testing.expect(!v.statsShown());
    try v.update(testSource(1), &h.stats, 1);
    try testing.expect(contains(h.row(&buf, 12), "Test · core 1"));
    try testing.expectEqual(1, h.stats.totals.presented);
}

const menu_rows = 17;

test "the menu is drawn, then closed with its cells repainted" {
    var ref: Harness = .{};
    defer ref.deinit();
    var rv = try ref.viewerSized(false, 40, menu_rows);
    defer rv.deinit(&ref.stats);
    try rv.update(viewSource(1, tui_view), &ref.stats, 0);

    var h: Harness = .{};
    defer h.deinit();
    var v = try h.viewerSized(false, 40, menu_rows);
    defer v.deinit(&h.stats);
    try v.update(viewSource(1, tui_view), &h.stats, 0);
    try v.update(viewSource(1, menu_view), &h.stats, 1);
    const m = v.drawn.?.menu.?.rect;
    const image = v.renderer.fitted(testSource(1).frame, v.rect, null);
    try testing.expectEqual(image.row + image.rows, m.row + m.rows);
    try testing.expectEqual('┌', h.screen.at(m.row, m.col).cp);
    var buf: [512]u8 = undefined;
    try testing.expect(contains(h.row(&buf, m.row + 1), "p  pause / resume"));
    try testing.expect(contains(h.row(&buf, m.row + 3), "f  framerate"));
    try testing.expect(contains(h.row(&buf, m.row + 7), "c  controls"));
    try testing.expect(contains(h.row(&buf, m.row + 8), "s  save state"));
    try testing.expect(contains(h.row(&buf, m.row + 9), "l  load state"));
    try testing.expect(contains(h.row(&buf, m.row + 10), ":  command"));
    try testing.expect(contains(h.row(&buf, m.row + 12), "r  reset"));
    try testing.expect(contains(h.row(&buf, m.row + 13), "q  quit"));

    try v.update(viewSource(1, tui_view), &h.stats, 2);
    try testing.expectEqual(null, v.drawn.?.menu);
    try TestScreen.expectSame(&ref.screen, &h.screen, 40, menu_rows);
}

test "the menu draws the items the view gives: no way back to the game when disabled" {
    var h: Harness = .{};
    defer h.deinit();
    var v = try h.viewerSized(false, 40, menu_rows);
    defer v.deinit(&h.stats);
    var disabled = menu_view;
    disabled.menu = &Modes.menu_items_disabled;
    try v.update(viewSource(1, disabled), &h.stats, 0);
    const m = v.drawn.?.menu.?;
    try testing.expectEqual(Modes.menu_items_disabled.len, m.lines.len);
    var buf: [512]u8 = undefined;
    var r = m.rect.row + 1;
    while (r < m.rect.row + m.rect.rows - 1) : (r += 1)
        try testing.expect(!contains(h.row(&buf, r), "back to game"));
    try testing.expect(contains(h.row(&buf, m.rect.row + 11), "r  reset"));
    try testing.expect(contains(h.row(&buf, m.rect.row + 12), "q  quit"));
}

test "the framerate and sync menus have their title as header" {
    var h: Harness = .{};
    defer h.deinit();
    var v = try h.viewer(false);
    defer v.deinit(&h.stats);
    try v.update(viewSource(1, .{ .mode = .game, .menu = &Modes.sync_items, .menu_title = "sync every instance", .box = null }), &h.stats, 0);
    const m = v.drawn.?.menu.?;
    try testing.expectEqual(Modes.sync_items.len + 1, m.lines.len);
    var buf: [512]u8 = undefined;
    try testing.expect(contains(h.row(&buf, m.rect.row + 1), "sync every instance"));
    try testing.expect(contains(h.row(&buf, m.rect.row + 2), "+  faster"));
}

test "the audio menu: its header, redrawn when the volume changes; the reason with no audio" {
    var h: Harness = .{};
    defer h.deinit();
    var v = try h.viewer(false);
    defer v.deinit(&h.stats);
    const audio_view: Modes.View = .{ .mode = .tui, .menu = &Modes.audio_items, .audio_menu = true, .box = null };
    var src = viewSource(1, audio_view);
    try v.update(src, &h.stats, 0);
    const m = v.drawn.?.menu.?;
    try testing.expectEqual(Modes.audio_items.len + 1, m.lines.len);
    var buf: [512]u8 = undefined;
    try testing.expect(contains(h.row(&buf, m.rect.row + 1), "volume 100 %"));
    try testing.expect(contains(h.row(&buf, m.rect.row + 2), "m  mute / unmute"));
    try testing.expect(contains(h.row(&buf, m.rect.row + 4), "j  volume down (or ↓)"));

    _ = h.take();
    try v.update(src, &h.stats, 1);
    try testing.expectEqual(0, h.take().len);

    src.audio = .{ .on = .{ .volume = 80, .muted = true } };
    try v.update(src, &h.stats, 2);
    try testing.expect(contains(h.row(&buf, v.drawn.?.menu.?.rect.row + 1), "volume 80 % · muted"));
    try testing.expect(contains(h.row(&buf, 12), "mute 80%"));

    src.audio = .{ .none = "no audio device" };
    try v.update(src, &h.stats, 3);
    try testing.expect(contains(h.row(&buf, v.drawn.?.menu.?.rect.row + 1), "no audio: no audio device"));
    try testing.expect(contains(h.row(&buf, 12), "no audio"));

    src.audio = .unavailable;
    try v.update(src, &h.stats, 4);
    try testing.expect(contains(h.row(&buf, v.drawn.?.menu.?.rect.row + 1), "audio stream unavailable"));
    try testing.expect(contains(h.row(&buf, 12), "audio unavailable"));

    try v.update(viewSource(1, menu_view), &h.stats, 5);
    try testing.expectEqual(Modes.menu_items.len, v.drawn.?.menu.?.lines.len);
}

const video_view: Modes.View = .{ .mode = .game, .menu = &Modes.video_items, .video_menu = true, .box = null };

fn expectVideo(v: *const Viewer, want: []const []const u8, faint: []const u8) !void {
    const m = v.drawn.?.menu.?;
    try testing.expectEqual(Modes.video_items.len + 1, m.lines.len);
    for (want) |line| {
        for (m.lines) |l| {
            if (std.mem.eql(u8, l, line)) break;
        } else {
            for (m.lines) |l| std.debug.print("{s}\n", .{l});
            std.debug.print("no line: {s}\n", .{line});
            return error.TestExpectedLine;
        }
    }
    try testing.expect(!m.faint.isSet(0));
    for (Modes.video_items, 1..) |item, i| {
        errdefer std.debug.print("key {c}\n", .{item.key});
        try testing.expectEqual(std.mem.findScalar(u8, faint, item.key) != null, m.faint.isSet(i));
    }
}

test "the video menu: marks the choice, says what is on screen instead, and draws scales that don't fit faint" {
    var h: Harness = .{};
    defer h.deinit();
    var v = try h.viewerOn(.kitty, 60, 24);
    defer v.deinit(&h.stats);
    const rgb: [80 * 120 * 3]u8 = @splat(90);
    var src = viewSource(1, video_view);
    src.frame = .{ .width = 80, .height = 120, .rgb = &rgb };
    src.status.paused = true;

    try v.update(src, &h.stats, 0);
    try expectVideo(&v, &.{ "video", "f • fill the window", "a   auto integer", "3   3x", "s • sharp", "n   nearest" }, "456789");
    const filled = v.image.?;
    _ = h.take();
    try v.update(src, &h.stats, 1);
    try testing.expectEqual(0, h.take().len);

    const Step = struct { look: scale.Look, want: []const []const u8 };
    for ([_]Step{
        .{ .look = .{ .scale = .auto }, .want = &.{ "f   fill the window", "a • auto integer (3x)", "3   3x" } },
        .{ .look = .{ .scale = .{ .times = 2 } }, .want = &.{ "a   auto integer", "2 • 2x" } },
        .{ .look = .{ .scale = .{ .times = 5 }, .filter = .nearest }, .want = &.{ "5 • 5x (3x)", "3   3x", "s   sharp", "n • nearest (sharp)" } },
        .{ .look = .{ .scale = .{ .times = 2 }, .filter = .nearest }, .want = &.{ "2 • 2x", "n • nearest" } },
        .{ .look = .{ .scale = .{ .times = 1 }, .filter = .smooth }, .want = &.{ "1 • 1x", "m • smooth" } },
    }, 2..) |s, i| {
        errdefer std.debug.print("step {d}\n", .{i});
        v.setLook(s.look);
        try testing.expectEqual(@as(?i96, @intCast(i)), v.nextDeadline(1, @intCast(i)));
        try v.update(src, &h.stats, @intCast(i));
        try testing.expect(contains(h.take(), "a=T,"));
        try expectVideo(&v, s.want, "456789");
        try testing.expect(v.image.?.rows <= filled.rows);
    }

    v.setLook(.{ .scale = .{ .times = 5 }, .filter = .nearest });
    try v.resize(.{ .cols = 60, .rows = 6, .px_w = 0, .px_h = 0 }, &h.stats);
    try v.update(src, &h.stats, 10);
    try expectVideo(&v, &.{ "5 • 5x (fill)", "n • nearest (sharp)" }, "a123456789");
    try testing.expectFmt("scale 5x, shown as fill: the window is too small for 1x", "{f}", .{v.told(.scale, src.frame, src.aspect)});
}

test "the video menu says why nothing applies, and still marks the choice" {
    const all_faint = "fa123456789snm";
    for ([_]struct { caps.Backend, []const u8 }{
        .{ .ascii, "no effect: ASCII graphics" },
        .{ .halfblock, "no effect: half-block graphics" },
        .{ .kitty, "no effect: the terminal reports no cell size" },
    }) |c| {
        errdefer std.debug.print("{t}\n", .{c[0]});
        var h: Harness = .{};
        defer h.deinit();
        var v = try h.viewerOn(c[0], 60, 24);
        defer v.deinit(&h.stats);
        if (c[0] == .kitty) {
            v.cell_px_known = false;
            v.renderer.resize(v.cell_px, false);
        }
        v.setLook(.{ .scale = .{ .times = 2 } });
        try v.update(viewSource(1, video_view), &h.stats, 0);
        const marked: []const []const u8 = if (c[0] == .kitty) &.{ c[1], "2 • 2x (fill)", "s • sharp (smooth)" } else &.{ c[1], "2 • 2x", "s • sharp" };
        try expectVideo(&v, marked, all_faint);
        var buf: [128]u8 = undefined;
        for ([_]struct { scale.Part, []const u8 }{ .{ .scale, "scale 2x" }, .{ .filter, "filter sharp" } }) |t|
            try testing.expectFmt(try std.mem.print(&buf, "{s}; {s}", .{ t[1], c[1] }), "{f}", .{v.told(t[0], viewSource(1, video_view).frame, null)});
    }
}

test "a centered box over the menu; new frames keep clear of both" {
    var ref: Harness = .{};
    defer ref.deinit();
    var rv = try ref.viewerSized(false, 40, menu_rows);
    defer rv.deinit(&ref.stats);
    try rv.update(viewSource(2, tui_view), &ref.stats, 0);

    var h: Harness = .{};
    defer h.deinit();
    var v = try h.viewerSized(false, 40, menu_rows);
    defer v.deinit(&h.stats);
    var both = menu_view;
    both.box = quit_box;
    try v.update(viewSource(1, both), &h.stats, 0);
    const m = v.drawn.?.menu.?.rect;
    const b = v.drawn.?.box.?.rect;
    var buf: [512]u8 = undefined;
    try testing.expect(contains(h.row(&buf, b.row + 1), "│ Quit? Enter or q to confirm │"));

    try v.update(viewSource(2, both), &h.stats, 17 * ms);
    try testing.expectEqual(2, h.stats.totals.presented);
    try testing.expectEqual('┌', h.screen.at(m.row, m.col).cp);
    try testing.expectEqual('┐', h.screen.at(b.row, b.col + b.cols - 1).cp);
    try testing.expect(contains(h.row(&buf, b.row + 1), "Quit?"));
    try testing.expect(contains(h.row(&buf, m.row + m.rows - 2), "q  quit"));

    try v.update(viewSource(2, menu_view), &h.stats, 18 * ms);
    for (m.row..m.row + m.rows) |r| try testing.expect(h.screen.at(@intCast(r), m.col).bg);
    try testing.expect(contains(h.row(&buf, m.row + 1), "p  pause / resume"));
    try testing.expect(contains(h.row(&buf, m.row + 7), "c  controls"));

    try v.update(viewSource(2, tui_view), &h.stats, 19 * ms);
    try TestScreen.expectSame(&ref.screen, &h.screen, 40, menu_rows);
}

test "a skipped frame leaves the picture alone and is retried, also while paused; the newest one follows" {
    if (comptime !@import("../render/kitty.zig").posix) return error.SkipZigTest;
    const kitty_objects = @import("../term/kitty_objects.zig");
    var h: Harness = .{};
    defer h.deinit();
    var v = try h.viewerOn(.kitty, 40, 12);
    defer v.deinit(&h.stats);
    v.renderer.setLook(.{ .filter = .smooth });
    const k = &v.renderer.impl.kitty;
    k.transports = .init(&.{ .shm, .zlib });
    k.max_unread = 8 * 6 * 4;
    var name: [64]u8 = undefined;
    const first = try std.mem.printSentinel(&name, "/{s}-{d}-{d}-0", .{ k.prefix, k.pid, k.pair }, 0);

    var src = testSource(1);
    src.status.paused = true;
    try v.update(src, &h.stats, 0);
    try testing.expect(contains(h.take(), "a=T,"));
    src.seq = 2;
    try v.update(src, &h.stats, 1);
    try testing.expectEqual(0, h.take().len);
    try testing.expectEqual(1, h.stats.totals.presented);
    try testing.expectEqual(1 + skipped_retry_ns, v.nextDeadline(2, 1));

    src.seq = 3;
    try v.update(src, &h.stats, 1 + skipped_retry_ns);
    try testing.expectEqual(0, h.take().len);
    try testing.expectEqual(1 + 2 * skipped_retry_ns, v.nextDeadline(3, 1 + skipped_retry_ns));

    kitty_objects.unlink(.shm, first);
    try v.update(src, &h.stats, 1 + 2 * skipped_retry_ns);
    try testing.expect(contains(h.take(), "a=T,"));
    try testing.expectEqual(2, h.stats.totals.presented);
    try testing.expectEqual(3, v.presented_seq);
    try testing.expectEqual(status_period_ns, v.nextDeadline(3, 1 + 2 * skipped_retry_ns));
}

test "a resize that reports pixels makes the cell size known, and leftover pixels don't change it" {
    var h: Harness = .{};
    defer h.deinit();
    var v = try h.viewerOn(.kitty, 40, 12);
    defer v.deinit(&h.stats);
    v.cell_px_known = false;
    v.renderer.resize(v.cell_px, false);
    const small = v.renderer.impl.kitty.plan(testSource(1).frame, v.rect, null).?;
    try testing.expect(small.limits.contains(.assumed_cell));
    try v.resize(.{ .cols = 40, .rows = 12, .px_w = 0, .px_h = 0 }, &h.stats);
    try testing.expect(!v.cell_px_known);
    try v.resize(.{ .cols = 100, .rows = 40, .px_w = 1400, .px_h = 1280 }, &h.stats);
    try testing.expect(v.cell_px_known);
    try testing.expectEqual(caps.CellPx{ .w = 14, .h = 32 }, v.cell_px);
    try testing.expect(!v.renderer.impl.kitty.plan(testSource(1).frame, v.rect, null).?.limits.contains(.assumed_cell));
    try v.resize(.{ .cols = 38, .rows = 6, .px_w = 542, .px_h = 200 }, &h.stats);
    try testing.expectEqual(caps.CellPx{ .w = 14, .h = 32 }, v.cell_px);
}

test "a cell size learned later applies at the next resize; the one already known changes nothing" {
    var h: Harness = .{};
    defer h.deinit();
    var v = try h.viewerOn(.kitty, 100, 40);
    defer v.deinit(&h.stats);
    const no_px: caps.WinSize = .{ .cols = 100, .rows = 40, .px_w = 0, .px_h = 0 };
    v.cell_px_known = false;
    v.setLook(.{ .filter = .nearest, .scale = .{ .times = 2 } });
    for ([_]caps.CellPx{ .{ .w = 14, .h = 32 }, .{ .w = 20, .h = 46 } }) |px| {
        try testing.expect(v.learnCellPx(px));
        try testing.expect(!v.learnCellPx(px));
        try v.resize(no_px, &h.stats);
        try testing.expectEqual(px, v.cell_px);
        const frame = testSource(1).frame;
        const p = v.renderer.impl.kitty.plan(frame, v.rect, null).?;
        try testing.expectEqual(2, p.times.?);
        try testing.expectEqual(2 * frame.height, p.y.size);
        try testing.expectEqual(0, p.y.total() % px.h);
    }
}

test "resize re-centers and redraws an open box" {
    var h: Harness = .{};
    defer h.deinit();
    var v = try h.viewer(false);
    defer v.deinit(&h.stats);
    var view = game_view;
    view.box = .{ .lines = &common.ctrl_c_text, .modal = false };
    try v.update(viewSource(1, view), &h.stats, 0);

    try v.resize(.{ .cols = 70, .rows = 21, .px_w = 700, .px_h = 420 }, &h.stats);
    h.cols = 70;
    try v.update(viewSource(1, view), &h.stats, 1);
    const image = v.renderer.fitted(testSource(1).frame, v.rect, null);
    const want = boxes.layoutOver(&common.ctrl_c_text, .center, image, v.rect).?;
    try testing.expectEqual(want, v.drawn.?.box.?.rect);
    try testing.expectEqual('┌', h.screen.at(want.row, want.col).cp);
    var buf: [512]u8 = undefined;
    const text_row = h.row(&buf, want.row + 1);
    if (!contains(text_row, "Press Ctrl-C again to quit")) {
        std.debug.print("box {any}\nrow: {s}\n", .{ want, text_row });
        return error.TestUnexpectedResult;
    }
    try testing.expect(std.mem.startsWith(u8, h.row(&buf, 21), " GAME "));
}

test "a window too small for a box puts its text on the status line" {
    var h: Harness = .{};
    defer h.deinit();
    var v = try h.viewerSized(false, 60, 3);
    defer v.deinit(&h.stats);
    var view = tui_view;
    view.box = quit_box;
    try v.update(viewSource(1, view), &h.stats, 0);
    try testing.expectEqual(null, v.drawn.?.box);
    var buf: [512]u8 = undefined;
    try testing.expect(std.mem.startsWith(u8, h.row(&buf, 3), " TUI  Quit? Enter or q to confirm"));
}

test "resize clears and repaints into the new window; too small draws nothing" {
    var h: Harness = .{};
    defer h.deinit();
    var v = try h.viewer(false);
    defer v.deinit(&h.stats);
    try v.update(testSource(1), &h.stats, 0);
    _ = h.take();

    try v.resize(.{ .cols = 0, .rows = 0, .px_w = 0, .px_h = 0 }, &h.stats);
    try testing.expect(contains(h.take(), "\x1b[2J"));
    try testing.expectEqual(null, v.status_row);
    try v.update(testSource(1), &h.stats, 1);
    _ = h.take();
    try testing.expectEqual(1, h.stats.totals.presented);

    try v.resize(.{ .cols = 30, .rows = 1, .px_w = 0, .px_h = 0 }, &h.stats);
    try testing.expectEqual(null, v.status_row);
    try testing.expectEqual(1, v.rect.rows);

    try v.resize(.{ .cols = 30, .rows = 10, .px_w = 300, .px_h = 200 }, &h.stats);
    _ = h.take();
    try testing.expectEqual(caps.CellPx{ .w = 10, .h = 20 }, v.cell_px);
    try v.update(testSource(1), &h.stats, 2);
    try testing.expect(contains(h.take(), " GAME "));
    try testing.expectEqual(2, h.stats.totals.presented);
}

test "a present records its encode and write time" {
    var h: Harness = .{};
    defer h.deinit();
    var v = try h.viewer(false);
    defer v.deinit(&h.stats);
    h.tick = ms;
    try v.update(testSource(1), &h.stats, h.t);
    try testing.expectEqual(@as(u64, 1 * ms), h.stats.totals.encode_ns);
    try testing.expectEqual(@as(u64, 1 * ms), h.stats.totals.write_ns);

    _ = h.take();
    try v.update(testSource(1), &h.stats, h.t);
    try testing.expectEqualStrings("", h.take());
}

test "the state menus: a header, each slot's time or empty, empty slots faint in the load menu" {
    var h: Harness = .{};
    defer h.deinit();
    var v = try h.viewerSized(false, 40, menu_rows);
    defer v.deinit(&h.stats);
    var slots: [9]States.Slot = @splat(.empty);
    const t: i64 = 1_765_000_000;
    slots[2] = .{ .saved = t };
    slots[4] = .unreadable;
    var load_view: Modes.View = .{ .mode = .tui, .menu = &Modes.load_items, .state_menu = .load, .box = null };
    var src = viewSource(1, load_view);
    src.slots = &slots;
    try v.update(src, &h.stats, 0);
    const m = v.drawn.?.menu.?;
    try testing.expectEqual(Modes.load_items.len + 1, m.lines.len);
    var tb: localtime.Buf = undefined;
    var want: [32]u8 = undefined;
    try testing.expectEqualStrings("load state", m.lines[0]);
    try testing.expectEqualStrings("1  empty", m.lines[1]);
    try testing.expectEqualStrings(try std.mem.print(&want, "3  {s}", .{localtime.format(&tb, t)}), m.lines[3]);
    try testing.expectEqualStrings("5  unreadable", m.lines[5]);
    try testing.expectEqualStrings("e  named states…", m.lines[10]);
    try testing.expectEqualStrings("s  import SRAM…", m.lines[11]);
    for (slots, 1..) |slot, line| try testing.expectEqual(slot == .empty, m.faint.isSet(line));
    try testing.expectEqual(7, m.faint.count());
    const out = h.take();
    try testing.expect(contains(out, "\x1b[2m1  empty"));
    try testing.expect(!contains(out, "\x1b[2m3  "));
    var buf: [512]u8 = undefined;
    try testing.expect(contains(h.row(&buf, m.rect.row + 1), "load state"));

    load_view.state_menu = .save;
    load_view.menu = &Modes.save_items;
    src = viewSource(1, load_view);
    src.slots = &slots;
    try v.update(src, &h.stats, 1);
    try testing.expectEqualStrings("save state", v.drawn.?.menu.?.lines[0]);
    try testing.expectEqualStrings("s  export SRAM…", v.drawn.?.menu.?.lines[11]);
    try testing.expectEqual(0, v.drawn.?.menu.?.faint.count());
    try testing.expect(!contains(h.take(), "\x1b[2m"));
}

test "the prompt lies across the window, on every backend, and its cells are repainted when it shrinks or closes" {
    for ([_]caps.Backend{ .ascii, .halfblock, .kitty }) |backend| {
        errdefer std.debug.print("{t}\n", .{backend});
        var ref: Harness = .{};
        defer ref.deinit();
        var rv = try ref.viewerOn(backend, 60, menu_rows);
        defer rv.deinit(&ref.stats);
        try rv.update(viewSource(1, tui_view), &ref.stats, 0);

        var h: Harness = .{};
        defer h.deinit();
        var v = try h.viewerOn(backend, 60, menu_rows);
        defer v.deinit(&h.stats);
        try v.update(viewSource(1, menu_view), &h.stats, 0);
        var p: Palette = .init(testing.allocator, .{ .os = .linux });
        defer p.deinit();
        p.open();
        var view = tui_view;
        view.palette = &p;
        try v.update(viewSource(1, view), &h.stats, 1);
        const all = v.drawn.?.palette.?.rect;
        try testing.expectEqual(Rect{ .col = 1, .row = menu_rows - 11, .cols = 60, .rows = 11 }, all);
        try h.screen.expectSolid(all);

        _ = h.take();
        try v.update(viewSource(1, view), &h.stats, 2);
        try testing.expectEqual(0, h.take().len);
        for ("spe") |c| _ = try p.handle(.{ .key = .char(c) });
        try v.update(viewSource(1, view), &h.stats, 3);
        var buf: [512]u8 = undefined;
        try testing.expect(contains(h.row(&buf, menu_rows - 2), ":spe"));
        try testing.expectEqual(4, v.drawn.?.palette.?.rect.rows);
        try v.update(viewSource(2, view), &h.stats, 17 * ms);
        try testing.expect(contains(h.row(&buf, menu_rows - 2), ":spe"));

        try v.update(viewSource(1, tui_view), &h.stats, 34 * ms);
        try TestScreen.expectSame(&ref.screen, &h.screen, 60, menu_rows);
    }
}

test "menus and boxes stay whole over a small picture, and leave nothing behind when it moves, the window changes or they close" {
    const small: Renderer.Look = .{ .scale = .{ .times = 1 } };
    var both = menu_view;
    both.box = quit_box;
    var p: Palette = .init(testing.allocator, .{ .os = .linux });
    defer p.deinit();
    p.open();
    var prompt = tui_view;
    prompt.palette = &p;
    const Step = struct { view: Modes.View, aspect: f32 = 0.3, look: Renderer.Look = small, rows: u16 = menu_rows + 4 };
    const steps = [_]Step{
        .{ .view = tui_view },
        .{ .view = menu_view },
        .{ .view = both },
        .{ .view = both, .aspect = 3 },
        .{ .view = both, .aspect = 3, .look = .{} },
        .{ .view = both },
        .{ .view = both, .rows = menu_rows },
        .{ .view = menu_view, .rows = menu_rows },
        .{ .view = prompt, .rows = menu_rows },
        .{ .view = prompt, .aspect = 2, .rows = menu_rows },
        .{ .view = tui_view, .aspect = 2, .rows = menu_rows },
        .{ .view = both },
        .{ .view = tui_view },
    };
    for ([_]caps.Backend{ .ascii, .halfblock, .kitty }) |backend| {
        var h: Harness = .{};
        defer h.deinit();
        var v = try h.viewerOn(backend, 50, steps[0].rows);
        defer v.deinit(&h.stats);
        var rows = steps[0].rows;
        for (steps, 0..) |s, i| {
            errdefer std.debug.print("{t}, step {d}\n", .{ backend, i });
            var src = viewSource(1, s.view);
            src.aspect = s.aspect;
            if (s.rows != rows) try v.resize(.{ .cols = 50, .rows = s.rows, .px_w = 0, .px_h = 0 }, &h.stats);
            rows = s.rows;
            v.renderer.setLook(s.look);
            try v.update(src, &h.stats, @intCast(i));

            var ref: Harness = .{};
            defer ref.deinit();
            var rv = try ref.viewerOn(backend, 50, s.rows);
            defer rv.deinit(&ref.stats);
            rv.renderer.setLook(s.look);
            try rv.update(src, &ref.stats, 0);
            try TestScreen.expectSame(&ref.screen, &h.screen, 50, s.rows);

            const drawn = v.drawn.?;
            if (s.view.menu) |items| {
                const m = drawn.menu.?.rect;
                try testing.expectEqual(items.len + 2, m.rows);
                try testing.expectEqual('┌', h.screen.at(m.row, m.col).cp);
                try testing.expectEqual('┘', h.screen.at(m.row + m.rows - 1, m.col + m.cols - 1).cp);
            }
            if (s.view.box != null) try h.screen.expectSolid(drawn.box.?.rect);
        }
    }
}

test "a window too small for the prompt's box has it on the status line, and gets that back" {
    var h: Harness = .{};
    defer h.deinit();
    var v = try h.viewerSized(false, 60, 3);
    defer v.deinit(&h.stats);
    var p: Palette = .init(testing.allocator, .{ .os = .linux });
    defer p.deinit();
    p.open();
    var view = tui_view;
    view.palette = &p;
    try v.update(viewSource(1, view), &h.stats, 0);
    try testing.expectEqual(null, v.drawn.?.palette);
    for ("pau") |c| _ = try p.handle(.{ .key = .char(c) });
    try v.update(viewSource(1, view), &h.stats, 1);
    var buf: [512]u8 = undefined;
    try testing.expect(std.mem.startsWith(u8, h.row(&buf, 3), " :pau "));
    try v.update(viewSource(1, tui_view), &h.stats, 2);
    try testing.expect(std.mem.startsWith(u8, h.row(&buf, 3), " TUI "));
}
