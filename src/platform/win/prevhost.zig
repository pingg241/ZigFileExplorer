//! 系统预览处理程序（IPreviewHandler）的宿主：资源管理器预览窗格里 PDF、Office 文档、字体等的预览
//! 都来自这些处理程序（大多由 Office、Adobe、Windows 自己注册）。我们自己能做的（文本、有缩略图的图片视频）
//! 先自己做，基准第 10 节对比过；其余类型交给它们。
//!
//! 流程（https://learn.microsoft.com/en-us/windows/win32/shell/preview-handlers ）：
//!   1. 扩展名 → 处理程序 CLSID：AssocQueryStringW(ASSOCSTR_SHELLEXTENSION, ".ext", "{IID_IPreviewHandler}")
//!   2. CoCreateInstance。处理程序按约定跑在 prevhost.exe 代理进程里（CLSCTX_LOCAL_SERVER），崩了也不影响我们；
//!      没注册成进程外的再试进程内
//!   3. 用 IInitializeWithStream / IInitializeWithItem / IInitializeWithFile 之一告诉它是哪个文件
//!   4. SetWindow(父窗口, 区域) → DoPreview()；之后窗口大小变了 SetRect，换文件或关闭时 Unload + Release
//!
//! 槽位按 Zig 自带 mingw-w64 的 shobjidl.h / propsys.h 数出来（含 IUnknown 的 3 个）。

const std = @import("std");
const com = @import("com.zig");
const win32 = @import("win32.zig");
const shell = @import("shell.zig");

const GUID = com.GUID;
const HRESULT = com.HRESULT;

fn guid(comptime s: []const u8) GUID {
    return GUID.parse("{" ++ s ++ "}");
}

pub const IID_IPreviewHandler = guid("8895b1c6-b41f-4c1c-a562-0d564250836f");
const IID_IPreviewHandler_str = std.unicode.utf8ToUtf16LeStringLiteral("{8895b1c6-b41f-4c1c-a562-0d564250836f}");
const IID_IInitializeWithStream = guid("b824b49d-22ac-4161-ac8a-9916e8fa3f7f");
const IID_IInitializeWithItem = guid("7f73be3f-fb79-493c-a6c7-7ee14e245841");
const IID_IInitializeWithFile = guid("b7d14566-0509-4cce-a71f-0a554233bd9b");

// shlwapi.h
const ASSOCF_NOTRUNCATE = 0x20;
const ASSOCSTR_SHELLEXTENSION = 16;
extern "shlwapi" fn AssocQueryStringW(u32, u32, [*:0]const u16, ?[*:0]const u16, ?[*]u16, *u32) callconv(.winapi) HRESULT;
extern "shlwapi" fn SHCreateStreamOnFileEx([*:0]const u16, u32, u32, win32.BOOL, ?*anyopaque, *?*anyopaque) callconv(.winapi) HRESULT;
extern "ole32" fn CLSIDFromString([*:0]const u16, *GUID) callconv(.winapi) HRESULT;
// objbase.h
const STGM_READ = 0;
const STGM_SHARE_DENY_NONE = 0x40;
const CLSCTX_LOCAL_SERVER = 0x4;

/// 这个文件（按扩展名）有没有注册预览处理程序。
pub fn clsidFor(path: []const u16) ?GUID {
    const dot = std.mem.lastIndexOfScalar(u16, path, '.') orelse return null;
    if (std.mem.indexOfScalarPos(u16, path, dot, '\\') != null) return null;
    var ext: [32:0]u16 = undefined;
    const e = path[dot..];
    if (e.len >= ext.len) return null;
    @memcpy(ext[0..e.len], e);
    ext[e.len] = 0;
    var out: [64]u16 = undefined;
    var n: u32 = out.len;
    if (AssocQueryStringW(ASSOCF_NOTRUNCATE, ASSOCSTR_SHELLEXTENSION, ext[0..e.len :0], IID_IPreviewHandler_str, &out, &n) < 0) return null;
    if (n == 0 or n > out.len) return null;
    out[n - 1] = 0;
    var clsid: GUID = undefined;
    if (CLSIDFromString(out[0 .. n - 1 :0], &clsid) < 0) return null;
    return clsid;
}

pub const Handler = opaque {
    pub fn release(self: *Handler) void {
        _ = com.call(fn (*Handler) callconv(.winapi) HRESULT, self, 6, .{}); // Unload
        com.release(self);
    }
    /// 槽位 3：SetWindow(HWND, const RECT*)
    fn setWindow(self: *Handler, hwnd: win32.HWND, r: *const win32.RECT) HRESULT {
        return com.call(fn (*Handler, win32.HWND, *const win32.RECT) callconv(.winapi) HRESULT, self, 3, .{ hwnd, r });
    }
    /// 槽位 4：SetRect
    pub fn setRect(self: *Handler, r: win32.RECT) void {
        _ = com.call(fn (*Handler, *const win32.RECT) callconv(.winapi) HRESULT, self, 4, .{&r});
    }
    /// 槽位 5：DoPreview
    fn doPreview(self: *Handler) HRESULT {
        return com.call(fn (*Handler) callconv(.winapi) HRESULT, self, 5, .{});
    }
};

pub const Error = error{ NoHandler, CreateFailed, InitFailed, PreviewFailed };

/// 创建处理程序并在 `parent` 的 `r` 区域里显示 `path`。调用线程要是 STA。
pub fn open(clsid: GUID, path: [:0]const u16, parent: win32.HWND, r: win32.RECT) Error!*Handler {
    var obj: ?*anyopaque = null;
    if (win32.CoCreateInstance(&clsid, null, CLSCTX_LOCAL_SERVER, &IID_IPreviewHandler, &obj) < 0) {
        obj = null;
        if (win32.CoCreateInstance(&clsid, null, win32.CLSCTX_INPROC_SERVER, &IID_IPreviewHandler, &obj) < 0) return error.CreateFailed;
    }
    const h: *Handler = @ptrCast(obj.?);
    errdefer com.release(h);
    if (!initialize(h, path)) return error.InitFailed;
    if (h.setWindow(parent, &r) < 0) return error.PreviewFailed;
    if (h.doPreview() < 0) return error.PreviewFailed;
    return h;
}

/// 文档推荐优先用流（处理程序不需要文件路径，也就不能乱写文件），其次 IShellItem，最后路径。
fn initialize(h: *Handler, path: [:0]const u16) bool {
    const Init = fn (*anyopaque, ?*anyopaque, u32) callconv(.winapi) HRESULT;
    var iw: ?*anyopaque = null;
    if (com.queryInterface(h, &IID_IInitializeWithStream, &iw)) {
        defer com.release(iw.?);
        var stream: ?*anyopaque = null;
        if (SHCreateStreamOnFileEx(path.ptr, STGM_READ | STGM_SHARE_DENY_NONE, 0, .FALSE, null, &stream) >= 0) {
            defer com.release(stream.?);
            if (com.call(Init, iw.?, 3, .{ stream, STGM_READ }) >= 0) return true;
        }
    }
    if (com.queryInterface(h, &IID_IInitializeWithItem, &iw)) {
        defer com.release(iw.?);
        var item: ?*anyopaque = null;
        if (shell.SHCreateItemFromParsingName(path.ptr, null, &shell.IID_IShellItem, &item) >= 0) {
            defer com.release(item.?);
            if (com.call(Init, iw.?, 3, .{ item, STGM_READ }) >= 0) return true;
        }
    }
    if (com.queryInterface(h, &IID_IInitializeWithFile, &iw)) {
        defer com.release(iw.?);
        const InitFile = fn (*anyopaque, [*:0]const u16, u32) callconv(.winapi) HRESULT;
        if (com.call(InitFile, iw.?, 3, .{ path.ptr, STGM_READ }) >= 0) return true;
    }
    return false;
}
