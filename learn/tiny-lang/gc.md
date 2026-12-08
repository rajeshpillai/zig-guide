# A Garbage Collector

> Start from the roots, mark every value that the program can still reach, and free the rest. A cycle is no problem.

The language so far has only integers. An integer fits inside a value, so the
program never has memory to give back. Add a list, a string or an object, and
that changes. Those values live on a heap, and the program makes new ones all
the time. Something must give the memory back.

The program cannot do it at the point of use. The language has no `free`, and a
value can have many names. Only the runtime can see all of the names. So the
runtime asks one question from time to time: **which values can the program
still reach?** Everything else is garbage.

The program can reach a value in two ways:

1. A **root** holds it. Roots are the values that the program can name directly:
   the stack slots and the globals.
2. A value that the program can reach points at it.

That definition is the whole algorithm. Start at the roots, follow every
pointer, and mark each value that you find. Then free every value that has no
mark. The name is **mark and sweep**.

## The program

```zig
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
```

*Runnable: compiled to WebAssembly and executed by CI against Zig master. (`17-tiny-lang.gc`)*

The heap has eight cells. Each cell is a pair, the same as a Lisp cons cell.
`car` holds an item, and `cdr` holds the rest of the list. A list of three items
is three cells in a chain. In the `cells:` line, `#` is a cell in use and `.` is
a free cell.

## What just happened

**The heap filled up, and only then did the collector run.** Steps 1 to 3 used
seven cells and never collected. In step 4, the second pair found no free cell.
Then `alloc` called `collect`, and looked again. A collector that runs only when
the heap is full runs as few times as possible. The cost is a pause at a time
that the program did not choose.

**The collector freed the forgotten list.** Step 2 built `(10 20)` and kept no
name for it. No root reaches it, so the mark never found its two cells, and the
sweep freed them.

**The collector freed the cycle too.** `a` points at `b`, and `b` points at `a`.
No root reaches either one. The mark started at the roots, so it never got
there, and the sweep freed both cells.

The collector marked 4 cells and freed 4: two from the forgotten list and two
from the cycle.

Look at the reference counts before the collection: `a = 1, b = 1`. A
**reference counter** frees a value when its count drops to zero. These two
counts never drop, because each cell holds the other one. So a reference counter
keeps the cycle forever. That is the main reason to trace from the roots and not
to count.

Python counts references, and it also runs a separate collector to find cycles.
Swift counts references and does not, so a Swift programmer breaks cycles by
hand with `weak`.

**`keep` and `more` were still correct after the collection.** The collector
must never free a value that the program can reach. That is the one rule. A
collector that frees too little only wastes memory. A collector that frees too
much gives the program a dangling pointer, and the program reads someone else's
data.

**Step 5 ran out of memory, and the collection freed nothing.** Every cell in
use was reachable: `keep`, `more` and the three cells of `big` that existed so
far. So `OutOfMemory` here means "the heap is full of values that you still
use".

The three cells of the half-built list became garbage when the error ended the
build. The next collection frees them.

**The mark uses a worklist, not recursion.** A recursive mark calls itself once
for each cell in a chain. For a list of a million items, that is a million stack
frames, and the stack overflows. The worklist is a plain array. A cell gets its
mark *before* it goes on the list, so no cell goes on twice. That check also
stops the mark from going around a cycle forever.

## Check yourself

`list` puts the half-built list into a root slot before each `alloc`, and takes
it out at the end. Why?

Because `alloc` can collect. Suppose the program is in the middle of `(4 5)`.
The pair for `5` exists, and only the local variable `v` points at it. If the
next `alloc` collects, the mark starts at the roots. A local variable in Zig is
not a root, so the mark does not find the pair, and the sweep frees it. Then
`alloc` can hand out that same cell again, and two values that the program still
uses share one cell.

This bug is the most common one in a hand-written collector. Every value that
the runtime holds while it allocates must be in a place that the collector can
see. A real VM gets this from its stack: a temporary value sits in a stack slot,
and every stack slot is a root.

## If you know C

C has no collector, so C programs free memory by hand. The rule is the same as
above, turned around: a program must free each value exactly once, and only
after the last use. A missed `free` is a leak. A second `free`, or a use after
`free`, is the dangling pointer from above.

A collector for C exists. The Boehm collector cannot know which words on the
stack are pointers. So it treats every word that looks like a heap address as a
root. That is a **conservative** collector. It can keep some garbage alive by
mistake, but it never frees a value that the program still uses.

A VM written in C has the problem from "Check yourself" in its sharpest form. A
C local variable is never a root. So the VM must push each temporary onto its
own stack before it allocates. Every C interpreter with a collector has rules of
this kind.

[Implement From
Scratch](https://website-seven-murex-43.vercel.app/bytecode-vm-c) builds a
bytecode VM in C with a mark-and-sweep collector, as part of a whole language.

Real collectors add two ideas to mark and sweep. A **generational** collector
checks young values more often, because most values die young. An
**incremental** collector does the mark in small steps, so the program never
stops for long. The question that each step asks does not change: can the
program still reach this value?
