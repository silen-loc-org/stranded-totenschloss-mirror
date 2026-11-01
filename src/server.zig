//! HTTP layer: one thread per connection, keep-alive, and a small router.
//!
//! Routes:
//!   GET  /up          health check (used by once)
//!   GET  /            chat page (embedded assets)
//!   POST /api/chat    {"message": "...", "history": [{"role", "content"}]}
//!                     A message starting with "/sql " runs that SELECT directly, without the model.

const std = @import("std");
const assets = @import("assets.zig");
const auth = @import("auth.zig");
const chat = @import("chat.zig");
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
    auth: auth.State,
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
    if (is_get and (std.mem.eql(u8, path, "/") or
        std.mem.eql(u8, path, "/index.html") or
        std.mem.eql(u8, path, "/login") or
        std.mem.eql(u8, path, "/signup")))
    {
        return respond(request, .ok, "text/html; charset=utf-8", assets.index_html);
    }
    if (is_get and std.mem.eql(u8, path, "/app.js")) {
        return respond(request, .ok, "text/javascript; charset=utf-8", assets.app_js);
    }
    if (is_get and std.mem.eql(u8, path, "/style.css")) {
        return respond(request, .ok, "text/css; charset=utf-8", assets.style_css);
    }

    // Browsers attach the session cookie to cross-site POSTs; reject those, and
    // rely on SameSite=Lax + a JSON body as the second line of defence.
    if (is_post and std.mem.startsWith(u8, path, "/api/") and !sameOrigin(request)) {
        return respondJson(request, allocator, .forbidden, ErrorResponse{ .@"error" = "cross-site request refused" });
    }

    if (is_get and std.mem.eql(u8, path, "/api/auth/me")) {
        return handleMe(app, allocator, request);
    }
    if (is_post and std.mem.eql(u8, path, "/api/auth/login")) {
        return handleLogin(app, allocator, request);
    }
    if (is_post and std.mem.eql(u8, path, "/api/auth/signup")) {
        return handleSignup(app, allocator, request);
    }
    if (is_post and std.mem.eql(u8, path, "/api/auth/logout")) {
        return handleLogout(app, allocator, request);
    }
    if (is_get and std.mem.eql(u8, path, "/api/invites")) {
        return handleListInvites(app, allocator, request);
    }
    if (is_post and std.mem.eql(u8, path, "/api/invites")) {
        return handleCreateInvite(app, allocator, request);
    }
    if (is_post and std.mem.eql(u8, path, "/api/invites/revoke")) {
        return handleRevokeInvite(app, allocator, request);
    }

    if (is_post and std.mem.eql(u8, path, "/api/chat")) {
        return handleChat(app, allocator, request);
    }
    return respondJson(request, allocator, .not_found, ErrorResponse{ .@"error" = "not found" });
}

const LoginRequest = struct {
    username: []const u8 = "",
    password: []const u8 = "",
};

const SignupRequest = struct {
    username: []const u8 = "",
    password: []const u8 = "",
    invite: []const u8 = "",
};

const InviteCreateRequest = struct {
    expires_in_hours: ?u32 = null,
};

const InviteRevokeRequest = struct {
    id: []const u8 = "",
};

const UserResponse = struct {
    username: []const u8,
    is_admin: bool,
};

const MeResponse = struct {
    auth_enabled: bool,
    authenticated: bool,
    user: ?UserResponse,
};

const CreatedInviteResponse = struct {
    id: []const u8,
    code: []const u8,
    path: []const u8,
    expires_at: i64,
};

const InvitesResponse = struct {
    invites: []const auth.InviteView,
};

fn handleMe(app: *App, allocator: std.mem.Allocator, request: *std.http.Server.Request) !void {
    if (!app.auth.enabled()) {
        return respondJson(request, allocator, .ok, MeResponse{
            .auth_enabled = false,
            .authenticated = true,
            .user = null,
        });
    }
    if (try currentPrincipal(app, allocator, request)) |principal| {
        return respondJson(request, allocator, .ok, MeResponse{
            .auth_enabled = true,
            .authenticated = true,
            .user = .{ .username = principal.username, .is_admin = principal.is_admin },
        });
    }
    return respondJson(request, allocator, .ok, MeResponse{
        .auth_enabled = true,
        .authenticated = false,
        .user = null,
    });
}

fn handleLogin(app: *App, allocator: std.mem.Allocator, request: *std.http.Server.Request) !void {
    const auth_config = app.auth.config orelse
        return respondJson(request, allocator, .not_found, ErrorResponse{ .@"error" = "login is disabled on this server" });

    const parsed = readJsonBody(LoginRequest, allocator, request) orelse
        return respondJson(request, allocator, .bad_request, ErrorResponse{ .@"error" = "body must be JSON with username and password" });
    const username = std.mem.trim(u8, parsed.username, " \t\r\n");
    if (username.len == 0 or parsed.password.len == 0) {
        return respondJson(request, allocator, .bad_request, ErrorResponse{ .@"error" = "username and password are required" });
    }

    const principal = (app.auth.store.authenticate(username, parsed.password) catch |err| {
        log.err("login check failed: {s}", .{@errorName(err)});
        return respondJson(request, allocator, .internal_server_error, ErrorResponse{ .@"error" = "could not check that login" });
    }) orelse return respondJson(request, allocator, .unauthorized, ErrorResponse{ .@"error" = "wrong username or password" });

    const token = app.auth.sessions.create(auth_config.session_ttl_s, principal) catch |err| {
        log.err("could not create session: {s}", .{@errorName(err)});
        return respondJson(request, allocator, .internal_server_error, ErrorResponse{ .@"error" = "could not start a session" });
    };
    const cookie = try sessionCookie(app, allocator, request, token);
    return respondJsonExtra(request, allocator, .ok, .{
        .user = UserResponse{ .username = principal.username, .is_admin = principal.is_admin },
    }, &.{.{ .name = "set-cookie", .value = cookie }});
}

fn handleSignup(app: *App, allocator: std.mem.Allocator, request: *std.http.Server.Request) !void {
    const auth_config = app.auth.config orelse
        return respondJson(request, allocator, .not_found, ErrorResponse{ .@"error" = "signup is disabled on this server" });

    const parsed = readJsonBody(SignupRequest, allocator, request) orelse
        return respondJson(request, allocator, .bad_request, ErrorResponse{ .@"error" = "body must be JSON" });
    const invite = std.mem.trim(u8, parsed.invite, " \t\r\n");
    if (invite.len == 0) {
        return respondJson(request, allocator, .bad_request, ErrorResponse{ .@"error" = "an invite code is required" });
    }

    const principal = app.auth.store.signupWithInvite(invite, parsed.username, parsed.password) catch |err| switch (err) {
        error.InvalidInvite => return respondJson(request, allocator, .bad_request, ErrorResponse{ .@"error" = "this invite is invalid, expired or already used" }),
        error.UsernameTaken => return respondJson(request, allocator, .conflict, ErrorResponse{ .@"error" = "that username is taken" }),
        error.InvalidUsername => return respondJson(request, allocator, .bad_request, ErrorResponse{ .@"error" = "usernames are 3-32 letters, digits, dots, dashes or underscores" }),
        error.WeakPassword => return respondJson(request, allocator, .bad_request, ErrorResponse{ .@"error" = "passwords must be 8-128 characters" }),
        else => {
            log.err("signup failed: {s}", .{@errorName(err)});
            return respondJson(request, allocator, .internal_server_error, ErrorResponse{ .@"error" = "could not create the account" });
        },
    };

    const token = app.auth.sessions.create(auth_config.session_ttl_s, principal) catch |err| {
        log.err("could not create session: {s}", .{@errorName(err)});
        return respondJson(request, allocator, .internal_server_error, ErrorResponse{ .@"error" = "account created, but the session could not be started; sign in instead" });
    };
    const cookie = try sessionCookie(app, allocator, request, token);
    return respondJsonExtra(request, allocator, .ok, .{
        .user = UserResponse{ .username = principal.username, .is_admin = principal.is_admin },
    }, &.{.{ .name = "set-cookie", .value = cookie }});
}

fn handleLogout(app: *App, allocator: std.mem.Allocator, request: *std.http.Server.Request) !void {
    if (cookieValue(request, auth.session_cookie)) |token| {
        app.auth.sessions.destroy(token);
    }
    const expired = try std.fmt.allocPrint(allocator, "{s}=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0", .{auth.session_cookie});
    return respondJsonExtra(request, allocator, .ok, .{ .ok = true }, &.{.{ .name = "set-cookie", .value = expired }});
}

fn handleListInvites(app: *App, allocator: std.mem.Allocator, request: *std.http.Server.Request) !void {
    if (!app.auth.enabled()) {
        return respondJson(request, allocator, .not_found, ErrorResponse{ .@"error" = "login is disabled on this server" });
    }
    _ = try requireAdmin(app, allocator, request) orelse return;

    const invites = app.auth.store.listInvites(allocator) catch |err| {
        log.err("could not list invites: {s}", .{@errorName(err)});
        return respondJson(request, allocator, .internal_server_error, ErrorResponse{ .@"error" = "could not list invites" });
    };
    return respondJson(request, allocator, .ok, InvitesResponse{ .invites = invites });
}

fn handleCreateInvite(app: *App, allocator: std.mem.Allocator, request: *std.http.Server.Request) !void {
    const auth_config = app.auth.config orelse
        return respondJson(request, allocator, .not_found, ErrorResponse{ .@"error" = "login is disabled on this server" });
    const principal = try requireAdmin(app, allocator, request) orelse return;

    const parsed = readJsonBody(InviteCreateRequest, allocator, request) orelse
        return respondJson(request, allocator, .bad_request, ErrorResponse{ .@"error" = "body must be JSON" });
    const ttl_s: u64 = if (parsed.expires_in_hours) |hours| blk: {
        if (hours == 0 or hours > 24 * 365) {
            return respondJson(request, allocator, .bad_request, ErrorResponse{ .@"error" = "expires_in_hours must be between 1 and 8760" });
        }
        break :blk @as(u64, hours) * 3600;
    } else auth_config.invite_ttl_s;

    const invite = app.auth.store.createInvite(allocator, principal.username, ttl_s) catch |err| {
        log.err("could not create invite: {s}", .{@errorName(err)});
        return respondJson(request, allocator, .internal_server_error, ErrorResponse{ .@"error" = "could not create the invite" });
    };
    const path = try std.fmt.allocPrint(allocator, "/signup?invite={s}", .{invite.code});
    return respondJson(request, allocator, .ok, CreatedInviteResponse{
        .id = invite.id,
        .code = invite.code,
        .path = path,
        .expires_at = invite.expires_at,
    });
}

fn handleRevokeInvite(app: *App, allocator: std.mem.Allocator, request: *std.http.Server.Request) !void {
    if (!app.auth.enabled()) {
        return respondJson(request, allocator, .not_found, ErrorResponse{ .@"error" = "login is disabled on this server" });
    }
    _ = try requireAdmin(app, allocator, request) orelse return;

    const parsed = readJsonBody(InviteRevokeRequest, allocator, request) orelse
        return respondJson(request, allocator, .bad_request, ErrorResponse{ .@"error" = "body must be JSON" });
    const id = std.mem.trim(u8, parsed.id, " \t\r\n");
    if (id.len == 0) {
        return respondJson(request, allocator, .bad_request, ErrorResponse{ .@"error" = "an invite id is required" });
    }

    app.auth.store.revokeInvite(id) catch |err| switch (err) {
        error.UnknownInvite => return respondJson(request, allocator, .not_found, ErrorResponse{ .@"error" = "no such invite" }),
        error.InviteUsed => return respondJson(request, allocator, .conflict, ErrorResponse{ .@"error" = "an invite that was used cannot be revoked" }),
        else => {
            log.err("could not revoke invite: {s}", .{@errorName(err)});
            return respondJson(request, allocator, .internal_server_error, ErrorResponse{ .@"error" = "could not revoke the invite" });
        },
    };
    return respondJson(request, allocator, .ok, .{ .revoked = true });
}

/// Returns null after writing a 401/403 response, so callers use `orelse return`.
fn requireAdmin(app: *App, allocator: std.mem.Allocator, request: *std.http.Server.Request) !?auth.Principal {
    const principal = (try currentPrincipal(app, allocator, request)) orelse {
        _ = respondJson(request, allocator, .unauthorized, ErrorResponse{ .@"error" = "please sign in" }) catch {};
        return null;
    };
    if (!principal.is_admin) {
        _ = respondJson(request, allocator, .forbidden, ErrorResponse{ .@"error" = "admins only" }) catch {};
        return null;
    }
    return principal;
}

fn currentPrincipal(app: *App, allocator: std.mem.Allocator, request: *std.http.Server.Request) !?auth.Principal {
    if (!app.auth.enabled()) return null;
    const token = cookieValue(request, auth.session_cookie) orelse return null;
    return app.auth.sessions.get(allocator, token);
}

fn sessionCookie(app: *App, allocator: std.mem.Allocator, request: *std.http.Server.Request, token: []const u8) ![]const u8 {
    const auth_config = app.auth.config.?;
    const secure = auth_config.cookie_secure or isHttps(request);
    return std.fmt.allocPrint(allocator, "{s}={s}; Path=/; HttpOnly; SameSite=Lax; Max-Age={d}{s}", .{
        auth.session_cookie,
        token,
        auth_config.session_ttl_s,
        if (secure) "; Secure" else "",
    });
}

fn isHttps(request: *std.http.Server.Request) bool {
    const proto = requestHeader(request, "x-forwarded-proto") orelse return false;
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, proto, " \t"), "https");
}

fn cookieValue(request: *std.http.Server.Request, name: []const u8) ?[]const u8 {
    const header = requestHeader(request, "cookie") orelse return null;
    var parts = std.mem.splitScalar(u8, header, ';');
    while (parts.next()) |part| {
        const item = std.mem.trim(u8, part, " \t");
        const equals = std.mem.indexOfScalar(u8, item, '=') orelse continue;
        if (std.mem.eql(u8, item[0..equals], name)) return item[equals + 1 ..];
    }
    return null;
}

/// Rejects cross-site form posts. Same-origin fetches send an Origin header that
/// matches Host; non-browser clients without an Origin header are let through.
fn sameOrigin(request: *std.http.Server.Request) bool {
    if (requestHeader(request, "sec-fetch-site")) |site| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, site, " \t"), "cross-site")) return false;
    }

    const origin = requestHeader(request, "origin") orelse return true;
    const host = requestHeader(request, "host") orelse return true;
    const trimmed = std.mem.trim(u8, origin, " \t");
    const after_scheme = if (std.mem.startsWith(u8, trimmed, "https://"))
        trimmed["https://".len..]
    else if (std.mem.startsWith(u8, trimmed, "http://"))
        trimmed["http://".len..]
    else
        return false;

    const origin_host = after_scheme[0 .. std.mem.indexOfScalar(u8, after_scheme, '/') orelse after_scheme.len];
    return std.ascii.eqlIgnoreCase(stripPort(origin_host), stripPort(std.mem.trim(u8, host, " \t")));
}

fn stripPort(host: []const u8) []const u8 {
    var colons: usize = 0;
    for (host) |c| {
        if (c == ':') colons += 1;
    }
    if (colons != 1) return host;
    return host[0..std.mem.indexOfScalar(u8, host, ':').?];
}

fn readJsonBody(comptime T: type, allocator: std.mem.Allocator, request: *std.http.Server.Request) ?T {
    var reader = request.reader() catch return null;
    const body = reader.readAllAlloc(allocator, max_request_bytes) catch return null;
    return std.json.parseFromSliceLeaky(T, allocator, body, .{ .ignore_unknown_fields = true }) catch null;
}

fn handleChat(app: *App, allocator: std.mem.Allocator, request: *std.http.Server.Request) !void {
    if (app.auth.enabled()) {
        _ = (try currentPrincipal(app, allocator, request)) orelse
            return respondJson(request, allocator, .unauthorized, ErrorResponse{ .@"error" = "please sign in" });
    }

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
    return respondExtra(request, status, content_type, body, &.{});
}

const security_headers = [_]std.http.Header{
    .{ .name = "content-security-policy", .value = "default-src 'self'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self' data:; base-uri 'none'; frame-ancestors 'none'" },
    .{ .name = "x-content-type-options", .value = "nosniff" },
    .{ .name = "referrer-policy", .value = "no-referrer" },
    .{ .name = "cache-control", .value = "no-store" },
};

fn respondExtra(
    request: *std.http.Server.Request,
    status: std.http.Status,
    content_type: []const u8,
    body: []const u8,
    extra: []const std.http.Header,
) !void {
    var headers: [10]std.http.Header = undefined;
    headers[0] = .{ .name = "content-type", .value = content_type };
    var count: usize = 1;
    for (security_headers) |header| {
        headers[count] = header;
        count += 1;
    }
    for (extra) |header| {
        if (count == headers.len) break;
        headers[count] = header;
        count += 1;
    }
    try request.respond(body, .{ .status = status, .extra_headers = headers[0..count] });
}

fn respondJson(request: *std.http.Server.Request, allocator: std.mem.Allocator, status: std.http.Status, value: anytype) !void {
    return respondJsonExtra(request, allocator, status, value, &.{});
}

fn respondJsonExtra(
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    status: std.http.Status,
    value: anytype,
    extra: []const std.http.Header,
) !void {
    const body = try std.json.stringifyAlloc(allocator, value, .{});
    return respondExtra(request, status, "application/json; charset=utf-8", body, extra);
}
