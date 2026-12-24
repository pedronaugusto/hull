//! hull's settings as a program changes them, over the channel, with no window.
const std = @import("std");
const builtin = @import("builtin");
const config = @import("config.zig");
const font = @import("font.zig");
const Session = @import("session.zig").Session;
const Settings = @import("settings.zig").Settings;
const c = @import("vt.zig").c;

const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;

test "settings changed together each take effect, in either order" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const full = "{\"kind\":\"set\",\"name\":\"fullscreen\",\"value\":true}\\n";
    const theme = "{\"kind\":\"set\",\"name\":\"theme\",\"value\":\"dracula\"}\\n";
    for ([_][]const u8{ "printf '" ++ full ++ theme ++ "' >&$HULL_SOCKET; sleep 5", "printf '" ++ theme ++ full ++ "' >&$HULL_SOCKET; sleep 5" }) |script| {
        var s: Session = undefined;
        try s.init(gpa, io, .{}, font.Fonts.default_bytes, &.{}, 1);
        defer s.deinit();
        var st: Settings = .init(gpa, s.app.terminal);
        defer st.deinit();
        var env: std.process.Environ.Map = .init(gpa);
        defer env.deinit();
        try env.put("PATH", "/usr/bin:/bin");
        try s.spawn(&.{ "/bin/sh", "-c", script }, &env, null, null);
        // both lines come in one write, so in one call
        const effects = for (0..1000) |_| {
            const e = st.service(io, &s);
            if (e.redraw or e.fullscreen) break e;
            try io.sleep(.fromMilliseconds(5), .awake);
        } else return error.NothingHeard;
        try testing.expect(effects.redraw and effects.fullscreen);
        try testing.expect(st.fullscreen);
        try testing.expectEqualStrings("dracula", st.theme);
    }
}

fn background(s: *Session) ![3]u8 {
    var out: c.GhosttyColorRgb = undefined;
    try testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_get(s.vt.term, c.GHOSTTY_TERMINAL_DATA_COLOR_BACKGROUND, &out));
    return .{ out.r, out.g, out.b };
}

test "the app's theme has the app's colours over it whenever it is chosen, and says dark or light by them" {
    const terminal: config.Terminal = .{ .theme = "rose-pine", .background = "#fafafa" };
    var s: Session = undefined;
    try s.init(gpa, io, .{ .terminal = terminal }, font.Fonts.default_bytes, &.{}, 1);
    defer s.deinit();
    var st: Settings = .init(gpa, terminal);
    defer st.deinit();
    try testing.expectEqual([3]u8{ 0xfa, 0xfa, 0xfa }, try background(&s));
    try testing.expect(!s.vt.dark);
    _ = try st.set(io, &s, "theme", .{ .string = "dracula" });
    try testing.expectEqual([3]u8{ 0x28, 0x2a, 0x36 }, try background(&s));
    try testing.expect(s.vt.dark);
    _ = try st.set(io, &s, "theme", .{ .string = "rose-pine" });
    try testing.expectEqual([3]u8{ 0xfa, 0xfa, 0xfa }, try background(&s));
    try testing.expect(!s.vt.dark);
}
