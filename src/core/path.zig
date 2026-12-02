//! UTF-16 路径工具。程序内部只保存“规范化的绝对 Win32 路径”：
//!   * 盘符根目录：`C:\`（保留结尾反斜杠）
//!   * 盘符子目录：`C:\Users\me`（不带结尾反斜杠）
//!   * UNC：`\\server\share` 及其子目录
//! 打开目录时再一次性转换为 NT 路径（`\??\C:\...`），交给 NtOpenFile，
//! 这样完全绕开 Win32 的路径解析层（RtlDosPathNameToNtPathName 及 MAX_PATH 限制）。

const std = @import("std");

pub const max_len = 32767; // NT 路径的硬上限（UNICODE_STRING.Length 是 u16 字节数）

pub const Kind = enum { drive_root, drive, unc_root, unc };

pub const Error = error{ NotAbsolute, NameTooLong };

inline fn isSep(c: u16) bool {
    return c == '\\' or c == '/';
}

inline fn isAlpha(c: u16) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z');
}

/// 判断规范化路径的类型。非绝对路径返回 null。
pub fn kind(p: []const u16) ?Kind {
    if (p.len >= 3 and isAlpha(p[0]) and p[1] == ':' and isSep(p[2])) {
        return if (p.len == 3) .drive_root else .drive;
    }
    if (p.len >= 2 and isSep(p[0]) and isSep(p[1])) {
        // \\server\share[\...]
        const after = p[2..];
        const srv_end = std.mem.indexOfAny(u16, after, &.{ '\\', '/' }) orelse return null;
        if (srv_end == 0) return null;
        const share = after[srv_end + 1 ..];
        if (share.len == 0) return null;
        const share_end = std.mem.indexOfAny(u16, share, &.{ '\\', '/' });
        if (share_end == null or share_end.? + 1 == share.len) return .unc_root;
        return .unc;
    }
    return null;
}

/// `\\server`（可带一个结尾反斜杠）：只有服务器名、还没到共享，返回服务器名的长度（含前导 `\\`），否则 null。
/// 这种路径不是文件系统路径（`kind` 返回 null），由界面列出服务器上的共享。
/// `\\?\`、`\\.\` 这类设备前缀不算。
pub fn server(p: []const u16) ?usize {
    if (p.len < 3 or !isSep(p[0]) or !isSep(p[1])) return null;
    var end = p.len;
    if (isSep(p[end - 1])) end -= 1;
    if (end <= 2) return null;
    const name = p[2..end];
    if (std.mem.indexOfAny(u16, name, &.{ '\\', '/' }) != null) return null;
    if (name.len == 1 and (name[0] == '?' or name[0] == '.')) return null;
    return end;
}

/// 把规范化的 Win32 路径写成 NT 路径（`\??\C:\x` 或 `\??\UNC\server\share\x`）。
pub fn toNt(buf: []u16, p: []const u16) Error![]u16 {
    const k = kind(p) orelse return error.NotAbsolute;
    const prefix = std.unicode.utf8ToUtf16LeStringLiteral("\\??\\");
    const unc = std.unicode.utf8ToUtf16LeStringLiteral("UNC");
    var n: usize = 0;
    const body: []const u16 = switch (k) {
        .drive, .drive_root => p,
        .unc, .unc_root => p[1..], // 去掉一个前导反斜杠，下面再拼 "UNC"
    };
    const need = prefix.len + body.len + @as(usize, if (k == .unc or k == .unc_root) unc.len else 0);
    if (need > buf.len or need * 2 > std.math.maxInt(u16)) return error.NameTooLong;
    @memcpy(buf[0..prefix.len], prefix);
    n = prefix.len;
    if (k == .unc or k == .unc_root) {
        @memcpy(buf[n..][0..unc.len], unc);
        n += unc.len;
    }
    @memcpy(buf[n..][0..body.len], body);
    n += body.len;
    for (buf[0..n]) |*c| {
        if (c.* == '/') c.* = '\\';
    }
    return buf[0..n];
}

/// 上一级目录。根目录（`C:\` 或 `\\server\share`）返回 null，表示回到“此电脑”。
pub fn parent(p: []const u16) ?[]const u16 {
    const k = kind(p) orelse return null;
    switch (k) {
        .drive_root, .unc_root => return null,
        .drive, .unc => {
            const trimmed = std.mem.trimEnd(u16, p, &.{ '\\', '/' });
            const sep = std.mem.lastIndexOfAny(u16, trimmed, &.{ '\\', '/' }) orelse return null;
            // "C:\foo" -> "C:\"（根目录保留反斜杠）
            if (k == .drive and sep == 2) return p[0..3];
            return trimmed[0..sep];
        },
    }
}

/// 拼接子目录：`dir` + `\` + `name`，写入 `buf`。
pub fn join(buf: []u16, dir: []const u16, name: []const u16) Error![]u16 {
    const needs_sep = dir.len > 0 and !isSep(dir[dir.len - 1]);
    const total = dir.len + @intFromBool(needs_sep) + name.len;
    if (total > buf.len or total > max_len) return error.NameTooLong;
    @memcpy(buf[0..dir.len], dir);
    var n = dir.len;
    if (needs_sep) {
        buf[n] = '\\';
        n += 1;
    }
    @memcpy(buf[n..][0..name.len], name);
    return buf[0 .. n + name.len];
}

/// 规范化用户输入：`/` 换成 `\`，去掉多余的结尾分隔符，`c:` 补成 `C:\`。原地修改。
pub fn normalize(p: []u16) Error![]u16 {
    for (p) |*c| {
        if (c.* == '/') c.* = '\\';
    }
    var s = p;
    if (s.len == 2 and isAlpha(s[0]) and s[1] == ':') return error.NotAbsolute; // 调用方负责补 '\'
    if (s.len >= 2 and isAlpha(s[0]) and s[1] == ':') {
        if (s[0] >= 'a' and s[0] <= 'z') s[0] -= 32;
    }
    while (s.len > 3 and isSep(s[s.len - 1])) s = s[0 .. s.len - 1];
    _ = kind(s) orelse return error.NotAbsolute;
    return s;
}

/// 地址栏的一段：显示 `p[label_start..label_end]`，点击后去 `p[0..prefix_end]`。
pub const Crumb = struct { label_start: usize, label_end: usize, prefix_end: usize };

/// 把规范化路径拆成地址栏的各段：`C:\Users\me` → `C:`、`Users`、`me`；
/// `\\srv\share\x` → `\\srv\share`、`x`。非绝对路径不产生任何段。
pub const CrumbIter = struct {
    p: []const u16,
    i: usize = 0,
    started: bool = false,

    pub fn next(it: *CrumbIter) ?Crumb {
        const p = it.p;
        if (!it.started) {
            it.started = true;
            const k = kind(p) orelse {
                // `\\srv`：一段，点它列出共享
                const n = server(p) orelse return null;
                it.i = p.len;
                return .{ .label_start = 0, .label_end = n, .prefix_end = n };
            };
            switch (k) {
                .drive_root, .drive => {
                    it.i = 3;
                    return .{ .label_start = 0, .label_end = 2, .prefix_end = 3 };
                },
                .unc_root, .unc => {
                    // `\\srv` 单独一段（点它列出共享），共享名和下面的文件夹各一段
                    const srv_end = 2 + std.mem.indexOfAny(u16, p[2..], &.{ '\\', '/' }).?;
                    it.i = srv_end;
                    return .{ .label_start = 0, .label_end = srv_end, .prefix_end = srv_end };
                },
            }
        }
        while (it.i < p.len and isSep(p[it.i])) it.i += 1;
        if (it.i >= p.len) return null;
        const start = it.i;
        const end = if (std.mem.indexOfAny(u16, p[start..], &.{ '\\', '/' })) |e| start + e else p.len;
        it.i = end;
        return .{ .label_start = start, .label_end = end, .prefix_end = end };
    }
};

pub fn crumbs(p: []const u16) CrumbIter {
    return .{ .p = p };
}

// ---------------------------------------------------------------- tests

const L = std.unicode.utf8ToUtf16LeStringLiteral;
const t = std.testing;

test "kind" {
    try t.expectEqual(Kind.drive_root, kind(L("C:\\")).?);
    try t.expectEqual(Kind.drive, kind(L("C:\\Users")).?);
    try t.expectEqual(Kind.unc_root, kind(L("\\\\srv\\share")).?);
    try t.expectEqual(Kind.unc_root, kind(L("\\\\srv\\share\\")).?);
    try t.expectEqual(Kind.unc, kind(L("\\\\srv\\share\\dir")).?);
    try t.expect(kind(L("relative\\x")) == null);
    try t.expect(kind(L("C:")) == null);
    try t.expect(kind(L("\\\\srv")) == null);
}

test "server" {
    try t.expectEqual(@as(?usize, 5), server(L("\\\\srv")));
    try t.expectEqual(@as(?usize, 5), server(L("\\\\srv\\")));
    try t.expectEqual(@as(?usize, null), server(L("\\\\srv\\share")));
    try t.expectEqual(@as(?usize, null), server(L("\\\\")));
    try t.expectEqual(@as(?usize, null), server(L("\\\\?\\")));
    try t.expectEqual(@as(?usize, null), server(L("C:\\")));
}

test "toNt" {
    var buf: [64]u16 = undefined;
    try t.expectEqualSlices(u16, L("\\??\\C:\\"), try toNt(&buf, L("C:\\")));
    try t.expectEqualSlices(u16, L("\\??\\C:\\Users\\me"), try toNt(&buf, L("C:/Users/me")));
    try t.expectEqualSlices(u16, L("\\??\\UNC\\srv\\share\\x"), try toNt(&buf, L("\\\\srv\\share\\x")));
    try t.expectError(error.NotAbsolute, toNt(&buf, L("foo")));
    var small: [4]u16 = undefined;
    try t.expectError(error.NameTooLong, toNt(&small, L("C:\\Users")));
}

test "parent" {
    try t.expectEqualSlices(u16, L("C:\\"), parent(L("C:\\Users")).?);
    try t.expectEqualSlices(u16, L("C:\\Users"), parent(L("C:\\Users\\me")).?);
    try t.expect(parent(L("C:\\")) == null);
    try t.expectEqualSlices(u16, L("\\\\srv\\share"), parent(L("\\\\srv\\share\\dir")).?);
    try t.expect(parent(L("\\\\srv\\share")) == null);
}

test "join" {
    var buf: [64]u16 = undefined;
    try t.expectEqualSlices(u16, L("C:\\Windows"), try join(&buf, L("C:\\"), L("Windows")));
    try t.expectEqualSlices(u16, L("C:\\a\\b"), try join(&buf, L("C:\\a"), L("b")));
}

test "normalize" {
    var a = L("c:/Users/me//").*;
    try t.expectEqualSlices(u16, L("C:\\Users\\me"), try normalize(&a));
    var b = L("D:\\").*;
    try t.expectEqualSlices(u16, L("D:\\"), try normalize(&b));
    var c = L("nope").*;
    try t.expectError(error.NotAbsolute, normalize(&c));
}

test "crumbs" {
    const cases = .{
        .{ L("C:\\"), &[_][]const u16{L("C:")}, &[_][]const u16{L("C:\\")} },
        .{ L("C:\\Users\\me"), &[_][]const u16{ L("C:"), L("Users"), L("me") }, &[_][]const u16{ L("C:\\"), L("C:\\Users"), L("C:\\Users\\me") } },
        .{ L("\\\\srv"), &[_][]const u16{L("\\\\srv")}, &[_][]const u16{L("\\\\srv")} },
        .{ L("\\\\srv\\share"), &[_][]const u16{ L("\\\\srv"), L("share") }, &[_][]const u16{ L("\\\\srv"), L("\\\\srv\\share") } },
        .{ L("\\\\srv\\share\\x\\y"), &[_][]const u16{ L("\\\\srv"), L("share"), L("x"), L("y") }, &[_][]const u16{ L("\\\\srv"), L("\\\\srv\\share"), L("\\\\srv\\share\\x"), L("\\\\srv\\share\\x\\y") } },
    };
    inline for (cases) |c| {
        var it = crumbs(c[0]);
        var n: usize = 0;
        while (it.next()) |cr| : (n += 1) {
            try t.expectEqualSlices(u16, c[1][n], c[0][cr.label_start..cr.label_end]);
            try t.expectEqualSlices(u16, c[2][n], c[0][0..cr.prefix_end]);
        }
        try t.expectEqual(c[1].len, n);
    }
    var none = crumbs(L("rel"));
    try t.expect(none.next() == null);
}
