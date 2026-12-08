//! title: A Slab Allocator
//! Cut a page into equal slots. Then an allocation is one pop from a list, and a free is one push.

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
