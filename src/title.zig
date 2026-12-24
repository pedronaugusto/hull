//! A title the program set, as the system may be given it: a window's title is text to the platform, and macOS ends
//! a process that names a window in bytes that are not UTF-8.
const std = @import("std");
const testing = std.testing;

/// `raw` as UTF-8 with no control characters: a character cut off at the end is left out, and so are C0, DEL and
/// C1; any other broken sequence is U+FFFD. The caller's to free.
pub fn clean(gpa: std.mem.Allocator, raw: []const u8) std.mem.Allocator.Error![:0]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    out.writer.print("{f}", .{std.unicode.fmtUtf8(whole(raw))}) catch return error.OutOfMemory;
    const text = out.written();
    var kept: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        // C1 is two bytes, 0xc2 and one below 0xa0
        const n: usize = if (text[i] < 0x20 or text[i] == 0x7f) 1 else if (text[i] == 0xc2 and text[i + 1] < 0xa0) 2 else {
            text[kept] = text[i];
            kept += 1;
            i += 1;
            continue;
        };
        i += n;
    }
    return gpa.dupeSentinel(u8, text[0..kept], 0);
}

// `raw` without the start of a character its end cuts off.
fn whole(raw: []const u8) []const u8 {
    var back: usize = 1;
    while (back <= @min(raw.len, 3)) : (back += 1) {
        const byte = raw[raw.len - back];
        if (byte & 0xc0 == 0x80) continue;
        const len = std.unicode.utf8ByteSequenceLength(byte) catch return raw;
        return if (len > back) raw[0 .. raw.len - back] else raw;
    }
    return raw;
}

fn expectClean(want: []const u8, raw: []const u8) !void {
    const got = try clean(testing.allocator, raw);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "a title that is text stays as it is" {
    for ([_][]const u8{ "", "vim: notes.md", "é中😀 ~/ação", "\u{fffd}" }) |title| try expectClean(title, title);
}

test "a title cut inside a character ends before it" {
    for ([_][]const u8{ "ab", "ab\xc3", "ab\xe4\xb8", "ab\xf0", "ab\xf0\x9f\x98" }) |cut| try expectClean("ab", cut);
}

test "a sequence broken elsewhere is one U+FFFD" {
    try expectClean("a\u{fffd}b", "a\xffb");
    try expectClean("\u{fffd}(", "\xe4\xb8(");
    try expectClean("ab\u{fffd}", "ab\xff");
}

test "control characters are left out, in one byte or two" {
    try expectClean("abcd", "a\x00b\x1b\nc\x7f\u{80}\u{9f}d");
    // the first character past C1 stays
    try expectClean("a\u{a0}b", "a\u{a0}b");
}

test "any bytes come out as text without controls (property)" {
    const shakedown = @import("shakedown");
    try shakedown.check(testing.allocator, {}, struct {
        fn one(_: void, case: *shakedown.Case) anyerror!void {
            var room: [256]u8 = undefined;
            const title = try clean(testing.allocator, shakedown.gen.bytesInto(case.source, &room));
            defer testing.allocator.free(title);
            var it = (try std.unicode.Utf8View.init(title)).iterator();
            while (it.nextCodepoint()) |cp| try testing.expect(cp >= 0xa0 or (cp >= 0x20 and cp < 0x7f));
        }
    }.one, .{});
}
