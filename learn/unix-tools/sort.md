# sort

> To sort lines is easy. To own the lines is the part that has a cost.

The first three tools never held more than one full buffer. `sort` cannot do
that. You cannot know which line comes first until you see the last line. So in
this chapter, the streaming loop stops, and a new question comes up that the
earlier tools never had.

**Where are the lines in memory?**

To read the lines, the program must hold all of them. To sort them, it must move
them. After the sort, something must still point at the right bytes. This is the
ownership question from [Who Owns This
Memory](https://www.ziglang.in/learn/systems-from-scratch/who-owns-this-memory/). `sort` is the first
program where you cannot avoid it.

There are two answers that work:

- Copy each line into memory that you allocated.
- Keep the full input in one buffer, and sort a list of *pointers into the
  buffer*.

For any input that fits, the real `sort` uses the second answer. To move an
8-byte pointer costs less than to move a 200-byte line, and the setup costs
nothing.

## The program

```zig
const std = @import("std");

/// Sort the lines of `text`, and return slices that point back into `text`.
/// The function copies nothing. So the result is valid only while `text` is
/// valid. The caller frees exactly one thing: the list of pointers.
fn sortLines(allocator: std.mem.Allocator, text: []const u8) ![][]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    errdefer lines.deinit(allocator);

    var reader: std.Io.Reader = .fixed(text);
    while (try reader.takeDelimiter('\n')) |line| {
        try lines.append(allocator, line);
    }

    const slice = try lines.toOwnedSlice(allocator);
    std.mem.sort([]const u8, slice, {}, lessThan);
    return slice;
}

/// Byte order, as in `LC_ALL=C sort`. So "Zebra" comes before "apple":
/// upper case is 65..90, and lower case is 97..122.
fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

pub fn main(init: std.process.Init) !void {
    var buf: [1024]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &stdout_writer.interface;

    // A fixed buffer, so this program never uses the heap. The C version builds
    // this arena by hand. Here, the bookkeeping is already written.
    var storage: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&storage);

    const text =
        \\banana
        \\Zebra
        \\apple
        \\cherry
        \\apple
        \\
    ;

    const sorted = try sortLines(fba.allocator(), text);
    defer fba.allocator().free(sorted);

    for (sorted) |line| try out.print("{s}\n", .{line});

    try out.print("\n{d} lines, {d} bytes of pointers, 0 bytes of copied text\n", .{
        sorted.len,
        sorted.len * @sizeOf([]const u8),
    });
    try out.flush();
}
```

*Runnable: compiled to WebAssembly and executed by CI against Zig master. (`16-unix-tools.sort`)*

## What just happened

**The program copied nothing.** The last line shows this: 40 bytes of pointers
and zero bytes of copied text. Each entry in the sorted list is a slice that
points back into the original input. So the sort of five lines moved five
pointers, and the text stayed exactly where it was.

The function's contract states the cost of that choice: the result is good only
while the input buffer is. Suppose a function owns the buffer and returns those
slices. Then you have the dangling pointer from [The
Stack](https://www.ziglang.in/learn/systems-from-scratch/the-stack/), but now a whole array of them.

**`Zebra` sorted before `apple`.** This is not a bug. It is byte order. `Z` is
90 and `a` is 97, so each capital letter sorts before each lower-case letter.
`LC_ALL=C sort` does the same.

Plain `sort` uses the locale's collation, which puts `apple` first. That is why
the two commands give different results on the same file. An order that suits
people better than byte order is a question for the locale, not for the sort.

**Both copies of `apple` stayed.** A sort does not remove duplicates. `sort -u`
removes them, in a separate pass. The question "are these adjacent lines equal?"
is cheap only after the sort.

**The full program used no heap.** `FixedBufferAllocator` gives out parts of a 4
KB array on the stack. When the array is full, the allocator returns
`error.OutOfMemory`, as all other allocators do. That is the right failure for a
tool with a fixed memory budget. A C version uses an arena for the same job,
with the bookkeeping written by hand.

## Check yourself

The input has five lines, and the program allocated one thing. What was it? What
must change to sort a file that is too large for memory?

The program allocated the *list of slices*, not the lines. For a file that is
larger than memory, do these steps:

1. Sort the part that fits.
2. Write that sorted run to a temporary file.
3. Do steps 1 and 2 again until no input remains.
4. Merge the sorted runs. Keep only one line from each run in memory at a time.

That is an external merge sort. The real `sort` switches to it for large files.
Because of the merge step, `sort` has always handled files larger than the
memory of the computer that it runs on.

## If you know C

The table of pointers is the same, and in C you build it by hand:

```c
char *lines[MAX_LINES];       /* pointers into one big buffer */
...
qsort(lines, n, sizeof(char *), cmp);
```

Zig removes two problems. The first: the `qsort` comparator gets `const void *`
and starts with a cast. The usual bug is in that cast.

The argument is a pointer to the array *element*. So for an array of `char *`,
the argument is a `char **`. Get that one level of pointer wrong, and the code
compiles with no warning and sorts garbage. `std.mem.sort` is generic over the
element type, so the comparator gets the two elements themselves.

The second: `MAX_LINES` is a real limit. A C version must pick the limit in
advance and check it on each append. `ArrayList` grows and asks the allocator
for memory, and the allocator can refuse.

Next: [cut](https://www.ziglang.in/learn/unix-tools/cut/), which returns to one line at a time.
