//! 每个文件夹记住自己的视图和排序（和资源管理器一样：在某个文件夹里换成大图标、按修改日期排，
//! 下次再进这个文件夹还是这样；没设过的文件夹沿用当前的）。
//!
//! 存在 HKCU\Software\zfe\Views 下：值名是小写的文件夹路径，REG_DWORD 数据
//! = 视图 | 排序列 << 8 | 方向 << 16 | 分组依据 << 24。注册表自己负责持久化和并发，查一次是一次 RegGetValueW。

const std = @import("std");
const core = @import("core");
const win32 = @import("../platform/win/win32.zig");
const grid = @import("grid.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;
const key = L("Software\\zfe\\Views");
/// 注册表值名最长 16383 个字符
const max_name = 16000;

pub const Saved = struct {
    view: grid.View,
    sort_key: core.entries.SortKey,
    sort_dir: core.entries.Direction,
    group: core.groups.Key = .none,
};

fn valueName(buf: *[max_name + 1]u16, path: []const u16) ?[:0]const u16 {
    if (path.len == 0 or path.len > max_name) return null;
    // 去掉末尾的“\”（根目录“C:\”保留），大小写不敏感
    var p = path;
    if (p.len > 3 and p[p.len - 1] == '\\') p = p[0 .. p.len - 1];
    for (p, buf[0..p.len]) |c, *o| o.* = if (c >= 'A' and c <= 'Z') c + 32 else c;
    buf[p.len] = 0;
    return buf[0..p.len :0];
}

pub fn get(path: []const u16) ?Saved {
    var buf: [max_name + 1]u16 = undefined;
    const name = valueName(&buf, path) orelse return null;
    const v = win32.readUserDword(key, name.ptr) orelse return null;
    return .{
        .view = std.enums.fromInt(grid.View, @as(u8, @truncate(v))) orelse return null,
        .sort_key = std.enums.fromInt(core.entries.SortKey, @as(u8, @truncate(v >> 8))) orelse return null,
        .sort_dir = std.enums.fromInt(core.entries.Direction, @as(u8, @truncate(v >> 16))) orelse return null,
        .group = std.enums.fromInt(core.groups.Key, @as(u8, @truncate(v >> 24))) orelse .none,
    };
}

pub fn put(path: []const u16, s: Saved) void {
    var buf: [max_name + 1]u16 = undefined;
    const name = valueName(&buf, path) orelse return;
    const v: u32 = @as(u32, @backingInt(s.view)) | @as(u32, @backingInt(s.sort_key)) << 8 | @as(u32, @backingInt(s.sort_dir)) << 16 | @as(u32, @backingInt(s.group)) << 24;
    _ = win32.RegSetKeyValueW(win32.HKEY_CURRENT_USER, key, name.ptr, win32.REG_DWORD, &v, @sizeOf(u32));
}
