//! Discord Gateway client: a persistent WebSocket that receives events in real time.
//! The bot answers when someone mentions it in a server, or writes to it directly.
//!
//! Protocol outline (https://discord.com/developers/docs/events/gateway):
//!   1. Connect to gateway.discord.gg over TLS and upgrade to a WebSocket.
//!   2. Receive HELLO (op 10) with the heartbeat interval; send heartbeats (op 1) on that schedule.
//!   3. Send IDENTIFY (op 2) with the bot token and intents.
//!   4. Handle DISPATCH events (op 0): READY gives the bot's user id; MESSAGE_CREATE carries messages.
//! Client frames are masked (RFC 6455). When the connection drops, we reconnect with backoff.
//! Identify on every reconnect; resume is not implemented.

const std = @import("std");
const server = @import("server.zig");
const discord = @import("discord.zig");
const chat = @import("chat.zig");

const log = std.log.scoped(.gateway);

const gateway_host = "gateway.discord.gg";
const gateway_path = "/?v=10&encoding=json";
const max_frame_bytes = 16 * 1024 * 1024;
const max_handshake_bytes = 8 * 1024;

/// Intents: GUILDS (1<<0), GUILD_MESSAGES (1<<9), DIRECT_MESSAGES (1<<12), MESSAGE_CONTENT (1<<15, privileged).
const intents: u32 = (1 << 0) | (1 << 9) | (1 << 12) | (1 << 15);

const opcode_dispatch = 0;
const opcode_heartbeat = 1;
const opcode_identify = 2;
const opcode_reconnect = 7;
const opcode_invalid_session = 9;
const opcode_hello = 10;

/// Runs forever. Call from a dedicated thread.
pub fn run(app: *server.App, token: []const u8) void {
    var http = std.http.Client{ .allocator = app.allocator };
    defer http.deinit();
    loadCertificates(&http) catch |err| {
        log.err("could not load TLS certificates for the gateway: {s}", .{@errorName(err)});
        return;
    };

    var backoff_s: u64 = 1;
    while (true) {
        session(app, &http, token) catch |err| switch (err) {
            error.GatewayFatalClose => {
                log.err("gateway stopped: Discord rejected the connection (check DISCORD_BOT_TOKEN and the MESSAGE CONTENT intent); the bot stays offline until restart", .{});
                return;
            },
            else => log.warn("gateway session ended: {s}", .{@errorName(err)}),
        };
        std.time.sleep(backoff_s * std.time.ns_per_s);
        backoff_s = @min(backoff_s * 2, 60);
    }
}

/// std's HTTP client only loads the system CA bundle inside `fetch`, so a raw TLS connection
/// needs it loaded first. Done once; every session reuses the client.
fn loadCertificates(http: *std.http.Client) !void {
    http.ca_bundle_mutex.lock();
    defer http.ca_bundle_mutex.unlock();
    if (http.next_https_rescan_certs) {
        try http.ca_bundle.rescan(http.allocator);
        @atomicStore(bool, &http.next_https_rescan_certs, false, .release);
    }
}

/// One connection, from upgrade to close.
fn session(app: *server.App, http: *std.http.Client, token: []const u8) !void {
    const allocator = app.allocator;

    const conn = try http.connectTcp(gateway_host, 443, .tls);
    // Hand the connection back to the client's pool as closing, so the pool forgets it
    // and the client can shut down cleanly.
    defer {
        conn.closing = true;
        http.connection_pool.release(allocator, conn);
    }

    var socket = Socket{ .conn = conn, .allocator = allocator };
    try socket.handshake();
    log.info("gateway connected", .{});

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const hello = try parseEvent(arena, try socket.readMessage(arena));
    if (hello.op != opcode_hello) return error.UnexpectedGatewayOpcode;
    const interval_ms = jsonInt(hello.data, "heartbeat_interval") orelse return error.MissingHeartbeatInterval;

    var state = State{ .socket = &socket, .app = app, .token = token };
    var heartbeat_thread = try std.Thread.spawn(.{}, heartbeatLoop, .{ &state, @as(u64, @intCast(interval_ms)) });
    defer {
        state.stopHeartbeat();
        heartbeat_thread.join();
    }

    try socket.sendText(try identifyPayload(arena, token));

    while (true) {
        var event_arena = std.heap.ArenaAllocator.init(allocator);
        defer event_arena.deinit();
        const event_allocator = event_arena.allocator();

        const message = socket.readMessage(event_allocator) catch |err| switch (err) {
            error.ConnectionClosed => return,
            else => return err,
        };
        const event = try parseEvent(event_allocator, message);
        if (event.seq) |seq| state.last_seq.store(seq, .release);

        switch (event.op) {
            opcode_dispatch => try state.dispatch(event_allocator, event),
            opcode_reconnect, opcode_invalid_session => return error.GatewayAskedToReconnect,
            else => {}, // heartbeat ACK (11) and other acknowledgements need no action
        }
    }
}

const State = struct {
    socket: *Socket,
    app: *server.App,
    token: []const u8,
    /// Last sequence number seen, sent with each heartbeat. -1 means none yet.
    last_seq: std.atomic.Value(i64) = std.atomic.Value(i64).init(-1),
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// The bot's own user id, set by READY. Used to recognise mentions and skip its own messages.
    bot_id: ?[]const u8 = null,

    fn stopHeartbeat(self: *State) void {
        self.stop.store(true, .release);
    }

    fn dispatch(self: *State, arena: std.mem.Allocator, event: Event) !void {
        const name = event.name orelse return;
        if (std.mem.eql(u8, name, "READY")) {
            const user = jsonObject(event.data, "user") orelse return;
            const id = jsonString(user, "id") orelse return;
            self.bot_id = try self.app.allocator.dupe(u8, id);
            log.info("gateway ready as bot {s}", .{id});
        } else if (std.mem.eql(u8, name, "MESSAGE_CREATE")) {
            try self.handleMessage(arena, event.data);
        }
    }

    fn handleMessage(self: *State, arena: std.mem.Allocator, data: std.json.Value) !void {
        const bot_id = self.bot_id orelse return;
        const author = jsonObject(data, "author") orelse return;
        if (jsonBool(author, "bot") orelse false) return;
        const author_id = jsonString(author, "id") orelse return;
        if (std.mem.eql(u8, author_id, bot_id)) return;

        const is_direct = jsonString(data, "guild_id") == null;
        const mentioned = mentionsBot(data, bot_id);
        if (!is_direct and !mentioned) return;

        const channel_id = jsonString(data, "channel_id") orelse return;
        const message_id = jsonString(data, "id") orelse return;
        const content = jsonString(data, "content") orelse "";
        const question = try stripMentions(arena, content, bot_id);

        const reply: Reply = .{
            .app = self.app,
            .token = self.token,
            .channel_id = try self.app.allocator.dupe(u8, channel_id),
            .message_id = try self.app.allocator.dupe(u8, message_id),
            .question = try self.app.allocator.dupe(u8, question),
        };
        if (question.len == 0) {
            reply.send("Ask me a question about Deadlock players, heroes or matches.") catch {};
            reply.deinit();
            return;
        }
        if (self.app.model == null) {
            reply.send("Answers are not set up on this server yet.") catch {};
            reply.deinit();
            return;
        }
        // Same admission control as the web chat and /ask.
        if (self.app.active_chats.fetchAdd(1, .acq_rel) >= self.app.config.max_concurrent_requests) {
            _ = self.app.active_chats.fetchSub(1, .acq_rel);
            reply.send("I am busy with other questions, try again in a moment.") catch {};
            reply.deinit();
            return;
        }
        const thread = std.Thread.spawn(.{}, answerInBackground, .{reply}) catch |err| {
            _ = self.app.active_chats.fetchSub(1, .acq_rel);
            reply.deinit();
            return err;
        };
        thread.detach();
    }
};

/// Everything a background answer needs. Owned strings come from the app allocator.
const Reply = struct {
    app: *server.App,
    token: []const u8,
    channel_id: []const u8,
    message_id: []const u8,
    question: []const u8,

    fn deinit(self: Reply) void {
        self.app.allocator.free(self.channel_id);
        self.app.allocator.free(self.message_id);
        self.app.allocator.free(self.question);
    }

    fn send(self: Reply, text: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(self.app.allocator);
        defer arena.deinit();
        try discord.createMessage(arena.allocator(), self.token, self.channel_id, self.message_id, text);
    }
};

fn answerInBackground(reply: Reply) void {
    const app = reply.app;
    defer {
        _ = app.active_chats.fetchSub(1, .acq_rel);
        reply.deinit();
    }

    var arena = std.heap.ArenaAllocator.init(app.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    discord.sendTyping(allocator, reply.token, reply.channel_id) catch {};

    const model = &app.model.?;
    const text = blk: {
        const answer = chat.answer(allocator, &app.config, model, &.{}, reply.question) catch |err| {
            log.err("gateway answer failed: {s}", .{@errorName(err)});
            break :blk "Sorry, I could not answer that right now. Please try again in a moment.";
        };
        break :blk if (answer.text.len == 0) "I could not find an answer to that." else answer.text;
    };
    reply.send(text) catch |err| log.err("could not post reply: {s}", .{@errorName(err)});
}

fn heartbeatLoop(state: *State, interval_ms: u64) void {
    // Discord asks for the first heartbeat after a random fraction of the interval.
    var prng = std.Random.DefaultPrng.init(@as(u64, @bitCast(std.time.milliTimestamp())));
    sleepUnlessStopped(state, prng.random().uintLessThan(u64, interval_ms));

    while (!state.stop.load(.acquire)) {
        const seq = state.last_seq.load(.acquire);
        var buffer: [64]u8 = undefined;
        const payload = if (seq < 0)
            std.fmt.bufPrint(&buffer, "{{\"op\":{d},\"d\":null}}", .{opcode_heartbeat}) catch return
        else
            std.fmt.bufPrint(&buffer, "{{\"op\":{d},\"d\":{d}}}", .{ opcode_heartbeat, seq }) catch return;
        state.socket.sendText(payload) catch {
            state.stop.store(true, .release);
            return;
        };
        sleepUnlessStopped(state, interval_ms);
    }
}

fn sleepUnlessStopped(state: *State, ms: u64) void {
    var waited: u64 = 0;
    while (waited < ms and !state.stop.load(.acquire)) : (waited += 100) {
        std.time.sleep(100 * std.time.ns_per_ms);
    }
}

/// A WebSocket over a TLS connection from std's HTTP client.
const Socket = struct {
    conn: *std.http.Client.Connection,
    allocator: std.mem.Allocator,
    write_lock: std.Thread.Mutex = .{},

    fn handshake(self: *Socket) !void {
        var key_bytes: [16]u8 = undefined;
        std.crypto.random.bytes(&key_bytes);
        var key: [24]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&key, &key_bytes);

        var request_buf: [512]u8 = undefined;
        const request = try std.fmt.bufPrint(&request_buf, "GET {s} HTTP/1.1\r\nHost: {s}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {s}\r\nSec-WebSocket-Version: 13\r\n\r\n", .{ gateway_path, gateway_host, key });
        try self.writeAll(request);

        var response: std.ArrayList(u8) = .init(self.allocator);
        defer response.deinit();
        while (!std.mem.endsWith(u8, response.items, "\r\n\r\n")) {
            if (response.items.len > max_handshake_bytes) return error.HandshakeTooLarge;
            var byte: [1]u8 = undefined;
            if (try self.conn.read(&byte) == 0) return error.EndOfStream;
            try response.append(byte[0]);
        }
        if (!std.mem.startsWith(u8, response.items, "HTTP/1.1 101")) {
            log.err("gateway handshake rejected: {s}", .{response.items});
            return error.GatewayHandshakeFailed;
        }
    }

    /// Sends one text frame. Client frames must be masked.
    fn sendText(self: *Socket, payload: []const u8) !void {
        self.write_lock.lock();
        defer self.write_lock.unlock();

        var header: [14]u8 = undefined;
        var header_len: usize = 2;
        header[0] = 0x80 | 0x1; // FIN + text
        if (payload.len < 126) {
            header[1] = 0x80 | @as(u8, @intCast(payload.len));
        } else if (payload.len <= 0xffff) {
            header[1] = 0x80 | 126;
            std.mem.writeInt(u16, header[2..4], @intCast(payload.len), .big);
            header_len = 4;
        } else {
            header[1] = 0x80 | 127;
            std.mem.writeInt(u64, header[2..10], payload.len, .big);
            header_len = 10;
        }
        var mask: [4]u8 = undefined;
        std.crypto.random.bytes(&mask);
        @memcpy(header[header_len..][0..4], &mask);
        header_len += 4;

        const masked = try self.allocator.alloc(u8, payload.len);
        defer self.allocator.free(masked);
        for (payload, masked, 0..) |byte, *out, index| out.* = byte ^ mask[index % 4];

        try self.writeAll(header[0..header_len]);
        try self.writeAll(masked);
    }

    fn writeAll(self: *Socket, bytes: []const u8) !void {
        var written: usize = 0;
        while (written < bytes.len) written += try self.conn.write(bytes[written..]);
        try self.conn.flush();
    }

    fn readExact(self: *Socket, buffer: []u8) !void {
        var filled: usize = 0;
        while (filled < buffer.len) {
            const count = try self.conn.read(buffer[filled..]);
            if (count == 0) return error.EndOfStream;
            filled += count;
        }
    }

    /// Reads one complete data message, reassembling fragments. Control frames are handled
    /// here: pings are answered and close frames end the session.
    fn readMessage(self: *Socket, arena: std.mem.Allocator) ![]u8 {
        var message: std.ArrayList(u8) = .init(arena);
        while (true) {
            var head: [2]u8 = undefined;
            try self.readExact(&head);
            const fin = head[0] & 0x80 != 0;
            const frame_opcode = head[0] & 0x0f;
            var length: u64 = head[1] & 0x7f;
            if (length == 126) {
                var extended: [2]u8 = undefined;
                try self.readExact(&extended);
                length = std.mem.readInt(u16, &extended, .big);
            } else if (length == 127) {
                var extended: [8]u8 = undefined;
                try self.readExact(&extended);
                length = std.mem.readInt(u64, &extended, .big);
            }
            if (length > max_frame_bytes) return error.FrameTooLarge;

            const payload = try arena.alloc(u8, @intCast(length));
            try self.readExact(payload);

            switch (frame_opcode) {
                0x0, 0x1, 0x2 => {
                    try message.appendSlice(payload);
                    if (fin) return message.items;
                },
                0x8 => {
                    // The close payload starts with a 2-byte status code, e.g. 4004 for a bad token.
                    if (payload.len >= 2) {
                        const code = std.mem.readInt(u16, payload[0..2], .big);
                        log.warn("gateway closed with code {d}", .{code});
                        // Retrying cannot fix these: the token, intents or API version are wrong.
                        if (isFatalCloseCode(code)) return error.GatewayFatalClose;
                    }
                    return error.ConnectionClosed;
                },
                0x9 => self.sendPong(payload) catch {},
                else => {}, // pong and reserved opcodes are ignored
            }
        }
    }

    fn sendPong(self: *Socket, payload: []const u8) !void {
        if (payload.len > 125) return; // control frames carry at most 125 bytes
        self.write_lock.lock();
        defer self.write_lock.unlock();
        var header: [6]u8 = .{ 0x8a, 0x80 | @as(u8, @intCast(payload.len)), 0, 0, 0, 0 };
        std.crypto.random.bytes(header[2..6]);
        try self.writeAll(&header);
        const masked = try self.allocator.alloc(u8, payload.len);
        defer self.allocator.free(masked);
        for (payload, masked, 0..) |byte, *out, index| out.* = byte ^ header[2 + index % 4];
        try self.writeAll(masked);
    }
};

/// Discord close codes that will fail again on every attempt (see the Gateway close event codes).
fn isFatalCloseCode(code: u16) bool {
    return switch (code) {
        4004, 4010, 4011, 4012, 4013, 4014 => true,
        else => false,
    };
}

/// A gateway payload: {"op", "d", "s", "t"}.
const Event = struct {
    op: i64,
    data: std.json.Value,
    seq: ?i64,
    name: ?[]const u8,
};

fn parseEvent(arena: std.mem.Allocator, bytes: []const u8) !Event {
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{ .ignore_unknown_fields = true });
    const object = switch (root) {
        .object => |object| object,
        else => return error.InvalidGatewayPayload,
    };
    return .{
        .op = jsonInt(object, "op") orelse return error.InvalidGatewayPayload,
        .data = object.get("d") orelse .null,
        .seq = jsonInt(object, "s"),
        .name = jsonString(object, "t"),
    };
}

fn identifyPayload(arena: std.mem.Allocator, token: []const u8) ![]u8 {
    return std.fmt.allocPrint(arena,
        \\{{"op":{d},"d":{{"token":"{s}","intents":{d},"properties":{{"os":"linux","browser":"totenschloss","device":"totenschloss"}}}}}}
    , .{ opcode_identify, token, intents });
}

fn mentionsBot(data: std.json.Value, bot_id: []const u8) bool {
    const object = switch (data) {
        .object => |object| object,
        else => return false,
    };
    const mentions = switch (object.get("mentions") orelse return false) {
        .array => |array| array.items,
        else => return false,
    };
    for (mentions) |mention| {
        const user = switch (mention) {
            .object => |user| user,
            else => continue,
        };
        if (std.mem.eql(u8, jsonString(user, "id") orelse "", bot_id)) return true;
    }
    return false;
}

/// Removes the bot's mention tokens (`<@id>` and `<@!id>`) and trims the rest.
fn stripMentions(arena: std.mem.Allocator, content: []const u8, bot_id: []const u8) ![]const u8 {
    const plain = try std.fmt.allocPrint(arena, "<@{s}>", .{bot_id});
    const nick = try std.fmt.allocPrint(arena, "<@!{s}>", .{bot_id});
    var without = try std.mem.replaceOwned(u8, arena, content, plain, " ");
    without = try std.mem.replaceOwned(u8, arena, without, nick, " ");
    return std.mem.trim(u8, without, " \t\r\n");
}

fn jsonString(object_or_value: anytype, key: []const u8) ?[]const u8 {
    const object = objectOf(object_or_value) orelse return null;
    return switch (object.get(key) orelse return null) {
        .string => |text| text,
        else => null,
    };
}

fn jsonInt(object_or_value: anytype, key: []const u8) ?i64 {
    const object = objectOf(object_or_value) orelse return null;
    return switch (object.get(key) orelse return null) {
        .integer => |number| number,
        else => null,
    };
}

fn jsonBool(object_or_value: anytype, key: []const u8) ?bool {
    const object = objectOf(object_or_value) orelse return null;
    return switch (object.get(key) orelse return null) {
        .bool => |flag| flag,
        else => null,
    };
}

fn jsonObject(object_or_value: anytype, key: []const u8) ?std.json.Value {
    const object = objectOf(object_or_value) orelse return null;
    const value = object.get(key) orelse return null;
    return switch (value) {
        .object => value,
        else => null,
    };
}

fn objectOf(object_or_value: anytype) ?std.json.ObjectMap {
    const T = @TypeOf(object_or_value);
    if (T == std.json.ObjectMap) return object_or_value;
    if (T == std.json.Value) return switch (object_or_value) {
        .object => |object| object,
        else => null,
    };
    @compileError("expected ObjectMap or Value");
}

test "stripMentions removes both mention forms and trims" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const stripped = try stripMentions(arena.allocator(), "<@123>  top heroes <@!123>  ", "123");
    try std.testing.expectEqualStrings("top heroes", stripped);
    const untouched = try stripMentions(arena.allocator(), "<@999> hi", "123");
    try std.testing.expectEqualStrings("<@999> hi", untouched);
}

test "fatal close codes are the ones retrying cannot fix" {
    try std.testing.expect(isFatalCloseCode(4004));
    try std.testing.expect(isFatalCloseCode(4014));
    try std.testing.expect(!isFatalCloseCode(4000));
    try std.testing.expect(!isFatalCloseCode(1006));
}

test "mentionsBot finds the bot in the mentions array" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"mentions":[{"id":"42"},{"id":"777"}]}
    , .{});
    try std.testing.expect(mentionsBot(parsed, "777"));
    try std.testing.expect(!mentionsBot(parsed, "1"));
}
