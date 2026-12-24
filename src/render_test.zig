//! Frames of a terminal with no program and no window: what is fed to it, drawn by the CPU's backend.
const std = @import("std");
const Cpu = @import("cpu.zig").Cpu;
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
        try rig.s.init(gpa, testing.io, .{ .window = .{ .cols = 20, .rows = 4 } }, font.Fonts.default_bytes, &.{}, 1);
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
