//! Minimal client for the Anthropic Messages API, with tool use.

const std = @import("std");

const config = @import("config.zig");

const log = std.log.scoped(.llm);

const api_version = "2023-06-01";
const max_output_tokens = 2048;

pub const ToolUse = struct {
    id: []const u8,
    name: []const u8,
    input: std.json.Value,
};

pub const Reply = struct {
    /// The raw content blocks. They are replayed into the conversation as-is.
    content: std.json.Value,
    text: []const u8,
    tool_uses: []const ToolUse,
};

pub const Client = struct {
    api_key: []const u8,
    model: []const u8,
    /// Base URL without a trailing slash, e.g. https://api.anthropic.com.
    base_url: []const u8,
    auth: config.Auth,

    /// `messages` holds complete JSON message objects, already serialized.
    /// `tools_json` is a JSON array of tool definitions.
    pub fn complete(
        self: *Client,
        allocator: std.mem.Allocator,
        system: []const u8,
        tools_json: []const u8,
        messages: []const []const u8,
    ) !Reply {
        const body = try buildBody(allocator, self.model, system, tools_json, messages);
        const url = try std.fmt.allocPrint(allocator, "{s}/v1/messages", .{self.base_url});

        var http = std.http.Client{ .allocator = allocator };
        defer http.deinit();

        const auth_value = switch (self.auth) {
            .x_api_key => self.api_key,
            .bearer => try std.fmt.allocPrint(allocator, "Bearer {s}", .{self.api_key}),
        };
        const auth_name = switch (self.auth) {
            .x_api_key => "x-api-key",
            .bearer => "authorization",
        };
        const headers = [_]std.http.Header{
            .{ .name = auth_name, .value = auth_value },
            .{ .name = "anthropic-version", .value = api_version },
        };

        var response = std.ArrayList(u8).init(allocator);
        const fetched = try http.fetch(.{
            .location = .{ .url = url },
            .method = .POST,
            .payload = body,
            .headers = .{ .content_type = .{ .override = "application/json" } },
            .extra_headers = &headers,
            .response_storage = .{ .dynamic = &response },
        });
        if (fetched.status != .ok) {
            log.err("messages API returned {d}: {s}", .{ @intFromEnum(fetched.status), response.items });
            return error.ModelRequestFailed;
        }
        return parseReply(allocator, response.items);
    }
};

fn buildBody(
    allocator: std.mem.Allocator,
    model: []const u8,
    system: []const u8,
    tools_json: []const u8,
    messages: []const []const u8,
) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    const writer = out.writer();
    try writer.writeAll("{\"model\":");
    try std.json.stringify(model, .{}, writer);
    try writer.print(",\"max_tokens\":{d},\"system\":", .{max_output_tokens});
    try std.json.stringify(system, .{}, writer);
    try writer.writeAll(",\"tools\":");
    try writer.writeAll(tools_json);
    try writer.writeAll(",\"messages\":[");
    for (messages, 0..) |message, index| {
        if (index > 0) try writer.writeByte(',');
        try writer.writeAll(message);
    }
    try writer.writeAll("]}");
    return out.items;
}

fn parseReply(allocator: std.mem.Allocator, bytes: []const u8) !Reply {
    const root = try std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{});
    const root_object = switch (root) {
        .object => |object| object,
        else => return error.ModelRequestFailed,
    };
    const content = root_object.get("content") orelse return error.ModelRequestFailed;
    const blocks = switch (content) {
        .array => |array| array.items,
        else => return error.ModelRequestFailed,
    };

    var text = std.ArrayList(u8).init(allocator);
    var tool_uses = std.ArrayList(ToolUse).init(allocator);
    for (blocks) |block| {
        const block_object = switch (block) {
            .object => |object| object,
            else => continue,
        };
        const block_type = stringField(block_object, "type") orelse continue;
        if (std.mem.eql(u8, block_type, "text")) {
            try text.appendSlice(stringField(block_object, "text") orelse "");
        } else if (std.mem.eql(u8, block_type, "tool_use")) {
            try tool_uses.append(.{
                .id = stringField(block_object, "id") orelse return error.ModelRequestFailed,
                .name = stringField(block_object, "name") orelse return error.ModelRequestFailed,
                .input = block_object.get("input") orelse .null,
            });
        }
    }
    return .{ .content = content, .text = text.items, .tool_uses = tool_uses.items };
}

fn stringField(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    return switch (object.get(key) orelse return null) {
        .string => |value| value,
        else => null,
    };
}

const testing = std.testing;

test "buildBody sends the model, system prompt, tools and messages" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const body = try buildBody(
        a,
        "claude-test",
        "You are \"Totenschloss\".\nBe brief.",
        "[{\"name\":\"run_sql\"}]",
        &.{
            "{\"role\":\"user\",\"content\":\"first\"}",
            "{\"role\":\"assistant\",\"content\":\"second\"}",
        },
    );

    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    const object = root.object;
    try testing.expectEqualStrings("claude-test", object.get("model").?.string);
    try testing.expectEqual(@as(i64, max_output_tokens), object.get("max_tokens").?.integer);
    try testing.expectEqualStrings("You are \"Totenschloss\".\nBe brief.", object.get("system").?.string);

    const tools = object.get("tools").?.array.items;
    try testing.expectEqual(@as(usize, 1), tools.len);
    try testing.expectEqualStrings("run_sql", tools[0].object.get("name").?.string);

    const messages = object.get("messages").?.array.items;
    try testing.expectEqual(@as(usize, 2), messages.len);
    try testing.expectEqualStrings("first", messages[0].object.get("content").?.string);
    try testing.expectEqualStrings("second", messages[1].object.get("content").?.string);
}

test "parseReply joins text blocks and reports tool uses" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const body =
        \\{"content":[
        \\  {"type":"text","text":"There are "},
        \\  {"type":"text","text":"42 players."},
        \\  {"type":"thinking","thinking":"ignored"},
        \\  {"type":"tool_use","id":"toolu_1","name":"run_sql","input":{"sql":"SELECT 42"}}
        \\]}
    ;
    const reply = try parseReply(a, body);
    try testing.expectEqualStrings("There are 42 players.", reply.text);
    try testing.expectEqual(@as(usize, 1), reply.tool_uses.len);
    try testing.expectEqualStrings("toolu_1", reply.tool_uses[0].id);
    try testing.expectEqualStrings("run_sql", reply.tool_uses[0].name);
    try testing.expectEqualStrings("SELECT 42", reply.tool_uses[0].input.object.get("sql").?.string);
}

test "parseReply accepts a text-only reply" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const reply = try parseReply(arena.allocator(), "{\"content\":[{\"type\":\"text\",\"text\":\"Hi\"}]}");
    try testing.expectEqualStrings("Hi", reply.text);
    try testing.expectEqual(@as(usize, 0), reply.tool_uses.len);
}

test "parseReply rejects malformed replies" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectError(error.ModelRequestFailed, parseReply(a, "{}"));
    try testing.expectError(error.ModelRequestFailed, parseReply(a, "[]"));
    try testing.expectError(error.ModelRequestFailed, parseReply(a, "{\"content\":{}}"));
    try testing.expectError(
        error.ModelRequestFailed,
        parseReply(a, "{\"content\":[{\"type\":\"tool_use\",\"name\":\"run_sql\",\"input\":{}}]}"),
    );
    try testing.expectError(
        error.ModelRequestFailed,
        parseReply(a, "{\"content\":[{\"type\":\"tool_use\",\"id\":\"x\",\"input\":{}}]}"),
    );
}

test "non-string tool fields are ignored instead of crashing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const reply = try parseReply(arena.allocator(), "{\"content\":[{\"type\":42,\"text\":7}]}");
    try testing.expectEqualStrings("", reply.text);
    try testing.expectEqual(@as(usize, 0), reply.tool_uses.len);
}

// ---- HTTP tests -------------------------------------------------------------

/// Serves exactly one request and records it, so `complete` can be tested end to end.
const TestHttp = struct {
    listener: std.net.Server,
    port: u16,
    status_line: []const u8,
    response: []const u8,
    request: std.ArrayList(u8),
    thread: ?std.Thread = null,

    fn start(status_line: []const u8, response: []const u8) !TestHttp {
        const address = try std.net.Address.parseIp4("127.0.0.1", 0);
        var listener = try address.listen(.{ .reuse_address = true });
        errdefer listener.deinit();
        return .{
            .listener = listener,
            .port = listener.listen_address.getPort(),
            .status_line = status_line,
            .response = response,
            .request = std.ArrayList(u8).init(std.heap.page_allocator),
        };
    }

    fn run(self: *TestHttp) !void {
        self.thread = try std.Thread.spawn(.{}, serveOnce, .{self});
    }

    fn deinit(self: *TestHttp) void {
        if (self.thread) |thread| thread.join();
        self.listener.deinit();
        self.request.deinit();
    }
};

fn serveOnce(self: *TestHttp) void {
    var connection = self.listener.accept() catch return;
    defer connection.stream.close();
    var reader = connection.stream.reader();

    var head = std.ArrayList(u8).init(std.heap.page_allocator);
    defer head.deinit();
    var byte: [1]u8 = undefined;
    while (head.items.len < 64 * 1024) {
        const count = reader.read(&byte) catch break;
        if (count == 0) break;
        head.append(byte[0]) catch break;
        if (std.mem.endsWith(u8, head.items, "\r\n\r\n")) break;
    }

    const length = contentLength(head.items) orelse 0;
    const body = std.heap.page_allocator.alloc(u8, length) catch return;
    defer std.heap.page_allocator.free(body);
    reader.readNoEof(body) catch {};

    self.request.appendSlice(head.items) catch return;
    self.request.appendSlice(body) catch return;

    var response_head = std.ArrayList(u8).init(std.heap.page_allocator);
    defer response_head.deinit();
    response_head.writer().print(
        "HTTP/1.1 {s}\r\ncontent-type: application/json\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n",
        .{ self.status_line, self.response.len },
    ) catch return;
    connection.stream.writeAll(response_head.items) catch return;
    connection.stream.writeAll(self.response) catch return;
}

fn contentLength(head: []const u8) ?usize {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..colon], "content-length")) {
            return std.fmt.parseInt(usize, std.mem.trim(u8, line[colon + 1 ..], " \t"), 10) catch null;
        }
    }
    return null;
}

fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0 or haystack.len < needle.len) return null;
    var index: usize = 0;
    while (index + needle.len <= haystack.len) : (index += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[index .. index + needle.len], needle)) return index;
    }
    return null;
}

test "complete sends an x-api-key request and parses the reply" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var server = try TestHttp.start(
        "200 OK",
        "{\"content\":[{\"type\":\"text\",\"text\":\"42 players\"},{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"run_sql\",\"input\":{\"sql\":\"SELECT 42\"}}]}",
    );
    try server.run();
    defer server.deinit();

    var client = Client{
        .api_key = "secret-key",
        .model = "claude-test",
        .base_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{server.port}),
        .auth = .x_api_key,
    };
    const reply = try client.complete(
        a,
        "Be brief.\nNo SQL.",
        "[{\"name\":\"run_sql\"}]",
        &.{ "{\"role\":\"user\",\"content\":\"top players?\"}", "{\"role\":\"assistant\",\"content\":\"one moment\"}" },
    );
    try testing.expectEqualStrings("42 players", reply.text);
    try testing.expectEqual(@as(usize, 1), reply.tool_uses.len);
    try testing.expectEqualStrings("run_sql", reply.tool_uses[0].name);

    const request = server.request.items;
    try testing.expect(std.mem.startsWith(u8, request, "POST /v1/messages HTTP/1.1\r\n"));
    try testing.expect(indexOfIgnoreCase(request, "x-api-key: secret-key") != null);
    try testing.expect(indexOfIgnoreCase(request, "authorization:") == null);
    try testing.expect(indexOfIgnoreCase(request, "anthropic-version: 2023-06-01") != null);
    try testing.expect(indexOfIgnoreCase(request, "content-type: application/json") != null);

    const body = request[std.mem.indexOf(u8, request, "\r\n\r\n").? + 4 ..];
    const sent = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    try testing.expectEqualStrings("claude-test", sent.object.get("model").?.string);
    try testing.expectEqualStrings("Be brief.\nNo SQL.", sent.object.get("system").?.string);
    try testing.expectEqual(@as(usize, 2), sent.object.get("messages").?.array.items.len);
    try testing.expectEqualStrings(
        "top players?",
        sent.object.get("messages").?.array.items[0].object.get("content").?.string,
    );
}

test "complete sends a bearer token for the inference provider" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var server = try TestHttp.start("200 OK", "{\"content\":[{\"type\":\"text\",\"text\":\"ok\"}]}");
    try server.run();
    defer server.deinit();

    var client = Client{
        .api_key = "inference-key",
        .model = "some-model",
        .base_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/anthropic", .{server.port}),
        .auth = .bearer,
    };
    const reply = try client.complete(a, "", "[]", &.{"{\"role\":\"user\",\"content\":\"hi\"}"});
    try testing.expectEqualStrings("ok", reply.text);

    const request = server.request.items;
    try testing.expect(std.mem.startsWith(u8, request, "POST /anthropic/v1/messages HTTP/1.1\r\n"));
    try testing.expect(indexOfIgnoreCase(request, "authorization: Bearer inference-key") != null);
    try testing.expect(indexOfIgnoreCase(request, "x-api-key:") == null);
}
