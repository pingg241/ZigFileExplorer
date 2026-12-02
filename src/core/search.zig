//! 文件名匹配（搜索框用）。和资源管理器的搜索框规则一致：
//!   * 不区分大小写；
//!   * 空格分开的几个词必须都出现（顺序不限）；
//!   * 带 `*` 或 `?` 的词按通配符匹配整个文件名（`*.txt`、`IMG_????.jpg`）；
//!   * 用引号括起来的一段当作一个词（可以包含空格）；
//!   * 含英文字母的词也按拼音 / 拼音首字母匹配中文名字（pinyin.zig）；
//!   * `size:` `datemodified:` `ext:` `kind:` 这类属性筛选（searchfilter.zig）。
//! 直接在 UTF-16 上比较，不转码。

const std = @import("std");
const pinyin = @import("pinyin.zig");
const filter_mod = @import("searchfilter.zig");
pub const Filter = filter_mod.Filter;
pub const Clock = filter_mod.Clock;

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
    filter: Filter = .{},

    /// `pattern` 会被复制（折叠大小写后存进 buf）。空查询（全是空格）返回 null。
    pub fn init(gpa: std.mem.Allocator, pattern: []const u16) !?Matcher {
        return initWith(gpa, pattern, .{});
    }

    /// 同 `init`，日期筛选（today、thisweek……）按 `clock` 算。
    pub fn initWith(gpa: std.mem.Allocator, pattern: []const u16, clock: Clock) !?Matcher {
        // 后一半放 content: 的原文（保留大小写）
        const buf = try gpa.alloc(u16, pattern.len * 2);
        errdefer gpa.free(buf);
        var m: Matcher = .{ .buf = buf };
        var w: usize = 0;
        var i: usize = 0;
        while (i < pattern.len and m.n < max_terms) {
            while (i < pattern.len and pattern[i] == ' ') i += 1;
            if (i == pattern.len) break;
            const quoted = pattern[i] == '"';
            if (quoted) i += 1;
            const orig_start = i;
            const start = w;
            var glob = false;
            var letters = false;
            // 词中间的引号（datemodified:"this week"）：引号里的空格不断词
            var inq = quoted;
            while (i < pattern.len) : (i += 1) {
                const c = pattern[i];
                if (c == '"') {
                    if (quoted and inq) {
                        i += 1;
                        break;
                    }
                    inq = !inq;
                    continue;
                }
                if (!inq and c == ' ') break;
                if (c == '*' or c == '?') glob = true;
                buf[w] = fold(c);
                if (buf[w] >= 'A' and buf[w] <= 'Z') letters = true;
                w += 1;
            }
            if (w > start and !quoted and filter_mod.parse(&m.filter, buf[start..w], clock)) {
                // 筛选条件：不当作文件名关键词（ext: 的值还指向 buf，所以不回收这段）
                if (filter_mod.isContentKey(buf[start..w])) {
                    // content: 的值用原文（大小写原样，去掉引号）
                    var o: usize = pattern.len;
                    var after_colon = false;
                    for (pattern[orig_start..i]) |c| {
                        if (!after_colon) {
                            if (c == ':' or c == 0xFF1A) after_colon = true;
                            continue;
                        }
                        if (c == '"') continue;
                        buf[o] = c;
                        o += 1;
                    }
                    m.filter.content = buf[pattern.len..o];
                    if (o == pattern.len) m.filter.content = &.{};
                }
                continue;
            }
            if (w > start) {
                m.terms[m.n] = .{ .text = buf[start..w], .glob = glob, .pinyin = letters and !glob };
                m.n += 1;
            }
        }
        if (m.n == 0 and !m.filter.active()) {
            gpa.free(buf);
            return null;
        }
        return m;
    }

    pub fn deinit(m: *Matcher, gpa: std.mem.Allocator) void {
        gpa.free(m.buf);
    }

    /// 名字 + 只看名字和文件夹与否的筛选（ext:、kind:）。
    pub fn matchesName(m: *const Matcher, name: []align(1) const u16, is_dir: bool) bool {
        return m.filter.okName(name, is_dir) and m.matches(name);
    }

    /// 全部条件（搜索时有大小和修改时间的地方用）。
    pub fn matchesEntry(m: *const Matcher, name: []align(1) const u16, is_dir: bool, size: u64, mtime: i64) bool {
        return m.filter.okMeta(is_dir, size, mtime) and m.matchesName(name, is_dir);
    }

    /// 只比文件名关键词（命令面板之类没有属性的地方）。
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

test "属性筛选和文件名关键词一起用" {
    var m = (try Matcher.init(t.allocator, L("report ext:pdf;docx size:>1kb"))).?;
    defer m.deinit(t.allocator);
    try t.expectEqual(@as(usize, 1), m.n);
    try t.expect(m.matchesEntry(L("Q3 Report.PDF"), false, 5000, 0));
    try t.expect(!m.matchesEntry(L("Q3 Report.PDF"), false, 500, 0));
    try t.expect(!m.matchesEntry(L("Q3 Report.txt"), false, 5000, 0));
    try t.expect(!m.matchesEntry(L("notes.pdf"), false, 5000, 0));
    // 只有筛选、没有关键词也是有效的查询
    var k = (try Matcher.init(t.allocator, L("kind:folder"))).?;
    defer k.deinit(t.allocator);
    try t.expect(k.matchesName(L("src"), true) and !k.matchesName(L("a.txt"), false));
    // 引号里的空格
    var d = (try Matcher.initWith(t.allocator, L("datemodified:\"this week\""), .{})).?;
    defer d.deinit(t.allocator);
    try t.expect(d.filter.has_time and d.n == 0);
    // 认不出的值按普通关键词
    var u = (try Matcher.init(t.allocator, L("size:huge"))).?;
    defer u.deinit(t.allocator);
    try t.expect(!u.filter.active() and u.n == 1);
}

test "content: 取原文（大小写、引号里的空格），不当文件名关键词" {
    const gpa = std.testing.allocator;
    var m = (try Matcher.init(gpa, std.unicode.utf8ToUtf16LeStringLiteral("report content:\"Hello World\""))).?;
    defer m.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), m.n);
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("Hello World"), m.filter.content);
    try std.testing.expect(!m.matchesName(std.unicode.utf8ToUtf16LeStringLiteral("report"), true)); // 文件夹不算
    try std.testing.expect(m.matchesName(std.unicode.utf8ToUtf16LeStringLiteral("report.txt"), false));
    var m2 = (try Matcher.init(gpa, std.unicode.utf8ToUtf16LeStringLiteral("内容：Zfe"))).?;
    defer m2.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), m2.n);
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("Zfe"), m2.filter.content);
}
