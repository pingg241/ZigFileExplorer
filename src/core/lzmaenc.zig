//! LZMA2 编码（“压缩为 7z”用），和 core/lzma.zig 的解码器配对。
//!
//! 区间编码器、字面量 / 匹配 / 重复匹配的编码和 LZMA 规范（lzma-specification.txt）里解码器的判定树
//! 一一对应（这里是它的逆过程）。找匹配用哈希链（4 字节哈希，链表按窗口大小循环使用，最多查 `depth` 个
//! 候选）；选匹配用 xz / liblzma 的“快速模式”那一套规则（lzma_encoder_optimum_fast.c 的思路：先看 4 个
//! 重复距离，再看最长匹配，往后看一个字节决定要不要先出一个字面量），不做 7-Zip 默认级别那种逐位估价的
//! 最优解析——慢好几倍，压缩率只好一点。
//!
//! 分块：输入切成若干“块”，每块从重置字典开始（控制字节 0xE0），互不依赖，所以可以每个线程压一块，
//! 解的时候也能每个线程解一块（lzma.zig 的 decodeLzma2Threads 就是按这些重置点切的）。
//! 块里再按 LZMA2 的限制分成“小块”（解压后最多 2 MiB，压缩后最多 64 KiB）：每个小块重新开始区间编码，
//! 状态和概率接着用；某个小块压完不比原来小，就改存成不压缩的小块（之后的 LZMA 小块要重置状态）。

const std = @import("std");

const prob_init: u16 = 1024;
const num_states = 12;
const pos_bits_max = 4;
const end_pos_model = 14;
const full_distances = 1 << (end_pos_model >> 1);
const align_bits = 4;
const len_to_pos_states = 4;
const match_len_min = 2;
const match_len_max = 273;

/// 默认的 lc / lp / pb（和 7-Zip、xz 一样）：属性字节 (pb * 5 + lp) * 9 + lc = 0x5D
pub const lc = 3;
pub const lp = 0;
pub const pb = 2;
pub const props_byte: u8 = (pb * 5 + lp) * 9 + lc;

/// LZMA2 小块的上限
const chunk_unpacked_max: usize = 1 << 21;
const chunk_packed_max: usize = 1 << 16;
/// 一个符号最多写出多少字节（远远够了），小块压缩后的字节数接近上限前留出这么多
const symbol_bytes_max = 64;

pub const Options = struct {
    /// 字典（窗口）大小：匹配距离不超过它。2 的幂。
    window_log: u5 = 22,
    /// 哈希链上最多查几个候选
    depth: u32 = 24,
    /// 找到这么长的匹配就不再找
    nice_len: u32 = 64,
};

/// 7z / xz 里 LZMA2 的字典大小属性：最小的 p 使 (2 | (p & 1)) << (p / 2 + 11) >= size。
pub fn dictProp(size: u64) u8 {
    var p: u8 = 0;
    while (p < 40) : (p += 1) {
        const d = (@as(u64, 2) | (p & 1)) << @intCast(p / 2 + 11);
        if (d >= size) return p;
    }
    return 40;
}

const RangeEncoder = struct {
    out: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    low: u64 = 0,
    range: u32 = 0xFFFF_FFFF,
    cache: u8 = 0,
    cache_size: u64 = 1,
    /// 这个小块开始时 out 的长度
    start: usize,
    oom: bool = false,

    fn init(gpa: std.mem.Allocator, out: *std.ArrayList(u8)) RangeEncoder {
        return .{ .out = out, .gpa = gpa, .start = out.items.len };
    }

    fn emit(r: *RangeEncoder, b: u8) void {
        r.out.append(r.gpa, b) catch {
            r.oom = true;
        };
    }

    fn shiftLow(r: *RangeEncoder) void {
        if (r.low < 0xFF00_0000 or r.low >= (1 << 32)) {
            const carry: u8 = @intCast(r.low >> 32);
            var temp = r.cache;
            while (true) {
                r.emit(temp +% carry);
                temp = 0xFF;
                r.cache_size -= 1;
                if (r.cache_size == 0) break;
            }
            r.cache = @truncate(r.low >> 24);
        }
        r.cache_size += 1;
        r.low = (r.low & 0x00FF_FFFF) << 8;
    }

    inline fn bit(r: *RangeEncoder, p: *u16, b: u32) void {
        const v: u32 = p.*;
        const bound = (r.range >> 11) * v;
        if (b == 0) {
            r.range = bound;
            p.* = @intCast(v + ((2048 - v) >> 5));
        } else {
            r.low += bound;
            r.range -= bound;
            p.* = @intCast(v - (v >> 5));
        }
        while (r.range < (1 << 24)) {
            r.range <<= 8;
            r.shiftLow();
        }
    }

    fn direct(r: *RangeEncoder, value: u32, n: u32) void {
        var k = n;
        while (k > 0) {
            k -= 1;
            r.range >>= 1;
            if ((value >> @intCast(k)) & 1 != 0) r.low += r.range;
            while (r.range < (1 << 24)) {
                r.range <<= 8;
                r.shiftLow();
            }
        }
    }

    inline fn tree(r: *RangeEncoder, probs: []u16, comptime bits: u5, value: u32) void {
        var m: u32 = 1;
        comptime var i: u5 = bits;
        inline while (i > 0) {
            i -= 1;
            const b = (value >> i) & 1;
            r.bit(&probs[m], b);
            m = (m << 1) | b;
        }
    }

    fn reverse(r: *RangeEncoder, probs: []u16, bits: u32, value: u32) void {
        var m: u32 = 1;
        var v = value;
        var i: u32 = 0;
        while (i < bits) : (i += 1) {
            const b = v & 1;
            v >>= 1;
            r.bit(&probs[m], b);
            m = (m << 1) | b;
        }
    }

    fn flush(r: *RangeEncoder) void {
        for (0..5) |_| r.shiftLow();
    }

    /// 这个小块到现在为止会占多少字节（含还没写出的部分和收尾）
    fn pending(r: *const RangeEncoder) usize {
        return r.out.items.len - r.start + @as(usize, @intCast(r.cache_size)) + 4;
    }
};

const LenEncoder = struct {
    choice: u16 = prob_init,
    choice2: u16 = prob_init,
    low: [1 << pos_bits_max][1 << 3]u16 = @splat(@splat(prob_init)),
    mid: [1 << pos_bits_max][1 << 3]u16 = @splat(@splat(prob_init)),
    high: [1 << 8]u16 = @splat(prob_init),

    fn encode(e: *LenEncoder, rc: *RangeEncoder, len: u32, pos_state: u32) void {
        const l = len - match_len_min;
        if (l < 8) {
            rc.bit(&e.choice, 0);
            rc.tree(&e.low[pos_state], 3, l);
        } else if (l < 16) {
            rc.bit(&e.choice, 1);
            rc.bit(&e.choice2, 0);
            rc.tree(&e.mid[pos_state], 3, l - 8);
        } else {
            rc.bit(&e.choice, 1);
            rc.bit(&e.choice2, 1);
            rc.tree(&e.high, 8, l - 16);
        }
    }
};

/// 概率表和状态（和解码器的 Decoder 一一对应）。
const Model = struct {
    literal: [0x300 << (lc + lp)]u16 = undefined,
    is_match: [num_states << pos_bits_max]u16 = undefined,
    is_rep: [num_states]u16 = undefined,
    is_rep_g0: [num_states]u16 = undefined,
    is_rep_g1: [num_states]u16 = undefined,
    is_rep_g2: [num_states]u16 = undefined,
    is_rep0_long: [num_states << pos_bits_max]u16 = undefined,
    pos_slot: [len_to_pos_states][1 << 6]u16 = undefined,
    pos_enc: [1 + full_distances - end_pos_model]u16 = undefined,
    align_enc: [1 << align_bits]u16 = undefined,
    len_enc: LenEncoder = .{},
    rep_len_enc: LenEncoder = .{},
    state: u32 = 0,
    reps: [4]u32 = .{ 0, 0, 0, 0 },

    fn reset(m: *Model) void {
        @memset(&m.literal, prob_init);
        @memset(&m.is_match, prob_init);
        @memset(&m.is_rep, prob_init);
        @memset(&m.is_rep_g0, prob_init);
        @memset(&m.is_rep_g1, prob_init);
        @memset(&m.is_rep_g2, prob_init);
        @memset(&m.is_rep0_long, prob_init);
        for (&m.pos_slot) |*s| @memset(s, prob_init);
        @memset(&m.pos_enc, prob_init);
        @memset(&m.align_enc, prob_init);
        m.len_enc = .{};
        m.rep_len_enc = .{};
        m.state = 0;
        m.reps = .{ 0, 0, 0, 0 };
    }
};

/// 每个线程一份：模型、哈希表和链表（按窗口大小分配，压好几块时重复用）。
pub const Encoder = struct {
    opts: Options,
    m: Model = .{},
    head: []u32 = &.{},
    chain: []u32 = &.{},

    const hash_bits = 20;

    pub fn init(gpa: std.mem.Allocator, opts: Options) !Encoder {
        const head = try gpa.alloc(u32, 1 << hash_bits);
        errdefer gpa.free(head);
        const chain = try gpa.alloc(u32, @as(usize, 1) << opts.window_log);
        return .{ .opts = opts, .head = head, .chain = chain };
    }

    pub fn deinit(e: *Encoder, gpa: std.mem.Allocator) void {
        gpa.free(e.head);
        gpa.free(e.chain);
    }

    /// 把 `src` 压成一段从重置字典开始的 LZMA2 块，接在 `out` 后面（不写结尾的 0）。
    pub fn encodeBlock(e: *Encoder, gpa: std.mem.Allocator, src: []const u8, out: *std.ArrayList(u8)) !void {
        @memset(e.head, 0);
        e.m.reset();
        var b: Block = .{ .e = e, .src = src, .gpa = gpa, .out = out };
        try b.run();
    }
};

const Match = struct { len: u32 = 0, dist: u32 = 0 };

const Block = struct {
    e: *Encoder,
    src: []const u8,
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    /// 下一个要插进哈希链的位置
    inserted: usize = 0,
    need_dict_reset: bool = true,
    need_props: bool = true,
    need_state_reset: bool = true,
    /// 往后看了一步时记下的下一个位置的最长匹配
    ahead: ?Match = null,

    fn hash4(s: []const u8, p: usize) u32 {
        const v = std.mem.readInt(u32, s[p..][0..4], .little);
        return (v *% 2654435761) >> (32 - Encoder.hash_bits);
    }

    /// 把 `p` 之前（不含）还没插的位置插进哈希链。
    fn insertUpTo(b: *Block, p: usize) void {
        const mask = b.e.chain.len - 1;
        const last = b.src.len -| 3;
        while (b.inserted < p) : (b.inserted += 1) {
            const q = b.inserted;
            if (q >= last) continue;
            const h = hash4(b.src, q);
            b.e.chain[q & mask] = b.e.head[h];
            b.e.head[h] = @intCast(q + 1);
        }
    }

    fn matchLen(s: []const u8, a: usize, p: usize, max: usize) u32 {
        var n: usize = 0;
        while (n + 8 <= max) {
            const x = std.mem.readInt(u64, s[a + n ..][0..8], .little) ^ std.mem.readInt(u64, s[p + n ..][0..8], .little);
            if (x != 0) return @intCast(n + (@ctz(x) >> 3));
            n += 8;
        }
        while (n < max and s[a + n] == s[p + n]) n += 1;
        return @intCast(n);
    }

    /// 位置 `p` 的最长匹配（`p` 自己也插进链里）。dist 是距离 - 1。
    fn find(b: *Block, p: usize) Match {
        b.insertUpTo(p);
        const s = b.src;
        const avail = s.len - p;
        var best: Match = .{};
        if (avail < 4) return best;
        const max: usize = @min(avail, match_len_max);
        const mask = b.e.chain.len - 1;
        const window = b.e.chain.len;
        const h = hash4(s, p);
        var cur = b.e.head[h];
        b.e.chain[p & mask] = cur;
        b.e.head[h] = @intCast(p + 1);
        b.inserted = p + 1;
        var depth = b.e.opts.depth;
        const nice = @min(b.e.opts.nice_len, max);
        while (cur != 0 and depth > 0) : (depth -= 1) {
            const c: usize = cur - 1;
            const dist = p - c;
            if (dist >= window) break;
            if (s[c + best.len] == s[p + best.len] or best.len == 0) {
                const len = matchLen(s, c, p, max);
                if (len > best.len) {
                    best = .{ .len = len, .dist = @intCast(dist - 1) };
                    if (len >= nice) break;
                }
            }
            cur = b.e.chain[c & mask];
        }
        if (best.len < match_len_min) best = .{};
        return best;
    }

    fn repLen(b: *const Block, p: usize, rep: u32) u32 {
        const d: usize = @as(usize, rep) + 1;
        if (d > p) return 0;
        const avail = b.src.len - p;
        if (avail < 2) return 0;
        const s = b.src;
        if (s[p] != s[p - d] or s[p + 1] != s[p + 1 - d]) return 0;
        return matchLen(s, p - d, p, @min(avail, match_len_max));
    }

    /// `big` 远到不值得多一个字节（xz 的 change_pair）
    fn changePair(small: u32, big: u32) bool {
        return (big >> 7) > small;
    }

    const Choice = union(enum) { literal, rep: struct { idx: u2, len: u32 }, match: Match };

    fn choose(b: *Block, p: usize) Choice {
        const s = b.src;
        const avail = s.len - p;
        if (avail < 2) {
            b.ahead = null;
            return .literal;
        }
        const nice = @min(b.e.opts.nice_len, @as(u32, @intCast(@min(avail, match_len_max))));
        // 重复距离
        var rep_len: u32 = 0;
        var rep_idx: u2 = 0;
        for (b.e.m.reps, 0..) |r, i| {
            const len = b.repLen(p, r);
            if (len >= nice) {
                b.ahead = null;
                return .{ .rep = .{ .idx = @intCast(i), .len = len } };
            }
            if (len > rep_len) {
                rep_len = len;
                rep_idx = @intCast(i);
            }
        }
        const main = if (b.ahead) |a| a else b.find(p);
        b.ahead = null;
        if (main.len >= nice) return .{ .match = main };
        var main_len = main.len;
        if (main_len == 2 and main.dist >= 0x80) main_len = 1;
        if (rep_len >= 2) {
            if (rep_len + 1 >= main_len or
                (rep_len + 2 >= main_len and main.dist > (1 << 9)) or
                (rep_len + 3 >= main_len and main.dist > (1 << 15)))
                return .{ .rep = .{ .idx = rep_idx, .len = rep_len } };
        }
        if (main_len < 2 or avail <= 2) return .literal;
        // 往后看一个字节：那里的匹配明显更好就先出一个字面量
        const next = b.find(p + 1);
        b.ahead = next;
        if (next.len >= 2) {
            if ((next.len >= main_len and next.dist < main.dist) or
                (next.len == main_len + 1 and !changePair(main.dist, next.dist)) or
                next.len > main_len + 1 or
                (next.len + 1 >= main_len and main_len >= 3 and changePair(next.dist, main.dist)))
                return .literal;
        }
        // 下一个位置用重复距离就能接上差不多长的，也先出字面量
        const limit = @max(main_len - 1, 2);
        for (b.e.m.reps) |r| {
            if (b.repLen(p + 1, r) >= limit) return .literal;
        }
        b.ahead = null; // 要跳过下一个位置了
        return .{ .match = .{ .len = main_len, .dist = main.dist } };
    }

    fn run(b: *Block) !void {
        const s = b.src;
        var p: usize = 0;
        while (p < s.len) {
            const chunk_start = p;
            const out_start = b.out.items.len;
            // 小块头先占位（6 字节：控制、解压大小 2、压缩大小 2、属性），压完再填
            try b.out.appendNTimes(b.gpa, 0, 6);
            var rc: RangeEncoder = .init(b.gpa, b.out);
            while (p < s.len and p - chunk_start < chunk_unpacked_max - match_len_max and rc.pending() < chunk_packed_max - symbol_bytes_max) {
                p += b.symbol(&rc, p);
            }
            rc.flush();
            if (rc.oom) return error.OutOfMemory;
            const packed_len = b.out.items.len - out_start - 6;
            const unpacked = p - chunk_start;
            if (packed_len >= unpacked or packed_len > chunk_packed_max) {
                // 压了反而变大：存成不压缩的小块（每块最多 64 KiB）。解码器会在下一个 LZMA 小块
                // 重置状态，这边跟着重置（哈希链不动，字典是接着的）。
                b.out.shrinkRetainingCapacity(out_start);
                var q = chunk_start;
                while (q < p) {
                    const n = @min(p - q, 1 << 16);
                    try b.out.append(b.gpa, if (b.need_dict_reset) 1 else 2);
                    if (b.need_dict_reset) b.need_props = true;
                    b.need_dict_reset = false;
                    try b.out.append(b.gpa, @intCast((n - 1) >> 8));
                    try b.out.append(b.gpa, @intCast((n - 1) & 0xFF));
                    try b.out.appendSlice(b.gpa, s[q..][0..n]);
                    q += n;
                }
                b.e.m.reset();
                b.need_state_reset = true;
                continue;
            }
            const ctl: u8 = if (b.need_dict_reset) 0xE0 else if (b.need_props) 0xC0 else if (b.need_state_reset) 0xA0 else 0x80;
            const with_props = ctl >= 0xC0;
            const u = unpacked - 1;
            const pk = packed_len - 1;
            const h = b.out.items[out_start..][0..6];
            h[0] = ctl | @as(u8, @intCast(u >> 16));
            h[1] = @truncate(u >> 8);
            h[2] = @truncate(u);
            h[3] = @truncate(pk >> 8);
            h[4] = @truncate(pk);
            if (with_props) {
                h[5] = props_byte;
            } else {
                // 没有属性字节：把数据往前挪一个字节
                const body = b.out.items[out_start + 6 ..];
                std.mem.copyForwards(u8, b.out.items[out_start + 5 ..][0..body.len], body);
                b.out.shrinkRetainingCapacity(b.out.items.len - 1);
            }
            b.need_dict_reset = false;
            b.need_props = false;
            b.need_state_reset = false;
        }
    }

    /// 编码位置 `p` 开始的一个符号，返回用掉的字节数。
    fn symbol(b: *Block, rc: *RangeEncoder, p: usize) usize {
        const m = &b.e.m;
        const s = b.src;
        const pos_state: u32 = @as(u32, @truncate(p)) & ((1 << pb) - 1);
        const s2 = (m.state << pos_bits_max) + pos_state;
        switch (b.choose(p)) {
            .literal => {
                rc.bit(&m.is_match[s2], 0);
                const prev: u32 = if (p > 0) s[p - 1] else 0;
                const lit_state = prev >> (8 - lc);
                const probs = m.literal[0x300 * @as(usize, lit_state) ..][0..0x300];
                const byte: u32 = s[p];
                var sym: u32 = 1;
                if (m.state >= 7) {
                    var match_byte: u32 = s[p - m.reps[0] - 1];
                    var i: u5 = 8;
                    while (i > 0) {
                        i -= 1;
                        const bt = (byte >> i) & 1;
                        const mb = (match_byte >> 7) & 1;
                        match_byte <<= 1;
                        rc.bit(&probs[((1 + mb) << 8) + sym], bt);
                        sym = (sym << 1) | bt;
                        if (mb != bt) {
                            while (i > 0) {
                                i -= 1;
                                const bt2 = (byte >> i) & 1;
                                rc.bit(&probs[sym], bt2);
                                sym = (sym << 1) | bt2;
                            }
                            break;
                        }
                    }
                } else {
                    rc.tree(probs, 8, byte);
                }
                m.state = if (m.state < 4) 0 else if (m.state < 10) m.state - 3 else m.state - 6;
                return 1;
            },
            .rep => |r| {
                rc.bit(&m.is_match[s2], 1);
                rc.bit(&m.is_rep[m.state], 1);
                if (r.idx == 0) {
                    rc.bit(&m.is_rep_g0[m.state], 0);
                    rc.bit(&m.is_rep0_long[s2], 1);
                } else {
                    rc.bit(&m.is_rep_g0[m.state], 1);
                    const dist = m.reps[r.idx];
                    if (r.idx == 1) {
                        rc.bit(&m.is_rep_g1[m.state], 0);
                    } else {
                        rc.bit(&m.is_rep_g1[m.state], 1);
                        rc.bit(&m.is_rep_g2[m.state], @as(u32, r.idx) - 2);
                        if (r.idx == 3) m.reps[3] = m.reps[2];
                        m.reps[2] = m.reps[1];
                    }
                    m.reps[1] = m.reps[0];
                    m.reps[0] = dist;
                }
                m.rep_len_enc.encode(rc, r.len, pos_state);
                m.state = if (m.state < 7) 8 else 11;
                b.skip(p, r.len);
                return r.len;
            },
            .match => |mt| {
                rc.bit(&m.is_match[s2], 1);
                rc.bit(&m.is_rep[m.state], 0);
                m.len_enc.encode(rc, mt.len, pos_state);
                const len_state = @min(mt.len - match_len_min, len_to_pos_states - 1);
                const dist = mt.dist;
                const slot = distSlot(dist);
                rc.tree(&m.pos_slot[len_state], 6, slot);
                if (slot >= 4) {
                    const direct_bits: u5 = @intCast((slot >> 1) - 1);
                    const base: u32 = (2 | (slot & 1)) << direct_bits;
                    const reduced = dist - base;
                    if (slot < end_pos_model) {
                        rc.reverse(m.pos_enc[base - slot ..], direct_bits, reduced);
                    } else {
                        rc.direct(reduced >> align_bits, direct_bits - align_bits);
                        rc.reverse(&m.align_enc, align_bits, reduced & ((1 << align_bits) - 1));
                    }
                }
                m.reps[3] = m.reps[2];
                m.reps[2] = m.reps[1];
                m.reps[1] = m.reps[0];
                m.reps[0] = dist;
                m.state = if (m.state < 7) 7 else 10;
                b.skip(p, mt.len);
                return mt.len;
            },
        }
    }

    /// 匹配覆盖的位置也要进哈希链（插到 p + len 之前）。
    fn skip(b: *Block, p: usize, len: u32) void {
        b.insertUpTo(p + len);
    }
};

fn distSlot(dist: u32) u32 {
    if (dist < 4) return dist;
    const n: u32 = 31 - @clz(dist);
    return (n << 1) | ((dist >> @intCast(n - 1)) & 1);
}

// ---------------------------------------------------------------- tests

pub const lzma_dec = @import("lzma.zig");
const lzma = lzma_dec;
const t = std.testing;

fn roundTrip(src: []const u8, opts: Options, block: usize) !usize {
    const gpa = t.allocator;
    var enc = try Encoder.init(gpa, opts);
    defer enc.deinit(gpa);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var off: usize = 0;
    while (off < src.len) {
        const n = @min(block, src.len - off);
        try enc.encodeBlock(gpa, src[off..][0..n], &out);
        off += n;
    }
    try out.append(gpa, 0);
    const back = try gpa.alloc(u8, src.len);
    defer gpa.free(back);
    const prop = dictProp(@as(u64, 1) << opts.window_log);
    try lzma.decodeLzma2(gpa, prop, out.items, back);
    try t.expectEqualSlices(u8, src, back);
    // 多线程解（按块切开）结果也一样
    @memset(back, 0);
    try lzma.decodeLzma2Threads(gpa, prop, out.items, back, 4);
    try t.expectEqualSlices(u8, src, back);
    return out.items.len;
}

test "dictProp" {
    try t.expectEqual(@as(u8, 0), dictProp(4096));
    try t.expectEqual(@as(u8, 1), dictProp(4097));
    try t.expectEqual(@as(u8, 20), dictProp(4 << 20));
    try t.expectEqual(@as(u32, 4 << 20), try lzma.lzma2DictSize(20));
    try t.expectEqual(@as(u32, 6 << 20), try lzma.lzma2DictSize(21));
}

test "distSlot" {
    try t.expectEqual(@as(u32, 0), distSlot(0));
    try t.expectEqual(@as(u32, 3), distSlot(3));
    try t.expectEqual(@as(u32, 4), distSlot(4));
    try t.expectEqual(@as(u32, 5), distSlot(6));
    try t.expectEqual(@as(u32, 6), distSlot(8));
    try t.expectEqual(@as(u32, 63), distSlot(0xFFFF_FFFE));
}

test "LZMA2 编码：文本、重复、随机、空、分块" {
    const gpa = t.allocator;
    // 文本（有很多重复）
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    var i: usize = 0;
    while (text.items.len < 3 << 20) : (i += 1) {
        try text.print(gpa, "第 {d} 行：the quick brown fox {d} jumps over the lazy dog {x}\n", .{ i, i * 7 % 1000, i *% 2654435761 % 65536 });
    }
    const n_text = try roundTrip(text.items, .{}, 1 << 30);
    try t.expect(n_text < text.items.len / 4);
    // 分块（每块重置字典），块边界不对齐
    _ = try roundTrip(text.items, .{}, 777_777);
    // 很长的一样的字节（匹配接匹配、距离 0）
    const same = try gpa.alloc(u8, 5 << 20);
    defer gpa.free(same);
    @memset(same, 'a');
    const n_same = try roundTrip(same, .{}, 1 << 30);
    try t.expect(n_same < 4096);
    // 随机：压不动，走不压缩的小块
    const rnd = try gpa.alloc(u8, 300_000);
    defer gpa.free(rnd);
    var prng: std.Random.DefaultPrng = .init(42);
    prng.random().bytes(rnd);
    const n_rnd = try roundTrip(rnd, .{}, 1 << 30);
    try t.expect(n_rnd < rnd.len + rnd.len / 100);
    // 随机后面接文本（不压缩的小块之后要重置状态）
    var mix: std.ArrayList(u8) = .empty;
    defer mix.deinit(gpa);
    try mix.appendSlice(gpa, rnd[0..100_000]);
    try mix.appendSlice(gpa, text.items[0..500_000]);
    try mix.appendSlice(gpa, rnd[100_000..]);
    try mix.appendSlice(gpa, text.items[0..300_000]);
    _ = try roundTrip(mix.items, .{}, 1 << 30);
    _ = try roundTrip(mix.items, .{ .window_log = 16, .depth = 4, .nice_len = 16 }, 200_000);
    // 很小的
    _ = try roundTrip("a", .{}, 1 << 30);
    _ = try roundTrip("ab", .{}, 1 << 30);
    _ = try roundTrip("abcabcabcabcabcab", .{}, 1 << 30);
}
