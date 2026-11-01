//! HTTP layer: one thread per connection, keep-alive, and a small router.
//!
//! Routes:
//!   GET  /up          health check (used by once)
//!   GET  /            chat page (embedded assets)
//!   POST /api/chat    {"message": "...", "history": [{"role", "content"}]}
//!                     A message starting with "/sql " runs that SELECT directly, without the model.

const std = @import("std");
const assets = @import("assets.zig");
const chat = @import("chat.zig");
const discord = @import("discord.zig");
const config = @import("config.zig");
const llm = @import("llm.zig");
const session = @import("session.zig");

const log = std.log.scoped(.server);

const max_request_bytes = 16 * 1024;
const max_message_bytes = 2000;
const max_history_turns = 10;
const max_history_bytes = 4000;

pub const App = struct {
    allocator: std.mem.Allocator,
    config: config.Config,
    model: ?llm.Client,
    active_chats: std.atomic.Value(u32),
};

const ChatRequest = struct {
    message: []const u8 = "",
    history: []const chat.Message = &.{},
};

const ChatResponse = struct {
    answer: []const u8,
    queries: []const session.QueryOutput,
};

const ErrorResponse = struct {
    @"error": []const u8,
};

pub fn serve(app: *App) !void {
    const address = try std.net.Address.parseIp4("0.0.0.0", app.config.port);
    var listener = try address.listen(.{ .reuse_address = true });
    defer listener.deinit();
    log.info("listening on http://0.0.0.0:{d}", .{app.config.port});

    while (true) {
        const connection = listener.accept() catch |err| {
            log.warn("accept failed: {s}", .{@errorName(err)});
            continue;
        };
        const thread = std.Thread.spawn(.{}, handleConnection, .{ app, connection }) catch |err| {
            log.warn("spawn failed: {s}", .{@errorName(err)});
            connection.stream.close();
            continue;
        };
        thread.detach();
    }
}

fn handleConnection(app: *App, connection: std.net.Server.Connection) void {
    defer connection.stream.close();
    var read_buffer: [16 * 1024]u8 = undefined;
    var http = std.http.Server.init(connection, &read_buffer);
    while (true) {
        var request = http.receiveHead() catch return;
        handleRequest(app, &request) catch |err| {
            log.err("request failed: {s}", .{@errorName(err)});
            return;
        };
        if (!request.head.keep_alive) return;
    }
}

fn handleRequest(app: *App, request: *std.http.Server.Request) !void {
    var arena = std.heap.ArenaAllocator.init(app.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const target = request.head.target;
    const path = target[0 .. std.mem.indexOfScalar(u8, target, '?') orelse target.len];
    const is_get = request.head.method == .GET;
    const is_post = request.head.method == .POST;

    if (is_get and std.mem.eql(u8, path, "/up")) {
        return respond(request, .ok, "text/plain; charset=utf-8", "ok");
    }
    if (is_get and (std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/index.html"))) {
        return respond(request, .ok, "text/html; charset=utf-8", assets.index_html);
    }
    if (is_get and std.mem.eql(u8, path, "/app.js")) {
        return respond(request, .ok, "text/javascript; charset=utf-8", assets.app_js);
    }
    if (is_get and std.mem.eql(u8, path, "/style.css")) {
        return respond(request, .ok, "text/css; charset=utf-8", assets.style_css);
    }
    if (is_post and std.mem.eql(u8, path, "/api/chat")) {
        return handleChat(app, allocator, request);
    }
    if (is_post and std.mem.eql(u8, path, "/discord/interactions")) {
        return handleDiscord(app, allocator, request);
    }
    return respondJson(request, allocator, .not_found, ErrorResponse{ .@"error" = "not found" });
}

fn handleChat(app: *App, allocator: std.mem.Allocator, request: *std.http.Server.Request) !void {
    const body = blk: {
        var reader = try request.reader();
        break :blk reader.readAllAlloc(allocator, max_request_bytes) catch
            return respondJson(request, allocator, .bad_request, ErrorResponse{ .@"error" = "request body is too large" });
    };
    const parsed = std.json.parseFromSliceLeaky(ChatRequest, allocator, body, .{ .ignore_unknown_fields = true }) catch
        return respondJson(request, allocator, .bad_request, ErrorResponse{ .@"error" = "body must be JSON with a message field" });

    const message = std.mem.trim(u8, parsed.message, " \t\r\n");
    if (message.len == 0) {
        return respondJson(request, allocator, .bad_request, ErrorResponse{ .@"error" = "message is empty" });
    }
    if (message.len > max_message_bytes) {
        return respondJson(request, allocator, .bad_request, ErrorResponse{ .@"error" = "message is too long" });
    }

    // Admission control: every chat opens its own DuckDB and makes network calls.
    if (app.active_chats.fetchAdd(1, .acq_rel) >= app.config.max_concurrent_requests) {
        _ = app.active_chats.fetchSub(1, .acq_rel);
        return respondJson(request, allocator, .too_many_requests, ErrorResponse{ .@"error" = "busy, try again in a moment" });
    }
    defer _ = app.active_chats.fetchSub(1, .acq_rel);

    const sql_prefix = "/sql ";
    if (std.mem.startsWith(u8, message, sql_prefix)) {
        return runDirectSql(app, allocator, request, std.mem.trim(u8, message[sql_prefix.len..], " \t\r\n"));
    }
    if (std.mem.eql(u8, message, "/tables")) {
        return runDescribe(app, allocator, request);
    }

    const model = if (app.model) |*client| client else {
        return respondJson(request, allocator, .service_unavailable, ErrorResponse{
            .@"error" = "chat needs ANTHROPIC_API_KEY on the server; use /sql <query> for direct queries",
        });
    };

    const history = try sanitizeHistory(allocator, parsed.history);
    const answer = chat.answer(allocator, &app.config, model, history, message) catch |err| {
        log.err("chat failed: {s}", .{@errorName(err)});
        // The lake session fails with DuckDbFailed; anything else comes from the model request.
        if (err == error.DuckDbFailed) {
            return respondJson(request, allocator, .bad_gateway, ErrorResponse{
                .@"error" = "the data lake is unavailable right now (see server log)",
            });
        }
        const text = try std.fmt.allocPrint(allocator, "the model request failed with {s}; check that the inference provider is reachable", .{@errorName(err)});
        return respondJson(request, allocator, .bad_gateway, ErrorResponse{ .@"error" = text });
    };
    return respondJson(request, allocator, .ok, ChatResponse{ .answer = answer.text, .queries = answer.queries });
}

/// Discord's interactions endpoint. Only requests with a valid signature get past the
/// first check; everything after that is a reply Discord expects within 3 seconds.
fn handleDiscord(app: *App, allocator: std.mem.Allocator, request: *std.http.Server.Request) !void {
    const public_key = app.config.discord_public_key orelse {
        return respondJson(request, allocator, .not_found, ErrorResponse{ .@"error" = "discord is not configured" });
    };
    const signature = requestHeader(request, "x-signature-ed25519") orelse
        return respondJson(request, allocator, .unauthorized, ErrorResponse{ .@"error" = "missing signature" });
    const timestamp = requestHeader(request, "x-signature-timestamp") orelse
        return respondJson(request, allocator, .unauthorized, ErrorResponse{ .@"error" = "missing timestamp" });

    const body = blk: {
        var reader = try request.reader();
        break :blk reader.readAllAlloc(allocator, max_request_bytes) catch
            return respondJson(request, allocator, .bad_request, ErrorResponse{ .@"error" = "request body is too large" });
    };
    if (!discord.verifySignature(public_key, signature, timestamp, body)) {
        return respondJson(request, allocator, .unauthorized, ErrorResponse{ .@"error" = "invalid request signature" });
    }

    const interaction = std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{ .ignore_unknown_fields = true }) catch
        return respondJson(request, allocator, .bad_request, ErrorResponse{ .@"error" = "body must be JSON" });
    const object = switch (interaction) {
        .object => |object| object,
        else => return respondJson(request, allocator, .bad_request, ErrorResponse{ .@"error" = "body must be an object" }),
    };
    const kind = jsonInt(object.get("type")) orelse 0;

    if (kind == discord.interaction_ping) {
        return respondJson(request, allocator, .ok, .{ .type = discord.response_pong });
    }
    if (kind != discord.interaction_command) {
        return respondJson(request, allocator, .ok, .{ .type = discord.response_message, .data = ephemeral("This kind of request is not supported yet.") });
    }

    const data = switch (object.get("data") orelse .null) {
        .object => |data| data,
        else => return respondJson(request, allocator, .bad_request, ErrorResponse{ .@"error" = "missing command data" }),
    };
    const name = jsonString(data.get("name")) orelse "";
    if (!std.mem.eql(u8, name, "ask")) {
        return respondJson(request, allocator, .ok, .{ .type = discord.response_message, .data = ephemeral("Unknown command.") });
    }

    const question = std.mem.trim(u8, optionString(data, "question") orelse "", " \t\r\n");
    if (question.len == 0) {
        return respondJson(request, allocator, .ok, .{ .type = discord.response_message, .data = ephemeral("Please add a question after /ask.") });
    }
    if (app.model == null) {
        return respondJson(request, allocator, .ok, .{ .type = discord.response_message, .data = ephemeral("Answers are not set up on this server yet.") });
    }
    const application_id = jsonString(object.get("application_id")) orelse return error.MissingApplicationId;
    const token = jsonString(object.get("token")) orelse return error.MissingInteractionToken;

    // Same admission control as the web chat: each answer opens its own DuckDB session.
    if (app.active_chats.fetchAdd(1, .acq_rel) >= app.config.max_concurrent_requests) {
        _ = app.active_chats.fetchSub(1, .acq_rel);
        return respondJson(request, allocator, .ok, .{ .type = discord.response_message, .data = ephemeral("I am busy with other questions, try again in a moment.") });
    }

    const job = try app.allocator.create(AskJob);
    job.* = .{
        .app = app,
        .application_id = try app.allocator.dupe(u8, application_id),
        .token = try app.allocator.dupe(u8, token),
        .question = try app.allocator.dupe(u8, question),
    };
    const thread = std.Thread.spawn(.{}, runAsk, .{job}) catch |err| {
        _ = app.active_chats.fetchSub(1, .acq_rel);
        job.deinit();
        return err;
    };
    thread.detach();

    return respondJson(request, allocator, .ok, .{ .type = discord.response_deferred_message });
}

const AskJob = struct {
    app: *App,
    application_id: []const u8,
    token: []const u8,
    question: []const u8,

    fn deinit(self: *AskJob) void {
        self.app.allocator.free(self.application_id);
        self.app.allocator.free(self.token);
        self.app.allocator.free(self.question);
        self.app.allocator.destroy(self);
    }
};

/// Answers one `/ask` in the background and writes it into the deferred reply.
fn runAsk(job: *AskJob) void {
    const app = job.app;
    defer {
        _ = app.active_chats.fetchSub(1, .acq_rel);
        job.deinit();
    }

    var arena = std.heap.ArenaAllocator.init(app.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const text = if (app.model) |*model| blk: {
        const answer = chat.answer(allocator, &app.config, model, &.{}, job.question) catch |err| {
            log.err("discord answer failed: {s}", .{@errorName(err)});
            break :blk "Sorry, I could not answer that right now. Please try again in a moment.";
        };
        break :blk if (answer.text.len == 0) "I could not find an answer to that." else answer.text;
    } else "Answers are not set up on this server yet.";

    discord.editOriginal(allocator, job.application_id, job.token, text) catch |err| {
        log.err("could not send discord reply: {s}", .{@errorName(err)});
    };
}

fn ephemeral(text: []const u8) struct { content: []const u8, flags: u32 } {
    return .{ .content = text, .flags = discord.flag_ephemeral };
}

fn optionString(data: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const options = switch (data.get("options") orelse return null) {
        .array => |array| array.items,
        else => return null,
    };
    for (options) |option| {
        const object = switch (option) {
            .object => |object| object,
            else => continue,
        };
        if (std.mem.eql(u8, jsonString(object.get("name")) orelse "", name)) {
            return jsonString(object.get("value"));
        }
    }
    return null;
}

fn jsonString(value: ?std.json.Value) ?[]const u8 {
    return switch (value orelse return null) {
        .string => |text| text,
        else => null,
    };
}

fn jsonInt(value: ?std.json.Value) ?i64 {
    return switch (value orelse return null) {
        .integer => |number| number,
        else => null,
    };
}

fn requestHeader(request: *std.http.Server.Request, name: []const u8) ?[]const u8 {
    var headers = request.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }
    return null;
}

fn runDescribe(app: *App, allocator: std.mem.Allocator, request: *std.http.Server.Request) !void {
    var sess = session.Session.open(allocator, &app.config) catch |err| {
        log.err("session open failed: {s}", .{@errorName(err)});
        return respondJson(request, allocator, .bad_gateway, ErrorResponse{ .@"error" = "the data lake is unavailable right now" });
    };
    defer sess.deinit();
    const listing = try sess.describe(allocator);
    return respondJson(request, allocator, .ok, ChatResponse{ .answer = listing, .queries = &.{} });
}

fn runDirectSql(app: *App, allocator: std.mem.Allocator, request: *std.http.Server.Request, sql: []const u8) !void {
    if (sql.len == 0) {
        return respondJson(request, allocator, .bad_request, ErrorResponse{ .@"error" = "usage: /sql SELECT ..." });
    }
    var sess = session.Session.open(allocator, &app.config) catch |err| {
        log.err("session open failed: {s}", .{@errorName(err)});
        return respondJson(request, allocator, .bad_gateway, ErrorResponse{ .@"error" = "the data lake is unavailable right now" });
    };
    defer sess.deinit();

    const output = try sess.runQuery(allocator, sql);
    const outputs = [_]session.QueryOutput{output};
    return respondJson(request, allocator, .ok, ChatResponse{ .answer = "", .queries = &outputs });
}

/// Keeps only well-formed recent turns, so the model never sees an empty or
/// oversized message, and the conversation starts with a user turn.
fn sanitizeHistory(allocator: std.mem.Allocator, history: []const chat.Message) ![]const chat.Message {
    var kept = std.ArrayList(chat.Message).init(allocator);
    const start = history.len -| max_history_turns;
    for (history[start..]) |turn| {
        const valid_role = std.mem.eql(u8, turn.role, "user") or std.mem.eql(u8, turn.role, "assistant");
        const content = std.mem.trim(u8, turn.content, " \t\r\n");
        if (!valid_role or content.len == 0 or content.len > max_history_bytes) continue;
        if (kept.items.len == 0 and !std.mem.eql(u8, turn.role, "user")) continue;
        try kept.append(.{ .role = turn.role, .content = content });
    }
    return kept.items;
}

fn respond(
    request: *std.http.Server.Request,
    status: std.http.Status,
    content_type: []const u8,
    body: []const u8,
) !void {
    const headers = [_]std.http.Header{
        .{ .name = "content-type", .value = content_type },
        .{ .name = "content-security-policy", .value = "default-src 'self'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self' data:; base-uri 'none'; frame-ancestors 'none'" },
        .{ .name = "x-content-type-options", .value = "nosniff" },
        .{ .name = "referrer-policy", .value = "no-referrer" },
        .{ .name = "cache-control", .value = "no-store" },
    };
    try request.respond(body, .{ .status = status, .extra_headers = &headers });
}

fn respondJson(request: *std.http.Server.Request, allocator: std.mem.Allocator, status: std.http.Status, value: anytype) !void {
    const body = try std.json.stringifyAlloc(allocator, value, .{});
    return respond(request, status, "application/json; charset=utf-8", body);
}
