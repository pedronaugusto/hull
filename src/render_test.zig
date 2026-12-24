//! Frames of a terminal with no program and no window: what is fed to it, drawn by the CPU's backend.
const std = @import("std");
const Cpu = @import("cpu.zig").Cpu;
const config = @import("config.zig");
const font = @import("font.zig");
const render = @import("render.zig");
const Session = @import("session.zig").Session;

const testing = std.testing;
const gpa = testing.allocator;

const Rig = struct {
    s: Session,
    cpu: Cpu,
    r: render.Renderer,

    fn init(rig: *Rig) !void {
        try rig.with(.{});
    }

    fn with(rig: *Rig, terminal: config.Terminal) !void {
        try rig.s.init(gpa, testing.io, .{ .window = .{ .cols = 20, .rows = 4 }, .terminal = terminal }, font.Fonts.default_bytes, &.{}, 1);
        errdefer rig.s.deinit();
        rig.cpu = try .init(gpa);
        rig.r = .init(gpa, rig.cpu.backend());
        rig.s.vt.feed("\x1b[?25l");
    }

    fn deinit(rig: *Rig) void {
        rig.r.deinit();
        rig.cpu.deinit();
        rig.s.deinit();
    }

    fn draw(rig: *Rig, bytes: []const u8) render.Stats {
        rig.s.vt.feed(bytes);
        return rig.s.draw(&rig.r);
    }
};

test "a cell is drawn however many marks its character carries" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const marks: [200][2]u8 = @splat("\u{301}".*);
    // the character and what follows it are both there
    const stats = rig.draw("\x1b[?2027ha" ++ std.mem.asBytes(&marks) ++ "b");
    try testing.expect(stats.glyphs >= 2);
}

test "a picture is drawn inside the cell it is placed in, whatever offset it asks for" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    // one white pixel, asked for 3000000000 pixels into its cell
    const stats = rig.draw("\x1b_Ga=T,f=32,s=1,v=1,i=1,p=1,q=2,X=3000000000,Y=3000000000;/////w==\x1b\\");
    try testing.expectEqual(@as(u32, 1), stats.images);
    const cv = rig.cpu.canvas;
    const lay = rig.s.layout;
    try testing.expectEqual(@as(u32, 0xffffffff), cv.row(lay.pad_y + lay.cell_h - 1)[lay.pad_x + lay.cell_w - 1]);
}

test "a picture placed past what a pixel is counted in is left out, and one stretched past it is drawn" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    _ = rig.draw("\x1b_Ga=T,f=32,s=1,v=1,i=1,p=1,q=2,C=1;/////w==\x1b\\");
    // relative to it, up past what a pixel's coordinate holds and tall enough to reach back
    try testing.expectEqual(@as(u32, 1), rig.draw("\x1b_Ga=p,i=1,p=2,P=1,Q=1,V=-2147483648,c=1,r=4294967295,q=2\x1b\\").images);
    // as large as a placement may be, three times over
    for (3..6) |p| {
        const placed = try gpa.print("\x1b_Ga=p,i=1,p={d},c=4294967295,r=4294967295,C=1,q=2\x1b\\", .{p});
        defer gpa.free(placed);
        try testing.expectEqual(@as(u32, @intCast(p - 1)), rig.draw(placed).images); // safe: up to 5
    }
}

/// The CPU's backend, but that it refuses the next pixels given to it as often as `refusals` says.
const Refusing = struct {
    var refusals: u32 = 0;
    var vtable: render.Backend.VTable = undefined;
    var whole: *const render.Backend.VTable = undefined;

    fn over(b: render.Backend) render.Backend {
        whole = b.vtable;
        vtable = b.vtable.*;
        vtable.atlas = atlas;
        vtable.image = image;
        return .{ .ptr = b.ptr, .vtable = &vtable };
    }

    fn refuses() bool {
        if (refusals == 0) return false;
        refusals -= 1;
        return true;
    }

    fn atlas(ptr: *anyopaque, r: render.Rect, pixels: []const u8) bool {
        return !refuses() and whole.atlas(ptr, r, pixels);
    }

    fn image(ptr: *anyopaque, key: u64, w: u32, h: u32, rgba: []const u8) bool {
        return !refuses() and whole.image(ptr, key, w, h, rgba);
    }
};

test "a glyph or a picture the backend could not take is given to it again with the next frame" {
    for ([_][]const u8{ "a", "\x1b_Ga=T,f=32,s=1,v=1,i=1,p=1,q=2,C=1;/////w==\x1b\\" }) |bytes| {
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        rig.r.backend = Refusing.over(rig.cpu.backend());
        Refusing.refusals = 1;
        try testing.expectEqual(@as(u32, 0), rig.draw(bytes).uploads);
        const next = rig.draw("");
        try testing.expectEqual(@as(u32, 1), next.uploads);
        try testing.expectEqual(@as(u32, 1), next.glyphs + next.images);
        try testing.expectEqual(@as(u32, 0), rig.draw("").uploads);
    }
}

// The pixel in the middle of the cell at `col`, on the first row.
fn middle(rig: *Rig, col: u32) u32 {
    const lay = rig.s.layout;
    return rig.cpu.canvas.row(lay.pad_y + lay.cell_h / 2)[lay.pad_x + col * lay.cell_w + lay.cell_w / 2];
}

test "a cursor set to blink is drawn half of the time, and a steady one all of it" {
    for ([_]bool{ true, false }) |blinks| {
        var rig: Rig = undefined;
        try rig.with(.{ .cursor_blink = blinks });
        defer rig.deinit();
        _ = rig.draw("\x1b[?25h\x1b[H");
        const ground = middle(&rig, 5);
        try testing.expect(middle(&rig, 0) != ground);
        rig.s.blink_from = .fromRaw(rig.s.blink_from.raw() - 700 * std.time.ns_per_ms);
        _ = rig.draw("");
        try testing.expectEqual(blinks, middle(&rig, 0) == ground);
        // a key shows it again
        rig.s.key(@import("presses.zig").named("a").?);
        _ = rig.draw("");
        try testing.expect(middle(&rig, 0) != ground);
    }
}

test "bold text is in the bright one of its colour only where the app asks for it" {
    for ([_]bool{ true, false }) |bright| {
        var rig: Rig = undefined;
        try rig.with(.{ .bold_is_bright = bright, .palette = &.{ .{ .index = 1, .color = "#010203" }, .{ .index = 9, .color = "#0a0b0c" } } });
        defer rig.deinit();
        // full blocks: bold red, red, and bold red as the ground of an inverted cell
        _ = rig.draw("\x1b[1;31m\u{2588}\x1b[22m\u{2588}\x1b[1;7m \x1b[0m");
        const bold: u32 = if (bright) 0xff0a0b0c else 0xff010203;
        try testing.expectEqual([3]u32{ bold, 0xff010203, bold }, [3]u32{ middle(&rig, 0), middle(&rig, 1), middle(&rig, 2) });
    }
}

test "every colour of the palette is the app's to set" {
    var rig: Rig = undefined;
    try rig.with(.{ .palette = &.{ .{ .index = 200, .color = "#0a0b0c" }, .{ .index = 255, .color = "#010203" } } });
    defer rig.deinit();
    _ = rig.draw("\x1b[38;5;200m\u{2588}\x1b[38;5;255m\u{2588}");
    try testing.expectEqual([2]u32{ 0xff0a0b0c, 0xff010203 }, [2]u32{ middle(&rig, 0), middle(&rig, 1) });
}

test "a character's marks are drawn on it, as its composed form is" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const cell = struct {
        // what one cell holds when `text` is alone in it
        fn of(g: *Rig, text: []const u8) ![]u32 {
            _ = g.draw("\x1b[?2027h\x1b[2J\x1b[H");
            _ = g.draw(text);
            const lay = g.s.layout;
            const out = try gpa.alloc(u32, lay.cell_w * lay.cell_h);
            for (0..lay.cell_h) |y| @memcpy(out[y * lay.cell_w ..][0..lay.cell_w], g.cpu.canvas.row(@intCast(lay.pad_y + y))[lay.pad_x..][0..lay.cell_w]);
            return out;
        }
    }.of;
    const plain = try cell(&rig, "e");
    defer gpa.free(plain);
    const composed = try cell(&rig, "\u{e9}");
    defer gpa.free(composed);
    const marked = try cell(&rig, "e\u{301}");
    defer gpa.free(marked);
    try testing.expect(!std.mem.eql(u32, plain, marked));
    try testing.expectEqualSlices(u32, composed, marked);
    // one with no composed form: the character, and something above it
    const dotted = try cell(&rig, "x\u{307}");
    defer gpa.free(dotted);
    const x = try cell(&rig, "x");
    defer gpa.free(x);
    try testing.expect(!std.mem.eql(u32, x, dotted));
    // a mark no face has leaves the character
    const lone = try cell(&rig, "x\u{1d167}");
    defer gpa.free(lone);
    try testing.expectEqualSlices(u32, x, lone);
}
