const std = @import("std");
const Allocator = std.mem.Allocator;
const Os = std.Target.Os.Tag;
const fs_path = @import("../fs/path.zig");

const spaces = " \t\r\n";

pub const Word = struct {
    value: []const u8,
    start: usize,
    end: usize,
    home: bool,
    at: bool,
};

pub const Fault = enum {
    unclosed_quote,
    trailing_backslash,

    pub fn message(f: Fault) []const u8 {
        return switch (f) {
            .unclosed_quote => "a quote isn't closed",
            .trailing_backslash => "nothing follows the backslash at the end",
        };
    }
};

pub const Line = struct {
    words: []const Word,
    fault: ?Fault,
};

pub fn split(arena: Allocator, line: []const u8, home: ?[]const u8, os: Os) Allocator.Error!Line {
    var words: std.ArrayList(Word) = .empty;
    var fault: ?Fault = null;
    var i: usize = 0;
    while (std.mem.findNonePos(u8, line, i, spaces)) |start| {
        var value: std.ArrayList(u8) = .empty;
        fault = try readWord(arena, line, start, &i, &value, os);
        const at_home = startsAtHome(line[start..i], os);
        try words.append(arena, .{
            .value = if (at_home) try fs_path.expandHome(arena, value.items, home, os) else value.items,
            .start = start,
            .end = i,
            .home = at_home,
            .at = line[start] == '@',
        });
    }
    return .{ .words = words.items, .fault = fault };
}

fn readWord(
    arena: Allocator,
    line: []const u8,
    start: usize,
    end: *usize,
    value: *std.ArrayList(u8),
    os: Os,
) Allocator.Error!?Fault {
    const escapes = os != .windows;
    var quote_char: ?u8 = null;
    var i = start;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (quote_char) |q| {
            if (c == q) {
                quote_char = null;
                continue;
            }
            if (escapes and q == '"' and c == '\\' and i + 1 < line.len and
                (line[i + 1] == '"' or line[i + 1] == '\\')) i += 1;
        } else if (std.mem.findScalar(u8, spaces, c) != null) {
            break;
        } else if (c == '"' or c == '\'') {
            quote_char = c;
            continue;
        } else if (escapes and c == '\\') {
            i += 1;
            if (i == line.len) {
                end.* = i;
                return .trailing_backslash;
            }
        }
        try value.append(arena, line[i]);
    }
    end.* = i;
    return if (quote_char != null) .unclosed_quote else null;
}

fn startsAtHome(word: []const u8, os: Os) bool {
    if (word.len == 0 or word[0] != '~') return false;
    return word.len == 1 or fs_path.isSeparator(word[1], os);
}

fn isMarked(word: []const u8, os: Os) bool {
    return startsAtHome(word, os) or (word.len > 0 and word[0] == '@');
}

pub fn quote(gpa: Allocator, value: []const u8, home: bool, os: Os) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const kept = if (home) @min(value.len, 2) else 0;
    try out.appendSlice(gpa, value[0..kept]);
    const rest = value[kept..];
    if (value.len == 0) {
        try out.appendSlice(gpa, "\"\"");
    } else if (os == .windows) {
        try quoteWindows(gpa, &out, rest, os);
    } else {
        for (rest, 0..) |c, i| {
            const special = std.mem.findScalar(u8, spaces ++ "\"'\\", c) != null;
            if (special or (i == 0 and !home and isMarked(rest, os))) try out.append(gpa, '\\');
            try out.append(gpa, c);
        }
    }
    return out.toOwnedSlice(gpa);
}

fn quoteWindows(gpa: Allocator, out: *std.ArrayList(u8), rest: []const u8, os: Os) Allocator.Error!void {
    const marked = out.items.len == 0 and isMarked(rest, os);
    if (!marked and std.mem.findAny(u8, rest, spaces ++ "\"'") == null) return out.appendSlice(gpa, rest);
    var i: usize = 0;
    while (i < rest.len) {
        const q: u8 = if (rest[i] == '"') '\'' else '"';
        const end = std.mem.findScalarPos(u8, rest, i, q) orelse rest.len;
        try out.append(gpa, q);
        try out.appendSlice(gpa, rest[i..end]);
        try out.append(gpa, q);
        i = end;
    }
}

const testing = std.testing;
const posix = [_]Os{ .linux, .macos };
const all = [_]Os{ .linux, .macos, .windows };

fn expectWords(os: Os, line: []const u8, want: []const []const u8) !void {
    try expectSplit(os, line, want, null);
}

fn expectSplit(os: Os, line: []const u8, want: []const []const u8, fault: ?Fault) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try split(arena.allocator(), line, "/home/u", os);
    try testing.expectEqual(fault, got.fault);
    try testing.expectEqual(want.len, got.words.len);
    for (want, got.words) |w, g| try testing.expectEqualStrings(w, g.value);
}

test "words are split at spaces, with quotes on every OS" {
    for (all) |os| {
        try expectWords(os, "", &.{});
        try expectWords(os, "  \t ", &.{});
        try expectWords(os, " step  @bot\t60 ", &.{ "step", "@bot", "60" });
        try expectWords(os, "save-state \"before the boss\"", &.{ "save-state", "before the boss" });
        try expectWords(os, "save-state 'before the boss'", &.{ "save-state", "before the boss" });
        try expectWords(os, "a\"b c\"'d e'f", &.{"ab cd ef"});
        try expectWords(os, "a '' \"\"", &.{ "a", "", "" });
        try expectWords(os, "'say \"hi\"' \"it's\"", &.{ "say \"hi\"", "it's" });
        try expectWords(os, "$HOME *.srm a|b # c", &.{ "$HOME", "*.srm", "a|b", "#", "c" });
        try expectWords(os, "日本 'é è'", &.{ "日本", "é è" });
    }
}

test "a backslash escapes as in a POSIX shell on macOS and Linux" {
    for (posix) |os| {
        try expectWords(os, "before\\ the\\ boss", &.{"before the boss"});
        try expectWords(os, "a\\\\b \\\"c \\'d \\e", &.{ "a\\b", "\"c", "'d", "e" });
        try expectWords(os, "\"a\\\"b\\\\c\\d\"", &.{"a\"b\\c\\d"});
        try expectWords(os, "'a\\b\\'", &.{"a\\b\\"});
        try expectSplit(os, "a b\\", &.{ "a", "b" }, .trailing_backslash);
        try expectSplit(os, "\"a\\\"", &.{"a\""}, .unclosed_quote);
    }
}

test "a backslash is itself on Windows" {
    const w: Os = .windows;
    try expectWords(w, "C:\\roms\\x.srm", &.{"C:\\roms\\x.srm"});
    try expectWords(w, "\"C:\\my roms\\\" b\\", &.{ "C:\\my roms\\", "b\\" });
    try expectWords(w, "a\\ b", &.{ "a\\", "b" });
}

test "an unclosed quote is a fault that keeps the word" {
    for (all) |os| {
        try expectSplit(os, "a \"b c", &.{ "a", "b c" }, .unclosed_quote);
        try expectSplit(os, "a 'b c", &.{ "a", "b c" }, .unclosed_quote);
        try expectSplit(os, "a '", &.{ "a", "" }, .unclosed_quote);
    }
}

test "each word knows its span in the line" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (all) |os| {
        const line = "  save-state 'the boss' x";
        const got = try split(arena.allocator(), line, null, os);
        const spans = [_][]const u8{ "save-state", "'the boss'", "x" };
        for (spans, got.words) |s, w| try testing.expectEqualStrings(s, line[w.start..w.end]);
    }
}

test "an unquoted @ at the start of a word marks a session" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (all) |os| {
        const got = try split(arena.allocator(), "@bot @ '@bot' \"@\"b a@b", null, os);
        for ([_]bool{ true, true, false, false, false }, got.words) |at, w| try testing.expectEqual(at, w.at);
    }
}

test "an unquoted ~ at the start of a word is the home directory" {
    for (posix) |os| {
        try expectWords(os, "~ ~/a\\ b", &.{ "/home/u", "/home/u/a b" });
        try expectWords(os, "\\~/a \\~ ~\\/a ~\\a", &.{ "~/a", "~", "~/a", "~a" });
    }
    try expectWords(.windows, "~ ~/a ~\\\"a b\"", &.{ "/home/u", "/home/u/a", "/home/u\\a b" });
    for (all) |os| {
        try expectWords(os, "'~/a' \"~\" ~\"/a\" ~bob/a a/~ a~", &.{ "~/a", "~", "~/a", "~bob/a", "a/~", "a~" });
    }
}

fn expectQuoted(os: Os, value: []const u8, home: bool, want: []const u8) !void {
    const got = try quote(testing.allocator, value, home, os);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "quote adds only what is needed" {
    for (all) |os| {
        try expectQuoted(os, "boss", false, "boss");
        try expectQuoted(os, "", false, "\"\"");
        try expectQuoted(os, "~", true, "~");
        try expectQuoted(os, "~/roms", true, "~/roms");
        try expectQuoted(os, "~bob", false, "~bob");
    }
    for (posix) |os| {
        try expectQuoted(os, "the boss's", false, "the\\ boss\\'s");
        try expectQuoted(os, "~/my roms", true, "~/my\\ roms");
        try expectQuoted(os, "~/roms", false, "\\~/roms");
        try expectQuoted(os, "@x@", false, "\\@x@");
    }
    const w: Os = .windows;
    try expectQuoted(w, "C:\\roms\\x.srm", false, "C:\\roms\\x.srm");
    try expectQuoted(w, "C:\\my roms\\", false, "\"C:\\my roms\\\"");
    try expectQuoted(w, "~\\my roms", true, "~\\\"my roms\"");
    try expectQuoted(w, "~\\roms", false, "\"~\\roms\"");
    try expectQuoted(w, "@x", false, "\"@x\"");
}

test "every quoted value splits back to itself" {
    const alphabet = "a \"'\\~/@";
    const len = 4;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (all) |os| {
        var n: usize = 0;
        while (n < std.math.pow(usize, alphabet.len + 1, len)) : (n += 1) {
            _ = arena.reset(.retain_capacity);
            var buf: [len]u8 = undefined;
            var value: std.ArrayList(u8) = .initBuffer(&buf);
            var rest = n;
            while (rest > 0) : (rest /= alphabet.len + 1) {
                const digit = rest % (alphabet.len + 1);
                if (digit > 0) value.appendAssumeCapacity(alphabet[digit - 1]);
            }
            for ([_]bool{ false, true }) |home| {
                if (home and !startsAtHome(value.items, os)) continue;
                const quoted = try quote(arena.allocator(), value.items, home, os);
                const line = try std.mem.concat(arena.allocator(), u8, &.{ "x ", quoted, " y" });
                const got = try split(arena.allocator(), line, null, os);
                try testing.expectEqual(null, got.fault);
                try testing.expectEqual(3, got.words.len);
                try testing.expectEqualStrings(value.items, got.words[1].value);
                try testing.expectEqual(home, got.words[1].home);
                try testing.expect(!got.words[1].at);
            }
        }
    }
}
