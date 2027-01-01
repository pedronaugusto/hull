# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.2.0] - 2027-01-01

### Changed

- **Breaking.** hull takes strand 0.21.0 and aegis 0.7.0. A program that imports `hull-protocol` and strand itself moves its own
  strand pin to 0.21.0 with it, so that its build holds one strand.
- **Breaking.** The bundler is two commands with help and named options: `hull-bundle make [--icon ICON.png] OS HULL PROGRAM
  hull.zon OUT DEPS.d`, with no `-` for an app without an icon, and `hull-bundle check [--frame FRAME.png] OS OUT NAME` for
  `--check`. A build that packages through `addApp` changes nothing.
- Pins conduit 0.16.0, ztypeset 0.4.1, zplatform 0.4.0, aperture 0.5.0 and ensign 0.7.0; developed on preflight 0.28.1.

### Fixed

- Whether the program talks on the channel is asked without reading the channel's queues, which its two tasks write
  meanwhile. ThreadSanitizer reported the read as a data race on Linux; its answer was right.
- A program whose tasks cannot be started is ended, and its terminal closed, whatever output the terminal holds.

### Removed

- **Breaking.** `window.tabs` and `window.new_windows` in `hull.zon`, which hull read and never acted on: one that names
  either is refused at its line. Delete the line.

## [0.1.2] - 2026-12-31

### Fixed

- A character in quotes in `hull.zon` that is not UTF-8 is refused at its line and column, as a text that is not.

## [0.1.1] - 2026-12-25

### Changed

- Pins conduit 0.12.0, strand 0.17.1 and zplatform 0.3.1.

### Fixed

- On Linux the window opens on Wayland with libxkbcommon from 1.0 on, as in Ubuntu 24.04 and Debian 13: SDL there took
  X11, or no video driver, for want of a function of 1.10.
- A build of the runner for Linux fetches none of the 39 archives whose headers SDL reads there: they come with
  zplatform, and a host that refuses one no longer fails the build.

## [0.1.0] - 2026-12-24

The first release.

### Added

- hull packages a terminal program as a desktop app: the program runs on a pseudo-terminal inside hull's window,
  libghostty-vt emulates the terminal and SDL3, through [zplatform](https://github.com/pedronaugusto/zplatform), draws
  it.
- `addApp(b, hull, .{ .program, .config, .icon })` packages a program from its own build: on macOS a bundle named for
  the app, signed where there is a codesign, elsewhere the same layout in a folder. It returns
  `error.LazyDependencyNeeded` while hull's own dependencies are still to be fetched, for the build to return.
- The app's `hull.zon`: its name, identifier and version, its window (size, policy, opacity, padding, what closes it)
  and its terminal (font, theme, cursor, colours). A file hull cannot read is refused with each refusal's line and
  column (`config.parse` returns `Parsed`), when the app is packaged and when hull reads it. The fonts it names are
  packaged with the app, and Ghostty's themes are built in.
- The `hull-protocol` module, std and strand alone, through which a program inside hull reads and changes its settings
  while it runs. A program that only speaks it asks for hull with `.runner = false` and fetches nothing of the window's.
  What the player set is kept between runs.
- The runner, `hull`, in a window or headless (`--headless out.png`), with a keys script for the headless run
  (`headless.parsePresses`). Its command line is read by [ensign](https://github.com/pedronaugusto/ensign), and a
  program given on it runs in the folder hull was started in.
- The window draws at its display's scale, follows it to another display, and shapes a character with all its marks.
  Kitty pictures are drawn, their PNG read by [aperture](https://github.com/pedronaugusto/aperture), at most 8192
  pixels a side and 2^25 in all.
- An input method's text reaches the program whole. Option is Alt on macOS where `option_as_alt` says so, and AltGr
  types its characters on Windows and Linux.
- A program that writes without a pause, or does not read its terminal, never stops the window: its output is read in
  turns of 8 ms, and what is typed waits in a queue of 1 MiB.
- The runner builds where SDL3 does: x86_64 and aarch64 Linux, macOS and Windows. For any other target hull is
  `hull-protocol` alone, and asking for the runner there stops the build naming why. A macOS target builds on a Mac, for
  either architecture, with Apple's SDK as `xcrun` finds it.

[Unreleased]: https://github.com/pedronaugusto/hull/compare/v0.2.0...HEAD
[0.2.0]: https://github.com/pedronaugusto/hull/compare/v0.1.2...v0.2.0
[0.1.2]: https://github.com/pedronaugusto/hull/compare/v0.1.1...v0.1.2
[0.1.1]: https://github.com/pedronaugusto/hull/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/pedronaugusto/hull/releases/tag/v0.1.0
