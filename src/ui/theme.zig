//! 配色：浅色 / 深色跟随系统“应用模式”设置，另有纯黑（OLED 屏省电、夜里不刺眼）和暖色（护眼，纸一样的米黄底）；
//! 强调色（选中、焦点、链接）默认跟随系统的强调色，和资源管理器一样；也可以固定用 zfe 的蓝色。
//! 并让标题栏和客户区融为一体。
//!
//! 系统强调色：资源管理器（Windows 11）用的是“设置”生成的一组 8 个深浅不同的强调色，存在
//! HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\Accent 的 AccentPalette（REG_BINARY，
//! 每个颜色 R、G、B、A 4 个字节，从最浅到最深：Light3 Light2 Light1 Accent Dark1 Dark2 Dark3 …）。
//! 浅色主题的选中 / 强调用 Dark1，深色用 Light2（WinUI 的 SystemAccentColorDark1 / Light2 就是这两档）。
//! 微软没有把这个值写进文档（文档推荐 WinRT 的 UISettings），读不到就用默认蓝色；WM_SETTINGCHANGE 时重读。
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
//! * Mica：和 Windows 11 资源管理器一样，带标签页的标题栏用 Mica Alt（DWMSBT_TABBEDWINDOW，
//!   "a window with a tabbed title bar"，22621+）。
//!   https://learn.microsoft.com/en-us/windows/win32/api/dwmapi/ne-dwmapi-dwm_systembackdrop_type
//!   要透出来，客户区得是“一整块玻璃”：DwmExtendFrameIntoClientArea 传 -1 边距，渲染目标用
//!   B8G8R8A8 + 预乘 alpha，要透的地方画成全透明（Kenny Kerr 的 Direct2D + DWM 做法）。
//!   https://learn.microsoft.com/en-us/windows/win32/api/dwmapi/nf-dwmapi-dwmextendframeintoclientarea
//!   https://weblogs.asp.net/kennykerr/direct2d-and-the-desktop-window-manager
//!   设计指南：Mica 只做底层、标签栏这类标题栏区域透明，内容区是盖在上面的层；
//!   关了“透明效果”、省电模式、窗口失去焦点时系统自己换成纯色。
//!   https://learn.microsoft.com/en-us/windows/apps/design/style/mica
//!   带 alpha 的 HwndRenderTarget 默认文字是灰度抗锯齿；不透明的区域可以手动设回 ClearType，
//!   透明的区域不行（"rendering ClearType text to a transparent surface can create unpredictable results"）。
//!   https://learn.microsoft.com/en-us/windows/win32/direct2d/supported-pixel-formats-and-alpha-modes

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

/// 纯黑：深色的变体，底色全黑（OLED 屏上黑色像素不发光），线和悬停更淡。
pub const black: Palette = blk: {
    var p = dark;
    p.caption = win32.colorref(0x000000);
    p.toolbar = .rgb(0x0A0A0A);
    p.tabstrip = .rgb(0x000000);
    p.content = .rgb(0x000000);
    p.line = .rgb(0x1F1F1F);
    p.field = .rgb(0x141414);
    p.field_border = .rgb(0x2A2A2A);
    p.page = .rgb(0x262626);
    p.edit_back = win32.colorref(0x141414);
    break :blk p;
};

/// 暖色：浅色的变体，纸一样的米黄底、深褐色字，蓝光少。
pub const warm: Palette = blk: {
    var p = light;
    p.caption = win32.colorref(0xEDE3CF);
    p.toolbar = .rgb(0xF4ECDC);
    p.tabstrip = .rgb(0xEDE3CF);
    p.content = .rgb(0xFBF5E9);
    p.text = .rgb(0x3B2F22);
    p.text2 = .rgb(0x6B5B47);
    p.text3 = .rgb(0xA8977F);
    p.line = .rgb(0xE6DAC3);
    p.field = .rgb(0xFFFBF2);
    p.field_border = .rgb(0xDCCDB0);
    p.page = .rgb(0xFFFBF2);
    p.edit_text = win32.colorref(0x3B2F22);
    p.edit_back = win32.colorref(0xFFFBF2);
    break :blk p;
};

/// 换强调色：强调本身，和选中、选中悬停两档半透明的底。
pub fn withAccent(base: Palette, accent: u32) Palette {
    var p = base;
    p.accent = .fromHex(accent, 1);
    p.sel = .fromHex(accent, base.sel.a);
    p.sel_hover = .fromHex(accent, base.sel_hover.a);
    return p;
}

/// 系统强调色里这套主题该用的那一档（0xRRGGBB）：浅色用 Dark1，深色用 Light2。读不到返回 null。
pub fn systemAccent(dark_theme: bool) ?u32 {
    var buf: [32]u8 = undefined;
    var cb: u32 = buf.len;
    if (win32.RegGetValueW(win32.HKEY_CURRENT_USER, L("Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Accent"), L("AccentPalette"), win32.RRF_RT_REG_BINARY, null, &buf, &cb) != 0) return null;
    return accentFromPalette(buf[0..cb], dark_theme);
}

fn accentFromPalette(bytes: []const u8, dark_theme: bool) ?u32 {
    if (bytes.len < 28) return null;
    const i: usize = if (dark_theme) 1 else 4;
    const c = bytes[i * 4 ..][0..3];
    return @as(u32, c[0]) << 16 | @as(u32, c[1]) << 8 | c[2];
}

test accentFromPalette {
    // Windows 10 默认蓝色的 AccentPalette
    const blue = [_]u8{ 0x99, 0xEB, 0xFF, 0, 0x4C, 0xC2, 0xFF, 0, 0x00, 0x91, 0xF8, 0, 0x00, 0x78, 0xD4, 0, 0x00, 0x5A, 0x9E, 0, 0x00, 0x42, 0x75, 0, 0x00, 0x26, 0x42, 0, 0xF7, 0x63, 0x0C, 0 };
    try std.testing.expectEqual(@as(?u32, 0x4CC2FF), accentFromPalette(&blue, true));
    try std.testing.expectEqual(@as(?u32, 0x005A9E), accentFromPalette(&blue, false));
    try std.testing.expectEqual(@as(?u32, null), accentFromPalette(blue[0..8], false));
}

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
/// `mica` 时标题栏颜色交还给系统（DWMWA_COLOR_DEFAULT），整个窗口后面铺 Mica Alt，
/// 并把框架扩展到整个客户区，标签栏画成透明就能透出 Mica；见文件头的说明。
///
/// 标签页画在标题栏里（App 处理 WM_NCCALCSIZE 去掉了系统标题栏），最小化 / 最大化 / 关闭按钮仍由 DWM 画：
/// 不用 Mica 时也把框架往客户区顶部扩展 `top_px`（标签栏的高度），那一条画成透明就露出标题栏颜色和按钮。
/// https://learn.microsoft.com/en-us/windows/win32/dwm/customframe
/// "For the extended frames to be visible, the regions underlying each of the extended frame's sides
///  must have pixel data with an alpha value of 0."
pub fn applyToWindow(hwnd: win32.HWND, p: *const Palette, mica: bool, top_px: i32) void {
    const use_dark: i32 = @intFromBool(p.dark); // BOOL
    _ = win32.DwmSetWindowAttribute(hwnd, win32.DWMWA_USE_IMMERSIVE_DARK_MODE, &use_dark, @sizeOf(i32));
    const caption: u32 = if (mica) win32.DWMWA_COLOR_DEFAULT else p.caption;
    _ = win32.DwmSetWindowAttribute(hwnd, win32.DWMWA_CAPTION_COLOR, &caption, @sizeOf(u32));
    const corner: u32 = win32.DWMWCP_ROUND;
    _ = win32.DwmSetWindowAttribute(hwnd, win32.DWMWA_WINDOW_CORNER_PREFERENCE, &corner, @sizeOf(u32));
    // 22621 以前没有这个属性，调用会失败，忽略即可（micaWanted 在那些系统上本来就是 false）
    const backdrop: u32 = if (mica) win32.DWMSBT_TABBEDWINDOW else win32.DWMSBT_AUTO;
    _ = win32.DwmSetWindowAttribute(hwnd, win32.DWMWA_SYSTEMBACKDROP_TYPE, &backdrop, @sizeOf(u32));
    const m: win32.MARGINS = if (mica)
        .{ .cxLeftWidth = -1, .cxRightWidth = -1, .cyTopHeight = -1, .cyBottomHeight = -1 }
    else
        .{ .cxLeftWidth = 0, .cxRightWidth = 0, .cyTopHeight = top_px, .cyBottomHeight = 0 };
    _ = win32.DwmExtendFrameIntoClientArea(hwnd, &m);
}

/// 要不要用 Mica：Windows 11 22621+（DWMWA_SYSTEMBACKDROP_TYPE 从这个版本才有）、
/// “设置 → 个性化 → 颜色 → 透明效果”开着（HKCU\...\Themes\Personalize\EnableTransparency，
/// 读不到按开着，和系统默认一样）、没开高对比度（高对比度下应该用用户选的纯色）。
pub fn micaWanted() bool {
    if (windowsBuild() < 22621) return false;
    var hc: win32.HIGHCONTRASTW = .{ .cbSize = @sizeOf(win32.HIGHCONTRASTW), .dwFlags = 0, .lpszDefaultScheme = null };
    if (win32.SystemParametersInfoW(win32.SPI_GETHIGHCONTRAST, @sizeOf(win32.HIGHCONTRASTW), &hc, 0).toBool() and
        hc.dwFlags & win32.HCF_HIGHCONTRASTON != 0) return false;
    const v = win32.readUserDword(
        L("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize"),
        L("EnableTransparency"),
    ) orelse 1;
    return v != 0;
}

/// 系统是否开着 ClearType。带 alpha 的渲染目标默认会把文字降成灰度抗锯齿，
/// Mica 打开时不透明的区域要手动设回 ClearType，但只在用户本来就开着 ClearType 时。
pub fn systemClearType() bool {
    var t: u32 = 0;
    if (!win32.SystemParametersInfoW(win32.SPI_GETFONTSMOOTHINGTYPE, 0, &t, 0).toBool()) return true;
    return t == win32.FE_FONTSMOOTHINGCLEARTYPE;
}

fn windowsBuild() u32 {
    var v: std.os.windows.RTL_OSVERSIONINFOW = undefined;
    v.dwOSVersionInfoSize = @sizeOf(std.os.windows.RTL_OSVERSIONINFOW);
    _ = std.os.windows.ntdll.RtlGetVersion(&v);
    return v.dwBuildNumber;
}
