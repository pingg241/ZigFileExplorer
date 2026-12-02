//! 浅色 / 深色两套配色，跟随系统“应用模式”设置，并让标题栏和客户区融为一体。
//!
//! 依据：
//! * 标题栏深色：DWMWA_USE_IMMERSIVE_DARK_MODE（Windows 11 22000+）。MS 文档原文：
//!   "For compatibility reasons, all windows default to light mode regardless of the system setting."
//!   https://learn.microsoft.com/en-us/windows/win32/api/dwmapi/ne-dwmapi-dwmwindowattribute
//! * 标题栏颜色：DWMWA_CAPTION_COLOR（22000+），设成和标签栏同色，标题栏和标签栏看起来是一整块。
//! * 系统是深色还是浅色：MS 文档推荐 WinRT 的 UISettings
//!   （https://learn.microsoft.com/windows/apps/desktop/modernize/apply-windows-themes）。
//!   为了不引入 WinRT 激活，这里读“设置”应用写入的注册表值
//!   HKCU\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize\AppsUseLightTheme
//!   （微软没有把它写进文档，读不到就按浅色处理），并在 WM_SETTINGCHANGE 时重读。
//!   旧系统上这些 DWM 属性会返回错误，直接忽略即可。

const std = @import("std");
const d2d = @import("../platform/win/d2d.zig");
const win32 = @import("../platform/win/win32.zig");
const L = std.unicode.utf8ToUtf16LeStringLiteral;

const ColorF = d2d.ColorF;

pub const Palette = struct {
    dark: bool,
    /// 标题栏（DWM）和工具栏共用的颜色，COLORREF 格式。
    caption: u32,
    toolbar: ColorF,
    /// 标签栏（和标题栏同色；当前标签页用 toolbar 色，和工具栏连成一体）
    tabstrip: ColorF,
    content: ColorF,
    text: ColorF,
    text2: ColorF,
    text3: ColorF,
    line: ColorF,
    hover: ColorF,
    press: ColorF,
    sel: ColorF,
    sel_hover: ColorF,
    sel_inactive: ColorF,
    accent: ColorF,
    field: ColorF,
    field_border: ColorF,
    folder: ColorF,
    folder_back: ColorF,
    page: ColorF,
    page_border: ColorF,
    drive: ColorF,
    thumb: ColorF,
    thumb_hover: ColorF,
    track: ColorF,
    err: ColorF,
    /// 成功 / 已同步（云盘状态的绿勾）
    ok: ColorF,
    /// “用彩色显示加密或压缩的 NTFS 文件”打开时的名字颜色：资源管理器里压缩是蓝色、加密是绿色
    /// （只有颜色名，微软没写具体色值，这里按各自主题取能看清的蓝 / 绿）
    compressed: ColorF,
    encrypted: ColorF,
    /// 原地重命名用的系统 EDIT 控件（GDI，COLORREF 格式）
    edit_text: u32,
    edit_back: u32,
};

// 颜色都在编译期从十六进制换算，运行时只是取地址。
pub const light: Palette = .{
    .dark = false,
    .caption = win32.colorref(0xE8E8E8),
    .toolbar = .rgb(0xF3F3F3),
    .tabstrip = .rgb(0xE8E8E8),
    .content = .rgb(0xFFFFFF),
    .text = .rgb(0x1A1A1A),
    .text2 = .rgb(0x616161),
    .text3 = .rgb(0xA6A6A6),
    .line = .rgb(0xE5E5E5),
    .hover = .rgba(0x000000, 0.04),
    .press = .rgba(0x000000, 0.07),
    .sel = .rgba(0x005FB8, 0.14),
    .sel_hover = .rgba(0x005FB8, 0.20),
    .sel_inactive = .rgba(0x000000, 0.07),
    .accent = .rgb(0x005FB8),
    .field = .rgb(0xFFFFFF),
    .field_border = .rgb(0xDCDCDC),
    .folder = .rgb(0xFFCB4C),
    .folder_back = .rgb(0xE8A93A),
    .page = .rgb(0xFFFFFF),
    .page_border = .rgb(0x8F8F8F),
    .drive = .rgb(0x7A7A7A),
    .thumb = .rgba(0x000000, 0.35),
    .thumb_hover = .rgba(0x000000, 0.55),
    .track = .rgba(0x000000, 0.03),
    .err = .rgb(0xC42B1C),
    .ok = .rgb(0x0F7B0F),
    .compressed = .rgb(0x0000FF),
    .encrypted = .rgb(0x008000),
    .edit_text = win32.colorref(0x1A1A1A),
    .edit_back = win32.colorref(0xFFFFFF),
};

pub const dark: Palette = .{
    .dark = true,
    .caption = win32.colorref(0x141414),
    .toolbar = .rgb(0x202020),
    .tabstrip = .rgb(0x141414),
    .content = .rgb(0x191919),
    .text = .rgb(0xFFFFFF),
    .text2 = .rgb(0xC8C8C8),
    .text3 = .rgb(0x707070),
    .line = .rgb(0x2E2E2E),
    .hover = .rgba(0xFFFFFF, 0.06),
    .press = .rgba(0xFFFFFF, 0.04),
    .sel = .rgba(0x60CDFF, 0.16),
    .sel_hover = .rgba(0x60CDFF, 0.22),
    .sel_inactive = .rgba(0xFFFFFF, 0.08),
    .accent = .rgb(0x60CDFF),
    .field = .rgb(0x2B2B2B),
    .field_border = .rgb(0x3A3A3A),
    .folder = .rgb(0xFFCB4C),
    .folder_back = .rgb(0xD69A2D),
    .page = .rgb(0x3A3A3A),
    .page_border = .rgb(0xA0A0A0),
    .drive = .rgb(0xA8A8A8),
    .thumb = .rgba(0xFFFFFF, 0.35),
    .thumb_hover = .rgba(0xFFFFFF, 0.55),
    .track = .rgba(0xFFFFFF, 0.04),
    .err = .rgb(0xFF99A4),
    .ok = .rgb(0x6CCB5F),
    .compressed = .rgb(0x6CB4FF),
    .encrypted = .rgb(0x6CCB5F),
    .edit_text = win32.colorref(0xFFFFFF),
    .edit_back = win32.colorref(0x2B2B2B),
};

/// 文件图标底部色带：按扩展名分类（core/filetype.zig），两套主题共用。
pub fn kindColor(kind: @import("core").filetype.Kind) ?ColorF {
    return switch (kind) {
        .other => null,
        .image => .rgb(0x2E9E5B),
        .video => .rgb(0xD9534F),
        .audio => .rgb(0xC94FA0),
        .archive => .rgb(0xE59A1D),
        .code => .rgb(0x7B61D9),
        .document => .rgb(0x2F7BE0),
        .executable => .rgb(0x4A5ACF),
        .text => .rgb(0x8A8A8A),
    };
}

/// 读系统“默认应用模式”。读不到（旧系统、值不存在）按浅色。
pub fn systemPrefersDark() bool {
    const v = win32.readUserDword(
        L("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize"),
        L("AppsUseLightTheme"),
    ) orelse return false;
    return v == 0;
}

pub fn current() *const Palette {
    return if (systemPrefersDark()) &dark else &light;
}

/// 让非客户区（标题栏）和当前配色一致。失败（Windows 10 等）就保持系统默认样子。
pub fn applyToWindow(hwnd: win32.HWND, p: *const Palette) void {
    const use_dark: i32 = @intFromBool(p.dark); // BOOL
    _ = win32.DwmSetWindowAttribute(hwnd, win32.DWMWA_USE_IMMERSIVE_DARK_MODE, &use_dark, @sizeOf(i32));
    _ = win32.DwmSetWindowAttribute(hwnd, win32.DWMWA_CAPTION_COLOR, &p.caption, @sizeOf(u32));
    const corner: u32 = win32.DWMWCP_ROUND;
    _ = win32.DwmSetWindowAttribute(hwnd, win32.DWMWA_WINDOW_CORNER_PREFERENCE, &corner, @sizeOf(u32));
}
