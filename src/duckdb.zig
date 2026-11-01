//! Thin wrapper over the DuckDB C API. Only what the server needs: an in-memory
//! database, a connection, materialized query results read as text, and
//! statements prepared from DuckDB's own parser.

const std = @import("std");

pub const c = @cImport({
    @cInclude("duckdb.h");
});

const static_extension = @cImport({
    @cInclude("duckdb_static_extension.h");
});

const log = std.log.scoped(.duckdb);

pub const Error = error{DuckDbFailed};

const Descriptor = [*c]static_extension.struct_duckdb_extension_descriptor;

// DuckDB's static archives ship the extensions that normally live inside
// libduckdb.so, but they have to be registered by hand. The symbols are defined
// by lib<name>_extension.a (see build.zig).
extern fn duckdb_extension_core_functions_describe(descriptor: Descriptor) c_int;
extern fn duckdb_extension_json_describe(descriptor: Descriptor) c_int;
extern fn duckdb_extension_parquet_describe(descriptor: Descriptor) c_int;
extern fn duckdb_extension_icu_describe(descriptor: Descriptor) c_int;
extern fn duckdb_extension_httplib_describe(descriptor: Descriptor) c_int;
extern fn duckdb_extension_loadable_extensions_describe(descriptor: Descriptor) c_int;

/// DuckDB's vendored httplib calls res_init() before opening a socket. glibc no
/// longer exports the public alias, but __res_init is the same function.
extern fn __res_init() c_int;
export fn res_init() c_int {
    return __res_init();
}

/// Registration is process-wide and has to happen before the first database is
/// opened, so it runs through `std.once` to keep request threads from racing.
var register_static_extensions = std.once(registerStaticExtensions);

fn registerStaticExtensions() void {
    // core_functions, json, parquet and icu are part of the DuckDB library we
    // replaced; httplib and loadable_extensions make INSTALL/LOAD work for the
    // ducklake and httpfs extensions that are still downloaded at runtime.
    const describes = [_]*const fn (Descriptor) callconv(.c) c_int{
        &duckdb_extension_core_functions_describe,
        &duckdb_extension_json_describe,
        &duckdb_extension_parquet_describe,
        &duckdb_extension_icu_describe,
        &duckdb_extension_httplib_describe,
        &duckdb_extension_loadable_extensions_describe,
    };
    for (describes) |describe| {
        if (static_extension.duckdb_register_static_extension(describe) != 0) {
            log.err("could not register a built-in DuckDB extension", .{});
        }
    }
}

pub const Database = struct {
    handle: c.duckdb_database,

    /// Opens a private in-memory database. DuckDB keeps extensions and spill
    /// files under the given directories, so nothing lands in the working dir.
    pub fn openMemory(extension_dir: [:0]const u8, temp_dir: [:0]const u8) Error!Database {
        register_static_extensions.call();

        var config: c.duckdb_config = null;
        if (c.duckdb_create_config(&config) != c.DuckDBSuccess) return error.DuckDbFailed;
        defer c.duckdb_destroy_config(&config);

        try setConfig(config, "extension_directory", extension_dir);
        try setConfig(config, "temp_directory", temp_dir);

        var handle: c.duckdb_database = null;
        var err: [*c]u8 = null;
        if (c.duckdb_open_ext(null, &handle, config, &err) != c.DuckDBSuccess) {
            if (err != null) {
                log.err("open failed: {s}", .{std.mem.span(err)});
                c.duckdb_free(err);
            }
            return error.DuckDbFailed;
        }
        return .{ .handle = handle };
    }

    pub fn close(self: *Database) void {
        c.duckdb_close(&self.handle);
    }

    fn setConfig(config: c.duckdb_config, name: [:0]const u8, value: [:0]const u8) Error!void {
        if (c.duckdb_set_config(config, name.ptr, value.ptr) != c.DuckDBSuccess) return error.DuckDbFailed;
    }
};

pub const Connection = struct {
    handle: c.duckdb_connection,

    pub fn connect(database: *Database) Error!Connection {
        var handle: c.duckdb_connection = null;
        if (c.duckdb_connect(database.handle, &handle) != c.DuckDBSuccess) return error.DuckDbFailed;
        return .{ .handle = handle };
    }

    pub fn disconnect(self: *Connection) void {
        c.duckdb_disconnect(&self.handle);
    }

    /// Runs a statement. Failures are reported through `Result.ok` and
    /// `Result.errorMessage`, so the caller decides how to present them.
    pub fn query(self: *Connection, sql: [:0]const u8) Result {
        var raw: c.duckdb_result = undefined;
        const state = c.duckdb_query(self.handle, sql.ptr, &raw);
        return .{ .raw = raw, .ok = state == c.DuckDBSuccess };
    }

    /// Runs `sql` with one bound VARCHAR parameter. Used for any text that
    /// comes from a user or the model: it is never spliced into SQL.
    pub fn queryWithText(self: *Connection, sql: [:0]const u8, value: []const u8) Error!Result {
        var statement = self.prepare(sql);
        defer statement.deinit();
        if (!statement.ok) return error.DuckDbFailed;

        // The length is passed explicitly, so the value does not need a NUL terminator.
        var bound = c.duckdb_create_varchar_length(value.ptr, @intCast(value.len));
        defer c.duckdb_destroy_value(&bound);
        if (c.duckdb_bind_value(statement.handle, 1, bound) != c.DuckDBSuccess) return error.DuckDbFailed;
        return statement.execute();
    }

    /// Prepares one statement. Check `ok` and read `errorMessage` on failure.
    pub fn prepare(self: *Connection, sql: [:0]const u8) Statement {
        var statement: Statement = .{ .handle = null, .ok = false };
        statement.ok = c.duckdb_prepare(self.handle, sql.ptr, &statement.handle) == c.DuckDBSuccess;
        return statement;
    }

    pub fn interrupt(self: *Connection) void {
        c.duckdb_interrupt(self.handle);
    }

    /// Splits `sql` into statements using DuckDB's parser. Returns the count;
    /// the statements themselves are reached through `Extracted.prepare`.
    pub fn extract(self: *Connection, sql: [:0]const u8) Extracted {
        var handle: c.duckdb_extracted_statements = null;
        const count = c.duckdb_extract_statements(self.handle, sql.ptr, &handle);
        return .{ .handle = handle, .count = @intCast(count), .connection = self.handle };
    }
};

pub const Statement = struct {
    handle: c.duckdb_prepared_statement,
    ok: bool,

    pub fn deinit(self: *Statement) void {
        c.duckdb_destroy_prepare(&self.handle);
    }

    pub fn kind(self: *Statement) c.duckdb_statement_type {
        return c.duckdb_prepared_statement_type(self.handle);
    }

    pub fn errorMessage(self: *Statement) []const u8 {
        const msg = c.duckdb_prepare_error(self.handle);
        return if (msg == null) "unknown error" else std.mem.span(msg);
    }

    pub fn execute(self: *Statement) Result {
        var raw: c.duckdb_result = undefined;
        const state = c.duckdb_execute_prepared(self.handle, &raw);
        return .{ .raw = raw, .ok = state == c.DuckDBSuccess };
    }
};

pub const Extracted = struct {
    handle: c.duckdb_extracted_statements,
    count: usize,
    connection: c.duckdb_connection,

    pub fn deinit(self: *Extracted) void {
        c.duckdb_destroy_extracted(&self.handle);
    }

    /// Prepares statement `index` from this extraction. Check `ok` on the result.
    pub fn prepare(self: *Extracted, index: usize) Statement {
        var statement: Statement = .{ .handle = null, .ok = false };
        statement.ok = c.duckdb_prepare_extracted_statement(self.connection, self.handle, @intCast(index), &statement.handle) == c.DuckDBSuccess;
        return statement;
    }

    pub fn errorMessage(self: *Extracted) []const u8 {
        const msg = c.duckdb_extract_statements_error(self.handle);
        return if (msg == null) "unknown parse error" else std.mem.span(msg);
    }
};

pub const Result = struct {
    raw: c.duckdb_result,
    ok: bool,

    pub fn deinit(self: *Result) void {
        c.duckdb_destroy_result(&self.raw);
    }

    pub fn errorMessage(self: *Result) []const u8 {
        const msg = c.duckdb_result_error(&self.raw);
        return if (msg == null) "unknown error" else std.mem.span(msg);
    }

    pub fn columnCount(self: *Result) usize {
        return @intCast(c.duckdb_column_count(&self.raw));
    }

    pub fn rowCount(self: *Result) usize {
        return @intCast(c.duckdb_row_count(&self.raw));
    }

    pub fn columnName(self: *Result, col: usize) []const u8 {
        return std.mem.span(c.duckdb_column_name(&self.raw, @intCast(col)));
    }

    /// Returns the cell as text (null for SQL NULL). The caller owns the bytes.
    pub fn valueText(self: *Result, allocator: std.mem.Allocator, col: usize, row: usize) !?[]u8 {
        if (c.duckdb_value_is_null(&self.raw, @intCast(col), @intCast(row))) return null;
        const text = c.duckdb_value_varchar(&self.raw, @intCast(col), @intCast(row));
        defer c.duckdb_free(text);
        return try allocator.dupe(u8, std.mem.span(text));
    }
};
