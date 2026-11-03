//! Decides whether a piece of SQL may run against the lake. DuckDB's own parser
//! turns the text into a JSON AST, and the walk below only accepts a single
//! SELECT that reads base tables from the `lake` catalog. Table functions
//! (read_csv, glob, query, ...) are rejected wholesale, and a few scalar functions
//! that expose process state are denied by name.
//!
//! This is the first layer. The session also disables local file access and
//! locks the configuration, so a missed case still cannot read the host.

const std = @import("std");
const duckdb = @import("duckdb.zig");

const allowed_schema = "lake";
const denied_functions = [_][]const u8{ "getenv", "current_setting", "query", "query_table" };

/// Returns null when `sql` is one read-only SELECT over the lake. Otherwise returns a
/// message that is fine to show to the user and to the model. Strings live in `allocator`.
pub fn check(allocator: std.mem.Allocator, connection: *duckdb.Connection, sql: []const u8) !?[]const u8 {
    var result = try connection.queryWithText("SELECT json_serialize_sql(?)", sql);
    defer result.deinit();
    if (!result.ok) return "could not parse the query";

    const json_text = (try result.valueText(allocator, 0, 0)) orelse return "could not parse the query";
    const root = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json_text, .{});
    const root_object = switch (root) {
        .object => |object| object,
        else => return "could not parse the query",
    };

    if (boolField(root_object, "error") orelse true) {
        return stringField(root_object, "error_message") orelse "syntax error";
    }

    const statements = switch (root_object.get("statements") orelse return "could not parse the query") {
        .array => |array| array.items,
        else => return "could not parse the query",
    };
    if (statements.len != 1) return "exactly one SQL statement is allowed";

    const statement = switch (statements[0]) {
        .object => |object| object,
        else => return "could not parse the query",
    };
    const node = switch (statement.get("node") orelse return "could not parse the query") {
        .object => |object| object,
        else => return "could not parse the query",
    };
    const node_type = stringField(node, "type") orelse "";
    if (!std.mem.eql(u8, node_type, "SELECT_NODE") and !std.mem.eql(u8, node_type, "SET_OPERATION_NODE")) {
        return "only SELECT queries are allowed";
    }

    if (findRejection(root)) |reason| return reason;
    if (findUnboundedMatchScan(root)) |reason| return reason;
    return null;
}

const match_table_message = "lake.match_player holds the whole match history (hundreds of GB); " ++
    "add a start_time or match_id filter, for example start_time > now() - INTERVAL 1 DAY";
const match_view_message = "match_player_latest reads the whole match history; " ++
    "add a start_time or match_id filter, or query lake.match_player with a recent start_time window";

/// The match tables are hundreds of GB and spread over remote parquet files. A scan
/// without a start_time/match_id filter makes DuckDB download everything, even for a
/// LIMIT; the watchdog cannot interrupt those HTTP reads fast enough to save the
/// request. Reject the shape with advice the model can follow.
fn findUnboundedMatchScan(value: std.json.Value) ?[]const u8 {
    switch (value) {
        .array => |array| {
            for (array.items) |item| {
                if (findUnboundedMatchScan(item)) |reason| return reason;
            }
        },
        .object => |object| {
            if (stringField(object, "type")) |node_type| {
                if (std.mem.eql(u8, node_type, "SELECT_NODE") and !nodeHasRangeFilter(object)) {
                    if (fromReferencesTable(object, "match_player_latest")) return match_view_message;
                    if (fromReferencesTable(object, "match_player") and !isBoundedSelect(object)) return match_table_message;
                }
            }
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                if (findUnboundedMatchScan(entry.value_ptr.*)) |reason| return reason;
            }
        },
        else => {},
    }
    return null;
}

fn fromReferencesTable(object: std.json.ObjectMap, table: []const u8) bool {
    const from = object.get("from_table") orelse return false;
    return referencesTable(from, table);
}

fn nodeHasRangeFilter(object: std.json.ObjectMap) bool {
    for ([_][]const u8{ "where_clause", "having", "qualify" }) |key| {
        const value = object.get(key) orelse continue;
        if (referencesRangeColumn(value)) return true;
    }
    return false;
}

/// Only a bare aggregate is safe on the whole table; DuckLake answers those from
/// file metadata. LIMIT does not help because DuckDB still opens every data file.
fn isBoundedSelect(object: std.json.ObjectMap) bool {
    if (arrayLen(object.get("group_expressions")) != 0) return false;
    if (arrayLen(object.get("group_sets")) != 0) return false;
    // GROUP BY ALL serializes as an empty group list plus FORCE_AGGREGATES.
    if (stringField(object, "aggregate_handling")) |handling| {
        if (std.mem.eql(u8, handling, "FORCE_AGGREGATES")) return false;
    }
    for ([_][]const u8{ "where_clause", "having", "qualify" }) |key| {
        switch (object.get(key) orelse .null) {
            .null => {},
            else => return false,
        }
    }

    if (object.get("modifiers")) |modifiers| {
        switch (modifiers) {
            .array => |array| {
                for (array.items) |modifier| {
                    const modifier_object = switch (modifier) {
                        .object => |value| value,
                        else => continue,
                    };
                    const modifier_type = stringField(modifier_object, "type") orelse continue;
                    if (std.mem.eql(u8, modifier_type, "DISTINCT_MODIFIER") or
                        std.mem.eql(u8, modifier_type, "ORDER_MODIFIER"))
                    {
                        // DISTINCT and ORDER BY need every row before they can answer.
                        return false;
                    }
                }
            },
            else => {},
        }
    }

    return aggregateOnlySelect(object);
}

fn aggregateOnlySelect(object: std.json.ObjectMap) bool {
    const select_list = switch (object.get("select_list") orelse return false) {
        .array => |array| array.items,
        else => return false,
    };
    if (select_list.len == 0) return false;
    for (select_list) |item| {
        if (!isAggregateFunction(item)) return false;
    }
    return true;
}

fn isAggregateFunction(value: std.json.Value) bool {
    const object = switch (value) {
        .object => |object| object,
        else => return false,
    };
    if (!std.mem.eql(u8, stringField(object, "type") orelse return false, "FUNCTION")) return false;
    switch (object.get("distinct") orelse std.json.Value{ .bool = false }) {
        .bool => |flag| if (flag) return false,
        else => {},
    }
    switch (object.get("filter") orelse .null) {
        .null => {},
        else => return false,
    }
    const name = stringField(object, "function_name") orelse return false;
    // Only these are answered from DuckLake file metadata without reading rows.
    const aggregates = [_][]const u8{ "count_star", "min", "max" };
    for (aggregates) |aggregate| {
        if (std.ascii.eqlIgnoreCase(name, aggregate)) return true;
    }
    return false;
}

fn arrayLen(value: ?std.json.Value) usize {
    const actual = value orelse return 0;
    return switch (actual) {
        .array => |array| array.items.len,
        else => 0,
    };
}

fn referencesTable(value: std.json.Value, table: []const u8) bool {
    switch (value) {
        .array => |array| {
            for (array.items) |item| {
                if (referencesTable(item, table)) return true;
            }
        },
        .object => |object| {
            if (stringField(object, "type")) |node_type| {
                if (std.mem.eql(u8, node_type, "BASE_TABLE")) {
                    if (stringField(object, "table_name")) |name| {
                        if (std.mem.eql(u8, name, table)) return true;
                    }
                }
            }
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                if (referencesTable(entry.value_ptr.*, table)) return true;
            }
        },
        else => {},
    }
    return false;
}

fn referencesRangeColumn(value: std.json.Value) bool {
    switch (value) {
        .array => |array| {
            for (array.items) |item| {
                if (referencesRangeColumn(item)) return true;
            }
        },
        .object => |object| {
            if (stringField(object, "type")) |node_type| {
                if (std.mem.eql(u8, node_type, "COLUMN_REF")) {
                    const names = switch (object.get("column_names") orelse return false) {
                        .array => |array| array.items,
                        else => return false,
                    };
                    if (names.len == 0) return false;
                    const column = switch (names[names.len - 1]) {
                        .string => |text| text,
                        else => return false,
                    };
                    if (std.mem.eql(u8, column, "start_time") or std.mem.eql(u8, column, "match_id")) return true;
                }
            }
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                if (referencesRangeColumn(entry.value_ptr.*)) return true;
            }
        },
        else => {},
    }
    return false;
}

fn findRejection(value: std.json.Value) ?[]const u8 {
    switch (value) {
        .array => |array| {
            for (array.items) |item| {
                if (findRejection(item)) |reason| return reason;
            }
        },
        .object => |object| {
            if (stringField(object, "type")) |node_type| {
                if (std.mem.eql(u8, node_type, "TABLE_FUNCTION")) {
                    return "table functions are not allowed; query lake.<table> directly";
                }
                if (std.mem.eql(u8, node_type, "BASE_TABLE")) {
                    const catalog = stringField(object, "catalog_name") orelse "";
                    const schema = stringField(object, "schema_name") orelse "";
                    const table = stringField(object, "table_name") orelse "";
                    if (catalog.len != 0 or (schema.len != 0 and !std.mem.eql(u8, schema, allowed_schema))) {
                        return "only tables in the lake catalog can be queried";
                    }
                    // Unqualified names are CTE references, or replacement scans of a path or URL
                    // such as FROM 'https://...'. Only plain identifiers are allowed here.
                    if (schema.len == 0 and !isIdentifier(table)) {
                        return "table references must be lake.<table> or a CTE name";
                    }
                }
            }
            if (stringField(object, "function_name")) |name| {
                for (denied_functions) |denied| {
                    if (std.ascii.eqlIgnoreCase(name, denied)) return "that function is not allowed";
                }
            }
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                if (findRejection(entry.value_ptr.*)) |reason| return reason;
            }
        },
        else => {},
    }
    return null;
}

fn isIdentifier(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |char| {
        if (!std.ascii.isAlphanumeric(char) and char != '_') return false;
    }
    return true;
}

fn stringField(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    return switch (object.get(key) orelse return null) {
        .string => |text| text,
        else => null,
    };
}

fn boolField(object: std.json.ObjectMap, key: []const u8) ?bool {
    return switch (object.get(key) orelse return null) {
        .bool => |flag| flag,
        else => null,
    };
}

fn expectAccepted(sql: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var db = try duckdb.Database.openMemory("/tmp", "/tmp");
    defer db.close();
    var connection = try duckdb.Connection.connect(&db);
    defer connection.disconnect();
    const reason = try check(arena.allocator(), &connection, sql);
    if (reason) |text| {
        std.debug.print("expected accept for {s}, got: {s}\n", .{ sql, text });
        return error.TestUnexpectedResult;
    }
}

fn expectRejected(sql: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var db = try duckdb.Database.openMemory("/tmp", "/tmp");
    defer db.close();
    var connection = try duckdb.Connection.connect(&db);
    defer connection.disconnect();
    if (try check(arena.allocator(), &connection, sql) == null) {
        std.debug.print("expected rejection for {s}\n", .{sql});
        return error.TestUnexpectedResult;
    }
}

test "accepts single read-only selects over the lake" {
    try expectAccepted("SELECT 1");
    try expectAccepted("WITH t AS (SELECT 1 AS x) SELECT x FROM t");
    try expectAccepted("SELECT hero_id, count(*) FROM lake.match_player WHERE start_time > now() - INTERVAL 1 DAY GROUP BY ALL");
    try expectAccepted("SELECT * FROM lake.leaderboard UNION ALL SELECT * FROM lake.leaderboard");
}

test "rejects statements that are not a single select" {
    try expectRejected("DROP TABLE lake.leaderboard");
    try expectRejected("SELECT 1; SELECT 2");
    try expectRejected("INSERT INTO lake.leaderboard SELECT * FROM lake.leaderboard");
    try expectRejected("ATTACH '/tmp/x.duckdb' AS x");
    try expectRejected("SET enable_external_access = true");
    try expectRejected("SELECT 1 FROM");
}

test "rejects table functions and tables outside the lake" {
    try expectRejected("SELECT * FROM read_csv('/etc/passwd')");
    try expectRejected("SELECT * FROM 'https://example.com/x.csv'");
    try expectRejected("SELECT * FROM 'x.csv'");
    try expectRejected("SELECT * FROM information_schema.tables");
    try expectRejected("SELECT * FROM memory.main.x");
    try expectRejected("SELECT * FROM __ducklake_metadata_lake.ducklake_snapshot");
}

test "rejects denied scalar functions" {
    try expectRejected("SELECT getenv('ANTHROPIC_API_KEY')");
    try expectRejected("SELECT current_setting('home_directory')");
}

test "requires a range filter on the full-history match view" {
    try expectRejected("SELECT * FROM lake.match_player_latest");
    try expectRejected("SELECT * FROM lake.match_player_latest LIMIT 3");
    try expectRejected("SELECT * FROM lake.match_player_latest WHERE account_id = 42");
    try expectAccepted("SELECT * FROM lake.match_player_latest WHERE start_time > now() - INTERVAL 1 DAY");
    try expectAccepted("SELECT * FROM lake.match_player_latest WHERE match_id = 42");
}

test "rejects broad scans of the huge match table but allows cheap shapes" {
    try expectRejected("SELECT hero_id, count(*) FROM lake.match_player GROUP BY ALL");
    try expectRejected("SELECT hero_id, count(*) FROM lake.match_player GROUP BY ALL LIMIT 10");
    try expectRejected("SELECT DISTINCT hero_id FROM lake.match_player");
    try expectRejected("SELECT * FROM lake.match_player WHERE account_id = 42");
    try expectRejected("SELECT * FROM lake.match_player ORDER BY start_time DESC LIMIT 20");
    try expectRejected("SELECT * FROM lake.match_player LIMIT 3");
    try expectRejected("SELECT sum(kills) FROM lake.match_player");
    try expectRejected("SELECT count(*) FILTER (WHERE won) FROM lake.match_player");
    try expectRejected("SELECT count(*) FROM lake.match_player WHERE won");
    try expectAccepted("SELECT hero_id, count(*) FROM lake.match_player WHERE start_time > now() - INTERVAL 1 DAY GROUP BY ALL");
    try expectAccepted("SELECT count(*) FROM lake.match_player");
    try expectAccepted("SELECT min(start_time), max(start_time) FROM lake.match_player");
    try expectAccepted("SELECT * FROM lake.match_player WHERE start_time > now() - INTERVAL 1 DAY LIMIT 3");
}
