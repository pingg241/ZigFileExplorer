//! .xz 解压（.tar.xz 用），按 xz 文件格式规范（tukaani 的 xz-file-format.txt）：
//! 先从文件末尾读流尾和索引，得到每个块的位置和解开后的大小，然后各块并行解
//! （`xz -T` 多线程压缩的文件有很多块；单线程压的只有一块，这时块里 LZMA2 也没法再拆）。
//! 块里只认 LZMA2 加可选的 x86（BCJ）、Delta 过滤器——xz 工具默认就是这些；
//! 别的过滤器返回 Unsupported，调用方退回 Zig 标准库的 std.compress.xz。
//!
//! 比 std.compress.xz 快：LZMA2 用 core/lzma.zig（输出缓冲区就是字典），CRC64 用切片 8 表法。

const std = @import("std");
const crc32 = @import("crc32.zig");
const lzma = @import("lzma.zig");
const sevenzip = @import("sevenzip.zig");

pub const Error = error{ BadData, Unsupported, TooBig, OutOfMemory };

const header_magic = [6]u8{ 0xFD, '7', 'z', 'X', 'Z', 0x00 };

const Block = struct {
    /// 块在文件里的偏移和不含填充的大小（块头 + 压缩数据 + 校验）
    in_off: usize,
    unpadded: usize,
    out_off: usize,
    out_len: usize,
    check: u4,
};

fn checkSize(c: u4) usize {
    return switch (c) {
        0 => 0,
        1...3 => 4,
        4...6 => 8,
        7...9 => 16,
        10...12 => 32,
        13...15 => 64,
    };
}

/// 变长整数（每字节低 7 位，最高位 = 后面还有）
fn varint(b: []const u8, i: *usize) Error!u64 {
    var v: u64 = 0;
    var k: u6 = 0;
    while (true) {
        if (i.* >= b.len or k >= 63) return error.BadData;
        const c = b[i.*];
        i.* += 1;
        v |= @as(u64, c & 0x7F) << k;
        if (c & 0x80 == 0) {
            if (c == 0 and k > 0) return error.BadData; // 不允许多余的 0
            return v;
        }
        k += 7;
    }
}

/// 整个解开，返回 `out_alloc` 分配的内存。解开后超过 `limit` 返回 TooBig。
pub fn decompress(gpa: std.mem.Allocator, out_alloc: std.mem.Allocator, bytes: []const u8, limit: usize, threads: usize) Error![]u8 {
    var blocks: std.ArrayList(Block) = .empty;
    defer blocks.deinit(gpa);
    // 从后往前一个流一个流地读（流之间可以有 4 的倍数个 0 作填充）
    var end = bytes.len;
    var streams: usize = 0;
    while (end > 0) {
        if (end % 4 != 0) return error.BadData;
        while (end >= 4 and std.mem.readInt(u32, bytes[end - 4 ..][0..4], .little) == 0) end -= 4;
        if (end == 0) break;
        if (end < 24) return error.BadData;
        const foot = bytes[end - 12 ..][0..12];
        if (foot[10] != 'Y' or foot[11] != 'Z') return error.BadData;
        if (crc32.Crc32.hash(foot[4..10]) != std.mem.readInt(u32, foot[0..4], .little)) return error.BadData;
        const flags = foot[8..10];
        if (flags[0] != 0 or flags[1] & 0xF0 != 0) return error.Unsupported;
        const check: u4 = @intCast(flags[1] & 0x0F);
        const index_size = (@as(usize, std.mem.readInt(u32, foot[4..8], .little)) + 1) * 4;
        if (index_size > end - 12 - 12) return error.BadData;
        const index_start = end - 12 - index_size;
        const index = bytes[index_start..][0..index_size];
        if (crc32.Crc32.hash(index[0 .. index.len - 4]) != std.mem.readInt(u32, index[index.len - 4 ..][0..4], .little)) return error.BadData;
        if (index[0] != 0) return error.BadData;
        var i: usize = 1;
        const n = try varint(index, &i);
        // 先收集这个流的块（偏移从流头往后算），再插到前面
        var stream_blocks: std.ArrayList(Block) = .empty;
        defer stream_blocks.deinit(gpa);
        var total_in: usize = 0;
        var k: u64 = 0;
        while (k < n) : (k += 1) {
            const unpadded = try varint(index, &i);
            const unc = try varint(index, &i);
            if (unpadded < 5 or unpadded > bytes.len) return error.BadData;
            if (unc > limit) return error.TooBig;
            try stream_blocks.append(gpa, .{ .in_off = total_in, .unpadded = @intCast(unpadded), .out_off = 0, .out_len = @intCast(unc), .check = check });
            total_in += std.mem.alignForward(usize, @intCast(unpadded), 4);
            if (total_in > bytes.len) return error.BadData;
        }
        if (i > index.len - 4) return error.BadData;
        for (index[i .. index.len - 4]) |b| if (b != 0) return error.BadData;
        if (total_in + 12 > index_start) return error.BadData;
        const stream_start = index_start - total_in - 12;
        const head = bytes[stream_start..][0..12];
        if (!std.mem.eql(u8, head[0..6], &header_magic)) return error.BadData;
        if (!std.mem.eql(u8, head[6..8], flags)) return error.BadData;
        if (crc32.Crc32.hash(head[6..8]) != std.mem.readInt(u32, head[8..12], .little)) return error.BadData;
        for (stream_blocks.items) |*b| b.in_off += stream_start + 12;
        try blocks.insertSlice(gpa, 0, stream_blocks.items);
        end = stream_start;
        streams += 1;
    }
    if (streams == 0) return error.BadData;
    var total: usize = 0;
    for (blocks.items) |*b| {
        b.out_off = total;
        if (b.out_len > limit - total) return error.TooBig;
        total += b.out_len;
    }
    const out = try out_alloc.alloc(u8, total);
    errdefer out_alloc.free(out);

    var ctx: Ctx = .{ .gpa = gpa, .bytes = bytes, .out = out, .blocks = blocks.items, .threads_each = @max(1, threads / @max(1, blocks.items.len)) };
    const nthreads = @min(@max(1, threads), blocks.items.len, 64);
    var pool: [64]std.Thread = undefined;
    var spawned: usize = 0;
    while (spawned + 1 < nthreads) : (spawned += 1) {
        pool[spawned] = std.Thread.spawn(.{ .stack_size = 256 * 1024 }, Ctx.worker, .{&ctx}) catch break;
    }
    ctx.worker();
    for (pool[0..spawned]) |th| th.join();
    const code = ctx.err.load(.monotonic);
    if (code != 0) return @errorCast(@errorFromInt(code));
    return out;
}

const Ctx = struct {
    gpa: std.mem.Allocator,
    bytes: []const u8,
    out: []u8,
    blocks: []const Block,
    threads_each: usize,
    next: std.atomic.Value(usize) = .init(0),
    err: std.atomic.Value(@Int(.unsigned, @bitSizeOf(anyerror))) = .init(0),

    fn worker(c: *Ctx) void {
        while (c.err.load(.monotonic) == 0) {
            const k = c.next.fetchAdd(1, .monotonic);
            if (k >= c.blocks.len) return;
            const b = c.blocks[k];
            decodeBlock(c.gpa, c.bytes[b.in_off..][0..std.mem.alignForward(usize, b.unpadded, 4)], b.unpadded, b.check, c.out[b.out_off..][0..b.out_len], c.threads_each) catch |e| {
                _ = c.err.cmpxchgStrong(0, @intFromError(e), .monotonic, .monotonic);
                return;
            };
        }
    }
};

const Filter = struct { id: u64, prop: u8 };

fn decodeBlock(gpa: std.mem.Allocator, blk: []const u8, unpadded: usize, check: u4, out: []u8, threads: usize) Error!void {
    if (blk.len < 8 or blk[0] == 0) return error.BadData;
    const hsize = (@as(usize, blk[0]) + 1) * 4;
    if (hsize > blk.len) return error.BadData;
    const h = blk[0..hsize];
    if (crc32.Crc32.hash(h[0 .. hsize - 4]) != std.mem.readInt(u32, h[hsize - 4 ..][0..4], .little)) return error.BadData;
    const flags = h[1];
    if (flags & 0x3C != 0) return error.Unsupported;
    var i: usize = 2;
    var csize: ?u64 = null;
    if (flags & 0x40 != 0) csize = try varint(h[0 .. hsize - 4], &i);
    if (flags & 0x80 != 0) {
        if (try varint(h[0 .. hsize - 4], &i) != out.len) return error.BadData;
    }
    var filters: [4]Filter = undefined;
    const nf = (flags & 3) + 1;
    for (filters[0..nf]) |*f| {
        const fid = try varint(h[0 .. hsize - 4], &i);
        const psize = try varint(h[0 .. hsize - 4], &i);
        if (psize > hsize - 4 - i) return error.BadData;
        const props = h[i..][0..@intCast(psize)];
        i += @intCast(psize);
        f.* = .{ .id = fid, .prop = 0 };
        switch (fid) {
            0x21, 0x03 => {
                if (props.len != 1) return error.BadData;
                f.prop = props[0];
            },
            0x04, 0x0A => {
                // 起始偏移非 0 的少见，交给标准库
                if (props.len == 4 and std.mem.readInt(u32, props[0..4], .little) != 0) return error.Unsupported;
                if (props.len != 0 and props.len != 4) return error.BadData;
            },
            else => return error.Unsupported,
        }
    }
    for (h[i .. hsize - 4]) |b| if (b != 0) return error.BadData;
    if (filters[nf - 1].id != 0x21) return error.Unsupported;
    for (filters[0 .. nf - 1]) |f| if (f.id == 0x21) return error.Unsupported;
    const cs = checkSize(check);
    // 块 = 头 + 压缩数据 + 补齐到 4 字节的 0 + 校验值；unpadded 不含补齐
    if (hsize + cs > unpadded or unpadded > blk.len) return error.BadData;
    const data = blk[hsize .. unpadded - cs];
    for (blk[unpadded - cs .. blk.len - cs]) |b| if (b != 0) return error.BadData;
    if (csize) |c| if (c != data.len) return error.BadData;
    lzma.decodeLzma2Threads(gpa, filters[nf - 1].prop, data, out, threads) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadData => error.BadData,
    };
    // 过滤器从后往前解（编码时 0 号最先作用）
    var fi = nf - 1;
    while (fi > 0) {
        fi -= 1;
        switch (filters[fi].id) {
            0x04 => sevenzip.x86Decode(out),
            0x0A => sevenzip.arm64Decode(out),
            0x03 => sevenzip.deltaDecode(out, @as(usize, filters[fi].prop) + 1),
            else => unreachable,
        }
    }
    const cv = blk[blk.len - cs ..];
    switch (check) {
        0 => {},
        1 => if (crc32.Crc32.hash(out) != std.mem.readInt(u32, cv[0..4], .little)) return error.BadData,
        4 => if (crc64(out) != std.mem.readInt(u64, cv[0..8], .little)) return error.BadData,
        10 => {
            var d: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(out, &d, .{});
            if (!std.mem.eql(u8, &d, cv[0..32])) return error.BadData;
        },
        else => return error.Unsupported,
    }
}

// CRC-64/XZ（ECMA-182 多项式，反射），切片 8 表法：每次处理 8 字节。
const crc64_poly: u64 = 0xC96C5795D7870F42;
const crc64_tables: [8][256]u64 = blk: {
    @setEvalBranchQuota(100_000);
    var tb: [8][256]u64 = undefined;
    for (0..256) |n| {
        var c: u64 = n;
        for (0..8) |_| c = if (c & 1 != 0) (c >> 1) ^ crc64_poly else c >> 1;
        tb[0][n] = c;
    }
    for (0..256) |n| {
        var c = tb[0][n];
        for (1..8) |k| {
            c = tb[0][@as(u8, @truncate(c))] ^ (c >> 8);
            tb[k][n] = c;
        }
    }
    break :blk tb;
};

pub fn crc64(data: []const u8) u64 {
    var c: u64 = ~@as(u64, 0);
    var i: usize = 0;
    while (i + 8 <= data.len) : (i += 8) {
        c ^= std.mem.readInt(u64, data[i..][0..8], .little);
        c = crc64_tables[7][@as(u8, @truncate(c))] ^
            crc64_tables[6][@as(u8, @truncate(c >> 8))] ^
            crc64_tables[5][@as(u8, @truncate(c >> 16))] ^
            crc64_tables[4][@as(u8, @truncate(c >> 24))] ^
            crc64_tables[3][@as(u8, @truncate(c >> 32))] ^
            crc64_tables[2][@as(u8, @truncate(c >> 40))] ^
            crc64_tables[1][@as(u8, @truncate(c >> 48))] ^
            crc64_tables[0][@as(u8, @truncate(c >> 56))];
    }
    while (i < data.len) : (i += 1) c = crc64_tables[0][@as(u8, @truncate(c)) ^ data[i]] ^ (c >> 8);
    return ~c;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test crc64 {
    const data = @embedFile("testdata/lzma_plain.bin");
    try testing.expectEqual(std.hash.crc.@"CRC-64/XZ".hash(data), crc64(data));
    try testing.expectEqual(std.hash.crc.@"CRC-64/XZ".hash("123456789"), crc64("123456789"));
    try testing.expectEqual(@as(u64, 0x995DC9BBDF1939FA), crc64("123456789")); // CRC-64/XZ 的校验值
}

test "xz single and multi block" {
    const gpa = testing.allocator;
    const want = @embedFile("testdata/lzma_plain.bin");
    // 单块（xz 默认，CRC64）
    const a = try decompress(gpa, gpa, @embedFile("testdata/plain.xz"), 1 << 30, 4);
    defer gpa.free(a);
    try testing.expectEqualSlices(u8, want, a);
    // 两个流拼在一起，第二个是多块 + BCJ + SHA-256（xz -T 多线程压缩的那种），中间有流填充
    const b = try decompress(gpa, gpa, @embedFile("testdata/multi.xz"), 1 << 30, 4);
    defer gpa.free(b);
    try testing.expectEqual(want.len * 2, b.len);
    try testing.expectEqualSlices(u8, want, b[0..want.len]);
    try testing.expectEqualSlices(u8, want, b[want.len..]);
    try testing.expectError(error.TooBig, decompress(gpa, gpa, @embedFile("testdata/plain.xz"), 1000, 1));
}

test "xz ARM64 过滤器" {
    const gpa = testing.allocator;
    const out = try decompress(gpa, gpa, @embedFile("testdata/arm64.xz"), 1 << 30, 2);
    defer gpa.free(out);
    try testing.expectEqualSlices(u8, @embedFile("testdata/arm64_plain.bin"), out);
}
