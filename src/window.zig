//! hull's window, on SDL3: one program, one window, drawn by SDL's renderer
//! (Metal on macOS). The program's tasks read its output and wake the
//! loop with an event of hull's own; the loop feeds the terminal, draws
//! when something changed, and otherwise waits in SDL for a key, a resize
//! or more output.
//!
//! A key and the text it typed come as two events, the key first; a press
//! waits for its text until the next event or the end of the batch. Text
//! with no key before it is an input method committing.
const std = @import("std");
const builtin = @import("builtin");
const zplatform = @import("zplatform");
const events = zplatform.events;
const keyboard = zplatform.keyboard;
const video = zplatform.video;
const config = @import("config.zig");
const font = @import("font.zig");
const render = @import("render.zig");
const gpu_mod = @import("gpu.zig");
const Gpu = gpu_mod.Gpu;
const log = std.log.scoped(.hull);
const keys = @import("keys.zig");
const session_mod = @import("session.zig");
const Session = session_mod.Session;
const now = session_mod.now;
const seconds = session_mod.seconds;
const Instant = session_mod.Instant;
const Span = session_mod.Span;
const vt_mod = @import("vt.zig");
const settings_mod = @import("settings.zig");
const diag = @import("diag.zig");
const c = vt_mod.c;

/// How long the loop waits for an event with nothing to draw, before it looks around again.
const idle: Span = .literal("500ms");
/// How long it sleeps while a synchronized update holds the frame back.
const held: Span = .literal("5ms");

pub const Options = struct {
    io: std.Io,
    /// Write the window's own frame at this moment as a PNG: "path@seconds".
    snap: ?[]const u8 = null,
    /// Say what hull holds every two seconds, each key, and the spread of what it measured at the end (HULL_DIAG).
    diag: bool = false,
};

const Pending = struct {
    key: vt_mod.Key,
    text: [8]u8 = undefined,
    /// The modifiers as SDL said them, and the character the key types without Alt.
    mod: keyboard.Keymod = .{},
    typed: u32 = 0,
};

const Win = struct {
    s: *Session,
    app: config.App,
    pending: ?Pending = null,
    /// Whose keys these are, and what they type: this system's and SDL's, but in a test.
    os: std.Target.Os.Tag = builtin.target.os.tag,
    layout: *const fn (keyboard.Scancode, keyboard.Keymod) u32 = character,
    dirty: bool = true,
    key_at: ?Instant = null,
    output_at: ?Instant = null,
    latencies: diag.Samples = .{},
    draws: diag.Samples = .{},
    /// Whether each key is said (HULL_DIAG).
    diag: bool = false,
};

var win: *Win = undefined;

/// What the window runs: the app, its faces, and its program with its environment and where it starts.
pub const Start = struct {
    app: config.App,
    bytes: font.Fonts.Bytes,
    fallback: []const []const u8 = &.{},
    argv: []const []const u8,
    env: *const std.process.Environ.Map,
    cwd: ?[]const u8 = null,
};

/// The window, from its first frame to its close.
pub fn run(gpa: std.mem.Allocator, start: Start, opts: Options) !void {
    var loop: Loop = undefined;
    try loop.open(gpa, start, opts);
    defer loop.close();
    errdefer sayWhy();
    while (try loop.turn()) {}
    if (opts.diag) report(gpa, &loop);
}

// SDL's last message, for a failure that ends hull: the error it returns has no words of its own.
fn sayWhy() void {
    if (zplatform.lastError().len > 0) log.err("SDL's last message: {s}", .{zplatform.lastError()});
}

// The window at the grid's size, and no smaller than the app allows.
fn fit(window: *video.Window, s: *Session, policy: config.Window) zplatform.Error!void {
    const density = try window.getPixelDensity();
    try window.setSize(units(s.w, density), units(s.h, density));
    try least(window, s, policy);
    const size = try window.getSizeInPixels();
    s.resize(@intCast(size.w), @intCast(size.h)); // safe: a window's pixels are never negative
}

// No smaller than the app allows, where the window may change its size.
fn least(window: *video.Window, s: *Session, policy: config.Window) zplatform.Error!void {
    if (!policy.resizable) return;
    const mw = policy.min_cols * s.layout.cell_w + 2 * s.layout.pad_x;
    const mh = policy.min_rows * s.layout.cell_h + 2 * s.layout.pad_y;
    const density = try window.getPixelDensity();
    try window.setMinimumSize(units(mw, density), units(mh, density));
}

// Asks for full screen or a window: the change comes as an event, and a refusal leaves the window as it was.
fn fullscreen(window: *video.Window, on: bool) void {
    window.setFullscreen(on) catch log.warn("full screen not changed: {s}", .{zplatform.lastError()});
}

// `px` device pixels as a window's size is given: in points on macOS and Wayland, in pixels on Windows and X11.
fn units(px: u32, density: f32) c_int {
    return @intFromFloat(@round(@as(f32, @floatFromInt(px)) / density)); // safe: a window's size, far inside a c_int
}

/// One turn of the window after another: its events, the program's output, its size and settings, and a frame
/// when something changed.
pub const Loop = struct {
    gpa: std.mem.Allocator,
    app: config.App,
    opts: Options,
    t_main: Instant,
    t_window: Instant,
    window: *video.Window,
    renderer: *zplatform.render.Renderer,
    s: Session,
    st: settings_mod.Settings,
    gpu: Gpu,
    r: render.Renderer,
    wake_event: events.EventType,
    w: Win,
    snap_at: ?f64 = null,
    snap_path: []const u8 = "",
    last_mem: ?Instant = null,
    closing: bool = false,
    sync_since: ?Instant = null,
    /// Whether the last frame failed, so a run of failures is said once.
    frame_failed: bool = false,
    /// Room for the events of a drain.
    buffer: [64]events.Event = undefined,

    /// SDL started, the window shown and the program running in it. `l` stays where it is until `close`: the
    /// terminal, the renderer and the program's tasks point into it.
    pub fn open(l: *Loop, gpa: std.mem.Allocator, start: Start, opts: Options) !void {
        const app = start.app;
        const t_main = now(opts.io);
        const name = try gpa.dupeSentinel(u8, app.name, 0);
        defer gpa.free(name);
        const version = try gpa.dupeSentinel(u8, app.version, 0);
        defer gpa.free(version);
        const id = try gpa.dupeSentinel(u8, app.id, 0);
        defer gpa.free(id);
        // the app's own name in the menu and the Dock, never hull's
        try zplatform.app.setMetadata(.{ .name = name, .version = version, .identifier = id });
        zplatform.hints.set(zplatform.c.hints.SDL_HINT_VIDEO_MAC_FULLSCREEN_SPACES, "1", .{}) catch log.debug("full screen as the environment's own hint has it", .{});
        // SDL would follow the close of its last window with a quit of its own, which the loop takes for a second asking
        try zplatform.hints.set(zplatform.c.hints.SDL_HINT_QUIT_ON_LAST_WINDOW_CLOSE, "0", .{ .priority = .override });
        zplatform.init(.{ .video = true }) catch |err| {
            sayWhy();
            return err;
        };
        errdefer zplatform.quit();
        errdefer sayWhy();

        const window = try video.createWindow(.{
            .title = name,
            .width = 800,
            .height = 600,
            .flags = .{ .high_pixel_density = true, .transparent = true, .hidden = true, .resizable = app.window.resizable },
        });
        errdefer window.destroy();
        const renderer = try zplatform.render.createRenderer(window, .{ .vsync = @fromBackingInt(1) });
        errdefer renderer.destroy();
        l.* = .{
            .gpa = gpa,
            .app = app,
            .opts = opts,
            .t_main = t_main,
            .t_window = now(opts.io),
            .window = window,
            .renderer = renderer,
            .s = undefined,
            .st = undefined,
            .gpu = undefined,
            .r = undefined,
            .wake_event = undefined,
            .w = .{ .s = &l.s, .app = app, .diag = opts.diag },
        };
        try l.s.init(gpa, opts.io, app, start.bytes, start.fallback, try window.getDisplayScale());
        errdefer l.s.deinit();
        try fit(window, &l.s, app.window);
        try window.show();

        l.gpu = try .init(gpa, renderer);
        errdefer l.gpu.deinit();
        l.r = .init(gpa, l.gpu.backend());
        errdefer l.r.deinit();

        l.st = .init(gpa, app.terminal);
        errdefer l.st.deinit();
        l.st.load(opts.io, start.env, app.id);
        try l.st.applyLoaded(&l.s);
        l.wake_event = (events.register(1) orelse return error.NoEventType).first;
        try l.s.spawn(start.argv, start.env, start.cwd, .{ .context = &l.wake_event, .call = wake });
        l.st.hello(&l.s);
        if (l.st.fullscreen) fullscreen(window, true);
        try keyboard.startTextInput(window, .{});
        win = &l.w;
        l.snapAt(opts.snap);
    }

    /// The program ended, the window gone and SDL stopped.
    pub fn close(l: *Loop) void {
        l.w.latencies.deinit(l.gpa);
        l.w.draws.deinit(l.gpa);
        l.st.deinit();
        l.r.deinit();
        l.gpu.deinit();
        l.s.deinit();
        l.renderer.destroy();
        l.window.destroy();
        zplatform.quit();
    }

    // HULL_SNAP: "path@seconds".
    fn snapAt(l: *Loop, spec: ?[]const u8) void {
        const at = spec orelse return;
        const i = std.mem.findScalarLast(u8, at, '@') orelse return;
        l.snap_path = at[0..i];
        l.snap_at = std.fmt.parseFloat(f64, at[i + 1 ..]) catch null;
    }

    /// A turn; false once the window is to close.
    pub fn turn(l: *Loop) !bool {
        if (!try l.take()) return false;
        flushPending();
        l.memory();
        if (l.output() and l.app.window.quit_with_program) return false;
        try l.state();
        l.frame();
        return true;
    }

    // Every event waiting, a key held for its text until the next; false on quitting. With nothing else to do it
    // waits for the first.
    fn take(l: *Loop) !bool {
        if (l.patience()) |most| {
            const first = try events.waitTimeout(l.opts.io, .{ .duration = .{ .raw = most.toIoDuration(), .clock = .awake } }) orelse return true;
            // before the drain: its pump frees the text of an event taken earlier
            if (!try l.handle(&first)) return false;
        }
        var batch = try events.drain(&l.buffer);
        while (batch.next()) |event| if (!try l.handle(event)) return false;
        return true;
    }

    /// How long to wait for something to happen: until a blinking cursor's next change, half a second at most; null
    /// with a frame to draw or output left to read.
    pub fn patience(l: *Loop) ?Span {
        if (l.w.dirty or l.s.behind) return null;
        if (!l.r.blinks or !l.s.focused) return idle;
        const next = l.s.untilBlink(now(l.opts.io));
        return if (next.compare(idle) == .lt) next else idle;
    }

    // One event; false on quitting.
    fn handle(l: *Loop, event: *const events.Event) (error{RendererLost} || Gpu.Error)!bool {
        switch (event.kind()) {
            .quit, .window_close_requested => {
                const k = l.app.window.close_key orelse return false;
                if (l.closing or l.s.ended) return false;
                // the program decides: it hears the key and ends itself
                if (@import("headless.zig").named(k)) |press| l.s.key(press);
                l.closing = true;
            },
            .key_down, .key_up => |key| onKey(key),
            .text_input => |text| onText(text.getText()),
            .window_focus_gained => l.s.focus(true),
            .window_focus_lost => l.s.focus(false),
            .window_pixel_size_changed, .window_exposed => l.w.dirty = true,
            // Direct3D and Vulkan: the device is back, and every texture is to be made again
            .render_device_reset => {
                try l.gpu.reset();
                l.r.reset();
                l.w.dirty = true;
            },
            .render_device_lost => return error.RendererLost,
            else => {},
        }
        return true;
    }

    // HULL_DIAG: what hull holds, every two seconds.
    fn memory(l: *Loop) void {
        if (!l.opts.diag) return;
        const t = now(l.opts.io);
        if (l.last_mem) |last| if (last.saturatingDurationTo(t).compare(.literal("2s")) == .lt) return;
        l.last_mem = t;
        const ru = diag.usage(diag.getpid()) orelse return;
        log.info("t={d:.1}s footprint {d:.1} MB resident {d:.1} MB uploads {d} ({d} MB)", .{ seconds(l.t_main, t), mb(ru.phys_footprint), mb(ru.resident_size), gpu_mod.uploaded, gpu_mod.uploaded_bytes >> 20 });
    }

    // The program's output, into the terminal; whether the program has ended.
    fn output(l: *Loop) bool {
        const before = l.s.output_bytes;
        const ended = l.s.pump();
        if (l.s.output_bytes > before) {
            l.w.dirty = true;
            if (l.w.key_at != null and l.w.output_at == null) l.w.output_at = now(l.opts.io);
        }
        return ended;
    }

    // The window's size and its display's scale, the settings channel, full screen and the title.
    fn state(l: *Loop) !void {
        const s = &l.s;
        const size = try l.window.getSizeInPixels();
        const w: u32 = @intCast(size.w); // safe: a window's pixels are never negative
        const h: u32 = @intCast(size.h); // safe: as above
        // a display of another scale, or this one's own known only now that the window is on it
        const scale = try l.window.getDisplayScale();
        if (scale != s.scale) {
            try s.setScale(scale, w, h);
            try least(l.window, s, l.app.window);
            l.w.dirty = true;
        } else if (w != s.w or h != s.h) {
            s.resize(w, h);
            l.w.dirty = true;
        }
        const full = l.window.getFlags().fullscreen;
        const effects = l.st.service(l.opts.io, s);
        if (effects.redraw) l.w.dirty = true;
        if (effects.fullscreen and l.st.fullscreen != full) fullscreen(l.window, l.st.fullscreen);
        if (full != l.st.is_fullscreen) {
            l.st.windowFullscreen(s, full);
            l.w.dirty = true;
        }
        if (!s.vt.title_changed) return;
        s.vt.title_changed = false;
        if (!l.app.window.program_title) return;
        const z = s.vt.title(l.gpa) catch |err| {
            log.warn("the program's title not shown: {t}", .{err});
            return;
        };
        defer l.gpa.free(z);
        l.window.setTitle(z) catch log.warn("the program's title not shown: {s}", .{zplatform.lastError()});
    }

    // A frame when something changed and no synchronized update is holding it back (up to a second).
    fn frame(l: *Loop) void {
        const synced = l.s.vt.synchronized();
        if (synced) {
            if (l.sync_since == null) l.sync_since = now(l.opts.io);
        } else l.sync_since = null;
        const hold = synced and l.sync_since.?.saturatingDurationTo(now(l.opts.io)).compare(.literal("1s")) == .lt;
        if (l.snap_at) |at| if (seconds(l.t_main, now(l.opts.io)) >= at) {
            l.snap_at = null;
            l.gpu.want_snap = true;
            l.w.dirty = true;
        };
        if (l.r.blinks and l.s.cursorShown(now(l.opts.io)) != l.r.cursor_shown) l.w.dirty = true;
        if (!l.w.dirty or hold) {
            // with more of the update to read, reading it is what ends the hold
            if (hold and !l.s.behind) zplatform.timer.delay(held.toIoDuration());
            return;
        }
        l.w.dirty = false;
        const t0 = now(l.opts.io);
        _ = l.s.draw(&l.r);
        l.drawn(l.gpu.finish());
        const t1 = now(l.opts.io);
        if (l.opts.diag) l.w.draws.keep(l.gpa, t0.saturatingDurationTo(t1));
        if (l.gpu.snap.items.len > 0) {
            diag.saveSnap(l.gpa, l.opts.io, l.snap_path, l.gpu.snap.items, l.gpu.w, l.gpu.h) catch |err| log.warn("{s}: {t}; the frame not written", .{ l.snap_path, err });
            l.gpu.snap.clearRetainingCapacity();
        }
        if (l.w.output_at == null) return;
        if (l.opts.diag) l.w.latencies.keep(l.gpa, l.w.key_at.?.saturatingDurationTo(t1));
        l.w.key_at = null;
        l.w.output_at = null;
    }

    // How the frame just drawn went. What failed can pass, as when macOS has no drawable for a covered window: the
    // next change draws again, and a run of failures is said once.
    fn drawn(l: *Loop, result: Gpu.Error!void) void {
        if (result) |_| {
            l.frame_failed = false;
        } else |err| {
            if (!l.frame_failed) log.warn("a frame not drawn whole: {t} (SDL's last message: {s})", .{ err, zplatform.lastError() });
            l.frame_failed = true;
        }
    }
};

fn mb(bytes: u64) f64 {
    return @as(f64, @floatFromInt(bytes)) / 1048576;
}

fn report(gpa: std.mem.Allocator, l: *Loop) void {
    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    reportTo(&buf.writer, l) catch |err| {
        log.warn("the report not written: {t}", .{err});
        return;
    };
    log.info("{s}", .{buf.written()});
}

fn reportTo(o: *std.Io.Writer, l: *Loop) !void {
    try o.print("hull (SDL3, {s}): {d}x{d} cells, window in {d:.1} ms\n", .{ video.getCurrentDriver() orelse "?", l.s.vt.cols, l.s.vt.rows, seconds(l.t_main, l.t_window) * 1000 });
    try diag.stat(o, "key to frame", l.w.latencies.items.items);
    try diag.stat(o, "draw + present", l.w.draws.items.items);
    if (diag.usage(diag.getpid())) |ru| try o.print("memory: {d:.1} MB footprint, {d:.1} MB resident\n", .{ mb(ru.phys_footprint), mb(ru.resident_size) });
}

// SDL's event queue takes events from any task.
fn wake(context: *anyopaque) void {
    const wake_event: *const events.EventType = @ptrCast(@alignCast(context)); // safe: the window's wake event, given as its context
    var event: events.Event = .zero;
    event.user.type = wake_event.toRaw();
    // a full queue already has what wakes the loop
    events.push(&event) catch |err| log.debug("the window not woken: {t}", .{err});
}

fn send(k: vt_mod.Key) void {
    if (win.diag) log.debug("key {t} {d} mods={d} text={s} cp={d}", .{ k.action, k.key, k.mods, k.text, k.unshifted });
    if (k.action != .release and win.key_at == null) win.key_at = now(win.s.io);
    win.s.key(k);
}

fn flushPending() void {
    if (win.pending) |p| {
        win.pending = null;
        var k = p.key;
        if (k.text.len > 0) k.text = p.text[0..k.text.len];
        send(k);
    }
}

fn onKey(e: *const events.KeyboardEvent) void {
    flushPending();
    // the key's own character on the layout, with no modifiers
    const unshifted = win.layout(e.scancode, .{});
    const shift = e.mod.lshift or e.mod.rshift;
    const typed = if (shift) win.layout(e.scancode, .{ .lshift = true }) else unshifted;
    // AltGr and a character of its own: no Alt of the key's, and its text is what it types
    const alt_gr = keys.altGr(win.os, @backingInt(e.mod), typed, .{ .layout = win.layout(e.scancode, .{ .mode = true, .lshift = shift }) });
    const k: vt_mod.Key = .{
        .action = if (!e.down) .release else if (e.repeat) .repeat else .press,
        .key = keys.key(@backingInt(e.scancode)),
        .mods = if (alt_gr) keys.modsUnderAltGr(@backingInt(e.mod)) else keys.mods(@backingInt(e.mod)),
        .unshifted = unshifted,
    };
    if (k.action == .release) return send(k);
    win.pending = .{ .key = k, .mod = e.mod, .typed = typed };
    // Option as Alt: the character the key types on the layout as if Option were not held
    // (Ghostty's macos-option-as-alt), so legacy encoding can send ESC x
    if (k.mods & c.GHOSTTY_MODS_ALT != 0 and win.app.terminal.option_as_alt and typed >= 0x20 and typed < 0x7f) {
        const p = &win.pending.?;
        if (typed != unshifted) p.key.consumed |= c.GHOSTTY_MODS_SHIFT;
        p.text[0] = @intCast(typed); // safe: ASCII, by the test above
        p.key.text = p.text[0..1];
    }
}

// The character a key types on the layout with `mod` held, or 0 for one that types none.
fn character(scancode: keyboard.Scancode, mod: keyboard.Keymod) u32 {
    const code = @backingInt(scancode.getKey(mod, false));
    const named = keyboard.Keycode.scancode_mask | keyboard.Keycode.extended_mask;
    return if (code < 0x110000 and code & named == 0) code else 0;
}

fn onText(text: []const u8) void {
    if (text.len == 0) return;
    if (win.pending) |*p| {
        // the text says it was AltGr where the layout did not
        if (keys.altGr(win.os, @backingInt(p.mod), p.typed, .{ .text = text })) p.key.mods = keys.modsUnderAltGr(@backingInt(p.mod));
        // Option as Alt: the key goes as itself with Alt, not as what macOS composed for Option
        if (p.key.mods & c.GHOSTTY_MODS_ALT != 0 and win.app.terminal.option_as_alt) return flushPending();
        // more than a key types: an input method committing, by the key SDL gave before it
        if (text.len > p.text.len) {
            win.pending = null;
            return win.s.send(text);
        }
        @memcpy(p.text[0..text.len], text);
        p.key.text = p.text[0..text.len];
        if (p.key.mods & c.GHOSTTY_MODS_SHIFT != 0) p.key.consumed |= c.GHOSTTY_MODS_SHIFT;
        if (p.key.mods & c.GHOSTTY_MODS_ALT != 0) p.key.consumed |= c.GHOSTTY_MODS_ALT;
        flushPending();
    } else {
        // text with no key: an input method committing
        win.s.send(text);
    }
}
