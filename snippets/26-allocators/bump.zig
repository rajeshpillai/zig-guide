//! title: A Bump Allocator
//! Four functions make an allocator. The simplest one moves a pointer forward and never looks back.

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
