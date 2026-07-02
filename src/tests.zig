const std = @import("std");
const store_mod = @import("store.zig");
const ids_mod = @import("ids.zig");
const sqlite = @import("sqlite.zig");

const Store = store_mod.Store;
const StoreError = store_mod.StoreError;

// ─── Test Helpers ───────────────────────────────────────────────────────────

var test_counter: u64 = 0;

/// Unique-enough suffix for temp dir names: wall-clock ms plus a process-local
/// counter so tests running in the same millisecond never collide.
fn uniqueSuffix() u64 {
    test_counter += 1;
    const ms: u64 = @intCast(std.Io.Clock.now(.real, std.testing.io).toMilliseconds());
    return ms *% 100000 +% test_counter;
}

const TestCtx = struct {
    store: Store,
    dir: []const u8,
    allocator: std.mem.Allocator,

    fn create() !TestCtx {
        const allocator = std.testing.allocator;
        const ts: u64 = uniqueSuffix();
        const tmp_dir = try std.fmt.allocPrint(allocator, "/tmp/box-test-{d}", .{ts});
        errdefer allocator.free(tmp_dir);

        try std.Io.Dir.createDirAbsolute(std.testing.io, tmp_dir, .default_dir);

        const jsonl_path = try std.fs.path.join(allocator, &.{ tmp_dir, "messages.jsonl" });
        defer allocator.free(jsonl_path);
        const f = try std.Io.Dir.createFileAbsolute(std.testing.io, jsonl_path, .{});
        f.close(std.testing.io);

        const s = try Store.open(allocator, std.testing.io, tmp_dir);
        return .{ .store = s, .dir = tmp_dir, .allocator = allocator };
    }

    fn destroy(self: *TestCtx) void {
        self.store.deinit();
        std.Io.Dir.cwd().deleteTree(std.testing.io, self.dir) catch {};
        self.allocator.free(self.dir);
    }
};

// ─── IDs Module Tests ───────────────────────────────────────────────────────

test "shortHash produces 6-char hex string" {
    const hash = ids_mod.shortHash("hello world");
    try std.testing.expectEqual(@as(usize, 6), hash.len);
    for (hash) |c| {
        try std.testing.expect((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'));
    }
}

test "shortHash is deterministic" {
    const a = ids_mod.shortHash("test input");
    const b = ids_mod.shortHash("test input");
    try std.testing.expectEqualSlices(u8, &a, &b);
}

test "shortHash different inputs differ" {
    const a = ids_mod.shortHash("input one");
    const b = ids_mod.shortHash("input two");
    try std.testing.expect(!std.mem.eql(u8, &a, &b));
}

test "shortHash empty input" {
    const hash = ids_mod.shortHash("");
    try std.testing.expectEqual(@as(usize, 6), hash.len);
}

test "ULID generator produces 26-char string" {
    const allocator = std.testing.allocator;
    var gen = ids_mod.Generator.init(42);
    const ulid = try gen.next(allocator, 1000);
    defer allocator.free(ulid);
    try std.testing.expectEqual(@as(usize, 26), ulid.len);
}

test "ULID uses Crockford base32 alphabet" {
    const allocator = std.testing.allocator;
    var gen = ids_mod.Generator.init(42);
    const ulid = try gen.next(allocator, 1000);
    defer allocator.free(ulid);
    const valid = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";
    for (ulid) |c| {
        try std.testing.expect(std.mem.indexOfScalar(u8, valid, c) != null);
    }
}

test "ULID monotonic within same millisecond" {
    const allocator = std.testing.allocator;
    var gen = ids_mod.Generator.init(42);
    const a = try gen.next(allocator, 1000);
    defer allocator.free(a);
    const b = try gen.next(allocator, 1000);
    defer allocator.free(b);
    try std.testing.expect(std.mem.order(u8, a, b) == .lt);
}

test "ULID different timestamps differ" {
    const allocator = std.testing.allocator;
    var gen = ids_mod.Generator.init(42);
    const a = try gen.next(allocator, 1000);
    defer allocator.free(a);
    const b = try gen.next(allocator, 2000);
    defer allocator.free(b);
    try std.testing.expect(!std.mem.eql(u8, a[0..10], b[0..10]));
}

test "ULID multiple generations are unique" {
    const allocator = std.testing.allocator;
    var gen = ids_mod.Generator.init(99);
    var ulids: [20][]u8 = undefined;
    var count: usize = 0;
    defer for (ulids[0..count]) |u| allocator.free(u);

    for (0..20) |i| {
        ulids[i] = try gen.next(allocator, 5000 + i);
        count = i + 1;
    }
    for (0..20) |i| {
        for (i + 1..20) |j| {
            try std.testing.expect(!std.mem.eql(u8, ulids[i], ulids[j]));
        }
    }
}

// ─── Store: Send & Fetch ────────────────────────────────────────────────────

test "send returns 26-char ULID" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.send("alice", "bob", "Hello", "Hi Bob", null);
    defer ctx.allocator.free(id);
    try std.testing.expectEqual(@as(usize, 26), id.len);
}

test "send and fetchMessage roundtrip" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.send("alice", "bob", "Test Subject", "Test Body", null);
    defer ctx.allocator.free(id);

    var msg = try ctx.store.fetchMessage(id);
    defer msg.deinit(ctx.allocator);

    try std.testing.expectEqualStrings("alice", msg.from);
    try std.testing.expectEqualStrings("bob", msg.to);
    try std.testing.expectEqualStrings("Test Subject", msg.subject);
    try std.testing.expectEqualStrings("Test Body", msg.body);
    try std.testing.expectEqualStrings("unread", msg.status);
    try std.testing.expect(msg.created_at > 0);
}

test "send sets thread_id to own id for new messages" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.send("alice", "bob", "New thread", "", null);
    defer ctx.allocator.free(id);

    var msg = try ctx.store.fetchMessage(id);
    defer msg.deinit(ctx.allocator);
    try std.testing.expectEqualStrings(id, msg.thread_id);
}

test "send with empty from" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.send("", "bob", "Anonymous", "", null);
    defer ctx.allocator.free(id);

    var msg = try ctx.store.fetchMessage(id);
    defer msg.deinit(ctx.allocator);
    try std.testing.expectEqualStrings("", msg.from);
}

test "send with empty body" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.send("alice", "bob", "No body", "", null);
    defer ctx.allocator.free(id);

    var msg = try ctx.store.fetchMessage(id);
    defer msg.deinit(ctx.allocator);
    try std.testing.expectEqualStrings("", msg.body);
}

test "send multiple messages get unique IDs" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id1 = try ctx.store.send("a", "b", "First", "", null);
    defer ctx.allocator.free(id1);
    const id2 = try ctx.store.send("a", "b", "Second", "", null);
    defer ctx.allocator.free(id2);
    const id3 = try ctx.store.send("a", "b", "Third", "", null);
    defer ctx.allocator.free(id3);

    try std.testing.expect(!std.mem.eql(u8, id1, id2));
    try std.testing.expect(!std.mem.eql(u8, id1, id3));
    try std.testing.expect(!std.mem.eql(u8, id2, id3));
}

test "fetchMessage nonexistent returns MessageNotFound" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const result = ctx.store.fetchMessage("NONEXISTENT0000000000000000");
    try std.testing.expectError(StoreError.MessageNotFound, result);
}

// ─── Store: Reply Threading ─────────────────────────────────────────────────

test "reply inherits parent thread_id" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id1 = try ctx.store.send("alice", "bob", "Original", "Hello", null);
    defer ctx.allocator.free(id1);

    const id2 = try ctx.store.send("bob", "alice", "Re: Original", "Reply", id1);
    defer ctx.allocator.free(id2);

    var msg1 = try ctx.store.fetchMessage(id1);
    defer msg1.deinit(ctx.allocator);
    var msg2 = try ctx.store.fetchMessage(id2);
    defer msg2.deinit(ctx.allocator);

    // Both should share the same thread_id (the original's id)
    try std.testing.expectEqualStrings(id1, msg1.thread_id);
    try std.testing.expectEqualStrings(id1, msg2.thread_id);
}

test "reply chain maintains same thread_id" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id1 = try ctx.store.send("alice", "bob", "Start", "", null);
    defer ctx.allocator.free(id1);
    const id2 = try ctx.store.send("bob", "alice", "Re: Start", "", id1);
    defer ctx.allocator.free(id2);
    const id3 = try ctx.store.send("alice", "bob", "Re: Re: Start", "", id2);
    defer ctx.allocator.free(id3);

    var msg3 = try ctx.store.fetchMessage(id3);
    defer msg3.deinit(ctx.allocator);

    // All three should share the original thread_id
    try std.testing.expectEqualStrings(id1, msg3.thread_id);
}

test "reply to nonexistent message returns MessageNotFound" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const result = ctx.store.send("alice", "bob", "Reply", "", "NONEXISTENT0000000000000000");
    try std.testing.expectError(StoreError.MessageNotFound, result);
}

// ─── Store: Status Management ───────────────────────────────────────────────

test "setStatus changes message status" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.send("alice", "bob", "Status test", "", null);
    defer ctx.allocator.free(id);

    try ctx.store.setStatus(id, "read");

    var msg = try ctx.store.fetchMessage(id);
    defer msg.deinit(ctx.allocator);
    try std.testing.expectEqualStrings("read", msg.status);
}

test "setStatus to archived" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.send("alice", "bob", "Archive me", "", null);
    defer ctx.allocator.free(id);

    try ctx.store.setStatus(id, "archived");

    var msg = try ctx.store.fetchMessage(id);
    defer msg.deinit(ctx.allocator);
    try std.testing.expectEqualStrings("archived", msg.status);
}

test "setStatus unread -> read -> archived" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.send("alice", "bob", "Flow test", "", null);
    defer ctx.allocator.free(id);

    {
        var msg = try ctx.store.fetchMessage(id);
        defer msg.deinit(ctx.allocator);
        try std.testing.expectEqualStrings("unread", msg.status);
    }

    try ctx.store.setStatus(id, "read");
    {
        var msg = try ctx.store.fetchMessage(id);
        defer msg.deinit(ctx.allocator);
        try std.testing.expectEqualStrings("read", msg.status);
    }

    try ctx.store.setStatus(id, "archived");
    {
        var msg = try ctx.store.fetchMessage(id);
        defer msg.deinit(ctx.allocator);
        try std.testing.expectEqualStrings("archived", msg.status);
    }
}

test "setStatus nonexistent returns MessageNotFound" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const result = ctx.store.setStatus("NONEXISTENT0000000000000000", "read");
    try std.testing.expectError(StoreError.MessageNotFound, result);
}

// ─── Store: ID Resolution ───────────────────────────────────────────────────

test "resolveId exact match" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.send("a", "b", "Exact", "", null);
    defer ctx.allocator.free(id);

    const resolved = try ctx.store.resolveId(id);
    defer ctx.allocator.free(resolved);
    try std.testing.expectEqualStrings(id, resolved);
}

test "resolveId prefix match" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.send("a", "b", "Prefix", "", null);
    defer ctx.allocator.free(id);

    const prefix = id[0..@min(id.len, 8)];
    const resolved = try ctx.store.resolveId(prefix);
    defer ctx.allocator.free(resolved);
    try std.testing.expectEqualStrings(id, resolved);
}

test "resolveId nonexistent returns MessageNotFound" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const result = ctx.store.resolveId("ZZZZZZZZZZZZZZZZZZZZZZZZZZZ");
    try std.testing.expectError(StoreError.MessageNotFound, result);
}

test "resolveId empty prefix with single msg resolves" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.send("a", "b", "Only", "", null);
    defer ctx.allocator.free(id);

    const resolved = try ctx.store.resolveId("");
    defer ctx.allocator.free(resolved);
    try std.testing.expectEqualStrings(id, resolved);
}

test "resolveId empty prefix with multiple msgs is ambiguous" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id1 = try ctx.store.send("a", "b", "One", "", null);
    defer ctx.allocator.free(id1);
    const id2 = try ctx.store.send("a", "b", "Two", "", null);
    defer ctx.allocator.free(id2);

    const result = ctx.store.resolveId("");
    try std.testing.expectError(StoreError.MessageIdAmbiguous, result);
}

// ─── Store: JSONL Persistence ───────────────────────────────────────────────

test "send writes to JSONL file" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.send("alice", "bob", "JSONL test", "body here", null);
    defer ctx.allocator.free(id);

    const file = try std.Io.Dir.openFileAbsolute(std.testing.io, ctx.store.jsonl_path, .{});
    defer file.close(std.testing.io);
    const size = try file.length(std.testing.io);
    const buf = try ctx.allocator.alloc(u8, size);
    defer ctx.allocator.free(buf);
    _ = try file.readPositionalAll(std.testing.io, buf, 0);

    try std.testing.expect(std.mem.indexOf(u8, buf, id) != null);
    try std.testing.expect(std.mem.indexOf(u8, buf, "JSONL test") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf, "body here") != null);
}

test "setStatus appends to JSONL" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.send("alice", "bob", "Status JSONL", "", null);
    defer ctx.allocator.free(id);

    const file_before = try std.Io.Dir.openFileAbsolute(std.testing.io, ctx.store.jsonl_path, .{});
    const size_before = try file_before.length(std.testing.io);
    file_before.close(std.testing.io);

    try ctx.store.setStatus(id, "read");

    const file_after = try std.Io.Dir.openFileAbsolute(std.testing.io, ctx.store.jsonl_path, .{});
    defer file_after.close(std.testing.io);
    const size_after = try file_after.length(std.testing.io);

    try std.testing.expect(size_after > size_before);
}

// ─── Store: JSONL Reopen / Reimport ─────────────────────────────────────────

test "store reopen recovers messages from JSONL" {
    const allocator = std.testing.allocator;
    const ts: u64 = uniqueSuffix();
    const tmp_dir = try std.fmt.allocPrint(allocator, "/tmp/box-test-reopen-{d}", .{ts});
    defer allocator.free(tmp_dir);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, tmp_dir) catch {};

    try std.Io.Dir.createDirAbsolute(std.testing.io, tmp_dir, .default_dir);
    const jsonl_path = try std.fs.path.join(allocator, &.{ tmp_dir, "messages.jsonl" });
    defer allocator.free(jsonl_path);
    const f = try std.Io.Dir.createFileAbsolute(std.testing.io, jsonl_path, .{});
    f.close(std.testing.io);

    var id_buf: [26]u8 = undefined;

    {
        var store = try Store.open(allocator, std.testing.io, tmp_dir);
        const id = try store.send("alice", "bob", "Persist", "body text", null);
        @memcpy(&id_buf, id);
        allocator.free(id);
        store.deinit();
    }

    // Delete DB files to force reimport
    const db_path = try std.fs.path.join(allocator, &.{ tmp_dir, "messages.db" });
    defer allocator.free(db_path);
    std.Io.Dir.deleteFileAbsolute(std.testing.io, db_path) catch {};
    const wal_path = try std.fs.path.join(allocator, &.{ tmp_dir, "messages.db-wal" });
    defer allocator.free(wal_path);
    std.Io.Dir.deleteFileAbsolute(std.testing.io, wal_path) catch {};
    const shm_path = try std.fs.path.join(allocator, &.{ tmp_dir, "messages.db-shm" });
    defer allocator.free(shm_path);
    std.Io.Dir.deleteFileAbsolute(std.testing.io, shm_path) catch {};

    {
        var store = try Store.open(allocator, std.testing.io, tmp_dir);
        defer store.deinit();

        var msg = try store.fetchMessage(&id_buf);
        defer msg.deinit(allocator);

        try std.testing.expectEqualStrings("Persist", msg.subject);
        try std.testing.expectEqualStrings("body text", msg.body);
        try std.testing.expectEqualStrings("alice", msg.from);
        try std.testing.expectEqualStrings("bob", msg.to);
        try std.testing.expectEqualStrings("unread", msg.status);
    }
}

test "store reopen recovers status changes" {
    const allocator = std.testing.allocator;
    const ts: u64 = uniqueSuffix();
    const tmp_dir = try std.fmt.allocPrint(allocator, "/tmp/box-test-reopen2-{d}", .{ts});
    defer allocator.free(tmp_dir);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, tmp_dir) catch {};

    try std.Io.Dir.createDirAbsolute(std.testing.io, tmp_dir, .default_dir);
    const jsonl_path = try std.fs.path.join(allocator, &.{ tmp_dir, "messages.jsonl" });
    defer allocator.free(jsonl_path);
    const f = try std.Io.Dir.createFileAbsolute(std.testing.io, jsonl_path, .{});
    f.close(std.testing.io);

    var id_buf: [26]u8 = undefined;

    {
        var store = try Store.open(allocator, std.testing.io, tmp_dir);
        const id = try store.send("alice", "bob", "Status persist", "", null);
        @memcpy(&id_buf, id);
        try store.setStatus(id, "archived");
        allocator.free(id);
        store.deinit();
    }

    // Delete DB
    const db_path = try std.fs.path.join(allocator, &.{ tmp_dir, "messages.db" });
    defer allocator.free(db_path);
    std.Io.Dir.deleteFileAbsolute(std.testing.io, db_path) catch {};
    const wal_path = try std.fs.path.join(allocator, &.{ tmp_dir, "messages.db-wal" });
    defer allocator.free(wal_path);
    std.Io.Dir.deleteFileAbsolute(std.testing.io, wal_path) catch {};
    const shm_path = try std.fs.path.join(allocator, &.{ tmp_dir, "messages.db-shm" });
    defer allocator.free(shm_path);
    std.Io.Dir.deleteFileAbsolute(std.testing.io, shm_path) catch {};

    {
        var store = try Store.open(allocator, std.testing.io, tmp_dir);
        defer store.deinit();

        var msg = try store.fetchMessage(&id_buf);
        defer msg.deinit(allocator);
        try std.testing.expectEqualStrings("archived", msg.status);
    }
}

// ─── Store: Special Characters ──────────────────────────────────────────────

test "send with quotes in subject" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.send("alice", "bob", "Fix \"bug\" in parser", "", null);
    defer ctx.allocator.free(id);

    var msg = try ctx.store.fetchMessage(id);
    defer msg.deinit(ctx.allocator);
    try std.testing.expectEqualStrings("Fix \"bug\" in parser", msg.subject);
}

test "send with newlines in body" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.send("alice", "bob", "Multiline", "line1\nline2\nline3", null);
    defer ctx.allocator.free(id);

    var msg = try ctx.store.fetchMessage(id);
    defer msg.deinit(ctx.allocator);
    try std.testing.expectEqualStrings("line1\nline2\nline3", msg.body);
}

test "send with backslash in subject" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.send("alice", "bob", "path\\to\\file", "", null);
    defer ctx.allocator.free(id);

    var msg = try ctx.store.fetchMessage(id);
    defer msg.deinit(ctx.allocator);
    try std.testing.expectEqualStrings("path\\to\\file", msg.subject);
}

test "send with tabs in body" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.send("alice", "bob", "Tabs", "col1\tcol2", null);
    defer ctx.allocator.free(id);

    var msg = try ctx.store.fetchMessage(id);
    defer msg.deinit(ctx.allocator);
    try std.testing.expectEqualStrings("col1\tcol2", msg.body);
}

test "send with unicode" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.send("alice", "bob", "Fix café bug 🐛", "", null);
    defer ctx.allocator.free(id);

    var msg = try ctx.store.fetchMessage(id);
    defer msg.deinit(ctx.allocator);
    try std.testing.expectEqualStrings("Fix café bug 🐛", msg.subject);
}

test "send with control characters in body" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.send("alice", "bob", "Controls", "before\x01\x02after", null);
    defer ctx.allocator.free(id);

    var msg = try ctx.store.fetchMessage(id);
    defer msg.deinit(ctx.allocator);
    try std.testing.expectEqualStrings("before\x01\x02after", msg.body);
}

// ─── Store: JSONL Special Char Roundtrip ────────────────────────────────────

test "JSONL roundtrip preserves special chars after reimport" {
    const allocator = std.testing.allocator;
    const ts: u64 = uniqueSuffix();
    const tmp_dir = try std.fmt.allocPrint(allocator, "/tmp/box-test-special-{d}", .{ts});
    defer allocator.free(tmp_dir);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, tmp_dir) catch {};

    try std.Io.Dir.createDirAbsolute(std.testing.io, tmp_dir, .default_dir);
    const jsonl_path = try std.fs.path.join(allocator, &.{ tmp_dir, "messages.jsonl" });
    defer allocator.free(jsonl_path);
    const f = try std.Io.Dir.createFileAbsolute(std.testing.io, jsonl_path, .{});
    f.close(std.testing.io);

    var id_buf: [26]u8 = undefined;

    {
        var store = try Store.open(allocator, std.testing.io, tmp_dir);
        const id = try store.send("user\\name", "bob", "Subject with \"quotes\"", "Body with\nnewlines\tand\ttabs", null);
        @memcpy(&id_buf, id);
        allocator.free(id);
        store.deinit();
    }

    // Delete DB to force reimport
    const db_path = try std.fs.path.join(allocator, &.{ tmp_dir, "messages.db" });
    defer allocator.free(db_path);
    std.Io.Dir.deleteFileAbsolute(std.testing.io, db_path) catch {};
    const wal_path = try std.fs.path.join(allocator, &.{ tmp_dir, "messages.db-wal" });
    defer allocator.free(wal_path);
    std.Io.Dir.deleteFileAbsolute(std.testing.io, wal_path) catch {};
    const shm_path = try std.fs.path.join(allocator, &.{ tmp_dir, "messages.db-shm" });
    defer allocator.free(shm_path);
    std.Io.Dir.deleteFileAbsolute(std.testing.io, shm_path) catch {};

    {
        var store = try Store.open(allocator, std.testing.io, tmp_dir);
        defer store.deinit();

        var msg = try store.fetchMessage(&id_buf);
        defer msg.deinit(allocator);
        try std.testing.expectEqualStrings("Subject with \"quotes\"", msg.subject);
        try std.testing.expectEqualStrings("Body with\nnewlines\tand\ttabs", msg.body);
        try std.testing.expectEqualStrings("user\\name", msg.from);
    }
}

// ─── Store: FTS Search ──────────────────────────────────────────────────────

test "FTS search finds message by subject" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.send("alice", "bob", "Authentication bug in login", "", null);
    defer ctx.allocator.free(id);

    const sql = "SELECT rowid FROM messages_fts WHERE messages_fts MATCH ?;";
    const stmt = try sqlite.prepare(ctx.store.db, sql);
    defer sqlite.finalize(stmt);
    try sqlite.bindText(stmt, 1, "authentication");
    try std.testing.expect(try sqlite.step(stmt));
}

test "FTS search finds message by body" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.send("alice", "bob", "Bug report", "The frobnicator is broken", null);
    defer ctx.allocator.free(id);

    const sql = "SELECT rowid FROM messages_fts WHERE messages_fts MATCH ?;";
    const stmt = try sqlite.prepare(ctx.store.db, sql);
    defer sqlite.finalize(stmt);
    try sqlite.bindText(stmt, 1, "frobnicator");
    try std.testing.expect(try sqlite.step(stmt));
}

test "FTS search no false matches" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.send("alice", "bob", "Login fix", "Fixed auth flow", null);
    defer ctx.allocator.free(id);

    const sql = "SELECT rowid FROM messages_fts WHERE messages_fts MATCH ?;";
    const stmt = try sqlite.prepare(ctx.store.db, sql);
    defer sqlite.finalize(stmt);
    try sqlite.bindText(stmt, 1, "database");
    try std.testing.expect(!try sqlite.step(stmt));
}

// ─── Store: Stress / Rapid Operations ───────────────────────────────────────

test "rapid send and fetch cycle" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    var msg_ids: [50][]u8 = undefined;
    var count: usize = 0;
    defer for (msg_ids[0..count]) |id| ctx.allocator.free(id);

    for (0..50) |i| {
        var buf: [32]u8 = undefined;
        const subj = std.fmt.bufPrint(&buf, "Message #{d}", .{i}) catch unreachable;
        msg_ids[i] = try ctx.store.send("sender", "recipient", subj, "", null);
        count = i + 1;
    }

    for (msg_ids[0..50]) |id| {
        var msg = try ctx.store.fetchMessage(id);
        msg.deinit(ctx.allocator);
    }
}

// ─── Store: Edge Cases ──────────────────────────────────────────────────────

test "send with long subject" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const long_subject = "S" ** 500;
    const id = try ctx.store.send("a", "b", long_subject, "", null);
    defer ctx.allocator.free(id);

    var msg = try ctx.store.fetchMessage(id);
    defer msg.deinit(ctx.allocator);
    try std.testing.expectEqual(@as(usize, 500), msg.subject.len);
}

test "send with long body" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const long_body = "B" ** 2000;
    const id = try ctx.store.send("a", "b", "Long body", long_body, null);
    defer ctx.allocator.free(id);

    var msg = try ctx.store.fetchMessage(id);
    defer msg.deinit(ctx.allocator);
    try std.testing.expectEqual(@as(usize, 2000), msg.body.len);
}

test "send with long from/to names" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const long_name = "agent-" ** 50;
    const id = try ctx.store.send(long_name, long_name, "Long names", "", null);
    defer ctx.allocator.free(id);

    var msg = try ctx.store.fetchMessage(id);
    defer msg.deinit(ctx.allocator);
    try std.testing.expectEqualStrings(long_name, msg.from);
    try std.testing.expectEqualStrings(long_name, msg.to);
}

// ─── Store: Empty store ─────────────────────────────────────────────────────

test "store opens with empty JSONL file" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();
    // If we get here, the store opened fine
}

// ─── Store: Malformed JSONL Handling ────────────────────────────────────────

test "store handles JSONL with trailing newlines" {
    const allocator = std.testing.allocator;
    const ts: u64 = uniqueSuffix();
    const tmp_dir = try std.fmt.allocPrint(allocator, "/tmp/box-test-trailing-{d}", .{ts});
    defer allocator.free(tmp_dir);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, tmp_dir) catch {};

    try std.Io.Dir.createDirAbsolute(std.testing.io, tmp_dir, .default_dir);
    const jsonl_path = try std.fs.path.join(allocator, &.{ tmp_dir, "messages.jsonl" });
    defer allocator.free(jsonl_path);
    const f = try std.Io.Dir.createFileAbsolute(std.testing.io, jsonl_path, .{ .truncate = true });
    try f.writeStreamingAll(std.testing.io, "\n\n\n");
    f.close(std.testing.io);

    var store = try Store.open(allocator, std.testing.io, tmp_dir);
    defer store.deinit();
}

test "store handles malformed JSON lines" {
    const allocator = std.testing.allocator;
    const ts: u64 = uniqueSuffix();
    const tmp_dir = try std.fmt.allocPrint(allocator, "/tmp/box-test-malformed-{d}", .{ts});
    defer allocator.free(tmp_dir);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, tmp_dir) catch {};

    try std.Io.Dir.createDirAbsolute(std.testing.io, tmp_dir, .default_dir);
    const jsonl_path = try std.fs.path.join(allocator, &.{ tmp_dir, "messages.jsonl" });
    defer allocator.free(jsonl_path);
    const f = try std.Io.Dir.createFileAbsolute(std.testing.io, jsonl_path, .{ .truncate = true });
    try f.writeStreamingAll(std.testing.io, "not json at all\n{broken\n");
    f.close(std.testing.io);

    var store = try Store.open(allocator, std.testing.io, tmp_dir);
    defer store.deinit();
}

test "store handles JSONL with missing required fields" {
    const allocator = std.testing.allocator;
    const ts: u64 = uniqueSuffix();
    const tmp_dir = try std.fmt.allocPrint(allocator, "/tmp/box-test-missing-{d}", .{ts});
    defer allocator.free(tmp_dir);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, tmp_dir) catch {};

    try std.Io.Dir.createDirAbsolute(std.testing.io, tmp_dir, .default_dir);
    const jsonl_path = try std.fs.path.join(allocator, &.{ tmp_dir, "messages.jsonl" });
    defer allocator.free(jsonl_path);
    const f = try std.Io.Dir.createFileAbsolute(std.testing.io, jsonl_path, .{ .truncate = true });
    // Missing "from" and "subject" fields
    try f.writeStreamingAll(std.testing.io, "{\"id\":\"TEST00000000000000000000\",\"to\":\"bob\",\"created_at\":1000}\n");
    f.close(std.testing.io);

    var store = try Store.open(allocator, std.testing.io, tmp_dir);
    defer store.deinit();

    // Should not have been imported
    const result = store.resolveId("TEST00000000000000000000");
    try std.testing.expectError(StoreError.MessageNotFound, result);
}

// ─── Bug Hunters ────────────────────────────────────────────────────────────

test "BUG: send with body exceeding 8192 byte JSONL buffer should not error" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    // appendJsonl uses a fixed 8192 byte buffer
    const huge_body = "X" ** 8100;
    const id = try ctx.store.send("alice", "bob", "Overflow test", huge_body, null);
    defer ctx.allocator.free(id);

    var msg = try ctx.store.fetchMessage(id);
    defer msg.deinit(ctx.allocator);
    try std.testing.expectEqual(@as(usize, 8100), msg.body.len);
}

test "BUG: setStatus with large message should not error" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    // setStatus calls appendJsonl which re-serializes the full message
    const big_body = "Y" ** 7500;
    const id = try ctx.store.send("alice", "bob", "Big status", big_body, null);
    defer ctx.allocator.free(id);

    // This will fail if appendJsonl still uses fixed buffer
    try ctx.store.setStatus(id, "read");

    var msg = try ctx.store.fetchMessage(id);
    defer msg.deinit(ctx.allocator);
    try std.testing.expectEqualStrings("read", msg.status);
}

test "reply subject truncation with long original subject" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    // cmdReply uses a 256-byte subject_buf for "Re: " prefix
    // This tests at the store level - the store doesn't add "Re:", the CLI does
    const long_subj = "A" ** 300;
    const id1 = try ctx.store.send("alice", "bob", long_subj, "", null);
    defer ctx.allocator.free(id1);

    // Replying at store level with a long subject
    const id2 = try ctx.store.send("bob", "alice", long_subj, "reply body", id1);
    defer ctx.allocator.free(id2);

    var msg = try ctx.store.fetchMessage(id2);
    defer msg.deinit(ctx.allocator);
    try std.testing.expectEqual(@as(usize, 300), msg.subject.len);
}

// ─── Store: forceReimport not exposed ───────────────────────────────────────
// Note: unlike tix, box doesn't expose forceReimport() publicly
// Testing reimport via DB deletion (covered in reopen tests above)

// ─── Store: Thread queries via raw SQL ──────────────────────────────────────

test "thread query returns all messages in thread" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id1 = try ctx.store.send("alice", "bob", "Thread start", "", null);
    defer ctx.allocator.free(id1);
    const id2 = try ctx.store.send("bob", "alice", "Re: Thread start", "Reply 1", id1);
    defer ctx.allocator.free(id2);
    const id3 = try ctx.store.send("alice", "bob", "Re: Thread start", "Reply 2", id2);
    defer ctx.allocator.free(id3);

    // Query thread
    const sql = "SELECT COUNT(*) FROM messages WHERE thread_id = ?;";
    const stmt = try sqlite.prepare(ctx.store.db, sql);
    defer sqlite.finalize(stmt);
    try sqlite.bindText(stmt, 1, id1);
    _ = try sqlite.step(stmt);
    try std.testing.expectEqual(@as(i32, 3), sqlite.columnInt(stmt, 0));
}

test "separate threads have different thread_ids" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id1 = try ctx.store.send("alice", "bob", "Thread A", "", null);
    defer ctx.allocator.free(id1);
    const id2 = try ctx.store.send("alice", "bob", "Thread B", "", null);
    defer ctx.allocator.free(id2);

    var msg1 = try ctx.store.fetchMessage(id1);
    defer msg1.deinit(ctx.allocator);
    var msg2 = try ctx.store.fetchMessage(id2);
    defer msg2.deinit(ctx.allocator);

    try std.testing.expect(!std.mem.eql(u8, msg1.thread_id, msg2.thread_id));
}

// ─── Store: Inbox-like query ────────────────────────────────────────────────

test "inbox query filters by recipient and excludes archived" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id1 = try ctx.store.send("alice", "bob", "For Bob 1", "", null);
    defer ctx.allocator.free(id1);
    const id2 = try ctx.store.send("alice", "bob", "For Bob 2", "", null);
    defer ctx.allocator.free(id2);
    const id3 = try ctx.store.send("alice", "charlie", "For Charlie", "", null);
    defer ctx.allocator.free(id3);

    // Archive one of Bob's messages
    try ctx.store.setStatus(id1, "archived");

    // Query Bob's inbox (non-archived)
    const sql = "SELECT COUNT(*) FROM messages WHERE recipient = ? AND status != 'archived';";
    const stmt = try sqlite.prepare(ctx.store.db, sql);
    defer sqlite.finalize(stmt);
    try sqlite.bindText(stmt, 1, "bob");
    _ = try sqlite.step(stmt);
    try std.testing.expectEqual(@as(i32, 1), sqlite.columnInt(stmt, 0));
}

// ─── Store: Prefix Resolution Hardening ─────────────────────────────────────

test "resolveId does not treat LIKE metacharacters as wildcards" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id1 = try ctx.store.send("a", "b", "One", "", null);
    defer ctx.allocator.free(id1);
    const id2 = try ctx.store.send("a", "b", "Two", "", null);
    defer ctx.allocator.free(id2);

    // '_' matches any single char in LIKE; unescaped it would match every id
    // and report Ambiguous. Escaped, it matches nothing.
    try std.testing.expectError(StoreError.MessageNotFound, ctx.store.resolveId("_"));
    try std.testing.expectError(StoreError.MessageNotFound, ctx.store.resolveId("%"));
}

// ─── Store: Torn-Tail Repair ────────────────────────────────────────────────

test "append after torn tail isolates the damaged record" {
    const allocator = std.testing.allocator;
    const ts: u64 = uniqueSuffix();
    const tmp_dir = try std.fmt.allocPrint(allocator, "/tmp/box-test-torn-{d}", .{ts});
    defer allocator.free(tmp_dir);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, tmp_dir) catch {};

    try std.Io.Dir.createDirAbsolute(std.testing.io, tmp_dir, .default_dir);
    const jsonl_path = try std.fs.path.join(allocator, &.{ tmp_dir, "messages.jsonl" });
    defer allocator.free(jsonl_path);

    // A record torn mid-write: no trailing newline.
    const f = try std.Io.Dir.createFileAbsolute(std.testing.io, jsonl_path, .{});
    try f.writeStreamingAll(std.testing.io, "{\"id\":\"TORN000000000000000000\",\"from\":\"x\",\"to\":\"y\",\"subj");
    f.close(std.testing.io);

    var store = try Store.open(allocator, std.testing.io, tmp_dir);
    defer store.deinit();

    const id = try store.send("alice", "bob", "After torn", "body", null);
    defer allocator.free(id);

    // The new record must land on its own line: the file must contain
    // "...subj\n{"id":"<new>"...".
    const file = try std.Io.Dir.openFileAbsolute(std.testing.io, jsonl_path, .{});
    defer file.close(std.testing.io);
    const size = try file.length(std.testing.io);
    const buf = try allocator.alloc(u8, size);
    defer allocator.free(buf);
    _ = try file.readPositionalAll(std.testing.io, buf, 0);

    try std.testing.expect(std.mem.indexOf(u8, buf, "subj\n{\"id\":\"") != null);

    var msg = try store.fetchMessage(id);
    defer msg.deinit(allocator);
    try std.testing.expectEqualStrings("After torn", msg.subject);
}

// ─── Store: FTS Stays Deduplicated Across Status Replay ─────────────────────

test "status change replayed on reimport does not duplicate FTS hits" {
    const allocator = std.testing.allocator;
    const ts: u64 = uniqueSuffix();
    const tmp_dir = try std.fmt.allocPrint(allocator, "/tmp/box-test-ftsdup-{d}", .{ts});
    defer allocator.free(tmp_dir);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, tmp_dir) catch {};

    try std.Io.Dir.createDirAbsolute(std.testing.io, tmp_dir, .default_dir);
    const jsonl_path = try std.fs.path.join(allocator, &.{ tmp_dir, "messages.jsonl" });
    defer allocator.free(jsonl_path);
    const f = try std.Io.Dir.createFileAbsolute(std.testing.io, jsonl_path, .{});
    f.close(std.testing.io);

    {
        var store = try Store.open(allocator, std.testing.io, tmp_dir);
        const id = try store.send("alice", "bob", "ftsdedup target", "", null);
        try store.setStatus(id, "read");
        try store.setStatus(id, "archived");
        allocator.free(id);
        store.deinit();
    }

    // Force a full rebuild from the JSONL, which now holds three records for
    // the same id (send + two status changes).
    const db_path = try std.fs.path.join(allocator, &.{ tmp_dir, "messages.db" });
    defer allocator.free(db_path);
    std.Io.Dir.deleteFileAbsolute(std.testing.io, db_path) catch {};
    const wal_path = try std.fs.path.join(allocator, &.{ tmp_dir, "messages.db-wal" });
    defer allocator.free(wal_path);
    std.Io.Dir.deleteFileAbsolute(std.testing.io, wal_path) catch {};
    const shm_path = try std.fs.path.join(allocator, &.{ tmp_dir, "messages.db-shm" });
    defer allocator.free(shm_path);
    std.Io.Dir.deleteFileAbsolute(std.testing.io, shm_path) catch {};

    var store = try Store.open(allocator, std.testing.io, tmp_dir);
    defer store.deinit();

    const sql = "SELECT COUNT(*) FROM messages_fts WHERE messages_fts MATCH ?;";
    const stmt = try sqlite.prepare(store.db, sql);
    defer sqlite.finalize(stmt);
    try sqlite.bindText(stmt, 1, "ftsdedup");
    _ = try sqlite.step(stmt);
    try std.testing.expectEqual(@as(i32, 1), sqlite.columnInt(stmt, 0));
}

// ─── CLI / End-to-End Tests ─────────────────────────────────────────────────
//
// These shell out to the installed `box` binary to validate the exact
// command surface review-crew's orchestrator drives (init with BOX_STORE,
// send, list --json, read --json) plus the multi-process append invariant.
// They depend on $BOX_BIN being set by build.zig.

fn boxBin() ?[]const u8 {
    const c_str = std.c.getenv("BOX_BIN") orelse return null;
    return std.mem.span(c_str);
}

const RunResult = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,

    fn deinit(self: *RunResult, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
    }
};

fn shellCapture(allocator: std.mem.Allocator, store_dir: []const u8, script: []const u8) !RunResult {
    const wrapped = try std.fmt.allocPrint(
        allocator,
        "export BOX_STORE='{s}'; export BOX_BIN='{s}'; {s}",
        .{ store_dir, boxBin().?, script },
    );
    defer allocator.free(wrapped);

    const argv = [_][]const u8{ "/bin/sh", "-c", wrapped };
    const result = try std.process.run(allocator, std.testing.io, .{ .argv = &argv });

    const code: u8 = switch (result.term) {
        .exited => |c| c,
        else => 255,
    };
    return .{ .code = code, .stdout = result.stdout, .stderr = result.stderr };
}

fn cliTmpDir(allocator: std.mem.Allocator) ![]u8 {
    const ts: u64 = uniqueSuffix();
    const dir = try std.fmt.allocPrint(allocator, "/tmp/box-cli-test-{d}", .{ts});
    errdefer allocator.free(dir);
    try std.Io.Dir.createDirAbsolute(std.testing.io, dir, .default_dir);
    return dir;
}

fn cliCleanup(allocator: std.mem.Allocator, dir: []u8) void {
    std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
    allocator.free(dir);
}

test "cli: init honors BOX_STORE and does not litter cwd" {
    const a = std.testing.allocator;
    if (boxBin() == null) return error.SkipZigTest;

    const store = try cliTmpDir(a);
    defer cliCleanup(a, store);
    const workdir = try cliTmpDir(a);
    defer cliCleanup(a, workdir);

    {
        const script = try std.fmt.allocPrint(a, "cd '{s}' && \"$BOX_BIN\" init", .{workdir});
        defer a.free(script);
        var r = try shellCapture(a, store, script);
        defer r.deinit(a);
        try std.testing.expectEqual(@as(u8, 0), r.code);
        // Store initialized where BOX_STORE points...
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, store) != null);
    }

    // ...and no stray .box/ in the working directory.
    const stray = try std.fs.path.join(a, &.{ workdir, ".box" });
    defer a.free(stray);
    const opened = std.Io.Dir.openDirAbsolute(std.testing.io, stray, .{});
    try std.testing.expectError(error.FileNotFound, opened);

    const jsonl = try std.fs.path.join(a, &.{ store, "messages.jsonl" });
    defer a.free(jsonl);
    const f = try std.Io.Dir.openFileAbsolute(std.testing.io, jsonl, .{});
    f.close(std.testing.io);
}

test "cli: send/list --json/read --json round-trip with escaping and created_at" {
    const a = std.testing.allocator;
    if (boxBin() == null) return error.SkipZigTest;

    const store = try cliTmpDir(a);
    defer cliCleanup(a, store);

    {
        var r = try shellCapture(a, store, "\"$BOX_BIN\" init >/dev/null && \"$BOX_BIN\" send orchestrator -f 'agent \"quoted\"' -s 'INITIAL_REVIEW' -m 'body text' -q");
        defer r.deinit(a);
        try std.testing.expectEqual(@as(u8, 0), r.code);
    }
    {
        var r = try shellCapture(a, store, "\"$BOX_BIN\" list --json");
        defer r.deinit(a);
        try std.testing.expectEqual(@as(u8, 0), r.code);
        // Sender with a quote must be escaped into valid JSON.
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "\"from\":\"agent \\\"quoted\\\"\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "\"created_at\":\"") != null);

        // And the whole payload must parse as JSON.
        const trimmed = std.mem.trim(u8, r.stdout, " \n\r\t");
        const parsed = try std.json.parseFromSlice(std.json.Value, a, trimmed, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value == .array);
        try std.testing.expectEqual(@as(usize, 1), parsed.value.array.items.len);
    }
    {
        var r = try shellCapture(a, store, "id=$(\"$BOX_BIN\" list --json | sed -E 's/.*\"id\":\"([^\"]+)\".*/\\1/'); \"$BOX_BIN\" read \"$id\" --json");
        defer r.deinit(a);
        try std.testing.expectEqual(@as(u8, 0), r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "\"body\":\"body text\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "\"status\":\"read\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "\"created_at\":\"") != null);

        const trimmed = std.mem.trim(u8, r.stdout, " \n\r\t");
        const parsed = try std.json.parseFromSlice(std.json.Value, a, trimmed, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value == .object);
    }
}

test "cli: concurrent senders never corrupt the JSONL" {
    const a = std.testing.allocator;
    if (boxBin() == null) return error.SkipZigTest;

    const store = try cliTmpDir(a);
    defer cliCleanup(a, store);

    {
        var r = try shellCapture(a, store,
            \\"$BOX_BIN" init >/dev/null
            \\for w in 1 2 3 4; do
            \\  ( i=1; while [ $i -le 10 ]; do "$BOX_BIN" send orchestrator -f "agent-$w" -s "msg-$w-$i" -q >/dev/null || exit 1; i=$((i+1)); done ) &
            \\done
            \\wait
        );
        defer r.deinit(a);
        try std.testing.expectEqual(@as(u8, 0), r.code);
    }

    // Every line in the JSONL must be valid JSON and all 40 ids distinct.
    const jsonl = try std.fs.path.join(a, &.{ store, "messages.jsonl" });
    defer a.free(jsonl);
    const file = try std.Io.Dir.openFileAbsolute(std.testing.io, jsonl, .{});
    defer file.close(std.testing.io);
    const size = try file.length(std.testing.io);
    const buf = try a.alloc(u8, size);
    defer a.free(buf);
    _ = try file.readPositionalAll(std.testing.io, buf, 0);

    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, buf, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try std.json.parseFromSlice(std.json.Value, a, line, .{});
        parsed.deinit();
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 40), count);

    {
        var r = try shellCapture(a, store, "\"$BOX_BIN\" list --json");
        defer r.deinit(a);
        const trimmed = std.mem.trim(u8, r.stdout, " \n\r\t");
        const parsed = try std.json.parseFromSlice(std.json.Value, a, trimmed, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(usize, 40), parsed.value.array.items.len);
    }
}
