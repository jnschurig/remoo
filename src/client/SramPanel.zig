const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const time = @import("../time.zig");
const dirs = @import("../fs/dirs.zig");
const keys = @import("../term/keys.zig");
const text = @import("../term/text.zig");
const common = @import("../ui/common.zig");
const leader = @import("../ui/leader.zig");
const panel = @import("../ui/panel.zig");
const Listing = @import("../browse/Listing.zig");
const Reader = @import("../browse/Reader.zig");
const SramPrompt = @import("../saves/SramPrompt.zig");
const View = @import("../saves/SramPromptView.zig");

const log = std.log.scoped(.saves);

const SramPanel = @This();

const poll_ns: i96 = 20 * std.time.ns_per_ms;
const slow_ns: i96 = 250 * std.time.ns_per_ms;

pub const Did = struct {
    closed: bool = false,
    handoff: ?keys.Event = null,
    @"export": ?SramPrompt.Export = null,
    import: ?[]const u8 = null,
};

prompt: SramPrompt,
view: View,
reader: Reader,
fx: SramPrompt.Effects = .{},
dirty: bool = false,
read_since: ?i96 = null,

pub fn init(gpa: Allocator, io: Io, env: ?dirs.Env, lead: leader.Key, frame: panel.Frame) SramPanel {
    const os = builtin.os.tag;
    return .{
        .prompt = .init(gpa, .{ .leader = lead, .home = if (env) |e| dirs.homeDir(os, e) else null, .os = os }),
        .view = .init(frame),
        .reader = .init(io, std.heap.smp_allocator),
    };
}

pub fn deinit(p: *SramPanel) void {
    p.prompt.deinit();
    p.reader.deinit();
}

pub fn isOpen(p: *const SramPanel) bool {
    return p.prompt.is_open;
}

pub fn open(p: *SramPanel, mode: common.StateDir, file: []const u8, game: []const u8) Allocator.Error!void {
    p.fx.clear();
    p.view.game = game;
    try p.prompt.open(mode, file, &p.fx);
    _ = try p.apply();
}

pub fn close(p: *SramPanel) void {
    if (!p.isOpen()) return;
    p.fx.clear();
    p.prompt.close(&p.fx);
    p.reader.abandon();
}

pub fn handle(p: *SramPanel, in: keys.Input) Allocator.Error!Did {
    p.fx.clear();
    try p.prompt.handle(in, &p.fx);
    return p.apply();
}

pub fn exists(p: *SramPanel) void {
    p.fx.clear();
    p.prompt.exists(&p.fx);
    p.dirty = true;
}

pub fn failed(p: *SramPanel, why: []const u8) Allocator.Error!void {
    p.fx.clear();
    try p.prompt.failed(why, &p.fx);
    p.dirty = true;
}

pub fn tick(p: *SramPanel, now: i96) Allocator.Error!void {
    p.fx.clear();
    switch (p.reader.poll()) {
        .idle => {},
        .reading => {
            const since = p.read_since orelse now;
            p.read_since = since;
            if (now >= since + slow_ns and !p.view.reading) {
                p.view.reading = true;
                p.dirty = true;
            }
        },
        .done => |l| {
            var listing = l;
            defer listing.deinit();
            try p.prompt.listingReady(&listing, &p.fx);
        },
        .failed => |err| try p.prompt.readFailed(Listing.reason(err), &p.fx),
    }
    _ = try p.apply();
}

pub fn nextDeadline(p: *const SramPanel, now: i96) ?i96 {
    return if (p.reader.current != null) now + poll_ns else null;
}

fn apply(p: *SramPanel) Allocator.Error!Did {
    var did: Did = .{};
    var i: usize = 0;
    while (i < p.fx.len) : (i += 1) switch (p.fx.buf[i]) {
        .redraw => p.dirty = true,
        .read_dir => |dir| try p.read(dir),
        .abandon_read => p.reader.abandon(),
        .@"export" => |e| did.@"export" = e,
        .import => |file| did.import = file,
        .closed => did.closed = true,
        .handoff => |e| did.handoff = e,
    };
    return did;
}

fn read(p: *SramPanel, dir: []const u8) Allocator.Error!void {
    p.read_since = null;
    p.view.reading = false;
    const started = p.reader.start(dir, .{ .include_hidden = true, .all_files = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.err("cannot start a reader thread for {f}: {t}", .{ text.escaped(dir), err });
            return p.prompt.readFailed(Listing.reason(err), &p.fx);
        },
    };
    if (started == .busy) try p.prompt.readFailed("still reading another directory", &p.fx);
}
