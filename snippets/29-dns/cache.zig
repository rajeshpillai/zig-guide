//! title: Caching and Trust
//! A cache with TTLs makes most lookups free. It also gives an attacker something to poison, so the resolver must check each reply.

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
