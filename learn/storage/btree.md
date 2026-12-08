# A B+Tree

> The index behind most databases. It stays short however the keys arrive, and each level costs one page read.

The [index chapter](https://www.ziglang.in/learn/storage/indexes/) ended with a choice. A hash map is
fast for one exact key. A tree also gives ranges and order. The query engine
needs both, so databases almost always pick a tree.

A plain binary search tree does not work on a disk, for two reasons:

- Each node holds one key, so a million keys make a tree about 20 levels tall.
  On a disk, each level is one more read.
- Keys that arrive in order make the tree as tall as a list. The [binary search
  tree chapter](https://www.ziglang.in/learn/data-structures/bst/) shows this. A database often gets
  its keys in order, because ids count up.

A **B+tree** fixes both. Each node is one page, and a page holds many keys. A
tree that is wide is short. And the tree grows at the top, not at the bottom, so
every leaf is always at the same depth.

## The program

```zig
const std = @import("std");

const Allocator = std.mem.Allocator;

/// Small on purpose, so that the splits show in a short trace. A real page
/// of 4 KiB holds hundreds of keys.
const max_keys = 4;

/// One page. A page refers to other pages by number, never by pointer.
/// A number still means the same page after the program writes the tree to
/// a file and reads it back. A pointer does not.
const Page = struct {
    leaf: bool,
    n: usize = 0,
    /// One slot more than the maximum: a page can hold `max_keys + 1` keys
    /// for a moment, just before it splits.
    keys: [max_keys + 1]u32 = undefined,
    /// Leaf pages: the value for each key.
    values: [max_keys + 1]u32 = undefined,
    /// Inner pages: `n + 1` child page numbers.
    children: [max_keys + 2]u32 = undefined,
    /// Leaf pages: the next leaf to the right, for range scans.
    next: ?u32 = null,
};

const Split = struct { key: u32, right: u32 };

const Tree = struct {
    gpa: Allocator,
    pages: std.ArrayList(Page) = .empty,
    root: u32 = 0,
    /// The cost that matters on a disk: how many pages a lookup touched.
    reads: usize = 0,

    fn init(gpa: Allocator) !Tree {
        var t: Tree = .{ .gpa = gpa };
        _ = try t.newPage(true);
        return t;
    }

    fn deinit(t: *Tree) void {
        t.pages.deinit(t.gpa);
    }

    fn newPage(t: *Tree, leaf: bool) !u32 {
        try t.pages.append(t.gpa, .{ .leaf = leaf });
        return @intCast(t.pages.items.len - 1);
    }

    /// "Read a page from disk." Here it is an array index and a counter.
    fn read(t: *Tree, page: u32) *Page {
        t.reads += 1;
        return &t.pages.items[page];
    }

    /// In an inner page, the child to follow for `key`: the number of
    /// separator keys that are less than or equal to `key`.
    fn childIndex(p: *const Page, key: u32) usize {
        var i: usize = 0;
        while (i < p.n and key >= p.keys[i]) i += 1;
        return i;
    }

    fn get(t: *Tree, key: u32) ?u32 {
        var p = t.read(t.root);
        while (!p.leaf) p = t.read(p.children[childIndex(p, key)]);
        for (p.keys[0..p.n], p.values[0..p.n]) |k, v| {
            if (k == key) return v;
        }
        return null;
    }

    fn put(t: *Tree, key: u32, value: u32) !void {
        const split = try t.insert(t.root, key, value) orelse return;
        // The root split. Make a new root above the two halves. This is the
        // only way that the tree gets taller, so every leaf stays at the same
        // depth.
        const root = try t.newPage(false);
        const r = &t.pages.items[root];
        r.n = 1;
        r.keys[0] = split.key;
        r.children[0] = t.root;
        r.children[1] = split.right;
        t.root = root;
    }

    /// Insert into the subtree at `page`. If the page splits, return the
    /// separator key and the new right page, for the parent to take in.
    fn insert(t: *Tree, page: u32, key: u32, value: u32) !?Split {
        if (t.pages.items[page].leaf) {
            const p = &t.pages.items[page];
            var i: usize = 0;
            while (i < p.n and p.keys[i] < key) i += 1;
            if (i < p.n and p.keys[i] == key) {
                p.values[i] = value;
                return null;
            }
            shiftIn(u32, &p.keys, p.n, i, key);
            shiftIn(u32, &p.values, p.n, i, value);
            p.n += 1;
            if (p.n <= max_keys) return null;
            return try t.splitLeaf(page);
        }

        const i = childIndex(&t.pages.items[page], key);
        const child = t.pages.items[page].children[i];
        const split = try t.insert(child, key, value) orelse return null;
        // `insert` can append pages, and an append can move the array. So
        // take the address of the page again, after the call.
        const p = &t.pages.items[page];
        shiftIn(u32, &p.keys, p.n, i, split.key);
        shiftIn(u32, &p.children, p.n + 1, i + 1, split.right);
        p.n += 1;
        if (p.n <= max_keys) return null;
        return try t.splitInner(page);
    }

    /// The left page keeps the first half. The right page gets the rest, and
    /// its first key is *copied* up to the parent: a leaf keeps every key.
    fn splitLeaf(t: *Tree, page: u32) !Split {
        const right = try t.newPage(true);
        const l = &t.pages.items[page];
        const r = &t.pages.items[right];
        const mid = l.n / 2;
        r.n = l.n - mid;
        @memcpy(r.keys[0..r.n], l.keys[mid..l.n]);
        @memcpy(r.values[0..r.n], l.values[mid..l.n]);
        l.n = mid;
        r.next = l.next;
        l.next = right;
        return .{ .key = r.keys[0], .right = right };
    }

    /// The middle key *moves* up to the parent. An inner page only guides
    /// the search, so it does not need to keep a copy.
    fn splitInner(t: *Tree, page: u32) !Split {
        const right = try t.newPage(false);
        const l = &t.pages.items[page];
        const r = &t.pages.items[right];
        const mid = l.n / 2;
        const up = l.keys[mid];
        r.n = l.n - mid - 1;
        @memcpy(r.keys[0..r.n], l.keys[mid + 1 .. l.n]);
        @memcpy(r.children[0 .. r.n + 1], l.children[mid + 1 .. l.n + 1]);
        l.n = mid;
        return .{ .key = up, .right = right };
    }

    fn height(t: *const Tree) usize {
        var h: usize = 1;
        var p = &t.pages.items[t.root];
        while (!p.leaf) : (h += 1) p = &t.pages.items[p.children[0]];
        return h;
    }

    fn leafCount(t: *const Tree) usize {
        var n: usize = 0;
        for (t.pages.items) |p| n += @intFromBool(p.leaf);
        return n;
    }

    /// Print the tree one level per line, left to right.
    fn print(t: *const Tree, gpa: Allocator, out: *std.Io.Writer) !void {
        var level: std.ArrayList(u32) = .empty;
        defer level.deinit(gpa);
        try level.append(gpa, t.root);
        while (level.items.len > 0) {
            var below: std.ArrayList(u32) = .empty;
            try out.writeAll("   ");
            for (level.items) |id| {
                const p = &t.pages.items[id];
                try out.writeAll(" [");
                for (p.keys[0..p.n], 0..) |k, i| {
                    if (i > 0) try out.writeByte(' ');
                    try out.print("{d}", .{k});
                }
                try out.writeByte(']');
                if (!p.leaf) try below.appendSlice(gpa, p.children[0 .. p.n + 1]);
            }
            try out.writeByte('\n');
            level.deinit(gpa);
            level = below;
        }
    }
};

/// Make space at `at` in the first `len` items, and put `item` there.
fn shiftIn(comptime T: type, items: []T, len: usize, at: usize, item: T) void {
    var i = len;
    while (i > at) : (i -= 1) items[i] = items[i - 1];
    items[at] = item;
}

fn report(out: *std.Io.Writer, label: []const u8, t: *Tree, count: u32) !void {
    // A lookup must find every key, with its own value. A wrong split loses keys
    // without an error, so check all of them.
    var found: u32 = 0;
    for (1..count + 1) |k| {
        if (t.get(@intCast(k)) == @as(u32, @intCast(k))) found += 1;
    }
    try out.print("  {s}: all {d} keys found: {}\n", .{ label, count, found == count });
    t.reads = 0;
    _ = t.get(count / 2);
    try out.print("  {s}: height {d}, {d} leaves, {d:.1} keys per leaf, a lookup reads {d} pages\n", .{
        label,         t.height(),
        t.leafCount(), @as(f64, @floatFromInt(count)) / @as(f64, @floatFromInt(t.leafCount())),
        t.reads,
    });
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &stdout.interface;
    defer out.flush() catch {};

    // 1. Keys in sorted order: the worst case for a plain binary search tree.
    var t = try Tree.init(gpa);
    defer t.deinit();
    try out.writeAll("1. insert 1 to 20, in order\n");
    for (1..21) |k| {
        try t.put(@intCast(k), @intCast(k * 10));
        if (k == 5 or k == 20) {
            try out.print("  after {d} keys:\n", .{k});
            try t.print(gpa, out);
        }
    }

    // 2. A lookup walks one page on each level.
    try out.writeAll("2. get 13\n");
    t.reads = 0;
    const v = t.get(13);
    try out.print("  value {?d}, {d} pages read, height {d}\n", .{ v, t.reads, t.height() });
    t.reads = 0;
    try out.print("  get 99: {?d}, {d} pages read\n", .{ t.get(99), t.reads });

    // 3. A range scan finds the first leaf, then follows the `next` links.
    try out.writeAll("3. keys from 7 to 12\n  ");
    {
        t.reads = 0;
        var p = t.read(t.root);
        while (!p.leaf) p = t.read(p.children[Tree.childIndex(p, 7)]);
        scan: while (true) {
            for (p.keys[0..p.n]) |k| {
                if (k > 12) break :scan;
                if (k >= 7) try out.print("{d} ", .{k});
            }
            p = t.read(p.next orelse break);
        }
        try out.print("({d} pages read)\n", .{t.reads});
    }

    // 4. Ten thousand keys, in order and shuffled.
    try out.writeAll("4. 10000 keys\n");
    const count = 10_000;
    var keys: [count]u32 = undefined;
    for (&keys, 1..) |*k, i| k.* = @intCast(i);
    {
        var sorted = try Tree.init(gpa);
        defer sorted.deinit();
        for (keys) |k| try sorted.put(k, k);
        try report(out, "in order", &sorted, count);
    }
    {
        // Fisher-Yates with u32 draws, so that wasm and native give the same
        // order. A usize draw is 32 bits in wasm and 64 bits natively.
        var prng: std.Random.DefaultPrng = .init(42);
        const random = prng.random();
        var i: u32 = count - 1;
        while (i > 0) : (i -= 1) {
            const j = random.uintLessThan(u32, i + 1);
            std.mem.swap(u32, &keys[i], &keys[j]);
        }
        var shuffled = try Tree.init(gpa);
        defer shuffled.deinit();
        for (keys) |k| try shuffled.put(k, k);
        try report(out, "shuffled", &shuffled, count);
    }

    // 5. The same arithmetic with real pages. A 4 KiB page holds 512 pairs
    //    of 4-byte numbers: a key and a value, or a key and a child.
    try out.writeAll("5. full 4 KiB pages, 512 entries each\n");
    for ([_]u64{ 1_000_000, 1_000_000_000 }) |n| {
        var h: usize = 1;
        var reach: u64 = 512;
        while (reach < n) : (h += 1) reach *= 512;
        try out.print("  {d} keys: height {d}\n", .{ n, h });
    }
}
```

*Runnable: compiled to WebAssembly and executed by CI against Zig master. (`20-storage.btree`)*

A page here holds at most 4 keys, so that the splits show in a short trace. In
the tree printouts, each line is one level, and each `[...]` is one page.

## What just happened

**The keys arrived in order, and the tree stayed short.** Twenty keys in order
would make a binary search tree 20 levels tall. Here they made 3 levels, and all
nine leaves are on the bottom level.

**The first split happened at the fifth key.** The leaf `[1 2 3 4]` was full.
Key 5 made it `[1 2 3 4 5]` for a moment, which is one key too many. So the
program split it:

1. The left page kept `[1 2]`.
2. A new right page got `[3 4 5]`.
3. The first key of the right page, 3, went up to the parent.

There was no parent, so the program made a new root `[3]`. That is the only way
that the tree gets taller. A new level always appears at the top, so every leaf
moves down by one together.

**A leaf split copies its key up. An inner split moves its key up.** In the tree
of 20 keys, 7 is in the root and also in the leaf `[7 8]`. A leaf must keep
every key, because the values live there. An inner page only shows the search
which way to go. So when an inner page splits, its middle key leaves it and goes
up.

The code shows the difference. `splitLeaf` returns `r.keys[0]` and keeps it.
`splitInner` returns `l.keys[mid]` and drops it.

**A lookup read one page on each level.** `get 13` read the root, one inner page
and one leaf: 3 reads for a tree of height 3. A key that is not there costs the
same. The cost of a lookup is the height of the tree, and nothing else.

**The range scan followed the leaf links.** Each leaf has a `next` field that
points at the leaf to its right. The scan finds the leaf for 7 the normal way,
in 3 reads. Then it walks right along the leaves, one read each, until it sees a
key above 12. That is 6 reads: 2 inner pages and 4 leaves. The scan never
returns to the upper levels.

This link is the difference between a B+tree and a B-tree. A B-tree keeps values
in its inner pages too, so it has no single row of leaves to walk.

**Pages refer to pages by number.** `children` and `next` hold page numbers, not
pointers. Page 7 is still page 7 after the program writes the tree to a file, at
byte offset 7 × the page size. A pointer would mean nothing in the file. This
program keeps its pages in an array, so a page number is an array index. A real
engine keeps them in a file and reads one page at a time.

**Keys in order filled each leaf only half way.** With 10,000 keys in order, the
average leaf held 2.0 keys. With the same keys shuffled, it held 2.9. Each split
leaves half a page behind on the left. When the keys arrive in order, no key
ever goes into that left half again. So the in-order tree needed more leaves and
two more levels: height 9 against height 7.

Real engines treat this case separately and split unevenly when a key goes at
the very end. SQLite, for example, has a special case for a row added at the end
of a table.

**With real pages, the height is tiny.** A 4 KiB page holds about 512 pairs of
4-byte numbers. With full pages, a million keys fit in a tree of height 3, and a
billion keys fit in a tree of height 4. SQLite's default page is 4 KiB, and
PostgreSQL's is 8 KiB. The top levels are only a few pages, so they stay in
memory. A lookup in a table of a billion rows then reads one or two pages from
the disk.

## Check yourself

`insert` takes the address of its page again after the recursive call:
`const p = &t.pages.items[page];`. Why not take it once at the top?

The recursive call can split a child, and a split calls `newPage`. `newPage`
appends to `t.pages`. When the array is full, the append can move all of the
pages to a new, larger block of memory. A pointer taken before the call then
points at the old block, which the allocator already freed. A write through that
pointer changes memory that no page uses, and the parent never learns about the
split.

This is the reason to use page numbers in memory too. A page number survives a
move of the array. A pointer does not.

## If you know C

In C, a page is usually a `char[4096]` buffer with a small header, and the
program reads its fields with offsets and casts. A table of offsets grows from
the start of the page, and the keys and values grow from the end. Each insert
must check that the page has room, and each read must check that an offset stays
inside the page.

The array move from "Check yourself" happens in C with `realloc`. The answer in
C is the same. Keep page numbers, and turn a number into a pointer only for as
long as one function uses it.

[Implement From
Scratch](https://website-seven-murex-43.vercel.app/btree-store-c) builds a
B+tree storage engine in C, with 4 KiB pages in a file and a rollback journal
for crashes.

## The end of this section

These six chapters built append-only records, a lock, an index, a write-ahead
log, a query planner and a B+tree. Every database has these parts.

If you would rather use these parts than build them, the database recipes
connect to SQLite, Redis and PostgreSQL from Zig. The ORM builds the layer above
them.
