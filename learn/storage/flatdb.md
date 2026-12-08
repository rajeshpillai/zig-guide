# An Append-Only Record Store

> Never modify written data. A delete is a record that you add.

The simplest database is a file that you only add to. To write a record, go to
the end of the file and write there. The write never touches the data that is
already on the disk.

This rule looks like a limit, but it gives you three good things:

- If a write crashes halfway, only the end of the file has a broken record. All
  the data before it stays the same.
- Readers can read while a writer adds records, because the bytes that they read
  never change.
- The full history stays in the file. So the file can answer "what did this look
  like on Tuesday?"

The rule also brings two problems. Every store that works this way must solve
them. This chapter is about those two problems.

## The program

```zig
const std = @import("std");

/// One record on each line, with `|` between the fields. The separator is
/// the main design decision. It forces a second decision: what happens when
/// a value contains `|`.
pub const Record = struct {
    op: enum { put, delete },
    key: []const u8,
    value: []const u8,
};

/// Escape the separator and the newline, so that a record can hold them.
/// Without this function, a value that contains `|` silently becomes two
/// fields. You cannot see the damage until some code reads the value.
fn writeEscaped(out: *std.Io.Writer, text: []const u8) !void {
    for (text) |c| switch (c) {
        '|' => try out.writeAll("\\p"),
        '\n' => try out.writeAll("\\n"),
        '\\' => try out.writeAll("\\\\"),
        else => try out.writeByte(c),
    };
}

fn unescape(dest: []u8, text: []const u8) ![]const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (n += 1) {
        if (n == dest.len) return error.TooLong;
        if (text[i] == '\\' and i + 1 < text.len) {
            dest[n] = switch (text[i + 1]) {
                'p' => '|',
                'n' => '\n',
                else => '\\',
            };
            i += 2;
        } else {
            dest[n] = text[i];
            i += 1;
        }
    }
    return dest[0..n];
}

pub fn append(log: *std.Io.Writer, record: Record) !void {
    try log.writeAll(if (record.op == .put) "put|" else "del|");
    try writeEscaped(log, record.key);
    try log.writeAll("|");
    try writeEscaped(log, record.value);
    try log.writeAll("\n");
}

/// Read the log forward, and keep the last record for each key. A delete is
/// a record in the file. An append-only file has no other way to show a
/// removal.
pub fn lookup(log: []const u8, key: []const u8, scratch: []u8) !?[]const u8 {
    var result: ?[]const u8 = null;
    var used: usize = 0;

    var lines = std.mem.splitScalar(u8, log, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var fields = std.mem.splitScalar(u8, line, '|');
        const op = fields.next() orelse continue;
        const raw_key = fields.next() orelse continue;
        const raw_value = fields.next() orelse "";

        var key_buf: [128]u8 = undefined;
        const this_key = try unescape(&key_buf, raw_key);
        if (!std.mem.eql(u8, this_key, key)) continue;

        if (std.mem.eql(u8, op, "del")) {
            result = null;
        } else {
            const value = try unescape(scratch[used..], raw_value);
            used += value.len;
            result = value;
        }
    }
    return result;
}

pub fn main(init: std.process.Init) !void {
    var buf: [2048]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &stdout_writer.interface;

    // A buffer stands in for the file. Each write adds to the end. No code
    // here can move backwards, and this demo keeps to that rule.
    var file: [1024]u8 = undefined;
    var log: std.Io.Writer = .fixed(&file);

    try append(&log, .{ .op = .put, .key = "alice", .value = "engineer" });
    try append(&log, .{ .op = .put, .key = "bob", .value = "designer" });
    try append(&log, .{ .op = .put, .key = "alice", .value = "architect" });
    try append(&log, .{ .op = .delete, .key = "bob", .value = "" });
    try append(&log, .{ .op = .put, .key = "carol", .value = "a|b\nc" });

    const written = log.buffered();
    try out.print("the log, {d} bytes:\n", .{written.len});
    try out.print("{s}\n", .{written});

    var scratch: [256]u8 = undefined;
    var live: usize = 0;
    for ([_][]const u8{ "alice", "bob", "carol", "dave" }) |key| {
        if (try lookup(written, key, &scratch)) |value| {
            live += 1;
            try out.print("{s: <6} -> \"{s}\"\n", .{ key, value });
        } else {
            try out.print("{s: <6} -> (absent)\n", .{key});
        }
    }

    try out.print("\n5 records written, {d} keys live, and the file only ever grew\n", .{live});
    try out.flush();
}
```

*Runnable: compiled to WebAssembly and executed by CI against Zig master. (`20-storage.flatdb`)*

## What the program did

**The program wrote `alice` two times, and the read gives the second value.** No
code changed the first record. The reader goes through the file from the start
and keeps the last record for each key. So "update" means "add a newer record".

The old value is still in the file. That can be useful, as a record of what
changed. It can also be a leak, if the old value was a secret.

**The program deleted `bob` with a new record.** The store never changes the
file, so it also cannot remove anything from it. It must write a delete as a new
record. That record is a **tombstone**.

Every store of this kind has tombstones: LSM trees, Kafka topics and Git. So in
such a store, a delete makes the file bigger.

**The value for `carol` held a `|` and a newline, and the value stayed
correct.** The separator is the danger here. If `|` separates the fields, a
value with a `|` in it becomes two fields. A value with a newline becomes two
records. Neither case gives an error. Both cases give wrong data on read, and
the wrong data looks correct.

The program escapes these characters with three rules. The rules had to be final
before the program wrote its first record. If you change them later, every file
that already exists is in the old format. So real formats use one of two
methods:

- Escape the data. CSV does this: it doubles each quote.
- Put the length first. Write the number of bytes, then the bytes, and never
  look for a separator.

[Binary protocols](https://www.ziglang.in/learn/networking/binary-protocols/) put the length first.
That is the better choice when no person reads the file.

**To read one key, the program read the whole file.** Each lookup reads every
record. With five records, this costs almost nothing. With five million records,
it is the whole cost of the system. The fix is an index, two chapters from here.

## Check yourself

The store keeps the *last* record for a key. What must change so that the store
can answer "what was the value for alice before the change to architect?"

Almost nothing. The answer is already in the file, and the reader throws it
away. To return the history, collect every match. Do not keep only the last one.
Because the file keeps the history, stores of this kind fit these uses well:

- Audit trails.
- Event sourcing.
- Any use where you must answer "how did the data get to this state?"

A store that changes data in place loses this history.

## If you know C

To add to the file, call `open(path, O_WRONLY | O_APPEND)` and then `write`.
`O_APPEND` does more than it seems to. It makes "go to the end" and "write" one
step that nothing can split. So two processes that add to the same file cannot
mix their records. Without `O_APPEND`, you move to the end, then you write. The
problem of the next chapter then happens at once.

That one step has two limits:

- A `write` can return after it wrote fewer bytes than you asked for. The rest
  of the bytes need a second call, and another writer can write first.
- On NFS, the promise does not hold. The protocol has no "append", so the client
  imitates it, and the race returns.

So the program builds each record in memory and writes it in one call.

Next: [what happens when two writers meet](https://www.ziglang.in/learn/storage/filelock/). `O_APPEND`
solved that problem here, although the program did not ask it to.
