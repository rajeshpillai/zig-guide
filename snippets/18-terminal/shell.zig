//! title: Run a Pipeline
//! native
//! Pipes between the commands, files for the redirections, and a wait for every child.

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
