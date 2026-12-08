# A Slab Allocator

> Cut a page into equal slots. An allocation is then one pop from a list and a free is one push, with no search. Size classes make it general.

The [free list](https://www.ziglang.in/learn/memory-allocators/free-list/) walks its list on every
call, and its heap breaks into pieces. Both problems come from one fact: the
blocks have different sizes. A free block may be too small for the next request,
so the allocator must search, and the leftovers pile up.

A **slab allocator** removes the different sizes. It takes a page and cuts it
into slots that all have one size. Then any free slot fits any request for that
size:

- `alloc` takes the first free slot. It needs no search.
- `free` puts the slot back. It needs no join, because a slot never needs a
  neighbour to be useful.

Each page full of slots is a **slab**. A **cache** is all the slabs for one
size.

## The program

```zig
const std = @import("std");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

const page_size = 256;
const page_count = 8;
const none: u16 = 0xFFFF;

/// What the pool knows about each page. The pool keeps it outside the page, so the
/// whole page is slots.
const Page = struct {
    /// 0: the page is not in use yet.
    slot_size: u16 = 0,
    slots: u16 = 0,
    used: u16 = 0,
    /// The first free slot. Each free slot holds the number of the next one
    /// in its first two bytes. The list costs no memory of its own.
    free: u16 = none,
    /// The next page of the same cache that has a free slot.
    next_partial: u16 = none,
};

const Pool = struct {
    /// Aligned to the page size, so `(address - base) / page_size` finds
    /// the page of any slot. A free needs no search.
    memory: [page_count][page_size]u8 align(page_size) = undefined,
    pages: [page_count]Page = @splat(.{}),
    next_unused: u16 = 0,

    fn slotPtr(p: *Pool, page: u16, slot: u16) [*]u8 {
        return @ptrCast(&p.memory[page][@as(usize, slot) * p.pages[page].slot_size]);
    }

    fn link(p: *Pool, page: u16, slot: u16) *align(1) u16 {
        return @ptrCast(p.slotPtr(page, slot));
    }

    /// Take a new page and cut it into slots. Put every slot on its list.
    fn newPage(p: *Pool, slot_size: u16) ?u16 {
        if (p.next_unused == page_count) return null;
        const page = p.next_unused;
        p.next_unused += 1;
        const slots: u16 = page_size / slot_size;
        p.pages[page] = .{ .slot_size = slot_size, .slots = slots, .free = 0 };
        for (0..slots) |i| {
            const s: u16 = @intCast(i);
            p.link(page, s).* = if (s + 1 < slots) s + 1 else none;
        }
        return page;
    }
};

/// All the slots of one size. `partial` is the list of its pages that have
/// a free slot, so `alloc` never looks at a full page.
const Cache = struct {
    pool: *Pool,
    slot_size: u16,
    partial: u16 = none,

    fn alloc(c: *Cache) ?[*]u8 {
        if (c.partial == none) c.partial = c.pool.newPage(c.slot_size) orelse return null;
        const page = c.partial;
        const meta = &c.pool.pages[page];
        const slot = meta.free;
        meta.free = c.pool.link(page, slot).*;
        meta.used += 1;
        // A full page leaves the partial list.
        if (meta.free == none) c.partial = meta.next_partial;
        return c.pool.slotPtr(page, slot);
    }

    fn free(c: *Cache, ptr: [*]u8) void {
        const offset = @intFromPtr(ptr) - @intFromPtr(&c.pool.memory);
        const page: u16 = @intCast(offset / page_size);
        const slot: u16 = @intCast((offset % page_size) / c.slot_size);
        const meta = &c.pool.pages[page];
        // A full page gets a free slot, so it joins the partial list again.
        if (meta.free == none) {
            meta.next_partial = c.partial;
            c.partial = page;
        }
        c.pool.link(page, slot).* = meta.free;
        meta.free = slot;
        meta.used -= 1;
    }
};

/// A general allocator from slabs: one cache for each size class. Zig's
/// `free` passes the length, so the class of a block is a function of its
/// length. The allocator stores nothing with the block.
const SizeClasses = struct {
    caches: [5]Cache,

    const sizes = [_]u16{ 8, 16, 32, 64, 128 };

    fn init(pool: *Pool) SizeClasses {
        var s: SizeClasses = undefined;
        for (&s.caches, sizes) |*c, size| c.* = .{ .pool = pool, .slot_size = size };
        return s;
    }

    fn classOf(len: usize) ?usize {
        for (sizes, 0..) |size, i| if (len <= size) return i;
        return null;
    }

    fn allocator(s: *SizeClasses) Allocator {
        return .{ .ptr = s, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = Allocator.noRemap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, _: usize) ?[*]u8 {
        const s: *SizeClasses = @ptrCast(@alignCast(ctx));
        const class = classOf(len) orelse return null;
        // A slot of size N starts at a multiple of N in an aligned page. So
        // its alignment is the largest power of two in N: here, N itself.
        if (alignment.toByteUnits() > sizes[class]) return null;
        return s.caches[class].alloc();
    }

    /// A block can change size in place while it stays in the same class.
    fn resize(_: *anyopaque, memory: []u8, _: Alignment, new_len: usize, _: usize) bool {
        return classOf(new_len) == classOf(memory.len);
    }

    fn free(ctx: *anyopaque, memory: []u8, _: Alignment, _: usize) void {
        const s: *SizeClasses = @ptrCast(@alignCast(ctx));
        s.caches[classOf(memory.len).?].free(memory.ptr);
    }
};

/// 24 bytes on every target: six 4-byte fields.
const Particle = struct { x: f32, y: f32, dx: f32, dy: f32, life: f32, color: u32 };

fn showPages(out: *std.Io.Writer, pool: *Pool) !void {
    for (pool.pages[0..pool.next_unused], 0..) |meta, n| {
        // Mark the free slots by walking the page's free list.
        var map: [page_size]u8 = @splat('#');
        var s = meta.free;
        while (s != none) : (s = pool.link(@intCast(n), s).*) map[s] = '.';
        try out.print("  page {d}: size {d:>3}, {d:>2} slots, {d:>2} used  {s}\n", .{
            n, meta.slot_size, meta.slots, meta.used, map[0..meta.slots],
        });
    }
}

fn where(pool: *Pool, ptr: *const anyopaque) struct { u16, u16 } {
    const offset = @intFromPtr(ptr) - @intFromPtr(&pool.memory);
    const page: u16 = @intCast(offset / page_size);
    return .{ page, @intCast((offset % page_size) / pool.pages[page].slot_size) };
}

pub fn main(init: std.process.Init) !void {
    var out_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    const out = &stdout.interface;
    defer out.flush() catch {};

    var pool: Pool = .{};

    try out.print("1. a cache for Particle, {d} bytes: {d} slots in a page of {d}\n", .{
        @sizeOf(Particle), page_size / @sizeOf(Particle), page_size,
    });
    var cache: Cache = .{ .pool = &pool, .slot_size = @sizeOf(Particle) };
    var ps: [12]*Particle = undefined;
    for (&ps) |*p| p.* = @ptrCast(@alignCast(cache.alloc().?));
    try showPages(out, &pool);

    try out.writeAll("2. free particles 3, 4 and 7, then allocate one\n");
    for ([_]usize{ 3, 4, 7 }) |i| cache.free(@ptrCast(ps[i]));
    try showPages(out, &pool);
    const page, const slot = where(&pool, cache.alloc().?);
    try out.print("  the new particle is page {d}, slot {d}: the last slot freed\n", .{ page, slot });

    try out.writeAll("3. size classes 8 to 128, as an Allocator\n");
    var classes: SizeClasses = .init(&pool);
    const a = classes.allocator();
    var asked: usize = 0;
    var given: usize = 0;
    for ([_]usize{ 5, 8, 20, 24, 33, 64, 100, 200 }) |len| {
        const mem = a.alloc(u8, len) catch |err| {
            try out.print("  {d:>3} bytes -> {t}: larger than every class\n", .{ len, err });
            continue;
        };
        const size = SizeClasses.sizes[SizeClasses.classOf(len).?];
        const pg, const sl = where(&pool, mem.ptr);
        try out.print("  {d:>3} bytes -> class {d:>3}, page {d} slot {d:>2}, {d:>2} bytes unused\n", .{
            len, size, pg, sl, size - len,
        });
        asked += len;
        given += size;
    }
    try out.print("  asked for {d} bytes, got {d}: {d}% of the bytes are unused\n", .{
        asked, given, (given - asked) * 100 / given,
    });
    try showPages(out, &pool);
}
```

*Runnable: compiled to WebAssembly and executed by CI against Zig master. (`26-allocators.slab`)*

The pool has eight pages of 256 bytes. In each map, one character is one slot:
`#` is in use, and `.` is free.

## What just happened

**A page of 256 bytes held 10 particles.** A `Particle` is 24 bytes, and 10 × 24
is 240. The other 16 bytes at the end of the page are too small for a slot, so
nobody uses them. That is the whole waste of this cache: 16 bytes in each page,
and nothing in each object.

**The free list lives in the free slots.** Each free slot holds the number of
the next free slot in its first two bytes. A slot in use holds a particle, and
the list does not need it. So the list costs no memory of its own. `newPage`
builds the list once, and each slot holds the number of the slot after it.

**An allocation is one pop.** `alloc` takes `meta.free`, the first free slot,
and sets `meta.free` to the number stored in that slot. That is two reads and
one write, for a page with 10 slots or with 10,000.

**A free is one push, and it does not search for the page.** The pool is aligned
to 256 bytes. So the page of any slot is its offset divided by 256, and the slot
is the remainder divided by the slot size. `free` computes both, then writes the
old `meta.free` into the slot and makes the slot the first free slot.

The slot index is `(offset % page_size) / c.slot_size`. Current Zig master
requires the parentheses: `a % b / c` is now a compile error, because a reader
cannot know which operator goes first. Zig 0.17 accepted it and computed
`(a % b) / c`.

**The new particle went into slot 7, the last slot freed.** The free list is a
stack. The slot that came back last goes out first. That slot was in use a
moment ago, so its bytes are probably still in the CPU cache. The next write to
it is fast.

**Page 0 came before page 1.** Each cache keeps a list of its *partial* pages:
pages with at least one free slot. A full page is not on the list, so `alloc`
never looks at it. When page 0 got a free slot back, it joined the front of the
list.

**Size classes made it a general allocator.** `SizeClasses` has one cache for
each of 8, 16, 32, 64 and 128 bytes. A request goes to the smallest class that
fits it. `free` passes the length, so `free` finds the class from the length,
the same way as `alloc` did. The allocator stores nothing about the block.

The cost is the space inside each slot. A request for 33 bytes got a slot of 64,
and 31 bytes of it are unused. Over these seven requests, 24% of the bytes are
unused. This waste is **internal fragmentation**: lost space inside the blocks,
not between them. The free list had the other kind.

**The 24-byte request wasted 8 bytes.** A `Particle` from the size classes gets
a slot of 32. A page then holds 8 particles, not 10. That is why kernels make a
separate cache for each common type, as in step 1, and use the size classes only
for everything else.

**200 bytes was too large for every class.** A real slab allocator sends a large
request to the page allocator, which asks the kernel for whole pages.

std has both forms:

- `std.heap.MemoryPool(T)` is a cache for one type. Its free list also lives in
  the free items.
- `std.heap.SmpAllocator` uses size classes that are powers of two, with the
  free list in the free slots. It maps large allocations from the kernel
  directly. Like `resize` here, it refuses a resize that moves a block from one
  category to the other.

## Check yourself

The free list stores the next slot number inside each free slot. What happens if
the program writes to a particle after it frees the particle?

The write changes the first bytes of the slot. For a free slot, those bytes are
the link to the next free slot. So the list now points at whatever number the
write left there. A later `alloc` follows that number and gives out a slot that
is maybe still in use. Two particles then share one slot.

The error appears far from the write that caused it. That is why a
use-after-free is hard to find. `std.heap.SafeAllocator` does not reuse freed
memory when the allocator under it does not. Then a write after a free cannot
damage a live object. Most such writes fault at once, and `SafeAllocator` finds
the others later. Use it in tests, and a fast allocator in the release.

## If you know C

Jeff Bonwick designed the slab allocator for the Solaris kernel in 1994. Linux
uses the same idea for its kernel objects. `kmem_cache_create` makes a cache for
one type, and `kmalloc` is a set of size classes on top. This chapter has both
layers: step 1 is a cache, and step 3 is the size classes.

In C, the pointer arithmetic is the same, with casts. The page of a pointer is
`(uintptr_t)p & ~(PAGE_SIZE - 1)` when each slab is one aligned page. The kernel
keeps data for each page of memory, and finds it from the address. So `kfree`
needs only the pointer. C's `free` takes no size, so a C allocator with size
classes must find the class from the page. Zig's `free` passes the length, and
the class follows from it.

[Implement From
Scratch](https://website-seven-murex-43.vercel.app/slab-allocator-c) builds a
Bonwick-style slab allocator in C, with object caches, slab coloring and a
`kmalloc` on top.

## Where this section ends

The three allocators make three different trades:

- The bump allocator is the fastest, and frees only everything at once.
- The free list frees anything, and pays with a search and with holes.
- The slab allocator is fast and has no holes, and pays with unused space inside
  each slot.

The std allocators are these ideas, combined and tuned. The [garbage
collector](https://www.ziglang.in/learn/tiny-lang/gc/) in the Tiny Language section decides *when* to
free. These chapters decide *how*.
