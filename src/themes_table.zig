//! Ghostty's themes as `tools/themes.zig` writes them while hull is built: the
//! one place hull imports the table. theme.zig reads its colours.
pub const all = @import("ghostty_themes").all;
