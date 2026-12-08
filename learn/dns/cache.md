# Caching and Trust

> A cache with TTLs turns most lookups into no queries at all. It also gives an attacker something to poison, so the resolver checks the id, the port, the question and the zone of every reply.

The [last chapter](https://www.ziglang.in/learn/dns/resolver/) needed 9 queries for one address. Real
resolvers rarely do that, because most of what they need is in their cache.

Each record carries a **TTL**: the number of seconds that a resolver may keep
it. The owner of the zone chooses it. A long TTL means fewer queries. A short
TTL means that a change reaches everyone sooner.

The cache here keeps each set of records under its name and type, with the time
at which the set expires. The clock is `net.now`, in seconds. The program moves
it by hand, so the output is the same on every run.

## The program

```zig
const std = @import("std");
const dns = @import("message.zig");
const res = @import("resolver.zig");

/// The attacker's own server. It answers every name in example.com with
/// its own address.
const evil_ip: res.Ip = .{ 203, 0, 113, 66 };
const evil = res.Server{ .ip = evil_ip, .zones = &.{.{ .origin = "example.com", .records = &.{
    .{ .name = .from("example.com"), .ttl = 86400, .data = .{ .a = evil_ip } },
} }} };

const all_servers = res.servers ++ [_]res.Server{evil};

/// Guesses per race: forged replies that reach the resolver before the
/// real reply does.
const guesses = 50;

/// The forged reply. It says: "Ask ns1.example.com about this name, at
/// the attacker's address." It also carries a record
/// for a name in another zone.
fn forge(net: *res.Net, to: res.Ip, query: []const u8, guess: u32, out: *dns.Builder) ?res.Net.Forged {
    if (guess == guesses or !std.mem.eql(u8, &to, &.{ 198, 51, 100, 53 })) return null;
    var p: dns.Parser = .{ .msg = query };
    _ = p.header() catch return null;
    const q = p.question() catch return null;
    const r = net.prng.random();
    const port: u16 = if (net.random_ports) 32768 + r.uintLessThan(u16, res.Net.port_count) else 53000;
    out.* = .init(.{ .id = r.int(u16), .response = true });
    out.question(q.name.text(), q.type) catch return null;
    out.record(.authority, .{ .name = .from("example.com"), .ttl = 86400, .data = .{ .ns = .from("ns1.example.com") } }) catch return null;
    out.record(.additional, .{ .name = .from("ns1.example.com"), .ttl = 86400, .data = .{ .a = evil_ip } }) catch return null;
    out.record(.additional, .{ .name = .from("www.example.org"), .ttl = 86400, .data = .{ .a = evil_ip } }) catch return null;
    return .{ .msg = out.finish(), .port = port };
}

/// Resolve a new name in example.com, again and again, until a forged
/// reply wins.
fn race(net: *res.Net, out: *std.Io.Writer, limit: u32) !void {
    net.intercept = forge;
    defer net.intercept = null;
    const trace = net.trace;
    net.trace = null;
    defer net.trace = trace;
    var name_buf: [64]u8 = undefined;
    for (1..limit + 1) |n| {
        const before = net.cache.get(net.now, "ns1.example.com", .a).?.records[0].a;
        const name = try std.mem.print(&name_buf, "r{d}.example.com", .{n});
        _ = net.resolve(name, 0) catch {};
        const after = net.cache.get(net.now, "ns1.example.com", .a).?.records[0].a;
        if (!std.mem.eql(u8, &before, &after)) {
            try out.print("  race {d}: a forged reply matched. ns1.example.com is now {d}.{d}.{d}.{d}\n", .{ n, after[0], after[1], after[2], after[3] });
            return;
        }
        net.now += 1;
    }
    try out.print("  {d} races, and no forged reply matched\n", .{limit});
}

fn lookup(net: *res.Net, out: *std.Io.Writer, name: []const u8) !void {
    net.queries = 0;
    _ = try net.resolve(name, 0);
    try out.print("  queries: {d}\n", .{net.queries});
}

pub fn main(init: std.process.Init) !void {
    var buf: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &stdout.interface;
    defer out.flush() catch {};

    var net: res.Net = .{ .servers = &all_servers, .trace = out, .use_cache = true };

    try out.writeAll("1. www.example.com, twice\n");
    try lookup(&net, out, "www.example.com");
    try lookup(&net, out, "www.example.com");

    try out.writeAll("2. www.example.org: the cache already knows ns1.example.com\n");
    try lookup(&net, out, "www.example.org");

    try out.writeAll("3. 400 seconds later. The CNAME had a TTL of 300\n");
    net.now += 400;
    try lookup(&net, out, "www.example.com");

    try out.writeAll("4. a name that does not exist, twice\n");
    try lookup(&net, out, "nope.example.com");
    try lookup(&net, out, "nope.example.com");

    try out.print("5. an attacker sends {d} forged replies per lookup, with a random id\n", .{guesses});
    try race(&net, out, 5000);
    try out.writeAll("   example.com, from the poisoned cache\n");
    try lookup(&net, out, "example.com");
    // The forged reply also said that www.example.org was the attacker's.
    // That name is outside example.com, so the resolver ignored it.
    const org = net.cache.get(net.now, "www.example.org", .a).?.records[0].a;
    try out.print("   www.example.org in the cache: {d}.{d}.{d}.{d}, not changed\n", .{ org[0], org[1], org[2], org[3] });

    try out.writeAll("6. the same attack, with a random source port too\n");
    net = .{ .servers = &all_servers, .use_cache = true, .random_ports = true };
    _ = try net.resolve("www.example.com", 0);
    net.trace = out;
    try race(&net, out, 5000);
    const space: u64 = 65536 * @as(u64, res.Net.port_count);
    try out.print("  {d} id and port pairs. At {d} guesses a race, about {d} races\n", .{ space, guesses, space / guesses });
}
```

*Runnable: compiled to WebAssembly and executed by CI against Zig master. (`29-dns.cache`)*

## What just happened

**The second lookup cost nothing.** The first lookup of `www.example.com` left
six record sets in the cache:

- the servers for `com`, and their address;
- the server for `example.com`, and its address;
- the CNAME, and the address of `web.example.com`.

The second lookup found the CNAME and then the address, and sent no query.

**Every lookup after that started lower in the tree.** `www.example.org` took 3
queries, not 6. The cache did not know the `org` servers, so the walk still
began at the root. But the address of `ns1.example.com` came from the cache, so
the second walk did not happen.

**Records expire one by one.** After 400 seconds, the CNAME was gone: its TTL
was 300. The address of `web.example.com` (TTL 3600) and the servers of
`example.com` (TTL 86400) were still there. So the resolver asked the
`example.com` server directly, with 1 query.

**The cache keeps "no such name" too.** The second lookup of `nope.example.com`
cost nothing. RFC 2308 sets the time to keep a negative answer: the smaller of
the TTL of the SOA record and its last field. Here that is the smaller of 3600
and 600, so 600 seconds.

## The attack

A resolver sends its query over UDP, and the reply also travels over UDP. UDP
has no connection. So anyone who can send a packet to the resolver can send a
reply, and the resolver must decide which replies to believe.

The resolver accepts a reply only if all of these match the query:

- the id, 16 random bits;
- the port that the query came from;
- the question, name and type.

```zig
    fn matches(reply: []const u8, id: u16, name: []const u8, t: dns.Type) bool {
        var p: dns.Parser = .{ .msg = reply };
        const h = p.header() catch return false;
        if (!h.response or h.id != id or h.questions != 1) return false;
        const q = p.question() catch return false;
        return q.type == t and eql(q.name.text(), name);
    }
```

*Quoted from the source: `matches` from `snippets/29-dns/resolver.zig`.*

The attacker in step 5 does not see the query. It knows the question, because it
starts each lookup itself: it asks the resolver for `r1.example.com`, then
`r2.example.com`, and so on. For each one, it sends 50 forged replies with
random ids, and they arrive before the real reply.

**Race 875 won.** Each race has a chance of 50 in 65,536 that one guess matches.
On average a win takes about 1,311 races. This run took 875.

**The forged reply was a referral.** It did not say where `r875.example.com` is.
It said: "ask `ns1.example.com`, at `203.0.113.66`." That is the address of the
attacker's own server. The cache replaced its glue for `ns1.example.com` with
the newer one. After that, every name in `example.com` went to the attacker.
`example.com` resolved to `203.0.113.66`.

Dan Kaminsky published this attack in 2008. Each race uses a new name, so a
cached answer never stops the next race. Many resolvers then accepted the new
glue, as this cache does.

**The out-of-zone record failed.** The forged reply also said that
`www.example.org` was at the attacker's address. The reply came from the server
of `example.com`, and `www.example.org` is outside that zone. So the resolver
ignored it, and the cache still holds `203.0.113.90`. The name of this check is
the **bailiwick** rule. Without it, any server could speak for any name.

**A random port made the attack hopeless.** Step 6 also chose the source port at
random, from the 28,232 ports that Linux uses by default. Now a guess must match
the id and the port together: 1,850,212,352 pairs. At 50 guesses a race, a win
takes about 37 million races on average. In 5,000 races, no guess matched.

## Check yourself

The attacker in step 5 asks for `r1.example.com`, `r2.example.com` and so on.
Why not ask for `www.example.com` in every race?

After the first race, the answer for `www.example.com` is in the cache. The
resolver answers from the cache and sends no query to the server. With no query,
there is nothing to race. A new name each time forces a new query every time.

## If you know C

The fix of 2008 was in the resolvers, not in the protocol: pick the source port
at random, as RFC 5452 describes. In C that means a new socket for each query,
bound to port 0, so that the kernel picks the port. Some resolvers also mix the
case of the letters in the name and check that the reply copies it.

These checks raise the cost of a guess. **DNSSEC** removes the guess. Each zone
signs its records, and a resolver checks the signatures from the root down. A
forged record then fails the check, whatever its id and port.

[Implement From
Scratch](https://website-seven-murex-43.vercel.app/dns-resolver-c) covers
caches, trust and forged replies in C.

## Where this section ends

The three chapters built a resolver that speaks the real wire format:

- A message is a header and four lists of records, and names compress with
  pointers.
- A resolver walks from the root, follows referrals and glue, and restarts on a
  CNAME to another zone.
- A cache saves most queries, and the id, the port and the bailiwick rule keep
  forged replies out of it.

The [networking section](https://www.ziglang.in/learn/networking/udp-message/) sends real UDP
datagrams. A resolver for real use puts `Net.exchange` on top of such a socket,
with a timeout and a second try.
