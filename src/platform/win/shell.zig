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
