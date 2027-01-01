//! The program hull runs: conduit's pseudo-terminal and child, and the
//! channel hull's settings travel on. Its output is read on a task of its
//! own into a queue the loop takes from, and so is what it says on the
//! channel; what hull types to it and what it says on the channel go out on
//! two more, each whole or not at all, so nothing the program leaves unread
//! holds hull up. Ending it ends what it started: its tree is conduit's to reach.
//!
//! The channel is conduit's: a socket pair on POSIX, a duplex pipe on
//! Windows, the program's end named in `HULL_SOCKET`.
const std = @import("std");
const builtin = @import("builtin");
const aegis = @import("aegis");
const conduit = @import("conduit");
const hp = @import("hull-protocol");
const log = std.log.scoped(.hull);

const Program = @This();
const is_windows = builtin.target.os.tag == .windows;

/// The most of the program's output held for the loop, in bytes; past it the reader waits.
pub const max_output = 1 << 20;
/// The most of the program's channel held for the loop, in bytes.
pub const max_heard = 64 * 1024;
/// The most hull holds for a program that does not read its channel: past it, a line is refused whole, never cut.
pub const max_told = 4 << 20;
/// The most of what is typed held for a program that does not read its terminal: past it, a key is refused.
pub const max_typed = 1 << 20;
/// How much of `max_typed` the terminal's own answers may take: a program that asks and never reads leaves the rest
/// to the keyboard.
pub const max_answers = max_typed / 2;
/// How long a program has to end once its terminal hangs up, before it is killed.
const grace: aegis.units.Duration(.millisecond, u32) = .literal("500ms");
/// How long a test waits before looking again.
const poll: aegis.units.Duration(.millisecond, u32) = .literal("5ms");
/// A count of bytes.
const Bytes = aegis.units.Bytes(usize);

gpa: std.mem.Allocator,
io: std.Io,
pty: conduit.Pty,
child: conduit.Child,
/// The program's output, as the reader task leaves it, and the room it is kept in.
output: std.Io.Queue(u8),
room: []u8,
/// What waits to go to the program's terminal: keys, and the terminal's answers, in the order they came.
typed: Outgoing,
/// Whether the last key was refused, so a run of refusals is said once.
refusing: bool = false,
/// hull's end of the channel, and what came over it and what waits to go.
channel: ?Channel,
tasks: std.Io.Group = .init,
/// Called from a task when there is output or a line to take: the window's wake.
wake: ?Wake,
term: ?conduit.Term = null,

pub const Wake = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque) void,
};

pub const Size = conduit.Size;

pub const Options = struct {
    argv: []const []const u8,
    environ: *const std.process.Environ.Map,
    cwd: ?[]const u8 = null,
    size: Size,
    /// Whether the program is given hull's channel.
    channel: bool = true,
    wake: ?Wake = null,
};

/// hull's end of the channel, what came over it and what waits to go.
pub const Channel = struct {
    end: conduit.Channel.End,
    heard: std.Io.Queue(u8),
    room: []u8,
    told: Outgoing,
};

/// Bytes on their way to the program: put whole or not at all by the loop, which never waits here, and written by a
/// task of their own.
const Outgoing = struct {
    queue: std.Io.Queue(u8),
    room: []u8,
    /// What was put and is not yet written, so what is put is held to a bound and always fits.
    waiting: aegis.Atomic(Bytes) = .init(.fromRaw(0)),

    fn init(gpa: std.mem.Allocator, most: usize) std.mem.Allocator.Error!Outgoing {
        const room = try gpa.alloc(u8, most);
        return .{ .queue = .init(room), .room = room };
    }

    fn deinit(o: *Outgoing, gpa: std.mem.Allocator) void {
        gpa.free(o.room);
    }

    /// Puts all of `bytes`, or none of them where more than `most` would wait.
    fn put(o: *Outgoing, io: std.Io, bytes: []const u8, most: usize) bool {
        const after = o.waiting.load(.acquire).add(.fromRaw(bytes.len)) catch return false;
        if (after.compare(.fromRaw(@min(most, o.room.len))) == .gt) return false;
        // within the room's length: never near usize's end
        _ = o.waiting.fetchAddWrapping(.fromRaw(bytes.len), .acq_rel);
        // never waits: what waits is counted, and the queue holds as much
        _ = o.queue.putUncancelable(io, bytes, bytes.len) catch return false;
        return true;
    }

    /// What was put, some of it at least, into `buf`: the writing task's, which says `written` once it is.
    fn take(o: *Outgoing, io: std.Io, buf: []u8) (std.Io.Cancelable || std.Io.QueueClosedError)!usize {
        return o.queue.get(io, buf, 1);
    }

    fn written(o: *Outgoing, n: usize) void {
        // what was counted in before it was put: never below zero
        _ = o.waiting.fetchSubWrapping(.fromRaw(n), .acq_rel);
    }
};

/// Starts the program in place: `p` must stay where it is until `stop`. The environment is the program's as given;
/// conduit adds `HULL_SOCKET` to it where the program has a channel.
pub fn start(p: *Program, gpa: std.mem.Allocator, io: std.Io, opts: Options) !void {
    const room = try gpa.alloc(u8, max_output);
    errdefer gpa.free(room);
    p.* = .{ .gpa = gpa, .io = io, .pty = undefined, .child = undefined, .output = .init(room), .room = room, .typed = try .init(gpa, max_typed), .channel = null, .wake = opts.wake };
    errdefer p.typed.deinit(gpa);
    var ends: ?conduit.Channel = if (opts.channel) try .open(io) else null;
    // the program's end is the program's once it is spawned, or no one's
    defer if (ends) |*e| e.child.deinit(io);
    // hull's end is the channel's once it is opened
    var parent_held = ends != null;
    errdefer if (parent_held) ends.?.parent.deinit(io);

    p.pty = try .open(gpa, io, .{ .rows = opts.size.rows, .cols = opts.size.cols, .x_pixel = opts.size.x_pixel, .y_pixel = opts.size.y_pixel, .console = .{ .passthrough = true } });
    errdefer p.pty.close(io); // where no program was started
    p.child = try conduit.Child.spawn(gpa, io, .{
        .argv = opts.argv,
        .cwd = opts.cwd,
        .environ = opts.environ,
        .stdio = .{ .pty = &p.pty },
        // a session of its own on POSIX, so its terminal is its controlling one and Ctrl-C reaches it
        .detach = !is_windows,
        .descendants = .contain,
        .channel = if (ends) |*e| .{ .file = .of(e.child.borrow().*), .variable = hp.env_name } else null,
    });
    errdefer p.closeBoth();
    if (!is_windows) p.pty.closeSlave(io);
    if (ends) |*e| {
        p.channel = try openChannel(gpa, e.parent);
        parent_held = false;
    }
    errdefer if (p.channel) |*ch| closeChannel(gpa, io, ch);
    // the tasks already running end before what they use goes: none waits to leave output
    errdefer {
        p.output.close(io);
        p.tasks.cancel(io);
    }
    try p.tasks.concurrent(io, readOutput, .{p});
    try p.tasks.concurrent(io, writeTyped, .{p});
    if (p.channel) |*ch| {
        try p.tasks.concurrent(io, readChannel, .{ p, ch });
        try p.tasks.concurrent(io, writeChannel, .{ io, ch });
    }
}

/// Ends the program and what it started, the tasks reading it, and the pair: the terminal hangs up first, as a
/// window closing does, and what has not ended by the grace is killed.
pub fn stop(p: *Program) void {
    const io = p.io;
    // nothing more is taken: a reader that would wait to leave output reads on and drops it, so a child whose
    // terminal holds output can still end
    p.output.close(io);
    if (p.term == null) p.term = end(p);
    p.tasks.cancel(io);
    if (p.channel) |*ch| closeChannel(p.gpa, io, ch);
    p.closeBoth();
    p.typed.deinit(p.gpa);
    p.gpa.free(p.room);
    p.* = undefined;
}

/// Ends the program where it runs on, and closes its terminal, once no task reads that. The terminal goes first on
/// POSIX: macOS holds a program in its exit while its terminal holds output. Windows closes a console after its program.
fn closeBoth(p: *Program) void {
    if (!is_windows) p.pty.close(p.io);
    p.child.deinit(p.io);
    if (is_windows) p.pty.close(p.io);
}

fn end(p: *Program) ?conduit.Term {
    const io = p.io;
    if (p.child.tryWait(io) catch null) |t| return t;
    if (!is_windows) {
        p.child.kill(io, .hangup) catch |err| log.debug("hangup not sent ({t}): the child is gone, which the wait below says", .{err});
        if (p.child.waitTimeout(io, .{ .duration = .{ .raw = grace.toIoDuration(), .clock = .awake } }) catch null) |t| return t;
    }
    return p.child.killWait(io, grace.toIoDuration()) catch null;
}

/// What the program has written since the last take, into `buf`: how much, or null once it has ended and all it
/// wrote has been taken. Never waits.
pub fn take(p: *Program, buf: []u8) ?usize {
    const n = p.output.get(p.io, buf, 0) catch |err| switch (err) {
        error.Closed => return null,
        error.Canceled => return 0,
    };
    return n;
}

/// How the program ended, once it has: its exit status as a shell would say it.
pub fn status(p: *Program) ?u8 {
    if (p.term == null) p.term = p.child.tryWait(p.io) catch null;
    const t = p.term orelse return null;
    return @truncate(conduit.shellStatus(t)); // a shell's $? is its low byte
}

/// `bytes` typed on the program's terminal, whole, after those waiting: false, and none typed, where the program has
/// left `max_typed` unread. Never waits.
pub fn write(p: *Program, bytes: []const u8) bool {
    const taken = p.typed.put(p.io, bytes, max_typed);
    if (!taken and !p.refusing) log.warn("the program does not read its terminal: what is typed is dropped until it does", .{});
    p.refusing = !taken;
    return taken;
}

/// The terminal's own answer to the program, as `write` types a key, held to `max_answers`: false, and none given,
/// where the program asks and does not read.
pub fn answer(p: *Program, bytes: []const u8) bool {
    return p.typed.put(p.io, bytes, max_answers);
}

pub fn resize(p: *Program, size: Size) void {
    p.pty.resize(p.io, size) catch |err| log.debug("resize dropped ({t}): the terminal pair is closed", .{err});
}

/// What the program has said on the channel since the last take; 0 when it has said nothing or has no channel.
pub fn hear(p: *Program, buf: []u8) usize {
    const ch = &(p.channel orelse return 0);
    return ch.heard.get(p.io, buf, 0) catch 0;
}

/// Whether the program has a channel to talk on.
pub fn talks(p: *const Program) bool {
    // Asked by address: `!= null` may copy the channel whole, while its tasks write its queues.
    _ = &(p.channel orelse return false);
    return true;
}

/// One line for the program, whole: false, and nothing sent, when the program has no channel or has left more than
/// `max_told` unread.
pub fn tell(p: *Program, line: []const u8) bool {
    const ch = &(p.channel orelse return false);
    return ch.told.put(p.io, line, max_told);
}

fn readOutput(p: *Program) std.Io.Cancelable!void {
    var buf: [64 * 1024]u8 = undefined;
    const file = p.pty.readFile();
    while (true) {
        const n = file.readStreaming(p.io, &.{&buf}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            // the end, as Darwin says it, or as Linux does: the master hung up
            else => break,
        };
        if (n == 0) continue;
        p.output.putAll(p.io, buf[0..n]) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Closed => continue, // hull is stopping: read on, so the program can end
        };
        if (p.wake) |w| w.call(w.context);
    }
    p.output.close(p.io);
    if (p.wake) |w| w.call(w.context);
}

fn writeTyped(p: *Program) std.Io.Cancelable!void {
    var buf: [4096]u8 = undefined;
    const file = p.pty.writeFile();
    while (true) {
        const n = p.typed.take(p.io, &buf) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Closed => return,
        };
        file.writeStreamingAll(p.io, buf[0..n]) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return log.debug("input dropped ({t}): the program is gone, which the read task says", .{err}),
        };
        p.typed.written(n);
    }
}

fn readChannel(p: *Program, ch: *Channel) std.Io.Cancelable!void {
    var buf: [4096]u8 = undefined;
    var from = ch.end.reader(p.io, &buf);
    const ends = from.ends();
    while (true) {
        ends.reader().fillMore() catch |err| switch (err) {
            // the program closed it, or cut a read short: there is nothing more to hear
            error.EndOfStream => return,
            error.ReadFailed => switch (ends.settle(error.ReadFailed)) {
                error.Canceled => return error.Canceled,
                error.ReadFailed => return,
            },
        };
        const got = ends.reader().buffered();
        defer ends.reader().tossBuffered();
        ch.heard.putAll(p.io, got) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Closed => return,
        };
        if (p.wake) |w| w.call(w.context);
    }
}

fn writeChannel(io: std.Io, ch: *Channel) std.Io.Cancelable!void {
    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        const n = ch.told.take(io, &buf) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Closed => return,
        };
        var to = ch.end.writer(io, &.{});
        const ends = to.ends();
        ends.writer().writeAll(buf[0..n]) catch |err| switch (ends.settle(err)) {
            error.Canceled => return error.Canceled,
            // the program closed it (the cause `Closed`), or the write failed: what waits is never read
            error.WriteFailed => return,
        };
        ch.told.written(n);
    }
}

fn openChannel(gpa: std.mem.Allocator, file: conduit.OwnedFile) !Channel {
    const heard = try gpa.alloc(u8, max_heard);
    errdefer gpa.free(heard);
    return .{ .end = .of(file), .heard = .init(heard), .room = heard, .told = try .init(gpa, max_told) };
}

fn closeChannel(gpa: std.mem.Allocator, io: std.Io, ch: *Channel) void {
    ch.end.deinit(io);
    ch.told.deinit(gpa);
    gpa.free(ch.room);
}

// Takes what the program writes until `want` has all been seen or a second has passed.
fn awaitOutput(p: *Program, want: []const u8, seen: *std.ArrayList(u8)) !void {
    var buf: [256]u8 = undefined;
    for (0..200) |_| {
        const n = p.take(&buf) orelse 0;
        try seen.appendSlice(std.testing.allocator, buf[0..n]);
        if (std.mem.find(u8, seen.items, want) != null) return;
        if (n == 0) try p.io.sleep(poll.toIoDuration(), .awake);
    }
    // what it wrote instead, said by the failure
    try std.testing.expectEqualStrings(want, seen.items);
    return error.TestExpectedOutput;
}

test "the program on a terminal of its own, its channel both ways, and how it ended" {
    if (is_windows) return error.SkipZigTest;
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    var p: Program = undefined;
    // it says it has a terminal, says a word on the channel, and writes back to its terminal what it hears there
    const script = "test -t 0 && printf tty; printf said >&$HULL_SOCKET; head -c 5 <&$HULL_SOCKET; printf done; exit 3";
    try p.start(std.testing.allocator, io, .{ .argv = &.{ "/bin/sh", "-c", script }, .environ = &env, .size = .{ .rows = 24, .cols = 80 } });
    defer p.stop();
    var seen: std.ArrayList(u8) = .empty;
    defer seen.deinit(std.testing.allocator);
    try awaitOutput(&p, "tty", &seen);
    var heard: [16]u8 = undefined;
    var n: usize = 0;
    for (0..200) |_| {
        n += p.hear(heard[n..]);
        if (n >= 4) break;
        try io.sleep(poll.toIoDuration(), .awake);
    }
    try std.testing.expectEqualStrings("said", heard[0..n]);
    try std.testing.expect(p.tell("back\n"));
    try awaitOutput(&p, "back", &seen);
    try awaitOutput(&p, "done", &seen);
    for (0..200) |_| {
        if (p.status() != null) break;
        try io.sleep(poll.toIoDuration(), .awake);
    }
    try std.testing.expectEqual(@as(?u8, 3), p.status());
}

test "a line is told whole or not at all" {
    if (is_windows) return error.SkipZigTest;
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    var p: Program = undefined;
    // it never reads its channel
    try p.start(std.testing.allocator, io, .{ .argv = &.{ "/bin/sleep", "5" }, .environ = &env, .size = .{ .rows = 24, .cols = 80 } });
    defer p.stop();
    const line = try std.testing.allocator.alloc(u8, max_told / 4);
    defer std.testing.allocator.free(line);
    @memset(line, 'x');
    var told: usize = 0;
    while (p.tell(line)) told += 1;
    // the socket's own buffer takes some before the bound is met; the bound itself is never passed
    try std.testing.expect(told >= 4);
    try std.testing.expect(!p.tell(line));
}

// A program on a raw terminal, once it says it is there.
fn startRaw(p: *Program, script: []const u8) !void {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    try p.start(std.testing.allocator, std.testing.io, .{ .argv = &.{ "/bin/sh", "-c", script }, .environ = &env, .size = .{ .rows = 24, .cols = 80 }, .channel = false });
    errdefer p.stop();
    var seen: std.ArrayList(u8) = .empty;
    defer seen.deinit(std.testing.allocator);
    try awaitOutput(p, "ready", &seen);
}

test "typing never waits for a program that does not read, and what it is refused is refused whole" {
    if (is_windows) return error.SkipZigTest;
    const io = std.testing.io;
    // the refusal is said, once
    std.testing.log_level = .err;
    var p: Program = undefined;
    try startRaw(&p, "stty raw -echo; printf ready; exec sleep 3");
    defer p.stop();
    const paste = try std.testing.allocator.alloc(u8, 64 * 1024);
    defer std.testing.allocator.free(paste);
    @memset(paste, 'x');
    const start_ = std.Io.Clock.awake.now(io);
    var taken: usize = 0;
    while (p.write(paste)) taken += 1;
    try std.testing.expect(start_.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds() < 1000);
    // the terminal's own buffer takes some before the bound is met
    try std.testing.expect(taken >= max_typed / paste.len);
    // answers were held to less, so none is taken now
    try std.testing.expect(!p.answer("\x1b[0n"));
}

test "what is typed reaches the program whole and in order once it reads" {
    if (is_windows) return error.SkipZigTest;
    var p: Program = undefined;
    // it reads late, and says how much it read and its end
    try startRaw(&p, "stty raw -echo; printf ready; sleep 0.3; head -c 200003 | tail -c 5; sleep 5");
    defer p.stop();
    const paste = try std.testing.allocator.alloc(u8, 100_000);
    defer std.testing.allocator.free(paste);
    @memset(paste, 'x');
    try std.testing.expect(p.write(paste));
    try std.testing.expect(p.answer(paste));
    try std.testing.expect(p.write("end"));
    var seen: std.ArrayList(u8) = .empty;
    defer seen.deinit(std.testing.allocator);
    try awaitOutput(&p, "xxend", &seen);
}

// Holds the call it is at until the program has written.
const Written = struct {
    dir: *const std.Io.Dir,
    seen: anyerror!void = {},
    hook: @import("shakedown").Hook = .{ .run = hold },

    fn hold(hook: *@import("shakedown").Hook, io: std.Io) void {
        const written: *Written = @fieldParentPtr("hook", hook);
        written.seen = written.wait(io);
    }

    fn wait(written: *const Written, io: std.Io) !void {
        const pause: aegis.units.Duration(.millisecond, u64) = .fromRaw(1);
        for (0..10_000) |_| {
            written.dir.access(io, "written", .{}) catch |err| switch (err) {
                error.FileNotFound => {
                    try io.sleep(pause.toIoDuration(), .awake);
                    continue;
                },
                else => |e| return e,
            };
            return;
        }
        return error.NothingWritten;
    }
};

test "where a task cannot be started nothing of the program's is left running" {
    if (is_windows) return error.SkipZigTest;
    const shakedown = @import("shakedown");
    const gpa = std.testing.allocator;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(directory);
    try env.put("DIRECTORY", directory);
    // each task refused in turn, until none is, with the program's output on the terminal each time
    for (1..100) |nth| {
        var written: Written = .{ .dir = &tmp.dir };
        const n: u32 = @intCast(nth); // safe: below 100
        const io = try shakedown.FaultIo.init(gpa, std.testing.io, .{ .plan = &.{
            .{ .at = .{ .nth = .{ .call = .groupConcurrent, .n = n } }, .fault = .{ .call = .{ .hook = &written.hook, .then = &.{ .fail = error.ConcurrencyUnavailable } } } },
        } });
        defer io.deinit();
        var p: Program = undefined;
        p.tasks = .init;
        if (p.start(gpa, io.io(), .{ .argv = &.{ "/bin/sh", "-c", "echo busy; : > \"$DIRECTORY/written\"; while :; do echo busy; done" }, .environ = &env, .size = .{ .rows = 24, .cols = 80 } })) |_| {
            p.stop();
            // its four tasks were refused before it
            return std.testing.expect(n > 4);
        } else |err| {
            try std.testing.expectEqual(error.ConcurrencyUnavailable, err);
            try written.seen;
            try std.testing.expectEqual(null, p.tasks.token.load(.acquire));
            try tmp.dir.deleteFile(std.testing.io, "written");
        }
    }
    return error.NeverStarted;
}
