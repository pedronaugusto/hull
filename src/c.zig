//! The C headers hull reads, as translate-c writes them: the one place hull
//! imports them. Each is its header alone, and only what names one needs its
//! module: the keys script and the fuzz job read libghostty's key types with
//! neither its library nor SDL.

/// libghostty-vt's: the terminal, and its key types.
pub const ghostty = @import("vt");
/// SDL3's: the window (window.zig) and its renderer (gpu.zig).
pub const sdl = @import("sdl");
