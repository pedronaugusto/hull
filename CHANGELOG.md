# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- hull packages a terminal program as a desktop app: the program runs on a pseudo-terminal inside hull's window,
  libghostty-vt emulates the terminal and SDL3 draws it.
- `addApp(b, hull, .{ .program, .config, .icon })` packages a program from its own build: on macOS a bundle named for
  the app, elsewhere the same layout in a folder. It returns `error.LazyDependencyNeeded` while hull's own dependencies
  are still to be fetched, for the build to return.
- The app's `hull.zon`: its name, identifier and version, its window (size, policy, opacity, padding) and its terminal
  (font, theme). A file hull cannot read is refused with each refusal's line and column (`config.parse` returns
  `Parsed`).
- The `hull-protocol` module, std and strand alone, through which a program inside hull reads and changes its settings
  while it runs. A program that only speaks it asks for hull with `.runner = false` and fetches nothing of the window's.
- The runner, `hull`, in a window or headless (`--headless out.png`), with a keys script for the headless run
  (`headless.parsePresses`).
- The runner builds where SDL3 does: x86_64 and aarch64 Linux, macOS and Windows. For any other target hull is
  `hull-protocol` alone, and asking for the runner there stops the build naming why.
- A macOS target builds on a Mac, for either architecture and however it is named (`-Dtarget=aarch64-macos` on an Apple
  silicon Mac), with Apple's SDK as `xcrun` finds it.

### Changed

- The window is on [zplatform](https://github.com/pedronaugusto/zplatform) 0.2.0, SDL 3.4.22 built from source, in
  place of castholm's SDL 3.4.18 called through its translated header. What SDL refuses is an error with SDL's
  message: a window, a renderer or text input that cannot start ends hull with it, where some were passed over; a
  frame not drawn whole is logged, once a run of them; a lost graphics device ends the window.
- Requires Zig 0.17.1 (`minimum_zig_version`).
- Pins aegis 0.5.2, strand 0.16.2, conduit 0.11.3, whose `Channel.open` takes the `std.Io`, and ztypeset 0.3.1;
  development on preflight 0.23.4 and shakedown 0.8.3, and the workflow generated for its ci, release and nightly
  tiers. Its Debug suite runs on Linux for every push and on macOS and Windows nightly (`nightly_suites`).
- PNG goes through [aperture](https://github.com/pedronaugusto/aperture) 0.1.2, reading and writing, in place of hull's
  own. A picture whose checksums are wrong, or that breaks PNG's rules, is refused where it was drawn as far as it went;
  a 16-bit sample is taken to the nearest 8-bit one, where its low byte was dropped. A picture is still at most 8192
  pixels a side and 2^25 in all.
- The command line is read by [ensign](https://github.com/pedronaugusto/ensign) 0.4.2: `--help` and `--version`, a
  mistake named with the usage and exit status 2, `--name=value` beside `--name value`, and `--size` refused where it is
  no grid. A program may be given without `--` when it has no options of its own.
- hull's lazy dependencies are asked for together, so a first build fetches them in one round and is configured
  again once for them, where the themes were fetched in a round of their own.
- hull's own Debug suite builds libghostty-vt and hull's build tools in Debug (the `parts` option). An app's hull
  keeps libghostty-vt in ReleaseFast and the tools in ReleaseSafe, whatever mode the app builds in.
- The properties over any input (hull.zon, the PNG reader and the keys script) run under shakedown's `check`, where
  they ran on `std.testing.fuzz`: a failure shrinks to a tape that replays it.

### Fixed

- On Linux SDL and the font libraries allocate with the system's `calloc` and `free`. libghostty-vt built without libc
  brings stand-ins, a `calloc` that returns null and a `free` that does nothing, and the whole program was linked to
  those. hull now builds it with libc, which leaves them out.
- After a reset of the graphics device (Direct3D and Vulkan) the window makes its textures again and uploads every
  glyph and picture anew, where its text and pictures were gone until the program drew them again.
- A title the program sets reaches the window as text: a character cut off at its end is left out, and so are control
  characters. libghostty-vt cuts a title at 1024 bytes, inside a character where one lies across, and macOS ended hull
  for a title that is not UTF-8.
- A text of `hull.zon` that is not UTF-8, in its own bytes or by an escape such as `\xff`, is refused with its line and
  column, when the app is packaged and when hull reads it, where macOS ended hull for such a name.
- `headless.parsePresses` gives back what it read when a later key is refused, where the list leaked.
- A cell is drawn however many marks its character carries. hull had room for sixteen codepoints of one, and
  libghostty-vt writes all of them.
- A kitty picture placed or stretched past what pixels are counted in is left out or drawn like any other. hull's own
  sums of its place and its size overflowed, which ended the window.
- With a `close_key` the close button sends the program its key and the window waits for it to end, where SDL's own quit
  behind the button ended the program half a second later. A second press closes the window at once.
- Settings a program changes together each take effect: full screen and a theme in one go are both applied, where only
  the last of them was.
- An input method's text of any length reaches the program. More than eight bytes of it, three Japanese characters,
  were dropped, and the program heard the key that committed them.
- With Option as Alt a key held with Shift types its shifted character: Option-Shift-period is `ESC >`, where only
  letters followed Shift.
- Typing and the terminal's own answers never hold the window up. They wait in a queue of 1 MiB that a task of its own
  writes to the program, of which answers take half; past that they are refused whole. A program that did not read its
  terminal stopped the window, and one that asked and did not read stopped for good with it.
- A program that writes without a pause no longer keeps the window from its turn: its output is read for 8 ms at a time,
  with keys, resizes, the close button and a frame between.
- With `quit_with_program` the window closes when the program ends, also where something it started still holds its
  terminal open, as Linux allows.
- The window draws its text at the scale its display is set to, and at the new one when it moves to another display or
  the setting changes, where it kept the pixels of the display it opened on. On Windows and X11 that is the display's
  own scale setting, which the size of the text did not follow.
- A program given on hull's command line runs in the folder hull was started in, so a file named after it is the one
  meant; it ran in the home folder. A packaged app's program still starts there.
- hull keeps the times of its frames and keys only while `HULL_DIAG` asks for the report on them, and the last 16384 of
  each. They were kept for every frame of every window, and never let go.
- A glyph or a picture the graphics device could not take is given to it again with the next frame. It was remembered as
  taken, and stayed missing until the program sent it anew or the text changed its size.
- Where a program's start fails for want of a thread, the threads already started end before their memory is freed.
- An app's own colours stay over its theme when the player comes back to it from another, and a program that asks
  whether the terminal is dark is answered by the background drawn, the app's own included.
- `cursor_blink`, `bold_is_bright` and the palette's entries 16 to 255 do what they say: hull.zon took them and nothing
  came of them. A program that asks for a blinking cursor has one too.
- The marks on a character are drawn: decomposed text, as many file names are, lost its accents, and a vowel sign its
  vowel. The character and its marks are shaped together, in the first face that has them all.
- With `--also`, the frame `--headless` names is at the path it names, and the further ones are `-1`, `-2` and so on in
  the order given. The one asked for was numbered with the others, and its path left empty.
- On Windows the player's settings are kept, under `%APPDATA%`; and where the environment names no folder to keep them
  in, on any system, hull says so once.
- An app whose bundle codesign refuses is not made, and the build says why in codesign's words. It was made unsealed
  without a word. Where there is no codesign the bundle is left unsigned, as before.
- An app packaged for Linux or Windows starts: its runner looks for the app's files where the bundler puts them, and on
  Windows is named `<name>.exe`. The layout is the target's, where it was that of the system the app is built on.
- An app that names its own fonts starts once packaged: the bundler takes them from beside `hull.zon`, fallbacks too,
  and the build fails on one that is missing or not in that folder. The app is packaged again when one changes.
- On Windows AltGr types its characters: `@` on a German layout went to the program as `ESC q`, since Windows says AltGr
  as the right Alt. The left Alt sends `ESC` and the key, as before, and so does the right one on a layout without
  AltGr.
