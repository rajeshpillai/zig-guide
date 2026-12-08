# make

> A dependency graph, a topological order, and a comparison of timestamps.

People know `make` as a language with strange rules about tabs. Remove the
syntax, and two small ideas remain. This chapter builds both, and then the tool
is easy to understand.

The first idea: **the targets make a graph.** `app` needs `main.o` and `util.o`,
and each object needs its `.c` file. To build in the correct order, visit a node
only after all of the nodes that it depends on. That is a topological sort.

The second idea: **a timestamp decides whether work happens.** A target is stale
if one of its dependencies is newer than the target. Because of this one
comparison, `make` is faster than a shell script that builds everything again.

## The program

```zig
const std = @import("std");

const Rule = struct {
    target: []const u8,
    needs: []const []const u8,
    /// In place of the mtime of the file. Higher is newer. 0 means absent.
    stamp: u64,
};

/// Visit the dependencies before the target that depends on them, and do not
/// loop. This is all of the order logic of make. State 1 ("visit in progress")
/// changes an infinite recursion into an error that you can report.
fn order(
    rules: []const Rule,
    target: []const u8,
    state: []u8,
    out: *std.ArrayList([]const u8),
    allocator: std.mem.Allocator,
) !void {
    const idx = indexOf(rules, target) orelse return; // a source file, not a rule
    switch (state[idx]) {
        2 => return, // already scheduled
        1 => return error.CircularDependency,
        else => {},
    }
    state[idx] = 1;
    for (rules[idx].needs) |need| try order(rules, need, state, out, allocator);
    state[idx] = 2;
    try out.append(allocator, target);
}

fn indexOf(rules: []const Rule, name: []const u8) ?usize {
    for (rules, 0..) |rule, i| {
        if (std.mem.eql(u8, rule.target, name)) return i;
    }
    return null;
}

fn stampOf(rules: []const Rule, name: []const u8, sources: []const Rule) u64 {
    if (indexOf(rules, name)) |i| return rules[i].stamp;
    if (indexOf(sources, name)) |i| return sources[i].stamp;
    return 0;
}

pub fn main(init: std.process.Init) !void {
    var buf: [1024]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &stdout_writer.interface;

    var storage: [8192]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&storage);
    const allocator = fba.allocator();

    const sources = [_]Rule{
        .{ .target = "main.c", .needs = &.{}, .stamp = 30 },
        .{ .target = "util.c", .needs = &.{}, .stamp = 10 },
    };
    const rules = [_]Rule{
        .{ .target = "main.o", .needs = &.{"main.c"}, .stamp = 20 },
        .{ .target = "util.o", .needs = &.{"util.c"}, .stamp = 20 },
        .{ .target = "app", .needs = &.{ "main.o", "util.o" }, .stamp = 25 },
    };

    // `@splat`, not the `**` repeat operator. The language removed `**`.
    var state: [rules.len]u8 = @splat(0);
    var scheduled: std.ArrayList([]const u8) = .empty;
    defer scheduled.deinit(allocator);
    try order(&rules, "app", &state, &scheduled, allocator);

    try out.writeAll("build order:\n");
    for (scheduled.items) |target| try out.print("  {s}\n", .{target});

    // A target is stale when one of its dependencies is newer than the target.
    // Because of this one comparison, make is faster than a shell script.
    try out.writeAll("\nwhat actually needs rebuilding:\n");
    for (scheduled.items) |target| {
        const i = indexOf(&rules, target).?;
        var stale = false;
        for (rules[i].needs) |need| {
            if (stampOf(&rules, need, &sources) > rules[i].stamp) stale = true;
        }
        try out.print("  {s: <7} {s}\n", .{ target, if (stale) "rebuild" else "up to date" });
    }

    try out.flush();
}
```

*Runnable: compiled to WebAssembly and executed by CI against Zig master. (`16-unix-tools.make`)*

The stamps stand in for file modification times, and a higher stamp is newer.
`main.c` is 30 and `main.o` is 20. So someone edited the source after the last
build of the object. `util.c` is 10 and `util.o` is 20, so `util.o` is current.

## What just happened

**The build order put the objects before the binary.** No line declared that
order. The order comes from two rules: visit the dependencies first, and add
each target only on the way back. This is depth-first post-order, and it is how
you write a topological sort in code.

**Only `main.o` needed a new build.** Its source is newer than `main.o`.
`util.o` is newer than its source, so the program skipped `util.o`. This is
where `make` saves time. On a large project, almost every target is current, and
the check costs one integer comparison per target.

**The `state` array is the cycle check.** The program marks each target 1 while
it visits that target's dependencies. It marks the target 2 when the visit ends.
If the program finds a target that is still 1, the graph has a loop.

In that case, the program returns `error.CircularDependency`. It does not
recurse until the stack overflows. Real `make` also finds the loop. It prints
`Circular b <- a dependency dropped`, drops the edge, and goes on.

**The program does not model one thing.** When `make` builds `main.o` again, the
timestamp of `main.o` becomes *now*. Then `app` is stale too. Real `make` checks
again after each step, so staleness moves up the graph. The program above never
runs a command, so it reports only one snapshot of the stale targets.

## Check yourself

`make` is famously strict about one rule: a recipe line starts with a tab, not
spaces. You built the tool above. Does that rule do any work?

Almost none, and the author of `make` said so too. The tab tells a recipe line
apart from a continuation of the rule. A better parser can tell them apart
without the tab.

The rule stays because a change would break every Makefile that exists. Many
things in Unix stay the same for this reason. The graph and the timestamps are
the design. The tab is an early decision that nobody could change later.

## If you know C

You almost certainly wrote a Makefile at some time, but probably not `make`. The
mapping is direct. The prerequisites of a rule are its edges. `$@` and `$<` are
the target and the first prerequisite of the current node.

A C implementation must do one thing that this program skips. It must get the
timestamp with `stat`, and it must handle a file that does not exist. A target
that does not exist has no mtime. That target must count as "older than
everything", so that `make` builds it. The C version uses 0 for this case, and
that shortcut is correct.

Next: [ls](https://www.ziglang.in/learn/unix-tools/ls/), the last tool. It reads a directory, not a
file.
