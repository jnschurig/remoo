const std = @import("std");
const Allocator = std.mem.Allocator;
const Os = std.Target.Os.Tag;
const term_text = @import("../term/text.zig");
const pathinput = @import("pathinput.zig");
const Listing = @import("Listing.zig");

const PathPrompt = @This();

pub const no_matches_text = "no matches";

pub const Edit = enum { backspace, clear, delete_word };

pub const Request = struct {
    dir: []u8,
    text: []u8,
    prefix_len: usize,

    pub fn free(r: Request, gpa: Allocator) void {
        gpa.free(r.dir);
        gpa.free(r.text);
    }
};

pub const Candidates = struct { items: []const pathinput.Candidate, current: ?usize };

text: std.ArrayList(u8) = .empty,
cycle: ?pathinput.Cycle = null,
msg: ?[]u8 = null,

pub fn deinit(p: *PathPrompt, gpa: Allocator) void {
    p.edited(gpa);
    p.text.deinit(gpa);
    p.* = undefined;
}

pub fn set(p: *PathPrompt, gpa: Allocator, to: []const u8) Allocator.Error!void {
    p.edited(gpa);
    p.text.clearRetainingCapacity();
    try p.text.appendSlice(gpa, to);
}

pub fn typeChar(p: *PathPrompt, gpa: Allocator, c: u21) Allocator.Error!void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(c, &buf) catch return;
    try p.text.appendSlice(gpa, buf[0..n]);
    p.edited(gpa);
}

pub fn keptBy(edit: Edit, typed: []const u8, os: Os) usize {
    return switch (edit) {
        .backspace => term_text.lastCodePointStart(typed),
        .clear => 0,
        .delete_word => pathinput.deleteWord(typed, os),
    };
}

pub fn apply(p: *PathPrompt, gpa: Allocator, edit: Edit, os: Os) bool {
    const keep = keptBy(edit, p.text.items, os);
    if (keep == p.text.items.len) return false;
    p.text.shrinkRetainingCapacity(keep);
    p.edited(gpa);
    return true;
}

pub fn edited(p: *PathPrompt, gpa: Allocator) void {
    if (p.cycle) |*c| c.deinit(gpa);
    p.cycle = null;
    if (p.msg) |m| gpa.free(m);
    p.msg = null;
}

pub fn say(p: *PathPrompt, gpa: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
    const m = try gpa.print(fmt, args);
    if (p.msg) |old| gpa.free(old);
    p.msg = m;
}

pub fn step(p: *PathPrompt, gpa: Allocator, dir: pathinput.Cycle.Direction) Allocator.Error!bool {
    const c = if (p.cycle) |*c| c else return false;
    if (!c.continues(p.text.items)) return false;
    const t = try c.step(gpa, dir);
    p.text.clearRetainingCapacity();
    try p.text.appendSlice(gpa, t);
    return true;
}

pub fn request(p: *const PathPrompt, gpa: Allocator, base: []const u8, home: ?[]const u8, os: Os) Allocator.Error!Request {
    const cd = try pathinput.completionDir(gpa, p.text.items, base, home, os);
    errdefer gpa.free(cd.dir);
    return .{ .dir = cd.dir, .text = try gpa.dupe(u8, p.text.items), .prefix_len = cd.prefix.len };
}

pub fn complete(p: *PathPrompt, gpa: Allocator, asked: []const u8, prefix_len: usize, listing: *const Listing, os: Os) Allocator.Error!void {
    var c = try pathinput.complete(gpa, asked, asked[asked.len - prefix_len ..], listing, os);
    if (c.candidates.len == 0) {
        c.deinit();
        return p.say(gpa, "{s}", .{no_matches_text});
    }
    p.text.clearRetainingCapacity();
    p.text.appendSlice(gpa, c.text) catch |err| {
        c.deinit();
        return err;
    };
    if (c.candidates.len == 1) return c.deinit();
    p.cycle = .init(c);
}

pub fn candidates(p: *const PathPrompt) ?Candidates {
    const c = p.cycle orelse return null;
    return .{ .items = c.completion.candidates, .current = c.index };
}
