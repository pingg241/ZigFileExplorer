//! 极简 COM 调用：不用 @cImport（Zig 0.17 已移除），也不手写完整 vtable 结构体。
//!
//! COM 对象的第一个字段是指向函数指针数组的指针。`call` 在 comptime 拿到槽位号和函数类型，
//! 编译成一次间接调用，没有任何运行时查找。每个槽位号都在对应的绑定文件里注明了出处
//! （Zig 自带 mingw-w64 头文件中 C 版 Vtbl 结构体的成员顺序，含继承来的方法）。

const std = @import("std");

pub const HRESULT = i32;
pub const GUID = std.os.windows.GUID;

pub const Error = error{ComCallFailed};

/// 最近一次失败的 HRESULT（仅用于诊断显示）。
pub threadlocal var last_hr: HRESULT = 0;

pub inline fn check(hr: HRESULT) Error!void {
    if (hr < 0) {
        last_hr = hr;
        return error.ComCallFailed;
    }
}

/// 在对象 `obj` 上调用 vtable 第 `slot` 个方法。`Fn` 是完整的函数类型（第一个参数是 this）。
pub inline fn call(
    comptime Fn: type,
    obj: anytype,
    comptime slot: usize,
    args: anytype,
) @typeInfo(Fn).@"fn".return_type.? {
    const vtbl: *const [*]const *const anyopaque = @ptrCast(@alignCast(obj));
    const f: *const Fn = @ptrCast(@alignCast(vtbl.*[slot]));
    return @call(.auto, f, .{obj} ++ args);
}

/// IUnknown::Release，所有接口的槽位 2。
pub inline fn release(obj: anytype) void {
    _ = call(fn (@TypeOf(obj)) callconv(.winapi) u32, obj, 2, .{});
}

/// IUnknown::AddRef，所有接口的槽位 1。
pub inline fn addRef(obj: anytype) u32 {
    return call(fn (@TypeOf(obj)) callconv(.winapi) u32, obj, 1, .{});
}

/// IUnknown::QueryInterface（槽位 0）。成功返回 true，`out` 拿到要 release 的接口。
pub fn queryInterface(obj: anytype, iid: *const GUID, out: *?*anyopaque) bool {
    out.* = null;
    const hr = call(fn (@TypeOf(obj), *const GUID, *?*anyopaque) callconv(.winapi) HRESULT, obj, 0, .{ iid, out });
    return hr >= 0 and out.* != null;
}
