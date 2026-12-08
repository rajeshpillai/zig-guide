//! title: Control Flow and Calls
//! if, while, for and functions with up to six arguments. The compiler keeps the stack aligned at each call, as the System V ABI requires.

const std = @import("std");
const Writer = std.Io.Writer;
const base = @import("expr.zig");
const Token = base.Token;
const Diag = base.Diag;

const Place = enum { value, address };

/// The first six integer arguments go in these registers, in this order.
const arg_regs = [_][]const u8{ "rdi", "rsi", "rdx", "rcx", "r8", "r9" };

pub const Options = struct {
    /// Keep rsp a multiple of 16 at each call. Turn it off to see why.
    align_calls: bool = true,
};

const Compiler = struct {
    toks: []const Token,
    pos: usize = 0,
    out: *Writer,
    diag: *Diag,
    opts: Options,
    /// The name of the function that the compiler is in.
    name: []const u8 = "",
    locals: [16][]const u8 = undefined,
    local_count: u32 = 0,
    /// The number of 8-byte values that this function pushed and did not
    /// pop yet. An odd number means that rsp is not a multiple of 16.
    depth: u32 = 0,
    /// A number for each if, while and for, to make its labels unique.
    label_count: u32 = 0,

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

    fn ident(c: *Compiler) Error![]const u8 {
        const t = c.toks[c.pos];
        if (t.tag != .ident) return c.fail("a name must come here");
        c.pos += 1;
        return t.text;
    }

    fn push(c: *Compiler) Error!void {
        try c.emit("push rax", .{});
        c.depth += 1;
    }

    fn pop(c: *Compiler, reg: []const u8) Error!void {
        try c.emit("pop {s}", .{reg});
        c.depth -= 1;
    }

    fn load(c: *Compiler, p: Place) Error!void {
        if (p == .address) try c.emit("mov rax, [rax]", .{});
    }

    fn declare(c: *Compiler, name: []const u8) Error!u32 {
        if (c.find(name) != null) return c.fail("this variable already exists");
        if (c.local_count == c.locals.len) return c.fail("too many variables");
        c.locals[c.local_count] = name;
        c.local_count += 1;
        return 8 * c.local_count;
    }

    fn find(c: *Compiler, name: []const u8) ?u32 {
        for (c.locals[0..c.local_count], 0..) |l, i| {
            if (std.mem.eql(u8, l, name)) return @intCast(i);
        }
        return null;
    }

    /// int name(int a, int b) { ... }
    fn function(c: *Compiler, out: *Writer) Error!void {
        try c.expect("int");
        c.name = try c.ident();
        c.local_count = 0;
        c.depth = 0;
        var body_buf: [16 * 1024]u8 = undefined;
        var body: Writer = .fixed(&body_buf);
        c.out = &body;

        // The arguments arrive in registers. Store each one in its own
        // variable, so the body treats it like any other variable.
        try c.expect("(");
        var n: usize = 0;
        while (!c.eat(")")) {
            if (n > 0) try c.expect(",");
            if (n == arg_regs.len) return c.fail("more than six arguments");
            try c.expect("int");
            const offset = try c.declare(try c.ident());
            try c.emit("mov [rbp-{d}], {s}", .{ offset, arg_regs[n] });
            n += 1;
        }
        try c.expect("{");
        while (!c.eat("}")) try c.statement();

        try out.print("  .globl {s}\n{s}:\n", .{ c.name, c.name });
        try out.writeAll("  push rbp\n  mov rbp, rsp\n");
        try out.print("  sub rsp, {d}\n", .{std.mem.alignForward(u32, 8 * c.local_count, 16)});
        try out.writeAll(body.buffered());
        // A function that ends without return returns whatever rax holds.
        try out.print(".L.return.{s}:\n  mov rsp, rbp\n  pop rbp\n  ret\n", .{c.name});
    }

    fn statement(c: *Compiler) Error!void {
        if (c.eat("{")) {
            while (!c.eat("}")) try c.statement();
        } else if (c.eat("int")) {
            const offset = try c.declare(try c.ident());
            if (c.eat("=")) {
                try c.emit("lea rax, [rbp-{d}]", .{offset});
                try c.assignTo();
            }
            try c.expect(";");
        } else if (c.eat("return")) {
            try c.load(try c.expr());
            try c.emit("jmp .L.return.{s}", .{c.name});
            try c.expect(";");
        } else if (c.eat("if")) {
            const n = c.newLabel();
            try c.condition();
            try c.emit("je .L.else.{d}", .{n});
            try c.statement();
            try c.emit("jmp .L.end.{d}", .{n});
            try c.out.print(".L.else.{d}:\n", .{n});
            if (c.eat("else")) try c.statement();
            try c.out.print(".L.end.{d}:\n", .{n});
        } else if (c.eat("while")) {
            const n = c.newLabel();
            try c.out.print(".L.begin.{d}:\n", .{n});
            try c.condition();
            try c.emit("je .L.end.{d}", .{n});
            try c.statement();
            try c.emit("jmp .L.begin.{d}", .{n});
            try c.out.print(".L.end.{d}:\n", .{n});
        } else if (c.eat("for")) {
            try c.forLoop();
        } else {
            _ = try c.expr();
            try c.expect(";");
        }
    }

    fn newLabel(c: *Compiler) u32 {
        c.label_count += 1;
        return c.label_count;
    }

    /// ( expr ), then compare it with 0. je jumps when it is false.
    fn condition(c: *Compiler) Error!void {
        try c.expect("(");
        try c.load(try c.expr());
        try c.expect(")");
        try c.emit("cmp rax, 0", .{});
    }

    /// for (init; cond; step) body. The step comes before the body in the
    /// source, but it runs after the body. So the compiler writes it to a
    /// second buffer, and copies it in after the body.
    fn forLoop(c: *Compiler) Error!void {
        const n = c.newLabel();
        try c.expect("(");
        if (!c.eat(";")) {
            _ = try c.expr();
            try c.expect(";");
        }
        try c.out.print(".L.begin.{d}:\n", .{n});
        if (!c.eat(";")) {
            try c.load(try c.expr());
            try c.expect(";");
            try c.emit("cmp rax, 0", .{});
            try c.emit("je .L.end.{d}", .{n});
        }
        var step_buf: [2048]u8 = undefined;
        var step: Writer = .fixed(&step_buf);
        const body = c.out;
        c.out = &step;
        if (!c.eat(")")) {
            _ = try c.expr();
            try c.expect(")");
        }
        c.out = body;
        try c.statement();
        try c.out.writeAll(step.buffered());
        try c.emit("jmp .L.begin.{d}", .{n});
        try c.out.print(".L.end.{d}:\n", .{n});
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

    fn assignTo(c: *Compiler) Error!void {
        try c.push();
        try c.load(try c.assign());
        try c.pop("rdi");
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
            c.pos += 1;
            if (c.eat("(")) {
                try c.call(t.text);
                return .value;
            }
            c.pos -= 1;
            const i = c.find(t.text) orelse return c.fail("this variable does not exist");
            c.pos += 1;
            try c.emit("lea rax, [rbp-{d}]", .{8 * (i + 1)});
            return .address;
        }
        return c.fail("an expression must start here");
    }

    /// name(a, b, ...): compute each argument and push it. Then pop them
    /// into the argument registers, the last one first.
    fn call(c: *Compiler, name: []const u8) Error!void {
        var n: usize = 0;
        while (!c.eat(")")) {
            if (n > 0) try c.expect(",");
            if (n == arg_regs.len) return c.fail("more than six arguments");
            try c.load(try c.assign());
            try c.push();
            n += 1;
        }
        var i = n;
        while (i > 0) {
            i -= 1;
            try c.pop(arg_regs[i]);
        }
        if (c.opts.align_calls and c.depth % 2 == 1) {
            try c.emit("sub rsp, 8", .{});
            try c.emit("call {s}", .{name});
            try c.emit("add rsp, 8", .{});
        } else {
            try c.emit("call {s}", .{name});
        }
    }

    fn pushLeft(c: *Compiler, left: Place) Error!void {
        try c.load(left);
        try c.push();
    }

    fn popLeft(c: *Compiler) Error!void {
        try c.emit("mov rdi, rax", .{});
        try c.pop("rax");
    }

    fn compare(c: *Compiler, set: []const u8) Error!void {
        try c.popLeft();
        try c.emit("cmp rax, rdi", .{});
        try c.emit("{s} al", .{set});
        try c.emit("movzx rax, al", .{});
    }
};

/// Compile a list of functions to assembly text.
pub fn compileWith(src: []const u8, out: *Writer, diag: *Diag, opts: Options) !void {
    var toks_buf: [1024]Token = undefined;
    const toks = try base.tokenize(src, &toks_buf);
    var c: Compiler = .{ .toks = toks, .out = out, .diag = diag, .opts = opts };
    try out.writeAll("  .intel_syntax noprefix\n");
    while (c.toks[c.pos].tag != .eof) try c.function(out);
}

pub fn compile(src: []const u8, out: *Writer, diag: *Diag) anyerror!void {
    return compileWith(src, out, diag, .{});
}

fn compileUnaligned(src: []const u8, out: *Writer, diag: *Diag) anyerror!void {
    return compileWith(src, out, diag, .{ .align_calls = false });
}

pub fn main(init: std.process.Init) !void {
    var buf: [16 * 1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &stdout.interface;
    defer out.flush() catch {};

    try out.writeAll("1. loops\n");
    try base.runC(out,
        \\int main() {
        \\  int sum = 0; int i;
        \\  for (i = 1; i <= 10; i = i + 1) sum = sum + i;
        \\  while (sum > 50) sum = sum - 7;
        \\  return sum;
        \\}
    , false, compile);

    try out.writeAll("2. six arguments, in six registers\n");
    try base.runC(out,
        \\int digits(int a, int b, int c, int d, int e, int f) {
        \\  return a * 100000 + b * 10000 + c * 1000 + d * 100 + e * 10 + f;
        \\}
        \\int main() { return digits(1, 2, 3, 4, 5, 6); }
    , false, compile);

    try out.writeAll("3. recursion\n");
    const fib =
        \\int fib(int n) {
        \\  if (n < 2) return n;
        \\  return fib(n - 1) + fib(n - 2);
        \\}
    ;
    try base.runC(out, fib ++ "\nint main() { return fib(10); }", true, compile);
    try base.runC(out, fib ++ "\nint main() { return fib(20); }", false, compile);

    try out.writeAll("4. a call with one value on the stack, aligned and not\n");
    const one = "int one() { return 1; }\nint main() { return 1 + one(); }";
    try base.runC(out, one, false, compile);
    try base.runC(out, one, false, compileUnaligned);
}
