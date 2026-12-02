//! 拼音搜索：用拼音或拼音首字母搜中文文件名（“wdwj”、“wodewenjian”、“wode文件” 都能找到“我的文件”）。
//! 资源管理器没有这个；Everything 要装插件。
//!
//! 汉字 → 拼音表是 pinyin.bin（tools/gen_pinyin.py 从 pypinyin 0.55.0 的数据生成，MIT，源头是 Unicode Unihan），
//! 不带声调，ü 写作 v。多音字的每个读音都算（“重庆”用 chongqing、zhongqing 都行）。
//! 表在编译期嵌进程序（约 87 KiB），运行时不分配内存、不解析。

const std = @import("std");
const search = @import("search.zig");

const data = @embedFile("pinyin.bin");

const ranges = [_][2]u16{ .{ 0x3400, 0x4DBF }, .{ 0x4E00, 0x9FFF }, .{ 0xF900, 0xFAFF } };
const n_syl: usize = std.mem.readInt(u16, data[0..2], .little);
const primary_off = 2 + n_syl * 8;
const n_primary = blk: {
    var n: usize = 0;
    for (ranges) |r| n += r[1] - r[0] + 1;
    break :blk n;
};
const extras_count_off = primary_off + n_primary * 2;
const n_extras: usize = std.mem.readInt(u32, data[extras_count_off..][0..4], .little);
const extras_off = extras_count_off + 4;

comptime {
    std.debug.assert(data.len == extras_off + n_extras * 4);
}

/// 第 `id` 个音节（从 1 开始），大写 ASCII。
fn syllable(id: u16) []const u8 {
    const s = data[2 + (@as(usize, id) - 1) * 8 ..][0..8];
    return s[0 .. std.mem.indexOfScalar(u8, s, 0) orelse 8];
}

fn primaryIndex(c: u16) ?usize {
    var base: usize = 0;
    for (ranges) |r| {
        if (c >= r[0] and c <= r[1]) return base + (c - r[0]);
        base += r[1] - r[0] + 1;
    }
    return null;
}

/// 每个汉字所有读音的首字母（bit 0 = A … bit 25 = Z），bit 31 = 除了主读音还有别的读音。
/// 编译期从表里算好（约 104 KiB）：匹配时绝大多数字连首字母都对不上，查这张表就能跳过，不用找读音。
const masks: [n_primary]u32 = blk: {
    @setEvalBranchQuota(10_000_000);
    var m: [n_primary]u32 = @splat(0);
    for (0..n_primary) |i| {
        const id = std.mem.readInt(u16, data[primary_off + i * 2 ..][0..2], .little);
        if (id != 0) m[i] = letterBit(syllable(id)[0]);
    }
    for (0..n_extras) |e| {
        const cp = std.mem.readInt(u16, data[extras_off + e * 4 ..][0..2], .little);
        const id = std.mem.readInt(u16, data[extras_off + e * 4 + 2 ..][0..2], .little);
        const i = primaryIndex(cp).?;
        m[i] |= letterBit(syllable(id)[0]) | (1 << 31);
    }
    break :blk m;
};

fn letterBit(c: u8) u32 {
    return @as(u32, 1) << @intCast(c - 'A');
}

/// 汉字第一个读音的首字母（大写 A–Z），不是汉字或表里没有返回 null。按名称分组用。
pub fn initial(c: u16) ?u8 {
    var b: [8]u16 = undefined;
    const r = readings(c, &b);
    if (r.len == 0) return null;
    return syllable(r[0])[0];
}

pub fn isHan(c: u16) bool {
    return primaryIndex(c) != null;
}

/// `c` 的所有读音（音节编号），不是汉字或表里没有返回空。
pub fn readings(c: u16, out: *[8]u16) []const u16 {
    const pi = primaryIndex(c) orelse return out[0..0];
    return readingsAt(pi, c, out);
}

fn readingsAt(pi: usize, c: u16, out: *[8]u16) []const u16 {
    const first = std.mem.readInt(u16, data[primary_off + pi * 2 ..][0..2], .little);
    if (first == 0) return out[0..0];
    out[0] = first;
    var n: usize = 1;
    if (masks[pi] & (1 << 31) == 0) return out[0..1];
    // 其余读音：按码位排好序，二分找到第一条
    var lo: usize = 0;
    var hi: usize = n_extras;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (extraCp(mid) < c) lo = mid + 1 else hi = mid;
    }
    while (lo < n_extras and extraCp(lo) == c and n < out.len) : (lo += 1) {
        out[n] = std.mem.readInt(u16, data[extras_off + lo * 4 + 2 ..][0..2], .little);
        n += 1;
    }
    return out[0..n];
}

fn extraCp(i: usize) u16 {
    return std.mem.readInt(u16, data[extras_off + i * 4 ..][0..2], .little);
}

fn startsWith(q: []const u16, s: []const u8) bool {
    if (q.len < s.len) return false;
    for (s, q[0..s.len]) |a, b| if (b != a) return false;
    return true;
}

/// 名字里有没有连续的一段能和 `q`（已折叠成大写）对上：汉字可以对整个拼音、首字母，
/// 或者 zh/ch/sh 两个字母；别的字符按原样对；`q` 的最后一段可以只是某个拼音的开头。
/// 一遍扫完：`states` 的第 k 位表示“q 的前 k 个字符已经对上，接着对下一个字”。
pub fn contains(name: []align(1) const u16, q: []const u16) bool {
    if (q.len == 0 or q.len > 64) return false;
    var states: u64 = 1;
    var rbuf: [8]u16 = undefined;
    for (name) |ch| {
        const c = search.fold(ch);
        // 先用首字母表筛：每个活着的位置要么字面对上，要么下一个查询字母是这个字某个读音的首字母
        const pi = primaryIndex(ch);
        const m: u32 = if (pi) |i| masks[i] else 0;
        var live = false;
        var probe = states;
        while (probe != 0) : (probe &= probe - 1) {
            const qc = q[@ctz(probe)];
            if (qc == c or (qc >= 'A' and qc <= 'Z' and m & letterBit(@intCast(qc)) != 0)) {
                live = true;
                break;
            }
        }
        if (!live) {
            states = 1;
            continue;
        }
        const rs = if (pi) |i| readingsAt(i, ch, &rbuf) else rbuf[0..0];
        var next: u64 = 1; // 下一个字也可以是开头
        var bits = states;
        while (bits != 0) : (bits &= bits - 1) {
            const k: usize = @ctz(bits);
            const rest = q[k..];
            if (rest[0] == c) {
                if (rest.len == 1) return true;
                next |= @as(u64, 1) << @intCast(k + 1);
            }
            for (rs) |id| {
                const s = syllable(id);
                // 整个拼音
                if (startsWith(rest, s)) {
                    if (rest.len == s.len) return true;
                    next |= @as(u64, 1) << @intCast(k + s.len);
                } else if (rest.len < s.len and startsWith(rest, s[0..rest.len])) {
                    return true; // 查询到头了，只打了这个拼音的开头
                }
                // 首字母
                if (rest[0] == s[0]) {
                    if (rest.len == 1) return true;
                    next |= @as(u64, 1) << @intCast(k + 1);
                }
                // zh / ch / sh
                if (s.len >= 2 and s[1] == 'H' and rest.len >= 2 and rest[0] == s[0] and rest[1] == 'H') {
                    if (rest.len == 2) return true;
                    next |= @as(u64, 1) << @intCast(k + 2);
                }
            }
        }
        states = next;
    }
    return false;
}

const t = std.testing;

fn expectPy(query: []const u8, name: []const u8, want: bool) !void {
    const q16 = try std.unicode.utf8ToUtf16LeAlloc(t.allocator, query);
    defer t.allocator.free(q16);
    for (q16) |*c| c.* = search.fold(c.*);
    const n16 = try std.unicode.utf8ToUtf16LeAlloc(t.allocator, name);
    defer t.allocator.free(n16);
    try t.expectEqual(want, contains(n16, q16));
}

test readings {
    var b: [8]u16 = undefined;
    const r = readings('重', &b);
    try t.expect(r.len >= 2);
    try t.expectEqualStrings("ZHONG", syllable(r[0]));
    try t.expectEqualStrings("CHONG", syllable(r[1]));
    try t.expectEqualStrings("LV", syllable(readings('绿', &b)[0]));
    try t.expectEqual(@as(usize, 0), readings('a', &b).len);
}

test initial {
    try t.expectEqual(@as(?u8, 'W'), initial('我'));
    try t.expectEqual(@as(?u8, 'Z'), initial('中'));
    try t.expectEqual(@as(?u8, null), initial('a'));
}

test contains {
    try expectPy("wdwj", "我的文件.txt", true);
    try expectPy("wodewenjian", "我的文件.txt", true);
    try expectPy("wode文件", "我的文件.txt", true);
    try expectPy("wdwenj", "我的文件.txt", true);
    try expectPy("wenji", "我的文件.txt", true); // 最后一个只打了开头
    try expectPy("chongqing", "重庆旅行.jpg", true); // 多音字
    try expectPy("zhongqing", "重庆旅行.jpg", true);
    try expectPy("cqlx", "重庆旅行.jpg", true);
    try expectPy("zhqlx", "重庆旅行.jpg", true);
    try expectPy("2024ndbg", "2024年度报告.pdf", true);
    try expectPy("ndbg.pdf", "2024年度报告.pdf", true);
    try expectPy("xy", "中国.txt", false);
    try expectPy("zgx", "中国.txt", false);
    try expectPy("lvxing", "旅行", true);
}
