# A Write-Ahead Log

> Write down what you will do, then do it. Recovery is a replay of the note.

The last chapter ended with a problem. Two files must agree, and the program
writes them one after the other. If the computer stops between the two writes,
the files disagree. Files are not special here. Any change that takes two steps
can stop after the first step.

The fix is old and simple. Databases, journalling filesystems and most message
queues all use it. **Write down what you will do, then do it.** If the power
fails before you finish, the note is still there when the program starts again.
The program reads the note and does the change again.

That note is a **write-ahead log** (WAL). To recover, the program reads the
note.

## The program

```zig
const std = @import("std");

/// Adler-style: two sums, one of the bytes and one of the sums. So the order
/// of the bytes changes the result. This track writes the parts that it uses,
/// so this file holds a hand-written checksum. The one rule that it keeps:
/// if you change a byte, the number changes.
fn checksum(bytes: []const u8) u32 {
    var a: u32 = 1;
    var b: u32 = 0;
    for (bytes) |c| {
        a = (a + c) % 65521;
        b = (b + a) % 65521;
    }
    return (b << 16) | a;
}

/// `<checksum>|<op>|<key>|<value>\n`. The checksum comes first, so a reader
/// gets it before the data that it checks. The newline marks the end of a
/// record. So a write that stopped halfway leaves a last line with no
/// newline.
pub fn append(wal: *std.Io.Writer, op: []const u8, key: []const u8, value: []const u8) !void {
    var body: [256]u8 = undefined;
    const payload = try std.mem.print(&body, "{s}|{s}|{s}", .{ op, key, value });
    try wal.print("{d}|{s}\n", .{ checksum(payload), payload });
}

pub const Store = struct {
    keys: [32][]const u8 = undefined,
    values: [32][]const u8 = undefined,
    count: usize = 0,

    fn set(s: *Store, key: []const u8, value: []const u8) !void {
        for (s.keys[0..s.count], 0..) |k, i| {
            if (std.mem.eql(u8, k, key)) {
                s.values[i] = value;
                return;
            }
        }
        if (s.count == s.keys.len) return error.Full;
        s.keys[s.count] = key;
        s.values[s.count] = value;
        s.count += 1;
    }

    fn remove(s: *Store, key: []const u8) void {
        for (s.keys[0..s.count], 0..) |k, i| {
            if (std.mem.eql(u8, k, key)) {
                s.keys[i] = s.keys[s.count - 1];
                s.values[i] = s.values[s.count - 1];
                s.count -= 1;
                return;
            }
        }
    }

    pub fn get(s: Store, key: []const u8) ?[]const u8 {
        for (s.keys[0..s.count], 0..) |k, i| {
            if (std.mem.eql(u8, k, key)) return s.values[i];
        }
        return null;
    }
};

pub const Recovery = struct { store: Store, applied: usize, discarded: usize };

/// Build the store again from a replay of the log. Stop at the first bad
/// record. Do not skip it and go on, because a log is a list of changes in
/// order. A later record can depend on the bad one.
pub fn replay(wal: []const u8) Recovery {
    var store: Store = .{};
    var applied: usize = 0;
    var offset: usize = 0;
    // Where the good part of the log ends. It moves forward only after the
    // program checks a record *and* applies it. So a record that fails its
    // checksum counts as discarded. The program never uses it quietly.
    var good: usize = 0;

    while (offset < wal.len) {
        // No newline: the process stopped in the middle of a write. All the
        // data before this record is good. The replay drops this record, as
        // if the program never wrote it.
        const end = std.mem.findScalarPos(u8, wal, offset, '\n') orelse break;
        const line = wal[offset..end];
        offset = end + 1;

        const bar = std.mem.findScalar(u8, line, '|') orelse break;
        const declared = std.fmt.parseInt(u32, line[0..bar], 10) catch break;
        const payload = line[bar + 1 ..];
        if (checksum(payload) != declared) break;

        var fields = std.mem.splitScalar(u8, payload, '|');
        const op = fields.next() orelse break;
        const key = fields.next() orelse break;
        const value = fields.next() orelse "";

        if (std.mem.eql(u8, op, "set")) {
            store.set(key, value) catch break;
        } else {
            store.remove(key);
        }
        applied += 1;
        good = offset;
    }

    return .{ .store = store, .applied = applied, .discarded = wal.len - good };
}

fn report(out: *std.Io.Writer, label: []const u8, wal: []const u8) !void {
    const r = replay(wal);
    try out.print("{s}\n", .{label});
    try out.print("  {d} records applied, {d} trailing bytes discarded\n", .{ r.applied, r.discarded });
    for ([_][]const u8{ "a", "b", "c" }) |key| {
        try out.print("  {s} -> {s}\n", .{ key, r.store.get(key) orelse "(absent)" });
    }
    try out.writeAll("\n");
}

pub fn main(init: std.process.Init) !void {
    var buf: [2048]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &stdout_writer.interface;

    var file: [1024]u8 = undefined;
    var wal: std.Io.Writer = .fixed(&file);

    try append(&wal, "set", "a", "one");
    try append(&wal, "set", "b", "two");
    try append(&wal, "set", "a", "uno");
    try append(&wal, "set", "c", "three");
    const full = wal.buffered();

    try out.print("the log:\n{s}\n", .{full});
    try report(out, "clean shutdown", full);

    // The power fails during the last write. The bytes that reached the
    // disk are a line with no newline at the end.
    const torn = full[0 .. full.len - 8];
    try report(out, "crash during the last write", torn);

    // A byte changes in the middle of the log. The newline cannot show this
    // change. The checksum can.
    var damaged: [1024]u8 = undefined;
    @memcpy(damaged[0..full.len], full);
    // Inside the second record. The third and fourth records are still
    // readable, but the replay does not use them.
    damaged[30] = 'X';
    try report(out, "a byte corrupted in the second record", damaged[0..full.len]);

    try out.flush();
}
```

*Runnable: compiled to WebAssembly and executed by CI against Zig master. (`20-storage.kvstore`)*

## What the program did

**After a clean shutdown, the program replayed all four records.** It built the
store in memory again from the log alone. So the log is the database. The store
in memory is only a fast copy of the log.

**The crash lost one record: the record that was half written.** To act like a
power failure, the program cut the end off the log. The last line then had no
newline. The replay stopped at that line, and the first three records were
correct. Key `c` is not in the store, and that is correct. Its write did not
finish, so the write did not happen.

This is why a WAL works. The program only adds to the end of the file. So when
the process stops, a half-written record can only be at the **end**. A record is
complete only when its newline is on the disk. No write touches the records
before it, so they stay as they were.

**The checksum found the changed byte, and the replay stopped.** The newline
cannot find this problem. The record still ends in a newline, but its content is
wrong. Only the checksum shows the problem.

The stop has a cost. Records three and four were readable, but the replay did
not use them. That is on purpose. A log is a list of changes in order, and a
later record can depend on the record that was lost. If you apply the records
after the damage, you get a store that never existed.

A store without its last records is the better result. You can see that those
records are not there. A store built from whatever records were readable looks
correct, and you cannot tell that it is wrong.

## What this program cannot show you

`fsync`. When a program writes to a file, the bytes first go to the page cache,
which is memory that the operating system owns. The kernel copies them to the
disk later, at a time that it chooses. If the power fails before that copy, the
write is lost. After recovery, the log shows that the write never happened.

`fsync` means "put this on the disk now, and do not return until it is there". A
WAL without `fsync` keeps your data safe when your process stops. It does not
keep it safe when the whole computer stops. `fsync` is also slow. So databases
let you choose: a safe setting that calls `fsync` often, or a fast setting that
calls it less.

This page cannot show `fsync`, because there is no disk here. The code above is
the complete method. It does not give the promise that the data is on the disk.

## Check yourself

The log grows forever. Each `set` adds a line, even for a key that the program
wrote a thousand times. In a real system, what stops the log from using all of
the disk?

The answer is a **checkpoint**. A checkpoint is a saved copy of the whole store
at one moment. To recover, the program loads the last checkpoint. Then it
replays only the records written after it. Checkpoints also make start-up fast.
Without them, a database that ran for a year must replay a year of changes each
time it starts.

This is the tombstone idea from the first chapter again, at a larger size. A
file that you only add to needs a regular clean-up that takes back the space of
dead records. In an LSM tree, the name of that clean-up is compaction.

## If you know C

In C, you call `write` and then `fsync`. Two things can go wrong: the order, and
a success that is not true.

**The order.** The log record must reach the disk **before** the change that it
describes. Before, not at the same time. Suppose the program updates the
database file first, and then the computer stops. The log has no record of a
change that already happened, so recovery cannot undo it. That is why the name
is write-*ahead*.

If you get the order wrong, every test still passes. Then the system loses data
the first time that the computer stops at the wrong moment.

**A success that is not true.** In the past, `fsync` sometimes returned success
when the data was not yet safe on the disk. This happened on some mixes of
filesystem, disk controller and drive with write caching turned on. The
PostgreSQL project found a related problem and wrote about it publicly.

What a kernel did after a failed `fsync` also changed between kernel versions,
and some versions could lose data without any error. So `fsync` alone does not
make data safe. The filesystem, the controller and the drive must also keep
their promise.

[Implement From Scratch](https://website-seven-murex-43.vercel.app/kv-store-c)
builds the same kind of store in C. Its store speaks the Redis protocol and
keeps an append-only file, with replay and compaction. Read it to see each of
these steps in C.

Next: a query engine. It is the first part in this section that must decide
*how* to find an answer, and not only what the answer is.
