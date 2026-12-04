//! 界面语言：中文（默认）或英文。
//!
//! 源码里界面文字照旧写中文，用这里的函数包一下：编译时在 i18n_en.zig 的表里查出英文，
//! 运行时按 `english` 选一个。查不到英文就编译报错，所以不会漏翻。
//! - `t("中文")` → UTF-8，`T("中文")` → 以 0 结尾的 UTF-16（界面画字、Win32 用）
//! - 带格式的：`en(fmt)` 在编译时给出英文格式串，调用方按 `english` 选；`bufPrint` / `print` 包好了
//! - 运行时才知道是哪一句的（表里的固定中文，比如分组名）：`tr` / `tr16`
//! - 英文语法和中文对不上、要另给一个词的地方：`pick("复制", "copied")`
//! 不翻的：文件名、路径里的虚拟位置名（“此电脑”“回收站”这些是内部标识，显示时用 `displayRoot` 换）。

const std = @import("std");

/// 当前是不是英文界面。启动时设好（settings.zig 读注册表 / 系统界面语言），切换语言时改。
pub var english: bool = false;

const Map = std.StaticStringMap([]const u8);
const table = @import("i18n_en.zig").pairs;
const map = blk: {
    @setEvalBranchQuota(200_000);
    break :blk Map.initComptime(table);
};

fn ascii(comptime s: []const u8) bool {
    for (s) |c| if (c >= 0x80) return false;
    return true;
}

/// 中文 → 英文（编译时）。纯 ASCII 的原样返回；表里没有就编译报错。
pub fn en(comptime zh: []const u8) []const u8 {
    return comptime blk: {
        @setEvalBranchQuota(100_000);
        if (ascii(zh)) break :blk zh;
        break :blk map.get(zh) orelse @compileError("i18n_en.zig 里缺这句的英文：" ++ zh);
    };
}

pub fn t(comptime zh: []const u8) []const u8 {
    if (@inComptime()) return zh;
    return if (english) comptime en(zh) else zh;
}

pub fn T(comptime zh: []const u8) [:0]const u16 {
    const z = comptime std.unicode.utf8ToUtf16LeStringLiteral(zh);
    const e = comptime std.unicode.utf8ToUtf16LeStringLiteral(en(zh));
    // 编译期的表（命令、选项行这些）里拿到的是中文，画的地方再用 tr16 换
    if (@inComptime()) return z;
    return if (english) e else z;
}

/// 按当前语言二选一（英文语法要另给词的地方）。
pub fn pick(zh: []const u8, english_text: []const u8) []const u8 {
    return if (english) english_text else zh;
}

pub fn bufPrint(buf: []u8, comptime fmt: []const u8, args: anytype) std.fmt.BufPrintError![]u8 {
    return if (english) std.fmt.bufPrint(buf, comptime en(fmt), args) else std.fmt.bufPrint(buf, fmt, args);
}

pub fn print(w: *std.Io.Writer, comptime fmt: []const u8, args: anytype) std.Io.Writer.Error!void {
    return if (english) w.print(comptime en(fmt), args) else w.print(fmt, args);
}

/// 运行时查：`s` 是表里的中文（比如 switch 返回的分组名）就给英文，否则原样。
pub fn tr(s: []const u8) []const u8 {
    if (!english) return s;
    return map.get(s) orelse s;
}

const en16 = blk: {
    @setEvalBranchQuota(2_000_000);
    var out: [table.len][:0]const u16 = undefined;
    for (table, 0..) |p, i| out[i] = std.unicode.utf8ToUtf16LeStringLiteral(p[1]);
    break :blk out;
};
const IndexMap = std.StaticStringMap(u16);
const index = blk: {
    @setEvalBranchQuota(200_000);
    var kvs: [table.len]struct { []const u8, u16 } = undefined;
    for (table, 0..) |p, i| kvs[i] = .{ p[0], i };
    break :blk IndexMap.initComptime(kvs);
};

/// 运行时查 UTF-16 的：编译时写死在表里的中文（`L("…")`）换成英文，其余原样。
pub fn tr16(s: []const u16) []const u16 {
    if (!english or s.len == 0 or s.len > 128) return s;
    var b: [512]u8 = undefined;
    var n: usize = 0;
    var it = std.unicode.Utf16LeIterator.init(s);
    while (it.nextCodepoint() catch return s) |cp| {
        if (n + 4 > b.len) return s;
        n += std.unicode.utf8Encode(cp, b[n..]) catch return s;
    }
    const i = index.get(b[0..n]) orelse return s;
    return en16[i];
}

test "lookup" {
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    try std.testing.expectEqualStrings("This PC", en("此电脑"));
    try std.testing.expectEqualStrings("abc", en("abc"));
    english = true;
    defer english = false;
    try std.testing.expectEqualStrings("This PC", t("此电脑"));
    try std.testing.expectEqualSlices(u16, L("This PC"), T("此电脑"));
    try std.testing.expectEqualStrings("Recycle Bin", tr("回收站"));
    try std.testing.expectEqualStrings("某个文件名", tr("某个文件名"));
    try std.testing.expectEqualSlices(u16, L("Recycle Bin"), tr16(L("回收站")));
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("3 items", try bufPrint(&b, "{d} 个项目", .{3}));
    try std.testing.expectEqualStrings("copied", pick("复制", "copied"));
}

test "every translation keeps the placeholders" {
    // 英文格式串和中文的占位符个数一样（位置参数 {0s} 这种算一个）
    @setEvalBranchQuota(10_000_000);
    inline for (table) |p| {
        comptime var a: usize = 0;
        comptime var b: usize = 0;
        inline for (p[0]) |c| {
            if (c == '{') a += 1;
        }
        inline for (p[1]) |c| {
            if (c == '{') b += 1;
        }
        if (a != b) @compileError("占位符个数不一样：" ++ p[0]);
    }
}
