//! title: TCP Segments and the Handshake
//! The TCP header with its checksum, and the state machine: a handshake, data both ways, a close, and a reset.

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
