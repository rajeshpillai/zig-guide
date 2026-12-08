# Iterative Resolution

> No server knows every name. A resolver asks the root, follows referrals to the server that knows, and resolves a server's own address when a referral has no glue.

The [last chapter](https://www.ziglang.in/learn/dns/message/) built the messages. This chapter sends
them.

No server holds every name. The names form a tree, and the tree is cut into
**zones**. Each zone has its own servers:

- The **root** zone knows the servers for `com`, `org` and the other top-level
  domains. It knows nothing below them.
- The `com` zone knows the servers for `example.com`. It does not know
  `www.example.com`.
- The `example.com` zone knows `www.example.com`.

A server that cannot answer gives a **referral**. A referral says: "I do not
know, but these servers know more." The resolver starts at the root and follows
referrals down. This is **iterative resolution**.

## The small internet

The program has four servers, in memory. Each is a `Server` with a list of
zones, and each answers a query as bytes with a reply as bytes. So the resolver
uses only the wire format, as it would over UDP.

| Address | Zones |
| --- | --- |
| 192.0.2.1 | The root. |
| 192.0.2.10 | `com` |
| 192.0.2.11 | `org` |
| 198.51.100.53 | `example.com` and `example.org` |

The RFCs set aside these addresses and names for examples, so none of them is a
real server. The real root zone has 13 named servers, `a.root-servers.net` to
`m.root-servers.net`. Each name is many machines in many places.

## The program

```zig
const std = @import("std");
const dns = @import("message.zig");

const Name = dns.Name;
const Record = dns.Record;
pub const Ip = [4]u8;

/// One zone: the records that one server is the authority for.
pub const Zone = struct {
    origin: []const u8,
    records: []const Record,
};

/// A name server. It can hold several zones, and it answers only from
/// the zones it holds.
pub const Server = struct {
    ip: Ip,
    zones: []const Zone,

    /// The closest zone that holds `name`: the one with the longest origin.
    fn zoneFor(s: *const Server, name: []const u8) ?*const Zone {
        var best: ?*const Zone = null;
        for (s.zones) |*z| {
            if (within(name, z.origin) and (best == null or z.origin.len > best.?.origin.len)) best = z;
        }
        return best;
    }

    /// Take a query as bytes, and return the answer as bytes.
    pub fn handle(s: *const Server, query: []const u8, b: *dns.Builder) ![]const u8 {
        var p: dns.Parser = .{ .msg = query };
        const h = try p.header();
        const q = try p.question();
        const name = q.name.text();
        b.* = .init(.{ .id = h.id, .response = true });
        try b.question(name, q.type);
        const zone = s.zoneFor(name) orelse {
            b.head.rcode = .refused;
            return b.finish();
        };

        // 1. Below a zone cut, this server knows only who knows more: a
        //    referral to the servers of the child zone.
        for (zone.records) |*r| {
            const owner = r.name.text();
            if (r.kind() != .ns or eql(owner, zone.origin) or !within(name, owner)) continue;
            for (zone.records) |*ns| {
                if (ns.kind() == .ns and eql(ns.name.text(), owner)) try b.record(.authority, ns.*);
            }
            // Glue: the addresses of those servers, if this zone has them.
            for (zone.records) |*ns| {
                if (ns.kind() != .ns or !eql(ns.name.text(), owner)) continue;
                for (zone.records) |*a| {
                    if (a.kind() == .a and eql(a.name.text(), ns.data.ns.text())) try b.record(.additional, a.*);
                }
            }
            return b.finish();
        }

        // 2. An answer. Follow a CNAME inside the zone, as real servers do.
        b.head.authoritative = true;
        var current = name;
        var found = false;
        for (0..8) |_| {
            var cname: ?[]const u8 = null;
            for (zone.records) |*r| {
                if (!eql(r.name.text(), current)) continue;
                if (r.kind() == q.type) {
                    try b.record(.answer, r.*);
                    found = true;
                } else if (r.kind() == .cname) {
                    try b.record(.answer, r.*);
                    found = true;
                    cname = r.data.cname.text();
                }
            }
            const next = cname orelse break;
            if (!within(next, zone.origin)) break;
            current = next;
        }
        if (found) return b.finish();

        // 3. No such record. Say if the name exists at all, and give the
        //    SOA record: its numbers say how long to remember the "no".
        var exists = false;
        for (zone.records) |*r| exists = exists or within(r.name.text(), name);
        if (!exists) b.head.rcode = .nxdomain;
        for (zone.records) |*r| {
            if (r.kind() == .soa) try b.record(.authority, r.*);
        }
        return b.finish();
    }
};

/// Is `name` equal to `zone`, or below it? The root zone "" holds all.
pub fn within(name: []const u8, zone: []const u8) bool {
    if (zone.len == 0) return true;
    if (name.len == zone.len) return std.ascii.eqlIgnoreCase(name, zone);
    return name.len > zone.len and name[name.len - zone.len - 1] == '.' and
        std.ascii.eqlIgnoreCase(name[name.len - zone.len ..], zone);
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

/// What the resolver remembers. The next chapter turns it on.
pub const Cache = struct {
    pub const Entry = struct {
        name: Name,
        type: dns.Type,
        nxdomain: bool,
        records: [4]dns.Data = undefined,
        len: u8 = 0,
        expires: u32,
        /// The response that brought these records.
        from: u32,
    };
    entries: [64]Entry = undefined,
    len: usize = 0,

    pub fn get(c: *Cache, now: u32, name: []const u8, t: dns.Type) ?*Entry {
        for (c.entries[0..c.len]) |*e| {
            if (e.type == t and eql(e.name.text(), name)) return if (now < e.expires) e else null;
        }
        return null;
    }

    /// Records of one name and type travel as a set. A new response
    /// replaces the whole set. Records in the same response add to it.
    pub fn put(c: *Cache, now: u32, from: u32, name: []const u8, t: dns.Type, data: ?dns.Data, ttl: u32, nxdomain: bool) void {
        const e = for (c.entries[0..c.len]) |*e| {
            if (e.type == t and eql(e.name.text(), name)) break e;
        } else blk: {
            if (c.len == c.entries.len) return;
            c.len += 1;
            break :blk &c.entries[c.len - 1];
        };
        if (e.from != from or e.type != t) {
            e.* = .{ .name = .from(name), .type = t, .nxdomain = nxdomain, .expires = now + ttl, .from = from };
        }
        e.expires = @min(e.expires, now + ttl);
        const d = data orelse return;
        for (e.records[0..e.len]) |old| if (std.meta.eql(old, d)) return;
        if (e.len < e.records.len) {
            e.records[e.len] = d;
            e.len += 1;
        }
    }
};

pub const Answer = struct {
    nxdomain: bool = false,
    addrs: [4]Ip = undefined,
    len: u8 = 0,
};

pub const root_ip: Ip = .{ 192, 0, 2, 1 };

pub const Net = struct {
    servers: []const Server,
    trace: ?*std.Io.Writer = null,
    queries: u32 = 0,
    now: u32 = 0,
    use_cache: bool = false,
    cache: Cache = .{},
    responses: u32 = 0,
    prng: std.Random.DefaultPrng = .init(7),
    /// Pick a new source port for each query, as well as a new id.
    random_ports: bool = false,
    /// The next chapter puts an attacker here. It sends forged replies,
    /// one for each value of `guess`, and they arrive before the real one.
    intercept: ?*const fn (net: *Net, to: Ip, query: []const u8, guess: u32, out: *dns.Builder) ?Forged = null,

    pub const Forged = struct { msg: []const u8, port: u16 };

    fn print(net: *Net, depth: u32, comptime fmt: []const u8, args: anytype) void {
        const out = net.trace orelse return;
        out.splatByteAll(' ', 2 + 2 * depth) catch {};
        out.print(fmt, args) catch {};
    }

    /// Send one query, and return the reply if it matches the query.
    fn exchange(net: *Net, to: Ip, name: []const u8, t: dns.Type, out: *dns.Builder) ![]const u8 {
        net.queries += 1;
        // A random id. The reply must carry the same id, and arrive at
        // the same port. The port is 53000 when it is not random.
        const r = net.prng.random();
        const id = r.int(u16);
        const port: u16 = if (net.random_ports) 32768 + r.uintLessThan(u16, port_count) else 53000;
        var q: dns.Builder = .init(.{ .id = id });
        try q.question(name, t);
        const query = q.finish();
        net.responses += 1;
        if (net.intercept) |f| {
            var guess: u32 = 0;
            while (f(net, to, query, guess, out)) |forged| : (guess += 1) {
                // The first reply that matches wins, real or not.
                if (forged.port == port and matches(forged.msg, id, name, t)) return forged.msg;
            }
        }
        for (net.servers) |*s| {
            if (!std.mem.eql(u8, &s.ip, &to)) continue;
            const reply = try s.handle(query, out);
            if (!matches(reply, id, name, t)) return error.WrongReply;
            return reply;
        }
        return error.NoServer;
    }

    /// Linux picks source ports from 32768 to 60999 by default.
    pub const port_count = 60999 - 32768 + 1;

    fn matches(reply: []const u8, id: u16, name: []const u8, t: dns.Type) bool {
        var p: dns.Parser = .{ .msg = reply };
        const h = p.header() catch return false;
        if (!h.response or h.id != id or h.questions != 1) return false;
        const q = p.question() catch return false;
        return q.type == t and eql(q.name.text(), name);
    }

    /// Find the addresses of `name`, from the root down.
    pub fn resolve(net: *Net, name_in: []const u8, depth: u32) anyerror!Answer {
        if (depth > 4) return error.TooDeep;
        var name: Name = .from(name_in);
        var hops: u32 = 0;
        restart: while (hops < 8) : (hops += 1) {
            const qname = name.text();
            if (try net.fromCache(qname, depth)) |hit| switch (hit) {
                .answer => |a| return a,
                .cname => |target| {
                    name = target;
                    continue :restart;
                },
            };
            var server = net.closestServer(qname, depth);
            var zone: Name = server.zone;
            for (0..10) |_| {
                var b: dns.Builder = undefined;
                const reply = try net.exchange(server.ip, qname, .a, &b);
                var p: dns.Parser = .{ .msg = reply };
                const h = try p.header();
                _ = try p.question();
                const ip = server.ip;
                net.print(depth, "ask {d}.{d}.{d}.{d} for {s}: ", .{ ip[0], ip[1], ip[2], ip[3], qname });

                var answer: Answer = .{};
                var cname: ?Name = null;
                var referral: ?Name = null;
                var ns_names: [4]Name = undefined;
                var ns_len: usize = 0;
                var glue: ?Ip = null;
                var current: Name = name;
                for (0..h.answers + h.authority + h.additional) |i| {
                    const r = try p.record();
                    const section: dns.Builder.Section = if (i < h.answers) .answer else if (i < h.answers + h.authority) .authority else .additional;
                    // Trust a record only for names inside the zone that
                    // this server speaks for. More on this in the next chapter.
                    if (!within(r.name.text(), zone.text())) {
                        net.print(depth, "(ignore {s}, outside {s}) ", .{ r.name.text(), zone.text() });
                        continue;
                    }
                    switch (section) {
                        .answer => if (eql(r.name.text(), current.text())) switch (r.data) {
                            .a => |a| {
                                if (answer.len < answer.addrs.len) {
                                    answer.addrs[answer.len] = a;
                                    answer.len += 1;
                                }
                                net.remember(r);
                            },
                            .cname => |target| {
                                net.remember(r);
                                current = target;
                                cname = target;
                            },
                            else => {},
                        },
                        .authority => switch (r.data) {
                            .ns => |n| {
                                referral = r.name;
                                if (ns_len < ns_names.len) {
                                    ns_names[ns_len] = n;
                                    ns_len += 1;
                                }
                                net.remember(r);
                            },
                            .soa => |soa| if (net.use_cache and h.rcode == .nxdomain) {
                                net.cache.put(net.now, net.responses, qname, .a, null, @min(r.ttl, soa.minimum), true);
                            },
                            else => {},
                        },
                        .additional => if (r.data == .a) {
                            for (ns_names[0..ns_len]) |n| {
                                if (eql(n.text(), r.name.text())) glue = r.data.a;
                            }
                            net.remember(r);
                        },
                    }
                }

                if (h.rcode == .nxdomain) {
                    net.say("no such name\n", .{});
                    return .{ .nxdomain = true };
                }
                if (answer.len > 0) {
                    if (cname) |c| net.say("{s} is {s}, ", .{ qname, c.text() });
                    net.say("address {d}.{d}.{d}.{d}\n", .{ answer.addrs[0][0], answer.addrs[0][1], answer.addrs[0][2], answer.addrs[0][3] });
                    return answer;
                }
                if (cname) |c| {
                    net.say("{s} is {s}\n", .{ qname, c.text() });
                    name = c;
                    continue :restart;
                }
                const child = referral orelse return error.NoAnswer;
                if (ns_len == 0) return error.NoAnswer;
                const ns = ns_names[0];
                if (glue) |g| {
                    net.say("ask {s} at {d}.{d}.{d}.{d}\n", .{ ns.text(), g[0], g[1], g[2], g[3] });
                    server = .{ .ip = g, .zone = child };
                } else {
                    net.say("ask {s}, and no address came with it\n", .{ns.text()});
                    const a = try net.resolve(ns.text(), depth + 1);
                    if (a.len == 0) return error.NoAnswer;
                    server = .{ .ip = a.addrs[0], .zone = child };
                }
                zone = child;
            }
            return error.TooManyReferrals;
        }
        return error.TooManyCnames;
    }

    fn say(net: *Net, comptime fmt: []const u8, args: anytype) void {
        const out = net.trace orelse return;
        out.print(fmt, args) catch {};
    }

    fn remember(net: *Net, r: Record) void {
        if (net.use_cache) net.cache.put(net.now, net.responses, r.name.text(), r.kind(), r.data, r.ttl, false);
    }

    const Hit = union(enum) { answer: Answer, cname: Name };

    fn fromCache(net: *Net, name: []const u8, depth: u32) !?Hit {
        if (!net.use_cache) return null;
        if (net.cache.get(net.now, name, .a)) |e| {
            if (e.nxdomain) {
                net.print(depth, "{s}: no such name, from the cache\n", .{name});
                return .{ .answer = .{ .nxdomain = true } };
            }
            var a: Answer = .{};
            for (e.records[0..e.len]) |d| {
                a.addrs[a.len] = d.a;
                a.len += 1;
            }
            const ip = a.addrs[0];
            net.print(depth, "{s}: address {d}.{d}.{d}.{d}, from the cache\n", .{ name, ip[0], ip[1], ip[2], ip[3] });
            return .{ .answer = a };
        }
        if (net.cache.get(net.now, name, .cname)) |e| {
            net.print(depth, "{s} is {s}, from the cache\n", .{ name, e.records[0].cname.text() });
            return .{ .cname = e.records[0].cname };
        }
        return null;
    }

    const Start = struct { ip: Ip, zone: Name };

    /// The closest zone above `name` whose server address is in the cache.
    /// With nothing in the cache, that is the root.
    fn closestServer(net: *Net, name: []const u8, depth: u32) Start {
        if (net.use_cache) {
            var rest = name;
            while (rest.len > 0) {
                if (net.cache.get(net.now, rest, .ns)) |e| {
                    for (e.records[0..e.len]) |d| {
                        if (net.cache.get(net.now, d.ns.text(), .a)) |a| {
                            net.print(depth, "the cache knows a server for {s}\n", .{rest});
                            return .{ .ip = a.records[0].a, .zone = .from(rest) };
                        }
                    }
                }
                const dot = std.mem.findScalar(u8, rest, '.') orelse rest.len;
                rest = if (dot == rest.len) "" else rest[dot + 1 ..];
            }
        }
        return .{ .ip = root_ip, .zone = .{} };
    }
};

fn recA(name: []const u8, ttl: u32, ip: Ip) Record {
    return .{ .name = .from(name), .ttl = ttl, .data = .{ .a = ip } };
}
fn recNs(name: []const u8, ttl: u32, host: []const u8) Record {
    return .{ .name = .from(name), .ttl = ttl, .data = .{ .ns = .from(host) } };
}
fn recCname(name: []const u8, ttl: u32, target: []const u8) Record {
    return .{ .name = .from(name), .ttl = ttl, .data = .{ .cname = .from(target) } };
}
fn recSoa(zone: []const u8, minimum: u32) Record {
    return .{ .name = .from(zone), .ttl = 3600, .data = .{ .soa = .{
        .mname = .from("ns1.example.com"),
        .rname = .from("admin.example.com"),
        .serial = 2026120801,
        .minimum = minimum,
    } } };
}

/// A small internet. Every name and address here is one that the RFCs
/// set aside for examples, so none of it is a real server.
pub const servers = [_]Server{
    .{ .ip = root_ip, .zones = &.{.{ .origin = "", .records = &.{
        recNs("com", 172800, "a.tld-servers.example.net"),
        recNs("org", 172800, "b.tld-servers.example.net"),
        recA("a.tld-servers.example.net", 172800, .{ 192, 0, 2, 10 }),
        recA("b.tld-servers.example.net", 172800, .{ 192, 0, 2, 11 }),
    } }} },
    .{ .ip = .{ 192, 0, 2, 10 }, .zones = &.{.{ .origin = "com", .records = &.{
        recNs("example.com", 172800, "ns1.example.com"),
        recA("ns1.example.com", 172800, .{ 198, 51, 100, 53 }),
    } }} },
    .{
        .ip = .{ 192, 0, 2, 11 },
        .zones = &.{.{
            .origin = "org",
            .records = &.{
                // No glue: the server for example.org has a name in .com.
                recNs("example.org", 172800, "ns1.example.com"),
            },
        }},
    },
    // One machine, the authority for two zones.
    .{ .ip = .{ 198, 51, 100, 53 }, .zones = &.{
        .{ .origin = "example.com", .records = &.{
            recSoa("example.com", 600),
            recNs("example.com", 86400, "ns1.example.com"),
            recA("ns1.example.com", 86400, .{ 198, 51, 100, 53 }),
            recA("example.com", 3600, .{ 203, 0, 113, 10 }),
            recCname("www.example.com", 300, "web.example.com"),
            recA("web.example.com", 3600, .{ 203, 0, 113, 80 }),
        } },
        .{ .origin = "example.org", .records = &.{
            recSoa("example.org", 600),
            recNs("example.org", 86400, "ns1.example.com"),
            recA("www.example.org", 3600, .{ 203, 0, 113, 90 }),
            recCname("shop.example.org", 300, "web.example.com"),
        } },
    } },
};

pub fn main(init: std.process.Init) !void {
    var buf: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &stdout.interface;
    defer out.flush() catch {};

    var net: Net = .{ .servers = &servers, .trace = out };
    for ([_][]const u8{ "www.example.com", "www.example.org", "shop.example.org", "nope.example.com" }, 1..) |name, i| {
        try out.print("{d}. {s}\n", .{ i, name });
        net.queries = 0;
        _ = try net.resolve(name, 0);
        try out.print("  queries: {d}\n", .{net.queries});
    }
}
```

*Runnable: compiled to WebAssembly and executed by CI against Zig master. (`29-dns.resolver`)*

## What just happened

**`www.example.com` took 3 queries.** The root sent the resolver to the `com`
server. The `com` server sent it to `ns1.example.com`. That server is the
authority for the zone, and it answered. The answer had two records:

- `www.example.com` is a CNAME for `web.example.com`.
- `web.example.com` has the address `203.0.113.80`.

A server that answers a CNAME also adds the records of the target when the
target is in its own zone. That saved the resolver a second walk.

**A referral carries glue.** The `com` server said "ask `ns1.example.com`". But
to ask `ns1.example.com`, the resolver needs its address, and that address is in
`example.com`: the zone that the resolver cannot reach yet. So the `com` server
adds the address in the additional part. Such an address is **glue**. Without
it, the walk stops there.

**`www.example.org` needed a second walk.** The `org` server said "ask
`ns1.example.com`" and gave no address. The `org` zone cannot hold addresses for
names in `com`. So the resolver stopped, resolved `ns1.example.com` from the
root (the indented lines), and then went on. That cost 3 more queries.

**`shop.example.org` cost 9 queries.** Its server answered with a CNAME to
`web.example.com`, a name in another zone. The server does not answer for other
zones, so the resolver started again from the root with the new name. Nine
queries for one address is the reason why every real resolver has a cache. The
[next chapter](https://www.ziglang.in/learn/dns/cache/) adds one.

**A name that does not exist is an answer too.** For `nope.example.com`, the
authority said NXDOMAIN, rcode 3: no such name. It also sent its SOA record,
whose numbers say how long a resolver may remember that answer.

**The resolver sends no "recursion desired" bit.** A program usually asks a
resolver to do the whole walk, with that bit set. The resolver then asks each
server one question, without the bit. The servers here never recurse.

**The resolver trusts a record only inside the zone of its server.** The test is
one function:

```zig
/// Is `name` equal to `zone`, or below it? The root zone "" holds all.
pub fn within(name: []const u8, zone: []const u8) bool {
    if (zone.len == 0) return true;
    if (name.len == zone.len) return std.ascii.eqlIgnoreCase(name, zone);
    return name.len > zone.len and name[name.len - zone.len - 1] == '.' and
        std.ascii.eqlIgnoreCase(name[name.len - zone.len ..], zone);
}
```

*Quoted from the source: `within` from `snippets/29-dns/resolver.zig`.*

## Check yourself

The resolver ignores any record whose name is outside the zone of the server
that sent it. Here, the `com` server sent glue for `ns1.example.com`. Is that
name inside the zone `com`?

Yes. `ns1.example.com` ends in `.com`, so the `com` server may speak for it. A
record for `www.example.org` from the same server would be outside `com`, and
the resolver would ignore it. The next chapter shows why that rule matters.

## If you know C

A C program asks with `getaddrinfo`. On Linux, the C library sends the query
with the recursion bit set. It sends it to the resolver at an address in
`/etc/resolv.conf`, and waits for one answer. That resolver, such as Unbound or
BIND, does the walk of this chapter.

`dig +trace www.example.com` prints the same walk for a real name. It prints one
block of records for the root, one for the top-level domain, and one for the
authority.

[Implement From
Scratch](https://website-seven-murex-43.vercel.app/dns-resolver-c) builds
iterative resolution in C.

Next: [caching and trust](https://www.ziglang.in/learn/dns/cache/).
