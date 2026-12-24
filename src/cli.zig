//! hull's command line, declared for ensign: the parser, `--help` and the words for a mistake come from it.
const std = @import("std");
const ensign = @import("ensign");
const version = @import("vt.zig").version;

/// A grid of cells, as `80x24`.
pub const Grid = struct {
    cols: u16,
    rows: u16,

    pub const ensign_value = .{ .contract = 1, .expected = "a grid of cells such as 80x24", .parse = parse };

    pub fn parse(bytes: []const u8) ?Grid {
        const x = std.mem.findScalar(u8, bytes, 'x') orelse return null;
        return .{ .cols = side(bytes[0..x]) orelse return null, .rows = side(bytes[x + 1 ..]) orelse return null };
    }

    fn side(bytes: []const u8) ?u16 {
        const n = std.fmt.parseInt(u16, bytes, 10) catch return null;
        return if (n == 0) null else n;
    }

    pub fn format(g: Grid, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d}x{d}", .{ g.cols, g.rows });
    }
};

pub const Cli = struct {
    app: ?[]const u8 = null,
    theme: ?[]const u8 = null,
    opacity: ?i64 = null,
    size: ?Grid = null,
    fullscreen: bool = false,
    headless: ?[]const u8 = null,
    at: f64 = 3,
    also: []const f64 = &.{},
    keys: []const u8 = "",
    scale: f32 = 2,
    program: []const []const u8 = &.{},

    pub const spec: ensign.Spec(@This()) = .{
        .name = "hull",
        .version = version,
        .about = "Run a terminal program in a window of its own",
        .options = .{
            .app = .{ .value_name = "DIR", .hint = .directory, .help = "The app whose hull.zon is in DIR; in an app's own bundle, the bundle's" },
            .theme = .{ .value_name = "NAME", .help = "One of Ghostty's themes, as rose-pine; the app's when not given" },
            .opacity = .{ .value_name = "PERCENT", .help = "The background's opacity while windowed, held to 80..100" },
            .size = .{ .value_name = "COLSxROWS", .help = "The grid; the app's when not given" },
            .fullscreen = .{ .negatable = false, .section = "Headless", .help = "As if full screen: opaque, the opacity unavailable" },
            .headless = .{ .value_name = "OUT.png", .hint = .file, .section = "Headless", .help = "Open no window: write the frame at --at as a PNG" },
            .at = .{ .value_name = "SECONDS", .section = "Headless", .help = "When the frame is taken" },
            .also = .{ .value_name = "S,S,...", .delimiter = ',', .section = "Headless", .help = "Further frames, as OUT-1.png, OUT-2.png" },
            .keys = .{ .value_name = "T:KEY,...", .section = "Headless", .help = "Keys pressed at seconds, as 1.5:enter,3:ctrl+c" },
            .scale = .{ .section = "Headless", .help = "Device pixels per point" },
            .program = .{ .positional = true, .hint = .command, .help = "The program and its arguments, after --; the app's when not given" },
        },
        .examples = &.{
            .{ .command = "hull -- /bin/zsh -l", .help = "A shell in hull's window." },
            .{ .command = "hull --app app --headless out.png --at 6.5 --keys 1.5:enter", .help = "A frame of an app, with no display." },
        },
    };
};

test "a whole command line, the program's own options left to it" {
    const args: []const []const u8 = &.{ "--app", "a dir", "--size", "60x12", "--opacity=70", "--headless", "out.png", "--at", "0.5", "--also", "1,2.5", "--keys", "1:enter", "--fullscreen", "--", "/bin/sh", "-c", "--app" };
    const cli = (try ensign.parse(Cli, std.testing.allocator, args, .{})).parsed;
    defer ensign.free(Cli, std.testing.allocator, &cli);
    try std.testing.expectEqualStrings("a dir", cli.app.?);
    try std.testing.expectEqual(Grid{ .cols = 60, .rows = 12 }, cli.size.?);
    try std.testing.expectEqual(@as(?i64, 70), cli.opacity);
    try std.testing.expectEqualStrings("out.png", cli.headless.?);
    try std.testing.expectEqualSlices(f64, &.{ 1, 2.5 }, cli.also);
    try std.testing.expect(cli.fullscreen);
    try std.testing.expectEqual(@as(usize, 3), cli.program.len);
    try std.testing.expectEqualStrings("--app", cli.program[2]);
}

test "an option hull does not know is refused, never taken for the program, and a grid says what it is" {
    try std.testing.expectError(error.UnknownOption, ensign.parse(Cli, std.testing.allocator, &.{ "--thme", "x" }, .{}));
    for ([_][]const u8{ "80", "0x24", "80x", "80x24x2", "70000x24" }) |bad| {
        var diagnostic: ensign.Diagnostic = .{};
        try std.testing.expectError(error.InvalidValue, ensign.parse(Cli, std.testing.allocator, &.{ "--size", bad }, .{ .diagnostic = &diagnostic }));
        var line: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&line);
        try diagnostic.writeMessage(&w);
        try std.testing.expect(std.mem.find(u8, w.buffered(), "a grid of cells such as 80x24") != null);
    }
}
