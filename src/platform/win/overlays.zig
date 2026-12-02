//! 覆盖图标处理程序（TortoiseGit / TortoiseSVN 的版本状态、Dropbox、OneDrive 老版的同步状态……）。
//!
//! 资源管理器给每个文件问一遍所有注册了的覆盖图标处理程序（IShellIconOverlayIdentifier::IsMemberOf），
//! 哪个说“是”就在图标上叠哪个覆盖图。我们没法自己替代第三方的判断，只能同样去问 Shell：
//! SHGetFileInfoW 带 SHGFI_OVERLAYINDEX 时，覆盖序号放在 iIcon 的高 8 位，而且必须同时带
//! SHGFI_ICON（返回的 HICON 要 DestroyIcon）。覆盖序号再用 IImageList::GetOverlayImage 换成系统图像
//! 列表里的图像序号，那张图和图标一样大、只在角上有图案，叠在图标上画就行。
//!
//! 处理程序登记在 HKLM\Software\Microsoft\Windows\CurrentVersion\Explorer\ShellIconOverlayIdentifiers
//! 下（每个子键的默认值是处理程序的 CLSID）。一个都没有时完全不问（零开销）。
//!
//! 依据：
//!   * https://learn.microsoft.com/windows/win32/api/shellapi/nf-shellapi-shgetfileinfow
//!   * https://learn.microsoft.com/en-us/windows/win32/shell/how-to-register-icon-overlay-handlers
//!   * https://learn.microsoft.com/en-us/windows/win32/shell/how-to-implement-icon-overlay-handlers

const std = @import("std");
const win32 = @import("win32.zig");
const com = @import("com.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

pub const SHGFI_OVERLAYINDEX = 0x40; // shellapi.h
const HKEY_LOCAL_MACHINE: win32.HKEY = @ptrFromInt(0x80000002); // winreg.h
const KEY_QUERY_VALUE = 0x0001;
const KEY_ENUMERATE_SUB_KEYS = 0x0008;
const KEY_READ_ = KEY_QUERY_VALUE | KEY_ENUMERATE_SUB_KEYS;
extern "advapi32" fn RegQueryInfoKeyW(win32.HKEY, ?[*]u16, ?*u32, ?*u32, ?*u32, ?*u32, ?*u32, ?*u32, ?*u32, ?*u32, ?*u32, ?*anyopaque) callconv(.winapi) i32;

pub const key = L("Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\ShellIconOverlayIdentifiers");

/// 登记了几个覆盖图标处理程序（读不到算 0）。
pub fn registeredCount() u32 {
    var hk: ?win32.HKEY = null;
    if (win32.RegOpenKeyExW(HKEY_LOCAL_MACHINE, key, 0, KEY_READ_, &hk) != 0) return 0;
    defer _ = win32.RegCloseKey(hk.?);
    var subkeys: u32 = 0;
    if (RegQueryInfoKeyW(hk.?, null, null, null, &subkeys, null, null, null, null, null, null, null) != 0) return 0;
    return subkeys;
}

extern "kernel32" fn GetProcAddress(win32.HMODULE, usize) callconv(.winapi) ?*const anyopaque;
extern "kernel32" fn LoadLibraryW([*:0]const u16) callconv(.winapi) ?win32.HMODULE;

/// FileIconInit（shell32 序号 660，没有头文件）：初始化本进程的系统图像列表。文档要求用系统图像列表的程序
/// 启动时和收到 WM_SETTINGCHANGE（SPI_SETNONCLIENTMETRICS）时调一次；不调的话覆盖图（包括第三方处理程序的）
/// 不会进本进程的系统图像列表，处理程序说“是”也拿不到覆盖序号（CI 实测）。
/// https://learn.microsoft.com/en-us/windows/win32/shell/fileiconinit
pub fn fileIconInit(restore_cache: bool) bool {
    const shell32 = LoadLibraryW(L("shell32.dll")) orelse return false;
    const p = GetProcAddress(shell32, 660) orelse return false; // MAKEINTRESOURCE(660)
    const f: *const fn (win32.BOOL) callconv(.winapi) win32.BOOL = @ptrCast(p);
    return f(.fromBool(restore_cache)).toBool();
}

/// Shell 的覆盖图标管理器（CFSIconOverlayManager，shlobj.h 的 IShellIconOverlayManager）。
/// 槽位按 mingw-w64 的 shlobj.h：GetFileOverlayInfo 3、GetReservedOverlayInfo 4、RefreshOverlayImages 5、
/// LoadNonloadedOverlayIdentifiers 6、OverlayIndexFromImageIndex 7。
/// 处理程序是管理器第一次用的时候加载的；之后才登记的（或者当时没能创建的）要 LoadNonloadedOverlayIdentifiers
/// 才会补上（https://learn.microsoft.com/windows/win32/api/shellapi/nf-shellapi-shloadnonloadediconoverlayidentifiers）。
pub const Manager = opaque {
    const CLSID = com.GUID.parse("{63b51f81-c868-11d0-999c-00c04fd655e1}");
    const IID = com.GUID.parse("{f10b5e34-dd3b-42a7-aa7d-2f4ec54bb09b}");
    pub const SIOM_OVERLAYINDEX = 1;

    /// 在当前（已初始化 COM 的）线程上创建，补加载还没加载的处理程序。用完 release。
    pub fn create() ?*Manager {
        var out: ?*anyopaque = null;
        if (win32.CoCreateInstance(&CLSID, null, win32.CLSCTX_INPROC_SERVER, &IID, &out) < 0) return null;
        const m: *Manager = @ptrCast(out orelse return null);
        _ = com.call(fn (*Manager) callconv(.winapi) com.HRESULT, m, 6, .{});
        return m;
    }

    pub fn release(m: *Manager) void {
        com.release(m);
    }

    pub const SIOM_ICONINDEX = 2;
    pub const SIOM_RESERVED_LINK = 1;

    pub const Answer = struct { hr: com.HRESULT, idx: i32 };

    /// GetFileOverlayInfo 原样的结果。`flag` 是 SIOM_OVERLAYINDEX（覆盖序号）或 SIOM_ICONINDEX（系统图像列表
    /// 里的图像序号）。处理程序认领了才是 S_OK。
    pub fn query(m: *Manager, path: [*:0]const u16, attrs: u32, flag: u32) Answer {
        var idx: i32 = -1;
        const hr = com.call(fn (*Manager, [*:0]const u16, u32, *i32, u32) callconv(.winapi) com.HRESULT, m, 3, .{ path, attrs, &idx, flag });
        return .{ .hr = hr, .idx = idx };
    }

    /// GetReservedOverlayInfo（系统自己的覆盖图：共享、快捷方式……），诊断用。
    pub fn reserved(m: *Manager, which: i32, flag: u32) Answer {
        var idx: i32 = -1;
        const hr = com.call(fn (*Manager, ?[*:0]const u16, u32, *i32, u32, i32) callconv(.winapi) com.HRESULT, m, 4, .{ null, 0, &idx, flag, which });
        return .{ .hr = hr, .idx = idx };
    }

    /// 覆盖序号（1…15），没有是 0。
    pub fn overlayOf(m: *Manager, path: [*:0]const u16, attrs: u32) i32 {
        const a = m.query(path, attrs, SIOM_OVERLAYINDEX);
        return if (a.hr == 0 and a.idx >= 1 and a.idx <= 15) a.idx else 0;
    }

    /// 处理程序认领了这个文件时，它那张覆盖图在系统图像列表里的图像序号；没有是 null。
    pub fn imageOf(m: *Manager, path: [*:0]const u16, attrs: u32) ?i32 {
        const a = m.query(path, attrs, SIOM_ICONINDEX);
        return if (a.hr == 0 and a.idx >= 0) a.idx else null;
    }
};

/// 要叠的那张覆盖图在系统图像列表里的图像序号（没有是 null）。先要覆盖序号再换成图像；
/// 有的系统上管理器认领了却给不出覆盖序号（CI 上看到的），这时直接要图像序号。
/// `overlayImage` 把覆盖序号换成图像序号（IImageList::GetOverlayImage）；`skip` 是不要的覆盖序号（快捷方式箭头）。
pub fn imageIndexOf(m: ?*Manager, path: [*:0]const u16, skip: i32, ctx: anytype, overlayImage: fn (@TypeOf(ctx), i32) ?i32) ?i32 {
    const ov = indexOf(m, path);
    if (ov == skip and ov != 0) return null;
    if (ov != 0) return overlayImage(ctx, ov);
    const mgr = m orelse return null;
    const attrs = win32.GetFileAttributesW(path);
    if (attrs == 0xFFFF_FFFF) return null;
    return mgr.imageOf(path, attrs);
}

/// 这个文件 / 文件夹的覆盖序号（1…15），没有就是 0。会加载处理程序，只在后台线程调。
/// 有管理器就问管理器（同步、直接给覆盖序号），没有就退回 SHGetFileInfo。
pub fn indexOf(m: ?*Manager, path: [*:0]const u16) i32 {
    const attrs = win32.GetFileAttributesW(path);
    if (m) |mgr| if (attrs != 0xFFFF_FFFF) return mgr.overlayOf(path, attrs);
    return viaFileInfo(path);
}

/// SHGetFileInfo 的做法：SHGFI_OVERLAYINDEX 必须和 SHGFI_ICON 一起用，覆盖序号在 iIcon 的高 8 位。
pub fn viaFileInfo(path: [*:0]const u16) i32 {
    var info: win32.SHFILEINFOW = .{};
    const flags: u32 = win32.SHGFI_ICON | win32.SHGFI_SYSICONINDEX | win32.SHGFI_SMALLICON | SHGFI_OVERLAYINDEX;
    if (win32.SHGetFileInfoW(path, 0, &info, @sizeOf(win32.SHFILEINFOW), flags) == 0) return 0;
    if (info.hIcon) |h| _ = win32.DestroyIcon(h);
    const ov: i32 = (info.iIcon >> 24) & 0xFF;
    return if (ov >= 1 and ov <= 15) ov else 0;
}
