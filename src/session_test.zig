//! A program in its terminal, with no window: what hull does when the program does not do its part.
const std = @import("std");
const builtin = @import("builtin");
const aegis = @import("aegis");
const font = @import("font.zig");
const png = @import("png.zig");
const Session = @import("session.zig").Session;

const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;
const Millis = aegis.units.Duration(.millisecond, i64);

fn start(s: *Session, script: []const u8, argument: []const u8) !void {
    try s.init(gpa, io, .{}, font.Fonts.default_bytes, &.{}, 1);
    errdefer s.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    try s.spawn(&.{ "/bin/sh", "-c", script, "sh", argument }, &env, null, null);
}

fn clock() std.Io.Timestamp {
    return std.Io.Clock.awake.now(io);
}

fn since(from: std.Io.Timestamp) i64 {
    return from.durationTo(clock()).toMilliseconds();
}

// Reads the program until its title is `want`, each read no longer than `most` milliseconds.
fn until(s: *Session, want: []const u8, most: i64) !void {
    const from = clock();
    while (since(from) < 20_000) {
        const one = clock();
        const ended = s.pump();
        try testing.expect(since(one) < most);
        const title = try s.vt.title(gpa);
        defer gpa.free(title);
        if (std.mem.eql(u8, title, want)) return;
        if (ended) break;
        try io.sleep(Millis.toIoDuration(.literal("1ms")), .awake);
    }
    return error.TitleNotSet;
}

test "a program that asks and never reads the answers is read all the same, and so are the keys typed to it" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var s: Session = undefined;
    // asks for the device's attributes, more than any terminal holds answers for; it ends by itself after a while
    try start(&s, "stty raw -echo; (sleep 4; kill $$) & awk 'BEGIN { for (i = 0; i < 100000; i++) printf \"\\033[c\"; printf \"\\033]2;asked\\007\" }'; sleep 20", "");
    defer s.deinit();
    try until(&s, "asked", 2000);
    const paste: [16 * 1024]u8 = @splat('x');
    const from = clock();
    for (0..100) |_| s.send(&paste);
    try testing.expect(since(from) < 1000);
}

test "a program that writes without a pause leaves the window its turn" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    // pictures a few bytes long and much longer to decode, so the program is always ahead
    var px: [256 * 256]u32 = @splat(0xff112233);
    var file: std.Io.Writer.Allocating = .init(gpa);
    defer file.deinit();
    try png.write(gpa, .{ .px = &px, .w = 256, .h = 256 }, &file.writer);
    const text = try gpa.alloc(u8, std.base64.standard.Encoder.calcSize(file.written().len));
    defer gpa.free(text);
    const picture = try gpa.print("\x1b_Ga=t,f=100,i=1,q=2;{s}\x1b\\", .{std.base64.standard.Encoder.encode(text, file.written())});
    defer gpa.free(picture);
    var s: Session = undefined;
    try start(&s, "stty raw -echo; (sleep 6; kill $$) & exec yes \"$1\"", picture);
    defer s.deinit();
    var turns: usize = 0;
    const from = clock();
    while (since(from) < 1500) : (turns += 1) {
        const one = clock();
        try testing.expect(!s.pump());
        try testing.expect(since(one) < 1000);
    }
    try testing.expect(turns > 1);
    try testing.expect(s.output_bytes > 0);
}

test "the program's end is its own, whatever it leaves running on the terminal" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var s: Session = undefined;
    try start(&s, "trap '' HUP; sleep 8 & printf 'last words\\033]2;said\\007'; exit 0", "");
    defer s.deinit();
    const from = clock();
    while (!s.pump()) {
        try testing.expect(since(from) < 4000);
        try io.sleep(Millis.toIoDuration(.literal("5ms")), .awake);
    }
    // what it wrote before it ended is in the terminal
    const title = try s.vt.title(gpa);
    defer gpa.free(title);
    try testing.expectEqualStrings("said", title);
}
