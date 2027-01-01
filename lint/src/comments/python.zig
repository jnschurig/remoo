const std = @import("std");
const comments = @import("../comments.zig");

pub fn scan(sink: *comments.Sink) !void {
    const source = sink.source;
    var at: usize = if (std.mem.startsWith(u8, source, "#!")) sink.endOfLine(0) else 0;
    while (at < source.len) {
        switch (source[at]) {
            '#' => {
                const end = sink.endOfLine(at);
                try sink.comment(at, end);
                at = end;
            },
            '"', '\'' => at = endOfString(source, at) orelse return sink.unterminated(at),
            else => at += 1,
        }
    }
}

fn endOfString(source: []const u8, start: usize) ?usize {
    const quote = source[start];
    const triple: []const u8 = &.{ quote, quote, quote };
    const is_multiline = std.mem.startsWith(u8, source[start..], triple);
    const delimiter = if (is_multiline) triple else triple[0..1];
    var at = start + delimiter.len;
    while (at < source.len) : (at += 1) {
        if (source[at] == '\\') {
            at += 1;
        } else if (std.mem.startsWith(u8, source[at..], delimiter)) {
            return at + delimiter.len;
        } else if (source[at] == '\n' and !is_multiline) {
            return null;
        }
    }
    return null;
}

test "comments are found, strings and the shebang are not comments" {
    try comments.expectCommentLines(.python,
        \\#!/usr/bin/env python3
        \\# whole line
        \\a = "# no" # trailing
        \\b = '# no \' # no'
        \\c = r"\"# no" + f"{n:#x}"
        \\d = """
        \\# no "quoted" \"""
        \\"""
        \\e = ''
        \\f = '''
        \\# no
        \\''' # after
        \\# https://example.com/
    , &.{ 2, 3, 12 });
}

test "an unterminated string is reported" {
    try comments.expectProblems(.python, "a = 1\nb = 'open\n", &.{.{ .line = 2, .kind = .unterminated }});
}
