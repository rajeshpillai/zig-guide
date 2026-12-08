# Expressions to x86-64

> A compiler for int main() with variables and arithmetic. It writes real x86-64 assembly, and an emulator in the same program runs that assembly in this page.

The [Tiny Language](https://www.ziglang.in/learn/tiny-lang/compiler/) section compiles to bytecode,
for a virtual machine that it also writes. This section compiles a small part of
C to the instructions of a real CPU: x86-64, the CPU of most desktop computers
and servers.

The output is **assembly text**. An assembler turns each instruction line of it
into the bytes of one machine instruction. Assembly is the last step that a
person can read, so it is the right output for a compiler that people study. GCC
and Clang show their own assembly with the `-S` option.

## How this page runs machine code

A browser cannot run x86-64 code. So each program in this section has two parts:

1. The **compiler** writes x86-64 assembly text, as a real compiler does.
2. An **emulator** reads the same text and runs it, one instruction at a time.
   It knows 23 instructions: the ones that these compilers write. It refuses any
   other instruction.

The emulator is what the page runs and what CI checks every night. On
2026-12-08, the assembly of every program in this section also went through
`zig cc` on an x86-64 Linux machine. The check linked each program with a C file
that calls it, and ran it. Each real result was the same as the emulator's
result. That check was by hand, and CI does not repeat it.

## The method

The compiler uses the method of chibicc, a small C compiler by Rui Ueyama. It
treats the CPU like a stack machine:

- Each expression leaves its value in the register `rax`.
- For `a + b`, it computes `a`, and pushes `rax` on the stack. Then it computes
  `b`, moves `b` to `rdi`, pops `a` back into `rax`, and adds.
- Each variable has a slot in the **stack frame** of the function, at a fixed
  distance below the register `rbp`.

A compiler that optimizes keeps values in registers and rarely uses the stack.
This method is slow, but it is short, and every expression compiles in the same
way.

## The program

```zig
const std = @import("std");
const Writer = std.Io.Writer;

// ---------------------------------------------------------------- lexer
// The lexer of the Tiny Language section, for C tokens. All three
// chapters use it, so it knows the keywords of all three.

pub const Tag = enum { num, ident, keyword, punct, eof };

pub const Token = struct {
    tag: Tag,
    text: []const u8,
    value: i64 = 0,
};

const keywords = [_][]const u8{ "int", "return", "if", "else", "while", "for", "sizeof" };
const two_char = [_][]const u8{ "==", "!=", "<=", ">=" };

pub fn tokenize(src: []const u8, toks: []Token) error{ BadChar, BadNumber, TooManyTokens }![]Token {
    var n: usize = 0;
    var i: usize = 0;
    while (true) : (n += 1) {
        while (i < src.len and std.ascii.isWhitespace(src[i])) i += 1;
        if (n == toks.len) return error.TooManyTokens;
        const start = i;
        var tag: Tag = .punct;
        if (i == src.len) {
            toks[n] = .{ .tag = .eof, .text = "the end" };
            return toks[0 .. n + 1];
        } else if (std.ascii.isDigit(src[i])) {
            tag = .num;
            while (i < src.len and std.ascii.isDigit(src[i])) i += 1;
        } else if (std.ascii.isAlphabetic(src[i]) or src[i] == '_') {
            while (i < src.len and (std.ascii.isAlphanumeric(src[i]) or src[i] == '_')) i += 1;
            tag = .ident;
            for (keywords) |k| {
                if (std.mem.eql(u8, k, src[start..i])) tag = .keyword;
            }
        } else if (i + 1 < src.len and isTwoChar(src[i .. i + 2])) {
            i += 2;
        } else if (std.mem.findScalar(u8, "+-*/&()[]{}<>=;,", src[i]) != null) {
            i += 1;
        } else return error.BadChar;
        toks[n] = .{ .tag = tag, .text = src[start..i] };
        if (tag == .num) toks[n].value = std.fmt.parseInt(i32, src[start..i], 10) catch return error.BadNumber;
    }
}

fn isTwoChar(s: []const u8) bool {
    for (two_char) |t| {
        if (std.mem.eql(u8, t, s)) return true;
    }
    return false;
}

/// Why a compile failed, and the token where it failed.
pub const Diag = struct { why: []const u8 = "", at: []const u8 = "" };

// ------------------------------------------------------------- compiler

/// After each expression, rax holds either its value, or the address of
/// the variable that holds its value. An assignment needs the address.
const Place = enum { value, address };

const Compiler = struct {
    toks: []const Token,
    pos: usize = 0,
    out: *Writer,
    diag: *Diag,
    /// Variable number i lives at [rbp - 8 * (i + 1)].
    locals: [16][]const u8 = undefined,
    local_count: u32 = 0,

    const Error = error{Compile} || Writer.Error;

    fn emit(c: *Compiler, comptime fmt: []const u8, args: anytype) Writer.Error!void {
        try c.out.print("  " ++ fmt ++ "\n", args);
    }

    fn fail(c: *Compiler, why: []const u8) Error {
        c.diag.* = .{ .why = why, .at = c.toks[c.pos].text };
        return error.Compile;
    }

    fn eat(c: *Compiler, text: []const u8) bool {
        const t = c.toks[c.pos];
        if (t.tag == .num or t.tag == .eof or !std.mem.eql(u8, t.text, text)) return false;
        c.pos += 1;
        return true;
    }

    fn expect(c: *Compiler, text: []const u8) Error!void {
        if (!c.eat(text)) return c.fail("this token is not the one expected here");
    }

    /// If rax holds an address, replace it with the value at that address.
    fn load(c: *Compiler, p: Place) Error!void {
        if (p == .address) try c.emit("mov rax, [rax]", .{});
    }

    fn function(c: *Compiler) Error!void {
        try c.expect("int");
        try c.expect("main");
        try c.expect("(");
        try c.expect(")");
        try c.expect("{");
        while (!c.eat("}")) try c.statement();
    }

    fn statement(c: *Compiler) Error!void {
        if (c.eat("int")) {
            const name = c.toks[c.pos];
            if (name.tag != .ident) return c.fail("a variable name must come after int");
            if (c.find(name.text) != null) return c.fail("this variable already exists");
            if (c.local_count == c.locals.len) return c.fail("too many variables");
            c.locals[c.local_count] = name.text;
            c.local_count += 1;
            c.pos += 1;
            if (c.eat("=")) {
                try c.emit("lea rax, [rbp-{d}]", .{8 * c.local_count});
                try c.assignTo();
            }
            return c.expect(";");
        }
        if (c.eat("return")) {
            try c.load(try c.expr());
            try c.emit("jmp .L.return", .{});
            return c.expect(";");
        }
        _ = try c.expr();
        try c.expect(";");
    }

    fn find(c: *Compiler, name: []const u8) ?u32 {
        for (c.locals[0..c.local_count], 0..) |l, i| {
            if (std.mem.eql(u8, l, name)) return @intCast(i);
        }
        return null;
    }

    fn expr(c: *Compiler) Error!Place {
        return c.assign();
    }

    fn assign(c: *Compiler) Error!Place {
        const left = try c.equality();
        if (left != .address and c.toks[c.pos].tag == .punct and std.mem.eql(u8, c.toks[c.pos].text, "="))
            return c.fail("the left side of = is not a variable");
        if (!c.eat("=")) return left;
        try c.assignTo();
        return .value;
    }

    /// rax holds an address. Save it, compute the right side, and store.
    fn assignTo(c: *Compiler) Error!void {
        try c.emit("push rax", .{});
        try c.load(try c.assign());
        try c.emit("pop rdi", .{});
        try c.emit("mov [rdi], rax", .{});
    }

    fn equality(c: *Compiler) Error!Place {
        var left = try c.relational();
        while (true) {
            const set = if (c.eat("==")) "sete" else if (c.eat("!=")) "setne" else return left;
            try c.pushLeft(left);
            try c.load(try c.relational());
            try c.compare(set);
            left = .value;
        }
    }

    fn relational(c: *Compiler) Error!Place {
        var left = try c.add();
        while (true) {
            const set = if (c.eat("<")) "setl" else if (c.eat("<=")) "setle" else if (c.eat(">")) "setg" else if (c.eat(">=")) "setge" else return left;
            try c.pushLeft(left);
            try c.load(try c.add());
            try c.compare(set);
            left = .value;
        }
    }

    fn add(c: *Compiler) Error!Place {
        var left = try c.mul();
        while (true) {
            const op = if (c.eat("+")) "add" else if (c.eat("-")) "sub" else return left;
            try c.pushLeft(left);
            try c.load(try c.mul());
            try c.popLeft();
            try c.emit("{s} rax, rdi", .{op});
            left = .value;
        }
    }

    fn mul(c: *Compiler) Error!Place {
        var left = try c.unary();
        while (true) {
            const times = c.eat("*");
            if (!times and !c.eat("/")) return left;
            try c.pushLeft(left);
            try c.load(try c.unary());
            try c.popLeft();
            if (times) {
                try c.emit("imul rax, rdi", .{});
            } else {
                // idiv divides rdx:rax, 128 bits. cqo fills rdx with the
                // sign bit of rax.
                try c.emit("cqo", .{});
                try c.emit("idiv rdi", .{});
            }
            left = .value;
        }
    }

    fn unary(c: *Compiler) Error!Place {
        if (c.eat("-")) {
            try c.load(try c.unary());
            try c.emit("neg rax", .{});
            return .value;
        }
        return c.primary();
    }

    fn primary(c: *Compiler) Error!Place {
        const t = c.toks[c.pos];
        if (c.eat("(")) {
            const p = try c.expr();
            try c.expect(")");
            return p;
        }
        if (t.tag == .num) {
            c.pos += 1;
            try c.emit("mov rax, {d}", .{t.value});
            return .value;
        }
        if (t.tag == .ident) {
            const i = c.find(t.text) orelse return c.fail("this variable does not exist");
            c.pos += 1;
            try c.emit("lea rax, [rbp-{d}]", .{8 * (i + 1)});
            return .address;
        }
        return c.fail("an expression must start here");
    }

    /// The stack holds the left side while the code for the right side runs.
    fn pushLeft(c: *Compiler, left: Place) Error!void {
        try c.load(left);
        try c.emit("push rax", .{});
    }

    /// The right side is in rax. Move it to rdi, and get the left side back.
    fn popLeft(c: *Compiler) Error!void {
        try c.emit("mov rdi, rax", .{});
        try c.emit("pop rax", .{});
    }

    fn compare(c: *Compiler, set: []const u8) Error!void {
        try c.popLeft();
        try c.emit("cmp rax, rdi", .{});
        try c.emit("{s} al", .{set});
        try c.emit("movzx rax, al", .{});
    }
};

/// Compile `int main() { ... }` to assembly text.
pub fn compile(src: []const u8, out: *Writer, diag: *Diag) !void {
    var toks_buf: [512]Token = undefined;
    const toks = try tokenize(src, &toks_buf);
    // The size of the stack frame is known only at the end of the body,
    // so the body goes to a second buffer first.
    var body_buf: [16 * 1024]u8 = undefined;
    var body: Writer = .fixed(&body_buf);
    var c: Compiler = .{ .toks = toks, .out = &body, .diag = diag };
    try c.function();
    if (c.toks[c.pos].tag != .eof) return c.fail("text after the end of main");

    try out.writeAll("  .intel_syntax noprefix\n  .globl main\nmain:\n");
    try out.writeAll("  push rbp\n  mov rbp, rsp\n");
    try out.print("  sub rsp, {d}\n", .{std.mem.alignForward(u32, 8 * c.local_count, 16)});
    try out.writeAll(body.buffered());
    try out.writeAll(".L.return:\n  mov rsp, rbp\n  pop rbp\n  ret\n");
}

// ------------------------------------------------------------- emulator
// The browser cannot run machine code, so this emulator reads the
// assembly text and runs it. It knows only the instructions that the
// compilers of this section write, and it refuses everything else.

pub const Reg = enum(u4) { rax, rcx, rdx, rbx, rsp, rbp, rsi, rdi, r8, r9 };

const reg_names = [_]struct { []const u8, Reg, u8 }{
    .{ "rax", .rax, 8 }, .{ "eax", .rax, 4 }, .{ "al", .rax, 1 },
    .{ "rcx", .rcx, 8 }, .{ "ecx", .rcx, 4 }, .{ "rdx", .rdx, 8 },
    .{ "edx", .rdx, 4 }, .{ "rsi", .rsi, 8 }, .{ "esi", .rsi, 4 },
    .{ "rdi", .rdi, 8 }, .{ "edi", .rdi, 4 }, .{ "r8", .r8, 8 },
    .{ "r8d", .r8, 4 },  .{ "r9", .r9, 8 },   .{ "r9d", .r9, 4 },
    .{ "rbp", .rbp, 8 }, .{ "rsp", .rsp, 8 },
};

pub const Operand = union(enum) {
    none,
    reg: struct { r: Reg, size: u8 },
    imm: i64,
    /// [base + disp], `size` bytes.
    mem: struct { base: Reg, disp: i64, size: u8 },
    label: []const u8,
};

pub const Op = enum {
    push,
    pop,
    mov,
    movsxd,
    movzx,
    lea,
    add,
    sub,
    imul,
    neg,
    cqo,
    idiv,
    cmp,
    sete,
    setne,
    setl,
    setle,
    setg,
    setge,
    jmp,
    je,
    call,
    ret,
};

const Instr = struct { op: Op, a: Operand = .none, b: Operand = .none };

pub const mem_size = 1 << 16;
/// The return address that ends the run, when main returns.
const halt: u64 = std.math.maxInt(u64);

pub const Machine = struct {
    regs: [10]u64 = @splat(0),
    mem: [mem_size]u8 = undefined,
    code: [2048]Instr = undefined,
    code_len: usize = 0,
    labels: [256]struct { name: []const u8, at: usize } = undefined,
    label_count: usize = 0,
    /// The two values of the last cmp. setl, je and the others read them.
    left: i64 = 0,
    right: i64 = 0,
    steps: u32 = 0,
    /// For error.MisalignedCall: the value of rsp at the call.
    bad_rsp: u64 = 0,

    pub const Error = error{
        UnknownInstruction,
        BadOperand,
        UnknownLabel,
        TooLong,
        BadAddress,
        DivideError,
        MisalignedCall,
        TooManySteps,
    };

    /// Read the assembly text. Each line is a label, a directive or one
    /// instruction.
    pub fn assemble(m: *Machine, text: []const u8) Error!void {
        m.code_len = 0;
        m.label_count = 0;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " ");
            if (line.len == 0) continue;
            if (line[line.len - 1] == ':') {
                if (m.label_count == m.labels.len) return error.TooLong;
                m.labels[m.label_count] = .{ .name = line[0 .. line.len - 1], .at = m.code_len };
                m.label_count += 1;
                continue;
            }
            if (line[0] == '.') continue; // .intel_syntax and .globl
            if (m.code_len == m.code.len) return error.TooLong;
            const space = std.mem.findScalar(u8, line, ' ') orelse line.len;
            var in: Instr = .{ .op = std.meta.stringToEnum(Op, line[0..space]) orelse
                return error.UnknownInstruction };
            var args = std.mem.splitScalar(u8, line[space..], ',');
            if (line.len > space) in.a = try operand(args.next().?);
            if (args.next()) |b| in.b = try operand(b);
            m.code[m.code_len] = in;
            m.code_len += 1;
        }
    }

    fn operand(text: []const u8) Error!Operand {
        var s = std.mem.trim(u8, text, " ");
        var size: u8 = 8;
        if (std.mem.startsWith(u8, s, "dword ptr ")) {
            size = 4;
            s = s["dword ptr ".len..];
        } else if (std.mem.startsWith(u8, s, "qword ptr ")) {
            s = s["qword ptr ".len..];
        }
        if (s.len > 2 and s[0] == '[' and s[s.len - 1] == ']') {
            const inner = s[1 .. s.len - 1];
            const sign = std.mem.findAny(u8, inner, "+-") orelse inner.len;
            const base = try register(inner[0..sign]);
            if (base.size != 8) return error.BadOperand;
            var disp: i64 = 0;
            if (sign < inner.len) {
                disp = std.fmt.parseInt(i64, inner[sign + 1 ..], 10) catch return error.BadOperand;
                if (inner[sign] == '-') disp = -disp;
            }
            return .{ .mem = .{ .base = base.r, .disp = disp, .size = size } };
        }
        if (register(s)) |r| return .{ .reg = .{ .r = r.r, .size = r.size } } else |_| {}
        if (std.fmt.parseInt(i64, s, 10)) |v| return .{ .imm = v } else |_| {}
        return .{ .label = s };
    }

    fn register(s: []const u8) Error!struct { r: Reg, size: u8 } {
        for (reg_names) |n| {
            if (std.mem.eql(u8, n[0], s)) return .{ .r = n[1], .size = n[2] };
        }
        return error.BadOperand;
    }

    fn reg(m: *Machine, r: Reg) *u64 {
        return &m.regs[@backingInt(r)];
    }

    fn address(m: *Machine, base: Reg, disp: i64) u64 {
        return m.reg(base).* +% @as(u64, @bitCast(disp));
    }

    /// The first 4 KiB are never valid, so a null pointer fails here.
    fn checked(addr: u64, size: u8) Error!usize {
        if (addr < 4096 or addr > @as(u64, mem_size) - size) return error.BadAddress;
        return @intCast(addr);
    }

    fn load(m: *Machine, addr: u64, size: u8) Error!u64 {
        const a = try checked(addr, size);
        return switch (size) {
            1 => m.mem[a],
            4 => std.mem.readInt(u32, m.mem[a..][0..4], .little),
            else => std.mem.readInt(u64, m.mem[a..][0..8], .little),
        };
    }

    fn store(m: *Machine, addr: u64, size: u8, v: u64) Error!void {
        const a = try checked(addr, size);
        switch (size) {
            1 => m.mem[a] = @truncate(v),
            4 => std.mem.writeInt(u32, m.mem[a..][0..4], @truncate(v), .little),
            else => std.mem.writeInt(u64, m.mem[a..][0..8], v, .little),
        }
    }

    fn get(m: *Machine, o: Operand) Error!u64 {
        return switch (o) {
            .reg => |r| switch (r.size) {
                1 => m.reg(r.r).* & 0xff,
                4 => m.reg(r.r).* & 0xffff_ffff,
                else => m.reg(r.r).*,
            },
            .imm => |v| @bitCast(v),
            .mem => |x| m.load(m.address(x.base, x.disp), x.size),
            else => error.BadOperand,
        };
    }

    fn set(m: *Machine, o: Operand, v: u64) Error!void {
        switch (o) {
            .reg => |r| {
                const p = m.reg(r.r);
                p.* = switch (r.size) {
                    // A write to al keeps the other 56 bits of rax.
                    1 => (p.* & ~@as(u64, 0xff)) | (v & 0xff),
                    // A write to eax clears the upper 32 bits of rax.
                    4 => v & 0xffff_ffff,
                    else => v,
                };
            },
            .mem => |x| try m.store(m.address(x.base, x.disp), x.size, v),
            else => return error.BadOperand,
        }
    }

    fn push(m: *Machine, v: u64) Error!void {
        m.reg(.rsp).* -%= 8;
        try m.store(m.reg(.rsp).*, 8, v);
    }

    fn pop(m: *Machine) Error!u64 {
        const v = try m.load(m.reg(.rsp).*, 8);
        m.reg(.rsp).* +%= 8;
        return v;
    }

    fn label(m: *Machine, o: Operand) Error!usize {
        if (o != .label) return error.BadOperand;
        for (m.labels[0..m.label_count]) |l| {
            if (std.mem.eql(u8, l.name, o.label)) return l.at;
        }
        return error.UnknownLabel;
    }

    /// Call `entry` as the C runtime calls main, and return rax.
    pub fn run(m: *Machine, entry: []const u8) Error!u64 {
        m.regs = @splat(0);
        m.steps = 0;
        // rsp is a multiple of 16 before the call. The call pushes 8 bytes.
        m.reg(.rsp).* = mem_size;
        try m.push(halt);
        var pc = try m.label(.{ .label = entry });
        while (true) {
            if (pc >= m.code_len) return error.BadAddress;
            m.steps += 1;
            if (m.steps > 10_000_000) return error.TooManySteps;
            const in = m.code[pc];
            pc += 1;
            const a = in.a;
            const b = in.b;
            switch (in.op) {
                .push => try m.push(try m.get(a)),
                .pop => try m.set(a, try m.pop()),
                .mov => try m.set(a, try m.get(b)),
                .movzx => try m.set(a, try m.get(b)),
                .movsxd => {
                    const low: u32 = @truncate(try m.get(b));
                    try m.set(a, @bitCast(@as(i64, @as(i32, @bitCast(low)))));
                },
                .lea => {
                    if (b != .mem) return error.BadOperand;
                    try m.set(a, m.address(b.mem.base, b.mem.disp));
                },
                .add => try m.set(a, (try m.get(a)) +% (try m.get(b))),
                .sub => try m.set(a, (try m.get(a)) -% (try m.get(b))),
                .imul => try m.set(a, (try m.get(a)) *% (try m.get(b))),
                .neg => try m.set(a, 0 -% (try m.get(a))),
                .cqo => m.reg(.rdx).* = if (@as(i64, @bitCast(m.reg(.rax).*)) < 0) halt else 0,
                .idiv => {
                    const d: i64 = @bitCast(try m.get(a));
                    const n: i64 = @bitCast(m.reg(.rax).*);
                    // The CPU raises a divide error for both cases.
                    if (d == 0 or (n == std.math.minInt(i64) and d == -1)) return error.DivideError;
                    m.reg(.rax).* = @bitCast(@divTrunc(n, d));
                    m.reg(.rdx).* = @bitCast(@rem(n, d));
                },
                .cmp => {
                    m.left = @bitCast(try m.get(a));
                    m.right = @bitCast(try m.get(b));
                },
                .sete => try m.set(a, @intFromBool(m.left == m.right)),
                .setne => try m.set(a, @intFromBool(m.left != m.right)),
                .setl => try m.set(a, @intFromBool(m.left < m.right)),
                .setle => try m.set(a, @intFromBool(m.left <= m.right)),
                .setg => try m.set(a, @intFromBool(m.left > m.right)),
                .setge => try m.set(a, @intFromBool(m.left >= m.right)),
                .jmp => pc = try m.label(a),
                .je => if (m.left == m.right) {
                    pc = try m.label(a);
                },
                .call => {
                    // The System V ABI: rsp is a multiple of 16 at a call.
                    if (m.reg(.rsp).* % 16 != 0) {
                        m.bad_rsp = m.reg(.rsp).*;
                        return error.MisalignedCall;
                    }
                    const target = try m.label(a);
                    try m.push(pc);
                    pc = target;
                },
                .ret => {
                    const back = try m.pop();
                    if (back == halt) return m.reg(.rax).*;
                    pc = @intCast(back);
                },
            }
        }
    }
};

// ----------------------------------------------------------------- main

var machine: Machine = .{};

/// Compile, print the assembly if `show` is true, run, and print the result.
pub fn runC(
    out: *Writer,
    src: []const u8,
    show: bool,
    comptime compileFn: fn ([]const u8, *Writer, *Diag) anyerror!void,
) !void {
    try out.print("{s}\n", .{src});
    var asm_buf: [32 * 1024]u8 = undefined;
    var asm_text: Writer = .fixed(&asm_buf);
    var diag: Diag = .{};
    compileFn(src, &asm_text, &diag) catch |err| {
        if (err != error.Compile) return err;
        return out.print("  error at \"{s}\": {s}\n\n", .{ diag.at, diag.why });
    };
    if (show) try out.print("{s}", .{asm_text.buffered()});
    try machine.assemble(asm_text.buffered());
    const rax = machine.run("main") catch |err| {
        try out.print("  the emulator stopped: {t}", .{err});
        if (err == error.MisalignedCall) try out.print(", rsp = {d}, rsp % 16 = {d}", .{ machine.bad_rsp, machine.bad_rsp % 16 });
        return out.writeAll("\n\n");
    };
    // main returns an int: the low 32 bits of rax.
    const result: i32 = @bitCast(@as(u32, @truncate(rax)));
    try out.print("  main returned {d}, after {d} instructions\n\n", .{ result, machine.steps });
}

/// Compile and run, and return what main returned.
pub fn exec(
    src: []const u8,
    diag: *Diag,
    comptime compileFn: fn ([]const u8, *Writer, *Diag) anyerror!void,
) !i32 {
    var asm_buf: [32 * 1024]u8 = undefined;
    var asm_text: Writer = .fixed(&asm_buf);
    try compileFn(src, &asm_text, diag);
    try machine.assemble(asm_text.buffered());
    return @bitCast(@as(u32, @truncate(try machine.run("main"))));
}

fn compileAny(src: []const u8, out: *Writer, diag: *Diag) anyerror!void {
    return compile(src, out, diag);
}

pub fn main(init: std.process.Init) !void {
    var buf: [16 * 1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &stdout.interface;
    defer out.flush() catch {};

    try runC(out, "int main() { return 2 + 3 * 4; }", true, compileAny);
    try runC(out, "int main() { int a = 7; int b = a * 6; return b / 4 - (a - 10); }", true, compileAny);
    try runC(out, "int main() { int x = -7; return (x / 2 == -3) + (x < 0) * 10; }", false, compileAny);
    try runC(out, "int main() { int a; a = 2147483647; return a + 1 < 0; }", false, compileAny);
    try runC(out, "int main() { return y; }", false, compileAny);
    try runC(out, "int main() { 3 = 4; return 0; }", false, compileAny);
}
```

*Runnable: compiled to WebAssembly and executed by CI against Zig master. (`31-c-compiler.expr`)*

## What just happened

**`2 + 3 * 4` became 18 instructions.** The parser follows the precedence rules
of the [Tiny Language parser](https://www.ziglang.in/learn/tiny-lang/parser/), so `3 * 4` runs before
the add. Each number becomes one `mov rax, N`. Each operator becomes the same
four steps: push, compute the right side, `mov rdi, rax`, `pop rax`. Then one
instruction does the work: `imul rax, rdi` or `add rax, rdi`.

**The function starts and ends in a fixed way.** These lines are the
**prologue**:

```
push rbp
mov rbp, rsp
sub rsp, 16
```

`push rbp` saves the `rbp` of the caller. `mov rbp, rsp` makes `rbp` point at
the top of the new frame. `sub rsp, 16` makes room for the variables. The stack
grows down, so the room is below `rbp`, and the variables are at `[rbp-8]` and
`[rbp-16]`. The **epilogue** after `.L.return` undoes all of it, and `ret`
returns to the caller.

**The frame size is a multiple of 16.** With 2 variables of 8 bytes, it is 16.
With 3, it would be 32, not 24. The [next chapter](https://www.ziglang.in/learn/c-compiler/functions/)
explains why: a function call needs `rsp` at a multiple of 16.

**A variable is an address first.** For `a`, the compiler writes
`lea rax, [rbp-8]`. `lea` computes the address and does not read memory. Then it
decides:

- If `a` is a value in an expression, the next line is `mov rax, [rax]`, which
  reads the value at that address.
- If `a` is the left side of `=`, the compiler keeps the address. It pushes it,
  computes the right side, pops the address into `rdi`, and writes
  `mov [rdi], rax`.

```zig
    /// rax holds an address. Save it, compute the right side, and store.
    fn assignTo(c: *Compiler) Error!void {
        try c.emit("push rax", .{});
        try c.load(try c.assign());
        try c.emit("pop rdi", .{});
        try c.emit("mov [rdi], rax", .{});
    }
```

*Quoted from the source: `assignTo` from `snippets/31-c-compiler/expr.zig`.*

So `3 = 4` is an error. The number 3 has a value and no address.

**Division needs two more instructions.** `idiv rdi` divides the 128-bit number
in `rdx` and `rax` by `rdi`. It puts the quotient in `rax` and the remainder in
`rdx`. So the compiler first writes `cqo`, which fills `rdx` with copies of the
sign bit of `rax`.

`idiv` rounds toward zero, as C does: `-7 / 2` is `-3`. The third program
returned 11: 1 for that test, and 10 because `x < 0` is 1.

**A comparison makes a 0 or a 1.** `cmp rax, rdi` compares the two values and
sets the CPU's flags. `setl al` writes 1 to `al`, the lowest byte of `rax`, if
the result was "less than", and 0 if not. `al` is only 8 bits, so
`movzx rax, al` clears the other 56 bits of `rax`.

**Every value here is 8 bytes.** The fourth program adds 1 to 2,147,483,647, the
largest 32-bit int. The result is not negative, because this compiler keeps an
int in 8 bytes. A real C `int` is 4 bytes, and in C that addition overflows,
which is undefined behaviour. The [third chapter](https://www.ziglang.in/learn/c-compiler/pointers/)
gives `int` its real size.

## Check yourself

The compiler gives each variable its own slot, at `[rbp-8]`, `[rbp-16]` and on.
Why can a function not use fixed addresses for its variables, such as one
address for `a` for the whole program?

A function can call itself, and each call needs its own `a`. With `rbp`, the
address of `a` depends on the frame of the current call. The next chapter runs
`fib(20)`, which has up to 20 calls of `fib` active at one time, each with its
own `n`.

## If you know C

This is the output that `gcc -S` gives, in a different style. Two differences
matter when you compare:

- GCC and the GNU assembler use **AT&T syntax** by default: `movq %rsp, %rbp`,
  with the destination last. This compiler writes `.intel_syntax noprefix` at
  the top and uses Intel syntax: `mov rbp, rsp`, with the destination first.
  `gcc -S -masm=intel` gives a similar style.
- At `-O0`, GCC also keeps each variable in the stack frame, at an offset from
  `rbp`. With optimization on, most variables never touch memory.

[Implement From Scratch](https://website-seven-murex-43.vercel.app/compiler-c)
builds a C compiler in C that writes x86-64 assembly, from the lexer to function
calls.

Next: [control flow and calls](https://www.ziglang.in/learn/c-compiler/functions/).
