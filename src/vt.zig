//! The program's terminal: libghostty-vt through its C API, with the
//! effects that answer the program (device attributes, version, sizes) and
//! the colours hull's theme starts it with. OSC 4, 10 and 11 queries are
//! answered by libghostty-vt from those colours; a program that sets them
//! changes them.
const std = @import("std");
pub const c = @import("c.zig").ghostty;
const theme_mod = @import("theme.zig");
const config = @import("config.zig");
const title_mod = @import("title.zig");
const Program = @import("Program.zig");

/// The version of `build.zig.zon`, which `--version`, `TERM_PROGRAM_VERSION` and the protocol's hello give.
pub const version = @import("hull_options").version;
pub const xtversion = "hull " ++ version;

pub const Vt = struct {
    term: c.GhosttyTerminal = null,
    render: c.GhosttyRenderState = null,
    rows_it: c.GhosttyRenderStateRowIterator = null,
    cells: c.GhosttyRenderStateRowCells = null,
    placements: c.GhosttyKittyGraphicsPlacementIterator = null,
    key_encoder: c.GhosttyKeyEncoder = null,
    key_event: c.GhosttyKeyEvent = null,

    /// The program the terminal answers.
    program: ?*Program = null,
    cols: u16,
    rows: u16,
    cell_w: u32,
    cell_h: u32,
    dark: bool,
    /// The background opacity drawn now, percent: the setting while
    /// windowed, 100 in full screen.
    opacity: u8 = 100,
    /// Set when the program changed its title.
    title_changed: bool = false,
    option_as_alt: c.GhosttyOptionAsAlt = c.GHOSTTY_OPTION_AS_ALT_TRUE,
    /// Bold text in one of the first eight colours is drawn in its bright one.
    bold_is_bright: bool = false,

    /// `io` is the caller's and outlives the terminal: a picture's decoder asks it for a cancel.
    pub fn init(v: *Vt, io: *const std.Io, cols: u16, rows: u16, cell_w: u32, cell_h: u32, colors: theme_mod.Colors, term_cfg: config.Terminal) !void {
        installPng(io);
        v.* = .{ .cols = cols, .rows = rows, .cell_w = cell_w, .cell_h = cell_h, .dark = colors.dark(), .opacity = term_cfg.background_opacity, .bold_is_bright = term_cfg.bold_is_bright };
        try ok(c.ghostty_terminal_new(null, &v.term, cols, rows));
        errdefer v.deinit();
        const lines: usize = term_cfg.scrollback;
        _ = c.ghostty_terminal_set(v.term, c.GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES, &lines);
        try ok(c.ghostty_terminal_resize(v.term, cols, rows, cell_w, cell_h));

        _ = c.ghostty_terminal_set(v.term, c.GHOSTTY_TERMINAL_OPT_USERDATA, v);
        _ = c.ghostty_terminal_set(v.term, c.GHOSTTY_TERMINAL_OPT_WRITE_PTY, @ptrCast(&writePty)); // safe: libghostty's out-parameter or option, of the type its header names
        _ = c.ghostty_terminal_set(v.term, c.GHOSTTY_TERMINAL_OPT_SIZE, @ptrCast(&size)); // safe: libghostty's out-parameter or option, of the type its header names
        _ = c.ghostty_terminal_set(v.term, c.GHOSTTY_TERMINAL_OPT_XTVERSION, @ptrCast(&xtVersion)); // safe: libghostty's out-parameter or option, of the type its header names
        _ = c.ghostty_terminal_set(v.term, c.GHOSTTY_TERMINAL_OPT_DEVICE_ATTRIBUTES, @ptrCast(&deviceAttributes)); // safe: libghostty's out-parameter or option, of the type its header names
        _ = c.ghostty_terminal_set(v.term, c.GHOSTTY_TERMINAL_OPT_COLOR_SCHEME, @ptrCast(&colorScheme)); // safe: libghostty's out-parameter or option, of the type its header names
        _ = c.ghostty_terminal_set(v.term, c.GHOSTTY_TERMINAL_OPT_TITLE_CHANGED, @ptrCast(&titleChanged)); // safe: libghostty's out-parameter or option, of the type its header names

        v.setColors(colors);

        var style: c.GhosttyTerminalCursorStyle = switch (term_cfg.cursor_style) {
            .block => c.GHOSTTY_TERMINAL_CURSOR_STYLE_BLOCK,
            .bar => c.GHOSTTY_TERMINAL_CURSOR_STYLE_BAR,
            .underline => c.GHOSTTY_TERMINAL_CURSOR_STYLE_UNDERLINE,
            .block_hollow => c.GHOSTTY_TERMINAL_CURSOR_STYLE_BLOCK_HOLLOW,
        };
        _ = c.ghostty_terminal_set(v.term, c.GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_STYLE, &style);
        var blink = term_cfg.cursor_blink;
        _ = c.ghostty_terminal_set(v.term, c.GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_BLINK, &blink);

        // Kitty graphics: on, with every medium a local program may use.
        var limit: u64 = 320 * 1024 * 1024;
        _ = c.ghostty_terminal_set(v.term, c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT, &limit);
        var yes = true;
        _ = c.ghostty_terminal_set(v.term, c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_FILE, &yes);
        // The temporary-file medium, restricted to the temporary directory.
        const tmp: []const u8 = if (std.c.getenv("TMPDIR")) |d| std.mem.span(d) else "/tmp";
        var tmp_s: c.GhosttyString = .{ .ptr = tmp.ptr, .len = tmp.len };
        _ = c.ghostty_terminal_set(v.term, c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_TEMP_FILE, &tmp_s);
        _ = c.ghostty_terminal_set(v.term, c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_SHARED_MEM, &yes);

        try ok(c.ghostty_render_state_new(null, &v.render));
        try ok(c.ghostty_render_state_row_iterator_new(null, &v.rows_it));
        try ok(c.ghostty_render_state_row_cells_new(null, &v.cells));
        try ok(c.ghostty_kitty_graphics_placement_iterator_new(null, &v.placements));
        try ok(c.ghostty_key_encoder_new(null, &v.key_encoder));
        try ok(c.ghostty_key_event_new(null, &v.key_event));
        v.option_as_alt = if (term_cfg.option_as_alt) c.GHOSTTY_OPTION_AS_ALT_TRUE else c.GHOSTTY_OPTION_AS_ALT_FALSE;
    }

    /// `colors` as the terminal's defaults: what OSC 4/10/11 report and
    /// what an OSC 104/110/111 reset returns to.
    pub fn setColors(v: *Vt, colors: theme_mod.Colors) void {
        v.dark = colors.dark();
        var fg = rgb(colors.foreground);
        var bg = rgb(colors.background);
        var cur = rgb(colors.cursor);
        var pal: [256]c.GhosttyColorRgb = undefined;
        for (colors.palette, 0..) |p, i| pal[i] = rgb(p);
        _ = c.ghostty_terminal_set(v.term, c.GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &fg);
        _ = c.ghostty_terminal_set(v.term, c.GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &bg);
        _ = c.ghostty_terminal_set(v.term, c.GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, &cur);
        _ = c.ghostty_terminal_set(v.term, c.GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, &pal);
    }

    pub fn deinit(v: *Vt) void {
        if (v.key_event) |e| c.ghostty_key_event_free(e);
        if (v.key_encoder) |e| c.ghostty_key_encoder_free(e);
        if (v.placements) |p| c.ghostty_kitty_graphics_placement_iterator_free(p);
        if (v.cells) |p| c.ghostty_render_state_row_cells_free(p);
        if (v.rows_it) |p| c.ghostty_render_state_row_iterator_free(p);
        if (v.render) |p| c.ghostty_render_state_free(p);
        if (v.term) |t| c.ghostty_terminal_free(t);
        v.term = null;
    }

    /// The program's output, into the terminal.
    pub fn feed(v: *Vt, bytes: []const u8) void {
        c.ghostty_terminal_vt_write(v.term, bytes.ptr, bytes.len);
    }

    pub fn resize(v: *Vt, cols: u16, rows: u16, cell_w: u32, cell_h: u32) void {
        v.cols = cols;
        v.rows = rows;
        v.cell_w = cell_w;
        v.cell_h = cell_h;
        _ = c.ghostty_terminal_resize(v.term, cols, rows, cell_w, cell_h);
    }

    pub fn mode(v: *Vt, m: c.GhosttyMode) bool {
        var q: c.GhosttyTerminalModeConfig = .{ .mode = m, .value = false };
        if (c.ghostty_terminal_get(v.term, c.GHOSTTY_TERMINAL_DATA_MODE, &q) != c.GHOSTTY_SUCCESS) return false;
        return q.value;
    }

    /// Whether the program is inside a synchronized update (mode 2026).
    pub fn synchronized(v: *Vt) bool {
        return v.mode(c.ghostty_mode_new(2026, false));
    }

    /// The title the program set, or empty, as `title.clean` leaves it; the caller's to free. libghostty drops a
    /// title that is not UTF-8, and cuts one past 1024 bytes there, inside a character where one lies across.
    pub fn title(v: *Vt, gpa: std.mem.Allocator) std.mem.Allocator.Error![:0]u8 {
        var s: c.GhosttyString = .{ .ptr = null, .len = 0 };
        const none = c.ghostty_terminal_get(v.term, c.GHOSTTY_TERMINAL_DATA_TITLE, &s) != c.GHOSTTY_SUCCESS or s.ptr == null;
        return title_mod.clean(gpa, if (none) "" else s.ptr[0..s.len]);
    }

    /// Encodes one key for the program in the modes it asked for (the
    /// kitty keyboard protocol among them) into `out`.
    pub fn encodeKey(v: *Vt, k: Key, out: []u8) []const u8 {
        c.ghostty_key_encoder_setopt_from_terminal(v.key_encoder, v.term);
        // Alt sends ESC before the key, as xterm's metaSendsEscape and every
        // macOS terminal with Option as Alt do; mode 1036 is off by default.
        var esc = true;
        c.ghostty_key_encoder_setopt(v.key_encoder, c.GHOSTTY_KEY_ENCODER_OPT_ALT_ESC_PREFIX, &esc);
        c.ghostty_key_encoder_setopt(v.key_encoder, c.GHOSTTY_KEY_ENCODER_OPT_MACOS_OPTION_AS_ALT, &v.option_as_alt);
        const e = v.key_event;
        c.ghostty_key_event_set_action(e, @backingInt(k.action));
        c.ghostty_key_event_set_key(e, k.key);
        c.ghostty_key_event_set_mods(e, k.mods);
        c.ghostty_key_event_set_consumed_mods(e, k.consumed);
        c.ghostty_key_event_set_unshifted_codepoint(e, k.unshifted);
        c.ghostty_key_event_set_composing(e, false);
        if (k.text.len > 0 and k.action != .release)
            c.ghostty_key_event_set_utf8(e, k.text.ptr, k.text.len)
        else
            c.ghostty_key_event_set_utf8(e, null, 0);
        var n: usize = 0;
        if (c.ghostty_key_encoder_encode(v.key_encoder, e, out.ptr, out.len, &n) != c.GHOSTTY_SUCCESS) return "";
        return out[0..n];
    }

    /// Focus in or out, if the program asked to hear it (mode 1004).
    pub fn encodeFocus(v: *Vt, focused: bool, out: []u8) []const u8 {
        if (!v.mode(c.ghostty_mode_new(1004, false))) return "";
        var n: usize = 0;
        if (c.ghostty_focus_encode(if (focused) c.GHOSTTY_FOCUS_GAINED else c.GHOSTTY_FOCUS_LOST, out.ptr, out.len, &n) != c.GHOSTTY_SUCCESS) return "";
        return out[0..n];
    }

    // An answer goes to a program that reads; one that asks and does not read is not answered past a bound.
    fn reply(v: *Vt, bytes: []const u8) void {
        if (v.program) |p| _ = p.answer(bytes);
    }
};

/// One key as the platform saw it, for `Vt.encodeKey`.
pub const Key = @import("key.zig").Key;

/// PNG pictures (`f=100`): libghostty-vt built as a C library has no decoder and takes the embedder's, one for the
/// process, as hull has one terminal: the last one made is whose `io` it asks.
fn installPng(io: *const std.Io) void {
    _ = c.ghostty_sys_set(c.GHOSTTY_SYS_OPT_USERDATA, io);
    _ = c.ghostty_sys_set(c.GHOSTTY_SYS_OPT_DECODE_PNG, @ptrCast(&decodePng)); // safe: libghostty's out-parameter or option, of the type its header names
}

fn decodePng(ud: ?*anyopaque, allocator: [*c]const c.GhosttyAllocator, data: [*c]const u8, len: usize, out: [*c]c.GhosttySysImage) callconv(.c) bool {
    const io: *const std.Io = @ptrCast(@alignCast(ud.?)); // safe: the userdata installPng set, the terminal's own Io
    var img = @import("png.zig").read(std.heap.c_allocator, io.*, .init(data[0..len])) catch return false;
    defer img.deinit();
    const buf = c.ghostty_alloc(allocator, img.pixels.len);
    if (buf == null) return false;
    @memcpy(buf[0..img.pixels.len], img.pixels);
    out.* = .{ .width = img.width.raw(), .height = img.height.raw(), .data = buf, .data_len = img.pixels.len };
    return true;
}

fn ok(r: c.GhosttyResult) !void {
    if (r != c.GHOSTTY_SUCCESS) return error.Ghostty;
}

pub fn rgb(x: theme_mod.Rgb) c.GhosttyColorRgb {
    return .{ .r = x.r, .g = x.g, .b = x.b };
}

fn self(ud: ?*anyopaque) *Vt {
    return @ptrCast(@alignCast(ud.?)); // safe: the userdata init set to this Vt
}

fn writePty(_: c.GhosttyTerminal, ud: ?*anyopaque, data: [*c]const u8, len: usize) callconv(.c) void {
    self(ud).reply(data[0..len]);
}

fn size(_: c.GhosttyTerminal, ud: ?*anyopaque, out: [*c]c.GhosttySizeReportSize) callconv(.c) bool {
    const v = self(ud);
    out.* = .{ .rows = v.rows, .columns = v.cols, .cell_width = v.cell_w, .cell_height = v.cell_h };
    return true;
}

fn xtVersion(_: c.GhosttyTerminal, _: ?*anyopaque) callconv(.c) c.GhosttyString {
    return .{ .ptr = xtversion.ptr, .len = xtversion.len };
}

fn deviceAttributes(_: c.GhosttyTerminal, _: ?*anyopaque, out: [*c]c.GhosttyDeviceAttributes) callconv(.c) bool {
    // DA1 as Ghostty answers: VT220 with 132 columns, selective erase
    // and ANSI colour; no sixel, so a program looks for kitty pictures.
    out.*.primary.conformance_level = c.GHOSTTY_DA_CONFORMANCE_VT220;
    out.*.primary.features[0] = c.GHOSTTY_DA_FEATURE_COLUMNS_132;
    out.*.primary.features[1] = c.GHOSTTY_DA_FEATURE_SELECTIVE_ERASE;
    out.*.primary.features[2] = c.GHOSTTY_DA_FEATURE_ANSI_COLOR;
    out.*.primary.num_features = 3;
    out.*.secondary.device_type = c.GHOSTTY_DA_DEVICE_TYPE_VT220;
    out.*.secondary.firmware_version = 1;
    out.*.secondary.rom_cartridge = 0;
    out.*.tertiary.unit_id = 0;
    return true;
}

fn colorScheme(_: c.GhosttyTerminal, ud: ?*anyopaque, out: [*c]c.GhosttyColorScheme) callconv(.c) bool {
    out.* = if (self(ud).dark) c.GHOSTTY_COLOR_SCHEME_DARK else c.GHOSTTY_COLOR_SCHEME_LIGHT;
    return true;
}

fn titleChanged(_: c.GhosttyTerminal, ud: ?*anyopaque) callconv(.c) void {
    self(ud).title_changed = true;
}

test "the program's calloc is the platform's, and gives memory that is zero" {
    // libghostty-vt built without libc brings one of its own that returns null
    const memory: [*]u8 = @ptrCast(std.c.calloc(4, 16) orelse return error.TestUnexpectedResult);
    defer std.c.free(memory);
    try std.testing.expect(std.mem.allEqual(u8, memory[0..64], 0));
}

test "a title is text whatever the program sends: a broken one is not taken, a long one is not cut inside a character" {
    const gpa = std.testing.allocator;
    var v: Vt = undefined;
    try v.init(&std.testing.io, 80, 24, 8, 16, theme_mod.byName("rose-pine").?.colors(), .{});
    defer v.deinit();
    const expect = struct {
        fn title(vt: *Vt, want: []const u8) !void {
            const got = try vt.title(gpa);
            defer gpa.free(got);
            try std.testing.expectEqualStrings(want, got);
        }
    }.title;
    v.feed("\x1b]2;notes é\x1b\\");
    try expect(&v, "notes é");
    // a sequence cut short, by ST and by BEL, as OSC 2 and as OSC 0: libghostty keeps the title it had
    for ([_][]const u8{ "\x1b]2;ab\xe4\xb8\x1b\\", "\x1b]2;ab\xc3\x07", "\x1b]0;\xffab\x07" }) |broken| {
        v.feed(broken);
        try expect(&v, "notes é");
    }
    v.feed("\x1b]2;a\x7f\u{85}b\x07");
    try expect(&v, "ab");
    // é across the byte libghostty cuts at
    const long: [1023]u8 = @splat('a');
    v.feed("\x1b]2;" ++ long ++ "é tail\x07");
    try expect(&v, &long);
}
