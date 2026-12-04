//! 库视图（platform/win/libraries.zig 读出来的库）：
//!   “库”：列出所有库，双击进去
//!   “库\文档”：把这个库包含的所有文件夹的内容合在一起列出来（资源管理器“按文件夹排列”的默认样子），
//!              每一项的名字是完整路径，名称列再分出“所在文件夹”（和搜索结果、最近使用的文件一样）。
//! 列出来的都是真实的文件，打开、删到回收站、复制路径、属性都直接对它们做；
//! 系统右键菜单只能给同一个文件夹里的项目弹（选中的项目跨了文件夹时用我们自己的简短菜单）。

const std = @import("std");
const core = @import("core");
const i18n = core.i18n;
const win32 = @import("../platform/win/win32.zig");
const dirscan = @import("../platform/win/dirscan.zig");
const libraries = @import("../platform/win/libraries.zig");
const App = @import("App.zig");
const recentview = @import("recentview.zig");
const bgmenu = @import("bgmenu.zig");
const shell = @import("../platform/win/shell.zig");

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
    // “库”这一层每次都重读：新建、改名、删除、在系统对话框里管理过的库都要反映出来（读几个小 XML，毫秒级）
    if (!inLibrary(self)) reloadLibs(self);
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

/// 重新读一遍所有库，导航窗格里展开着的“库”也重新列。
pub fn reloadLibs(self: *App) void {
    const fresh = libraries.list(self.gpa, true) catch return;
    self.libs.deinit();
    self.libs = fresh;
    self.nav.libs = &self.libs;
    for (self.nav.nodes.items, 0..) |n, i| {
        if (n.kind != .libraries) continue;
        if (n.expanded) {
            self.nav.collapse(self.gpa, i);
            self.nav.expand(self.gpa, i) catch {};
        }
        return;
    }
    // 原来一个库都没有（导航窗格里没有“库”）
    if (self.libs.items.len > 0) self.nav.setLibraries(self.gpa, &self.libs);
}

/// “库”这一层第 `idx` 项（一个库）的 .library-ms 文件，以 0 结尾。
pub fn fileZ(self: *const App, buf: *[core.path.max_len + 1]u16, idx: u32) ?[:0]const u16 {
    const lib = self.libs.find(self.list.name(idx)) orelse return null;
    if (lib.file.len == 0 or lib.file.len > core.path.max_len) return null;
    @memcpy(buf[0..lib.file.len], lib.file);
    buf[lib.file.len] = 0;
    return buf[0..lib.file.len :0];
}

/// 新建库（“库”里 Ctrl+Shift+N 或右键“新建库”）：在库文件夹里写一个空的 .library-ms，起名“新建库”“新建库 (2)”……，
/// 然后选中它进入重命名，和资源管理器一样。
pub fn newLibrary(self: *App) void {
    const dir = self.libs.dir;
    if (dir.len == 0) return self.setNotice("找不到库文件夹", .{}, true);
    self.endRename(true);
    const base = i18n.T("新建库");
    const ext = L(".library-ms");
    var buf: [core.path.max_len + 1]u16 = undefined;
    var name_buf: [64]u16 = undefined;
    var n: u32 = 1;
    while (n < 1000) : (n += 1) {
        var len: usize = base.len;
        @memcpy(name_buf[0..base.len], base);
        if (n > 1) {
            var tmp: [16]u8 = undefined;
            const suffix = std.fmt.bufPrint(&tmp, " ({d})", .{n}) catch unreachable;
            for (suffix) |c| {
                name_buf[len] = c;
                len += 1;
            }
        }
        const name = name_buf[0..len];
        @memcpy(name_buf[len..][0..ext.len], ext);
        const full = core.path.join(buf[0..core.path.max_len], dir, name_buf[0 .. len + ext.len]) catch return;
        buf[full.len] = 0;
        const h = win32.CreateFileW(buf[0..full.len :0], win32.GENERIC_WRITE, 0, null, win32.CREATE_NEW, win32.FILE_ATTRIBUTE_NORMAL, null);
        if (h == win32.INVALID_HANDLE_VALUE) {
            const err = std.os.windows.GetLastError();
            if (err == .FILE_EXISTS) continue;
            return self.setNotice("新建库失败（{t}）", .{err}, true);
        }
        const xml = core.library.new_library_xml;
        var wrote: u32 = 0;
        const ok = win32.WriteFile(h, xml.ptr, xml.len, &wrote, null).toBool() and wrote == xml.len;
        std.os.windows.CloseHandle(h);
        if (!ok) {
            _ = win32.DeleteFileW(buf[0..full.len :0]);
            return self.setNotice("新建库失败（写不进库文件）", .{}, true);
        }
        self.keepOnly(name, true);
        load(self) catch |e| self.report(e);
        return;
    }
}

/// 给库改名：改的是 .library-ms 的文件名（没写 <name> 的库，名字就是文件名）。
pub fn renameLibrary(self: *App, old: []const u16, new: []const u16) void {
    const lib = self.libs.find(old) orelse return;
    if (lib.named) return self.setNotice("这个库的名字是系统定的，不能在这里改", .{}, true);
    if (std.mem.eql(u16, old, new)) return;
    var a: [core.path.max_len + 1]u16 = undefined;
    var b: [core.path.max_len + 1]u16 = undefined;
    if (lib.file.len > core.path.max_len) return;
    @memcpy(a[0..lib.file.len], lib.file);
    a[lib.file.len] = 0;
    const ext = L(".library-ms");
    if (new.len + ext.len > 255) return self.setNotice("名字太长了", .{}, true);
    var nb: [256]u16 = undefined;
    @memcpy(nb[0..new.len], new);
    @memcpy(nb[new.len..][0..ext.len], ext);
    const pb = core.path.join(b[0..core.path.max_len], self.libs.dir, nb[0 .. new.len + ext.len]) catch return;
    b[pb.len] = 0;
    if (!win32.MoveFileExW(a[0..lib.file.len :0], b[0..pb.len :0], 0).toBool()) {
        const err = std.os.windows.GetLastError();
        if (err == .ALREADY_EXISTS or err == .FILE_EXISTS) return self.setNotice("已经有叫这个名字的库了", .{}, true);
        return self.setNotice("给库改名失败（{t}）", .{err}, true);
    }
    var keep: [256]u16 = undefined;
    @memcpy(keep[0..new.len], new);
    self.keepOnly(keep[0..new.len], false);
    load(self) catch |e| self.report(e);
}

/// 系统的“管理库”对话框（添加 / 删除文件夹、设默认保存位置）。关掉后重读库，当前库的内容也跟着刷新。
pub fn manage(self: *App, lib_label: []const u16) void {
    const lib = self.libs.find(lib_label) orelse return;
    var buf: [core.path.max_len + 1]u16 = undefined;
    if (lib.file.len > core.path.max_len) return;
    @memcpy(buf[0..lib.file.len], lib.file);
    buf[lib.file.len] = 0;
    if (!libraries.showManageUI(buf[0..lib.file.len :0], self.hwnd)) return self.setNotice("打不开“管理库”对话框", .{}, true);
    if (inLibrary(self)) reloadLibs(self);
    load(self) catch |e| self.report(e);
}

/// 当前所在的库，或者“库”这一层焦点所在的那个库的名字。
fn focusedLabel(self: *const App) ?[]const u16 {
    if (inLibrary(self)) return self.path.items[root.len + 1 ..];
    const row = self.focus orelse return null;
    return self.list.name(self.list.order.items[row]);
}

pub fn manageFocused(self: *App) void {
    const label = focusedLabel(self) orelse return self.setNotice("先选中一个库", .{}, false);
    var copy: [260]u16 = undefined;
    if (label.len > copy.len) return;
    @memcpy(copy[0..label.len], label);
    manage(self, copy[0..label.len]);
}

const cmd_open = 1;
const cmd_location = 2;
const cmd_copy_path = 3;
const cmd_recycle = 4;
const cmd_refresh = 5;
const cmd_manage = 6;
const cmd_new = 7;
const cmd_rename = 8;
const cmd_props = 9;

/// 右键菜单（库，也给图库用：两者的列表都是完整路径）。返回 false：交给系统菜单（选中项都在同一个文件夹里）。
pub fn contextMenu(self: *App, pt: win32.POINT, on_selection: bool) bool {
    const gallery = @import("galleryview.zig").active(self);
    const full = inLibrary(self) or gallery;
    if (full and on_selection and self.selected.count() > 0 and sameParent(self)) return false;
    // 库里的空白处：默认保存位置那个文件夹的背景菜单（粘贴、新建都进默认保存位置，和资源管理器一样），外加“管理库”
    if (inLibrary(self) and !(on_selection and self.selected.count() > 0)) {
        if (self.writeDir()) |dir| {
            var buf: [core.path.max_len + 1]u16 = undefined;
            if (dir.len < buf.len) {
                @memcpy(buf[0..dir.len], dir);
                buf[dir.len] = 0;
                bgmenu.show(self, pt, buf[0..dir.len :0]);
                return true;
            }
        }
    }
    const menu = win32.CreatePopupMenu() orelse return true;
    defer _ = win32.DestroyMenu(menu);
    if (on_selection and self.selected.count() > 0) {
        _ = win32.AppendMenuW(menu, win32.MF_STRING | win32.MF_DEFAULT, cmd_open, i18n.T("打开(&O)"));
        if (full) {
            _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_location, i18n.T("打开文件所在的位置(&I)"));
            _ = win32.AppendMenuW(menu, win32.MF_SEPARATOR, 0, null);
            _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_copy_path, i18n.T("复制路径(&A)"));
            _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_recycle, i18n.T("删除(&D)"));
        } else {
            // “库”这一层选中了库
            _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_manage, i18n.T("管理库(&M)..."));
            _ = win32.AppendMenuW(menu, win32.MF_SEPARATOR, 0, null);
            _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_recycle, i18n.T("删除(&D)"));
            _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_rename, i18n.T("重命名(&M)"));
            _ = win32.AppendMenuW(menu, win32.MF_SEPARATOR, 0, null);
            _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_props, i18n.T("属性(&R)"));
        }
    } else {
        if (inLibrary(self)) {
            _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_manage, i18n.T("管理库(&M)..."));
        } else if (!gallery) {
            _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_new, i18n.T("新建库(&N)"));
        }
        _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_refresh, i18n.T("刷新(&E)"));
    }
    const cmd = win32.TrackPopupMenuEx(menu, win32.TPM_RETURNCMD | win32.TPM_RIGHTBUTTON, pt.x, pt.y, self.hwnd, null);
    switch (cmd) {
        cmd_open => self.openFocused(),
        cmd_location => recentview.openLocation(self),
        cmd_copy_path => self.copyPath(),
        cmd_recycle => self.recycleSelection(),
        cmd_refresh => self.refresh() catch |e| self.report(e),
        cmd_manage => manageFocused(self),
        cmd_new => newLibrary(self),
        cmd_rename => self.runCommand(.rename),
        cmd_props => libraryProperties(self),
        else => {},
    }
    return true;
}

/// 库的“属性”：对 .library-ms 执行 Shell 的 properties 动词（就是资源管理器里库的属性页，也能管理位置）。
fn libraryProperties(self: *App) void {
    var set: shell.ItemSet = .{};
    defer set.deinit(self.gpa);
    var buf: [core.path.max_len + 1]u16 = undefined;
    var it = self.selected.iterator(.{});
    while (it.next()) |idx| {
        const p = fileZ(self, &buf, @intCast(idx)) orelse continue;
        set.add(self.gpa, p) catch |e| return self.shellFailed(i18n.t("属性"), e);
    }
    const cm = set.contextMenu(self.gpa, self.hwnd) catch |e| return self.shellFailed(i18n.t("属性"), e);
    defer cm.release();
    shell.invokeVerb(cm, self.hwnd, "properties", 0) catch |e| self.shellFailed(i18n.t("属性"), e);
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
