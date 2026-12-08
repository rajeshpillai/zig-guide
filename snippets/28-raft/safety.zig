//! title: Testing Raft
//! Many seeds of crashes, partitions and lost messages, with the safety rules checked after every tick. Then one rule off.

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
