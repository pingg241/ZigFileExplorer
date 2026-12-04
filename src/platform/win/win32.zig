//! Zig 标准库没有覆盖的 Win32 声明（user32 / kernel32 / shell32 / ole32）。
//! 每个常量和结构体都对照过 Zig 自带的 mingw-w64 头文件
//! （lib/libc/include/any-windows-any/winuser.h 等），没有凭记忆写。

const std = @import("std");
const windows = std.os.windows;

pub const BOOL = windows.BOOL;
pub const HWND = windows.HWND;
pub const HINSTANCE = windows.HINSTANCE;
pub const HMODULE = windows.HMODULE;
pub const HCURSOR = windows.HCURSOR;
pub const HICON = windows.HICON;
pub const HBRUSH = windows.HBRUSH;
pub const HMENU = windows.HMENU;
pub const HDC = windows.HDC;
pub const WPARAM = usize;
pub const LPARAM = isize;
pub const LRESULT = isize;
pub const HRESULT = i32;

pub const POINT = extern struct { x: i32, y: i32 };

pub const TRACKMOUSEEVENT = extern struct {
    cbSize: u32 = @sizeOf(TRACKMOUSEEVENT),
    dwFlags: u32,
    hwndTrack: HWND,
    dwHoverTime: u32 = 0,
};
pub const RECT = extern struct { left: i32, top: i32, right: i32, bottom: i32 };

pub const WNDPROC = *const fn (HWND, u32, WPARAM, LPARAM) callconv(.winapi) LRESULT;

pub const WNDCLASSEXW = extern struct {
    cbSize: u32 = @sizeOf(WNDCLASSEXW),
    style: u32,
    lpfnWndProc: WNDPROC,
    cbClsExtra: i32 = 0,
    cbWndExtra: i32 = 0,
    hInstance: HINSTANCE,
    hIcon: ?HICON = null,
    hCursor: ?HCURSOR = null,
    hbrBackground: ?HBRUSH = null,
    lpszMenuName: ?[*:0]const u16 = null,
    lpszClassName: [*:0]const u16,
    hIconSm: ?HICON = null,
};

pub const MSG = extern struct {
    hwnd: ?HWND,
    message: u32,
    wParam: WPARAM,
    lParam: LPARAM,
    time: u32,
    pt: POINT,
};

pub const PAINTSTRUCT = extern struct {
    hdc: ?HDC,
    fErase: BOOL,
    rcPaint: RECT,
    fRestore: BOOL,
    fIncUpdate: BOOL,
    rgbReserved: [32]u8,
};

pub const SYSTEMTIME = extern struct {
    wYear: u16,
    wMonth: u16,
    wDayOfWeek: u16,
    wDay: u16,
    wHour: u16,
    wMinute: u16,
    wSecond: u16,
    wMilliseconds: u16,
};

// ---- 常量（winuser.h）
pub const CS_VREDRAW = 0x0001;
pub const CS_HREDRAW = 0x0002;
pub const CS_DBLCLKS = 0x0008;
pub const WS_OVERLAPPEDWINDOW: u32 = 0x00000000 | 0x00C00000 | 0x00080000 | 0x00040000 | 0x00020000 | 0x00010000;
pub const CW_USEDEFAULT: i32 = @bitCast(@as(u32, 0x80000000));
pub const SW_SHOWDEFAULT = 10;
pub const SW_SHOWNORMAL = 1;
pub const GWLP_USERDATA = -21;
pub const IDC_ARROW: usize = 32512;
pub const IDC_HAND: usize = 32649;
pub const HTCLIENT = 1;
// winuser.h：自绘标题栏（标签页放进标题栏）用到的命中码和消息
pub const HTNOWHERE = 0;
pub const HTCAPTION = 2;
pub const HTMINBUTTON = 8;
pub const HTMAXBUTTON = 9;
pub const HTCLOSE = 20;
pub const WM_NCLBUTTONDOWN = 0x00A1;
pub const WM_NCLBUTTONUP = 0x00A2;
pub const SC_MINIMIZE = 0xF020;
pub const SC_MAXIMIZE = 0xF030;
pub const SC_CLOSE = 0xF060;
pub const SC_RESTORE = 0xF120;
pub const WM_SYSCOMMAND = 0x0112;
pub const HTTOP = 12;
pub const WM_NCCALCSIZE = 0x0083;
pub const WM_NCHITTEST = 0x0084;
pub const SM_CYFRAME = 33;
pub const SM_CXPADDEDBORDER = 92;
pub const SWP_NOSIZE = 0x0001;
pub const SWP_NOMOVE = 0x0002;
pub const SWP_FRAMECHANGED = 0x0020;
pub const NCCALCSIZE_PARAMS = extern struct { rgrc: [3]RECT, lppos: ?*anyopaque };
pub extern "user32" fn GetSystemMetricsForDpi(i32, u32) callconv(.winapi) i32;
pub extern "user32" fn IsZoomed(HWND) callconv(.winapi) BOOL;
pub const TME_LEAVE = 0x00000002;
pub const WHEEL_DELTA = 120;
pub const SPI_GETWHEELSCROLLLINES = 0x0068;
pub const SPI_GETWORKAREA = 0x0030;
pub const SWP_NOZORDER = 0x0004;
pub const SWP_NOACTIVATE = 0x0010;
pub const MB_OK = 0x00000000;
pub const MB_ICONERROR = 0x00000010;
pub const MK_CONTROL = 0x0008;

pub const WM_CREATE = 0x0001;
pub const WM_DESTROY = 0x0002;
pub const WM_SIZE = 0x0005;
pub const WM_SETFOCUS = 0x0007;
pub const WM_KILLFOCUS = 0x0008;
pub const WM_SETTINGCHANGE = 0x001A; // = WM_WININICHANGE
pub const WM_TIMECHANGE = 0x001E;
pub const WM_SETCURSOR = 0x0020;
pub const WM_PAINT = 0x000F;
pub const WM_ERASEBKGND = 0x0014;
pub const WM_NCCREATE = 0x0081;
pub const WM_KEYDOWN = 0x0100;
pub const WM_CHAR = 0x0102;
pub const WM_SYSKEYDOWN = 0x0104;
pub const WM_KEYUP = 0x0101;
pub const WM_SYSCHAR = 0x0106;
pub const WM_MOUSEMOVE = 0x0200;
pub const WM_LBUTTONDOWN = 0x0201;
pub const WM_LBUTTONUP = 0x0202;
pub const WM_LBUTTONDBLCLK = 0x0203;
pub const WM_MOUSEWHEEL = 0x020A;
pub const WM_XBUTTONUP = 0x020C;
pub const WM_XBUTTONDOWN = 0x020B;
pub const WM_MOUSEHWHEEL = 0x020E;
pub const WM_CAPTURECHANGED = 0x0215;
pub const WM_MOUSELEAVE = 0x02A3;
pub const WM_THEMECHANGED = 0x031A;
pub const WM_DPICHANGED = 0x02E0;
pub const WM_APP = 0x8000;
pub const WM_GETOBJECT = 0x003D;
pub const WM_ACTIVATEAPP = 0x001C;

pub const XBUTTON1 = 0x0001;
pub const XBUTTON2 = 0x0002;

pub const VK_BACK = 0x08;
pub const VK_TAB = 0x09;
pub const VK_SPACE = 0x20;
pub const VK_OEM_5 = 0xDC; // 美式键盘的 \ |
pub const VK_RETURN = 0x0D;
pub const VK_CONTROL = 0x11;
pub const VK_MENU = 0x12;
pub const VK_ESCAPE = 0x1B;
pub const VK_PRIOR = 0x21;
pub const VK_NEXT = 0x22;
pub const VK_END = 0x23;
pub const VK_HOME = 0x24;
pub const VK_LEFT = 0x25;
pub const VK_UP = 0x26;
pub const VK_RIGHT = 0x27;
pub const VK_DOWN = 0x28;
pub const VK_F5 = 0x74;
pub const VK_F6 = 0x75;

/// DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 = ((DPI_AWARENESS_CONTEXT)-4)
pub const DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2: *anyopaque = @ptrFromInt(@as(usize, @bitCast(@as(isize, -4))));

// objbase.h
pub const COINIT_APARTMENTTHREADED = 0x2;
pub const COINIT_DISABLE_OLE1DDE = 0x4;

// ---- user32
pub extern "user32" fn RegisterClassExW(*const WNDCLASSEXW) callconv(.winapi) u16;
pub extern "user32" fn CreateWindowExW(
    dwExStyle: u32,
    lpClassName: [*:0]const u16,
    lpWindowName: [*:0]const u16,
    dwStyle: u32,
    x: i32,
    y: i32,
    nWidth: i32,
    nHeight: i32,
    hWndParent: ?HWND,
    hMenu: ?HMENU,
    hInstance: ?HINSTANCE,
    lpParam: ?*anyopaque,
) callconv(.winapi) ?HWND;
pub extern "user32" fn DefWindowProcW(HWND, u32, WPARAM, LPARAM) callconv(.winapi) LRESULT;
pub extern "user32" fn GetMessageW(*MSG, ?HWND, u32, u32) callconv(.winapi) BOOL;
pub extern "user32" fn TranslateMessage(*const MSG) callconv(.winapi) BOOL;
pub extern "user32" fn DispatchMessageW(*const MSG) callconv(.winapi) LRESULT;
pub extern "user32" fn PostQuitMessage(i32) callconv(.winapi) void;
pub extern "user32" fn PostMessageW(?HWND, u32, WPARAM, LPARAM) callconv(.winapi) BOOL;
pub extern "user32" fn ShowWindow(HWND, i32) callconv(.winapi) BOOL;
pub extern "user32" fn DestroyWindow(HWND) callconv(.winapi) BOOL;
pub extern "user32" fn InvalidateRect(HWND, ?*const RECT, BOOL) callconv(.winapi) BOOL;
pub extern "user32" fn BeginPaint(HWND, *PAINTSTRUCT) callconv(.winapi) ?HDC;
pub extern "user32" fn EndPaint(HWND, *const PAINTSTRUCT) callconv(.winapi) BOOL;
pub extern "user32" fn GetClientRect(HWND, *RECT) callconv(.winapi) BOOL;
pub extern "user32" fn LoadCursorW(?HINSTANCE, usize) callconv(.winapi) ?HCURSOR;
pub extern "user32" fn SetWindowLongPtrW(HWND, i32, isize) callconv(.winapi) isize;
pub extern "user32" fn GetWindowLongPtrW(HWND, i32) callconv(.winapi) isize;
pub extern "user32" fn SetWindowTextW(HWND, [*:0]const u16) callconv(.winapi) BOOL;
pub extern "user32" fn SetWindowPos(HWND, ?HWND, i32, i32, i32, i32, u32) callconv(.winapi) BOOL;
pub extern "user32" fn GetDpiForWindow(HWND) callconv(.winapi) u32;
pub extern "user32" fn SetProcessDpiAwarenessContext(*anyopaque) callconv(.winapi) BOOL;
pub extern "user32" fn SystemParametersInfoW(u32, u32, ?*anyopaque, u32) callconv(.winapi) BOOL;
pub extern "user32" fn GetKeyState(i32) callconv(.winapi) i16;
pub extern "user32" fn GetMessageTime() callconv(.winapi) i32;
pub extern "user32" fn UpdateWindow(HWND) callconv(.winapi) BOOL;
pub extern "user32" fn TrackMouseEvent(*TRACKMOUSEEVENT) callconv(.winapi) BOOL;
pub extern "user32" fn SetCapture(HWND) callconv(.winapi) ?HWND;
pub extern "user32" fn ReleaseCapture() callconv(.winapi) BOOL;
pub extern "user32" fn GetCapture() callconv(.winapi) ?HWND;
pub extern "user32" fn GetSystemMetrics(i32) callconv(.winapi) i32;
pub const SM_CXICON = 11; // winuser.h
pub const WM_SETICON = 0x0080;
pub const ICON_SMALL = 0;
pub const ICON_BIG = 1;
pub extern "user32" fn GetDpiForSystem() callconv(.winapi) u32;
pub const SM_CXSMICON = 49;
pub const IMAGE_ICON = 1;
pub const LR_DEFAULTCOLOR = 0;
pub extern "user32" fn LoadImageW(?HINSTANCE, usize, u32, i32, i32, u32) callconv(.winapi) ?*anyopaque;
/// 程序自己的图标（res/zfe.rc 里资源号 1），按 SM_CXICON / SM_CXSMICON 取最合适的那一档。
pub fn appIcon(hinst: HINSTANCE, metric: i32, dpi: u32) ?HICON {
    const px = GetSystemMetricsForDpi(metric, dpi);
    return @ptrCast(LoadImageW(hinst, 1, IMAGE_ICON, px, px, LR_DEFAULTCOLOR));
}
pub extern "user32" fn ScreenToClient(HWND, *POINT) callconv(.winapi) BOOL;
/// winuser.h：拖动开始前鼠标要移动的距离（像素）
pub const SM_CXDRAG = 68;
pub const SM_CYDRAG = 69;
pub extern "user32" fn SetCursor(?HCURSOR) callconv(.winapi) ?HCURSOR;
pub extern "user32" fn MessageBoxW(?HWND, [*:0]const u16, [*:0]const u16, u32) callconv(.winapi) i32;

// ---- kernel32
pub extern "kernel32" fn GetModuleHandleW(?[*:0]const u16) callconv(.winapi) ?HMODULE;
pub extern "kernel32" fn GetLogicalDrives() callconv(.winapi) u32;
pub extern "kernel32" fn FileTimeToSystemTime(*const windows.FILETIME, *SYSTEMTIME) callconv(.winapi) BOOL;
pub extern "kernel32" fn SystemTimeToTzSpecificLocalTime(?*const anyopaque, *const SYSTEMTIME, *SYSTEMTIME) callconv(.winapi) BOOL;

// ---- shell32：打开文件时复用系统的文件关联（这正是 Shell 擅长且没有更快替代的部分）
pub extern "shell32" fn ShellExecuteW(
    hwnd: ?HWND,
    lpOperation: ?[*:0]const u16,
    lpFile: [*:0]const u16,
    lpParameters: ?[*:0]const u16,
    lpDirectory: ?[*:0]const u16,
    nShowCmd: i32,
) callconv(.winapi) ?HINSTANCE;

pub const PROCESS_INFORMATION = extern struct { hProcess: windows.HANDLE, hThread: windows.HANDLE, dwProcessId: u32, dwThreadId: u32 };
pub extern "kernel32" fn CreateProcessW(?[*:0]const u16, [*:0]u16, ?*anyopaque, ?*anyopaque, BOOL, u32, ?*anyopaque, ?[*:0]const u16, *windows.STARTUPINFOW, *PROCESS_INFORMATION) callconv(.winapi) BOOL;
/// processthreadsapi.h：STARTUPINFO 的 dwX、dwY 有效（新进程第一次用 CW_USEDEFAULT 建重叠窗口时用这个位置）
pub const STARTF_USEPOSITION: u32 = 0x00000004;

// ---- ole32
pub extern "ole32" fn CoInitializeEx(?*anyopaque, u32) callconv(.winapi) HRESULT;

// ---- 小工具

pub inline fn loword(x: anytype) u16 {
    return @truncate(@as(usize, @bitCast(x)));
}
pub inline fn hiword(x: anytype) u16 {
    return @truncate(@as(usize, @bitCast(x)) >> 16);
}
/// GET_X_LPARAM / GET_Y_LPARAM：带符号（多显示器时坐标可能为负）。
pub inline fn xParam(l: LPARAM) i32 {
    return @as(i16, @bitCast(loword(l)));
}
pub inline fn yParam(l: LPARAM) i32 {
    return @as(i16, @bitCast(hiword(l)));
}

/// FILETIME 刻度 → 本地时间（考虑该日期当时的夏令时规则）。
/// 本地时间相对 UTC 的偏移（100ns 刻度，本地 = UTC + 偏移），按 15 分钟一档缓存。
///
/// SystemTimeToTzSpecificLocalTime 每次都要取一遍当前时区和它的夏令时规则，详细信息视图每画一行就调一次，
/// 滚动大文件夹时这是每帧最贵的一步。偏移只在夏令时切换时变，而切换时刻都落在整刻钟上
/// （包括 +5:45、+8:45 这类时区），所以同一个 15 分钟档里的偏移一定相同。
/// 时区或系统时间变了（WM_TIMECHANGE / WM_SETTINGCHANGE）调 resetLocalBias。每个线程一份缓存，不用加锁。
pub fn localBias(ft: i64) ?i64 {
    const quarter: i64 = 15 * 60 * 10_000_000;
    const gen = tz_gen.load(.acquire);
    if (tz_seen != gen) {
        tz_slots = @splat(.{});
        tz_seen = gen;
    }
    const bucket = @divFloor(ft, quarter);
    const slot = &tz_slots[@intCast(@mod(bucket, tz_slots.len))];
    if (slot.bucket != bucket) {
        const start = bucket * quarter;
        if (start < 0) return null;
        const st = fileTimeToLocal(start) orelse return null;
        var lf: windows.FILETIME = undefined;
        if (!SystemTimeToFileTime(&st, &lf).toBool()) return null;
        const local: i64 = @bitCast(@as(u64, lf.dwHighDateTime) << 32 | lf.dwLowDateTime);
        slot.* = .{ .bucket = bucket, .bias = local - start };
    }
    return slot.bias;
}

pub fn resetLocalBias() void {
    _ = tz_gen.fetchAdd(1, .release);
}

const TzSlot = struct { bucket: i64 = std.math.minInt(i64), bias: i64 = 0 };
var tz_gen: std.atomic.Value(u32) = .init(0);
threadlocal var tz_seen: u32 = 0;
threadlocal var tz_slots: [256]TzSlot = @splat(.{});

pub fn fileTimeToLocal(ft: i64) ?SYSTEMTIME {
    const u: u64 = @bitCast(ft);
    const f: windows.FILETIME = .{ .dwLowDateTime = @truncate(u), .dwHighDateTime = @truncate(u >> 32) };
    var utc: SYSTEMTIME = undefined;
    var local: SYSTEMTIME = undefined;
    if (!FileTimeToSystemTime(&f, &utc).toBool()) return null;
    if (!SystemTimeToTzSpecificLocalTime(null, &utc, &local).toBool()) return null;
    return local;
}

// winnls.h
pub const LOCALE_NAME_MAX_LENGTH = 85;
pub extern "kernel32" fn GetUserDefaultLocaleName([*]u16, i32) callconv(.winapi) i32;
pub extern "kernel32" fn GetLocaleInfoEx(?[*:0]const u16, u32, ?[*]u16, i32) callconv(.winapi) i32;
pub extern "user32" fn GetDesktopWindow() callconv(.winapi) ?HWND;
pub extern "kernel32" fn FormatMessageW(flags: u32, source: ?*const anyopaque, id: u32, lang: u32, buf: [*]u16, size: u32, args: ?*anyopaque) callconv(.winapi) u32;
pub const FORMAT_MESSAGE_IGNORE_INSERTS: u32 = 0x00000200;
pub const FORMAT_MESSAGE_FROM_SYSTEM: u32 = 0x00001000;

/// CREATESTRUCTW 的第一个字段 lpCreateParams（winuser.h tagCREATESTRUCTW）。
pub const CREATESTRUCTW_head = extern struct { lpCreateParams: ?*anyopaque };

// ---- DWM（dwmapi.h）。属性号对照 mingw-w64 头文件的枚举顺序和 MS 文档：
// https://learn.microsoft.com/en-us/windows/win32/api/dwmapi/ne-dwmapi-dwmwindowattribute
pub const DWMWA_USE_IMMERSIVE_DARK_MODE = 20; // Windows 11 22000+
pub const DWMWA_WINDOW_CORNER_PREFERENCE = 33; // 22000+
pub const DWMWA_CAPTION_COLOR = 35; // 22000+，COLORREF
pub const DWMWA_TEXT_COLOR = 36; // 22000+，COLORREF
pub const DWMWA_SYSTEMBACKDROP_TYPE = 38; // 22621+
pub const DWMWCP_ROUND = 2;
pub const DWMSBT_AUTO = 0;
pub const DWMSBT_MAINWINDOW = 2; // Mica
pub const DWMSBT_TABBEDWINDOW = 4; // Mica Alt（带标签页的标题栏用）
pub const DWMWA_COLOR_DEFAULT: u32 = 0xFFFFFFFF;
/// uxtheme.h _MARGINS
pub const MARGINS = extern struct { cxLeftWidth: i32, cxRightWidth: i32, cyTopHeight: i32, cyBottomHeight: i32 };
pub extern "dwmapi" fn DwmExtendFrameIntoClientArea(HWND, *const MARGINS) callconv(.winapi) HRESULT;
pub const WM_DWMCOMPOSITIONCHANGED = 0x031E;
/// winuser.h tagHIGHCONTRASTW
pub const HIGHCONTRASTW = extern struct { cbSize: u32, dwFlags: u32, lpszDefaultScheme: ?[*:0]u16 };
pub const SPI_GETHIGHCONTRAST = 0x0042;
pub const HCF_HIGHCONTRASTON = 0x00000001;
pub const SPI_GETFONTSMOOTHINGTYPE = 0x200A;
pub const FE_FONTSMOOTHINGCLEARTYPE = 0x0002;
pub extern "dwmapi" fn DwmSetWindowAttribute(HWND, u32, *const anyopaque, u32) callconv(.winapi) HRESULT;
pub extern "dwmapi" fn DwmGetWindowAttribute(HWND, u32, *anyopaque, u32) callconv(.winapi) HRESULT;
/// dwmapi.h DWMWINDOWATTRIBUTE（从 1 数起第 14 个）：被隐藏（“cloaked”，比如后台的 UWP 窗口）时非 0
pub const DWMWA_CLOAKED: u32 = 14;
/// 第 5 个：标题栏按钮（最小化 / 最大化 / 关闭）在窗口坐标里的范围，RECT
pub const DWMWA_CAPTION_BUTTON_BOUNDS: u32 = 5;
/// 扩展了框架时，标题栏按钮的命中和悬停交给 DWM（返回非 0 表示已处理）
pub extern "dwmapi" fn DwmDefWindowProc(HWND, u32, WPARAM, LPARAM, *LRESULT) callconv(.winapi) BOOL;

/// COLORREF 是 0x00BBGGRR。
pub fn colorref(comptime rgb: u24) u32 {
    return ((rgb & 0xFF) << 16) | (rgb & 0xFF00) | (rgb >> 16);
}

// ---- 注册表（winreg.h）
pub const HKEY = *opaque {};
pub const HKEY_CURRENT_USER: HKEY = @ptrFromInt(0x80000001);
pub const RRF_RT_REG_DWORD = 0x00000010;
pub const HKEY_CLASSES_ROOT: HKEY = @ptrFromInt(0x80000000);
pub const RRF_RT_REG_SZ = 0x00000002;
pub const RRF_RT_ANY = 0x0000ffff;
pub const REG_DWORD = 4;
pub const REG_BINARY = 3; // winnt.h
pub const RRF_RT_REG_BINARY = 0x00000008; // winreg.h
pub const KEY_QUERY_VALUE = 0x0001;
pub extern "advapi32" fn RegOpenKeyExW(HKEY, ?[*:0]const u16, u32, u32, *?HKEY) callconv(.winapi) i32;
pub extern "advapi32" fn RegCloseKey(HKEY) callconv(.winapi) i32;
pub extern "advapi32" fn RegSetKeyValueW(HKEY, ?[*:0]const u16, ?[*:0]const u16, u32, ?*const anyopaque, u32) callconv(.winapi) i32;
pub extern "advapi32" fn RegGetValueW(HKEY, ?[*:0]const u16, ?[*:0]const u16, u32, ?*u32, ?*anyopaque, ?*u32) callconv(.winapi) i32;

/// 读一个 HKCU 下的 DWORD 值；不存在时返回 null。
pub fn readUserDword(subkey: [*:0]const u16, value: [*:0]const u16) ?u32 {
    var data: u32 = 0;
    var cb: u32 = @sizeOf(u32);
    if (RegGetValueW(HKEY_CURRENT_USER, subkey, value, RRF_RT_REG_DWORD, null, &data, &cb) != 0) return null;
    return data;
}

comptime {
    std.debug.assert(colorref(0x112233) == 0x00332211);
}

// ---- 同步原语（synchapi.h）。std.Thread 在 0.17 里不再提供 Mutex/Condition（移到了需要 Io 实例的 std.Io），
// 后台工作线程直接用系统的 SRW 锁和条件变量：都是用户态快速路径，不进内核。
pub const SRWLOCK = extern struct { ptr: ?*anyopaque = null };
pub const CONDITION_VARIABLE = extern struct { ptr: ?*anyopaque = null };
pub const INFINITE: u32 = 0xFFFFFFFF;
pub extern "kernel32" fn AcquireSRWLockExclusive(*SRWLOCK) callconv(.winapi) void;
/// fileapi.h；FILETIME 是两个 DWORD，所以整个结构 4 字节对齐、52 字节
pub const BY_HANDLE_FILE_INFORMATION = extern struct {
    attrs: u32,
    creation: [2]u32,
    last_access: [2]u32,
    last_write: [2]u32,
    volume_serial: u32,
    size_high: u32,
    size_low: u32,
    links: u32,
    index_high: u32,
    index_low: u32,
};
comptime {
    std.debug.assert(@sizeOf(BY_HANDLE_FILE_INFORMATION) == 52);
}
pub extern "kernel32" fn GetFileInformationByHandle(windows.HANDLE, *BY_HANDLE_FILE_INFORMATION) callconv(.winapi) BOOL;
pub extern "kernel32" fn SetThreadPriority(windows.HANDLE, i32) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetCurrentThread() callconv(.winapi) windows.HANDLE;
pub extern "kernel32" fn AcquireSRWLockShared(*SRWLOCK) callconv(.winapi) void;
pub extern "kernel32" fn ReleaseSRWLockShared(*SRWLOCK) callconv(.winapi) void;
pub extern "kernel32" fn ReleaseSRWLockExclusive(*SRWLOCK) callconv(.winapi) void;
pub extern "kernel32" fn SleepConditionVariableSRW(*CONDITION_VARIABLE, *SRWLOCK, u32, u32) callconv(.winapi) BOOL;
pub extern "kernel32" fn WakeConditionVariable(*CONDITION_VARIABLE) callconv(.winapi) void;
pub extern "kernel32" fn WakeAllConditionVariable(*CONDITION_VARIABLE) callconv(.winapi) void;
pub extern "kernel32" fn Sleep(u32) callconv(.winapi) void;

// ---- 传统 Win32 文件 API（fileapi.h / minwinbase.h）：只用于基准对比，看看自己用 NT API 写的版本到底快不快。
pub const WIN32_FIND_DATAW = extern struct {
    dwFileAttributes: u32,
    ftCreationTime: windows.FILETIME,
    ftLastAccessTime: windows.FILETIME,
    ftLastWriteTime: windows.FILETIME,
    nFileSizeHigh: u32,
    nFileSizeLow: u32,
    dwReserved0: u32,
    dwReserved1: u32,
    cFileName: [260]u16,
    cAlternateFileName: [14]u16,
};
pub const FindExInfoStandard = 0;
pub const FindExInfoBasic = 1;
pub const FindExSearchNameMatch = 0;
pub const FIND_FIRST_EX_LARGE_FETCH = 0x2;
pub const INVALID_HANDLE_VALUE: windows.HANDLE = @ptrFromInt(std.math.maxInt(usize));
pub const GENERIC_WRITE: u32 = 0x40000000;
pub const CREATE_NEW = 1;
pub const FILE_ATTRIBUTE_NORMAL = 0x80;
pub const FILE_ATTRIBUTE_READONLY = 0x1;
pub extern "kernel32" fn FindFirstFileW([*:0]const u16, *WIN32_FIND_DATAW) callconv(.winapi) windows.HANDLE;
pub extern "kernel32" fn FindFirstFileExW([*:0]const u16, u32, *WIN32_FIND_DATAW, u32, ?*anyopaque, u32) callconv(.winapi) windows.HANDLE;
pub extern "kernel32" fn FindNextFileW(windows.HANDLE, *WIN32_FIND_DATAW) callconv(.winapi) BOOL;
pub extern "kernel32" fn FindClose(windows.HANDLE) callconv(.winapi) BOOL;
pub extern "kernel32" fn DeleteFileW([*:0]const u16) callconv(.winapi) BOOL;
pub extern "kernel32" fn RemoveDirectoryW([*:0]const u16) callconv(.winapi) BOOL;
pub extern "kernel32" fn CreateDirectoryW([*:0]const u16, ?*anyopaque) callconv(.winapi) BOOL;
pub extern "kernel32" fn SetFileAttributesW([*:0]const u16, u32) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetFileAttributesW([*:0]const u16) callconv(.winapi) u32;
pub extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, ?windows.HANDLE) callconv(.winapi) windows.HANDLE;
pub extern "kernel32" fn WriteFile(windows.HANDLE, [*]const u8, u32, ?*u32, ?*anyopaque) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetTempPathW(u32, [*]u16) callconv(.winapi) u32;
// stringapiset.h：系统 ANSI 代码页 → UTF-16（预览不带 BOM、又不是 UTF-8 的文本）
pub const CP_ACP = 0;
pub extern "kernel32" fn MultiByteToWideChar(u32, u32, [*]const u8, i32, ?[*]u16, i32) callconv(.winapi) i32;
pub extern "kernel32" fn GetFileSizeEx(windows.HANDLE, *i64) callconv(.winapi) BOOL;
pub extern "kernel32" fn ReadFile(windows.HANDLE, [*]u8, u32, ?*u32, ?*anyopaque) callconv(.winapi) BOOL;
pub extern "ntdll" fn RtlNtStatusToDosError(windows.NTSTATUS) callconv(.winapi) u32;
// ---- 剪贴板（粘贴时读 CF_HDROP 和 "Preferred DropEffect"）
pub const CF_HDROP = 15;
pub const DROPEFFECT_MOVE = 2;
pub extern "user32" fn OpenClipboard(?HWND) callconv(.winapi) BOOL;
pub extern "user32" fn CloseClipboard() callconv(.winapi) BOOL;
pub extern "user32" fn GetClipboardSequenceNumber() callconv(.winapi) u32;
pub extern "user32" fn GetClipboardData(u32) callconv(.winapi) ?windows.HANDLE;
pub extern "user32" fn IsClipboardFormatAvailable(u32) callconv(.winapi) BOOL;
pub extern "user32" fn RegisterClipboardFormatW([*:0]const u16) callconv(.winapi) u32;
pub extern "kernel32" fn GlobalLock(windows.HANDLE) callconv(.winapi) ?*anyopaque;
pub extern "kernel32" fn GlobalUnlock(windows.HANDLE) callconv(.winapi) BOOL;
pub extern "kernel32" fn CompareStringOrdinal([*]const u16, i32, [*]const u16, i32, BOOL) callconv(.winapi) i32;
pub extern "shell32" fn DragQueryFileW(windows.HANDLE, u32, ?[*]u16, u32) callconv(.winapi) u32;
// ---- 基准模式用：墙上时间和峰值内存
pub const WM_CLOSE = 0x0010;
pub extern "kernel32" fn GetSystemTimePreciseAsFileTime(*windows.FILETIME) callconv(.winapi) void;
pub extern "kernel32" fn GetCurrentProcess() callconv(.winapi) windows.HANDLE;
pub const PROCESS_MEMORY_COUNTERS = extern struct {
    cb: u32 = @sizeOf(PROCESS_MEMORY_COUNTERS),
    PageFaultCount: u32 = 0,
    PeakWorkingSetSize: usize = 0,
    WorkingSetSize: usize = 0,
    QuotaPeakPagedPoolUsage: usize = 0,
    QuotaPagedPoolUsage: usize = 0,
    QuotaPeakNonPagedPoolUsage: usize = 0,
    QuotaNonPagedPoolUsage: usize = 0,
    PagefileUsage: usize = 0,
    PeakPagefileUsage: usize = 0,
};
comptime {
    std.debug.assert(@sizeOf(PROCESS_MEMORY_COUNTERS) == 72);
}
pub extern "kernel32" fn K32GetProcessMemoryInfo(windows.HANDLE, *PROCESS_MEMORY_COUNTERS, u32) callconv(.winapi) BOOL;
pub extern "kernel32" fn CreateDirectoryExW([*:0]const u16, [*:0]const u16, ?*anyopaque) callconv(.winapi) BOOL;
pub const GENERIC_READ: u32 = 0x80000000;
pub const CREATE_ALWAYS = 2;
pub const FILE_FLAG_SEQUENTIAL_SCAN = 0x08000000;

// winbase.h：CopyFile2 / CopyFileExW。
// https://learn.microsoft.com/en-us/windows/win32/api/winbase/ns-winbase-copyfile2_extended_parameters
pub const COPYFILE2_EXTENDED_PARAMETERS = extern struct {
    dwSize: u32 = @sizeOf(COPYFILE2_EXTENDED_PARAMETERS),
    dwCopyFlags: u32 = 0,
    pfCancel: ?*BOOL = null,
    pProgressRoutine: ?*const anyopaque = null,
    pvCallbackContext: ?*anyopaque = null,
};
comptime {
    std.debug.assert(@sizeOf(COPYFILE2_EXTENDED_PARAMETERS) == 32);
}
pub const COPY_FILE_FAIL_IF_EXISTS = 0x00000001;
pub const COPY_FILE_DIRECTORY = 0x00000080;
pub const COPY_FILE_COPY_SYMLINK = 0x00000800;
pub const COPY_FILE_NO_BUFFERING = 0x00001000;
pub const COPY_FILE_OPEN_AND_COPY_REPARSE_POINT = 0x00200000;
pub extern "kernel32" fn CopyFile2([*:0]const u16, [*:0]const u16, ?*const COPYFILE2_EXTENDED_PARAMETERS) callconv(.winapi) i32;
pub extern "kernel32" fn CopyFileExW([*:0]const u16, [*:0]const u16, ?*const anyopaque, ?*anyopaque, ?*BOOL, u32) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
pub const INVALID_FILE_ATTRIBUTES: u32 = 0xFFFFFFFF;

// ---- ole32
pub const CLSCTX_INPROC_SERVER = 0x1;
pub extern "ole32" fn CoCreateInstance(*const windows.GUID, ?*anyopaque, u32, *const windows.GUID, *?*anyopaque) callconv(.winapi) HRESULT;
pub extern "ole32" fn CoTaskMemFree(?*anyopaque) callconv(.winapi) void;
pub extern "ole32" fn OleInitialize(?*anyopaque) callconv(.winapi) HRESULT;
/// 把我们放到剪贴板上的数据对象渲染成普通剪贴板数据，退出后仍能粘贴
pub extern "ole32" fn OleFlushClipboard() callconv(.winapi) HRESULT;
pub extern "ole32" fn CoUninitialize() callconv(.winapi) void;

// ---- 菜单（winuser.h）
pub const TPM_RIGHTBUTTON = 0x0002;
pub const TPM_RETURNCMD = 0x0100;
pub extern "user32" fn CreatePopupMenu() callconv(.winapi) ?HMENU;
pub extern "user32" fn DestroyMenu(HMENU) callconv(.winapi) BOOL;
pub extern "user32" fn TrackPopupMenuEx(HMENU, u32, i32, i32, HWND, ?*anyopaque) callconv(.winapi) i32;
pub extern "user32" fn GetCursorPos(*POINT) callconv(.winapi) BOOL;
pub extern "user32" fn ClientToScreen(HWND, *POINT) callconv(.winapi) BOOL;
pub const WM_DRAWITEM = 0x002B;
pub const WM_MEASUREITEM = 0x002C;
pub const WM_CONTEXTMENU = 0x007B;
pub const WM_INITMENUPOPUP = 0x0117;
pub const WM_MENUCHAR = 0x0120;
pub const WM_RBUTTONDOWN = 0x0204;
pub const WM_RBUTTONUP = 0x0205;
pub const WM_MBUTTONDOWN = 0x0207;
pub const WM_TIMER = 0x0113;
pub const WM_SETFONT = 0x0030;
pub const WM_GETDLGCODE = 0x0087;
pub const WM_CTLCOLOREDIT = 0x0133;
pub const EM_SETSEL = 0x00B1;
pub const EM_LIMITTEXT = 0x00C5;
pub const DLGC_WANTALLKEYS = 0x0004;
pub const VK_SHIFT = 0x10;
pub const VK_DELETE = 0x2E;
pub const VK_APPS = 0x5D;
pub const VK_F2 = 0x71;
pub const VK_F10 = 0x79;
pub const WS_CHILD: u32 = 0x40000000;
pub const WS_VISIBLE: u32 = 0x10000000;
pub const WS_BORDER: u32 = 0x00800000;
pub const WS_CLIPCHILDREN: u32 = 0x02000000;
pub const ES_AUTOHSCROLL: u32 = 0x0080;
pub const GWLP_WNDPROC = -4;
pub const MB_YESNO = 0x00000004;
pub const MB_YESNOCANCEL = 0x00000003;
pub const IDCANCEL = 2;
pub const MB_ICONWARNING = 0x00000030;
pub const MB_DEFBUTTON2 = 0x00000100;
pub const IDYES = 6;
pub extern "user32" fn SetTimer(?HWND, usize, u32, ?*anyopaque) callconv(.winapi) usize;
pub extern "user32" fn KillTimer(?HWND, usize) callconv(.winapi) BOOL;
pub extern "user32" fn SendMessageW(HWND, u32, WPARAM, LPARAM) callconv(.winapi) LRESULT;
pub extern "user32" fn CallWindowProcW(WNDPROC, HWND, u32, WPARAM, LPARAM) callconv(.winapi) LRESULT;
pub extern "user32" fn SetFocus(?HWND) callconv(.winapi) ?HWND;
pub extern "user32" fn GetFocus() callconv(.winapi) ?HWND;
pub extern "user32" fn GetWindowTextW(HWND, [*]u16, i32) callconv(.winapi) i32;
// 预览处理程序宿主线程：线程消息队列
pub const WM_QUIT = 0x0012;
pub const PM_NOREMOVE = 0;
pub const SW_HIDE = 0;
pub const SW_SHOWNA = 8;
pub const SW_SHOW = 5; // winuser.h
pub const SW_RESTORE = 9;
pub const STARTF_USESHOWWINDOW: u32 = 0x00000001; // winbase.h
pub extern "kernel32" fn GetStartupInfoW(*windows.STARTUPINFOW) callconv(.winapi) void;
pub extern "user32" fn PostThreadMessageW(u32, u32, WPARAM, LPARAM) callconv(.winapi) BOOL;
pub extern "user32" fn PeekMessageW(*MSG, ?HWND, u32, u32, u32) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetCurrentThreadId() callconv(.winapi) u32;
pub extern "user32" fn FillRect(HDC, *const RECT, HBRUSH) callconv(.winapi) i32;
pub extern "user32" fn MoveWindow(HWND, i32, i32, i32, i32, BOOL) callconv(.winapi) BOOL;
pub extern "user32" fn GetParent(HWND) callconv(.winapi) ?HWND;

// ---- GDI：只给原生编辑框（重命名）配字体和颜色
pub const HFONT = *opaque {};
pub const HGDIOBJ = *anyopaque;
pub extern "gdi32" fn CreateFontW(i32, i32, i32, i32, i32, u32, u32, u32, u32, u32, u32, u32, u32, [*:0]const u16) callconv(.winapi) ?HFONT;
pub extern "gdi32" fn DeleteObject(HGDIOBJ) callconv(.winapi) BOOL;
pub extern "gdi32" fn CreateSolidBrush(u32) callconv(.winapi) ?HBRUSH;
pub extern "gdi32" fn SetTextColor(HDC, u32) callconv(.winapi) u32;
pub extern "gdi32" fn SetBkColor(HDC, u32) callconv(.winapi) u32;
pub const FW_NORMAL = 400;
pub const DEFAULT_CHARSET = 1;
pub const CLEARTYPE_QUALITY = 5;

// ---- 目录变化通知（ReadDirectoryChangesW，重叠 I/O）
pub const OVERLAPPED = extern struct {
    Internal: usize = 0,
    InternalHigh: usize = 0,
    Offset: u32 = 0,
    OffsetHigh: u32 = 0,
    hEvent: ?windows.HANDLE = null,
};
pub const FILE_LIST_DIRECTORY = 0x0001;
pub const FILE_SHARE_ALL = 0x7;
pub const OPEN_EXISTING = 3;
pub const FILE_FLAG_BACKUP_SEMANTICS = 0x02000000;
pub const FILE_FLAG_OVERLAPPED = 0x40000000;
pub const FILE_NOTIFY_CHANGE_FILE_NAME = 0x1;
pub const FILE_NOTIFY_CHANGE_DIR_NAME = 0x2;
pub const FILE_NOTIFY_CHANGE_ATTRIBUTES = 0x4;
pub const FILE_NOTIFY_CHANGE_SIZE = 0x8;
pub const FILE_NOTIFY_CHANGE_LAST_WRITE = 0x10;
pub const WAIT_OBJECT_0 = 0;
pub extern "kernel32" fn ReadDirectoryChangesW(windows.HANDLE, *anyopaque, u32, BOOL, u32, ?*u32, ?*OVERLAPPED, ?*anyopaque) callconv(.winapi) BOOL;
pub extern "kernel32" fn CreateEventW(?*anyopaque, BOOL, BOOL, ?[*:0]const u16) callconv(.winapi) ?windows.HANDLE;
pub extern "kernel32" fn SetEvent(windows.HANDLE) callconv(.winapi) BOOL;
pub extern "kernel32" fn WaitForMultipleObjects(u32, [*]const windows.HANDLE, BOOL, u32) callconv(.winapi) u32;
pub extern "kernel32" fn GetOverlappedResult(windows.HANDLE, *OVERLAPPED, *u32, BOOL) callconv(.winapi) BOOL;
pub extern "kernel32" fn CancelIoEx(windows.HANDLE, ?*OVERLAPPED) callconv(.winapi) BOOL;
pub extern "kernel32" fn MoveFileExW([*:0]const u16, [*:0]const u16, u32) callconv(.winapi) BOOL;
pub const MOVEFILE_REPLACE_EXISTING: u32 = 0x00000001; // winbase.h
/// fileapi.h 的 WIN32_FILE_ATTRIBUTE_DATA（FILETIME 是两个 DWORD，按 4 字节对齐，共 36 字节）
pub const WIN32_FILE_ATTRIBUTE_DATA = extern struct {
    dwFileAttributes: u32,
    ftCreationTime: [2]u32,
    ftLastAccessTime: [2]u32,
    ftLastWriteTime: [2]u32,
    nFileSizeHigh: u32,
    nFileSizeLow: u32,
};
comptime {
    std.debug.assert(@sizeOf(WIN32_FILE_ATTRIBUTE_DATA) == 36);
}
pub const GetFileExInfoStandard = 0; // minwinbase.h GET_FILEEX_INFO_LEVELS
pub extern "kernel32" fn GetFileAttributesExW([*:0]const u16, u32, *WIN32_FILE_ATTRIBUTE_DATA) callconv(.winapi) BOOL;

// ---- 地址栏（面包屑、路径输入、子文件夹下拉菜单）
pub const VK_F4 = 0x73;
pub const MF_STRING = 0x0000;
pub const MF_GRAYED = 0x0001;
pub const MF_SEPARATOR = 0x0800;
pub const MF_DEFAULT = 0x1000; // winuser.h
pub const TPM_LEFTALIGN = 0x0000;
pub const TPM_TOPALIGN = 0x0000;
pub extern "user32" fn AppendMenuW(HMENU, u32, usize, ?[*:0]const u16) callconv(.winapi) BOOL;
pub extern "user32" fn GetWindowTextLengthW(HWND) callconv(.winapi) i32;
pub extern "kernel32" fn ExpandEnvironmentStringsW([*:0]const u16, ?[*]u16, u32) callconv(.winapi) u32;
pub extern "kernel32" fn GetFullPathNameW([*:0]const u16, u32, [*]u16, ?*?[*:0]u16) callconv(.winapi) u32;
/// shlwapi.h：给编辑框加系统的路径自动补全（下拉建议）。
pub const SHACF_FILESYS_DIRS = 0x00000020;
pub const SHACF_FILESYSTEM = 0x00000001;
pub extern "shlwapi" fn SHAutoComplete(HWND, u32) callconv(.winapi) i32;
pub const MF_CHECKED = 0x0008;
pub const FILE_ATTRIBUTE_DIRECTORY = 0x10;
pub const FILE_ATTRIBUTE_REPARSE_POINT = 0x400;

// ---- 导航窗格
pub const IDC_SIZEWE: usize = 32644;
pub const DRIVE_REMOVABLE = 2;
pub const DRIVE_FIXED = 3;
pub const DRIVE_REMOTE = 4;
pub const DRIVE_CDROM = 5;
pub extern "kernel32" fn GetDriveTypeW([*:0]const u16) callconv(.winapi) u32;
pub extern "kernel32" fn GetDiskFreeSpaceExW(root: [*:0]const u16, free_to_caller: ?*u64, total: ?*u64, total_free: ?*u64) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetVolumeInformationW(
    root: [*:0]const u16,
    name: ?[*]u16,
    name_len: u32,
    serial: ?*u32,
    max_component: ?*u32,
    fs_flags: ?*u32,
    fs_name: ?[*]u16,
    fs_name_len: u32,
) callconv(.winapi) BOOL;
pub extern "shell32" fn SHGetKnownFolderPath(*const windows.GUID, u32, ?windows.HANDLE, *?[*:0]u16) callconv(.winapi) HRESULT;
/// knownfolders.h
/// knownfolders.h：FOLDERID_Profile = {5E6C858F-0E22-4760-9AFE-EA3317B67173}（用户文件夹，C:\Users\名字）
pub const FOLDERID_Profile: windows.GUID = .{ .Data1 = 0x5e6c858f, .Data2 = 0x0e22, .Data3 = 0x4760, .Data4 = .{ 0x9a, 0xfe, 0xea, 0x33, 0x17, 0xb6, 0x71, 0x73 } };
pub const FOLDERID_Desktop: windows.GUID = .{ .Data1 = 0xb4bfcc3a, .Data2 = 0xdb2c, .Data3 = 0x424c, .Data4 = .{ 0xb0, 0x29, 0x7f, 0xe9, 0x9a, 0x87, 0xc6, 0x41 } };
pub const FOLDERID_Downloads: windows.GUID = .{ .Data1 = 0x374de290, .Data2 = 0x123f, .Data3 = 0x4565, .Data4 = .{ 0x91, 0x64, 0x39, 0xc4, 0x92, 0x5e, 0x46, 0x7b } };
pub const FOLDERID_Documents: windows.GUID = .{ .Data1 = 0xfdd39ad0, .Data2 = 0x238f, .Data3 = 0x46af, .Data4 = .{ 0xad, 0xb4, 0x6c, 0x85, 0x48, 0x03, 0x69, 0xc7 } };
pub const FOLDERID_Pictures: windows.GUID = .{ .Data1 = 0x33e28130, .Data2 = 0x4e1e, .Data3 = 0x4676, .Data4 = .{ 0x83, 0x5a, 0x98, 0x39, 0x5c, 0x3b, 0xc3, 0xbb } };
pub const FOLDERID_Music: windows.GUID = .{ .Data1 = 0x4bd8d571, .Data2 = 0x6d19, .Data3 = 0x48d3, .Data4 = .{ 0xbe, 0x97, 0x42, 0x22, 0x20, 0x08, 0x0e, 0x43 } };
pub const FOLDERID_Videos: windows.GUID = .{ .Data1 = 0x18989b1d, .Data2 = 0x99b5, .Data3 = 0x455b, .Data4 = .{ 0x84, 0x1c, 0xab, 0x7c, 0x74, 0xe4, 0xdd, 0xfc } };
pub const WM_MBUTTONUP = 0x0208;
pub extern "user32" fn EmptyClipboard() callconv(.winapi) BOOL;
pub extern "user32" fn SetClipboardData(u32, ?windows.HANDLE) callconv(.winapi) ?windows.HANDLE;
pub extern "kernel32" fn GlobalAlloc(u32, usize) callconv(.winapi) ?windows.HANDLE;
pub extern "kernel32" fn GlobalFree(windows.HANDLE) callconv(.winapi) ?windows.HANDLE;
pub extern "kernel32" fn GetModuleFileNameW(?HMODULE, [*]u16, u32) callconv(.winapi) u32;
pub const CF_UNICODETEXT = 13; // winuser.h
pub const GMEM_MOVEABLE = 0x0002; // winbase.h
pub extern "kernel32" fn GetVolumePathNameW([*:0]const u16, [*]u16, u32) callconv(.winapi) BOOL;

// ---- 系统图标（shellapi.h / commoncontrols.h / wingdi.h / winuser.h）
pub const SHFILEINFOW = extern struct {
    hIcon: ?HICON = null,
    iIcon: i32 = 0,
    dwAttributes: u32 = 0,
    szDisplayName: [260]u16 = undefined,
    szTypeName: [80]u16 = undefined,
};
pub const SHGFI_SMALLICON = 0x1;
pub const SHGFI_USEFILEATTRIBUTES = 0x10;
pub const SHGFI_SYSICONINDEX = 0x4000;
pub const SHIL_LARGE = 0; // 32×32（随系统 DPI 缩放）
pub const SHIL_SMALL = 1; // 16×16（随系统 DPI 缩放）
pub const SHIL_EXTRALARGE = 2; // 48×48
pub const SHIL_JUMBO = 4; // 256×256
pub const ILD_TRANSPARENT = 0x1;
pub const DI_NORMAL = 0x3;
pub const IID_IImageList: windows.GUID = .{
    .Data1 = 0x46eb5926,
    .Data2 = 0x582e,
    .Data3 = 0x4017,
    .Data4 = .{ 0x9f, 0xdf, 0xe8, 0x99, 0x8d, 0xaa, 0x09, 0x50 },
};
pub extern "shell32" fn SHGetFileInfoW(?[*:0]const u16, u32, ?*SHFILEINFOW, u32, u32) callconv(.winapi) usize;
pub extern "shell32" fn SHGetImageList(i32, *const windows.GUID, *?*anyopaque) callconv(.winapi) HRESULT;
pub extern "user32" fn DestroyIcon(HICON) callconv(.winapi) BOOL;
pub extern "user32" fn DrawIconEx(HDC, i32, i32, HICON, i32, i32, u32, ?HBRUSH, u32) callconv(.winapi) BOOL;

pub const BITMAPINFOHEADER = extern struct {
    biSize: u32 = @sizeOf(BITMAPINFOHEADER),
    biWidth: i32,
    biHeight: i32, // 负数表示自上而下
    biPlanes: u16 = 1,
    biBitCount: u16 = 32,
    biCompression: u32 = 0, // BI_RGB
    biSizeImage: u32 = 0,
    biXPelsPerMeter: i32 = 0,
    biYPelsPerMeter: i32 = 0,
    biClrUsed: u32 = 0,
    biClrImportant: u32 = 0,
};
pub const BITMAPINFO = extern struct {
    bmiHeader: BITMAPINFOHEADER,
    bmiColors: [1]u32 = .{0},
};
pub const DIB_RGB_COLORS = 0;
pub const HBITMAP = *opaque {};
pub extern "gdi32" fn CreateCompatibleDC(?HDC) callconv(.winapi) ?HDC;
pub extern "gdi32" fn DeleteDC(HDC) callconv(.winapi) BOOL;
pub extern "gdi32" fn SelectObject(HDC, HGDIOBJ) callconv(.winapi) ?HGDIOBJ;
pub extern "gdi32" fn CreateDIBSection(?HDC, *const BITMAPINFO, u32, *?*anyopaque, ?windows.HANDLE, u32) callconv(.winapi) ?HBITMAP;
pub extern "gdi32" fn GdiFlush() callconv(.winapi) BOOL;
pub const SHGFI_ICON = 0x100;
pub extern "kernel32" fn GetSystemDirectoryW([*]u16, u32) callconv(.winapi) u32;
pub extern "kernel32" fn GetLongPathNameW([*:0]const u16, [*]u16, u32) callconv(.winapi) u32;
pub const WM_COMMAND = 0x0111;
pub const EN_CHANGE = 0x0300;
pub const VK_F3 = 0x72;
/// wingdi.h 的 BITMAP（GetObjectW 填写）
pub const BITMAP = extern struct {
    bmType: i32 = 0,
    bmWidth: i32 = 0,
    bmHeight: i32 = 0,
    bmWidthBytes: i32 = 0,
    bmPlanes: u16 = 0,
    bmBitsPixel: u16 = 0,
    bmBits: ?*anyopaque = null,
};
pub extern "gdi32" fn GetObjectW(HGDIOBJ, i32, ?*anyopaque) callconv(.winapi) i32;
pub extern "gdi32" fn GetDIBits(HDC, HBITMAP, u32, u32, ?*anyopaque, *BITMAPINFO, u32) callconv(.winapi) i32;
pub extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
pub extern "kernel32" fn GetSystemTimeAsFileTime(*windows.FILETIME) callconv(.winapi) void;
pub extern "kernel32" fn SystemTimeToFileTime(*const SYSTEMTIME, *windows.FILETIME) callconv(.winapi) BOOL;

/// 现在（UTC 的 FILETIME 刻度）和本地时区偏移（本地 = UTC + 偏移），给搜索里的日期筛选用。
pub fn searchClock() struct { now: i64, bias: i64 } {
    var f: windows.FILETIME = undefined;
    GetSystemTimeAsFileTime(&f);
    const now: i64 = @bitCast(@as(u64, f.dwHighDateTime) << 32 | f.dwLowDateTime);
    const st = fileTimeToLocal(now) orelse return .{ .now = now, .bias = 0 };
    var lf: windows.FILETIME = undefined;
    if (!SystemTimeToFileTime(&st, &lf).toBool()) return .{ .now = now, .bias = 0 };
    const local: i64 = @bitCast(@as(u64, lf.dwHighDateTime) << 32 | lf.dwLowDateTime);
    return .{ .now = now, .bias = local - now };
}
pub extern "user32" fn GetMenuItemCount(HMENU) callconv(.winapi) i32;
pub extern "user32" fn GetMenuItemID(HMENU, i32) callconv(.winapi) u32;
pub extern "user32" fn InsertMenuW(HMENU, u32, usize, usize, ?[*:0]const u16) callconv(.winapi) BOOL;
pub extern "user32" fn GetSubMenu(HMENU, i32) callconv(.winapi) ?HMENU;
pub const MIIM_STRING = 0x40; // winuser.h
pub const MENUITEMINFOW = extern struct {
    cbSize: u32 = @sizeOf(MENUITEMINFOW),
    fMask: u32 = 0,
    fType: u32 = 0,
    fState: u32 = 0,
    wID: u32 = 0,
    hSubMenu: ?HMENU = null,
    hbmpChecked: ?*anyopaque = null,
    hbmpUnchecked: ?*anyopaque = null,
    dwItemData: usize = 0,
    dwTypeData: ?[*:0]u16 = null,
    cch: u32 = 0,
    hbmpItem: ?*anyopaque = null,
};
pub extern "user32" fn SetMenuItemInfoW(HMENU, u32, BOOL, *const MENUITEMINFOW) callconv(.winapi) BOOL;
pub extern "user32" fn DeleteMenu(HMENU, u32, u32) callconv(.winapi) BOOL;
pub extern "user32" fn SetMenuDefaultItem(HMENU, u32, u32) callconv(.winapi) BOOL;
pub extern "user32" fn GetMenuState(HMENU, u32, u32) callconv(.winapi) u32;
pub extern "user32" fn GetMenuStringW(HMENU, u32, [*]u16, i32, u32) callconv(.winapi) i32;
// winuser.h
pub const MF_POPUP = 0x0010;
pub const MF_BYPOSITION = 0x0400;
pub const MFT_RADIOCHECK = 0x0200;

// 拖标签页到另一个窗口（winuser.h）
pub const WM_COPYDATA = 0x004A;
pub const SMTO_ABORTIFHUNG = 0x0002;
pub const GA_ROOT = 2;
pub const COPYDATASTRUCT = extern struct { dwData: usize, cbData: u32, lpData: ?*const anyopaque };
pub extern "user32" fn WindowFromPoint(POINT) callconv(.winapi) ?HWND;
pub extern "user32" fn GetAncestor(HWND, u32) callconv(.winapi) ?HWND;
pub extern "user32" fn GetTopWindow(?HWND) callconv(.winapi) ?HWND;
pub extern "user32" fn GetWindow(HWND, u32) callconv(.winapi) ?HWND;
pub const GW_HWNDNEXT: u32 = 2; // winuser.h
pub extern "user32" fn IsWindowVisible(HWND) callconv(.winapi) BOOL;
pub extern "user32" fn IsIconic(HWND) callconv(.winapi) BOOL;
pub extern "user32" fn GetWindowRect(HWND, *RECT) callconv(.winapi) BOOL;
pub extern "user32" fn GetClassNameW(HWND, [*]u16, i32) callconv(.winapi) i32;
pub extern "user32" fn SendMessageTimeoutW(HWND, u32, WPARAM, LPARAM, u32, u32, ?*usize) callconv(.winapi) LRESULT;
pub extern "user32" fn SetForegroundWindow(HWND) callconv(.winapi) BOOL;
pub extern "user32" fn GetForegroundWindow() callconv(.winapi) ?HWND;

// 覆盖图标（shlobj.h）
pub const IDO_SHGIOI_LINK: i32 = 0x0ffffffe;
pub extern "shell32" fn SHGetIconOverlayIndexW(?[*:0]const u16, i32) callconv(.winapi) i32;
