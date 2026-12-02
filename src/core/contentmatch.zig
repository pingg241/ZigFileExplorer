//! 搜索文件内容（`content:` 筛选）：在文件的字节里找要搜的文字。
//!
//! 同一段文字按几种常见编码各编一份去找：UTF-8（也覆盖纯 ASCII）、UTF-16LE（记事本的“Unicode”），
//! 以及调用方给的系统 ANSI 代码页版本（中文 Windows 上是 GBK，由平台层用 WideCharToMultiByte 编好传进来）。
//! 英文字母不分大小写（std.ascii.findIgnoreCase，Boyer-Moore-Horspool）。
//! 这一部分只处理字节，在 Linux 上做单元测试；读文件在 platform/win/contentsearch.zig。

const std = @import("std");

pub const max_bytes = 512;

pub const Needles = struct {
    store: [3 * max_bytes]u8 = undefined,
    off: [3]u16 = @splat(0),
    len: [3]u16 = @splat(0),
    n: usize = 0,

    /// `text` 是要搜的文字（原样大小写）；`ansi` 是它在系统 ANSI 代码页下的字节（没有或和 UTF-8 相同时传空）。
    pub fn init(text: []const u16, ansi: []const u8) Needles {
        var nd: Needles = .{};
        var tmp: [max_bytes]u8 = undefined;
        // UTF-8
        if (std.unicode.utf16LeToUtf8(&tmp, text[0..@min(text.len, max_bytes / 3)])) |k| {
            nd.add(tmp[0..k]);
        } else |_| {}
        // UTF-16LE：只有含非 ASCII 字符或者为了找 UTF-16 文件里的英文都需要
        if (text.len * 2 <= max_bytes) {
            for (text, 0..) |c, i| std.mem.writeInt(u16, tmp[i * 2 ..][0..2], c, .little);
            nd.add(tmp[0 .. text.len * 2]);
        }
        if (ansi.len > 0 and ansi.len <= max_bytes and !nd.has(ansi)) nd.add(ansi);
        return nd;
    }

    fn has(nd: *const Needles, p: []const u8) bool {
        for (0..nd.n) |i| if (std.mem.eql(u8, nd.pat(i), p)) return true;
        return false;
    }

    fn add(nd: *Needles, p: []const u8) void {
        if (p.len == 0 or nd.n == 3) return;
        const at: usize = if (nd.n == 0) 0 else nd.off[nd.n - 1] + nd.len[nd.n - 1];
        @memcpy(nd.store[at..][0..p.len], p);
        nd.off[nd.n] = @intCast(at);
        nd.len[nd.n] = @intCast(p.len);
        nd.n += 1;
    }

    pub fn pat(nd: *const Needles, i: usize) []const u8 {
        return nd.store[nd.off[i]..][0..nd.len[i]];
    }

    /// 最长的一份有多少字节（分块读文件时块与块之间要重叠这么多减一）。
    pub fn longest(nd: *const Needles) usize {
        var m: usize = 0;
        for (0..nd.n) |i| m = @max(m, nd.len[i]);
        return m;
    }

    pub fn findIn(nd: *const Needles, hay: []const u8) bool {
        for (0..nd.n) |i| {
            if (std.ascii.findIgnoreCase(hay, nd.pat(i)) != null) return true;
        }
        return false;
    }
};

const L = std.unicode.utf8ToUtf16LeStringLiteral;

test "UTF-8、UTF-16LE、ANSI 都能找到，英文不分大小写" {
    const nd = Needles.init(L("Hello 世界"), "Hello \xca\xc0\xbd\xe7");
    try std.testing.expect(nd.findIn("xx hello 世界 yy"));
    try std.testing.expect(nd.findIn("xx HELLO \xca\xc0\xbd\xe7 yy"));
    var u16buf: [64]u8 = undefined;
    const s = L("..hello 世界..");
    for (s, 0..) |c, i| std.mem.writeInt(u16, u16buf[i * 2 ..][0..2], c, .little);
    try std.testing.expect(nd.findIn(u16buf[0 .. s.len * 2]));
    try std.testing.expect(!nd.findIn("hello world"));
    try std.testing.expectEqual(@as(usize, 3), nd.n);
}

test "纯 ASCII：ANSI 和 UTF-8 一样时不重复" {
    const nd = Needles.init(L("abc"), "abc");
    try std.testing.expectEqual(@as(usize, 2), nd.n);
    try std.testing.expect(nd.findIn("xxABCxx"));
}
