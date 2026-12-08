//! title: Crashes and fsck
//! Save the image, mount it again, then stop between two writes and see what a checker finds.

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
