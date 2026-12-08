# Blocks and Inodes

> A disk is an array of numbered blocks. A file is an inode that lists some of them, and two bitmaps say which blocks and inodes are free.

A disk knows nothing about files. It stores blocks: an array of them, all the
same size, numbered from 0. You can read block 17, or write block 17. That is
the whole interface.

A file system turns that array into files. It must keep three things on the disk
itself, because the disk is the only thing that survives a reboot:

- Which blocks are free, and which are in use.
- For each file, which blocks hold its bytes, and in what order.
- Facts about the file: its size, its kind, how many names it has.

This section builds a small file system in the style of ext2, the classic Linux
file system. The [Working with Files](https://www.ziglang.in/learn/files/open-read-close/) section
uses the file system of your machine. This section builds one.

## The layout

The disk here has 64 blocks of 256 bytes: 16 KiB. Each block has one job:

| Block | Holds |
| --- | --- |
| 0 | The **superblock**: a magic number and the sizes of everything else. |
| 1 | The **block bitmap**: one bit for each block, 1 if the block is in use. |
| 2 | The **inode bitmap**: one bit for each inode. |
| 3 and 4 | The **inode table**: 16 inodes of 32 bytes. |
| 5 to 63 | Data: the bytes of the files. |

An **inode** is the record for one file. It holds the kind, the number of names,
the size in bytes, and the numbers of the blocks that hold the data. It does not
hold the name. The next chapter puts the names somewhere else.

## The program

```zig
const std = @import("std");

/// The whole disk: 64 blocks of 256 bytes, 16 KiB. Real disks use blocks
/// of 4 KiB. Small blocks keep the maps short enough to print.
pub const block_size = 256;
pub const block_count = 64;

/// The layout. Every number here is a block number.
pub const super_block = 0;
pub const block_bitmap = 1;
pub const inode_bitmap = 2;
pub const inode_table = 3;
pub const inode_table_blocks = 2;
pub const first_data = inode_table + inode_table_blocks;

pub const inode_size = 32;
pub const inodes_per_block = block_size / inode_size;
pub const inode_count = inodes_per_block * inode_table_blocks;

/// An inode lists its first 5 blocks itself. After that, one indirect
/// block holds the numbers of up to 64 more.
pub const direct_count = 5;
pub const pointers_per_block = block_size / 4;
pub const max_file_size = (direct_count + pointers_per_block) * block_size;

const magic: u32 = 0x5346_475A; // "ZGFS" when you read the bytes

pub const Block = [block_size]u8;
pub const Disk = [block_count]Block;

pub const Kind = enum(u16) { free = 0, file = 1, dir = 2 };

/// The inode in memory. On the disk it is 32 bytes, in the order of the
/// fields. Block number 0 is the superblock, so no file can use it, and 0
/// means "no block".
pub const Inode = struct {
    kind: Kind = .free,
    links: u16 = 0,
    size: u32 = 0,
    direct: [direct_count]u32 = @splat(0),
    indirect: u32 = 0,

    fn decode(b: *const [inode_size]u8) Inode {
        var n: Inode = .{
            .kind = @fromBackingInt(@intCast(get(u16, b, 0))),
            .links = get(u16, b, 2),
            .size = get(u32, b, 4),
            .indirect = get(u32, b, 28),
        };
        for (&n.direct, 0..) |*d, i| d.* = get(u32, b, 8 + 4 * i);
        return n;
    }

    fn encode(n: Inode, b: *[inode_size]u8) void {
        put(u16, b, 0, @backingInt(n.kind));
        put(u16, b, 2, n.links);
        put(u32, b, 4, n.size);
        for (n.direct, 0..) |d, i| put(u32, b, 8 + 4 * i, d);
        put(u32, b, 28, n.indirect);
    }

    fn blocksFor(size: usize) usize {
        const data = (size + block_size - 1) / block_size;
        return data + @intFromBool(data > direct_count);
    }
};

/// Every number on the disk is little-endian, whatever the CPU is. So an
/// image that one machine writes, another machine can read.
pub fn get(comptime T: type, bytes: []const u8, offset: usize) T {
    return std.mem.readInt(T, bytes[offset..][0..@sizeOf(T)], .little);
}

pub fn put(comptime T: type, bytes: []u8, offset: usize, value: T) void {
    std.mem.writeInt(T, bytes[offset..][0..@sizeOf(T)], value, .little);
}

pub const Error = error{ NoSpace, NoInodes, FileTooBig, BadImage };

/// The file system holds a pointer to the disk and nothing else. All of its
/// state is in the blocks, so the blocks are the whole file system.
pub const Fs = struct {
    disk: *Disk,

    /// Write an empty file system: a superblock, two bitmaps with only the
    /// metadata marked, and an empty inode table.
    pub fn format(disk: *Disk) Fs {
        for (disk) |*b| @memset(b, 0);
        const fs: Fs = .{ .disk = disk };
        const s = &disk[super_block];
        put(u32, s, 0, magic);
        put(u32, s, 4, block_size);
        put(u32, s, 8, block_count);
        put(u32, s, 12, inode_count);
        put(u32, s, 16, first_data);
        for (0..first_data) |n| setBit(&disk[block_bitmap], n, true);
        // Inode 0 is never used. A directory entry with inode 0 is empty.
        setBit(&disk[inode_bitmap], 0, true);
        return fs;
    }

    /// Use a disk that already holds a file system. Check the superblock
    /// first: an image is input, and input can be anything.
    pub fn mount(disk: *Disk) Error!Fs {
        const s = &disk[super_block];
        if (get(u32, s, 0) != magic or get(u32, s, 4) != block_size or
            get(u32, s, 8) != block_count or get(u32, s, 12) != inode_count)
            return error.BadImage;
        return .{ .disk = disk };
    }

    pub fn block(fs: Fs, n: u32) *Block {
        return &fs.disk[n];
    }

    pub fn readInode(fs: Fs, ino: u32) Inode {
        const b = fs.block(inode_table + ino / inodes_per_block);
        return .decode(b[(ino % inodes_per_block) * inode_size ..][0..inode_size]);
    }

    pub fn writeInode(fs: Fs, ino: u32, n: Inode) void {
        const b = fs.block(inode_table + ino / inodes_per_block);
        n.encode(b[(ino % inodes_per_block) * inode_size ..][0..inode_size]);
    }

    /// The first free block, marked as used and filled with zeros.
    pub fn allocBlock(fs: Fs) Error!u32 {
        const n = findClear(fs.block(block_bitmap), first_data, block_count) orelse
            return error.NoSpace;
        setBit(fs.block(block_bitmap), n, true);
        @memset(fs.block(n), 0);
        return n;
    }

    pub fn freeBlock(fs: Fs, n: u32) void {
        setBit(fs.block(block_bitmap), n, false);
    }

    pub fn allocInode(fs: Fs, kind: Kind) Error!u32 {
        const ino = findClear(fs.block(inode_bitmap), 1, inode_count) orelse
            return error.NoInodes;
        setBit(fs.block(inode_bitmap), ino, true);
        fs.writeInode(ino, .{ .kind = kind, .links = 1 });
        return ino;
    }

    /// Give back the inode and every block that it uses.
    pub fn freeInode(fs: Fs, ino: u32) void {
        fs.truncate(ino);
        fs.writeInode(ino, .{});
        setBit(fs.block(inode_bitmap), ino, false);
    }

    pub fn freeBlocks(fs: Fs) usize {
        var n: usize = 0;
        for (first_data..block_count) |i| n += @intFromBool(!getBit(fs.block(block_bitmap), i));
        return n;
    }

    /// The disk block that holds byte `index * block_size` of the file.
    /// 0 means a block that the file does not have.
    pub fn blockOf(fs: Fs, n: Inode, index: usize) u32 {
        if (index < direct_count) return n.direct[index];
        if (n.indirect == 0) return 0;
        return get(u32, fs.block(n.indirect), 4 * (index - direct_count));
    }

    /// Replace the content of a file. Check the space first, so that a
    /// write that cannot finish changes nothing.
    pub fn writeFile(fs: Fs, ino: u32, data: []const u8) Error!void {
        if (data.len > max_file_size) return error.FileTooBig;
        var n = fs.readInode(ino);
        if (Inode.blocksFor(data.len) > fs.freeBlocks() + Inode.blocksFor(n.size))
            return error.NoSpace;
        fs.truncate(ino);
        n = fs.readInode(ino);

        var i: usize = 0;
        while (i * block_size < data.len) : (i += 1) {
            // The indirect block comes first, the first time the file needs it.
            if (i >= direct_count and n.indirect == 0) n.indirect = try fs.allocBlock();
            const b = try fs.allocBlock();
            const chunk = data[i * block_size .. @min(data.len, (i + 1) * block_size)];
            @memcpy(fs.block(b)[0..chunk.len], chunk);
            if (i < direct_count) {
                n.direct[i] = b;
            } else {
                put(u32, fs.block(n.indirect), 4 * (i - direct_count), b);
            }
        }
        n.size = @intCast(data.len);
        fs.writeInode(ino, n);
    }

    /// Read the whole file into `buf`.
    pub fn readFile(fs: Fs, ino: u32, buf: []u8) []u8 {
        const n = fs.readInode(ino);
        var i: usize = 0;
        while (i * block_size < n.size) : (i += 1) {
            const len = @min(block_size, n.size - i * block_size);
            @memcpy(buf[i * block_size ..][0..len], fs.block(fs.blockOf(n, i))[0..len]);
        }
        return buf[0..n.size];
    }

    /// Free every block of the file, and make its size 0.
    pub fn truncate(fs: Fs, ino: u32) void {
        var n = fs.readInode(ino);
        var i: usize = 0;
        while (i * block_size < n.size) : (i += 1) fs.freeBlock(fs.blockOf(n, i));
        if (n.indirect != 0) fs.freeBlock(n.indirect);
        n.direct = @splat(0);
        n.indirect = 0;
        n.size = 0;
        fs.writeInode(ino, n);
    }

    /// One character for each block: `S` superblock, `b` and `i` the two
    /// bitmaps, `t` the inode table, `.` free. A data block shows the
    /// number of its inode in hex, and an indirect block shows `*`.
    pub fn map(fs: Fs, out: *std.Io.Writer) !void {
        var m: [block_count]u8 = @splat('.');
        @memcpy(m[0..first_data], "Sbitt");
        for (1..inode_count) |i| {
            const ino: u32 = @intCast(i);
            const n = fs.readInode(ino);
            if (n.kind == .free) continue;
            var k: usize = 0;
            while (k * block_size < n.size) : (k += 1) m[fs.blockOf(n, k)] = "0123456789abcdef"[ino];
            if (n.indirect != 0) m[n.indirect] = '*';
        }
        try out.print("  {s}\n", .{&m});
    }

    pub fn showInode(fs: Fs, out: *std.Io.Writer, ino: u32) !void {
        const n = fs.readInode(ino);
        try out.print("  inode {d}: {t}, {d} bytes, {d} link(s), direct", .{ ino, n.kind, n.size, n.links });
        for (n.direct) |d| try out.print(" {d}", .{d});
        try out.print(", indirect {d}", .{n.indirect});
        if (n.indirect != 0) {
            try out.writeAll(" ->");
            var k: usize = direct_count;
            while (k * block_size < n.size) : (k += 1) try out.print(" {d}", .{fs.blockOf(n, k)});
        }
        try out.writeByte('\n');
    }
};

fn getBit(b: *const Block, i: usize) bool {
    return b[i / 8] & (@as(u8, 1) << @intCast(i % 8)) != 0;
}

fn setBit(b: *Block, i: usize, on: bool) void {
    const mask = @as(u8, 1) << @intCast(i % 8);
    if (on) b[i / 8] |= mask else b[i / 8] &= ~mask;
}

fn findClear(b: *const Block, from: usize, to: usize) ?u32 {
    for (from..to) |i| if (!getBit(b, i)) return @intCast(i);
    return null;
}

/// Content that is easy to check: byte i of file `seed` is a fixed function
/// of i and the seed.
pub fn pattern(buf: []u8, seed: u8) []u8 {
    for (buf, 0..) |*c, i| c.* = @truncate(i *% 7 +% seed);
    return buf;
}

var the_disk: Disk = undefined;

pub fn main(init: std.process.Init) !void {
    var out_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    const out = &stdout.interface;
    defer out.flush() catch {};

    var data: [max_file_size + 1000]u8 = undefined;
    var back: [max_file_size]u8 = undefined;

    try out.print("1. format: {d} blocks of {d} bytes, {d} inodes\n", .{ block_count, block_size, inode_count });
    const fs = Fs.format(&the_disk);
    try fs.map(out);
    try out.print("  free blocks {d}, largest file {d} bytes\n", .{ fs.freeBlocks(), max_file_size });

    try out.writeAll("2. a file of 300 bytes\n");
    const one = try fs.allocInode(.file);
    try fs.writeFile(one, pattern(data[0..300], 1));
    try fs.map(out);
    try fs.showInode(out, one);

    try out.writeAll("3. a file of 2000 bytes: 8 data blocks and 1 indirect block\n");
    const two = try fs.allocInode(.file);
    try fs.writeFile(two, pattern(data[0..2000], 2));
    try fs.map(out);
    try fs.showInode(out, two);
    const got = fs.readFile(two, &back);
    try out.print("  read back {d} bytes, same: {}\n", .{ got.len, std.mem.eql(u8, got, pattern(data[0..2000], 2)) });

    try out.writeAll("4. delete file 1, then write 700 bytes to a new file\n");
    fs.freeInode(one);
    const three = try fs.allocInode(.file);
    try fs.writeFile(three, pattern(data[0..700], 3));
    try fs.map(out);
    try fs.showInode(out, three);

    try out.writeAll("5. writes that cannot fit\n");
    const four = try fs.allocInode(.file);
    if (fs.writeFile(four, pattern(data[0 .. max_file_size + 1], 4))) |_| {} else |err| try out.print("  {d} bytes: {t}\n", .{ max_file_size + 1, err });
    if (fs.writeFile(four, pattern(data[0..max_file_size], 4))) |_| {} else |err| try out.print("  {d} bytes: {t}, {d} blocks are free\n", .{ max_file_size, err, fs.freeBlocks() });
    try fs.showInode(out, four);
}
```

*Runnable: compiled to WebAssembly and executed by CI against Zig master. (`27-file-system.blocks`)*

Each map line shows one character for each block. `S`, `b`, `i` and `t` are the
superblock, the two bitmaps and the inode table. `.` is a free block. A data
block shows the number of the inode that owns it, and `*` is an indirect block.

## What just happened

**A file of 300 bytes used 2 blocks.** One block holds 256 bytes, so 300 bytes
need two. The second block holds 44 bytes of the file and 212 bytes of nothing.
The space after the end of a file, up to the end of its last block, is lost.
That is why `du` can report more than `ls -l`: `ls -l` prints the size, and `du`
counts the blocks.

**The inode listed its blocks by number.** `direct 5 6 0 0 0` means: bytes 0 to
255 are in block 5, and bytes 256 to 299 are in block 6. Block 0 is the
superblock, and no file can ever own it. So 0 can mean "no block".

**The file of 2000 bytes needed an indirect block.** An inode has room for 5
block numbers. 2000 bytes need 8 blocks. So the inode points at one more block,
12, that holds nothing but block numbers: 13, 14 and 15. A block of 256 bytes
holds 64 numbers of 4 bytes. With 5 direct blocks and 64 indirect ones, the
largest file is 69 × 256 = 17,664 bytes.

ext2 uses the same idea with more levels. Its inode has 12 direct numbers, then
one indirect block, one *double* indirect block (a block of indirect blocks),
and one triple indirect block. With 4 KiB blocks, that reaches 2 TiB. A small
file still costs no extra reads, because its blocks are all direct.

**The read used the inode only.** `readFile` asks `blockOf` for block 0 of the
file, then block 1, and so on. For blocks 0 to 4, the answer is in the inode.
For block 5 and later, it reads the indirect block first. The data came back the
same as it went in.

**The new file got inode 1 again, and blocks that are not together.** The delete
of file 1 cleared its bits in both bitmaps. The next file took the first free
inode, 1, and the first free blocks: 5 and 6, then 16. Its bytes are now on both
sides of file 2. On a hard disk, the read head must move between them. This is
fragmentation of a file, and real file systems try to place the blocks of one
file close together.

**The writes that could not fit changed nothing.** 17,665 bytes is one byte more
than the largest file. 17,664 bytes would fit in an inode, but they need 70
blocks with the indirect block, and only 47 were free. `writeFile` counts the
blocks *before* it frees or allocates anything. Without that check, it would
free the old content, fail halfway, and leave a file that is neither the old
content nor the new.

**Every number is little-endian, on purpose.** `put` and `get` write each field
with a fixed byte order, whatever the CPU uses. So a disk that one machine
writes, another machine can read. The [binary files
chapter](https://www.ziglang.in/learn/files/binary-files/) explains this choice for any file format.

## Check yourself

How many blocks does a file of 1,281 bytes use?

1,280 bytes fill the 5 direct blocks exactly. Byte 1,281 needs a sixth data
block, and the sixth block needs the indirect block. So the file uses 7 blocks
of 256 bytes, 1,792 bytes of disk, and one extra byte cost two blocks.

## If you know C

ext2's inode is `struct ext2_inode` in the Linux source. It has the same parts
as `Inode` here: `i_mode`, `i_links_count`, `i_size`, and an array `i_block[15]`
of 12 direct and 3 indirect block numbers. It is 128 bytes on the disk, with
times, an owner and permission bits too.

A C program often writes such a struct with one
`fwrite(&inode, sizeof inode, 1, f)`. That writes the bytes in the CPU's order,
and with any padding the compiler added. It works until the image moves to a
machine with another byte order or another compiler. The kernel reads every
field with a function such as `le32_to_cpu`, the same job as `get` here.

`stat` returns the inode fields to a program. The [ls
chapter](https://www.ziglang.in/learn/unix-tools/ls/) calls it to get the size, and `st_blocks` is the
number that `du` uses.

[Implement From Scratch](https://website-seven-murex-43.vercel.app/filesystem-c)
builds a file system in C over an image file, from the disk layout to a
consistency check.

Next: [directories and paths](https://www.ziglang.in/learn/file-system/directories/).
