const std = @import("std");
const builtin = @import("builtin");
const remoo = @import("remoo");
const bench_options = @import("bench_options");
const testcore = @import("testcore_spec");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const c = std.c;
const ms = std.time.ns_per_ms;

const pad_name = "Bench Pad";
const frame_ns = std.time.ns_per_s / testcore.fps;
const settle_ns = 3 * frame_ns;
const start_timeout_ns = 30 * std.time.ns_per_s;
const press_timeout_ns = 5 * std.time.ns_per_s;
const retry_ns = 500 * ms;
const warmup = 10;

pub const Through = enum { play, attach };
pub const Audio = enum { both, on, off };
pub const Input = enum {
    key,
    gamepad,

    fn press(i: Input) []const u8 {
        return if (i == .key) "\x1b[108u" else "press 1 east\n";
    }

    fn release(i: Input) []const u8 {
        return if (i == .key) "\x1b[108;1:3u" else "release 1 east\n";
    }
};

pub const Options = struct {
    through: Through = .play,
    input: Input = .key,
    remoo: ?[:0]const u8 = null,
    rounds: u32 = 5,
    presses: u32 = 100,
    audio: Audio = .both,
    buffer_ms: ?u8 = null,
    period_ms: ?u8 = null,
};

pub const Sound = struct {
    device_period_ms: f64,
    device_buffer_ms: f64,
    underruns: u64 = 0,
    overruns: u64 = 0,
    settled: Settled = .{},
    delay_mean_ms: f64 = 0,
    delay_min_ms: f64 = 0,
    delay_max_ms: f64 = 0,
};

pub const Settled = struct {
    seconds: u64 = 0,
    underruns: u64 = 0,
    restarts: ?u64 = null,
};

pub const Result = struct {
    type: []const u8 = "delay",
    optimize: []const u8 = bench_options.optimize,
    through: Through,
    input: Input,
    audio: bool,
    device_opened: bool,
    rounds: u32,
    presses: usize,
    min_ms: f64,
    median_ms: f64,
    p95_ms: f64,
    max_ms: f64,
    round_median_min_ms: f64,
    round_median_max_ms: f64,
    buffer_ms: ?u8 = null,
    period_ms: ?u8 = null,
    sound: ?Sound = null,
};

const flash_text = std.fmt.comptimePrint("\x1b[38;2;{d};{d};{d}m", .{ testcore.flash_rgb[0], testcore.flash_rgb[1], testcore.flash_rgb[2] });

const Scanner = struct {
    matched: usize = 0,

    fn feed(s: *Scanner, bytes: []const u8) bool {
        var found = false;
        for (bytes) |b| {
            if (b != flash_text[s.matched]) s.matched = 0;
            if (b == flash_text[s.matched]) s.matched += 1;
            if (s.matched == flash_text.len) {
                s.matched = 0;
                found = true;
            }
        }
        return found;
    }
};

pub fn run(gpa: Allocator, io: Io, o: Options, out: *Io.Writer, jw: ?*Io.Writer) !void {
    if (builtin.os.tag == .windows) return error.Unsupported;
    const exe = try Io.Dir.cwd().realPathFileAlloc(io, o.remoo orelse bench_options.remoo_exe, gpa);
    defer gpa.free(exe);
    const root = try gpa.print("{s}/remoo-bench-{d}", .{ remoo.term.kitty_objects.defaultTmpDir(), remoo.log.pid() });
    defer gpa.free(root);
    try Io.Dir.cwd().createDirPath(io, root);
    defer Io.Dir.cwd().deleteTree(io, root) catch |err| std.log.warn("cannot remove {s}: {t}", .{ root, err });

    try out.print("remoo-bench delay ({s}): {t} press to drawn frame through '{t}', test core at {d} fps, ascii on a pty, {d} rounds of {d} presses\n\n", .{
        bench_options.optimize, o.input, o.through, testcore.fps, o.rounds, o.presses,
    });
    try out.print("{s:<10} {s:>8} {s:>8} {s:>8} {s:>8}   {s}\n", .{ "ms", "min", "median", "p95", "max", "medians of the rounds" });
    try out.flush();

    const total = @as(usize, o.rounds) * o.presses;
    var samples: [2][]i96 = undefined;
    samples[0] = try gpa.alloc(i96, 2 * total);
    defer gpa.free(samples[0].ptr[0 .. 2 * total]);
    samples[1] = samples[0][total..];
    samples[0] = samples[0][0..total];
    const medians = try gpa.alloc([2]f64, o.rounds);
    defer gpa.free(medians);
    var opened = [2]bool{ true, true };
    var sound: SoundLog = .{};

    for (0..o.rounds) |round| {
        for (0..2) |k| {
            const audio = (round + k) % 2 == 1;
            if (o.audio == (if (audio) Audio.off else Audio.on)) continue;
            const i = @intFromBool(audio);
            const mine = samples[i][round * o.presses ..][0..o.presses];
            opened[i] = try measure(gpa, io, .{
                .exe = exe,
                .root = root,
                .audio = audio,
                .through = o.through,
                .input = o.input,
                .buffer_ms = o.buffer_ms,
                .period_ms = o.period_ms,
                .count_restarts = o.audio == .on,
            }, mine, &sound) and opened[i];
            const sorted = try gpa.dupe(i96, mine);
            defer gpa.free(sorted);
            std.mem.sortUnstable(i96, sorted, {}, std.sort.asc(i96));
            medians[round][i] = toMs(percentile(sorted, 50));
        }
    }

    for (samples, 0..) |s, i| {
        if (o.audio == (if (i == 1) Audio.off else Audio.on)) continue;
        std.mem.sortUnstable(i96, s, {}, std.sort.asc(i96));
        var low = medians[0][i];
        var high = medians[0][i];
        for (medians) |m| {
            low = @min(low, m[i]);
            high = @max(high, m[i]);
        }
        const res: Result = .{
            .through = o.through,
            .input = o.input,
            .audio = i == 1,
            .device_opened = i == 1 and opened[1],
            .rounds = o.rounds,
            .presses = s.len,
            .min_ms = toMs(s[0]),
            .median_ms = toMs(percentile(s, 50)),
            .p95_ms = toMs(percentile(s, 95)),
            .max_ms = toMs(s[s.len - 1]),
            .round_median_min_ms = low,
            .round_median_max_ms = high,
            .buffer_ms = if (i == 1) o.buffer_ms else null,
            .period_ms = if (i == 1) o.period_ms else null,
            .sound = if (i == 1) sound.result(o.audio == .on) else null,
        };
        std.log.info("delay: {f}", .{std.json.fmt(res, .{})});
        try out.print("{s:<10} {d:>8.2} {d:>8.2} {d:>8.2} {d:>8.2}   {d:.2} to {d:.2}{s}\n", .{
            if (res.audio) "audio" else "no audio",                              res.min_ms, res.median_ms, res.p95_ms, res.max_ms, low, high,
            if (res.audio and !res.device_opened) "  (no audio device)" else "",
        });
        if (res.sound) |a| {
            try out.print("{s:<10} {d} underruns, {d} overruns; device period {d:.1} ms", .{ "sound", a.underruns, a.overruns, a.device_period_ms });
            if (a.settled.seconds > 0) try out.print("; settled for {d} s: delay {d:.1} ms ({d:.0} to {d:.0}), {d} underruns", .{
                a.settled.seconds, a.delay_mean_ms, a.delay_min_ms, a.delay_max_ms, a.settled.underruns,
            });
            if (a.settled.restarts) |n| try out.print(", {d} restarts", .{n});
            try out.writeByte('\n');
        }
        if (jw) |w| {
            try std.json.Stringify.value(res, .{}, w);
            try w.writeByte('\n');
            try w.flush();
        }
    }
}

const Target = struct {
    exe: [:0]const u8,
    root: []const u8,
    audio: bool,
    through: Through,
    input: Input,
    buffer_ms: ?u8 = null,
    period_ms: ?u8 = null,
    count_restarts: bool = false,
};

const SoundLog = struct {
    sound: ?Sound = null,
    restarts: u64 = 0,
    delay_sum: f64 = 0,

    const settling = 10;

    fn read(l: *SoundLog, text: []const u8) !void {
        var seconds: usize = 0;
        var before: ?u64 = null;
        var summed = false;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (after(line, "info(audio): opened ")) |rest| {
                if (l.sound == null) l.sound = .{
                    .device_period_ms = try number(f64, rest, " frames (", " ms) x "),
                    .device_buffer_ms = try number(f64, rest, " (buffer ", " ms)"),
                };
            } else if (after(line, "sound starts over: ") != null) {
                if (before != null) l.restarts += 1;
            } else if (after(line, "summary: audio: ")) |rest| {
                const s = if (l.sound) |*s| s else continue;
                const n = try number(u64, rest, " Hz, ", " underruns");
                s.underruns += n;
                if (before) |b| s.settled.underruns += n - b;
                s.overruns += try number(u64, rest, " underruns, ", " overruns");
                summed = true;
            } else if (after(line, "info(play): stats: ")) |rest| {
                const s = if (l.sound) |*s| s else continue;
                if (std.mem.find(u8, rest, "audio ") == null) continue;
                seconds += 1;
                if (seconds < settling) continue;
                if (before == null) {
                    before = try number(u64, rest, " ms · ", " underruns");
                    continue;
                }
                const d = try number(f64, rest, "audio ", " ms");
                s.delay_min_ms = if (s.settled.seconds == 0) d else @min(s.delay_min_ms, d);
                s.delay_max_ms = @max(s.delay_max_ms, d);
                s.settled.seconds += 1;
                l.delay_sum += d;
            }
        }
        if (l.sound != null and !summed) return error.NoAudioSummary;
    }

    fn result(l: *const SoundLog, count_restarts: bool) ?Sound {
        var s = l.sound orelse return null;
        s.delay_mean_ms = l.delay_sum / @as(f64, @floatFromInt(@max(s.settled.seconds, 1)));
        s.settled.restarts = if (count_restarts) l.restarts else null;
        return s;
    }

    fn after(line: []const u8, what: []const u8) ?[]const u8 {
        return line[(std.mem.find(u8, line, what) orelse return null) + what.len ..];
    }

    fn number(T: type, text: []const u8, before: []const u8, behind: []const u8) !T {
        const rest = after(text, before) orelse return error.BadLogLine;
        const digits = rest[0 .. std.mem.find(u8, rest, behind) orelse return error.BadLogLine];
        return if (T == f64) std.fmt.parseFloat(f64, digits) else std.fmt.parseInt(T, digits, 10);
    }
};

fn measure(gpa: Allocator, io: Io, t: Target, out: []i96, sound: *SoundLog) !bool {
    const log_path = try gpa.printSentinel("{s}/remoo.log", .{t.root}, 0);
    defer gpa.free(log_path);
    Io.Dir.cwd().deleteFile(io, log_path) catch |err| if (err != error.FileNotFound) return err;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const session: ?Session = if (t.through == .attach) try .start(arena_state.allocator(), io, t) else null;
    defer if (session) |s| s.end();
    const pads: ?Pads = if (t.input == .gamepad) try .open(gpa, t.root) else null;
    defer if (pads) |p| p.close(gpa);
    var pty: Pty = try .start(gpa, io, t, if (session) |s| s.id else null, log_path, if (pads) |p| p.path else null);
    if (pads) |p| pty.input_fd = p.fd;
    measurePresses(&pty, out) catch |err| {
        pty.end();
        logRun(gpa, io, log_path);
        return err;
    };
    pty.end();
    const text = try Io.Dir.cwd().readFileAlloc(io, log_path, gpa, .limited(16 << 20));
    defer gpa.free(text);
    if (std.mem.find(u8, text, "info(audio): opened ") == null) return false;
    try sound.read(text);
    return true;
}

const Session = struct {
    arena: Allocator,
    io: Io,
    t: Target,
    environ: *const std.process.Environ.Map,
    id: [:0]const u8,

    fn start(arena: Allocator, io: Io, t: Target) !Session {
        const environ = try arena.create(std.process.Environ.Map);
        environ.* = .init(arena);
        try environ.put("REMOO_RUNTIME_DIR", try arena.print("{s}/r", .{t.root}));
        var s: Session = .{ .arena = arena, .io = io, .t = t, .environ = environ, .id = "" };
        const log_path = try arena.print("{s}/session.log", .{t.root});
        const out = try s.remoo(&.{
            "run",    "--headless",               "--detach",                  "--playable",                 "--no-config",
            "--rom",  bench_options.testcore_rom, "--core",                    bench_options.test_core_path, "--log-file",
            log_path, "--option",                 testcore.flash_key ++ "=on", "--option",                   testcore.tone_key ++ "=off",
        });
        s.id = try arena.dupeSentinel(u8, std.mem.trim(u8, out, "\n"), 0);
        return s;
    }

    fn end(s: *const Session) void {
        _ = s.remoo(&.{ "kill", s.id, "--force" }) catch |err| std.log.warn("cannot end session {s}: {t}", .{ s.id, err });
    }

    fn remoo(s: *const Session, args: []const []const u8) ![]const u8 {
        const r = try std.process.run(s.arena, s.io, .{
            .argv = try std.mem.concat(s.arena, []const u8, &.{ &.{s.t.exe}, args }),
            .environ_map = s.environ,
        });
        if (r.term == .exited and r.term.exited == 0) return r.stdout;
        std.log.err("remoo {s} failed: {s}", .{ args[0], r.stderr });
        return error.RemooFailed;
    }
};

fn logRun(gpa: Allocator, io: Io, log_path: []const u8) void {
    const text = Io.Dir.cwd().readFileAlloc(io, log_path, gpa, .limited(16 << 20)) catch |err| {
        std.log.err("the run failed, and its log can't be read: {t}", .{err});
        return;
    };
    defer gpa.free(text);
    std.log.err("the run failed; its log:\n{s}", .{text});
}

const Pads = struct {
    path: [:0]const u8,
    fd: c_int,

    fn open(gpa: Allocator, root: []const u8) !Pads {
        const path = try gpa.printSentinel("{s}/pads", .{root}, 0);
        errdefer gpa.free(path);
        _ = c.unlink(path);
        if (libc.mkfifo(path, 0o600) != 0) return error.FifoFailed;
        const fd = c.open(path, .{ .ACCMODE = .RDWR, .CLOEXEC = true });
        if (fd < 0) return error.FifoFailed;
        errdefer _ = c.close(fd);
        try writeAll(fd, "connect 1 " ++ pad_name ++ "\n");
        return .{ .path = path, .fd = fd };
    }

    fn close(p: Pads, gpa: Allocator) void {
        _ = c.close(p.fd);
        _ = c.unlink(p.path);
        gpa.free(p.path);
    }
};

fn writeAll(fd: c_int, bytes: []const u8) !void {
    if (c.write(fd, bytes.ptr, bytes.len) != @as(isize, @intCast(bytes.len))) return error.WriteFailed;
}

fn measurePresses(pty: *Pty, out: []i96) !void {
    const press = pty.input.press();
    const release = pty.input.release();
    const give_up = pty.now() + start_timeout_ns;
    while (true) {
        pty.scanner = .{};
        try pty.send(press);
        const seen = try pty.drawnBefore(pty.now() + retry_ns);
        try pty.send(release);
        try pty.pause(settle_ns);
        if (seen != null) break;
        if (pty.now() > give_up) return error.NeverDrawn;
    }
    for (0..warmup + out.len) |i| {
        try pty.pause(settle_ns + phase(i));
        pty.scanner = .{};
        const t0 = pty.now();
        try pty.send(press);
        const drawn = try pty.drawnBefore(t0 + press_timeout_ns) orelse return error.PressNotDrawn;
        try pty.send(release);
        if (i >= warmup) out[i - warmup] = drawn - t0;
    }
}

fn phase(i: usize) i96 {
    const golden = 0.6180339887498949;
    return @intFromFloat(@mod(@as(f64, @floatFromInt(i)) * golden, 1) * frame_ns);
}

const libc = struct {
    extern "c" fn posix_openpt(flags: c_int) c_int;
    extern "c" fn mkfifo(path: [*:0]const u8, mode: c.mode_t) c_int;
    extern "c" fn grantpt(fd: c_int) c_int;
    extern "c" fn unlockpt(fd: c_int) c_int;
    extern "c" fn ptsname(fd: c_int) ?[*:0]const u8;
};

const tiocswinsz = if (builtin.os.tag.isDarwin()) @as(c_int, @bitCast(@as(u32, 0x80087467))) else c.T.IOCSWINSZ;

const Pty = struct {
    io: Io,
    master: c_int,
    pid: c.pid_t,
    input: Input,
    input_fd: c_int,
    scanner: Scanner = .{},

    fn start(gpa: Allocator, io: Io, t: Target, session: ?[:0]const u8, log_path: [:0]const u8, pads: ?[:0]const u8) !Pty {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const core = try Io.Dir.cwd().realPathFileAlloc(io, bench_options.test_core_path, arena);
        const rom = try Io.Dir.cwd().realPathFileAlloc(io, bench_options.testcore_rom, arena);
        const what: []const [:0]const u8 = if (session) |id| &.{ "attach", id } else &.{
            "play", rom, "--core", core, "--option", testcore.flash_key ++ "=on", "--option", testcore.tone_key ++ "=off",
        };
        var settings: std.ArrayList([:0]const u8) = .empty;
        if (t.buffer_ms) |v| try settings.appendSlice(arena, &.{ "--audio.buffer_ms", try arena.printSentinel("{d}", .{v}, 0) });
        if (t.period_ms) |v| try settings.appendSlice(arena, &.{ "--audio.period_ms", try arena.printSentinel("{d}", .{v}, 0) });
        if (pads == null) try settings.append(arena, "--no-config") else {
            const config = try arena.printSentinel("{s}/config.lua", .{t.root}, 0);
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = config, .data = "return { controls = { retropad = { { pad = { a = 'east' } } } } }\n" });
            try settings.appendSlice(arena, &.{ "--config", config });
        }
        if (t.count_restarts) try settings.appendSlice(arena, &.{ "--log.level", "debug" });
        const args = try std.mem.concat(arena, [:0]const u8, &.{
            &.{t.exe}, what, &.{ "--renderer", "ascii", "--keyboard", "kitty", "--log-file", log_path }, settings.items,
        });
        const argv = try arena.allocSentinel(?[*:0]const u8, args.len + @intFromBool(!t.audio), null);
        for (args, argv[0..args.len]) |a, *p| p.* = a.ptr;
        if (!t.audio) argv[args.len] = "--no-audio";
        const envp = [_:null]?[*:0]const u8{
            "TERM=xterm-256color",
            "COLORTERM=truecolor",
            (try arena.printSentinel("REMOO_TEST_GAMEPADS={s}", .{pads orelse "none"}, 0)).ptr,
            (try arena.printSentinel("REMOO_RUNTIME_DIR={s}/r", .{t.root}, 0)).ptr,
        };

        const master = libc.posix_openpt(@bitCast(@as(u32, @bitCast(c.O{ .ACCMODE = .RDWR, .NOCTTY = true }))));
        if (master < 0) return error.OpenPtFailed;
        errdefer _ = c.close(master);
        if (libc.grantpt(master) != 0 or libc.unlockpt(master) != 0) return error.PtyFailed;
        const slave = try arena.dupeSentinel(u8, std.mem.span(libc.ptsname(master) orelse return error.PtyFailed), 0);

        const pid = c.fork();
        if (pid < 0) return error.ForkFailed;
        if (pid == 0) {
            _ = c.close(master);
            _ = c.setsid();
            const fd = c.open(slave, .{ .ACCMODE = .RDWR });
            if (fd < 0) c._exit(120);
            const ws: c.winsize = .{ .row = 24, .col = 80, .xpixel = 0, .ypixel = 0 };
            _ = c.ioctl(fd, tiocswinsz, @intFromPtr(&ws));
            if (c.dup2(fd, 0) < 0 or c.dup2(fd, 1) < 0 or c.dup2(fd, 2) < 0) c._exit(121);
            if (fd > 2) _ = c.close(fd);
            _ = c.execve(t.exe, argv.ptr, &envp);
            c._exit(122);
        }
        return .{ .io = io, .master = master, .pid = pid, .input = t.input, .input_fd = master };
    }

    fn end(p: *Pty) void {
        _ = c.kill(p.pid, .TERM);
        const give_up = p.now() + press_timeout_ns;
        var status: c_int = 0;
        while (c.waitpid(p.pid, &status, c.W.NOHANG) == 0) {
            if (p.now() > give_up) {
                std.log.warn("remoo didn't end on SIGTERM; killing it", .{});
                _ = c.kill(p.pid, .KILL);
                _ = c.waitpid(p.pid, &status, 0);
                break;
            }
            _ = p.read(10) catch {
                p.io.sleep(.fromMilliseconds(10), .awake) catch {};
            };
        }
        _ = c.close(p.master);
    }

    fn now(p: *const Pty) i96 {
        return Io.Clock.awake.now(p.io).nanoseconds;
    }

    fn send(p: *Pty, bytes: []const u8) !void {
        try writeAll(p.input_fd, bytes);
    }

    fn read(p: *Pty, timeout_ms: c_int) !bool {
        var fds = [1]c.pollfd{.{ .fd = p.master, .events = c.POLL.IN, .revents = 0 }};
        if (c.poll(&fds, 1, timeout_ms) <= 0) return false;
        var buf: [16384]u8 = undefined;
        const n = c.read(p.master, &buf, buf.len);
        if (n <= 0) return error.Ended;
        return p.scanner.feed(buf[0..@intCast(n)]);
    }

    fn msUntil(p: *const Pty, deadline: i96) c_int {
        return @intCast(@max(0, @divFloor(deadline - p.now() + ms - 1, ms)));
    }

    fn drawnBefore(p: *Pty, deadline: i96) !?i96 {
        while (p.now() < deadline) {
            if (try p.read(p.msUntil(deadline))) return p.now();
        }
        return null;
    }

    fn pause(p: *Pty, ns: i96) !void {
        const until = p.now() + ns;
        while (p.now() < until) {
            const left = until - p.now();
            if (left > ms) {
                _ = try p.read(@intCast(@divFloor(left, ms)));
            } else if (left > 0) try p.io.sleep(.fromNanoseconds(left), .awake);
        }
    }
};

fn percentile(sorted: []const i96, pct: usize) i96 {
    return sorted[(sorted.len * pct + 99) / 100 - 1];
}

fn toMs(ns: i96) f64 {
    return @as(f64, @floatFromInt(ns)) / ms;
}

const testing = std.testing;

test "scanner: the flash color, also split between reads or after a false start" {
    var s: Scanner = .{};
    try testing.expect(!s.feed("\x1b[0m\x1b[4;2H\x1b[38;2;255;255;255m@"));
    try testing.expect(s.feed("\x1b[4;2H" ++ flash_text ++ "+++"));
    try testing.expect(!s.feed("+++\x1b[0m"));
    for (1..flash_text.len) |cut| {
        try testing.expect(!s.feed(flash_text[0..cut]));
        try testing.expect(s.feed(flash_text[cut..]));
    }
    try testing.expect(s.feed("\x1b[38;2;254;1;\x1b" ++ flash_text));
}

test "scanner: a frame that already has the color counts only until it is reset" {
    var s: Scanner = .{};
    try testing.expect(s.feed(flash_text ++ "+++" ++ flash_text[0..5]));
    s = .{};
    try testing.expect(!s.feed(flash_text[5..]));
    try testing.expect(s.feed(flash_text));
}

test "phases spread evenly over a frame, however many there are" {
    for ([_]usize{ 10, 40, 100 }) |n| {
        var quarters: [4]usize = @splat(0);
        for (0..n) |i| quarters[@intCast(@divFloor(phase(i) * 4, frame_ns))] += 1;
        for (quarters) |q| {
            try testing.expect(q + 2 >= n / 4);
            try testing.expect(q <= n / 4 + 2);
        }
    }
}

test "sound log: counters add up over runs, and only settled seconds count" {
    const second = "x info(play): stats: pres 60.0 · audio 9 ms · 3 underruns · 0 overruns\n";
    const settling: [SoundLog.settling][second.len]u8 = @splat(second.*);
    const run_log = "x info(audio): opened Core Audio device A (b): 48000 Hz, period 240 frames (5.0 ms) x 3 (buffer 15.0 ms)\n" ++
        "x debug(play): sound starts over: the buffer ran empty\n" ++ @as(*const [SoundLog.settling * second.len]u8, @ptrCast(&settling)) ++
        \\x info(play): stats: pres 60.0 · audio 30 ms · 3 underruns · 0 overruns
        \\x debug(play): sound starts over: the buffer ran empty
        \\x info(play): stats: pres 60.0 · audio 34 ms · 4 underruns · 0 overruns
        \\x info(play): summary: audio: 48000 Hz, 4 underruns, 2 overruns
    ;
    var l: SoundLog = .{};
    try l.read(run_log);
    try l.read(run_log);
    try testing.expectEqualDeep(Sound{
        .device_period_ms = 5,
        .device_buffer_ms = 15,
        .underruns = 8,
        .overruns = 4,
        .settled = .{ .seconds = 4, .underruns = 2, .restarts = 2 },
        .delay_mean_ms = 32,
        .delay_min_ms = 30,
        .delay_max_ms = 34,
    }, l.result(true).?);
    try testing.expectEqual(null, l.result(false).?.settled.restarts);
    var cut: SoundLog = .{};
    try testing.expectError(error.NoAudioSummary, cut.read(run_log[0..200]));
}

test "percentile uses the nearest rank" {
    const v = [_]i96{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 };
    try testing.expectEqual(5, percentile(&v, 50));
    try testing.expectEqual(10, percentile(&v, 95));
    try testing.expectEqual(7, percentile(&.{7}, 50));
}
