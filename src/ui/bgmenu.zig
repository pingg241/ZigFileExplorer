//! 文件夹空白处优先显示常用操作，避免第一次弹出前加载第三方 Shell 扩展。
//! “显示更多选项”或 Shift+右键打开完整的文件夹背景菜单。
//!
//! “新建”直接用系统的 CLSID_NewMenu：里面的项来自注册表里各类型的 ShellNew，还有“快捷方式”向导、
//! 库这类由各自处理程序实现的项，自己读注册表做不全。子菜单在弹出时才填（转发 WM_INITMENUPOPUP）。
//! “新建 → 文件夹”自己做（能撤销）；新建出来的文件进入重命名，和资源管理器一样。
//! 文件夹背景菜单里如果已经带了“新建”，就不再加。

const std = @import("std");
const core = @import("core");
const i18n = core.i18n;
const win32 = @import("../platform/win/win32.zig");
const shell = @import("../platform/win/shell.zig");
const App = @import("App.zig");
const grid = @import("grid.zig");
const columns_mod = @import("columns.zig");
const propcols = @import("propcols.zig");
const libview = @import("libview.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

const shell_first: u32 = 1;
const shell_last: u32 = 0x6FFF;
const new_first: u32 = 0x7000;
const new_last: u32 = 0x7FFF;
// 自己的命令
const id_view: u32 = 0x8000; // + View
const id_sort: u32 = 0x8100; // + 0 名称，+ 1 + i 第 i 列
const id_asc: u32 = 0x8180;
const id_desc: u32 = 0x8181;
const id_group: u32 = 0x8200; // + groups.Key
const id_refresh: u32 = 0x8300;
const id_show: u32 = 0x8400; // + Show
const id_folder_options: u32 = 0x8501;
const id_manage_lib: u32 = 0x8500;
const id_paste: u32 = 0x8502;
const id_new_folder: u32 = 0x8503;
/// 精简菜单里的“显示更多选项”
const id_more: u32 = 0x8504;
const id_pane_preview: u32 = 0x8505;
const id_pane_details: u32 = 0x8506;
/// 命令栏“…”菜单：+ more_items 的序号
const id_more_cmds: usize = 0x8600;
/// “查看 → 显示”里的开关（Win11 资源管理器命令栏“查看 → 显示”那几项）
const Show = enum(u32) { check_boxes, ext, hidden };

fn append(menu: win32.HMENU, flags: u32, id: usize, text: []const u16) void {
    var z: [64:0]u16 = @splat(0);
    const n = @min(text.len, z.len);
    @memcpy(z[0..n], text[0..n]);
    _ = win32.AppendMenuW(menu, flags, id, &z);
}

fn append8(menu: win32.HMENU, flags: u32, id: usize, text: []const u8) void {
    var w: [64]u16 = undefined;
    const n = std.unicode.utf8ToUtf16Le(&w, text) catch return;
    append(menu, flags, id, w[0..n]);
}

fn check(on: bool) u32 {
    return if (on) win32.MF_CHECKED | win32.MFT_RADIOCHECK else 0;
}

fn tick(on: bool) u32 {
    return if (on) win32.MF_CHECKED else 0;
}

/// 剪贴板里有没有能粘贴的东西（命令栏的“粘贴”和精简右键菜单都用它决定是否变灰）。
pub fn clipboardHasFiles() bool {
    if (win32.IsClipboardFormatAvailable(win32.CF_HDROP).toBool()) return true;
    // 非文件系统 Shell 对象没有 CF_HDROP；粘贴时仍可交给 Shell。
    for ([_][*:0]const u16{ L("Shell IDList Array"), L("FileGroupDescriptorW"), L("FileGroupDescriptor") }) |name| {
        const format = win32.RegisterClipboardFormatW(name);
        if (format != 0 and win32.IsClipboardFormatAvailable(format).toBool()) return true;
    }
    return false;
}

/// 各种视图（单选）
fn fillViews(self: *App, view: win32.HMENU) void {
    for (std.enums.values(grid.View)) |v| append8(view, check(self.view == v), id_view + @as(u32, @backingInt(v)), v.label());
}

/// “显示”里的开关（Win11 资源管理器命令栏“查看 → 显示”那几项）
fn fillShow(self: *App, menu: win32.HMENU, panes: bool) void {
    if (panes) {
        append(menu, tick(self.preview.on and self.preview.mode == .details), id_pane_details, i18n.T("详细信息窗格"));
        append(menu, tick(self.preview.on and self.preview.mode == .preview), id_pane_preview, i18n.T("预览窗格"));
        _ = win32.AppendMenuW(menu, win32.MF_SEPARATOR, 0, null);
    }
    append(menu, tick(self.view_opts.check_boxes), id_show + @backingInt(Show.check_boxes), i18n.T("项目复选框"));
    append(menu, tick(self.view_opts.show_ext), id_show + @backingInt(Show.ext), i18n.T("文件扩展名"));
    append(menu, tick(self.view_opts.show_hidden), id_show + @backingInt(Show.hidden), i18n.T("隐藏的项目"));
}

fn fillSort(self: *App, sort: win32.HMENU) void {
    append(sort, check(self.sort_key == .name), id_sort, i18n.T("名称"));
    for (self.columns.slice(), 0..) |c, i| {
        const k = columns_mod.sortKey(c.kind) orelse continue;
        append(sort, check(self.sort_key == k), id_sort + 1 + @as(u32, @intCast(i)), columns_mod.label(c.kind, false));
    }
    _ = win32.AppendMenuW(sort, win32.MF_SEPARATOR, 0, null);
    append(sort, check(self.sort_dir == .asc), id_asc, i18n.T("递增"));
    append(sort, check(self.sort_dir == .desc), id_desc, i18n.T("递减"));
}

fn fillGroup(self: *App, group: win32.HMENU) void {
    for (std.enums.values(core.groups.Key)) |k| {
        if (k == .none or k == .section) continue; // “位置”只在主文件夹里
        // 属性列（尺寸、作者……）和资源管理器一样：列打开了（或正按它分组）才列出来
        if (k.isProp() and self.group_by != k and !self.columns.has(propcols.kindOfGroup(k).?)) continue;
        append8(group, check(self.group_by == k), id_group + @as(u32, @backingInt(k)), k.label());
    }
    _ = win32.AppendMenuW(group, win32.MF_SEPARATOR, 0, null);
    append(group, check(self.group_by == .none), id_group, i18n.T("（无）"));
}

fn viewMenus(self: *App, menu: win32.HMENU) void {
    const view = win32.CreatePopupMenu() orelse return;
    fillViews(self, view);
    _ = win32.AppendMenuW(view, win32.MF_SEPARATOR, 0, null);
    fillShow(self, view, false);
    _ = win32.AppendMenuW(view, win32.MF_SEPARATOR, 0, null);
    append(view, 0, id_folder_options, i18n.T("选项(&O)..."));
    append(menu, win32.MF_POPUP, @intFromPtr(view), i18n.T("查看"));

    const sort = win32.CreatePopupMenu() orelse return;
    fillSort(self, sort);
    append(menu, win32.MF_POPUP, @intFromPtr(sort), i18n.T("排序方式"));

    const group = win32.CreatePopupMenu() orelse return;
    fillGroup(self, group);
    append(menu, win32.MF_POPUP, @intFromPtr(group), i18n.T("分组依据"));

    append(menu, 0, id_refresh, i18n.T("刷新"));
    // 库里的空白处（菜单是默认保存位置那个文件夹的）：多一项“管理库”
    if (libview.inLibrary(self)) append(menu, 0, id_manage_lib, i18n.T("管理库(&M)..."));
    _ = win32.AppendMenuW(menu, win32.MF_SEPARATOR, 0, null);
}

/// 命令栏的下拉菜单：弹在按钮下面，选中的是自己的命令就执行。
fn track(self: *App, menu: win32.HMENU, pt: win32.POINT) void {
    const cmd = win32.TrackPopupMenuEx(menu, win32.TPM_RETURNCMD, pt.x, pt.y, self.hwnd, null);
    if (cmd > 0) own(self, @intCast(cmd));
}

/// 命令栏“排序”：排序方式、递增递减，再加“分组依据”子菜单（Win11 资源管理器的排法）。
pub fn showSort(self: *App, pt: win32.POINT) void {
    const menu = win32.CreatePopupMenu() orelse return;
    defer _ = win32.DestroyMenu(menu);
    fillSort(self, menu);
    _ = win32.AppendMenuW(menu, win32.MF_SEPARATOR, 0, null);
    const group = win32.CreatePopupMenu() orelse return;
    fillGroup(self, group);
    append(menu, win32.MF_POPUP, @intFromPtr(group), i18n.T("分组依据"));
    track(self, menu, pt);
}

/// 命令栏“查看”：各种视图，再加“显示”子菜单（窗格、复选框、扩展名、隐藏项）。
pub fn showView(self: *App, pt: win32.POINT) void {
    const menu = win32.CreatePopupMenu() orelse return;
    defer _ = win32.DestroyMenu(menu);
    fillViews(self, menu);
    _ = win32.AppendMenuW(menu, win32.MF_SEPARATOR, 0, null);
    const show_menu = win32.CreatePopupMenu() orelse return;
    fillShow(self, show_menu, true);
    append(menu, win32.MF_POPUP, @intFromPtr(show_menu), i18n.T("显示"));
    track(self, menu, pt);
}

/// 命令栏“…”：资源管理器放在这里的那几项。
const more_items = [_]struct { cmd: @import("palette.zig").Cmd, text: []const u8 }{
    .{ .cmd = .undo, .text = i18n.t("撤销") },
    .{ .cmd = .redo, .text = i18n.t("重做") },
    .{ .cmd = .select_all, .text = i18n.t("全选") },
    .{ .cmd = .select_none, .text = i18n.t("全部取消") },
    .{ .cmd = .invert_selection, .text = i18n.t("反向选择") },
    .{ .cmd = .copy_path, .text = i18n.t("复制路径") },
    .{ .cmd = .terminal, .text = i18n.t("在终端中打开") },
    .{ .cmd = .properties, .text = i18n.t("属性") },
    .{ .cmd = .folder_options, .text = i18n.t("选项") },
};

pub fn showMore(self: *App, pt: win32.POINT) void {
    const menu = win32.CreatePopupMenu() orelse return;
    defer _ = win32.DestroyMenu(menu);
    for (more_items, 0..) |it, i| {
        append8(menu, 0, id_more_cmds + i, i18n.tr(it.text));
        // 撤销重做、选择、路径和终端、属性选项各成一组
        if (i == 1 or i == 4 or i == 6) _ = win32.AppendMenuW(menu, win32.MF_SEPARATOR, 0, null);
    }
    const cmd = win32.TrackPopupMenuEx(menu, win32.TPM_RETURNCMD, pt.x, pt.y, self.hwnd, null);
    if (cmd <= 0) return;
    const i: usize = @as(usize, @intCast(cmd)) -% id_more_cmds;
    if (i < more_items.len) self.runCommand(more_items[i].cmd);
}

/// 命令栏“新建”：最上面“文件夹”（自己做，能撤销），下面是系统的“新建”菜单（ShellNew 各类型、快捷方式）。
pub fn showNew(self: *App, pt: win32.POINT) void {
    const menu = win32.CreatePopupMenu() orelse return;
    defer _ = win32.DestroyMenu(menu);
    append(menu, 0, id_new_folder, i18n.T("文件夹"));
    var buf: [core.path.max_len + 1]u16 = undefined;
    const path = self.currentPathZ(&buf);
    var newcm: ?*shell.IContextMenu = null;
    defer if (newcm) |n| n.release();
    if (path) |p| {
        if (shell.newMenu(p)) |n| {
            _ = win32.AppendMenuW(menu, win32.MF_SEPARATOR, 0, null);
            if (n.queryContextMenuAt(menu, @intCast(@max(0, win32.GetMenuItemCount(menu))), new_first, new_last, shell.CMF_NORMAL)) {
                newcm = n;
            } else |_| n.release();
        } else |_| {}
    }
    if (newcm) |n| self.menu_handler_new = .init(n);
    defer self.menu_handler_new.deinit();
    const cmd = win32.TrackPopupMenuEx(menu, win32.TPM_RETURNCMD, pt.x, pt.y, self.hwnd, null);
    if (cmd <= 0) return;
    const id: u32 = @intCast(cmd);
    if (id == id_new_folder) return self.newFolder();
    if (id >= new_first and id <= new_last) {
        const n = newcm orelse return;
        const p = path orelse return;
        var vb: [32]u16 = undefined;
        if (n.verb(id - new_first, &vb)) |v| {
            if (std.ascii.eqlIgnoreCase(std.mem.sliceAsBytes(v), std.mem.sliceAsBytes(L("NewFolder")))) return self.newFolder();
        }
        shell.invokeId(n, self.hwnd, id, new_first, pt, 0) catch |e| return self.shellFailed(i18n.t("新建"), e);
        var nb: [260]u16 = undefined;
        if (newItem(self, p, &nb)) |name| self.keepNew(p, name, true);
        self.reloadSilent();
    }
}

/// 菜单里有没有叫“新建”（New）的子菜单（文件夹背景菜单自己带的情况）。
fn hasNewSubmenu(menu: win32.HMENU) bool {
    const n = win32.GetMenuItemCount(menu);
    var i: i32 = 0;
    while (i < n) : (i += 1) {
        if (win32.GetSubMenu(menu, i) == null) continue;
        var buf: [64]u16 = undefined;
        const len = win32.GetMenuStringW(menu, @intCast(i), &buf, buf.len, win32.MF_BYPOSITION);
        if (len <= 0) continue;
        // 去掉 “&” 和 “(&W)” 这类快捷键标记
        var clean: [64]u16 = undefined;
        var k: usize = 0;
        for (buf[0..@intCast(len)]) |c| {
            if (c == '&') continue;
            clean[k] = c;
            k += 1;
        }
        const t = clean[0..k];
        if (std.mem.startsWith(u16, t, i18n.T("新建")) or std.mem.eql(u16, t, L("New"))) return true;
    }
    return false;
}

/// 背景菜单最后一项是“属性”时返回它的位置（“新建”插在它前面，隔一条分隔线），否则插在最后。
fn newIndex(cm: *shell.IContextMenu, menu: win32.HMENU) u32 {
    const n = win32.GetMenuItemCount(menu);
    if (n <= 0) return 0;
    const id = win32.GetMenuItemID(menu, n - 1);
    if (id >= shell_first and id <= shell_last) {
        var vb: [32]u16 = undefined;
        if (cm.verb(id - shell_first, &vb)) |v| {
            if (std.ascii.eqlIgnoreCase(std.mem.sliceAsBytes(v), std.mem.sliceAsBytes(L("properties")))) return @intCast(n - 1);
        }
    }
    return @intCast(n);
}

pub fn show(self: *App, pt: win32.POINT, path: [*:0]const u16) void {
    if (App.keyDown(win32.VK_SHIFT)) return showClassic(self, pt, path);

    const menu = win32.CreatePopupMenu() orelse return;
    defer _ = win32.DestroyMenu(menu);
    viewMenus(self, menu);

    const can_paste = clipboardHasFiles();
    append(menu, if (can_paste) 0 else win32.MF_GRAYED, id_paste, i18n.T("粘贴(&P)"));
    if (win32.CreatePopupMenu()) |new| {
        append(new, 0, id_new_folder, i18n.T("文件夹(&F)"));
        append(menu, win32.MF_POPUP, @intFromPtr(new), i18n.T("新建(&N)"));
    }
    _ = win32.AppendMenuW(menu, win32.MF_SEPARATOR, 0, null);
    append(menu, 0, id_more, i18n.T("显示更多选项(&S)"));
    const cmd = win32.TrackPopupMenuEx(menu, win32.TPM_RETURNCMD | win32.TPM_RIGHTBUTTON, pt.x, pt.y, self.hwnd, null);
    if (cmd <= 0) return;
    switch (@as(u32, @intCast(cmd))) {
        id_paste => self.runCommand(.paste),
        id_new_folder => self.newFolder(),
        id_more => showClassic(self, pt, path),
        else => |id| own(self, id),
    }
}

fn showClassic(self: *App, pt: win32.POINT, path: [*:0]const u16) void {
    const cm = shell.backgroundMenu(path, self.hwnd) catch |e| return self.shellFailed(i18n.t("右键菜单"), e);
    defer cm.release();
    const menu = win32.CreatePopupMenu() orelse return;
    defer _ = win32.DestroyMenu(menu);
    var flags: u32 = shell.CMF_NORMAL | shell.CMF_EXPLORE;
    if (App.keyDown(win32.VK_SHIFT)) flags |= shell.CMF_EXTENDEDVERBS;
    viewMenus(self, menu);
    cm.queryContextMenuAt(menu, @intCast(@max(0, win32.GetMenuItemCount(menu))), shell_first, shell_last, flags) catch |e| return self.shellFailed(i18n.t("右键菜单"), e);

    var newcm: ?*shell.IContextMenu = null;
    defer if (newcm) |n| n.release();
    if (!hasNewSubmenu(menu)) {
        if (shell.newMenu(path)) |n| {
            const at = newIndex(cm, menu);
            if (n.queryContextMenuAt(menu, at, new_first, new_last, shell.CMF_NORMAL)) {
                newcm = n;
                _ = win32.InsertMenuW(menu, at + 1, win32.MF_BYPOSITION | win32.MF_SEPARATOR, 0, null);
            } else |_| n.release();
        } else |_| {}
    }

    self.menu_handler = .init(cm);
    defer self.menu_handler.deinit();
    if (newcm) |n| self.menu_handler_new = .init(n);
    defer self.menu_handler_new.deinit();
    const cmd = win32.TrackPopupMenuEx(menu, win32.TPM_RETURNCMD | win32.TPM_RIGHTBUTTON, pt.x, pt.y, self.hwnd, null);
    if (cmd <= 0) return;
    const id: u32 = @intCast(cmd);
    if (id >= id_view) return own(self, id);
    if (id >= new_first) {
        const n = newcm orelse return;
        var vb: [32]u16 = undefined;
        if (n.verb(id - new_first, &vb)) |v| {
            // “新建 → 文件夹”自己做：能 Ctrl+Z 撤销
            if (std.ascii.eqlIgnoreCase(std.mem.sliceAsBytes(v), std.mem.sliceAsBytes(L("NewFolder")))) return self.newFolder();
        }
        shell.invokeId(n, self.hwnd, id, new_first, pt, 0) catch |e| return self.shellFailed(i18n.t("新建"), e);
        // 新建出来的那一项：选中并进入重命名
        var nb: [260]u16 = undefined;
        if (newItem(self, path, &nb)) |name| self.keepNew(std.mem.span(path), name, true);
        self.reloadSilent();
        return;
    }
    self.runBackgroundCommand(cm, id, shell_first, pt);
}

fn own(self: *App, id: u32) void {
    switch (id) {
        id_refresh => self.refresh() catch |e| self.report(e),
        id_manage_lib => libview.manageFocused(self),
        id_folder_options => self.runCommand(.folder_options),
        id_pane_preview => self.runCommand(.preview),
        id_pane_details => self.runCommand(.details_pane),
        id_show...id_show + 0xFF => {
            const sh = std.enums.fromInt(Show, id - id_show) orelse return;
            self.runCommand(switch (sh) {
                .check_boxes => .toggle_check_boxes,
                .ext => .toggle_ext,
                .hidden => .toggle_hidden,
            });
        },
        id_asc, id_desc => {
            const want: core.entries.Direction = if (id == id_asc) .asc else .desc;
            if (self.sort_dir != want) {
                self.sort_dir = want;
                self.rememberView();
                self.resort();
            }
        },
        else => if (id >= id_group) {
            const k = std.enums.fromInt(core.groups.Key, id - id_group) orelse return;
            self.setGroup(k);
        } else if (id >= id_sort) {
            const i = id - id_sort;
            const key: core.entries.SortKey = if (i == 0) .name else if (i - 1 < self.columns.n) (columns_mod.sortKey(self.columns.cols[i - 1].kind) orelse return) else return;
            if (self.sort_key != key) self.setSort(key);
        } else {
            const v = std.enums.fromInt(grid.View, id - id_view) orelse return;
            grid.setView(self, v);
        },
    }
}

/// 当前列表里没有、磁盘上新出现的那一项（新建之后找它；有几个就取创建时间最新的）。
fn newItem(self: *App, path: [*:0]const u16, buf: *[260]u16) ?[]const u16 {
    var known: std.HashMapUnmanaged([]const u16, void, NameCtx, 80) = .empty;
    defer known.deinit(self.gpa);
    for (0..self.list.len()) |i| known.put(self.gpa, self.list.name(@intCast(i)), {}) catch return null;
    var pat: [core.path.max_len + 3]u16 = undefined;
    const p = std.mem.span(path);
    if (p.len + 2 >= pat.len) return null;
    @memcpy(pat[0..p.len], p);
    var n = p.len;
    if (n > 0 and pat[n - 1] != '\\') {
        pat[n] = '\\';
        n += 1;
    }
    pat[n] = '*';
    pat[n + 1] = 0;
    var fd: win32.WIN32_FIND_DATAW = undefined;
    const h = win32.FindFirstFileExW(pat[0 .. n + 1 :0], win32.FindExInfoBasic, &fd, win32.FindExSearchNameMatch, null, win32.FIND_FIRST_EX_LARGE_FETCH);
    if (h == std.os.windows.INVALID_HANDLE_VALUE) return null;
    defer _ = win32.FindClose(h);
    var best: ?[]const u16 = null;
    var best_t: u64 = 0;
    while (true) {
        const name = std.mem.sliceTo(&fd.cFileName, 0);
        const dot = std.mem.eql(u16, name, L(".")) or std.mem.eql(u16, name, L(".."));
        if (!dot and !known.contains(name)) {
            const t = @as(u64, fd.ftCreationTime.dwHighDateTime) << 32 | fd.ftCreationTime.dwLowDateTime;
            if (best == null or t > best_t) {
                @memcpy(buf[0..name.len], name);
                best = buf[0..name.len];
                best_t = t;
            }
        }
        if (!win32.FindNextFileW(h, &fd).toBool()) break;
    }
    return best;
}

const NameCtx = struct {
    pub fn hash(_: NameCtx, k: []const u16) u64 {
        var h = std.hash.Wyhash.init(0);
        for (k) |c| {
            const l: u16 = if (c >= 'A' and c <= 'Z') c + 32 else c;
            h.update(std.mem.asBytes(&l));
        }
        return h.final();
    }
    pub fn eql(_: NameCtx, a: []const u16, b: []const u16) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| {
            const lx: u16 = if (x >= 'A' and x <= 'Z') x + 32 else x;
            const ly: u16 = if (y >= 'A' and y <= 'Z') y + 32 else y;
            if (lx != ly) return false;
        }
        return true;
    }
};
