# An Index Over the Log

> A second structure, made from the first, that you must now keep in agreement with the first.

In the append-only store, a read of one key reads the whole file. It has to. The
newest record for a key can be the last record in the file. If the read stops
early, it can return an old value.

An index fixes that. People often say that an index "makes lookups fast". That
is true, but it hides what an index is.

An index is a **second data structure**. The program builds it from the first
one, and it holds no data of its own. It maps each key to the *place* where its
record is. The rest of this chapter follows from those two facts.

## The program

```zig
const std = @import("std");
const store = @import("flatdb.zig");

/// Maps a key to the byte offset of the newest record for that key. An index
/// does not copy the data. It only says where the data is.
pub const Index = struct {
    keys: [64][]const u8 = undefined,
    offsets: [64]usize = undefined,
    count: usize = 0,

    fn put(ix: *Index, key: []const u8, offset: usize) !void {
        for (ix.keys[0..ix.count], 0..) |existing, i| {
            if (std.mem.eql(u8, existing, key)) {
                ix.offsets[i] = offset;
                return;
            }
        }
        if (ix.count == ix.keys.len) return error.IndexFull;
        ix.keys[ix.count] = key;
        ix.offsets[ix.count] = offset;
        ix.count += 1;
    }

    pub fn get(ix: Index, key: []const u8) ?usize {
        for (ix.keys[0..ix.count], 0..) |existing, i| {
            if (std.mem.eql(u8, existing, key)) return ix.offsets[i];
        }
        return null;
    }
};

/// Build the index again from the log. The log holds the real data, and the
/// program can always make the index again from it. So you can delete an
/// index to save space, and a broken index loses no data.
pub fn build(log: []const u8) !Index {
    var ix: Index = .{};
    var offset: usize = 0;

    while (offset < log.len) {
        const end = std.mem.findScalarPos(u8, log, offset, '\n') orelse break;
        const line = log[offset..end];

        var fields = std.mem.splitScalar(u8, line, '|');
        const op = fields.next() orelse break;
        const key = fields.next() orelse break;

        // The index contains tombstones, the same as other records. If the
        // index skipped them, it would point to an older, live record. A read
        // would then still find a deleted key.
        _ = op;
        try ix.put(key, offset);
        offset = end + 1;
    }
    return ix;
}

/// Read one record from a known offset. The read does not touch the data
/// before that offset.
fn readAt(log: []const u8, offset: usize, scratch: []u8) !?[]const u8 {
    const end = std.mem.findScalarPos(u8, log, offset, '\n') orelse log.len;
    var fields = std.mem.splitScalar(u8, log[offset..end], '|');
    const op = fields.next() orelse return null;
    _ = fields.next();
    const raw_value = fields.next() orelse "";
    if (std.mem.eql(u8, op, "del")) return null;
    @memcpy(scratch[0..raw_value.len], raw_value);
    return scratch[0..raw_value.len];
}

pub fn main(init: std.process.Init) !void {
    var buf: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &stdout_writer.interface;

    var file: [4096]u8 = undefined;
    var log: std.Io.Writer = .fixed(&file);

    // Enough records to show the difference in the output.
    var name_buf: [16][8]u8 = undefined;
    var names: [16][]const u8 = undefined;
    for (0..16) |i| {
        names[i] = try std.mem.print(&name_buf[i], "key{d:0>2}", .{i});
        try store.append(&log, .{ .op = .put, .key = names[i], .value = "first" });
    }
    // Write each key again. So the newest record for each key is in the
    // second half of the file. A scan must get to the end to know that it has
    // the newest record.
    for (0..16) |i| {
        try store.append(&log, .{ .op = .put, .key = names[i], .value = "second" });
    }
    const written = log.buffered();

    var ix = try build(written);
    try out.print("log is {d} bytes, {d} records, {d} distinct keys\n\n", .{
        written.len,
        32,
        ix.count,
    });

    // Two buffers, not one. Both lookups return slices into the buffer that
    // they get. If the lookups shared one buffer, the second call would write
    // over the first answer without a word. Then the comparison below compares a
    // value with itself.
    var scan_buf: [64]u8 = undefined;
    var seek_buf: [64]u8 = undefined;
    const target = "key03";

    // A scan reads all the data, because the last record for a key can be the
    // last record in the file.
    try out.print("scan for {s}: read {d} bytes\n", .{ target, written.len });
    const scanned = try store.lookup(written, target, &scan_buf);

    const offset = ix.get(target).?;
    const end = std.mem.findScalarPos(u8, written, offset, '\n') orelse written.len;
    const seeked = try readAt(written, offset, &seek_buf);
    try out.print("index for {s}: offset {d}, read {d} bytes\n", .{ target, offset, end - offset });
    try out.print("  both say \"{s}\": {}\n\n", .{
        seeked orelse "",
        std.mem.eql(u8, scanned orelse "", seeked orelse ""),
    });

    try out.print("the index costs {d} entries and one update per write\n", .{ix.count});
    try out.print("and it is derived: delete it and `build` reconstructs it\n", .{});

    try out.flush();
}
```

*Runnable: compiled to WebAssembly and executed by CI against Zig master. (`20-storage.index`)*

## What the program did

**The read was 16 bytes, not 528 bytes.** The answer is the same. The index went
straight to offset 307, which is in the second half of the file. The demo picks
this case on purpose. The program wrote each key two times, so the newest record
is far from the first one. A scan cannot know that it has the answer until it
gets to the end.

**The index holds offsets, not values.** It has 16 entries for 32 records. The
index answers "where?", and the log still answers "what?". Because the index
keeps only offsets, an index over a terabyte of records can fit in memory.

**You can build the index again from the log.** `build` reads the file one time
and makes the whole index again. The log is the real data. The index is only a
copy that the program can always make again. So:

- A broken index is a nuisance, not lost data.
- You can delete an index to get its space back.
- To add a new index to a database that already has data, you read the log one
  time.

**The index also holds tombstones.** If the index skipped delete records, it
would point to an older, live record for that key. A read would then still find
a deleted key. The code has a comment about this, because to skip tombstones
looks like a safe shortcut.

## The cost of an index

Now each write does two things. The store adds the record, and it updates the
index. If the index is on disk, every write that you ask for becomes two writes.
The name of this effect is **write amplification**. It is why an insert into a
table with six indexes is slow. You ask for one write, and the disk does seven.

Every storage engine makes this trade. The more you index, the faster reads get,
and the slower writes get. No setting avoids it. You can only choose whether
reads or writes pay.

## Check yourself

This index is a list of 16 entries, and the program checks them one by one. That
does not look much better than a read of the log. When does the index start to
matter, and what replaces the list?

The index already matters, because the entries are in memory and the log is on
disk. Memory is many thousands of times faster than disk, before you even
compare the algorithms. What replaces the list depends on the question:

- Use a hash map if each lookup asks for one exact key.
- Use a B-tree if you also need ranges, order, or "the next 50 keys after this
  one". A hash map spreads keys that are close together. A B-tree keeps them
  side by side.

That is why relational databases almost always use B-trees for indexes. Both
structures handle `WHERE id = 7` well. Only one handles `ORDER BY id LIMIT 50`.
[The data structures section](https://www.ziglang.in/learn/data-structures/bst/) builds a search tree.
It then shows how sorted input makes the tree as tall as a list, so each lookup
visits every node.

## If you know C

In C, the index in memory is a hash table that you write, or one from a library.
The hard case is an index too large for memory. Then the index goes on disk, and
every design choice changes.

A program reads an index on disk one block at a time, because the disk has no
smaller unit. So the shape of the structure must follow the block size. That is
why B-trees have many children per node, and why disks do not use binary trees.
A binary tree with a million keys has 20 levels, so a lookup needs 20 reads. A
B-tree with 200 keys in each block needs three.

C also makes one more fact clear: an offset is only good for the file that it
came from. If you keep the index in its own file, you now have two files that
must agree. A crash between the two writes leaves them out of step. The next
chapter solves that problem.

Next: [a write-ahead log](https://www.ziglang.in/learn/storage/kvstore/). It keeps two files in step,
even when the power fails between the two writes.
