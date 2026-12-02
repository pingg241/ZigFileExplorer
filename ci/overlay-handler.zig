//! 只给 CI 用的覆盖图标处理程序（进程内 COM 服务器 DLL）：名字里带 “zfe-ov” 的文件和文件夹叠一个覆盖图，
//! 用来端到端地验证 zfe 会问第三方覆盖图标处理程序、并把覆盖图画出来。不随程序发布。
//!
//! 按 https://learn.microsoft.com/en-us/windows/win32/shell/how-to-implement-icon-overlay-handlers：
//! IsMemberOf 要叠就返回 S_OK、不叠返回 S_FALSE；GetOverlayInfo 给图标文件的完整路径和从 0 起的序号；
//! GetPriority 0～100，一般给 0。注册（CI 里做）：HKLM\Software\Classes\CLSID\{clsid}\InprocServer32
//! 的默认值是 DLL 路径、ThreadingModel = Apartment；HKLM\...\Explorer\ShellIconOverlayIdentifiers\<名字>
//! 的默认值是 {clsid}。
//!
//! 接口槽位按 Zig 自带的 mingw-w64 头文件：IClassFactory（unknwn.h）CreateInstance 3、LockServer 4；
//! IShellIconOverlayIdentifier（shlobj.h）IsMemberOf 3、GetOverlayInfo 4、GetPriority 5。

const std = @import("std");
const GUID = std.os.windows.GUID;
const HRESULT = i32;

pub const clsid = GUID.parse("{3cc690ea-ed2a-4c8c-b03d-59cb69a89741}");
const IID_IUnknown = GUID.parse("{00000000-0000-0000-c000-000000000046}");
const IID_IClassFactory = GUID.parse("{00000001-0000-0000-c000-000000000046}");
const IID_IShellIconOverlayIdentifier = GUID.parse("{0c6c4200-c589-11d0-999a-00c04fd655e1}");

const S_OK: HRESULT = 0;
const S_FALSE: HRESULT = 1;
const E_NOINTERFACE: HRESULT = @bitCast(@as(u32, 0x80004002));
const E_POINTER: HRESULT = @bitCast(@as(u32, 0x80004003));
const E_FAIL: HRESULT = @bitCast(@as(u32, 0x80004005));
const CLASS_E_NOAGGREGATION: HRESULT = @bitCast(@as(u32, 0x80040110));
const CLASS_E_CLASSNOTAVAILABLE: HRESULT = @bitCast(@as(u32, 0x80040111));
const ISIOI_ICONFILE = 0x1; // shlobj.h
const ISIOI_ICONINDEX = 0x2;

extern "kernel32" fn GetSystemDirectoryW([*]u16, u32) callconv(.winapi) u32;

/// 两个对象都是静态的（进程里只有一份），引用计数不用真的计；DllCanUnloadNow 总说不能卸。
const Factory = extern struct {
    vtbl: *const [5]*const anyopaque,

    fn qi(obj: *Factory, riid: *const GUID, ppv: *?*anyopaque) callconv(.winapi) HRESULT {
        if (std.meta.eql(riid.*, IID_IUnknown) or std.meta.eql(riid.*, IID_IClassFactory)) {
            ppv.* = obj;
            return S_OK;
        }
        ppv.* = null;
        return E_NOINTERFACE;
    }
    fn addRef(_: *Factory) callconv(.winapi) u32 {
        return 2;
    }
    fn release(_: *Factory) callconv(.winapi) u32 {
        return 1;
    }
    fn createInstance(_: *Factory, outer: ?*anyopaque, riid: *const GUID, ppv: *?*anyopaque) callconv(.winapi) HRESULT {
        ppv.* = null;
        if (outer != null) return CLASS_E_NOAGGREGATION;
        return Overlay.qi(&overlay, riid, ppv);
    }
    fn lockServer(_: *Factory, _: i32) callconv(.winapi) HRESULT {
        return S_OK;
    }

    const table = [5]*const anyopaque{ @ptrCast(&qi), @ptrCast(&addRef), @ptrCast(&release), @ptrCast(&createInstance), @ptrCast(&lockServer) };
};

const Overlay = extern struct {
    vtbl: *const [6]*const anyopaque,

    fn qi(obj: *Overlay, riid: *const GUID, ppv: *?*anyopaque) callconv(.winapi) HRESULT {
        if (std.meta.eql(riid.*, IID_IUnknown) or std.meta.eql(riid.*, IID_IShellIconOverlayIdentifier)) {
            ppv.* = obj;
            return S_OK;
        }
        ppv.* = null;
        return E_NOINTERFACE;
    }
    fn addRef(_: *Overlay) callconv(.winapi) u32 {
        return 2;
    }
    fn release(_: *Overlay) callconv(.winapi) u32 {
        return 1;
    }
    fn isMemberOf(_: *Overlay, path: ?[*:0]const u16, _: u32) callconv(.winapi) HRESULT {
        const p = path orelse return S_FALSE;
        return if (contains(std.mem.span(p), "zfe-ov")) S_OK else S_FALSE;
    }
    fn getOverlayInfo(_: *Overlay, file: ?[*]u16, cch: i32, index: ?*i32, flags: ?*u32) callconv(.winapi) HRESULT {
        const f = file orelse return E_POINTER;
        // shell32.dll 的图标（完整路径）；哪一个无所谓，测试只看有没有叠上
        const name = std.unicode.utf8ToUtf16LeStringLiteral("\\shell32.dll");
        const cap: u32 = @intCast(@max(cch, 0));
        const n = GetSystemDirectoryW(f, cap);
        if (n == 0 or n + name.len + 1 > cap) return E_FAIL;
        @memcpy(f[n..][0..name.len], name);
        f[n + name.len] = 0;
        if (index) |i| i.* = 0;
        if (flags) |fl| fl.* = ISIOI_ICONFILE | ISIOI_ICONINDEX;
        return S_OK;
    }
    fn getPriority(_: *Overlay, pri: ?*i32) callconv(.winapi) HRESULT {
        if (pri) |x| x.* = 0;
        return S_OK;
    }

    const table = [6]*const anyopaque{ @ptrCast(&qi), @ptrCast(&addRef), @ptrCast(&release), @ptrCast(&isMemberOf), @ptrCast(&getOverlayInfo), @ptrCast(&getPriority) };
};

var factory: Factory = .{ .vtbl = &Factory.table };
var overlay: Overlay = .{ .vtbl = &Overlay.table };

fn contains(hay: []const u16, comptime needle: []const u8) bool {
    if (hay.len < needle.len) return false;
    var i: usize = 0;
    outer: while (i + needle.len <= hay.len) : (i += 1) {
        for (needle, 0..) |c, j| {
            var h = hay[i + j];
            if (h >= 'A' and h <= 'Z') h += 32;
            if (h != c) continue :outer;
        }
        return true;
    }
    return false;
}

export fn DllGetClassObject(rclsid: *const GUID, riid: *const GUID, ppv: *?*anyopaque) callconv(.winapi) HRESULT {
    ppv.* = null;
    if (!std.meta.eql(rclsid.*, clsid)) return CLASS_E_CLASSNOTAVAILABLE;
    return Factory.qi(&factory, riid, ppv);
}

export fn DllCanUnloadNow() callconv(.winapi) HRESULT {
    return S_FALSE;
}

test "名字匹配" {
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    try std.testing.expect(contains(L("C:\\t\\ZFE-OV.txt"), "zfe-ov"));
    try std.testing.expect(!contains(L("C:\\t\\plain.txt"), "zfe-ov"));
}
