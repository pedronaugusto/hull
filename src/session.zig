//! One program in one terminal: the program, its terminal, the faces it is
//! drawn in and where the grid sits. The window and the headless runner
//! both drive this; neither knows the other.
const std = @import("std");
const aegis = @import("aegis");
const config = @import("config.zig");
const theme = @import("theme.zig");
const font = @import("font.zig");
const render = @import("render.zig");
const vt_mod = @import("vt.zig");
const Program = @import("Program.zig");

pub const Vt = vt_mod.Vt;
const c = vt_mod.c;

/// A moment on the awake clock, the one AppKit's event timestamps are on (CLOCK_UPTIME_RAW on macOS).
pub const Instant = aegis.units.Instant(.awake, .nanosecond, i96);
/// The time between two moments.
pub const Span = aegis.units.Duration(.nanosecond, i96);

/// Now, on the awake clock.
pub fn now(io: std.Io) Instant {
    return .fromTimestamp(std.Io.Clock.awake.now(io), .exact);
}

/// The seconds from `start` to `end`, for a log line or a moment a run names.
pub fn seconds(start: Instant, end: Instant) f64 {
    return start.saturatingDurationTo(end).toSeconds(f64);
}

/// Variables that would tell the program it runs in another terminal.
const foreign = [_][]const u8{
    "TMUX",        "TMUX_PANE",           "STY",          "TERM_SESSION_ID", "VTE_VERSION",  "WT_SESSION",
    "LC_TERMINAL", "LC_TERMINAL_VERSION", "INSIDE_EMACS", "TERMINFO",        "TERM_PROGRAM", "TERM_PROGRAM_VERSION",
    "COLORTERM",   "TERM",
};
const foreign_prefixes = [_][]const u8{ "KITTY_", "GHOSTTY_", "ITERM_", "WEZTERM_", "ALACRITTY_", "KONSOLE_", "HULL_" };

/// How long one reading of the program's output goes on before the window has its turn.
const reading: Span = .literal("8ms");
/// How much of the output the terminal takes between looks at the clock.
const piece = 16 * 1024;
/// How long after the program's own end what it wrote may still come, where something it left running holds its
/// terminal open.
const last_words: Span = .literal("100ms");
/// How long a blinking cursor is shown, and then not.
const blink: Span = .literal("600ms");
const blink_whole: Span = .literal("1200ms");

pub const Session = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    app: config.App,
    fonts: font.Fonts,
    vt: Vt,
    program: Program = undefined,
    font_bytes: font.Fonts.Bytes,
    fallback: []const []const u8,
    /// Bumped when the faces change: the renderer's atlas starts over.
    font_epoch: u32 = 0,
    spawned: bool = false,
    ended: bool = false,
    /// Whether the last `pump` stopped at its time with more to read.
    behind: bool = false,
    /// When the cursor's blinking last began, shown: with the program's output and with a key, so it is there where
    /// something is going on.
    blink_from: Instant,
    /// Whether the window is the one typed to: in another a cursor does not blink.
    focused: bool = true,
    /// When the program was first seen to have ended with its terminal still open.
    gone_at: ?Instant = null,
    /// Device pixels per point.
    scale: f32,
    layout: render.Layout,
    /// The canvas size, device pixels.
    w: u32,
    h: u32,
    /// Bytes the program has written.
    output_bytes: u64 = 0,

    /// A session for `app` at `scale` device pixels per point, its window
    /// `cols`×`rows` cells. The program is not started yet.
    pub fn init(s: *Session, gpa: std.mem.Allocator, io: std.Io, app: config.App, font_bytes: font.Fonts.Bytes, fallback: []const []const u8, scale: f32) !void {
        const t = app.terminal;
        const colors = try config.colors(t);
        s.* = .{
            .gpa = gpa,
            .io = io,
            .app = app,
            .fonts = try font.Fonts.init(gpa, font_bytes, fallback, t.font_size * scale, t.adjust_cell_width * scale, t.adjust_cell_height * scale),
            .vt = undefined,
            .font_bytes = font_bytes,
            .fallback = fallback,
            .scale = scale,
            .blink_from = now(io),
            .layout = undefined,
            .w = 0,
            .h = 0,
        };
        errdefer s.fonts.deinit();
        const cw = s.fonts.cell_w;
        const ch = s.fonts.cell_h;
        const px = padX(s);
        const py = padY(s);
        s.w = app.window.cols * cw + 2 * px;
        s.h = app.window.rows * ch + 2 * py;
        s.layout = .{ .pad_x = px, .pad_y = py, .cell_w = cw, .cell_h = ch, .scale = scale };
        try s.vt.init(&s.io, app.window.cols, app.window.rows, cw, ch, colors, t);
    }

    pub fn deinit(s: *Session) void {
        if (s.spawned) s.program.stop();
        s.vt.deinit();
        s.fonts.deinit();
    }

    fn padX(s: *const Session) u32 {
        return @intFromFloat(@round(@as(f32, @floatFromInt(s.app.terminal.padding_x)) * s.scale));
    }
    fn padY(s: *const Session) u32 {
        return @intFromFloat(@round(@as(f32, @floatFromInt(s.app.terminal.padding_y)) * s.scale));
    }

    /// Starts the program: its argv, in `cwd`, with the parent's environment
    /// less any other terminal's, and hull's own. `wake` is called from
    /// another task when the program has written or said something.
    pub fn spawn(s: *Session, argv: []const []const u8, parent_env: *const std.process.Environ.Map, cwd: ?[]const u8, wake: ?Program.Wake) !void {
        var env: std.process.Environ.Map = .init(s.gpa);
        defer env.deinit();
        var it = parent_env.iterator();
        outer: while (it.next()) |e| {
            for (foreign) |k| if (std.mem.eql(u8, e.key_ptr.*, k)) continue :outer;
            for (foreign_prefixes) |p| if (std.mem.startsWith(u8, e.key_ptr.*, p)) continue :outer;
            try env.put(e.key_ptr.*, e.value_ptr.*);
        }
        // What the program may know: that it runs in hull, as which app, and
        // the settings hull owns that a program may offer its player.
        const own = [_][2][]const u8{
            .{ "TERM", "xterm-256color" },
            .{ "COLORTERM", "truecolor" },
            .{ "TERM_PROGRAM", "hull" },
            .{ "TERM_PROGRAM_VERSION", vt_mod.version },
            .{ "HULL", vt_mod.version },
            .{ "HULL_APP", s.app.id },
            .{ "HULL_THEME", s.app.terminal.theme },
        };
        for (own) |kv| try env.put(kv[0], kv[1]);
        if (parent_env.get("LANG") == null) try env.put("LANG", "en_US.UTF-8");
        try s.program.start(s.gpa, s.io, .{ .argv = argv, .environ = &env, .cwd = cwd, .size = s.winsize(), .wake = wake });
        s.spawned = true;
        s.vt.program = &s.program;
    }

    fn winsize(s: *const Session) Program.Size {
        return .{
            .rows = s.vt.rows,
            .cols = s.vt.cols,
            .x_pixel = @intCast(@min(@as(u32, s.vt.cols) * s.layout.cell_w, 65535)),
            .y_pixel = @intCast(@min(@as(u32, s.vt.rows) * s.layout.cell_h, 65535)),
        };
    }

    /// Reads what the program has written, for `reading` at most: one that writes without a pause is read on the next
    /// call, and waits meanwhile. Whether the program ended.
    pub fn pump(s: *Session) bool {
        s.behind = false;
        if (!s.spawned or s.ended) return s.ended;
        const start = now(s.io);
        var buf: [piece]u8 = undefined;
        while (true) {
            const n = s.program.take(&buf) orelse {
                s.ended = true;
                return true;
            };
            if (n == 0) {
                s.ended = s.gone(start);
                return s.ended;
            }
            s.output_bytes += n;
            s.blink_from = start;
            s.vt.feed(buf[0..n]);
            if (start.saturatingDurationTo(now(s.io)).compare(reading) != .lt) {
                s.behind = true;
                return false;
            }
        }
    }

    // Whether the program itself has ended, and long enough ago for its last output to have come. Linux keeps a
    // terminal open while anything the program started still holds it.
    fn gone(s: *Session, at: Instant) bool {
        if (s.program.status() == null) return false;
        const since = s.gone_at orelse {
            s.gone_at = at;
            return false;
        };
        return since.saturatingDurationTo(at).compare(last_words) != .lt;
    }

    /// The canvas is now `w`×`h` device pixels: the grid that fits, the
    /// leftover shared out as padding.
    pub fn resize(s: *Session, w: u32, h: u32) void {
        s.w = w;
        s.h = h;
        const cw = s.layout.cell_w;
        const ch = s.layout.cell_h;
        const px = padX(s);
        const py = padY(s);
        const cols: u16 = @intCast(@max(1, (w -| 2 * px) / cw));
        const rows: u16 = @intCast(@max(1, (h -| 2 * py) / ch));
        s.layout.pad_x = (w - @min(w, cols * cw)) / 2;
        s.layout.pad_y = (h - @min(h, rows * ch)) / 2;
        if (cols == s.vt.cols and rows == s.vt.rows and cw == s.vt.cell_w and ch == s.vt.cell_h) return;
        s.vt.resize(cols, rows, cw, ch);
        if (s.spawned) s.program.resize(s.winsize());
    }

    /// The faces at a new size: the cell, and so the grid, follow.
    pub fn setFontSize(s: *Session, pt: f32) !void {
        try s.setFaces(pt, s.scale);
        s.resize(s.w, s.h);
    }

    /// The canvas is on a display of `scale` device pixels per point, `w`×`h` of them: everything drawn keeps its
    /// size in points.
    pub fn setScale(s: *Session, scale: f32, w: u32, h: u32) !void {
        try s.setFaces(s.app.terminal.font_size, scale);
        s.scale = scale;
        s.layout.scale = scale;
        s.resize(w, h);
    }

    // The faces at `pt` points and `scale` pixels to each; as they were where they cannot be made.
    fn setFaces(s: *Session, pt: f32, scale: f32) !void {
        const t = s.app.terminal;
        const next = try font.Fonts.init(s.gpa, s.font_bytes, s.fallback, pt * scale, t.adjust_cell_width * scale, t.adjust_cell_height * scale);
        s.fonts.deinit();
        s.fonts = next;
        s.app.terminal.font_size = pt;
        s.font_epoch += 1;
        s.layout.cell_w = next.cell_w;
        s.layout.cell_h = next.cell_h;
    }

    pub fn setPadding(s: *Session, pt: u16) void {
        s.app.terminal.padding_x = pt;
        s.app.terminal.padding_y = pt;
        s.resize(s.w, s.h);
    }

    /// A theme's colours as the terminal's defaults, and the program told
    /// if it asked to hear of it (mode 2031): it asks OSC 4/10/11 again.
    pub fn setColors(s: *Session, colors: theme.Colors) void {
        s.vt.setColors(colors);
        if (s.vt.mode(c.ghostty_mode_new(2031, false))) s.send(if (colors.dark()) "\x1b[?997;1n" else "\x1b[?997;2n");
    }

    pub fn send(s: *Session, bytes: []const u8) void {
        if (s.spawned and !s.ended) _ = s.program.write(bytes);
    }

    pub fn key(s: *Session, k: vt_mod.Key) void {
        var buf: [128]u8 = undefined;
        s.blink_from = now(s.io);
        const out = s.vt.encodeKey(k, &buf);
        if (out.len > 0) s.send(out) else if (k.text.len > 0 and k.action != .release) s.send(k.text);
    }

    pub fn focus(s: *Session, focused: bool) void {
        var buf: [16]u8 = undefined;
        s.focused = focused;
        s.blink_from = now(s.io);
        s.send(s.vt.encodeFocus(focused, &buf));
    }

    /// Whether a cursor that blinks is in its half that is shown.
    pub fn cursorShown(s: *const Session, at: Instant) bool {
        return !s.focused or s.blinked(at).compare(blink) == .lt;
    }

    /// How long until `cursorShown` changes.
    pub fn untilBlink(s: *const Session, at: Instant) Span {
        const phase = s.blinked(at);
        return (if (phase.compare(blink) == .lt) blink else blink_whole).saturatingSub(phase);
    }

    // How far the cursor is in its blinking: shown for `blink`, and then not for as long.
    fn blinked(s: *const Session, at: Instant) Span {
        // a time since a moment past, by a length that is not zero
        return s.blink_from.saturatingDurationTo(at).mod(blink_whole) catch .fromRaw(0);
    }

    /// Draws and presents a frame through `r`.
    pub fn draw(s: *Session, r: *render.Renderer) render.Stats {
        if (r.epoch != s.font_epoch) {
            r.resetGlyphs();
            r.epoch = s.font_epoch;
        }
        r.cursor_shown = s.cursorShown(now(s.io));
        return r.draw(&s.vt, &s.fonts, s.w, s.h, s.layout);
    }
};
