//! “主文件夹”和“最近使用的文件”视图：列出系统“最近使用的项目”里记的文件和文件夹，
//! 按使用时间从新到旧（platform/win/recent.zig）。
//!
//! “主文件夹”（导航窗格最上面那一项，Windows 11 资源管理器的 Home）在前面再加上快速访问里的文件夹
//! （和导航窗格的固定项同一份，见 quickpins.zig），按“快速访问 / 最近使用的文件”两组分开显示；
//! 在快速访问那一组里按 Delete 是从快速访问取消固定。
//!
//! 列表里每一项的名字是目标的完整路径（和回收站、搜索结果一样，名称列再分出“所在文件夹”），
//! “修改日期”列显示最近使用的时间。
//!   * Enter / 双击：打开（文件夹就进去）
//!   * Delete：从最近使用中删除（只删记录，不动文件本身）
//!   * 右键：打开、打开文件所在的位置、从最近使用中删除、复制路径、属性

const std = @import("std");
const core = @import("core");
const i18n = core.i18n;
const win32 = @import("../platform/win/win32.zig");
const recent = @import("../platform/win/recent.zig");
const App = @import("App.zig");
const quickpins = @import("quickpins.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

/// 在 `App.path` 里的写法（不是合法的文件系统路径）。
pub const path = L("最近使用的文件");

pub const home_path = L("主文件夹");

pub fn isRecentPath(p: []const u16) bool {
    return std.mem.eql(u16, p, path) or App.eqlIgnoreCase(p, L("shell:Recent"));
}

pub fn isHomePath(p: []const u16) bool {
    return std.mem.eql(u16, p, home_path);
}

/// “最近使用的文件”或者“主文件夹”。
pub fn active(self: *const App) bool {
    return std.mem.eql(u16, self.path.items, path) or home(self);
}

pub fn home(self: *const App) bool {
    return std.mem.eql(u16, self.path.items, home_path);
}

/// 主文件夹里第 `idx` 项（条目下标）是不是快速访问里的文件夹。
pub fn isQuick(self: *const App, idx: u32) bool {
    return home(self) and idx < self.home_quick;
}

/// 主文件夹里第 `idx` 项是不是“收藏”里的文件。
pub fn isFav(self: *const App, idx: u32) bool {
    return home(self) and idx >= self.home_quick and idx < self.home_quick + self.home_fav;
}

pub fn clear(self: *App) void {
    if (self.recent) |*r| r.deinit();
    self.recent = null;
    self.home_quick = 0;
    self.home_fav = 0;
}

pub fn load(self: *App) !void {
    clear(self);
    self.list.deinit(self.gpa);
    self.list = .{ .show_all = true };
    if (home(self)) {
        // 快速访问的文件夹在前（条目下标 0 .. home_quick），时间列是文件夹的修改时间
        // 再后面是“收藏”的文件（Windows 11 的“添加到收藏夹”），时间列也是修改时间
        for (self.quick_paths.items) |q| {
            if (try appendPath(self, q)) self.home_quick += 1;
        }
        for (self.fav_paths.items) |q| {
            if (try appendPath(self, q)) self.home_fav += 1;
        }
    }
    // 文件夹选项“隐私 → 显示最近使用的文件”关掉时，主文件夹里不列最近使用的文件（资源管理器也是）
    if (!home(self) or self.view_opts.show_recent) {
        self.recent = try recent.list(self.gpa, true);
        for (self.recent.?.items) |it| {
            try self.list.append(self.gpa, it.target, .{ .attrs = @bitCast(it.attrs), .size = it.size, .mtime = it.used });
        }
    }
    try self.sortList();
    self.status = .{ .ok = .{ .elapsed_ns = 0 } };
    try self.resetSelection();
    self.applyAfterLoad();
    self.invalidate();
}

/// 按路径读属性加进列表；文件不在了（拔掉的盘、删掉的文件）就跳过。
fn appendPath(self: *App, q: []const u16) !bool {
    var zbuf: [core.path.max_len + 1]u16 = undefined;
    if (q.len >= zbuf.len) return false;
    @memcpy(zbuf[0..q.len], q);
    zbuf[q.len] = 0;
    var fa: win32.WIN32_FILE_ATTRIBUTE_DATA = undefined;
    if (!win32.GetFileAttributesExW(zbuf[0..q.len :0], win32.GetFileExInfoStandard, &fa).toBool()) return false;
    const mt: i64 = @bitCast(@as(u64, fa.ftLastWriteTime[1]) << 32 | fa.ftLastWriteTime[0]);
    const attrs: core.entries.Attributes = @bitCast(fa.dwFileAttributes);
    const size: u64 = if (attrs.DIRECTORY) 0 else @as(u64, fa.nFileSizeHigh) << 32 | fa.nFileSizeLow;
    try self.list.append(self.gpa, q, .{ .attrs = attrs, .size = size, .mtime = mt });
    return true;
}

fn lnkOf(self: *const App, idx: u32) ?[]const u16 {
    const r = self.recent orelse return null;
    const first = self.home_quick + self.home_fav;
    if (idx < first) return null;
    const i = idx - first;
    if (i >= r.items.len) return null;
    return r.items[i].lnk;
}

/// 选中的项里有没有快速访问的文件夹（主文件夹里）。
fn quickSelected(self: *const App) bool {
    var it = self.selected.iterator(.{});
    while (it.next()) |idx| {
        if (isQuick(self, @intCast(idx))) return true;
    }
    return false;
}

/// 选中的项里有没有收藏的文件（主文件夹里）。
fn favSelected(self: *const App) bool {
    var it = self.selected.iterator(.{});
    while (it.next()) |idx| {
        if (isFav(self, @intCast(idx))) return true;
    }
    return false;
}

/// 从最近使用中删除：删掉记录它的 .lnk（目标文件不动）。
/// 主文件夹里选中的是快速访问的文件夹：从快速访问取消固定（快速访问读完会再刷新这一页）。
pub fn forgetSelection(self: *App) void {
    if (quickSelected(self) or favSelected(self)) return quickpins.pin(self, false);
    var n: usize = 0;
    var next_buf: std.ArrayList(u16) = .empty;
    defer next_buf.deinit(self.gpa);
    self.keepAfterDelete(self.nextAfterDelete(&next_buf));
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
        _ = win32.AppendMenuW(menu, win32.MF_STRING | win32.MF_DEFAULT, cmd_open, i18n.T("打开(&O)"));
        _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_location, i18n.T("打开文件所在的位置(&I)"));
        _ = win32.AppendMenuW(menu, win32.MF_SEPARATOR, 0, null);
        if (quickSelected(self))
            _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_forget, i18n.T("从快速访问取消固定(&U)"))
        else if (favSelected(self))
            _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_forget, i18n.T("从收藏夹中删除(&F)"))
        else
            _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_forget, i18n.T("从最近使用中删除(&D)"));
        _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_copy_path, i18n.T("复制路径(&A)"));
        _ = win32.AppendMenuW(menu, win32.MF_SEPARATOR, 0, null);
        _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_properties, i18n.T("属性(&R)"));
    } else {
        _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_refresh, i18n.T("刷新(&E)"));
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
