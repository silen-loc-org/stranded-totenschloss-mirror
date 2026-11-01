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
    const storage_dir = try envOr(allocator, "STORAGE_PATH", "storage");
    const port = try std.fmt.parseInt(u16, try envOr(allocator, "PORT", "8080"), 10);
    const lake_catalog = try envOr(allocator, "LAKE_CATALOG", default_lake_catalog);
    if (!std.mem.startsWith(u8, lake_catalog, "https://") or std.mem.indexOfAny(u8, lake_catalog, "'\r\n ") != null) {
        return error.InvalidLakeCatalog;
    }

    return .{
        .port = port,
        .storage_dir = storage_dir,
        .extension_dir = try std.fmt.allocPrintZ(allocator, "{s}/duckdb_extensions", .{storage_dir}),
        .temp_dir = try std.fmt.allocPrintZ(allocator, "{s}/duckdb_tmp", .{storage_dir}),
        .lake_catalog = lake_catalog,
        .llm = try loadLlm(allocator),
        .web_auth = try loadWebAuth(allocator),
        .query_timeout_ms = 30_000,
        .max_concurrent_requests = 4,
    };
}

/// `ADMIN_PASSWORD` turns on login. The admin account is not stored on disk: it is
/// checked against the environment on every login, so rotating the password is a
/// restart with a new value.
fn loadWebAuth(allocator: std.mem.Allocator) !?WebAuth {
    const password = optionalEnv(allocator, "ADMIN_PASSWORD") orelse return null;
    if (password.len < 8 or password.len > 256) return error.InvalidAdminPassword;

    const username = try envOr(allocator, "ADMIN_USERNAME", default_admin_username);
    if (!validUsername(username)) return error.InvalidAdminUsername;

    return .{
        .admin_username = username,
        .admin_password = password,
        .session_ttl_s = try envHours(allocator, "SESSION_TTL_HOURS", default_ttl_hours) * 3600,
        .invite_ttl_s = try envHours(allocator, "INVITE_TTL_HOURS", default_ttl_hours) * 3600,
        .cookie_secure = try envBool(allocator, "COOKIE_SECURE"),
    };
}

fn validUsername(name: []const u8) bool {
    if (name.len < 3 or name.len > 32) return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '.') return false;
    }
    return true;
}

fn envHours(allocator: std.mem.Allocator, key: []const u8, default: u64) !u64 {
    const raw = try envOr(allocator, key, "");
    if (raw.len == 0) return default;
    const hours = std.fmt.parseInt(u64, raw, 10) catch return error.InvalidDuration;
    if (hours == 0 or hours > 24 * 365) return error.InvalidDuration;
    return hours;
}

fn envBool(allocator: std.mem.Allocator, key: []const u8) !bool {
    const raw = optionalEnv(allocator, key) orelse return false;
    return std.ascii.eqlIgnoreCase(raw, "1") or
        std.ascii.eqlIgnoreCase(raw, "true") or
        std.ascii.eqlIgnoreCase(raw, "yes") or
        std.ascii.eqlIgnoreCase(raw, "on");
}

fn loadLlm(allocator: std.mem.Allocator) !?Llm {
    if (optionalEnv(allocator, "INFERENCE_API_KEY")) |api_key| {
        const base = try envOr(allocator, "INFERENCE_API", default_inference_api);
        return .{
            .api_key = api_key,
            .base_url = try std.fmt.allocPrint(allocator, "{s}/anthropic", .{std.mem.trimRight(u8, base, "/")}),
            .model = try envOr(allocator, "INFERENCE_MODEL", default_model),
            .auth = .bearer,
        };
    }
    if (optionalEnv(allocator, "ANTHROPIC_API_KEY")) |api_key| {
        return .{
            .api_key = api_key,
            .base_url = try envOr(allocator, "ANTHROPIC_BASE_URL", default_anthropic_url),
            .model = try envOr(allocator, "ANTHROPIC_MODEL", default_model),
            .auth = .x_api_key,
        };
    }
    return null;
}

fn envOr(allocator: std.mem.Allocator, key: []const u8, default: []const u8) ![]const u8 {
    return optionalEnv(allocator, key) orelse default;
}

fn optionalEnv(allocator: std.mem.Allocator, key: []const u8) ?[]const u8 {
    const value = std.process.getEnvVarOwned(allocator, key) catch return null;
    if (value.len == 0) return null;
    return value;
}
