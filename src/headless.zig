//! hull without a window: the program on its terminal, keys pressed at given
//! moments, and the frame at a given moment written as a PNG by the same
//! renderer the window uses. For tests, and for looking without a screen.
const std = @import("std");
const aegis = @import("aegis");
const Session = @import("session.zig").Session;
const now = @import("session.zig").now;
const seconds = @import("session.zig").seconds;
const presses = @import("presses.zig");
const render = @import("render.zig");
const Cpu = @import("cpu.zig").Cpu;
const Canvas = @import("canvas.zig").Canvas;
const png = @import("png.zig");
const Settings = @import("settings.zig").Settings;

pub const Press = presses.Press;

pub const Options = struct {
    out: []const u8,
    /// Seconds after the start the frame is taken at.
    at: f64 = 3,
    presses: []const Press = &.{},
    /// Frames taken at these further moments, `out` with `-<n>` before
    /// its extension, from 1 in the order given; for shimmer and timing.
    also: []const f64 = &.{},
    /// As if the window were full screen: opaque, opacity unavailable.
    fullscreen: bool = false,
};

pub fn run(gpa: std.mem.Allocator, io: std.Io, s: *Session, opts: Options) !void {
    var st = Settings.init(gpa, s.app.terminal);
    defer st.deinit();
    if (opts.fullscreen) {
        st.is_fullscreen = true;
        s.vt.opacity = st.drawnOpacity();
    }
    st.hello(s);
    var cpu = try Cpu.init(gpa);
    defer cpu.deinit();
    var r = render.Renderer.init(gpa, cpu.backend());
    defer r.deinit();
    const start = now(io);
    var next: usize = 0;
    const shots = try gpa.alloc(Shot, 1 + opts.also.len);
    defer gpa.free(shots);
    for (shots, 0..) |*s_, i| s_.* = .{ .at = if (i == 0) opts.at else opts.also[i - 1], .number = i };
    std.mem.sort(Shot, shots, {}, Shot.before);
    var shot: usize = 0;
    var sync_wait: ?f64 = null;
    while (shot < shots.len) {
        const t = seconds(start, now(io));
        while (next < opts.presses.len and opts.presses[next].at <= t) : (next += 1) s.key(opts.presses[next].key);
        if (t >= shots[shot].at) {
            // A frame the program is in the middle of is waited for, as a
            // terminal holds a synchronized update back, up to a second.
            if (s.vt.synchronized() and (sync_wait == null or t - sync_wait.? < 1)) {
                if (sync_wait == null) sync_wait = t;
            } else {
                sync_wait = null;
                const t0 = now(io);
                const drawn = s.draw(&r);
                const dt = seconds(t0, now(io)) * 1000;
                const number = shots[shot].number;
                const path = if (number == 0) opts.out else try numbered(gpa, opts.out, number);
                defer if (path.ptr != opts.out.ptr) gpa.free(path);
                try save(gpa, io, cpu.canvas, path);
                std.log.info("{s}: {d}x{d} px, {d}x{d} cells, {d} pictures, drawn in {d:.2} ms, at {d:.2} s", .{ path, s.w, s.h, s.vt.cols, s.vt.rows, drawn.images, dt, t });
                shot += 1;
                continue;
            }
        }
        if (s.ended) {
            std.log.err("the program ended before the frame", .{});
            return error.ProgramEnded;
        }
        // Wait for output, the next key or the next frame.
        var until = shots[shot].at;
        if (next < opts.presses.len) until = @min(until, opts.presses[next].at);
        const before = s.output_bytes;
        _ = s.pump();
        if (s.output_bytes == before) {
            // nothing came: a short wait, never past the next moment
            const wait: Milliseconds = .fromRaw(@intFromFloat(std.math.clamp((until - seconds(start, now(io))) * 1000, 0, 5))); // safe: clamped to 5
            try io.sleep(wait.toIoDuration(), .awake);
        }
        if (st.service(io, s).fullscreen) st.windowFullscreen(s, st.fullscreen);
    }
}

/// A frame to take: when, and its place among those asked for, `Options.at`'s the first.
const Shot = struct {
    at: f64,
    number: usize,

    fn before(_: void, a: Shot, b: Shot) bool {
        return a.at < b.at;
    }
};

/// A wait, to the millisecond.
const Milliseconds = aegis.units.Duration(.millisecond, i64);

fn numbered(gpa: std.mem.Allocator, out: []const u8, n: usize) ![]const u8 {
    const ext = std.Io.Dir.path.extension(out);
    return gpa.print("{s}-{d}{s}", .{ out[0 .. out.len - ext.len], n, ext });
}

fn save(gpa: std.mem.Allocator, io: std.Io, cv: Canvas, path: []const u8) !void {
    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var buf: [64 * 1024]u8 = undefined;
    var w = file.writer(io, &buf);
    try png.write(gpa, cv, &w.interface);
    try w.interface.flush();
}

/// "2.0:enter,2.5:right,3:a": keys at seconds.
pub const parsePresses = presses.parsePresses;

/// A key by name, as a US keyboard makes it, after any of `ctrl+`, `alt+`,
/// `shift+`, `super+`.
pub const named = presses.named;

test "the frame asked for is at its own path, and the further ones numbered in the order given" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var room: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const out = try gpa.print("{s}/out.png", .{room[0..try tmp.dir.realPath(io, &room)]});
    defer gpa.free(out);
    var s: Session = undefined;
    try s.init(gpa, io, .{ .window = .{ .cols = 4, .rows = 2 } }, @import("font.zig").Fonts.default_bytes, &.{}, 1);
    defer s.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    try s.spawn(&.{ "/bin/sh", "-c", "sleep 20" }, &env, null, null);
    // the last moment is the frame's own, and the one before it is the first of the others
    try run(gpa, io, &s, .{ .out = out, .at = 0.3, .also = &.{ 0.2, 0.1 } });
    var times: [3]i96 = undefined;
    for (&times, [_][]const u8{ "out.png", "out-1.png", "out-2.png" }) |*at, name| at.* = (try tmp.dir.statFile(io, name, .{})).mtime.nanoseconds;
    try std.testing.expect(times[2] < times[1] and times[1] < times[0]);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "out-0.png", .{}));
}
