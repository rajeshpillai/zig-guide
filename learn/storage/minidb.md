# A Query Engine

> The parser asks what. The planner asks how, and the planner does the real work of a database.

Until now, each part of this section got exact orders. Add this record. Find
this key. Replay this log.

A query is different. `SELECT name FROM people WHERE id = 3` says **what** you
want. It says nothing about how to get it. Some part of the engine must decide
whether to look at one row or at every row. That choice is not in the query.

So a query engine has two halves:

- A parser, which turns text into a structure.
- A **planner**, which turns that structure into a plan of work.

## The program

```zig
const std = @import("std");

const Row = struct { id: []const u8, name: []const u8, role: []const u8 };

const people = [_]Row{
    .{ .id = "1", .name = "alice", .role = "engineer" },
    .{ .id = "2", .name = "bob", .role = "designer" },
    .{ .id = "3", .name = "carol", .role = "engineer" },
    .{ .id = "4", .name = "dave", .role = "manager" },
    .{ .id = "5", .name = "erin", .role = "designer" },
    .{ .id = "6", .name = "frank", .role = "engineer" },
    .{ .id = "7", .name = "grace", .role = "manager" },
    .{ .id = "8", .name = "heidi", .role = "designer" },
};

/// `SELECT <column> FROM <table> WHERE <column> = <value>`. The shape never
/// changes, so the parser checks for each expected token in order. A full
/// expression grammar needs precedence climbing.
const Query = struct {
    select: []const u8,
    table: []const u8,
    where_column: []const u8,
    where_value: []const u8,
};

const ParseError = error{ Unexpected, Incomplete };

fn parse(sql: []const u8) ParseError!Query {
    var words = std.mem.tokenizeAny(u8, sql, " \t");

    const expect = struct {
        fn word(it: *std.mem.TokenIterator(u8, .any), want: []const u8) ParseError![]const u8 {
            const got = it.next() orelse return error.Incomplete;
            if (want.len > 0 and !std.ascii.eqlIgnoreCase(got, want)) return error.Unexpected;
            return got;
        }
    };

    _ = try expect.word(&words, "select");
    const select = try expect.word(&words, "");
    _ = try expect.word(&words, "from");
    const table = try expect.word(&words, "");
    _ = try expect.word(&words, "where");
    const column = try expect.word(&words, "");
    _ = try expect.word(&words, "=");
    const value = try expect.word(&words, "");
    if (words.next() != null) return error.Unexpected;

    return .{ .select = select, .table = table, .where_column = column, .where_value = value };
}

fn columnOf(row: Row, name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "id")) return row.id;
    if (std.mem.eql(u8, name, "name")) return row.name;
    if (std.mem.eql(u8, name, "role")) return row.role;
    return null;
}

const Plan = enum { index_lookup, table_scan };

/// Query planning in a small form. Does a structure already know the answer
/// to the filter, or must the engine look at every row? A real planner asks the
/// same question with statistics. An index that matches most rows is slower
/// than the scan that it replaces.
fn plan(query: Query, indexed_column: ?[]const u8) Plan {
    const indexed = indexed_column orelse return .table_scan;
    if (std.mem.eql(u8, query.where_column, indexed)) return .index_lookup;
    return .table_scan;
}

const Result = struct { examined: usize, matched: usize };

fn execute(query: Query, indexed_column: ?[]const u8, out: *std.Io.Writer) !Result {
    const chosen = plan(query, indexed_column);
    try out.print("  plan: {s}\n", .{switch (chosen) {
        .index_lookup => "index lookup",
        .table_scan => "table scan",
    }});

    var examined: usize = 0;
    var matched: usize = 0;
    try out.writeAll("  rows: ");

    switch (chosen) {
        // `id` is the row number, so it is the index here. The lookup touches
        // only one row, however it finds that row.
        .index_lookup => {
            const n = std.fmt.parseInt(usize, query.where_value, 10) catch 0;
            if (n >= 1 and n <= people.len) {
                examined = 1;
                const row = people[n - 1];
                if (columnOf(row, query.select)) |value| {
                    matched = 1;
                    try out.print("{s}", .{value});
                }
            }
        },
        .table_scan => {
            for (people) |row| {
                examined += 1;
                const cell = columnOf(row, query.where_column) orelse continue;
                if (!std.mem.eql(u8, cell, query.where_value)) continue;
                if (columnOf(row, query.select)) |value| {
                    if (matched > 0) try out.writeAll(", ");
                    try out.print("{s}", .{value});
                    matched += 1;
                }
            }
        },
    }

    if (matched == 0) try out.writeAll("(none)");
    try out.print("\n  examined {d} of {d}\n\n", .{ examined, people.len });
    return .{ .examined = examined, .matched = matched };
}

pub fn main(init: std.process.Init) !void {
    var buf: [2048]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &stdout_writer.interface;

    const queries = [_][]const u8{
        "SELECT name FROM people WHERE id = 3",
        "SELECT name FROM people WHERE role = engineer",
        "SELECT role FROM people WHERE name = grace",
    };

    try out.writeAll("with an index on id\n\n");
    for (queries) |sql| {
        try out.print("{s}\n", .{sql});
        _ = try execute(try parse(sql), "id", out);
    }

    // The same first query with no index. The answer is the same, and the
    // program does eight times the work.
    try out.writeAll("with no index at all\n\n");
    try out.print("{s}\n", .{queries[0]});
    _ = try execute(try parse(queries[0]), null, out);

    try out.writeAll("rejected\n");
    for ([_][]const u8{
        "SELECT name FROM people",
        "SELECT name FROM people WHERE id 3",
        "DELETE FROM people WHERE id = 3",
        "SELECT name FROM people WHERE id = 3 AND role = x",
    }) |sql| {
        if (parse(sql)) |_| {
            try out.print("  {s} -> accepted, which is wrong\n", .{sql});
        } else |err| {
            try out.print("  {s: <46} {t}\n", .{ sql, err });
        }
    }

    try out.flush();
}
```

*Runnable: compiled to WebAssembly and executed by CI against Zig master. (`20-storage.minidb`)*

## What the program did

**The same query ran in two ways and gave the same answer.** With an index,
`WHERE id = 3` looked at 1 row. Without an index, it looked at 8 rows. The SQL
and the result were the same, but the second run did eight times the work. The
query did not change, because the query never said how.

Declarative languages work this way. That brings a problem too: you cannot see
the cost when you read the code. That is why every database has an EXPLAIN
command. This program prints two lines: the plan, and the number of rows it
looked at. When a query is slow, those two lines are where you spend your time.

**`WHERE role = engineer` read every row, because `role` has no index.** The
planner here is one question: is the filtered column the indexed column? A real
planner asks that question and then a second one. The section below shows the
second question.

**The parser is a fixed list of steps, not a precedence climb.** The grammar
never changes. So the parse is: expect `SELECT`, take a word, expect `FROM`,
take a word. Compare it with the [recursive descent
parser](https://www.ziglang.in/learn/tiny-lang/parser/) in the language section.

That parser needed one function for each level of precedence, because arithmetic
nests. A SQL `WHERE` clause also nests once it has `AND`, `OR` and parentheses.
At that point, this parser must become that parser.

**The parser refused four bad queries, and one of them was a `DELETE`.** The
parser has no special rule against a delete. It expected the word `SELECT` and
got another word. For a grammar this small, that is a fair way to refuse a
query. That is what "SQL subset" means.

## The question that this planner does not ask

Suppose `role` has an index. Should `WHERE role = engineer` use it?

Probably not. Three of the eight rows match. So the index needs one read of the
index and three jumps into the table. A scan is one straight pass that reads the
rows in order. Disks and caches much prefer the straight pass.

Real planners decide this with **statistics**:

- About how many rows match this value?
- How big is the table?
- How much does a random read cost, compared with a read in order?

That is why EXPLAIN output has numbers in it, and why databases have a command
to update their statistics. It is also why a query that was fast last month can
be slow today. The data changed, and nobody changed the query.

An index is only faster when the filter *picks out few rows*. Without
statistics, a planner cannot know whether a filter does that.

## Check yourself

The planner picks the index for `WHERE id = 3`, because `id` has an index. What
must the planner know to handle `WHERE id = 3 AND role = engineer`?

Either condition can drive the plan. The other condition then becomes a check on
the rows that the first one finds. So the planner must pick one of two plans:

- Use the `id` index, and check `role` on the one row that it finds.
- Read every row, and check both conditions.

The planner should pick the first plan, because `id` picks out fewer rows.

With two indexes, the choice is harder. With a join, the choice becomes the main
problem of query optimisation. The number of possible plans grows very fast with
the number of tables: for ten tables, there are millions of join orders. So
planners search, and do not list every plan. Because of the search, the same
query can get a different plan on a different day.

Next: [a B+tree](https://www.ziglang.in/learn/storage/btree/), the structure behind the index that the
planner picks.
