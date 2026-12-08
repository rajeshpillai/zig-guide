# Log Replication

> The leader copies a log of commands to the others. A majority of copies commits an entry. A leader without a majority loses what it wrote, and a restarted node catches up.

The [last chapter](https://www.ziglang.in/learn/raft/election/) elected a leader. This chapter gives
the leader work.

Each node has a **log**: a list of commands, in order. Each entry holds a
command and the term in which a leader added it. A client sends a command to the
leader. The leader adds it to its own log and copies it to the others. Each node
then runs the commands of the log, in order, on its **state machine**.

The state machine here is one counter, and each command is an amount to add. In
etcd, the state machine is a key-value store. The idea is the same: five logs
that agree give five state machines that agree.

The program prints each entry as `term:command`. So `3:40` means "add 40", added
by the leader of term 3. A command of 0 does nothing. The program runs the same
seed as the last chapter.

## The program

```zig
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
```

*Runnable: compiled to WebAssembly and executed by CI against Zig master. (`28-raft.replication`)*

## What just happened

**A new leader starts with an empty entry.** Node 2 won term 1 and at once added
`1:0` to its log. The reason for this entry is the commit rule below. Then the
client sent 10, 20 and 30.

**The leader sends entries in the heartbeat.** An AppendEntries message carries
the new entries, and also the index and term of the entry just before them. A
follower accepts the entries only if its own log has that entry, with that term:

```zig
    /// Accept entries only if this log has the entry before them, with the
    /// same term. Then this log and the leader's log agree up to there.
    fn onAppend(node: *Node, m: Msg, a: Msg.Append, out: *Outbox) void {
        if (m.term < node.term) return node.reply(out, m.from, false, node.log_len);
        node.role = .follower;
        node.leader = m.from;
        node.resetTimeout();
        if (a.prev_index > node.log_len or node.termAt(a.prev_index) != a.prev_term) {
            // Tell the leader how long this log is, so it can step back.
            return node.reply(out, m.from, false, @min(node.log_len, a.prev_index -| 1));
        }
        for (a.entries[0..a.count], 0..) |e, i| {
            const index = a.prev_index + 1 + @as(u32, @intCast(i));
            if (index <= node.log_len) {
                if (node.log[index - 1].term == e.term) continue;
                // A conflict: this entry and all after it never committed.
                node.log_len = index - 1;
            }
            if (node.log_len == max_log) break;
            node.log[node.log_len] = e;
            node.log_len += 1;
        }
        const last_new = a.prev_index + a.count;
        if (a.commit > node.commit) node.commit = @min(a.commit, last_new);
        node.reply(out, m.from, true, last_new);
    }
```

*Quoted from the source: `onAppend` from `snippets/28-raft/election.zig`.*

That one check keeps the logs in order. If a follower accepts entry 5, its entry
4 matches the leader's entry 4. The leader checked entry 3 in the same way when
it sent entry 4, and so on back to the start. So two logs that agree on one
entry agree on every entry before it.

**An entry commits when a majority has it.** By tick 20, at least three nodes
had all four entries, and the leader moved its commit index to 4. Only then did
it run the commands: total 60. The followers learn the new commit index from the
next message of the leader. That is why they still showed `commit 1` at the end
of step 1.

```zig
    /// An entry commits when a majority holds it, and it is from the
    /// leader's own term. Older entries commit with it, never by a count.
    fn advanceCommit(node: *Node) void {
        var index = node.log_len;
        while (index > node.commit and node.log[index - 1].term == node.term) : (index -= 1) {
            var copies: u32 = 0;
            for (node.match_index[0..node.n]) |mi| copies += @intFromBool(mi >= index);
            if (copies * 2 > node.n) {
                node.commit = index;
                break;
            }
        }
        node.apply();
    }
```

*Quoted from the source: `advanceCommit` from `snippets/28-raft/election.zig`.*

**A leader without a majority cannot commit.** In step 2, node 2 kept its role,
because nothing told it otherwise. It took 1000 and 2000. But only node 3 could
receive them, and 2 copies of 5 are not a majority. The commit index stayed 4. A
client of node 2 waits, and gets no answer.

**The majority went on without it.** Nodes 0, 1 and 4 heard no leader, so they
held an election. Node 4 won term 3, added `3:0`, and took 40 and 50. Three
copies made those entries committed, and the total became 150. For a while there
were two leaders, in two terms. Only one of them could commit.

**When the network healed, the old entries went.** Node 2 received a message
with term 3, and became a follower. Node 4 then found where the logs of nodes 2
and 3 agreed with its own log: entry 4. Node 4 replaced everything after it with
its own entries. So 1000 and 2000 are gone from every log.

That loss is correct. Those entries never committed, so no client heard that
they were done. Raft only promises to keep committed entries.

**A restarted node catches up.** Node 0 was down while the leader added
60. The leader sent node 0 the entries it lacked, again and again, and node 0
    had them
all within 10 ticks of the restart.

The restart also cleared node 0's counter. A restarted node keeps its log but
not its commit index. It learns the commit index from the leader, then runs its
log again from the first entry. The total came back as 210, the same as on every
other node.

**Why the empty entry?** A leader commits an entry by counting copies only for
entries of its own term. An older entry commits when a newer entry after it
commits. Without that rule, a later leader can still replace an entry that a
majority stores. The Raft paper shows the sequence of crashes that does it, in
its Figure 8.

The empty entry gives each new leader an entry of its own term at once. So the
entries from older terms commit before the next client sends anything.

## Check yourself

Node 2 was the leader in step 2, and it had 1000 in its log. Could node 2 tell a
client that 1000 was safe? What would that cost?

No. Node 2 never had a majority of copies, so it never moved its commit index
past 4. If it answered the client anyway, the client would believe in a write
that step 4 then removed from every log. A leader answers only after the commit.

## If you know C

The Raft paper gives each message as a table of fields: `term`, `leaderId`,
`prevLogIndex`, `prevLogTerm`, `entries[]` and `leaderCommit`. In C these are
often one `struct` each, sent as bytes on a socket. Here `Msg.Append` has the
same fields, and a tagged `union` carries the four kinds of message.

This leader steps back one entry at a time when a follower refuses. A follower
here also returns the length of its log, so the leader can jump. The Raft paper
gives a faster way. The follower returns the term of the entry that does not
match, and the leader skips that whole term.

The log here is a fixed array in memory. A real log is a file, and each node
calls `fsync` before it answers. The [write-ahead log
chapter](https://www.ziglang.in/learn/storage/kvstore/) builds such a file.

[Implement From Scratch](https://website-seven-murex-43.vercel.app/raft-c)
covers log replication, the commit rule and persistence in C.

Next: [testing Raft](https://www.ziglang.in/learn/raft/testing/).
