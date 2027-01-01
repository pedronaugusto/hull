//! hull: any terminal program in a window of its own, or headless. Its command line is `cli.zig`'s;
//! `hull --help` says it.
const std = @import("std");
const builtin = @import("builtin");
const ensign = @import("ensign");
const Cli = @import("cli.zig").Cli;
const config = @import("config.zig");
const input = @import("input.zig");
const font = @import("font.zig");
const Session = @import("session.zig").Session;
const headless = @import("headless.zig");
const window = @import("window.zig");

pub const std_options: std.Options = .{ .log_level = .info };

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const cli = ensign.parseOrExit(Cli, init);

    // The app: --app, else the bundle's own, else hull's defaults.
    const exe_dir = try std.process.executableDirPathAlloc(io, arena);
    const bundled = try resources(arena, builtin.target.os.tag, exe_dir);
    const dir = cli.app orelse if (exists(io, try std.Io.Dir.path.join(arena, &.{ bundled, "hull.zon" }))) bundled else null;
    var app: config.App = if (dir) |d| try readApp(gpa, io, arena, d) else .{};
    if (cli.theme) |t| app.terminal.theme = t;
    if (cli.opacity) |o| app.terminal.background_opacity = config.clampOpacity(o);
    if (cli.size) |grid| {
        app.window.cols = grid.cols;
        app.window.rows = grid.rows;
    }
    if (cli.program.len > 0) app.program = cli.program;
    // an app with no program named runs the one its build bundled
    if (app.program.len == 0 and dir != null) if (try bundledProgram(io, arena, bundled)) |p| {
        app.program = try arena.dupe([]const u8, &.{p});
    };
    if (app.program.len == 0) {
        std.log.err("no program: give one after --, or an app whose hull.zon names it", .{});
        return error.NoProgram;
    }
    // A bare program name is the bundle's (`program` in its resources),
    // or beside hull, or in the app's directory: as it is, or as Windows
    // names a program.
    var argv = try arena.dupe([]const u8, app.program);
    if (!std.Io.Dir.path.isAbsolute(argv[0]) and std.mem.findScalar(u8, argv[0], '/') == null) {
        const places = [_][]const u8{
            try std.Io.Dir.path.join(arena, &.{ bundled, "program", argv[0] }),
            try std.Io.Dir.path.join(arena, &.{ exe_dir, argv[0] }),
            if (dir) |d| try std.Io.Dir.path.join(arena, &.{ d, argv[0] }) else "",
        };
        for (places) |place| if (place.len > 0) if (try runnable(io, arena, place)) |p| {
            argv[0] = try std.Io.Dir.path.resolveAlloc(arena, &.{ try std.process.currentPathAlloc(io, arena), p });
            break;
        };
    } else if (!std.Io.Dir.path.isAbsolute(argv[0])) {
        argv[0] = try std.Io.Dir.path.resolveAlloc(arena, &.{ try std.process.currentPathAlloc(io, arena), argv[0] });
    }
    const bytes = try fontBytes(io, arena, dir, app.terminal);
    var fallback: std.ArrayList([]const u8) = .empty;
    for (app.terminal.font_fallback) |name| {
        const path = if (std.Io.Dir.path.isAbsolute(name)) name else if (dir) |d| try std.Io.Dir.path.join(arena, &.{ d, name }) else continue;
        const b = input.read(io, path, arena, input.font_limit) catch |err| {
            std.log.warn("{s}: {t}; drawn without it", .{ path, err });
            continue;
        };
        try fallback.append(arena, b);
    }

    if (cli.headless) |out| {
        const presses = try headless.parsePresses(arena, cli.keys);
        var s: Session = undefined;
        try s.init(gpa, io, app, bytes, fallback.items, cli.scale);
        defer s.deinit();
        try s.spawn(argv, init.environ_map, null, null);
        try headless.run(gpa, io, &s, .{ .out = out, .at = cli.at, .also = cli.also, .presses = presses, .fullscreen = cli.fullscreen });
        return;
    }
    try window.run(gpa, .{ .app = app, .bytes = bytes, .fallback = fallback.items, .argv = argv, .env = init.environ_map, .cwd = startIn(cli.app == null and dir != null, try std.process.currentPathAlloc(io, arena), init.environ_map.get("HOME")) }, .{
        .snap = init.environ_map.get("HULL_SNAP"),
        .diag = init.environ_map.get("HULL_DIAG") != null,
        .io = io,
    });
}

// Where a packaged app keeps its hull.zon, its fonts and its program, as `tools/bundle.zig` lays it out: beside the
// runner, but in a macOS bundle's Resources.
fn resources(arena: std.mem.Allocator, os: std.Target.Os.Tag, exe_dir: []const u8) std.mem.Allocator.Error![]const u8 {
    return if (os == .macos) std.Io.Dir.path.join(arena, &.{ exe_dir, "..", "Resources" }) else exe_dir;
}

// The program at `path`, with its extension where the system gives one and it is left out.
fn runnable(io: std.Io, arena: std.mem.Allocator, path: []const u8) !?[]const u8 {
    if (exists(io, path)) return path;
    const named = try arena.print("{s}{s}", .{ path, builtin.target.exeFileExt() });
    return if (exists(io, named)) named else null;
}

// Where the program starts: null for the folder hull was started in, which its arguments are named from. An app
// opened as one is started in no folder of the player's, and at the root by macOS: it starts in their home.
fn startIn(bundle: bool, current: []const u8, home: ?[]const u8) ?[]const u8 {
    return if (bundle or std.mem.eql(u8, current, "/")) home else null;
}

test "a packaged app's own files are where the bundler puts them" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const path = std.Io.Dir.path;
    try std.testing.expectEqualStrings(try path.join(arena.allocator(), &.{ "exe", "..", "Resources" }), try resources(arena.allocator(), .macos, "exe"));
    for ([_]std.Target.Os.Tag{ .linux, .windows }) |os| try std.testing.expectEqualStrings("exe", try resources(arena.allocator(), os, "exe"));
}

test "a program named on the command line starts where hull was started, and an app's in the player's home" {
    try std.testing.expectEqual(null, startIn(false, "/tmp/notes", "/home/a"));
    try std.testing.expectEqualStrings("/home/a", startIn(true, "/tmp/notes", "/home/a").?);
    try std.testing.expectEqualStrings("/home/a", startIn(false, "/", "/home/a").?);
    try std.testing.expectEqual(null, startIn(true, "/", null));
}

// The app in `dir`'s hull.zon; what it was refused for is logged.
fn readApp(gpa: std.mem.Allocator, io: std.Io, arena: std.mem.Allocator, dir: []const u8) !config.App {
    const path = try std.Io.Dir.path.join(arena, &.{ dir, "hull.zon" });
    const src = try input.readSource(io, path, arena, input.app_limit);
    return switch (try config.parse(gpa, arena, src)) {
        .app => |a| a,
        .refused => |refusals| {
            config.logRefusals(path, refusals);
            return error.BadConfig;
        },
    };
}

fn fontBytes(io: std.Io, arena: std.mem.Allocator, dir: ?[]const u8, t: config.Terminal) !font.Fonts.Bytes {
    var b = font.Fonts.default_bytes;
    const names = [4]?[]const u8{ t.font, t.font_bold, t.font_italic, t.font_bold_italic };
    const d = dir orelse return b;
    if (names[0] != null) b = .{ "", "", "", "" };
    for (names, 0..) |n, i| if (n) |name| {
        const path = try std.Io.Dir.path.join(arena, &.{ d, name });
        b[i] = try input.read(io, path, arena, input.font_limit);
    };
    for (&b) |*x| if (x.len == 0) {
        x.* = b[0];
    };
    return b;
}

// The program in an app's Resources/program, if there is one.
fn bundledProgram(io: std.Io, arena: std.mem.Allocator, bundled: []const u8) !?[]const u8 {
    var dir = std.Io.Dir.cwd().openDir(io, try std.Io.Dir.path.join(arena, &.{ bundled, "program" }), .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var it = dir.iterate();
    const entry = (try it.next(io)) orelse return null;
    return try std.Io.Dir.path.join(arena, &.{ bundled, "program", entry.name });
}

fn exists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

test {
    _ = @import("theme.zig");
    _ = @import("config.zig");
    _ = @import("vt.zig");
    _ = @import("title.zig");
    _ = @import("font.zig");
    _ = @import("render.zig");
    _ = @import("render_test.zig");
    _ = @import("cpu.zig");
    _ = @import("gpu_test.zig");
    _ = @import("keys.zig");
    _ = @import("presses.zig");
    _ = @import("key.zig");
    _ = @import("png.zig");
    _ = @import("cli.zig");
    _ = @import("session_test.zig");
    _ = @import("settings.zig");
    _ = @import("settings_test.zig");
    _ = @import("Program.zig");
    _ = @import("headless.zig");
    _ = @import("diag.zig");
    _ = @import("window_test.zig");
    _ = @import("properties.zig");
}
