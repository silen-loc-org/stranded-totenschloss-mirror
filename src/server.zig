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
    acceptLoop(app, &listener, null);
}

/// Accepts connections until `stop` is set. `serve` passes null and loops for the
/// process lifetime; tests pass a flag so they can run a real listener in a thread
/// and shut it down again.
fn acceptLoop(app: *App, listener: *std.net.Server, stop: ?*const std.atomic.Value(bool)) void {
    while (true) {
        const connection = listener.accept() catch |err| {
            if (stop) |flag| {
                if (flag.load(.acquire)) return;
            }
            log.warn("accept failed: {s}", .{@errorName(err)});
            continue;
        };
        if (stop) |flag| {
            if (flag.load(.acquire)) {
                connection.stream.close();
                return;
            }
        }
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
    const secure = auth_config.cookie_secure or isHttpsValue(requestHeader(request, "x-forwarded-proto"));
    return sessionCookieValue(allocator, auth_config.session_ttl_s, secure, token);
}

fn sessionCookieValue(allocator: std.mem.Allocator, ttl_s: u64, secure: bool, token: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}={s}; Path=/; HttpOnly; SameSite=Lax; Max-Age={d}{s}", .{
        auth.session_cookie,
        token,
        ttl_s,
        if (secure) "; Secure" else "",
    });
}

fn isHttpsValue(proto: ?[]const u8) bool {
    const value = proto orelse return false;
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, value, " \t"), "https");
}

fn cookieValueFromHeader(header: ?[]const u8, name: []const u8) ?[]const u8 {
    const text = header orelse return null;
    var parts = std.mem.splitScalar(u8, text, ';');
    while (parts.next()) |part| {
        const item = std.mem.trim(u8, part, " \t");
        const equals = std.mem.indexOfScalar(u8, item, '=') orelse continue;
        if (std.mem.eql(u8, item[0..equals], name)) return item[equals + 1 ..];
    }
    return null;
}

fn cookieValue(request: *std.http.Server.Request, name: []const u8) ?[]const u8 {
    return cookieValueFromHeader(requestHeader(request, "cookie"), name);
}

/// Rejects cross-site form posts. Same-origin fetches send an Origin header that
/// matches Host; non-browser clients without an Origin header are let through.
fn sameOriginValues(site: ?[]const u8, origin_header: ?[]const u8, host_header: ?[]const u8) bool {
    if (site) |value| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, value, " \t"), "cross-site")) return false;
    }

    const origin = origin_header orelse return true;
    const host = host_header orelse return true;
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

fn sameOrigin(request: *std.http.Server.Request) bool {
    return sameOriginValues(
        requestHeader(request, "sec-fetch-site"),
        requestHeader(request, "origin"),
        requestHeader(request, "host"),
    );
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
    if (std.mem.eql(u8, message, "/sql")) {
        return respondJson(request, allocator, .bad_request, ErrorResponse{ .@"error" = "usage: /sql SELECT ..." });
    }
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

const testing = std.testing;

test "stripPort only strips a single port separator" {
    try testing.expectEqualStrings("example.com", stripPort("example.com:8080"));
    try testing.expectEqualStrings("example.com", stripPort("example.com"));
    try testing.expectEqualStrings("[::1]:8080", stripPort("[::1]:8080"));
    try testing.expectEqualStrings("a:b:c", stripPort("a:b:c"));
}

test "cookieValueFromHeader finds exactly the named cookie" {
    try testing.expectEqualStrings(
        "abc",
        cookieValueFromHeader("theme=dark; totenschloss_session=abc; x=1", auth.session_cookie).?,
    );
    try testing.expectEqualStrings(
        "abc",
        cookieValueFromHeader("totenschloss_session=abc", auth.session_cookie).?,
    );
    try testing.expectEqualStrings(
        "abc=def",
        cookieValueFromHeader(" totenschloss_session=abc=def ;", auth.session_cookie).?,
    );
    try testing.expect(cookieValueFromHeader("session=abc", auth.session_cookie) == null);
    try testing.expect(cookieValueFromHeader("totenschloss_session", auth.session_cookie) == null);
    try testing.expect(cookieValueFromHeader(null, auth.session_cookie) == null);
}

test "sameOriginValues accepts same hosts and rejects cross-site posts" {
    try testing.expect(sameOriginValues(null, null, null));
    try testing.expect(sameOriginValues(null, "https://example.com", "example.com"));
    // Ports are stripped on both sides because a reverse proxy may rewrite either.
    try testing.expect(sameOriginValues(null, " http://Example.com:8080/chat ", "example.com:9090"));
    try testing.expect(sameOriginValues("same-origin", "https://example.com", "example.com"));
    try testing.expect(!sameOriginValues("cross-site", "https://example.com", "example.com"));
    try testing.expect(!sameOriginValues("Cross-Site", null, null));
    try testing.expect(!sameOriginValues(null, "https://evil.example", "example.com"));
    try testing.expect(!sameOriginValues(null, "ftp://example.com", "example.com"));
    // A non-browser client without Host is let through, as before.
    try testing.expect(sameOriginValues(null, "https://evil.example", null));
}

test "isHttpsValue accepts the proxy header spelling" {
    try testing.expect(isHttpsValue("https"));
    try testing.expect(isHttpsValue(" HTTPS "));
    try testing.expect(!isHttpsValue("http"));
    try testing.expect(!isHttpsValue("https,http"));
    try testing.expect(!isHttpsValue(null));
}

test "sessionCookieValue marks the cookie secure only when asked" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const plain = try sessionCookieValue(arena.allocator(), 3600, false, "tok");
    try testing.expectEqualStrings(
        "totenschloss_session=tok; Path=/; HttpOnly; SameSite=Lax; Max-Age=3600",
        plain,
    );
    const secure = try sessionCookieValue(arena.allocator(), 60, true, "tok");
    try testing.expect(std.mem.endsWith(u8, secure, "; Secure"));
}

test "sanitizeHistory keeps recent, well-formed turns" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const oversized = "x" ** (max_history_bytes + 1);
    const history = [_]chat.Message{
        .{ .role = "assistant", .content = "leading assistant" },
        .{ .role = "user", .content = "  hello  " },
        .{ .role = "system", .content = "wrong role" },
        .{ .role = "assistant", .content = "   " },
        .{ .role = "assistant", .content = "hi there" },
        .{ .role = "user", .content = oversized },
        .{ .role = "user", .content = "last" },
    };
    const kept = try sanitizeHistory(a, &history);
    try testing.expectEqual(@as(usize, 3), kept.len);
    try testing.expectEqualStrings("user", kept[0].role);
    try testing.expectEqualStrings("hello", kept[0].content);
    try testing.expectEqualStrings("hi there", kept[1].content);
    try testing.expectEqualStrings("last", kept[2].content);

    try testing.expectEqual(@as(usize, 0), (try sanitizeHistory(a, &.{})).len);
}

test "sanitizeHistory keeps only the last ten turns" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var history: [15]chat.Message = undefined;
    for (&history, 0..) |*turn, index| {
        turn.* = .{ .role = "user", .content = try std.fmt.allocPrint(a, "turn {d}", .{index}) };
    }
    const kept = try sanitizeHistory(a, &history);
    try testing.expectEqual(@as(usize, max_history_turns), kept.len);
    try testing.expectEqualStrings("turn 5", kept[0].content);
    try testing.expectEqualStrings("turn 14", kept[kept.len - 1].content);
}

// ---- HTTP integration tests -------------------------------------------------

const TestListener = struct {
    listener: std.net.Server,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,
    port: u16,

    fn init() !TestListener {
        const address = try std.net.Address.parseIp4("127.0.0.1", 0);
        var listener = try address.listen(.{ .reuse_address = true });
        errdefer listener.deinit();
        return .{ .listener = listener, .port = listener.listen_address.getPort() };
    }

    fn run(self: *TestListener, app: *App) !void {
        self.thread = try std.Thread.spawn(.{}, acceptLoop, .{ app, &self.listener, &self.stop });
    }

    fn deinit(self: *TestListener) void {
        if (self.thread) |thread| {
            self.stop.store(true, .release);
            // Unblock accept() so the loop can observe the flag.
            const address = std.net.Address.parseIp4("127.0.0.1", self.port) catch unreachable;
            if (std.net.tcpConnectToAddress(address)) |stream| {
                stream.close();
            } else |_| {}
            thread.join();
        }
        self.listener.deinit();
    }
};

fn testApp(allocator: std.mem.Allocator, storage_dir: []const u8, auth_config: ?config.WebAuth) !App {
    return .{
        .allocator = allocator,
        .config = .{
            .port = 0,
            .storage_dir = storage_dir,
            .extension_dir = "/tmp",
            .temp_dir = "/tmp",
            .lake_catalog = config.default_lake_catalog,
            .llm = null,
            .web_auth = auth_config,
            .query_timeout_ms = 30_000,
            .max_concurrent_requests = 4,
        },
        .model = null,
        .active_chats = std.atomic.Value(u32).init(0),
        .auth = try auth.State.init(allocator, auth_config, storage_dir),
    };
}

fn httpRequest(
    allocator: std.mem.Allocator,
    port: u16,
    method: []const u8,
    path: []const u8,
    headers: []const [2][]const u8,
    body: ?[]const u8,
) ![]u8 {
    const address = try std.net.Address.parseIp4("127.0.0.1", port);
    var stream = try std.net.tcpConnectToAddress(address);
    defer stream.close();

    var bytes = std.ArrayList(u8).init(allocator);
    defer bytes.deinit();
    const writer = bytes.writer();
    try writer.print("{s} {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nConnection: close\r\n", .{ method, path, port });
    for (headers) |header| try writer.print("{s}: {s}\r\n", .{ header[0], header[1] });
    if (body) |content| {
        try writer.print("Content-Type: application/json\r\nContent-Length: {d}\r\n", .{content.len});
    }
    try writer.writeAll("\r\n");
    if (body) |content| try writer.writeAll(content);

    try stream.writeAll(bytes.items);
    var reader = stream.reader();
    return reader.readAllAlloc(allocator, 1 << 20);
}

fn bodyOf(response: []const u8) []const u8 {
    const split = std.mem.indexOf(u8, response, "\r\n\r\n") orelse return "";
    return response[split + 4 ..];
}

fn expectStatus(response: []const u8, status: u16) !void {
    var prefix: [24]u8 = undefined;
    const line = try std.fmt.bufPrint(&prefix, "HTTP/1.1 {d} ", .{status});
    try testing.expect(std.mem.startsWith(u8, response, line));
}

fn headerValue(response: []const u8, name: []const u8) ?[]const u8 {
    const head_end = std.mem.indexOf(u8, response, "\r\n\r\n") orelse response.len;
    var lines = std.mem.splitSequence(u8, response[0..head_end], "\r\n");
    _ = lines.next(); // status line
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..colon], name)) {
            return std.mem.trim(u8, line[colon + 1 ..], " \t");
        }
    }
    return null;
}

fn cookieOf(response: []const u8) ?[]const u8 {
    const set_cookie = headerValue(response, "set-cookie") orelse return null;
    const end = std.mem.indexOfScalar(u8, set_cookie, ';') orelse set_cookie.len;
    return set_cookie[0..end];
}

fn jsonOf(allocator: std.mem.Allocator, response: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, allocator, bodyOf(response), .{});
}

fn errorOf(allocator: std.mem.Allocator, response: []const u8) ![]const u8 {
    const value = try jsonOf(allocator, response);
    return value.object.get("error").?.string;
}

fn expectError(response: []const u8, allocator: std.mem.Allocator, text: []const u8) !void {
    try testing.expectEqualStrings(text, try errorOf(allocator, response));
}

test "serves pages and assets and rejects cross-site posts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const storage_dir = try tmp.dir.realpathAlloc(testing.allocator, ".");
    defer testing.allocator.free(storage_dir);

    var app = try testApp(testing.allocator, storage_dir, null);
    defer app.auth.deinit();
    var server = try TestListener.init();
    try server.run(&app);
    defer server.deinit();

    const up = try httpRequest(a, server.port, "GET", "/up", &.{}, null);
    try expectStatus(up, 200);
    try testing.expectEqualStrings("ok", bodyOf(up));
    try testing.expectEqualStrings("text/plain; charset=utf-8", headerValue(up, "content-type").?);
    try testing.expect(headerValue(up, "content-security-policy") != null);
    try testing.expectEqualStrings("no-store", headerValue(up, "cache-control").?);

    for ([_][]const u8{ "/", "/index.html", "/login", "/signup" }) |path| {
        const page = try httpRequest(a, server.port, "GET", path, &.{}, null);
        try expectStatus(page, 200);
        try testing.expectEqualStrings("text/html; charset=utf-8", headerValue(page, "content-type").?);
        try testing.expect(std.mem.startsWith(u8, bodyOf(page), "<!doctype html>"));
    }

    const script = try httpRequest(a, server.port, "GET", "/app.js", &.{}, null);
    try expectStatus(script, 200);
    try testing.expectEqualStrings("text/javascript; charset=utf-8", headerValue(script, "content-type").?);

    const style = try httpRequest(a, server.port, "GET", "/style.css", &.{}, null);
    try expectStatus(style, 200);
    try testing.expectEqualStrings("text/css; charset=utf-8", headerValue(style, "content-type").?);
    try testing.expect(std.mem.indexOf(u8, bodyOf(style), "--bg:") != null);

    const missing = try httpRequest(a, server.port, "GET", "/nope", &.{}, null);
    try expectStatus(missing, 404);
    try expectError(missing, a, "not found");

    const blocked = try httpRequest(
        a,
        server.port,
        "POST",
        "/api/auth/logout",
        &.{.{ "Origin", "http://evil.example" }},
        "{}",
    );
    try expectStatus(blocked, 403);
    try expectError(blocked, a, "cross-site request refused");

    const allowed = try httpRequest(
        a,
        server.port,
        "POST",
        "/api/auth/logout",
        &.{.{ "Origin", "http://127.0.0.1" }},
        "{}",
    );
    try expectStatus(allowed, 200);
    try testing.expect(std.mem.indexOf(u8, headerValue(allowed, "set-cookie").?, "Max-Age=0") != null);
}

test "auth endpoints report that login is disabled" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const storage_dir = try tmp.dir.realpathAlloc(testing.allocator, ".");
    defer testing.allocator.free(storage_dir);

    var app = try testApp(testing.allocator, storage_dir, null);
    defer app.auth.deinit();
    var server = try TestListener.init();
    try server.run(&app);
    defer server.deinit();

    const me = try httpRequest(a, server.port, "GET", "/api/auth/me", &.{}, null);
    try expectStatus(me, 200);
    const me_value = try jsonOf(a, me);
    try testing.expect(!me_value.object.get("auth_enabled").?.bool);
    try testing.expect(me_value.object.get("authenticated").?.bool);
    try testing.expect(me_value.object.get("user").? == .null);

    const login = try httpRequest(a, server.port, "POST", "/api/auth/login", &.{}, "{}");
    try expectStatus(login, 404);
    try expectError(login, a, "login is disabled on this server");

    const signup = try httpRequest(a, server.port, "POST", "/api/auth/signup", &.{}, "{}");
    try expectStatus(signup, 404);
    try expectError(signup, a, "signup is disabled on this server");

    const list = try httpRequest(a, server.port, "GET", "/api/invites", &.{}, null);
    try expectStatus(list, 404);
    try expectError(list, a, "login is disabled on this server");

    const create = try httpRequest(a, server.port, "POST", "/api/invites", &.{}, "{}");
    try expectStatus(create, 404);
    try expectError(create, a, "login is disabled on this server");
}

test "chat rejects bad input before reaching the model or the lake" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const storage_dir = try tmp.dir.realpathAlloc(testing.allocator, ".");
    defer testing.allocator.free(storage_dir);

    var app = try testApp(testing.allocator, storage_dir, null);
    defer app.auth.deinit();
    var server = try TestListener.init();
    try server.run(&app);
    defer server.deinit();

    const malformed = try httpRequest(a, server.port, "POST", "/api/chat", &.{}, "not json");
    try expectStatus(malformed, 400);
    try expectError(malformed, a, "body must be JSON with a message field");

    const empty = try httpRequest(a, server.port, "POST", "/api/chat", &.{}, "{\"message\":\"   \"}");
    try expectStatus(empty, 400);
    try expectError(empty, a, "message is empty");

    const long_body = try std.fmt.allocPrint(a, "{{\"message\":\"{s}\"}}", .{"x" ** (max_message_bytes + 1)});
    const long = try httpRequest(a, server.port, "POST", "/api/chat", &.{}, long_body);
    try expectStatus(long, 400);
    try expectError(long, a, "message is too long");

    const usage = try httpRequest(a, server.port, "POST", "/api/chat", &.{}, "{\"message\":\"/sql \"}");
    try expectStatus(usage, 400);
    try expectError(usage, a, "usage: /sql SELECT ...");

    const no_model = try httpRequest(a, server.port, "POST", "/api/chat", &.{}, "{\"message\":\"who is the best player?\"}");
    try expectStatus(no_model, 503);
    try testing.expect(std.mem.indexOf(u8, try errorOf(a, no_model), "ANTHROPIC_API_KEY") != null);

    app.active_chats.store(app.config.max_concurrent_requests, .release);
    const busy = try httpRequest(a, server.port, "POST", "/api/chat", &.{}, "{\"message\":\"hi\"}");
    app.active_chats.store(0, .release);
    try expectStatus(busy, 429);
    try expectError(busy, a, "busy, try again in a moment");
}

test "login, invite, signup, admin access and logout work end to end" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const storage_dir = try tmp.dir.realpathAlloc(testing.allocator, ".");
    defer testing.allocator.free(storage_dir);

    const auth_config = config.WebAuth{
        .admin_username = "admin",
        .admin_password = "correct horse battery",
        .session_ttl_s = 3600,
        .invite_ttl_s = 3600,
        .cookie_secure = false,
    };
    var app = try testApp(testing.allocator, storage_dir, auth_config);
    defer app.auth.deinit();
    var server = try TestListener.init();
    try server.run(&app);
    defer server.deinit();

    const anon = try jsonOf(a, try httpRequest(a, server.port, "GET", "/api/auth/me", &.{}, null));
    try testing.expect(anon.object.get("auth_enabled").?.bool);
    try testing.expect(!anon.object.get("authenticated").?.bool);

    const need_login = try httpRequest(a, server.port, "POST", "/api/chat", &.{}, "{\"message\":\"hi\"}");
    try expectStatus(need_login, 401);
    try expectError(need_login, a, "please sign in");

    const wrong = try httpRequest(
        a,
        server.port,
        "POST",
        "/api/auth/login",
        &.{},
        "{\"username\":\"admin\",\"password\":\"not the password\"}",
    );
    try expectStatus(wrong, 401);
    try expectError(wrong, a, "wrong username or password");

    const login = try httpRequest(
        a,
        server.port,
        "POST",
        "/api/auth/login",
        &.{},
        "{\"username\":\"admin\",\"password\":\"correct horse battery\"}",
    );
    try expectStatus(login, 200);
    const admin_cookie = cookieOf(login).?;
    try testing.expect(std.mem.startsWith(u8, admin_cookie, "totenschloss_session="));
    try testing.expect(std.mem.indexOf(u8, headerValue(login, "set-cookie").?, "HttpOnly") != null);
    try testing.expect(std.mem.indexOf(u8, headerValue(login, "set-cookie").?, "Secure") == null);

    const me = try jsonOf(a, try httpRequest(
        a,
        server.port,
        "GET",
        "/api/auth/me",
        &.{.{ "Cookie", admin_cookie }},
        null,
    ));
    try testing.expect(me.object.get("authenticated").?.bool);
    try testing.expect(me.object.get("user").?.object.get("is_admin").?.bool);
    try testing.expectEqualStrings("admin", me.object.get("user").?.object.get("username").?.string);

    const list_empty = try jsonOf(a, try httpRequest(
        a,
        server.port,
        "GET",
        "/api/invites",
        &.{.{ "Cookie", admin_cookie }},
        null,
    ));
    try testing.expectEqual(@as(usize, 0), list_empty.object.get("invites").?.array.items.len);

    const created = try jsonOf(a, try httpRequest(
        a,
        server.port,
        "POST",
        "/api/invites",
        &.{.{ "Cookie", admin_cookie }},
        "{}",
    ));
    const invite_code = created.object.get("code").?.string;
    const invite_id = created.object.get("id").?.string;
    try testing.expectEqual(@as(usize, 32), invite_code.len);
    try testing.expect(std.mem.startsWith(u8, created.object.get("path").?.string, "/signup?invite="));

    const signup_body = try std.fmt.allocPrint(
        a,
        "{{\"invite\":\"{s}\",\"username\":\"player-one\",\"password\":\"hunter2!!\"}}",
        .{invite_code},
    );
    const signup = try httpRequest(a, server.port, "POST", "/api/auth/signup", &.{}, signup_body);
    try expectStatus(signup, 200);
    const player_cookie = cookieOf(signup).?;
    const signup_value = try jsonOf(a, signup);
    try testing.expectEqualStrings("player-one", signup_value.object.get("user").?.object.get("username").?.string);
    try testing.expect(!signup_value.object.get("user").?.object.get("is_admin").?.bool);

    const reused = try httpRequest(
        a,
        server.port,
        "POST",
        "/api/auth/signup",
        &.{},
        try std.fmt.allocPrint(
            a,
            "{{\"invite\":\"{s}\",\"username\":\"player-two\",\"password\":\"hunter2!!\"}}",
            .{invite_code},
        ),
    );
    try expectStatus(reused, 400);
    try expectError(reused, a, "this invite is invalid, expired or already used");

    const forbidden = try httpRequest(
        a,
        server.port,
        "GET",
        "/api/invites",
        &.{.{ "Cookie", player_cookie }},
        null,
    );
    try expectStatus(forbidden, 403);
    try expectError(forbidden, a, "admins only");

    const revoke_used = try httpRequest(
        a,
        server.port,
        "POST",
        "/api/invites/revoke",
        &.{.{ "Cookie", admin_cookie }},
        try std.fmt.allocPrint(a, "{{\"id\":\"{s}\"}}", .{invite_id}),
    );
    try expectStatus(revoke_used, 409);
    try expectError(revoke_used, a, "an invite that was used cannot be revoked");

    const revoke_unknown = try httpRequest(
        a,
        server.port,
        "POST",
        "/api/invites/revoke",
        &.{.{ "Cookie", admin_cookie }},
        "{\"id\":\"nope\"}",
    );
    try expectStatus(revoke_unknown, 404);
    try expectError(revoke_unknown, a, "no such invite");

    const second = try jsonOf(a, try httpRequest(
        a,
        server.port,
        "POST",
        "/api/invites",
        &.{.{ "Cookie", admin_cookie }},
        "{\"expires_in_hours\":1}",
    ));
    const revoked = try httpRequest(
        a,
        server.port,
        "POST",
        "/api/invites/revoke",
        &.{.{ "Cookie", admin_cookie }},
        try std.fmt.allocPrint(a, "{{\"id\":\"{s}\"}}", .{second.object.get("id").?.string}),
    );
    try expectStatus(revoked, 200);
    try testing.expect((try jsonOf(a, revoked)).object.get("revoked").?.bool);

    const list = try jsonOf(a, try httpRequest(
        a,
        server.port,
        "GET",
        "/api/invites",
        &.{.{ "Cookie", admin_cookie }},
        null,
    ));
    try testing.expectEqual(@as(usize, 1), list.object.get("invites").?.array.items.len);
    try testing.expectEqualStrings("used", list.object.get("invites").?.array.items[0].object.get("status").?.string);

    const logout = try httpRequest(
        a,
        server.port,
        "POST",
        "/api/auth/logout",
        &.{.{ "Cookie", player_cookie }},
        "{}",
    );
    try expectStatus(logout, 200);
    try testing.expect(std.mem.indexOf(u8, headerValue(logout, "set-cookie").?, "Max-Age=0") != null);

    const after_logout = try jsonOf(a, try httpRequest(
        a,
        server.port,
        "GET",
        "/api/auth/me",
        &.{.{ "Cookie", player_cookie }},
        null,
    ));
    try testing.expect(!after_logout.object.get("authenticated").?.bool);

    const https_login = try httpRequest(
        a,
        server.port,
        "POST",
        "/api/auth/login",
        &.{.{ "X-Forwarded-Proto", "https" }},
        "{\"username\":\"admin\",\"password\":\"correct horse battery\"}",
    );
    try expectStatus(https_login, 200);
    try testing.expect(std.mem.endsWith(u8, headerValue(https_login, "set-cookie").?, "; Secure"));
}
