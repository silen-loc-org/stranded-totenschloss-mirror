//! Runtime configuration, read from environment variables once at startup.

const std = @import("std");

pub const default_lake_catalog = "https://data.deadlock-api.com/v1/catalog.ducklake";
pub const default_anthropic_url = "https://api.anthropic.com";
/// Divine's documented local development address.
pub const default_inference_api = "http://localhost:9090";
pub const default_model = "claude-sonnet-5-5";

pub const Auth = enum { x_api_key, bearer };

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
    /// Hex-encoded Ed25519 key from the Discord developer portal. Null disables the bot.
    discord_public_key: ?[]const u8,
    /// Bot token for the Gateway connection. Null disables live message replies.
    discord_bot_token: ?[]const u8,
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
        .discord_public_key = try loadDiscordKey(allocator),
        .discord_bot_token = optionalEnv(allocator, "DISCORD_BOT_TOKEN"),
        .query_timeout_ms = 30_000,
        .max_concurrent_requests = 4,
    };
}

fn loadDiscordKey(allocator: std.mem.Allocator) !?[]const u8 {
    const key = optionalEnv(allocator, "DISCORD_PUBLIC_KEY") orelse return null;
    if (key.len != 64) return error.InvalidDiscordPublicKey;
    return key;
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
