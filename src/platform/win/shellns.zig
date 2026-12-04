//! 浏览 Shell 命名空间里不是文件系统的文件夹：手机、相机这类便携设备（MTP / WPD）。
//!
//! 设备没有盘符，只能走 Shell：资源管理器也是用 WPD 的 Shell 命名空间扩展列出“此电脑”下面的手机、
//! 进它的“内部存储”、复制进复制出。这里做同样的事：
//!   * 列设备：枚举“此电脑”（::{20D04FE0-…}）的子项，解析名里带 `\\?\`（设备接口路径）的就是便携设备；
//!   * 进文件夹：IShellFolder::EnumObjects 列子项，名字用 SHGDN_INFOLDER | SHGDN_FOREDITING（带扩展名的
//!     原名），大小和修改时间用 IShellFolder2::GetDetailsEx(PKEY_Size / PKEY_DateModified)；
//!   * 打开文件、复制、粘贴、删除、属性、拖放都交给 Shell（用这些条目的 PIDL），见 ui/devview.zig；
//!   * 重命名、新建文件夹用 IFileOperation。
//!
//! 这些调用可能要等设备（几百毫秒到几秒），都在后台线程里做（STA，CoInitializeEx）。
//!
//! vtable 槽位（mingw-w64 shobjidl.h）：
//!   IShellFolder：BindToObject 5、CreateViewObject 8、GetAttributesOf 9、GetDisplayNameOf 11
//!   IShellFolder2：GetDetailsEx 17
//!   IFileOperation：RenameItem 12、NewItem 20、PerformOperations 21

const std = @import("std");
const win32 = @import("win32.zig");
const com = @import("com.zig");
const shell = @import("shell.zig");
const lazydll = @import("lazydll.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;
const GUID = com.GUID;
const HRESULT = com.HRESULT;
pub const ITEMIDLIST = shell.ITEMIDLIST;
const IShellFolder = shell.IShellFolder;

fn guid(comptime s: []const u8) GUID {
    return GUID.parse("{" ++ s ++ "}");
}

const IID_IShellFolder2 = guid("93f2f68c-1d1b-11d3-a30e-00c04f79abd1");

pub const SFGAO_CANRENAME = 0x10;
pub const SFGAO_HIDDEN = 0x80000;
pub const SFGAO_STREAM = 0x400000;
pub const SFGAO_FOLDER = 0x20000000;
pub const SFGAO_FILESYSTEM = 0x40000000;
const SHGDN_FOREDITING = 0x1000;
pub const SIGDN_DESKTOPABSOLUTEPARSING: u32 = 0x80028000;

/// 此电脑
pub const computer = L("::{20D04FE0-3AEA-1069-A2D8-08002B30309D}");

extern "shell32" fn ILCombine(?*const ITEMIDLIST, ?*const ITEMIDLIST) callconv(.winapi) ?*ITEMIDLIST;
extern "shell32" fn ILClone(*const ITEMIDLIST) callconv(.winapi) ?*ITEMIDLIST;
extern "shell32" fn SHGetNameFromIDList(*const ITEMIDLIST, u32, *?[*:0]u16) callconv(.winapi) HRESULT;
extern "shell32" fn SHCreateItemFromIDList(*const ITEMIDLIST, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT;
extern "shell32" fn ShellExecuteExW(*SHELLEXECUTEINFOW) callconv(.winapi) win32.BOOL;
extern "shell32" fn SHChangeNotifyRegister(win32.HWND, i32, i32, u32, i32, *const ChangeEntry) callconv(.winapi) u32;
extern "shell32" fn SHChangeNotifyDeregister(u32) callconv(.winapi) win32.BOOL;
extern "shell32" fn SHChangeNotification_Lock(?*anyopaque, u32, ?*?*anyopaque, ?*i32) callconv(.winapi) ?*anyopaque;
extern "shell32" fn SHChangeNotification_Unlock(?*anyopaque) callconv(.winapi) win32.BOOL;

const VariantClear = lazydll.Proc("oleaut32.dll", "VariantClear", *const fn (*VARIANT) callconv(.winapi) HRESULT);

/// oaidl.h 的 VARIANT（64 位下 24 字节）：vt、3 个保留字，然后是 16 字节的联合。
const VARIANT = extern struct {
    vt: u16 = 0,
    r: [3]u16 = .{ 0, 0, 0 },
    v: extern union { ull: u64, date: f64, ul: u32, raw: [2]usize } = .{ .raw = .{ 0, 0 } },
};
const VT_DATE = 7;
const VT_I4 = 3;
const VT_UI4 = 19;
const VT_I8 = 20;
const VT_UI8 = 21;

/// SHCOLUMNID（= PROPERTYKEY）
const ColumnId = extern struct { fmtid: GUID, pid: u32 };
const fmtid_storage = guid("b725f130-47ef-101a-a5f1-02608c9eebac");
const PKEY_Size: ColumnId = .{ .fmtid = fmtid_storage, .pid = 12 };
const PKEY_DateModified: ColumnId = .{ .fmtid = fmtid_storage, .pid = 14 };

pub const SHELLEXECUTEINFOW = extern struct {
    cbSize: u32 = @sizeOf(SHELLEXECUTEINFOW),
    fMask: u32 = 0,
    hwnd: ?win32.HWND = null,
    lpVerb: ?[*:0]const u16 = null,
    lpFile: ?[*:0]const u16 = null,
    lpParameters: ?[*:0]const u16 = null,
    lpDirectory: ?[*:0]const u16 = null,
    nShow: i32 = 0,
    hInstApp: ?*anyopaque = null,
    lpIDList: ?*const anyopaque = null,
    lpClass: ?[*:0]const u16 = null,
    hkeyClass: ?*anyopaque = null,
    dwHotKey: u32 = 0,
    hIcon: ?*anyopaque = null,
    hProcess: ?*anyopaque = null,
};
const SEE_MASK_INVOKEIDLIST = 0xC;

const ChangeEntry = extern struct { pidl: ?*const ITEMIDLIST, recursive: win32.BOOL };
const SHCNRF_InterruptLevel = 0x1;
const SHCNRF_ShellLevel = 0x2;
const SHCNRF_NewDelivery = 0x8000;
const SHCNE_ALLEVENTS = 0x7fffffff;

comptime {
    if (@sizeOf(usize) == 8) {
        std.debug.assert(@sizeOf(VARIANT) == 24);
        std.debug.assert(@sizeOf(SHELLEXECUTEINFOW) == 112);
        std.debug.assert(@offsetOf(SHELLEXECUTEINFOW, "lpIDList") == 64);
        std.debug.assert(@sizeOf(ColumnId) == 20);
    }
}

pub fn free(p: ?*ITEMIDLIST) void {
    win32.CoTaskMemFree(p);
}

pub fn clone(p: *const ITEMIDLIST) ?*ITEMIDLIST {
    return ILClone(p);
}

/// 解析名（`::{…}\\?\usb#…`、`C:\…`）→ 绝对 PIDL。
pub fn parse(name: [*:0]const u16) ?*ITEMIDLIST {
    var pidl: ?*ITEMIDLIST = null;
    if (shell.SHParseDisplayName(name, null, &pidl, 0, null) < 0) return null;
    return pidl;
}

fn bind(pidl: *const ITEMIDLIST) ?*IShellFolder {
    var out: ?*anyopaque = null;
    if (shell.SHBindToObject(null, pidl, null, &shell.IID_IShellFolder, &out) < 0) return null;
    return @ptrCast(out orelse return null);
}

/// 一个子项。`name`、`pidl` 归调用方（freeChildren）。
pub const Child = struct {
    name: []u16,
    /// 绝对 PIDL
    pidl: *ITEMIDLIST,
    folder: bool,
    hidden: bool = false,
    size: u64 = 0,
    /// FILETIME（UTC，100 ns）；取不到为 0
    mtime: i64 = 0,
    /// 只在列设备时填：设备的解析名（图标用）
    parsing: []u16 = &.{},
};

pub fn freeChildren(gpa: std.mem.Allocator, list: *std.ArrayList(Child)) void {
    for (list.items) |c| {
        gpa.free(c.name);
        gpa.free(c.parsing);
        free(c.pidl);
    }
    list.deinit(gpa);
}

fn displayName(gpa: std.mem.Allocator, folder: *IShellFolder, child: *const ITEMIDLIST, flags: u32) ?[]u16 {
    var sr: shell.STRRET = undefined;
    folder.getDisplayNameOf(child, flags, &sr) catch return null;
    var s: ?[*:0]u16 = null;
    if (shell.StrRetToStrW(&sr, child, &s) < 0) return null;
    defer win32.CoTaskMemFree(s);
    const z = std.mem.span(s orelse return null);
    return gpa.dupe(u16, z) catch null;
}

/// 条目在文件夹里显示的名字：先要带扩展名的原名（SHGDN_FOREDITING），给不出来再用显示名。
fn itemName(gpa: std.mem.Allocator, folder: *IShellFolder, child: *const ITEMIDLIST) ?[]u16 {
    const n = displayName(gpa, folder, child, shell.SHGDN_INFOLDER | SHGDN_FOREDITING) orelse
        displayName(gpa, folder, child, shell.SHGDN_INFOLDER) orelse return null;
    if (n.len == 0) {
        gpa.free(n);
        return null;
    }
    // 名字里不该有 `\`（路径分隔符）；真有就换成全角的，免得把路径拆错
    for (n) |*c| if (c.* == '\\') {
        c.* = 0xFF3C;
    };
    return n;
}

fn attributes(folder: *IShellFolder, child: *const ITEMIDLIST) u32 {
    var a: u32 = SFGAO_FOLDER | SFGAO_STREAM | SFGAO_HIDDEN | SFGAO_FILESYSTEM;
    var arr = [1]*const ITEMIDLIST{child};
    if (com.call(fn (*IShellFolder, u32, [*]*const ITEMIDLIST, *u32) callconv(.winapi) HRESULT, folder, 9, .{ 1, &arr, &a }) < 0) return 0;
    return a;
}

fn detail(folder2: *anyopaque, child: *const ITEMIDLIST, key: *const ColumnId) ?VARIANT {
    var v: VARIANT = .{};
    if (com.call(fn (*anyopaque, *const ITEMIDLIST, *const ColumnId, *VARIANT) callconv(.winapi) HRESULT, folder2, 17, .{ child, key, &v }) < 0) return null;
    switch (v.vt) {
        VT_DATE, VT_I4, VT_UI4, VT_I8, VT_UI8 => return v,
        else => {
            if (VariantClear.get()) |f| _ = f(&v);
            return null;
        },
    }
}

/// OLE 自动化日期（1899-12-30 起的天数）→ FILETIME。1601-01-01 到 1899-12-30 是 109205 天。
pub fn dateToFileTime(d: f64) i64 {
    const t = (d + 109205.0) * 864000000000.0;
    if (!(t > 0) or t > 9.0e18) return 0;
    return @intFromFloat(t);
}

/// 列出文件夹 `folder_abs` 的子项（文件夹和文件，含隐藏的）。`details`：要不要大小和修改时间。
pub fn children(gpa: std.mem.Allocator, folder_abs: *const ITEMIDLIST, details: bool, out: *std.ArrayList(Child)) !void {
    const folder = bind(folder_abs) orelse return error.ComCallFailed;
    defer folder.release();
    var folder2: ?*anyopaque = null;
    if (details) _ = com.queryInterface(folder, &IID_IShellFolder2, &folder2);
    defer if (folder2) |f| com.release(@as(*IShellFolder, @ptrCast(f)));
    com.last_hr = 0;
    const en = folder.enumObjects(shell.SHCONTF_FOLDERS | shell.SHCONTF_NONFOLDERS | shell.SHCONTF_INCLUDEHIDDEN) catch |e| {
        // S_FALSE 没给枚举器：空文件夹
        if (com.last_hr >= 0) return;
        return e;
    };
    defer en.release();
    var batch: [32]?*ITEMIDLIST = undefined;
    while (true) {
        const n = en.next(&batch);
        if (n == 0) break;
        for (batch[0..n]) |maybe| {
            const child = maybe orelse continue;
            defer win32.CoTaskMemFree(child);
            const name = itemName(gpa, folder, child) orelse continue;
            const abs = ILCombine(folder_abs, child) orelse {
                gpa.free(name);
                return error.OutOfMemory;
            };
            const a = attributes(folder, child);
            var c: Child = .{
                .name = name,
                .pidl = abs,
                // 压缩包这类“既是文件夹又是文件”的算文件
                .folder = a & SFGAO_FOLDER != 0 and a & SFGAO_STREAM == 0,
                .hidden = a & SFGAO_HIDDEN != 0,
            };
            if (folder2) |f2| {
                if (!c.folder) if (detail(f2, child, &PKEY_Size)) |v| {
                    c.size = switch (v.vt) {
                        VT_UI8, VT_I8 => v.v.ull,
                        VT_UI4, VT_I4 => v.v.ul,
                        else => 0,
                    };
                };
                if (detail(f2, child, &PKEY_DateModified)) |v| {
                    if (v.vt == VT_DATE) c.mtime = dateToFileTime(v.v.date);
                }
            }
            out.append(gpa, c) catch |e| {
                gpa.free(name);
                free(abs);
                return e;
            };
        }
    }
}

/// 绝对 PIDL 的解析名（拖放目标、背景菜单要用）。返回的字符串用 CoTaskMemFree 释放。
pub fn parsingName(pidl: *const ITEMIDLIST) ?[*:0]u16 {
    var s: ?[*:0]u16 = null;
    if (SHGetNameFromIDList(pidl, SIGDN_DESKTOPABSOLUTEPARSING, &s) < 0) return null;
    return s;
}

/// 测试用的“设备”：HKCU\Software\zfe 的 TestDevice（一个解析名，比如一个 .zip）。
/// 没有真手机的测试机上用它走一遍和手机完全一样的代码。
fn testDevice(buf: []u16) ?[:0]const u16 {
    var cb: u32 = @intCast((buf.len - 1) * 2);
    if (win32.RegGetValueW(win32.HKEY_CURRENT_USER, L("Software\\zfe"), L("TestDevice"), win32.RRF_RT_REG_SZ, null, buf.ptr, &cb) != 0) return null;
    var n: usize = cb / 2;
    while (n > 0 and buf[n - 1] == 0) n -= 1;
    if (n == 0) return null;
    buf[n] = 0;
    return buf[0..n :0];
}

fn contains(hay: []const u16, needle: []const u16) bool {
    return std.mem.indexOf(u16, hay, needle) != null;
}

/// 列出“此电脑”里的便携设备（手机、相机……）。
pub fn devices(gpa: std.mem.Allocator, out: *std.ArrayList(Child)) !void {
    const pc = parse(computer) orelse return error.ComCallFailed;
    defer free(pc);
    const folder = bind(pc) orelse return error.ComCallFailed;
    defer folder.release();
    if (folder.enumObjects(shell.SHCONTF_FOLDERS | shell.SHCONTF_NONFOLDERS)) |en| {
        defer en.release();
        var batch: [16]?*ITEMIDLIST = undefined;
        while (true) {
            const n = en.next(&batch);
            if (n == 0) break;
            for (batch[0..n]) |maybe| {
                const child = maybe orelse continue;
                defer win32.CoTaskMemFree(child);
                if (attributes(folder, child) & SFGAO_FILESYSTEM != 0) continue;
                const parsing = displayName(gpa, folder, child, shell.SHGDN_FORPARSING) orelse continue;
                // WPD 设备的解析名是“此电脑\\?\usb#vid_…”这种设备接口路径
                if (!contains(parsing, L("\\\\?\\"))) {
                    gpa.free(parsing);
                    continue;
                }
                const name = itemName(gpa, folder, child) orelse {
                    gpa.free(parsing);
                    continue;
                };
                const abs = ILCombine(pc, child) orelse {
                    gpa.free(name);
                    gpa.free(parsing);
                    return error.OutOfMemory;
                };
                out.append(gpa, .{ .name = name, .pidl = abs, .folder = true, .parsing = parsing }) catch |e| {
                    gpa.free(name);
                    gpa.free(parsing);
                    free(abs);
                    return e;
                };
            }
        }
    } else |_| {}
    var tb: [1024]u16 = undefined;
    if (testDevice(&tb)) |t| {
        if (parse(t.ptr)) |pidl| {
            var s: ?[*:0]u16 = null;
            const SIGDN_PARENTRELATIVEEDITING: u32 = 0x80031001;
            if (SHGetNameFromIDList(pidl, SIGDN_PARENTRELATIVEEDITING, &s) >= 0) {
                defer win32.CoTaskMemFree(s);
                const name = gpa.dupe(u16, std.mem.span(s.?)) catch null;
                const parsing = gpa.dupe(u16, t) catch null;
                if (name != null and parsing != null) {
                    out.append(gpa, .{ .name = name.?, .pidl = pidl, .folder = true, .parsing = parsing.? }) catch {
                        gpa.free(name.?);
                        gpa.free(parsing.?);
                        free(pidl);
                    };
                } else {
                    if (name) |x| gpa.free(x);
                    if (parsing) |x| gpa.free(x);
                    free(pidl);
                }
            } else free(pidl);
        }
    }
}

fn eqlFold(a: []const u16, b: []const u16) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        const lx = if (x >= 'A' and x <= 'Z') x + 32 else x;
        const ly = if (y >= 'A' and y <= 'Z') y + 32 else y;
        if (lx != ly) return false;
    }
    return true;
}

/// 从 `start`（绝对 PIDL，所有权交进来）按名字一层层往下走。返回最后一层的绝对 PIDL。
pub fn walk(gpa: std.mem.Allocator, start: *ITEMIDLIST, segments: []const u16) !*ITEMIDLIST {
    var cur = start;
    errdefer free(cur);
    var it = std.mem.tokenizeScalar(u16, segments, '\\');
    while (it.next()) |seg| {
        var kids: std.ArrayList(Child) = .empty;
        defer freeChildren(gpa, &kids);
        try children(gpa, cur, false, &kids);
        var found: ?*ITEMIDLIST = null;
        for (kids.items) |*k| if (eqlFold(k.name, seg)) {
            found = k.pidl;
            k.pidl = clone(k.pidl) orelse return error.OutOfMemory; // 留一份给 freeChildren 释放
            break;
        };
        free(cur);
        cur = found orelse return error.FileNotFound;
    }
    return cur;
}

/// 用关联程序打开（Shell 先把设备上的文件取到临时文件夹）。
pub fn open(hwnd: win32.HWND, pidl: *const ITEMIDLIST) bool {
    var info: SHELLEXECUTEINFOW = .{ .fMask = SEE_MASK_INVOKEIDLIST, .hwnd = hwnd, .lpIDList = pidl, .nShow = win32.SW_SHOWNORMAL };
    return ShellExecuteExW(&info).toBool();
}

fn item(pidl: *const ITEMIDLIST) com.Error!*shell.IShellItem {
    var out: ?*anyopaque = null;
    try com.check(SHCreateItemFromIDList(pidl, &shell.IID_IShellItem, &out));
    return @ptrCast(out orelse return error.ComCallFailed);
}

/// 重命名（IFileOperation，出错时系统弹框）。
pub fn rename(hwnd: win32.HWND, pidl: *const ITEMIDLIST, new_name: [*:0]const u16) com.Error!void {
    const it = try item(pidl);
    defer it.release();
    const op = try shell.IFileOperation.create();
    defer op.release();
    try op.setOwnerWindow(hwnd);
    try op.setOperationFlags(shell.FOF_NOCONFIRMMKDIR);
    try op.renameItem(it, new_name);
    try op.performOperations();
    if (op.anyOperationsAborted()) return error.ComCallFailed;
}

/// 在 `folder` 里新建文件夹 `name`。
pub fn newFolder(hwnd: win32.HWND, folder: *const ITEMIDLIST, name: [*:0]const u16) com.Error!void {
    const dest = try item(folder);
    defer dest.release();
    const op = try shell.IFileOperation.create();
    defer op.release();
    try op.setOwnerWindow(hwnd);
    try op.setOperationFlags(shell.FOF_NOCONFIRMMKDIR);
    const FILE_ATTRIBUTE_DIRECTORY = 0x10;
    try com.check(com.call(fn (*shell.IFileOperation, *shell.IShellItem, u32, [*:0]const u16, ?[*:0]const u16, ?*anyopaque) callconv(.winapi) HRESULT, op, 20, .{ dest, FILE_ATTRIBUTE_DIRECTORY, name, null, null }));
    try op.performOperations();
    if (op.anyOperationsAborted()) return error.ComCallFailed;
}

/// 文件夹空白处的菜单（粘贴、新建、属性……）：IShellFolder::CreateViewObject(IID_IContextMenu)。
pub fn backgroundMenu(folder: *const ITEMIDLIST, hwnd: win32.HWND) com.Error!*shell.IContextMenu {
    const f = bind(folder) orelse return error.ComCallFailed;
    defer f.release();
    var out: ?*anyopaque = null;
    try com.check(com.call(fn (*IShellFolder, ?win32.HWND, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT, f, 8, .{ hwnd, &shell.IID_IContextMenu, &out }));
    return @ptrCast(out orelse return error.ComCallFailed);
}

/// 监视这个文件夹（Shell 的变更通知；设备上的增删改由 WPD 的命名空间扩展发出）。返回注册号，0 = 失败。
pub fn watch(hwnd: win32.HWND, folder: *const ITEMIDLIST, msg: u32) u32 {
    const e: ChangeEntry = .{ .pidl = folder, .recursive = .FALSE };
    return SHChangeNotifyRegister(hwnd, SHCNRF_InterruptLevel | SHCNRF_ShellLevel | SHCNRF_NewDelivery, SHCNE_ALLEVENTS, msg, 1, &e);
}

pub fn unwatch(id: u32) void {
    if (id != 0) _ = SHChangeNotifyDeregister(id);
}

/// 收到变更通知时调（SHCNRF_NewDelivery：wParam 是共享内存句柄，lParam 是进程号，用完要解锁）。
pub fn ackChange(wp: win32.WPARAM, lp: win32.LPARAM) void {
    var pidls: ?*anyopaque = null;
    var ev: i32 = 0;
    const lock = SHChangeNotification_Lock(@ptrFromInt(wp), @truncate(@as(usize, @bitCast(lp))), &pidls, &ev);
    if (lock) |l| _ = SHChangeNotification_Unlock(l);
}

test dateToFileTime {
    // 2000-01-01 00:00 = OLE 日期 36526；FILETIME 125911584000000000
    try std.testing.expectEqual(@as(i64, 125911584000000000), dateToFileTime(36526.0));
    try std.testing.expectEqual(@as(i64, 0), dateToFileTime(-200000.0));
}
