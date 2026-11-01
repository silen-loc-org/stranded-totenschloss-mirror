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
