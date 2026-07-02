const std = @import("std");
const box = @import("box");

const Store = box.Store;

fn writeJsonString(writer: *std.Io.Writer, s: []const u8) !void {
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

/// Render epoch milliseconds as ISO 8601 UTC ("2026-07-02T12:34:56.789Z"),
/// the format the README documents for created_at. Stored as integer ms in
/// the JSONL/DB; formatted only at the output boundary.
fn writeIso8601(writer: *std.Io.Writer, ms: i64) !void {
    const clamped: u64 = if (ms < 0) 0 else @intCast(ms);
    const epoch_secs = std.time.epoch.EpochSeconds{ .secs = clamped / 1000 };
    const year_day = epoch_secs.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_secs = epoch_secs.getDaySeconds();
    try writer.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        year_day.year,
        month_day.month.numeric(),
        @as(u6, month_day.day_index) + 1,
        day_secs.getHoursIntoDay(),
        day_secs.getMinutesIntoHour(),
        day_secs.getSecondsIntoMinute(),
        clamped % 1000,
    });
}

fn writeCreatedAtField(writer: *std.Io.Writer, ms: i64) !void {
    try writer.writeAll(",\"created_at\":\"");
    try writeIso8601(writer, ms);
    try writer.writeByte('"');
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    const arena_alloc = init.arena.allocator();

    const args = try init.minimal.args.toSlice(arena_alloc);

    var stdout_buf: [8192]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buf);
    const stdout = &stdout_writer.interface;
    defer stdout.flush() catch {};

    if (args.len < 2) {
        printUsage();
        return;
    }

    const cmd = args[1];
    const cmd_args = args[2..];

    if (std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h") or std.mem.eql(u8, cmd, "help")) {
        printUsage();
        return;
    }
    if (std.mem.eql(u8, cmd, "--version") or std.mem.eql(u8, cmd, "-V")) {
        try stdout.writeAll("box 0.1.0\n");
        return;
    }

    if (std.mem.eql(u8, cmd, "init")) {
        cmdInit(allocator, io, init.environ_map, stdout, cmd_args) catch |err| dieOnError(err);
        return;
    }

    const store_dir = discoverStore(allocator, io, init.environ_map) catch |err| dieOnError(err);
    defer allocator.free(store_dir);

    var store = Store.open(allocator, io, store_dir) catch |err| dieOnError(err);
    defer store.deinit();

    if (std.mem.eql(u8, cmd, "send")) {
        cmdSend(allocator, stdout, &store, cmd_args) catch |err| dieOnError(err);
    } else if (std.mem.eql(u8, cmd, "list") or std.mem.eql(u8, cmd, "ls")) {
        cmdList(allocator, stdout, &store, cmd_args) catch |err| dieOnError(err);
    } else if (std.mem.eql(u8, cmd, "read")) {
        cmdRead(allocator, stdout, &store, cmd_args) catch |err| dieOnError(err);
    } else if (std.mem.eql(u8, cmd, "reply")) {
        cmdReply(allocator, stdout, &store, cmd_args) catch |err| dieOnError(err);
    } else if (std.mem.eql(u8, cmd, "archive")) {
        cmdArchive(allocator, stdout, &store, cmd_args) catch |err| dieOnError(err);
    } else if (std.mem.eql(u8, cmd, "search")) {
        cmdSearch(stdout, &store, cmd_args) catch |err| dieOnError(err);
    } else if (std.mem.eql(u8, cmd, "inbox")) {
        cmdInbox(stdout, &store, cmd_args) catch |err| dieOnError(err);
    } else if (std.mem.eql(u8, cmd, "thread")) {
        cmdThread(allocator, stdout, &store, cmd_args) catch |err| dieOnError(err);
    } else {
        die("unknown command: {s}", .{cmd});
    }
}

fn cmdInit(allocator: std.mem.Allocator, io: std.Io, environ_map: *std.process.Environ.Map, stdout: *std.Io.Writer, args: []const [:0]const u8) !void {
    var json = false;

    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else {
            die("unexpected argument: {s}", .{arg});
        }
    }

    // Honor BOX_STORE so orchestrators that point every box command at a
    // session store (e.g. review-crew) initialize that store rather than
    // littering a stray .box/ in whatever directory they happen to run from.
    const store_dir = blk: {
        if (environ_map.get("BOX_STORE")) |env| {
            if (std.fs.path.isAbsolute(env)) {
                break :blk try allocator.dupe(u8, env);
            }
            const cwd = try std.process.currentPathAlloc(io, allocator);
            defer allocator.free(cwd);
            break :blk try std.fs.path.join(allocator, &.{ cwd, env });
        }
        const cwd = try std.process.currentPathAlloc(io, allocator);
        defer allocator.free(cwd);
        break :blk try std.fs.path.join(allocator, &.{ cwd, ".box" });
    };
    defer allocator.free(store_dir);

    std.Io.Dir.createDirAbsolute(io, store_dir, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };

    const jsonl_path = try std.fs.path.join(allocator, &.{ store_dir, "messages.jsonl" });
    defer allocator.free(jsonl_path);
    if (!fileExists(io, jsonl_path)) {
        const file = try std.Io.Dir.createFileAbsolute(io, jsonl_path, .{});
        file.close(io);
    }

    const gitignore_path = try std.fs.path.join(allocator, &.{ store_dir, ".gitignore" });
    defer allocator.free(gitignore_path);
    if (!fileExists(io, gitignore_path)) {
        const file = try std.Io.Dir.createFileAbsolute(io, gitignore_path, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, "*.db\n*.db-wal\n*.db-shm\n");
    }

    var store = try Store.open(allocator, io, store_dir);
    defer store.deinit();

    if (json) {
        try stdout.print("{{\"store\":\"{s}\"}}\n", .{store_dir});
    } else {
        try stdout.print("initialized {s}\n", .{store_dir});
    }
}

fn cmdSend(allocator: std.mem.Allocator, stdout: *std.Io.Writer, store: *Store, args: []const [:0]const u8) !void {
    var to: ?[]const u8 = null;
    var from: []const u8 = "";
    var subject: ?[]const u8 = null;
    var body: []const u8 = "";
    var quiet = false;

    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-f") or std.mem.eql(u8, arg, "--from")) {
            i += 1;
            if (i >= args.len) die("-f requires a value", .{});
            from = args[i];
            i += 1;
        } else if (std.mem.eql(u8, arg, "-s") or std.mem.eql(u8, arg, "--subject")) {
            i += 1;
            if (i >= args.len) die("-s requires a value", .{});
            subject = args[i];
            i += 1;
        } else if (std.mem.eql(u8, arg, "-m") or std.mem.eql(u8, arg, "--message")) {
            i += 1;
            if (i >= args.len) die("-m requires a value", .{});
            body = args[i];
            i += 1;
        } else if (std.mem.eql(u8, arg, "--quiet") or std.mem.eql(u8, arg, "-q")) {
            quiet = true;
            i += 1;
        } else if (arg.len > 0 and arg[0] != '-') {
            if (to != null) die("multiple recipients", .{});
            to = arg;
            i += 1;
        } else if (std.mem.eql(u8, arg, "--body") or std.mem.eql(u8, arg, "-b")) {
            die("unknown flag: {s}\nhint: use -m or --message for the message body", .{arg});
        } else if (std.mem.eql(u8, arg, "--in-reply-to") or std.mem.eql(u8, arg, "-r")) {
            die("unknown flag: {s}\nhint: to reply to a message, use: box reply <id> -m \"body\"", .{arg});
        } else if (std.mem.eql(u8, arg, "-t") or std.mem.eql(u8, arg, "--to")) {
            die("unknown flag: {s}\nhint: recipient is a positional arg: box send <to> -s \"subject\"", .{arg});
        } else {
            die("unknown flag: {s}\nusage: box send <to> -s \"subject\" [-f from] [-m body]", .{arg});
        }
    }

    if (to == null) die("recipient required\nusage: box send <to> -s \"subject\" [-f from] [-m body]", .{});
    if (subject == null) die("-s subject required\nusage: box send <to> -s \"subject\" [-f from] [-m body]", .{});

    const id = try store.send(from, to.?, subject.?, body, null);
    defer allocator.free(id);

    if (!quiet) {
        try stdout.print("{s}\n", .{id});
    }
}

fn cmdList(allocator: std.mem.Allocator, stdout: *std.Io.Writer, store: *Store, args: []const [:0]const u8) !void {
    var recipient: ?[]const u8 = null;
    var status: ?[]const u8 = null;
    var json = false;

    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--json")) {
            json = true;
            i += 1;
        } else if (std.mem.eql(u8, arg, "--to")) {
            i += 1;
            if (i >= args.len) die("--to requires a value", .{});
            recipient = args[i];
            i += 1;
        } else if (std.mem.eql(u8, arg, "--status")) {
            i += 1;
            if (i >= args.len) die("--status requires a value", .{});
            status = args[i];
            i += 1;
        } else {
            die("unknown flag: {s}", .{arg});
        }
    }

    var sql: std.ArrayList(u8) = .empty;
    defer sql.deinit(allocator);

    try sql.appendSlice(allocator, "SELECT id, sender, recipient, subject, status, created_at FROM messages WHERE 1=1 ");
    if (recipient != null) {
        try sql.appendSlice(allocator, "AND recipient = ? ");
    }
    if (status != null) {
        try sql.appendSlice(allocator, "AND status = ? ");
    }
    try sql.appendSlice(allocator, "ORDER BY created_at DESC;");

    const stmt = try box.sqlite.prepare(store.db, sql.items);
    defer box.sqlite.finalize(stmt);

    var bind_idx: c_int = 1;
    if (recipient) |r| {
        try box.sqlite.bindText(stmt, bind_idx, r);
        bind_idx += 1;
    }
    if (status) |s| {
        try box.sqlite.bindText(stmt, bind_idx, s);
    }

    if (json) {
        try stdout.writeByte('[');
        var first = true;
        while (try box.sqlite.step(stmt)) {
            if (!first) try stdout.writeByte(',');
            first = false;
            try stdout.print("{{\"id\":\"{s}\",\"from\":", .{box.sqlite.columnText(stmt, 0)});
            try writeJsonString(stdout, box.sqlite.columnText(stmt, 1));
            try stdout.writeAll(",\"to\":");
            try writeJsonString(stdout, box.sqlite.columnText(stmt, 2));
            try stdout.writeAll(",\"subject\":");
            try writeJsonString(stdout, box.sqlite.columnText(stmt, 3));
            try stdout.print(",\"status\":\"{s}\"", .{box.sqlite.columnText(stmt, 4)});
            try writeCreatedAtField(stdout, box.sqlite.columnInt64(stmt, 5));
            try stdout.writeByte('}');
        }
        try stdout.writeAll("]\n");
    } else {
        try stdout.print("{s:<28} {s:<8} {s:<12} {s:<12} {s}\n", .{ "ID", "STATUS", "FROM", "TO", "SUBJECT" });
        while (try box.sqlite.step(stmt)) {
            const id = box.sqlite.columnText(stmt, 0);
            const sender = box.sqlite.columnText(stmt, 1);
            const recip = box.sqlite.columnText(stmt, 2);
            const subj = box.sqlite.columnText(stmt, 3);
            const stat = box.sqlite.columnText(stmt, 4);

            var subj_buf: [30]u8 = undefined;
            const subj_display = truncate(subj, &subj_buf, 30);
            var from_buf: [12]u8 = undefined;
            const from_display = truncate(sender, &from_buf, 12);
            var to_buf: [12]u8 = undefined;
            const to_display = truncate(recip, &to_buf, 12);

            try stdout.print("{s:<28} {s:<8} {s:<12} {s:<12} {s}\n", .{ shortId(id), stat, from_display, to_display, subj_display });
        }
    }
}

fn cmdInbox(stdout: *std.Io.Writer, store: *Store, args: []const [:0]const u8) !void {
    var recipient: ?[]const u8 = null;
    var json = false;

    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (arg.len > 0 and arg[0] != '-') {
            recipient = arg;
        } else {
            die("unknown flag: {s}", .{arg});
        }
    }

    if (recipient == null) die("recipient required: box inbox <name>", .{});

    const sql = "SELECT id, sender, subject, status, created_at FROM messages WHERE recipient = ? AND status != 'archived' ORDER BY created_at DESC;";
    const stmt = try box.sqlite.prepare(store.db, sql);
    defer box.sqlite.finalize(stmt);
    try box.sqlite.bindText(stmt, 1, recipient.?);

    if (json) {
        try stdout.writeByte('[');
        var first = true;
        while (try box.sqlite.step(stmt)) {
            if (!first) try stdout.writeByte(',');
            first = false;
            try stdout.print("{{\"id\":\"{s}\",\"from\":", .{box.sqlite.columnText(stmt, 0)});
            try writeJsonString(stdout, box.sqlite.columnText(stmt, 1));
            try stdout.writeAll(",\"subject\":");
            try writeJsonString(stdout, box.sqlite.columnText(stmt, 2));
            try stdout.print(",\"status\":\"{s}\"", .{box.sqlite.columnText(stmt, 3)});
            try writeCreatedAtField(stdout, box.sqlite.columnInt64(stmt, 4));
            try stdout.writeByte('}');
        }
        try stdout.writeAll("]\n");
    } else {
        try stdout.print("{s:<28} {s:<8} {s:<12} {s}\n", .{ "ID", "STATUS", "FROM", "SUBJECT" });
        while (try box.sqlite.step(stmt)) {
            const id = box.sqlite.columnText(stmt, 0);
            const sender = box.sqlite.columnText(stmt, 1);
            const subj = box.sqlite.columnText(stmt, 2);
            const stat = box.sqlite.columnText(stmt, 3);

            var subj_buf: [40]u8 = undefined;
            const subj_display = truncate(subj, &subj_buf, 40);
            var from_buf: [12]u8 = undefined;
            const from_display = truncate(sender, &from_buf, 12);

            try stdout.print("{s:<28} {s:<8} {s:<12} {s}\n", .{ shortId(id), stat, from_display, subj_display });
        }
    }
}

fn cmdRead(allocator: std.mem.Allocator, stdout: *std.Io.Writer, store: *Store, args: []const [:0]const u8) !void {
    var id_input: ?[]const u8 = null;
    var json = false;

    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (arg.len > 0 and arg[0] != '-') {
            id_input = arg;
        } else {
            die("unknown flag: {s}", .{arg});
        }
    }

    if (id_input == null) die("message id required", .{});

    var msg = try store.fetchMessage(id_input.?);
    defer msg.deinit(allocator);

    const was_unread = std.mem.eql(u8, msg.status, "unread");
    if (was_unread) {
        try store.setStatus(msg.id, "read");
    }
    const display_status = if (was_unread) "read" else msg.status;

    if (json) {
        try stdout.print("{{\"id\":\"{s}\",\"from\":", .{msg.id});
        try writeJsonString(stdout, msg.from);
        try stdout.writeAll(",\"to\":");
        try writeJsonString(stdout, msg.to);
        try stdout.writeAll(",\"subject\":");
        try writeJsonString(stdout, msg.subject);
        try stdout.writeAll(",\"body\":");
        try writeJsonString(stdout, msg.body);
        try stdout.print(",\"thread_id\":\"{s}\",\"status\":\"{s}\"", .{ msg.thread_id, display_status });
        try writeCreatedAtField(stdout, msg.created_at);
        try stdout.writeAll("}\n");
    } else {
        try stdout.print("ID: {s}\n", .{msg.id});
        try stdout.print("From: {s}\n", .{if (msg.from.len > 0) msg.from else "(unknown)"});
        try stdout.print("To: {s}\n", .{msg.to});
        try stdout.print("Subject: {s}\n", .{msg.subject});
        try stdout.print("Thread: {s}\n", .{msg.thread_id});
        try stdout.print("Status: {s}\n", .{display_status});
        if (msg.body.len > 0) {
            try stdout.print("\n{s}\n", .{msg.body});
        }
    }
}

fn cmdReply(allocator: std.mem.Allocator, stdout: *std.Io.Writer, store: *Store, args: []const [:0]const u8) !void {
    var reply_to: ?[]const u8 = null;
    var from: []const u8 = "";
    var body: []const u8 = "";
    var quiet = false;

    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-f") or std.mem.eql(u8, arg, "--from")) {
            i += 1;
            if (i >= args.len) die("-f requires a value", .{});
            from = args[i];
            i += 1;
        } else if (std.mem.eql(u8, arg, "-m") or std.mem.eql(u8, arg, "--message")) {
            i += 1;
            if (i >= args.len) die("-m requires a value", .{});
            body = args[i];
            i += 1;
        } else if (std.mem.eql(u8, arg, "--quiet") or std.mem.eql(u8, arg, "-q")) {
            quiet = true;
            i += 1;
        } else if (arg.len > 0 and arg[0] != '-') {
            reply_to = arg;
            i += 1;
        } else if (std.mem.eql(u8, arg, "--body") or std.mem.eql(u8, arg, "-b")) {
            die("unknown flag: {s}\nhint: use -m or --message for the message body", .{arg});
        } else {
            die("unknown flag: {s}\nusage: box reply <id> [-f from] -m \"body\"", .{arg});
        }
    }

    if (reply_to == null) die("message id required\nusage: box reply <id> [-f from] -m \"body\"", .{});

    var orig = try store.fetchMessage(reply_to.?);
    defer orig.deinit(allocator);

    const to = if (orig.from.len > 0) orig.from else orig.to;
    var subject_buf: [256]u8 = undefined;
    const subject = if (std.mem.startsWith(u8, orig.subject, "Re: "))
        orig.subject
    else
        std.fmt.bufPrint(&subject_buf, "Re: {s}", .{orig.subject}) catch orig.subject;

    const id = try store.send(from, to, subject, body, reply_to);
    defer allocator.free(id);

    if (!quiet) {
        try stdout.print("{s}\n", .{id});
    }
}

fn cmdArchive(_: std.mem.Allocator, stdout: *std.Io.Writer, store: *Store, args: []const [:0]const u8) !void {
    var id_input: ?[]const u8 = null;

    for (args) |arg| {
        if (arg.len > 0 and arg[0] != '-') {
            id_input = arg;
        } else {
            die("unknown flag: {s}", .{arg});
        }
    }

    if (id_input == null) die("message id required", .{});

    try store.setStatus(id_input.?, "archived");
    try stdout.print("archived\n", .{});
}

fn cmdSearch(stdout: *std.Io.Writer, store: *Store, args: []const [:0]const u8) !void {
    var query: ?[]const u8 = null;
    var json = false;

    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (arg.len > 0 and arg[0] != '-') {
            query = arg;
        } else {
            die("unknown flag: {s}", .{arg});
        }
    }

    if (query == null) die("query required", .{});

    const sql =
        \\SELECT m.id, m.sender, m.recipient, m.subject, m.status, m.created_at
        \\FROM messages_fts JOIN messages m ON m.rowid = messages_fts.rowid
        \\WHERE messages_fts MATCH ?
        \\ORDER BY m.created_at DESC;
    ;

    const stmt = try box.sqlite.prepare(store.db, sql);
    defer box.sqlite.finalize(stmt);
    try box.sqlite.bindText(stmt, 1, query.?);

    if (json) {
        try stdout.writeByte('[');
        var first = true;
        while (try box.sqlite.step(stmt)) {
            if (!first) try stdout.writeByte(',');
            first = false;
            try stdout.print("{{\"id\":\"{s}\",\"from\":", .{box.sqlite.columnText(stmt, 0)});
            try writeJsonString(stdout, box.sqlite.columnText(stmt, 1));
            try stdout.writeAll(",\"to\":");
            try writeJsonString(stdout, box.sqlite.columnText(stmt, 2));
            try stdout.writeAll(",\"subject\":");
            try writeJsonString(stdout, box.sqlite.columnText(stmt, 3));
            try stdout.print(",\"status\":\"{s}\"", .{box.sqlite.columnText(stmt, 4)});
            try writeCreatedAtField(stdout, box.sqlite.columnInt64(stmt, 5));
            try stdout.writeByte('}');
        }
        try stdout.writeAll("]\n");
    } else {
        try stdout.print("{s:<28} {s:<8} {s:<12} {s}\n", .{ "ID", "STATUS", "FROM", "SUBJECT" });
        while (try box.sqlite.step(stmt)) {
            const id = box.sqlite.columnText(stmt, 0);
            const sender = box.sqlite.columnText(stmt, 1);
            const subj = box.sqlite.columnText(stmt, 3);
            const stat = box.sqlite.columnText(stmt, 4);

            var subj_buf: [40]u8 = undefined;
            const subj_display = truncate(subj, &subj_buf, 40);
            var from_buf: [12]u8 = undefined;
            const from_display = truncate(sender, &from_buf, 12);

            try stdout.print("{s:<28} {s:<8} {s:<12} {s}\n", .{ shortId(id), stat, from_display, subj_display });
        }
    }
}

fn cmdThread(allocator: std.mem.Allocator, stdout: *std.Io.Writer, store: *Store, args: []const [:0]const u8) !void {
    var id_input: ?[]const u8 = null;
    var json = false;

    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (arg.len > 0 and arg[0] != '-') {
            id_input = arg;
        } else {
            die("unknown flag: {s}", .{arg});
        }
    }

    if (id_input == null) die("message id required", .{});

    var msg = try store.fetchMessage(id_input.?);
    const thread_id = try allocator.dupe(u8, msg.thread_id);
    defer allocator.free(thread_id);
    msg.deinit(allocator);

    const sql = "SELECT id, sender, recipient, subject, body, thread_id, status, created_at FROM messages WHERE thread_id = ? ORDER BY created_at ASC;";
    const stmt = try box.sqlite.prepare(store.db, sql);
    defer box.sqlite.finalize(stmt);
    try box.sqlite.bindText(stmt, 1, thread_id);

    if (json) {
        try stdout.writeByte('[');
        var first = true;
        while (try box.sqlite.step(stmt)) {
            if (!first) try stdout.writeByte(',');
            first = false;
            try stdout.print("{{\"id\":\"{s}\",\"from\":", .{box.sqlite.columnText(stmt, 0)});
            try writeJsonString(stdout, box.sqlite.columnText(stmt, 1));
            try stdout.writeAll(",\"to\":");
            try writeJsonString(stdout, box.sqlite.columnText(stmt, 2));
            try stdout.writeAll(",\"subject\":");
            try writeJsonString(stdout, box.sqlite.columnText(stmt, 3));
            try stdout.writeAll(",\"body\":");
            try writeJsonString(stdout, box.sqlite.columnText(stmt, 4));
            try stdout.print(",\"thread_id\":\"{s}\",\"status\":\"{s}\"", .{
                box.sqlite.columnText(stmt, 5),
                box.sqlite.columnText(stmt, 6),
            });
            try writeCreatedAtField(stdout, box.sqlite.columnInt64(stmt, 7));
            try stdout.writeByte('}');
        }
        try stdout.writeAll("]\n");
    } else {
        try stdout.print("Thread: {s}\n", .{thread_id});
        try stdout.writeAll("─────────────────────────\n");
        while (try box.sqlite.step(stmt)) {
            const id = box.sqlite.columnText(stmt, 0);
            const sender = box.sqlite.columnText(stmt, 1);
            const recip = box.sqlite.columnText(stmt, 2);
            const subj = box.sqlite.columnText(stmt, 3);
            const body_text = box.sqlite.columnText(stmt, 4);
            const stat = box.sqlite.columnText(stmt, 6);

            const from_display = if (sender.len > 0) sender else "(unknown)";
            try stdout.print("\n{s} [{s}]\n", .{ shortId(id), stat });
            try stdout.print("From: {s}  To: {s}\n", .{ from_display, recip });
            try stdout.print("Subject: {s}\n", .{subj});
            if (body_text.len > 0) {
                try stdout.print("\n{s}\n", .{body_text});
            }
        }
    }
}

fn discoverStore(allocator: std.mem.Allocator, io: std.Io, environ_map: *std.process.Environ.Map) ![]u8 {
    if (environ_map.get("BOX_STORE")) |env| {
        if (std.fs.path.isAbsolute(env)) {
            return try allocator.dupe(u8, env);
        }
        const cwd = try std.process.currentPathAlloc(io, allocator);
        defer allocator.free(cwd);
        return try std.fs.path.join(allocator, &.{ cwd, env });
    }

    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);

    var current: []const u8 = cwd;
    while (true) {
        const candidate = try std.fs.path.join(allocator, &.{ current, ".box" });
        if (dirExists(io, candidate)) return candidate;
        allocator.free(candidate);

        const parent = std.fs.path.dirname(current) orelse break;
        if (std.mem.eql(u8, parent, current)) break;
        current = parent;
    }

    return box.StoreError.StoreNotFound;
}

fn dirExists(io: std.Io, path: []const u8) bool {
    var dir = std.Io.Dir.openDirAbsolute(io, path, .{}) catch return false;
    dir.close(io);
    return true;
}

fn fileExists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.accessAbsolute(io, path, .{}) catch return false;
    return true;
}

fn shortId(id: []const u8) []const u8 {
    return if (id.len > 26) id[0..26] else id;
}

fn truncate(s: []const u8, buf: []u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    const copy_len = max -| 3;
    @memcpy(buf[0..copy_len], s[0..copy_len]);
    buf[copy_len] = '.';
    buf[copy_len + 1] = '.';
    buf[copy_len + 2] = '.';
    return buf[0 .. copy_len + 3];
}

fn die(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print(fmt ++ "\n", args);
    std.process.exit(1);
}

fn dieOnError(err: anyerror) noreturn {
    const msg: []const u8 = switch (err) {
        box.StoreError.StoreNotFound => "No .box store found. Run 'box init' first.",
        box.StoreError.MessageNotFound => "Message not found.",
        box.StoreError.MessageIdAmbiguous => "Ambiguous ID. Use more characters.",
        else => {
            std.debug.print("error: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        },
    };
    std.debug.print("{s}\n", .{msg});
    std.process.exit(1);
}

fn printUsage() void {
    std.debug.print(
        \\box - mailbox messaging for humans and agents
        \\
        \\Usage: box <command> [args] [--json]
        \\
        \\Commands:
        \\  init                        Create store (at BOX_STORE if set, else ./.box)
        \\  send <to> -s "subject" [-f from] [-m body]
        \\                              Send a message
        \\  inbox <recipient>           List inbox for recipient
        \\  list [--to r] [--status s]  List messages
        \\  read <id>                   Read message (marks as read)
        \\  reply <id> [-f from] -m "body"
        \\                              Reply to message
        \\  thread <id>                 Show full conversation thread
        \\  archive <id>                Archive message
        \\  search <query>              Full-text search
        \\
        \\Options:
        \\  --json      Output JSON
        \\  --quiet/-q  Output ID only
        \\
        \\Store discovery: BOX_STORE env > walk up for .box
        \\
    , .{});
}
