const std = @import("std");
const zon = @import("build.zig.zon");

/// hull: a terminal program in a native window of its own, shipped as an
/// app. What a program's build takes from it:
///
/// - `addApp(b, hull, .{ .program, .config, .icon })`: the program as an app,
///   its runner built for the program's target and the bundle made for it.
/// - the `hull-protocol` module: what a program inside hull imports to see
///   hull's settings, std and strand alone.
///
/// The runner (`hull`, a window or headless) and the bundler are built here;
/// the tests and the gate are `dev`'s. A program that only speaks
/// hull-protocol asks for hull with `.runner = false`, and fetches nothing of
/// the window's: its terminal, its window and its type are lazy dependencies.
pub fn build(b: *std.Build) error{LazyDependencyNeeded}!void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.option(std.lang.Optimize, "optimize", "debug · safe (default) · fast · small") orelse .safe;
    const with_runner = b.option(bool, "runner", "Build the runner and the bundler (default on); off, hull is its protocol alone") orelse true;
    const parts: Parts = .{ .mode = b.option(std.lang.Optimize, "parts", "The mode of libghostty-vt and of hull's build tools: hull's own Debug suite builds them in Debug (default: libghostty-vt fast, the tools safe)") };

    const strand = b.dependency("strand", .{ .target = target, .optimize = optimize }).module("strand");
    const protocol = b.addModule("hull-protocol", .{
        .root_source_file = b.path("protocol/hull_protocol.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "strand", .module = strand }},
    });
    if (!with_runner) return;
    // Asked for where SDL3 does not build: refused as the build is configured, naming why.
    if (!windowed(target.result)) std.debug.panic("hull's runner draws through SDL3, which builds for {s}; {t} {t} has hull-protocol alone (`.runner = false`)", .{ windowed_targets, target.result.cpu.arch, target.result.os.tag });
    // Each is asked for before any is missed: one round of fetching finds them all, where a `try` on the first
    // ended the pass and the build was configured again for the rest.
    const asked = .{
        .themes = b.dependencyLazy("ghostty_themes", .{}),
        .ghostty = b.dependencyLazy("ghostty", ghosttyArgs(target, parts)),
        .zplatform = b.dependencyLazy("zplatform", .{ .target = target, .optimize = optimize }),
        .ztypeset = b.dependencyLazy("ztypeset", .{ .target = target, .optimize = optimize }),
        .aegis = b.dependencyLazy("aegis", .{ .target = target, .optimize = optimize }),
        .conduit = b.dependencyLazy("conduit", .{ .target = target, .optimize = optimize }),
        .aperture = b.dependencyLazy("aperture", .{ .target = target, .optimize = optimize }),
        .ensign = b.dependencyLazy("ensign", .{ .target = target, .optimize = optimize }),
        .tools_ensign = b.dependencyLazy("ensign", toolsArgs(b, parts)),
    };
    const tools_ensign = (try asked.tools_ensign).module("ensign");
    const themes = themesTable(b, try asked.themes, tools_ensign, parts);
    const deps: RunnerDeps = .{
        .ghostty = try asked.ghostty,
        .zplatform = try asked.zplatform,
        .ztypeset = try asked.ztypeset,
        .aegis = try asked.aegis,
        .conduit = try asked.conduit,
        .aperture = try asked.aperture,
        .ensign = try asked.ensign,
    };
    const runner = b.addExecutable(.{ .name = "hull", .root_module = runnerModule(b, target, optimize, protocol, strand, themes, deps) });
    b.installArtifact(runner);
    const run = b.addRunArtifact(runner);
    run.addPassthruArgs();
    b.step("run", "Run hull: `zig build run -- [--app DIR] [--headless out.png] -- program args`").dependOn(&run.step);

    // the bundler runs where the app is built
    const host = b.graph.host;
    const bundler = b.addExecutable(.{ .name = "hull-bundle", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/bundle.zig"),
        .target = host,
        .optimize = parts.tools(),
        .imports = &.{
            .{ .name = "config", .module = b.createModule(.{
                .root_source_file = b.path("src/config.zig"),
                .target = host,
                .optimize = parts.tools(),
                .imports = &.{.{ .name = "ghostty_themes", .module = b.createModule(.{ .root_source_file = themes, .target = host, .optimize = parts.tools() }) }},
            }) },
            .{ .name = "ensign", .module = tools_ensign },
        },
    }) });
    b.installArtifact(bundler);
}

/// An app: the program hull runs, and who it is.
pub const App = struct {
    /// The program inside, the app's own executable, unchanged.
    program: *std.Build.Step.Compile,
    /// The app's `hull.zon`: its name, identifier and version, its window and its terminal. The fonts it names are
    /// taken from its folder into the app.
    config: std.Build.LazyPath,
    /// A square PNG, 1024 pixels a side, for every size a platform asks.
    icon: ?std.Build.LazyPath = null,
};

/// The app as built: the step that installs it into the prefix's `app/`, and where the bundle is.
pub const Packaged = struct {
    step: *std.Build.Step,
    dir: std.Build.LazyPath,
};

/// `app` packaged by `hull`, a dependency asked for the program's target: on macOS a bundle named for the app,
/// hull's runner inside it under the app's name, the program and its `hull.zon` beside. The app's build makes a
/// step of it: `b.step("app", "…").dependOn(packaged.step)`. `error.LazyDependencyNeeded` while hull's own
/// dependencies are still to be fetched: hull has no runner yet, and the build returns the error so that it is
/// fetched and configured again.
pub fn addApp(b: *std.Build, hull: *std.Build.Dependency, app: App) error{LazyDependencyNeeded}!Packaged {
    if (hull.builder.graph.needed_lazy_dependencies.count() != 0) return error.LazyDependencyNeeded;
    return package(b, hull, app);
}

// `addApp` once hull's runner and bundler are declared.
fn package(b: *std.Build, hull: *std.Build.Dependency, app: App) Packaged {
    const runner = hull.artifact("hull");
    const bundle = b.addRunArtifact(hull.artifact("hull-bundle"));
    bundle.addArg("make");
    if (app.icon) |icon| {
        bundle.addArg("--icon");
        bundle.addFileArg2(icon, .{});
    }
    bundle.addArg(@tagName(runner.rootModuleTarget().os.tag));
    bundle.addArtifactArg2(runner, .{});
    bundle.addArtifactArg2(app.program, .{});
    bundle.addFileArg2(app.config, .{});
    const dir = bundle.addOutputDirectoryArg2("app", .{});
    // the fonts hull.zon names, which only the bundler reads of it: the app is packaged again when one changes
    _ = bundle.addDepFileOutputArg2("fonts.d", .{});
    const install = b.addInstallDirectory(.{ .source_dir = dir, .install_dir = .prefix, .install_subdir = "app" });
    return .{ .step = &install.step, .dir = dir };
}

/// hull's development: the runner's units, the protocol's, and an example app packaged through `addApp` and
/// checked, under preflight's gate. Run through bay.
pub fn dev(b: *std.Build, tools: type) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const test_filter = b.option([]const u8, "test-filter", "Select tests by name");
    const filters: []const []const u8 = if (test_filter) |filter| &.{filter} else &.{};
    // The runner and its tests where SDL3 builds (`windowed`); elsewhere hull is hull-protocol, and its tests are the protocol's and the themes table's.
    const runner = windowed(target.result);
    // A Debug suite compiles Debug throughout: libghostty-vt in ReleaseFast was the longest step of a cold one.
    const parts: Parts = .{ .mode = if (optimize == .debug) .debug else null };
    const hull = b.dependency("hull", .{ .target = target, .optimize = optimize, .runner = runner, .parts = parts.mode });
    const p = hull.builder;
    const test_step = b.step("test", "Run the tests");
    const strand = p.dependency("strand", .{ .target = target, .optimize = optimize }).module("strand");
    const protocol = hull.module("hull-protocol");
    const shakedown = b.dependency("shakedown", .{ .target = target, .optimize = optimize }).module("shakedown");
    const table_tests = b.addTest(.{ .name = "hull-themes-tests", .filters = filters, .root_module = b.createModule(.{ .root_source_file = p.path("tools/themes.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "ensign", .module = p.dependency("ensign", .{ .target = target, .optimize = optimize }).module("ensign") }} }) });
    test_step.dependOn(&b.addRunArtifact(table_tests).step);
    const protocol_tests = b.addTest(.{ .name = "hull-protocol-tests", .filters = filters, .root_module = protocol });
    protocol_tests.root_module.addImport("shakedown", shakedown);
    test_step.dependOn(&b.addRunArtifact(protocol_tests).step);
    // The properties the fuzz job fuzzes: the protocol's, and those of the runner's modules that read input and
    // need no more of libghostty than its header, in a binary that builds none of it.
    const properties = b.step("properties", "Run the check properties, in test binaries that build nothing of libghostty's");
    properties.dependOn(&b.addRunArtifact(protocol_tests).step);
    if (runner) runnerTests(b, hull, target, optimize, parts, filters, strand, shakedown, test_step, properties);
    // both campaigns on the properties alone: a session over the tests would run libghostty's generators again
    tools.preflight.addCi(b, p, .{ .tests = test_step, .fuzz_step = "properties", .hardened = .{ .fuzz_step = "properties" } });
}

/// The targets zplatform builds SDL3 for, as `windowed` reads them.
const windowed_targets = "x86_64 and aarch64 Linux, macOS and Windows";

/// Whether hull's runner builds for `t`: where SDL3 does.
fn windowed(t: std.Target) bool {
    return switch (t.os.tag) {
        .macos, .windows => true,
        .linux => t.cpu.arch == .x86_64 or t.cpu.arch == .aarch64,
        else => false,
    };
}

/// Whether this build is ThreadSanitizer's run of the tests (`bay dev hardened-tsan`), which preflight makes with an
/// option it declares in `addCi`, after the steps are made.
fn sanitizesThreads(b: *std.Build) bool {
    return switch (b.user_input_options.get("ci-tsan") orelse return false) {
        .scalar => |given| std.mem.eql(u8, given, "true"),
        else => false,
    };
}

/// The runner's units, the properties of hull.zon, and an example app packaged through `addApp` and checked.
fn runnerTests(b: *std.Build, hull: *std.Build.Dependency, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, parts: Parts, filters: []const []const u8, strand: *std.Build.Module, shakedown: *std.Build.Module, test_step: *std.Build.Step, properties: *std.Build.Step) void {
    const p = hull.builder;
    const protocol = hull.module("hull-protocol");
    // `dependency` fetches a lazy one itself: it ends this pass and runs the build again once it has it
    const themes = themesTable(p, p.dependency("ghostty_themes", .{}), p.dependency("ensign", toolsArgs(p, parts)).module("ensign"), parts);
    const deps: RunnerDeps = .{
        .ghostty = p.dependency("ghostty", ghosttyArgs(target, parts)),
        .zplatform = p.dependency("zplatform", .{ .target = target, .optimize = optimize }),
        .ztypeset = p.dependency("ztypeset", .{ .target = target, .optimize = optimize }),
        .aegis = p.dependency("aegis", .{ .target = target, .optimize = optimize }),
        .conduit = p.dependency("conduit", .{ .target = target, .optimize = optimize }),
        .aperture = p.dependency("aperture", .{ .target = target, .optimize = optimize }),
        .ensign = p.dependency("ensign", .{ .target = target, .optimize = optimize }),
    };
    const units = b.addTest(.{ .name = "hull-tests", .filters = filters, .root_module = runnerModule(p, target, optimize, protocol, strand, themes, deps) });
    // The properties of hull.zon: shakedown, in the development graph alone.
    units.root_module.addImport("shakedown", shakedown);
    // ThreadSanitizer's run is given the one report it leaves out, by library and with its reason.
    if (sanitizesThreads(b)) units.root_module.addCSourceFile(.{ .file = p.path("src/testing/thread_sanitizer.c"), .flags = &.{ "-Wall", "-Wextra" } });
    test_step.dependOn(&b.addRunArtifact(units).step);

    // The keys script's, hull.zon's and the PNG reader's properties again, in a binary that reads libghostty's
    // header and builds nothing of it: Zig's fuzzer runs every Run step of a session again, and two of
    // libghostty's table generators then write one output path (their captured outputs are named by what Zig
    // hashes of their arguments, which leaves out the generator), so a session could read one table as the other.
    const pure = b.addTest(.{ .name = "hull-properties", .filters = filters, .root_module = b.createModule(.{
        .root_source_file = p.path("src/properties.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "vt", .module = vtHeader(p, deps.ghostty, target, optimize) },
            .{ .name = "aegis", .module = deps.aegis.module("aegis") },
            .{ .name = "aperture", .module = deps.aperture.module("aperture") },
            .{ .name = "shakedown", .module = shakedown },
        },
    }) });
    pure.root_module.addAnonymousImport("ghostty_themes", .{ .root_source_file = themes });
    properties.dependOn(&b.addRunArtifact(pure).step);

    const bundler = hull.artifact("hull-bundle");
    const bundler_tests = b.addTest(.{ .name = "hull-bundle-tests", .filters = filters, .root_module = bundler.root_module });
    test_step.dependOn(&b.addRunArtifact(bundler_tests).step);

    // an app as a program's build makes one: a program of its own, packaged, and its bundle checked
    const example = b.addExecutable(.{ .name = "hello", .root_module = b.createModule(.{
        .root_source_file = p.path("examples/hello/main.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    // `dependency` fetched each of hull's dependencies above, so its runner and bundler are declared.
    checkPackaged(b, bundler, package(b, hull, .{ .program = example, .config = p.path("examples/hello/hull.zon") }), "Hello", target, test_step);
    // and one that brings its fonts: beside its hull.zon in a folder of their own, and as a fallback
    const folder = b.addWriteFiles();
    _ = folder.addCopyFile(p.path("fonts/JetBrainsMono-Bold.ttf"), "faces/Mine Bold.ttf");
    _ = folder.addCopyFile(p.path("fonts/JetBrainsMono-Regular.ttf"), "Other.ttf");
    const fonted = folder.add("hull.zon",
        \\.{ .name = "Fonted", .id = "dev.hull.fonted", .terminal = .{ .font = "faces/Mine Bold.ttf", .font_fallback = .{"Other.ttf"} } }
        \\
    );
    checkPackaged(b, bundler, package(b, hull, .{ .program = example, .config = fonted }), "Fonted", target, test_step);
}

// The bundle of `name` is whole, and where it can run here its runner writes a frame of it, with no window.
fn checkPackaged(b: *std.Build, bundler: *std.Build.Step.Compile, packaged: Packaged, name: []const u8, target: std.Build.ResolvedTarget, test_step: *std.Build.Step) void {
    const host = b.graph.host.result;
    const check = b.addRunArtifact(bundler);
    check.addArg("check");
    if (target.result.os.tag == host.os.tag and target.result.cpu.arch == host.cpu.arch) {
        check.addArg("--frame");
        _ = check.addOutputFileArg2("frame.png", .{});
    }
    check.addArg(@tagName(target.result.os.tag));
    check.addDirectoryArg2(packaged.dir, .{});
    check.addArg(name);
    test_step.dependOn(&check.step);
}

// Ghostty's themes as hull's table, written by `tools/themes.zig` where hull is built from the folder Ghostty pins.
fn themesTable(b: *std.Build, folder: *std.Build.Dependency, ensign: *std.Build.Module, parts: Parts) std.Build.LazyPath {
    const tool = b.addExecutable(.{ .name = "hull-themes", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/themes.zig"),
        .target = b.graph.host,
        .optimize = parts.tools(),
        .imports = &.{.{ .name = "ensign", .module = ensign }},
    }) });
    const run = b.addRunArtifact(tool);
    run.addDirectoryArg2(folder.path(""), .{});
    return run.addOutputFileArg2("themes.zig", .{});
}

// The runner's dependencies, each lazy: libghostty-vt from Ghostty's Zig 0.17 tree, zplatform's SDL3 for the
// window, ztypeset for the type, conduit for the program, aperture for pictures, ensign for the command line.
const RunnerDeps = struct {
    ghostty: *std.Build.Dependency,
    zplatform: *std.Build.Dependency,
    ztypeset: *std.Build.Dependency,
    aegis: *std.Build.Dependency,
    conduit: *std.Build.Dependency,
    aperture: *std.Build.Dependency,
    ensign: *std.Build.Dependency,
};

/// The mode of what hull builds beside itself, whatever mode hull is asked for: an app built in Debug still has a
/// terminal in ReleaseFast, as Debug terminal code is very slow and its checks are Ghostty's to run. Only hull's own
/// Debug suite asks for another.
const Parts = struct {
    mode: ?std.lang.Optimize = null,

    fn terminal(parts: Parts) std.lang.Optimize {
        return parts.mode orelse .fast;
    }

    /// The themes' tool and the bundler, which run where hull is built.
    fn tools(parts: Parts) std.lang.Optimize {
        return parts.mode orelse .safe;
    }
};

// The arguments of what the themes' tool and the bundler are built on: for the system hull is built on.
fn toolsArgs(b: *std.Build, parts: Parts) struct { target: std.Build.ResolvedTarget, optimize: std.lang.Optimize } {
    return .{ .target = b.graph.host, .optimize = parts.tools() };
}

// libghostty-vt's arguments, the same from hull's build and its development, so both name one library. No
// SIMD: its paths are C++ (simdutf, highway) the static archive does not carry at this commit.
fn ghosttyArgs(target: std.Build.ResolvedTarget, parts: Parts) struct { target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, simd: bool } {
    return .{ .target = target, .optimize = parts.terminal(), .simd = false };
}

// libghostty-vt's header as a module: its types and declarations, which need nothing of libghostty built.
fn vtHeader(b: *std.Build, ghostty: *std.Build.Dependency, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) *std.Build.Module {
    const vt_h = b.addTranslateC(.{ .root_source_file = ghostty.path("include/ghostty/vt.h"), .target = target, .optimize = optimize });
    vt_h.addIncludePath(ghostty.path("include"));
    vt_h.defineCMacro("GHOSTTY_STATIC", null);
    return vt_h.createModule();
}

// The runner's module, on its dependencies.
fn runnerModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, protocol: *std.Build.Module, strand: *std.Build.Module, themes: std.Build.LazyPath, deps: RunnerDeps) *std.Build.Module {
    const ghostty = deps.ghostty;
    const zt = deps.ztypeset;
    const aegis = deps.aegis;
    const conduit = deps.conduit;
    const vt_h = vtHeader(b, ghostty, target, optimize);
    const stamped = b.addOptions();
    stamped.addOption([]const u8, "version", zon.version);
    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
        .imports = &.{
            .{ .name = "vt", .module = vt_h },
            .{ .name = "zplatform", .module = deps.zplatform.module("zplatform") },
            .{ .name = "hull-protocol", .module = protocol },
            .{ .name = "strand", .module = strand },
            .{ .name = "ztypeset", .module = zt.module("ztypeset") },
            .{ .name = "aegis", .module = aegis.module("aegis") },
            .{ .name = "conduit", .module = conduit.module("conduit") },
            .{ .name = "aperture", .module = deps.aperture.module("aperture") },
            .{ .name = "ensign", .module = deps.ensign.module("ensign") },
            .{ .name = "hull_options", .module = stamped.createModule() },
        },
    });
    const terminal = ghostty.artifact("ghostty-vt-static");
    // With libc, as the runner has it: built without, the archive carries a calloc that returns null and a free that
    // does nothing, and on Linux all of the program is linked to those, SDL too.
    terminal.root_module.link_libc = true;
    mod.linkLibrary(terminal);
    mod.addAnonymousImport("fonts", .{ .root_source_file = b.path("fonts/fonts.zig") });
    mod.addAnonymousImport("ghostty_themes", .{ .root_source_file = themes });
    return mod;
}
