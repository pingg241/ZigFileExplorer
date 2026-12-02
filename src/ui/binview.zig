//! 回收站视图：在地址栏输入“回收站”（或 shell:RecycleBinFolder）、点导航栏里的“回收站”进入。
//!
//! 列表里每一项的名字是它原来的完整路径（和搜索结果一样，名称列再分出“原位置”），
//! 修改日期列显示删除日期。条目对应的 `$R…` 记在 `App.bin_items`，下标和列表条目一一对应，
//! 所以预览、拖出、属性等用“完整路径”的功能直接作用在回收站里的文件上。
//!   * Enter / 双击、右键“还原”：搬回原处（Ctrl+Z 能再删回回收站）；
//!   * Delete / Shift+Delete、右键“删除”：确认后永久删除；
//!   * 右键空白处“清空回收站”。

const std = @import("std");
const win32 = @import("../platform/win/win32.zig");
const recyclebin = @import("../platform/win/recyclebin.zig");
const fastdelete = @import("../platform/win/fastdelete.zig");
const App = @import("App.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

/// 回收站在 `App.path` 里的写法。不是合法的文件系统路径，不会和真文件夹撞。
pub const path = L("回收站");

pub const Items = std.ArrayList(recyclebin.Item);

pub fn isBinPath(p: []const u16) bool {
    if (std.mem.eql(u16, p, path)) return true;
    return App.eqlIgnoreCase(p, L("shell:RecycleBinFolder")) or
        App.eqlIgnoreCase(p, L("::{645FF040-5081-101B-9F08-00AA002F954E}")) or
        App.eqlIgnoreCase(p, L("Recycle Bin"));
}

pub fn active(self: *const App) bool {
    return std.mem.eql(u16, self.path.items, path);
}

pub fn clear(self: *App) void {
    recyclebin.freeItems(self.gpa, &self.bin_items);
    self.bin_items = .empty;
}

pub fn load(self: *App) !void {
    clear(self);
    self.list.deinit(self.gpa);
    self.list = .{ .show_all = true };
    recyclebin.list(self.gpa, &self.bin_items) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => self.setNotice("无法读取回收站：{t}", .{e}, true),
    };
    for (self.bin_items.items) |it| {
        try self.list.append(self.gpa, it.original, .{ .attrs = it.attrs, .size = it.size, .mtime = it.deleted });
    }
    try self.list.sort(self.gpa, self.sort_key, self.sort_dir);
    self.status = .{ .ok = .{ .elapsed_ns = 0 } };
    try self.resetSelection();
    self.applyAfterLoad();
    self.invalidate();
}

/// 第 `idx` 项在回收站里的实际路径（`$R…`）。
pub fn itemPath(self: *const App, idx: u32) ?[:0]const u16 {
    if (idx >= self.bin_items.items.len) return null;
    return self.bin_items.items[idx].r_path;
}

fn selectedItems(self: *App) ![]recyclebin.Item {
    const out = try self.gpa.alloc(recyclebin.Item, self.selected.count());
    var n: usize = 0;
    var it = self.selected.iterator(.{});
    while (it.next()) |idx| {
        if (idx >= self.bin_items.items.len) continue;
        out[n] = self.bin_items.items[idx];
        n += 1;
    }
    return out[0..n];
}

pub fn restoreSelection(self: *App) void {
    if (self.selected.count() == 0) return;
    const items = selectedItems(self) catch |e| return self.report(e);
    defer self.gpa.free(items);
    const r = recyclebin.restore(items);
    if (r.conflicts > 0 or r.failed > 0) {
        self.setNotice("已还原 {d} 个项目；{d} 个因原位置已有同名项目没有还原，{d} 个失败", .{ r.restored, r.conflicts, r.failed }, true);
    } else {
        self.setNotice("已还原 {d} 个项目", .{r.restored}, false);
    }
    load(self) catch |e| self.report(e);
}

fn confirm(self: *App, comptime fmt: []const u8, args: anytype, title: [:0]const u16) bool {
    var msg_buf: [400]u8 = undefined;
    const msg = std.fmt.bufPrint(&msg_buf, fmt, args) catch return false;
    var wmsg: [400:0]u16 = undefined;
    const wn = std.unicode.utf8ToUtf16Le(&wmsg, msg) catch return false;
    wmsg[wn] = 0;
    return win32.MessageBoxW(self.hwnd, wmsg[0..wn :0], title, win32.MB_YESNO | win32.MB_ICONWARNING | win32.MB_DEFBUTTON2) == win32.IDYES;
}

pub fn deleteSelection(self: *App) void {
    const count = self.selected.count();
    if (count == 0) return;
    if (count == 1) {
        var it = self.selected.iterator(.{});
        const name = self.list.baseName(@intCast(it.next().?));
        var nb: [300]u8 = undefined;
        const n8 = std.unicode.utf16LeToUtf8(&nb, name[0..@min(name.len, 90)]) catch 0;
        if (!confirm(self, "确定要永久删除“{s}”吗？\n\n此操作无法撤销。", .{nb[0..n8]}, L("永久删除"))) return;
    } else if (!confirm(self, "确定要永久删除这 {d} 个项目吗？\n\n此操作无法撤销。", .{count}, L("永久删除"))) return;
    const items = selectedItems(self) catch |e| return self.report(e);
    defer self.gpa.free(items);
    destroyItems(self, items, "已永久删除");
}

pub fn empty(self: *App) void {
    if (!active(self)) return;
    const n = self.bin_items.items.len;
    if (n == 0) return self.setNotice("回收站已经是空的", .{}, false);
    if (!confirm(self, "确定要永久删除回收站里的全部 {d} 个项目吗？\n\n此操作无法撤销。", .{n}, L("清空回收站"))) return;
    destroyItems(self, self.bin_items.items, "已清空回收站，删除");
}

fn destroyItems(self: *App, items: []const recyclebin.Item, comptime what: []const u8) void {
    var stats: fastdelete.Stats = .{};
    const t0 = App.qpc();
    recyclebin.destroy(self.gpa, items, &stats) catch |e| return self.report(e);
    var freq: i64 = 1;
    _ = std.os.windows.ntdll.RtlQueryPerformanceFrequency(&freq);
    const ms = @as(f64, @floatFromInt(App.qpc() - t0)) * 1000 / @as(f64, @floatFromInt(freq));
    const failed = stats.failed.load(.monotonic);
    if (failed > 0) {
        self.setNotice(what ++ " {d} 个项目，用时 {d:.0} ms；{d} 个文件删除失败（可能被占用或没有权限）", .{ items.len, ms, failed }, true);
    } else {
        self.setNotice(what ++ " {d} 个项目，用时 {d:.0} ms", .{ items.len, ms }, false);
    }
    load(self) catch |e| self.report(e);
}

// ---- 右键菜单（回收站自己的命令；Shell 的回收站菜单要它自己的视图）

const cmd_restore = 1;
const cmd_delete = 2;
const cmd_empty = 3;
const cmd_properties = 4;
const cmd_refresh = 5;

pub fn contextMenu(self: *App, pt: win32.POINT, on_selection: bool) void {
    const menu = win32.CreatePopupMenu() orelse return;
    defer _ = win32.DestroyMenu(menu);
    if (on_selection and self.selected.count() > 0) {
        _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_restore, L("还原(&E)"));
        _ = win32.AppendMenuW(menu, win32.MF_SEPARATOR, 0, null);
        _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_delete, L("删除(&D)"));
        _ = win32.AppendMenuW(menu, win32.MF_SEPARATOR, 0, null);
        _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_properties, L("属性(&R)"));
    } else {
        _ = win32.AppendMenuW(menu, win32.MF_STRING | @as(u32, if (self.bin_items.items.len == 0) win32.MF_GRAYED else 0), cmd_empty, L("清空回收站(&B)"));
        _ = win32.AppendMenuW(menu, win32.MF_SEPARATOR, 0, null);
        _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_refresh, L("刷新(&E)"));
    }
    const cmd = win32.TrackPopupMenuEx(menu, win32.TPM_RETURNCMD | win32.TPM_RIGHTBUTTON, pt.x, pt.y, self.hwnd, null);
    switch (cmd) {
        cmd_restore => restoreSelection(self),
        cmd_delete => deleteSelection(self),
        cmd_empty => empty(self),
        cmd_properties => self.invokeOnSelection("properties"),
        cmd_refresh => load(self) catch |e| self.report(e),
        else => {},
    }
}

test "isBinPath" {
    try std.testing.expect(isBinPath(path));
    try std.testing.expect(isBinPath(L("shell:recyclebinfolder")));
    try std.testing.expect(!isBinPath(L("C:\\回收站")));
}
