//! LZMA / LZMA2 解码（7z 用），整段解到一块事先分配好的内存里。
//!
//! 按 Igor Pavlov 的 LZMA 规范（lzma-specification.txt，LZMA SDK 的 DOC 目录）写的：
//! 区间解码器、字面量 / 匹配 / 重复匹配的判定树、长度和距离解码都和规范的参考代码一一对应。
//! 不同的是规范里用环形窗口，这里输出缓冲区本身就是窗口（规范 “The RAM usage for Sliding Window”
//! 一节说的第一种情况：整个流解到一块内存，不用另外的窗口）——匹配直接从前面的输出里拷，
//! 不重叠时一次 memcpy。
//!
//! Zig 标准库也有 std.compress.lzma，但它是流式的：每个字节都经过可增长的环形缓冲区，
//! 解 7z 这种大小已知的块用不上。
//!
//! LZMA2 是在 LZMA 外面分块：控制字节 0 结束，1 / 2 不压缩的块（1 同时重置字典），
//! 0x80 以上是 LZMA 块，第 5、6 位表示重置什么（0 不重置，1 重置状态，2 再加新属性，3 再加重置字典）；
//! 每个 LZMA 块重新初始化区间解码器（和 std/compress/lzma2.zig 的解析一致）。

const std = @import("std");

pub const Error = error{ BadData, OutOfMemory };

const RangeDecoder = struct {
    in: []const u8,
    pos: usize,
    range: u32 = 0xFFFF_FFFF,
    code: u32 = 0,

    fn init(in: []const u8) Error!RangeDecoder {
        if (in.len < 5 or in[0] != 0) return error.BadData;
        return .{ .in = in, .pos = 5, .code = std.mem.readInt(u32, in[1..5], .big) };
    }

    /// 读过头时补 0，最后看 `overrun` 判断数据不完整
    inline fn byte(r: *RangeDecoder) u8 {
        const p = r.pos;
        r.pos += 1;
        return if (p < r.in.len) r.in[p] else 0;
    }

    fn overrun(r: *const RangeDecoder) bool {
        return r.pos > r.in.len;
    }

    inline fn normalize(r: *RangeDecoder) void {
        if (r.range < (1 << 24)) {
            r.range <<= 8;
            r.code = (r.code << 8) | r.byte();
        }
    }

    inline fn bit(r: *RangeDecoder, p: *u16) u32 {
        const v: u32 = p.*;
        const bound = (r.range >> 11) * v;
        if (r.code < bound) {
            p.* = @intCast(v + ((2048 - v) >> 5));
            r.range = bound;
            r.normalize();
            return 0;
        }
        p.* = @intCast(v - (v >> 5));
        r.code -= bound;
        r.range -= bound;
        r.normalize();
        return 1;
    }

    fn direct(r: *RangeDecoder, n: u32) u32 {
        var res: u32 = 0;
        var k = n;
        while (k > 0) : (k -= 1) {
            r.range >>= 1;
            r.code -%= r.range;
            const mask = 0 -% (r.code >> 31);
            r.code +%= r.range & mask;
            r.normalize();
            res = (res << 1) +% (mask +% 1);
        }
        return res;
    }

    inline fn tree(r: *RangeDecoder, probs: []u16, comptime bits: u5) u32 {
        var m: u32 = 1;
        inline for (0..bits) |_| m = (m << 1) + r.bit(&probs[m]);
        return m - (1 << bits);
    }

    inline fn reverse(r: *RangeDecoder, probs: []u16, bits: u32) u32 {
        var m: u32 = 1;
        var sym: u32 = 0;
        var i: u5 = 0;
        while (i < bits) : (i += 1) {
            const b = r.bit(&probs[m]);
            m = (m << 1) + b;
            sym |= b << i;
        }
        return sym;
    }
};

const prob_init: u16 = 1024;
const num_states = 12;
const pos_bits_max = 4;
const end_pos_model = 14;
const full_distances = 1 << (end_pos_model >> 1);
const align_bits = 4;
const len_to_pos_states = 4;

const LenDecoder = struct {
    choice: u16 = prob_init,
    choice2: u16 = prob_init,
    low: [1 << pos_bits_max][1 << 3]u16 = @splat(@splat(prob_init)),
    mid: [1 << pos_bits_max][1 << 3]u16 = @splat(@splat(prob_init)),
    high: [1 << 8]u16 = @splat(prob_init),

    inline fn decode(d: *LenDecoder, rc: *RangeDecoder, pos_state: u32) u32 {
        if (rc.bit(&d.choice) == 0) return rc.tree(&d.low[pos_state], 3);
        if (rc.bit(&d.choice2) == 0) return 8 + rc.tree(&d.mid[pos_state], 3);
        return 16 + rc.tree(&d.high, 8);
    }
};

/// 解码器的概率表和状态。字面量表按 lc + lp 的上限（LZMA2 要求 lc + lp <= 4；LZMA 最大 12）动态分配。
pub const Decoder = struct {
    lc: u5 = 3,
    lp: u5 = 0,
    pb: u5 = 2,
    dict_size: u32 = 1 << 12,
    literal: []u16 = &.{},
    is_match: [num_states << pos_bits_max]u16 = undefined,
    is_rep: [num_states]u16 = undefined,
    is_rep_g0: [num_states]u16 = undefined,
    is_rep_g1: [num_states]u16 = undefined,
    is_rep_g2: [num_states]u16 = undefined,
    is_rep0_long: [num_states << pos_bits_max]u16 = undefined,
    pos_slot: [len_to_pos_states][1 << 6]u16 = undefined,
    pos_decoders: [1 + full_distances - end_pos_model]u16 = undefined,
    align_dec: [1 << align_bits]u16 = undefined,
    len_dec: LenDecoder = .{},
    rep_len_dec: LenDecoder = .{},
    state: u32 = 0,
    reps: [4]u32 = .{ 0, 0, 0, 0 },

    pub fn deinit(d: *Decoder, gpa: std.mem.Allocator) void {
        gpa.free(d.literal);
        d.literal = &.{};
    }

    /// 属性字节 (pb * 5 + lp) * 9 + lc（规范 DecodeProperties）。
    pub fn setProps(d: *Decoder, gpa: std.mem.Allocator, props: u8) Error!void {
        if (props >= 9 * 5 * 5) return error.BadData;
        const lc: u5 = @intCast(props % 9);
        const lp: u5 = @intCast((props / 9) % 5);
        const pb: u5 = @intCast(props / 45);
        const n = @as(usize, 0x300) << (lc + lp);
        if (d.literal.len != n) {
            gpa.free(d.literal);
            d.literal = &.{};
            d.literal = try gpa.alloc(u16, n);
        }
        d.lc = lc;
        d.lp = lp;
        d.pb = pb;
    }

    pub fn resetState(d: *Decoder) void {
        @memset(d.literal, prob_init);
        @memset(&d.is_match, prob_init);
        @memset(&d.is_rep, prob_init);
        @memset(&d.is_rep_g0, prob_init);
        @memset(&d.is_rep_g1, prob_init);
        @memset(&d.is_rep_g2, prob_init);
        @memset(&d.is_rep0_long, prob_init);
        for (&d.pos_slot) |*s| @memset(s, prob_init);
        @memset(&d.pos_decoders, prob_init);
        @memset(&d.align_dec, prob_init);
        d.len_dec = .{};
        d.rep_len_dec = .{};
        d.state = 0;
        d.reps = .{ 0, 0, 0, 0 };
    }

    /// 解到 `out[pos.* .. end]`。`dict_start` 是最近一次字典重置的位置（位置上下文和距离检查都相对它）。
    /// 遇到结束标记返回 true；解满 `end` 返回 false。
    fn run(d: *Decoder, rc: *RangeDecoder, out: []u8, pos: *usize, end: usize, dict_start: usize) Error!bool {
        var p = pos.*;
        defer pos.* = p;
        const pb_mask: u32 = (@as(u32, 1) << d.pb) - 1;
        const lp_mask: u32 = (@as(u32, 1) << d.lp) - 1;
        var state = d.state;
        var rep0 = d.reps[0];
        var rep1 = d.reps[1];
        var rep2 = d.reps[2];
        var rep3 = d.reps[3];
        defer {
            d.state = state;
            d.reps = .{ rep0, rep1, rep2, rep3 };
        }
        while (p < end) {
            if (rc.overrun()) return error.BadData;
            const total: u32 = @truncate(p - dict_start);
            const pos_state = total & pb_mask;
            const s2 = (state << pos_bits_max) + pos_state;
            if (rc.bit(&d.is_match[s2]) == 0) {
                // 字面量
                const prev: u32 = if (p > dict_start) out[p - 1] else 0;
                const lit_state = ((total & lp_mask) << d.lc) + (prev >> @intCast(8 - @as(u32, d.lc)));
                const probs = d.literal[0x300 * @as(usize, lit_state) ..][0..0x300];
                var sym: u32 = 1;
                if (state >= 7) {
                    if (@as(usize, rep0) + 1 > p - dict_start) return error.BadData;
                    var match_byte: u32 = out[p - rep0 - 1];
                    while (sym < 0x100) {
                        const match_bit = (match_byte >> 7) & 1;
                        match_byte <<= 1;
                        const b = rc.bit(&probs[((1 + match_bit) << 8) + sym]);
                        sym = (sym << 1) | b;
                        if (match_bit != b) break;
                    }
                }
                while (sym < 0x100) sym = (sym << 1) | rc.bit(&probs[sym]);
                out[p] = @truncate(sym);
                p += 1;
                state = if (state < 4) 0 else if (state < 10) state - 3 else state - 6;
                continue;
            }
            var len: u32 = undefined;
            if (rc.bit(&d.is_rep[state]) != 0) {
                if (p == dict_start) return error.BadData;
                if (rc.bit(&d.is_rep_g0[state]) == 0) {
                    if (rc.bit(&d.is_rep0_long[s2]) == 0) {
                        // 短重复：一个字节
                        if (@as(usize, rep0) + 1 > p - dict_start) return error.BadData;
                        state = if (state < 7) 9 else 11;
                        out[p] = out[p - rep0 - 1];
                        p += 1;
                        continue;
                    }
                } else {
                    var dist: u32 = undefined;
                    if (rc.bit(&d.is_rep_g1[state]) == 0) {
                        dist = rep1;
                    } else {
                        if (rc.bit(&d.is_rep_g2[state]) == 0) {
                            dist = rep2;
                        } else {
                            dist = rep3;
                            rep3 = rep2;
                        }
                        rep2 = rep1;
                    }
                    rep1 = rep0;
                    rep0 = dist;
                }
                len = d.rep_len_dec.decode(rc, pos_state);
                state = if (state < 7) 8 else 11;
            } else {
                rep3 = rep2;
                rep2 = rep1;
                rep1 = rep0;
                len = d.len_dec.decode(rc, pos_state);
                state = if (state < 7) 7 else 10;
                // 距离
                const len_state = @min(len, len_to_pos_states - 1);
                const slot = rc.tree(&d.pos_slot[len_state], 6);
                if (slot < 4) {
                    rep0 = slot;
                } else {
                    const direct_bits: u5 = @intCast((slot >> 1) - 1);
                    var dist: u32 = (2 | (slot & 1)) << direct_bits;
                    if (slot < end_pos_model) {
                        dist +%= rc.reverse(d.pos_decoders[dist - slot ..], direct_bits);
                    } else {
                        dist +%= rc.direct(direct_bits - align_bits) << align_bits;
                        dist +%= rc.reverse(&d.align_dec, align_bits);
                    }
                    rep0 = dist;
                }
                if (rep0 == 0xFFFF_FFFF) {
                    if (rc.code != 0 or rc.overrun()) return error.BadData;
                    return true; // 结束标记
                }
                if (rep0 >= d.dict_size or @as(usize, rep0) + 1 > p - dict_start) return error.BadData;
            }
            // 拷贝匹配
            const n: usize = len + 2;
            if (n > end - p) return error.BadData;
            const dist: usize = @as(usize, rep0) + 1;
            const src = p - dist;
            if (dist >= n) {
                @memcpy(out[p..][0..n], out[src..][0..n]);
            } else {
                for (0..n) |k| out[p + k] = out[src + k];
            }
            p += n;
        }
        return false;
    }
};

/// 7z 的 LZMA（方法 03 01 01）：属性 5 字节（属性字节 + 字典大小），没有大小字段，
/// 解满 `out.len` 就停（后面可能还有结束标记，不管）。
pub fn decodeLzma(gpa: std.mem.Allocator, props: []const u8, in: []const u8, out: []u8) Error!void {
    if (props.len < 5) return error.BadData;
    var d: Decoder = .{};
    defer d.deinit(gpa);
    try d.setProps(gpa, props[0]);
    d.dict_size = @max(1 << 12, std.mem.readInt(u32, props[1..5], .little));
    d.resetState();
    var rc: RangeDecoder = try .init(in);
    var pos: usize = 0;
    const marker = try d.run(&rc, out, &pos, out.len, 0);
    if (!marker and pos != out.len) return error.BadData;
    if (rc.overrun()) return error.BadData;
}

/// LZMA2 的字典大小（属性 1 字节，规范 “The new scheme to encode LZMA properties”）。
pub fn lzma2DictSize(prop: u8) Error!u32 {
    if (prop > 40) return error.BadData;
    if (prop == 40) return 0xFFFF_FFFF;
    return (@as(u32, 2) | (prop & 1)) << @intCast(prop / 2 + 11);
}

/// 7z 的 LZMA2（方法 21）和 xz 用的 LZMA2 流：解到 `out`，必须正好填满。
pub fn decodeLzma2(gpa: std.mem.Allocator, dict_prop: u8, in: []const u8, out: []u8) Error!void {
    var d: Decoder = .{};
    defer d.deinit(gpa);
    d.dict_size = try lzma2DictSize(dict_prop);
    var i: usize = 0;
    var pos: usize = 0;
    var dict_start: usize = 0;
    var need_dict_reset = true;
    var need_props = true;
    while (true) {
        if (i >= in.len) return error.BadData;
        const c = in[i];
        i += 1;
        if (c == 0) break;
        if (c == 1 or c >= 0xE0) {
            dict_start = pos;
            need_dict_reset = false;
            need_props = true;
        } else if (need_dict_reset) return error.BadData;
        if (c < 0x80) {
            if (c > 2 or in.len - i < 2) return error.BadData;
            const n = @as(usize, std.mem.readInt(u16, in[i..][0..2], .big)) + 1;
            i += 2;
            if (n > in.len - i or n > out.len - pos) return error.BadData;
            @memcpy(out[pos..][0..n], in[i..][0..n]);
            i += n;
            pos += n;
            continue;
        }
        if (in.len - i < 4) return error.BadData;
        const unpacked = ((@as(usize, c) & 0x1F) << 16) + std.mem.readInt(u16, in[i..][0..2], .big) + 1;
        const packed_size = @as(usize, std.mem.readInt(u16, in[i + 2 ..][0..2], .big)) + 1;
        i += 4;
        if (c >= 0xC0) {
            if (i >= in.len) return error.BadData;
            const props = in[i];
            i += 1;
            if (props >= 225 or (props % 9) + ((props / 9) % 5) > 4) return error.BadData;
            try d.setProps(gpa, props);
            need_props = false;
        } else if (need_props) return error.BadData;
        if (c >= 0xA0) d.resetState();
        if (packed_size > in.len - i or unpacked > out.len - pos) return error.BadData;
        var rc: RangeDecoder = try .init(in[i..][0..packed_size]);
        const end = pos + unpacked;
        if (try d.run(&rc, out, &pos, end, dict_start)) return error.BadData; // LZMA2 块里不该有结束标记
        if (pos != end or rc.overrun()) return error.BadData;
        i += packed_size;
    }
    if (pos != out.len) return error.BadData;
}

// ---------------------------------------------------------------- tests
// 测试数据用 Python 的 lzma 模块（liblzma）压出来：见 testdata/README.md。

const t = std.testing;

fn expected(gpa: std.mem.Allocator) ![]u8 {
    const raw = @embedFile("testdata/lzma_plain.bin");
    return gpa.dupe(u8, raw);
}

test "lzma2 matches liblzma" {
    const gpa = t.allocator;
    const want = try expected(gpa);
    defer gpa.free(want);
    const out = try gpa.alloc(u8, want.len);
    defer gpa.free(out);
    try decodeLzma2(gpa, @embedFile("testdata/lzma2_prop.bin")[0], @embedFile("testdata/lzma2.bin"), out);
    try t.expectEqualSlices(u8, want, out);
    try t.expectError(error.BadData, decodeLzma2(gpa, 16, @embedFile("testdata/lzma2.bin")[0..100], out));
}

test "lzma1 matches liblzma" {
    const gpa = t.allocator;
    const want = try expected(gpa);
    defer gpa.free(want);
    const out = try gpa.alloc(u8, want.len);
    defer gpa.free(out);
    // .lzma 文件：5 字节属性 + 8 字节大小 + 数据
    const alone = @embedFile("testdata/lzma1.lzma");
    try decodeLzma(gpa, alone[0..5], alone[13..], out);
    try t.expectEqualSlices(u8, want, out);
}

test lzma2DictSize {
    try t.expectEqual(@as(u32, 4096), try lzma2DictSize(0));
    try t.expectEqual(@as(u32, 6144), try lzma2DictSize(1));
    try t.expectEqual(@as(u32, 0xFFFF_FFFF), try lzma2DictSize(40));
    try t.expectError(error.BadData, lzma2DictSize(41));
}
