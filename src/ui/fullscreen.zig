//! F11 全屏（资源管理器也有）：去掉标题栏和边框，铺满窗口所在的显示器；再按一次恢复原来的位置和大小。
//! 做法照 Raymond Chen，“How do I switch a window between normal and fullscreen?”
//! （https://devblogs.microsoft.com/oldnewthing/20100412-00/?p=14353）：改窗口样式 + 记下 WINDOWPLACEMENT。

const std = @import("std");
const win32 = @import("../platform/win/win32.zig");
const App = @import("App.zig");

// winuser.h
const GWL_STYLE = -16;
const SWP_NOSIZE = 0x0001;
const SWP_NOMOVE = 0x0002;
const SWP_FRAMECHANGED = 0x0020;
const SWP_NOOWNERZORDER = 0x0200;
const MONITOR_DEFAULTTONEAREST = 0x00000002;
pub const VK_F11 = 0x7A;

const WINDOWPLACEMENT = extern struct {
    length: u32 = @sizeOf(WINDOWPLACEMENT),
    flags: u32 = 0,
    show_cmd: u32 = 0,
    min_pos: win32.POINT = .{ .x = 0, .y = 0 },
    max_pos: win32.POINT = .{ .x = 0, .y = 0 },
    normal: win32.RECT = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 },
};
const MONITORINFO = extern struct {
    size: u32 = @sizeOf(MONITORINFO),
    monitor: win32.RECT = undefined,
    work: win32.RECT = undefined,
    flags: u32 = 0,
};
extern "user32" fn GetWindowPlacement(win32.HWND, *WINDOWPLACEMENT) callconv(.winapi) win32.BOOL;
extern "user32" fn SetWindowPlacement(win32.HWND, *const WINDOWPLACEMENT) callconv(.winapi) win32.BOOL;
extern "user32" fn MonitorFromWindow(win32.HWND, u32) callconv(.winapi) ?*anyopaque;
extern "user32" fn GetMonitorInfoW(*anyopaque, *MONITORINFO) callconv(.winapi) win32.BOOL;

var saved: WINDOWPLACEMENT = .{};

pub fn active(hwnd: win32.HWND) bool {
    const style: u32 = @truncate(@as(usize, @bitCast(win32.GetWindowLongPtrW(hwnd, GWL_STYLE))));
    return style & win32.WS_OVERLAPPEDWINDOW == 0;
}

pub fn toggle(self: *App) void {
    const hwnd = self.hwnd;
    const style: usize = @bitCast(win32.GetWindowLongPtrW(hwnd, GWL_STYLE));
    if (style & win32.WS_OVERLAPPEDWINDOW != 0) {
        var mi: MONITORINFO = .{};
        saved = .{};
        if (!GetWindowPlacement(hwnd, &saved).toBool()) return;
        const mon = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST) orelse return;
        if (!GetMonitorInfoW(mon, &mi).toBool()) return;
        _ = win32.SetWindowLongPtrW(hwnd, GWL_STYLE, @bitCast(style & ~@as(usize, win32.WS_OVERLAPPEDWINDOW)));
        const r = mi.monitor;
        _ = win32.SetWindowPos(hwnd, null, r.left, r.top, r.right - r.left, r.bottom - r.top, SWP_NOOWNERZORDER | SWP_FRAMECHANGED);
    } else {
        _ = win32.SetWindowLongPtrW(hwnd, GWL_STYLE, @bitCast(style | win32.WS_OVERLAPPEDWINDOW));
        _ = SetWindowPlacement(hwnd, &saved);
        _ = win32.SetWindowPos(hwnd, null, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | win32.SWP_NOZORDER | SWP_NOOWNERZORDER | SWP_FRAMECHANGED);
    }
}
