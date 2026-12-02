//! DEFLATE 解码（RFC 1951），整块解到一块连续内存里，和 gzip 封装（RFC 1952）。
//!
//! 为什么不用标准库的 std.compress.flate：它是流式的，先解进 64 KiB 的窗口再拷出去，
//! 每读一个码字都要检查输入够不够。我们打开 tar.gz、解 zip 条目时输出大小事先就知道
//! （gzip 尾部的 ISIZE、zip 中央目录的大小），输出就是字典，可以：
//!   * 64 位位缓冲，一次补 8 字节（无分支补位），一次补够解一个“长度 + 距离”对；
//!   * 查表解码：字面量 / 长度表 11 位、距离表 8 位一级表，长码走二级表，一次查表拿到
//!     码长、额外位数和基值；
//!   * 匹配直接在输出里按 8 字节一块复制（距离 ≥ 8 时）。
//! 离输入、输出末尾近了就换成逐字节检查的慢路径，所以坏数据只会报错，不会越界。
//! 思路和 libdeflate 的解码器一样（https://github.com/ebiggers/libdeflate），代码是按 RFC 自己写的。
//!
//! RFC 1951：https://www.rfc-editor.org/rfc/rfc1951
//! RFC 1952：https://www.rfc-editor.org/rfc/rfc1952

const std = @import("std");
const crc32 = @import("crc32.zig");
const Allocator = std.mem.Allocator;

pub const Error = error{ BadData, TooBig, OutOfMemory };

/// 输出：`buf[0..len]` 是解出来的；`gpa` 非空时不够了会扩容（不超过 `limit`）。
pub const Out = struct {
    buf: []u8,
    len: usize = 0,
    gpa: ?Allocator = null,
    limit: usize = std.math.maxInt(usize),

    fn grow(o: *Out, need: usize) Error!void {
        const want = o.len + need;
        if (want > o.limit) return error.TooBig;
        const gpa = o.gpa orelse return error.TooBig;
        var cap = @max(o.buf.len * 2, 64 * 1024);
        cap = @min(@max(cap, want), o.limit);
        o.buf = gpa.realloc(o.buf, cap) catch return error.OutOfMemory;
    }
};

// ---------------------------------------------------------------- 码表

const Kind = enum(u3) { literal, length, end, sub, invalid };

const Entry = packed struct(u32) {
    /// 要消耗的码字位数（二级表入口：一级表的位数）
    bits: u5 = 0,
    /// 额外位数（二级表入口：二级表的位数）
    extra: u4 = 0,
    kind: Kind = .invalid,
    _: u4 = 0,
    /// 字面量的字节 / 长度或距离的基值 / 二级表的起点
    value: u16 = 0,
};

const litlen_bits = 11;
const dist_bits = 8;
const codelen_bits = 7;
const max_len = 15;

const len_base = [29]u16{ 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258 };
const len_extra = [29]u4{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0 };
const dist_base = [30]u16{ 1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577 };
const dist_extra = [30]u4{ 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13 };

const SymKind = enum { litlen, dist, codelen };

fn symEntry(comptime sk: SymKind, sym: usize, bits: u5) Entry {
    return switch (sk) {
        .litlen => if (sym < 256)
            .{ .bits = bits, .kind = .literal, .value = @intCast(sym) }
        else if (sym == 256)
            .{ .bits = bits, .kind = .end }
        else if (sym < 286)
            .{ .bits = bits, .kind = .length, .extra = len_extra[sym - 257], .value = len_base[sym - 257] }
        else
            .{ .bits = bits, .kind = .invalid },
        .dist => if (sym < 30)
            .{ .bits = bits, .kind = .length, .extra = dist_extra[sym], .value = dist_base[sym] }
        else
            .{ .bits = bits, .kind = .invalid },
        .codelen => .{ .bits = bits, .kind = .literal, .value = @intCast(sym) },
    };
}

/// 按码长建一级表（`primary` 位）加二级表。返回 false = 码长不合法（超额，或者不完整且不止一个码）。
fn build(comptime sk: SymKind, comptime primary: u5, table: []Entry, lens: []const u8) bool {
    var count: [max_len + 1]u16 = @splat(0);
    var maxl: u5 = 0;
    for (lens) |l| {
        count[l] += 1;
        if (l > maxl) maxl = @intCast(l);
    }
    count[0] = 0;
    // 检查超额 / 不完整（RFC 1951 3.2.2；zlib 也只放过“只有一个码”的不完整码）
    var left: i32 = 1;
    for (1..max_len + 1) |l| {
        left = left * 2 - @as(i32, count[l]);
        if (left < 0) return false;
    }
    const pn: usize = @as(usize, 1) << primary;
    @memset(table[0..pn], .{ .kind = .invalid });
    if (maxl == 0) return true; // 没有码（只用于距离表：全是字面量的块）
    if (left > 0 and maxl != 1) return false;

    var next: [max_len + 2]u16 = @splat(0);
    {
        var code: u16 = 0;
        for (1..max_len + 1) |l| {
            code = (code + count[l - 1]) << 1;
            next[l] = code;
        }
    }
    const sub_bits: u5 = if (maxl > primary) maxl - primary else 0;
    const sub_size: usize = @as(usize, 1) << sub_bits;
    var sub_next: usize = pn; // 下一个二级表放哪
    for (lens, 0..) |l8, sym| {
        if (l8 == 0) continue;
        const l: u5 = @intCast(l8);
        const code = next[l];
        next[l] += 1;
        // 码字按高位在前定义，位流是低位在前：反过来
        const rev: usize = @bitReverse(code) >> @as(u4, @intCast(16 - @as(u8, l)));
        if (l <= primary) {
            const e = symEntry(sk, sym, l);
            var i = rev;
            while (i < pn) : (i += @as(usize, 1) << l) table[i] = e;
        } else {
            const prefix = rev & (pn - 1);
            if (table[prefix].kind != .sub) {
                if (sub_next + sub_size > table.len) return false;
                table[prefix] = .{ .bits = primary, .extra = @intCast(sub_bits), .kind = .sub, .value = @intCast(sub_next) };
                @memset(table[sub_next..][0..sub_size], .{ .kind = .invalid });
                sub_next += sub_size;
            }
            const base = table[prefix].value;
            const rl: u5 = l - primary;
            const e = symEntry(sk, sym, rl);
            var i = rev >> primary;
            while (i < sub_size) : (i += @as(usize, 1) << rl) table[base + i] = e;
        }
    }
    return true;
}

// 二级表最多：每个长码一个前缀 × 2^(15 - 一级位数)
const litlen_cap = (1 << litlen_bits) + 288 * (1 << (max_len - litlen_bits));
const dist_cap = (1 << dist_bits) + 32 * (1 << (max_len - dist_bits));

// ---------------------------------------------------------------- 位读取

const Bits = struct {
    in: []const u8,
    pos: usize = 0,
    buf: u64 = 0,
    left: u6 = 0,
    /// 读过了输入末尾补的 0 字节数（解完时检查没被真正用到）
    over: usize = 0,

    /// 快路径：至少还有 8 字节输入时一次补满到 56 位以上。
    inline fn refillFast(b: *Bits) void {
        b.buf |= std.mem.readInt(u64, b.in[b.pos..][0..8], .little) << b.left;
        b.pos += (63 - @as(usize, b.left)) >> 3;
        b.left |= 56;
    }

    /// 慢路径：逐字节补到至少 `n` 位，输入没了补 0。
    fn refill(b: *Bits, n: u6) void {
        while (b.left < n) {
            const byte: u64 = if (b.pos < b.in.len) b.in[b.pos] else blk: {
                b.over += 1;
                break :blk 0;
            };
            b.pos += 1;
            b.buf |= byte << b.left;
            b.left += 8;
        }
    }

    inline fn peek(b: *const Bits, n: u6) u64 {
        return b.buf & ((@as(u64, 1) << n) - 1);
    }

    inline fn drop(b: *Bits, n: u6) void {
        b.buf >>= n;
        b.left -= n;
    }

    fn take(b: *Bits, n: u6) u32 {
        b.refill(n);
        const v: u32 = @intCast(b.peek(n));
        b.drop(n);
        return v;
    }

    /// 丢掉不满一字节的位，把缓冲里整字节的部分还回输入（存储块、流结束时用）。
    fn alignByte(b: *Bits) Error!void {
        b.drop(b.left & 7);
        const back: usize = b.left >> 3;
        if (back < b.over) return error.BadData;
        b.pos -= back;
        if (b.pos > b.in.len) return error.BadData;
        b.over = 0;
        b.buf = 0;
        b.left = 0;
    }

    fn truncated(b: *const Bits) bool {
        return b.over > (b.left >> 3);
    }
};

inline fn decode(b: *Bits, table: []const Entry, comptime primary: u6) Entry {
    var e = table[@intCast(b.peek(primary))];
    if (e.kind == .sub) {
        b.drop(primary);
        e = table[e.value + @as(usize, @intCast(b.peek(e.extra)))];
    }
    b.drop(e.bits);
    return e;
}

// ---------------------------------------------------------------- 解码

/// 解码表（约 88 KiB）：解很多个流时（zip 的每个条目）分配一个反复用。
pub const Decoder = struct {
    litlen: [litlen_cap]Entry = undefined,
    dist: [dist_cap]Entry = undefined,
    fixed_built: bool = false,
    fixed_litlen: [litlen_cap]Entry = undefined,
    fixed_dist: [dist_cap]Entry = undefined,
};

/// 解一个 raw deflate 流，追加到 `out`。返回用掉的输入字节数（最后一个块结束处按字节对齐）。
pub fn inflate(out: *Out, in: []const u8) Error!usize {
    const d = std.heap.page_allocator.create(Decoder) catch return error.OutOfMemory;
    defer std.heap.page_allocator.destroy(d);
    d.fixed_built = false;
    return inflateWith(d, out, in);
}

pub fn inflateWith(d: *Decoder, out: *Out, in: []const u8) Error!usize {
    var b: Bits = .{ .in = in };
    while (true) {
        const hdr = b.take(3);
        const final = hdr & 1 != 0;
        switch (hdr >> 1) {
            0 => try stored(&b, out),
            1 => {
                if (!d.fixed_built) {
                    var lens: [288]u8 = undefined;
                    @memset(lens[0..144], 8);
                    @memset(lens[144..256], 9);
                    @memset(lens[256..280], 7);
                    @memset(lens[280..288], 8);
                    _ = build(.litlen, litlen_bits, &d.fixed_litlen, &lens);
                    var dl: [32]u8 = @splat(5);
                    _ = build(.dist, dist_bits, &d.fixed_dist, &dl);
                    d.fixed_built = true;
                }
                try block(&b, out, &d.fixed_litlen, &d.fixed_dist);
            },
            2 => {
                try dynamicHeader(&b, d);
                try block(&b, out, &d.litlen, &d.dist);
            },
            else => return error.BadData,
        }
        if (b.truncated()) return error.BadData;
        if (final) break;
    }
    try b.alignByte();
    return b.pos;
}

fn stored(b: *Bits, out: *Out) Error!void {
    try b.alignByte();
    if (b.in.len - b.pos < 4) return error.BadData;
    const len = std.mem.readInt(u16, b.in[b.pos..][0..2], .little);
    const nlen = std.mem.readInt(u16, b.in[b.pos + 2 ..][0..2], .little);
    if (len != ~nlen) return error.BadData;
    b.pos += 4;
    if (b.in.len - b.pos < len) return error.BadData;
    if (out.buf.len - out.len < len) try out.grow(len);
    @memcpy(out.buf[out.len..][0..len], b.in[b.pos..][0..len]);
    out.len += len;
    b.pos += len;
}

fn dynamicHeader(b: *Bits, d: *Decoder) Error!void {
    const hlit = b.take(5) + 257;
    const hdist = b.take(5) + 1;
    const hclen = b.take(4) + 4;
    if (hlit > 286 or hdist > 30) return error.BadData;
    const order = [19]u8{ 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 };
    var cl_lens: [19]u8 = @splat(0);
    for (order[0..hclen]) |o| cl_lens[o] = @intCast(b.take(3));
    var cl_table: [1 << codelen_bits]Entry = undefined;
    if (!build(.codelen, codelen_bits, &cl_table, &cl_lens)) return error.BadData;

    var lens: [286 + 30]u8 = @splat(0);
    const total = hlit + hdist;
    var i: usize = 0;
    while (i < total) {
        b.refill(14); // 码字最多 7 位 + 额外最多 7 位
        const e = decode(b, &cl_table, codelen_bits);
        if (e.kind != .literal) return error.BadData;
        const sym = e.value;
        if (sym < 16) {
            lens[i] = @intCast(sym);
            i += 1;
            continue;
        }
        const rep: usize, const val: u8 = switch (sym) {
            16 => blk: {
                if (i == 0) return error.BadData;
                const r: usize = 3 + @as(usize, @intCast(b.peek(2)));
                b.drop(2);
                break :blk .{ r, lens[i - 1] };
            },
            17 => blk: {
                const r: usize = 3 + @as(usize, @intCast(b.peek(3)));
                b.drop(3);
                break :blk .{ r, 0 };
            },
            else => blk: {
                const r: usize = 11 + @as(usize, @intCast(b.peek(7)));
                b.drop(7);
                break :blk .{ r, 0 };
            },
        };
        if (i + rep > total) return error.BadData;
        @memset(lens[i..][0..rep], val);
        i += rep;
    }
    if (b.truncated()) return error.BadData;
    if (lens[256] == 0) return error.BadData; // 没有块结束码
    if (!build(.litlen, litlen_bits, &d.litlen, lens[0..hlit])) return error.BadData;
    if (!build(.dist, dist_bits, &d.dist, lens[hlit..total])) return error.BadData;
}

/// 快路径要的余量：输入至少 16 字节（补位读 8 字节），输出至少一个最长匹配 + 8 字节块复制的富余。
const in_margin = 16;
const out_margin = 258 + 16;

fn block(b: *Bits, out: *Out, litlen: []const Entry, dist: []const Entry) Error!void {
    while (true) {
        // ---- 快路径
        while (b.pos + in_margin <= b.in.len and out.len + out_margin <= out.buf.len) {
            b.refillFast();
            var e = decode(b, litlen, litlen_bits);
            if (e.kind == .literal) {
                out.buf[out.len] = @intCast(e.value);
                out.len += 1;
                // 位还够的话接着解一个字面量（最常见），省一次补位
                if (b.left >= max_len) {
                    e = decode(b, litlen, litlen_bits);
                    if (e.kind == .literal) {
                        out.buf[out.len] = @intCast(e.value);
                        out.len += 1;
                        continue;
                    }
                } else continue;
            }
            switch (e.kind) {
                .literal => unreachable,
                .end => return,
                .length => {},
                else => return error.BadData,
            }
            if (b.left < 48) b.refillFast();
            const len: usize = e.value + @as(usize, @intCast(b.peek(e.extra)));
            b.drop(e.extra);
            const de = decode(b, dist, dist_bits);
            if (de.kind != .length) return error.BadData;
            const dst: usize = de.value + @as(usize, @intCast(b.peek(de.extra)));
            b.drop(de.extra);
            if (dst > out.len) return error.BadData;
            copyMatchFast(out.buf, out.len, dst, len);
            out.len += len;
        }
        // ---- 慢路径：每一步都检查
        b.refill(max_len);
        const e = decode(b, litlen, litlen_bits);
        switch (e.kind) {
            .literal => {
                if (out.len == out.buf.len) try out.grow(1);
                out.buf[out.len] = @intCast(e.value);
                out.len += 1;
            },
            .end => return,
            .length => {
                b.refill(e.extra);
                const len: usize = e.value + @as(usize, @intCast(b.peek(e.extra)));
                b.drop(e.extra);
                b.refill(max_len);
                const de = decode(b, dist, dist_bits);
                if (de.kind != .length) return error.BadData;
                b.refill(de.extra);
                const dst: usize = de.value + @as(usize, @intCast(b.peek(de.extra)));
                b.drop(de.extra);
                if (dst > out.len) return error.BadData;
                if (out.buf.len - out.len < len) try out.grow(len);
                var k: usize = 0;
                while (k < len) : (k += 1) out.buf[out.len + k] = out.buf[out.len + k - dst];
                out.len += len;
            },
            else => return error.BadData,
        }
        if (b.truncated()) return error.BadData;
    }
}

/// 在 `buf` 里把 `at - dist` 开始的 `len` 字节复制到 `at`（可以重叠）。调用方保证 `at + len + 16 <= buf.len`。
inline fn copyMatchFast(buf: []u8, at: usize, dist: usize, len: usize) void {
    var src = at - dist;
    var dst = at;
    const end = at + len;
    if (dist >= 8) {
        // 每次 8 字节；源和目的至少隔 8 字节，所以每块读到的都是已经写好的
        while (dst < end) {
            const v = std.mem.readInt(u64, buf[src..][0..8], .little);
            std.mem.writeInt(u64, buf[dst..][0..8], v, .little);
            src += 8;
            dst += 8;
        }
    } else if (dist == 1) {
        @memset(buf[dst..][0..len], buf[src]);
    } else {
        while (dst < end) : ({
            src += 1;
            dst += 1;
        }) buf[dst] = buf[src];
    }
}

// ---------------------------------------------------------------- gzip

/// 解开 gzip（可以是几个成员首尾相接，RFC 1952 2.2），校验每个成员的 CRC-32 和 ISIZE。
/// 输出不超过 `limit` 字节；返回的内存用 `gpa` 释放。
pub fn gunzip(gpa: Allocator, bytes: []const u8, limit: usize) Error![]u8 {
    // 尾部 ISIZE（最后一个成员的大小 mod 2^32）当初始容量：只有一个成员时（最常见）一次分配到位
    var hint: usize = 64 * 1024;
    if (bytes.len >= 18) hint = @max(hint, std.mem.readInt(u32, bytes[bytes.len - 4 ..][0..4], .little));
    // deflate 最多压到约 1/1032：ISIZE 比这还大就是假的，别先分配那么多
    hint = @min(hint + out_margin, limit, bytes.len *| 1032 + out_margin);
    var out: Out = .{ .buf = gpa.alloc(u8, hint) catch return error.OutOfMemory, .gpa = gpa, .limit = limit };
    errdefer gpa.free(out.buf);
    const d = std.heap.page_allocator.create(Decoder) catch return error.OutOfMemory;
    defer std.heap.page_allocator.destroy(d);
    d.fixed_built = false;

    var pos: usize = 0;
    while (true) {
        pos += try gzipHeader(bytes[pos..]);
        const start = out.len;
        pos += try inflateWith(d, &out, bytes[pos..]);
        if (bytes.len - pos < 8) return error.BadData;
        const crc = std.mem.readInt(u32, bytes[pos..][0..4], .little);
        const size_mod = std.mem.readInt(u32, bytes[pos + 4 ..][0..4], .little);
        pos += 8;
        const got = out.buf[start..out.len];
        if (@as(u32, @truncate(got.len)) != size_mod or crc32.Crc32.hash(got) != crc) return error.BadData;
        if (bytes.len - pos < 2 or bytes[pos] != 0x1F or bytes[pos + 1] != 0x8B) break;
    }
    if (out.len == out.buf.len) return out.buf;
    return gpa.realloc(out.buf, out.len) catch error.OutOfMemory; // 失败时 errdefer 释放
}

/// gzip 成员头的长度。
fn gzipHeader(b: []const u8) Error!usize {
    if (b.len < 10 or b[0] != 0x1F or b[1] != 0x8B or b[2] != 8) return error.BadData;
    const flg = b[3];
    if (flg & 0xE0 != 0) return error.BadData; // 保留位
    var p: usize = 10;
    if (flg & 0x04 != 0) { // FEXTRA
        if (b.len < p + 2) return error.BadData;
        p += 2 + @as(usize, std.mem.readInt(u16, b[p..][0..2], .little));
    }
    inline for (.{ 0x08, 0x10 }) |f| if (flg & f != 0) { // FNAME、FCOMMENT：以 0 结尾
        const z = std.mem.indexOfScalarPos(u8, b, p, 0) orelse return error.BadData;
        p = z + 1;
    };
    if (flg & 0x02 != 0) p += 2; // FHCRC
    if (p > b.len) return error.BadData;
    return p;
}

// ---------------------------------------------------------------- 测试

const t = std.testing;

fn repeat(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    const arr = comptime blk: {
        var out: [s.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(out[i * s.len ..][0..s.len], s);
        break :blk out;
    };
    return &arr;
}

fn stdCompress(gpa: Allocator, data: []const u8, container: std.compress.flate.Container, level: std.compress.flate.Compress.Options) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try aw.ensureUnusedCapacity(64);
    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);
    var c = try std.compress.flate.Compress.init(&aw.writer, window, container, level);
    try c.writer.writeAll(data);
    try c.finish();
    return aw.toOwnedSlice();
}

fn testData(gpa: Allocator, n: usize, seed: u64) ![]u8 {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    const words = [_][]const u8{ "alpha ", "beta ", "gamma ", "zig ", "deflate ", "资源管理器 ", "\x00\x01\x02", "aaaaaaaaaaaaaaaaaaaaaaaaaaaa", "\n" };
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    while (out.items.len < n) {
        if (r.uintLessThan(u8, 10) == 0) {
            try out.append(gpa, r.int(u8)); // 偶尔来点随机字节
        } else try out.appendSlice(gpa, words[r.uintLessThan(usize, words.len)]);
    }
    out.shrinkRetainingCapacity(n);
    return out.toOwnedSlice(gpa);
}

test "inflate：和标准库压缩的结果对得上（各种大小、级别）" {
    const gpa = t.allocator;
    const sizes = [_]usize{ 0, 1, 7, 300, 5000, 70_000, 400_000 };
    const levels = [_]std.compress.flate.Compress.Options{ .fastest, .default, .best };
    for (sizes, 0..) |n, si| for (levels) |lv| {
        const data = try testData(gpa, n, si * 7 + 1);
        defer gpa.free(data);
        const z = try stdCompress(gpa, data, .raw, lv);
        defer gpa.free(z);
        // 输出缓冲正好大小（全靠慢路径收尾）和可以扩容两种
        const exact = try gpa.alloc(u8, n);
        defer gpa.free(exact);
        var o1: Out = .{ .buf = exact };
        const used = try inflate(&o1, z);
        try t.expectEqual(z.len, used);
        try t.expectEqualSlices(u8, data, o1.buf[0..o1.len]);
        var o2: Out = .{ .buf = &.{}, .gpa = gpa };
        defer gpa.free(o2.buf);
        _ = try inflate(&o2, z);
        try t.expectEqualSlices(u8, data, o2.buf[0..o2.len]);
    };
}

test "inflate：固定码表、存储块（Python zlib 生成）" {
    // zlib.compressobj(9, DEFLATED, -15, 9, Z_FIXED) 压 b"hello hello hello world\n" * 3
    const fixed = [_]u8{ 0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0x57, 0xc8, 0x40, 0x22, 0xcb, 0xf3, 0x8b, 0x72, 0x52, 0xb8, 0x32, 0x48, 0x14, 0x07, 0x00 };
    var buf: [200]u8 = undefined;
    var o: Out = .{ .buf = &buf };
    try t.expectEqual(fixed.len, try inflate(&o, &fixed));
    try t.expectEqualSlices(u8, repeat("hello hello hello world\n", 3), o.buf[0..o.len]);
    // 三段接起来：级别 0（存储块）+ Z_SYNC_FLUSH，Z_FIXED + Z_SYNC_FLUSH，级别 9 + Z_FINISH
    const mixed = [_]u8{ 0x00, 0x0c, 0x00, 0xf3, 0xff, 0x73, 0x74, 0x6f, 0x72, 0x65, 0x64, 0x20, 0x70, 0x61, 0x72, 0x74, 0x20, 0x00, 0x00, 0x00, 0xff, 0xff, 0x4a, 0xcb, 0xac, 0x48, 0x4d, 0x51, 0x28, 0x48, 0x2c, 0x2a, 0x51, 0x48, 0x43, 0x30, 0x01, 0x00, 0x00, 0x00, 0xff, 0xff, 0x4b, 0xa9, 0xcc, 0x4b, 0xcc, 0xcd, 0x4c, 0x56, 0x48, 0x19, 0xa5, 0x07, 0x05, 0x0d, 0x00 };
    var big: [600]u8 = undefined;
    o = .{ .buf = &big };
    try t.expectEqual(mixed.len, try inflate(&o, &mixed));
    try t.expectEqualSlices(u8, "stored part fixed part fixed part " ++ repeat("dynamic ", 50), o.buf[0..o.len]);
}

test "inflate：手工拼的存储块" {
    // 存储块：BFINAL=1 BTYPE=00，对齐后 LEN=5 NLEN=~5，"abcde"
    const st = [_]u8{ 0x01, 0x05, 0x00, 0xFA, 0xFF, 'a', 'b', 'c', 'd', 'e' };
    var buf: [16]u8 = undefined;
    var o: Out = .{ .buf = &buf };
    try t.expectEqual(st.len, try inflate(&o, &st));
    try t.expectEqualSlices(u8, "abcde", o.buf[0..o.len]);
    // LEN 和 NLEN 对不上
    const bad = [_]u8{ 0x01, 0x05, 0x00, 0xFA, 0xFE, 'a', 'b', 'c', 'd', 'e' };
    o = .{ .buf = &buf };
    try t.expectError(error.BadData, inflate(&o, &bad));
    // 输出放不下（不能扩容）
    var small: [3]u8 = undefined;
    o = .{ .buf = &small };
    try t.expectError(error.TooBig, inflate(&o, &st));
}

test "inflate：坏数据和截断只报错" {
    const gpa = t.allocator;
    const data = try testData(gpa, 50_000, 99);
    defer gpa.free(data);
    const z = try stdCompress(gpa, data, .raw, .default);
    defer gpa.free(z);
    var prng: std.Random.DefaultPrng = .init(5);
    const r = prng.random();
    const tmp = try gpa.dupe(u8, z);
    defer gpa.free(tmp);
    for (0..300) |_| {
        @memcpy(tmp, z);
        for (0..1 + r.uintLessThan(usize, 4)) |_| tmp[r.uintLessThan(usize, tmp.len)] ^= @as(u8, 1) << r.int(u3);
        const cut = if (r.boolean()) tmp.len else r.uintLessThan(usize, tmp.len);
        var o: Out = .{ .buf = &.{}, .gpa = gpa, .limit = 200_000 };
        defer gpa.free(o.buf);
        _ = inflate(&o, tmp[0..cut]) catch continue;
    }
    // 截断一定报错
    for ([_]usize{ 0, 1, z.len / 2, z.len - 1 }) |cut| {
        var o: Out = .{ .buf = &.{}, .gpa = gpa };
        defer gpa.free(o.buf);
        try t.expectError(error.BadData, inflate(&o, z[0..cut]));
    }
}

test "gunzip：单个成员、几个成员相接、校验错" {
    const gpa = t.allocator;
    const a = try testData(gpa, 100_000, 3);
    defer gpa.free(a);
    const b = try testData(gpa, 3_000, 4);
    defer gpa.free(b);
    const ga = try stdCompress(gpa, a, .gzip, .default);
    defer gpa.free(ga);
    const gb = try stdCompress(gpa, b, .gzip, .fastest);
    defer gpa.free(gb);
    const one = try gunzip(gpa, ga, 1 << 30);
    defer gpa.free(one);
    try t.expectEqualSlices(u8, a, one);
    const cat = try std.mem.concat(gpa, u8, &.{ ga, gb, ga });
    defer gpa.free(cat);
    const three = try gunzip(gpa, cat, 1 << 30);
    defer gpa.free(three);
    const want = try std.mem.concat(gpa, u8, &.{ a, b, a });
    defer gpa.free(want);
    try t.expectEqualSlices(u8, want, three);
    try t.expectError(error.TooBig, gunzip(gpa, cat, a.len + 10));
    const bad = try gpa.dupe(u8, ga);
    defer gpa.free(bad);
    bad[bad.len - 6] ^= 1; // CRC 错
    try t.expectError(error.BadData, gunzip(gpa, bad, 1 << 30));
}
