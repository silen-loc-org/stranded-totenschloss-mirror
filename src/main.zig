//! Totenschloss: a chat server over the Deadlock DuckLake data.

const std = @import("std");
const config = @import("config.zig");
const gateway = @import("gateway.zig");
const llm = @import("llm.zig");
const server = @import("server.zig");
const session = @import("session.zig");

const log = std.log.scoped(.main);

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const cfg = try config.load(allocator);
    try std.fs.cwd().makePath(cfg.extension_dir);
    try std.fs.cwd().makePath(cfg.temp_dir);

    session.installExtensions(&cfg) catch |err| {
        log.err("could not install DuckLake extensions ({s}); chat requests will fail until this succeeds", .{@errorName(err)});
    };

    if (cfg.llm == null) log.warn("no INFERENCE_API_KEY or ANTHROPIC_API_KEY: chat is disabled, /sql still works", .{});

    var app = server.App{
        .allocator = allocator,
        .config = cfg,
        .model = if (cfg.llm) |llm_cfg| llm.Client{
            .api_key = llm_cfg.api_key,
            .model = llm_cfg.model,
            .base_url = llm_cfg.base_url,
            .auth = llm_cfg.auth,
        } else null,
        .active_chats = std.atomic.Value(u32).init(0),
    };
    if (cfg.discord_bot_token) |token| {
        const thread = try std.Thread.spawn(.{}, gateway.run, .{ &app, token });
        thread.detach();
        log.info("discord gateway starting", .{});
    }
    try server.serve(&app);
}

test {
    _ = @import("sql_guard.zig");
    _ = @import("discord.zig");
    _ = @import("gateway.zig");
}
