# cut

> How to split a line at a delimiter, and the edge cases that decide if the split is correct.

`cut -d: -f2` takes the second field from each line. It is the smallest tool
here, and whether it is correct depends only on its edge cases. So the chapter
must say exactly what a split is.

Split `a:b:c` at `:`, and you get three fields. One rule covers all the other
cases: **n delimiters make n+1 fields, always.** The split does not merge a run
of delimiters, and it does not skip empty fields.

With that rule, the hard inputs have clear answers. With any other rule, you
must add more and more special cases to fix them.

## The program

```zig
const std = @import("std");

/// Field `n` of `line`. The count starts at 1, as in cut. Returns null when
/// the line has fewer fields. Null is different from an empty field, and the
/// two must stay different.
fn field(line: []const u8, delimiter: u8, n: usize) ?[]const u8 {
    if (n == 0) return null;

    var it = std.mem.splitScalar(u8, line, delimiter);
    var i: usize = 1;
    while (it.next()) |part| : (i += 1) {
        if (i == n) return part;
    }
    return null;
}

pub fn main(init: std.process.Init) !void {
    var buf: [1024]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &stdout_writer.interface;

    const rows = [_][]const u8{
        "alice:30:london",
        "bob:25:paris",
        // An empty field in the middle: two delimiters with nothing between them.
        "carol::berlin",
        // Fewer fields than the program asks for.
        "dave",
    };

    for ([_]usize{ 1, 2 }) |n| {
        try out.print("--- field {d}\n", .{n});
        for (rows) |row| {
            if (field(row, ':', n)) |value| {
                try out.print("{s} -> \"{s}\"\n", .{ row, value });
            } else {
                try out.print("{s} -> (no such field)\n", .{row});
            }
        }
        try out.writeAll("\n");
    }

    // A split never adds or loses a field: n delimiters give n+1 fields, also
    // when some of the fields are empty.
    var it = std.mem.splitScalar(u8, "carol::berlin", ':');
    var parts: usize = 0;
    while (it.next()) |_| parts += 1;
    try out.print("\"carol::berlin\" has {d} fields\n", .{parts});

    try out.flush();
}
```

*Runnable: compiled to WebAssembly and executed by CI against Zig master. (`16-unix-tools.cut`)*

## What just happened

**`carol::berlin` has three fields, and the middle field is empty.** There are
two delimiters and three fields, as the rule says. Many splitters that look
correct get this case wrong.

A programmer may want to treat a run of delimiters as one delimiter, because a
split on whitespace usually works that way. For a delimited data format, that is
wrong. Each field after the run moves by one. Field 3 of a CSV row becomes field
2, and the data is wrong, but no error tells you.

**An empty field and a field that does not exist print differently.** In
`carol::berlin`, field 2 is `""`. In `dave`, field 2 is `(no such field)`. That
is why the function returns `?[]const u8`, not `[]const u8`:

- An empty string is a field that exists and is empty.
- Null means that there is no field.

If you merge the two, a caller cannot tell "this record has no email" from "this
record's email is blank". A program that acts on the record must know which one
it has.

Each field is a slice of its line, as in the last chapter. The program copies no
bytes. That is why `cut` runs at the speed of the disk.

## Check yourself

The real `cut` has a special case for a line that has no delimiter.
`cut -d: -f2` prints the full line, not nothing. Does the rule above explain
this behavior, or is it an exception?

It is an exception. By the rule, zero delimiters means one field. So field 1 is
the full line, and field 2 does not exist. The program above follows the rule:
`dave` gives `"dave"` for field 1 and no field 2.

POSIX makes `cut` print a line with no delimiter unchanged, for every field
number. The reason POSIX gives: to drop a line that you did not parse is worse
than to pass it on. The `-s` flag turns the exception off.

## If you know C

C has `strtok`. Do not use `strtok` for this work:

```c
char *field = strtok(line, ":");
while (field) field = strtok(NULL, ":");
```

`strtok` has three problems:

- It **changes the input**. It writes `\0` over each delimiter. So it destroys
  the line that you got, and you cannot use the original line
after the loop.
- It **merges runs of delimiters**. So `carol::berlin` gives two fields, not
  three. That is the bug from above, built into the standard library.
- It keeps its position in a **static variable**. So it is not reentrant. Two
  loops that use it at the same time break each
other.

`strtok_r` fixes only the third problem. The merge is on purpose, because the
authors made `strtok` for whitespace. Programmers still use `strtok` on data
formats out of habit.

Zig's `splitScalar` returns slices of the original. It does not change the
input, it does not merge delimiters, and it keeps no static state.

Next: [printf](https://www.ziglang.in/learn/unix-tools/printf/), where a number must become text.
