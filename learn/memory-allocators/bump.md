# A Bump Allocator

> An allocator is four functions behind one pointer. The simplest version moves an offset forward, and frees everything at once.

The [allocators chapter](https://www.ziglang.in/learn/standard-library/allocators/) shows how to use
an allocator: you pass it to the code that needs memory, and you free what you
allocate. This section builds allocators. Each one is a real
`std.mem.Allocator`, so `ArrayList` and every other container in std run on it
unchanged.

An `Allocator` value is two pointers:

- `ptr` points at the allocator's state.
- `vtable` points at a table of four functions: `alloc`, `resize`, `remap` and
  `free`.

A container calls the four functions through the table. It never sees the state,
and it does not know which allocator it has.

The simplest allocator that fits the table is a **bump allocator**. It owns one
buffer and one number, `end`: the first byte that nobody has yet. To allocate
`n` bytes, it rounds `end` up to the alignment, returns that address, and adds
`n`. It never looks back.

## The program

```zig
const std = @import("std");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

/// Hands out memory from one buffer, in order. `end` is the first free byte.
/// To allocate, round `end` up to the alignment and move it forward.
const Bump = struct {
    buffer: []u8,
    end: usize = 0,
    /// Each call prints one line here, so the page shows what the
    /// containers ask for.
    log: *std.Io.Writer,

    /// An `Allocator` is two pointers: the state, and a table of four
    /// functions. Every container in std takes this pair and nothing more.
    fn allocator(b: *Bump) Allocator {
        return .{ .ptr = b, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, _: usize) ?[*]u8 {
        const b: *Bump = @ptrCast(@alignCast(ctx));
        // Alignment is about the address, not the offset. So round the real
        // address up, then subtract the base to get an offset.
        const base = @intFromPtr(b.buffer.ptr);
        const start = alignment.forward(base + b.end) - base;
        if (start + len > b.buffer.len) {
            b.say("alloc  {d:>4} bytes, align {d}: out of memory", .{ len, alignment.toByteUnits() });
            return null;
        }
        const padding = start - b.end;
        b.end = start + len;
        b.say("alloc  {d:>4} bytes, align {d} -> offset {d:>4}, padding {d}", .{ len, alignment.toByteUnits(), start, padding });
        return b.buffer.ptr + start;
    }

    fn resize(ctx: *anyopaque, memory: []u8, _: Alignment, new_len: usize, _: usize) bool {
        const b: *Bump = @ptrCast(@alignCast(ctx));
        return b.grow("resize", memory, new_len);
    }

    /// `remap` may move the block. A bump allocator cannot do better than
    /// `resize`, so it returns null when `resize` would fail. The caller then
    /// allocates a new block, copies, and frees the old one.
    fn remap(ctx: *anyopaque, memory: []u8, _: Alignment, new_len: usize, _: usize) ?[*]u8 {
        const b: *Bump = @ptrCast(@alignCast(ctx));
        return if (b.grow("remap", memory, new_len)) memory.ptr else null;
    }

    /// Only the last block can grow: everything after it is free.
    fn grow(b: *Bump, op: []const u8, memory: []u8, new_len: usize) bool {
        const offset = memory.ptr - b.buffer.ptr;
        if (b.isLast(memory)) {
            if (offset + new_len > b.buffer.len) {
                b.say("{s:<6} {d:>4} -> {d:>4} at offset {d:>4}: no room", .{ op, memory.len, new_len, offset });
                return false;
            }
            b.end = offset + new_len;
            b.say("{s:<6} {d:>4} -> {d:>4} at offset {d:>4}: in place", .{ op, memory.len, new_len, offset });
            return true;
        }
        // A block in the middle can shrink, but the bytes after it stay used.
        if (new_len <= memory.len) {
            b.say("{s:<6} {d:>4} -> {d:>4} at offset {d:>4}: smaller, the rest is lost", .{ op, memory.len, new_len, offset });
            return true;
        }
        b.say("{s:<6} {d:>4} -> {d:>4} at offset {d:>4}: not the last block", .{ op, memory.len, new_len, offset });
        return false;
    }

    /// Only the last block can return. Any other free does nothing.
    fn free(ctx: *anyopaque, memory: []u8, _: Alignment, _: usize) void {
        const b: *Bump = @ptrCast(@alignCast(ctx));
        const offset = memory.ptr - b.buffer.ptr;
        if (b.isLast(memory)) {
            b.end = offset;
            b.say("free   {d:>4} bytes at offset {d:>4}: end goes back to {d}", .{ memory.len, offset, offset });
        } else {
            b.say("free   {d:>4} bytes at offset {d:>4}: not the last block, nothing", .{ memory.len, offset });
        }
    }

    fn isLast(b: *const Bump, memory: []u8) bool {
        return memory.ptr + memory.len == b.buffer.ptr + b.end;
    }

    fn say(b: *Bump, comptime fmt: []const u8, args: anytype) void {
        b.log.print("  " ++ fmt ++ "\n", args) catch {};
    }
};

pub fn main(init: std.process.Init) !void {
    var out_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    const out = &stdout.interface;
    defer out.flush() catch {};

    // The memory to hand out. `align(16)` makes the offsets the same on
    // every machine: offset 0 is aligned for any type here.
    var buffer: [2048]u8 align(16) = undefined;
    var bump: Bump = .{ .buffer = &buffer, .log = out };
    const a = bump.allocator();

    try out.writeAll("1. five bytes, then a u64\n");
    const name = try a.alloc(u8, 5);
    const big = try a.create(u64);
    try out.print("  end = {d}\n", .{bump.end});

    try out.writeAll("2. free in the wrong order, then the right order\n");
    a.free(name);
    a.destroy(big);
    try out.print("  end = {d}\n", .{bump.end});

    // `append` grows the list by its own rule, and that rule adds a cache
    // line's worth of items: 128 bytes on x86_64, less on wasm. This program
    // sets each capacity itself, so that every target prints the same numbers.
    try out.writeAll("3. an ArrayList(u32) grows to 32, 80, 160 items\n");
    var list: std.ArrayList(u32) = .empty;
    for ([_]usize{ 32, 80, 160 }) |n| try list.ensureTotalCapacityPrecise(a, n);
    try out.print("  capacity {d}, end = {d}\n", .{ list.capacity, bump.end });

    try out.writeAll("4. something else allocates, then the list grows to 300\n");
    const other = try a.alloc(u8, 3);
    try list.ensureTotalCapacityPrecise(a, 300);
    try out.print("  capacity {d}, end = {d}\n", .{ list.capacity, bump.end });
    try out.print("  live bytes: {d}, used bytes: {d}\n", .{ list.capacity * 4 + other.len, bump.end });

    try out.writeAll("5. ask for more than is left\n");
    if (a.alloc(u8, 1000)) |_| {} else |err| try out.print("  {t}\n", .{err});

    try out.writeAll("6. free everything at once\n");
    bump.end = 0;
    try out.print("  end = {d}\n", .{bump.end});
}
```

*Runnable: compiled to WebAssembly and executed by CI against Zig master. (`26-allocators.bump`)*

Each line that starts with `alloc`, `remap` or `free` is one call through the
table. The allocator prints the line itself, so the page shows exactly what the
caller asked for.

## What just happened

**The `u64` started at offset 8, not 5.** The five bytes of `name` ended at
offset 5. A `u64` must start at an address that is a multiple of 8, so `alloc`
rounded up and left 3 bytes of padding. Nobody can use those 3 bytes.

The rounding is on the address, not on the offset.
`alignment.forward(base + end)` rounds the real address up, and the code then
subtracts `base` again. Here the buffer has `align(16)`, so offset 8 is also
address-aligned. For a buffer at an odd address, the two roundings would give
different answers, and only the address is correct.

**Only the last block can return to the buffer.** `free(name)` did nothing,
because `name` was not the last block. `destroy(big)` moved `end` back to 8,
because `big` was the last block. A bump allocator frees only in the reverse
order of allocation, like a stack. Any other free is a no-op. The memory stays
used until the whole buffer resets.

**The list grew in place twice.** `ArrayList` asks `remap` for a bigger block
first. The list was the last block, so `remap` only moved `end`. The allocator
copied no byte. For a bump allocator, a list that grows with nothing else
allocated in between costs almost nothing.

**Then the list had to move.** Three bytes of `other` came after the list, so
the list was no longer the last block. `remap` returned null. `ArrayList` then
did the move itself:

1. `alloc` 1200 bytes for the new block.
2. Copy the 160 old items.
3. `free` the old 640 bytes.

The `free` did nothing, because the old block was not the last block. So the
buffer now holds 1852 bytes, and only 1203 of them are live. The other 649 bytes
are the 640 of the old list, the 8 at the start, and 1 byte of padding.

**The program sets the capacities itself.** `append` grows a list by a rule in
`ArrayList`. The rule adds a cache line's worth of items each time. The size of
a cache line depends on the CPU: 128 bytes on x86_64, less on wasm. With
`append`, the page and CI would print different numbers. So the program calls
`ensureTotalCapacityPrecise`, which asks for an exact size.

**`end = 0` freed everything.** One store, and every block is gone. That is the
reason to use a bump allocator. Some memory has one clear end of life: one
request in a server, one frame in a game, one pass of a compiler. Allocate
everything for it from a bump allocator, and free it all at once when the
request or frame ends. The program needs no single `free` call.

std has both forms:

- `std.heap.FixedBufferAllocator` is this allocator over a buffer that you give
  it. Its `isLastAllocation` is the same test as `isLast` here.
- `std.heap.ArenaAllocator` bumps through chunks that it gets from another
  allocator. When a chunk is full, it gets a new chunk. Its `deinit` gives all
  of the chunks back.

## Check yourself

After step 2, `end` is 8, not 0. The program freed both blocks. Why is `end` not
back at the start?

The program freed `name` first. At that time, `big` came after it, so `name` was
not the last block, and that free did nothing. Then `destroy(big)` moved `end`
back to 8.

The allocator does not remember the free that did nothing. So `name` still holds
offsets 0 to 5, and the padding holds 5 to 8. Only a reset gets those 8 bytes
back.

## If you know C

C has `malloc(size)` and `free(ptr)`. Look at `free`: it takes no size. So
`malloc` must store the size of each block somewhere, usually in a header just
before the pointer that it returns. Zig's `free` passes the length of the slice,
so a Zig allocator does not need that header. The [free list
chapter](https://www.ziglang.in/learn/memory-allocators/free-list/) uses this.

A bump allocator in C is the same code with `uintptr_t` arithmetic:
`(addr + align - 1) & ~(align - 1)` rounds an address up to a power of two. That
is also what `alignment.forward` does.

C has no interface like `Allocator`. A C library that lets you choose the
allocator takes a struct of function pointers and a `void *` for the state. That
is exactly the shape of `ptr` and `vtable`.

[Implement From
Scratch](https://website-seven-murex-43.vercel.app/memory-allocator-c) builds a
replacement for `malloc` and `free` in C, with block headers, a free that joins
neighbours, and thread safety.

Next: [a free list](https://www.ziglang.in/learn/memory-allocators/free-list/), which can free a block
in any order.
