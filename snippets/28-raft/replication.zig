//! title: Log Replication
//! The leader copies its log to the others. A majority of copies commits an entry, and a minority leader loses what it wrote.

const std = @import("std");
const raft = @import("election.zig");

var s: raft.Sim = undefined;

fn logs(out: *std.Io.Writer) !void {
    for (s.nodes[0..s.n], 0..) |node, i| {
        try out.print("  node {d}{s} log:", .{ i, if (s.up[i]) "" else " (down)" });
        // Each entry as term:command. The command is an amount to add.
        for (node.log[0..node.log_len]) |e| try out.print(" {d}:{d}", .{ e.term, e.cmd });
        try out.print("  | commit {d}, total {d}\n", .{ node.commit, node.total });
    }
}

pub fn main(init: std.process.Init) !void {
    var buf: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &stdout.interface;
    defer out.flush() catch {};

    s = .init(5, 1, .{});
    const l1 = s.runUntilLeader(0, 100).?;
    try out.print("1. node {d} leads term {d}, and a client sends 10, 20, 30\n", .{ l1, s.nodes[l1].term });
    for ([_]u32{ 10, 20, 30 }) |cmd| _ = s.nodes[l1].propose(cmd);
    try logs(out);
    try out.writeAll("   the leader sends them with the next heartbeat\n");
    s.trace = out;
    s.trace_commit = true;
    s.runFor(8);
    s.trace = null;
    try logs(out);

    try out.print("2. node {d} and node {d} lose contact with the rest\n", .{ l1, (l1 + 1) % 5 });
    s.isolate(&.{ l1, (l1 + 1) % 5 });
    for ([_]u32{ 1000, 2000 }) |cmd| _ = s.nodes[l1].propose(cmd);
    s.runFor(10);
    try out.print("   node {d} still leads, but 2 copies of 1000 and 2000 are not a majority\n", .{l1});
    try logs(out);

    const l2 = s.runUntilLeader(s.nodes[l1].term, 100).?;
    try out.print("3. the other three elect node {d}, in term {d}, and take 40 and 50\n", .{ l2, s.nodes[l2].term });
    for ([_]u32{ 40, 50 }) |cmd| _ = s.nodes[l2].propose(cmd);
    s.runFor(10);
    try out.print("   two leaders, in two terms. Only node {d} can commit\n", .{l2});
    try logs(out);

    try out.writeAll("4. the network heals\n");
    s.heal();
    s.trace = out;
    s.trace_commit = false;
    s.runFor(15);
    s.trace = null;
    try logs(out);
    try out.writeAll("   1000 and 2000 are gone. No client was told that they committed\n");

    try out.print("5. node {d} crashes and misses 60. Then it restarts\n", .{(l2 + 1) % 5});
    s.crash((l2 + 1) % 5);
    _ = s.nodes[l2].propose(60);
    s.runFor(10);
    try logs(out);
    s.restart((l2 + 1) % 5);
    s.runFor(10);
    try logs(out);
}
