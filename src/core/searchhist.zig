//! 搜索框的历史和建议（和资源管理器一样：点进搜索框就列出最近搜过的，边打字边筛）。
//!
//! 两个来源：
//!   * zfe 自己的历史：存在 HKCU\Software\zfe 的 SearchHistory（REG_MULTI_SZ，最近的在前），在这里增删。
//!   * 资源管理器的搜索历史：HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\WordWheelQuery，只读不写。
//!     这个键的格式微软没有文档，各家资料说法也不一致（winreg-kb 把它归在 MRUList 一类，
//!     https://winreg-kb.readthedocs.io/en/latest/sources/explorer-keys/Most-recently-used.html ；
//!     而 PowerShell 的 Get-WordWheelQuery 脚本读的是一堆 UTF-16 的值，跳过名叫 MRUListEx 的那个，
//!     https://www.powershellgallery.com/packages/Soap/6.1.0/Content/Soap%5CGet-WordWheelQuery.ps1 ）。
//!     所以这里读得很宽松：有 MRUListEx（4 字节小端序号的数组，0xFFFFFFFF 结尾，最近的在前）就按它的顺序取名叫“序号”的值，
//!     没有就按 0、1、2…… 取；值是以 0 结尾的 UTF-16 文字。读不懂就当没有。正因为格式没有文档，我们不往里写。
//! 另外，打字打到一半的筛选关键词（`si` → `size:`、`kind:p` → `kind:picture`）也给出补全建议，
//! 关键词和 searchfilter.zig 认的一致。

const std = @import("std");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

pub const max_history = 50;

/// MRUListEx 里的序号（0xFFFFFFFF 或数据结束就停）。
pub fn mruIndices(bytes: []const u8, out: []u32) []u32 {
    var n: usize = 0;
    var i: usize = 0;
    while (i + 4 <= bytes.len and n < out.len) : (i += 4) {
        const v = std.mem.readInt(u32, bytes[i..][0..4], .little);
        if (v == 0xFFFFFFFF) break;
        out[n] = v;
        n += 1;
    }
    return out[0..n];
}

/// 一个值的数据 → 文字（到第一个 0 为止；奇数长度丢掉最后一个字节）。
pub fn decodeEntry(bytes: []const u8, buf: []u16) []const u16 {
    const n = @min(bytes.len / 2, buf.len);
    var k: usize = 0;
    while (k < n) : (k += 1) {
        const c = std.mem.readInt(u16, bytes[k * 2 ..][0..2], .little);
        if (c == 0) break;
        buf[k] = c;
    }
    return std.mem.trim(u16, buf[0..k], L(" \t"));
}

/// REG_MULTI_SZ → 每一项（空项跳过）。
pub fn splitMulti(data: []const u16) std.mem.TokenIterator(u16, .scalar) {
    return std.mem.tokenizeScalar(u16, data, 0);
}

fn lower(c: u16) u16 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}

pub fn eqlNoCase(a: []const u16, b: []const u16) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (lower(x) != lower(y)) return false;
    return true;
}

pub fn startsWithNoCase(s: []const u16, prefix: []const u16) bool {
    return s.len >= prefix.len and eqlNoCase(s[0..prefix.len], prefix);
}

pub fn containsNoCase(s: []const u16, needle: []const u16) bool {
    if (needle.len == 0) return true;
    if (needle.len > s.len) return false;
    var i: usize = 0;
    while (i + needle.len <= s.len) : (i += 1) if (eqlNoCase(s[i..][0..needle.len], needle)) return true;
    return false;
}

/// zfe 自己的历史：最近的在前，不分大小写去重，最多 max_history 条。
pub const History = struct {
    items: std.ArrayList([]u16) = .empty,

    pub fn deinit(h: *History, gpa: std.mem.Allocator) void {
        for (h.items.items) |s| gpa.free(s);
        h.items.deinit(gpa);
    }

    /// 搜过一次 `q`：放到最前面（原来有就挪过来）。
    pub fn add(h: *History, gpa: std.mem.Allocator, q_in: []const u16) !void {
        const q = std.mem.trim(u16, q_in, L(" \t"));
        if (q.len == 0) return;
        if (h.find(q)) |i| {
            const s = h.items.orderedRemove(i);
            gpa.free(s);
        }
        const d = try gpa.dupe(u16, q);
        errdefer gpa.free(d);
        try h.items.insert(gpa, 0, d);
        while (h.items.items.len > max_history) gpa.free(h.items.pop().?);
    }

    pub fn remove(h: *History, gpa: std.mem.Allocator, q: []const u16) bool {
        const i = h.find(q) orelse return false;
        gpa.free(h.items.orderedRemove(i));
        return true;
    }

    pub fn find(h: *const History, q: []const u16) ?usize {
        for (h.items.items, 0..) |s, i| if (eqlNoCase(s, q)) return i;
        return null;
    }

    /// 从 REG_MULTI_SZ 读回来（替换现有内容）。
    pub fn load(h: *History, gpa: std.mem.Allocator, data: []const u16) !void {
        for (h.items.items) |s| gpa.free(s);
        h.items.clearRetainingCapacity();
        var it = splitMulti(data);
        while (it.next()) |s| {
            if (h.items.items.len >= max_history) break;
            if (h.find(s) != null) continue;
            try h.items.append(gpa, try gpa.dupe(u16, s));
        }
    }

    /// 写成 REG_MULTI_SZ（每项后一个 0，最后再一个 0）。
    pub fn serialize(h: *const History, gpa: std.mem.Allocator) ![]u16 {
        var out: std.ArrayList(u16) = .empty;
        errdefer out.deinit(gpa);
        for (h.items.items) |s| {
            try out.appendSlice(gpa, s);
            try out.append(gpa, 0);
        }
        try out.append(gpa, 0);
        return out.toOwnedSlice(gpa);
    }
};

// ---------------------------------------------------------------- 建议

pub const Source = enum { history, explorer, filter };

pub const Suggestion = struct {
    /// 选中后搜索框里的完整文字
    text: []const u16,
    source: Source,
};

/// 筛选关键词（和 searchfilter.zig 认的一致），带一个常用的值做例子。
const keywords = [_][]const u16{
    L("size:"), L("datemodified:"), L("ext:"), L("kind:"), L("content:"),
    L("大小:"),
    L("修改日期:"),
    L("扩展名:"),
    L("类型:"),
};
const kind_values = [_][]const u16{ L("folder"), L("file"), L("picture"), L("video"), L("music"), L("document"), L("archive"), L("program"), L("code") };
const date_values = [_][]const u16{ L("today"), L("yesterday"), L("thisweek"), L("lastweek"), L("thismonth"), L("lastmonth"), L("thisyear"), L("lastyear") };
const size_values = [_][]const u16{ L(">1MB"), L(">100MB"), L(">1GB"), L("<100KB"), L("empty") };

/// 输入框里最后一个词的起点（空格分隔；引号里的空格不算）。
fn lastTokenStart(typed: []const u16) usize {
    var start: usize = 0;
    var quoted = false;
    for (typed, 0..) |c, i| {
        if (c == '"') quoted = !quoted;
        if (c == ' ' and !quoted) start = i + 1;
    }
    return start;
}

/// 算建议：先是筛选关键词的补全，再是历史（自己的在前，再是资源管理器的），按包含关系筛（不分大小写），去重。
/// 文字拼在 `arena` 里。
pub fn suggest(arena: std.mem.Allocator, typed_in: []const u16, own: []const []const u16, explorer: []const []const u16, out: *std.ArrayList(Suggestion), max: usize) !void {
    const typed = std.mem.trimStart(u16, typed_in, L(" "));
    const ts = lastTokenStart(typed);
    const tok = typed[ts..];
    // 关键词补全：最后一个词打了一部分
    if (tok.len > 0) {
        if (std.mem.indexOfScalar(u16, tok, ':')) |colon| {
            const key = tok[0 .. colon + 1];
            const val = tok[colon + 1 ..];
            const values: []const []const u16 = if (eqlNoCase(key, L("kind:")) or eqlNoCase(key, L("类型:")))
                &kind_values
            else if (eqlNoCase(key, L("datemodified:")) or eqlNoCase(key, L("modified:")) or eqlNoCase(key, L("date:")) or eqlNoCase(key, L("修改日期:")))
                &date_values
            else if (eqlNoCase(key, L("size:")) or eqlNoCase(key, L("大小:")))
                &size_values
            else
                &.{};
            for (values) |v| {
                if (out.items.len >= max) return;
                if (!startsWithNoCase(v, val) or v.len == val.len) continue;
                const t = try std.mem.concat(arena, u16, &.{ typed[0..ts], key, v });
                try out.append(arena, .{ .text = t, .source = .filter });
            }
        } else {
            for (keywords) |k| {
                if (out.items.len >= max) return;
                if (!startsWithNoCase(k, tok)) continue;
                const t = try std.mem.concat(arena, u16, &.{ typed[0..ts], k });
                try out.append(arena, .{ .text = t, .source = .filter });
            }
        }
    }
    const lists = [_]struct { items: []const []const u16, src: Source }{ .{ .items = own, .src = .history }, .{ .items = explorer, .src = .explorer } };
    for (lists) |l| for (l.items) |h| {
        if (out.items.len >= max) return;
        if (!containsNoCase(h, std.mem.trim(u16, typed, L(" ")))) continue;
        if (eqlNoCase(h, std.mem.trim(u16, typed, L(" ")))) continue; // 和输入一模一样的不列
        var dup = false;
        for (out.items) |s| if (eqlNoCase(s.text, h)) {
            dup = true;
            break;
        };
        if (dup) continue;
        try out.append(arena, .{ .text = h, .source = l.src });
    };
}

test "MRUListEx 和值的解码" {
    const bytes = [_]u8{ 2, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF, 9, 9 };
    var idx: [8]u32 = undefined;
    try std.testing.expectEqualSlices(u32, &.{ 2, 0, 1 }, mruIndices(&bytes, &idx));
    try std.testing.expectEqual(@as(usize, 0), mruIndices(&.{ 0xFF, 0xFF, 0xFF, 0xFF }, &idx).len);
    try std.testing.expectEqual(@as(usize, 1), mruIndices(&.{ 5, 0, 0, 0, 1 }, &idx).len); // 不完整的尾巴不算
    const s = std.mem.sliceAsBytes(L("report\x00junk"));
    var b: [32]u16 = undefined;
    try std.testing.expectEqualSlices(u16, L("report"), decodeEntry(s, &b));
    try std.testing.expectEqualSlices(u16, L("ab"), decodeEntry(&.{ 'a', 0, 'b', 0, 'c' }, &b));
}

test "历史：去重、挪到最前、上限、读写 REG_MULTI_SZ" {
    const gpa = std.testing.allocator;
    var h: History = .{};
    defer h.deinit(gpa);
    try h.add(gpa, L("foo"));
    try h.add(gpa, L(" bar "));
    try h.add(gpa, L("FOO"));
    try std.testing.expectEqual(@as(usize, 2), h.items.items.len);
    try std.testing.expectEqualSlices(u16, L("FOO"), h.items.items[0]);
    try std.testing.expectEqualSlices(u16, L("bar"), h.items.items[1]);
    const data = try h.serialize(gpa);
    defer gpa.free(data);
    try std.testing.expectEqualSlices(u16, L("FOO\x00bar\x00\x00"), data);
    var h2: History = .{};
    defer h2.deinit(gpa);
    try h2.load(gpa, data);
    try std.testing.expectEqual(@as(usize, 2), h2.items.items.len);
    try std.testing.expect(h2.remove(gpa, L("foo")));
    try std.testing.expectEqual(@as(usize, 1), h2.items.items.len);
    var i: usize = 0;
    while (i < max_history + 10) : (i += 1) {
        var buf: [8]u16 = undefined;
        buf[0] = 'q';
        buf[1] = @intCast('0' + i % 10);
        buf[2] = @intCast('0' + i / 10);
        try h.add(gpa, buf[0..3]);
    }
    try std.testing.expectEqual(@as(usize, max_history), h.items.items.len);
}

test "建议：关键词补全、值补全、历史筛选和去重" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList(Suggestion) = .empty;
    try suggest(a, L("report si"), &.{}, &.{}, &out, 8);
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expectEqualSlices(u16, L("report size:"), out.items[0].text);

    out.clearRetainingCapacity();
    try suggest(a, L("kind:p"), &.{}, &.{}, &out, 8);
    try std.testing.expectEqualSlices(u16, L("kind:picture"), out.items[0].text);
    try std.testing.expectEqualSlices(u16, L("kind:program"), out.items[1].text);

    out.clearRetainingCapacity();
    const own = [_][]const u16{ L("Report 2026"), L("budget") };
    const exp = [_][]const u16{ L("report 2026"), L("old report"), L("photos") };
    try suggest(a, L("rep"), &own, &exp, &out, 8);
    try std.testing.expectEqual(@as(usize, 2), out.items.len);
    try std.testing.expectEqualSlices(u16, L("Report 2026"), out.items[0].text);
    try std.testing.expectEqual(Source.history, out.items[0].source);
    try std.testing.expectEqualSlices(u16, L("old report"), out.items[1].text);
    try std.testing.expectEqual(Source.explorer, out.items[1].source);

    // 空输入：列出全部历史
    out.clearRetainingCapacity();
    try suggest(a, L(""), &own, &exp, &out, 3);
    try std.testing.expectEqual(@as(usize, 3), out.items.len);

    // 引号里的空格不分词
    out.clearRetainingCapacity();
    try suggest(a, L("datemodified:\"this w"), &.{}, &.{}, &out, 8);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
}
