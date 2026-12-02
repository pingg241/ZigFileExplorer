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

/// 这个文件 / 文件夹的覆盖序号（1…15），没有就是 0。会加载处理程序，只在后台线程调。
pub fn indexOf(path: [*:0]const u16) i32 {
    var info: win32.SHFILEINFOW = .{};
    const flags: u32 = win32.SHGFI_ICON | win32.SHGFI_SYSICONINDEX | win32.SHGFI_SMALLICON | SHGFI_OVERLAYINDEX;
    if (win32.SHGetFileInfoW(path, 0, &info, @sizeOf(win32.SHFILEINFOW), flags) == 0) return 0;
    if (info.hIcon) |h| _ = win32.DestroyIcon(h);
    const ov: i32 = (info.iIcon >> 24) & 0xFF;
    return if (ov >= 1 and ov <= 15) ov else 0;
}
