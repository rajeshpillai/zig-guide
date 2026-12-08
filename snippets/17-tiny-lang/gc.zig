//! title: A Garbage Collector
//! Mark what the program can still reach. Free everything else.

const std = @import("std");

/// A value in the language. An integer lives in the value itself. A pair
/// lives on the heap, and the value holds its index.
const Value = union(enum) {
    nil,
    int: i64,
    pair: u8,
};

/// One heap cell: a pair of values, the same as a Lisp cons cell. A list
/// is a chain of pairs: `car` holds an item and `cdr` holds the rest.
const Cell = struct {
    car: Value = .nil,
    cdr: Value = .nil,
    in_use: bool = false,
    marked: bool = false,
};

const capacity = 8;

const Heap = struct {
    cells: [capacity]Cell = @splat(.{}),
    /// The roots: every value that the program can name. In a real VM, these
    /// are the stack slots and the globals. The collector starts here.
    roots: [capacity]Value = @splat(.nil),
    root_count: usize = 0,

    fn alloc(h: *Heap, out: *std.Io.Writer, car: Value, cdr: Value) !Value {
        const index = h.findFree() orelse blk: {
            // The heap is full. Collect, then look again. Only when the
            // collection frees nothing is the program really out of memory.
            try h.collect(out);
            break :blk h.findFree() orelse return error.OutOfMemory;
        };
        h.cells[index] = .{ .car = car, .cdr = cdr, .in_use = true };
        return .{ .pair = index };
    }

    fn findFree(h: *Heap) ?u8 {
        for (&h.cells, 0..) |*c, i| {
            if (!c.in_use) return @intCast(i);
        }
        return null;
    }

    fn root(h: *Heap, v: Value) void {
        h.roots[h.root_count] = v;
        h.root_count += 1;
    }

    fn used(h: *const Heap) usize {
        var n: usize = 0;
        for (h.cells) |c| n += @intFromBool(c.in_use);
        return n;
    }

    /// Mark and sweep.
    fn collect(h: *Heap, out: *std.Io.Writer) !void {
        // Mark. A worklist, not recursion: a list of a million pairs would
        // need a million stack frames. A cell gets its mark *before* it goes
        // on the list, so no cell goes on twice, and a cycle ends.
        var work: [capacity]u8 = undefined;
        var top: usize = 0;
        for (h.roots[0..h.root_count]) |r| {
            if (r == .pair and !h.cells[r.pair].marked) {
                h.cells[r.pair].marked = true;
                work[top] = r.pair;
                top += 1;
            }
        }
        var marked: usize = 0;
        while (top > 0) {
            top -= 1;
            const cell = &h.cells[work[top]];
            marked += 1;
            for ([_]Value{ cell.car, cell.cdr }) |child| {
                if (child == .pair and !h.cells[child.pair].marked) {
                    h.cells[child.pair].marked = true;
                    work[top] = child.pair;
                    top += 1;
                }
            }
        }

        // Sweep. Every cell in use that the mark did not reach is garbage.
        // Clear the marks for the next collection.
        var freed: usize = 0;
        for (&h.cells) |*c| {
            if (c.in_use and !c.marked) {
                c.* = .{};
                freed += 1;
            }
            c.marked = false;
        }
        try out.print("  gc: marked {d}, freed {d}\n", .{ marked, freed });
    }

    /// Print a list as `(1 2 3)`.
    fn printList(h: *const Heap, out: *std.Io.Writer, head: Value) !void {
        try out.writeByte('(');
        var v = head;
        var first = true;
        while (v == .pair) : (v = h.cells[v.pair].cdr) {
            if (!first) try out.writeByte(' ');
            first = false;
            try out.print("{d}", .{h.cells[v.pair].car.int});
        }
        try out.writeAll(")\n");
    }

    /// What a reference counter would see: for each cell in use, the number
    /// of pointers to it from the roots and from other cells.
    fn refCounts(h: *const Heap) [capacity]usize {
        var counts: [capacity]usize = @splat(0);
        for (h.roots[0..h.root_count]) |r| {
            if (r == .pair) counts[r.pair] += 1;
        }
        for (h.cells) |c| {
            if (!c.in_use) continue;
            if (c.car == .pair) counts[c.car.pair] += 1;
            if (c.cdr == .pair) counts[c.cdr.pair] += 1;
        }
        return counts;
    }

    fn printCells(h: *const Heap, out: *std.Io.Writer) !void {
        try out.writeAll("  cells:");
        for (h.cells) |c| try out.writeAll(if (c.in_use) " #" else " .");
        try out.print("   {d} of {d} in use\n", .{ h.used(), capacity });
    }
};

/// Build a list from the last item to the first, so each new pair points at
/// the list that already exists.
fn list(h: *Heap, out: *std.Io.Writer, items: []const i64) !Value {
    // The half-built list must be a root. The next `alloc` can collect, and a
    // collection frees every cell that no root reaches. A VM gets this from
    // its stack: a temporary value sits in a stack slot, and every stack slot
    // is a root.
    const slot = h.root_count;
    h.root(.nil);
    defer h.root_count = slot;

    var v: Value = .nil;
    var i = items.len;
    while (i > 0) {
        i -= 1;
        v = try h.alloc(out, .{ .int = items[i] }, v);
        h.roots[slot] = v;
    }
    return v;
}

pub fn main(init: std.process.Init) !void {
    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &stdout.interface;
    defer out.flush() catch {};

    var h: Heap = .{};

    try out.writeAll("1. keep = (1 2 3), a root\n");
    const keep = try list(&h, out, &.{ 1, 2, 3 });
    h.root(keep);
    try h.printCells(out);

    try out.writeAll("2. (10 20), then the program forgets it\n");
    _ = try list(&h, out, &.{ 10, 20 });
    try h.printCells(out);

    try out.writeAll("3. a <-> b, two pairs that point at each other, no root\n");
    const a = try h.alloc(out, .{ .int = 7 }, .nil);
    const b = try h.alloc(out, .{ .int = 8 }, a);
    h.cells[a.pair].cdr = b;
    try h.printCells(out);
    const counts = h.refCounts();
    try out.print("  reference counts: a = {d}, b = {d}\n", .{ counts[a.pair], counts[b.pair] });

    try out.writeAll("4. more = (4 5), a root: the heap fills up\n");
    const more = try list(&h, out, &.{ 4, 5 });
    h.root(more);
    try h.printCells(out);
    try out.writeAll("  keep = ");
    try h.printList(out, keep);
    try out.writeAll("  more = ");
    try h.printList(out, more);

    try out.writeAll("5. big = (6 7 8 9), a root\n");
    const big = list(&h, out, &.{ 6, 7, 8, 9 });
    if (big) |v| {
        h.root(v);
        try h.printCells(out);
    } else |err| {
        try out.print("  {t}\n", .{err});
        try h.printCells(out);
    }
}
