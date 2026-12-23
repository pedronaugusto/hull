//! A screen a program could write, for the tests that compare a frame with another: text with accents, a ligature's
//! letters and a wide character, every style, the sixteen colours as grounds and as text, a translucent picture sent
//! whole and the same one placed again.
const std = @import("std");

/// The picture's side, in pixels.
const side = 32;

/// The screen's bytes, with the picture's own in them, the caller's to free.
pub fn bytes(gpa: std.mem.Allocator) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "\x1b[?25l\x1b[Hplain text, fi ffl éã中\r\n");
    try out.appendSlice(gpa, "\x1b[1mbold\x1b[0m \x1b[3mitalic\x1b[0m \x1b[1;3mboth\x1b[0m \x1b[4munderline\x1b[0m \x1b[7minverse\x1b[0m \x1b[2mfaint\x1b[0m \x1b[9mstruck\x1b[0m\r\n");
    for (0..16) |i| {
        const base: usize = if (i < 8) 30 else 82;
        try out.print(gpa, "\x1b[{d}m  \x1b[0m\x1b[{d}m##\x1b[0m", .{ base + 10 + i, base + i });
    }
    try out.appendSlice(gpa, "\r\n▀▄█▌▐▖▗ 🬀🬻\r\n");
    var rgba: [side * side * 4]u8 = undefined;
    for (0..side) |y| for (0..side) |x| {
        rgba[(y * side + x) * 4 ..][0..4].* = .{ @intCast(x * 8), @intCast(y * 8), 128, if (x < side / 2) 255 else 128 }; // safe: a side is 32, so neither passes 248
    };
    var text: [std.base64.standard.Encoder.calcSize(rgba.len)]u8 = undefined;
    const sent = std.base64.standard.Encoder.encode(&text, &rgba);
    // the protocol takes a picture's bytes 4096 at a time
    var at: usize = 0;
    while (at < sent.len) {
        const piece = sent[at..@min(at + 4096, sent.len)];
        const more = at + piece.len < sent.len;
        if (at == 0) try out.print(gpa, "\x1b_Ga=T,f=32,i=7,s={d},v={d},q=2,m={d};{s}\x1b\\", .{ side, side, @intFromBool(more), piece }) else try out.print(gpa, "\x1b_Gm={d};{s}\x1b\\", .{ @intFromBool(more), piece });
        at += piece.len;
    }
    try out.appendSlice(gpa, "  \x1b_Ga=p,i=7,p=2,q=2\x1b\\");
    return out.toOwnedSlice(gpa);
}
