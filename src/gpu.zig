//! The renderer's backend on SDL3's renderer: Metal on macOS, Direct3D on
//! Windows, Vulkan or OpenGL on Linux, whichever SDL picks for the window.
//! The atlas is one RGBA texture of white with the coverage as alpha, each
//! picture a texture of its own, everything drawn in device pixels.
//!
//! The target is premultiplied, as a transparent window is composited: the
//! ground is cleared premultiplied, and every draw blends straight source
//! over premultiplied destination (colour SRC_ALPHA, ONE_MINUS_SRC_ALPHA;
//! alpha ONE, ONE_MINUS_SRC_ALPHA), so text and pictures stay whole over a
//! translucent background. A picture of the same size takes new pixels in
//! place: the texture is kept, never made again for each phase.
const std = @import("std");
const zplatform = @import("zplatform");
const render = @import("render.zig");
const Rect = render.Rect;
const Color = render.Color;
const sdl = zplatform.render;
const BlendMode = zplatform.blend_mode.BlendMode;

pub var uploaded: u64 = 0;
pub var uploaded_bytes: u64 = 0;

const Image = struct { tex: *sdl.Texture, w: u32, h: u32 };

pub const Gpu = struct {
    gpa: std.mem.Allocator,
    r: *sdl.Renderer,
    atlas: *sdl.Texture,
    blend: BlendMode,
    images: std.AutoHashMapUnmanaged(u64, Image) = .empty,
    scratch: std.ArrayList(u8) = .empty,
    w: u32 = 0,
    h: u32 = 0,
    /// Read the next frame back before it is presented: the window's own
    /// pixels, alpha and all, as premultiplied 0xAARRGGBB words.
    want_snap: bool = false,
    snap: std.ArrayList(u32) = .empty,
    /// The frame's first failure, for `finish`: the calls that draw return nothing.
    failed: ?Error = null,

    pub const Error = zplatform.Error || std.mem.Allocator.Error;

    pub fn init(gpa: std.mem.Allocator, r: *sdl.Renderer) Error!Gpu {
        const blend = zplatform.blend_mode.composeCustom(.src_alpha, .one_minus_src_alpha, .add, .one, .one_minus_src_alpha, .add);
        const atlas = try emptyAtlas(gpa, r, blend);
        errdefer atlas.destroy();
        try r.setDrawBlendMode(blend);
        return .{ .gpa = gpa, .r = r, .atlas = atlas, .blend = blend };
    }

    pub fn deinit(g: *Gpu) void {
        var it = g.images.valueIterator();
        while (it.next()) |i| i.tex.destroy();
        g.images.deinit(g.gpa);
        g.atlas.destroy();
        g.scratch.deinit(g.gpa);
        g.snap.deinit(g.gpa);
    }

    /// The graphics device was reset, and what every texture held went with it: the atlas is made again, empty, and
    /// the pictures are let go. What draws through this backend uploads them again (`render.Renderer.reset`).
    pub fn reset(g: *Gpu) Error!void {
        const atlas = try emptyAtlas(g.gpa, g.r, g.blend);
        g.atlas.destroy();
        g.atlas = atlas;
        var it = g.images.valueIterator();
        while (it.next()) |i| i.tex.destroy();
        g.images.clearRetainingCapacity();
    }

    /// Whether the frame just drawn was drawn whole: its first failure, once.
    pub fn finish(g: *Gpu) Error!void {
        defer g.failed = null;
        if (g.failed) |err| return err;
    }

    // Keeps the frame's first failure; the draws after it go on.
    fn keep(g: *Gpu, result: Error!void) void {
        result catch |err| {
            if (g.failed == null) g.failed = err;
        };
    }

    // As `keep`, for the calls that say whether they did it.
    fn kept(g: *Gpu, result: Error!void) bool {
        g.keep(result);
        return if (result) |_| true else |_| false;
    }

    // The atlas as it begins: white, and no coverage anywhere.
    fn emptyAtlas(gpa: std.mem.Allocator, r: *sdl.Renderer, blend: BlendMode) Error!*sdl.Texture {
        const atlas = try texture(r, render.atlas_size, render.atlas_size, blend);
        errdefer atlas.destroy();
        const n = render.atlas_size * render.atlas_size;
        const blank = try gpa.alloc(u8, n * 4);
        defer gpa.free(blank);
        for (0..n) |i| blank[i * 4 ..][0..4].* = .{ 255, 255, 255, 0 };
        try atlas.update(null, blank, render.atlas_size * 4);
        return atlas;
    }

    // An RGBA texture drawn pixel for pixel, blended as every draw is.
    fn texture(r: *sdl.Renderer, w: c_int, h: c_int, blend: BlendMode) zplatform.Error!*sdl.Texture {
        const tex = try r.createTexture(.{ .format = .rgba32, .width = w, .height = h });
        errdefer tex.destroy();
        try tex.setScaleMode(.nearest);
        try tex.setBlendMode(blend);
        return tex;
    }

    pub fn backend(g: *Gpu) render.Backend {
        return .{ .ptr = g, .vtable = &vtable };
    }

    const vtable: render.Backend.VTable = .{
        .begin = begin,
        .atlas = atlasUpload,
        .image = image,
        .drop = drop,
        .rect = rect,
        .glyph = glyph,
        .quad = quad,
        .present = present,
    };

    fn self(ptr: *anyopaque) *Gpu {
        return @ptrCast(@alignCast(ptr)); // safe: the backend's own pointer, made by `backend`
    }

    fn begin(ptr: *anyopaque, w: u32, h: u32, ground: Color) void {
        const g = self(ptr);
        g.w = w;
        g.h = h;
        const a = ground.a;
        g.keep(g.r.setDrawBlendMode(.none));
        g.keep(g.r.setDrawColor(.{ .r = mul(ground.r, a), .g = mul(ground.g, a), .b = mul(ground.b, a), .a = a }));
        g.keep(g.r.clear());
        g.keep(g.r.setDrawBlendMode(g.blend));
    }

    fn atlasUpload(ptr: *anyopaque, r: Rect, pixels: []const u8) bool {
        const g = self(ptr);
        return g.kept(g.newGlyph(r, pixels));
    }

    fn newGlyph(g: *Gpu, r: Rect, pixels: []const u8) Error!void {
        const n = @as(usize, r.w) * r.h;
        try g.scratch.resize(g.gpa, n * 4);
        for (0..n) |i| g.scratch.items[i * 4 ..][0..4].* = .{ 255, 255, 255, pixels[i] };
        // SDL keeps the draws queued before an update ahead of it
        try g.atlas.update(sdlRect(r), g.scratch.items, @intCast(r.w * 4));
    }

    fn image(ptr: *anyopaque, key: u64, w: u32, h: u32, rgba: []const u8) bool {
        const g = self(ptr);
        uploaded += 1;
        uploaded_bytes += rgba.len;
        if (g.images.getPtr(key)) |held| if (held.w == w and held.h == h) {
            return g.kept(held.tex.update(null, rgba, @intCast(w * 4)));
        };
        return g.kept(g.newImage(key, w, h, rgba));
    }

    fn newImage(g: *Gpu, key: u64, w: u32, h: u32, rgba: []const u8) Error!void {
        const tex = try texture(g.r, @intCast(w), @intCast(h), g.blend);
        errdefer tex.destroy();
        try tex.update(null, rgba, @intCast(w * 4));
        const slot = try g.images.getOrPut(g.gpa, key);
        if (slot.found_existing) slot.value_ptr.tex.destroy();
        slot.value_ptr.* = .{ .tex = tex, .w = w, .h = h };
    }

    fn drop(ptr: *anyopaque, key: u64) void {
        const g = self(ptr);
        if (g.images.fetchRemove(key)) |old| old.value.tex.destroy();
    }

    fn rect(ptr: *anyopaque, r: Rect, color: Color) void {
        const g = self(ptr);
        g.keep(g.r.setDrawColor(.{ .r = color.r, .g = color.g, .b = color.b, .a = color.a }));
        g.keep(g.r.renderFillRect(frect(r)));
    }

    fn glyph(ptr: *anyopaque, src: Rect, dst: Rect, color: Color) void {
        const g = self(ptr);
        g.keep(g.atlas.setColorMod(color.r, color.g, color.b));
        g.keep(g.atlas.setAlphaMod(color.a));
        g.keep(g.r.renderTexture(g.atlas, frect(src), frect(dst)));
    }

    fn quad(ptr: *anyopaque, key: u64, src: Rect, dst: Rect) void {
        const g = self(ptr);
        const held = g.images.get(key) orelse return;
        g.keep(g.r.renderTexture(held.tex, frect(src), frect(dst)));
    }

    fn present(ptr: *anyopaque) void {
        const g = self(ptr);
        if (g.want_snap) {
            g.want_snap = false;
            g.keep(g.read());
        }
        g.keep(g.r.present());
    }

    // The frame as drawn, before it is presented, into `snap`.
    fn read(g: *Gpu) Error!void {
        const surface = try g.r.readPixels(null);
        defer surface.destroy();
        const rgba = try surface.convert(.rgba32, .{});
        defer rgba.destroy();
        const bytes = rgba.getPixels() orelse return;
        const w: u32 = @intCast(rgba.getWidth());
        const h: u32 = @intCast(rgba.getHeight());
        const pitch: usize = @intCast(rgba.getPitch());
        try g.snap.resize(g.gpa, @as(usize, w) * h);
        for (0..h) |y| for (0..w) |x| {
            const p = bytes[y * pitch + x * 4 ..][0..4];
            g.snap.items[y * w + x] = (@as(u32, p[3]) << 24) | (@as(u32, p[0]) << 16) | (@as(u32, p[1]) << 8) | p[2];
        };
        g.w = w;
        g.h = h;
    }
};

fn sdlRect(r: Rect) zplatform.rect.Rect {
    return .{ .x = r.x, .y = r.y, .w = @intCast(r.w), .h = @intCast(r.h) };
}

fn frect(r: Rect) zplatform.rect.FRect {
    return .{ .x = @floatFromInt(r.x), .y = @floatFromInt(r.y), .w = @floatFromInt(r.w), .h = @floatFromInt(r.h) };
}

inline fn mul(a: u8, b: u8) u8 {
    const t: u32 = @as(u32, a) * b + 128;
    return @intCast((t + (t >> 8)) >> 8);
}
