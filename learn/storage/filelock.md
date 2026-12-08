# Two Writers, One File

> What a lost update looks like, and the lock that prevents it.

To add one to a counter in a file, you need three steps, not one:

1. Read the value.
2. Add one.
3. Write the value back.

There is a gap between the read and the write. During that gap, the value on the
disk is old, and another writer can read it.

Two writers each add 1 two hundred times. The file should then say 400. It will
not.

## The program

This program has no Run button. It needs real threads and a real filesystem, so
the build makes it for the host and runs it there. The program also has no fixed
output to check. That is rare on this site, and the chapter explains why.

```zig
const std = @import("std");

const rounds = 200;

/// Read a counter, add one, and write it back. That is three steps. The other
/// writer can change the file between the read and the write.
fn increment(dir: *std.Io.Dir, io: std.Io, name: []const u8, lock: ?*std.Io.Mutex) void {
    for (0..rounds) |_| {
        if (lock) |m| m.lock(io) catch return;
        defer if (lock) |m| m.unlock(io);

        var buf: [32]u8 = undefined;
        const current = blk: {
            const file = dir.openFile(io, name, .{}) catch break :blk @as(u64, 0);
            defer file.close(io);
            var reader = file.readerStreaming(io, &buf);
            const text = reader.interface.allocRemaining(std.heap.page_allocator, .unlimited) catch break :blk @as(u64, 0);
            defer std.heap.page_allocator.free(text);
            break :blk std.fmt.parseInt(u64, std.mem.trim(u8, text, " \n"), 10) catch 0;
        };

        var out_buf: [32]u8 = undefined;
        const text = std.mem.print(&out_buf, "{d}", .{current + 1}) catch continue;

        const file = dir.createFile(io, name, .{ .truncate = true }) catch continue;
        defer file.close(io);
        var writer = file.writerStreaming(io, &buf);
        writer.interface.writeAll(text) catch continue;
        writer.interface.flush() catch continue;
    }
}

fn run(dir: *std.Io.Dir, io: std.Io, name: []const u8, lock: ?*std.Io.Mutex) !u64 {
    {
        const file = try dir.createFile(io, name, .{ .truncate = true });
        defer file.close(io);
        var buf: [8]u8 = undefined;
        var writer = file.writerStreaming(io, &buf);
        try writer.interface.writeAll("0");
        try writer.interface.flush();
    }

    const a = try std.Thread.spawn(.{}, increment, .{ dir, io, name, lock });
    const b = try std.Thread.spawn(.{}, increment, .{ dir, io, name, lock });
    a.join();
    b.join();

    var buf: [32]u8 = undefined;
    const file = try dir.openFile(io, name, .{});
    defer file.close(io);
    var reader = file.readerStreaming(io, &buf);
    const text = try reader.interface.allocRemaining(std.heap.page_allocator, .unlimited);
    defer std.heap.page_allocator.free(text);
    return std.fmt.parseInt(u64, std.mem.trim(u8, text, " \n"), 10) catch 0;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;

    var buf: [1024]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(io, &buf);
    const out = &stdout_writer.interface;

    // The files are in the working directory, with names that no other code
    // uses. The program deletes them at the end. A new directory would be one
    // more thing to delete on each exit path, and this demo does not need one.
    var dir = std.Io.Dir.cwd();
    defer dir.deleteFile(io, "storage-unlocked.tmp") catch {};
    defer dir.deleteFile(io, "storage-locked.tmp") catch {};

    const expected = rounds * 2;

    const lost = try run(&dir, io, "storage-unlocked.tmp", null);
    try out.print("two threads, {d} increments each\n\n", .{rounds});
    try out.print("without a lock: {d}, expected {d}\n", .{ lost, expected });
    try out.print("  updates lost: {}\n\n", .{lost < expected});

    var mutex: std.Io.Mutex = .init;
    const kept = try run(&dir, io, "storage-locked.tmp", &mutex);
    try out.print("with a lock:    {d}, expected {d}\n", .{ kept, expected });
    try out.print("  updates lost: {}\n", .{kept < expected});

    try out.flush();
}
```

*This program needs real threads and a real filesystem, so CI builds and runs it on the host. Its output is different on each run, on purpose. So, unlike every other snippet here, it has no expected output to check. (`20-storage.filelock`)*

This is one run on the computer that built this page:

```
two threads, 200 increments each

without a lock: 183, expected 400
  updates lost: true

with a lock:    400, expected 400
  updates lost: false
```

## What the program did

**More than half of the additions disappeared.** The program did not crash, show
an error or write a log line. The file holds a number that is too small, and no
part of the system saw the problem. Each lost update happened the same way: one
thread read 91, the other thread read 91, and both threads wrote 92.

**Run the program again, and you get a different number.** That is why races are
expensive to fix. If a bug happens the same way each time, you can find it with
a bisect. This bug gives a different value each time. It disappears under a
debugger, because the debugger changes the timing. It is worst on the computer
with the most cores, and that computer is usually production.

The number changes on each run. That is also why this snippet has no expected
output. If the build checked one fixed number, the nightly build would fail with
no change to the code. That would be a false alarm from the build, not a bug in
the code.

**With the lock, the result was exact.** It is 400 every time. The lock makes
"read, add, write" one step that the other thread cannot get into. The gap
between the read and the write does not get smaller. It is gone.

**This lock only works inside one program.** A `std.Io.Mutex` controls the
threads of one program. It knows nothing about a second copy of the program. For
two programs, the operating system must hold the lock, so you lock the file
itself. It is the same three-line fix, at a level that every process can see.

## Check yourself

Suppose that you make the write atomic. For example, you write a temporary file
and rename it over the original. Does that fix the problem?

No. With an atomic rename, no reader ever sees a half-written file. That solves
a real problem, but a different one. It does nothing here, because both threads
still read 91 before either thread writes. The update gets lost between the read
and the write. A change to the write cannot close a gap that opened before the
write.

These are two different things: a write that is all or nothing, and only one
writer at a time from read to write. A store needs both. Some systems mix them
up. Those systems have careful `rename` steps and wrong counters.

## If you know C

C has two calls for this, and they differ in ways that matter:

- `flock` locks the open file description. So a child process keeps the lock
  after `fork`. The kernel releases the lock when the last descriptor closes.
- `fcntl` locks belong to the process. The kernel releases them when *any*
  descriptor for the file closes, even one that you opened somewhere else. This
  second rule surprises many people.

On Linux, both kinds of lock are **advisory** by default. They only work if
every writer asks for the lock. That is on purpose. File locks control programs
that agree to use them. No mode protects a file from a program that ignores the
lock.

One more danger is special to C: `read` and `write` on the same descriptor share
one file position. Two threads that use one `fd` move each other's position. So
in C the fix is usually `pread` and `pwrite`. These calls take a position as an
argument, and they do not change the shared one.

Next: [an index](https://www.ziglang.in/learn/storage/indexes/). With an index, a read of one key does
not read the whole file.
