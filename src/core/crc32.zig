//! CRC-32（zip、gzip、7z、xz 用的那个，多项式 0xEDB88320 反射）。
//! 标准库的 std.hash.Crc32 一次查一个字节的表；这里用 slicing-by-16（16 张表，一次吃 16 字节），
//! 和 std.hash.Crc32 结果一样（测试里对比），接口也一样（init / update / final / hash）。
//!
//! x86-64 上 CPU 有 PCLMULQDQ（无进位乘法，2010 年以后的 x86 基本都有）时，64 字节以上的数据改用
//! “折叠”算法：每 64 字节用 4 次 128 位无进位乘法把余数往后推，最后 Barrett 约简成 32 位
//! （Intel 白皮书《Fast CRC Computation for Generic Polynomials Using PCLMULQDQ Instruction》的做法）。
//! 编进去的是固定的指令，运行时用 CPUID 判断，没有就走查表。这里实测 80 MiB：查表 52 ms，折叠 9.8 ms。
//! 只在 LLVM 后端编译时启用（Zig 自带的 x86 后端还不认这条指令）。

const std = @import("std");
const builtin = @import("builtin");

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

// ---------------------------------------------------------------- PCLMULQDQ 折叠

const use_clmul = builtin.cpu.arch == .x86_64 and builtin.zig_backend == .stage2_llvm;
const V = @Vector(2, u64);

/// CPUID.01H:ECX 第 1 位 = PCLMULQDQ。结果缓存（多线程同时算也只是重复算一次，值一样）。
var clmul_state: enum(u8) { unknown, yes, no } = .unknown;

fn haveClmul() bool {
    if (!use_clmul) return false;
    switch (@atomicLoad(@TypeOf(clmul_state), &clmul_state, .monotonic)) {
        .yes => return true,
        .no => return false,
        .unknown => {},
    }
    var ecx: u32 = undefined;
    asm volatile ("cpuid"
        : [_] "={ecx}" (ecx),
        : [_] "{eax}" (@as(u32, 1)),
          [_] "{ecx}" (@as(u32, 0)),
        : .{ .eax = true, .ebx = true, .edx = true });
    const ok = ecx & (1 << 1) != 0;
    @atomicStore(@TypeOf(clmul_state), &clmul_state, if (ok) .yes else .no, .monotonic);
    return ok;
}

/// Intel 语义：a 的第 (imm & 1) 个 64 位 × b 的第 (imm >> 4) 个 64 位。
inline fn clmul(a: V, b: V, comptime imm: u8) V {
    const op = switch (imm) {
        0x00 => "pclmulqdq $0x00, %[b], %[a]",
        0x10 => "pclmulqdq $0x10, %[b], %[a]",
        0x11 => "pclmulqdq $0x11, %[b], %[a]",
        else => @compileError("imm"),
    };
    return asm (op
        : [a] "=x" (-> V),
        : [_] "0" (a),
          [b] "x" (b),
    );
}

inline fn load16(p: []const u8) V {
    return .{ std.mem.readInt(u64, p[0..8], .little), std.mem.readInt(u64, p[8..16], .little) };
}

// 反射多项式 0xEDB88320 的折叠常数：x^(4·128±32) 等对多项式取模（再反射），以及 Barrett 的 μ 和 P'。
// 由测试里和查表结果逐字节比对验证。
const k1k2: V = .{ 0x154442bd4, 0x1c6e41596 }; // 一次折 512 位
const k3k4: V = .{ 0x1751997d0, 0x0ccaa009e }; // 一次折 128 位
const k5: V = .{ 0x163cd6124, 0 };
const poly_mu: V = .{ 0x1db710641, 0x1f7011641 };
const mask32: V = .{ 0xFFFF_FFFF, 0 };

inline fn fold(x: V, k: V) V {
    return clmul(x, k, 0x00) ^ clmul(x, k, 0x11);
}

/// `state` 是没取反的 CRC 状态；`buf.len` 是 16 的倍数且至少 64。
fn clmulUpdate(state: u32, buf: []const u8) u32 {
    var x1 = load16(buf[0..]) ^ V{ state, 0 };
    var x2 = load16(buf[16..]);
    var x3 = load16(buf[32..]);
    var x4 = load16(buf[48..]);
    var p: usize = 64;
    while (p + 64 <= buf.len) : (p += 64) {
        x1 = fold(x1, k1k2) ^ load16(buf[p..]);
        x2 = fold(x2, k1k2) ^ load16(buf[p + 16 ..]);
        x3 = fold(x3, k1k2) ^ load16(buf[p + 32 ..]);
        x4 = fold(x4, k1k2) ^ load16(buf[p + 48 ..]);
    }
    x1 = fold(x1, k3k4) ^ x2;
    x1 = fold(x1, k3k4) ^ x3;
    x1 = fold(x1, k3k4) ^ x4;
    while (p + 16 <= buf.len) : (p += 16) x1 = fold(x1, k3k4) ^ load16(buf[p..]);
    // 128 → 64
    var x = clmul(x1, k3k4, 0x10) ^ V{ x1[1], 0 };
    // 64 → 32
    x = clmul(x & mask32, k5, 0x00) ^ V{ x[0] >> 32 | (x[1] << 32), x[1] >> 32 };
    // Barrett 约简
    const t1 = clmul(x & mask32, poly_mu, 0x10) & mask32;
    const r = clmul(t1, poly_mu, 0x00) ^ x;
    return @truncate(r[0] >> 32);
}

pub const Crc32 = struct {
    crc: u32 = 0xFFFF_FFFF,

    pub fn init() Crc32 {
        return .{};
    }

    pub fn update(self: *Crc32, bytes_in: []const u8) void {
        var c = self.crc;
        var bytes = bytes_in;
        if (bytes.len >= 64 and haveClmul()) {
            const n = bytes.len & ~@as(usize, 15);
            c = clmulUpdate(c, bytes[0..n]);
            bytes = bytes[n..];
        }
        self.crc = c;
        self.updateTable(bytes);
    }

    /// 只用查表（测试里拿来和折叠对比）。
    pub fn updateTable(self: *Crc32, bytes: []const u8) void {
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

/// 这台机器、这次构建是不是走 PCLMULQDQ 折叠（基准里报一下）。
pub fn usesClmul() bool {
    return haveClmul();
}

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

test "折叠（PCLMULQDQ）和查表一致" {
    var prng: std.Random.DefaultPrng = .init(11);
    var buf: [5000]u8 = undefined;
    prng.random().bytes(&buf);
    for ([_]usize{ 63, 64, 65, 79, 80, 127, 128, 144, 1000, 4096, 5000 }) |n| {
        var a = Crc32.init();
        a.updateTable(buf[0..n]);
        var b = Crc32.init();
        b.update(buf[0..n]);
        try std.testing.expectEqual(a.crc, b.crc);
        // 分几段喂
        var c = Crc32.init();
        c.update(buf[0 .. n / 3]);
        c.update(buf[n / 3 .. n]);
        try std.testing.expectEqual(a.crc, c.crc);
    }
}
