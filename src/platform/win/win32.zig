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
pub const WHEEL_DELTA = 120;
pub const SPI_GETWHEELSCROLLLINES = 0x0068;
pub const SWP_NOZORDER = 0x0004;
pub const SWP_NOACTIVATE = 0x0010;
pub const MB_OK = 0x00000000;
pub const MB_ICONERROR = 0x00000010;
pub const MK_CONTROL = 0x0008;

pub const WM_CREATE = 0x0001;
pub const WM_DESTROY = 0x0002;
pub const WM_SIZE = 0x0005;
pub const WM_SETFOCUS = 0x0007;
pub const WM_PAINT = 0x000F;
pub const WM_ERASEBKGND = 0x0014;
pub const WM_NCCREATE = 0x0081;
pub const WM_KEYDOWN = 0x0100;
pub const WM_CHAR = 0x0102;
pub const WM_SYSKEYDOWN = 0x0104;
pub const WM_MOUSEMOVE = 0x0200;
pub const WM_LBUTTONDOWN = 0x0201;
pub const WM_LBUTTONDBLCLK = 0x0203;
pub const WM_MOUSEWHEEL = 0x020A;
pub const WM_XBUTTONUP = 0x020C;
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
