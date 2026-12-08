//! title: Parse a Pipeline
//! Turn one line into commands, pipes and redirections. No process starts yet.

const std = @import("std");

const Allocator = std.mem.Allocator;

/// One program to start: its arguments, and where its input and output go.
/// A null path means "the pipe, or the terminal".
pub const Command = struct {
    argv: []const []const u8,
    stdin: ?[]const u8 = null,
    stdout: ?[]const u8 = null,
    /// `>>` and not `>`: add to the end of the file and do not empty it.
    append: bool = false,
};

/// Every command on the line. The output of each command goes to the input
/// of the next one.
pub const Pipeline = struct {
    commands: []const Command,
    /// The line ends in `&`: the shell does not wait for it.
    background: bool,
};

pub const ParseError = error{
    /// `| sort`, `ls |`, `ls | | sort`, or a line with only a redirection.
    MissingCommand,
    /// `ls >` with no file name after the operator.
    MissingFileName,
    /// `echo 'hi` with no second quote.
    UnclosedQuote,
    /// `&` in the middle of the line.
    AmpersandNotLast,
} || Allocator.Error;

const Token = union(enum) {
    word: []const u8,
    pipe,
    less,
    greater,
    greater2,
    amp,
};

/// Split a line into words and operators. An operator needs no spaces round
/// it: `ls|wc` is three tokens. Quotes join text into one word, and the
/// quote characters are not part of the word. So a word is not always a
/// slice of the line, and the lexer copies each word.
fn lex(arena: Allocator, line: []const u8) ParseError![]Token {
    var tokens: std.ArrayList(Token) = .empty;
    var i: usize = 0;
    while (i < line.len) {
        const c = line[i];
        switch (c) {
            ' ', '\t' => {
                i += 1;
                continue;
            },
            '|' => try tokens.append(arena, .pipe),
            '<' => try tokens.append(arena, .less),
            '&' => try tokens.append(arena, .amp),
            '>' => if (i + 1 < line.len and line[i + 1] == '>') {
                try tokens.append(arena, .greater2);
                i += 1;
            } else {
                try tokens.append(arena, .greater);
            },
            else => {
                var word: std.ArrayList(u8) = .empty;
                while (i < line.len) {
                    const d = line[i];
                    if (d == ' ' or d == '\t' or std.mem.findScalar(u8, "|<>&", d) != null) break;
                    if (d == '\'' or d == '"') {
                        // Everything up to the same quote character is text.
                        // A `|` in quotes is a character, not a pipe.
                        const end = std.mem.findScalarPos(u8, line, i + 1, d) orelse
                            return error.UnclosedQuote;
                        try word.appendSlice(arena, line[i + 1 .. end]);
                        i = end + 1;
                    } else {
                        try word.append(arena, d);
                        i += 1;
                    }
                }
                try tokens.append(arena, .{ .word = word.items });
                continue;
            },
        }
        i += 1;
    }
    return tokens.items;
}

/// Parse one line. An empty line gives a pipeline with no commands.
pub fn parse(arena: Allocator, line: []const u8) ParseError!Pipeline {
    const tokens = try lex(arena, line);

    var commands: std.ArrayList(Command) = .empty;
    var argv: std.ArrayList([]const u8) = .empty;
    var current: Command = .{ .argv = &.{} };
    var background = false;

    var i: usize = 0;
    while (i < tokens.len) : (i += 1) {
        switch (tokens[i]) {
            .word => |w| try argv.append(arena, w),
            .less, .greater, .greater2 => {
                const op = tokens[i];
                // The next token must be a word: the name of the file.
                i += 1;
                if (i == tokens.len or tokens[i] != .word) return error.MissingFileName;
                const path = tokens[i].word;
                if (op == .less) {
                    current.stdin = path;
                } else {
                    current.stdout = path;
                    current.append = op == .greater2;
                }
            },
            .pipe => {
                if (argv.items.len == 0) return error.MissingCommand;
                current.argv = argv.items;
                try commands.append(arena, current);
                argv = .empty;
                current = .{ .argv = &.{} };
            },
            .amp => {
                if (i + 1 != tokens.len) return error.AmpersandNotLast;
                background = true;
            },
        }
    }

    if (argv.items.len == 0) {
        // A line with nothing on it is not an error. A shell prints a new
        // prompt. But `ls |` or `> out.txt` with no command is.
        if (commands.items.len == 0 and current.stdin == null and current.stdout == null and !background)
            return .{ .commands = &.{}, .background = false };
        return error.MissingCommand;
    }
    current.argv = argv.items;
    try commands.append(arena, current);
    return .{ .commands = commands.items, .background = background };
}

fn show(out: *std.Io.Writer, p: Pipeline) !void {
    for (p.commands, 0..) |c, n| {
        try out.print("  {d}:", .{n});
        for (c.argv) |a| try out.print(" [{s}]", .{a});
        if (c.stdin) |path| try out.print("  stdin < {s}", .{path});
        if (c.stdout) |path| try out.print("  stdout {s} {s}", .{ if (c.append) ">>" else ">", path });
        try out.writeByte('\n');
    }
    if (p.background) try out.writeAll("  in the background\n");
}

pub fn main(init: std.process.Init) !void {
    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &stdout.interface;
    defer out.flush() catch {};

    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();

    const lines = [_][]const u8{
        "ls -l",
        "sort < words.txt | uniq > unique.txt",
        "grep -c zig notes.txt >> counts.txt",
        "ls|wc -l",
        "echo 'a | b' \"x  y\" ''",
        "make test > log.txt &",
        "echo hi > a.txt | cat",
        "",
        "ls |",
        "| sort",
        "ls >",
        "echo 'hi",
        "sleep 5 & echo done",
    };

    for (lines) |line| {
        _ = arena_state.reset(.retain_capacity);
        try out.writeAll("$");
        if (line.len > 0) try out.print(" {s}", .{line});
        try out.writeByte('\n');
        const p = parse(arena_state.allocator(), line) catch |err| {
            try out.print("  error: {t}\n", .{err});
            continue;
        };
        if (p.commands.len == 0) try out.writeAll("  (nothing to run)\n");
        try show(out, p);
    }
}
