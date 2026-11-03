//! One request's view of the lake: a fresh in-memory DuckDB with the DuckLake
//! catalog attached read-only. Nothing is shared between requests, so a bad query
//! or a stuck connection cannot leak into the next one.
//!
//! The only process-wide piece is `Watchdog`: one long-lived thread that
//! interrupts queries whose deadline passed. Requests register a stack-allocated
//! entry with it instead of spawning a thread of their own.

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
        // Grouped queries over a few days of match data otherwise try to buffer the
        // whole result in insertion order and hit the 1 GB cap; no reply depends on
        // the incidental order of an un-ordered result.
        try execute(&connection, "SET preserve_insertion_order = false");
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
    /// Problems come back in `error_message`; only a broken watchdog or an allocation
    /// failure is returned as an error.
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

        // The watchdog interrupts this query if it overruns, so the request never
        // blocks forever. Registration is dropped before the session can be closed.
        try Watchdog.ensureRunning();
        var deadline: Watchdog.Entry = undefined;
        try Watchdog.register(&deadline, &self.connection, self.timeout_ms);
        defer Watchdog.unregister(&deadline);

        var result = statement.execute();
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

/// Interrupts queries that run past their timeout. One supervisor thread watches
/// every active query: `runQuery` registers a deadline before it calls DuckDB and
/// unregisters afterwards.
///
/// It used to spawn a short-lived thread per query and join it, which made a
/// failed `pthread_join` abort the whole server through std's `unreachable`.
/// Registering a deadline instead keeps all thread lifecycle out of the request
/// path: there is nothing to join, and a query cannot outlive its session
/// because `unregister` blocks until an in-flight interrupt has finished.
pub const Watchdog = struct {
    pub const Entry = struct {
        connection: *duckdb.Connection,
        timeout_ns: u64,
        start: std.time.Instant,
        fired: bool = false,
        next: ?*Entry = null,
    };

    var mutex: std.Thread.Mutex = .{};
    var cond: std.Thread.Condition = .{};
    var entries: ?*Entry = null;
    var start_once = std.once(startSupervisor);
    var start_error: ?anyerror = null;

    /// Starts the supervisor on first use. Its thread never exits and is never
    /// joined; the process owns it for its whole lifetime.
    pub fn ensureRunning() !void {
        start_once.call();
        if (start_error) |err| return err;
    }

    fn startSupervisor() void {
        _ = std.Thread.spawn(.{}, supervise, .{}) catch |err| {
            start_error = err;
        };
    }

    /// Marks `entry` as running now with the given deadline. The entry must stay
    /// alive, and in this list, until `unregister` is called.
    pub fn register(entry: *Entry, connection: *duckdb.Connection, timeout_ms: u64) !void {
        const now = try std.time.Instant.now();
        mutex.lock();
        defer mutex.unlock();
        entry.* = .{
            .connection = connection,
            .timeout_ns = timeout_ms * std.time.ns_per_ms,
            .start = now,
            .next = entries,
        };
        entries = entry;
        cond.signal();
    }

    /// Removes `entry` from the watch list. Returns only once the supervisor can
    /// no longer touch the connection, so callers may close the session after it.
    pub fn unregister(entry: *Entry) void {
        mutex.lock();
        defer mutex.unlock();
        var slot = &entries;
        while (slot.*) |current| {
            if (current == entry) {
                slot.* = current.next;
                return;
            }
            slot = &current.next;
        }
    }

    fn supervise() void {
        mutex.lock();
        defer mutex.unlock();
        while (true) {
            if (entries == null) {
                cond.wait(&mutex);
                continue;
            }

            const now = std.time.Instant.now() catch return;
            var next_wakeup: u64 = std.math.maxInt(u64);
            var cursor = entries;
            while (cursor) |entry| : (cursor = entry.next) {
                const elapsed = now.since(entry.start);
                if (elapsed >= entry.timeout_ns) {
                    if (!entry.fired) {
                        entry.fired = true;
                        log.warn("query exceeded {d} ms, interrupting", .{entry.timeout_ns / std.time.ns_per_ms});
                        entry.connection.interrupt();
                    }
                } else {
                    next_wakeup = @min(next_wakeup, entry.timeout_ns - elapsed);
                }
            }

            if (next_wakeup == std.math.maxInt(u64)) {
                // Everything here already timed out; wait for the next registration.
                cond.wait(&mutex);
            } else {
                cond.timedWait(&mutex, next_wakeup) catch {};
            }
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

test "watchdog interrupts a query that passes its deadline" {
    var database = try duckdb.Database.openMemory("/tmp", "/tmp");
    defer database.close();
    var connection = try duckdb.Connection.connect(&database);
    defer connection.disconnect();

    try Watchdog.ensureRunning();
    var deadline: Watchdog.Entry = undefined;
    try Watchdog.register(&deadline, &connection, 20);
    defer Watchdog.unregister(&deadline);

    // Long enough that the interrupt lands while it is still running.
    var result = connection.query(
        "SELECT sum(a.range * b.range) FROM range(20000000) a, range(40) b",
    );
    defer result.deinit();
    try std.testing.expect(!result.ok);
}

test "collect copies columns and rows, including NULL" {
    var database = try duckdb.Database.openMemory("/tmp", "/tmp");
    defer database.close();
    var connection = try duckdb.Connection.connect(&database);
    defer connection.disconnect();

    var result = connection.query("SELECT 42 AS number, NULL::VARCHAR AS missing, 'text' AS label");
    defer result.deinit();
    try std.testing.expect(result.ok);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const output = try collect(arena.allocator(), "SELECT ...", &result);
    try std.testing.expectEqual(@as(usize, 3), output.columns.len);
    try std.testing.expectEqualStrings("number", output.columns[0]);
    try std.testing.expectEqualStrings("missing", output.columns[1]);
    try std.testing.expectEqualStrings("label", output.columns[2]);
    try std.testing.expectEqual(@as(usize, 1), output.rows.len);
    try std.testing.expectEqualStrings("42", output.rows[0][0].?);
    try std.testing.expect(output.rows[0][1] == null);
    try std.testing.expectEqualStrings("text", output.rows[0][2].?);
    try std.testing.expectEqual(@as(usize, 1), output.total_rows);
}

test "collect caps returned rows at max_rows_returned" {
    var database = try duckdb.Database.openMemory("/tmp", "/tmp");
    defer database.close();
    var connection = try duckdb.Connection.connect(&database);
    defer connection.disconnect();

    var result = connection.query("SELECT range AS n FROM range(300)");
    defer result.deinit();
    try std.testing.expect(result.ok);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const output = try collect(arena.allocator(), "SELECT range AS n FROM range(300)", &result);
    try std.testing.expectEqual(@as(usize, 300), output.total_rows);
    try std.testing.expectEqual(max_rows_returned, output.rows.len);
    try std.testing.expectEqualStrings("0", output.rows[0][0].?);
    try std.testing.expectEqualStrings("199", output.rows[max_rows_returned - 1][0].?);
}

fn testSession(database: *duckdb.Database, connection: *duckdb.Connection) Session {
    return .{ .database = database.*, .connection = connection.*, .timeout_ms = 5_000 };
}

test "runQuery rejects guarded statements and returns rows for selects" {
    var database = try duckdb.Database.openMemory("/tmp", "/tmp");
    var connection = try duckdb.Connection.connect(&database);
    var sess = testSession(&database, &connection);
    defer sess.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rejected = try sess.runQuery(a, "DROP TABLE lake.leaderboard");
    try std.testing.expect(std.mem.indexOf(u8, rejected.error_message.?, "SELECT") != null);
    try std.testing.expectEqual(@as(usize, 0), rejected.rows.len);

    const multi = try sess.runQuery(a, "SELECT 1; SELECT 2");
    try std.testing.expectEqualStrings("exactly one SQL statement is allowed", multi.error_message.?);

    const missing = try sess.runQuery(a, "SELECT * FROM missing_table");
    try std.testing.expect(std.mem.indexOf(u8, missing.error_message.?, "missing_table") != null);

    const ok = try sess.runQuery(a, "SELECT 42 AS answer, NULL::VARCHAR AS note");
    try std.testing.expect(ok.error_message == null);
    try std.testing.expectEqualStrings("answer", ok.columns[0]);
    try std.testing.expectEqualStrings("42", ok.rows[0][0].?);
    try std.testing.expect(ok.rows[0][1] == null);
    try std.testing.expectEqual(@as(usize, 1), ok.total_rows);
}

test "describe lists lake tables in a compact form" {
    var database = try duckdb.Database.openMemory("/tmp", "/tmp");
    var connection = try duckdb.Connection.connect(&database);
    var sess = testSession(&database, &connection);
    defer sess.deinit();

    try execute(&connection, "ATTACH ':memory:' AS lake");
    try execute(&connection, "CREATE TABLE lake.heroes (id INTEGER, name VARCHAR)");
    try execute(&connection, "CREATE TABLE lake.matches (id BIGINT)");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const text = try sess.describe(arena.allocator());
    try std.testing.expectEqualStrings(
        "lake.heroes (id INTEGER, name VARCHAR)\nlake.matches (id BIGINT)\n",
        text,
    );
}

test "describe reports an empty lake" {
    var database = try duckdb.Database.openMemory("/tmp", "/tmp");
    var connection = try duckdb.Connection.connect(&database);
    var sess = testSession(&database, &connection);
    defer sess.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings(
        "no tables are visible in the lake",
        try sess.describe(arena.allocator()),
    );
}
