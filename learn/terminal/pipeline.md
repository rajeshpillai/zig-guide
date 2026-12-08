# Parse a Pipeline

> Change one line into commands, pipes and redirections, and report the lines that make no sense. No process starts yet.

The [tokenizer](https://www.ziglang.in/learn/terminal/tokenize/) split a line at its spaces. That is
enough for `ls -la /tmp`. It is not enough for this line:

```
sort < words.txt | uniq > unique.txt
```

This line has two programs, one pipe and two files. Before the shell starts
anything, it must know which words are arguments, which words are file names,
and where each program's input and output go. That is the parser's job.

The parser does not start a process. Its output is plain data: a list of
commands, and for each command its arguments and its two streams. That makes it
easy to test. It also means that this chapter runs on the page, and the [next
chapter](https://www.ziglang.in/learn/terminal/shell/), which starts the processes, does not.

## The program

```zig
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
```

*Runnable: compiled to WebAssembly and executed by CI against Zig master. (`18-terminal.pipeline`)*

## What just happened

**The parser works in two passes.** First, `lex` changes the characters into
tokens: a word, or one of the five operators `|`, `<`, `>`, `>>` and `&`. Then
`parse` walks the tokens and builds the commands. Each pass is simple because
the other pass does the rest of the work. The [Tiny
Language](https://www.ziglang.in/learn/tiny-lang/lexer/) section uses the same split.

**`ls|wc -l` is two commands.** An operator needs no spaces round it. So the
lexer cannot split only at spaces, as the tokenizer did. It stops a word at a
space *or* at an operator character.

**Quotes join text into one word.** `'a | b'` is one argument, with spaces and a
`|` in it. Inside quotes, a `|` is only a character. The quote marks are not
part of the word.

So the word is no longer a slice of the line, and the lexer must copy it. The
tokenizer copied nothing. This is the cost of quotes.

`''` is an empty argument. It is different from no argument: the program sees
`argc` one larger. Spaces alone never make an empty argument. Only quotes can.

Real shells do more inside double quotes. `"$HOME"` becomes a path, and `\"` is
a quote character. This parser treats single and double quotes the same, and has
no variables.

**A redirection belongs to one command, not to the line.** In `sort < words.txt
| uniq > unique.txt`, the `<` belongs to `sort` and the `>` belongs to `uniq`.
The parser keeps the file name in the command that it follows. It does not put
the name in the argument list. `sort` never sees `<` or `words.txt` in its
arguments. The shell opens the file, and `sort` reads it as its standard input.

**`>>` is a separate operator.** The lexer checks the next character after a
`>`. One `>` empties the file first. `>>` adds to the end. The difference is one
flag when the shell opens the file.

**`echo hi > a.txt | cat` parsed without an error.** The output of `echo` has
two places to go: the file and the pipe. The file wins, because the shell
applies the redirection after it connects the pipe. So `cat` gets an empty
input. Bash does the same. The next chapter runs this line.

**Five lines gave errors.** Each error names what is wrong:

- `ls |` and `| sort` have a pipe with no command on one side.
- `ls >` has no file name after the operator.
- `echo 'hi` never closes its quote.
- `sleep 5 & echo done` has `&` in the middle.

Bash accepts the last line: `&` also separates two commands. This parser accepts
one pipeline on each line, so `&` must be the last token. An empty line is not
an error. The parser returns no commands, and a shell prints a new prompt.

## Check yourself

`parse` checks `argv.items.len == 0` when it sees a `|`. What would go wrong
without that check, for the line `| sort`?

The parser would add a command with an empty argument list, and then `sort`. The
next chapter starts each command with `argv[0]` as the program name. For an
empty list, `argv[0]` is past the end of the slice. In a safe build, that is a
panic at run time. In a release build, it is a read of memory that the program
does not own. The parser stops the problem at the place where the line is wrong,
and gives an error that names it.

## If you know C

A C shell usually lexes with `strtok`-style code that writes `\0` into the line
to end each word. That saves the copy, but it cannot remove a quote mark from
the middle of a word, because `strtok` can only cut, not move. So C shells that
support quotes copy too, often into one buffer that grows with `realloc`.

The command struct in C is the same as `Command` here: a `char **argv` that ends
in `NULL`, and two file names that can be `NULL`. The `NULL` at the end of
`argv` is what `execvp` needs. In Zig, the slice carries its own length, and
`std.process.spawn` adds the `NULL` for you.

[Implement From Scratch](https://website-seven-murex-43.vercel.app/shell-c)
builds a whole shell in C: parsing, redirection, pipelines, signals and process
groups.

Next: [run the pipeline](https://www.ziglang.in/learn/terminal/shell/).
