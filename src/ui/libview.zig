//! 库视图（platform/win/libraries.zig 读出来的库）：
//!   “库”：列出所有库，双击进去
//!   “库\文档”：把这个库包含的所有文件夹的内容合在一起列出来（资源管理器“按文件夹排列”的默认样子），
//!              每一项的名字是完整路径，名称列再分出“所在文件夹”（和搜索结果、最近使用的文件一样）。
//! 列出来的都是真实的文件，打开、删到回收站、复制路径、属性都直接对它们做；
//! 系统右键菜单只能给同一个文件夹里的项目弹（选中的项目跨了文件夹时用我们自己的简短菜单）。

const std = @import("std");
const core = @import("core");
const win32 = @import("../platform/win/win32.zig");
const dirscan = @import("../platform/win/dirscan.zig");
const libraries = @import("../platform/win/libraries.zig");
const App = @import("App.zig");
const recentview = @import("recentview.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

/// 在 `App.path` 里的写法（不是合法的文件系统路径）：“库”和“库\文档”。
pub const root = L("库");

pub fn isLibPath(p: []const u16) bool {
    return std.mem.eql(u16, p, root) or (p.len > root.len + 1 and std.mem.startsWith(u16, p, root) and p[root.len] == '\\') or
        App.eqlIgnoreCase(p, L("shell:Libraries"));
}

/// “shell:Libraries” → “库”，其他原样。
pub fn normalize(p: []const u16) []const u16 {
    return if (App.eqlIgnoreCase(p, L("shell:Libraries"))) root else p;
}

pub fn active(self: *const App) bool {
    return isLibPath(self.path.items);
}

/// 在某个库里面（列表里的名字是完整路径）。
pub fn inLibrary(self: *const App) bool {
    return active(self) and self.path.items.len > root.len;
}

/// 当前库（在“库\xxx”里时）。
pub fn current(self: *const App) ?*const libraries.Lib {
    if (!inLibrary(self)) return null;
    return self.libs.find(self.path.items[root.len + 1 ..]);
}

/// “库\文档”这样的路径。
pub fn pathOf(buf: []u16, label: []const u16) ?[]const u16 {
    if (root.len + 1 + label.len > buf.len) return null;
    @memcpy(buf[0..root.len], root);
    buf[root.len] = '\\';
    @memcpy(buf[root.len + 1 ..][0..label.len], label);
    return buf[0 .. root.len + 1 + label.len];
}

pub fn load(self: *App) !void {
    self.list.deinit(self.gpa);
    self.list = .{ .show_all = !inLibrary(self) };
    var qf: i64 = 1;
    var t0: i64 = 0;
    _ = std.os.windows.ntdll.RtlQueryPerformanceFrequency(&qf);
    _ = std.os.windows.ntdll.RtlQueryPerformanceCounter(&t0);
    if (!inLibrary(self)) {
        for (self.libs.items) |l| try self.list.append(self.gpa, l.label, .{ .attrs = .{ .DIRECTORY = true }, .size = 0, .mtime = 0 });
    } else if (current(self)) |lib| {
        try appendFolders(self, lib.folders);
    } else {
        self.setNotice("找不到这个库", .{}, true);
    }
    try self.sortList();
    var t1: i64 = 0;
    _ = std.os.windows.ntdll.RtlQueryPerformanceCounter(&t1);
    self.status = .{ .ok = .{ .elapsed_ns = @intCast(@divTrunc(@as(i128, t1 - t0) * std.time.ns_per_s, qf)) } };
    try self.resetSelection();
    self.applyAfterLoad();
    self.invalidate();
}

/// 每个文件夹用和文件列表相同的 NtQueryDirectoryFile 扫一遍，名字拼成完整路径追加进列表。
fn appendFolders(self: *App, folders: []const []u16) !void {
    const gpa = self.gpa;
    const buf = try gpa.alignedAlloc(u8, .@"8", dirscan.buffer_size);
    defer gpa.free(buf);
    const nt_buf = try gpa.alloc(u16, core.path.max_len + 8);
    defer gpa.free(nt_buf);
    const full = try gpa.alloc(u16, core.path.max_len);
    defer gpa.free(full);
    var never: std.atomic.Value(u32) = .init(0);
    var failed: usize = 0;
    for (folders) |dir| {
        var tmp: core.entries.List = .{};
        defer tmp.deinit(gpa);
        const nt = core.path.toNt(nt_buf, dir) catch {
            failed += 1;
            continue;
        };
        dirscan.scan(gpa, nt, &tmp, buf[0..dirscan.buffer_size], .{ .current = &never, .mine = 0 }) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => {
                failed += 1;
                continue;
            },
        };
        const s = tmp.items.slice();
        for (0..tmp.len()) |i| {
            const p = core.path.join(full, dir, tmp.name(@intCast(i))) catch continue;
            try self.list.append(gpa, p, .{
                .attrs = s.items(.attrs)[i],
                .size = s.items(.size)[i],
                .mtime = s.items(.mtime)[i],
                .ctime = s.items(.ctime)[i],
                .atime = s.items(.atime)[i],
                .reparse_tag = s.items(.reparse_tag)[i],
            });
        }
    }
    if (failed > 0) self.setNotice("这个库里有 {d} 个文件夹打不开（可能已经移走或断开）", .{failed}, true);
}

/// 打开选中项：在“库”里就是进那个库。返回 true 表示处理了。
pub fn openFocused(self: *App) bool {
    if (inLibrary(self) or !active(self)) return false;
    const row = self.focus orelse return true;
    const label = self.list.name(self.list.order.items[row]);
    var buf: [300]u16 = undefined;
    const p = pathOf(&buf, label) orelse return true;
    const d = self.gpa.dupe(u16, p) catch return true;
    defer self.gpa.free(d);
    self.navigate(d, .push) catch |e| self.report(e);
    return true;
}

/// 选中的项目在不在同一个文件夹里（系统右键菜单、复制、属性只能对同一个文件夹里的项目做）。
pub fn sameParent(self: *const App) bool {
    var first: ?[]const u16 = null;
    var it = self.selected.iterator(.{});
    while (it.next()) |idx| {
        const n = self.list.name(@intCast(idx));
        const dir = n[0 .. std.mem.lastIndexOfScalar(u16, n, '\\') orelse 0];
        if (first) |f| {
            if (!App.eqlIgnoreCase(f, dir) or f.len != dir.len) return false;
        } else first = dir;
    }
    return true;
}

const cmd_open = 1;
const cmd_location = 2;
const cmd_copy_path = 3;
const cmd_recycle = 4;
const cmd_refresh = 5;

/// 右键菜单。返回 false：交给系统菜单（选中项都在同一个文件夹里）。
pub fn contextMenu(self: *App, pt: win32.POINT, on_selection: bool) bool {
    if (inLibrary(self) and on_selection and self.selected.count() > 0 and sameParent(self)) return false;
    const menu = win32.CreatePopupMenu() orelse return true;
    defer _ = win32.DestroyMenu(menu);
    if (on_selection and self.selected.count() > 0) {
        _ = win32.AppendMenuW(menu, win32.MF_STRING | win32.MF_DEFAULT, cmd_open, L("打开(&O)"));
        if (inLibrary(self)) {
            _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_location, L("打开文件所在的位置(&I)"));
            _ = win32.AppendMenuW(menu, win32.MF_SEPARATOR, 0, null);
            _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_copy_path, L("复制路径(&A)"));
            _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_recycle, L("删除(&D)"));
        }
    } else {
        _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_refresh, L("刷新(&E)"));
    }
    const cmd = win32.TrackPopupMenuEx(menu, win32.TPM_RETURNCMD | win32.TPM_RIGHTBUTTON, pt.x, pt.y, self.hwnd, null);
    switch (cmd) {
        cmd_open => self.openFocused(),
        cmd_location => recentview.openLocation(self),
        cmd_copy_path => self.copyPath(),
        cmd_recycle => self.recycleSelection(),
        cmd_refresh => load(self) catch |e| self.report(e),
        else => {},
    }
    return true;
}

test "库路径" {
    try std.testing.expect(isLibPath(root));
    try std.testing.expect(isLibPath(L("库\\文档")));
    try std.testing.expect(isLibPath(L("shell:libraries")));
    try std.testing.expect(!isLibPath(L("库房")));
    try std.testing.expect(!isLibPath(L("库\\")));
    var b: [16]u16 = undefined;
    try std.testing.expectEqualSlices(u16, L("库\\图片"), pathOf(&b, L("图片")).?);
}
