//! The window's backend with no window: SDL's software renderer on a surface in memory, and a terminal with no
//! program, fed a screen.
const std = @import("std");
const zplatform = @import("zplatform");
const Gpu = @import("gpu.zig").Gpu;
const font = @import("font.zig");
const render = @import("render.zig");
const Session = @import("session.zig").Session;
const screen = @import("testing/screen.zig");

const gpa = std.testing.allocator;

const Rig = struct {
    s: Session,
    surface: *zplatform.surface.Surface,
    sdl: *zplatform.render.Renderer,
    gpu: Gpu,
    r: render.Renderer,

    fn init(rig: *Rig) !void {
        // SDL's calls belong on the thread that starts it: the tests'
        zplatform.app.setMainReady();
        try rig.s.init(gpa, std.testing.io, .{}, font.Fonts.default_bytes, &.{}, 1);
        errdefer rig.s.deinit();
        rig.surface = try .create(@intCast(rig.s.w), @intCast(rig.s.h), .argb8888); // safe: a grid's pixels, far inside a c_int
        errdefer rig.surface.destroy();
        rig.sdl = try zplatform.render.createSoftwareRenderer(rig.surface);
        errdefer rig.sdl.destroy();
        rig.gpu = try .init(gpa, rig.sdl);
        rig.r = .init(gpa, rig.gpu.backend());
        const bytes = try screen.bytes(gpa);
        defer gpa.free(bytes);
        rig.s.vt.feed(bytes);
    }

    fn deinit(rig: *Rig) void {
        rig.r.deinit();
        rig.gpu.deinit();
        rig.sdl.destroy();
        rig.surface.destroy();
        rig.s.deinit();
    }

    // The next frame as drawn, the caller's to free, and what drawing it took.
    fn frame(rig: *Rig) !struct { []u32, render.Stats } {
        rig.gpu.want_snap = true;
        const stats = rig.s.draw(&rig.r);
        try rig.gpu.finish();
        return .{ try gpa.dupe(u32, rig.gpu.snap.items), stats };
    }
};

test "a reset of the graphics device costs nothing on the screen: every glyph and picture is uploaded again" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const before, const first = try rig.frame();
    defer gpa.free(before);
    try std.testing.expectEqual(@as(u32, 2), first.images);

    // What a reset leaves of every texture. SDL's software renderer has no device to lose, so they are emptied here.
    const blank = try gpa.alloc(u8, render.atlas_size * render.atlas_size * 4);
    defer gpa.free(blank);
    @memset(blank, 0);
    try rig.gpu.atlas.update(null, blank, render.atlas_size * 4);
    var it = rig.gpu.images.valueIterator();
    while (it.next()) |i| try i.tex.update(null, blank[0 .. i.w * i.h * 4], @intCast(i.w * 4)); // safe: a picture's row, far inside a c_int
    const lost, const kept = try rig.frame();
    defer gpa.free(lost);
    try std.testing.expectEqual(@as(u32, 0), kept.uploads);
    try std.testing.expect(!std.mem.eql(u32, before, lost));

    const old = rig.gpu.atlas;
    try rig.gpu.reset();
    rig.r.reset();
    // none of the old textures is kept: on a device that was reset, SDL refuses new pixels for them
    try std.testing.expect(rig.gpu.atlas != old);
    try std.testing.expectEqual(@as(u32, 0), rig.gpu.images.count());
    const after, const again = try rig.frame();
    defer gpa.free(after);
    try std.testing.expectEqual(first.uploads, again.uploads);
    try std.testing.expectEqualSlices(u32, before, after);
}
