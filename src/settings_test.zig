//! hull's settings as a program changes them, over the channel, with no window.
const std = @import("std");
const builtin = @import("builtin");
const font = @import("font.zig");
const Session = @import("session.zig").Session;
const Settings = @import("settings.zig").Settings;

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
