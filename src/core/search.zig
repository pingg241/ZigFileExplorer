//! 文件名匹配（搜索框用）。和资源管理器的搜索框规则一致：
//!   * 不区分大小写；
//!   * 空格分开的几个词必须都出现（顺序不限）；
//!   * 带 `*` 或 `?` 的词按通配符匹配整个文件名（`*.txt`、`IMG_????.jpg`）；
//!   * 用引号括起来的一段当作一个词（可以包含空格）；
//!   * 含英文字母的词也按拼音 / 拼音首字母匹配中文名字（pinyin.zig）。
//! 直接在 UTF-16 上比较，不转码。

const std = @import("std");
const pinyin = @import("pinyin.zig");

pub const max_terms = 16;

pub const Term = struct {
    /// 已折叠成大写
    text: []const u16,
    glob: bool,
    /// 含英文字母：名字里有汉字时再按拼音试一次
    pinyin: bool,
};

pub const Matcher = struct {
    buf: []u16,
    terms: [max_terms]Term = undefined,
    n: usize = 0,

    /// `pattern` 会被复制（折叠大小写后存进 buf）。空查询（全是空格）返回 null。
    pub fn init(gpa: std.mem.Allocator, pattern: []const u16) !?Matcher {
        const buf = try gpa.alloc(u16, pattern.len);
        errdefer gpa.free(buf);
        var m: Matcher = .{ .buf = buf };
        var w: usize = 0;
        var i: usize = 0;
        while (i < pattern.len and m.n < max_terms) {
            while (i < pattern.len and pattern[i] == ' ') i += 1;
            if (i == pattern.len) break;
            const quoted = pattern[i] == '"';
            if (quoted) i += 1;
            const start = w;
            var glob = false;
            var letters = false;
            while (i < pattern.len) : (i += 1) {
                const c = pattern[i];
                if (quoted and c == '"') {
                    i += 1;
                    break;
                }
                if (!quoted and c == ' ') break;
                if (c == '*' or c == '?') glob = true;
                buf[w] = fold(c);
                if (buf[w] >= 'A' and buf[w] <= 'Z') letters = true;
                w += 1;
            }
            if (w > start) {
                m.terms[m.n] = .{ .text = buf[start..w], .glob = glob, .pinyin = letters and !glob };
                m.n += 1;
            }
        }
        if (m.n == 0) {
            gpa.free(buf);
            return null;
        }
        return m;
    }

    pub fn deinit(m: *Matcher, gpa: std.mem.Allocator) void {
        gpa.free(m.buf);
    }

    pub fn matches(m: *const Matcher, name: []align(1) const u16) bool {
        for (m.terms[0..m.n]) |term| {
            const ok = if (term.glob) globMatch(term.text, name) else contains(name, term.text) or
                (term.pinyin and hasHan(name) and pinyin.contains(name, term.text));
            if (!ok) return false;
        }
        return true;
    }
};

fn hasHan(name: []align(1) const u16) bool {
    for (name) |c| if (c >= 0x3400 and pinyin.isHan(c)) return true;
    return false;
}

/// 简单大小写折叠（大写）：ASCII、拉丁-1、希腊、西里尔、全角拉丁字母。中日韩文字没有大小写。
pub fn fold(c: u16) u16 {
    return switch (c) {
        'a'...'z' => c - 32,
        0xE0...0xF6, 0xF8...0xFE => c - 32, // à…þ（跳过 ÷）
        0x3B1...0x3C1, 0x3C3...0x3C9 => c - 32, // α…ω（ς 单独处理）
        0x3C2 => 0x3A3,
        0x430...0x44F => c - 32, // а…я
        0x450...0x45F => c - 80, // ѐ…џ
        0xFF41...0xFF5A => c - 32, // 全角 ａ…ｚ
        else => c,
    };
}

fn contains(hay: []align(1) const u16, needle: []const u16) bool {
    if (needle.len == 0) return true;
    if (needle.len > hay.len) return false;
    const first = needle[0];
    var i: usize = 0;
    const last = hay.len - needle.len;
    outer: while (i <= last) : (i += 1) {
        if (fold(hay[i]) != first) continue;
        for (needle[1..], 1..) |c, j| {
            if (fold(hay[i + j]) != c) continue :outer;
        }
        return true;
    }
    return false;
}

/// `*` 匹配任意多个字符，`?` 匹配一个字符。迭代回溯，最坏 O(m·n)，不会指数爆炸。
fn globMatch(pat: []const u16, name: []align(1) const u16) bool {
    var p: usize = 0;
    var n: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    while (n < name.len) {
        if (p < pat.len and (pat[p] == '?' or (pat[p] != '*' and pat[p] == fold(name[n])))) {
            p += 1;
            n += 1;
        } else if (p < pat.len and pat[p] == '*') {
            star = p;
            p += 1;
            mark = n;
        } else if (star) |s| {
            p = s + 1;
            mark += 1;
            n = mark;
        } else return false;
    }
    while (p < pat.len and pat[p] == '*') p += 1;
    return p == pat.len;
}

const L = std.unicode.utf8ToUtf16LeStringLiteral;
const t = std.testing;

fn expectMatch(pattern: []const u8, name: []const u8, want: bool) !void {
    const p16 = try std.unicode.utf8ToUtf16LeAlloc(t.allocator, pattern);
    defer t.allocator.free(p16);
    const n16 = try std.unicode.utf8ToUtf16LeAlloc(t.allocator, name);
    defer t.allocator.free(n16);
    var m = (try Matcher.init(t.allocator, p16)).?;
    defer m.deinit(t.allocator);
    try t.expectEqual(want, m.matches(n16));
}

test Matcher {
    try expectMatch("report", "Q3 Report.docx", true);
    try expectMatch("REP q3", "Q3 Report.docx", true);
    try expectMatch("rep q4", "Q3 Report.docx", false);
    try expectMatch("*.txt", "notes.TXT", true);
    try expectMatch("*.txt", "notes.txt.bak", false);
    try expectMatch("img_????.jpg", "IMG_0042.JPG", true);
    try expectMatch("img_????.jpg", "IMG_042.JPG", false);
    try expectMatch("a*b*c", "aXXbYYc", true);
    try expectMatch("a*b*c", "aXXbYY", false);
    try expectMatch("\"q3 rep\"", "Q3 Report.docx", true);
    try expectMatch("\"q3 rep\"", "Q3-Report.docx", false);
    try expectMatch("报告", "2024年度报告.pdf", true);
    try expectMatch("ПРИВЕТ", "привет.txt", true);
    try expectMatch("ÉTÉ", "été.jpg", true);
    try expectMatch("ndbg pdf", "2024年度报告.pdf", true);
    try expectMatch("ndbg *.docx", "2024年度报告.pdf", false);
    try t.expect((try Matcher.init(t.allocator, L("   "))) == null);
}
