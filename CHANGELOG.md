# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- hull packages a terminal program as a desktop app: the program runs on a pseudo-terminal inside hull's window, libghostty-vt emulates the terminal and SDL3 draws it.
- `addApp(b, hull, .{ .program, .config, .icon })` packages a program from its own build: on macOS a bundle named for the app, elsewhere the same layout in a folder. It returns `error.LazyDependencyNeeded` while hull's own dependencies are still to be fetched, for the build to return.
- The app's `hull.zon`: its name, identifier and version, its window (size, policy, opacity, padding) and its terminal (font, theme). A file hull cannot read is refused with each refusal's line and column (`config.parse` returns `Parsed`).
- The `hull-protocol` module, std and strand alone, through which a program inside hull reads and changes its settings while it runs. A program that only speaks it asks for hull with `.runner = false` and fetches nothing of the window's.
- The runner, `hull`, in a window or headless (`--headless out.png`), with a keys script for the headless run (`headless.parsePresses`).

### Platforms

- The runner builds where SDL3 does: x86_64 and aarch64 Linux, macOS and Windows. For any other target hull is `hull-protocol` alone, and asking for the runner there stops the build naming why.
- A macOS target with the host's architecture and ABI is built as the host's however it is named (`-Dtarget=aarch64-macos` on an Apple silicon Mac): SDL3 is given the host SDK's paths and keeps the target as asked, where it refused it as a cross build.

### Changed

- Requires Zig 0.17.1 (`minimum_zig_version`).
- Pins aegis 0.5.2, strand 0.16.2, conduit 0.11.3, whose `Channel.open` takes the `std.Io`, and ztypeset 0.3.0;
  development on preflight 0.23.4 and shakedown 0.8.3, and the workflow generated for its ci, release and nightly
  tiers. Its Debug suite runs on Linux for every push and on macOS and Windows nightly (`nightly_suites`).
- hull's lazy dependencies are asked for together, so a first build fetches them in one round and is configured
  again once for them, where the themes were fetched in a round of their own.
- hull's own Debug suite builds libghostty-vt and hull's build tools in Debug (the `parts` option). An app's hull
  keeps libghostty-vt in ReleaseFast and the tools in ReleaseSafe, whatever mode the app builds in.
- The properties over any input (hull.zon, the PNG reader and the keys script) run under shakedown's `check`, where
  they ran on `std.testing.fuzz`: a failure shrinks to a tape that replays it.

### Fixed

- `headless.parsePresses` gives back what it read when a later key is refused, where the list leaked.
