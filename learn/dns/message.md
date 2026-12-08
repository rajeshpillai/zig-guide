# The DNS Message

> A DNS query is a few dozen bytes. Build one, build the answer with name compression, parse both back, and refuse the bad messages that a parser must expect.

A program that opens `www.example.com` needs an address, such as `203.0.113.80`.
The **Domain Name System** gives it one. DNS is a database that thousands of
servers hold together, and each server holds one part.

This section builds a **resolver**: the program that asks those servers. It has
three chapters:

1. The message that travels between a resolver and a server. This chapter.
2. The [walk from the root](https://www.ziglang.in/learn/dns/resolver/) to the server that knows.
3. A [cache](https://www.ziglang.in/learn/dns/cache/), and the attacks a cache invites.

Every message in this section is real DNS wire format, as RFC 1035 defines it.
Only the network is in memory.

## The format

A DNS message has five parts:

| Part | Holds |
| --- | --- |
| Header | 12 bytes: an id, flags, and the number of entries in each part below. |
| Question | The name and the type that the query asks about. |
| Answer | Records that answer the question. |
| Authority | Records that name the servers for a zone. |
| Additional | Records that may help, such as the addresses of those servers. |

A **record** has a name, a type, a time to live (TTL) in seconds, and data. Type
A holds an IPv4 address. Type NS names a server. Type CNAME says that one name
is another name for a second name.

All numbers are big-endian, the network byte order. The [binary protocols
chapter](https://www.ziglang.in/learn/networking/binary-protocols/) explains that order.

## The program

```zig
const std = @import("std");

pub const Type = enum(u16) { a = 1, ns = 2, cname = 5, soa = 6, _ };

pub const Rcode = enum(u4) { ok = 0, format_error = 1, server_failure = 2, nxdomain = 3, refused = 5, _ };

pub const Error = error{ Truncated, BadLabel, BadPointer, NameTooLong, Full };

/// A name as text, such as "www.example.com". The root is "".
pub const Name = struct {
    buf: [253]u8 = undefined,
    len: u8 = 0,

    pub fn text(n: *const Name) []const u8 {
        return n.buf[0..n.len];
    }

    pub fn from(s: []const u8) Name {
        var n: Name = .{};
        @memcpy(n.buf[0..s.len], s);
        n.len = @intCast(s.len);
        return n;
    }
};

pub const Soa = struct { mname: Name, rname: Name, serial: u32, minimum: u32 };

pub const Data = union(enum) {
    a: [4]u8,
    ns: Name,
    cname: Name,
    soa: Soa,
    other: u16,
};

pub const Record = struct {
    name: Name,
    ttl: u32,
    data: Data,

    pub fn kind(r: *const Record) Type {
        return switch (r.data) {
            .a => .a,
            .ns => .ns,
            .cname => .cname,
            .soa => .soa,
            .other => |t| @fromBackingInt(@intCast(t)),
        };
    }
};

/// The 12 bytes at the start of every message.
pub const Header = struct {
    id: u16,
    response: bool = false,
    authoritative: bool = false,
    recursion_desired: bool = false,
    rcode: Rcode = .ok,
    questions: u16 = 0,
    answers: u16 = 0,
    authority: u16 = 0,
    additional: u16 = 0,

    fn flags(h: Header) u16 {
        return (@as(u16, @intFromBool(h.response)) << 15) |
            (@as(u16, @intFromBool(h.authoritative)) << 10) |
            (@as(u16, @intFromBool(h.recursion_desired)) << 8) |
            @backingInt(h.rcode);
    }
};

/// Writes one message. Classic DNS over UDP limits a message to 512 bytes.
pub const Builder = struct {
    buf: [512]u8 = undefined,
    len: usize = 12,
    compress: bool = true,
    /// Where each name already in the message starts. A later name that
    /// ends the same way can point there instead.
    seen: [32]u16 = undefined,
    seen_len: usize = 0,
    head: Header,

    pub fn init(head: Header) Builder {
        return .{ .head = head };
    }

    fn bytes(b: *Builder, data: []const u8) Error!void {
        if (b.len + data.len > b.buf.len) return error.Full;
        @memcpy(b.buf[b.len..][0..data.len], data);
        b.len += data.len;
    }

    fn int(b: *Builder, T: type, v: T) Error!void {
        var tmp: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &tmp, v, .big);
        try b.bytes(&tmp);
    }

    /// Each label as a length byte and the bytes. A zero byte ends the
    /// name. Or, for the rest of the name, two bytes 11xxxxxx xxxxxxxx:
    /// a pointer to the same labels earlier in the message.
    pub fn name(b: *Builder, text: []const u8) Error!void {
        var rest = text;
        while (rest.len > 0) {
            if (b.compress) for (b.seen[0..b.seen_len]) |at| {
                if (b.sameName(at, rest)) return b.int(u16, 0xC000 | at);
            };
            if (b.seen_len < b.seen.len and b.len < 0x4000) {
                b.seen[b.seen_len] = @intCast(b.len);
                b.seen_len += 1;
            }
            const dot = std.mem.findScalar(u8, rest, '.') orelse rest.len;
            if (dot == 0 or dot > 63) return error.BadLabel;
            try b.bytes(&.{@intCast(dot)});
            try b.bytes(rest[0..dot]);
            rest = if (dot == rest.len) "" else rest[dot + 1 ..];
        }
        try b.bytes(&.{0});
    }

    /// Does the name written at `at` spell `text`? Compare label by label
    /// with the bytes in the message, and follow its pointers. DNS names
    /// ignore case.
    fn sameName(b: *const Builder, start: u16, text: []const u8) bool {
        var at: usize = start;
        var rest = text;
        while (true) {
            const len = b.buf[at];
            if (len & 0xC0 == 0xC0) {
                at = std.mem.readInt(u16, b.buf[at..][0..2], .big) & 0x3FFF;
                continue;
            }
            if (len == 0) return rest.len == 0;
            const dot = std.mem.findScalar(u8, rest, '.') orelse rest.len;
            if (dot != len or !std.ascii.eqlIgnoreCase(rest[0..dot], b.buf[at + 1 ..][0..len])) return false;
            rest = if (dot == rest.len) "" else rest[dot + 1 ..];
            at += 1 + len;
        }
    }

    pub fn question(b: *Builder, text: []const u8, t: Type) Error!void {
        try b.name(text);
        try b.int(u16, @backingInt(t));
        try b.int(u16, 1); // class IN, the Internet
        b.head.questions += 1;
    }

    pub const Section = enum { answer, authority, additional };

    pub fn record(b: *Builder, section: Section, r: Record) Error!void {
        try b.name(r.name.text());
        try b.int(u16, @backingInt(r.kind()));
        try b.int(u16, 1);
        try b.int(u32, r.ttl);
        const len_at = b.len;
        try b.int(u16, 0); // the length of the data, filled in below
        switch (r.data) {
            .a => |ip| try b.bytes(&ip),
            .ns, .cname => |n| try b.name(n.text()),
            .soa => |s| {
                try b.name(s.mname.text());
                try b.name(s.rname.text());
                for ([_]u32{ s.serial, 3600, 600, 86400, s.minimum }) |v| try b.int(u32, v);
            },
            .other => {},
        }
        std.mem.writeInt(u16, b.buf[len_at..][0..2], @intCast(b.len - len_at - 2), .big);
        switch (section) {
            .answer => b.head.answers += 1,
            .authority => b.head.authority += 1,
            .additional => b.head.additional += 1,
        }
    }

    pub fn finish(b: *Builder) []const u8 {
        const h = b.head;
        for ([_]u16{ h.id, h.flags(), h.questions, h.answers, h.authority, h.additional }, 0..) |v, i| {
            std.mem.writeInt(u16, b.buf[i * 2 ..][0..2], v, .big);
        }
        return b.buf[0..b.len];
    }
};

/// Reads one whole message. A compression pointer can point anywhere
/// before it, so the parser needs the whole datagram, not a stream.
pub const Parser = struct {
    msg: []const u8,
    pos: usize = 12,

    pub fn header(p: *Parser) Error!Header {
        if (p.msg.len < 12) return error.Truncated;
        const f = get16(p.msg, 2);
        return .{
            .id = get16(p.msg, 0),
            .response = f & 0x8000 != 0,
            .authoritative = f & 0x0400 != 0,
            .recursion_desired = f & 0x0100 != 0,
            .rcode = @fromBackingInt(@intCast(@as(u4, @truncate(f)))),
            .questions = get16(p.msg, 4),
            .answers = get16(p.msg, 6),
            .authority = get16(p.msg, 8),
            .additional = get16(p.msg, 10),
        };
    }

    fn take(p: *Parser, n: usize) Error![]const u8 {
        if (p.pos + n > p.msg.len) return error.Truncated;
        defer p.pos += n;
        return p.msg[p.pos..][0..n];
    }

    fn int(p: *Parser, T: type) Error!T {
        return std.mem.readInt(T, (try p.take(@sizeOf(T)))[0..@sizeOf(T)], .big);
    }

    /// Follow labels and pointers. Each pointer must point back, before
    /// the pointer itself, so a loop of pointers is not possible.
    pub fn readName(p: *Parser) Error!Name {
        var out: Name = .{};
        var at = p.pos;
        var jumped = false;
        while (true) {
            if (at >= p.msg.len) return error.Truncated;
            const len = p.msg[at];
            if (len & 0xC0 == 0xC0) {
                if (at + 1 >= p.msg.len) return error.Truncated;
                const target = get16(p.msg, at) & 0x3FFF;
                if (target >= at) return error.BadPointer;
                if (!jumped) p.pos = at + 2;
                jumped = true;
                at = target;
                continue;
            }
            if (len & 0xC0 != 0) return error.BadLabel;
            if (len == 0) {
                if (!jumped) p.pos = at + 1;
                return out;
            }
            if (at + 1 + len > p.msg.len) return error.Truncated;
            const extra: usize = @intFromBool(out.len > 0);
            if (out.len + extra + len > out.buf.len) return error.NameTooLong;
            if (extra == 1) {
                out.buf[out.len] = '.';
                out.len += 1;
            }
            @memcpy(out.buf[out.len..][0..len], p.msg[at + 1 ..][0..len]);
            out.len += len;
            at += 1 + len;
        }
    }

    pub fn question(p: *Parser) Error!struct { name: Name, type: Type } {
        const n = try p.readName();
        const t: Type = @fromBackingInt(@intCast(try p.int(u16)));
        _ = try p.int(u16); // class
        return .{ .name = n, .type = t };
    }

    pub fn record(p: *Parser) Error!Record {
        const n = try p.readName();
        const t = try p.int(u16);
        _ = try p.int(u16);
        const ttl = try p.int(u32);
        const len = try p.int(u16);
        const end = p.pos + len;
        if (end > p.msg.len) return error.Truncated;
        const data: Data = switch (@as(Type, @fromBackingInt(@intCast(t)))) {
            .a => if (len == 4) .{ .a = (try p.take(4))[0..4].* } else return error.BadLabel,
            .ns => .{ .ns = try p.readName() },
            .cname => .{ .cname = try p.readName() },
            .soa => blk: {
                const m = try p.readName();
                const r = try p.readName();
                const serial = try p.int(u32);
                _ = try p.take(12);
                break :blk .{ .soa = .{ .mname = m, .rname = r, .serial = serial, .minimum = try p.int(u32) } };
            },
            else => .{ .other = t },
        };
        if (p.pos != end) return error.Truncated;
        return .{ .name = n, .ttl = ttl, .data = data };
    }
};

fn get16(b: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .big);
}

pub fn printRecord(out: *std.Io.Writer, r: Record) !void {
    try out.print("{s:<18} {d:>6} {t:<5} ", .{ r.name.text(), r.ttl, r.kind() });
    switch (r.data) {
        .a => |ip| try out.print("{d}.{d}.{d}.{d}\n", .{ ip[0], ip[1], ip[2], ip[3] }),
        .ns, .cname => |n| try out.print("{s}\n", .{n.text()}),
        .soa => |s| try out.print("{s} {s} serial {d} minimum {d}\n", .{ s.mname.text(), s.rname.text(), s.serial, s.minimum }),
        .other => |t| try out.print("type {d}\n", .{t}),
    }
}

/// The bytes as hex, 16 to a line, with the printable ones beside them.
pub fn dump(out: *std.Io.Writer, bytes: []const u8) !void {
    var i: usize = 0;
    while (i < bytes.len) : (i += 16) {
        const line = bytes[i..@min(i + 16, bytes.len)];
        try out.print("  {x:0>4}  ", .{@as(u32, @intCast(i))});
        for (0..16) |k| {
            if (k < line.len) try out.print("{x:0>2} ", .{line[k]}) else try out.writeAll("   ");
        }
        try out.writeByte(' ');
        for (line) |c| try out.writeByte(if (std.ascii.isPrint(c)) c else '.');
        try out.writeByte('\n');
    }
}

fn response(compress: bool) Error![]const u8 {
    const S = struct {
        var b: Builder = undefined;
    };
    S.b = .init(.{ .id = 0x1234, .response = true, .authoritative = true, .recursion_desired = true });
    S.b.compress = compress;
    try S.b.question("www.example.com", .a);
    try S.b.record(.answer, .{ .name = .from("www.example.com"), .ttl = 300, .data = .{ .cname = .from("web.example.com") } });
    try S.b.record(.answer, .{ .name = .from("web.example.com"), .ttl = 3600, .data = .{ .a = .{ 203, 0, 113, 80 } } });
    try S.b.record(.authority, .{ .name = .from("example.com"), .ttl = 86400, .data = .{ .ns = .from("ns1.example.com") } });
    return S.b.finish();
}

pub fn main(init: std.process.Init) !void {
    var buf: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &stdout.interface;
    defer out.flush() catch {};

    try out.writeAll("1. a query: www.example.com, type A\n");
    var q: Builder = .init(.{ .id = 0x1234, .recursion_desired = true });
    try q.question("www.example.com", .a);
    const query = q.finish();
    try dump(out, query);
    try out.print("  {d} bytes: 12 of header, {d} of question\n", .{ query.len, query.len - 12 });

    try out.writeAll("2. the response, with name compression\n");
    // Both calls build in the same buffer, so measure the plain one first.
    const plain_len = (try response(false)).len;
    const msg = try response(true);
    try dump(out, msg);
    try out.print("  {d} bytes. Without compression: {d} bytes\n", .{ msg.len, plain_len });

    try out.writeAll("3. parse it back\n");
    var p: Parser = .{ .msg = msg };
    const h = try p.header();
    try out.print("  id {x:0>4}, response {}, authoritative {}, rcode {t}\n", .{ h.id, h.response, h.authoritative, h.rcode });
    const qn = try p.question();
    try out.print("  question: {s} {t}\n", .{ qn.name.text(), qn.type });
    for (0..h.answers + h.authority) |_| {
        try out.writeAll("  ");
        try printRecord(out, try p.record());
    }

    try out.writeAll("4. three bad copies of the query\n");
    var bad: [64]u8 = undefined;
    @memcpy(bad[0..33], query);
    // The question name points at itself: a loop.
    bad[12] = 0xC0;
    bad[13] = 12;
    var p1: Parser = .{ .msg = bad[0..33] };
    try out.print("  a pointer to itself: {t}\n", .{if (p1.readName()) |_| error.Unexpected else |e| e});
    // The question name claims 40 bytes, and the message ends first.
    bad[12] = 40;
    var p2: Parser = .{ .msg = bad[0..33] };
    try out.print("  a label past the end: {t}\n", .{if (p2.readName()) |_| error.Unexpected else |e| e});
    // Two bytes that are not a length and not a pointer: 0x40 and 0x80.
    bad[12] = 0x40;
    var p3: Parser = .{ .msg = bad[0..33] };
    try out.print("  a reserved label type: {t}\n", .{if (p3.readName()) |_| error.Unexpected else |e| e});
}
```

*Runnable: compiled to WebAssembly and executed by CI against Zig master. (`29-dns.message`)*

## What just happened

**The query was 33 bytes.** The header was
`12 34 01 00 00 01 00 00 00 00 00 00`:

- `12 34` is the id. The reply must carry the same id.
- `01 00` are the flags. Only one bit is 1: "recursion desired".
- `00 01` says one question. The other three counts are 0.

Then came the question: the name, `00 01` for type A, and `00 01` for class IN,
the Internet.

**A name is a list of labels.** `www.example.com` became
`03 www 07 example 03 com 00`: each label starts with its length, and a zero
byte ends the name. The dots are not in the message. A label has at most 63
bytes, and a name has at most 255 bytes in this form.

**Compression made the answer 85 bytes, not 148.** The question already holds
`www.example.com` at offset 12. So the first record does not spell the name
again. It holds `c0 0c`: two bytes whose top two bits are both 1, then the
offset 12. That is a **pointer**: "the rest of this name is at offset 12".

A pointer can also end a name. The CNAME data is `03 web c0 10`: the label
`web`, then the rest of the name at offset 16, which is `example.com`. The next
record starts with `c0 2d`, a pointer to that `web.example.com`.

**The builder finds repeats in its own output.** For each name, it tries each
suffix: `www.example.com`, then `example.com`, then `com`. If a name in the
message already spells that suffix, the builder writes a pointer and stops. It
compares against the bytes in the message, not against a copy of the text:

```zig
    /// Does the name written at `at` spell `text`? Compare label by label
    /// with the bytes in the message, and follow its pointers. DNS names
    /// ignore case.
    fn sameName(b: *const Builder, start: u16, text: []const u8) bool {
        var at: usize = start;
        var rest = text;
        while (true) {
            const len = b.buf[at];
            if (len & 0xC0 == 0xC0) {
                at = std.mem.readInt(u16, b.buf[at..][0..2], .big) & 0x3FFF;
                continue;
            }
            if (len == 0) return rest.len == 0;
            const dot = std.mem.findScalar(u8, rest, '.') orelse rest.len;
            if (dot != len or !std.ascii.eqlIgnoreCase(rest[0..dot], b.buf[at + 1 ..][0..len])) return false;
            rest = if (dot == rest.len) "" else rest[dot + 1 ..];
            at += 1 + len;
        }
    }
```

*Quoted from the source: `sameName` from `snippets/29-dns/message.zig`.*

**The parser follows pointers, but only backwards.** RFC 1035 says that a
pointer points to an earlier copy of the name. The parser makes that a rule: the
target must be before the pointer itself. So each jump moves to a smaller
offset, and a chain of jumps must stop.

```zig
    /// Follow labels and pointers. Each pointer must point back, before
    /// the pointer itself, so a loop of pointers is not possible.
    pub fn readName(p: *Parser) Error!Name {
        var out: Name = .{};
        var at = p.pos;
        var jumped = false;
        while (true) {
            if (at >= p.msg.len) return error.Truncated;
            const len = p.msg[at];
            if (len & 0xC0 == 0xC0) {
                if (at + 1 >= p.msg.len) return error.Truncated;
                const target = get16(p.msg, at) & 0x3FFF;
                if (target >= at) return error.BadPointer;
                if (!jumped) p.pos = at + 2;
                jumped = true;
                at = target;
                continue;
            }
            if (len & 0xC0 != 0) return error.BadLabel;
            if (len == 0) {
                if (!jumped) p.pos = at + 1;
                return out;
            }
            if (at + 1 + len > p.msg.len) return error.Truncated;
            const extra: usize = @intFromBool(out.len > 0);
            if (out.len + extra + len > out.buf.len) return error.NameTooLong;
            if (extra == 1) {
                out.buf[out.len] = '.';
                out.len += 1;
            }
            @memcpy(out.buf[out.len..][0..len], p.msg[at + 1 ..][0..len]);
            out.len += len;
            at += 1 + len;
        }
    }
```

*Quoted from the source: `readName` from `snippets/29-dns/message.zig`.*

**Three bad messages, three errors.** A DNS message comes from the network.
Anyone can send one, so the parser must survive any bytes at all:

- `c0 0c` at offset 12 points at itself. A parser that follows it without a rule
  loops forever. This one returns `BadPointer`.
- A length of 40 with fewer bytes left returns `Truncated`.
- A length byte that starts with the bits `01` or `10` is neither a length nor a
  pointer. RFC 1035 reserves those values. `BadLabel`.

**The parser reads a slice, not a stream.** Elsewhere this guide parses
protocols from a `std.Io.Reader`. DNS cannot work that way, because a pointer
can jump back to any earlier byte. A DNS message over UDP arrives as one
datagram, so the whole message is in memory anyway.

## Check yourself

The answer section holds `c0 2d` for `web.example.com`. Can the builder write
`03 web c0 10` there instead? Which is better?

Both are correct, and both decode to the same name. `c0 2d` is 2 bytes, and
`03 web c0 10` is 6 bytes. The builder tries the longest suffix first, so it
finds the whole name at offset `0x2d` and writes the short form.

## If you know C

A C parser usually walks the message with a pointer, `const uint8_t *p`, and
reads each field with `ntohs` or by hand. Many bugs in DNS parsers are the three
cases above. They are a pointer loop, a read past the end, and a name longer
than the buffer that receives it. Zig checks slice bounds in safe build modes.
The rules in `readName` still matter, because a loop of pointers stays in
bounds.

The C library resolver has `dn_expand` and `dn_comp` for these two jobs. On
Linux, `getaddrinfo` sends the query for you, usually to a resolver that the
system names in `/etc/resolv.conf`.

The 512-byte limit is the original limit for DNS over UDP. EDNS(0), in RFC 6891,
lets a query offer a larger buffer. A server can also set the TC bit, for
"truncated", and then the client asks again over TCP.

[Implement From
Scratch](https://website-seven-murex-43.vercel.app/dns-resolver-c) builds a DNS
resolver in C, from the message format to caches and forged replies.

Next: [iterative resolution](https://www.ziglang.in/learn/dns/resolver/).
