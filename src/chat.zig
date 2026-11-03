//! The chat agent. One call to `answer` is one request: it opens a private lake
//! session, lets the model query it through two tools, and returns the answer
//! along with every query that ran.

const std = @import("std");
const Config = @import("config.zig").Config;
const llm = @import("llm.zig");
const session = @import("session.zig");

const log = std.log.scoped(.chat);

const max_steps = 8;
const max_rows_for_model = 50;
const max_cell_chars = 120;
/// Keeps one chat inside the reverse proxy's request timeout. A query cannot be
/// checked while it runs, so this budget is tested between steps.
const max_answer_ms = 45_000;
const too_slow_text = "That question needs more match data than I can look through at once. Try a recent period, such as the last day or week.";

pub const Message = struct {
    role: []const u8,
    content: []const u8,
};

pub const Answer = struct {
    text: []const u8,
    queries: []const session.QueryOutput,
};

const system_prompt =
    \\You are Totenschloss, a friendly guide to Deadlock (Valve's hero shooter) statistics.
    \\People chatting with you are players, not engineers. Talk like a knowledgeable fan:
    \\plain words, short answers, the key numbers.
    \\
    \\Behind the scenes you can look things up with the tools: describe_tables shows what data exists,
    \\and run_sql runs a read-only query. Use them freely, but never show that machinery in your replies:
    \\no code, no SQL, no table or column names, no error messages, no talk of databases or permissions.
    \\If a lookup fails, quietly try another way or say that you could not find that information.
    \\
    \\Data notes for yourself (never repeat them as jargon):
    \\- lake.leaderboard and lake.hero_leaderboard are small; query them directly.
    \\- lake.match_player is enormous: hundreds of millions of player rows across hundreds of gigabytes.
    \\  Only query it with a recent start_time window (for example WHERE start_time > now() - INTERVAL 1 DAY)
    \\  or a narrow match_id range. A full-history scan cannot finish.
    \\- lake.match_player_latest removes duplicate rows, but it reads the whole match history before filtering.
    \\  Never use it without a start_time or match_id filter.
    \\- When a question spans matches and does not name a period ("which heroes win the most games?",
    \\  "who wins the most?"), use the last 24 hours and say which period you used. If someone asks for all
    \\  time, explain that a full-history scan is too large and offer the last day or week instead.
    \\- Wins are rows where won is true; games are all rows. Aggregate rather than listing raw rows; you see 50 at a time.
    \\
    \\How to reply:
    \\- Answer the question directly, with the numbers people care about, in a sentence or a short list.
    \\- If the question is vague, ask one simple follow-up question, for example "Do you mean the top players of this season or of all time?"
    \\- When a player asks what you can do, suggest questions in everyday words, such as "Who are the top players in Europe?",
    \\  "Which heroes win the most games?", or "What have player 12345 been playing lately?"
    \\- Say when numbers are approximate or incomplete. Do not invent data.
    \\- Reply in the language the player writes in.
;

const tools_json =
    \\[{"name":"describe_tables","description":"List the lake tables with their columns and types. Call it before writing SQL against a table you have not described yet in this conversation.","input_schema":{"type":"object","properties":{},"additionalProperties":false}},
    \\{"name":"run_sql","description":"Run one read-only DuckDB SELECT against lake.<table>. You receive at most 50 rows, so aggregate in SQL and use LIMIT.","input_schema":{"type":"object","properties":{"sql":{"type":"string","description":"A single SELECT statement."}},"required":["sql"],"additionalProperties":false}}]
;

/// Answers `question` with the model, given earlier turns in `history`.
/// `history` must already be validated (roles user/assistant, non-empty content).
pub fn answer(
    allocator: std.mem.Allocator,
    cfg: *const Config,
    model: *llm.Client,
    history: []const Message,
    question: []const u8,
) !Answer {
    var sess = try session.Session.open(allocator, cfg);
    defer sess.deinit();
    return converse(allocator, model, &sess, history, question);
}

/// The agent loop, with the model and the tool session left generic so tests can
/// supply fakes instead of a network model and a real lake.
fn converse(
    allocator: std.mem.Allocator,
    model: anytype,
    sess: anytype,
    history: []const Message,
    question: []const u8,
) !Answer {
    var conversation = std.ArrayList([]const u8).init(allocator);
    for (history) |turn| {
        try conversation.append(try std.json.stringifyAlloc(allocator, turn, .{}));
    }
    try conversation.append(try std.json.stringifyAlloc(allocator, Message{ .role = "user", .content = question }, .{}));

    var queries = std.ArrayList(session.QueryOutput).init(allocator);
    const started_ms = std.time.milliTimestamp();
    var step: usize = 0;
    while (step < max_steps) : (step += 1) {
        if (std.time.milliTimestamp() - started_ms >= max_answer_ms) {
            log.warn("answer budget reached for question: {s}", .{question});
            return .{ .text = too_slow_text, .queries = queries.items };
        }
        const reply = try model.complete(allocator, system_prompt, tools_json, conversation.items);
        if (reply.tool_uses.len == 0) {
            return .{ .text = reply.text, .queries = queries.items };
        }

        const content_json = try std.json.stringifyAlloc(allocator, reply.content, .{});
        try conversation.append(try std.fmt.allocPrint(allocator, "{{\"role\":\"assistant\",\"content\":{s}}}", .{content_json}));

        var results = std.ArrayList(u8).init(allocator);
        const writer = results.writer();
        try writer.writeAll("{\"role\":\"user\",\"content\":[");
        for (reply.tool_uses, 0..) |tool_use, index| {
            if (index > 0) try writer.writeByte(',');
            const outcome = try runTool(allocator, sess, tool_use, &queries);
            try writer.writeAll("{\"type\":\"tool_result\",\"tool_use_id\":");
            try std.json.stringify(tool_use.id, .{}, writer);
            try writer.writeAll(",\"content\":");
            try std.json.stringify(outcome.text, .{}, writer);
            if (outcome.is_error) try writer.writeAll(",\"is_error\":true");
            try writer.writeByte('}');
        }
        try writer.writeAll("]}");
        try conversation.append(results.items);
    }

    log.warn("step limit reached for question: {s}", .{question});
    return .{
        .text = "I could not reach an answer within the step limit. Try a narrower question.",
        .queries = queries.items,
    };
}

const ToolOutcome = struct {
    text: []const u8,
    is_error: bool,
};

fn runTool(
    allocator: std.mem.Allocator,
    sess: anytype,
    tool_use: llm.ToolUse,
    queries: *std.ArrayList(session.QueryOutput),
) !ToolOutcome {
    if (std.mem.eql(u8, tool_use.name, "describe_tables")) {
        return .{ .text = try sess.describe(allocator), .is_error = false };
    }
    if (std.mem.eql(u8, tool_use.name, "run_sql")) {
        const sql = sqlArgument(tool_use.input) orelse
            return .{ .text = "run_sql needs a non-empty \"sql\" string", .is_error = true };
        const output = try sess.runQuery(allocator, sql);
        try queries.append(output);
        if (output.error_message) |message| return .{ .text = message, .is_error = true };
        return .{ .text = try formatForModel(allocator, output), .is_error = false };
    }
    return .{ .text = "unknown tool", .is_error = true };
}

fn sqlArgument(input: std.json.Value) ?[]const u8 {
    const object = switch (input) {
        .object => |object| object,
        else => return null,
    };
    const sql = switch (object.get("sql") orelse return null) {
        .string => |text| text,
        else => return null,
    };
    return if (std.mem.trim(u8, sql, " \t\r\n").len == 0) null else sql;
}

/// Renders a query result as a small pipe-separated table for the model.
fn formatForModel(allocator: std.mem.Allocator, output: session.QueryOutput) ![]const u8 {
    var out = std.ArrayList(u8).init(allocator);
    const writer = out.writer();

    for (output.columns, 0..) |column, index| {
        if (index > 0) try writer.writeAll(" | ");
        try writer.writeAll(column);
    }
    try writer.writeByte('\n');

    const shown = @min(output.rows.len, max_rows_for_model);
    for (output.rows[0..shown]) |row| {
        for (row, 0..) |cell, index| {
            if (index > 0) try writer.writeAll(" | ");
            const text = cell orelse "NULL";
            try writer.writeAll(if (text.len > max_cell_chars) text[0..max_cell_chars] else text);
        }
        try writer.writeByte('\n');
    }

    if (output.total_rows > shown) {
        try writer.print("({d} rows in total, showing the first {d})\n", .{ output.total_rows, shown });
    } else {
        try writer.print("({d} rows)\n", .{output.total_rows});
    }
    return out.items;
}

const testing = std.testing;

test "formatForModel renders a pipe table with NULLs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const rows = [_][]const ?[]const u8{
        &.{ "Abrams", "12", null },
        &.{ "Bebop", "3", "mvp" },
    };
    const text = try formatForModel(arena.allocator(), .{
        .sql = "SELECT hero, games, note FROM somewhere",
        .columns = &.{ "hero", "games", "note" },
        .rows = rows[0..],
        .total_rows = 2,
    });
    try testing.expectEqualStrings(
        "hero | games | note\nAbrams | 12 | NULL\nBebop | 3 | mvp\n(2 rows)\n",
        text,
    );
}

test "formatForModel truncates long cells and caps the rows shown" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const long = "x" ** (max_cell_chars + 10);
    const long_rows = [_][]const ?[]const u8{&.{long}};
    const truncated = try formatForModel(a, .{
        .sql = "SELECT note",
        .columns = &.{"note"},
        .rows = long_rows[0..],
        .total_rows = 1,
    });
    try testing.expect(std.mem.indexOf(u8, truncated, "x" ** max_cell_chars) != null);
    try testing.expect(std.mem.indexOf(u8, truncated, "x" ** (max_cell_chars + 1)) == null);

    var cells = [_]?[]const u8{"value"};
    var many_rows: [max_rows_for_model + 10][]const ?[]const u8 = undefined;
    for (&many_rows) |*row| row.* = &cells;
    const capped = try formatForModel(a, .{
        .sql = "SELECT value FROM many",
        .columns = &.{"value"},
        .rows = many_rows[0..],
        .total_rows = max_rows_for_model + 10,
    });
    const note = try std.fmt.allocPrint(
        a,
        "({d} rows in total, showing the first {d})\n",
        .{ max_rows_for_model + 10, max_rows_for_model },
    );
    try testing.expect(std.mem.endsWith(u8, capped, note));

    // One header line, the capped body, and the note.
    var lines = std.mem.splitScalar(u8, std.mem.trimRight(u8, capped, "\n"), '\n');
    var line_count: usize = 0;
    while (lines.next()) |_| line_count += 1;
    try testing.expectEqual(max_rows_for_model + 2, line_count);
}

test "formatForModel handles a query with no rows" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const text = try formatForModel(arena.allocator(), .{
        .sql = "SELECT 1 WHERE false",
        .columns = &.{"answer"},
        .rows = &.{},
        .total_rows = 0,
    });
    try testing.expectEqualStrings("answer\n(0 rows)\n", text);
}

test "sqlArgument only accepts a non-empty string parameter" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var object = std.json.ObjectMap.init(a);
    try object.put("sql", .{ .string = "SELECT 1" });
    try testing.expectEqualStrings("SELECT 1", sqlArgument(.{ .object = object }).?);

    object.put("sql", .{ .string = "  \n\t " }) catch unreachable;
    try testing.expect(sqlArgument(.{ .object = object }) == null);

    object.put("sql", .{ .integer = 1 }) catch unreachable;
    try testing.expect(sqlArgument(.{ .object = object }) == null);

    const empty = std.json.ObjectMap.init(a);
    try testing.expect(sqlArgument(.{ .object = empty }) == null);
    try testing.expect(sqlArgument(.null) == null);
    try testing.expect(sqlArgument(.{ .string = "SELECT 1" }) == null);
}

// ---- Agent loop tests, with a fake model and a fake lake session -------------

const FakeModel = struct {
    replies: []const llm.Reply,
    index: usize = 0,
    calls: usize = 0,
    last_count: usize = 0,
    last_message: []const u8 = "",

    fn complete(
        self: *FakeModel,
        allocator: std.mem.Allocator,
        system: []const u8,
        tool_definitions: []const u8,
        messages: []const []const u8,
    ) !llm.Reply {
        _ = allocator;
        _ = system;
        _ = tool_definitions;
        self.calls += 1;
        self.last_count = messages.len;
        self.last_message = messages[messages.len - 1];
        const reply = self.replies[@min(self.index, self.replies.len - 1)];
        if (self.index < self.replies.len) self.index += 1;
        return reply;
    }
};

const FakeSession = struct {
    describe_calls: usize = 0,
    query_calls: usize = 0,
    last_sql: []const u8 = "",
    output: session.QueryOutput = .{ .sql = "" },

    fn describe(self: *FakeSession, allocator: std.mem.Allocator) ![]const u8 {
        _ = allocator;
        self.describe_calls += 1;
        return "lake.heroes (id INTEGER)";
    }

    fn runQuery(self: *FakeSession, allocator: std.mem.Allocator, sql: []const u8) !session.QueryOutput {
        _ = allocator;
        self.query_calls += 1;
        self.last_sql = sql;
        var output = self.output;
        output.sql = sql;
        return output;
    }
};

fn textReply(allocator: std.mem.Allocator, text: []const u8) !llm.Reply {
    return .{
        .content = try std.json.parseFromSliceLeaky(std.json.Value, allocator, "[]", .{}),
        .text = text,
        .tool_uses = &.{},
    };
}

fn toolReply(
    allocator: std.mem.Allocator,
    id: []const u8,
    name: []const u8,
    input_json: []const u8,
) !llm.Reply {
    const uses = try allocator.alloc(llm.ToolUse, 1);
    uses[0] = .{
        .id = id,
        .name = name,
        .input = try std.json.parseFromSliceLeaky(std.json.Value, allocator, input_json, .{}),
    };
    return .{
        .content = try std.json.parseFromSliceLeaky(std.json.Value, allocator, "[]", .{}),
        .text = "",
        .tool_uses = uses,
    };
}

fn userMessageText(allocator: std.mem.Allocator, message: []const u8) ![]const u8 {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, allocator, message, .{});
    return value.object.get("content").?.string;
}

test "converse answers a plain question without opening the lake session" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const history = [_]Message{
        .{ .role = "user", .content = "hello" },
        .{ .role = "assistant", .content = "hi, ask me about Deadlock" },
    };
    var model = FakeModel{ .replies = &.{try textReply(a, "42 players.")} };
    var sess = FakeSession{};

    const result = try converse(a, &model, &sess, &history, "how many players?");
    try testing.expectEqualStrings("42 players.", result.text);
    try testing.expectEqual(@as(usize, 0), result.queries.len);
    try testing.expectEqual(@as(usize, 1), model.calls);
    try testing.expectEqual(@as(usize, 3), model.last_count);
    try testing.expectEqual(@as(usize, 0), sess.query_calls);
    try testing.expectEqualStrings("how many players?", try userMessageText(a, model.last_message));
}

test "converse runs run_sql and feeds the formatted rows back to the model" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var sess = FakeSession{ .output = .{
        .sql = "",
        .columns = &.{"n"},
        .rows = &.{&.{"1"}},
        .total_rows = 1,
    } };
    var model = FakeModel{ .replies = &.{
        try toolReply(a, "toolu_1", "run_sql", "{\"sql\":\"SELECT 1 AS n\"}"),
        try textReply(a, "There is one row."),
    } };

    const result = try converse(a, &model, &sess, &.{}, "how many?");
    try testing.expectEqualStrings("There is one row.", result.text);
    try testing.expectEqual(@as(usize, 1), result.queries.len);
    try testing.expectEqual(@as(usize, 1), sess.query_calls);
    try testing.expectEqualStrings("SELECT 1 AS n", sess.last_sql);
    try testing.expect(std.mem.indexOf(u8, model.last_message, "tool_result") != null);
    try testing.expect(std.mem.indexOf(u8, model.last_message, "toolu_1") != null);
    // `last_message` is the serialized JSON tool-result message, so its newlines
    // reach us as the two characters \ and n.
    try testing.expect(std.mem.indexOf(u8, model.last_message, "n\\n1\\n(1 rows)") != null);
    try testing.expectEqual(@as(usize, 2), model.calls);
}

test "converse dispatches describe_tables" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var sess = FakeSession{};
    var model = FakeModel{ .replies = &.{
        try toolReply(a, "toolu_2", "describe_tables", "{}"),
        try textReply(a, "Here is what I can look up."),
    } };

    const result = try converse(a, &model, &sess, &.{}, "what tables are there?");
    try testing.expectEqualStrings("Here is what I can look up.", result.text);
    try testing.expectEqual(@as(usize, 1), sess.describe_calls);
    try testing.expectEqual(@as(usize, 0), sess.query_calls);
    try testing.expect(std.mem.indexOf(u8, model.last_message, "lake.heroes") != null);
}

test "converse reports unknown tools and missing sql as tool errors" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var sess = FakeSession{};
    var unknown = FakeModel{ .replies = &.{
        try toolReply(a, "toolu_3", "drop_everything", "{}"),
        try textReply(a, "I cannot do that."),
    } };
    _ = try converse(a, &unknown, &sess, &.{}, "drop the database");
    try testing.expect(std.mem.indexOf(u8, unknown.last_message, "unknown tool") != null);
    try testing.expect(std.mem.indexOf(u8, unknown.last_message, "is_error") != null);

    var blank = FakeModel{ .replies = &.{
        try toolReply(a, "toolu_4", "run_sql", "{\"sql\":\"   \"}"),
        try textReply(a, "I need a real query."),
    } };
    _ = try converse(a, &blank, &sess, &.{}, "run something");
    try testing.expect(std.mem.indexOf(u8, blank.last_message, "run_sql needs") != null);
    try testing.expectEqual(@as(usize, 0), sess.query_calls);
}

test "converse passes a sql error back as an error tool result" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var sess = FakeSession{ .output = .{ .sql = "", .error_message = "no such column: nope" } };
    var model = FakeModel{ .replies = &.{
        try toolReply(a, "toolu_5", "run_sql", "{\"sql\":\"SELECT nope\"}"),
        try textReply(a, "That column does not exist."),
    } };

    const result = try converse(a, &model, &sess, &.{}, "look up nope");
    try testing.expectEqualStrings("That column does not exist.", result.text);
    try testing.expectEqual(@as(usize, 1), result.queries.len);
    try testing.expect(std.mem.indexOf(u8, model.last_message, "no such column") != null);
    try testing.expect(std.mem.indexOf(u8, model.last_message, "is_error") != null);
}

test "converse stops at the step limit and keeps the queries so far" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var sess = FakeSession{};
    var model = FakeModel{ .replies = &.{
        try toolReply(a, "toolu_6", "run_sql", "{\"sql\":\"SELECT 1\"}"),
    } };

    const result = try converse(a, &model, &sess, &.{}, "loop forever");
    try testing.expect(std.mem.indexOf(u8, result.text, "step limit") != null);
    try testing.expectEqual(@as(usize, max_steps), model.calls);
    try testing.expectEqual(max_steps, result.queries.len);
}
