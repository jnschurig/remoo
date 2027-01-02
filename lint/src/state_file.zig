const std = @import("std");
const Io = std.Io;
const Token = std.zig.Token;
const tracked = @import("tracked.zig");

const file_names = [_][]const u8{ "state.json", "state.lock" };

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();

    var stderr_buffer: [4096]u8 = undefined;
    var stderr_file: Io.File.Writer = .initStreaming(.stderr(), io, &stderr_buffer);
    const stderr = &stderr_file.interface;

    var failures: usize = 0;
    var paths = try tracked.files(io, arena);
    while (paths.next()) |path| {
        if (!applies(path)) continue;
        const source = try tracked.read(io, arena, path) orelse continue;
        for (try check(arena, source)) |line| {
            try stderr.print("{s}:{d}: only src/state/ may name or open the state file\n", .{ path, line });
            failures += 1;
        }
    }

    try stderr.flush();
    return if (failures == 0) 0 else 1;
}

fn applies(path: []const u8) bool {
    if (!std.mem.endsWith(u8, path, ".zig")) return false;
    for ([_][]const u8{ "src/state/", "lint/" }) |allowed| if (std.mem.startsWith(u8, path, allowed)) return false;
    return true;
}

fn check(arena: std.mem.Allocator, source: []const u8) ![]const usize {
    var lines: std.ArrayList(usize) = .empty;
    const text = try arena.dupeSentinel(u8, source, 0);
    var tokenizer: std.zig.Tokenizer = .init(text);
    var before: [2]Token = @splat(.{ .tag = .invalid, .loc = .{ .start = 0, .end = 0 } });
    while (true) {
        const token = tokenizer.next();
        if (token.tag == .eof) return lines.items;
        const bytes = text[token.loc.start..token.loc.end];
        const found = switch (token.tag) {
            .string_literal, .multiline_string_literal_line => namesFile(bytes),
            .identifier => std.mem.eql(u8, bytes, "stateDir") and before[1].tag == .period and
                (before[0].tag == .r_paren or std.mem.eql(u8, text[before[0].loc.start..before[0].loc.end], "dirs")),
            else => false,
        };
        if (found) try lines.append(arena, std.mem.countScalar(u8, text[0..token.loc.start], '\n') + 1);
        before = .{ before[1], token };
    }
}

fn namesFile(literal: []const u8) bool {
    for (file_names) |name| if (std.mem.find(u8, literal, name) != null) return true;
    return false;
}

const testing = std.testing;

fn expectLines(want: []const usize, source: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualSlices(usize, want, try check(arena.allocator(), source));
}

test "the state file's names in strings, and the state directory" {
    try expectLines(&.{1}, "const a = \"state.json\";");
    try expectLines(&.{2}, "\nconst a = \"x/browser-state.json\";");
    try expectLines(&.{ 2, 3 }, "const a =\n    \\\\state.lock\n    \\\\see state.json\n;");
    try expectLines(&.{2}, "const dirs = @import(\"fs/dirs.zig\");\nconst p = try dirs.stateDir(gpa, os, env);");
    try expectLines(&.{1}, "const stateDir = @import(\"fs/dirs.zig\").stateDir;");
}

test "other names are allowed" {
    try expectLines(&.{}, "const a = app.state.json;");
    try expectLines(&.{}, "const d = rom.stateDir(&buf, which);\nconst e = s.rom.stateDir(&buf, which);");
    try expectLines(&.{}, "pub fn stateDir(gpa: Allocator) void {}");
    try expectLines(&.{}, "const p = dirs.dataDir(gpa, os, env);");
}

test "only Zig files outside src/state/ are checked" {
    try testing.expect(applies("src/main.zig"));
    try testing.expect(applies("bench/a.zig"));
    try testing.expect(applies("src/statement.zig"));
    try testing.expect(!applies("src/state/Store.zig"));
    try testing.expect(!applies("lint/src/state_file.zig"));
    try testing.expect(!applies("README.md"));
}
