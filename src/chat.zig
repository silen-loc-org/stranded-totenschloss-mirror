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
    \\Data notes for yourself (never repeat them as jargon): the leaderboard and match player data are
    \\in lake.leaderboard and lake.match_player_latest; prefer lake.match_player_latest, which has no duplicate rows.
    \\Filter by match or player when you can, and aggregate rather than listing raw rows; you only see 50 rows at a time.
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

    var conversation = std.ArrayList([]const u8).init(allocator);
    for (history) |turn| {
        try conversation.append(try std.json.stringifyAlloc(allocator, turn, .{}));
    }
    try conversation.append(try std.json.stringifyAlloc(allocator, Message{ .role = "user", .content = question }, .{}));

    var queries = std.ArrayList(session.QueryOutput).init(allocator);
    var step: usize = 0;
    while (step < max_steps) : (step += 1) {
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
            const outcome = try runTool(allocator, &sess, tool_use, &queries);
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
    sess: *session.Session,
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
