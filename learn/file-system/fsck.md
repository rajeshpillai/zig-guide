# Crashes and fsck

> Save the disk to an image file and mount it again. Then stop between two writes, see which crashes lose space and which lose data, and repair what a checker can.

Every operation in the last two chapters wrote more than one block. A new file
block changes the block bitmap *and* the inode. A new name changes the directory
*and* the link count. The disk writes one block at a time. If the power fails
between two of those writes, the disk keeps the first and loses the second.

The file system then holds two facts that disagree. This chapter makes such a
disk on purpose and checks it with a small **fsck**, a file system checker. A
checker reads everything, finds what the disk *should* say, and compares the
result with what the bitmaps and counts *do* say.

## The program

```zig
const std = @import("std");
const blocks = @import("blocks.zig");
const dirs = @import("directories.zig");

const Fs = blocks.Fs;
const get = blocks.get;

/// Check the whole file system. Count the names that point at each inode,
/// and find the inode that owns each block. Then compare the result with
/// the bitmaps and the link counts. With `repair`, make the bitmaps and the
/// counts agree with the result. Return the number of problems.
pub fn fsck(fs: Fs, out: *std.Io.Writer, repair: bool) !usize {
    var problems: usize = 0;
    var names: [blocks.inode_count]u16 = @splat(0);
    var owner: [blocks.block_count]u32 = @splat(0);

    // 1. Walk every directory from the root, and count the names.
    var stack: [blocks.inode_count]u32 = undefined;
    var top: usize = 1;
    stack[0] = dirs.root;
    var buf: [blocks.max_file_size]u8 = undefined;
    while (top > 0) {
        top -= 1;
        const dir = stack[top];
        const content = fs.readFile(dir, &buf);
        var i: usize = 0;
        while (i < content.len) : (i += dirs.entry_size) {
            const e = content[i..][0..dirs.entry_size];
            const ino = get(u32, e, 0);
            if (ino == 0) continue;
            names[ino] += 1;
            const name = dirs.entryName(e);
            const is_dot = std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..");
            if (!is_dot and fs.readInode(ino).kind == .dir) {
                stack[top] = ino;
                top += 1;
            }
        }
    }

    // 2. Every inode: is it in use, does it have a name, is its count right?
    for (1..blocks.inode_count) |i| {
        const ino: u32 = @intCast(i);
        var n = fs.readInode(ino);
        if (n.kind == .free) continue;
        if (names[ino] == 0) {
            problems += 1;
            try out.print("  inode {d}: in use, but no directory names it\n", .{ino});
            // A real fsck puts the file in /lost+found. This one frees it,
            // with its blocks, so it must not claim them below.
            if (repair) {
                fs.freeInode(ino);
                continue;
            }
        } else if (n.links != names[ino]) {
            problems += 1;
            try out.print("  inode {d}: link count {d}, but {d} names\n", .{ ino, n.links, names[ino] });
            if (repair) {
                n.links = names[ino];
                fs.writeInode(ino, n);
            }
        }
        // Note the owner of each block. Two owners is the worst case.
        var k: usize = 0;
        while (k * blocks.block_size < n.size) : (k += 1) {
            problems += try claim(&owner, out, fs.blockOf(n, k), ino);
        }
        if (n.indirect != 0) problems += try claim(&owner, out, n.indirect, ino);
    }

    // 3. The bitmap must say "used" for exactly the owned blocks.
    const bitmap = fs.block(blocks.block_bitmap);
    for (blocks.first_data..blocks.block_count) |b| {
        const marked = bitmap[b / 8] & (@as(u8, 1) << @intCast(b % 8)) != 0;
        if (marked and owner[b] == 0) {
            problems += 1;
            try out.print("  block {d}: marked used, but no inode uses it\n", .{b});
            if (repair) fs.freeBlock(@intCast(b));
        } else if (!marked and owner[b] != 0) {
            problems += 1;
            try out.print("  block {d}: inode {d} uses it, but it is marked free\n", .{ b, owner[b] });
            if (repair) bitmap[b / 8] |= @as(u8, 1) << @intCast(b % 8);
        }
    }
    if (problems == 0) try out.writeAll("  clean\n");
    return problems;
}

fn claim(owner: *[blocks.block_count]u32, out: *std.Io.Writer, b: u32, ino: u32) !usize {
    if (owner[b] != 0) {
        // No repair is possible: the checker cannot know which file the
        // bytes belong to. They belong to the file that wrote last.
        try out.print("  block {d}: inodes {d} and {d} both use it (no repair)\n", .{ b, owner[b], ino });
        return 1;
    }
    owner[b] = ino;
    return 0;
}

var the_disk: blocks.Disk = undefined;
var copy: blocks.Disk = undefined;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var out_buf: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &out_buf);
    const out = &stdout.interface;
    defer out.flush() catch {};
    var buf: [blocks.max_file_size]u8 = undefined;

    try out.writeAll("1. a small tree, then fsck\n");
    const fs = try dirs.mkfs(&the_disk);
    _ = try dirs.create(fs, "/docs", .dir);
    _ = try dirs.create(fs, "/docs/notes.txt", .file);
    try dirs.writePath(fs, "/docs/notes.txt", "Buy milk.\n");
    _ = try dirs.create(fs, "/docs/plan.txt", .file);
    try dirs.writePath(fs, "/docs/plan.txt", "Write the fsck chapter.\n");
    try fs.map(out);
    _ = try fsck(fs, out, false);

    try out.writeAll("2. save the disk to a file, and mount the file\n");
    const cwd = std.Io.Dir.cwd();
    try cwd.writeFile(io, .{ .sub_path = "disk.img", .data = std.mem.asBytes(&the_disk) });
    defer cwd.deleteFile(io, "disk.img") catch {};
    const bytes = try cwd.readFile(io, "disk.img", std.mem.asBytes(&copy));
    try out.print("  disk.img: {d} bytes\n", .{bytes.len});
    const mounted = try Fs.mount(&copy);
    try out.print("  /docs/plan.txt: {s}", .{try dirs.readPath(mounted, "/docs/plan.txt", &buf)});
    copy[blocks.super_block][0] ^= 0xFF;
    if (Fs.mount(&copy)) |_| {} else |err| try out.print("  one bad byte in the superblock: {t}\n", .{err});

    try out.writeAll("3. crash: the bitmap is on the disk, the inode is not\n");
    // A file grows by one block. The program marks the block in the
    // bitmap, then stops before it writes the inode.
    const lost = try fs.allocBlock();
    try out.print("  block {d} is marked used\n", .{lost});
    _ = try fsck(fs, out, true);
    try out.writeAll("  repaired: the only loss was one free block\n");

    try out.writeAll("4. crash: the inode is on the disk, the bitmap is not\n");
    try dirs.writePath(fs, "/docs/notes.txt", "Buy milk and eggs. Then call home.\n");
    const notes = try dirs.resolve(fs, "/docs/notes.txt", null);
    const its_block = fs.readInode(notes).direct[0];
    fs.freeBlock(its_block); // the bitmap write never reached the disk
    try out.print("  inode {d} uses block {d}, and the bitmap says it is free\n", .{ notes, its_block });
    try out.writeAll("  the program does not know, and writes a new file\n");
    _ = try dirs.create(fs, "/docs/new.txt", .file);
    try dirs.writePath(fs, "/docs/new.txt", "SECRET\n");
    const got = try dirs.readPath(fs, "/docs/notes.txt", &buf);
    const text = std.mem.sliceTo(got, 0);
    try out.print("  /docs/notes.txt, {d} bytes: {s}, then {d} zero bytes\n", .{ got.len, std.mem.trimEnd(u8, text, "\n"), got.len - text.len });
    _ = try fsck(fs, out, false);

    try out.writeAll("5. crash: the name is gone, the link count is not\n");
    try dirs.removeEntry(fs, try dirs.resolve(fs, "/docs", null), "plan.txt");
    _ = try fsck(fs, out, false);

    try out.writeAll("   crash: a new name is there, the link count is not\n");
    try dirs.link(fs, "/docs/notes.txt", "/notes.txt");
    var n = fs.readInode(notes);
    n.links -= 1; // the count went up in memory, and never reached the disk
    fs.writeInode(notes, n);
    _ = try fsck(fs, out, false);

    try out.writeAll("6. repair, then check again\n");
    _ = try fsck(fs, out, true);
    try out.writeAll("  again:\n");
    _ = try fsck(fs, out, false);
    try fs.map(out);
}
```

*Runnable: compiled to WebAssembly and executed by CI against Zig master. (`27-file-system.fsck`)*

This program imports both earlier chapters. Each step stops one operation
halfway, in the way that a power failure would.

## What just happened

**The image file is the file system.** Step 2 wrote the 64 blocks to `disk.img`,
16,384 bytes. Then it read the file into a second disk, mounted it, and read
`/docs/plan.txt` through it. The program needed nothing else, because every
piece of state is in the blocks. This also works in this page: the browser gives
the program a directory in memory, and `disk.img` lives there until the program
deletes it.

**`mount` checks before it trusts.** One changed byte in the superblock, and
`mount` refused the image with `BadImage`. An image file is input, and input can
be any bytes at all. A real kernel checks much more, because someone can build a
file system image on a USB stick to attack the kernel that mounts it.

**The crash in step 3 lost one free block, and nothing else.** The bitmap said
block 9 was in use, but no inode pointed at it. No file lost a byte. The disk
only had one block less to give out. The checker saw a used block with no owner,
and freed it.

**The crash in step 4 lost data, and no checker can get it back.** Here the
inode reached the disk and the bitmap did not. So `/docs/notes.txt` pointed at
block 7, and the bitmap said block 7 was free. Nothing was wrong *yet*.

Then the program made a new file. `allocBlock` found block 7 free and gave it
out. The new file's bytes went into the block of the note.

The note still said it was 35 bytes long. Its block now held `SECRET`, a new
line, and 28 zero bytes. The checker found two inodes that own one block. It
cannot know which file the bytes belong to. They belong to the file that wrote
last, and the other file is damaged. A real checker gives each file its own copy
of the block, and that saves nothing.

**The two crashes differ in one thing: the order of the writes.** In step 3, the
bitmap was first. In step 4, the inode was first. So the rule is: **never write
a pointer to something before that thing is marked in use.** Then a crash can
only leave something marked in use with nothing that points at it. That costs
space and never data.

The same rule gives an order for every operation:

1. To add a block to a file: the bitmap, then the inode.
2. To make a file: the inode, then the directory entry.
3. To delete a file: the directory entry first, then the inode, then the bitmap.
   This is the reverse order.

**The first crash in step 5 left an inode with no name.** `plan.txt` lost its
entry, and its inode kept a link count of 1. Nobody can open it again. This is
step 3 again at a higher level: something in use with nothing that points at it.
The checker frees it. A real fsck moves such a file into `/lost+found`, so a
person can look at it.

**The second crash in step 5 set a trap.** `/notes.txt` became a second name for
inode 3, but the count stayed 1. Nothing looks wrong yet. Then suppose that
someone deletes one of the two names. The count drops to 0, and the file system
frees the inode and its blocks. The other name now points at a free inode, and
the next file to take that inode appears under the old name.

The checker counted 2 names and set the count to 2.

**After the repair, one problem stayed.** The second check found only the shared
block 7. The checker fixed every disagreement about space. It could not fix lost
data.

**A full check reads the whole disk.** fsck read every inode and every
directory. On a disk of a few terabytes, that took minutes or hours, and the
machine waited for it after every crash. ext2 needed this. Its successor, ext3,
added a **journal**: the file system writes each operation to a log before it
changes the blocks. That is the idea of the [write-ahead
log](https://www.ziglang.in/learn/storage/kvstore/) in the storage section. After a crash, the system
reads only the end of the log, and the check takes seconds.

## Check yourself

`link` in the directories chapter adds the entry, then adds 1 to the count. In
which order should it do the two writes, so that a crash between them is
harmless?

The count first, then the entry. A crash between them then leaves a count of 2
with only 1 name. The file stays alive with one name. The only cost is that the
file system can never free it: the first crash of step 5 again. The order in the
code is the dangerous one. A crash leaves 2 names with a count of 1, which is
the second crash of step 5.

## If you know C

`e2fsck` checks ext2, ext3 and ext4 in five passes. Pass 1 reads every inode and
notes its blocks, the same as the second loop here. Pass 2 reads every
directory, as the first loop does. The later passes check that every directory
is reachable, compare the link counts, and compare the bitmaps. When it finds a
block with two owners, it gives each owner its own copy.

The BSD file systems found another way to avoid a slow check. **Soft updates**
keep the writes in the safe order of this chapter, so that a crash can only leak
space. The leaks are then freed in the background, while the system runs.

A C program can ask for an order too. `fsync(fd)` returns only after the file's
data is on the disk. An editor must not lose a file. So it writes the new
content to a temporary file, calls `fsync`, and then calls `rename` to put it in
place of the old file.

[Implement From Scratch](https://website-seven-murex-43.vercel.app/filesystem-c)
ends its file system guide with a consistency checker in C.

## Where this section ends

The three chapters built a file system from an array of blocks:

- Bitmaps say what is free, and inodes say which blocks make each file.
- Directories are files of names, and a path is a walk through them.
- The order of the writes decides whether a crash loses space or data.

The [storage section](https://www.ziglang.in/learn/storage/) builds the same ideas one level up. A
database keeps its records in a file, and it needs its own log for the same
reason.
