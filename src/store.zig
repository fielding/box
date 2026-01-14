const std = @import("std");
const sqlite = @import("sqlite.zig");
const ids = @import("ids.zig");

fn writeJsonString(writer: anytype, s: []const u8) !void {
    try writer.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => {
                if (c < 0x20) {
                    try writer.print("\\u{x:0>4}", .{c});
                } else {
                    try writer.writeByte(c);
                }
            },
        }
    }
    try writer.writeByte('"');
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
    db: *sqlite.c.sqlite3,
    store_dir: []const u8,
    jsonl_path: []const u8,
    ulid: ids.Generator,

    pub fn open(allocator: std.mem.Allocator, store_dir: []const u8) !Store {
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
            .db = db,
            .store_dir = try allocator.dupe(u8, store_dir),
            .jsonl_path = jsonl_path,
            .ulid = ids.Generator.init(seedFromTime()),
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
        try sqlite.exec(self.db, "PRAGMA journal_mode=WAL;");
        try sqlite.exec(self.db, "PRAGMA synchronous=NORMAL;");
        try sqlite.exec(self.db, "PRAGMA busy_timeout=30000;");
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
        const file = std.fs.openFileAbsolute(self.jsonl_path, .{}) catch return;
        defer file.close();
        const stat = try file.stat();
        const size: i64 = @intCast(stat.size);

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
        const file = std.fs.openFileAbsolute(self.jsonl_path, .{}) catch return;
        defer file.close();

        const stat = try file.stat();
        const size = stat.size;
        if (size <= @as(u64, @intCast(offset))) return;

        const read_size = size - @as(u64, @intCast(offset));
        const content = try self.allocator.alloc(u8, read_size);
        defer self.allocator.free(content);

        try file.seekTo(@intCast(offset));
        const bytes_read = try file.readAll(content);
        const actual_content = content[0..bytes_read];

        var lines = std.mem.splitScalar(u8, actual_content, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            self.importLine(line) catch continue;
        }

        try self.setMetaInt("jsonl_offset", @intCast(size));
    }

    fn importLine(self: *Store, line: []const u8) !void {
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, line, .{}) catch return;
        defer parsed.deinit();

        if (parsed.value != .object) return;
        const obj = parsed.value.object;

        const id = (obj.get("id") orelse return).string;
        const from = (obj.get("from") orelse return).string;
        const to = (obj.get("to") orelse return).string;
        const subject = (obj.get("subject") orelse return).string;
        const body = if (obj.get("body")) |v| (if (v == .string) v.string else "") else "";
        const thread_id = if (obj.get("thread_id")) |v| (if (v == .string) v.string else id) else id;
        const status = if (obj.get("status")) |v| (if (v == .string) v.string else "unread") else "unread";
        const created_val = obj.get("created_at") orelse return;
        const created: i64 = if (created_val == .integer) created_val.integer else 0;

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
        const now_ms: i64 = @intCast(std.time.milliTimestamp());
        const id = try self.ulid.nextNow(self.allocator);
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

        try self.appendJsonl(id, from, to, subject, body, thread_id, "unread", now_ms);

        return id;
    }

    fn appendJsonl(self: *Store, id: []const u8, from: []const u8, to: []const u8, subject: []const u8, body: []const u8, thread_id: []const u8, status: []const u8, created: i64) !void {
        const file = std.fs.openFileAbsolute(self.jsonl_path, .{ .mode = .read_write }) catch |err| {
            if (err == error.FileNotFound) {
                return self.createAndAppendJsonl(id, from, to, subject, body, thread_id, status, created);
            }
            return err;
        };
        defer file.close();
        try file.seekFromEnd(0);

        var buf: [8192]u8 = undefined;
        var fbs = std.io.fixedBufferStream(&buf);
        const writer = fbs.writer();

        try writer.writeAll("{\"id\":\"");
        try writer.writeAll(id);
        try writer.writeAll("\",\"from\":");
        try writeJsonString(writer, from);
        try writer.writeAll(",\"to\":");
        try writeJsonString(writer, to);
        try writer.writeAll(",\"subject\":");
        try writeJsonString(writer, subject);
        try writer.writeAll(",\"body\":");
        try writeJsonString(writer, body);
        try writer.print(",\"thread_id\":\"{s}\",\"status\":\"{s}\",\"created_at\":{d}}}\n", .{ thread_id, status, created });

        _ = try file.write(fbs.getWritten());
    }

    fn createAndAppendJsonl(self: *Store, id: []const u8, from: []const u8, to: []const u8, subject: []const u8, body: []const u8, thread_id: []const u8, status: []const u8, created: i64) !void {
        const file = try std.fs.createFileAbsolute(self.jsonl_path, .{});
        defer file.close();

        var buf: [8192]u8 = undefined;
        var fbs = std.io.fixedBufferStream(&buf);
        const writer = fbs.writer();

        try writer.writeAll("{\"id\":\"");
        try writer.writeAll(id);
        try writer.writeAll("\",\"from\":");
        try writeJsonString(writer, from);
        try writer.writeAll(",\"to\":");
        try writeJsonString(writer, to);
        try writer.writeAll(",\"subject\":");
        try writeJsonString(writer, subject);
        try writer.writeAll(",\"body\":");
        try writeJsonString(writer, body);
        try writer.print(",\"thread_id\":\"{s}\",\"status\":\"{s}\",\"created_at\":{d}}}\n", .{ thread_id, status, created });

        _ = try file.write(fbs.getWritten());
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

        const prefix_pattern = try std.fmt.allocPrint(self.allocator, "{s}%", .{input});
        defer self.allocator.free(prefix_pattern);

        const prefix_stmt = try sqlite.prepare(self.db, "SELECT id FROM messages WHERE id LIKE ? LIMIT 2;");
        defer sqlite.finalize(prefix_stmt);
        try sqlite.bindText(prefix_stmt, 1, prefix_pattern);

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
        try self.appendJsonl(msg.id, msg.from, msg.to, msg.subject, msg.body, msg.thread_id, status, msg.created_at);
    }
};

fn seedFromTime() u64 {
    return @as(u64, @intCast(std.time.milliTimestamp())) ^ @as(u64, @intCast(std.time.nanoTimestamp() & 0xFFFFFFFF));
}
