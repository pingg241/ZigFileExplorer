//! “最近使用的文件”视图（导航窗格最上面那一项）：列出系统“最近使用的项目”里记的文件和文件夹，
//! 按使用时间从新到旧（platform/win/recent.zig）。
//!
//! 列表里每一项的名字是目标的完整路径（和回收站、搜索结果一样，名称列再分出“所在文件夹”），
//! “修改日期”列显示最近使用的时间。
//!   * Enter / 双击：打开（文件夹就进去）
//!   * Delete：从最近使用中删除（只删记录，不动文件本身）
//!   * 右键：打开、打开文件所在的位置、从最近使用中删除、复制路径、属性

const std = @import("std");
const core = @import("core");
const win32 = @import("../platform/win/win32.zig");
const recent = @import("../platform/win/recent.zig");
const App = @import("App.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

/// 在 `App.path` 里的写法（不是合法的文件系统路径）。
pub const path = L("最近使用的文件");

pub fn isRecentPath(p: []const u16) bool {
    return std.mem.eql(u16, p, path) or App.eqlIgnoreCase(p, L("shell:Recent"));
}

pub fn active(self: *const App) bool {
    return std.mem.eql(u16, self.path.items, path);
}

pub fn clear(self: *App) void {
    if (self.recent) |*r| r.deinit();
    self.recent = null;
}

pub fn load(self: *App) !void {
    clear(self);
    self.list.deinit(self.gpa);
    self.list = .{ .show_all = true };
    self.recent = try recent.list(self.gpa, true);
    for (self.recent.?.items) |it| {
        try self.list.append(self.gpa, it.target, .{ .attrs = @bitCast(it.attrs), .size = it.size, .mtime = it.used });
    }
    try self.sortList();
    self.status = .{ .ok = .{ .elapsed_ns = 0 } };
    try self.resetSelection();
    self.applyAfterLoad();
    self.invalidate();
}

fn lnkOf(self: *const App, idx: u32) ?[]const u16 {
    const r = self.recent orelse return null;
    if (idx >= r.items.len) return null;
    return r.items[idx].lnk;
}

/// 从最近使用中删除：删掉记录它的 .lnk（目标文件不动）。
pub fn forgetSelection(self: *App) void {
    var n: usize = 0;
    var it = self.selected.iterator(.{});
    var buf: [core.path.max_len + 1]u16 = undefined;
    while (it.next()) |idx| {
        const l = lnkOf(self, @intCast(idx)) orelse continue;
        if (l.len >= buf.len) continue;
        @memcpy(buf[0..l.len], l);
        buf[l.len] = 0;
        if (win32.DeleteFileW(buf[0..l.len :0]).toBool()) n += 1;
    }
    if (n > 0) self.setNotice("已从最近使用中删除 {d} 项（文件本身没有动）", .{n}, false);
    load(self) catch |e| self.report(e);
}

/// 打开文件所在的位置：跳到它所在的文件夹并选中它。
pub fn openLocation(self: *App) void {
    const row = self.focus orelse return;
    const name = self.list.name(self.list.order.items[row]);
    const cut = std.mem.lastIndexOfScalar(u16, name, '\\') orelse return;
    const dir_len = if (cut == 2 and name.len > 1 and name[1] == ':') 3 else cut; // “C:\a.txt” → “C:\”
    const dir = self.gpa.dupe(u16, name[0..dir_len]) catch return;
    defer self.gpa.free(dir);
    const base = self.gpa.dupe(u16, name[cut + 1 ..]) catch return;
    defer self.gpa.free(base);
    self.navigate(dir, .push) catch |e| return self.report(e);
    self.select_after_load.clearRetainingCapacity();
    self.select_after_load.appendSlice(self.gpa, base) catch {};
}

const cmd_open = 1;
const cmd_location = 2;
const cmd_forget = 3;
const cmd_copy_path = 4;
const cmd_properties = 5;
const cmd_refresh = 6;

pub fn contextMenu(self: *App, pt: win32.POINT, on_selection: bool) void {
    const menu = win32.CreatePopupMenu() orelse return;
    defer _ = win32.DestroyMenu(menu);
    if (on_selection and self.selected.count() > 0) {
        _ = win32.AppendMenuW(menu, win32.MF_STRING | win32.MF_DEFAULT, cmd_open, L("打开(&O)"));
        _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_location, L("打开文件所在的位置(&I)"));
        _ = win32.AppendMenuW(menu, win32.MF_SEPARATOR, 0, null);
        _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_forget, L("从最近使用中删除(&D)"));
        _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_copy_path, L("复制路径(&A)"));
        _ = win32.AppendMenuW(menu, win32.MF_SEPARATOR, 0, null);
        _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_properties, L("属性(&R)"));
    } else {
        _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_refresh, L("刷新(&E)"));
    }
    const cmd = win32.TrackPopupMenuEx(menu, win32.TPM_RETURNCMD | win32.TPM_RIGHTBUTTON, pt.x, pt.y, self.hwnd, null);
    switch (cmd) {
        cmd_open => self.openFocused(),
        cmd_location => openLocation(self),
        cmd_forget => forgetSelection(self),
        cmd_copy_path => self.copyPath(),
        cmd_properties => self.invokeOnSelection("properties"),
        cmd_refresh => load(self) catch |e| self.report(e),
        else => {},
    }
}
