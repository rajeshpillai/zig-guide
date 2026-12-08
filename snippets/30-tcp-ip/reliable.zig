//! title: Loss, Order and Retransmission
//! 120 bytes from A to B over a link that loses and reorders segments: timers, duplicate acks, a reassembly buffer and a receive window.

const std = @import("std");
const ip = @import("ip.zig");
const tcp = @import("tcp.zig");

/// The most data in one segment. Real Ethernet allows 1460 bytes.
const mss = 16;
const rto_min = 8;
const rto_max = 64;
const message_len = 120;

const iss_a: u32 = 52_000;
const iss_b: u32 = 91_000;

/// The link: each segment waits 1 to 4 ticks, so a later segment can
/// pass an earlier one. Some segments are lost.
const Link = struct {
    flight: [64]struct { at: u32, p: ip.Packet } = undefined,
    len: usize = 0,
    prng: std.Random.DefaultPrng,
    drop_percent: u32,
    lost: u32 = 0,

    fn put(l: *Link, t: u32, p: ip.Packet) bool {
        const r = l.prng.random();
        const roll = r.uintLessThan(u32, 100);
        const delay = 1 + r.uintLessThan(u32, 4);
        if (roll < l.drop_percent) {
            l.lost += 1;
            return false;
        }
        l.flight[l.len] = .{ .at = t + delay, .p = p };
        l.len += 1;
        return true;
    }

    /// Take one packet that is due, the oldest first.
    fn take(l: *Link, t: u32) ?ip.Packet {
        for (l.flight[0..l.len], 0..) |f, i| {
            if (f.at > t) continue;
            @memmove(l.flight[i .. l.len - 1], l.flight[i + 1 .. l.len]);
            l.len -= 1;
            return f.p;
        }
        return null;
    }
};

const Sender = struct {
    data: []const u8,
    /// Offsets into `data`. Real sequence numbers are `iss_a + 1 + offset`.
    una: u32 = 0,
    nxt: u32 = 0,
    /// The receiver's last advertised window.
    window: u32,
    rto: u32 = rto_min,
    timer_at: ?u32 = null,
    dup_acks: u32 = 0,
    fin_sent: bool = false,
    done: bool = false,
    sent: u32 = 0,
    resent: u32 = 0,
};

const Receiver = struct {
    /// Bytes in their place in the message, and which bytes are there.
    buf: [message_len]u8 = undefined,
    have: [message_len]bool = @splat(false),
    /// The next byte expected, and the next byte the program reads.
    nxt: u32 = 0,
    read: u32 = 0,
    fin: bool = false,
    /// The size of the buffer. The window it advertises is the free part.
    capacity: u32,

    fn window(r: *const Receiver) u32 {
        return r.capacity - (r.nxt - r.read);
    }
};

var out: *std.Io.Writer = undefined;
var link: Link = undefined;
var now: u32 = 0;

fn segAtoB(seq_off: u32, flags: tcp.Flags, data: []const u8) tcp.Seg {
    return .{ .src = ip.a_ip, .dst = ip.b_ip, .sport = 49152, .dport = 80, .seq = iss_a + 1 + seq_off, .ack = iss_b + 1, .flags = flags, .data = data };
}

fn transmit(s: tcp.Seg, what: []const u8) !void {
    const delivered = link.put(now, tcp.encode(s));
    try out.print("  t={d:>3}  {s}{s}\n", .{ now, what, if (delivered) "" else "  (lost)" });
}

/// Send one segment of data from offset `off`.
fn sendData(a: *Sender, off: u32, size: u32, why: []const u8) !void {
    var what: [64]u8 = undefined;
    const text = try std.mem.print(&what, "A > B  {s}{d}-{d}", .{ why, off, off + size - 1 });
    try transmit(segAtoB(off, .{ .ack = true }, a.data[off..][0..size]), text);
    a.sent += 1;
    if (a.timer_at == null) a.timer_at = now + a.rto;
}

fn sendFin(a: *Sender, why: []const u8) !void {
    var what: [64]u8 = undefined;
    const text = try std.mem.print(&what, "A > B  {s}fin {d}", .{ why, a.una });
    try transmit(segAtoB(@intCast(a.data.len), .{ .fin = true, .ack = true }, ""), text);
    a.fin_sent = true;
    if (a.timer_at == null) a.timer_at = now + a.rto;
}

fn senderTick(a: *Sender) !void {
    const len: u32 = @intCast(a.data.len);
    if (a.timer_at) |at| if (now >= at) {
        // The oldest segment had no ack in time. Send it again, and wait
        // twice as long before the next try.
        a.rto = @min(a.rto * 2, rto_max);
        a.timer_at = now + a.rto;
        a.dup_acks = 0;
        if (a.una < len and a.una < a.nxt) {
            try out.print("  t={d:>3}  A: no ack for {d}, timeout now {d}\n", .{ now, a.una, a.rto });
            a.resent += 1;
            try sendData(a, a.una, @min(mss, a.nxt - a.una), "again ");
        } else if (a.una == len and a.fin_sent) {
            try out.print("  t={d:>3}  A: no ack for the fin, timeout now {d}\n", .{ now, a.rto });
            try sendFin(a, "again ");
        } else if (a.window == 0 and a.nxt < len) {
            // The window is shut, and only an ack can open it. Send one
            // byte so that the receiver must answer with its window.
            try out.print("  t={d:>3}  A: the window is 0, probe with one byte\n", .{now});
            try sendData(a, a.nxt, 1, "probe ");
            a.nxt += 1;
        } else a.timer_at = null;
    };
    // New data, as far as the window allows.
    while (a.nxt < len and a.nxt - a.una < a.window) {
        const size = @min(mss, len - a.nxt, a.window - (a.nxt - a.una));
        try sendData(a, a.nxt, size, "");
        a.nxt += size;
    }
    if (a.nxt == len and a.una == len and !a.fin_sent) try sendFin(a, "");
    if (a.window == 0 and a.timer_at == null and a.nxt < len) a.timer_at = now + a.rto;
}

fn senderAck(a: *Sender, s: tcp.Seg) !void {
    const len: u32 = @intCast(a.data.len);
    const ack = s.ack -% (iss_a + 1);
    const same_window = s.window == a.window;
    a.window = s.window;
    if (ack > a.una and ack <= len + 1) {
        a.una = @min(ack, len);
        a.nxt = @max(a.nxt, a.una);
        a.dup_acks = 0;
        a.rto = rto_min;
        a.timer_at = if (a.una < a.nxt or (a.fin_sent and ack <= len)) now + a.rto else null;
        if (ack == len + 1) {
            a.done = true;
            a.timer_at = null;
        }
    } else if (ack == a.una and a.una < a.nxt and same_window) {
        // An ack that changes the window is news about the buffer, so it
        // does not count as a duplicate (RFC 5681).
        a.dup_acks += 1;
        // Three acks for the same byte: the segment after it is lost,
        // and later ones arrived. Send it again now, without the timer.
        if (a.dup_acks == 3) {
            try out.print("  t={d:>3}  A: 3 duplicate acks for {d}\n", .{ now, a.una });
            a.resent += 1;
            try sendData(a, a.una, @min(mss, a.nxt - a.una), "again ");
        }
    }
}

fn receiverSeg(b: *Receiver, s: tcp.Seg) !void {
    const off = s.seq -% (iss_a + 1);
    const end = off + @as(u32, @intCast(s.data.len));
    if (s.data.len > 0) {
        if (end <= b.nxt) {
            try out.print("  t={d:>3}  B: {d}-{d} again, already here\n", .{ now, off, end - 1 });
        } else if (end > b.nxt + b.window()) {
            try out.print("  t={d:>3}  B: {d}-{d} is outside the window, dropped\n", .{ now, off, end - 1 });
        } else {
            for (s.data, off..) |byte, k| {
                b.buf[k] = byte;
                b.have[k] = true;
            }
            const before = b.nxt;
            while (b.nxt < message_len and b.have[b.nxt]) b.nxt += 1;
            if (b.nxt == before) try out.print("  t={d:>3}  B: {d}-{d} out of order, kept\n", .{ now, off, end - 1 });
        }
    }
    if (s.flags.fin and off == b.nxt and b.nxt == message_len) b.fin = true;
    // Every segment gets an ack: the next byte expected, and the room left.
    const ack = iss_a + 1 + b.nxt + @intFromBool(b.fin);
    var what: [64]u8 = undefined;
    const text = try std.mem.print(&what, "B > A  ack {d}  window {d}", .{ b.nxt + @intFromBool(b.fin), b.window() });
    try transmit(.{ .src = ip.b_ip, .dst = ip.a_ip, .sport = 80, .dport = 49152, .seq = iss_b + 1, .ack = ack, .window = @intCast(b.window()), .flags = .{ .ack = true } }, text);
}

const Run = struct { seed: u64, capacity: u32, read_every: u32 };

fn transfer(run: Run) !void {
    var message: [message_len]u8 = undefined;
    for (&message, 0..) |*c, i| c.* = "abcdefghijklmnopqrstuvwxyz"[i % 26];
    var a: Sender = .{ .data = &message, .window = run.capacity };
    var b: Receiver = .{ .capacity = run.capacity };
    link = .{ .prng = .init(run.seed), .drop_percent = 15 };
    now = 0;

    try out.print("{d} bytes, at most {d} in a segment. B has a buffer of {d} bytes, and reads 8 bytes every {d} ticks\n", .{ message_len, mss, run.capacity, run.read_every });
    while (!a.done and now < 500) : (now += 1) {
        while (link.take(now)) |p| {
            const s = tcp.decode(&p) catch continue;
            if (s.dst.v == ip.b_ip.v) try receiverSeg(&b, s) else try senderAck(&a, s);
        }
        // The program on B reads slowly, so the buffer fills.
        if (now % run.read_every == 0) b.read = @min(b.read + 8, b.nxt);
        try senderTick(&a);
    }
    try out.print("A sent {d} data segments, {d} of them again. The link lost {d} segments\n", .{ a.sent, a.resent, link.lost });
    try out.print("B has {d} bytes, the same as the sent bytes: {}\n", .{ b.nxt, std.mem.eql(u8, b.buf[0..b.nxt], &message) });
}

pub fn main(init: std.process.Init) !void {
    var buf: [16384]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    out = &stdout.interface;
    defer out.flush() catch {};

    try out.writeAll("1. a small buffer, and a slow reader\n");
    try transfer(.{ .seed = 3, .capacity = 48, .read_every = 4 });
    try out.writeAll("2. a buffer for 6 segments, and a faster reader\n");
    try transfer(.{ .seed = 47, .capacity = 96, .read_every = 2 });
}
