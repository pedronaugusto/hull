# hull

hull packages a terminal program as a desktop app. The program runs on a pseudo-terminal inside hull's window;
[libghostty-vt](https://github.com/ghostty-org/ghostty) emulates the terminal and SDL3 draws it.

- Text from ztypeset's glyphs, kitty pictures drawn pixel for pixel, the kitty keyboard protocol.
- The terminal configured by the app's `hull.zon`: font, theme, padding, opacity, window size and policy.
- Settings a program can read and change while it runs, over `hull-protocol`.
- A bundle made from the app's own build with `addApp`.

Status: **0.1.2**. CI runs its tests in Debug on Linux on every push. Before a release they run in ReleaseSafe on
Linux, macOS and Windows, and in ReleaseFast on Linux. Once a week they run in Debug on macOS, Windows and arm64
Linux too, and on arm64 Windows in ReleaseSafe; SDL3, HarfBuzz and libghostty-vt take longer to compile there than a
push's job has. The tests whose program is a shell script do not run on Windows; the example app, packaged, does. The
window is developed on macOS.

The runner builds where SDL3 does: x86_64 and aarch64 Linux, macOS and Windows. For any other target hull is
`hull-protocol` alone (`.runner = false`), and asking for the runner there stops the build with that reason; CI
runs the protocol's tests on FreeBSD's kernel and on riscv64 Linux's.

## Install

Requires Zig 0.17.1, and Xcode or its command line tools for a macOS target. Fetch with
`zig fetch --save "git+https://github.com/pedronaugusto/hull#v0.1.2"`, then package the program from its own build
with `addApp`, below. hull's window, its terminal and its type are lazy dependencies, fetched by the first build that makes an app
and by none that only speaks `hull-protocol` (`.runner = false`).

## Scope

hull runs one program in one window and draws its terminal; it adds no tabs or splits of its own, reads nothing from
the user's terminal configuration, and has no font discovery: an app names its fonts. Installers for each
platform are not made yet; `addApp` makes a macOS bundle, and a folder that runs as it is elsewhere.

## Stability

hull is 0.x and tracks Zig 0.17.x. A breaking change comes only in a minor release
(0.1 to 0.2), with a CHANGELOG entry saying what changed and what to write instead; a
patch release never breaks.

## An app from its own build

The app's repository carries its `hull.zon` and icon; its build makes the app:

```zig
const hull = @import("hull");

const app = try hull.addApp(b, b.dependency("hull", .{ .target = target, .optimize = optimize }), .{
    .program = exe,                       // the program, unchanged
    .config = b.path("app/hull.zon"),     // who it is, its window, its terminal
    .icon = b.path("app/icon.png"),       // square, 1024 px
});
b.step("app", "Package the program as an app").dependOn(app.step);
```

The build function returns `!void` for the `try`: on the first run hull's own dependencies are still to be
fetched, and the error asks for them and a second run.

`zig build app` puts `<name>.app` in `zig-out/app` on macOS: hull's runner as `Contents/MacOS/<name>`, the program in
`Contents/Resources/program`, its `hull.zon` beside with the fonts it names, an `.icns` of the icon, ad-hoc signed.
For Linux and Windows it is a folder of the app's name with the runner, `hull.zon` and `program` in it, until each
platform's installer is made: the target's layout, on whatever system the app is built.

## Running it

```sh
zig build                                   # the runner (zig-out/bin/hull) and the bundler
./zig-out/bin/hull --app DIR                # an app's hull.zon in DIR, unpackaged
./zig-out/bin/hull -- /bin/zsh              # any program, hull's defaults
./zig-out/bin/hull --app DIR --headless out.png --at 6.5 --keys 1.5:enter,3.5:enter   # a frame, no display
./zig-out/bin/hull --help                   # every option
HULL_SNAP=/tmp/f.png@3 ./zig-out/bin/hull --app DIR    # the window's own frame, read back
HULL_DIAG=1 ./zig-out/bin/hull --app DIR    # memory every two seconds, and the frame and key times at the end
```

## Layout

- `src/vt.zig`: libghostty-vt through its C API, from Ghostty's zig-0.17 branch until its port to Zig 0.17
  merges: the effects that answer the program, the theme as defaults, PNG pictures decoded by
  aperture through `png.zig` (the program's bytes, untrusted and bounded).
- `src/render.zig`: a frame as draws against a narrow backend (glyph atlas, images, rects, quads, present);
  `gpu.zig` is that backend on SDL3's renderer (Metal on macOS, Direct3D on Windows, Vulkan on Linux), `cpu.zig`
  the same on the CPU, for PNGs.
- `src/Program.zig`: the program on conduit's pseudo-terminal, its process tree ended with it, its output and
  channel read on tasks of their own.
- `src/window.zig`: SDL3's window and its events, through zplatform; `keys.zig` its keys as libghostty's.
- `src/cli.zig`: the runner's command line, declared for ensign.
- `src/font.zig`: ztypeset faces, the cell, glyph rasters.
- `src/settings.zig` and `protocol/hull_protocol.zig`: hull's settings and the channel a program sees them on.
- `tools/bundle.zig`: the bundler `addApp` runs.
- `tools/themes.zig`: Ghostty's themes as hull's table.
- `examples/hello`: an app as a program's build makes one.

## An app's hull.zon

The app sets everything; nothing is read from the user's terminal configuration.

| hull.zon | Ghostty's setting it stands for |
|---|---|
| `name`, `id`, `version` | (the bundle: CFBundleName/DisplayName/Executable, identifier, version) |
| `window.cols`, `.rows`, `.min_cols`, `.min_rows`, `.resizable` | `window-width`, `window-height`, resizing |
| `window.program_title` (off) | `title`: a title the program sets is ignored; the window says the app's name |
| `window.quit_with_program`, `.close_key` | `confirm-close-surface`, `quit-after-last-window-closed` |
| `terminal.font`, `font_bold`, `font_italic`, `font_bold_italic`, `font_size` | `font-family*`, `font-size` |
| `terminal.font_fallback` | (system fallback; hull has no font discovery yet) |
| `terminal.adjust_cell_width`, `adjust_cell_height` | `adjust-cell-width`, `adjust-cell-height` |
| `terminal.theme`, `background`, `foreground`, `cursor_color`, `palette` | `theme`, `background`, `foreground`, `cursor-color`, `palette` |
| `terminal.featured_themes` (Rosé Pine's three) | (the themes a settings page offers first) |
| `terminal.background_opacity` (80..100, windowed only) | `background-opacity` |
| `terminal.padding_x`, `padding_y` (always balanced) | `window-padding-x/-y`, `window-padding-balance` |
| `terminal.cursor_style`, `cursor_blink` | `cursor-style`, `cursor-style-blink` |
| `terminal.bold_is_bright` (off) | `bold-is-bright` |
| `terminal.option_as_alt` | `macos-option-as-alt` |
| `terminal.scrollback` | `scrollback-limit` |

## What a program sees

`TERM=xterm-256color`, `COLORTERM=truecolor`, `TERM_PROGRAM=hull` and its `TERM_PROGRAM_VERSION`, `HULL=<version>`,
`HULL_APP=<id>`, `HULL_THEME=<the theme's name>` as the program starts, and `HULL_SOCKET`: the channel to hull's
settings, conduit's, opened with `conduit.Channel.inherited`. Its presence is how a program knows it runs in hull.
Other terminals' variables (TMUX, KITTY_*, GHOSTTY_*, ITERM_*, ...) are removed. XTVERSION answers `hull <version>`.

hull-protocol frames JSON lines: `hello` (every setting: its kind, range or values, a toggle's two words, its
default and value, hull's words, `available` and `reason`), `set`, `changed` (any change, whoever made it,
availability included), `refused` (hull's words for why) and `get`. A program takes it as
`b.dependency("hull", .{ .runner = false, ... }).module("hull-protocol")`: std and strand only, and none of
hull's window is fetched.
The themes are Ghostty's, every one it ships, read at build time from the release Ghostty's own build pins and
named as Ghostty names them in lower case (`Rose Pine Dawn` is `rose-pine-dawn`); a name hull does not know fails
the app's build. hull's settings: `theme`, `background_opacity` (unavailable in full screen, value kept), `font_size`,
`padding`, `fullscreen`. Chosen values are kept in `hull-settings.json` in the app's folder:
`~/Library/Application Support/<id>` on macOS, `%APPDATA%\<id>` on Windows, `$XDG_CONFIG_HOME/<id>` (`~/.config`) on
Linux.
A theme change also reaches the program the standard way: new OSC 4/10/11 defaults and, under mode 2031,
`CSI ? 997 ; 1|2 n`.

## Testing

`bay test` is the gate: format, lint, the units, and an example app (`examples/hello`) packaged through `addApp`, its
bundle checked and run for a frame. The units run a real program on a terminal of its own, with the settings channel
both ways. The window's backend draws a screen of text, styles, colours and pictures on SDL's software renderer, with
no window, and draws it again the same after a reset of the graphics device. Any `hull.zon`, picture, keys script or
protocol line is read or refused, as shakedown properties, which the fuzz job runs under Zig's fuzzer. No test opens a
window on a screen.

## Built with

- [Zig](https://ziglang.org) 0.17.1 and its standard library.
- [libghostty-vt](https://github.com/ghostty-org/ghostty), the terminal, and Ghostty's themes.
- [zplatform](https://github.com/pedronaugusto/zplatform), SDL3 built from source: the window, its
  events and its renderer.
- [ztypeset](https://github.com/pedronaugusto/ztypeset): the type.
- [conduit](https://github.com/pedronaugusto/conduit): the program on its pseudo-terminal.
- [aperture](https://github.com/pedronaugusto/aperture): PNG both ways.
- [ensign](https://github.com/pedronaugusto/ensign): the command lines, the runner's and the build tools'.
- [strand](https://github.com/pedronaugusto/strand): the settings channel's JSON.
- [aegis](https://github.com/pedronaugusto/aegis): untrusted input, checked sizes, durations.
- [bay](https://github.com/pedronaugusto/bay) runs hull's development;
  [preflight](https://github.com/pedronaugusto/preflight) and
  [shakedown](https://github.com/pedronaugusto/shakedown) are dev dependencies an app built with hull never sees.

## Licence

MIT. See [LICENSE](LICENSE).

`fonts/` holds JetBrains Mono, under the SIL Open Font License 1.1: see [fonts/OFL.txt](fonts/OFL.txt).
