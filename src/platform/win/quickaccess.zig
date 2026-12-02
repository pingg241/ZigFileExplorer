//! 快速访问（资源管理器左边“主页 / 快速访问”下面那些固定的文件夹）。
//!
//! 和资源管理器共用同一份列表：读的是 Shell 的快速访问文件夹 `shell:::{679f85cb-0220-4080-b29b-5540cc05aab6}`
//! 的内容（和 Blender 的“系统书签”、各种 PowerShell 脚本的做法一样），固定 / 取消固定用 Shell 自己的
//! “pintohome” / “unpinfromhome” 动词，所以在 zfe 里固定的文件夹资源管理器里也有，反过来也一样。
//! 这个文件夹里可能还有“常用文件夹”（系统按使用频率加的），资源管理器的导航窗格把它们和固定项一起显示，
//! 这里也一样；只保留真实的文件系统文件夹（跳过库、网络位置以外的虚拟项）。
//! 参考：https://projects.blender.org/blender/blender/pulls/108431/files
//!       https://woshub.com/add-remove-pinned-folders-quick-access-powershell-gpo/
//!
//! Shell 命名空间要加载 shell32 的不少东西（首次几十毫秒），所以调用方放在后台线程里做。

const std = @import("std");
const com = @import("com.zig");
const shell = @import("shell.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

pub const folder = L("shell:::{679f85cb-0220-4080-b29b-5540cc05aab6}");

const BHID_EnumItems = com.GUID.parse("{94f60519-2850-4924-aa5a-d15e84868039}");
const IID_IEnumShellItems = com.GUID.parse("{70629033-e363-4a28-a567-0db78006e6d7}");

// shobjidl.h
const SIGDN_NORMALDISPLAY: u32 = 0;
const SIGDN_FILESYSPATH: u32 = 0x80058000;
const SFGAO_FOLDER: u32 = 0x20000000;
const SFGAO_FILESYSTEM: u32 = 0x40000000;

extern "ole32" fn CoTaskMemFree(?*anyopaque) callconv(.winapi) void;

pub const Item = struct { path: []u16, label: []u16 };

/// 列出快速访问里的文件夹（按资源管理器里的顺序）。字符串分配在 `arena` 里。
/// 调用线程要已经初始化过 COM。
pub fn list(arena: std.mem.Allocator) ![]Item {
    const qa = try shell.IShellItem.fromPath(folder);
    defer qa.release();
    var en_raw: ?*anyopaque = null;
    // IShellItem::BindToHandler（槽 3）
    try com.check(com.call(fn (*shell.IShellItem, ?*anyopaque, *const com.GUID, *const com.GUID, *?*anyopaque) callconv(.winapi) com.HRESULT, qa, 3, .{ null, &BHID_EnumItems, &IID_IEnumShellItems, &en_raw }));
    const en = en_raw.?;
    defer com.release(en);

    var out: std.ArrayList(Item) = .empty;
    while (true) {
        var it_raw: ?*anyopaque = null;
        var got: u32 = 0;
        // IEnumShellItems::Next（槽 3）
        const hr = com.call(fn (*anyopaque, u32, *?*anyopaque, *u32) callconv(.winapi) com.HRESULT, en, 3, .{ 1, &it_raw, &got });
        if (hr != 0 or got == 0) break;
        const it = it_raw orelse break;
        defer com.release(it);
        // IShellItem::GetAttributes（槽 6）：两个属性都有才返回 S_OK
        var attrs: u32 = 0;
        _ = com.call(fn (*anyopaque, u32, *u32) callconv(.winapi) com.HRESULT, it, 6, .{ SFGAO_FOLDER | SFGAO_FILESYSTEM, &attrs });
        if (attrs & SFGAO_FOLDER == 0 or attrs & SFGAO_FILESYSTEM == 0) continue;
        const path = displayName(arena, it, SIGDN_FILESYSPATH) orelse continue;
        const label = displayName(arena, it, SIGDN_NORMALDISPLAY) orelse path;
        try out.append(arena, .{ .path = path, .label = label });
    }
    return out.items;
}

fn displayName(arena: std.mem.Allocator, it: *anyopaque, sigdn: u32) ?[]u16 {
    var name: ?[*:0]u16 = null;
    // IShellItem::GetDisplayName（槽 5）
    if (com.call(fn (*anyopaque, u32, *?[*:0]u16) callconv(.winapi) com.HRESULT, it, 5, .{ sigdn, &name }) < 0) return null;
    const z = name orelse return null;
    defer CoTaskMemFree(z);
    const s = std.mem.span(z);
    if (s.len == 0) return null;
    return arena.dupe(u16, s) catch null;
}
