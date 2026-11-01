//! Discord bot support over the HTTP interactions endpoint: request signature checks
//! and editing the deferred reply once an answer is ready.
//!
//! Flow for `/ask`: Discord POSTs the interaction to /discord/interactions. The server
//! checks the Ed25519 signature, answers type 5 ("bot is thinking") at once, and works
//! on the answer in the background. The answer is then written into the reply with a
//! PATCH to the interaction webhook. Discord allows 3 s for the first reply, so the
//! slow model call must never run before it.

const std = @import("std");

pub const api_base = "https://discord.com/api/v10";

/// Discord's limit for a message's content.
pub const max_content_bytes = 2000;

/// Interaction types from the Discord API.
pub const interaction_ping = 1;
pub const interaction_command = 2;

/// Response types for the interactions endpoint.
pub const response_pong = 1;
pub const response_deferred_message = 5;
pub const response_message = 4;

/// Message flag: only the invoking user sees the reply.
pub const flag_ephemeral = 64;

/// Checks Discord's Ed25519 signature over `timestamp ++ body`.
pub fn verifySignature(public_key_hex: []const u8, signature_hex: []const u8, timestamp: []const u8, body: []const u8) bool {
    var key_bytes: [32]u8 = undefined;
    var sig_bytes: [64]u8 = undefined;
    _ = std.fmt.hexToBytes(&key_bytes, public_key_hex) catch return false;
    _ = std.fmt.hexToBytes(&sig_bytes, signature_hex) catch return false;

    const public_key = std.crypto.sign.Ed25519.PublicKey.fromBytes(key_bytes) catch return false;
    const signature = std.crypto.sign.Ed25519.Signature.fromBytes(sig_bytes);
    var verifier = signature.verifier(public_key) catch return false;
    verifier.update(timestamp);
    verifier.update(body);
    verifier.verify() catch return false;
    return true;
}

/// Replaces the deferred "thinking" message with the final answer.
pub fn editOriginal(allocator: std.mem.Allocator, application_id: []const u8, token: []const u8, content: []const u8) !void {
    const url = try std.fmt.allocPrint(allocator, "{s}/webhooks/{s}/{s}/messages/@original", .{ api_base, application_id, token });
    const body = try std.json.stringifyAlloc(allocator, .{ .content = clip(content), .allowed_mentions = no_mentions }, .{});
    try request(allocator, .PATCH, url, null, body);
}

/// Posts an answer in a channel as a reply to `reply_to`, authenticated as the bot.
/// Mentions are switched off so an answer cannot ping everyone.
pub fn createMessage(allocator: std.mem.Allocator, bot_token: []const u8, channel_id: []const u8, reply_to: []const u8, content: []const u8) !void {
    const url = try std.fmt.allocPrint(allocator, "{s}/channels/{s}/messages", .{ api_base, channel_id });
    const body = try std.json.stringifyAlloc(allocator, .{
        .content = clip(content),
        .message_reference = .{ .message_id = reply_to, .fail_if_not_exists = false },
        .allowed_mentions = no_mentions,
    }, .{});
    try request(allocator, .POST, url, bot_token, body);
}

/// Shows "Bot is typing…" in a channel for about ten seconds.
pub fn sendTyping(allocator: std.mem.Allocator, bot_token: []const u8, channel_id: []const u8) !void {
    const url = try std.fmt.allocPrint(allocator, "{s}/channels/{s}/typing", .{ api_base, channel_id });
    try request(allocator, .POST, url, bot_token, "");
}

const no_mentions = .{ .parse = .{} };

/// Sends one REST call. `bot_token` adds the `Authorization: Bot …` header when set.
fn request(allocator: std.mem.Allocator, method: std.http.Method, url: []const u8, bot_token: ?[]const u8, body: []const u8) !void {
    const auth = if (bot_token) |token| try std.fmt.allocPrint(allocator, "Bot {s}", .{token}) else null;
    const headers: []const std.http.Header = if (auth) |value| &.{.{ .name = "authorization", .value = value }} else &.{};

    var http = std.http.Client{ .allocator = allocator };
    defer http.deinit();
    var response = std.ArrayList(u8).init(allocator);
    const result = try http.fetch(.{
        .location = .{ .url = url },
        .method = method,
        .payload = if (body.len == 0) null else body,
        .headers = .{ .content_type = .{ .override = "application/json" } },
        .extra_headers = headers,
        .response_storage = .{ .dynamic = &response },
    });
    if (result.status != .ok and result.status != .no_content) {
        std.log.scoped(.discord).err("{s} {s} failed with {d}: {s}", .{ @tagName(method), url, @intFromEnum(result.status), response.items });
        return error.DiscordRequestFailed;
    }
}

/// Keeps `content` under Discord's limit without cutting a UTF-8 character in half.
fn clip(content: []const u8) []const u8 {
    if (content.len <= max_content_bytes) return content;
    var end: usize = max_content_bytes;
    while (end > 0 and (content[end] & 0xC0) == 0x80) end -= 1;
    return content[0..end];
}

/// Registers the slash commands for the application. Used by scripts/register-discord-commands.sh
/// and kept here so the command shape lives next to the handler that serves it.
pub const commands_json =
    \\[{"name":"ask","description":"Ask the Deadlock data a question","options":[{"type":3,"name":"question","description":"What would you like to know?","required":true,"max_length":500}]}]
;

test "clip keeps short content and cuts on a character boundary" {
    const std_testing = std.testing;
    try std_testing.expectEqualStrings("hello", clip("hello"));
    const long = "a" ** (max_content_bytes - 1) ++ "é";
    const clipped = clip(long);
    try std_testing.expect(clipped.len <= max_content_bytes);
    try std_testing.expect(std.unicode.utf8ValidateSlice(clipped));
}

test "signature check rejects garbage" {
    try std.testing.expect(!verifySignature("zz", "00", "1", "{}"));
    const key = "00" ** 32;
    const sig = "00" ** 64;
    try std.testing.expect(!verifySignature(key, sig, "1700000000", "{\"type\":1}"));
}
