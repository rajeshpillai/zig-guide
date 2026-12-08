# ls

> A directory is a list of names. ls sorts the names, puts them in columns, and asks stat for the rest.

A directory is a file that holds a list of names. Next to each name, it keeps
two more things: the kind of entry, and an inode number. That is all. The size
of a file, its permissions and its times are not in the directory. They are in
the inode, and a program must ask for them with `stat`.

So `ls` does three jobs:

1. Read the names from the directory.
2. Ask `stat` for anything that the names do not say.
3. Put the result on the screen in a useful shape.

The first job is short. Most of the code is in the third job.

## The program

```zig
const std = @import("std");

const Io = std.Io;
const Allocator = std.mem.Allocator;

/// One line of a listing. `ls` reads the name from the directory and asks
/// `stat` for everything else.
const Entry = struct {
    name: []const u8,
    kind: Io.File.Kind,
    /// Null for a directory. The size of a directory depends on the
    /// filesystem (4096 on ext4, 0 in memory), so this program never shows it.
    size: ?u64,

    /// Byte order, the same as `LC_ALL=C ls`. So `README.md` comes before
    /// `build.zig`, because `R` is 82 and `b` is 98.
    fn lessThan(_: void, a: Entry, b: Entry) bool {
        return std.mem.order(u8, a.name, b.name) == .lt;
    }
};

/// Read every name in `dir`, ask `stat` for the size of each file, and sort.
/// The filesystem decides the order of the names, and two filesystems give
/// two orders. Sort before you print, and every system gives the same output.
fn readEntries(io: Io, arena: Allocator, dir: Io.Dir, all: bool) ![]Entry {
    var list: std.ArrayList(Entry) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        // The iterator never returns `.` or `..`. A name that starts with a
        // dot is "hidden" only because `ls` skips it here.
        if (!all and e.name[0] == '.') continue;
        const size: ?u64 = if (e.kind == .directory)
            null
        else
            (try dir.statFile(io, e.name, .{})).size;
        // `e.name` points into the iterator's buffer, and the next call to
        // `next` writes over it. Copy it.
        try list.append(arena, .{ .name = try arena.dupe(u8, e.name), .kind = e.kind, .size = size });
    }
    std.mem.sort(Entry, list.items, {}, Entry.lessThan);
    return list.items;
}

/// The short form: names in columns, filled down first and then across.
/// `width` is the width of the terminal.
fn printColumns(out: *Io.Writer, entries: []const Entry, width: usize) !void {
    if (entries.len == 0) return;
    var longest: usize = 0;
    for (entries) |e| longest = @max(longest, e.name.len);
    const col_width = longest + 2;
    const cols = @max(1, width / col_width);
    // Round up: 7 names in 3 columns need 3 rows, not 2.
    const rows = (entries.len + cols - 1) / cols;

    for (0..rows) |row| {
        var col: usize = 0;
        while (col < cols) : (col += 1) {
            // Down first: the next name in a row is `rows` names further on.
            const i = col * rows + row;
            if (i >= entries.len) break;
            const name = entries[i].name;
            try out.writeAll(name);
            // No spaces after the last name on a line.
            const last = col + 1 == cols or i + rows >= entries.len;
            if (!last) try out.splatByteAll(' ', col_width - name.len);
        }
        try out.writeByte('\n');
    }
}

/// The long form: one entry on each line, with its type and its size.
fn printLong(out: *Io.Writer, entries: []const Entry) !void {
    for (entries) |e| {
        const type_char: u8 = switch (e.kind) {
            .directory => 'd',
            .sym_link => 'l',
            .file => '-',
            else => '?',
        };
        try out.print("{c} ", .{type_char});
        if (e.size) |size| try out.print("{d:>5}", .{size}) else try out.print("{s:>5}", .{"-"});
        try out.print(" {s}\n", .{e.name});
    }
}

/// Turn the mode bits from `stat` into the ten characters of `ls -l`.
/// Character 0 is the type. Then come three groups of `rwx`: the owner, the
/// group, and everyone else.
fn modeString(mode: u32) [10]u8 {
    var s: [10]u8 = "----------".*;
    s[0] = switch (mode & 0o170000) {
        0o040000 => 'd', // directory
        0o120000 => 'l', // symbolic link
        0o020000 => 'c', // character device
        0o060000 => 'b', // block device
        0o010000 => 'p', // named pipe
        0o140000 => 's', // socket
        else => '-', // regular file
    };
    // Bit 8 is the owner's read bit. Each `rwx` group is three bits, so the
    // nine bits from 8 down to 0 map to characters 1 to 9 in order.
    const letters = "rwxrwxrwx";
    for (0..9) |i| {
        const bit = @as(u32, 1) << @intCast(8 - i);
        if (mode & bit != 0) s[1 + i] = letters[i];
    }
    // Three special bits share a place with an `x`. A lower-case letter means
    // that `x` is also set. An upper-case letter means that it is not.
    if (mode & 0o4000 != 0) s[3] = if (s[3] == 'x') 's' else 'S'; // set-user-ID
    if (mode & 0o2000 != 0) s[6] = if (s[6] == 'x') 's' else 'S'; // set-group-ID
    if (mode & 0o1000 != 0) s[9] = if (s[9] == 'x') 't' else 'T'; // sticky
    return s;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;

    var out_buf: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &out_buf);
    const out = &stdout.interface;
    defer out.flush() catch {};

    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A small project to list. The page runs in an empty directory, so the
    // program makes its own files.
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, "demo/src");
    try cwd.createDirPath(io, "demo/zig-out");
    const files = [_]struct { path: []const u8, data: []const u8 }{
        .{ .path = "demo/README.md", .data = "# demo\n" },
        .{ .path = "demo/build.zig", .data = "const std = @import(\"std\");\n" },
        .{ .path = "demo/build.zig.zon", .data = ".{ .name = .demo }\n" },
        .{ .path = "demo/notes.txt", .data = "" },
        .{ .path = "demo/.gitignore", .data = "zig-out/\n.zig-cache/\n" },
        .{ .path = "demo/src/main.zig", .data = "pub fn main() void {}\n" },
    };
    for (files) |f| try cwd.writeFile(io, .{ .sub_path = f.path, .data = f.data });
    defer cwd.deleteTree(io, "demo") catch {};

    var dir = try cwd.openDir(io, "demo", .{ .iterate = true });
    defer dir.close(io);

    const visible = try readEntries(io, arena, dir, false);
    const all = try readEntries(io, arena, dir, true);

    try out.writeAll("$ ls demo            (terminal 50 wide)\n");
    try printColumns(out, visible, 50);
    try out.writeAll("\n$ ls demo            (terminal 24 wide)\n");
    try printColumns(out, visible, 24);
    try out.writeAll("\n$ ls -a demo\n");
    try printColumns(out, all, 40);
    try out.writeAll("\n$ ls -l demo         (type, size, name)\n");
    try printLong(out, visible);

    // The browser has no permission bits, so the program types in these
    // modes. On Linux, `stat` gives them. In Zig they are in
    // `Stat.permissions`.
    try out.writeAll("\nmode bits -> ls -l\n");
    const modes = [_]struct { mode: u32, what: []const u8 }{
        .{ .mode = 0o100644, .what = "a text file" },
        .{ .mode = 0o100755, .what = "a program" },
        .{ .mode = 0o100600, .what = "a private key" },
        .{ .mode = 0o040755, .what = "a directory" },
        .{ .mode = 0o120777, .what = "a symbolic link" },
        .{ .mode = 0o104755, .what = "/usr/bin/passwd" },
        .{ .mode = 0o041777, .what = "/tmp" },
        .{ .mode = 0o104644, .what = "set-user-ID with no x" },
    };
    for (modes) |m| {
        const s = modeString(m.mode);
        try out.print("  0o{o:0>6}  {s}  {s}\n", .{ m.mode, &s, m.what });
    }
}
```

*Runnable: compiled to WebAssembly and executed by CI against Zig master. (`16-unix-tools.ls`)*

## What just happened

**The names came out in byte order, and `README.md` came first.** The
directory does not keep its names in order. Each filesystem picks its own
order, and two filesystems give two different orders for the same files. So
`ls` reads every name and sorts the names before it prints one.

This program sorts by byte, as in the [sort](https://www.ziglang.in/learn/unix-tools/sort/) chapter.
`R` is 82 and `b` is 98, so `README.md` comes before `build.zig`. `LC_ALL=C ls`
gives the same order. Plain `ls` uses the locale, and in an English locale it puts `build.zig`
first.

**The same six names took two shapes.** At 50 columns, they fit in three
columns of two rows. At 24 columns, only one name fits on a line. The program
fills the columns **down first**, then across. That is why `build.zig` is
under `README.md`, and not next to it.

The layout is arithmetic:

1. Find the longest name, and add 2 for the gap. That is the column width.
2. Divide the terminal width by the column width. That is the number of
   columns.
3. Divide the number of names by the number of columns, and round up. That is
   the number of rows.

The name in row `r` and column `c` is name number `c × rows + r`. Real `ls`
does one thing more: it makes each column only as wide as its own longest
name, so more columns fit.

**`.gitignore` showed only with `-a`.** The directory has no "hidden" flag.
A name that starts with a dot disappears only because `ls` skips it. The skip
is one line in `readEntries`. Every program that shows hidden files the same
way copies that rule.

The iterator in Zig never returns `.` and `..`. Real `ls -a` prints them,
because the C call that reads a directory returns them.

**The long form needed one more call for each file.** The sizes come from
`statFile`, not from the directory. For six files, that is six more requests
to the kernel. For a directory of 100,000 files, `ls -l` is much slower than
`ls`, and this is the reason.

**The two directories show `-` for their size.** A directory has a size, but
the filesystem decides it. On ext4 it is 4096 bytes. In the memory of this
page it is 0. The number says nothing about the files inside. Real `ls -l`
prints it anyway.

**Ten characters hold the type and nine permission bits.** The first
character is the type: `d` for a directory, `l` for a link, `-` for a file.
Then come three groups of `rwx`: the owner, the group, and everyone else. A
letter means that the bit is on. A `-` means that it is off.

The mode is one number, and each bit maps to one place. Bit 8 is the owner's
`r`, and bit 0 is the last `x`. `modeString` walks the nine bits in order and
writes a letter for each bit that is on.

**`s`, `t` and `S` share a place with `x`.** Three special bits have no place
of their own, so `ls` shows them where an `x` would be:

- Set-user-ID puts an `s` in the owner's `x`. `/usr/bin/passwd` has it. The
  program runs as its owner, root, so that it can change the password file.
- Sticky puts a `t` in the last `x`. `/tmp` has it. In that directory, you can
  delete only your own files.
- A capital letter means that the special bit is on but the `x` under it is
  off. `-rwSr--r--` is almost always a mistake, because set-user-ID does
  nothing on a file that nobody can run.

This page has no permission bits, so the program types in the numbers. On
Linux, `stat` gives them, and Zig puts them in `Stat.permissions`.

## Check yourself

The program copies each name with `arena.dupe` before it keeps it. What goes
wrong without the copy?

`e.name` points into a buffer that belongs to the iterator. The next call to
`next` reads more names into the same buffer. Without the copy, each name in
the list points at bytes that change. After the loop, the names show whatever
the last read left there. That can be the right length and the wrong text.

This is the [sort](https://www.ziglang.in/learn/unix-tools/sort/) problem again. The program keeps
the names after the buffer that held them moves on, so it must own them.

## If you know C

In C, the loop is `opendir`, `readdir` until it returns `NULL`, and then
`closedir`. Each `struct dirent` has `d_name`, `d_ino` and `d_type`. Those are
the three fields of `Entry` in Zig: `name`, `inode` and `kind`.

C has the same trap as the question above. `d_name` is in memory that the next
`readdir` can write over. A program that keeps the pointer and not a copy
works on a small directory and fails on a large one.

`d_type` has a trap of its own. Some filesystems do not fill it in, and set it
to `DT_UNKNOWN`. A C program that trusts `d_type` then treats every entry as an
unknown kind. The fix is a `stat` call when the type is unknown.

The permission string is a table lookup in most C versions. `S_ISDIR(mode)`
tests the type, and `mode & S_IRUSR` tests one bit. The code in this chapter
does the same, with the octal numbers written out.

[Implement From Scratch](https://website-seven-murex-43.vercel.app/ls-c)
builds `ls` in C, in seven chapters, from how a filesystem stores names to the
permission string.

## Where to go next

This is the last of the eight programs. Together, the programs use these
ideas:

- A fixed buffer with a streaming loop.
- A state machine.
- A search.
- An ownership decision.
- A delimiter.
- A conversion.
- A graph.
- A directory and its metadata.

[Groundwork](https://www.ziglang.in/learn/systems-from-scratch/) does the same for the language
itself, and it starts from what a byte is. For a larger project, see the
[ORM](https://www.ziglang.in/learn/orm/): one library, designed in the open, one decision per
chapter.
