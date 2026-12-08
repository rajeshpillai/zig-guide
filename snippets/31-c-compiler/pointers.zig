//! title: Types, Pointers and Arrays
//! Each expression gets a type. An int is 4 bytes and a pointer is 8. The expression p + 1 moves by the size of what p points at.

const std = @import("std");
const Writer = std.Io.Writer;
const base = @import("expr.zig");
const Token = base.Token;
const Diag = base.Diag;

/// A type is an index into `Compiler.types`. Index 0 is int.
const TypeId = u8;
const int: TypeId = 0;

const Type = struct {
    kind: enum { int, ptr, array },
    /// For a pointer or an array: the type of the element.
    elem: TypeId = int,
    /// For an array: the number of elements.
    len: u32 = 0,
};

/// An expression's type, and where its value is. With `.address`, rax
/// holds the address of the value, not the value.
const Value = struct {
    ty: TypeId,
    place: enum { value, address } = .value,
};

const Local = struct { name: []const u8, ty: TypeId, offset: u32 };

const arg_regs = [_][]const u8{ "rdi", "rsi", "rdx", "rcx", "r8", "r9" };
/// The low 32 bits of the same six registers.
const arg_regs32 = [_][]const u8{ "edi", "esi", "edx", "ecx", "r8d", "r9d" };

const Compiler = struct {
    toks: []const Token,
    pos: usize = 0,
    out: *Writer,
    diag: *Diag,
    name: []const u8 = "",
    types: [64]Type = undefined,
    type_count: u8 = 1,
    locals: [16]Local = undefined,
    local_count: u32 = 0,
    /// The bytes of stack that the variables use so far.
    frame: u32 = 0,
    depth: u32 = 0,
    label_count: u32 = 0,

    const Error = error{Compile} || Writer.Error;

    fn emit(c: *Compiler, comptime fmt: []const u8, args: anytype) Writer.Error!void {
        try c.out.print("  " ++ fmt ++ "\n", args);
    }

    fn failAt(c: *Compiler, pos: usize, why: []const u8) Error {
        c.diag.* = .{ .why = why, .at = c.toks[pos].text };
        return error.Compile;
    }

    fn fail(c: *Compiler, why: []const u8) Error {
        return c.failAt(c.pos, why);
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

    // ------------------------------------------------------------ types

    /// Each type is in the table once, so two types are the same type
    /// when their indexes are equal.
    fn typeOf(c: *Compiler, t: Type) Error!TypeId {
        for (c.types[1..c.type_count], 1..) |have, i| {
            if (std.meta.eql(have, t)) return @intCast(i);
        }
        if (c.type_count == c.types.len) return c.fail("too many types");
        c.types[c.type_count] = t;
        c.type_count += 1;
        return c.type_count - 1;
    }

    fn pointerTo(c: *Compiler, t: TypeId) Error!TypeId {
        return c.typeOf(.{ .kind = .ptr, .elem = t });
    }

    fn kind(c: *Compiler, t: TypeId) @FieldType(Type, "kind") {
        return if (t == int) .int else c.types[t].kind;
    }

    fn sizeOf(c: *Compiler, t: TypeId) u32 {
        return switch (c.kind(t)) {
            .int => 4,
            .ptr => 8,
            .array => c.types[t].len * c.sizeOf(c.types[t].elem),
        };
    }

    fn alignOf(c: *Compiler, t: TypeId) u32 {
        return switch (c.kind(t)) {
            .int => 4,
            .ptr => 8,
            .array => c.alignOf(c.types[t].elem),
        };
    }

    /// int, then a * for each level of pointer: int **p.
    fn baseType(c: *Compiler) Error!TypeId {
        try c.expect("int");
        var t = int;
        while (c.eat("*")) t = try c.pointerTo(t);
        return t;
    }

    fn declare(c: *Compiler, name: []const u8, ty: TypeId) Error!Local {
        for (c.locals[0..c.local_count]) |l| {
            if (std.mem.eql(u8, l.name, name)) return c.fail("this variable already exists");
        }
        if (c.local_count == c.locals.len) return c.fail("too many variables");
        c.frame = std.mem.alignForward(u32, c.frame + c.sizeOf(ty), c.alignOf(ty));
        const l: Local = .{ .name = name, .ty = ty, .offset = c.frame };
        c.locals[c.local_count] = l;
        c.local_count += 1;
        return l;
    }

    // ------------------------------------------------- values in rax

    /// Make sure that rax holds the value. An array is the one exception:
    /// its value is its address, as a pointer to its first element.
    fn rvalue(c: *Compiler, v: Value) Error!TypeId {
        if (v.place == .value) return v.ty;
        switch (c.kind(v.ty)) {
            .int => try c.emit("movsxd rax, dword ptr [rax]", .{}),
            .ptr => try c.emit("mov rax, [rax]", .{}),
            .array => return c.pointerTo(c.types[v.ty].elem),
        }
        return v.ty;
    }

    /// Store rax at the address in rdi, with the size of `ty`.
    fn store(c: *Compiler, ty: TypeId) Error!void {
        if (c.kind(ty) == .int) {
            try c.emit("mov dword ptr [rdi], eax", .{});
        } else {
            try c.emit("mov [rdi], rax", .{});
        }
    }

    // -------------------------------------------- functions, statements

    fn function(c: *Compiler, out: *Writer) Error!void {
        try c.expect("int");
        c.name = try c.ident();
        c.local_count = 0;
        c.frame = 0;
        c.depth = 0;
        var body_buf: [16 * 1024]u8 = undefined;
        var body: Writer = .fixed(&body_buf);
        c.out = &body;

        try c.expect("(");
        var n: usize = 0;
        while (!c.eat(")")) {
            if (n > 0) try c.expect(",");
            if (n == arg_regs.len) return c.fail("more than six arguments");
            const ty = try c.baseType();
            const l = try c.declare(try c.ident(), ty);
            // An int argument is in the low 32 bits of its register.
            if (ty == int) {
                try c.emit("mov dword ptr [rbp-{d}], {s}", .{ l.offset, arg_regs32[n] });
            } else {
                try c.emit("mov [rbp-{d}], {s}", .{ l.offset, arg_regs[n] });
            }
            n += 1;
        }
        try c.expect("{");
        while (!c.eat("}")) try c.statement();

        try out.print("  .globl {s}\n{s}:\n", .{ c.name, c.name });
        try out.writeAll("  push rbp\n  mov rbp, rsp\n");
        try out.print("  sub rsp, {d}\n", .{std.mem.alignForward(u32, c.frame, 16)});
        try out.writeAll(body.buffered());
        try out.print(".L.return.{s}:\n  mov rsp, rbp\n  pop rbp\n  ret\n", .{c.name});
    }

    fn statement(c: *Compiler) Error!void {
        if (c.eat("{")) {
            while (!c.eat("}")) try c.statement();
        } else if (c.toks[c.pos].tag == .keyword and std.mem.eql(u8, c.toks[c.pos].text, "int")) {
            try c.declaration();
        } else if (c.eat("return")) {
            const at = c.pos;
            if (try c.rvalue(try c.expr()) != int) return c.failAt(at, "a function here returns an int");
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

    /// int x; int *p = &x; int a[10];
    fn declaration(c: *Compiler) Error!void {
        var ty = try c.baseType();
        const name = try c.ident();
        if (c.eat("[")) {
            const len = c.toks[c.pos];
            if (len.tag != .num or len.value <= 0) return c.fail("an array needs a size above 0");
            c.pos += 1;
            try c.expect("]");
            ty = try c.typeOf(.{ .kind = .array, .elem = ty, .len = @intCast(len.value) });
        }
        const l = try c.declare(name, ty);
        if (c.eat("=")) {
            try c.emit("lea rax, [rbp-{d}]", .{l.offset});
            try c.assignTo(.{ .ty = ty, .place = .address }, c.pos - 1);
        }
        try c.expect(";");
    }

    fn newLabel(c: *Compiler) u32 {
        c.label_count += 1;
        return c.label_count;
    }

    fn condition(c: *Compiler) Error!void {
        try c.expect("(");
        _ = try c.rvalue(try c.expr());
        try c.expect(")");
        try c.emit("cmp rax, 0", .{});
    }

    fn forLoop(c: *Compiler) Error!void {
        const n = c.newLabel();
        try c.expect("(");
        if (!c.eat(";")) {
            _ = try c.expr();
            try c.expect(";");
        }
        try c.out.print(".L.begin.{d}:\n", .{n});
        if (!c.eat(";")) {
            _ = try c.rvalue(try c.expr());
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

    // ------------------------------------------------------ expressions

    fn expr(c: *Compiler) Error!Value {
        return c.assign();
    }

    fn assign(c: *Compiler) Error!Value {
        const left = try c.equality();
        if (c.toks[c.pos].tag != .punct or !std.mem.eql(u8, c.toks[c.pos].text, "=")) return left;
        const at = c.pos;
        c.pos += 1;
        try c.assignTo(left, at);
        return .{ .ty = left.ty };
    }

    /// rax holds the address of `left`. Compute the right side, check that
    /// both sides have one type, and store with the size of that type.
    fn assignTo(c: *Compiler, left: Value, at: usize) Error!void {
        if (left.place != .address) return c.failAt(at, "the left side of = is not a variable");
        if (c.kind(left.ty) == .array) return c.failAt(at, "an array cannot be the left side of =");
        try c.push();
        const right = try c.rvalue(try c.assign());
        if (right != left.ty) return c.failAt(at, "the two sides of = have different types");
        try c.pop("rdi");
        try c.store(left.ty);
    }

    fn equality(c: *Compiler) Error!Value {
        var left = try c.relational();
        while (true) {
            const set = if (c.eat("==")) "sete" else if (c.eat("!=")) "setne" else return left;
            _ = try c.pushLeft(left);
            _ = try c.rvalue(try c.relational());
            try c.compare(set);
            left = .{ .ty = int };
        }
    }

    fn relational(c: *Compiler) Error!Value {
        var left = try c.add();
        while (true) {
            const set = if (c.eat("<")) "setl" else if (c.eat("<=")) "setle" else if (c.eat(">")) "setg" else if (c.eat(">=")) "setge" else return left;
            _ = try c.pushLeft(left);
            _ = try c.rvalue(try c.add());
            try c.compare(set);
            left = .{ .ty = int };
        }
    }

    fn add(c: *Compiler) Error!Value {
        var left = try c.mul();
        while (true) {
            const at = c.pos;
            const is_plus = c.eat("+");
            if (!is_plus and !c.eat("-")) return left;
            const lt = try c.pushLeft(left);
            const rt = try c.rvalue(try c.mul());
            try c.popLeft();
            left = if (is_plus) try c.plus(lt, rt, at) else try c.minus(lt, rt, at);
        }
    }

    /// rax holds the left side and rdi the right side. A pointer plus n
    /// moves n elements, so n is first multiplied by the element size.
    fn plus(c: *Compiler, lt: TypeId, rt: TypeId, at: usize) Error!Value {
        const lk = c.kind(lt);
        const rk = c.kind(rt);
        if (lk == .int and rk == .int) {
            try c.emit("add rax, rdi", .{});
            return .{ .ty = int };
        }
        if (lk == .ptr and rk == .int) {
            try c.emit("imul rdi, {d}", .{c.sizeOf(c.types[lt].elem)});
            try c.emit("add rax, rdi", .{});
            return .{ .ty = lt };
        }
        if (lk == .int and rk == .ptr) {
            try c.emit("imul rax, {d}", .{c.sizeOf(c.types[rt].elem)});
            try c.emit("add rax, rdi", .{});
            return .{ .ty = rt };
        }
        return c.failAt(at, "two pointers cannot be added");
    }

    /// A pointer minus a pointer is a count of elements, not of bytes.
    fn minus(c: *Compiler, lt: TypeId, rt: TypeId, at: usize) Error!Value {
        const lk = c.kind(lt);
        const rk = c.kind(rt);
        if (lk == .int and rk == .int) {
            try c.emit("sub rax, rdi", .{});
            return .{ .ty = int };
        }
        if (lk == .ptr and rk == .int) {
            try c.emit("imul rdi, {d}", .{c.sizeOf(c.types[lt].elem)});
            try c.emit("sub rax, rdi", .{});
            return .{ .ty = lt };
        }
        if (lk == .ptr and lt == rt) {
            try c.emit("sub rax, rdi", .{});
            try c.emit("mov rdi, {d}", .{c.sizeOf(c.types[lt].elem)});
            try c.emit("cqo", .{});
            try c.emit("idiv rdi", .{});
            return .{ .ty = int };
        }
        return c.failAt(at, "these two types cannot be subtracted");
    }

    fn mul(c: *Compiler) Error!Value {
        var left = try c.unary();
        while (true) {
            const at = c.pos;
            const times = c.eat("*");
            if (!times and !c.eat("/")) return left;
            const lt = try c.pushLeft(left);
            const rt = try c.rvalue(try c.unary());
            if (lt != int or rt != int) return c.failAt(at, "* and / need two ints");
            try c.popLeft();
            if (times) {
                try c.emit("imul rax, rdi", .{});
            } else {
                try c.emit("cqo", .{});
                try c.emit("idiv rdi", .{});
            }
            left = .{ .ty = int };
        }
    }

    fn unary(c: *Compiler) Error!Value {
        const at = c.pos;
        if (c.eat("-")) {
            if (try c.rvalue(try c.unary()) != int) return c.failAt(at, "- needs an int");
            try c.emit("neg rax", .{});
            return .{ .ty = int };
        }
        if (c.eat("&")) {
            // rax already holds the address. Only its type changes.
            const v = try c.unary();
            if (v.place != .address) return c.failAt(at, "& needs a variable");
            return .{ .ty = try c.pointerTo(v.ty) };
        }
        if (c.eat("*")) {
            // The value of the pointer is the address of the result.
            const t = try c.rvalue(try c.unary());
            if (c.kind(t) != .ptr) return c.failAt(at, "* needs a pointer, and this is an int");
            return .{ .ty = c.types[t].elem, .place = .address };
        }
        if (c.eat("sizeof")) {
            // Find the type, and throw away the code. sizeof runs nothing.
            var scratch_buf: [4096]u8 = undefined;
            var scratch: Writer = .fixed(&scratch_buf);
            const real = c.out;
            c.out = &scratch;
            const v = try c.unary();
            c.out = real;
            try c.emit("mov rax, {d}", .{c.sizeOf(v.ty)});
            return .{ .ty = int };
        }
        return c.postfix();
    }

    /// a[i] is *(a + i).
    fn postfix(c: *Compiler) Error!Value {
        var v = try c.primary();
        while (true) {
            const at = c.pos;
            if (!c.eat("[")) return v;
            const lt = try c.pushLeft(v);
            const rt = try c.rvalue(try c.expr());
            try c.expect("]");
            try c.popLeft();
            const sum = try c.plus(lt, rt, at);
            if (c.kind(sum.ty) != .ptr) return c.failAt(at, "[ ] needs an array or a pointer");
            v = .{ .ty = c.types[sum.ty].elem, .place = .address };
        }
    }

    fn primary(c: *Compiler) Error!Value {
        const t = c.toks[c.pos];
        if (c.eat("(")) {
            const v = try c.expr();
            try c.expect(")");
            return v;
        }
        if (t.tag == .num) {
            c.pos += 1;
            try c.emit("mov rax, {d}", .{t.value});
            return .{ .ty = int };
        }
        if (t.tag == .ident) {
            c.pos += 1;
            if (c.eat("(")) return c.call(t.text);
            for (c.locals[0..c.local_count]) |l| {
                if (!std.mem.eql(u8, l.name, t.text)) continue;
                try c.emit("lea rax, [rbp-{d}]", .{l.offset});
                return .{ .ty = l.ty, .place = .address };
            }
            return c.failAt(c.pos - 1, "this variable does not exist");
        }
        return c.fail("an expression must start here");
    }

    fn call(c: *Compiler, name: []const u8) Error!Value {
        var n: usize = 0;
        while (!c.eat(")")) {
            if (n > 0) try c.expect(",");
            if (n == arg_regs.len) return c.fail("more than six arguments");
            _ = try c.rvalue(try c.assign());
            try c.push();
            n += 1;
        }
        var i = n;
        while (i > 0) {
            i -= 1;
            try c.pop(arg_regs[i]);
        }
        if (c.depth % 2 == 1) try c.emit("sub rsp, 8", .{});
        try c.emit("call {s}", .{name});
        if (c.depth % 2 == 1) try c.emit("add rsp, 8", .{});
        // The function returns an int in eax. The ABI leaves the upper 32
        // bits of rax undefined, so fill them from the sign bit of eax.
        try c.emit("movsxd rax, eax", .{});
        return .{ .ty = int };
    }

    fn pushLeft(c: *Compiler, left: Value) Error!TypeId {
        const t = try c.rvalue(left);
        try c.push();
        return t;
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

pub fn compile(src: []const u8, out: *Writer, diag: *Diag) anyerror!void {
    var toks_buf: [1024]Token = undefined;
    const toks = try base.tokenize(src, &toks_buf);
    var c: Compiler = .{ .toks = toks, .out = out, .diag = diag };
    c.types[int] = .{ .kind = .int };
    try out.writeAll("  .intel_syntax noprefix\n");
    while (c.toks[c.pos].tag != .eof) try c.function(out);
}

pub fn main(init: std.process.Init) !void {
    var buf: [16 * 1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &stdout.interface;
    defer out.flush() catch {};

    try out.writeAll("1. a pointer to a local variable\n");
    try base.runC(out, "int main() { int x = 3; int *p = &x; *p = 10; return x; }", true, compile);

    try out.writeAll("2. sizeof, for each type\n");
    const decls = "int main() { int x; int *p; int a[10]; p = a; return ";
    for ([_][]const u8{ "sizeof x", "sizeof p", "sizeof a", "sizeof a[0]", "sizeof &a", "sizeof (p + 1)" }) |e| {
        var src_buf: [256]u8 = undefined;
        const src = try std.mem.print(&src_buf, "{s}{s}; }}", .{ decls, e });
        var diag: Diag = .{};
        try out.print("  {s:<16} = {d}\n", .{ e, try base.exec(src, &diag, compile) });
    }
    try out.writeAll("\n");

    try out.writeAll("3. p + 7 moves 7 ints, 28 bytes\n");
    try base.runC(out, "int main() { int a[10]; int *p = a + 7; return p - a; }", true, compile);

    try out.writeAll("4. an array, passed as a pointer\n");
    try base.runC(out,
        \\int sum(int *a, int n) {
        \\  int s = 0; int i;
        \\  for (i = 0; i < n; i = i + 1) s = s + a[i];
        \\  return s;
        \\}
        \\int main() {
        \\  int a[5]; int i;
        \\  for (i = 0; i < 5; i = i + 1) a[i] = i * i;
        \\  return sum(a, 5);
        \\}
    , false, compile);

    try out.writeAll("5. an int is 4 bytes now\n");
    try base.runC(out, "int main() { int a = 2147483647; a = a + 1; return a < 0; }", false, compile);

    try out.writeAll("6. type errors\n");
    try base.runC(out, "int main() { int x = 3; return *x; }", false, compile);
    try base.runC(out, "int main() { int x = 3; int *p = x; return 0; }", false, compile);
    try base.runC(out, "int main() { int a[2]; int b[2]; a = b; return 0; }", false, compile);
}
