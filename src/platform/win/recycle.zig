//! 删除到回收站，以及撤销（Ctrl+Z）时把删掉的东西还原。
//!
//! 删除用 IFileOperation（FOF_ALLOWUNDO + FOFX_RECYCLEONDELETE，和资源管理器按 Delete 一样），
//! 挂一个 IFileOperationProgressSink：每个条目进回收站后 PostDeleteItem 会给出“回收站里的那个条目”
//! （psiNewlyCreated，文档：the deleted item, now in the Recycle Bin），把它留下来。
//! 撤销时直接把回收站里的 $R 文件移回原处、删掉配套的 $I 记录文件——这正是“还原”在磁盘上做的事，
//! 不允许覆盖原处的项目；无法核对身份时不还原。
//!
//! 槽位都按 Zig 自带 mingw-w64 的 shobjidl.h 数（含 IUnknown 的 3 个）：
//!   IFileOperation：Advise 3、Unadvise 4、SetOperationFlags 5、SetOwnerWindow 9、DeleteItem 18、
//!                   PerformOperations 21、GetAnyOperationsAborted 22
//!   IFileOperationProgressSink：StartOperations 3 … PostDeleteItem 12 … ResumeTimer 18
//!   IShellItem：BindToHandler 3、GetDisplayName 5

const std = @import("std");
const com = @import("com.zig");
const win32 = @import("win32.zig");
const shell = @import("shell.zig");
const Identity = @import("fileidentity.zig").Identity;

const GUID = com.GUID;
const HRESULT = com.HRESULT;
const Item = shell.IShellItem;

fn guid(comptime s: []const u8) GUID {
    return GUID.parse("{" ++ s ++ "}");
}

const IID_IUnknown = guid("00000000-0000-0000-c000-000000000046");
const IID_IFileOperationProgressSink = guid("04b0f1a7-9490-44bc-96e1-4296a31252e2");
/// shlguid.h
const E_NOINTERFACE: HRESULT = @bitCast(@as(u32, 0x80004002));
// shellapi.h
const FOF_NOCONFIRMATION = 0x10;
const FOF_ALLOWUNDO = 0x40;
const FOF_WANTNUKEWARNING = 0x4000;
// shobjidl.h
const FOFX_RECYCLEONDELETE = 0x00080000;
const FOFX_ADDUNDORECORD = 0x20000000;
const SIGDN_FILESYSPATH: u32 = 0x80058000;
// shlobj.h：SHELLFLAGSTATE 的第 3 位是 fNoConfirmRecycle
const SSF_NOCONFIRMRECYCLE = 0x8000;
extern "shell32" fn SHGetSettings(*u32, u32) callconv(.winapi) void;

/// 用户在回收站属性里有没有勾“显示删除确认对话框”（Windows 8 起默认不勾）。
pub fn wantsConfirmation() bool {
    var flags: u32 = 0;
    SHGetSettings(&flags, SSF_NOCONFIRMRECYCLE);
    return flags & 0b100 == 0;
}

/// 一个进了回收站的条目。
pub const Entry = struct {
    /// 删除前的完整路径
    original: [:0]u16,
    /// 回收站里的它（持有一个引用）
    item: *Item,
    identity: ?Identity,
};

pub fn freeEntries(gpa: std.mem.Allocator, entries: []Entry) void {
    for (entries) |e| {
        gpa.free(e.original);
        e.item.release();
    }
    gpa.free(entries);
}

// ---------------------------------------------------------------- 进度回调对象

const Sink = extern struct {
    vtbl: *const [19]*const anyopaque,
    ctx: *Ctx,
};

const Ctx = struct {
    gpa: std.mem.Allocator,
    out: std.ArrayList(Entry) = .empty,
    /// 删除前每个条目的完整路径，按 psiItem 找回原路径
    paths: []const [:0]const u16,
    items: []const *Item,
    expected: ?[]const Identity = null,
    completed: ?[]bool = null,
    /// 路径里含 8.3 短名（`RUNNER~1`）时，IFileOperation 报回来的是长文件名路径，按原样比对不上；
    /// 第一次对不上时把含 `~` 的路径都转成长文件名（删除前算好，删了就查不到了）。
    long: ?[]?[]u16 = null,
    /// 进了回收站但对不回原路径的条目数（诊断用）
    unmatched: usize = 0,

    fn longNames(c: *Ctx) []?[]u16 {
        if (c.long) |l| return l;
        const l = c.gpa.alloc(?[]u16, c.paths.len) catch return &.{};
        for (c.paths, l) |p, *o| {
            o.* = null;
            if (std.mem.indexOfScalar(u16, p, '~') == null) continue;
            var buf: [32768]u16 = undefined;
            const n = win32.GetLongPathNameW(p.ptr, &buf, buf.len);
            if (n == 0 or n >= buf.len) continue;
            o.* = c.gpa.dupe(u16, buf[0..n]) catch null;
        }
        c.long = l;
        return l;
    }

    fn deinitLong(c: *Ctx) void {
        const l = c.long orelse return;
        for (l) |o| if (o) |x| c.gpa.free(x);
        c.gpa.free(l);
    }
};

const P = ?*anyopaque;
const W = ?[*:0]const u16;

fn qi(self: *Sink, riid: *const GUID, ppv: *?*anyopaque) callconv(.winapi) HRESULT {
    if (std.meta.eql(riid.*, IID_IUnknown) or std.meta.eql(riid.*, IID_IFileOperationProgressSink)) {
        ppv.* = self;
        return 0;
    }
    ppv.* = null;
    return E_NOINTERFACE;
}
/// 对象在 recycle() 的栈上，比 IFileOperation 活得久，引用计数不需要真的计
fn addRef(_: *Sink) callconv(.winapi) u32 {
    return 1;
}
fn release(_: *Sink) callconv(.winapi) u32 {
    return 1;
}
fn start(_: *Sink) callconv(.winapi) HRESULT {
    return 0;
}
fn finish(_: *Sink, _: HRESULT) callconv(.winapi) HRESULT {
    return 0;
}
fn preRename(_: *Sink, _: u32, _: P, _: W) callconv(.winapi) HRESULT {
    return 0;
}
fn postRename(_: *Sink, _: u32, _: P, _: W, _: HRESULT, _: P) callconv(.winapi) HRESULT {
    return 0;
}
fn preMoveCopy(_: *Sink, _: u32, _: P, _: P, _: W) callconv(.winapi) HRESULT {
    return 0;
}
fn postMoveCopy(_: *Sink, _: u32, _: P, _: P, _: W, _: HRESULT, _: P) callconv(.winapi) HRESULT {
    return 0;
}
fn itemPath(item: P) ?[*:0]u16 {
    const it: *Item = @ptrCast(item orelse return null);
    var name: ?[*:0]u16 = null;
    if (com.call(fn (*Item, u32, *?[*:0]u16) callconv(.winapi) HRESULT, it, 5, .{ SIGDN_FILESYSPATH, &name }) < 0) return null;
    return name;
}

fn indexOfItem(c: *Ctx, item: P) ?usize {
    for (c.items, 0..) |it, i| {
        if (@intFromPtr(it) == @intFromPtr(item)) return i;
    }
    const name = itemPath(item) orelse return null;
    defer win32.CoTaskMemFree(name);
    const got = std.mem.span(name);
    for (c.paths, 0..) |p, i| {
        if (eqlIgnoreCase(p, got)) return i;
    }
    for (c.longNames(), 0..) |lp, i| {
        if (lp) |x| if (eqlIgnoreCase(x, got)) return i;
    }
    return null;
}

fn preDelete(self: *Sink, _: u32, item: P) callconv(.winapi) HRESULT {
    const c = self.ctx;
    const want = c.expected orelse return 0;
    // A failing callback ends the remaining operation; successes before it still count.
    const canceled: HRESULT = @bitCast(@as(u32, 0x800704C7));
    const i = indexOfItem(c, item) orelse return canceled;
    return if (Identity.matches(want[i], c.paths[i])) 0 else canceled;
}

fn postDelete(self: *Sink, _: u32, item: P, hr: HRESULT, newly: P) callconv(.winapi) HRESULT {
    const c = self.ctx;
    // A missing new item with S_OK is a completed, non-recyclable deletion.
    // Nonzero success statuses with no item can mean the user chose to skip.
    if (hr < 0 or (newly == null and hr != 0)) return 0;
    const i = indexOfItem(c, item) orelse {
        c.unmatched += 1;
        return 0;
    };
    if (c.completed) |done| done[i] = true;
    const n = newly orelse return 0;
    const dup = c.gpa.dupeSentinel(u16, c.paths[i], 0) catch return 0;
    const got = if (itemPath(n)) |path| blk: {
        defer win32.CoTaskMemFree(path);
        break :blk Identity.at(std.mem.span(path));
    } else null;
    const ni: *Item = @ptrCast(n);
    _ = com.call(fn (*Item) callconv(.winapi) u32, ni, 1, .{}); // AddRef
    c.out.append(c.gpa, .{ .original = dup, .item = ni, .identity = got }) catch {
        c.gpa.free(dup);
        ni.release();
    };
    return 0;
}
fn preNew(_: *Sink, _: u32, _: P, _: W) callconv(.winapi) HRESULT {
    return 0;
}
fn postNew(_: *Sink, _: u32, _: P, _: W, _: W, _: u32, _: HRESULT, _: P) callconv(.winapi) HRESULT {
    return 0;
}
fn progress(_: *Sink, _: u32, _: u32) callconv(.winapi) HRESULT {
    return 0;
}
fn timer(_: *Sink) callconv(.winapi) HRESULT {
    return 0;
}

const vtbl = [19]*const anyopaque{
    @ptrCast(&qi),          @ptrCast(&addRef),       @ptrCast(&release),
    @ptrCast(&start),       @ptrCast(&finish),       @ptrCast(&preRename),
    @ptrCast(&postRename),  @ptrCast(&preMoveCopy),  @ptrCast(&postMoveCopy),
    @ptrCast(&preMoveCopy), @ptrCast(&postMoveCopy), @ptrCast(&preDelete),
    @ptrCast(&postDelete),  @ptrCast(&preNew),       @ptrCast(&postNew),
    @ptrCast(&progress),    @ptrCast(&timer),        @ptrCast(&timer),
    @ptrCast(&timer),
};

// ---------------------------------------------------------------- 删除

pub const Result = struct {
    /// 进了回收站、可以撤销的条目（调用方用 freeEntries 释放）
    entries: []Entry,
    /// 用户在确认框或进度窗口里取消了（可能已经删了一部分）
    aborted: bool,
    /// 进了回收站但没能对回原路径（没法撤销）的个数
    unmatched: usize = 0,
};

/// 把 `paths`（完整路径）删到回收站。`confirm` 为 true 时系统先弹确认框。在 STA 线程上调用。
pub fn recycle(gpa: std.mem.Allocator, hwnd: win32.HWND, paths: []const [:0]const u16, confirm: bool) !Result {
    return recycleImpl(gpa, hwnd, paths, confirm, null, null);
}

pub fn recycleChecked(gpa: std.mem.Allocator, hwnd: win32.HWND, paths: []const [:0]const u16, expected: []const Identity, completed: []bool) !Result {
    std.debug.assert(paths.len == expected.len and paths.len == completed.len);
    @memset(completed, false);
    return recycleImpl(gpa, hwnd, paths, false, expected, completed);
}

fn recycleImpl(gpa: std.mem.Allocator, hwnd: win32.HWND, paths: []const [:0]const u16, confirm: bool, expected: ?[]const Identity, completed: ?[]bool) !Result {
    const op = try shell.IFileOperation.create();
    defer op.release();
    try op.setOwnerWindow(hwnd);
    // FOF_WANTNUKEWARNING：放不进回收站、只能永久删除时仍然提示（不被 FOF_NOCONFIRMATION 吞掉）
    var flags: u32 = FOF_ALLOWUNDO | FOF_WANTNUKEWARNING | FOFX_RECYCLEONDELETE | FOFX_ADDUNDORECORD;
    if (!confirm) flags |= FOF_NOCONFIRMATION;
    try op.setOperationFlags(flags);

    const items = try gpa.alloc(*Item, paths.len);
    defer gpa.free(items);
    var n: usize = 0;
    defer for (items[0..n]) |it| it.release();
    for (paths) |p| {
        items[n] = try Item.fromPath(p.ptr);
        n += 1;
    }

    var ctx: Ctx = .{ .gpa = gpa, .paths = paths, .items = items, .expected = expected, .completed = completed };
    if (expected != null) _ = ctx.longNames();
    defer ctx.deinitLong();
    errdefer {
        for (ctx.out.items) |e| {
            gpa.free(e.original);
            e.item.release();
        }
        ctx.out.deinit(gpa);
    }
    var sink: Sink = .{ .vtbl = &vtbl, .ctx = &ctx };
    var cookie: u32 = 0;
    try com.check(com.call(fn (*shell.IFileOperation, *Sink, *u32) callconv(.winapi) HRESULT, op, 3, .{ &sink, &cookie }));
    defer _ = com.call(fn (*shell.IFileOperation, u32) callconv(.winapi) HRESULT, op, 4, .{cookie});
    for (items) |it| try op.deleteItem(it);
    op.performOperations() catch |e| {
        // 用户取消也会让 PerformOperations 返回失败；已经删掉的部分照样记下来
        if (completed == null and ctx.out.items.len == 0 and !op.anyOperationsAborted()) return e;
    };
    return .{ .entries = try ctx.out.toOwnedSlice(gpa), .aborted = op.anyOperationsAborted(), .unmatched = ctx.unmatched };
}

// ---------------------------------------------------------------- 还原

pub const Restore = enum { restored, stale, blocked };

/// 只还原可核对身份的回收站项目，不用可能覆盖目标的 Shell 动词兜底。
pub fn restoreChecked(e: Entry) Restore {
    const p = itemPath(@ptrCast(e.item)) orelse return .stale;
    defer win32.CoTaskMemFree(p);
    if (!Identity.matches(e.identity, std.mem.span(p))) return .stale;
    return if (moveBack(e, p)) .restored else .blocked;
}

/// 用 Shell 从回收站里永久删除这些条目（IFileOperation::DeleteItem，不弹界面）。基准对比用。
pub fn destroyAll(hwnd: win32.HWND, entries: []const Entry) !void {
    const op = try shell.IFileOperation.create();
    defer op.release();
    try op.setOwnerWindow(hwnd);
    try op.setOperationFlags(shell.FOF_NO_UI);
    for (entries) |e| try op.deleteItem(e.item);
    try op.performOperations();
}

/// 把已核对的回收站项目移回原处，不允许覆盖。
fn moveBack(e: Entry, p: [*:0]const u16) bool {
    const path = std.mem.sliceTo(p, 0);
    const slash = std.mem.lastIndexOfScalar(u16, path, '\\') orelse return false;
    if (path.len < slash + 3 or path[slash + 1] != '$' or path[slash + 2] != 'R') return false;
    if (!win32.MoveFileExW(p, e.original.ptr, 0).toBool()) return false;
    var buf: [32768]u16 = undefined;
    if (path.len < buf.len) {
        @memcpy(buf[0..path.len], path);
        buf[slash + 2] = 'I';
        buf[path.len] = 0;
        const info = buf[0..path.len :0];
        const attrs = win32.GetFileAttributesW(info);
        if (attrs != win32.INVALID_FILE_ATTRIBUTES) _ = DeleteFileW(info.ptr);
    }
    return true;
}

extern "kernel32" fn DeleteFileW([*:0]const u16) callconv(.winapi) win32.BOOL;

fn eqlIgnoreCase(a: []const u16, b: []const u16) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        const fx = if (x >= 'a' and x <= 'z') x - 32 else x;
        const fy = if (y >= 'a' and y <= 'z') y - 32 else y;
        if (fx != fy) return false;
    }
    return true;
}
