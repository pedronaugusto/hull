//! PNG both ways, by aperture: a canvas written for a headless frame or the window's own, and a program's kitty
//! picture sent as `f=100` read, as libghostty-vt built as a C library has no decoder and asks its embedder for one.
//!
//! What is read is the program's, so nothing in it is believed: aperture charges the pixels, the memory and the work
//! to `limits` before it spends them, and a picture past them, or that breaks PNG's rules, is refused.
const std = @import("std");
const aegis = @import("aegis");
const aperture = @import("aperture");
const Canvas = @import("canvas.zig").Canvas;

/// A picture's side: none past any full-screen window.
const Side = aegis.int.Ranged(u32, 1, 8192);

/// The largest picture read: so many pixels that one, as RGBA, holds at most 128 MiB, and room to decode it from 16-bit
/// samples.
const limits: aperture.Limits = .{ .pixels = .fromRaw(1 << 25), .work = .fromRaw(1 << 25), .memory = .literal("512MiB") };

pub const ReadError = aperture.png.InitError || aperture.png.ReadError;

/// The picture `input` holds, straight RGBA, the caller's to `deinit`.
pub fn read(gpa: std.mem.Allocator, io: std.Io, input: aegis.input.Untrusted([]const u8)) ReadError!aperture.Image {
    var reader: std.Io.Reader = .fixed(input.readForParse());
    var decoder = try aperture.png.Decoder.init(gpa, &reader, .{ .limits = limits });
    defer decoder.deinit();
    const info = decoder.info();
    for ([_]aperture.Dimension{ info.width, info.height }) |side| _ = Side.init(side.raw()) catch return error.TooLarge;
    return decoder.decode(io, .rgba8);
}

pub const WriteError = aperture.png.EncodeError || error{
    /// The canvas has no pixels.
    Empty,
};

/// `cv` as an RGBA PNG: premultiplied in the canvas, straight in the file.
pub fn write(gpa: std.mem.Allocator, cv: Canvas, out: *std.Io.Writer) WriteError!void {
    const w = aperture.Dimension.init(cv.w) catch return error.Empty;
    const h = aperture.Dimension.init(cv.h) catch return error.Empty;
    const bytes = try gpa.alloc(u8, cv.px.len * 8);
    defer gpa.free(bytes);
    const held, const straight = .{ bytes[0 .. cv.px.len * 4], bytes[cv.px.len * 4 ..] };
    for (cv.px, 0..) |p, i| held[i * 4 ..][0..4].* = .{ @truncate(p >> 16), @truncate(p >> 8), @truncate(p), @truncate(p >> 24) };
    const file: aperture.Mutable = .{ .width = w, .height = h, .format = .rgba8, .stride = .fromRaw(@as(usize, cv.w) * 4), .pixels = straight };
    aperture.convert(file, .{ .width = w, .height = h, .format = .rgba8_premultiplied, .stride = file.stride, .pixels = held }, .{}) catch
        aegis.assert.never("one size, and neither format a palette's");
    try aperture.png.encode(gpa, out, file.view(), .{ .reduce = false });
}

const testing = std.testing;

// A canvas's PNG, the caller's to free.
fn written(px: []u32, w: u32) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try write(testing.allocator, .{ .px = px, .w = w, .h = @intCast(px.len / w) }, &out.writer); // safe: a test's few pixels
    return out.toOwnedSlice();
}

test "a PNG hull wrote reads back, its colours straight" {
    var px = [_]u32{ 0xff112233, 0x80402010, 0x00000000, 0xffffffff };
    const file = try written(&px, 2);
    defer testing.allocator.free(file);
    var img = try read(testing.allocator, testing.io, .init(file));
    defer img.deinit();
    try testing.expectEqual(@as(u32, 2), img.width.raw());
    try testing.expectEqualSlices(u8, &.{ 0x11, 0x22, 0x33, 0xff, 0x80, 0x40, 0x20, 0x80, 0, 0, 0, 0, 0xff, 0xff, 0xff, 0xff }, img.pixels);
}

test "a canvas with no pixels is refused, never a file that is no PNG" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectError(error.Empty, write(testing.allocator, .{}, &out.writer));
}

test "a picture too wide, one of too many pixels, or one changed on its way is refused" {
    const wide = try testing.allocator.alloc(u32, Side.maximum + 1);
    defer testing.allocator.free(wide);
    @memset(wide, 0xff112233);
    const long = try written(wide, @intCast(wide.len)); // safe: 8193
    defer testing.allocator.free(long);
    try testing.expectError(error.TooLarge, read(testing.allocator, testing.io, .init(long)));

    var px = [_]u32{ 0xff112233, 0x80000000, 0x00000000, 0xffffffff };
    const file = try written(&px, 2);
    defer testing.allocator.free(file);
    // the header says 8192x8192, its own checksum right: refused before a pixel is allocated
    var vast = file[0..33].*;
    std.mem.writeInt(u32, vast[16..20], 8192, .big);
    std.mem.writeInt(u32, vast[20..24], 8192, .big);
    std.mem.writeInt(u32, vast[29..33], std.hash.Crc32.hash(vast[12..29]), .big);
    try testing.expectError(error.TooLarge, read(testing.allocator, testing.io, .init(&vast)));
    // a bit of the pixels' data
    file[45] ^= 1;
    try testing.expectError(error.Corrupt, read(testing.allocator, testing.io, .init(file)));
}

test "any bytes after a picture's header decode or are refused, never crash" {
    const shakedown = @import("shakedown");
    var px = [_]u32{ 0xff112233, 0x80000000, 0x00000000, 0xffffffff };
    const file = try written(&px, 2);
    defer testing.allocator.free(file);
    try shakedown.check(testing.allocator, @as([]const u8, file[0..33]), struct {
        fn one(header: []const u8, case: *shakedown.Case) anyerror!void {
            var input: [4096]u8 = undefined;
            @memcpy(input[0..header.len], header);
            const n = shakedown.gen.bytesInto(case.source, input[header.len..]).len;
            var img = read(testing.allocator, testing.io, .init(input[0 .. header.len + n])) catch return;
            img.deinit();
        }
    }.one, .{});
}
