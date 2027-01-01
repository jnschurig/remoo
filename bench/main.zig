const std = @import("std");
const builtin = @import("builtin");
const remoo = @import("remoo");
const bench_options = @import("bench_options");
const scene = @import("scene.zig");
const live = @import("live.zig");
const wake = @import("wake.zig");
const control = @import("control.zig");
const memory = @import("memory.zig");
const delay = @import("delay.zig");

const caps = remoo.term.caps;
const Renderer = remoo.render.Renderer;
const scale = remoo.render.scale;
const Io = std.Io;

pub const std_options: std.Options = .{
    .log_level = .debug,
    .logFn = remoo.log.logFn,
};

pub const panic = std.debug.FullPanic(panicRestoring);

fn panicRestoring(msg: []const u8, first_trace_addr: ?usize) noreturn {
    remoo.term.session.restore();
    std.debug.defaultPanic(msg, first_trace_addr);
}

const usage_text =
    \\usage: remoo-bench encode [options]
    \\       remoo-bench live [options]
    \\       remoo-bench wake [options]
    \\       remoo-bench control [options]
    \\       remoo-bench memory [options]
    \\       remoo-bench delay [options]
    \\
    \\common:
    \\  --source <s>        scroll (default), sprites, noise or testcore
    \\  --size <WxH>        synthetic scene size (default 256x224; testcore is 256x224)
    \\  --cells <CxR>       draw into CxR cells (encode default 128x56 at 10x20 px
    \\                      cells; live default: the whole window)
    \\  --out <file>        also write results as JSON lines to <file>
    \\  --log-file <file>   log here instead of remoo's log directory
    \\
    \\encode and live, kitty only:
    \\  --filter <f>        smooth (default), sharp or nearest
    \\  --scale <s>         fill (default), auto or 1x to 9x
    \\  --factors <XxY>     sharp at these factors, whatever fits and without a cap
    \\  --aspect <a>        picture width / height (default: the frame's; SNES is 1.306)
    \\
    \\encode:
    \\  --frames <n>        frames per backend/transport (default 600)
    \\
    \\live:
    \\  --duration <s>      seconds (default 10)
    \\  --fps <n>           pacing; 0 = unpaced (default 60)
    \\  --renderer <name>   kitty, halfblock, ascii or auto (default)
    \\  --transport <t>     kitty: shm, file or zlib first (default: detected order),
    \\                      or inline: zlib as where shm and file don't work
    \\  --max-inflight <n>  unacknowledged frames before the writer waits (default 8)
    \\  --term-pid <pid>    terminal process for CPU sampling (repeatable; macOS)
    \\
    \\wake:
    \\  --waits <n>         deadlines to wait for (default 500)
    \\  --interval-ms <ms>  time to each deadline (default 5)
    \\
    \\control:
    \\  --frames <n>        frames per throughput run (default 20000)
    \\  --rounds <n>        times each case is run (default 5)
    \\  --duration <s>      seconds per side-by-side, idle and watched measurement (default 3)
    \\
    \\memory:
    \\  --rounds <n>        times each read is measured (default 5)
    \\
    \\delay (POSIX):
    \\  --remoo <path>      the remoo to measure (default: the one built with this bench)
    \\  --through <cmd>     play (default), or attach: a client of a detached session
    \\  --input <i>         key (default), or gamepad: a virtual one, polled like a real one
    \\  --rounds <n>        runs without and with audio, in turn (default 5)
    \\  --presses <n>       presses per run (default 100)
    \\  --audio <a>         both (default), on or off; on also counts restarts of the sound
    \\  --buffer-ms <n>     audio.buffer_ms for the runs with audio (1-200)
    \\  --period-ms <n>     audio.period_ms for the runs with audio (1-20)
    \\
    \\Ctrl-C or q stops a live run; a second Ctrl-C exits at once.
    \\
;

const Mode = enum { encode, live, wake, control, memory, delay };

const Options = struct {
    mode: Mode,
    source: scene.Source = .scroll,
    size: [2]u32 = .{ 256, 224 },
    cells: ?[2]u32 = null,
    out: ?[]const u8 = null,
    log_file: ?[]const u8 = null,
    frames: ?u32 = null,
    rounds: u32 = 5,
    duration_s: ?f64 = null,
    fps: f64 = 60,
    renderer: ?caps.Backend = null,
    transport: ?live.Route = null,
    look: scale.Look = .{ .filter = .smooth },
    factors: ?[2]u32 = null,
    aspect: ?f32 = null,
    max_inflight: u32 = 8,
    waits: u32 = 500,
    presses: u32 = 100,
    remoo: ?[:0]const u8 = null,
    through: delay.Through = .play,
    input: delay.Input = .key,
    audio: delay.Audio = .both,
    buffer_ms: ?u8 = null,
    period_ms: ?u8 = null,
    interval_ms: f64 = 5,
    term_pids: [8]i32 = undefined,
    term_pid_count: usize = 0,
};

fn parseDims(s: []const u8) ?[2]u32 {
    const x = std.mem.findScalar(u8, s, 'x') orelse return null;
    const a = std.fmt.parseInt(u32, s[0..x], 10) catch return null;
    const b = std.fmt.parseInt(u32, s[x + 1 ..], 10) catch return null;
    if (a == 0 or b == 0 or a > 8192 or b > 8192) return null;
    return .{ a, b };
}

fn parse(args: []const [:0]const u8, err_buf: []u8) union(enum) { ok: Options, err: []const u8, help } {
    if (args.len == 0) return .{ .err = "missing mode (encode, live, wake, control, memory or delay)" };
    if (std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "-h")) return .help;
    var o: Options = .{ .mode = std.meta.stringToEnum(Mode, args[0]) orelse
        return .{ .err = std.mem.print(err_buf, "unknown mode '{s}'", .{args[0]}) catch "unknown mode" } };
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) return .help;
        if (i + 1 >= args.len) return .{ .err = std.mem.print(err_buf, "unknown option or missing value: {s}", .{a}) catch "bad option" };
        const v = args[i + 1];
        i += 1;
        const bad: @TypeOf(parse(args, err_buf)) = .{ .err = std.mem.print(err_buf, "invalid value for {s}: {s}", .{ a, v }) catch "invalid value" };
        if (std.mem.eql(u8, a, "--source")) {
            o.source = std.meta.stringToEnum(scene.Source, v) orelse return bad;
        } else if (std.mem.eql(u8, a, "--size")) {
            o.size = parseDims(v) orelse return bad;
        } else if (std.mem.eql(u8, a, "--cells")) {
            o.cells = parseDims(v) orelse return bad;
        } else if (std.mem.eql(u8, a, "--out")) {
            o.out = v;
        } else if (std.mem.eql(u8, a, "--log-file")) {
            o.log_file = v;
        } else if (std.mem.eql(u8, a, "--frames")) {
            o.frames = std.fmt.parseInt(u32, v, 10) catch return bad;
            if (o.frames == 0) return bad;
        } else if (std.mem.eql(u8, a, "--rounds")) {
            o.rounds = std.fmt.parseInt(u32, v, 10) catch return bad;
            if (o.rounds == 0) return bad;
        } else if (std.mem.eql(u8, a, "--duration")) {
            const s = std.fmt.parseFloat(f64, v) catch return bad;
            if (!(s > 0 and s <= 3600)) return bad;
            o.duration_s = s;
        } else if (std.mem.eql(u8, a, "--fps")) {
            o.fps = std.fmt.parseFloat(f64, v) catch return bad;
            if (!(o.fps >= 0 and o.fps <= 10000)) return bad;
        } else if (std.mem.eql(u8, a, "--renderer")) {
            o.renderer = if (std.mem.eql(u8, v, "auto")) null else std.meta.stringToEnum(caps.Backend, v) orelse return bad;
        } else if (std.mem.eql(u8, a, "--transport")) {
            o.transport = std.meta.stringToEnum(live.Route, v) orelse return bad;
        } else if (std.mem.eql(u8, a, "--filter")) {
            o.look.filter = std.meta.stringToEnum(scale.Filter, v) orelse return bad;
        } else if (std.mem.eql(u8, a, "--scale")) {
            o.look.scale = scale.Scale.parse(v) orelse return bad;
        } else if (std.mem.eql(u8, a, "--factors")) {
            o.factors = parseDims(v) orelse return bad;
        } else if (std.mem.eql(u8, a, "--aspect")) {
            o.aspect = std.fmt.parseFloat(f32, v) catch return bad;
            if (!(o.aspect.? > 0 and o.aspect.? <= 100)) return bad;
        } else if (std.mem.eql(u8, a, "--max-inflight")) {
            o.max_inflight = std.fmt.parseInt(u32, v, 10) catch return bad;
            if (o.max_inflight == 0) return bad;
        } else if (std.mem.eql(u8, a, "--waits")) {
            o.waits = std.fmt.parseInt(u32, v, 10) catch return bad;
            if (o.waits == 0) return bad;
        } else if (std.mem.eql(u8, a, "--presses")) {
            o.presses = std.fmt.parseInt(u32, v, 10) catch return bad;
            if (o.presses == 0) return bad;
        } else if (std.mem.eql(u8, a, "--remoo")) {
            o.remoo = v;
        } else if (std.mem.eql(u8, a, "--through")) {
            o.through = std.meta.stringToEnum(delay.Through, v) orelse return bad;
        } else if (std.mem.eql(u8, a, "--input")) {
            o.input = std.meta.stringToEnum(delay.Input, v) orelse return bad;
        } else if (std.mem.eql(u8, a, "--audio")) {
            o.audio = std.meta.stringToEnum(delay.Audio, v) orelse return bad;
        } else if (std.mem.eql(u8, a, "--buffer-ms")) {
            o.buffer_ms = std.fmt.parseInt(u8, v, 10) catch return bad;
            if (o.buffer_ms.? < 1 or o.buffer_ms.? > 200) return bad;
        } else if (std.mem.eql(u8, a, "--period-ms")) {
            o.period_ms = std.fmt.parseInt(u8, v, 10) catch return bad;
            if (o.period_ms.? < 1 or o.period_ms.? > 20) return bad;
        } else if (std.mem.eql(u8, a, "--interval-ms")) {
            o.interval_ms = std.fmt.parseFloat(f64, v) catch return bad;
            if (!(o.interval_ms > 0 and o.interval_ms <= 1000)) return bad;
        } else if (std.mem.eql(u8, a, "--term-pid")) {
            if (o.term_pid_count == o.term_pids.len) return bad;
            o.term_pids[o.term_pid_count] = std.fmt.parseInt(i32, v, 10) catch return bad;
            o.term_pid_count += 1;
        } else return .{ .err = std.mem.print(err_buf, "unknown option: {s}", .{a}) catch "unknown option" };
    }
    if (o.factors != null) o.look.filter = .sharp;
    return .{ .ok = o };
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var stdout_buf: [4096]u8 = undefined;
    var stdout_fw: Io.File.Writer = .initStreaming(.stdout(), io, &stdout_buf);
    const stdout = &stdout_fw.interface;
    var stderr_buf: [512]u8 = undefined;
    var stderr_fw: Io.File.Writer = .initStreaming(.stderr(), io, &stderr_buf);
    const stderr = &stderr_fw.interface;

    var err_buf: [256]u8 = undefined;
    const opts = switch (parse(args[1..], &err_buf)) {
        .ok => |o| o,
        .help => {
            try stdout.writeAll(usage_text);
            try stdout.flush();
            return 0;
        },
        .err => |e| {
            try stderr.print("remoo-bench: {s}\n\n{s}", .{ e, usage_text });
            try stderr.flush();
            return 2;
        },
    };

    const log_dir: ?[]const u8 = remoo.fs.dirs.logDir(arena, builtin.os.tag, remoo.fs.dirs.envFromProcess(init.environ_map)) catch null;
    remoo.log.init(gpa, io, .{ .level = .debug, .log_file = opts.log_file, .log_dir = log_dir }) catch |err| {
        try stderr.print("remoo-bench: warning: logging disabled: {t}\n", .{err});
        try stderr.flush();
    };
    defer remoo.log.deinit();
    std.log.info("remoo-bench ({s}) args: {f}", .{ bench_options.optimize, std.json.fmt(args[1..], .{}) });

    if (opts.mode == .wake) {
        const res = try wake.run(gpa, io, opts.waits, @intFromFloat(opts.interval_ms * std.time.ns_per_ms));
        std.log.info("wake: {f}", .{std.json.fmt(res, .{})});
        try wake.printSummary(stdout, res);
        try stdout.flush();
        if (opts.out) |path| {
            const f = try Io.Dir.cwd().createFile(io, path, .{});
            defer f.close(io);
            var buf: [1024]u8 = undefined;
            var fw = f.writer(io, &buf);
            try writeLine(&fw.interface, res);
        }
        return 0;
    }

    if (opts.mode == .control) {
        const file: ?Io.File = if (opts.out) |path| try Io.Dir.cwd().createFile(io, path, .{}) else null;
        defer if (file) |f| f.close(io);
        var buf: [1024]u8 = undefined;
        var fw: ?Io.File.Writer = if (file) |f| f.writer(io, &buf) else null;
        var o: control.Options = .{ .rounds = opts.rounds };
        if (opts.duration_s) |s| o.duration_s = s;
        if (opts.frames) |n| o.frames = n;
        control.run(gpa, io, init.environ_map, o, stdout, if (fw) |*w| &w.interface else null) catch |err| {
            try stdout.flush();
            try stderr.print("remoo-bench: control: {t} (see the log)\n", .{err});
            try stderr.flush();
            return 1;
        };
        try stdout.flush();
        return 0;
    }

    if (opts.mode == .memory) {
        const file: ?Io.File = if (opts.out) |path| try Io.Dir.cwd().createFile(io, path, .{}) else null;
        defer if (file) |f| f.close(io);
        var buf: [1024]u8 = undefined;
        var fw: ?Io.File.Writer = if (file) |f| f.writer(io, &buf) else null;
        try memory.run(gpa, io, opts.rounds, 50 * std.time.ns_per_ms, stdout, if (fw) |*w| &w.interface else null);
        return 0;
    }

    if (opts.mode == .delay) {
        const file: ?Io.File = if (opts.out) |path| try Io.Dir.cwd().createFile(io, path, .{}) else null;
        defer if (file) |f| f.close(io);
        var buf: [1024]u8 = undefined;
        var fw: ?Io.File.Writer = if (file) |f| f.writer(io, &buf) else null;
        delay.run(gpa, io, .{
            .remoo = opts.remoo,
            .through = opts.through,
            .input = opts.input,
            .rounds = opts.rounds,
            .presses = opts.presses,
            .audio = opts.audio,
            .buffer_ms = opts.buffer_ms,
            .period_ms = opts.period_ms,
        }, stdout, if (fw) |*w| &w.interface else null) catch |err| {
            try stdout.flush();
            try stderr.print("remoo-bench: delay: {t} (see the log)\n", .{err});
            try stderr.flush();
            return 1;
        };
        try stdout.flush();
        return 0;
    }

    var loop = switch (opts.source) {
        .testcore => scene.Loop.initTestCore(gpa, io, .{
            .core_path = bench_options.test_core_path,
            .rom_path = bench_options.testcore_rom,
            .scratch_dir = remoo.term.kitty_objects.defaultTmpDir(),
        }) catch |err| {
            try stderr.print("remoo-bench: could not run the test core: {t} (see the log)\n", .{err});
            try stderr.flush();
            return 1;
        },
        else => try scene.Loop.initScene(gpa, opts.source, opts.size[0], opts.size[1]),
    };
    defer loop.deinit(gpa);

    const out_file: ?Io.File = if (opts.out) |path| Io.Dir.cwd().createFile(io, path, .{}) catch |err| {
        try stderr.print("remoo-bench: could not create {s}: {t}\n", .{ path, err });
        try stderr.flush();
        return 1;
    } else null;
    defer if (out_file) |f| f.close(io);
    var out_buf: [4096]u8 = undefined;
    var out_fw: ?Io.File.Writer = if (out_file) |f| f.writer(io, &out_buf) else null;
    const jw: ?*Io.Writer = if (out_fw) |*fw| &fw.interface else null;

    switch (opts.mode) {
        .encode => {
            try encode(gpa, io, &loop, opts, stdout, jw);
            try stdout.flush();
            if (jw) |w| try w.flush();
            return 0;
        },
        .live => {
            const res = live.run(gpa, arena, io, init.environ_map, .{
                .loop = &loop,
                .source = opts.source,
                .duration_s = opts.duration_s orelse 10,
                .fps = opts.fps,
                .renderer = opts.renderer,
                .transport = opts.transport,
                .look = opts.look,
                .factors = opts.factors,
                .aspect = opts.aspect,
                .cells = opts.cells,
                .max_inflight = opts.max_inflight,
                .term_pids = opts.term_pids[0..opts.term_pid_count],
            }, bench_options.optimize) catch |err| {
                const e: anyerror = err;
                if (e == error.NotATerminal) {
                    try stderr.writeAll("remoo-bench: live needs a terminal on stdin and stdout (POSIX)\n");
                } else try stderr.print("remoo-bench: live: {t} (see the log)\n", .{e});
                try stderr.flush();
                return if (e == error.Interrupted) 130 else 1;
            };
            std.log.info("live: {f}", .{std.json.fmt(res, .{})});
            try live.printSummary(stdout, res);
            try stdout.flush();
            if (jw) |w| try writeLine(w, res);
            return switch (res.status) {
                .interrupted => 130,
                .failed => 1,
                .ok => if (res.pass) 0 else 1,
            };
        },
        .wake, .control, .memory, .delay => unreachable,
    }
}

fn writeLine(w: *Io.Writer, value: anytype) !void {
    try std.json.Stringify.value(value, .{}, w);
    try w.writeByte('\n');
    try w.flush();
}

const EncodeResult = struct {
    type: []const u8 = "encode",
    optimize: []const u8 = bench_options.optimize,
    source: scene.Source,
    frame_w: u32,
    frame_h: u32,
    backend: caps.Backend,
    transport: ?live.Route,
    filter: scale.Filter,
    scale: []const u8,
    factors: ?[2]u32,
    aspect: ?f32,
    upload: ?live.Upload,
    ascii_color: ?caps.AsciiColor,
    rect_cols: u32,
    rect_rows: u32,
    cell_px: caps.CellPx,
    frames: u32,
    ms_per_frame: f64,
    max_ms: f64,
    bytes_per_frame: f64,
    fell_back: bool,
};

const EncodeCase = struct { backend: caps.Backend, transport: ?live.Route = null, ascii_color: caps.AsciiColor = .truecolor };

const encode_cases = [_]EncodeCase{
    .{ .backend = .kitty, .transport = .shm },
    .{ .backend = .kitty, .transport = .file },
    .{ .backend = .kitty, .transport = .zlib },
    .{ .backend = .kitty, .transport = .@"inline" },
    .{ .backend = .halfblock },
    .{ .backend = .ascii, .ascii_color = .truecolor },
    .{ .backend = .ascii, .ascii_color = .ansi256 },
    .{ .backend = .ascii, .ascii_color = .none },
};

fn target(c: EncodeCase, enlarged: bool) ?f64 {
    if (c.backend != .kitty) return null;
    return switch (c.transport.?) {
        .shm => if (enlarged) null else 0.5,
        .zlib => if (enlarged) 1 else 2.5,
        .file, .@"inline" => null,
    };
}

fn nowNs(io: Io) i96 {
    return Io.Clock.awake.now(io).nanoseconds;
}

fn encode(gpa: std.mem.Allocator, io: Io, loop: *const scene.Loop, opts: Options, out: *Io.Writer, jw: ?*Io.Writer) !void {
    const cells = opts.cells orelse .{ 128, 56 };
    const frames = opts.frames orelse 600;
    const rect: Renderer.Rect = .{ .col = 1, .row = 1, .cols = cells[0], .rows = cells[1] };
    const cell_px: caps.CellPx = .{ .w = 10, .h = 20 };
    try out.print("remoo-bench encode ({s}): {t} {d}x{d}, {d} frames into {d}x{d} cells at {d}x{d} px\n\n", .{
        bench_options.optimize, opts.source, loop.width, loop.height, frames, rect.cols, rect.rows, cell_px.w, cell_px.h,
    });
    try out.print("{s:<10} {s:<10} {s:>9} {s:>9} {s:>12}  {s}\n", .{ "backend", "variant", "ms/frame", "max ms", "bytes/frame", "target" });
    var scale_buf: [8]u8 = undefined;
    const scale_name = try std.mem.print(&scale_buf, "{f}", .{opts.look.scale});

    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    for (encode_cases) |c| {
        if (c.transport) |t| if (t.first() != .zlib and !remoo.render.kitty.posix) continue;
        const choice: caps.Choice = .{
            .backend = c.backend,
            .transports = if (c.transport) |t| t.order(.init(&.{.shm})) else .init(&.{.zlib}),
            .ascii_color = c.ascii_color,
            .cell_px = cell_px,
        };
        var r: Renderer = try .init(gpa, io, choice, .{ .kitty = .{ .prefix = "remoo-bench", .factors = opts.factors } });
        defer r.deinit();
        r.setLook(opts.look);
        const upload = live.uploadOf(&r, loop.frame(0), rect, opts.aspect);

        aw.clearRetainingCapacity();
        _ = try r.present(&aw.writer, loop.frame(0), rect, .{ .aspect = opts.aspect });
        reapAll(&r);

        var total_ns: i96 = 0;
        var max_ns: i96 = 0;
        var bytes: u64 = 0;
        for (1..frames + 1) |i| {
            aw.clearRetainingCapacity();
            const t0 = nowNs(io);
            _ = try r.present(&aw.writer, loop.frame(i), rect, .{ .aspect = opts.aspect });
            const dt = nowNs(io) - t0;
            total_ns += dt;
            max_ns = @max(max_ns, dt);
            bytes += aw.written().len;
            reapAll(&r);
        }
        const fell_back = if (r.impl == .kitty) r.impl.kitty.transport() != c.transport.?.first() else false;

        const n: f64 = @floatFromInt(frames);
        const res: EncodeResult = .{
            .source = opts.source,
            .frame_w = loop.width,
            .frame_h = loop.height,
            .backend = c.backend,
            .transport = c.transport,
            .filter = opts.look.filter,
            .scale = scale_name,
            .factors = opts.factors,
            .aspect = opts.aspect,
            .upload = upload,
            .ascii_color = if (c.backend == .ascii) c.ascii_color else null,
            .rect_cols = rect.cols,
            .rect_rows = rect.rows,
            .cell_px = cell_px,
            .frames = frames,
            .ms_per_frame = @as(f64, @floatFromInt(total_ns)) / n / std.time.ns_per_ms,
            .max_ms = @as(f64, @floatFromInt(max_ns)) / std.time.ns_per_ms,
            .bytes_per_frame = @as(f64, @floatFromInt(bytes)) / n,
            .fell_back = fell_back,
        };
        std.log.info("encode: {f}", .{std.json.fmt(res, .{})});
        if (jw) |w| try writeLine(w, res);

        var tbuf: [32]u8 = undefined;
        const enlarged = if (upload) |u| u.w != loop.width or u.h != loop.height else false;
        const tgt = if (target(c, enlarged)) |t|
            std.mem.print(&tbuf, "<= {d} ms: {s}", .{ t, if (res.ms_per_frame <= t) "ok" else "MISS" }) catch ""
        else
            "-";
        const variant = if (c.transport) |t| @tagName(t) else if (c.backend == .ascii) @tagName(c.ascii_color) else "truecolor";
        try out.print("{s:<10} {s:<10} {d:>9.3} {d:>9.3} {d:>12.0}  {s}{s}", .{
            @tagName(c.backend), variant, res.ms_per_frame, res.max_ms, res.bytes_per_frame, tgt, if (fell_back) "  (fell back to zlib)" else "",
        });
        if (upload) |u| try out.print("  {d}x{d} px", .{ u.w, u.h });
        try out.writeByte('\n');
    }
}

fn reapAll(r: *Renderer) void {
    if (r.impl == .kitty and remoo.render.kitty.posix) r.impl.kitty.reap(std.math.maxInt(i96));
}

test {
    _ = scene;
    _ = @import("stats.zig");
    _ = @import("procstat.zig");
    _ = live;
    _ = wake;
    _ = control;
    _ = memory;
    _ = delay;
}

const testing = std.testing;

test "parse: modes, options and errors" {
    var buf: [256]u8 = undefined;
    const a = parse(&.{ "encode", "--frames", "10", "--source", "testcore", "--cells", "80x24" }, &buf).ok;
    try testing.expectEqual(Mode.encode, a.mode);
    try testing.expectEqual(10, a.frames.?);
    try testing.expectEqual(scene.Source.testcore, a.source);
    try testing.expectEqual([2]u32{ 80, 24 }, a.cells.?);

    const b = parse(&.{ "live", "--renderer", "kitty", "--transport", "shm", "--fps", "0", "--term-pid", "42" }, &buf).ok;
    try testing.expectEqual(caps.Backend.kitty, b.renderer.?);
    try testing.expectEqual(live.Route.shm, b.transport.?);
    try testing.expectEqual(@as(f64, 0), b.fps);
    try testing.expectEqualSlices(i32, &.{42}, b.term_pids[0..b.term_pid_count]);
    try testing.expectEqual(@as(?caps.Backend, null), parse(&.{ "live", "--renderer", "auto" }, &buf).ok.renderer);

    const look = parse(&.{ "encode", "--filter", "nearest", "--scale", "3x", "--aspect", "1.306", "--transport", "inline" }, &buf).ok;
    try testing.expectEqual(scale.Look{ .filter = .nearest, .scale = .{ .times = 3 } }, look.look);
    try testing.expectEqual(@as(f32, 1.306), look.aspect.?);
    try testing.expectEqual(live.Route.@"inline", look.transport.?);
    const forced = parse(&.{ "live", "--factors", "11x9" }, &buf).ok;
    try testing.expectEqual([2]u32{ 11, 9 }, forced.factors.?);
    try testing.expectEqual(scale.Filter.sharp, forced.look.filter);
    try testing.expect(parse(&.{ "live", "--scale", "10x" }, &buf) == .err);
    try testing.expect(parse(&.{ "live", "--aspect", "0" }, &buf) == .err);

    const d = parse(&.{ "control", "--rounds", "3", "--duration", "2" }, &buf).ok;
    try testing.expectEqual(3, d.rounds);
    try testing.expectEqual(null, d.frames);

    const e = parse(&.{ "delay", "--presses", "20", "--remoo", "/x/remoo" }, &buf).ok;
    try testing.expectEqual(20, e.presses);
    try testing.expectEqualStrings("/x/remoo", e.remoo.?);
    try testing.expectEqual(delay.Through.play, e.through);
    try testing.expectEqual(delay.Through.attach, parse(&.{ "delay", "--through", "attach" }, &buf).ok.through);
    try testing.expect(parse(&.{ "delay", "--through", "run" }, &buf) == .err);
    try testing.expectEqual(delay.Input.key, e.input);
    try testing.expectEqual(delay.Input.gamepad, parse(&.{ "delay", "--input", "gamepad" }, &buf).ok.input);
    try testing.expect(parse(&.{ "delay", "--input", "mouse" }, &buf) == .err);

    try testing.expect(parse(&.{}, &buf) == .err);
    try testing.expect(parse(&.{ "delay", "--presses", "0" }, &buf) == .err);
    try testing.expect(parse(&.{ "control", "--rounds", "0" }, &buf) == .err);
    try testing.expect(parse(&.{"draw"}, &buf) == .err);
    try testing.expect(parse(&.{ "encode", "--frames" }, &buf) == .err);
    try testing.expect(parse(&.{ "encode", "--frames", "0" }, &buf) == .err);
    try testing.expect(parse(&.{ "encode", "--size", "256" }, &buf) == .err);
    try testing.expect(parse(&.{ "live", "--bogus", "1" }, &buf) == .err);
    try testing.expect(parse(&.{ "encode", "--help" }, &buf) == .help);
}

test "encode smoke: every case runs and writes bytes" {
    const gpa = testing.allocator;
    var loop = try scene.Loop.initScene(gpa, .sprites, 64, 56);
    defer loop.deinit(gpa);
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var jaw: Io.Writer.Allocating = .init(gpa);
    defer jaw.deinit();
    try encode(gpa, testing.io, &loop, .{ .mode = .encode, .frames = 3, .cells = .{ 32, 14 } }, &aw.writer, &jaw.writer);
    var lines = std.mem.tokenizeScalar(u8, jaw.written(), '\n');
    var n: usize = 0;
    while (lines.next()) |line| : (n += 1) {
        const parsed = try std.json.parseFromSlice(struct { bytes_per_frame: f64, fell_back: bool }, gpa, line, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        try testing.expect(parsed.value.bytes_per_frame > 0);
        try testing.expect(!parsed.value.fell_back);
    }
    try testing.expectEqual(if (remoo.render.kitty.posix) encode_cases.len else encode_cases.len - 2, n);
}
