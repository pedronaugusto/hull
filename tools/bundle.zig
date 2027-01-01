//! An app's bundle, made where the app is built:
//!
//!     hull-bundle make [--icon <icon.png>] <os> <hull> <program> <hull.zon> <out-dir> <deps.d>
//!     hull-bundle check [--frame <frame.png>] <os> <out-dir> <name>
//!
//! The bundle is the app's, never hull's: its name, identifier and version
//! come from the app's hull.zon. hull's runner is its executable, renamed to
//! the app's name so the process, the Dock and the menus say it; the program
//! rides in Resources/program, and hull.zon and the fonts it names in
//! Resources; `<deps.d>` tells the build of those fonts, which it reads in
//! hull.zon alone. On macOS that is
//! `<name>.app`, sealed with an ad-hoc signature; elsewhere a folder of the
//! app's name with all of it beside the runner, until each platform's
//! installer is made. `<os>` is the one the app runs on, by Zig's name for
//! it, which need not be the one it is built on.
const std = @import("std");
const builtin = @import("builtin");
const ensign = @import("ensign");
const config = @import("config");

const Io = std.Io;
const Dir = Io.Dir;

/// The system an app runs on, by Zig's name for it.
const System = struct {
    tag: std.Target.Os.Tag,

    pub const ensign_value = .{ .contract = 1, .expected = "a system by Zig's name for it, such as macos", .parse = parse };

    pub fn parse(bytes: []const u8) ?System {
        return .{ .tag = std.meta.stringToEnum(std.Target.Os.Tag, bytes) orelse return null };
    }

    pub fn format(s: System, w: *Io.Writer) Io.Writer.Error!void {
        try w.writeAll(@tagName(s.tag));
    }
};

const Cli = struct {
    command: union(enum) { make: Make, check: Check },

    /// What a bundle is made from, and where.
    const Make = struct {
        icon: ?[]const u8 = null,
        os: System,
        runner: []const u8,
        program: []const u8,
        config: []const u8,
        out: []const u8,
        deps: []const u8,

        pub const spec: ensign.Spec(@This()) = .{
            .about = "Make an app's bundle",
            .options = .{
                .icon = .{ .value_name = "ICON.png", .hint = .file, .help = "A square PNG; the app has no icon of its own when not given" },
                .os = .{ .positional = true, .help = "The system the app runs on" },
                .runner = .{ .positional = true, .hint = .file, .help = "hull, built for that system" },
                .program = .{ .positional = true, .hint = .file, .help = "The program inside" },
                .config = .{ .positional = true, .hint = .file, .help = "The app's hull.zon" },
                .out = .{ .positional = true, .hint = .directory, .help = "Where the bundle goes" },
                .deps = .{ .positional = true, .hint = .file, .help = "Where the fonts hull.zon names are written, for the build" },
            },
        };
    };

    /// The bundle to check.
    const Check = struct {
        frame: ?[]const u8 = null,
        os: System,
        out: []const u8,
        name: []const u8,

        pub const spec: ensign.Spec(@This()) = .{
            .about = "Check that a bundle is whole",
            .options = .{
                .frame = .{ .value_name = "FRAME.png", .hint = .file, .help = "Run the app too, and write a frame of it" },
                .os = .{ .positional = true, .help = "The system the app runs on" },
                .out = .{ .positional = true, .hint = .directory, .help = "Where the bundle is" },
                .name = .{ .positional = true, .help = "The app's name" },
            },
        };
    };

    pub const spec: ensign.Spec(@This()) = .{ .name = "hull-bundle", .about = "Make a terminal program's app, or check one" };
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    switch (ensign.parseOrExit(Cli, init).command) {
        .make => |m| {
            const zon = try Dir.cwd().readFileAllocOptions(io, m.config, arena, .limited(1 << 20), .of(u8), 0);
            const app = switch (try config.parse(arena, arena, zon)) {
                .app => |a| a,
                .refused => |refusals| {
                    config.logRefusals(m.config, refusals);
                    return error.BadConfig;
                },
            };
            try bundle(io, arena, app, .{ .os = m.os.tag, .out = m.out, .name = app.name }, .{ .runner = m.runner, .program = m.program, .config = m.config, .icon = m.icon, .deps = m.deps });
        },
        .check => |c| {
            const at: Place = .{ .os = c.os.tag, .out = c.out, .name = c.name };
            try check(io, arena, at);
            if (c.frame) |frame| try runs(io, arena, at, frame);
        },
    }
}

test "a bundle is made for the system named, its icon left out or given, and a system Zig does not know is refused" {
    const gpa = std.testing.allocator;
    const paths = [_][]const u8{ "hull", "hello", "app/hull.zon", "out", "fonts.d" };
    for ([_]?[]const u8{ null, "icon.png" }) |icon| {
        const given: []const []const u8 = if (icon) |path| &.{ "--icon", path } else &.{};
        const args = try std.mem.concat(gpa, []const u8, &.{ &.{"make"}, given, &.{"windows"}, &paths });
        defer gpa.free(args);
        const cli = (try ensign.parse(Cli, gpa, args, .{})).parsed;
        defer ensign.free(Cli, gpa, &cli);
        const m = cli.command.make;
        try std.testing.expectEqual(.windows, m.os.tag);
        if (icon) |path| try std.testing.expectEqualStrings(path, m.icon.?) else try std.testing.expectEqual(null, m.icon);
        for (paths, [_][]const u8{ m.runner, m.program, m.config, m.out, m.deps }) |want, got| try std.testing.expectEqualStrings(want, got);
    }
    try std.testing.expectError(error.InvalidValue, ensign.parse(Cli, gpa, &.{ "check", "winows", "out", "Hello" }, .{}));
}

/// A bundle: the system it is for, the folder it is in and the app's name. What it holds, where.
const Place = struct {
    os: std.Target.Os.Tag,
    out: []const u8,
    name: []const u8,

    fn root(p: Place, arena: std.mem.Allocator) ![]const u8 {
        return if (p.os == .macos) arena.print("{s}/{s}.app/Contents", .{ p.out, p.name }) else arena.print("{s}/{s}", .{ p.out, p.name });
    }

    fn exeDir(p: Place, arena: std.mem.Allocator) ![]const u8 {
        return if (p.os == .macos) arena.print("{s}/MacOS", .{try p.root(arena)}) else p.root(arena);
    }

    // The runner, as the system names a program.
    fn exe(p: Place, arena: std.mem.Allocator) ![]const u8 {
        return arena.print("{s}/{s}{s}", .{ try p.exeDir(arena), p.name, if (p.os == .windows) ".exe" else "" });
    }

    // Where the runner looks for the rest (`resources` in src/main.zig).
    fn resources(p: Place, arena: std.mem.Allocator) ![]const u8 {
        return if (p.os == .macos) arena.print("{s}/Resources", .{try p.root(arena)}) else p.root(arena);
    }
};

const Paths = struct { runner: []const u8, program: []const u8, config: []const u8, icon: ?[]const u8, deps: []const u8 };

fn bundle(io: Io, arena: std.mem.Allocator, app: config.App, at: Place, p: Paths) !void {
    const root = try at.root(arena);
    const res = try at.resources(arena);
    const cwd = Dir.cwd();
    try cwd.createDirPath(io, try at.exeDir(arena));
    try cwd.createDirPath(io, try arena.print("{s}/program", .{res}));
    try cwd.copyFile(p.runner, cwd, try at.exe(arena), io, .{});
    try cwd.copyFile(p.program, cwd, try arena.print("{s}/program/{s}", .{ res, std.Io.Dir.path.basename(p.program) }), io, .{});
    try cwd.copyFile(p.config, cwd, try arena.print("{s}/hull.zon", .{res}), io, .{});
    try fonts(io, arena, app, p, res);
    if (at.os != .macos) return;
    const icon = if (p.icon) |path| try icns(io, arena, path, try arena.print("{s}/AppIcon.icns", .{res})) else false;
    try cwd.writeFile(io, .{ .sub_path = try arena.print("{s}/Info.plist", .{root}), .data = try plist(arena, app, icon) });
    // ad-hoc, so Apple silicon runs what was copied and the bundle is sealed; a release signs it properly
    for ([_][]const u8{
        try arena.print("{s}/program/{s}", .{ res, std.Io.Dir.path.basename(p.program) }),
        try arena.print("{s}/{s}.app", .{ at.out, app.name }),
    }) |path| if (try sign(io, arena, path)) |why| {
        std.log.err("{s}: not signed: {s}", .{ path, why });
        return error.NotSigned;
    };
}

// The fonts hull.zon names, from beside it to beside its copy, and told to the build as what the bundle was made from.
fn fonts(io: Io, arena: std.mem.Allocator, app: config.App, p: Paths, res: []const u8) !void {
    const cwd = Dir.cwd();
    const path = std.Io.Dir.path;
    const from = path.dirname(p.config) orelse ".";
    const here = try std.process.currentPathAlloc(io, arena);
    var deps: Io.Writer.Allocating = .init(arena);
    try deps.writer.writeAll("bundle:");
    for (try config.fontFiles(arena, app.terminal)) |name| {
        if (!inside(name)) {
            std.log.err("{s}: the font \"{s}\" is not beside it: an app carries its fonts in its hull.zon's folder", .{ p.config, name });
            return error.FontOutside;
        }
        const source = try path.join(arena, &.{ from, name });
        const copy = try path.join(arena, &.{ res, name });
        try cwd.createDirPath(io, path.dirname(copy).?);
        cwd.copyFile(source, cwd, copy, io, .{}) catch |err| {
            std.log.err("{s}: the font \"{s}\" it names: {t}", .{ p.config, name, err });
            return error.FontNotCopied;
        };
        try deps.writer.print(" \"{s}\"", .{try path.resolveAlloc(arena, &.{ here, source })});
    }
    try deps.writer.writeAll("\n");
    try cwd.writeFile(io, .{ .sub_path = p.deps, .data = deps.written() });
}

// Whether `name` stays in the folder it is named from.
fn inside(name: []const u8) bool {
    if (std.Io.Dir.path.isAbsolute(name)) return false;
    var parts = std.mem.tokenizeAny(u8, name, "/\\");
    while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return false;
    return true;
}

test "a font is carried from hull.zon's folder, and from nowhere else" {
    for ([_][]const u8{ "Mine.ttf", "fonts/Mine.ttf" }) |name| try std.testing.expect(inside(name));
    for ([_][]const u8{ "../Mine.ttf", "fonts/../../Mine.ttf" }) |name| try std.testing.expect(!inside(name));
}

fn plist(arena: std.mem.Allocator, app: config.App, icon: bool) ![]const u8 {
    return arena.print(
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        \\<plist version="1.0">
        \\<dict>
        \\  <key>CFBundleName</key><string>{[name]f}</string>
        \\  <key>CFBundleDisplayName</key><string>{[name]f}</string>
        \\  <key>CFBundleExecutable</key><string>{[name]f}</string>
        \\  <key>CFBundleIdentifier</key><string>{[id]f}</string>
        \\  <key>CFBundleVersion</key><string>{[version]f}</string>
        \\  <key>CFBundleShortVersionString</key><string>{[version]f}</string>
        \\  <key>CFBundlePackageType</key><string>APPL</string>
        \\  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
        \\{[icon]s}  <key>LSMinimumSystemVersion</key><string>13.0</string>
        \\  <key>NSHighResolutionCapable</key><true/>
        \\  <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
        \\</dict>
        \\</plist>
        \\
    , .{
        .name = Xml{ .s = app.name },
        .id = Xml{ .s = app.id },
        .version = Xml{ .s = app.version },
        .icon = if (icon) "  <key>CFBundleIconFile</key><string>AppIcon</string>\n" else "",
    });
}

/// Text as XML says it: `&`, `<` and `>` escaped.
const Xml = struct {
    s: []const u8,

    pub fn format(x: Xml, w: *Io.Writer) Io.Writer.Error!void {
        for (x.s) |ch| switch (ch) {
            '&' => try w.writeAll("&amp;"),
            '<' => try w.writeAll("&lt;"),
            '>' => try w.writeAll("&gt;"),
            else => try w.writeByte(ch),
        };
    }
};

// An .icns holding the PNG as it is, under the type of its size: macOS scales it for every place it shows.
fn icns(io: Io, arena: std.mem.Allocator, png_path: []const u8, out: []const u8) !bool {
    const png = try Dir.cwd().readFileAlloc(io, png_path, arena, .limited(16 << 20));
    if (png.len < 24 or !std.mem.eql(u8, png[0..8], "\x89PNG\r\n\x1a\n")) return error.IconNotPng;
    const w = std.mem.readInt(u32, png[16..20], .big);
    const h = std.mem.readInt(u32, png[20..24], .big);
    if (w != h) return error.IconNotSquare;
    const kind: *const [4]u8 = switch (w) {
        16 => "icp4",
        32 => "icp5",
        64 => "icp6",
        128 => "ic07",
        256 => "ic08",
        512 => "ic09",
        1024 => "ic10",
        else => return error.IconSize,
    };
    var data: std.ArrayList(u8) = .empty;
    const total: u32 = @intCast(8 + 8 + png.len); // safe: held below 16 MiB
    try data.appendSlice(arena, "icns");
    try data.appendSlice(arena, &std.mem.toBytes(std.mem.nativeToBig(u32, total)));
    try data.appendSlice(arena, kind);
    try data.appendSlice(arena, &std.mem.toBytes(std.mem.nativeToBig(u32, @as(u32, @intCast(8 + png.len))))); // safe: as above
    try data.appendSlice(arena, png);
    try Dir.cwd().writeFile(io, .{ .sub_path = out, .data = data.items });
    return true;
}

// An ad-hoc signature: null, or what codesign refused it for. A machine without codesign leaves the bundle unsigned.
fn sign(io: Io, arena: std.mem.Allocator, path: []const u8) !?[]const u8 {
    const r = std.process.run(arena, io, .{ .argv = &.{ "codesign", "--force", "--sign", "-", path } }) catch |err| switch (err) {
        error.FileNotFound => {
            std.log.info("{s}: left unsigned, this machine has no codesign", .{path});
            return null;
        },
        else => return err,
    };
    if (r.term.success()) return null;
    const why = std.mem.trim(u8, r.stderr, " \r\n");
    return if (why.len > 0) why else "codesign says no more";
}

test "what codesign refuses is told in its own words" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const why = (try sign(std.testing.io, arena.allocator(), "no/such/bundle.app")).?;
    try std.testing.expect(std.mem.find(u8, why, "no/such/bundle.app") != null);
}

// The bundle is the app's: its executable, its program, its hull.zon and, on macOS, its Info.plist.
fn check(io: Io, arena: std.mem.Allocator, at: Place) !void {
    const res = try at.resources(arena);
    const cwd = Dir.cwd();
    try cwd.access(io, try at.exe(arena), .{});
    try cwd.access(io, try arena.print("{s}/hull.zon", .{res}), .{});
    var programs = try cwd.openDir(io, try arena.print("{s}/program", .{res}), .{ .iterate = true });
    defer programs.close(io);
    var it = programs.iterate();
    if (try it.next(io) == null) return error.NoProgram;
    if (at.os != .macos) return;
    const info = try cwd.readFileAlloc(io, try arena.print("{s}/Info.plist", .{try at.root(arena)}), arena, .limited(1 << 16));
    const named = try arena.print("<key>CFBundleName</key><string>{s}</string>", .{at.name});
    if (std.mem.find(u8, info, named) == null) return error.NotNamed;
}

// The app runs as it was packaged, from its own runner with nothing on its command line but where its frame goes.
fn runs(io: Io, arena: std.mem.Allocator, at: Place, frame: []const u8) !void {
    const r = try std.process.run(arena, io, .{ .argv = &.{ try at.exe(arena), "--headless", frame, "--at", "0.5" } });
    if (!r.term.success()) {
        std.log.err("{s} does not run as packaged:\n{s}", .{ at.name, r.stderr });
        return error.DoesNotRun;
    }
    const png = try Dir.cwd().readFileAlloc(io, frame, arena, .limited(16 << 20));
    if (!std.mem.startsWith(u8, png, "\x89PNG\r\n\x1a\n")) return error.NoFrame;
}
