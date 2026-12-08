# Testing Raft

> Run a hundred seeds of crashes, cut links and lost messages, and check the safety rules after every tick. Then turn one rule off and let the test find the failure, with the seed that repeats it.

The last two chapters each ran one story, with one seed. A story shows how Raft
works. It does not show that Raft is correct. The bugs in a consensus algorithm
hide in orders of events that nobody expects. Examples are a crash during an
election, or a vote that arrives after the next term started.

So this chapter does not write stories. It makes the simulation write them:

- One seed drives the network, the crashes and the clients.
- Each seed is a different run of 1,800 ticks.
- After every tick, a checker reads all five nodes and tests the rules.

A failure gives a seed number. That seed makes the same failure again, as often
as you like, because the whole run is a function of the seed.

## What the checker tests

Two rules from the Raft paper must hold at every tick:

1. **Election safety.** A term has at most one leader. The checker notes the
   first leader of each term, and any other leader in that term is a failure.
2. **State machine safety.** A committed entry never changes. The checker notes
   each entry the first time any node commits it. If a node later holds a
   different entry at that index, under its commit index, that is a failure.

```zig
    fn after(c: *Check, s: *const raft.Sim) void {
        for (s.nodes[0..s.n], 0..) |*node, i| {
            if (!s.up[i]) continue;
            // Election safety: at most one leader in each term.
            if (node.role == .leader and node.term < c.leader_of.len) {
                const seen = &c.leader_of[node.term];
                if (seen.* == null) seen.* = @intCast(i);
                if (seen.* != @as(u8, @intCast(i))) c.problem(s, "two leaders in term", node.term, seen.*.?, @intCast(i));
            }
            // State machine safety: a committed entry never changes.
            for (0..node.commit) |k| {
                const e = node.log[k];
                if (c.committed[k]) |old| {
                    if (old.term != e.term or old.cmd != e.cmd)
                        c.problem(s, "a committed entry changed, index", @intCast(k + 1), old.cmd, e.cmd);
                } else {
                    c.committed[k] = e;
                    c.commits += 1;
                }
            }
        }
    }
```

*Quoted from the source: `after` from `snippets/28-raft/safety.zig`.*

A third test runs once, at the end of each seed. It checks that the cluster made
progress again: one leader, and the same commands run on every node.

## The trouble

For the first 1,500 ticks of each seed, each tick has a small chance of trouble:

- A node crashes. The test keeps at least 3 nodes up, because Raft promises
  nothing without a majority.
- A crashed node restarts, with its term, vote and log, as from a disk.
- One or two nodes lose contact with the rest.
- The network heals.

Also, 1 message in 10 is lost. A client sends a command to the leader every 8
ticks. Then 300 calm ticks follow: everything heals, every node is up, and no
message is lost.

```zig
/// One run: 1500 ticks of trouble, then 300 calm ticks. Every choice
/// comes from the seed, so a seed that fails, fails again in the same way.
fn chaos(seed: u64, opts: raft.Options, sim: *raft.Sim, check: *Check) void {
    sim.* = .init(5, seed, opts);
    sim.drop_percent = 10;
    check.* = .{};
    var prng: std.Random.DefaultPrng = .init(seed ^ 0x5EED);
    const r = prng.random();
    var cmd: u32 = 1;
    for (0..1800) |t| {
        const calm = t >= 1500;
        if (calm and t == 1500) {
            sim.heal();
            sim.drop_percent = 0;
            for (0..sim.n) |i| if (!sim.up[i]) sim.restart(@intCast(i));
        }
        if (!calm) switch (r.uintLessThan(u32, 100)) {
            0 => {
                // Crash a node, but keep a majority up.
                var down: u32 = 0;
                for (sim.up[0..sim.n]) |u| down += @intFromBool(!u);
                if (down < 2) sim.crash(r.uintLessThan(u8, sim.n));
            },
            1, 2 => {
                const id = r.uintLessThan(u8, sim.n);
                if (!sim.up[id]) sim.restart(id);
            },
            3 => {
                sim.heal();
                const a = r.uintLessThan(u8, sim.n);
                const b = r.uintLessThan(u8, sim.n);
                sim.isolate(if (a == b) &.{a} else &.{ a, b });
            },
            4, 5 => sim.heal(),
            else => {},
        };
        // A client sends a command every 8 ticks to the node that leads.
        if (t % 8 == 0 and t < 1700) if (sim.leader()) |l| {
            if (sim.nodes[l].propose(cmd) != null) cmd += 1;
        };
        sim.step();
        check.after(sim);
        if (check.first_problem != null) return;
    }
    // Liveness: after the calm ticks, one leader, and every node ran the
    // same commands.
    const l = sim.leader() orelse return;
    for (sim.nodes[0..sim.n]) |node| {
        if (node.total != sim.nodes[l].total or node.commit != sim.nodes[l].commit) return;
    }
    check.agreed = true;
}
```

*Quoted from the source: `chaos` from `snippets/28-raft/safety.zig`.*

## The program

```zig
const std = @import("std");
const raft = @import("election.zig");

const Check = struct {
    /// The leader of each term, the first time the checker sees one.
    leader_of: [4096]?u8 = @splat(null),
    /// Each committed entry, the first time a node commits it.
    committed: [raft.max_log]?raft.Entry = @splat(null),
    first_problem: ?Problem = null,
    commits: u32 = 0,
    agreed: bool = false,

    const Problem = struct { at: u64, what: []const u8, a: u32, b: u32, c: u32 };

    fn after(c: *Check, s: *const raft.Sim) void {
        for (s.nodes[0..s.n], 0..) |*node, i| {
            if (!s.up[i]) continue;
            // Election safety: at most one leader in each term.
            if (node.role == .leader and node.term < c.leader_of.len) {
                const seen = &c.leader_of[node.term];
                if (seen.* == null) seen.* = @intCast(i);
                if (seen.* != @as(u8, @intCast(i))) c.problem(s, "two leaders in term", node.term, seen.*.?, @intCast(i));
            }
            // State machine safety: a committed entry never changes.
            for (0..node.commit) |k| {
                const e = node.log[k];
                if (c.committed[k]) |old| {
                    if (old.term != e.term or old.cmd != e.cmd)
                        c.problem(s, "a committed entry changed, index", @intCast(k + 1), old.cmd, e.cmd);
                } else {
                    c.committed[k] = e;
                    c.commits += 1;
                }
            }
        }
    }

    fn problem(c: *Check, s: *const raft.Sim, what: []const u8, a: u32, b: u32, d: u32) void {
        if (c.first_problem == null) c.first_problem = .{ .at = s.now, .what = what, .a = a, .b = b, .c = d };
    }
};

/// One run: 1500 ticks of trouble, then 300 calm ticks. Every choice
/// comes from the seed, so a seed that fails, fails again in the same way.
fn chaos(seed: u64, opts: raft.Options, sim: *raft.Sim, check: *Check) void {
    sim.* = .init(5, seed, opts);
    sim.drop_percent = 10;
    check.* = .{};
    var prng: std.Random.DefaultPrng = .init(seed ^ 0x5EED);
    const r = prng.random();
    var cmd: u32 = 1;
    for (0..1800) |t| {
        const calm = t >= 1500;
        if (calm and t == 1500) {
            sim.heal();
            sim.drop_percent = 0;
            for (0..sim.n) |i| if (!sim.up[i]) sim.restart(@intCast(i));
        }
        if (!calm) switch (r.uintLessThan(u32, 100)) {
            0 => {
                // Crash a node, but keep a majority up.
                var down: u32 = 0;
                for (sim.up[0..sim.n]) |u| down += @intFromBool(!u);
                if (down < 2) sim.crash(r.uintLessThan(u8, sim.n));
            },
            1, 2 => {
                const id = r.uintLessThan(u8, sim.n);
                if (!sim.up[id]) sim.restart(id);
            },
            3 => {
                sim.heal();
                const a = r.uintLessThan(u8, sim.n);
                const b = r.uintLessThan(u8, sim.n);
                sim.isolate(if (a == b) &.{a} else &.{ a, b });
            },
            4, 5 => sim.heal(),
            else => {},
        };
        // A client sends a command every 8 ticks to the node that leads.
        if (t % 8 == 0 and t < 1700) if (sim.leader()) |l| {
            if (sim.nodes[l].propose(cmd) != null) cmd += 1;
        };
        sim.step();
        check.after(sim);
        if (check.first_problem != null) return;
    }
    // Liveness: after the calm ticks, one leader, and every node ran the
    // same commands.
    const l = sim.leader() orelse return;
    for (sim.nodes[0..sim.n]) |node| {
        if (node.total != sim.nodes[l].total or node.commit != sim.nodes[l].commit) return;
    }
    check.agreed = true;
}

var the_sim: raft.Sim = undefined;
var the_check: Check = .{};

fn campaign(out: *std.Io.Writer, seeds: u32, opts: raft.Options) !?u64 {
    var failed: u32 = 0;
    var first: ?u64 = null;
    var commits: u64 = 0;
    var agreed: u32 = 0;
    for (1..seeds + 1) |seed| {
        chaos(seed, opts, &the_sim, &the_check);
        commits += the_check.commits;
        agreed += @intFromBool(the_check.agreed);
        if (the_check.first_problem != null) {
            failed += 1;
            if (first == null) first = seed;
        }
    }
    try out.print("  {d} seeds, {d} entries committed, {d} seeds broke a rule\n", .{ seeds, commits, failed });
    try out.print("  {d} seeds ended with one leader and five equal totals\n", .{agreed});
    return first;
}

pub fn main(init: std.process.Init) !void {
    var buf: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &stdout.interface;
    defer out.flush() catch {};

    try out.writeAll("1. the rules as Raft states them\n");
    _ = try campaign(out, 100, .{});

    try out.writeAll("2. a node votes for any candidate, whatever its log\n");
    const opts: raft.Options = .{ .check_log_on_vote = false };
    const seed = (try campaign(out, 100, opts)) orelse return;
    chaos(seed, opts, &the_sim, &the_check);
    const p = the_check.first_problem.?;
    try out.print("  seed {d}, tick {d}: {s} {d}, was {d}, now {d}\n", .{ seed, p.at, p.what, p.a, p.b, p.c });
    for (the_sim.nodes[0..the_sim.n], 0..) |node, i| {
        try out.print("  node {d}: {t:<9} term {d:>3}, log {d:>3} entries, commit {d:>3}{s}\n", .{
            i, node.role, node.term, node.log_len, node.commit, if (the_sim.up[i]) "" else ", down",
        });
    }
}
```

*Runnable: compiled to WebAssembly and executed by CI against Zig master. (`28-raft.safety`)*

## What just happened

**100 seeds, no failure.** The checker saw almost 18,000 entries committed, and
not one changed. No term had two leaders. At the end of every seed, all five
nodes agreed.

That proves less than it sounds. It shows that these 100 runs had no failure. A
rare order of events can still hide in seed 101. More seeds and longer runs find
more, and real projects run millions of them.

**One rule off, and 94 seeds failed.** Step 2 turned off one check in
`onRequestVote`. With the check, a node votes only for a candidate whose log is
at least as complete as its own. Without it, a node with an old log can win an
election.

**Seed 1 shows the failure, at tick 750.** The table shows the five nodes at
that tick:

- Node 2 holds 67 entries, and its commit index is 67.
- Node 1 holds only 63 of them. It was down, or cut off, when the others stored
  entries 64 to 67.
- Node 1 won term 25 anyway, because nobody compared logs.
- As a new leader, it added its empty entry at index 64.
- Node 0 accepted that entry. A leader's log always wins, so node 0 replaced its
  own entry 64, the committed command 67, and removed everything after it.

Node 0 still says commit 67, but it holds only 64 entries. Its state machine
already added the old command 67. Node 2 loses the same entries at the next
message from node 1. A real server answers its client after a commit. So a
client heard that command 67 was done, and soon no log holds it.

**The rule works with a majority.** A committed entry is on a majority of nodes.
A candidate needs the votes of a majority. Two majorities share a node, so at
least one voter holds every committed entry. With the check on, that voter
refuses a candidate that lacks the entry. So every leader that can win already
holds every committed entry.

**The failures also stop the progress.** Only 6 seeds of 100 ended in agreement,
and the count of commits fell to about 4,100. The checker stops a seed at its
first failure, so most of those runs ended early.

## Check yourself

The checker writes down an entry the first time any node commits it. Why not
compare all five logs entry by entry after every tick instead?

Because the logs may disagree without a bug. A follower can lag behind, and an
old leader can hold entries that never committed. Raft allows both. Raft only
forbids a change to a committed entry. So the checker tests what Raft promises,
and nothing more strict.

## If you know C

A C implementation tested on a real network finds a bug like this one rarely,
and cannot make it happen again. Tests with real threads and real sockets add a
second problem: two runs of the same test differ, so a failure may never occur
again.

The fix is the shape of this section. Keep the node free of I/O, put the network
and the clock behind one seed, and then run the whole cluster in one thread.
FoundationDB made this method well known, and calls it deterministic simulation.
Jepsen tests real databases the other way: it runs them on real machines, cuts
the network, and then checks the history that clients saw.

[Implement From Scratch](https://website-seven-murex-43.vercel.app/raft-c) ends
its Raft guide with a chapter on testing.

## Where this section ends

The three chapters built Raft from a state machine with no I/O:

- A node votes once per term, and a majority of votes makes a leader.
- An entry commits when a majority holds it, and then it never changes.
- One seed drives the whole cluster, so a failed test gives a run you can
  repeat.

A real server adds a disk, sockets and clients around the same node. The
[networking section](https://www.ziglang.in/learn/networking/) shows how to keep a protocol apart from
its socket, and the [storage section](https://www.ziglang.in/learn/storage/) builds the log as a file.
