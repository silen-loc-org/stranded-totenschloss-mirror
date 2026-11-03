//! Runtime configuration, read from environment variables once at startup.

const std = @import("std");

pub const default_lake_catalog = "https://data.deadlock-api.com/v1/catalog.ducklake";
pub const default_anthropic_url = "https://api.anthropic.com";
/// Divine's documented local development address.
pub const default_inference_api = "http://localhost:9090";
pub const default_model = "claude-sonnet-5-5";

pub const Auth = enum { x_api_key, bearer };

/// Web login. The admin account comes from the environment; everyone else joins
/// with a single-use invite created by an admin. Null disables login entirely.
pub const WebAuth = struct {
    admin_username: []const u8,
    admin_password: []const u8,
    /// How long a browser session stays valid.
    session_ttl_s: u64,
    /// Default lifetime of an invite.
    invite_ttl_s: u64,
    /// Mark the session cookie `Secure`. Also set automatically for HTTPS requests
    /// arriving through a proxy that sends `X-Forwarded-Proto: https`.
    cookie_secure: bool,
};

pub const default_admin_username = "admin";
pub const default_ttl_hours = 7 * 24;

/// The model provider the chat talks to. Null means chat is disabled and only `/sql` works.
pub const Llm = struct {
    api_key: []const u8,
    /// Base URL without a trailing slash. The client appends `/v1/messages`.
    base_url: []const u8,
    model: []const u8,
    auth: Auth,
};

pub const Config = struct {
    port: u16,
    storage_dir: []const u8,
    /// DuckDB extension cache. Lives under the storage dir so it survives restarts.
    extension_dir: [:0]const u8,
    /// DuckDB spill directory. Also under the storage dir.
    temp_dir: [:0]const u8,
    /// HTTPS URL of the DuckLake catalog file.
    lake_catalog: []const u8,
    llm: ?Llm,
    /// Web login and signups. Null leaves the site open without a login.
    web_auth: ?WebAuth,
    query_timeout_ms: u64,
    /// Chats (LLM or `/sql`) allowed at once. Extra requests get HTTP 429.
    max_concurrent_requests: u32,
};

/// Reads configuration from the environment. Allocations are never freed, which is
/// fine for values that live for the whole process.
///
/// Provider precedence: `INFERENCE_API_KEY` selects Divine (Anthropic Messages format,
/// bearer auth, under `INFERENCE_API`). Otherwise `ANTHROPIC_API_KEY` selects Anthropic directly.
pub fn load(allocator: std.mem.Allocator) !Config {
    // Both the map and its values live for the process, like the getEnvVarOwned
    // results this used to hold.
    var env = try std.process.getEnvMap(allocator);
    return loadFrom(allocator, &env);
}

/// The testable half of `load`: `env` is anything with `get(key) ?[]const u8`,
/// typically a `std.process.EnvMap` or `std.StringHashMap([]const u8)`.
fn loadFrom(allocator: std.mem.Allocator, env: anytype) !Config {
    const storage_dir = try envOr(env, "STORAGE_PATH", "storage");
    const port = try std.fmt.parseInt(u16, try envOr(env, "PORT", "8080"), 10);
    const lake_catalog = try envOr(env, "LAKE_CATALOG", default_lake_catalog);
    if (!std.mem.startsWith(u8, lake_catalog, "https://") or std.mem.indexOfAny(u8, lake_catalog, "'\r\n ") != null) {
        return error.InvalidLakeCatalog;
    }

    return .{
        .port = port,
        .storage_dir = storage_dir,
        .extension_dir = try std.fmt.allocPrintZ(allocator, "{s}/duckdb_extensions", .{storage_dir}),
        .temp_dir = try std.fmt.allocPrintZ(allocator, "{s}/duckdb_tmp", .{storage_dir}),
        .lake_catalog = lake_catalog,
        .llm = try loadLlm(allocator, env),
        .web_auth = try loadWebAuth(env),
        .query_timeout_ms = 30_000,
        .max_concurrent_requests = 4,
    };
}

/// `ADMIN_PASSWORD` turns on login. The admin account is not stored on disk: it is
/// checked against the environment on every login, so rotating the password is a
/// restart with a new value.
fn loadWebAuth(env: anytype) !?WebAuth {
    const password = envValue(env, "ADMIN_PASSWORD") orelse return null;
    if (password.len < 8 or password.len > 256) return error.InvalidAdminPassword;

    const username = try envOr(env, "ADMIN_USERNAME", default_admin_username);
    if (!validUsername(username)) return error.InvalidAdminUsername;

    return .{
        .admin_username = username,
        .admin_password = password,
        .session_ttl_s = try envHours(env, "SESSION_TTL_HOURS", default_ttl_hours) * 3600,
        .invite_ttl_s = try envHours(env, "INVITE_TTL_HOURS", default_ttl_hours) * 3600,
        .cookie_secure = envBool(env, "COOKIE_SECURE"),
    };
}

fn validUsername(name: []const u8) bool {
    if (name.len < 3 or name.len > 32) return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '.') return false;
    }
    return true;
}

fn envHours(env: anytype, key: []const u8, default: u64) !u64 {
    const raw = try envOr(env, key, "");
    if (raw.len == 0) return default;
    const hours = std.fmt.parseInt(u64, raw, 10) catch return error.InvalidDuration;
    if (hours == 0 or hours > 24 * 365) return error.InvalidDuration;
    return hours;
}

fn envBool(env: anytype, key: []const u8) bool {
    const raw = envValue(env, key) orelse return false;
    return std.ascii.eqlIgnoreCase(raw, "1") or
        std.ascii.eqlIgnoreCase(raw, "true") or
        std.ascii.eqlIgnoreCase(raw, "yes") or
        std.ascii.eqlIgnoreCase(raw, "on");
}

fn loadLlm(allocator: std.mem.Allocator, env: anytype) !?Llm {
    if (envValue(env, "INFERENCE_API_KEY")) |api_key| {
        const base = try envOr(env, "INFERENCE_API", default_inference_api);
        return .{
            .api_key = api_key,
            .base_url = try std.fmt.allocPrint(allocator, "{s}/anthropic", .{std.mem.trimRight(u8, base, "/")}),
            .model = try envOr(env, "INFERENCE_MODEL", default_model),
            .auth = .bearer,
        };
    }
    if (envValue(env, "ANTHROPIC_API_KEY")) |api_key| {
        return .{
            .api_key = api_key,
            .base_url = try envOr(env, "ANTHROPIC_BASE_URL", default_anthropic_url),
            .model = try envOr(env, "ANTHROPIC_MODEL", default_model),
            .auth = .x_api_key,
        };
    }
    return null;
}

fn envOr(env: anytype, key: []const u8, default: []const u8) ![]const u8 {
    return envValue(env, key) orelse default;
}

fn envValue(env: anytype, key: []const u8) ?[]const u8 {
    const value = env.get(key) orelse return null;
    if (value.len == 0) return null;
    return value;
}

const testing = std.testing;
const TestEnv = std.StringHashMap([]const u8);

fn testConfig(allocator: std.mem.Allocator, pairs: []const [2][]const u8) !Config {
    var env = TestEnv.init(allocator);
    defer env.deinit();
    for (pairs) |pair| try env.put(pair[0], pair[1]);
    return loadFrom(allocator, &env);
}

fn expectConfigError(pairs: []const [2][]const u8, expected: anyerror) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(expected, testConfig(arena.allocator(), pairs));
}

test "defaults without any environment variables" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const cfg = try testConfig(arena.allocator(), &.{});

    try testing.expectEqual(@as(u16, 8080), cfg.port);
    try testing.expectEqualStrings("storage", cfg.storage_dir);
    try testing.expectEqualStrings("storage/duckdb_extensions", cfg.extension_dir);
    try testing.expectEqualStrings("storage/duckdb_tmp", cfg.temp_dir);
    try testing.expectEqualStrings(default_lake_catalog, cfg.lake_catalog);
    try testing.expect(cfg.llm == null);
    try testing.expect(cfg.web_auth == null);
    try testing.expectEqual(@as(u64, 30_000), cfg.query_timeout_ms);
    try testing.expectEqual(@as(u32, 4), cfg.max_concurrent_requests);
}

test "port and storage path come from the environment" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const cfg = try testConfig(arena.allocator(), &.{
        .{ "PORT", "9090" },
        .{ "STORAGE_PATH", "/var/lib/totenschloss" },
    });
    try testing.expectEqual(@as(u16, 9090), cfg.port);
    try testing.expectEqualStrings("/var/lib/totenschloss/duckdb_extensions", cfg.extension_dir);

    try expectConfigError(&.{.{ "PORT", "eighty" }}, error.InvalidCharacter);
    try expectConfigError(&.{.{ "PORT", "70000" }}, error.Overflow);
}

test "the lake catalog must be an https url without quoting or whitespace" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const good = try testConfig(arena.allocator(), &.{
        .{ "LAKE_CATALOG", "https://example.com/catalog.ducklake" },
    });
    try testing.expectEqualStrings("https://example.com/catalog.ducklake", good.lake_catalog);

    try expectConfigError(&.{.{ "LAKE_CATALOG", "http://example.com/x" }}, error.InvalidLakeCatalog);
    try expectConfigError(&.{.{ "LAKE_CATALOG", "https://example.com/a b" }}, error.InvalidLakeCatalog);
    try expectConfigError(&.{.{ "LAKE_CATALOG", "https://example.com/a'b" }}, error.InvalidLakeCatalog);
    try expectConfigError(&.{.{ "LAKE_CATALOG", "https://example.com/a\nb" }}, error.InvalidLakeCatalog);
}

test "admin login configuration is validated" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const cfg = try testConfig(arena.allocator(), &.{
        .{ "ADMIN_PASSWORD", "correct horse" },
    });
    const admin = cfg.web_auth.?;
    try testing.expectEqualStrings("admin", admin.admin_username);
    try testing.expectEqualStrings("correct horse", admin.admin_password);
    try testing.expectEqual(@as(u64, 168 * 3600), admin.session_ttl_s);
    try testing.expectEqual(@as(u64, 168 * 3600), admin.invite_ttl_s);
    try testing.expect(!admin.cookie_secure);

    const custom = try testConfig(arena.allocator(), &.{
        .{ "ADMIN_PASSWORD", "correct horse" },
        .{ "ADMIN_USERNAME", "host.one" },
        .{ "SESSION_TTL_HOURS", "1" },
        .{ "INVITE_TTL_HOURS", "24" },
        .{ "COOKIE_SECURE", "YES" },
    });
    try testing.expectEqualStrings("host.one", custom.web_auth.?.admin_username);
    try testing.expectEqual(@as(u64, 3600), custom.web_auth.?.session_ttl_s);
    try testing.expectEqual(@as(u64, 24 * 3600), custom.web_auth.?.invite_ttl_s);
    try testing.expect(custom.web_auth.?.cookie_secure);

    try expectConfigError(&.{.{ "ADMIN_PASSWORD", "short" }}, error.InvalidAdminPassword);
    try expectConfigError(&.{ .{ "ADMIN_PASSWORD", "correct horse" }, .{ "ADMIN_USERNAME", "ab" } }, error.InvalidAdminUsername);
    try expectConfigError(&.{ .{ "ADMIN_PASSWORD", "correct horse" }, .{ "ADMIN_USERNAME", "bad name" } }, error.InvalidAdminUsername);
    try expectConfigError(&.{ .{ "ADMIN_PASSWORD", "correct horse" }, .{ "SESSION_TTL_HOURS", "0" } }, error.InvalidDuration);
    try expectConfigError(&.{ .{ "ADMIN_PASSWORD", "correct horse" }, .{ "SESSION_TTL_HOURS", "8761" } }, error.InvalidDuration);
    try expectConfigError(&.{ .{ "ADMIN_PASSWORD", "correct horse" }, .{ "INVITE_TTL_HOURS", "soon" } }, error.InvalidDuration);
}

test "an empty admin password leaves login disabled" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const cfg = try testConfig(arena.allocator(), &.{
        .{ "ADMIN_PASSWORD", "" },
        .{ "ADMIN_USERNAME", "not-validated-while-disabled" },
    });
    try testing.expect(cfg.web_auth == null);
}

test "cookie_secure accepts the usual spellings" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "1", "true", "TRUE", "yes", "on" }) |value| {
        const cfg = try testConfig(arena.allocator(), &.{
            .{ "ADMIN_PASSWORD", "correct horse" },
            .{ "COOKIE_SECURE", value },
        });
        try testing.expect(cfg.web_auth.?.cookie_secure);
    }
    for ([_][]const u8{ "0", "false", "off", "anything else" }) |value| {
        const cfg = try testConfig(arena.allocator(), &.{
            .{ "ADMIN_PASSWORD", "correct horse" },
            .{ "COOKIE_SECURE", value },
        });
        try testing.expect(!cfg.web_auth.?.cookie_secure);
    }
}

test "inference provider wins over anthropic and builds its base url" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const inference = try testConfig(arena.allocator(), &.{
        .{ "INFERENCE_API_KEY", "divine-key" },
    });
    const llm_cfg = inference.llm.?;
    try testing.expectEqualStrings("divine-key", llm_cfg.api_key);
    try testing.expectEqualStrings("http://localhost:9090/anthropic", llm_cfg.base_url);
    try testing.expectEqualStrings(default_model, llm_cfg.model);
    try testing.expectEqual(Auth.bearer, llm_cfg.auth);

    const trailing = try testConfig(arena.allocator(), &.{
        .{ "INFERENCE_API_KEY", "divine-key" },
        .{ "INFERENCE_API", "https://divine.example///" },
        .{ "INFERENCE_MODEL", "fast-model" },
    });
    try testing.expectEqualStrings("https://divine.example/anthropic", trailing.llm.?.base_url);
    try testing.expectEqualStrings("fast-model", trailing.llm.?.model);

    const both = try testConfig(arena.allocator(), &.{
        .{ "INFERENCE_API_KEY", "divine-key" },
        .{ "ANTHROPIC_API_KEY", "anthropic-key" },
    });
    try testing.expectEqual(Auth.bearer, both.llm.?.auth);
    try testing.expectEqualStrings("divine-key", both.llm.?.api_key);
}

test "anthropic is the fallback provider" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const cfg = try testConfig(arena.allocator(), &.{
        .{ "ANTHROPIC_API_KEY", "anthropic-key" },
    });
    try testing.expectEqualStrings("anthropic-key", cfg.llm.?.api_key);
    try testing.expectEqualStrings(default_anthropic_url, cfg.llm.?.base_url);
    try testing.expectEqualStrings(default_model, cfg.llm.?.model);
    try testing.expectEqual(Auth.x_api_key, cfg.llm.?.auth);

    const custom = try testConfig(arena.allocator(), &.{
        .{ "ANTHROPIC_API_KEY", "anthropic-key" },
        .{ "ANTHROPIC_BASE_URL", "https://proxy.example" },
        .{ "ANTHROPIC_MODEL", "other-model" },
    });
    try testing.expectEqualStrings("https://proxy.example", custom.llm.?.base_url);
    try testing.expectEqualStrings("other-model", custom.llm.?.model);
}
