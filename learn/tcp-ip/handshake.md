# TCP Segments and the Handshake

> The TCP header and its checksum, sequence numbers that count bytes, and the states of one connection from the handshake to TIME-WAIT. A closed port answers with a reset.

IP carries packets between machines. TCP carries a stream of bytes between two
programs. A TCP packet is a **segment**: a TCP header and some data, inside an
IP packet from the [last chapter](https://www.ziglang.in/learn/tcp-ip/ip/).

A connection has two ends. Each end is an address and a **port**, a 16-bit
number that names one program on the machine. Here A is port 49152 at
`192.0.2.10`, and B is a server on port 80 at `203.0.113.20`. To keep the trace
short, this chapter connects A and B with a direct link, without the routers.

## The header

The TCP header is 20 bytes without options (RFC 9293):

| Bytes | Field |
| --- | --- |
| 0 to 3 | The source port and the destination port, 2 bytes each. |
| 4 to 7 | The **sequence number**: the number of the first byte in this segment. |
| 8 to 11 | The **acknowledgment number**: the next byte that this end expects. |
| 12 to 13 | The header length, and the flags `SYN`, `ACK`, `FIN`, `RST` and others. |
| 14 to 15 | The window: how many more bytes this end can take. |
| 16 to 19 | The checksum, and the urgent pointer, which programs rarely use. |

The checksum is the Internet checksum again, with one addition. Before the
segment, it adds a **pseudo-header**: both IP addresses, the protocol number and
the TCP length. These bytes are not sent. They tie the segment to its addresses,
so a segment that reaches the wrong machine fails the check.

## The program

```zig
const std = @import("std");
const ip = @import("ip.zig");

const Addr = ip.Addr;
const get16 = ip.get16;
const put16 = ip.put16;
const get32 = ip.get32;
const put32 = ip.put32;

pub const tcp_len = 20;

pub const Flags = bitpack struct(u8) {
    fin: bool = false,
    syn: bool = false,
    rst: bool = false,
    psh: bool = false,
    ack: bool = false,
    _: u3 = 0,

    pub fn format(f: Flags, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var n: usize = 0;
        inline for (.{ "syn", "fin", "rst", "ack" }) |name| {
            if (@field(f, name)) {
                if (n > 0) try w.writeByte('+');
                try w.writeAll(name);
                n += 1;
            }
        }
    }
};

pub const Seg = struct {
    src: Addr,
    dst: Addr,
    sport: u16,
    dport: u16,
    seq: u32,
    ack: u32 = 0,
    flags: Flags,
    window: u16 = 4096,
    data: []const u8 = "",

    /// SYN and FIN each take one sequence number, like one byte of data.
    /// So the ack of a SYN or a FIN is also a clear answer.
    pub fn len(s: Seg) u32 {
        return @as(u32, @intCast(s.data.len)) + @intFromBool(s.flags.syn) + @intFromBool(s.flags.fin);
    }
};

/// The TCP checksum also covers a "pseudo-header" from the IP layer:
/// both addresses, the protocol and the TCP length. So a segment that
/// arrives at the wrong address fails the check.
fn tcpChecksum(src: Addr, dst: Addr, segment: []const u8) u16 {
    var pseudo: [12]u8 = undefined;
    put32(&pseudo, 0, src.v);
    put32(&pseudo, 4, dst.v);
    pseudo[8] = 0;
    pseudo[9] = ip.proto_tcp;
    put16(&pseudo, 10, @intCast(segment.len));
    return ip.finish(ip.sum16(ip.sum16(0, &pseudo), segment));
}

pub fn encode(s: Seg) ip.Packet {
    var p: ip.Packet = .{ .len = ip.ip_len + tcp_len + s.data.len };
    const t = p.bytes[ip.ip_len..p.len];
    put16(t, 0, s.sport);
    put16(t, 2, s.dport);
    put32(t, 4, s.seq);
    put32(t, 8, s.ack);
    t[12] = 5 << 4; // header length: 5 words of 4 bytes, no options
    t[13] = @bitCast(s.flags);
    put16(t, 14, s.window);
    put16(t, 16, 0);
    put16(t, 18, 0); // the urgent pointer, unused
    @memcpy(t[tcp_len..], s.data);
    put16(t, 16, tcpChecksum(s.src, s.dst, t));
    ip.writeIp(&p.bytes, .{ .ttl = 64, .protocol = ip.proto_tcp, .src = s.src, .dst = s.dst }, t.len);
    return p;
}

pub const SegError = ip.IpError || error{ NotTcp, BadTcpChecksum };

/// The returned data points into the packet.
pub fn decode(p: *const ip.Packet) SegError!Seg {
    const h = try ip.readIp(p.slice());
    if (h.protocol != ip.proto_tcp or h.total < ip.ip_len + tcp_len) return error.NotTcp;
    const t = p.bytes[ip.ip_len..h.total];
    if (tcpChecksum(h.src, h.dst, t) != 0) return error.BadTcpChecksum;
    const off = @as(usize, t[12] >> 4) * 4;
    if (off < tcp_len or off > t.len) return error.NotTcp;
    return .{
        .src = h.src,
        .dst = h.dst,
        .sport = get16(t, 0),
        .dport = get16(t, 2),
        .seq = get32(t, 4),
        .ack = get32(t, 8),
        .flags = @bitCast(t[13]),
        .window = get16(t, 14),
        .data = t[off..],
    };
}

pub const State = enum {
    closed,
    listen,
    syn_sent,
    syn_received,
    established,
    fin_wait_1,
    fin_wait_2,
    close_wait,
    closing,
    last_ack,
    time_wait,
};

/// One end of one connection. Sequence numbers count bytes, and they
/// wrap at 2^32, so every addition wraps.
pub const Conn = struct {
    name: []const u8,
    state: State = .closed,
    ip: Addr,
    port: u16,
    peer: Addr = .{ .v = 0 },
    peer_port: u16 = 0,
    iss: u32,
    /// The oldest byte sent and not acked yet, and the next byte to send.
    snd_una: u32 = 0,
    snd_nxt: u32 = 0,
    /// The next byte expected from the peer.
    rcv_nxt: u32 = 0,
    got: [256]u8 = undefined,
    got_len: usize = 0,
};

pub const Net = struct {
    queue: [16]ip.Packet = undefined,
    len: usize = 0,
    conns: [2]*Conn,
    out: *std.Io.Writer,

    fn name(net: *Net, a: Addr) []const u8 {
        for (net.conns) |c| if (c.ip.v == a.v) return c.name;
        return "?";
    }

    pub fn send(net: *Net, s: Seg) !void {
        try net.out.print("  {s} > {s}  {f}  seq {d}", .{ net.name(s.src), net.name(s.dst), s.flags, s.seq });
        if (s.flags.ack) try net.out.print("  ack {d}", .{s.ack});
        if (s.data.len > 0) try net.out.print("  \"{s}\"", .{s.data});
        try net.out.writeByte('\n');
        net.queue[net.len] = encode(s);
        net.len += 1;
    }

    pub fn run(net: *Net) !void {
        while (net.len > 0) {
            const p = net.queue[0];
            @memmove(net.queue[0 .. net.len - 1], net.queue[1..net.len]);
            net.len -= 1;
            const s = decode(&p) catch |err| {
                try net.out.print("  dropped: {t}\n", .{err});
                continue;
            };
            for (net.conns) |c| {
                if (c.ip.v == s.dst.v) try net.arrive(c, s);
            }
        }
    }

    fn reply(net: *Net, c: *Conn, flags: Flags, data: []const u8) !void {
        try net.send(.{ .src = c.ip, .dst = c.peer, .sport = c.port, .dport = c.peer_port, .seq = c.snd_nxt, .ack = c.rcv_nxt, .flags = flags, .data = data });
        c.snd_nxt +%= @as(u32, @intCast(data.len)) + @intFromBool(flags.syn) + @intFromBool(flags.fin);
    }

    fn move(net: *Net, c: *Conn, to: State) !void {
        try net.out.print("    {s}: {t} -> {t}\n", .{ c.name, c.state, to });
        c.state = to;
    }

    /// Open a connection: send SYN.
    pub fn connect(net: *Net, c: *Conn, peer: Addr, port: u16) !void {
        c.peer = peer;
        c.peer_port = port;
        c.snd_una = c.iss;
        c.snd_nxt = c.iss;
        try net.reply(c, .{ .syn = true }, "");
        try net.move(c, .syn_sent);
    }

    pub fn write(net: *Net, c: *Conn, data: []const u8) !void {
        std.debug.assert(c.state == .established or c.state == .close_wait);
        try net.reply(c, .{ .ack = true, .psh = true }, data);
    }

    /// Close this side: send FIN. The other side can still send.
    pub fn close(net: *Net, c: *Conn) !void {
        try net.reply(c, .{ .fin = true, .ack = true }, "");
        try net.move(c, switch (c.state) {
            .established => .fin_wait_1,
            .close_wait => .last_ack,
            else => unreachable,
        });
    }

    fn arrive(net: *Net, c: *Conn, s: Seg) !void {
        if (c.port != s.dport or c.state == .closed) {
            // No connection and no listener on this port: refuse with a
            // reset. Never answer a reset with a reset.
            if (s.flags.rst) return;
            const seq = if (s.flags.ack) s.ack else 0;
            return net.send(.{ .src = s.dst, .dst = s.src, .sport = s.dport, .dport = s.sport, .seq = seq, .ack = s.seq +% s.len(), .flags = .{ .rst = true, .ack = !s.flags.ack } });
        }
        switch (c.state) {
            .listen => {
                if (!s.flags.syn) return;
                c.peer = s.src;
                c.peer_port = s.sport;
                c.rcv_nxt = s.seq +% 1;
                c.snd_una = c.iss;
                c.snd_nxt = c.iss;
                try net.reply(c, .{ .syn = true, .ack = true }, "");
                return net.move(c, .syn_received);
            },
            .syn_sent => {
                if (s.flags.rst and s.flags.ack and s.ack == c.snd_nxt) {
                    try net.out.print("    {s}: connection refused\n", .{c.name});
                    return net.move(c, .closed);
                }
                if (!(s.flags.syn and s.flags.ack and s.ack == c.snd_nxt)) return;
                c.rcv_nxt = s.seq +% 1;
                c.snd_una = s.ack;
                try net.reply(c, .{ .ack = true }, "");
                return net.move(c, .established);
            },
            else => {},
        }
        // In every other state, take only the next segment in order. The
        // link of this chapter loses nothing, so nothing else arrives.
        if (s.seq != c.rcv_nxt) return;
        if (s.flags.rst) return net.move(c, .closed);
        if (s.flags.ack) {
            const fin_acked = s.ack == c.snd_nxt;
            c.snd_una = s.ack;
            switch (c.state) {
                .syn_received => try net.move(c, .established),
                .fin_wait_1 => if (fin_acked) try net.move(c, .fin_wait_2),
                .closing => if (fin_acked) try net.move(c, .time_wait),
                .last_ack => if (fin_acked) return net.move(c, .closed),
                else => {},
            }
        }
        if (s.data.len > 0) {
            @memcpy(c.got[c.got_len..][0..s.data.len], s.data);
            c.got_len += s.data.len;
            c.rcv_nxt +%= @intCast(s.data.len);
        }
        if (s.flags.fin) {
            c.rcv_nxt +%= 1;
            switch (c.state) {
                .established => try net.move(c, .close_wait),
                .fin_wait_1 => try net.move(c, .closing),
                .fin_wait_2 => try net.move(c, .time_wait),
                else => {},
            }
        }
        // Acknowledge anything that took sequence numbers.
        if (s.len() > 0) try net.reply(c, .{ .ack = true }, "");
    }
};

pub fn main(init: std.process.Init) !void {
    var buf: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &stdout.interface;
    defer out.flush() catch {};

    // Each side starts its numbers at a random point. One seed makes them
    // the same in every run of this page.
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    var a: Conn = .{ .name = "A", .ip = ip.a_ip, .port = 49152, .iss = r.uintLessThan(u32, 100_000) };
    var b: Conn = .{ .name = "B", .ip = ip.b_ip, .port = 80, .iss = r.uintLessThan(u32, 100_000), .state = .listen };
    var net: Net = .{ .conns = .{ &a, &b }, .out = out };

    try out.writeAll("1. B listens on port 80. A connects\n");
    try net.connect(&a, b.ip, 80);
    try net.run();

    try out.writeAll("2. A sends 5 bytes, and B answers with 10\n");
    try net.write(&a, "hello");
    try net.run();
    try net.write(&b, "hi there. ");
    try net.run();

    try out.writeAll("3. A closes its side. B can still send, then B closes\n");
    try net.close(&a);
    try net.run();
    try net.write(&b, "bye.");
    try net.run();
    try net.close(&b);
    try net.run();
    try out.print("    A got: \"{s}\"\n", .{a.got[0..a.got_len]});
    try out.print("    A waits in time_wait, then closes. B is {t}\n", .{b.state});

    try out.writeAll("4. a corrupt segment, with one bit flipped in the data\n");
    var p = encode(.{ .src = a.ip, .dst = b.ip, .sport = 49153, .dport = 80, .seq = 1, .flags = .{ .syn = true }, .data = "x" });
    p.bytes[p.len - 1] ^= 0x10;
    net.queue[0] = p;
    net.len = 1;
    try net.run();

    try out.writeAll("5. A connects to port 81, where nothing listens\n");
    a.state = .closed;
    a.iss = r.uintLessThan(u32, 100_000);
    try net.connect(&a, b.ip, 81);
    try net.run();
}
```

*Runnable: compiled to WebAssembly and executed by CI against Zig master. (`30-tcp-ip.tcp`)*

The indented lines are changes of state. Each end of the connection has its own
state.

## What just happened

**Each side picked its own first number.** A started at 16672 and B at 97776.
These are the **initial sequence numbers**. One seed picks them here, so the
page gives the same trace each time.

**The handshake used three segments:**

1. A sent `SYN` with seq 16672. A was now `syn_sent`.
2. B answered `SYN+ACK` with its own seq 97776 and ack 16673. B was now
   `syn_received`.
3. A sent `ACK` with ack 97777. Both ends were now `established`.

A `SYN` carries no data, but it takes one sequence number. So "ack 16673" is a
clear answer to "seq 16672". The same is true for `FIN`. Each side now knows the
first number of the other side, and knows that the other side has its own.

**Sequence numbers count bytes, not segments.** A sent `hello`, 5 bytes, with
seq 16673. B answered with ack 16678: 16673 plus 5. B then sent 10 bytes with
seq 97777, and A answered with ack 97787. One number says how much of the stream
is at the receiver. The [sequence numbers
chapter](https://www.ziglang.in/learn/networking/sequence-numbers/) shows the same idea with one
number for each message.

**Each direction closes on its own.** A sent `FIN` and went to `fin_wait_1`.
That means "I have nothing more to send". B acked the `FIN` and went to
`close_wait`. Then B still sent `bye.`, and A received it. A connection with one
side closed is **half-closed**.

A program uses a half-close after it sends a whole request, to wait for the
whole answer. When B had no more data, it sent its own `FIN` and went to
`last_ack`. A acked it, and B was `closed`.

**A did not close at once. It waited in `time_wait`.** The last ack of A can get
lost. Then B sends its `FIN` again, and A must still be there to answer it.

Also, old segments of this connection can still be on the network. They must die
before a new connection uses the same two ports. So the end that closes first
waits for twice the **maximum segment lifetime**. RFC 793 set that lifetime to 2
minutes. Linux waits 60 seconds in `TIME_WAIT`.

**The full state machine has 11 states.** This trace used 10 of them. The other
one is `closing`: both sides send `FIN` at the same time, so each receives a
`FIN` before the ack of its own.

```zig
pub const State = enum {
    closed,
    listen,
    syn_sent,
    syn_received,
    established,
    fin_wait_1,
    fin_wait_2,
    close_wait,
    closing,
    last_ack,
    time_wait,
};
```

*Quoted from the source: `State` from `snippets/30-tcp-ip/tcp.zig`.*

**A segment with one bad bit never reached the state machine.** The TCP checksum
failed, so the stack dropped the segment, and nothing changed.

**A port with no listener answered with a reset.** A sent `SYN` to port 81.
Nothing listened there, so B answered `RST+ACK`, with ack 69075. The ack matched
the `SYN` of A, so A accepted the reset and gave up. In a C program, `connect`
then fails with `ECONNREFUSED`, "Connection refused". A reset is never sent in
answer to a reset, or two machines could reset each other forever.

## Check yourself

A server is in `syn_received` after it sends `SYN+ACK`. It keeps a record of the
half-open connection until the final `ACK` arrives. What can an attacker do with
many `SYN` segments from false source addresses?

The final `ACK` never comes, because the false addresses never got the
`SYN+ACK`. The server keeps every record until a timer ends it. With enough
`SYN` segments, the table of half-open connections fills, and real clients
cannot connect. This is a **SYN flood**. **SYN cookies** are a defence: the
server keeps no record at all, and puts what it needs into its initial sequence
number. A real final `ACK` carries that number back, plus 1.

## If you know C

The C calls map onto the states. `listen` puts a socket in `listen`. `connect`
sends `SYN`, and returns when the connection is `established`. `accept` returns
a connection that finished its handshake. `close` sends `FIN`, and
`shutdown(fd, SHUT_WR)` sends `FIN` but the socket can still read: the
half-close of this chapter.

`ss -tan` on Linux lists every TCP socket with its state, such as `ESTAB`,
`TIME-WAIT` or `CLOSE-WAIT`. Many sockets in `CLOSE-WAIT` usually mean that a
program does not close the connections that its peers closed.

Real stacks do not let a seed pick the initial sequence numbers. RFC 6528 asks
for a number that an attacker cannot guess, made from the two addresses, the two
ports, a secret and a clock. An attacker who can guess the numbers can put false
data into another machine's connection, and never see one of its packets.

[Implement From
Scratch](https://website-seven-murex-43.vercel.app/tcp-ip-stack-c) covers TCP
segments, the handshake and closing in C.

Next: [loss, order and retransmission](https://www.ziglang.in/learn/tcp-ip/reliable/).
