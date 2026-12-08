# IPv4, ICMP and the Checksum

> Build an IPv4 packet and an ICMP echo as bytes, and send them through two routers. The Internet checksum catches a flipped bit, and the TTL field gives a small traceroute.

A program that uses a socket hands bytes to the kernel. The kernel adds headers,
and the bytes leave as a packet. The [socket
chapter](https://www.ziglang.in/learn/networking/what-is-a-socket/) starts at the socket. This section
starts below it, at the headers.

The section has three layers, one in each chapter:

1. **IP** carries one packet from one address to another, across routers. It
   promises nothing: a packet can be lost, damaged, or late.
2. **TCP** turns packets into a connection between two programs.
3. **Reliability**: TCP sends again what IP lost, and puts the bytes back in
   order.

All three build packets as real bytes, in the formats of the standards. A queue
of packets plays the part of the wires between the machines.

## The network

The program has two hosts and two routers:

```
A 192.0.2.10 -- 192.0.2.1 R1 198.51.100.1 -- 198.51.100.2 R2 203.0.113.1 -- 203.0.113.20 B
```

A router has one address on each network that it joins. The addresses come from
the three ranges that RFC 5737 sets aside for documentation, so they can never
belong to a real machine.

Each node has a routing table. A host has one route, the **default route**: send
everything to the nearest router. A router picks the route whose prefix matches
the most bits. R1 knows that `192.0.2.0/24` is next to it, and sends everything
else to R2.

## The program

```zig
const std = @import("std");

/// The Internet checksum (RFC 1071). Add the bytes as 16-bit big-endian
/// numbers, add each carry back into the low 16 bits, and invert the
/// result. Over data that already holds its own checksum, it gives 0.
pub fn checksum(data: []const u8) u16 {
    return finish(sum16(0, data));
}

/// The sum without the final step, so a caller can add two pieces.
pub fn sum16(start: u32, data: []const u8) u32 {
    var sum = start;
    var i: usize = 0;
    while (i + 1 < data.len) : (i += 2) sum += (@as(u32, data[i]) << 8) | data[i + 1];
    if (data.len % 2 == 1) sum += @as(u32, data[data.len - 1]) << 8;
    return sum;
}

pub fn finish(start: u32) u16 {
    var sum = start;
    while (sum > 0xFFFF) sum = (sum & 0xFFFF) + (sum >> 16);
    return ~@as(u16, @intCast(sum));
}

pub fn get16(b: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, b[off..][0..2], .big);
}

pub fn put16(b: []u8, off: usize, v: u16) void {
    std.mem.writeInt(u16, b[off..][0..2], v, .big);
}

pub fn get32(b: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, b[off..][0..4], .big);
}

pub fn put32(b: []u8, off: usize, v: u32) void {
    std.mem.writeInt(u32, b[off..][0..4], v, .big);
}

/// An IPv4 address, printed as four numbers with dots.
pub const Addr = struct {
    v: u32,

    pub fn of(a: u8, b: u8, c: u8, d: u8) Addr {
        return .{ .v = (@as(u32, a) << 24) | (@as(u32, b) << 16) | (@as(u32, c) << 8) | d };
    }

    pub fn format(a: Addr, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d}.{d}.{d}.{d}", .{ a.v >> 24, (a.v >> 16) & 0xFF, (a.v >> 8) & 0xFF, a.v & 0xFF });
    }
};

pub const proto_icmp = 1;
pub const proto_tcp = 6;
pub const ip_len = 20;

/// The fields of an IPv4 header that this stack uses. The header is
/// always 20 bytes here: no options.
pub const Ip = struct {
    ttl: u8,
    protocol: u8,
    src: Addr,
    dst: Addr,
    id: u16 = 0,
    total: u16 = 0,
};

/// Write a 20-byte header in front of a payload of `payload_len` bytes.
pub fn writeIp(b: []u8, h: Ip, payload_len: usize) void {
    b[0] = 0x45; // version 4, header length 5 words of 4 bytes
    b[1] = 0; // type of service
    put16(b, 2, @intCast(ip_len + payload_len));
    put16(b, 4, h.id);
    put16(b, 6, 0x4000); // the flag "do not fragment", offset 0
    b[8] = h.ttl;
    b[9] = h.protocol;
    put16(b, 10, 0); // the checksum is 0 while it is computed
    put32(b, 12, h.src.v);
    put32(b, 16, h.dst.v);
    put16(b, 10, checksum(b[0..ip_len]));
}

pub const IpError = error{ Short, NotIpv4, BadChecksum, BadLength };

/// Check a packet before the code trusts any field.
pub fn readIp(p: []const u8) IpError!Ip {
    if (p.len < ip_len) return error.Short;
    if (p[0] != 0x45) return error.NotIpv4;
    if (checksum(p[0..ip_len]) != 0) return error.BadChecksum;
    const total = get16(p, 2);
    if (total < ip_len or total > p.len) return error.BadLength;
    return .{
        .ttl = p[8],
        .protocol = p[9],
        .src = .{ .v = get32(p, 12) },
        .dst = .{ .v = get32(p, 16) },
        .id = get16(p, 4),
        .total = total,
    };
}

pub const echo_reply = 0;
pub const echo_request = 8;
pub const time_exceeded = 11;

pub const max_packet = 576;

pub const Packet = struct {
    bytes: [max_packet]u8 = undefined,
    len: usize = 0,

    pub fn slice(p: *const Packet) []const u8 {
        return p.bytes[0..p.len];
    }
};

/// An ICMP echo: type, code, checksum, identifier, sequence, then data.
pub fn echo(kind: u8, h: Ip, ident: u16, seq: u16, data: []const u8) Packet {
    var p: Packet = .{ .len = ip_len + 8 + data.len };
    const m = p.bytes[ip_len..p.len];
    m[0] = kind;
    m[1] = 0;
    put16(m, 2, 0);
    put16(m, 4, ident);
    put16(m, 6, seq);
    @memcpy(m[8..], data);
    put16(m, 2, checksum(m));
    writeIp(&p.bytes, h, m.len);
    return p;
}

/// Time Exceeded (RFC 792): 4 bytes of zero after the checksum, then the
/// IP header and the first 8 bytes of the packet that died. The 8 bytes
/// hold the ICMP identifier and sequence, so the sender can match it.
pub fn timeExceeded(h: Ip, dead: []const u8) Packet {
    const quote = dead[0..@min(dead.len, ip_len + 8)];
    var p: Packet = .{ .len = ip_len + 8 + quote.len };
    const m = p.bytes[ip_len..p.len];
    @memset(m[0..8], 0);
    m[0] = time_exceeded;
    @memcpy(m[8..], quote);
    put16(m, 2, checksum(m));
    writeIp(&p.bytes, h, m.len);
    return p;
}

pub const Route = struct { net: Addr, bits: u6, via: u8 };

pub const Node = struct {
    name: []const u8,
    addrs: []const Addr,
    routes: []const Route,
    router: bool,

    pub fn owns(n: Node, a: Addr) bool {
        for (n.addrs) |x| if (x.v == a.v) return true;
        return false;
    }

    /// The longest prefix that matches wins. A route with 0 bits is the
    /// default route.
    pub fn nextHop(n: Node, dst: Addr) ?u8 {
        var best: ?Route = null;
        for (n.routes) |r| {
            const mask: u32 = if (r.bits == 0) 0 else ~@as(u32, 0) << @intCast(32 - @as(u32, r.bits));
            if (dst.v & mask != r.net.v & mask) continue;
            if (best == null or r.bits > best.?.bits) best = r;
        }
        return if (best) |r| r.via else null;
    }
};

// Host A and host B, with two routers between them:
//
//   A 192.0.2.10 -- 192.0.2.1 R1 198.51.100.1 -- 198.51.100.2 R2 203.0.113.1 -- 203.0.113.20 B
pub const a_ip = Addr.of(192, 0, 2, 10);
pub const b_ip = Addr.of(203, 0, 113, 20);
pub const A = 0;
pub const R1 = 1;
pub const R2 = 2;
pub const B = 3;

pub const nodes = [_]Node{
    .{ .name = "A", .addrs = &.{a_ip}, .router = false, .routes = &.{
        .{ .net = Addr.of(0, 0, 0, 0), .bits = 0, .via = R1 },
    } },
    .{ .name = "R1", .addrs = &.{ Addr.of(192, 0, 2, 1), Addr.of(198, 51, 100, 1) }, .router = true, .routes = &.{
        .{ .net = Addr.of(192, 0, 2, 0), .bits = 24, .via = A },
        .{ .net = Addr.of(0, 0, 0, 0), .bits = 0, .via = R2 },
    } },
    .{ .name = "R2", .addrs = &.{ Addr.of(198, 51, 100, 2), Addr.of(203, 0, 113, 1) }, .router = true, .routes = &.{
        .{ .net = Addr.of(203, 0, 113, 0), .bits = 24, .via = B },
        .{ .net = Addr.of(0, 0, 0, 0), .bits = 0, .via = R1 },
    } },
    .{ .name = "B", .addrs = &.{b_ip}, .router = false, .routes = &.{
        .{ .net = Addr.of(0, 0, 0, 0), .bits = 0, .via = R2 },
    } },
};

/// The links: a queue of packets, each one on its way to a node.
pub const Net = struct {
    queue: [32]struct { to: u8, p: Packet } = undefined,
    len: usize = 0,
    out: *std.Io.Writer,
    next_id: u16 = 1,

    pub fn send(net: *Net, from: u8, p: Packet) void {
        // The sender only reads the destination. The next node checks the rest.
        const hop = nodes[from].nextHop(.{ .v = get32(p.slice(), 16) }) orelse return;
        net.queue[net.len] = .{ .to = hop, .p = p };
        net.len += 1;
    }

    /// Deliver packets until no packet is left.
    pub fn run(net: *Net) !void {
        while (net.len > 0) {
            const item = net.queue[0];
            @memmove(net.queue[0 .. net.len - 1], net.queue[1..net.len]);
            net.len -= 1;
            try net.receive(item.to, item.p);
        }
    }

    fn receive(net: *Net, at: u8, packet: Packet) !void {
        const me = nodes[at];
        var p = packet;
        const h = readIp(p.slice()) catch |err| {
            return net.out.print("  {s} drops a packet: {t}\n", .{ me.name, err });
        };
        if (!me.owns(h.dst)) {
            if (!me.router) return net.out.print("  {s} drops a packet for {f}\n", .{ me.name, h.dst });
            if (h.ttl <= 1) {
                try net.out.print("  {s}: ttl {d}, the packet dies here\n", .{ me.name, h.ttl });
                const id = net.next_id;
                net.next_id += 1;
                return net.send(at, timeExceeded(.{ .ttl = 64, .protocol = proto_icmp, .src = me.addrs[0], .dst = h.src, .id = id }, p.slice()));
            }
            // One hop less. The header changed, so its checksum changes too.
            p.bytes[8] = h.ttl - 1;
            put16(&p.bytes, 10, 0);
            put16(&p.bytes, 10, checksum(p.bytes[0..ip_len]));
            try net.out.print("  {s} forwards to {s}, ttl {d}\n", .{ me.name, nodes[me.nextHop(h.dst).?].name, h.ttl - 1 });
            return net.send(at, p);
        }
        if (h.protocol != proto_icmp) return;
        const m = p.bytes[ip_len..h.total];
        if (checksum(m) != 0) return net.out.print("  {s} drops an ICMP message: bad checksum\n", .{me.name});
        switch (m[0]) {
            echo_request => {
                try net.out.print("  {s} gets echo request {d} from {f}: \"{s}\"\n", .{ me.name, get16(m, 6), h.src, m[8..] });
                const id = net.next_id;
                net.next_id += 1;
                net.send(at, echo(echo_reply, .{ .ttl = 64, .protocol = proto_icmp, .src = h.dst, .dst = h.src, .id = id }, get16(m, 4), get16(m, 6), m[8..]));
            },
            echo_reply => try net.out.print("  {s} gets echo reply {d} from {f}\n", .{ me.name, get16(m, 6), h.src }),
            time_exceeded => {
                const quoted = m[8 + ip_len ..];
                try net.out.print("  {s} gets time exceeded from {f}, for echo {d}\n", .{ me.name, h.src, get16(quoted, 6) });
            },
            else => {},
        }
    }

    pub fn ping(net: *Net, ttl: u8, seq: u16, data: []const u8) Packet {
        const id = net.next_id;
        net.next_id += 1;
        return echo(echo_request, .{ .ttl = ttl, .protocol = proto_icmp, .src = a_ip, .dst = b_ip, .id = id }, 0x2A, seq, data);
    }
};

pub fn hex(out: *std.Io.Writer, bytes: []const u8) !void {
    var i: usize = 0;
    while (i < bytes.len) : (i += 4) {
        try out.writeAll("   ");
        for (bytes[i..@min(i + 4, bytes.len)]) |b| try out.print(" {x:0>2}", .{b});
        try out.writeByte('\n');
    }
}

pub fn main(init: std.process.Init) !void {
    var buf: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &stdout.interface;
    defer out.flush() catch {};
    var net: Net = .{ .out = out };

    try out.print("1. A pings B: {f} to {f}\n", .{ a_ip, b_ip });
    const p = net.ping(64, 1, "zig ping");
    try out.print("  {d} bytes, 4 to a line:\n", .{p.len});
    try hex(out, p.slice());
    try out.print("  header checksum {x:0>4}, and the checksum over the header is {d}\n", .{ get16(p.slice(), 10), checksum(p.slice()[0..ip_len]) });
    net.send(A, p);
    try net.run();

    try out.writeAll("2. one bit flips in the header, in the ttl\n");
    var bad = net.ping(64, 2, "zig ping");
    bad.bytes[8] ^= 0x01;
    net.send(A, bad);
    try net.run();

    try out.writeAll("3. one bit flips in the data\n");
    bad = net.ping(64, 3, "zig ping");
    bad.bytes[ip_len + 8] ^= 0x01;
    net.send(A, bad);
    try net.run();

    try out.writeAll("4. two 16-bit words of the data change places\n");
    bad = net.ping(64, 4, "zig ping");
    const d = bad.bytes[ip_len + 8 ..][0..8];
    std.mem.swap([2]u8, d[0..2], d[2..4]);
    net.send(A, bad);
    try net.run();

    try out.writeAll("5. traceroute: ttl 1, then 2, then 3\n");
    for (1..4) |ttl| {
        net.send(A, net.ping(@intCast(ttl), @intCast(10 + ttl), "trace"));
        try net.run();
    }
}
```

*Runnable: compiled to WebAssembly and executed by CI against Zig master. (`30-tcp-ip.ip`)*

## What just happened

**The ping is 36 bytes, and the first 20 are the IPv4 header.** The hex shows 4
bytes on each line, the same layout as the diagrams in RFC 791:

| Bytes | Value | Meaning |
| --- | --- | --- |
| `45` | 4, 5 | Version 4. The header is 5 words of 4 bytes, with no options. |
| `00 24` | 36 | The total length of the packet. |
| `00 01` | 1 | An identifier, used when a packet is split into pieces. |
| `40 00` | | The flag "do not fragment". |
| `40` | 64 | The TTL, "time to live". |
| `01` | 1 | The protocol of the payload: 1 is ICMP, 6 is TCP. |
| `3c b9` | | The header checksum. |
| `c0 00 02 0a` | 192.0.2.10 | The source address. |
| `cb 00 71 14` | 203.0.113.20 | The destination address. |

The other 16 bytes are the ICMP message (RFC 792). Type `08` is an echo request,
and `00` would be the reply. Then come a checksum, an identifier (`00 2a`), a
sequence number (`00 01`), and the data, `zig ping`.

**The checksum is a sum.** The Internet checksum (RFC 1071) adds the bytes as
16-bit numbers. The sum adds each carry from the top bit to the bottom bit
again. Then it inverts the result and stores it in the header. Over a header
that holds its checksum, the same sum gives 0. That is how a receiver checks it:
one sum, then one compare with 0.

The IPv4 checksum covers only the header. The ICMP checksum covers the ICMP
message. TCP has its own, in the next chapter.

**Each router changed the packet.** R1 forwarded the ping with a TTL of 63, and
R2 with 62. A router subtracts 1 from the TTL at each hop. The header changed,
so each router also computed the header checksum again. Real routers update the
checksum with a small calculation instead of a full sum (RFC 1624).

**One flipped bit in the header: the first router dropped it.** The flip was in
the TTL. R1 checked the header checksum, found a sum that was not 0, and dropped
the packet. Nobody told A. IP does not report damage.

**One flipped bit in the data: the routers sent it on.** A router checks only
the IP header, so R1 and R2 forwarded the bad packet. Host B checked the ICMP
checksum and dropped it. The end that uses the data checks the data. The routers
in the middle only check what they read.

**Two words that changed places: nobody noticed.** The data `zig ping` arrived
as `g ziping`, and B answered it. Addition gives the same sum in any order. So
the Internet checksum cannot see two 16-bit words that change places. The
checksum is cheap, and it is weak. On each wire, Ethernet adds a much stronger
check, a CRC of 32 bits, so most damage never reaches IP.

**The TTL made a traceroute.** A sent a ping with a TTL of 1. R1 subtracted 1,
reached 0, and dropped the packet. R1 then sent an ICMP **Time Exceeded**
message back to A, from its own address, `192.0.2.1`.

With a TTL of 2, the packet died at R2, and `198.51.100.2` answered. With a TTL
of 3, the packet reached B. So A learned every router on the path, in order.

The Time Exceeded message holds the IP header and the first 8 bytes of the dead
packet. Those 8 bytes include the ICMP sequence number. That is how A knew which
probe each answer belonged to: echo 11, then echo 12.

The TTL exists to stop packets that loop between routers forever. Traceroute
uses it for something else. On Linux, `traceroute` sends UDP packets by default,
and `traceroute -I` sends ICMP echoes as this program does.

## Check yourself

Each router computed the IP header checksum again. Neither router computed the
ICMP checksum again. Why is the ICMP checksum still correct at B?

The router changed only the TTL, and the TTL is in the IP header. The IP
checksum covers the header, so it had to change. The ICMP checksum covers only
the ICMP message, and no router changed a byte of it. For the same reason, B
caught the flipped data bit that both routers sent on.

## If you know C

In C, these headers are `struct iphdr` or `struct ip` from `<netinet/ip.h>`, and
`struct icmphdr` from `<netinet/ip_icmp.h>`. A C program often casts a pointer
to the received bytes to one of these structs. That works only if the struct has
no padding, the bytes are aligned, and every field goes through `ntohs` or
`ntohl`. This chapter reads each field with an explicit byte order instead, as
the [binary protocols chapter](https://www.ziglang.in/learn/networking/binary-protocols/) explains.

To send a packet with its own IP header, a C program opens a **raw socket**,
`socket(AF_INET, SOCK_RAW, IPPROTO_ICMP)`, which needs root on Linux. A user
space stack such as the one in this section usually reads and writes whole
Ethernet frames through a TAP device instead. Then it must also answer ARP, the
protocol that maps an IP address to an Ethernet address. This chapter has no
Ethernet layer, so it has no ARP.

[Implement From
Scratch](https://website-seven-murex-43.vercel.app/tcp-ip-stack-c) builds a
network stack in C over a TAP device, with Ethernet, ARP, IPv4, ICMP, UDP and
TCP.

Next: [TCP segments and the handshake](https://www.ziglang.in/learn/tcp-ip/handshake/).
