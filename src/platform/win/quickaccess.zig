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
//!
//! Windows 11 主文件夹的“收藏”（右键文件“添加到收藏夹”）也在这个文件夹里：是文件（不是文件夹），
//! 并且 System.Home.IsPinned（propkey.h PKEY_Home_IsPinned）为真；只看这个属性，
//! 不把快速访问里可能出现的“最近使用的文件”当成收藏。添加和移除用的也是 pintohome / unpinfromhome。
//!
//! Shell 命名空间要加载 shell32 的不少东西（首次几十毫秒），所以调用方放在后台线程里做。

const std = @import("std");
const com = @import("com.zig");
const shell = @import("shell.zig");
const win32 = @import("win32.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

pub const folder = L("shell:::{679f85cb-0220-4080-b29b-5540cc05aab6}");

const BHID_EnumItems = com.GUID.parse("{94f60519-2850-4924-aa5a-d15e84868039}");
const BHID_SFUIObject = com.GUID.parse("{3981e225-f559-11d3-8e3a-00c04f6837d5}"); // shlguid.h
const IID_IEnumShellItems = com.GUID.parse("{70629033-e363-4a28-a567-0db78006e6d7}");
const IID_IShellItem2 = com.GUID.parse("{7e9fb0d3-919f-4307-ab2e-9b1860310c93}"); // shobjidl.h
const PROPERTYKEY = extern struct { fmtid: com.GUID, pid: u32 };
/// propkey.h：DEFINE_PROPERTYKEY(PKEY_Home_IsPinned, 0x30c8eef4,0xa832,0x41e2,…, 4)
const PKEY_Home_IsPinned: PROPERTYKEY = .{ .fmtid = com.GUID.parse("{30c8eef4-a832-41e2-ab32-e3c3ca28fd29}"), .pid = 4 };

// shobjidl.h
const SIGDN_NORMALDISPLAY: u32 = 0;
const SIGDN_FILESYSPATH: u32 = 0x80058000;
const SFGAO_FOLDER: u32 = 0x20000000;
const SFGAO_FILESYSTEM: u32 = 0x40000000;

extern "ole32" fn CoTaskMemFree(?*anyopaque) callconv(.winapi) void;

pub const Item = struct {
    path: []u16,
    label: []u16,
    /// 主文件夹“收藏”里的文件（不是快速访问的文件夹）
    favorite: bool = false,
};

/// 列出快速访问里的文件夹和收藏的文件（按资源管理器里的顺序）。字符串分配在 `arena` 里。
/// 调用线程要已经初始化过 COM。
pub fn list(arena: std.mem.Allocator) ![]Item {
    var out: std.ArrayList(Item) = .empty;
    try walk(struct {
        out: *std.ArrayList(Item),
        arena: std.mem.Allocator,
        fn each(c: @This(), it: *anyopaque, path: []u16, favorite: bool) !void {
            const label = displayName(c.arena, it, SIGDN_NORMALDISPLAY) orelse path;
            try c.out.append(c.arena, .{ .path = path, .label = label, .favorite = favorite });
        }
    }{ .out = &out, .arena = arena }, arena);
    return out.items;
}

/// 从快速访问取消固定 `paths` 里的文件夹，返回取消了几个。
/// “unpinfromhome”只挂在快速访问文件夹里那一项的右键菜单上（文件夹本身的菜单里没有，按名字调用会得到
/// ERROR_NO_ASSOCIATION），所以先在快速访问里找到路径相同的项，再用那一项的菜单（BHID_SFUIObject → IContextMenu）。
/// 这和 PowerShell 脚本里 `Namespace("shell:::{679f…}").Items() | … InvokeVerb("unpinfromhome")` 是同一个做法。
pub fn unpin(gpa: std.mem.Allocator, hwnd: win32.HWND, paths: []const []const u16) !usize {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // 先收集要取消的项（边枚举边改列表不安全），再逐个调用
    var hits: std.ArrayList(*anyopaque) = .empty;
    defer for (hits.items) |it| com.release(it);
    try walk(struct {
        hits: *std.ArrayList(*anyopaque),
        arena: std.mem.Allocator,
        paths: []const []const u16,
        fn each(c: @This(), it: *anyopaque, path: []u16, favorite: bool) !void {
            _ = favorite;
            for (c.paths) |want| {
                if (!eqlPath(path, want)) continue;
                _ = com.addRef(it);
                c.hits.append(c.arena, it) catch {
                    com.release(it);
                    return error.OutOfMemory;
                };
                return;
            }
        }
    }{ .hits = &hits, .arena = arena, .paths = paths }, arena);
    var n: usize = 0;
    var last_err: ?anyerror = null;
    for (hits.items) |it| {
        var cm_raw: ?*anyopaque = null;
        // IShellItem::BindToHandler（槽 3）
        com.check(com.call(fn (*anyopaque, ?*anyopaque, *const com.GUID, *const com.GUID, *?*anyopaque) callconv(.winapi) com.HRESULT, it, 3, .{ null, &BHID_SFUIObject, &shell.IID_IContextMenu, &cm_raw })) catch |e| {
            last_err = e;
            continue;
        };
        const cm: *shell.IContextMenu = @ptrCast(cm_raw.?);
        defer cm.release();
        shell.invokeVerb(cm, hwnd, "unpinfromhome", 0) catch |e| {
            // 收藏的文件上按名字调 unpinfromhome 会得到 ERROR_NO_ASSOCIATION（CI 实测）：退而在那一项自己的菜单里找
            // 名字像“从主文件夹取消 / 移除”的动词（添加用的是 pintohomefile）
            shell.invokeVerbWhere(cm, hwnd, &looksLikeUnpin, 0) catch {
                last_err = e;
                continue;
            };
        };
        n += 1;
    }
    if (n == 0) return last_err orelse error.NotPinned;
    return n;
}

fn looksLikeUnpin(v: []const u16) bool {
    var buf: [64]u8 = undefined;
    if (v.len > buf.len) return false;
    for (v, 0..) |c, i| buf[i] = if (c < 0x80) std.ascii.toLower(@intCast(c)) else '?';
    const s = buf[0..v.len];
    return std.mem.indexOf(u8, s, "home") != null and
        (std.mem.indexOf(u8, s, "unpin") != null or std.mem.indexOf(u8, s, "remove") != null);
}

test looksLikeUnpin {
    try std.testing.expect(looksLikeUnpin(L("unpinfromhome")));
    try std.testing.expect(looksLikeUnpin(L("RemoveFromHomeFile")));
    try std.testing.expect(!looksLikeUnpin(L("pintohomefile")));
    try std.testing.expect(!looksLikeUnpin(L("delete")));
}

fn eqlPath(a: []const u16, b: []const u16) bool {
    const ta = std.mem.trimEnd(u16, a, &.{'\\'});
    const tb = std.mem.trimEnd(u16, b, &.{'\\'});
    if (ta.len != tb.len) return false;
    for (ta, tb) |x, y| {
        const lx = if (x >= 'A' and x <= 'Z') x + 32 else x;
        const ly = if (y >= 'A' and y <= 'Z') y + 32 else y;
        if (lx != ly) return false;
    }
    return true;
}

/// 枚举快速访问里的真实文件夹和收藏的文件，对每一项调 `ctx.each(item, 文件系统路径, 是不是收藏)`。
fn walk(ctx: anytype, arena: std.mem.Allocator) !void {
    const qa = try shell.IShellItem.fromPath(folder);
    defer qa.release();
    var en_raw: ?*anyopaque = null;
    // IShellItem::BindToHandler（槽 3）
    try com.check(com.call(fn (*shell.IShellItem, ?*anyopaque, *const com.GUID, *const com.GUID, *?*anyopaque) callconv(.winapi) com.HRESULT, qa, 3, .{ null, &BHID_EnumItems, &IID_IEnumShellItems, &en_raw }));
    const en = en_raw.?;
    defer com.release(en);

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
        if (attrs & SFGAO_FILESYSTEM == 0) continue;
        const favorite = attrs & SFGAO_FOLDER == 0;
        if (favorite and !isPinned(it)) continue;
        const path = displayName(arena, it, SIGDN_FILESYSPATH) orelse continue;
        try ctx.each(it, path, favorite);
    }
}

/// System.Home.IsPinned（IShellItem2::GetBool，槽 20）。属性不存在（旧系统）就当不是。
fn isPinned(it: *anyopaque) bool {
    var raw: ?*anyopaque = null;
    if (!com.queryInterface(it, &IID_IShellItem2, &raw)) return false;
    const it2 = raw orelse return false;
    defer com.release(it2);
    var v: i32 = 0; // BOOL
    if (com.call(fn (*anyopaque, *const PROPERTYKEY, *i32) callconv(.winapi) com.HRESULT, it2, 20, .{ &PKEY_Home_IsPinned, &v }) < 0) return false;
    return v != 0;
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
