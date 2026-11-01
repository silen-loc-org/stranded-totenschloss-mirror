//! One request's view of the lake: a fresh in-memory DuckDB with the DuckLake
//! catalog attached read-only. Nothing is shared between requests, so a bad query
//! or a stuck connection cannot leak into the next one.

const std = @import("std");
const duckdb = @import("duckdb.zig");
const sql_guard = @import("sql_guard.zig");
const Config = @import("config.zig").Config;

const c = duckdb.c;
const log = std.log.scoped(.session);

/// Rows kept per query for the UI. The model gets a smaller slice of these.
pub const max_rows_returned = 200;

pub const QueryOutput = struct {
    sql: []const u8,
    columns: []const []const u8 = &.{},
    rows: []const []const ?[]const u8 = &.{},
    total_rows: usize = 0,
    error_message: ?[]const u8 = null,
};

/// Downloads the DuckLake and httpfs extensions into the extension cache once at
/// startup, so per-request LOAD calls never touch the network for them. The
/// extensions DuckDB normally bundles (core_functions, json, parquet, icu) are
/// linked into the binary, so only these two are fetched.
pub fn installExtensions(cfg: *const Config) !void {
    var database = try duckdb.Database.openMemory(cfg.extension_dir, cfg.temp_dir);
    defer database.close();
    var connection = try duckdb.Connection.connect(&database);
    defer connection.disconnect();
    try execute(&connection, "INSTALL ducklake");
    try execute(&connection, "INSTALL httpfs");
}

pub const Session = struct {
    database: duckdb.Database,
    connection: duckdb.Connection,
    timeout_ms: u64,

    pub fn open(allocator: std.mem.Allocator, cfg: *const Config) !Session {
        var database = try duckdb.Database.openMemory(cfg.extension_dir, cfg.temp_dir);
        errdefer database.close();
        var connection = try duckdb.Connection.connect(&database);
        errdefer connection.disconnect();

        const attach = try std.fmt.allocPrintZ(allocator, "ATTACH 'ducklake:{s}' AS lake (READ_ONLY)", .{cfg.lake_catalog});
        try execute(&connection, "LOAD ducklake");
        try execute(&connection, "LOAD httpfs");
        try execute(&connection, attach);
        try execute(&connection, "SET memory_limit = '1GB'");
        // The lake's data files are HTTPS, so httpfs stays on. Local files are off,
        // and the lock below means the model cannot switch this back.
        try execute(&connection, "SET disabled_filesystems = 'LocalFileSystem'");
        try execute(&connection, "SET lock_configuration = true");

        return .{ .database = database, .connection = connection, .timeout_ms = cfg.query_timeout_ms };
    }

    pub fn deinit(self: *Session) void {
        self.connection.disconnect();
        self.database.close();
    }

    /// Runs one user- or model-written query after the guard and the statement-kind check.
    /// Problems come back in `error_message`; only allocation failures are returned as errors.
    pub fn runQuery(self: *Session, allocator: std.mem.Allocator, sql: []const u8) !QueryOutput {
        if (try sql_guard.check(allocator, &self.connection, sql)) |reason| {
            return .{ .sql = sql, .error_message = reason };
        }

        const sql_z = try allocator.dupeZ(u8, sql);
        var extracted = self.connection.extract(sql_z);
        defer extracted.deinit();
        if (extracted.count != 1) return .{ .sql = sql, .error_message = "exactly one SQL statement is allowed" };

        var statement = extracted.prepare(0);
        defer statement.deinit();
        if (!statement.ok) {
            return .{ .sql = sql, .error_message = try allocator.dupe(u8, statement.errorMessage()) };
        }
        if (statement.kind() != c.DUCKDB_STATEMENT_TYPE_SELECT) {
            return .{ .sql = sql, .error_message = "only SELECT queries are allowed" };
        }

        var watchdog = Watchdog{ .connection = &self.connection, .timeout_ms = self.timeout_ms };
        const thread = try std.Thread.spawn(.{}, Watchdog.run, .{&watchdog});
        var result = statement.execute();
        watchdog.done.store(true, .release);
        thread.join();
        defer result.deinit();

        if (!result.ok) {
            return .{ .sql = sql, .error_message = try allocator.dupe(u8, result.errorMessage()) };
        }
        return collect(allocator, sql, &result);
    }

    /// Lists lake tables and columns as plain text for the model.
    pub fn describe(self: *Session, allocator: std.mem.Allocator) ![]const u8 {
        var result = self.connection.query(
            "SELECT table_name, column_name, data_type FROM duckdb_columns() " ++
                "WHERE database_name = 'lake' ORDER BY table_name, column_index",
        );
        defer result.deinit();
        if (!result.ok) return allocator.dupe(u8, result.errorMessage());

        var out = std.ArrayList(u8).init(allocator);
        const writer = out.writer();
        var current_table: ?[]u8 = null;
        var row: usize = 0;
        while (row < result.rowCount()) : (row += 1) {
            const table = (try result.valueText(allocator, 0, row)) orelse continue;
            const column = (try result.valueText(allocator, 1, row)) orelse continue;
            const data_type = (try result.valueText(allocator, 2, row)) orelse continue;
            if (current_table == null or !std.mem.eql(u8, current_table.?, table)) {
                if (current_table != null) try writer.writeAll(")\n");
                try writer.print("lake.{s} (", .{table});
                current_table = table;
            } else {
                try writer.writeAll(", ");
            }
            try writer.print("{s} {s}", .{ column, data_type });
        }
        if (current_table != null) try writer.writeAll(")\n");
        if (out.items.len == 0) return allocator.dupe(u8, "no tables are visible in the lake");
        return out.items;
    }
};

/// Interrupts a query that runs past the timeout. The query then fails with
/// an interrupt error instead of holding the request open.
const Watchdog = struct {
    connection: *duckdb.Connection,
    timeout_ms: u64,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    const step_ms = 10;

    fn run(self: *Watchdog) void {
        var waited: u64 = 0;
        while (waited < self.timeout_ms) : (waited += step_ms) {
            if (self.done.load(.acquire)) return;
            std.time.sleep(step_ms * std.time.ns_per_ms);
        }
        if (!self.done.load(.acquire)) {
            log.warn("query exceeded {d} ms, interrupting", .{self.timeout_ms});
            self.connection.interrupt();
        }
    }
};

fn execute(connection: *duckdb.Connection, sql: [:0]const u8) !void {
    var result = connection.query(sql);
    defer result.deinit();
    if (!result.ok) {
        log.err("{s} failed: {s}", .{ sql, result.errorMessage() });
        return error.DuckDbFailed;
    }
}

fn collect(allocator: std.mem.Allocator, sql: []const u8, result: *duckdb.Result) !QueryOutput {
    const column_count = result.columnCount();
    const columns = try allocator.alloc([]const u8, column_count);
    for (columns, 0..) |*name, col| {
        name.* = try allocator.dupe(u8, result.columnName(col));
    }

    const total = result.rowCount();
    const shown = @min(total, max_rows_returned);
    const rows = try allocator.alloc([]const ?[]const u8, shown);
    for (rows, 0..) |*row, index| {
        const cells = try allocator.alloc(?[]const u8, column_count);
        for (cells, 0..) |*cell, col| {
            cell.* = try result.valueText(allocator, col, index);
        }
        row.* = cells;
    }

    return .{ .sql = sql, .columns = columns, .rows = rows, .total_rows = total };
}
