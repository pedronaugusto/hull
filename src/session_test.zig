//! A program in its terminal, with no window: what hull does when the program does not do its part.
const std = @import("std");
const builtin = @import("builtin");
const aegis = @import("aegis");
const font = @import("font.zig");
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
