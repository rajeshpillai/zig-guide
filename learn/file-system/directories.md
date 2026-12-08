# Directories and Paths

> A directory is a file of names and inode numbers. A path is a walk from the root, a hard link is a second name, and a file goes away with its last name.

The [inodes](https://www.ziglang.in/learn/file-system/blocks/) of the last chapter have numbers, not
names. A person wants names, and wants them in folders.

The answer needs no new structure. A **directory** is a file whose kind is
`dir`. Its bytes are a list of entries, and each entry is a name and an inode
number. Everything else in this chapter is that one idea, used over and over:

- To find a file, read a directory and look for its name.
- To make a file, allocate an inode and add an entry.
- To give a file a second name, add a second entry with the same number.

Each entry here is 32 bytes: the inode number, the length of the name, and up to
27 bytes of name. Inode 1 is always the root directory, `/`, so a path walk
knows where to start.

## The program

```zig
const std = @import("std");
const blocks = @import("blocks.zig");

const Fs = blocks.Fs;
const get = blocks.get;
const put = blocks.put;

/// One entry: the inode number (4 bytes), the length of the name (1 byte),
/// and the name. Inode 0 marks an empty slot.
pub const entry_size = 32;
pub const name_max = entry_size - 5;

/// The root directory is always inode 1, so a path walk knows where to
/// start.
pub const root: u32 = 1;

pub const Error = blocks.Error || error{ NotFound, NotDir, IsDir, Exists, NameTooLong, NotEmpty, BadPath };

/// A buffer for the content of one directory.
const DirBuf = [blocks.max_file_size]u8;

/// An empty file system with a root directory. The root's `..` is the root.
pub fn mkfs(disk: *blocks.Disk) Error!Fs {
    const fs = Fs.format(disk);
    const ino = try fs.allocInode(.dir);
    std.debug.assert(ino == root);
    var buf: [2 * entry_size]u8 = undefined;
    setEntry(buf[0..entry_size], ".", root);
    setEntry(buf[entry_size..], "..", root);
    try fs.writeFile(root, &buf);
    var n = fs.readInode(root);
    n.links = 2; // its own `.`, and its own `..`
    fs.writeInode(root, n);
    return fs;
}

fn setEntry(e: []u8, name: []const u8, ino: u32) void {
    @memset(e[0..entry_size], 0);
    put(u32, e, 0, ino);
    e[4] = @intCast(name.len);
    @memcpy(e[5..][0..name.len], name);
}

pub fn entryName(e: []const u8) []const u8 {
    return e[5..][0..e[4]];
}

/// Find `name` in the directory `dir`. Return its inode number.
pub fn lookup(fs: Fs, dir: u32, name: []const u8) Error!u32 {
    if (fs.readInode(dir).kind != .dir) return error.NotDir;
    var buf: DirBuf = undefined;
    const content = fs.readFile(dir, &buf);
    var i: usize = 0;
    while (i < content.len) : (i += entry_size) {
        const e = content[i..][0..entry_size];
        const ino = get(u32, e, 0);
        if (ino != 0 and std.mem.eql(u8, entryName(e), name)) return ino;
    }
    return error.NotFound;
}

/// Walk a path from the root, one name at a time. Each step reads one
/// directory. If `trail` is not null, print each step.
pub fn resolve(fs: Fs, path: []const u8, trail: ?*std.Io.Writer) Error!u32 {
    if (path.len == 0 or path[0] != '/') return error.BadPath;
    var ino = root;
    if (trail) |t| t.print("  / = {d}", .{ino}) catch {};
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |name| {
        ino = try lookup(fs, ino, name);
        if (trail) |t| t.print(", {s} = {d}", .{ name, ino }) catch {};
    }
    if (trail) |t| t.writeByte('\n') catch {};
    return ino;
}

/// Split "/a/b/c" into the inode of "/a/b" and the name "c".
fn parentOf(fs: Fs, path: []const u8) Error!struct { u32, []const u8 } {
    const cut = std.mem.findScalarLast(u8, path, '/') orelse return error.BadPath;
    const name = path[cut + 1 ..];
    if (name.len == 0) return error.BadPath;
    if (name.len > name_max) return error.NameTooLong;
    const dir = try resolve(fs, if (cut == 0) "/" else path[0..cut], null);
    if (fs.readInode(dir).kind != .dir) return error.NotDir;
    return .{ dir, name };
}

/// Add an entry. Use the first empty slot, or add a slot at the end.
fn addEntry(fs: Fs, dir: u32, name: []const u8, ino: u32) Error!void {
    var buf: DirBuf = undefined;
    const content = fs.readFile(dir, &buf);
    var i: usize = 0;
    while (i < content.len) : (i += entry_size) {
        if (get(u32, content[i..], 0) == 0) break;
    }
    if (i + entry_size > buf.len) return error.NoSpace;
    setEntry(buf[i..][0..entry_size], name, ino);
    try fs.writeFile(dir, buf[0..@max(content.len, i + entry_size)]);
}

/// Clear an entry. The slot stays, empty, for the next `addEntry`.
pub fn removeEntry(fs: Fs, dir: u32, name: []const u8) Error!void {
    var buf: DirBuf = undefined;
    const content = fs.readFile(dir, &buf);
    var i: usize = 0;
    while (i < content.len) : (i += entry_size) {
        const e = content[i..][0..entry_size];
        if (get(u32, e, 0) != 0 and std.mem.eql(u8, entryName(e), name)) {
            @memset(e, 0);
            return fs.writeFile(dir, content);
        }
    }
    return error.NotFound;
}

fn addLinks(fs: Fs, ino: u32, delta: i32) u16 {
    var n = fs.readInode(ino);
    n.links = @intCast(@as(i32, n.links) + delta);
    fs.writeInode(ino, n);
    return n.links;
}

/// Make a file or a directory. A new directory gets `.` and `..`, and its
/// `..` is one more link to the parent.
pub fn create(fs: Fs, path: []const u8, kind: blocks.Kind) Error!u32 {
    const dir, const name = try parentOf(fs, path);
    if (lookup(fs, dir, name)) |_| return error.Exists else |err| if (err != error.NotFound) return err;
    const ino = try fs.allocInode(kind);
    if (kind == .dir) {
        var buf: [2 * entry_size]u8 = undefined;
        setEntry(buf[0..entry_size], ".", ino);
        setEntry(buf[entry_size..], "..", dir);
        try fs.writeFile(ino, &buf);
        _ = addLinks(fs, ino, 1); // the new `.`
        _ = addLinks(fs, dir, 1); // the new `..`
    }
    try addEntry(fs, dir, name, ino);
    return ino;
}

/// A second name for a file. Both names are equal: neither is the original.
pub fn link(fs: Fs, existing: []const u8, new: []const u8) Error!void {
    const ino = try resolve(fs, existing, null);
    if (fs.readInode(ino).kind == .dir) return error.IsDir;
    const dir, const name = try parentOf(fs, new);
    if (lookup(fs, dir, name)) |_| return error.Exists else |err| if (err != error.NotFound) return err;
    try addEntry(fs, dir, name, ino);
    _ = addLinks(fs, ino, 1);
}

/// Remove a name. The file goes away only when its last name goes.
pub fn unlink(fs: Fs, path: []const u8) Error!void {
    const dir, const name = try parentOf(fs, path);
    const ino = try lookup(fs, dir, name);
    if (fs.readInode(ino).kind == .dir) return error.IsDir;
    try removeEntry(fs, dir, name);
    if (addLinks(fs, ino, -1) == 0) fs.freeInode(ino);
}

/// Remove an empty directory.
pub fn rmdir(fs: Fs, path: []const u8) Error!void {
    const dir, const name = try parentOf(fs, path);
    const ino = try lookup(fs, dir, name);
    if (fs.readInode(ino).kind != .dir) return error.NotDir;
    var buf: DirBuf = undefined;
    const content = fs.readFile(ino, &buf);
    var i: usize = 2 * entry_size; // after `.` and `..`
    while (i < content.len) : (i += entry_size) {
        if (get(u32, content[i..], 0) != 0) return error.NotEmpty;
    }
    try removeEntry(fs, dir, name);
    _ = addLinks(fs, dir, -1); // its `..` is gone
    fs.freeInode(ino);
}

/// Move a file to a new name. The inode and the data do not move: one
/// entry appears, and one entry goes.
pub fn rename(fs: Fs, old: []const u8, new: []const u8) Error!void {
    const ino = try resolve(fs, old, null);
    if (fs.readInode(ino).kind == .dir) return error.IsDir;
    try link(fs, old, new);
    try unlink(fs, old);
}

pub fn writePath(fs: Fs, path: []const u8, data: []const u8) Error!void {
    const ino = try resolve(fs, path, null);
    if (fs.readInode(ino).kind == .dir) return error.IsDir;
    try fs.writeFile(ino, data);
}

pub fn readPath(fs: Fs, path: []const u8, buf: []u8) Error![]u8 {
    const ino = try resolve(fs, path, null);
    if (fs.readInode(ino).kind == .dir) return error.IsDir;
    return fs.readFile(ino, buf);
}

/// Print a directory in the order of its entries. This order is the order
/// of the slots, which this code controls, so it is the same on every run.
pub fn list(fs: Fs, out: *std.Io.Writer, path: []const u8) !void {
    const dir = try resolve(fs, path, null);
    var buf: DirBuf = undefined;
    const content = fs.readFile(dir, &buf);
    try out.print("  {s}\n", .{path});
    var i: usize = 0;
    while (i < content.len) : (i += entry_size) {
        const e = content[i..][0..entry_size];
        const ino = get(u32, e, 0);
        if (ino == 0) continue;
        const n = fs.readInode(ino);
        try out.print("    {s:<16} inode {d:>2}  {t:<4}  {d} link(s)  {d:>3} bytes\n", .{ entryName(e), ino, n.kind, n.links, n.size });
    }
}

var the_disk: blocks.Disk = undefined;

pub fn main(init: std.process.Init) !void {
    var out_buf: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    const out = &stdout.interface;
    defer out.flush() catch {};
    var buf: [blocks.max_file_size]u8 = undefined;

    try out.writeAll("1. a new file system has one directory\n");
    const fs = try mkfs(&the_disk);
    try list(fs, out, "/");

    try out.writeAll("2. two directories and two files\n");
    _ = try create(fs, "/docs", .dir);
    _ = try create(fs, "/src", .dir);
    _ = try create(fs, "/docs/notes.txt", .file);
    try writePath(fs, "/docs/notes.txt", "Buy milk.\n");
    _ = try create(fs, "/src/main.zig", .file);
    try writePath(fs, "/src/main.zig", "pub fn main() void {}\n");
    try list(fs, out, "/");
    try list(fs, out, "/docs");

    try out.writeAll("3. open /docs/notes.txt\n");
    _ = try resolve(fs, "/docs/notes.txt", out);
    try out.print("  {s}", .{try readPath(fs, "/docs/notes.txt", &buf)});

    try out.writeAll("4. a second name for the same file\n");
    try link(fs, "/docs/notes.txt", "/src/todo.txt");
    try writePath(fs, "/src/todo.txt", "Buy milk and bread.\n");
    try list(fs, out, "/src");
    try out.print("  /docs/notes.txt now holds: {s}", .{try readPath(fs, "/docs/notes.txt", &buf)});

    try out.writeAll("5. remove one name, then the other\n");
    try unlink(fs, "/docs/notes.txt");
    try out.print("  after the first: {s}", .{try readPath(fs, "/src/todo.txt", &buf)});
    const ino = try resolve(fs, "/src/todo.txt", null);
    try unlink(fs, "/src/todo.txt");
    try out.print("  after the second: inode {d} is {t}\n", .{ ino, fs.readInode(ino).kind });

    try out.writeAll("6. rename /src/main.zig to /docs/main.zig\n");
    const before = try resolve(fs, "/src/main.zig", null);
    try rename(fs, "/src/main.zig", "/docs/main.zig");
    try out.print("  inode before {d}, after {d}\n", .{ before, try resolve(fs, "/docs/main.zig", null) });
    try list(fs, out, "/docs");

    try out.writeAll("7. mistakes\n");
    const tries = [_]struct { what: []const u8, result: Error!void }{
        .{ .what = "open /docs/main.zig/x", .result = if (resolve(fs, "/docs/main.zig/x", null)) |_| {} else |e| e },
        .{ .what = "open /nothing", .result = if (resolve(fs, "/nothing", null)) |_| {} else |e| e },
        .{ .what = "mkdir /src again", .result = if (create(fs, "/src", .dir)) |_| {} else |e| e },
        .{ .what = "rmdir /docs", .result = rmdir(fs, "/docs") },
        .{ .what = "link /docs to /d2", .result = link(fs, "/docs", "/d2") },
        .{ .what = "a 30-byte name", .result = if (create(fs, "/abcdefghijklmnopqrstuvwxyz1234", .file)) |_| {} else |e| e },
    };
    for (tries) |t| {
        if (t.result) |_| try out.print("  {s:<22} ok\n", .{t.what}) else |err| try out.print("  {s:<22} {t}\n", .{ t.what, err });
    }

    try out.writeAll("8. rmdir /src, which is empty now\n");
    try rmdir(fs, "/src");
    try list(fs, out, "/");
    try fs.map(out);
}
```

*Runnable: compiled to WebAssembly and executed by CI against Zig master. (`27-file-system.directories`)*

This program imports the code of the last chapter, `blocks.zig`, and builds on
top of it. It never touches a block directly.

## What just happened

**The empty root already had two entries.** `.` is the directory itself, and
`..` is its parent. The root has no parent, so its `..` points at itself. Each
entry counts as a link, so the root started with 2 links.

**Each new directory added a link to its parent.** After `mkdir /docs` and
`mkdir /src`, the root had 4 links: its own `.`, its own `..`, and the `..`
inside each new directory. The link count of a directory is always 2 plus its
number of subdirectories.

**Opening a file walked the path.** `/docs/notes.txt` became three steps: start
at inode 1, find `docs` in it and get 2, find `notes.txt` in that and get
4. Each step reads one directory. A deep path costs one read for each level.
That is the reason why Linux keeps a cache of recent lookups, the dentry cache,
in memory.

**Two names, one file.** `link` added the entry `todo.txt` in `/src` with inode
4. Now `/src/todo.txt` and `/docs/notes.txt` are the same file. A write through
one name shows through the other, because there is only one inode and one set of
blocks. Neither name is the original. The inode's link count became 2.

**The file outlived its first name.** `unlink /docs/notes.txt` removed one entry
and took the count to 1. The data was still there under the other name. The
second `unlink` took the count to 0, and only then did `freeInode` give back the
inode and its blocks. A real kernel waits one more step: it also keeps the file
while any process still has it open.

**Rename did not move the data.** `/src/main.zig` became `/docs/main.zig`, and
the inode number stayed 5. A rename adds one entry and removes one entry. The
file's blocks do not move. Inside one file system, a rename of a 1 GB file is as
fast as a rename of an empty one.

**`main.zig` took the slot that `notes.txt` left.** `removeEntry` empties a slot
but keeps it, and `addEntry` fills the first empty slot. So the order of names
in a directory depends on its history, not on the names. That is why the [ls
chapter](https://www.ziglang.in/learn/unix-tools/ls/) sorts names before it prints them.

**Each mistake has its own error:**

- `/docs/main.zig/x` asks for a name inside a file: `NotDir`.
- `rmdir /docs` must refuse while the directory holds anything but `.` and `..`:
  `NotEmpty`.
- `link` refuses a hard link to a directory: `IsDir`. A second name for a
  directory could make a loop, where a directory is inside itself. Then a
  program that walks the tree would never stop, and `..` would have two answers.
- A name longer than 27 bytes does not fit in an entry: `NameTooLong`.

## Check yourself

After `rmdir /src`, the root's link count is 3. No directory has an entry with
the name of the root. Where do the 3 links come from?

All three are entries that point at inode 1:

1. The `.` entry in the root.
2. The `..` entry in the root, because the root is its own parent.
3. The `..` entry in `/docs`.

`/src` had a fourth, and `rmdir` removed it with the directory.

## If you know C

`opendir` and `readdir` return the entries of a directory, one `struct dirent`
at a time, with `d_name` and `d_ino`. Under them, the kernel reads entries much
like the ones here.

The entries of ext2 have a variable length, with a `rec_len` field that says
where the next entry starts. That saves space for short names, and an empty slot
merges into the entry before it.

The system calls match the functions here: `link(2)`, `unlink(2)`, `mkdir(2)`,
`rmdir(2)` and `rename(2)`. There is no system call that deletes a file. There
is only `unlink`, which removes a name.

One difference matters. This `rename` is two steps, a link and an unlink. If the
machine stops between them, the file has two names. The real `rename(2)` is one
call, and it promises less than it seems. If the new name already exists, no
other process ever finds it absent. But the Linux manual says that both names
can point at the file for a moment.

The [next chapter](https://www.ziglang.in/learn/file-system/fsck/) shows what a stop in the middle of
two writes leaves behind.

[Implement From Scratch](https://website-seven-murex-43.vercel.app/filesystem-c)
covers directories, paths and rename in C.
