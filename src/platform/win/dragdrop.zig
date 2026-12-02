//! 拖放：把选中的文件拖到别的程序 / 文件夹，以及把别处的东西拖进来。
//!
//! 和资源管理器的做法一样，真正的复制 / 移动 / 建快捷方式都交给目标文件夹自己的 Shell 放置目标
//! （IShellFolder::GetUIObjectOf(IID_IDropTarget)）：同盘默认移动、跨盘默认复制、Ctrl / Shift / Alt
//! 改变效果、重名冲突对话框、进度窗口、来自浏览器等程序的虚拟文件，都由它处理。
//! 我们只做两件事：
//!   * 拖出：取选中项的 IDataObject（GetUIObjectOf(IID_IDataObject)），SHDoDragDrop 跑拖动循环；
//!     左键和右键都能拖，右键拖放下时由目标弹出“复制 / 移动 / 创建快捷方式”菜单；
//!   * 拖入：窗口注册一个自己的 IDropTarget，按鼠标位置找到“放到哪个文件夹”（悬停的文件夹行，
//!     否则当前文件夹），把 DragEnter / DragOver / Drop 转给那个文件夹的 Shell 放置目标；
//!     拖动图像用系统的 IDropTargetHelper 画。
//!
//! 槽位按 Zig 自带 mingw-w64 头文件数（含 IUnknown 的 3 个）：
//!   IDropTarget（oleidl.h）：DragEnter 3、DragOver 4、DragLeave 5、Drop 6
//!   IDropTargetHelper（shobjidl.h）：DragEnter 3、DragLeave 4、DragOver 5、Drop 6、Show 7
//!   IShellFolder::GetUIObjectOf 10

const std = @import("std");
const com = @import("com.zig");
const win32 = @import("win32.zig");
const shell = @import("shell.zig");

const GUID = com.GUID;
const HRESULT = com.HRESULT;

fn guid(comptime s: []const u8) GUID {
    return GUID.parse("{" ++ s ++ "}");
}

const IID_IUnknown = guid("00000000-0000-0000-c000-000000000046");
const IID_IDropTarget = guid("00000122-0000-0000-c000-000000000046");
const IID_IDataObject = guid("0000010e-0000-0000-c000-000000000046");
const CLSID_DragDropHelper = guid("4657278a-411b-11d2-839a-00c04fd918d0");
const IID_IDropTargetHelper = guid("4657278b-411b-11d2-839a-00c04fd918d0");
const E_NOINTERFACE: HRESULT = @bitCast(@as(u32, 0x80004002));

pub const DROPEFFECT_NONE = 0;
pub const DROPEFFECT_COPY = 1;
pub const DROPEFFECT_MOVE = 2;
pub const DROPEFFECT_LINK = 4;

pub const POINTL = extern struct { x: i32, y: i32 };

extern "ole32" fn RegisterDragDrop(win32.HWND, *anyopaque) callconv(.winapi) HRESULT;
extern "ole32" fn RevokeDragDrop(win32.HWND) callconv(.winapi) HRESULT;
extern "shell32" fn SHDoDragDrop(?win32.HWND, *anyopaque, ?*anyopaque, u32, *u32) callconv(.winapi) HRESULT;

/// 取一个文件夹（完整路径）的 Shell 放置目标。
fn folderDropTarget(hwnd: win32.HWND, path: [*:0]const u16) ?*anyopaque {
    var set: shell.ItemSet = .{};
    defer set.deinit(std.heap.page_allocator);
    set.add(std.heap.page_allocator, path) catch return null;
    return set.uiObject(std.heap.page_allocator, hwnd, &IID_IDropTarget) catch null;
}

// ---------------------------------------------------------------- 拖出

/// 拖动 `set` 里的条目，直到松开鼠标。返回放下时的效果（DROPEFFECT_*，取消为 0）。
/// `right` 为 true 表示是按住右键拖的：松开右键才放下，放下时目标（Shell 的放置目标）会弹出
/// “复制到此处 / 移动到此处 / 在此处创建快捷方式”菜单，它是看 DragEnter / DragOver 时 grfKeyState 里的
/// MK_RBUTTON 决定的。
pub fn dragOut(gpa: std.mem.Allocator, hwnd: win32.HWND, set: *const shell.ItemSet, right: bool) u32 {
    const obj = set.uiObject(gpa, hwnd, &IID_IDataObject) catch return 0;
    defer com.release(@as(*anyopaque, obj));
    var effect: u32 = 0;
    // 左键：第三个参数为空，用 Shell 的默认拖动源（文档：“if this value is NULL, the Shell creates a
    // drop source object for you”）。文档没说默认拖动源认不认右键，所以右键用自己的：按
    // IDropSource::QueryContinueDrag 的文档，开始拖动的那个键松开就放下，Esc 取消。
    var src: Source = .{ .vtbl = &Source.table, .button = MK_RBUTTON };
    const ps: ?*anyopaque = if (right) @ptrCast(&src) else null;
    if (SHDoDragDrop(hwnd, obj, ps, DROPEFFECT_COPY | DROPEFFECT_MOVE | DROPEFFECT_LINK, &effect) < 0) return 0;
    return effect;
}

const MK_LBUTTON: u32 = 0x0001;
const MK_RBUTTON: u32 = 0x0002;
const IID_IDropSource = guid("00000121-0000-0000-c000-000000000046");
const DRAGDROP_S_DROP: HRESULT = 0x00040100;
const DRAGDROP_S_CANCEL: HRESULT = 0x00040101;
const DRAGDROP_S_USEDEFAULTCURSORS: HRESULT = 0x00040102;

/// 自己的拖动源（oleidl.h 的 IDropSource：QueryContinueDrag 3、GiveFeedback 4）。
/// 只活在 dragOut 的栈上，拖动循环结束才返回，引用计数不用真的计。
const Source = extern struct {
    vtbl: *const [5]*const anyopaque,
    /// 开始拖动的键（MK_LBUTTON / MK_RBUTTON）
    button: u32,

    fn qi(obj: *Source, riid: *const GUID, ppv: *?*anyopaque) callconv(.winapi) HRESULT {
        if (std.meta.eql(riid.*, IID_IUnknown) or std.meta.eql(riid.*, IID_IDropSource)) {
            ppv.* = obj;
            return 0;
        }
        ppv.* = null;
        return E_NOINTERFACE;
    }
    fn addRef(_: *Source) callconv(.winapi) u32 {
        return 2;
    }
    fn release(_: *Source) callconv(.winapi) u32 {
        return 1;
    }
    fn queryContinueDrag(obj: *Source, escape: i32, keys: u32) callconv(.winapi) HRESULT {
        return continueResult(obj.button, escape != 0, keys);
    }
    fn giveFeedback(_: *Source, _: u32) callconv(.winapi) HRESULT {
        return DRAGDROP_S_USEDEFAULTCURSORS;
    }

    const table = [5]*const anyopaque{
        @ptrCast(&qi),                @ptrCast(&addRef),       @ptrCast(&release),
        @ptrCast(&queryContinueDrag), @ptrCast(&giveFeedback),
    };
};

/// Esc 或者拖动中又按下了另一个键 → 取消；开始拖动的键松开 → 放下；否则继续。
fn continueResult(button: u32, escape: bool, keys: u32) HRESULT {
    const other = if (button == MK_RBUTTON) MK_LBUTTON else MK_RBUTTON;
    if (escape or keys & other != 0) return DRAGDROP_S_CANCEL;
    if (keys & button == 0) return DRAGDROP_S_DROP;
    return 0;
}

test "拖动源：哪个键松开放下" {
    try std.testing.expectEqual(@as(HRESULT, 0), continueResult(MK_RBUTTON, false, MK_RBUTTON));
    try std.testing.expectEqual(DRAGDROP_S_DROP, continueResult(MK_RBUTTON, false, 0));
    try std.testing.expectEqual(DRAGDROP_S_DROP, continueResult(MK_RBUTTON, false, 0x0008)); // 只剩 Ctrl
    try std.testing.expectEqual(DRAGDROP_S_CANCEL, continueResult(MK_RBUTTON, true, MK_RBUTTON));
    try std.testing.expectEqual(DRAGDROP_S_CANCEL, continueResult(MK_RBUTTON, false, MK_RBUTTON | MK_LBUTTON));
}

// ---------------------------------------------------------------- 拖入

pub const Hooks = struct {
    ctx: *anyopaque,
    /// 屏幕坐标下能放到哪个文件夹（写进 buf 返回）；不能放返回 null。顺便让界面高亮悬停的文件夹。
    resolve: *const fn (ctx: *anyopaque, pt: win32.POINT, buf: []u16) ?[:0]const u16,
    /// 拖动离开或放下：取消高亮；`dropped` 为 true 时刷新。
    done: *const fn (ctx: *anyopaque, dropped: bool) void,
};

pub const Target = struct {
    obj: Obj,
    hwnd: win32.HWND,
    hooks: Hooks,
    helper: ?*anyopaque = null,
    data: ?*anyopaque = null,
    /// 当前转发对象和它对应的文件夹
    inner: ?*anyopaque = null,
    inner_path: std.ArrayList(u16) = .empty,
    gpa: std.mem.Allocator,

    const Obj = extern struct {
        vtbl: *const [7]*const anyopaque,
        owner: *Target,
    };

    /// 注册到窗口。窗口销毁前调用 `unregister`。
    pub fn register(gpa: std.mem.Allocator, hwnd: win32.HWND, hooks: Hooks) ?*Target {
        const t = gpa.create(Target) catch return null;
        t.* = .{ .obj = .{ .vtbl = &vtbl, .owner = t }, .hwnd = hwnd, .hooks = hooks, .gpa = gpa };
        var h: ?*anyopaque = null;
        if (win32.CoCreateInstance(&CLSID_DragDropHelper, null, win32.CLSCTX_INPROC_SERVER, &IID_IDropTargetHelper, &h) >= 0) t.helper = h;
        if (RegisterDragDrop(hwnd, &t.obj) < 0) {
            t.destroy();
            return null;
        }
        return t;
    }

    pub fn unregister(t: *Target) void {
        _ = RevokeDragDrop(t.hwnd);
        t.destroy();
    }

    fn destroy(t: *Target) void {
        t.dropInner();
        if (t.data) |d| com.release(d);
        if (t.helper) |h| com.release(h);
        t.inner_path.deinit(t.gpa);
        t.gpa.destroy(t);
    }

    fn dropInner(t: *Target) void {
        if (t.inner) |i| {
            _ = com.call(fn (*anyopaque) callconv(.winapi) HRESULT, i, 5, .{}); // DragLeave
            com.release(i);
        }
        t.inner = null;
        t.inner_path.clearRetainingCapacity();
    }

    /// 按位置换转发对象，并让它算出效果。
    fn update(t: *Target, keys: u32, pt: POINTL, effect: *u32) void {
        const allowed = effect.*;
        var buf: [32768]u16 = undefined;
        const path = t.hooks.resolve(t.hooks.ctx, .{ .x = pt.x, .y = pt.y }, &buf);
        const same = if (path) |p| t.inner != null and std.mem.eql(u16, p, t.inner_path.items) else t.inner == null;
        if (!same) {
            t.dropInner();
            if (path) |p| if (t.data) |d| {
                if (folderDropTarget(t.hwnd, p.ptr)) |inner| {
                    t.inner = inner;
                    t.inner_path.appendSlice(t.gpa, p) catch {};
                    var e = allowed;
                    _ = com.call(fn (*anyopaque, *anyopaque, u32, POINTL, *u32) callconv(.winapi) HRESULT, inner, 3, .{ d, keys, pt, &e });
                    effect.* = e;
                    return;
                }
            };
        } else if (t.inner) |inner| {
            var e = allowed;
            _ = com.call(fn (*anyopaque, u32, POINTL, *u32) callconv(.winapi) HRESULT, inner, 4, .{ keys, pt, &e });
            effect.* = e;
            return;
        }
        effect.* = DROPEFFECT_NONE;
    }

    fn of(obj: *Obj) *Target {
        return obj.owner;
    }

    fn qi(obj: *Obj, riid: *const GUID, ppv: *?*anyopaque) callconv(.winapi) HRESULT {
        if (std.meta.eql(riid.*, IID_IUnknown) or std.meta.eql(riid.*, IID_IDropTarget)) {
            ppv.* = obj;
            return 0;
        }
        ppv.* = null;
        return E_NOINTERFACE;
    }
    /// 对象跟着窗口活，由 unregister 释放；OLE 的引用计数不需要真的计
    fn addRef(_: *Obj) callconv(.winapi) u32 {
        return 2;
    }
    fn release(_: *Obj) callconv(.winapi) u32 {
        return 1;
    }
    fn dragEnter(obj: *Obj, data: *anyopaque, keys: u32, pt: POINTL, effect: *u32) callconv(.winapi) HRESULT {
        const t = of(obj);
        if (t.data) |d| com.release(d);
        _ = com.call(fn (*anyopaque) callconv(.winapi) u32, data, 1, .{}); // AddRef
        t.data = data;
        t.dropInner();
        t.update(keys, pt, effect);
        if (t.helper) |h| {
            var p: win32.POINT = .{ .x = pt.x, .y = pt.y };
            _ = com.call(fn (*anyopaque, win32.HWND, *anyopaque, *win32.POINT, u32) callconv(.winapi) HRESULT, h, 3, .{ t.hwnd, data, &p, effect.* });
        }
        return 0;
    }
    fn dragOver(obj: *Obj, keys: u32, pt: POINTL, effect: *u32) callconv(.winapi) HRESULT {
        const t = of(obj);
        t.update(keys, pt, effect);
        if (t.helper) |h| {
            var p: win32.POINT = .{ .x = pt.x, .y = pt.y };
            _ = com.call(fn (*anyopaque, *win32.POINT, u32) callconv(.winapi) HRESULT, h, 5, .{ &p, effect.* });
        }
        return 0;
    }
    fn dragLeave(obj: *Obj) callconv(.winapi) HRESULT {
        const t = of(obj);
        t.dropInner();
        if (t.helper) |h| _ = com.call(fn (*anyopaque) callconv(.winapi) HRESULT, h, 4, .{});
        if (t.data) |d| com.release(d);
        t.data = null;
        t.hooks.done(t.hooks.ctx, false);
        return 0;
    }
    fn drop(obj: *Obj, data: *anyopaque, keys: u32, pt: POINTL, effect: *u32) callconv(.winapi) HRESULT {
        const t = of(obj);
        const allowed = effect.*;
        t.update(keys, pt, effect);
        var e: u32 = DROPEFFECT_NONE;
        if (t.inner) |inner| {
            e = allowed;
            _ = com.call(fn (*anyopaque, *anyopaque, u32, POINTL, *u32) callconv(.winapi) HRESULT, inner, 6, .{ data, keys, pt, &e });
            com.release(inner);
            t.inner = null; // Drop 之后不再 DragLeave
            t.inner_path.clearRetainingCapacity();
        }
        effect.* = e;
        if (t.helper) |h| {
            var p: win32.POINT = .{ .x = pt.x, .y = pt.y };
            _ = com.call(fn (*anyopaque, *anyopaque, *win32.POINT, u32) callconv(.winapi) HRESULT, h, 6, .{ data, &p, e });
        }
        if (t.data) |d| com.release(d);
        t.data = null;
        t.hooks.done(t.hooks.ctx, e != DROPEFFECT_NONE);
        return 0;
    }

    const vtbl = [7]*const anyopaque{
        @ptrCast(&qi),        @ptrCast(&addRef),   @ptrCast(&release),
        @ptrCast(&dragEnter), @ptrCast(&dragOver), @ptrCast(&dragLeave),
        @ptrCast(&drop),
    };
};
