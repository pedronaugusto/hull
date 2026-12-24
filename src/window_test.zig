//! The window's own code with no window on any screen: SDL's `dummy` video driver, which shows nothing, and its
//! software renderer, each asked for over whatever the environment says. The program is a real one on its own
//! terminal, the events are pushed as SDL would, and the loop is turned by hand.
const std = @import("std");
const builtin = @import("builtin");
const aperture = @import("aperture");
const zplatform = @import("zplatform");
const events = zplatform.events;
const keyboard = zplatform.keyboard;
const config = @import("config.zig");
const font = @import("font.zig");
const png = @import("png.zig");
const render = @import("render.zig");
const Cpu = @import("cpu.zig").Cpu;
const Loop = @import("window.zig").Loop;
const screen = @import("testing/screen.zig");

const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;

/// A window on the dummy driver, and `script` run in it by the shell with `argument` as its `$1`.
const Rig = struct {
    env: std.process.Environ.Map,
    loop: Loop,

    fn open(rig: *Rig, window: config.Window, script: []const u8, argument: []const u8) !void {
        // SDL forgets its hints as it quits, so each window asks again
        const hints = zplatform.c.hints;
        try zplatform.hints.set(hints.SDL_HINT_VIDEO_DRIVER, "dummy", .{ .priority = .override });
        try zplatform.hints.set(hints.SDL_HINT_RENDER_DRIVER, "software", .{ .priority = .override });
        rig.env = .init(gpa);
        errdefer rig.env.deinit();
        try rig.env.put("PATH", "/usr/bin:/bin");
        // no player's: nothing is kept for one
        try rig.env.put("HOME", "/nowhere");
        try rig.loop.open(gpa, .{
            .app = .{ .window = window },
            .bytes = font.Fonts.default_bytes,
            .argv = &.{ "/bin/sh", "-c", script, "sh", argument },
            .env = &rig.env,
        }, .{ .io = io });
        errdefer rig.loop.close();
        try testing.expectEqualStrings("dummy", zplatform.video.getCurrentDriver().?);
        try testing.expectEqualStrings("software", try rig.loop.renderer.getName());
    }

    fn close(rig: *Rig) void {
        rig.loop.close();
        rig.env.deinit();
    }

    // Turns the loop until the program has set its title to `want`: all it wrote before that is in the terminal.
    fn until(rig: *Rig, want: []const u8) !void {
        const start = std.Io.Clock.awake.now(io);
        while (start.durationTo(std.Io.Clock.awake.now(io)).toSeconds() < 20) {
            if (try rig.titled(want)) return;
            if (!try rig.loop.turn()) break;
        }
        // what it said instead, in the failure
        const title = try rig.loop.s.vt.title(gpa);
        defer gpa.free(title);
        try testing.expectEqualStrings(want, title);
    }

    fn titled(rig: *Rig, want: []const u8) !bool {
        const title = try rig.loop.s.vt.title(gpa);
        defer gpa.free(title);
        return std.mem.eql(u8, title, want);
    }

    // The next frame as HULL_SNAP writes it, read back: RGBA, the caller's to `deinit`.
    fn snap(rig: *Rig, tmp: *std.testing.TmpDir) !aperture.Image {
        var room: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const dir = room[0..try tmp.dir.realPath(io, &room)];
        const path = try gpa.print("{s}/frame.png", .{dir});
        defer gpa.free(path);
        rig.loop.snap_path = path;
        rig.loop.snap_at = 0;
        rig.loop.w.dirty = true;
        try testing.expect(try rig.loop.turn());
        const file = try tmp.dir.readFileAlloc(io, "frame.png", gpa, .limited(16 << 20));
        defer gpa.free(file);
        try tmp.dir.deleteFile(io, "frame.png");
        return png.read(gpa, io, .init(file));
    }
};

fn push(event_type: events.EventType) !void {
    var event: events.Event = .zero;
    event.common.type = event_type.toRaw();
    try events.push(&event);
}

// A key pressed, the text it typed, if any, and the key let go.
fn press(scancode: keyboard.Scancode, mod: keyboard.Keymod, text: ?[:0]const u8) !void {
    try key(.key_down, scancode, mod);
    if (text) |t| try typed(t);
    try key(.key_up, scancode, mod);
}

fn key(event_type: events.EventType, scancode: keyboard.Scancode, mod: keyboard.Keymod) !void {
    var event: events.Event = .zero;
    event.common.type = event_type.toRaw();
    event.key.scancode = scancode;
    event.key.mod = mod;
    event.key.down = event_type == .key_down;
    try events.push(&event);
}

fn typed(text: [:0]const u8) !void {
    var event: events.Event = .zero;
    event.common.type = events.EventType.text_input.toRaw();
    event.text.text = text;
    try events.push(&event);
}

test "the window's frame is the headless one: text, styles, colours and a picture, before a reset of the device and after" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const bytes = try screen.bytes(gpa);
    defer gpa.free(bytes);
    var rig: Rig = undefined;
    try rig.open(.{ .cols = 60, .rows = 12 }, "printf %s \"$1\"; printf '\\033]2;drawn\\007'; read x", bytes);
    defer rig.close();
    try rig.until("drawn");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var frame = try rig.snap(&tmp);
    defer frame.deinit();

    // the same terminal through the CPU's backend, as a headless run draws it
    var cpu = try Cpu.init(gpa);
    defer cpu.deinit();
    var r: render.Renderer = .init(gpa, cpu.backend());
    defer r.deinit();
    const stats = rig.loop.s.draw(&r);
    try testing.expectEqual(@as(u32, 2), stats.images);
    try testing.expect(stats.glyphs > 60);
    try testing.expectEqual(cpu.canvas.w, frame.width.raw());
    try testing.expectEqual(cpu.canvas.h, frame.height.raw());
    var worst: u32 = 0;
    for (cpu.canvas.px, 0..) |want, i| {
        const got = frame.pixels[i * 4 ..][0..4];
        for ([_]u8{ @truncate(want >> 16), @truncate(want >> 8), @truncate(want), @truncate(want >> 24) }, got) |a, b| worst = @max(worst, @max(a, b) - @min(a, b));
    }
    // SDL's software renderer rounds down where the CPU's rounds: at the tint, the coverage and the blend
    try testing.expect(worst <= 3);

    const atlas = rig.loop.gpu.atlas;
    try push(.render_device_reset);
    var after = try rig.snap(&tmp);
    defer after.deinit();
    try testing.expect(rig.loop.gpu.atlas != atlas);
    try testing.expectEqualSlices(u8, frame.pixels, after.pixels);
    try push(.render_device_lost);
    try testing.expectError(error.RendererLost, rig.loop.turn());
}

test "keys reach the program as typed: with their text, from an input method, and Option as Alt" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var rig: Rig = undefined;
    // it hears a line and says its bytes
    try rig.open(.{}, "printf '\\033]2;ready\\007'; IFS= read -r x; printf '\\033]2;%s\\007' \"$(printf %s \"$x\" | od -An -tx1 | tr -d ' \\n')\"; read y", "");
    defer rig.close();
    try rig.until("ready");
    try press(.h, .{}, "h");
    try press(.i, .{ .lshift = true }, "I");
    // an input method commits with no key of its own before it
    try typed("é中");
    // macOS composes ≈ for Option and x; the program hears Alt and x
    try press(.x, .{ .lalt = true }, "≈");
    try press(.@"return", .{}, null);
    try rig.until("6849c3a9e4b8ad1b78");
}

test "the close key is the program's to answer, and a second close is hull's" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var rig: Rig = undefined;
    try rig.open(.{ .close_key = "q" }, "stty raw; printf '\\033]2;ready\\007'; head -c 1 >/dev/null; printf '\\033]2;asked\\007'; sleep 20", "");
    defer rig.close();
    try rig.until("ready");
    try push(.window_close_requested);
    try rig.until("asked");
    try push(.window_close_requested);
    try testing.expect(!try rig.loop.turn());
}

// How SDL's platforms say a window was asked to close: what follows from it is SDL's own.
extern fn SDL_SendWindowEvent(window: *zplatform.video.Window, event_type: u32, data1: c_int, data2: c_int) bool;

test "the close button asks the program once, and the window stays until it has answered" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var rig: Rig = undefined;
    try rig.open(.{ .close_key = "q" }, "stty raw; printf '\\033]2;ready\\007'; head -c 1 >/dev/null; printf '\\033]2;saving\\007'; sleep 0.2; printf '\\033]2;saved\\007'; sleep 20", "");
    defer rig.close();
    try rig.until("ready");
    try testing.expect(SDL_SendWindowEvent(rig.loop.window, events.EventType.window_close_requested.toRaw(), 0, 0));
    try rig.until("saved");
}

/// Hears a line and says its bytes, in hexadecimal.
const says_a_line = "printf '\\033]2;ready\\007'; IFS= read -r x; printf '\\033]2;%s\\007' \"$(printf %s \"$x\" | od -An -tx1 | tr -d ' \\n')\"; read y";

test "an input method's text is typed whole, however long, and the key that committed it is not typed too" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var rig: Rig = undefined;
    try rig.open(.{}, says_a_line, "");
    defer rig.close();
    try rig.until("ready");
    // Return commits: SDL gives the key first, then the text it made
    try press(.@"return", .{}, "日本");
    try press(.@"return", .{}, "日本語");
    try press(.@"return", .{}, null);
    try rig.until("e697a5e69cac" ++ "e697a5e69cace8aa9e");
}

test "Option as Alt with Shift types the key's shifted character" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var rig: Rig = undefined;
    try rig.open(.{}, says_a_line, "");
    defer rig.close();
    try rig.until("ready");
    const both: keyboard.Keymod = .{ .lalt = true, .lshift = true };
    try press(.period, both, "˘");
    try press(.@"5", both, "ﬁ");
    try press(.a, both, "Å");
    try press(.@"return", .{}, null);
    try rig.until("1b3e" ++ "1b25" ++ "1b41");
}

test "a long output is shown without a wait between its parts" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var rig: Rig = undefined;
    // written in one go, and then nothing more comes to wake the window
    try rig.open(.{}, "head -c 900000 /dev/zero | tr '\\0' 'x'; printf '\\033]2;written\\007'; sleep 20", "");
    defer rig.close();
    var waited: usize = 0;
    while (!try rig.titled("written")) : (waited += 1) {
        try testing.expect(waited < 5000);
        try testing.expect(try rig.loop.turn());
        // a drawn frame leaves nothing to do but read on
        rig.loop.w.dirty = false;
        try testing.expectEqual(rig.loop.s.behind, rig.loop.patience() == null);
    }
    rig.loop.s.behind = true;
    try testing.expectEqual(null, rig.loop.patience());
}

test "on a display of another scale the text keeps its size in points, and the grid its columns and rows" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var rig: Rig = undefined;
    try rig.open(.{ .cols = 60, .rows = 12 }, "sleep 20", "");
    defer rig.close();
    const s = &rig.loop.s;
    try testing.expect(try rig.loop.turn());
    const cell = .{ s.layout.cell_w, s.layout.cell_h };
    // as if it had been on a display of two pixels a point until now: SDL's dummy one has one
    s.scale = 2;
    try s.setFontSize(s.app.terminal.font_size);
    try testing.expect(s.vt.cols < 60);
    rig.loop.w.dirty = true;
    try testing.expect(try rig.loop.turn());
    try testing.expectEqual(cell, .{ s.layout.cell_w, s.layout.cell_h });
    try testing.expectEqual(@as(f32, 1), s.layout.scale);
    try testing.expectEqual([2]u16{ 60, 12 }, [2]u16{ s.vt.cols, s.vt.rows });
}

test "what a frame and a key took is kept only for the report that was asked for" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var rig: Rig = undefined;
    try rig.open(.{}, "stty raw -echo; printf '\\033]2;ready\\007'; exec cat", "");
    defer rig.close();
    try rig.until("ready");
    try press(.a, .{}, "a");
    for (0..20) |_| {
        rig.loop.w.dirty = true;
        try testing.expect(try rig.loop.turn());
    }
    try testing.expectEqual(0, rig.loop.w.draws.items.items.len);
    try testing.expectEqual(0, rig.loop.w.latencies.items.items.len);
}

// A German layout's Q, E and 2 as Windows and X11 have them, and everything else as SDL's own.
fn german(scancode: keyboard.Scancode, mod: keyboard.Keymod) u32 {
    const plain: u32, const shifted: u32, const third: u32 = switch (scancode) {
        .q => .{ 'q', 'Q', '@' },
        .e => .{ 'e', 'E', '€' },
        // what a dead key would be under AltGr, as on a Spanish layout's 4
        .@"4" => .{ '4', '$', '~' },
        else => return @backingInt(scancode.getKey(mod, false)) & 0x7f,
    };
    return if (mod.mode) third else if (mod.lshift) shifted else plain;
}

test "AltGr types its character, and Alt sends its key after ESC" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alt_gr: keyboard.Keymod = .{ .ralt = true };
    for ([_]std.Target.Os.Tag{ .windows, .linux, .macos }) |os| {
        var rig: Rig = undefined;
        try rig.open(.{}, says_a_line, "");
        defer rig.close();
        try rig.until("ready");
        rig.loop.w.os = os;
        rig.loop.w.layout = german;
        switch (os) {
            .windows => {
                // the right Alt, alone or with the Ctrl Windows sends before it; the left one types no text
                try press(.q, alt_gr, "@");
                try press(.q, .{ .ralt = true, .lctrl = true }, "@");
                try press(.e, alt_gr, "€");
                try press(.@"4", alt_gr, null);
                try press(.q, .{ .lalt = true }, null);
            },
            .linux => {
                // a modifier of its own; and as the right Alt, by a layout that says no more
                try press(.q, .{ .mode = true }, "@");
                try press(.q, alt_gr, "@");
                try press(.e, .{ .mode = true }, "€");
                try press(.q, .{ .lalt = true }, "q");
            },
            // Option as Alt, whatever macOS composed for it
            else => for ([_]keyboard.Keymod{ alt_gr, .{ .lalt = true } }) |option| try press(.q, option, "œ"),
        }
        try press(.@"return", .{}, null);
        try rig.until(if (os == .macos) "1b71" ++ "1b71" else "40" ++ "40" ++ "e282ac" ++ "1b71");
    }
}
