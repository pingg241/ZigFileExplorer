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
pub const WM_SETCURSOR = 0x0020;
pub const WM_PAINT = 0x000F;
pub const WM_ERASEBKGND = 0x0014;
pub const WM_NCCREATE = 0x0081;
pub const WM_KEYDOWN = 0x0100;
pub const WM_CHAR = 0x0102;
pub const WM_SYSKEYDOWN = 0x0104;
pub const WM_MOUSEMOVE = 0x0200;
pub const WM_LBUTTONDOWN = 0x0201;
pub const WM_LBUTTONUP = 0x0202;
pub const WM_LBUTTONDBLCLK = 0x0203;
pub const WM_MOUSEWHEEL = 0x020A;
pub const WM_XBUTTONUP = 0x020C;
pub const WM_CAPTURECHANGED = 0x0215;
pub const WM_MOUSELEAVE = 0x02A3;
pub const WM_THEMECHANGED = 0x031A;
pub const WM_DPICHANGED = 0x02E0;
pub const WM_APP = 0x8000;

pub const XBUTTON1 = 0x0001;
pub const XBUTTON2 = 0x0002;

pub const VK_BACK = 0x08;
pub const VK_TAB = 0x09;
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
pub const DWMSBT_MAINWINDOW = 2; // Mica
pub extern "dwmapi" fn DwmSetWindowAttribute(HWND, u32, *const anyopaque, u32) callconv(.winapi) HRESULT;

/// COLORREF 是 0x00BBGGRR。
pub fn colorref(comptime rgb: u24) u32 {
    return ((rgb & 0xFF) << 16) | (rgb & 0xFF00) | (rgb >> 16);
}

// ---- 注册表（winreg.h）
pub const HKEY = *opaque {};
pub const HKEY_CURRENT_USER: HKEY = @ptrFromInt(0x80000001);
pub const RRF_RT_REG_DWORD = 0x00000010;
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
pub extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
pub const INVALID_FILE_ATTRIBUTES: u32 = 0xFFFFFFFF;

// ---- ole32
pub const CLSCTX_INPROC_SERVER = 0x1;
pub extern "ole32" fn CoCreateInstance(*const windows.GUID, ?*anyopaque, u32, *const windows.GUID, *?*anyopaque) callconv(.winapi) HRESULT;
pub extern "ole32" fn CoTaskMemFree(?*anyopaque) callconv(.winapi) void;
pub extern "ole32" fn CoUninitialize() callconv(.winapi) void;
