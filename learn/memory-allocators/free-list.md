# A Free List

> Keep the free blocks in a list, take the first block that fits, and join neighbours when they return. Then see how a heap with free space can still fail.

The [bump allocator](https://www.ziglang.in/learn/memory-allocators/bump/) can free only its last
block. A general allocator must free any block, in any order, and use the hole
again.

So the allocator keeps a list of the free blocks. To allocate, it walks the list
and takes a block that is big enough. To free, it puts the block back in the
list. The list costs no extra memory, because each free block stores its own
entry: its size, and where the next free block starts.

## The program

```zig
const std = @import("std");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

/// Every block is a multiple of this many bytes. A free block must hold a
/// `Node`, so this is also the smallest block.
const unit = 8;
const none = std.math.maxInt(u32);

/// The header of a *free* block, stored in the block itself. A block in use
/// has no header: Zig's `free` passes the length, so the allocator does not
/// need to remember it. `u32` offsets, not pointers, keep the header at
/// 8 bytes on every target.
const Node = struct {
    size: u32,
    next: u32,
};

const FreeList = struct {
    buffer: []align(unit) u8,
    /// Offset of the first free block. The list is in address order, so a
    /// block's neighbours in memory are its neighbours in the list.
    head: u32,

    fn init(buffer: []align(unit) u8) FreeList {
        var h: FreeList = .{ .buffer = buffer, .head = 0 };
        h.node(0).* = .{ .size = @intCast(buffer.len), .next = none };
        return h;
    }

    fn node(h: *FreeList, offset: u32) *Node {
        return @ptrCast(@alignCast(&h.buffer[offset]));
    }

    fn round(len: usize) u32 {
        return @intCast(std.mem.alignForward(usize, @max(len, 1), unit));
    }

    fn allocator(h: *FreeList) Allocator {
        return .{ .ptr = h, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    /// First fit: walk the list and take the first block that is big enough.
    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, _: usize) ?[*]u8 {
        const h: *FreeList = @ptrCast(@alignCast(ctx));
        // Every block starts on a multiple of 8, so up to 8 comes for free.
        if (alignment.toByteUnits() > unit) return null;
        const need = round(len);

        var prev: u32 = none;
        var cur = h.head;
        while (cur != none) : ({
            prev = cur;
            cur = h.node(cur).next;
        }) {
            const n = h.node(cur).*;
            if (n.size < need) continue;
            // Split. Every size is a multiple of 8, so the rest is either 0
            // or big enough to hold a header. A rest of 0 is no block.
            const rest = if (n.size > need) blk: {
                const r = cur + need;
                h.node(r).* = .{ .size = n.size - need, .next = n.next };
                break :blk r;
            } else n.next;
            if (prev == none) h.head = rest else h.node(prev).next = rest;
            return h.buffer.ptr + cur;
        }
        return null;
    }

    /// Put the block back in address order, and join it with a free block
    /// right before it or right after it.
    fn free(ctx: *anyopaque, memory: []u8, _: Alignment, _: usize) void {
        const h: *FreeList = @ptrCast(@alignCast(ctx));
        const offset: u32 = @intCast(memory.ptr - h.buffer.ptr);
        h.insert(offset, round(memory.len));
    }

    fn insert(h: *FreeList, offset: u32, size: u32) void {
        var prev: u32 = none;
        var next = h.head;
        while (next != none and next < offset) {
            prev = next;
            next = h.node(next).next;
        }
        h.node(offset).* = .{ .size = size, .next = next };
        if (prev == none) h.head = offset else h.node(prev).next = offset;

        // Join with the next block if it starts where this one ends.
        const me = h.node(offset);
        if (next != none and offset + me.size == next) {
            me.size += h.node(next).size;
            me.next = h.node(next).next;
        }
        // Join with the previous block if it ends where this one starts.
        if (prev != none and prev + h.node(prev).size == offset) {
            h.node(prev).size += me.size;
            h.node(prev).next = me.next;
        }
    }

    /// Grow into the free block right after this one, or give back the end.
    fn resize(ctx: *anyopaque, memory: []u8, _: Alignment, new_len: usize, _: usize) bool {
        const h: *FreeList = @ptrCast(@alignCast(ctx));
        const offset: u32 = @intCast(memory.ptr - h.buffer.ptr);
        const old = round(memory.len);
        const new = round(new_len);
        if (new == old) return true;
        if (new < old) {
            h.insert(offset + new, old - new);
            return true;
        }
        const end = offset + old;
        var prev: u32 = none;
        var cur = h.head;
        while (cur != none and cur < end) {
            prev = cur;
            cur = h.node(cur).next;
        }
        if (cur != end) return false; // the next block is in use
        const n = h.node(cur).*;
        const extra = new - old;
        if (n.size < extra) return false;
        const rest = if (n.size > extra) blk: {
            h.node(cur + extra).* = .{ .size = n.size - extra, .next = n.next };
            break :blk cur + extra;
        } else n.next;

        if (prev == none) h.head = rest else h.node(prev).next = rest;
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) ?[*]u8 {
        return if (resize(ctx, memory, alignment, new_len, ra)) memory.ptr else null;
    }

    /// One character for each 8 bytes: `#` in use, `.` free. Then the list.
    fn show(h: *FreeList, out: *std.Io.Writer) !void {
        var map: [1024 / unit]u8 = @splat('#');
        var total: u32 = 0;
        var largest: u32 = 0;
        var cur = h.head;
        while (cur != none) : (cur = h.node(cur).next) {
            const n = h.node(cur).*;
            @memset(map[cur / unit ..][0 .. n.size / unit], '.');
            total += n.size;
            largest = @max(largest, n.size);
        }
        try out.print("  {s}\n  free list:", .{map[0 .. h.buffer.len / unit]});
        cur = h.head;
        while (cur != none) : (cur = h.node(cur).next) {
            try out.print(" [{d}, {d})", .{ cur, cur + h.node(cur).size });
        }
        try out.print("\n  free {d} bytes, largest block {d}\n", .{ total, largest });
    }
};

pub fn main(init: std.process.Init) !void {
    var out_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    const out = &stdout.interface;
    defer out.flush() catch {};

    // 24 + 4 * 64 = 280: the five blocks below fill the heap exactly.
    var buffer: [280]u8 align(unit) = undefined;
    var heap: FreeList = .init(&buffer);
    const a = heap.allocator();

    try out.writeAll("1. an empty heap of 280 bytes\n");
    try heap.show(out);

    try out.writeAll("2. alloc 20 bytes (20 rounds up to 24), then four blocks of 64\n");
    const p = try a.alloc(u8, 20);
    const q = try a.alloc(u8, 64);
    const r = try a.alloc(u8, 64);
    const s = try a.alloc(u8, 64);
    const t = try a.alloc(u8, 64);
    try heap.show(out);

    try out.writeAll("3. free the first and the third block of 64\n");
    a.free(q);
    a.free(s);
    try heap.show(out);

    try out.writeAll("4. alloc 100 bytes\n");
    if (a.alloc(u8, 100)) |_| {} else |err| try out.print("  {t}\n", .{err});

    try out.writeAll("5. free the second block of 64: three blocks join into one\n");
    a.free(r);
    try heap.show(out);

    try out.writeAll("6. alloc 100 bytes again\n");
    const big = try a.alloc(u8, 100);
    try heap.show(out);
    a.free(big);

    try out.writeAll("7. an ArrayList(u8) grows into the free block after it\n");
    // The program sets the capacities itself, as in the bump allocator chapter:
    // `append` grows by a rule that depends on the CPU.
    var list: std.ArrayList(u8) = .empty;
    try list.ensureTotalCapacityPrecise(a, 64);
    const before = list.items.ptr;
    try list.ensureTotalCapacityPrecise(a, 160);
    try out.print("  capacity {d}, moved: {}\n", .{ list.capacity, list.items.ptr != before });
    try heap.show(out);

    try out.writeAll("8. free everything\n");
    list.deinit(a);
    a.free(p);
    a.free(t);
    try heap.show(out);
}
```

*Runnable: compiled to WebAssembly and executed by CI against Zig master. (`26-allocators.free-list`)*

The heap is 280 bytes. In each map, one character is 8 bytes: `#` is in use, and
`.` is free. Under the map is the free list, as ranges of offsets.

## What just happened

**20 bytes became 24.** Every block is a multiple of 8 bytes, and that gives two
promises:

- Every block starts at a multiple of 8. So a request for an alignment of 8 or
  less needs no padding. This allocator refuses a larger alignment.
- When the allocator splits a block, the rest is either 0 bytes or at least 8.
  So the rest can always hold the 8-byte entry of a free block.

**A block in use has no header.** The allocator stores nothing in a block that
it gives out. When the block returns, `free` gets `memory.len` from the caller,
and that is all that the allocator needs. A C `malloc` cannot do this, because
C's `free` gets only a pointer.

**The first allocation split the one big block.** At the start, the free list
was one block, `[0, 280)`. The allocator took the first 24 bytes, and left
`[24, 280)` on the list. The four blocks of 64 then filled the heap exactly, and
the list became empty.

**128 bytes were free, and 100 bytes failed.** After step 3, the free list had
two blocks of 64. The total is 128. But a block must be one run of bytes, and no
run was longer than 64. So `alloc(100)` returned `OutOfMemory`. This is
**fragmentation**: enough free memory, in pieces too small to use.

**The free of the middle block joined three blocks.** The list is in address
order, so a block's neighbours in memory are its neighbours in the list. When
`[88, 152)` came back, `insert` found `[24, 88)` before it and `[152, 216)`
after it. Each one touched the new block, so the three became one block of 192
bytes. Now `alloc(100)` worked.

Without this join, the heap would only get worse. Every free would add a small
block, and no large request could ever succeed again.

**The list grew without a copy.** The list started as 64 bytes at offset 24. The
block after it, `[88, 216)`, was free. So `resize` took 96 bytes from the front
of that free block, and the list became 160 bytes at the same address.
`moved: false` shows it.

**Every call walks the list.** `alloc` walks until it finds a block that fits.
`free` walks to find the right place in address order. With thousands of free
blocks, that is slow. Real allocators fix it in two ways:

- They keep separate lists for separate sizes, so a request looks only at blocks
  of about the right size.
- They put the size at both ends of each block, a **boundary tag**. Then a block
  that returns can read the size of the block just before it. The
list then does not need to be in address order.

This allocator also takes the *first* block that fits. Another choice is the
*best* fit: the smallest block that fits. Best fit leaves fewer large blocks cut
up, but it must look at the whole list each time.

## Check yourself

Zig's `free` passes the length, and this allocator believes it. What happens if
the caller passes the wrong length?

If the length is too short, the allocator puts back a smaller block than it gave
out. The rest of the block never returns to the list. It is a leak inside the
heap.

If the length is too long, the free block covers the start of the next block,
and that block is still in use. A later `alloc` gives out those bytes again.
Then two values share memory, and each one changes the other.

A slice keeps the length correct, if you free the same slice that `alloc`
returned. `std.heap.SafeAllocator` also checks each free against its allocation.
A free that does not match stops the program with a panic or a segmentation
fault. Use it in tests.

## If you know C

A C allocator must find the size from the pointer alone, so it puts a header in
front of each block. A common header is one `size_t`. The pointer that `malloc`
returns is the address just after the header. `free(p)` reads the size at
`p - sizeof(size_t)`. A buffer that writes before its start damages that header,
and the crash comes later, at a `free` in another part of the program.

The low bits of that size are often flags. Every block is a multiple of 8 or 16
bytes. So the low 3 or 4 bits of the size are always 0. The glibc allocator uses one of those bits to say whether the block before this one is in use. That bit is what makes
the join with the previous block fast.

`brk` and `mmap` give a C allocator its memory from the kernel. This chapter
uses a fixed buffer instead, so that it runs on this page. In std,
`std.heap.page_allocator` asks the kernel for whole pages, and the [allocators
chapter](https://www.ziglang.in/learn/standard-library/allocators/) uses it.

[Implement From
Scratch](https://website-seven-murex-43.vercel.app/memory-allocator-c) builds
`malloc` and `free` in C, with block headers, a free that joins neighbours, and
more than one allocation strategy.

Next: [a slab allocator](https://www.ziglang.in/learn/memory-allocators/slab/), which removes the
walk.
