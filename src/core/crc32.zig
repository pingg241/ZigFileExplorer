//! CRC-32（zip、gzip、7z、xz 用的那个，多项式 0xEDB88320 反射）。
//! 标准库的 std.hash.Crc32 一次查一个字节的表；这里用 slicing-by-16（16 张表，一次吃 16 字节），
//! 和 std.hash.Crc32 结果一样（测试里对比），接口也一样（init / update / final / hash）。

const std = @import("std");

const poly: u32 = 0xEDB88320;

const tables: [16][256]u32 = blk: {
    @setEvalBranchQuota(200_000);
    var tb: [16][256]u32 = undefined;
    for (0..256) |n| {
        var c: u32 = n;
        for (0..8) |_| c = if (c & 1 != 0) (c >> 1) ^ poly else c >> 1;
        tb[0][n] = c;
    }
    for (0..256) |n| {
        var c = tb[0][n];
        for (1..16) |k| {
            c = tb[0][@as(u8, @truncate(c))] ^ (c >> 8);
            tb[k][n] = c;
        }
    }
    break :blk tb;
};

pub const Crc32 = struct {
    crc: u32 = 0xFFFF_FFFF,

    pub fn init() Crc32 {
        return .{};
    }

    pub fn update(self: *Crc32, bytes: []const u8) void {
        var c = self.crc;
        var i: usize = 0;
        while (i + 16 <= bytes.len) : (i += 16) {
            const a = std.mem.readInt(u32, bytes[i..][0..4], .little) ^ c;
            const b = std.mem.readInt(u32, bytes[i + 4 ..][0..4], .little);
            const d = std.mem.readInt(u32, bytes[i + 8 ..][0..4], .little);
            const e = std.mem.readInt(u32, bytes[i + 12 ..][0..4], .little);
            c = tables[15][a & 0xFF] ^ tables[14][(a >> 8) & 0xFF] ^ tables[13][(a >> 16) & 0xFF] ^ tables[12][a >> 24] ^
                tables[11][b & 0xFF] ^ tables[10][(b >> 8) & 0xFF] ^ tables[9][(b >> 16) & 0xFF] ^ tables[8][b >> 24] ^
                tables[7][d & 0xFF] ^ tables[6][(d >> 8) & 0xFF] ^ tables[5][(d >> 16) & 0xFF] ^ tables[4][d >> 24] ^
                tables[3][e & 0xFF] ^ tables[2][(e >> 8) & 0xFF] ^ tables[1][(e >> 16) & 0xFF] ^ tables[0][e >> 24];
        }
        while (i < bytes.len) : (i += 1) c = tables[0][@as(u8, @truncate(c)) ^ bytes[i]] ^ (c >> 8);
        self.crc = c;
    }

    pub fn final(self: Crc32) u32 {
        return ~self.crc;
    }

    pub fn hash(bytes: []const u8) u32 {
        var c: Crc32 = .{};
        c.update(bytes);
        return c.final();
    }
};

pub const hash = Crc32.hash;

test "和 std.hash.Crc32 一致" {
    var buf: [1000]u8 = undefined;
    for (&buf, 0..) |*b, i| b.* = @truncate(i *% 131 +% (i >> 3));
    for ([_]usize{ 0, 1, 15, 16, 17, 31, 255, 1000 }) |n| {
        try std.testing.expectEqual(std.hash.Crc32.hash(buf[0..n]), hash(buf[0..n]));
    }
    var c = Crc32.init();
    c.update(buf[0..7]);
    c.update(buf[7..500]);
    c.update(buf[500..]);
    try std.testing.expectEqual(std.hash.Crc32.hash(&buf), c.final());
    try std.testing.expectEqual(@as(u32, 0xCBF43926), hash("123456789"));
}
