const std = @import("std");
const sqlite = @import("sqlite.zig");
const ids = @import("ids.zig");

fn writeJsonStringList(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try buf.append(allocator, '"');
    for (s) |c| {
        switch (c) {
            '"' => try buf.appendSlice(allocator, "\\\""),
            '\\' => try buf.appendSlice(allocator, "\\\\"),
            '\n' => try buf.appendSlice(allocator, "\\n"),
            '\r' => try buf.appendSlice(allocator, "\\r"),
            '\t' => try buf.appendSlice(allocator, "\\t"),
            else => {
                if (c < 0x20) {
                    try buf.print(allocator, "\\u{x:0>4}", .{c});
                } else {
                    try buf.append(allocator, c);
                }
            },
        }
    }
    try buf.append(allocator, '"');
}

pub const StoreError = error{
    StoreNotFound,
    MessageNotFound,
    MessageIdAmbiguous,
    DatabaseBusy,
} || sqlite.Error;

pub const Message = struct {
    id: []const u8,
    from: []const u8,
    to: []const u8,
    subject: []const u8,
    body: []const u8,
    thread_id: []const u8,
    status: []const u8,
    created_at: i64,

    pub fn deinit(self: *Message, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.from);
        allocator.free(self.to);
        allocator.free(self.subject);
        allocator.free(self.body);
        allocator.free(self.thread_id);
        allocator.free(self.status);
    }
};

pub const Store = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    db: *sqlite.c.sqlite3,
    store_dir: []const u8,
    jsonl_path: []const u8,
    ulid: ids.Generator,

    pub fn open(allocator: std.mem.Allocator, io: std.Io, store_dir: []const u8) !Store {
        const db_path = try std.fs.path.join(allocator, &.{ store_dir, "messages.db" });
        defer allocator.free(db_path);
        const jsonl_path = try std.fs.path.join(allocator, &.{ store_dir, "messages.jsonl" });
        errdefer allocator.free(jsonl_path);

        const db_path_z = try allocator.dupeZ(u8, db_path);
        defer allocator.free(db_path_z);

        const db = try sqlite.open(db_path_z);
        errdefer sqlite.close(db);

        var store = Store{
            .allocator = allocator,
            .io = io,
            .db = db,
            .store_dir = try allocator.dupe(u8, store_dir),
            .jsonl_path = jsonl_path,
            .ulid = ids.Generator.init(ids.seedFromTime(io)),
        };
        errdefer allocator.free(store.store_dir);

        try store.setPragmas();
        try store.ensureSchema();
        try store.importIfNeeded();
        return store;
    }

    pub fn deinit(self: *Store) void {
        sqlite.close(self.db);
        self.allocator.free(self.store_dir);
        self.allocator.free(self.jsonl_path);
    }

    fn setPragmas(self: *Store) !void {
        // Set busy_timeout first so every subsequent statement — including
        // PRAGMA journal_mode=WAL, which can contend with concurrent writers
        // when many processes race to open a fresh store — inherits the wait.
        try sqlite.exec(self.db, "PRAGMA busy_timeout=30000;");
        try sqlite.exec(self.db, "PRAGMA journal_mode=WAL;");
        try sqlite.exec(self.db, "PRAGMA synchronous=NORMAL;");
        try sqlite.exec(self.db, "PRAGMA foreign_keys=ON;");
    }

    fn ensureSchema(self: *Store) !void {
        try sqlite.exec(self.db,
            \\CREATE TABLE IF NOT EXISTS messages (
            \\  id TEXT PRIMARY KEY,
            \\  sender TEXT NOT NULL,
            \\  recipient TEXT NOT NULL,
            \\  subject TEXT NOT NULL,
            \\  body TEXT NOT NULL,
            \\  thread_id TEXT NOT NULL,
            \\  status TEXT NOT NULL DEFAULT 'unread',
            \\  created_at INTEGER NOT NULL
            \\);
        );
        sqlite.exec(self.db, "CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(subject, body);") catch {};
        try sqlite.exec(self.db, "CREATE INDEX IF NOT EXISTS idx_messages_recipient ON messages(recipient);");
        try sqlite.exec(self.db, "CREATE INDEX IF NOT EXISTS idx_messages_sender ON messages(sender);");
        try sqlite.exec(self.db, "CREATE INDEX IF NOT EXISTS idx_messages_thread ON messages(thread_id);");
        try sqlite.exec(self.db, "CREATE INDEX IF NOT EXISTS idx_messages_status ON messages(status);");
        try sqlite.exec(self.db, "CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);");
    }

    fn setMeta(self: *Store, key: []const u8, value: []const u8) !void {
        const stmt = try sqlite.prepare(self.db, "INSERT OR REPLACE INTO meta(key, value) VALUES (?, ?);");
        defer sqlite.finalize(stmt);
        try sqlite.bindText(stmt, 1, key);
        try sqlite.bindText(stmt, 2, value);
        _ = try sqlite.step(stmt);
    }

    fn getMeta(self: *Store, key: []const u8) !?[]const u8 {
        const stmt = try sqlite.prepare(self.db, "SELECT value FROM meta WHERE key = ?;");
        defer sqlite.finalize(stmt);
        try sqlite.bindText(stmt, 1, key);
        if (try sqlite.step(stmt)) {
            return try self.allocator.dupe(u8, sqlite.columnText(stmt, 0));
        }
        return null;
    }

    fn getMetaInt(self: *Store, key: []const u8) !?i64 {
        if (try self.getMeta(key)) |val| {
            defer self.allocator.free(val);
            return std.fmt.parseInt(i64, val, 10) catch null;
        }
        return null;
    }

    fn setMetaInt(self: *Store, key: []const u8, value: i64) !void {
        var buf: [32]u8 = undefined;
        const str = std.fmt.bufPrint(&buf, "{d}", .{value}) catch unreachable;
        try self.setMeta(key, str);
    }

    fn importIfNeeded(self: *Store) !void {
        const file = std.Io.Dir.openFileAbsolute(self.io, self.jsonl_path, .{}) catch return;
        defer file.close(self.io);
        const len = try file.length(self.io);
        const size: i64 = @intCast(len);

        const stored_offset = (try self.getMetaInt("jsonl_offset")) orelse 0;
        if (size == stored_offset) return;
        if (size < stored_offset) {
            try self.fullReimport();
            return;
        }
        try self.importFromOffset(stored_offset);
    }

    fn fullReimport(self: *Store) !void {
        try sqlite.exec(self.db, "DELETE FROM messages;");
        try sqlite.exec(self.db, "DELETE FROM messages_fts;");
        try self.importFromOffset(0);
    }

    fn importFromOffset(self: *Store, offset: i64) !void {
        const file = std.Io.Dir.openFileAbsolute(self.io, self.jsonl_path, .{}) catch return;
        defer file.close(self.io);

        const size = try file.length(self.io);
        if (size <= @as(u64, @intCast(offset))) return;

        const read_size = size - @as(u64, @intCast(offset));
        const content = try self.allocator.alloc(u8, read_size);
        defer self.allocator.free(content);

        const bytes_read = try file.readPositionalAll(self.io, content, @intCast(offset));
        const actual_content = content[0..bytes_read];

        var lines = std.mem.splitScalar(u8, actual_content, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            self.importLine(line) catch continue;
        }

        try self.setMetaInt("jsonl_offset", @intCast(size));
    }

    /// Import one JSONL line. Later lines for the same id win (a status
    /// change appends a full record with the new status), so this REPLACEs.
    /// The old row's FTS entry must be dropped by its old rowid first —
    /// INSERT OR REPLACE deletes + reinserts under a fresh rowid, and an
    /// orphaned FTS row would surface duplicate or stale search hits once
    /// SQLite reuses the rowid.
    fn importLine(self: *Store, line: []const u8) !void {
        var trimmed = line;
        if (trimmed.len > 0 and trimmed[trimmed.len - 1] == '\r') trimmed = trimmed[0 .. trimmed.len - 1];
        if (trimmed.len == 0) return;

        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, trimmed, .{}) catch return;
        defer parsed.deinit();

        if (parsed.value != .object) return;
        const obj = parsed.value.object;

        const id = jsonString(obj.get("id")) orelse return;
        const from = jsonString(obj.get("from")) orelse return;
        const to = jsonString(obj.get("to")) orelse return;
        const subject = jsonString(obj.get("subject")) orelse return;
        const body = jsonString(obj.get("body")) orelse "";
        const thread_id = jsonString(obj.get("thread_id")) orelse id;
        const status = jsonString(obj.get("status")) orelse "unread";
        const created_val = obj.get("created_at") orelse return;
        const created: i64 = if (created_val == .integer) created_val.integer else 0;

        try self.dropFtsForId(id);

        const stmt = try sqlite.prepare(self.db,
            \\INSERT OR REPLACE INTO messages(id, sender, recipient, subject, body, thread_id, status, created_at)
            \\VALUES (?, ?, ?, ?, ?, ?, ?, ?);
        );
        defer sqlite.finalize(stmt);
        try sqlite.bindText(stmt, 1, id);
        try sqlite.bindText(stmt, 2, from);
        try sqlite.bindText(stmt, 3, to);
        try sqlite.bindText(stmt, 4, subject);
        try sqlite.bindText(stmt, 5, body);
        try sqlite.bindText(stmt, 6, thread_id);
        try sqlite.bindText(stmt, 7, status);
        try sqlite.bindInt64(stmt, 8, created);
        _ = try sqlite.step(stmt);

        const rowid = sqlite.lastInsertRowId(self.db);
        try self.updateFts(rowid, subject, body);
    }

    fn dropFtsForId(self: *Store, id: []const u8) !void {
        const stmt = try sqlite.prepare(self.db, "SELECT rowid FROM messages WHERE id = ?;");
        defer sqlite.finalize(stmt);
        try sqlite.bindText(stmt, 1, id);
        if (try sqlite.step(stmt)) {
            const del = try sqlite.prepare(self.db, "DELETE FROM messages_fts WHERE rowid = ?;");
            defer sqlite.finalize(del);
            try sqlite.bindInt64(del, 1, sqlite.columnInt64(stmt, 0));
            _ = try sqlite.step(del);
        }
    }

    fn updateFts(self: *Store, rowid: i64, subject: []const u8, body: []const u8) !void {
        const del = try sqlite.prepare(self.db, "DELETE FROM messages_fts WHERE rowid = ?;");
        defer sqlite.finalize(del);
        try sqlite.bindInt64(del, 1, rowid);
        _ = try sqlite.step(del);

        const ins = try sqlite.prepare(self.db, "INSERT INTO messages_fts(rowid, subject, body) VALUES (?, ?, ?);");
        defer sqlite.finalize(ins);
        try sqlite.bindInt64(ins, 1, rowid);
        try sqlite.bindText(ins, 2, subject);
        try sqlite.bindText(ins, 3, body);
        _ = try sqlite.step(ins);
    }

    pub fn send(self: *Store, from: []const u8, to: []const u8, subject: []const u8, body: []const u8, reply_to: ?[]const u8) ![]u8 {
        // Under heavy multi-writer contention (several agents sending at
        // once) a few ms of SQLITE_BUSY can slip past PRAGMA busy_timeout.
        // A tiny retry loop turns that into a stutter instead of a failure.
        var attempt: u8 = 0;
        while (true) : (attempt += 1) {
            return self.sendOnce(from, to, subject, body, reply_to) catch |err| switch (err) {
                sqlite.Error.SqliteBusy => {
                    if (attempt >= 10) return err;
                    const ms: u64 = @as(u64, 1) << @intCast(@min(attempt, 6));
                    self.io.sleep(std.Io.Duration.fromMilliseconds(@intCast(ms)), .awake) catch {};
                    continue;
                },
                else => return err,
            };
        }
    }

    fn sendOnce(self: *Store, from: []const u8, to: []const u8, subject: []const u8, body: []const u8, reply_to: ?[]const u8) ![]u8 {
        const now_ms: i64 = std.Io.Clock.now(.real, self.io).toMilliseconds();
        const id = try self.ulid.nextNow(self.io, self.allocator);
        errdefer self.allocator.free(id);

        var thread_id: []const u8 = id;
        var thread_alloc = false;
        if (reply_to) |reply_id| {
            const resolved = try self.resolveId(reply_id);
            defer self.allocator.free(resolved);

            const parent_stmt = try sqlite.prepare(self.db, "SELECT thread_id FROM messages WHERE id = ?;");
            defer sqlite.finalize(parent_stmt);
            try sqlite.bindText(parent_stmt, 1, resolved);
            if (try sqlite.step(parent_stmt)) {
                thread_id = try self.allocator.dupe(u8, sqlite.columnText(parent_stmt, 0));
                thread_alloc = true;
            }
        }
        defer if (thread_alloc) self.allocator.free(thread_id);

        // Build the JSONL record before touching the database so a build
        // failure has zero side effects. The JSONL is the source of truth.
        var record: std.ArrayList(u8) = .empty;
        defer record.deinit(self.allocator);
        try buildJsonlRecord(&record, self.allocator, id, from, to, subject, body, thread_id, "unread", now_ms);

        const stmt = try sqlite.prepare(self.db,
            \\INSERT INTO messages(id, sender, recipient, subject, body, thread_id, status, created_at)
            \\VALUES (?, ?, ?, ?, ?, ?, 'unread', ?);
        );
        defer sqlite.finalize(stmt);
        try sqlite.bindText(stmt, 1, id);
        try sqlite.bindText(stmt, 2, from);
        try sqlite.bindText(stmt, 3, to);
        try sqlite.bindText(stmt, 4, subject);
        try sqlite.bindText(stmt, 5, body);
        try sqlite.bindText(stmt, 6, thread_id);
        try sqlite.bindInt64(stmt, 7, now_ms);
        _ = try sqlite.step(stmt);

        const rowid = sqlite.lastInsertRowId(self.db);
        try self.updateFts(rowid, subject, body);

        self.appendJsonl(record.items) catch |err| {
            // The DB row committed but the source-of-truth append failed
            // (disk full, permissions, ...). Roll the DB back best-effort so
            // `list` never shows a message a rebuild would lose.
            self.deleteMessage(id) catch {};
            return err;
        };

        return id;
    }

    fn deleteMessage(self: *Store, id: []const u8) !void {
        try self.dropFtsForId(id);
        const stmt = try sqlite.prepare(self.db, "DELETE FROM messages WHERE id = ?;");
        defer sqlite.finalize(stmt);
        try sqlite.bindText(stmt, 1, id);
        _ = try sqlite.step(stmt);
    }

    fn buildJsonlRecord(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, id: []const u8, from: []const u8, to: []const u8, subject: []const u8, body: []const u8, thread_id: []const u8, status: []const u8, created: i64) !void {
        try buf.appendSlice(allocator, "{\"id\":\"");
        try buf.appendSlice(allocator, id);
        try buf.appendSlice(allocator, "\",\"from\":");
        try writeJsonStringList(buf, allocator, from);
        try buf.appendSlice(allocator, ",\"to\":");
        try writeJsonStringList(buf, allocator, to);
        try buf.appendSlice(allocator, ",\"subject\":");
        try writeJsonStringList(buf, allocator, subject);
        try buf.appendSlice(allocator, ",\"body\":");
        try writeJsonStringList(buf, allocator, body);
        try buf.print(allocator, ",\"thread_id\":\"{s}\",\"status\":\"{s}\",\"created_at\":{d}}}\n", .{ thread_id, status, created });
    }

    /// Atomically append one record to the JSONL file. We deliberately bypass
    /// `std.Io.Dir`/`writePositionalAll` here because that path is a
    /// length-then-write race that interleaves under concurrent writers.
    /// Instead we open with `O_APPEND`, which makes each `write()` atomically
    /// seek-to-end and write. Message bodies can exceed PIPE_BUF, so strict
    /// POSIX atomicity is not guaranteed for large records — but a single
    /// write() to a regular file is serialized by the kernel on the local
    /// filesystems box runs on, and a short write is reported (and the DB
    /// rolled back) rather than silently dropped.
    fn appendJsonl(self: *Store, record: []const u8) !void {
        // RDWR (not WRONLY) because the torn-tail check below preads the
        // last byte through the same fd.
        const fd = try std.posix.openat(
            std.posix.AT.FDCWD,
            self.jsonl_path,
            .{ .ACCMODE = .RDWR, .CREAT = true, .APPEND = true },
            0o644,
        );
        defer _ = std.c.close(fd);

        // Torn-tail repair: if a previous writer died mid-record (short write
        // on disk full, kill -9), the file won't end in '\n' and appending
        // here would glue our record onto the torn line — losing BOTH records
        // on the next rebuild. A lone '\n' first isolates the damage to the
        // torn record. If two writers race the repair, the extra blank line
        // is skipped on import.
        var stat: std.c.Stat = undefined;
        if (std.c.fstat(fd, &stat) != 0) return error.StatFailed;
        if (stat.size > 0) {
            var last: [1]u8 = undefined;
            const got = std.c.pread(fd, &last, 1, stat.size - 1);
            if (got == 1 and last[0] != '\n') {
                const nl = std.c.write(fd, "\n", 1);
                if (nl != 1) return error.WriteFailed;
            }
        }

        const n = std.c.write(fd, record.ptr, record.len);
        if (n < 0) return error.WriteFailed;
        if (@as(usize, @intCast(n)) != record.len) return error.ShortWrite;
    }

    pub fn fetchMessage(self: *Store, id_input: []const u8) !Message {
        const id = try self.resolveId(id_input);
        defer self.allocator.free(id);

        const stmt = try sqlite.prepare(self.db,
            \\SELECT id, sender, recipient, subject, body, thread_id, status, created_at
            \\FROM messages WHERE id = ?;
        );
        defer sqlite.finalize(stmt);
        try sqlite.bindText(stmt, 1, id);

        if (!try sqlite.step(stmt)) return StoreError.MessageNotFound;

        return Message{
            .id = try self.allocator.dupe(u8, sqlite.columnText(stmt, 0)),
            .from = try self.allocator.dupe(u8, sqlite.columnText(stmt, 1)),
            .to = try self.allocator.dupe(u8, sqlite.columnText(stmt, 2)),
            .subject = try self.allocator.dupe(u8, sqlite.columnText(stmt, 3)),
            .body = try self.allocator.dupe(u8, sqlite.columnText(stmt, 4)),
            .thread_id = try self.allocator.dupe(u8, sqlite.columnText(stmt, 5)),
            .status = try self.allocator.dupe(u8, sqlite.columnText(stmt, 6)),
            .created_at = sqlite.columnInt64(stmt, 7),
        };
    }

    pub fn resolveId(self: *Store, input: []const u8) ![]u8 {
        const exact = try sqlite.prepare(self.db, "SELECT id FROM messages WHERE id = ?;");
        defer sqlite.finalize(exact);
        try sqlite.bindText(exact, 1, input);
        if (try sqlite.step(exact)) {
            return try self.allocator.dupe(u8, sqlite.columnText(exact, 0));
        }

        // Escape LIKE metacharacters so a typo'd id containing '_' or '%'
        // can't silently resolve to the wrong message ('_' matches any single
        // character). ULIDs never contain these, so escaped input simply
        // fails to match — the correct outcome.
        var prefix_pattern: std.ArrayList(u8) = .empty;
        defer prefix_pattern.deinit(self.allocator);
        for (input) |ch| {
            switch (ch) {
                '%', '_', '\\' => try prefix_pattern.append(self.allocator, '\\'),
                else => {},
            }
            try prefix_pattern.append(self.allocator, ch);
        }
        try prefix_pattern.append(self.allocator, '%');

        const prefix_stmt = try sqlite.prepare(self.db, "SELECT id FROM messages WHERE id LIKE ? ESCAPE '\\' LIMIT 2;");
        defer sqlite.finalize(prefix_stmt);
        try sqlite.bindText(prefix_stmt, 1, prefix_pattern.items);

        var matches: std.ArrayList([]u8) = .empty;
        defer {
            for (matches.items) |m| self.allocator.free(m);
            matches.deinit(self.allocator);
        }

        while (try sqlite.step(prefix_stmt)) {
            try matches.append(self.allocator, try self.allocator.dupe(u8, sqlite.columnText(prefix_stmt, 0)));
        }

        if (matches.items.len == 0) return StoreError.MessageNotFound;
        if (matches.items.len > 1) return StoreError.MessageIdAmbiguous;

        const result = matches.items[0];
        matches.items.len = 0;
        return result;
    }

    pub fn setStatus(self: *Store, id_input: []const u8, status: []const u8) !void {
        const id = try self.resolveId(id_input);
        defer self.allocator.free(id);

        const stmt = try sqlite.prepare(self.db, "UPDATE messages SET status = ? WHERE id = ?;");
        defer sqlite.finalize(stmt);
        try sqlite.bindText(stmt, 1, status);
        try sqlite.bindText(stmt, 2, id);
        _ = try sqlite.step(stmt);

        var msg = try self.fetchMessage(id);
        defer msg.deinit(self.allocator);

        var record: std.ArrayList(u8) = .empty;
        defer record.deinit(self.allocator);
        try buildJsonlRecord(&record, self.allocator, msg.id, msg.from, msg.to, msg.subject, msg.body, msg.thread_id, status, msg.created_at);
        try self.appendJsonl(record.items);
    }
};

fn jsonString(value: ?std.json.Value) ?[]const u8 {
    const v = value orelse return null;
    return if (v == .string) v.string else null;
}
