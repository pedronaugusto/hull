//! The pixels a frame is drawn into on the CPU, or read back from the window: what the PNG writer takes.

/// Premultiplied pixels, one 0xAARRGGBB word each (BGRA bytes).
pub const Canvas = struct {
    px: []u32 = &.{},
    w: u32 = 0,
    h: u32 = 0,

    pub fn row(cv: Canvas, y: u32) []u32 {
        return cv.px[y * cv.w ..][0..cv.w];
    }
};
