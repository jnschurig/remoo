const std = @import("std");
const builtin = @import("builtin");
const layout = @import("layout.zig");
const scale = @import("scale.zig");
const enlarge = @import("enlarge.zig");
const block_zlib = @import("block_zlib.zig");
const time = @import("../time.zig");
const sgr = @import("sgr.zig");
const caps = @import("../term/caps.zig");
const kitty_objects = @import("../term/kitty_objects.zig");

const Io = std.Io;
const c = std.c;
const flate = std.compress.flate;
const log = std.log.scoped(.render);

const Rect = layout.Rect;
const Frame = layout.Frame;
const CellPx = caps.CellPx;
const Transport = caps.Transport;

pub const posix = builtin.os.tag != .windows;

const chunk_len = 4096;
const raw_chunk_len = chunk_len / 4 * 3;
const b64 = std.base64.standard.Encoder;

const object_ttl_ns: i96 = 5 * std.time.ns_per_s;

const stuck_after_ns: i96 = std.time.ns_per_s;

pub const max_unread = 256_000_000;

const max_upload_px = 2816 * 2016;

fn capOf(t: Transport, local: bool) scale.Cap {
    return switch (t) {
        .shm => .{ .px = max_upload_px },
        .zlib => if (local) .{ .px = max_upload_px } else .{ .factor = 2 },
        .file => .{ .factor = 2 },
    };
}

pub const Presented = enum { drawn, skipped };

var next_pair: std.atomic.Value(u32) = .init(0);

pub const Options = struct {
    tmp_dir: ?[]const u8 = null,
    prefix: []const u8 = "temui",
    pair: ?u32 = null,
    z: i32 = 0,
    cell_px_known: bool = true,
    clock: ?time.Clock = null,
    max_unread: u64 = max_unread,
    factors: ?[2]u32 = null,
    look: scale.Look = .{},
};

const Logged = struct {
    look: scale.Look,
    transport: Transport,
    x: scale.Axis,
    y: scale.Axis,
    filter: scale.Filter,
    times: ?u32,
    limits: std.EnumSet(scale.Limit),
};

const Object = struct { transport: Transport, serial: u64, created_ns: i96, len: u64, gone: bool = false };

pub const Kitty = struct {
    gpa: std.mem.Allocator,
    clock: time.Clock,
    cell_px: CellPx,
    cell_px_known: bool,
    look: scale.Look,
    most_lines: ?u32 = null,
    factors: ?[2]u32 = null,
    z: i32,
    pair: u32,
    ids: [2]u32,
    next: u1 = 0,
    placed: [2]bool = .{ false, false },
    used: [2]bool = .{ false, false },
    transports: caps.Order,
    current: u8 = 0,
    tmp_dir: []u8,
    prefix: []u8,
    pid: i32,
    serial: u64 = 0,
    objects: std.ArrayList(Object) = .empty,
    obj_head: usize = 0,
    unread: u64 = 0,
    max_unread: u64,
    stuck_since_ns: ?i96 = null,
    terminal_deletes: bool = true,
    upload: std.ArrayList(u8) = .empty,
    tokens: std.ArrayList(block_zlib.Token) = .empty,
    compressed: Io.Writer.Allocating,
    window: []u8 = &.{},
    last: ?struct { rect: Rect, box: Rect } = null,
    logged: ?Logged = null,
    logged_assumed_cell: bool = false,

    pub fn init(gpa: std.mem.Allocator, io: Io, cell_px: CellPx, transports: caps.Order, opts: Options) !Kitty {
        var order: caps.Order = .{};
        for (transports.slice()) |t| {
            if (t == .zlib or posix) order.buf[order.len] = t else continue;
            order.len += 1;
        }
        std.debug.assert(std.mem.findScalar(Transport, order.slice(), .zlib) != null);

        const tmp_dir = try gpa.dupe(u8, std.mem.trimEnd(u8, opts.tmp_dir orelse kitty_objects.defaultTmpDir(), "/"));
        errdefer gpa.free(tmp_dir);
        const prefix = try gpa.dupe(u8, opts.prefix);
        errdefer gpa.free(prefix);
        const pair = opts.pair orelse next_pair.fetchAdd(1, .monotonic);
        return .{
            .gpa = gpa,
            .clock = opts.clock orelse time.awake(io),
            .cell_px = cell_px,
            .cell_px_known = opts.cell_px_known,
            .z = opts.z,
            .max_unread = opts.max_unread,
            .factors = opts.factors,
            .look = opts.look,
            .pair = pair,
            .ids = .{ 2 * pair + 1, 2 * pair + 2 },
            .transports = order,
            .compressed = .init(gpa),
            .tmp_dir = tmp_dir,
            .prefix = prefix,
            .pid = if (posix) c.getpid() else 0,
        };
    }

    pub fn deinit(k: *Kitty) void {
        k.reap(std.math.maxInt(i96));
        k.objects.deinit(k.gpa);
        k.upload.deinit(k.gpa);
        k.tokens.deinit(k.gpa);
        k.compressed.deinit();
        k.gpa.free(k.window);
        k.gpa.free(k.tmp_dir);
        k.gpa.free(k.prefix);
        k.* = undefined;
    }

    pub fn clear(k: *Kitty, w: *Io.Writer) !void {
        for (k.ids, k.used) |id, used| {
            if (used) try w.print("\x1b_Ga=d,d=I,i={d},q=2\x1b\\", .{id});
        }
        if (k.last) |l| try sgr.clearRect(w, l.rect);
        k.used = .{ false, false };
        k.placed = .{ false, false };
        k.last = null;
    }

    pub fn invalidate(k: *Kitty) void {
        k.last = null;
    }

    pub fn setCellPx(k: *Kitty, cell_px: CellPx, known: bool) void {
        k.cell_px = cell_px;
        k.cell_px_known = known;
        k.invalidate();
    }

    pub fn plan(k: *const Kitty, frame: Frame, rect: Rect, aspect: ?f32) ?scale.Plan {
        const height: u32 = @intCast(frame.height);
        return scale.plan(.{
            .rect = rect,
            .cell = k.cell_px,
            .cell_known = k.cell_px_known,
            .width = @intCast(frame.width),
            .height = height,
            .usual_lines = if (k.most_lines) |most| (if (height > most) height / 2 else height) else height,
            .aspect = aspect orelse frame.aspect(),
            .look = k.look,
            .cap = k.cap(),
            .factors = k.factors,
        });
    }

    pub fn transport(k: *const Kitty) Transport {
        return k.transports.slice()[k.current];
    }

    pub fn isLocal(k: *const Kitty) bool {
        return k.transports.contains(.shm) or k.transports.contains(.file);
    }

    fn cap(k: *const Kitty) scale.Cap {
        if (k.factors != null) return .{};
        return capOf(k.transport(), k.isLocal());
    }

    fn logPlan(k: *Kitty, p: scale.Plan) void {
        const now: Logged = .{
            .look = k.look,
            .transport = k.transport(),
            .x = p.x,
            .y = p.y,
            .filter = p.filter,
            .times = p.times,
            .limits = p.limits,
        };
        if (k.logged) |l| if (std.meta.eql(l, now)) return;
        k.logged = now;
        log.info("picture: filter {t}, scale {f}: {f}; over {t}, cap {f}", .{ k.look.filter, k.look.scale, p, k.transport(), k.cap() });
        const plain = k.look.filter == .smooth and k.look.scale == .fill;
        if (plain or k.logged_assumed_cell or !p.limits.contains(.assumed_cell)) return;
        k.logged_assumed_cell = true;
        log.info("the terminal doesn't report its cell size, so the picture fills the window and the terminal scales it", .{});
    }

    pub fn present(k: *Kitty, w: *Io.Writer, frame: Frame, rect: Rect, aspect: ?f32) !Presented {
        if (frame.isEmpty() or rect.isEmpty()) return .drawn;
        const now = k.clock.now();
        k.reap(now);

        var name_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const p, const payload: Payload = while (true) {
            const p = k.plan(frame, rect, aspect) orelse return .drawn;
            if (k.transport() != .zlib and !k.makeRoom(p.pixels() * 4, now)) return .skipped;
            if (k.prepare(&name_buf, frame, p, now)) |payload| break .{ p, payload } else |err| {
                if (k.transport() == .zlib) return err;
                const failed = k.transport();
                k.current += 1;
                log.warn("kitty {t} transport failed ({t}); using {t} from now on", .{ failed, err, k.transport() });
            }
        };

        k.logPlan(p);

        const box = p.box;
        const full = if (k.last) |l| !std.meta.eql(l.rect, rect) or !std.meta.eql(l.box, box) else true;
        if (full) try sgr.clearMargin(w, rect, box);

        const i = k.next;
        try sgr.cup(w, box.row, box.col);
        try w.print("\x1b_Ga=T,i={d},p=1,q=2,C=1,c={d},r={d}", .{ k.ids[i], box.cols, box.rows });
        if (k.z != 0) try w.print(",z={d}", .{k.z});
        try w.print(",f={d},s={d},v={d}", .{ @as(u32, if (payload == .zlib and !p.padded()) 24 else 32), p.x.total(), p.y.total() });
        switch (payload) {
            .zlib => |z| {
                try w.writeAll(",o=z");
                try writeChunked(w, z);
            },
            .file => |path| {
                try w.writeAll(",t=t");
                try writeChunked(w, path);
            },
            .shm => |name| {
                try w.print(",t=s,S={d}", .{p.pixels() * 4});
                try writeChunked(w, name);
            },
        }
        const o = i +% 1;
        if (k.placed[o]) try w.print("\x1b_Ga=d,d=i,i={d},q=2\x1b\\", .{k.ids[o]});
        k.placed = .{ false, false };
        k.placed[i] = true;
        k.used[i] = true;
        k.next = o;
        k.last = .{ .rect = rect, .box = box };
        return .drawn;
    }

    const Payload = union(enum) { zlib: []const u8, file: []const u8, shm: []const u8 };

    fn prepare(k: *Kitty, name_buf: []u8, frame: Frame, p: scale.Plan, now: i96) !Payload {
        const t = k.transport();
        if (t == .zlib) {
            if (p.x.total() == p.x.src and p.y.total() == p.y.src) return .{ .zlib = try k.compress(frame.rgb) };
            if (k.isLocal()) {
                try k.upload.resize(k.gpa, block_zlib.maxLen(p.x, p.y));
                try k.tokens.resize(k.gpa, block_zlib.maxTokens(p.x, p.y));
                return .{ .zlib = block_zlib.encode(frame.rgb, p.x, p.y, k.tokens.items, k.upload.items) };
            }
            return .{ .zlib = try k.compress(if (p.padded()) try k.enlargeToBuffer(4, frame, p) else try k.enlargeToBuffer(3, frame, p)) };
        }
        if (comptime !posix) unreachable;

        const obj: Object = .{ .transport = t, .serial = k.serial, .created_ns = now, .len = p.pixels() * 4 };
        try k.objects.ensureUnusedCapacity(k.gpa, 1);
        const name = try k.objectName(name_buf, obj);
        switch (t) {
            .file => try kitty_objects.writeFile(name, try k.enlargeToBuffer(4, frame, p)),
            .shm => {
                const shm: kitty_objects.Shm = try .create(name, @intCast(obj.len));
                defer shm.unmap();
                enlarge.write(4, frame.rgb, p.x, p.y, shm.mem);
            },
            .zlib => unreachable,
        }
        k.serial += 1;
        k.unread += obj.len;
        k.objects.appendAssumeCapacity(obj);
        return switch (t) {
            .file => .{ .file = name },
            .shm => .{ .shm = name },
            .zlib => unreachable,
        };
    }

    fn enlargeToBuffer(k: *Kitty, comptime bpp: u32, frame: Frame, p: scale.Plan) ![]const u8 {
        try k.upload.resize(k.gpa, @intCast(p.pixels() * bpp));
        enlarge.write(bpp, frame.rgb, p.x, p.y, k.upload.items);
        return k.upload.items;
    }

    fn makeRoom(k: *Kitty, len: u64, now: i96) bool {
        if (comptime !posix) return true;
        const on_screen = k.placed[0] or k.placed[1];
        if (k.unread + len > k.max_unread and k.terminal_deletes) k.forgetRead(len, now);
        if (k.unread + len <= k.max_unread or k.outstanding() == 0) {
            k.stuck_since_ns = null;
            return true;
        }
        if (on_screen and k.terminal_deletes) {
            const since = k.stuck_since_ns orelse now;
            k.stuck_since_ns = since;
            if (now - since < stuck_after_ns) return false;
            k.terminal_deletes = false;
            log.warn("the terminal doesn't delete the frames it has read; temui deletes the oldest from now on", .{});
        }
        k.stuck_since_ns = null;
        while (k.unread + len > k.max_unread and k.outstanding() > 0) {
            k.remove(&k.objects.items[k.obj_head]);
            k.obj_head += 1;
        }
        return true;
    }

    fn forgetRead(k: *Kitty, len: u64, now: i96) void {
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        for (k.objects.items[k.obj_head..]) |*obj| {
            if (k.unread + len <= k.max_unread) break;
            if (obj.gone or kitty_objects.exists(obj.transport, k.objectName(&buf, obj.*) catch unreachable)) continue;
            k.forget(obj);
            k.stuck_since_ns = now;
        }
    }

    fn forget(k: *Kitty, obj: *Object) void {
        obj.gone = true;
        k.unread -= obj.len;
    }

    fn remove(k: *Kitty, obj: *Object) void {
        if (obj.gone) return;
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        kitty_objects.unlink(obj.transport, k.objectName(&buf, obj.*) catch unreachable);
        k.forget(obj);
    }

    pub fn reap(k: *Kitty, now_ns: i96) void {
        if (comptime !posix) return;
        const items = k.objects.items;
        while (k.obj_head < items.len and (items[k.obj_head].gone or now_ns -| items[k.obj_head].created_ns >= object_ttl_ns)) : (k.obj_head += 1) {
            k.remove(&items[k.obj_head]);
        }
        if (k.obj_head == items.len) {
            k.objects.clearRetainingCapacity();
            k.obj_head = 0;
        } else if (k.obj_head > 256 and k.obj_head * 2 > items.len) {
            std.mem.copyForwards(Object, items, items[k.obj_head..]);
            k.objects.shrinkRetainingCapacity(items.len - k.obj_head);
            k.obj_head = 0;
        }
    }

    pub fn outstanding(k: *const Kitty) usize {
        return k.objects.items.len - k.obj_head;
    }

    fn objectName(k: *const Kitty, buf: []u8, obj: Object) ![:0]const u8 {
        return switch (obj.transport) {
            .file => std.mem.printSentinel(buf, "{s}/tty-graphics-protocol-{s}-{d}-{d}-{d}.rgba", .{ k.tmp_dir, k.prefix, k.pid, k.pair, obj.serial }, 0),
            .shm => std.mem.printSentinel(buf, "/{s}-{d}-{d}-{d}", .{ k.prefix, k.pid, k.pair, obj.serial }, 0),
            .zlib => unreachable,
        };
    }

    fn compress(k: *Kitty, raw: []const u8) ![]const u8 {
        if (k.window.len == 0) k.window = try k.gpa.alloc(u8, flate.max_window_len);
        k.compressed.clearRetainingCapacity();
        try k.compressed.ensureTotalCapacity(flate.max_window_len);
        var z = try flate.Compress.init(&k.compressed.writer, k.window, .zlib, .fastest);
        try z.writer.writeAll(raw);
        try z.finish();
        return k.compressed.written();
    }
};

fn writeChunked(w: *Io.Writer, raw: []const u8) !void {
    var rest = raw;
    var first = true;
    while (true) {
        const take = @min(rest.len, raw_chunk_len);
        const last = take == rest.len;
        if (!first) try w.writeAll("\x1b_G");
        try w.writeAll(if (first) (if (last) "" else ",m=1") else (if (last) "m=0" else "m=1"));
        try w.writeByte(';');
        var enc: [chunk_len]u8 = undefined;
        try w.writeAll(b64.encode(&enc, rest[0..take]));
        try w.writeAll("\x1b\\");
        rest = rest[take..];
        first = false;
        if (last) break;
    }
}

const testing = std.testing;
const logs = @import("../testing/logs.zig");
const golden = @import("golden.zig");
const tmp_path = @import("../testing/tmp.zig");

const zlib_only: caps.Order = .init(&.{.zlib});
const native: scale.Look = .{ .filter = .smooth };

fn render(k: *Kitty, frame: Frame, rect: Rect) ![]u8 {
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    errdefer aw.deinit();
    try testing.expectEqual(.drawn, try k.present(&aw.writer, frame, rect, null));
    return aw.toOwnedSlice();
}

const Command = struct { keys: []const u8, payload: []const u8 };

fn commands(out: []const u8, buf: []Command) ![]Command {
    var n: usize = 0;
    var rest = out;
    while (std.mem.find(u8, rest, "\x1b_G")) |at| {
        rest = rest[at + 3 ..];
        const end = std.mem.find(u8, rest, "\x1b\\") orelse return error.Unterminated;
        const body = rest[0..end];
        const semi = std.mem.findScalar(u8, body, ';');
        buf[n] = .{ .keys = body[0 .. semi orelse body.len], .payload = if (semi) |s| body[s + 1 ..] else "" };
        n += 1;
        rest = rest[end + 2 ..];
    }
    return buf[0..n];
}

fn payloadOf(gpa: std.mem.Allocator, cs: []const Command) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (cs, 0..) |cmd, i| {
        try testing.expect(cmd.payload.len <= chunk_len);
        try text.appendSlice(gpa, cmd.payload);
        const more = if (i == 0) std.mem.endsWith(u8, cmd.keys, ",m=1") else std.mem.eql(u8, cmd.keys, "m=1");
        if (!more) break;
    }
    const d = std.base64.standard.Decoder;
    const out = try gpa.alloc(u8, try d.calcSizeForSlice(text.items));
    errdefer gpa.free(out);
    try d.decode(out, text.items);
    return out;
}

fn inflate(gpa: std.mem.Allocator, z: []const u8) ![]u8 {
    var r: Io.Reader = .fixed(z);
    var window: [flate.max_window_len]u8 = undefined;
    var d: flate.Decompress = .init(&r, .zlib, &window);
    return d.reader.allocRemaining(gpa, .unlimited);
}

fn describe(gpa: std.mem.Allocator, out: []const u8) ![]u8 {
    var aw: Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    const w = &aw.writer;
    var i: usize = 0;
    while (i < out.len) {
        if (std.mem.startsWith(u8, out[i..], "\x1b_G")) {
            const end = i + std.mem.find(u8, out[i..], "\x1b\\").?;
            const body = out[i + 3 .. end];
            const semi = std.mem.findScalar(u8, body, ';');
            const keys = body[0 .. semi orelse body.len];
            if (!std.mem.eql(u8, keys, "m=1")) {
                try w.print("APC G {s}{s}\n", .{ keys, if (semi != null) ";…" else "" });
            }
            i = end + 2;
        } else if (std.mem.startsWith(u8, out[i..], "\x1b[")) {
            var j = i + 2;
            while (out[j] < 0x40 or out[j] > 0x7e) j += 1;
            try w.print("CSI {s}\n", .{out[i + 2 .. j + 1]});
            i = j + 1;
        } else return error.UnexpectedByte;
    }
    return aw.toOwnedSlice();
}

test "golden: zlib, test-core frame 60, 80×24 at 10×20 px cells" {
    const gpa = testing.allocator;
    const frame = try golden.loadFrame60(gpa);
    defer gpa.free(frame.rgb);
    var k: Kitty = try .init(gpa, testing.io, golden.cell_px, zlib_only, .{ .pair = 0, .z = caps.default_overlay_z, .look = native });
    defer k.deinit();
    const out = try render(&k, frame, golden.rect);
    defer gpa.free(out);

    const text = try describe(gpa, out);
    defer gpa.free(text);
    try golden.check("render-kitty-zlib-80x24.txt", text);

    var buf: [256]Command = undefined;
    const cs = try commands(out, &buf);
    try testing.expect(std.mem.startsWith(u8, cs[0].keys, "a=T,i=1,p=1,q=2,C=1,c=55,r=24,z=-1073741825,f=24,s=256,v=224,o=z,m=1"));
    const z = try payloadOf(gpa, cs);
    defer gpa.free(z);
    try testing.expect(z.len < frame.rgb.len / 4);
    const back = try inflate(gpa, z);
    defer gpa.free(back);
    try testing.expectEqualSlices(u8, frame.rgb, back);
}

test "double buffering: ids alternate and the other placement is deleted" {
    const gpa = testing.allocator;
    var k: Kitty = try .init(gpa, testing.io, golden.cell_px, zlib_only, .{ .pair = 7, .look = native });
    defer k.deinit();
    const px = [_]u8{ 1, 2, 3 };
    const frame: Frame = .{ .width = 1, .height = 1, .rgb = &px };
    const rect: Rect = .{ .col = 4, .row = 2, .cols = 3, .rows = 1 };
    const want = [_][]const u8{
        "CSI 0m\nCSI 2;6H\nCSI 1X\nCSI 2;4H\nAPC G a=T,i=15,p=1,q=2,C=1,c=2,r=1,f=24,s=1,v=1,o=z;…\n",
        "CSI 2;4H\nAPC G a=T,i=16,p=1,q=2,C=1,c=2,r=1,f=24,s=1,v=1,o=z;…\nAPC G a=d,d=i,i=15,q=2\n",
        "CSI 2;4H\nAPC G a=T,i=15,p=1,q=2,C=1,c=2,r=1,f=24,s=1,v=1,o=z;…\nAPC G a=d,d=i,i=16,q=2\n",
    };
    for (want) |wnt| {
        const out = try render(&k, frame, rect);
        defer gpa.free(out);
        const text = try describe(gpa, out);
        defer gpa.free(text);
        try testing.expectEqualStrings(wnt, text);
    }

    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try k.clear(&aw.writer);
    const text = try describe(gpa, aw.written());
    defer gpa.free(text);
    try testing.expectEqualStrings("APC G a=d,d=I,i=15,q=2\nAPC G a=d,d=I,i=16,q=2\nCSI 0m\nCSI 2;4H\nCSI 3X\n", text);
}

test "instances get disjoint id pairs" {
    const gpa = testing.allocator;
    var a: Kitty = try .init(gpa, testing.io, golden.cell_px, zlib_only, .{});
    defer a.deinit();
    var b: Kitty = try .init(gpa, testing.io, golden.cell_px, zlib_only, .{});
    defer b.deinit();
    for (a.ids) |x| for (b.ids) |y| try testing.expect(x != y);
    try testing.expect(a.ids[0] != a.ids[1] and b.ids[0] != b.ids[1]);
}

const two_px = [_]u8{ 9, 8, 7, 1, 2, 3 };
const two_px_rgba = [_]u8{ 9, 8, 7, 255, 1, 2, 3, 255 };

test "file transport: escape, file contents, reap and deinit unlink" {
    if (comptime !posix) return error.SkipZigTest;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: tmp_path.PathBuf = undefined;
    const dir = tmp_path.tmpPath(&pb, &tmp, "");
    var k: Kitty = try .init(gpa, testing.io, golden.cell_px, .init(&.{ .file, .zlib }), .{ .tmp_dir = dir, .prefix = "t", .pair = 3, .look = native });
    defer k.deinit();
    const frame: Frame = .{ .width = 2, .height = 1, .rgb = &two_px };

    const out = try render(&k, frame, .{ .cols = 2, .rows = 1 });
    defer gpa.free(out);
    var buf: [4]Command = undefined;
    const cs = try commands(out, &buf);
    try testing.expectEqual(@as(usize, 1), cs.len);
    try testing.expectEqualStrings("a=T,i=7,p=1,q=2,C=1,c=2,r=1,f=32,s=2,v=1,t=t", cs[0].keys);
    const path = try payloadOf(gpa, cs);
    defer gpa.free(path);
    const want_path = try gpa.print("{s}/tty-graphics-protocol-t-{d}-3-0.rgba", .{ dir, k.pid });
    defer gpa.free(want_path);
    try testing.expectEqualStrings(want_path, path);
    const got = try Io.Dir.cwd().readFileAlloc(testing.io, path, gpa, .limited(64));
    defer gpa.free(got);
    try testing.expectEqualSlices(u8, &two_px_rgba, got);

    gpa.free(try render(&k, frame, .{ .cols = 2, .rows = 1 }));
    try testing.expectEqual(@as(usize, 2), k.outstanding());
    k.reap(k.objects.items[0].created_ns + object_ttl_ns - 1);
    try testing.expectEqual(@as(usize, 2), k.outstanding());
    k.reap(k.objects.items[0].created_ns + object_ttl_ns);
    try testing.expect(k.outstanding() < 2);
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(testing.io, path, .{}));

    gpa.free(try render(&k, frame, .{ .cols = 2, .rows = 1 }));
    const last_path = try gpa.print("{s}/tty-graphics-protocol-t-{d}-3-2.rgba", .{ dir, k.pid });
    defer gpa.free(last_path);
    try Io.Dir.cwd().access(testing.io, last_path, .{});
    k.deinit();
    k = try .init(gpa, testing.io, golden.cell_px, zlib_only, .{});
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(testing.io, last_path, .{}));
}

test "shm transport: escape, object contents, deinit unlinks" {
    if (comptime !posix) return error.SkipZigTest;
    const gpa = testing.allocator;
    var k: Kitty = try .init(gpa, testing.io, golden.cell_px, .init(&.{ .shm, .zlib }), .{ .prefix = "tt", .pair = 5, .look = native });
    defer k.deinit();
    const out = try render(&k, .{ .width = 2, .height = 1, .rgb = &two_px }, .{ .cols = 2, .rows = 1 });
    defer gpa.free(out);
    var buf: [4]Command = undefined;
    const cs = try commands(out, &buf);
    try testing.expectEqualStrings("a=T,i=11,p=1,q=2,C=1,c=2,r=1,f=32,s=2,v=1,t=s,S=8", cs[0].keys);
    const name = try payloadOf(gpa, cs);
    defer gpa.free(name);
    const want = try gpa.print("/tt-{d}-5-0", .{k.pid});
    defer gpa.free(want);
    try testing.expectEqualStrings(want, name);

    const namez = try gpa.dupeSentinel(u8, name, 0);
    defer gpa.free(namez);
    const fd = c.shm_open(namez, @bitCast(c.O{ .ACCMODE = .RDONLY }), @as(c.mode_t, 0));
    try testing.expect(fd >= 0);
    const p = c.mmap(null, two_px_rgba.len, .{ .READ = true }, .{ .TYPE = .SHARED }, fd, 0);
    _ = c.close(fd);
    try testing.expect(p != c.MAP_FAILED);
    const mem: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(p));
    try testing.expectEqualSlices(u8, &two_px_rgba, mem[0..two_px_rgba.len]);
    _ = c.munmap(mem, two_px_rgba.len);

    k.deinit();
    k = try .init(gpa, testing.io, golden.cell_px, zlib_only, .{});
    try testing.expect(c.shm_open(namez, @bitCast(c.O{ .ACCMODE = .RDONLY }), @as(c.mode_t, 0)) < 0);
}

fn readObject(gpa: std.mem.Allocator, t: Transport, name: []const u8, len: usize) ![]u8 {
    if (t == .file) return Io.Dir.cwd().readFileAlloc(testing.io, name, gpa, .limited(len + 1));
    const namez = try gpa.dupeSentinel(u8, name, 0);
    defer gpa.free(namez);
    const fd = c.shm_open(namez, @bitCast(c.O{ .ACCMODE = .RDONLY }), @as(c.mode_t, 0));
    try testing.expect(fd >= 0);
    defer _ = c.close(fd);
    const p = c.mmap(null, len, .{ .READ = true }, .{ .TYPE = .SHARED }, fd, 0);
    try testing.expect(p != c.MAP_FAILED);
    const mem: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(p));
    defer _ = c.munmap(mem, len);
    return gpa.dupe(u8, mem[0..len]);
}

fn uploaded(gpa: std.mem.Allocator, cs: []const Command, p: scale.Plan) ![]u8 {
    const data = try payloadOf(gpa, cs);
    const keys = cs[0].keys;
    if (std.mem.find(u8, keys, ",o=z") != null) {
        defer gpa.free(data);
        return inflate(gpa, data);
    }
    if (comptime !posix) return error.UnexpectedTransport;
    defer gpa.free(data);
    const t: Transport = if (std.mem.find(u8, keys, ",t=t") != null) .file else .shm;
    return readObject(gpa, t, data, @intCast(p.pixels() * 4));
}

fn asRgba(gpa: std.mem.Allocator, pixels: []u8, p: scale.Plan) ![]u8 {
    if (pixels.len == p.pixels() * 4) return pixels;
    defer gpa.free(pixels);
    try testing.expectEqual(p.pixels() * 3, pixels.len);
    const out = try gpa.alloc(u8, pixels.len / 3 * 4);
    for (0..pixels.len / 3) |i| out[i * 4 ..][0..4].* = pixels[i * 3 ..][0..3].* ++ [1]u8{255};
    return out;
}

test "every transport uploads the plan's pixels, the same ones" {
    if (comptime !posix) return error.SkipZigTest;
    const gpa = testing.allocator;
    const frame = try golden.loadFrame60(gpa);
    defer gpa.free(frame.rgb);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: tmp_path.PathBuf = undefined;
    const dir = tmp_path.tmpPath(&pb, &tmp, "");
    const looks = [_]struct { look: scale.Look, size: []const u8, padded: bool }{
        .{ .look = .{ .filter = .smooth }, .size = "s=256,v=224", .padded = false },
        .{ .look = .{ .filter = .sharp }, .size = "s=512,v=448", .padded = false },
        .{ .look = .{ .filter = .nearest, .scale = .{ .times = 1 } }, .size = "s=260,v=240", .padded = true },
        .{ .look = .{ .filter = .sharp, .scale = .{ .times = 2 } }, .size = "s=520,v=480", .padded = true },
    };
    const orders = [_]caps.Order{ .init(&.{ .shm, .zlib }), .init(&.{ .file, .zlib }), .init(&.{ .zlib, .shm }), zlib_only };
    for (looks) |l| for (orders) |order| {
        var k: Kitty = try .init(gpa, testing.io, golden.cell_px, order, .{ .tmp_dir = dir, .prefix = "tp", .pair = 9 });
        defer k.deinit();
        k.look = l.look;
        const out = try render(&k, frame, golden.rect);
        defer gpa.free(out);
        const buf = try gpa.alloc(Command, 4096);
        defer gpa.free(buf);
        const cs = try commands(out, buf);
        errdefer std.debug.print("{s}\n", .{cs[0].keys});
        try testing.expect(std.mem.find(u8, cs[0].keys, l.size) != null);
        const rgb = k.transport() == .zlib and !l.padded;
        try testing.expect(std.mem.find(u8, cs[0].keys, if (rgb) ",f=24," else ",f=32,") != null);

        const p = k.plan(frame, golden.rect, null).?;
        const got = try asRgba(gpa, try uploaded(gpa, cs, p), p);
        defer gpa.free(got);
        const want = try gpa.alloc(u8, @intCast(p.pixels() * 4));
        defer gpa.free(want);
        enlarge.write(4, frame.rgb, p.x, p.y, want);
        try testing.expect(std.mem.eql(u8, want, got));
    };
}

test "golden: escape, geometry and pixels of the test-core frame, enlarged" {
    if (comptime !posix) return error.SkipZigTest;
    const gpa = testing.allocator;
    const frame = try golden.loadFrame60(gpa);
    defer gpa.free(frame.rgb);
    const Window = struct { cols: u32, rows: u32, cell: CellPx };
    const small: Window = .{ .cols = 80, .rows = 24, .cell = golden.cell_px };
    const rex: Window = .{ .cols = 100, .rows = 40, .cell = .{ .w = 15, .h = 29 } };
    const fullscreen: Window = .{ .cols = 246, .rows = 65, .cell = .{ .w = 14, .h = 32 } };
    const cases = [_]struct { window: Window, look: scale.Look }{
        .{ .window = small, .look = .{ .filter = .sharp } },
        .{ .window = small, .look = .{ .filter = .nearest } },
        .{ .window = small, .look = .{ .filter = .smooth, .scale = .auto } },
        .{ .window = small, .look = .{ .filter = .sharp, .scale = .{ .times = 1 } } },
        .{ .window = rex, .look = .{ .filter = .smooth } },
        .{ .window = rex, .look = .{ .filter = .sharp } },
        .{ .window = rex, .look = .{ .filter = .nearest } },
        .{ .window = rex, .look = .{ .filter = .sharp, .scale = .auto } },
        .{ .window = rex, .look = .{ .filter = .nearest, .scale = .{ .times = 3 } } },
        .{ .window = fullscreen, .look = .{ .filter = .sharp } },
        .{ .window = fullscreen, .look = .{ .filter = .nearest, .scale = .auto } },
    };
    var text: Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    for (cases) |case| {
        const win = case.window;
        const rect: Rect = .{ .col = 1, .row = 1, .cols = win.cols, .rows = win.rows };
        var k: Kitty = try .init(gpa, testing.io, win.cell, .init(&.{ .zlib, .shm }), .{ .pair = 0, .z = caps.default_overlay_z });
        defer k.deinit();
        k.look = case.look;
        const out = try render(&k, frame, rect);
        defer gpa.free(out);
        const p = k.plan(frame, rect, null).?;
        try text.writer.print("{d}x{d} cells of {d}x{d} px, {t}, {f}\n{f}\n", .{ win.cols, win.rows, win.cell.w, win.cell.h, case.look.filter, case.look.scale, p });
        const escapes = try describe(gpa, out);
        defer gpa.free(escapes);
        const from = std.mem.findLast(u8, escapes, "CSI ").?;
        try text.writer.writeAll(escapes[from..]);

        const buf = try gpa.alloc(Command, 4096);
        defer gpa.free(buf);
        const pixels = try uploaded(gpa, try commands(out, buf), p);
        defer gpa.free(pixels);
        try text.writer.print("crc32 {x:0>8}\n\n", .{std.hash.Crc32.hash(pixels)});
    }
    try golden.check("render-kitty-scaled.txt", text.written());
}

test "steady play allocates nothing" {
    if (comptime !posix) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: tmp_path.PathBuf = undefined;
    const dir = tmp_path.tmpPath(&pb, &tmp, "");
    const frame: Frame = .{ .width = 8, .height = 8, .rgb = &@as([8 * 8 * 3]u8, @splat(1)) };
    const orders = [_]caps.Order{ .init(&.{ .shm, .zlib }), .init(&.{ .file, .zlib }), .init(&.{ .zlib, .shm }), zlib_only };
    for (orders) |order| {
        var fa: testing.FailingAllocator = .init(testing.allocator, .{});
        var clock: time.FakeClock = .{ .t = 1000 };
        var k: Kitty = try .init(fa.allocator(), testing.io, golden.cell_px, order, .{ .tmp_dir = dir, .prefix = "ts", .clock = clock.clock() });
        defer k.deinit();
        const first = k.transport();
        const objects_settle = 2 * 256;
        for (0..2 * objects_settle) |i| {
            if (i == objects_settle) {
                fa.fail_index = fa.alloc_index;
                fa.resize_fail_index = fa.resize_index;
            }
            var out: [4096]u8 = undefined;
            var w: Io.Writer = .fixed(&out);
            try testing.expectEqual(.drawn, try k.present(&w, frame, .{ .cols = 6, .rows = 3 }, null));
            clock.t += object_ttl_ns / 50;
        }
        try testing.expect(!fa.has_induced_failure);
        try testing.expectEqual(first, k.transport());
    }
}

test "caps: 2816x2016 px over shm and local zlib, twice the frame per axis over files and inline-only" {
    if (comptime !posix) return error.SkipZigTest;
    const frame: Frame = .{ .width = 256, .height = 224, .rgb = &.{} };
    const Side = struct { rows: u32, x: u32, y: u32 };
    const by_pixels: [2]Side = .{ .{ .rows = 108, .x = 11, .y = 9 }, .{ .rows = 118, .x = 9, .y = 10 } };
    const by_factor: [2]Side = .{ .{ .rows = 26, .x = 2, .y = 2 }, .{ .rows = 30, .x = 2, .y = 2 } };
    const cases = [_]struct { order: caps.Order, sides: [2]Side }{
        .{ .order = .init(&.{ .shm, .file, .zlib }), .sides = by_pixels },
        .{ .order = .init(&.{ .zlib, .shm, .file }), .sides = by_pixels },
        .{ .order = .init(&.{ .zlib, .file }), .sides = by_pixels },
        .{ .order = .init(&.{ .file, .zlib }), .sides = by_factor },
        .{ .order = zlib_only, .sides = by_factor },
    };
    for (cases) |case| {
        var k: Kitty = try .init(testing.allocator, testing.io, .{ .w = 10, .h = 20 }, case.order, .{});
        defer k.deinit();
        for (case.sides, [_]bool{ false, true }) |side, capped| {
            errdefer std.debug.print("{any} at {d} rows\n", .{ case.order.slice(), side.rows });
            const p = k.plan(frame, .{ .cols = 400, .rows = side.rows }, 1.306).?;
            try testing.expectEqual(side.x, p.x.factor().?);
            try testing.expectEqual(side.y, p.y.factor().?);
            try testing.expectEqual(capped, p.limits.contains(.cap));
        }
    }
}

test "a frame with more lines than usual keeps the size of the others" {
    const rgb: [8 * 8 * 3]u8 = @splat(1);
    var k: Kitty = try .init(testing.allocator, testing.io, golden.cell_px, zlib_only, .{});
    defer k.deinit();
    k.look = .{ .scale = .{ .times = 4 } };
    k.most_lines = 6;
    const rect: Rect = .{ .cols = 20, .rows = 10 };
    const low = k.plan(.{ .width = 4, .height = 4, .rgb = rgb[0 .. 4 * 4 * 3] }, rect, null).?;
    const high = k.plan(.{ .width = 8, .height = 8, .rgb = &rgb }, rect, null).?;
    try testing.expectEqual(low.box, high.box);
    try testing.expectEqual(4, high.times.?);
}

const Unread = struct {
    clock: time.FakeClock = .{ .t = 1000 },
    k: Kitty = undefined,

    const frame: Frame = .{ .width = 2, .height = 1, .rgb = &two_px };
    const rect: Rect = .{ .cols = 2, .rows = 1 };

    fn init(u: *Unread, pair: u32, frames: u64) !void {
        u.k = try .init(testing.allocator, testing.io, golden.cell_px, .init(&.{ .shm, .zlib }), .{
            .prefix = "tu",
            .pair = pair,
            .clock = u.clock.clock(),
            .max_unread = frames * two_px_rgba.len,
            .look = native,
        });
    }

    fn present(u: *Unread) !Presented {
        var aw: Io.Writer.Allocating = .init(testing.allocator);
        defer aw.deinit();
        const did = try u.k.present(&aw.writer, frame, rect, null);
        try testing.expectEqual(did == .skipped, aw.written().len == 0);
        return did;
    }

    fn there(u: *Unread, serial: u64) bool {
        var buf: [64]u8 = undefined;
        return kitty_objects.exists(.shm, std.mem.printSentinel(&buf, "/tu-{d}-{d}-{d}", .{ u.k.pid, u.k.pair, serial }, 0) catch unreachable);
    }

    fn read(u: *Unread, serial: u64) void {
        var buf: [64]u8 = undefined;
        kitty_objects.unlink(.shm, std.mem.printSentinel(&buf, "/tu-{d}-{d}-{d}", .{ u.k.pid, u.k.pair, serial }, 0) catch unreachable);
    }
};

test "unread frames: at the limit new ones are skipped until the terminal has read some" {
    if (comptime !posix) return error.SkipZigTest;
    var u: Unread = .{};
    try u.init(11, 3);
    defer u.k.deinit();
    for (0..3) |_| try testing.expectEqual(.drawn, try u.present());
    for (0..2) |_| try testing.expectEqual(.skipped, try u.present());
    try testing.expectEqual(3, u.k.outstanding());
    for (0..3) |i| try testing.expect(u.there(i));

    u.read(1);
    try testing.expectEqual(.drawn, try u.present());
    try testing.expectEqual(3 * two_px_rgba.len, u.k.unread);
    try testing.expect(u.there(0) and u.there(2) and u.there(3));
    try testing.expectEqual(.skipped, try u.present());

    u.clock.t += object_ttl_ns;
    try testing.expectEqual(.drawn, try u.present());
    try testing.expectEqual(two_px_rgba.len, u.k.unread);
    try testing.expect(u.k.terminal_deletes);
}

test "unread frames: a terminal that deletes none for a second loses the oldest from then on" {
    if (comptime !posix) return error.SkipZigTest;
    const lv = logs.quiet();
    defer logs.restore(lv);
    var u: Unread = .{};
    try u.init(12, 2);
    defer u.k.deinit();
    for (0..2) |_| try testing.expectEqual(.drawn, try u.present());
    try testing.expectEqual(.skipped, try u.present());
    u.clock.t += stuck_after_ns - 1;
    try testing.expectEqual(.skipped, try u.present());
    u.read(0);
    try testing.expectEqual(.drawn, try u.present());
    try testing.expectEqual(.skipped, try u.present());
    u.clock.t += stuck_after_ns - 1;
    try testing.expectEqual(.skipped, try u.present());
    u.clock.t += 1;
    for (3..6) |newest| {
        try testing.expectEqual(.drawn, try u.present());
        try testing.expect(!u.there(newest - 2) and u.there(newest - 1) and u.there(newest));
        try testing.expectEqual(2 * two_px_rgba.len, u.k.unread);
    }
}

test "unread frames: with no picture on screen the oldest make room at once" {
    if (comptime !posix) return error.SkipZigTest;
    var u: Unread = .{};
    try u.init(13, 2);
    defer u.k.deinit();
    for (0..2) |_| try testing.expectEqual(.drawn, try u.present());
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try u.k.clear(&aw.writer);
    try testing.expectEqual(.drawn, try u.present());
    try testing.expect(!u.there(0) and u.there(1) and u.there(2));
    try testing.expect(u.k.terminal_deletes);
    try testing.expectEqual(.skipped, try u.present());
}

test "runtime fallback: failed shm and file move on to zlib for good" {
    if (comptime !posix) return error.SkipZigTest;
    const gpa = testing.allocator;
    const lv = logs.quiet();
    defer logs.restore(lv);
    var k: Kitty = try .init(gpa, testing.io, golden.cell_px, .init(&.{ .shm, .file, .zlib }), .{
        .tmp_dir = "/nonexistent-temui-test-dir",
        .prefix = "a-prefix-far-too-long-for-shm-names",
        .look = native,
    });
    defer k.deinit();
    const frame: Frame = .{ .width = 2, .height = 1, .rgb = &two_px };
    for (0..2) |_| {
        const out = try render(&k, frame, .{ .cols = 2, .rows = 1 });
        defer gpa.free(out);
        var buf: [4]Command = undefined;
        const cs = try commands(out, &buf);
        try testing.expect(std.mem.endsWith(u8, cs[0].keys, ",f=24,s=2,v=1,o=z"));
        const z = try payloadOf(gpa, cs);
        defer gpa.free(z);
        const back = try inflate(gpa, z);
        defer gpa.free(back);
        try testing.expectEqualSlices(u8, &two_px, back);
    }
    try testing.expectEqual(Transport.zlib, k.transport());
    try testing.expectEqual(@as(usize, 0), k.outstanding());
}

test "runtime fallback: the next transport draws with its own cap" {
    if (comptime !posix) return error.SkipZigTest;
    const gpa = testing.allocator;
    const lv = logs.quiet();
    defer logs.restore(lv);
    var k: Kitty = try .init(gpa, testing.io, golden.cell_px, .init(&.{ .file, .zlib }), .{ .tmp_dir = "/nonexistent-temui-test-dir" });
    defer k.deinit();
    const frame: Frame = .{ .width = 8, .height = 8, .rgb = &@as([8 * 8 * 3]u8, @splat(1)) };
    const rect: Rect = .{ .cols = 6, .rows = 3 };
    try testing.expectEqual(16, k.plan(frame, rect, null).?.y.size);
    const out = try render(&k, frame, rect);
    defer gpa.free(out);
    try testing.expect(std.mem.find(u8, out, ",f=24,s=56,v=56,o=z") != null);
    try testing.expectEqual(Transport.zlib, k.logged.?.transport);
    try testing.expectEqual(56, k.logged.?.y.size);
}

test "zlib: frames that don't compress still fit" {
    const gpa = testing.allocator;
    var k: Kitty = try .init(gpa, testing.io, golden.cell_px, zlib_only, .{});
    defer k.deinit();
    var random: std.Random.DefaultPrng = .init(1);
    for ([_][2]usize{ .{ 1, 1 }, .{ 256, 224 }, .{ 1024, 1024 } }) |size| {
        const rgb = try gpa.alloc(u8, size[0] * size[1] * 3);
        defer gpa.free(rgb);
        random.random().bytes(rgb);
        const back = try inflate(gpa, try k.compress(rgb));
        defer gpa.free(back);
        try testing.expectEqualSlices(u8, rgb, back);
    }
}

test "init drops shm and file off POSIX and keeps the order" {
    var k: Kitty = try .init(testing.allocator, testing.io, golden.cell_px, .init(&.{ .zlib, .shm, .file }), .{});
    defer k.deinit();
    const want: []const Transport = if (posix) &.{ .zlib, .shm, .file } else &.{.zlib};
    try testing.expectEqualSlices(Transport, want, k.transports.slice());
}
