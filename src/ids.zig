const std = @import("std");

pub const Generator = struct {
    prng: std.Random.DefaultPrng,
    last_ms: u64,
    last_rand: u128,

    pub fn init(seed: u64) Generator {
        return .{
            .prng = std.Random.DefaultPrng.init(seed),
            .last_ms = 0,
            .last_rand = 0,
        };
    }

    pub fn next(self: *Generator, allocator: std.mem.Allocator, timestamp_ms: u64) ![]u8 {
        const value = self.nextValue(timestamp_ms);
        const out = try allocator.alloc(u8, 26);
        const buf = encodeUlid(value);
        @memcpy(out, buf[0..]);
        return out;
    }

    pub fn nextNow(self: *Generator, io: std.Io, allocator: std.mem.Allocator) ![]u8 {
        const now_ms: u64 = @intCast(std.Io.Clock.now(.real, io).toMilliseconds());
        return self.next(allocator, now_ms);
    }

    fn nextValue(self: *Generator, timestamp_ms: u64) u128 {
        const ts = timestamp_ms & 0xFFFFFFFFFFFF;
        const max_rand: u128 = @as(u128, 1) << 80;

        var rand80: u128 = 0;
        if (ts > self.last_ms) {
            rand80 = self.random80();
        } else {
            rand80 = self.last_rand + 1;
            if (rand80 >= max_rand) rand80 = 0;
        }
        self.last_ms = ts;
        self.last_rand = rand80;

        return (@as(u128, ts) << 80) | rand80;
    }

    fn random80(self: *Generator) u128 {
        const hi = self.prng.random().int(u64);
        const lo = self.prng.random().int(u16);
        return (@as(u128, hi) << 16) | @as(u128, lo);
    }
};

fn encodeUlid(value: u128) [26]u8 {
    const alphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";
    var out: [26]u8 = undefined;
    var v = value;
    var i: usize = 26;
    while (i > 0) {
        i -= 1;
        out[i] = alphabet[@intCast(v & 0x1F)];
        v >>= 5;
    }
    return out;
}

pub fn seedFromTime(io: std.Io) u64 {
    // Mix the wall clock with the pid so concurrent processes spawned in the
    // same millisecond get distinct PRNG seeds (otherwise their first ULID
    // collides on the messages PK and send() fails with a constraint error).
    const ms: u64 = @intCast(std.Io.Clock.now(.real, io).toMilliseconds());
    const pid: u64 = @intCast(std.c.getpid());
    return ms ^ (pid *% 0x9E3779B97F4A7C15);
}

pub fn shortHash(content: []const u8) [6]u8 {
    var hasher = std.hash.Fnv1a_64.init();
    hasher.update(content);
    const hash = hasher.final();

    const hex = "0123456789abcdef";
    var out: [6]u8 = undefined;
    var h = hash;
    for (0..6) |i| {
        out[i] = hex[@intCast(h & 0xf)];
        h >>= 4;
    }
    return out;
}
