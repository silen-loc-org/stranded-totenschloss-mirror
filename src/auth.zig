//! Accounts, invites and browser sessions for the web UI.
//!
//! The admin account is defined by `ADMIN_USERNAME`/`ADMIN_PASSWORD` and is checked
//! against the environment on every login, so rotating the password is a restart with
//! a new value. Everyone else joins by redeeming a single-use invite created by an
//! admin. Users and invites are persisted as JSON under the storage directory; the
//! file is replaced atomically on every change.
//!
//! Passwords and invites are never stored in the clear: passwords use PBKDF2-HMAC-
//! SHA256 with a random per-user salt, and invites are stored as their SHA-256 hash.

const std = @import("std");
const config = @import("config.zig");

const log = std.log.scoped(.auth);

pub const session_cookie = "totenschloss_session";
pub const min_password_len = 8;
pub const max_password_len = 128;
pub const min_username_len = 3;
pub const max_username_len = 32;

const salt_len = 16;
const hash_len = 32;
const hash_rounds: u32 = 210_000;
const admin_salt = "totenschloss-admin";
const invite_code_bytes = 16;
const invite_id_bytes = 8;
const session_token_bytes = 32;
const max_auth_file_bytes = 1 << 20;

const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const Sha256 = std.crypto.hash.sha2.Sha256;
const pwhash = std.crypto.pwhash.pbkdf2;

/// A signed-in identity. `username` stays valid for the life of the process
/// (config memory or an append-only user list), or until the caller's arena ends.
pub const Principal = struct {
    username: []const u8,
    is_admin: bool,
};

pub const InviteView = struct {
    id: []const u8,
    created_by: []const u8,
    created_at: i64,
    expires_at: i64,
    used_by: ?[]const u8,
    /// "active", "used" or "expired".
    status: []const u8,
};

pub const CreatedInvite = struct {
    id: []const u8,
    code: []const u8,
    expires_at: i64,
};

const User = struct {
    username: []const u8,
    salt: [salt_len]u8,
    hash: [hash_len]u8,
    created_at: i64,
};

const Invite = struct {
    id: []const u8,
    code_hash: [hash_len]u8,
    created_by: []const u8,
    created_at: i64,
    expires_at: i64,
    used_by: ?[]const u8,
};

const StoredUser = struct {
    username: []const u8,
    salt: []const u8,
    hash: []const u8,
    created_at: i64 = 0,
};

const StoredInvite = struct {
    id: []const u8,
    code_hash: []const u8,
    created_by: []const u8,
    created_at: i64 = 0,
    expires_at: i64 = 0,
    used_by: ?[]const u8 = null,
};

const StoredFile = struct {
    version: u32 = 1,
    users: []const StoredUser = &.{},
    invites: []const StoredInvite = &.{},
};

pub fn validateUsername(name: []const u8) bool {
    if (name.len < min_username_len or name.len > max_username_len) return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '.') return false;
    }
    return true;
}

pub fn validatePassword(password: []const u8) bool {
    return password.len >= min_password_len and password.len <= max_password_len;
}

/// Persistent users and invites. All methods are safe to call from connection threads.
pub const Store = struct {
    allocator: std.mem.Allocator,
    mutex: std.Thread.Mutex = .{},
    path: []const u8,
    tmp_path: []const u8,
    /// Null when login is disabled.
    auth: ?config.WebAuth,
    users: std.ArrayList(User),
    invites: std.ArrayList(Invite),
    /// PBKDF2 of the admin password, also giving failed admin logins a deliberate cost.
    admin_hash: [hash_len]u8 = [_]u8{0} ** hash_len,

    pub fn init(allocator: std.mem.Allocator, auth_config: ?config.WebAuth, storage_dir: []const u8) !Store {
        const path = try std.fs.path.join(allocator, &.{ storage_dir, "auth.json" });
        const tmp_path = std.fmt.allocPrint(allocator, "{s}.tmp", .{path}) catch |err| {
            allocator.free(path);
            return err;
        };

        var store = Store{
            .allocator = allocator,
            .path = path,
            .tmp_path = tmp_path,
            .auth = auth_config,
            .users = std.ArrayList(User).init(allocator),
            .invites = std.ArrayList(Invite).init(allocator),
        };
        errdefer store.deinit();

        if (auth_config) |cfg| store.admin_hash = try hashPassword(cfg.admin_password, admin_salt);
        store.load() catch |err| {
            log.err("could not load {s}: {s}", .{ path, @errorName(err) });
            return err;
        };
        return store;
    }

    pub fn deinit(self: *Store) void {
        for (self.users.items) |user| self.allocator.free(user.username);
        self.users.deinit();
        for (self.invites.items) |invite| {
            self.allocator.free(invite.id);
            self.allocator.free(invite.created_by);
            if (invite.used_by) |used_by| self.allocator.free(used_by);
        }
        self.invites.deinit();
        self.allocator.free(self.path);
        self.allocator.free(self.tmp_path);
    }

    /// Checks the environment admin first, then stored users. Null means bad credentials.
    pub fn authenticate(self: *Store, username: []const u8, password: []const u8) !?Principal {
        if (self.auth) |cfg| {
            if (std.ascii.eqlIgnoreCase(username, cfg.admin_username)) {
                if (!try verifyPassword(password, admin_salt, self.admin_hash)) return null;
                return .{ .username = cfg.admin_username, .is_admin = true };
            }
        }

        self.mutex.lock();
        const snapshot = blk: {
            const user = self.findUserLocked(username) orelse {
                self.mutex.unlock();
                // Spend the same PBKDF2 time as a real check so response timing
                // does not reveal which usernames exist.
                _ = hashPassword(password, admin_salt) catch {};
                return null;
            };
            break :blk .{ .username = user.username, .salt = user.salt, .hash = user.hash };
        };
        self.mutex.unlock();

        if (!try verifyPassword(password, &snapshot.salt, snapshot.hash)) return null;
        return .{ .username = snapshot.username, .is_admin = false };
    }

    /// Redeems an invite and creates the account in one step.
    pub fn signupWithInvite(
        self: *Store,
        code: []const u8,
        username: []const u8,
        password: []const u8,
    ) !Principal {
        const name = std.mem.trim(u8, username, " \t\r\n");
        if (!validateUsername(name)) return error.InvalidUsername;
        if (!validatePassword(password)) return error.WeakPassword;

        const trimmed_code = std.mem.trim(u8, code, " \t\r\n");
        if (trimmed_code.len == 0) return error.InvalidInvite;
        var code_hash: [hash_len]u8 = undefined;
        Sha256.hash(trimmed_code, &code_hash, .{});

        // Hashing is deliberately slow, so do it before taking the lock.
        var salt: [salt_len]u8 = undefined;
        std.crypto.random.bytes(&salt);
        const hash = try hashPassword(password, &salt);
        const now = std.time.timestamp();

        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.usernameReservedLocked(name)) return error.UsernameTaken;
        const invite_index = self.findInviteLocked(code_hash, now) orelse return error.InvalidInvite;

        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);
        const owned_used_by = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_used_by);

        try self.users.append(.{
            .username = owned_name,
            .salt = salt,
            .hash = hash,
            .created_at = now,
        });
        const user_index = self.users.items.len - 1;
        const previous_used_by = self.invites.items[invite_index].used_by;
        self.invites.items[invite_index].used_by = owned_used_by;
        self.saveLocked() catch |err| {
            _ = self.users.pop();
            self.invites.items[invite_index].used_by = previous_used_by;
            return err;
        };

        return .{ .username = self.users.items[user_index].username, .is_admin = false };
    }

    /// Creates a single-use invite. The plaintext code is returned once and never stored.
    pub fn createInvite(
        self: *Store,
        allocator: std.mem.Allocator,
        created_by: []const u8,
        ttl_s: u64,
    ) !CreatedInvite {
        var code_raw: [invite_code_bytes]u8 = undefined;
        std.crypto.random.bytes(&code_raw);
        const code_hex = std.fmt.bytesToHex(code_raw, .lower);

        var id_raw: [invite_id_bytes]u8 = undefined;
        std.crypto.random.bytes(&id_raw);
        const id_hex = std.fmt.bytesToHex(id_raw, .lower);

        var code_hash: [hash_len]u8 = undefined;
        Sha256.hash(&code_hex, &code_hash, .{});

        const now = std.time.timestamp();

        const out_id = try allocator.dupe(u8, &id_hex);
        errdefer allocator.free(out_id);
        const out_code = try allocator.dupe(u8, &code_hex);
        errdefer allocator.free(out_code);

        self.mutex.lock();
        defer self.mutex.unlock();

        const stored_id = try self.allocator.dupe(u8, &id_hex);
        const stored_by = self.allocator.dupe(u8, created_by) catch |err| {
            self.allocator.free(stored_id);
            return err;
        };
        self.invites.append(.{
            .id = stored_id,
            .code_hash = code_hash,
            .created_by = stored_by,
            .created_at = now,
            .expires_at = deadline(now, ttl_s),
            .used_by = null,
        }) catch |err| {
            self.allocator.free(stored_id);
            self.allocator.free(stored_by);
            return err;
        };

        self.saveLocked() catch |err| {
            _ = self.invites.pop();
            self.allocator.free(stored_id);
            self.allocator.free(stored_by);
            return err;
        };

        return .{ .id = out_id, .code = out_code, .expires_at = deadline(now, ttl_s) };
    }

    pub fn listInvites(self: *Store, allocator: std.mem.Allocator) ![]InviteView {
        self.mutex.lock();
        defer self.mutex.unlock();

        const now = std.time.timestamp();
        const views = try allocator.alloc(InviteView, self.invites.items.len);
        for (self.invites.items, 0..) |invite, i| {
            views[i] = .{
                .id = try allocator.dupe(u8, invite.id),
                .created_by = try allocator.dupe(u8, invite.created_by),
                .created_at = invite.created_at,
                .expires_at = invite.expires_at,
                .used_by = if (invite.used_by) |used_by| try allocator.dupe(u8, used_by) else null,
                .status = if (invite.used_by != null)
                    "used"
                else if (invite.expires_at <= now)
                    "expired"
                else
                    "active",
            };
        }
        return views;
    }

    pub fn revokeInvite(self: *Store, id: []const u8) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        var index: ?usize = null;
        for (self.invites.items, 0..) |invite, i| {
            if (std.mem.eql(u8, invite.id, id)) {
                index = i;
                break;
            }
        }
        const i = index orelse return error.UnknownInvite;
        if (self.invites.items[i].used_by != null) return error.InviteUsed;

        const removed = self.invites.orderedRemove(i);
        self.saveLocked() catch |err| {
            self.invites.append(removed) catch {};
            return err;
        };
        self.allocator.free(removed.id);
        self.allocator.free(removed.created_by);
        if (removed.used_by) |used_by| self.allocator.free(used_by);
    }

    fn findUserLocked(self: *Store, username: []const u8) ?*User {
        for (self.users.items) |*user| {
            if (std.ascii.eqlIgnoreCase(user.username, username)) return user;
        }
        return null;
    }

    fn usernameReservedLocked(self: *Store, name: []const u8) bool {
        if (self.auth) |cfg| {
            if (std.ascii.eqlIgnoreCase(name, cfg.admin_username)) return true;
        }
        return self.findUserLocked(name) != null;
    }

    fn findInviteLocked(self: *Store, code_hash: [hash_len]u8, now: i64) ?usize {
        for (self.invites.items, 0..) |invite, i| {
            if (invite.used_by != null or invite.expires_at <= now) continue;
            if (std.crypto.timing_safe.eql([hash_len]u8, invite.code_hash, code_hash)) return i;
        }
        return null;
    }

    fn load(self: *Store) !void {
        const file = std.fs.cwd().openFile(self.path, .{}) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer file.close();

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try file.readToEndAlloc(a, max_auth_file_bytes);
        if (std.mem.trim(u8, body, " \t\r\n").len == 0) return;

        const doc = std.json.parseFromSliceLeaky(StoredFile, a, body, .{ .ignore_unknown_fields = true }) catch
            return error.InvalidAuthFile;

        for (doc.users) |stored| {
            const username = try self.allocator.dupe(u8, stored.username);
            const salt = decodeFixed(salt_len, stored.salt) catch |err| {
                self.allocator.free(username);
                return err;
            };
            const hash = decodeFixed(hash_len, stored.hash) catch |err| {
                self.allocator.free(username);
                return err;
            };
            self.users.append(.{
                .username = username,
                .salt = salt,
                .hash = hash,
                .created_at = stored.created_at,
            }) catch |err| {
                self.allocator.free(username);
                return err;
            };
        }

        for (doc.invites) |stored| {
            const id = try self.allocator.dupe(u8, stored.id);
            const created_by = self.allocator.dupe(u8, stored.created_by) catch |err| {
                self.allocator.free(id);
                return err;
            };
            const used_by = if (stored.used_by) |used_by| self.allocator.dupe(u8, used_by) catch |err| {
                self.allocator.free(id);
                self.allocator.free(created_by);
                return err;
            } else null;
            const code_hash = decodeFixed(hash_len, stored.code_hash) catch |err| {
                self.allocator.free(id);
                self.allocator.free(created_by);
                if (used_by) |u| self.allocator.free(u);
                return err;
            };
            self.invites.append(.{
                .id = id,
                .code_hash = code_hash,
                .created_by = created_by,
                .created_at = stored.created_at,
                .expires_at = stored.expires_at,
                .used_by = used_by,
            }) catch |err| {
                self.allocator.free(id);
                self.allocator.free(created_by);
                if (used_by) |u| self.allocator.free(u);
                return err;
            };
        }
    }

    /// Must be called with the mutex held.
    fn saveLocked(self: *Store) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const stored_users = try a.alloc(StoredUser, self.users.items.len);
        for (self.users.items, 0..) |user, i| {
            const salt_hex = std.fmt.bytesToHex(user.salt, .lower);
            const hash_hex = std.fmt.bytesToHex(user.hash, .lower);
            stored_users[i] = .{
                .username = user.username,
                .salt = try a.dupe(u8, &salt_hex),
                .hash = try a.dupe(u8, &hash_hex),
                .created_at = user.created_at,
            };
        }

        const stored_invites = try a.alloc(StoredInvite, self.invites.items.len);
        for (self.invites.items, 0..) |invite, i| {
            const code_hash_hex = std.fmt.bytesToHex(invite.code_hash, .lower);
            stored_invites[i] = .{
                .id = invite.id,
                .code_hash = try a.dupe(u8, &code_hash_hex),
                .created_by = invite.created_by,
                .created_at = invite.created_at,
                .expires_at = invite.expires_at,
                .used_by = invite.used_by,
            };
        }

        const json = try std.json.stringifyAlloc(a, StoredFile{
            .users = stored_users,
            .invites = stored_invites,
        }, .{ .whitespace = .indent_2 });

        var file = try std.fs.cwd().createFile(self.tmp_path, .{ .truncate = true, .mode = 0o600 });
        defer file.close();
        try file.writeAll(json);
        try file.sync();
        try std.fs.cwd().rename(self.tmp_path, self.path);
    }
};

/// In-memory browser sessions. Tokens are random 256-bit values and only live in
/// this process, so a restart signs everyone out.
pub const Sessions = struct {
    allocator: std.mem.Allocator,
    mutex: std.Thread.Mutex = .{},
    entries: std.StringHashMap(Session),

    const Session = struct {
        username: []const u8,
        is_admin: bool,
        expires_at: i64,
    };

    pub fn init(allocator: std.mem.Allocator) Sessions {
        return .{ .allocator = allocator, .entries = std.StringHashMap(Session).init(allocator) };
    }

    pub fn deinit(self: *Sessions) void {
        var it = self.entries.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.username);
        }
        self.entries.deinit();
    }

    /// Returns a token owned by the session store. Do not free it.
    pub fn create(self: *Sessions, ttl_s: u64, principal: Principal) ![]const u8 {
        var raw: [session_token_bytes]u8 = undefined;
        std.crypto.random.bytes(&raw);
        const hex = std.fmt.bytesToHex(raw, .lower);
        const token = try self.allocator.dupe(u8, &hex);
        errdefer self.allocator.free(token);
        const username = try self.allocator.dupe(u8, principal.username);
        errdefer self.allocator.free(username);

        self.mutex.lock();
        defer self.mutex.unlock();
        const now = std.time.timestamp();
        self.pruneLocked(now);
        try self.entries.putNoClobber(token, .{
            .username = username,
            .is_admin = principal.is_admin,
            .expires_at = deadline(now, ttl_s),
        });
        return token;
    }

    /// Copies the username into `allocator` so the caller can use it outside the lock.
    pub fn get(self: *Sessions, allocator: std.mem.Allocator, token: []const u8) !?Principal {
        self.mutex.lock();
        defer self.mutex.unlock();

        const session = self.entries.get(token) orelse return null;
        if (session.expires_at <= std.time.timestamp()) {
            if (self.entries.fetchRemove(token)) |removed| {
                self.allocator.free(removed.key);
                self.allocator.free(removed.value.username);
            }
            return null;
        }

        const username = try allocator.dupe(u8, session.username);
        return .{ .username = username, .is_admin = session.is_admin };
    }

    pub fn destroy(self: *Sessions, token: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.entries.fetchRemove(token)) |removed| {
            self.allocator.free(removed.key);
            self.allocator.free(removed.value.username);
        }
    }

    fn pruneLocked(self: *Sessions, now: i64) void {
        var expired = std.ArrayList([]const u8).init(self.allocator);
        defer expired.deinit();

        var it = self.entries.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.expires_at <= now) expired.append(entry.key_ptr.*) catch return;
        }
        for (expired.items) |token| {
            if (self.entries.fetchRemove(token)) |removed| {
                self.allocator.free(removed.key);
                self.allocator.free(removed.value.username);
            }
        }
    }
};

/// The complete auth state owned by the server: configuration, accounts, sessions.
pub const State = struct {
    config: ?config.WebAuth,
    store: Store,
    sessions: Sessions,

    pub fn init(
        allocator: std.mem.Allocator,
        auth_config: ?config.WebAuth,
        storage_dir: []const u8,
    ) !State {
        return .{
            .config = auth_config,
            .store = try Store.init(allocator, auth_config, storage_dir),
            .sessions = Sessions.init(allocator),
        };
    }

    pub fn deinit(self: *State) void {
        self.store.deinit();
        self.sessions.deinit();
    }

    pub fn enabled(self: *const State) bool {
        return self.config != null;
    }
};

fn hashPassword(password: []const u8, salt: []const u8) ![hash_len]u8 {
    var hash: [hash_len]u8 = undefined;
    try pwhash(&hash, password, salt, hash_rounds, HmacSha256);
    return hash;
}

fn verifyPassword(password: []const u8, salt: []const u8, expected: [hash_len]u8) !bool {
    const actual = try hashPassword(password, salt);
    return std.crypto.timing_safe.eql([hash_len]u8, actual, expected);
}

fn deadline(now: i64, ttl_s: u64) i64 {
    const ttl: i64 = std.math.cast(i64, ttl_s) orelse std.math.maxInt(i64);
    return std.math.add(i64, now, ttl) catch std.math.maxInt(i64);
}

fn decodeFixed(comptime n: usize, text: []const u8) ![n]u8 {
    if (text.len != n * 2) return error.InvalidAuthFile;
    var out: [n]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch return error.InvalidAuthFile;
    return out;
}

test "username and password validation" {
    try std.testing.expect(validateUsername("player-one"));
    try std.testing.expect(validateUsername("a.b_c"));
    try std.testing.expect(!validateUsername("ab"));
    try std.testing.expect(!validateUsername("has space"));
    try std.testing.expect(!validateUsername("emoji🙂"));
    try std.testing.expect(!validatePassword("short"));
    try std.testing.expect(validatePassword("long enough"));
}

test "admin login, invite signup, persistence and sessions" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const storage_dir = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(storage_dir);

    const auth_config = config.WebAuth{
        .admin_username = "admin",
        .admin_password = "correct horse battery",
        .session_ttl_s = 3600,
        .invite_ttl_s = 3600,
        .cookie_secure = false,
    };

    var state = try State.init(allocator, auth_config, storage_dir);
    defer state.deinit();

    const admin = (try state.store.authenticate("admin", "correct horse battery")).?;
    try std.testing.expect(admin.is_admin);
    try std.testing.expectEqualStrings("admin", admin.username);
    try std.testing.expect((try state.store.authenticate("admin", "wrong password")) == null);
    try std.testing.expect((try state.store.authenticate("nobody", "whatever!")) == null);

    const invite = try state.store.createInvite(allocator, "admin", 3600);
    defer allocator.free(invite.id);
    defer allocator.free(invite.code);
    try std.testing.expectEqual(@as(usize, 32), invite.code.len);

    const player = try state.store.signupWithInvite(invite.code, "player-one", "hunter2!!");
    try std.testing.expect(!player.is_admin);
    try std.testing.expectEqualStrings("player-one", player.username);

    // The invite is single-use.
    try std.testing.expectError(
        error.InvalidInvite,
        state.store.signupWithInvite(invite.code, "other-player", "hunter2!!"),
    );
    // Names are unique case-insensitively, and the admin name is reserved.
    const second = try state.store.createInvite(allocator, "admin", 3600);
    defer allocator.free(second.id);
    defer allocator.free(second.code);
    try std.testing.expectError(
        error.UsernameTaken,
        state.store.signupWithInvite(second.code, "Player-One", "hunter2!!"),
    );
    try std.testing.expectError(
        error.UsernameTaken,
        state.store.signupWithInvite(second.code, "ADMIN", "hunter2!!"),
    );

    const views = try state.store.listInvites(allocator);
    defer {
        for (views) |view| {
            allocator.free(view.id);
            allocator.free(view.created_by);
            if (view.used_by) |used_by| allocator.free(used_by);
        }
        allocator.free(views);
    }
    try std.testing.expectEqual(@as(usize, 2), views.len);
    try std.testing.expectEqualStrings("used", views[0].status);
    try std.testing.expectEqualStrings("active", views[1].status);

    // Sessions resolve back to the principal.
    const token = try state.sessions.create(3600, player);
    const from_session = (try state.sessions.get(allocator, token)).?;
    defer allocator.free(from_session.username);
    try std.testing.expectEqualStrings("player-one", from_session.username);
    try std.testing.expect(!from_session.is_admin);
    state.sessions.destroy(token);
    try std.testing.expect((try state.sessions.get(allocator, token)) == null);

    // Accounts survive a restart (sessions do not).
    state.deinit();
    state = try State.init(allocator, auth_config, storage_dir);
    const again = (try state.store.authenticate("player-one", "hunter2!!")).?;
    try std.testing.expectEqualStrings("player-one", again.username);
    try std.testing.expect((try state.store.authenticate("player-one", "wrong password")) == null);
}

test "expired and revoked invites are rejected" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const storage_dir = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(storage_dir);

    var state = try State.init(allocator, null, storage_dir);
    defer state.deinit();

    const expired = try state.store.createInvite(allocator, "admin", 0);
    defer allocator.free(expired.id);
    defer allocator.free(expired.code);
    try std.testing.expectError(
        error.InvalidInvite,
        state.store.signupWithInvite(expired.code, "late-player", "hunter2!!"),
    );

    const revoked = try state.store.createInvite(allocator, "admin", 3600);
    defer allocator.free(revoked.id);
    defer allocator.free(revoked.code);
    try state.store.revokeInvite(revoked.id);
    try std.testing.expectError(
        error.InvalidInvite,
        state.store.signupWithInvite(revoked.code, "revoked-player", "hunter2!!"),
    );
}

fn freeInviteViews(allocator: std.mem.Allocator, views: []InviteView) void {
    for (views) |view| {
        allocator.free(view.id);
        allocator.free(view.created_by);
        if (view.used_by) |used_by| allocator.free(used_by);
    }
    allocator.free(views);
}

test "validation boundaries" {
    try std.testing.expect(!validateUsername("ab"));
    try std.testing.expect(validateUsername("abc"));
    try std.testing.expect(validateUsername("a" ** 32));
    try std.testing.expect(!validateUsername("a" ** 33));
    try std.testing.expect(validateUsername("a.b-c_9"));
    try std.testing.expect(validatePassword("12345678"));
    try std.testing.expect(!validatePassword("1234567"));
    try std.testing.expect(validatePassword("x" ** 128));
    try std.testing.expect(!validatePassword("x" ** 129));
}

test "sessions expire and are pruned" {
    const allocator = std.testing.allocator;
    var sessions = Sessions.init(allocator);
    defer sessions.deinit();

    const principal = Principal{ .username = "player-one", .is_admin = false };
    const expired = try sessions.create(0, principal);
    try std.testing.expect((try sessions.get(allocator, expired)) == null);
    try std.testing.expectEqual(@as(usize, 0), sessions.entries.count());

    const live = try sessions.create(3600, principal);
    const found = (try sessions.get(allocator, live)).?;
    defer allocator.free(found.username);
    try std.testing.expectEqualStrings("player-one", found.username);
    try std.testing.expect(!found.is_admin);

    // Creating a session prunes the entries that expired in the meantime.
    const second = try sessions.create(0, principal);
    try std.testing.expect((try sessions.get(allocator, second)) == null);
    sessions.destroy(live);
    try std.testing.expectEqual(@as(usize, 0), sessions.entries.count());
    sessions.destroy("never-issued");
}

test "revoking unknown and used invites fails" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const storage_dir = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(storage_dir);

    var store = try Store.init(allocator, null, storage_dir);
    defer store.deinit();

    try std.testing.expectError(error.UnknownInvite, store.revokeInvite("missing"));
    try std.testing.expectError(error.UnknownInvite, store.revokeInvite(""));

    const invite = try store.createInvite(allocator, "admin", 3600);
    defer allocator.free(invite.id);
    defer allocator.free(invite.code);
    _ = try store.signupWithInvite(invite.code, "player-one", "hunter2!!");
    try std.testing.expectError(error.InviteUsed, store.revokeInvite(invite.id));
}

test "the invite list reports expired invites" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const storage_dir = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(storage_dir);

    var store = try Store.init(allocator, null, storage_dir);
    defer store.deinit();

    const invite = try store.createInvite(allocator, "admin", 0);
    defer allocator.free(invite.id);
    defer allocator.free(invite.code);

    const views = try store.listInvites(allocator);
    defer freeInviteViews(allocator, views);
    try std.testing.expectEqual(@as(usize, 1), views.len);
    try std.testing.expectEqualStrings("expired", views[0].status);
    try std.testing.expectEqualStrings("admin", views[0].created_by);
    try std.testing.expect(views[0].used_by == null);
}

test "signup trims the username and invite code, and admin names are case-insensitive" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const storage_dir = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(storage_dir);

    const auth_config = config.WebAuth{
        .admin_username = "admin",
        .admin_password = "correct horse battery",
        .session_ttl_s = 3600,
        .invite_ttl_s = 3600,
        .cookie_secure = false,
    };
    var store = try Store.init(allocator, auth_config, storage_dir);
    defer store.deinit();

    const admin = (try store.authenticate("ADMIN", "correct horse battery")).?;
    try std.testing.expect(admin.is_admin);
    try std.testing.expectEqualStrings("admin", admin.username);

    const invite = try store.createInvite(allocator, "admin", 3600);
    defer allocator.free(invite.id);
    defer allocator.free(invite.code);
    const padded_code = try std.fmt.allocPrint(allocator, "  {s}  ", .{invite.code});
    defer allocator.free(padded_code);
    const player = try store.signupWithInvite(padded_code, "  player-one  ", "hunter2!!");
    try std.testing.expectEqualStrings("player-one", player.username);

    // The plaintext password and invite code never reach the file.
    const body = try std.fs.cwd().readFileAlloc(allocator, store.path, max_auth_file_bytes);
    defer allocator.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "hunter2!!") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, invite.code) == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "player-one") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, invite.id) != null);
}

test "a corrupt auth file is rejected instead of trusted" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const storage_dir = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(storage_dir);

    var store = try Store.init(allocator, null, storage_dir);
    defer store.deinit();

    try tmp.dir.writeFile(.{ .sub_path = "auth.json", .data = "not json" });
    try std.testing.expectError(error.InvalidAuthFile, store.load());

    try tmp.dir.writeFile(.{
        .sub_path = "auth.json",
        .data = "{\"version\":1,\"users\":[{\"username\":\"x\",\"salt\":\"00\",\"hash\":\"00\"}]}",
    });
    try std.testing.expectError(error.InvalidAuthFile, store.load());
}

test "an empty auth file is treated as a fresh store" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const storage_dir = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(storage_dir);

    try tmp.dir.writeFile(.{ .sub_path = "auth.json", .data = "  \n" });
    var state = try State.init(allocator, null, storage_dir);
    defer state.deinit();
    try std.testing.expect(!state.enabled());
    try std.testing.expect(state.store.users.items.len == 0);
    try std.testing.expect((try state.store.authenticate("nobody", "hunter2!!")) == null);
}
