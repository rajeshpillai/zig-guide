# Leader Election

> Five servers must agree on one leader, with no clock they share and a network that loses messages. Terms, votes and random timeouts, in a simulation that one seed controls.

One server that holds your data is one server that can fail. So you keep copies
on five servers. Then the five copies must stay the same, while servers crash,
restart, and lose messages.

**Raft** is a set of rules for this problem. Diego Ongaro and John Ousterhout
published it in 2014. Their aim was an algorithm that people can understand.
etcd and Consul use it, and Kubernetes keeps its state in etcd by default.

Raft splits the problem in two:

1. **Election.** The five servers pick one leader. All writes go through it.
2. **Replication.** The leader copies each write to the others, and calls it
   safe when a majority has a copy.

This chapter is the election. The [next chapter](https://www.ziglang.in/learn/raft/replication/) is
the replication.

## No I/O in the node

A Raft node here does not read a socket or a clock. It has two inputs:

- `tick`: one unit of time passed.
- `receive`: a message arrived.

Each input can put messages into an `Outbox`. The node never sends them itself.
A small simulation, `Sim`, delivers them after 1 to 3 ticks, or drops them. The
simulation takes all its random numbers from one seed.

So a run is a function of its seed. The same seed gives the same elections, the
same lost messages and the same output, on your machine and in this page. A bug
that appears once appears again for that seed, every time. The [third
chapter](https://www.ziglang.in/learn/raft/testing/) uses that to test thousands of runs.

## The program

```zig
const std = @import("std");

pub const max_nodes = 5;
pub const max_log = 256;
/// The most entries in one AppendEntries message.
pub const max_batch = 4;
/// Time is a count of ticks. A leader sends a heartbeat every 3 ticks.
pub const heartbeat_ticks = 3;
/// A follower waits 10 to 19 ticks for a leader, then starts an election.
pub const timeout_min = 10;
pub const timeout_max = 20;

pub const Role = enum { follower, candidate, leader };

/// One log entry. `cmd` is an amount to add to a counter. 0 is a no-op.
pub const Entry = struct { term: u32, cmd: u32 };

pub const Msg = struct {
    from: u8,
    to: u8,
    term: u32,
    body: Body,

    pub const Body = union(enum) {
        request_vote: struct { last_index: u32, last_term: u32 },
        vote: bool,
        append: Append,
        append_reply: struct { ok: bool, match: u32 },
    };

    pub const Append = struct {
        prev_index: u32,
        prev_term: u32,
        entries: [max_batch]Entry = undefined,
        count: u8 = 0,
        commit: u32,
    };
};

/// The node never sends anything itself. It puts messages here, and the
/// caller decides what happens to them.
pub const Outbox = struct {
    msgs: [64]Msg = undefined,
    len: usize = 0,

    fn send(o: *Outbox, m: Msg) void {
        o.msgs[o.len] = m;
        o.len += 1;
    }
};

pub const Options = struct {
    /// Raft refuses a vote to a candidate whose log is behind. Turn this
    /// off to see what the rule protects.
    check_log_on_vote: bool = true,
};

pub const Node = struct {
    id: u8,
    n: u8,
    opts: Options,

    // A real server writes these three to disk before it answers any
    // message. They must survive a crash.
    term: u32 = 0,
    voted_for: ?u8 = null,
    log: [max_log]Entry = undefined,
    log_len: u32 = 0,

    // These are lost in a crash.
    role: Role = .follower,
    leader: ?u8 = null,
    commit: u32 = 0,
    elapsed: u32 = 0,
    timeout: u32 = 0,
    votes: u8 = 0,
    next_index: [max_nodes]u32 = @splat(1),
    match_index: [max_nodes]u32 = @splat(0),
    /// The state machine: the sum of the applied commands.
    applied: u32 = 0,
    total: u64 = 0,
    prng: std.Random.DefaultPrng,

    pub fn init(id: u8, n: u8, seed: u64, opts: Options) Node {
        var node: Node = .{ .id = id, .n = n, .opts = opts, .prng = .init(seed *% 1000 +% id) };
        node.resetTimeout();
        return node;
    }

    /// A random timeout, new each time. If every node waited the same
    /// time, every node would start an election at the same tick.
    fn resetTimeout(node: *Node) void {
        node.elapsed = 0;
        node.timeout = timeout_min + node.prng.random().uintLessThan(u32, timeout_max - timeout_min);
    }

    pub fn termAt(node: *const Node, index: u32) u32 {
        return if (index == 0) 0 else node.log[index - 1].term;
    }

    fn lastTerm(node: *const Node) u32 {
        return node.termAt(node.log_len);
    }

    /// One unit of time.
    pub fn tick(node: *Node, out: *Outbox) void {
        node.elapsed += 1;
        if (node.role == .leader) {
            if (node.elapsed >= heartbeat_ticks) {
                node.elapsed = 0;
                node.broadcastAppend(out);
            }
        } else if (node.elapsed >= node.timeout) {
            node.startElection(out);
        }
    }

    /// No leader spoke for a whole timeout. Ask the others for their votes
    /// in a new term, and vote for yourself.
    fn startElection(node: *Node, out: *Outbox) void {
        node.term += 1;
        node.role = .candidate;
        node.voted_for = node.id;
        node.votes = bit(node.id);
        node.leader = null;
        node.resetTimeout();
        for (0..node.n) |p| {
            if (p == node.id) continue;
            out.send(.{ .from = node.id, .to = @intCast(p), .term = node.term, .body = .{
                .request_vote = .{ .last_index = node.log_len, .last_term = node.lastTerm() },
            } });
        }
    }

    pub fn receive(node: *Node, m: Msg, out: *Outbox) void {
        // A higher term anywhere means that this node is out of date. Take
        // the term, forget the old vote, and become a follower.
        if (m.term > node.term) {
            node.term = m.term;
            node.voted_for = null;
            node.role = .follower;
            node.leader = null;
        }
        switch (m.body) {
            .request_vote => |rv| node.onRequestVote(m, rv.last_index, rv.last_term, out),
            .vote => |granted| node.onVote(m, granted, out),
            .append => |a| node.onAppend(m, a, out),
            .append_reply => |r| node.onAppendReply(m, r.ok, r.match, out),
        }
        node.apply();
    }

    /// One vote in each term, and only for a log that is at least as
    /// complete as this node's own log.
    fn onRequestVote(node: *Node, m: Msg, last_index: u32, last_term: u32, out: *Outbox) void {
        const log_ok = !node.opts.check_log_on_vote or last_term > node.lastTerm() or
            (last_term == node.lastTerm() and last_index >= node.log_len);
        const free = node.voted_for == null or node.voted_for == m.from;
        const grant = m.term == node.term and free and log_ok;
        if (grant) {
            node.voted_for = m.from;
            node.resetTimeout();
        }
        out.send(.{ .from = node.id, .to = m.from, .term = node.term, .body = .{ .vote = grant } });
    }

    /// A majority of the votes makes a leader. With 5 nodes, 3 votes.
    fn onVote(node: *Node, m: Msg, granted: bool, out: *Outbox) void {
        if (node.role != .candidate or m.term != node.term or !granted) return;
        node.votes |= bit(m.from);
        if (@as(u32, @popCount(node.votes)) * 2 > node.n) node.becomeLeader(out);
    }

    fn becomeLeader(node: *Node, out: *Outbox) void {
        node.role = .leader;
        node.leader = node.id;
        node.elapsed = 0;
        for (0..node.n) |p| {
            node.next_index[p] = node.log_len + 1;
            node.match_index[p] = 0;
        }
        // An empty entry in the new term. The replication chapter shows why.
        _ = node.propose(0);
        node.broadcastAppend(out);
    }

    /// Add a command to the leader's log. It is not safe yet: only a
    /// majority of copies makes it committed.
    pub fn propose(node: *Node, cmd: u32) ?u32 {
        if (node.role != .leader or node.log_len == max_log) return null;
        node.log[node.log_len] = .{ .term = node.term, .cmd = cmd };
        node.log_len += 1;
        node.match_index[node.id] = node.log_len;
        return node.log_len;
    }

    fn broadcastAppend(node: *Node, out: *Outbox) void {
        for (0..node.n) |p| {
            if (p != node.id) node.sendAppend(out, @intCast(p));
        }
    }

    /// Send the entries from `next_index` on, with the index and term of
    /// the entry before them. With no entries, this is a heartbeat.
    fn sendAppend(node: *Node, out: *Outbox, peer: u8) void {
        const next = node.next_index[peer];
        var a: Msg.Append = .{ .prev_index = next - 1, .prev_term = node.termAt(next - 1), .commit = node.commit };
        while (a.count < max_batch and next + a.count <= node.log_len) : (a.count += 1) {
            a.entries[a.count] = node.log[next - 1 + a.count];
        }
        out.send(.{ .from = node.id, .to = peer, .term = node.term, .body = .{ .append = a } });
    }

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

    fn reply(node: *Node, out: *Outbox, to: u8, ok: bool, match: u32) void {
        out.send(.{ .from = node.id, .to = to, .term = node.term, .body = .{
            .append_reply = .{ .ok = ok, .match = match },
        } });
    }

    fn onAppendReply(node: *Node, m: Msg, ok: bool, match: u32, out: *Outbox) void {
        if (node.role != .leader or m.term != node.term) return;
        if (ok) {
            node.match_index[m.from] = @max(node.match_index[m.from], match);
            node.next_index[m.from] = node.match_index[m.from] + 1;
            node.advanceCommit();
        } else {
            // Step back to where the follower's log may agree, and try again.
            node.next_index[m.from] = @max(1, @min(node.next_index[m.from] - 1, match + 1));
            node.sendAppend(out, m.from);
        }
    }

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

    /// Run the committed commands on the state machine, in log order.
    fn apply(node: *Node) void {
        while (node.applied < node.commit) {
            node.total += node.log[node.applied].cmd;
            node.applied += 1;
        }
    }

    /// A crash and a restart: keep the term, the vote and the log, as from
    /// a disk. Everything else starts again. The commit index too: the next
    /// leader tells this node how far it is safe to apply.
    pub fn restart(node: *Node) void {
        const saved = node.*;
        node.* = .init(saved.id, saved.n, saved.term +% 77, saved.opts);
        node.term = saved.term;
        node.voted_for = saved.voted_for;
        node.log = saved.log;
        node.log_len = saved.log_len;
    }
};

fn bit(id: u8) u8 {
    return @as(u8, 1) << @intCast(id);
}

/// The network and the clock. Each message waits 1 to 3 ticks. A cut link
/// or a crashed node drops it, and `drop_percent` drops some at random.
pub const Sim = struct {
    n: u8,
    nodes: [max_nodes]Node,
    up: [max_nodes]bool = @splat(true),
    link: [max_nodes][max_nodes]bool = @splat(@splat(true)),
    flight: [1024]Flight = undefined,
    flight_len: usize = 0,
    now: u64 = 0,
    prng: std.Random.DefaultPrng,
    drop_percent: u32 = 0,
    trace: ?*std.Io.Writer = null,
    trace_commit: bool = false,

    const Flight = struct { at: u64, msg: Msg };

    pub fn init(n: u8, seed: u64, opts: Options) Sim {
        var s: Sim = .{ .n = n, .nodes = undefined, .prng = .init(seed) };
        for (0..n) |i| s.nodes[i] = .init(@intCast(i), n, seed, opts);
        return s;
    }

    pub fn step(s: *Sim) void {
        s.now += 1;
        // Deliver what is due, in the order of the sends.
        var due: [1024]Msg = undefined;
        var due_len: usize = 0;
        var keep: usize = 0;
        for (s.flight[0..s.flight_len]) |f| {
            if (f.at <= s.now) {
                due[due_len] = f.msg;
                due_len += 1;
            } else {
                s.flight[keep] = f;
                keep += 1;
            }
        }
        s.flight_len = keep;
        for (due[0..due_len]) |m| {
            if (s.up[m.to]) s.run(m.to, m);
        }
        for (0..s.n) |i| {
            if (s.up[i]) s.run(@intCast(i), null);
        }
    }

    fn run(s: *Sim, id: u8, m: ?Msg) void {
        const node = &s.nodes[id];
        // A copy of the node costs 2 KB. Make it only for the trace.
        const before: ?Node = if (s.trace != null) node.* else null;
        var out: Outbox = .{};
        if (m) |msg| node.receive(msg, &out) else node.tick(&out);
        if (before) |b| s.observe(b, node);
        for (out.msgs[0..out.len]) |msg| s.post(msg);
    }

    fn post(s: *Sim, m: Msg) void {
        const r = s.prng.random();
        // Draw both numbers for every message, so that a cut link does not
        // change the random numbers of the messages after it.
        const roll = r.uintLessThan(u32, 100);
        const delay = 1 + r.uintLessThan(u32, 3);
        if (!s.link[m.from][m.to] or roll < s.drop_percent) return;
        if (s.flight_len == s.flight.len) return;
        s.flight[s.flight_len] = .{ .at = s.now + delay, .msg = m };
        s.flight_len += 1;
    }

    fn observe(s: *Sim, before: Node, after: *const Node) void {
        const out = s.trace orelse return;
        if (after.voted_for != before.voted_for and after.voted_for != null and after.voted_for != after.id) {
            out.print("  t={d:>3}  node {d} votes for node {d} in term {d}\n", .{ s.now, after.id, after.voted_for.?, after.term }) catch {};
        }
        if (after.role != before.role or (after.term != before.term and after.role != .follower)) {
            out.print("  t={d:>3}  node {d} is {t} in term {d}\n", .{ s.now, after.id, after.role, after.term }) catch {};
        }
        if (s.trace_commit and after.commit != before.commit) {
            out.print("  t={d:>3}  node {d} commits up to {d}, total {d}\n", .{ s.now, after.id, after.commit, after.total }) catch {};
        }
    }

    /// The live leader with the highest term, if there is one.
    pub fn leader(s: *const Sim) ?u8 {
        var best: ?u8 = null;
        for (0..s.n) |i| {
            const node = &s.nodes[i];
            if (!s.up[i] or node.role != .leader) continue;
            if (best == null or node.term > s.nodes[best.?].term) best = @intCast(i);
        }
        return best;
    }

    /// Run until some node leads a term after `after`. An old leader that
    /// lost contact still thinks it leads, so any leader is not enough.
    pub fn runUntilLeader(s: *Sim, after: u32, limit: u32) ?u8 {
        const end = s.now + limit;
        while (s.now < end) {
            s.step();
            if (s.leader()) |l| if (s.nodes[l].term > after) return l;
        }
        return null;
    }

    pub fn runFor(s: *Sim, ticks: u32) void {
        for (0..ticks) |_| s.step();
    }

    pub fn crash(s: *Sim, id: u8) void {
        s.up[id] = false;
    }

    pub fn restart(s: *Sim, id: u8) void {
        s.nodes[id].restart();
        s.up[id] = true;
    }

    /// Cut every link between the nodes in `group` and the other nodes.
    pub fn isolate(s: *Sim, group: []const u8) void {
        for (0..s.n) |a| for (0..s.n) |b| {
            const in_a = std.mem.findScalar(u8, group, @intCast(a)) != null;
            const in_b = std.mem.findScalar(u8, group, @intCast(b)) != null;
            if (in_a != in_b) s.link[a][b] = false;
        };
    }

    pub fn heal(s: *Sim) void {
        s.link = @splat(@splat(true));
    }
};

pub fn main(init: std.process.Init) !void {
    var buf: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &stdout.interface;
    defer out.flush() catch {};

    var s: Sim = .init(5, 1, .{});
    s.trace = out;

    try out.writeAll("1. five followers, each with its own timeout\n  timeouts:");
    for (s.nodes[0..s.n]) |node| try out.print(" {d}", .{node.timeout});
    try out.writeByte('\n');
    const first = s.runUntilLeader(0, 100).?;

    try out.writeAll("2. thirty ticks of heartbeats: nothing changes\n");
    s.runFor(30);
    try out.print("  t={d:>3}  leader {d}, every term:", .{ s.now, first });
    for (s.nodes[0..s.n]) |node| try out.print(" {d}", .{node.term});
    try out.writeByte('\n');

    try out.print("3. node {d} crashes\n", .{first});
    s.crash(first);
    const second = s.runUntilLeader(s.nodes[first].term, 100).?;

    try out.print("4. node {d} restarts, with the term it had\n", .{first});
    s.restart(first);
    s.runFor(10);
    try out.print("  t={d:>3}  leader {d}, every term:", .{ s.now, second });
    for (s.nodes[0..s.n]) |node| try out.print(" {d}", .{node.term});
    try out.writeByte('\n');
}
```

*Runnable: compiled to WebAssembly and executed by CI against Zig master. (`28-raft.election`)*

## What just happened

**Each node waits for a random time.** A follower expects a message from a
leader. If none comes for a whole timeout, it starts an election. The timeouts
here are 10 to 19 ticks, a new random value each time. The Raft paper suggests
150 to 300 milliseconds on a real network.

If every node had the same timeout, all five would start an election at the same
tick. Each would vote for itself, and nobody would win. The random value makes
one node, usually, start before the others.

**An election is a new term.** Time in Raft is a sequence of **terms**, numbered
1, 2, 3 and on. A candidate adds 1 to its term, votes for itself, and asks the
others for their votes. Each node gives one vote in each term, to the first
candidate that asks. A candidate needs a majority: 3 votes of 5.

```zig
    /// A majority of the votes makes a leader. With 5 nodes, 3 votes.
    fn onVote(node: *Node, m: Msg, granted: bool, out: *Outbox) void {
        if (node.role != .candidate or m.term != node.term or !granted) return;
        node.votes |= bit(m.from);
        if (@as(u32, @popCount(node.votes)) * 2 > node.n) node.becomeLeader(out);
    }
```

*Quoted from the source: `onVote` from `snippets/28-raft/election.zig`.*

**Two candidates in term 1, and still one leader.** Nodes 2 and 4 both had a
timeout of 10. Both started term 1 at tick 10. Node 2's requests arrived first,
so nodes 0, 1 and 3 voted for it. Node 4 had only its own vote.

A vote takes 1 to 3 ticks to arrive. Node 2 became leader at tick 14, when the
third vote reached it.

**A heartbeat keeps the leader in place.** A leader sends a message every 3
ticks, with or without data. Each message resets the timeout of each follower,
so no follower starts an election. Node 4 became a follower again at tick 15,
when the first heartbeat arrived. Then for 30 ticks, nothing changed.

**The crash in step 3 caused a split vote.** Node 2 stopped. The others waited
until their timeouts ran out:

- In term 2, node 3 got the vote of node 0, and node 4 got the vote of node 1.
  Each had 2 votes of 5. Nobody won.
- In term 3, nodes 0, 1 and 3 all became candidates. Each voted for itself
  first. Node 0 also got the vote of node 4, so it had 2 votes. Again nobody
  won.
- In term 4, node 4 asked before the others, got 3 more votes, and won.

Each failed term cost one timeout, and the random values ended the run of
failures. With 4 live nodes of 5, a leader still needs 3 votes. A majority of 5
is 3, whatever the number of live nodes.

**The old leader came back and gave way.** Node 2 restarted in term 1. The first
heartbeat from node 4 carried term 4. A node that sees a higher term takes that
term and becomes a follower, at once. This one rule stops an old leader after it
returns.

```zig
    pub fn receive(node: *Node, m: Msg, out: *Outbox) void {
        // A higher term anywhere means that this node is out of date. Take
        // the term, forget the old vote, and become a follower.
        if (m.term > node.term) {
            node.term = m.term;
            node.voted_for = null;
            node.role = .follower;
            node.leader = null;
        }
        switch (m.body) {
            .request_vote => |rv| node.onRequestVote(m, rv.last_index, rv.last_term, out),
            .vote => |granted| node.onVote(m, granted, out),
            .append => |a| node.onAppend(m, a, out),
            .append_reply => |r| node.onAppendReply(m, r.ok, r.match, out),
        }
        node.apply();
    }
```

*Quoted from the source: `receive` from `snippets/28-raft/election.zig`.*

**Why a majority?** Two majorities of 5 always share at least one node. That
node votes once in each term. So two leaders in the same term are not possible.
With 5 nodes, Raft works while any 3 are up and can talk to each other.

## Check yourself

A cluster has 4 nodes. How many can fail before it cannot elect a leader?
Compare this with a cluster of 3.

A majority of 4 is 3, so the cluster stops when 2 nodes fail. It survives only 1
failure. A cluster of 3 needs 2 votes, so it also survives 1 failure. The fourth
node adds a server and adds no safety. That is why Raft clusters usually have 3
or 5 nodes.

## If you know C

A C implementation can have the same shape as this one: a `struct` for the node,
and functions that take an event and return messages. The program around it owns
the sockets and the timer. Such a node is easy to test, because a test can call
the functions directly.

The real server must also save the term, the vote and the log to disk before it
answers any message. Otherwise a node that crashes after a vote can restart,
forget the vote, and vote a second time in the same term. `Node.restart` here
keeps those three fields and resets everything else, as a disk would.

[Implement From Scratch](https://website-seven-murex-43.vercel.app/raft-c)
builds Raft in C, from a state machine with no I/O to a server with clients.

Next: [log replication](https://www.ziglang.in/learn/raft/replication/).
