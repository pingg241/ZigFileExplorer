//! 启动时在后台线程先建一个 Direct3D 11 设备，和主线程建窗口、读设置、列文件夹同时进行。
//!
//! 冷启动第一帧里最大的一块是建 Direct2D 的渲染目标（CI 上 17 ms）：要加载 d3d11.dll、dxgi.dll、
//! 显卡的用户态驱动（没有显卡时是软件光栅化的 Microsoft Basic Render Driver）并初始化。
//! 这些在进程里只做一次，提前在别的线程做掉，主线程到 WM_PAINT 建渲染目标时就快了。
//! 设备留到第一帧画完再放掉（不然最后一个设备没了，驱动可能又被卸载）。
//! d3d11.dll 不放进导入表（lazydll）：只为了预热，不该让它拖慢进程加载。
//! 常量按 Zig 自带 mingw-w64 的 d3d11.h / d3dcommon.h：D3D_DRIVER_TYPE_HARDWARE = 1，
//! D3D11_CREATE_DEVICE_BGRA_SUPPORT = 0x20（Direct2D 要求），D3D11_SDK_VERSION = 7。

const std = @import("std");
const lazydll = @import("lazydll.zig");

const IUnknown = extern struct {
    vtbl: *const extern struct {
        query_interface: *const anyopaque,
        add_ref: *const anyopaque,
        release: *const fn (*IUnknown) callconv(.winapi) u32,
    },
};

const CreateDevice = lazydll.Proc("d3d11.dll", "D3D11CreateDevice", *const fn (?*anyopaque, u32, ?*anyopaque, u32, ?[*]const u32, u32, u32, ?*?*IUnknown, ?*u32, ?*?*IUnknown) callconv(.winapi) i32);

/// 0：还没建好；1：第一帧已经画完，建好了就直接放掉；其他：建好的设备
var state: std.atomic.Value(usize) = .init(0);
const released: usize = 1;

pub fn start() void {
    const t = std.Thread.spawn(.{ .stack_size = 256 * 1024 }, run, .{}) catch return;
    t.detach();
}

fn run() void {
    const f = CreateDevice.get() orelse return;
    var dev: ?*IUnknown = null;
    var ctx: ?*IUnknown = null;
    if (f(null, 1, null, 0x20, null, 0, 7, &dev, null, &ctx) < 0) return;
    if (ctx) |c| _ = c.vtbl.release(c);
    const d = dev orelse return;
    if (state.cmpxchgStrong(0, @intFromPtr(d), .acq_rel, .acquire) != null) _ = d.vtbl.release(d);
}

/// 第一帧画完：预热用的设备不要了。
pub fn done() void {
    const v = state.swap(released, .acq_rel);
    if (v > released) {
        const d: *IUnknown = @ptrFromInt(v);
        _ = d.vtbl.release(d);
    }
}
