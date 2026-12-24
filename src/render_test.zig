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
