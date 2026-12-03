//! Shell（shell32 / IFileOperation / IShellFolder）绑定。
//!
//! 用途分两类：
//!   1. 自己实现不了或不该自己实现的部分：回收站、系统右键菜单（第三方扩展）、属性对话框、撤销记录。
//!   2. 基准对比：src/bench.zig 拿它们和我们自己的 NT 实现比速度，没有提升的地方才用系统的。
//!
//! vtable 槽位全部按 Zig 自带 mingw-w64 头文件（shobjidl.h）里 C 版 Vtbl 的成员顺序数出来（含 IUnknown 的 3 个）。

const std = @import("std");
const com = @import("com.zig");
const win32 = @import("win32.zig");

const GUID = com.GUID;
const HRESULT = com.HRESULT;
const HWND = win32.HWND;

fn guid(comptime s: []const u8) GUID {
    return GUID.parse("{" ++ s ++ "}");
}

pub const IID_IShellItem = guid("43826d1e-e718-42ee-bc55-a1e261c37bfe");
pub const IID_IShellFolder = guid("000214e6-0000-0000-c000-000000000046");
pub const IID_IFileOperation = guid("947aab5f-0a5c-4c13-b4d6-4bf7836fc9f8");
pub const CLSID_FileOperation = guid("3ad05575-8857-4850-9277-11b85bdb8e09");

// shellapi.h：FOF_* / FOFX_*
pub const FOF_SILENT = 0x4;
pub const FOF_NOCONFIRMATION = 0x10;
pub const FOF_ALLOWUNDO = 0x40;
pub const FOF_NOCONFIRMMKDIR = 0x200;
pub const FOF_NOERRORUI = 0x400;
pub const FOF_NO_UI = FOF_SILENT | FOF_NOCONFIRMATION | FOF_NOERRORUI | FOF_NOCONFIRMMKDIR;
pub const FOFX_ADDUNDORECORD = 0x20000000;
pub const FOFX_RECYCLEONDELETE = 0x00080000;
pub const FO_MOVE = 0x1;
pub const FO_COPY = 0x2;
pub const FO_DELETE = 0x3;
pub const FO_RENAME = 0x4;

/// shellapi.h 只在 32 位下 pshpack1，64 位是自然对齐，extern struct 正好一致。
pub const SHFILEOPSTRUCTW = extern struct {
    hwnd: ?HWND = null,
    wFunc: u32,
    pFrom: [*]const u16, // 双 0 结尾的路径列表
    pTo: ?[*]const u16 = null,
    fFlags: u16,
    fAnyOperationsAborted: win32.BOOL = .FALSE,
    hNameMappings: ?*anyopaque = null,
    lpszProgressTitle: ?[*:0]const u16 = null,
};
pub extern "shell32" fn SHFileOperationW(*SHFILEOPSTRUCTW) callconv(.winapi) i32;

pub const ITEMIDLIST = opaque {};
pub extern "shell32" fn SHCreateItemFromParsingName([*:0]const u16, ?*anyopaque, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT;
pub extern "shell32" fn SHParseDisplayName([*:0]const u16, ?*anyopaque, *?*ITEMIDLIST, u32, ?*u32) callconv(.winapi) HRESULT;
pub extern "shell32" fn SHBindToObject(?*IShellFolder, *const ITEMIDLIST, ?*anyopaque, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT;

// ---- IShellItem：只需要创建和释放（交给 IFileOperation 用）
pub const IShellItem = opaque {
    pub fn fromPath(path: [*:0]const u16) com.Error!*IShellItem {
        var out: ?*anyopaque = null;
        try com.check(SHCreateItemFromParsingName(path, null, &IID_IShellItem, &out));
        return @ptrCast(out.?);
    }
    pub fn release(self: *IShellItem) void {
        com.release(self);
    }
};

// ---- IFileOperation（Vista+，shobjidl.h IFileOperationVtbl）
pub const IFileOperation = opaque {
    pub fn create() com.Error!*IFileOperation {
        var out: ?*anyopaque = null;
        try com.check(win32.CoCreateInstance(&CLSID_FileOperation, null, win32.CLSCTX_INPROC_SERVER, &IID_IFileOperation, &out));
        return @ptrCast(out.?);
    }
    pub fn release(self: *IFileOperation) void {
        com.release(self);
    }
    pub fn setOperationFlags(self: *IFileOperation, flags: u32) com.Error!void {
        try com.check(com.call(fn (*IFileOperation, u32) callconv(.winapi) HRESULT, self, 5, .{flags}));
    }
    pub fn setOwnerWindow(self: *IFileOperation, hwnd: HWND) com.Error!void {
        try com.check(com.call(fn (*IFileOperation, HWND) callconv(.winapi) HRESULT, self, 9, .{hwnd}));
    }
    pub fn renameItem(self: *IFileOperation, item: *IShellItem, new_name: [*:0]const u16) com.Error!void {
        try com.check(com.call(fn (*IFileOperation, *IShellItem, [*:0]const u16, ?*anyopaque) callconv(.winapi) HRESULT, self, 12, .{ item, new_name, null }));
    }
    pub fn moveItem(self: *IFileOperation, item: *IShellItem, dest: *IShellItem) com.Error!void {
        try com.check(com.call(fn (*IFileOperation, *IShellItem, *IShellItem, ?[*:0]const u16, ?*anyopaque) callconv(.winapi) HRESULT, self, 14, .{ item, dest, null, null }));
    }
    pub fn copyItem(self: *IFileOperation, item: *IShellItem, dest: *IShellItem) com.Error!void {
        try com.check(com.call(fn (*IFileOperation, *IShellItem, *IShellItem, ?[*:0]const u16, ?*anyopaque) callconv(.winapi) HRESULT, self, 16, .{ item, dest, null, null }));
    }
    pub fn copyItemAs(self: *IFileOperation, item: *IShellItem, dest: *IShellItem, new_name: [*:0]const u16) com.Error!void {
        try com.check(com.call(fn (*IFileOperation, *IShellItem, *IShellItem, ?[*:0]const u16, ?*anyopaque) callconv(.winapi) HRESULT, self, 16, .{ item, dest, new_name, null }));
    }
    pub fn deleteItem(self: *IFileOperation, item: *IShellItem) com.Error!void {
        try com.check(com.call(fn (*IFileOperation, *IShellItem, ?*anyopaque) callconv(.winapi) HRESULT, self, 18, .{ item, null }));
    }
    pub fn performOperations(self: *IFileOperation) com.Error!void {
        try com.check(com.call(fn (*IFileOperation) callconv(.winapi) HRESULT, self, 21, .{}));
    }
    pub fn anyOperationsAborted(self: *IFileOperation) bool {
        var b: win32.BOOL = .FALSE;
        _ = com.call(fn (*IFileOperation, *win32.BOOL) callconv(.winapi) HRESULT, self, 22, .{&b});
        return b.toBool();
    }
};

// ---- IShellFolder / IEnumIDList：资源管理器自己枚举文件夹用的接口（基准对比用）
pub const SHCONTF_FOLDERS = 0x20;
pub const SHCONTF_NONFOLDERS = 0x40;
pub const SHCONTF_INCLUDEHIDDEN = 0x80;
pub const SHCONTF_NAVIGATION_ENUM = 0x1000; // shobjidl.h：导航窗格要显示的项
pub const SHGDN_NORMAL = 0x0;
pub extern "shell32" fn SHGetDesktopFolder(*?*IShellFolder) callconv(.winapi) HRESULT;
pub const SHGDN_INFOLDER = 0x1;
pub const SHGDN_FORPARSING = 0x8000;

/// shtypes.h：pshpack8，64 位下 uType 后有 4 字节填充。
pub const STRRET = extern struct {
    uType: u32,
    u: extern union { pOleStr: ?[*:0]u16, uOffset: u32, cStr: [260]u8 },
};
pub extern "shlwapi" fn StrRetToStrW(*STRRET, ?*const ITEMIDLIST, *?[*:0]u16) callconv(.winapi) HRESULT;

pub const IEnumIDList = opaque {
    /// 返回本次取到的个数；0 表示结束。
    pub fn next(self: *IEnumIDList, out: []?*ITEMIDLIST) u32 {
        var fetched: u32 = 0;
        const hr = com.call(fn (*IEnumIDList, u32, [*]?*ITEMIDLIST, *u32) callconv(.winapi) HRESULT, self, 3, .{ @as(u32, @intCast(out.len)), out.ptr, &fetched });
        return if (hr < 0) 0 else fetched;
    }
    pub fn release(self: *IEnumIDList) void {
        com.release(self);
    }
};

pub const IShellFolder = opaque {
    /// 按文件系统路径绑定到 IShellFolder（SHParseDisplayName + SHBindToObject，资源管理器打开文件夹时也是这一套）。
    pub fn fromPath(path: [*:0]const u16) com.Error!*IShellFolder {
        var pidl: ?*ITEMIDLIST = null;
        try com.check(SHParseDisplayName(path, null, &pidl, 0, null));
        defer win32.CoTaskMemFree(pidl);
        var out: ?*anyopaque = null;
        try com.check(SHBindToObject(null, pidl.?, null, &IID_IShellFolder, &out));
        return @ptrCast(out.?);
    }
    pub fn release(self: *IShellFolder) void {
        com.release(self);
    }
    pub fn enumObjects(self: *IShellFolder, flags: u32) com.Error!*IEnumIDList {
        var out: ?*IEnumIDList = null;
        const hr = com.call(fn (*IShellFolder, ?HWND, u32, *?*IEnumIDList) callconv(.winapi) HRESULT, self, 4, .{ null, flags, &out });
        try com.check(hr);
        return out orelse error.ComCallFailed; // S_FALSE：空文件夹也可能不给枚举器
    }
    pub fn getDisplayNameOf(self: *IShellFolder, pidl: *const ITEMIDLIST, flags: u32, out: *STRRET) com.Error!void {
        try com.check(com.call(fn (*IShellFolder, *const ITEMIDLIST, u32, *STRRET) callconv(.winapi) HRESULT, self, 11, .{ pidl, flags, out }));
    }
};

comptime {
    if (@sizeOf(usize) == 8) {
        std.debug.assert(@sizeOf(STRRET) == 272);
        std.debug.assert(@offsetOf(SHFILEOPSTRUCTW, "fFlags") == 32);
        std.debug.assert(@sizeOf(SHFILEOPSTRUCTW) == 56);
    }
}

// ============================================================================ 系统右键菜单
//
// 为什么复用系统的：右键菜单里有第三方扩展（7-Zip、Git、杀毒软件……）、“打开方式”、“发送到”、
// 共享、属性等，这些只能通过 IContextMenu 拿到，自己画菜单就等于把它们全丢掉。
// 我们只把“重命名”拦下来自己做（原地编辑框），其余命令都交给 Shell 执行。
// 剪贴板复制 / 剪切 / 粘贴、删除到回收站、属性对话框也走同一套动词，和资源管理器完全互通。

pub const IID_IContextMenu = guid("000214e4-0000-0000-c000-000000000046");
pub const IID_IContextMenu2 = guid("000214f4-0000-0000-c000-000000000046");
pub const IID_IContextMenu3 = guid("bcfce0a0-ec17-11d0-8d10-00a0c90f2719");

pub const CMF_NORMAL = 0x0;
pub const CMF_EXPLORE = 0x4;
pub const CMF_CANRENAME = 0x10;
pub const CMF_EXTENDEDVERBS = 0x100; // 按住 Shift 右键时的扩展命令
pub const GCS_VERBW = 0x4;
pub const CMIC_MASK_UNICODE = 0x4000; // = SEE_MASK_UNICODE（shellapi.h）
pub const CMIC_MASK_SHIFT_DOWN = 0x10000000;
pub const CMIC_MASK_CONTROL_DOWN = 0x40000000;
pub const CMIC_MASK_PTINVOKE = 0x20000000;

/// shobjidl.h：pshpack8 下的 CMINVOKECOMMANDINFOEX，64 位自然对齐。
pub const CMINVOKECOMMANDINFOEX = extern struct {
    cbSize: u32 = @sizeOf(CMINVOKECOMMANDINFOEX),
    fMask: u32 = 0,
    hwnd: ?HWND = null,
    lpVerb: ?[*:0]const u8 = null,
    lpParameters: ?[*:0]const u8 = null,
    lpDirectory: ?[*:0]const u8 = null,
    nShow: i32 = win32.SW_SHOWNORMAL,
    dwHotKey: u32 = 0,
    hIcon: ?*anyopaque = null,
    lpTitle: ?[*:0]const u8 = null,
    lpVerbW: ?[*:0]const u16 = null,
    lpParametersW: ?[*:0]const u16 = null,
    lpDirectoryW: ?[*:0]const u16 = null,
    lpTitleW: ?[*:0]const u16 = null,
    ptInvoke: win32.POINT = .{ .x = 0, .y = 0 },
};

pub const IContextMenu = opaque {
    pub fn release(self: *IContextMenu) void {
        com.release(self);
    }
    fn queryInterface(self: *IContextMenu, iid: *const GUID) ?*anyopaque {
        var out: ?*anyopaque = null;
        const hr = com.call(fn (*IContextMenu, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT, self, 0, .{ iid, &out });
        return if (hr < 0) null else out;
    }
    /// 返回菜单项数量。命令号从 `first` 开始。
    pub fn queryContextMenu(self: *IContextMenu, menu: win32.HMENU, first: u32, last: u32, flags: u32) com.Error!void {
        try com.check(com.call(fn (*IContextMenu, win32.HMENU, u32, u32, u32, u32) callconv(.winapi) HRESULT, self, 3, .{ menu, 0, first, last, flags }));
    }
    /// 同上，但菜单项插在第 `index` 项的位置。
    pub fn queryContextMenuAt(self: *IContextMenu, menu: win32.HMENU, index: u32, first: u32, last: u32, flags: u32) com.Error!void {
        try com.check(com.call(fn (*IContextMenu, win32.HMENU, u32, u32, u32, u32) callconv(.winapi) HRESULT, self, 3, .{ menu, index, first, last, flags }));
    }
    pub fn invoke(self: *IContextMenu, info: *CMINVOKECOMMANDINFOEX) com.Error!void {
        try com.check(com.call(fn (*IContextMenu, *CMINVOKECOMMANDINFOEX) callconv(.winapi) HRESULT, self, 4, .{info}));
    }
    /// 取命令的“动词”（如 "rename"、"delete"），写进 `buf` 并返回切片。
    pub fn verb(self: *IContextMenu, offset: u32, buf: []u16) ?[]const u16 {
        buf[0] = 0;
        const hr = com.call(fn (*IContextMenu, usize, u32, ?*u32, [*]u16, u32) callconv(.winapi) HRESULT, self, 5, .{ offset, GCS_VERBW, null, buf.ptr, @as(u32, @intCast(buf.len)) });
        if (hr < 0) return null;
        return std.mem.sliceTo(buf, 0);
    }

    /// 菜单弹出期间，“发送到”“打开方式”等子菜单是由扩展自己画的，需要把这几条消息转给它。
    /// 优先 IContextMenu3（能处理 WM_MENUCHAR），其次 IContextMenu2。
    pub const Handler = struct {
        cm3: ?*anyopaque = null,
        cm2: ?*anyopaque = null,

        pub fn init(cm: *IContextMenu) Handler {
            if (cm.queryInterface(&IID_IContextMenu3)) |p| return .{ .cm3 = p };
            if (cm.queryInterface(&IID_IContextMenu2)) |p| return .{ .cm2 = p };
            return .{};
        }
        pub fn deinit(h: *Handler) void {
            if (h.cm3) |p| com.release(p);
            if (h.cm2) |p| com.release(p);
            h.* = .{};
        }
        /// 返回 null 表示不处理，交给默认窗口过程。
        pub fn handle(h: *const Handler, msg: u32, wp: win32.WPARAM, lp: win32.LPARAM) ?win32.LRESULT {
            if (h.cm3) |p| {
                var res: win32.LRESULT = 0;
                const hr = com.call(fn (*anyopaque, u32, win32.WPARAM, win32.LPARAM, *win32.LRESULT) callconv(.winapi) HRESULT, p, 7, .{ msg, wp, lp, &res });
                return if (hr >= 0) res else null;
            }
            if (h.cm2) |p| {
                const hr = com.call(fn (*anyopaque, u32, win32.WPARAM, win32.LPARAM) callconv(.winapi) HRESULT, p, 6, .{ msg, wp, lp });
                // WM_MENUCHAR 之外的这几条消息，处理后都返回 0
                return if (hr >= 0) 0 else null;
            }
            return null;
        }
    };
};

pub extern "shell32" fn SHBindToParent(*const ITEMIDLIST, *const GUID, *?*anyopaque, ?*?*const ITEMIDLIST) callconv(.winapi) HRESULT;

extern "shell32" fn ILClone(*const ITEMIDLIST) callconv(.winapi) ?*ITEMIDLIST;
extern "shell32" fn ILFree(*ITEMIDLIST) callconv(.winapi) void;
extern "shell32" fn ILRemoveLastID(*ITEMIDLIST) callconv(.winapi) win32.BOOL;
extern "shell32" fn ILIsEqual(*const ITEMIDLIST, *const ITEMIDLIST) callconv(.winapi) win32.BOOL;

fn cloneParent(absolute: *const ITEMIDLIST) !*ITEMIDLIST {
    const parent = ILClone(absolute) orelse return error.OutOfMemory;
    errdefer ILFree(parent);
    if (!ILRemoveLastID(parent).toBool()) return error.ComCallFailed;
    return parent;
}

fn sameShellFolder(desktop: *IShellFolder, a: *const ITEMIDLIST, b: *const ITEMIDLIST) !bool {
    if (ILIsEqual(a, b).toBool()) return true;
    // PIDL 可以带附加字段；由 Shell 比较规范身份而非直接比较这些字节。
    const canonical_only: win32.LPARAM = 0x10000000; // SHCIDS_CANONICALONLY
    const hr = com.call(fn (*IShellFolder, win32.LPARAM, *const ITEMIDLIST, *const ITEMIDLIST) callconv(.winapi) HRESULT, desktop, 7, .{ canonical_only, a, b });
    try com.check(hr);
    return @as(u16, @truncate(@as(u32, @bitCast(hr)))) == 0; // HRESULT 的低 16 位是比较结果
}

/// 一组同一文件夹下条目的绝对 PIDL（菜单用完之前必须一直活着）。
pub const ItemSet = struct {
    pidls: std.ArrayList(*ITEMIDLIST) = .empty,

    pub fn deinit(s: *ItemSet, gpa: std.mem.Allocator) void {
        for (s.pidls.items) |p| win32.CoTaskMemFree(p);
        s.pidls.deinit(gpa);
    }

    pub fn add(s: *ItemSet, gpa: std.mem.Allocator, full_path: [*:0]const u16) !void {
        var pidl: ?*ITEMIDLIST = null;
        try com.check(SHParseDisplayName(full_path, null, &pidl, 0, null));
        s.pidls.append(gpa, pidl.?) catch |e| {
            win32.CoTaskMemFree(pidl);
            return e;
        };
    }

    /// 为这些条目取右键菜单对象（IShellFolder::GetUIObjectOf，资源管理器自己也是这么拿的）。
    pub fn contextMenu(s: *const ItemSet, gpa: std.mem.Allocator, hwnd: HWND) !*IContextMenu {
        return @ptrCast(try s.uiObject(gpa, hwnd, &IID_IContextMenu));
    }

    /// 这些条目的某个 UI 对象：IContextMenu、IDataObject（拖动）、IDropTarget（往里放）……
    pub fn uiObject(s: *const ItemSet, gpa: std.mem.Allocator, hwnd: HWND, iid: *const GUID) !*anyopaque {
        if (s.pidls.items.len == 0) return error.ComCallFailed;
        var folder_ptr: ?*anyopaque = null;
        var last: ?*const ITEMIDLIST = null;
        try com.check(SHBindToParent(s.pidls.items[0], &IID_IShellFolder, &folder_ptr, &last));
        const folder: *IShellFolder = @ptrCast(folder_ptr.?);
        defer folder.release();
        const children = try gpa.alloc(*const ITEMIDLIST, s.pidls.items.len);
        defer gpa.free(children);
        children[0] = last orelse return error.ComCallFailed;
        if (children.len > 1) {
            var desktop_ptr: ?*IShellFolder = null;
            try com.check(SHGetDesktopFolder(&desktop_ptr));
            const desktop = desktop_ptr orelse return error.ComCallFailed;
            defer desktop.release();
            const parent = try cloneParent(s.pidls.items[0]);
            defer ILFree(parent);
            for (s.pidls.items[1..], children[1..]) |p, *child| {
                const candidate = try cloneParent(p);
                defer ILFree(candidate);
                if (!try sameShellFolder(desktop, parent, candidate)) return error.MixedFolders;
                child.* = ILFindLastID(p);
            }
        }
        var out: ?*anyopaque = null;
        try com.check(com.call(
            fn (*IShellFolder, ?HWND, u32, [*]const *const ITEMIDLIST, *const GUID, ?*u32, *?*anyopaque) callconv(.winapi) HRESULT,
            folder,
            10,
            .{ hwnd, @as(u32, @intCast(children.len)), children.ptr, iid, null, &out },
        ));
        return out.?;
    }
};

/// 文件夹空白处的菜单（新建、粘贴、排序方式、属性……）。
pub fn backgroundMenu(path: [*:0]const u16, hwnd: HWND) !*IContextMenu {
    const folder = try IShellFolder.fromPath(path);
    defer folder.release();
    var out: ?*anyopaque = null;
    try com.check(com.call(fn (*IShellFolder, ?HWND, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT, folder, 8, .{ hwnd, &IID_IContextMenu, &out }));
    return @ptrCast(out.?);
}

/// shlguid.h：CLSID_NewMenu，资源管理器空白处“新建”子菜单的实现（读注册表里各类型的 ShellNew，
/// 包括“快捷方式”向导、库等由各自处理程序实现的项）。shobjidl.h：IShellExtInit。
pub const CLSID_NewMenu = guid("d969a300-e7ff-11d0-a93b-00a0c90f2719");
pub const IID_IShellExtInit = guid("000214e8-0000-0000-c000-000000000046");

/// “新建”菜单对象：用文件夹的 PIDL 初始化（IShellExtInit::Initialize，槽位 3）。
/// 子菜单的内容在 WM_INITMENUPOPUP 时才填，要把菜单消息转给它（IContextMenu.Handler）。
pub fn newMenu(path: [*:0]const u16) !*IContextMenu {
    var out: ?*anyopaque = null;
    try com.check(win32.CoCreateInstance(&CLSID_NewMenu, null, win32.CLSCTX_INPROC_SERVER, &IID_IContextMenu, &out));
    const cm: *IContextMenu = @ptrCast(out.?);
    errdefer cm.release();
    var init: ?*anyopaque = null;
    if (!com.queryInterface(cm, &IID_IShellExtInit, &init)) return error.ComCallFailed;
    defer com.release(init.?);
    var pidl: ?*ITEMIDLIST = null;
    try com.check(SHParseDisplayName(path, null, &pidl, 0, null));
    defer win32.CoTaskMemFree(pidl);
    try com.check(com.call(fn (*anyopaque, *const ITEMIDLIST, ?*anyopaque, ?*anyopaque) callconv(.winapi) HRESULT, init.?, 3, .{ pidl.?, null, null }));
    return cm;
}

pub extern "shell32" fn ILFindLastID(*const ITEMIDLIST) callconv(.winapi) *const ITEMIDLIST;

/// 不弹菜单，直接执行一个动词（"copy"、"cut"、"paste"、"delete"、"properties"……）。
/// 有些扩展只在 QueryContextMenu 之后才认得动词，所以先在一个不显示的菜单里查询一次。
pub fn invokeVerb(cm: *IContextMenu, hwnd: HWND, comptime verb_name: [:0]const u8, flags: u32) !void {
    const menu = win32.CreatePopupMenu() orelse return error.ComCallFailed;
    defer _ = win32.DestroyMenu(menu);
    try cm.queryContextMenu(menu, 1, 0x7FFF, CMF_NORMAL | CMF_CANRENAME);
    var info: CMINVOKECOMMANDINFOEX = .{
        .fMask = CMIC_MASK_UNICODE | flags,
        .hwnd = hwnd,
        .lpVerb = verb_name,
        .lpVerbW = std.unicode.utf8ToUtf16LeStringLiteral(verb_name),
    };
    cm.invoke(&info) catch |e| {
        // 有的处理程序（例如回收站条目的“还原”）不认按名字调用：在刚才查询出的菜单里找动词相同的那一项，
        // 按命令号执行（Raymond Chen，“Invoking commands on items in the Recycle Bin”的做法）
        const want = std.unicode.utf8ToUtf16LeStringLiteral(verb_name);
        const n = win32.GetMenuItemCount(menu);
        var i: i32 = 0;
        while (i < n) : (i += 1) {
            const id = win32.GetMenuItemID(menu, i);
            if (id == 0xFFFFFFFF or id < 1 or id > 0x7FFF) continue; // 分隔线、子菜单
            var vb: [64]u16 = undefined;
            const v = cm.verb(id - 1, &vb) orelse continue;
            if (!std.ascii.eqlIgnoreCase(std.mem.sliceAsBytes(v), std.mem.sliceAsBytes(want))) continue;
            var by_id: CMINVOKECOMMANDINFOEX = .{
                .fMask = CMIC_MASK_UNICODE | flags,
                .hwnd = hwnd,
                .lpVerb = @ptrFromInt(id - 1), // MAKEINTRESOURCEA(偏移)
                .lpVerbW = @ptrFromInt(id - 1),
            };
            return cm.invoke(&by_id);
        }
        return e;
    };
}

/// 执行菜单里第一个规范动词名满足 `pred` 的命令（不知道确切动词名、只知道它的样子时用）。没有就是 error.NoSuchVerb。
pub fn invokeVerbWhere(cm: *IContextMenu, hwnd: HWND, pred: *const fn ([]const u16) bool, flags: u32) !void {
    const menu = win32.CreatePopupMenu() orelse return error.ComCallFailed;
    defer _ = win32.DestroyMenu(menu);
    try cm.queryContextMenu(menu, 1, 0x7FFF, CMF_NORMAL | CMF_CANRENAME);
    const n = win32.GetMenuItemCount(menu);
    var i: i32 = 0;
    while (i < n) : (i += 1) {
        const id = win32.GetMenuItemID(menu, i);
        if (id == 0xFFFFFFFF or id < 1 or id > 0x7FFF) continue;
        var vb: [64]u16 = undefined;
        const v = cm.verb(id - 1, &vb) orelse continue;
        if (!pred(v)) continue;
        var by_id: CMINVOKECOMMANDINFOEX = .{
            .fMask = CMIC_MASK_UNICODE | flags,
            .hwnd = hwnd,
            .lpVerb = @ptrFromInt(id - 1),
            .lpVerbW = @ptrFromInt(id - 1),
        };
        return cm.invoke(&by_id);
    }
    return error.NoSuchVerb;
}

/// 按命令号执行（用户在弹出菜单里点了第 `id` 项，`first` 是 QueryContextMenu 时的起始号）。
pub fn invokeId(cm: *IContextMenu, hwnd: HWND, id: u32, first: u32, pt: win32.POINT, flags: u32) !void {
    const offset = id - first;
    var info: CMINVOKECOMMANDINFOEX = .{
        .fMask = CMIC_MASK_UNICODE | CMIC_MASK_PTINVOKE | flags,
        .hwnd = hwnd,
        .lpVerb = @ptrFromInt(offset), // MAKEINTRESOURCEA
        .lpVerbW = @ptrFromInt(offset),
        .ptInvoke = pt,
    };
    try cm.invoke(&info);
}

comptime {
    if (@sizeOf(usize) == 8) {
        // shobjidl.h 的布局（按成员逐个数）：lpVerbW 在 64，ptInvoke 在 96，总大小 104
        std.debug.assert(@offsetOf(CMINVOKECOMMANDINFOEX, "lpVerbW") == 64);
        std.debug.assert(@offsetOf(CMINVOKECOMMANDINFOEX, "ptInvoke") == 96);
        std.debug.assert(@sizeOf(CMINVOKECOMMANDINFOEX) == 104);
    }
}

/// IShellItemImageFactory（shobjidl_core.h）。GetImage 是槽位 3，SIZE 按值传递。
pub const IID_IShellItemImageFactory = guid("bcc18b79-ba16-442f-80c4-8a59c30c463b");
pub const SIZE = extern struct { cx: i32, cy: i32 };
pub const SIIGBF_RESIZETOFIT = 0x0;
pub const SIIGBF_BIGGERSIZEOK = 0x1;
pub const SIIGBF_ICONONLY = 0x4;
pub const SIIGBF_THUMBNAILONLY = 0x8;
pub const SIIGBF_INCACHEONLY = 0x10;

/// 取文件的缩略图（或图标）。返回的 HBITMAP 由调用方 DeleteObject。
pub fn getImage(path: [*:0]const u16, px: i32, flags: u32) ?win32.HBITMAP {
    var obj: ?*anyopaque = null;
    if (SHCreateItemFromParsingName(path, null, &IID_IShellItemImageFactory, &obj) < 0) return null;
    const fac = obj orelse return null;
    defer com.release(fac);
    var hbmp: ?win32.HBITMAP = null;
    const hr = com.call(fn (*anyopaque, SIZE, u32, *?win32.HBITMAP) callconv(.winapi) com.HRESULT, fac, 3, .{ SIZE{ .cx = px, .cy = px }, flags, &hbmp });
    return if (hr < 0) null else hbmp;
}
