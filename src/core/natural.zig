//! 资源管理器风格的“自然排序”比较，直接作用于 UTF-16 文件名（不做任何转码）。
//!
//! 规则：
//! * 连续数字按数值比较："file2" < "file10"。数字长度不受限（不会溢出），
//!   先忽略前导零比较有效位数，再逐位比较，最后前导零少的排前面。
//! * 其它字符不区分大小写比较。ASCII 走快速路径；非 ASCII 字符用一张 comptime 生成的
//!   Latin-1 补充区大小写折叠表，其余按码元比较。（Windows 自带的 StrCmpLogicalW
//!   使用完整的区域设置排序规则，这里刻意用更快、确定的规则，差异写在 docs/ARCHITECTURE.md。）
//! * 完全相同（忽略大小写后）时，退回到按原始码元比较，保证全序、排序结果稳定。

const std = @import("std");
const Order = std.math.Order;

inline fn isDigit(c: u16) bool {
    return c >= '0' and c <= '9';
}

/// comptime 生成的 0..0xFF 折叠表：ASCII 大写和 Latin-1 补充区大写 (À..Þ，除 ×) 映射到小写。
const fold_table: [256]u16 = blk: {
    var t: [256]u16 = undefined;
    for (&t, 0..) |*e, i| {
        e.* = switch (i) {
            'A'...'Z' => i + 32,
            0xC0...0xD6, 0xD8...0xDE => i + 32,
            else => i,
        };
    }
    break :blk t;
};

inline fn fold(c: u16) u16 {
    return if (c < 256) fold_table[c] else c;
}

const DigitOrder = struct {
    /// 数值大小的比较结果。
    value: Order,
    /// 数值相等时，前导零个数的比较结果（前导零多的靠后，与资源管理器一致）。
    zeros: Order,
};

/// 比较两个分别从 `i.*`、`j.*` 开始的数字串，并把两个下标推进到数字串之后。
fn compareDigits(a: []const u16, i: *usize, b: []const u16, j: *usize) DigitOrder {
    const a_start = i.*;
    const b_start = j.*;
    while (i.* < a.len and a[i.*] == '0') i.* += 1;
    while (j.* < b.len and b[j.*] == '0') j.* += 1;
    const zeros = std.math.order(i.* - a_start, j.* - b_start);

    const a_sig = i.*;
    const b_sig = j.*;
    while (i.* < a.len and isDigit(a[i.*])) i.* += 1;
    while (j.* < b.len and isDigit(b[j.*])) j.* += 1;

    // 有效位数不同，位数多的数值大；位数相同，逐位比较就是数值比较。
    const len_order = std.math.order(i.* - a_sig, j.* - b_sig);
    const value = if (len_order != .eq) len_order else std.mem.order(u16, a[a_sig..i.*], b[b_sig..j.*]);
    return .{ .value = value, .zeros = zeros };
}

pub fn compare(a: []const u16, b: []const u16) Order {
    var i: usize = 0;
    var j: usize = 0;
    // 第一个“只有前导零不同”的数字串决定最终的决胜顺序。
    var zero_tiebreak: Order = .eq;

    while (i < a.len and j < b.len) {
        const ca = a[i];
        const cb = b[j];
        if (isDigit(ca) and isDigit(cb)) {
            const d = compareDigits(a, &i, b, &j);
            if (d.value != .eq) return d.value;
            if (zero_tiebreak == .eq) zero_tiebreak = d.zeros;
            continue;
        }
        const fa = fold(ca);
        const fb = fold(cb);
        if (fa != fb) return std.math.order(fa, fb);
        i += 1;
        j += 1;
    }

    // 一个是另一个的前缀：短的排前面。
    const rest = std.math.order(a.len - i, b.len - j);
    if (rest != .eq) return rest;
    if (zero_tiebreak != .eq) return zero_tiebreak;
    // 忽略大小写后完全相同：按原始码元决胜，保证全序。
    return std.mem.order(u16, a, b);
}

pub fn lessThan(a: []const u16, b: []const u16) bool {
    return compare(a, b) == .lt;
}

// ---------------------------------------------------------------- tests

const L = std.unicode.utf8ToUtf16LeStringLiteral;

fn expectOrder(expected: Order, a: []const u16, b: []const u16) !void {
    try std.testing.expectEqual(expected, compare(a, b));
    try std.testing.expectEqual(expected.invert(), compare(b, a));
}

test "数字按数值排序" {
    try expectOrder(.lt, L("file2"), L("file10"));
    try expectOrder(.lt, L("a9b"), L("a10a"));
    try expectOrder(.lt, L("v1.9.3"), L("v1.10.0"));
    try expectOrder(.gt, L("100"), L("99"));
    // 超过 64 位的长数字不会溢出
    try expectOrder(.lt, L("x99999999999999999999999"), L("x100000000000000000000000"));
}

test "前导零只作为决胜条件" {
    try expectOrder(.lt, L("1"), L("01"));
    try expectOrder(.lt, L("01a"), L("1b"));
    try expectOrder(.lt, L("a1"), L("a002"));
}

test "不区分大小写，但仍然是全序" {
    try expectOrder(.lt, L("apple"), L("Banana"));
    try expectOrder(.lt, L("Readme"), L("readme")); // 'R' < 'r'
    try expectOrder(.eq, L("same"), L("same"));
    try expectOrder(.lt, L("Ärger"), L("ärgerlich")); // Latin-1 大小写折叠
}

test "前缀更短的排前面" {
    try expectOrder(.lt, L("abc"), L("abcd"));
    try expectOrder(.lt, L(""), L("a"));
}

test "排序一组文件名" {
    var names = [_][]const u16{ L("img12.png"), L("img2.png"), L("IMG1.png"), L("img10.png"), L("a"), L("img2.jpg") };
    std.sort.pdq([]const u16, &names, {}, struct {
        fn lt(_: void, x: []const u16, y: []const u16) bool {
            return lessThan(x, y);
        }
    }.lt);
    const want = [_][]const u16{ L("a"), L("IMG1.png"), L("img2.jpg"), L("img2.png"), L("img10.png"), L("img12.png") };
    for (want, names) |w, n| try std.testing.expectEqualSlices(u16, w, n);
}
