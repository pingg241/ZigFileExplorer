//! 复制时给重名项目起新名字（和资源管理器一样的写法）：
//!   * 冲突时“保留两者”：`报告.docx` → `报告 (2).docx`、`报告 (3).docx` …
//!   * 粘贴回同一个文件夹：`报告.docx` → `报告 - 副本.docx`、`报告 - 副本 (2).docx` …
//! 文件夹不拆扩展名（`a.b` 文件夹 → `a.b (2)`）；只有开头一个点的名字（`.gitignore`）也不拆。

const std = @import("std");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

pub const Style = enum { numbered, copy };

/// 第 `n` 个候选名（n 从 1 开始；numbered 的 n = 1 就是原名，从 2 开始才加编号）。
/// 放不进 `buf` 时返回 null。
pub fn candidate(buf: []u16, name: []const u16, is_dir: bool, style: Style, n: u32) ?[]u16 {
    const dot = if (is_dir) null else extDot(name);
    const stem = name[0 .. dot orelse name.len];
    const ext = name[dot orelse name.len ..];
    var len: usize = 0;
    put(buf, &len, stem) orelse return null;
    if (style == .copy) put(buf, &len, @import("i18n.zig").T(" - 副本")) orelse return null;
    if (n >= 2) {
        var tmp: [16]u8 = undefined;
        const num = std.fmt.bufPrint(&tmp, " ({d})", .{n}) catch return null;
        if (len + num.len > buf.len) return null;
        for (num) |c| {
            buf[len] = c;
            len += 1;
        }
    }
    put(buf, &len, ext) orelse return null;
    return buf[0..len];
}

/// 扩展名前面那个点的位置；没有扩展名（或者只有开头一个点）返回 null。
fn extDot(name: []const u16) ?usize {
    const d = std.mem.lastIndexOfScalar(u16, name, '.') orelse return null;
    return if (d == 0) null else d;
}

fn put(buf: []u16, len: *usize, s: []const u16) ?void {
    if (len.* + s.len > buf.len) return null;
    @memcpy(buf[len.*..][0..s.len], s);
    len.* += s.len;
}

test "保留两者：编号加在扩展名前面" {
    var b: [64]u16 = undefined;
    try std.testing.expectEqualSlices(u16, L("报告.docx"), candidate(&b, L("报告.docx"), false, .numbered, 1).?);
    try std.testing.expectEqualSlices(u16, L("报告 (2).docx"), candidate(&b, L("报告.docx"), false, .numbered, 2).?);
    try std.testing.expectEqualSlices(u16, L("a.tar (3).gz"), candidate(&b, L("a.tar.gz"), false, .numbered, 3).?);
    try std.testing.expectEqualSlices(u16, L("a.b (2)"), candidate(&b, L("a.b"), true, .numbered, 2).?);
    try std.testing.expectEqualSlices(u16, L(".gitignore (2)"), candidate(&b, L(".gitignore"), false, .numbered, 2).?);
    try std.testing.expectEqualSlices(u16, L("Makefile (10)"), candidate(&b, L("Makefile"), false, .numbered, 10).?);
}

test "副本" {
    var b: [64]u16 = undefined;
    try std.testing.expectEqualSlices(u16, L("x - 副本.txt"), candidate(&b, L("x.txt"), false, .copy, 1).?);
    try std.testing.expectEqualSlices(u16, L("x - 副本 (2).txt"), candidate(&b, L("x.txt"), false, .copy, 2).?);
    try std.testing.expectEqualSlices(u16, L("dir - 副本"), candidate(&b, L("dir"), true, .copy, 1).?);
    var small: [4]u16 = undefined;
    try std.testing.expectEqual(@as(?[]u16, null), candidate(&small, L("x.txt"), false, .copy, 1));
}
