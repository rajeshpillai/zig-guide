# Run a Pipeline

> Make a pipe between each two commands, open the redirection files, start every command, and wait for all of them. Then the builtins that a child cannot do.

The [parser](https://www.ziglang.in/learn/terminal/pipeline/) changed a line into a list of commands.
Each command has an argument list and, maybe, a file for its input or its
output. This chapter starts the processes.

Two chapters in the operating system section have the parts: [spawning a
process](https://www.ziglang.in/learn/os/spawning/) and [pipes](https://www.ziglang.in/learn/os/pipes/). A shell joins them.
For each command in the line, it decides three things:

1. Where the standard input comes from: a file, the pipe from the command
   before, or the terminal.
2. Where the standard output goes: a file, a new pipe to the next command, or
   the terminal.
3. When to wait: now, or later for a command that ends in `&`.

Then the shell starts every command before it waits for any of them. The
commands in a pipeline run at the same time.

## The program

```zig
const std = @import("std");
const parser = @import("pipeline.zig");

const Io = std.Io;
const posix = std.posix;

/// A job that runs in the background. The shell waits for it later.
const Job = struct {
    number: usize,
    children: []std.process.Child,
};

const Shell = struct {
    io: Io,
    gpa: std.mem.Allocator,
    out: *Io.Writer,
    /// The status of the last line, the same as `$?`.
    status: u8 = 0,
    jobs: std.ArrayList(Job) = .empty,
    next_job: usize = 1,
    done: bool = false,

    /// Run one line. This shell writes its own errors to stdout, so that the
    /// page shows them. A real shell writes them to stderr.
    fn run(sh: *Shell, arena: std.mem.Allocator, line: []const u8) !void {
        const p = parser.parse(arena, line) catch |err| {
            try sh.out.print("shell: {t}\n", .{err});
            sh.status = 2;
            return;
        };
        if (p.commands.len == 0) return;

        // A builtin runs inside the shell, not in a child. `cd` must: a
        // child that changes its own directory changes nothing for the shell.
        if (p.commands.len == 1 and try sh.builtin(p.commands[0].argv)) return;

        const children = try arena.alloc(std.process.Child, p.commands.len);
        const started = sh.start(p, children);
        if (p.background) {
            // Keep the children, and do not wait. The arena is reset after
            // each line, so the job needs its own copy of the list.
            const kept = try sh.gpa.dupe(std.process.Child, children[0..started]);
            try sh.jobs.append(sh.gpa, .{ .number = sh.next_job, .children = kept });
            try sh.out.print("[{d}] started\n", .{sh.next_job});
            sh.next_job += 1;
            return;
        }
        const status = try sh.waitAll(children[0..started]);
        // The status of a pipeline is the status of its last command. If a
        // command did not start, `start` set the status already.
        if (started == p.commands.len) sh.status = status;
    }

    /// Start every command. Return how many started.
    fn start(sh: *Shell, p: parser.Pipeline, children: []std.process.Child) usize {
        // The read end of the pipe from the previous command.
        var from_prev: ?Io.File = null;
        defer if (from_prev) |f| f.close(sh.io);

        for (p.commands, 0..) |c, i| {
            const last = i + 1 == p.commands.len;

            // Standard input: a file, else the pipe, else the terminal. A
            // command after a `>` gets no pipe: its input is empty.
            var in_file: ?Io.File = null;
            defer if (in_file) |f| f.close(sh.io);
            const stdin: std.process.SpawnOptions.StdIo = if (c.stdin) |path| blk: {
                in_file = sh.open(path, .read) catch |err| return sh.fail(i, path, err);
                break :blk .{ .file = in_file.? };
            } else if (from_prev) |f|
                .{ .file = f }
            else if (i > 0 or p.background)
                .ignore
            else
                .inherit;

            // Standard output: a file, else a new pipe to the next command,
            // else the terminal.
            var out_file: ?Io.File = null;
            defer if (out_file) |f| f.close(sh.io);
            const stdout: std.process.SpawnOptions.StdIo = if (c.stdout) |path| blk: {
                out_file = sh.open(path, if (c.append) .append else .truncate) catch |err|
                    return sh.fail(i, path, err);
                break :blk .{ .file = out_file.? };
            } else if (!last) .pipe else .inherit;

            // The child gets a copy of the shell's stdout. Anything still in
            // the shell's buffer must go out first, or it comes out after
            // the child's output.
            sh.out.flush() catch {};
            children[i] = std.process.spawn(sh.io, .{
                .argv = c.argv,
                .stdin = stdin,
                .stdout = stdout,
            }) catch |err| return sh.fail(i, c.argv[0], err);

            // The child has its own copy of the read end now. Close the
            // shell's copy. If the shell keeps it, the pipe still has a
            // reader after the real reader exits, and the writer never gets
            // SIGPIPE.
            if (from_prev) |f| f.close(sh.io);
            from_prev = children[i].stdout;
            // Take the pipe out of the child, so that `wait` does not close it.
            children[i].stdout = null;
        }
        return p.commands.len;
    }

    /// Report a command that did not start. Return `started`, the number of
    /// commands before it, which did start: the shell must still wait for
    /// them.
    fn fail(sh: *Shell, started: usize, name: []const u8, err: anyerror) usize {
        if (err == error.FileNotFound) {
            sh.out.print("shell: {s}: not found\n", .{name}) catch {};
            // 127 is what every POSIX shell uses for "command not found".
            sh.status = 127;
        } else {
            sh.out.print("shell: {s}: {t}\n", .{ name, err }) catch {};
            sh.status = 1;
        }
        return started;
    }

    /// Wait for every child, and return the status of the last one.
    fn waitAll(sh: *Shell, children: []std.process.Child) !u8 {
        var status: u8 = 0;
        for (children) |*child| {
            const term = try child.wait(sh.io);
            status = switch (term) {
                .exited => |code| code,
                // A shell reports death by signal as 128 + the signal number.
                .signal => |sig| 128 +| @as(u8, @intCast(@backingInt(sig))),
                else => 1,
            };
        }
        return status;
    }

    const Mode = enum { read, truncate, append };

    /// Open a file for a redirection, with the same flags as a C shell.
    fn open(sh: *Shell, path: []const u8, mode: Mode) !Io.File {
        _ = sh;
        const flags: posix.O = switch (mode) {
            .read => .{ .ACCMODE = .RDONLY, .CLOEXEC = true },
            .truncate => .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true },
            // O_APPEND: the kernel moves to the end before each write.
            .append => .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true },
        };
        const fd = try posix.openat(posix.AT.FDCWD, path, flags, 0o644);
        return .{ .handle = fd, .flags = .{ .nonblocking = false } };
    }

    /// Return true if `argv` was a builtin and it ran.
    fn builtin(sh: *Shell, argv: []const []const u8) !bool {
        const name = argv[0];
        if (std.mem.eql(u8, name, "cd")) {
            sh.status = 0;
            if (argv.len != 2) {
                try sh.out.writeAll("shell: cd: give one directory\n");
                sh.status = 1;
            } else std.process.setCurrentPath(sh.io, argv[1]) catch |err| {
                try sh.out.print("shell: cd: {s}: {t}\n", .{ argv[1], err });
                sh.status = 1;
            };
            return true;
        }
        if (std.mem.eql(u8, name, "wait")) {
            for (sh.jobs.items) |job| {
                const status = try sh.waitAll(job.children);
                try sh.out.print("[{d}] done, status {d}\n", .{ job.number, status });
                sh.gpa.free(job.children);
            }
            sh.jobs.clearRetainingCapacity();
            sh.status = 0;
            return true;
        }
        if (std.mem.eql(u8, name, "exit")) {
            sh.done = true;
            return true;
        }
        return false;
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var buf: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &buf);
    const out = &stdout.interface;

    // Run in a directory of its own, so that the files the script makes do
    // not land wherever the program started.
    const dir = "/tmp/zig-guide-shell-demo";
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    try Io.Dir.cwd().createDirPath(io, dir);
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    try std.process.setCurrentPath(io, dir);

    var sh: Shell = .{ .io = io, .gpa = init.gpa, .out = out };
    defer sh.jobs.deinit(init.gpa);

    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();

    // The script. A real shell reads these lines from the terminal or a file.
    const script = [_][]const u8{
        "printf 'pear\\napple\\nfig\\napple\\npear\\n' > words.txt",
        "sort words.txt | uniq",
        "sort < words.txt | uniq > unique.txt",
        "echo kiwi >> unique.txt",
        "cat unique.txt",
        "grep -c p unique.txt",
        "grep -c mango unique.txt",
        "no-such-program --help",
        "cat missing.txt",
        "ls |",
        "yes | head -n 3",
        "sort -r words.txt > reversed.txt &",
        "wait",
        "head -n 2 reversed.txt",
        "echo hi > hi.txt | cat",
        "cat hi.txt",
        "mkdir sub",
        "cd sub",
        "cat ../hi.txt | tr a-z A-Z",
        "cd /no/such/dir",
        "cd ..",
        "exit",
        "echo this line never runs",
    };

    for (script) |line| {
        _ = arena_state.reset(.retain_capacity);
        try out.print("$ {s}\n", .{line});
        try sh.run(arena_state.allocator(), line);
        if (sh.done) break;
        if (sh.status != 0) try out.print("[status {d}]\n", .{sh.status});
    }
    try out.flush();
    // `exit` ends the shell with the status of the last command, the same as
    // `exit` with no argument in sh. `std.process.exit` ends the process at
    // once and runs no `defer`, so delete the directory first.
    if (sh.done) {
        Io.Dir.cwd().deleteTree(io, dir) catch {};
        std.process.exit(sh.status);
    }
}
```

*CI builds and runs this snippet natively, with the coreutils programs of the build machine. A WASI sandbox cannot start a process. (`18-terminal.shell`)*

The program runs a fixed script, one line at a time. It prints each line after a
`$`, then the output of the line. A line that does not end with status 0 gets a
`[status N]` line.

## What just happened

**`sort words.txt | uniq` made one pipe and started two processes.** The shell
started `sort` with its output set to `.pipe`. `std.process.spawn` made the
pipe, gave the write end to `sort`, and gave the read end to the shell as
`children[0].stdout`. The shell then started `uniq` with that read end as its
standard input. The two programs then talk directly. The shell does not copy a
byte.

**The shell closes its copy of each read end.** After `uniq` starts, two
processes have the read end open: `uniq` and the shell. The shell does not read
it, so it closes its copy.

`yes | head -n 3` shows why. `yes` prints `y` forever. After three lines, `head`
exits, and the pipe has no reader left. The next write from `yes` then gets the
signal SIGPIPE, which ends `yes`. If the shell kept its copy, the pipe would
still have a reader. `yes` would fill the pipe and wait for a read that never
comes, and the shell would wait for `yes` forever.

**The shell flushes its own output before each start.** The child gets a copy of
the shell's standard output, the same descriptor. The shell prints the `$` line
into a buffer. If the buffer is still full when the child writes, the child's
output comes out first, and the `$` line comes after it. Every program that
prints and then starts a child has this problem.

**`>` and `>>` are one flag apart.** `open` uses `O_TRUNC` for `>` and
`O_APPEND` for `>>`. With `O_APPEND`, the kernel moves to the end of the file
before each write, so `kiwi` went after the three lines that were there.

Every file and pipe that the shell opens also has `O_CLOEXEC`. Without it, every
later child would get a copy of each descriptor that the shell has open. `spawn`
puts the right descriptor on 0 or 1 in the child, and that copy loses the flag.
So the child gets the descriptors that it needs, and no others.

**The status came from the last command.** `grep -c mango` printed `0` and ended
with status 1, which means "no match". `cat missing.txt` ended with status 1
too. Its message went to standard error, so it is not in the output on this
page. Each tool chooses its own codes. The shell only passes them on.

The shell itself chooses two codes:

- 127 means "command not found". `spawn` returned `error.FileNotFound` for
  `no-such-program`, and no child exists.
- 128 + N means "killed by signal N". `yes` above ended by SIGPIPE, which is 13,
  so its own status is 141. The line still has status 0, because `head` was the
  last command.

A parse error got status 2, the code that most shells use for bad syntax.

**The `&` line returned at once.** The shell kept the children in a job, and
printed `[1] started`. Its standard input is `/dev/null`, so it cannot read from
the terminal. Later, `wait` waited for the job and printed its status. Until a
shell waits for a child, the child stays in the process table after it exits, as
a "zombie". The exit status is all that is left of it.

**`echo hi > hi.txt | cat` printed nothing.** The parser gave the output of
`echo` to the file. So `cat` has no command before it that writes to a pipe.
This shell gives it `/dev/null`, and it reads end of file at once. Bash makes
the pipe anyway and leaves it empty. The output is the same.

**`cd` and `exit` are builtins.** A builtin runs inside the shell, not in a
child. `cd` must. Each process has its own current directory, and a child that
changes its directory changes only its own. A `cd` program would change its
directory and exit, and the shell would stay where it was. The same is true of
`exit`: a child can only end itself.

`exit` ends the shell with the status of the last command, so the line after it
never runs. The shell deletes its work directory before it calls
`std.process.exit`, because that call ends the process at once. It runs no
`defer`.

## Check yourself

`start` takes the read end out of the child with `children[i].stdout = null`.
What goes wrong without that line?

`wait` cleans up a child, and the cleanup closes each pipe end that the child
struct still holds. Without the line, the shell has two owners for one
descriptor: `from_prev` and the child struct. The shell closes the descriptor
after it starts the next command, and then `wait` closes it again. By that time,
the number can belong to a new file, and the second close closes the wrong file.
The line makes one owner for each descriptor.

## If you know C

A C shell does the same steps with lower-level calls. For each command, it calls
`pipe`, then `fork`. In the child, it calls `dup2` to put the pipe ends and
files on descriptors 0 and 1, closes everything else, and calls `execvp`. In the
parent, it closes the ends that it gave away. `std.process.spawn` does all of
the child half in one call.

The C bug that matches this chapter is a forgotten `close` in the parent. Then
`yes | head` never ends, and so does `cat file | sort`: `sort` reads until end
of file, and end of file never comes while the shell holds a write end.

This shell has no job control. A real interactive shell puts each pipeline in
its own process group. It gives the terminal to the group in the foreground. It
also handles Ctrl-C and Ctrl-Z, so that they reach the job and not the shell.
The [signals chapter](https://www.ziglang.in/learn/os/signals/) covers the signals. [Implement From
Scratch](https://website-seven-murex-43.vercel.app/shell-c) builds a shell in C
with signal handling and process groups.

## Where this section ends

The section built a shell from its parts:

- Measure and copy text.
- Split a line into arguments.
- Loop until something stops the loop.
- Parse operators, quotes and redirections.
- Connect processes with pipes, and wait for them.

The [Unix toolbox](https://www.ziglang.in/learn/unix-tools/) builds the programs that a shell runs.
