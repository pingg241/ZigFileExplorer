//! 地址栏，和 Windows 11 资源管理器的用法一致：
//!   * 面包屑：每一级是一个按钮，点它回到那一级；段后的箭头列出这一级下面的子文件夹（下拉菜单）；
//!     放不下时最前面的几级收进“«”菜单。
//!   * 点空白处、Ctrl+L、Alt+D 或 F4 变成可输入的路径框（系统 EDIT 控件，带 SHAutoComplete
//!     的路径自动补全）。回车跳转：文件夹直接打开；文件、程序名、网址交给 ShellExecuteW，
//!     和在资源管理器地址栏里输入的效果一样；支持 %环境变量%、相对路径和 `..`。
//!
//! 每段文字的宽度只在换目录时用 DirectWrite 测一次，之后每帧只做加法。

const std = @import("std");
const core = @import("core");
const i18n = core.i18n;
const win32 = @import("../platform/win/win32.zig");
const d2d = @import("../platform/win/d2d.zig");
const folderscan = @import("folderscan.zig");
const App = @import("App.zig");
const devview = @import("devview.zig");
const sftpview = @import("sftpview.zig");
const binview = @import("binview.zig");
const recentview = @import("recentview.zig");
const libview = @import("libview.zig");
const networkview = @import("networkview.zig");
const galleryview = @import("galleryview.zig");
const icons = @import("icons.zig");
const wsl = @import("../platform/win/wsl.zig");
const ziparchive = @import("../platform/win/ziparchive.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;
const entries = core.entries;

pub const Crumb = struct {
    label_start: u32,
    label_end: u32,
    /// 点击后去 `path[0..prefix_end]`；0 = “此电脑”。
    prefix_end: u32,
    /// 文字宽度（DIP）
    w: f32,
};

const item_pad: f32 = 7;
const chev_w: f32 = 16;
const overflow_w: f32 = 26;
const inset: f32 = 3;
/// 最前面当前位置的小图标（Windows 11 资源管理器地址栏左端那个）占的宽度
const lead_w: f32 = 26;
fn computer() []const u16 {
    return i18n.T("此电脑");
}

/// 虚拟位置的内部名字（路径的第一段，中文）。英文界面显示英文名，地址栏里输入英文名也认。
const virtual_roots = [_][]const u8{ "此电脑", "回收站", "最近使用的文件", "主文件夹", "库", "图库", "网络" };

/// 第一段是虚拟位置的话换成 `to_english` 那边的名字，写进 `buf`；不是就原样返回 `p`。
fn swapRoot(buf: []u16, p: []const u16, to_english: bool) []const u16 {
    const end = std.mem.indexOfScalar(u16, p, '\\') orelse p.len;
    const head = p[0..end];
    inline for (virtual_roots) |zh| {
        const zh16 = comptime L(zh);
        const en16 = comptime L(i18n.en(zh));
        const from: []const u16 = if (to_english) zh16 else en16;
        const to: []const u16 = if (to_english) en16 else zh16;
        if (App.eqlIgnoreCase(head, from)) {
            const rest = p[end..];
            if (to.len + rest.len > buf.len) return p;
            @memcpy(buf[0..to.len], to);
            @memcpy(buf[to.len..][0..rest.len], rest);
            return buf[0 .. to.len + rest.len];
        }
    }
    return p;
}

/// 地址栏（编辑时、读屏取值）显示的路径。
pub fn displayPath(buf: []u16, p: []const u16) []const u16 {
    if (p.len == 0) return computer();
    return if (i18n.english) swapRoot(buf, p, true) else p;
}
/// Segoe Fluent Icons / MDL2 Assets 的 ChevronRight（E76C）。
const glyph_chevron_right: u16 = 0xE76C;

/// 路径变了以后重算每段文字的宽度。
pub fn rebuild(self: *App) void {
    cancelChild(self);
    self.nav.reveal_waiting = null;
    self.crumbs.clearRetainingCapacity();
    const dw = self.gfx.dw;
    const f = self.gfx.address;
    self.crumbs.append(self.gpa, .{ .label_start = 0, .label_end = 0, .prefix_end = 0, .w = dw.measure(computer(), f) }) catch return;
    if (self.flatView()) {
        // 回收站 / 最近使用的文件：此电脑 › 回收站（点它就是它自己）
        const n = self.path.items.len;
        self.crumbs.append(self.gpa, .{ .label_start = 0, .label_end = @intCast(n), .prefix_end = @intCast(n), .w = dw.measure(i18n.tr16(self.path.items), f) }) catch return;
        return;
    }
    if (sftpview.active(self)) {
        // sftp://用户@主机 › home › 用户 › …
        var cs: std.ArrayList(sftpview.Crumb) = .empty;
        defer cs.deinit(self.gpa);
        sftpview.crumbs(self.path.items, &cs, self.gpa);
        const p = self.path.items;
        for (cs.items) |c| self.crumbs.append(self.gpa, .{ .label_start = @intCast(c.label_start), .label_end = @intCast(c.label_end), .prefix_end = @intCast(c.prefix_end), .w = dw.measure(p[c.label_start..c.label_end], f) }) catch return;
        return;
    }
    if (devview.active(self)) {
        // 此电脑 › 设备 › 内部共享存储空间 › DCIM
        const p = self.path.items;
        var i: usize = devview.computer.len + 1;
        while (i < p.len) {
            const end = std.mem.indexOfScalarPos(u16, p, i, '\\') orelse p.len;
            if (end > i) self.crumbs.append(self.gpa, .{ .label_start = @intCast(i), .label_end = @intCast(end), .prefix_end = @intCast(end), .w = dw.measure(p[i..end], f) }) catch return;
            i = end + 1;
        }
        return;
    }
    var it = core.path.crumbs(self.path.items);
    while (it.next()) |c| {
        self.crumbs.append(self.gpa, .{
            .label_start = @intCast(c.label_start),
            .label_end = @intCast(c.label_end),
            .prefix_end = @intCast(c.prefix_end),
            .w = dw.measure(if (wsl.isRoot(self.path.items[0..c.prefix_end])) wsl.label else crumbText(self.path.items, c.label_start, c.label_end), f),
        }) catch return;
    }
}

fn label(self: *const App, i: usize) []const u16 {
    const c = self.crumbs.items[i];
    if (c.prefix_end == 0) return computer();
    if (wsl.isRoot(self.path.items[0..c.prefix_end])) return wsl.label;
    return crumbText(self.path.items, c.label_start, c.label_end);
}

/// 一段的文字；第一段是虚拟位置（回收站、库……）的话英文界面显示英文名。
fn crumbText(p: []const u16, start: usize, end: usize) []const u16 {
    const t = p[start..end];
    if (sftpview.isSftpPath(p)) return t;
    return if (start == 0) i18n.tr16(t) else t;
}

/// 从第几段开始显示（前面的收进“«”）。
fn firstVisible(self: *const App) usize {
    const a = self.addressRect();
    const avail = a.right - a.left - 2 * inset - lead_w;
    const items = self.crumbs.items;
    var first = items.len;
    var total: f32 = 0;
    while (first > 0) {
        const w = items[first - 1].w + 2 * item_pad + chev_w;
        const need = total + w + @as(f32, if (first - 1 > 0) overflow_w else 0);
        // 最后一段无论多长都显示（文字自己截断）
        if (need > avail and first < items.len) break;
        total += w;
        first -= 1;
    }
    return first;
}

/// 依次给出每个可见段的按钮和箭头的位置。
const Boxes = struct {
    self: *const App,
    i: usize,
    x: f32,
    right: f32,
    top: f32,
    bottom: f32,

    const Box = struct { i: usize, label: d2d.RectF, chev: d2d.RectF };

    fn next(b: *Boxes) ?Box {
        if (b.i >= b.self.crumbs.items.len or b.x >= b.right) return null;
        const c = b.self.crumbs.items[b.i];
        const lr = @min(b.x + c.w + 2 * item_pad, b.right - chev_w);
        const box: Box = .{
            .i = b.i,
            .label = .{ .left = b.x, .top = b.top, .right = lr, .bottom = b.bottom },
            .chev = .{ .left = lr, .top = b.top, .right = lr + chev_w, .bottom = b.bottom },
        };
        b.x = lr + chev_w;
        b.i += 1;
        return box;
    }
};

fn boxes(self: *const App, first: usize) Boxes {
    const a = self.addressRect();
    return .{
        .self = self,
        .i = first,
        .x = a.left + inset + lead_w + @as(f32, if (first > 0) overflow_w else 0),
        .right = a.right - inset,
        .top = a.top + inset,
        .bottom = a.bottom - inset,
    };
}

fn overflowRect(self: *const App) d2d.RectF {
    const a = self.addressRect();
    return .{ .left = a.left + inset + lead_w, .top = a.top + inset, .right = a.left + inset + lead_w + overflow_w - 2, .bottom = a.bottom - inset };
}

fn inside(r: d2d.RectF, x: f32) bool {
    return x >= r.left and x < r.right;
}

/// 地址栏里的命中测试（调用方已确认点在地址栏矩形内）。
pub fn hitTest(self: *const App, x: f32) App.Hit {
    if (self.edit != null and self.edit_kind == .address) return .address;
    const first = firstVisible(self);
    if (first > 0 and inside(overflowRect(self), x)) return .crumb_overflow;
    var it = boxes(self, first);
    while (it.next()) |b| {
        if (inside(b.label, x)) return .{ .crumb = @intCast(b.i) };
        if (inside(b.chev, x)) return .{ .crumb_chev = @intCast(b.i) };
    }
    return .address;
}

pub fn isAddressHit(hit: App.Hit) bool {
    return switch (hit) {
        .address, .crumb, .crumb_chev, .crumb_overflow => true,
        else => false,
    };
}

pub fn paint(self: *App, p: App.Painter, hit: App.Hit) void {
    const pal = self.pal;
    const a = self.addressRect();
    const editing = self.edit != null and self.edit_kind == .address;
    p.fillRound(a, App.corner, pal.field);
    p.strokeRound(App.insetRect(a, 0.5), App.corner, if (editing) pal.accent else if (isAddressHit(hit)) pal.text3 else pal.field_border, 1);
    if (editing) return; // 输入框盖在上面

    // 当前位置的图标（取不到就画通用的文件夹）
    const ix = a.left + inset + 5;
    const cy = (a.top + a.bottom) / 2;
    if (!self.drawSystemIcon(p, locationAsk(self.path.items), ix, cy, 1)) App.drawFolderIcon(p, pal, ix, cy);

    const first = firstVisible(self);
    if (first > 0) {
        const r = overflowRect(self);
        if (hit == .crumb_overflow) p.fillRound(r, App.corner, pal.hover);
        p.text(L("«"), self.gfx.hint, r, pal.text2);
    }
    var it = boxes(self, first);
    while (it.next()) |b| {
        const on_label = hit == .crumb and hit.crumb == b.i;
        const on_chev = (hit == .crumb_chev and hit.crumb_chev == b.i) or (if (self.menu_crumb) |m| m == b.i else false);
        if (on_label or on_chev) {
            // 整段淡底，鼠标所在的那一半再深一点（和资源管理器一样）
            p.fillRound(.{ .left = b.label.left, .top = b.label.top, .right = b.chev.right, .bottom = b.label.bottom }, App.corner, pal.hover);
            p.fillRound(if (on_label) b.label else b.chev, App.corner, pal.press);
        }
        p.text(label(self, b.i), self.gfx.address, .{ .left = b.label.left + item_pad, .top = b.label.top, .right = b.label.right - 2, .bottom = b.label.bottom }, pal.text);
        if (self.gfx.chevron) |f| {
            const g = [1]u16{glyph_chevron_right};
            p.text(&g, f, b.chev, pal.text2);
        } else {
            p.text(L("›"), self.gfx.address, b.chev, pal.text2);
        }
    }
}

/// 一个位置的图标（地址栏左端、标签页上用）：此电脑、回收站、主文件夹这些虚拟位置都用系统 Shell 节点的图标，
/// 驱动器、普通文件夹按路径取，和资源管理器显示的是同一个。
pub fn locationAsk(p: []const u16) icons.Ask {
    const ns = icons.namespace;
    if (p.len == 0) return .{ .kind = .shell, .id = ns.this_pc };
    if (binview.isBinPath(p)) return .{ .kind = .shell, .id = ns.recycle_bin };
    if (recentview.isHomePath(p)) return .{ .kind = .shell, .id = ns.home };
    if (galleryview.isGalleryPath(p)) return .{ .kind = .shell, .id = ns.gallery };
    if (networkview.isNetworkPath(p)) return .{ .kind = .shell, .id = ns.network };
    if (std.mem.eql(u16, p, libview.root)) return .{ .kind = .shell, .id = ns.libraries };
    if (wsl.isRoot(p)) return .{ .kind = .shell, .id = wsl.shell_id };
    if (p.len >= 2 and p[0] == ':' and p[1] == ':') return .{ .kind = .shell, .id = p };
    if (p.len <= 3 and p.len >= 2 and p[1] == ':') return .{ .kind = .drive, .id = p[0..2] };
    const trimmed = std.mem.trimEnd(u16, p, L("\\"));
    const cut = std.mem.lastIndexOfScalar(u16, trimmed, '\\') orelse return .{ .kind = .folder };
    if (cut == 0) return .{ .kind = .folder };
    return .{ .kind = .file, .dir = trimmed[0..cut], .id = trimmed[cut + 1 ..], .attrs = win32.FILE_ATTRIBUTE_DIRECTORY };
}

/// 左键按下地址栏。
pub fn onMouseDown(self: *App, hit: App.Hit) void {
    switch (hit) {
        .crumb => |i| goCrumb(self, i),
        .crumb_chev => |i| childMenu(self, i),
        .crumb_overflow => overflowMenu(self),
        .address => beginEdit(self),
        else => {},
    }
}

fn goCrumb(self: *App, i: usize) void {
    const c = self.crumbs.items[i];
    if (c.prefix_end == self.path.items.len) return self.refresh() catch |e| self.report(e);
    // 先复制出来：navigate 会改写 self.path
    var buf: [core.path.max_len]u16 = undefined;
    const target = buf[0..c.prefix_end];
    @memcpy(target, self.path.items[0..c.prefix_end]);
    self.navigate(target, .push) catch |e| self.report(e);
}

fn screenPoint(self: *App, x: f32, y: f32) win32.POINT {
    const k = self.dpi / 96;
    var pt: win32.POINT = .{ .x = @intFromFloat(x * k), .y = @intFromFloat(y * k) };
    _ = win32.ClientToScreen(self.hwnd, &pt);
    return pt;
}

/// “«”：被收起来的上级目录，最近的在最上面。
fn overflowMenu(self: *App) void {
    const first = firstVisible(self);
    if (first == 0) return;
    const menu = win32.CreatePopupMenu() orelse return;
    defer _ = win32.DestroyMenu(menu);
    var zbuf: [core.path.max_len + 1]u16 = undefined;
    var i = first;
    while (i > 0) {
        i -= 1;
        const s = label(self, i);
        if (s.len >= zbuf.len) continue;
        @memcpy(zbuf[0..s.len], s);
        zbuf[s.len] = 0;
        _ = win32.AppendMenuW(menu, win32.MF_STRING, i + 1, zbuf[0..s.len :0]);
    }
    const r = overflowRect(self);
    const pt = screenPoint(self, r.left, r.bottom + 2);
    const cmd = win32.TrackPopupMenuEx(menu, win32.TPM_RETURNCMD | win32.TPM_LEFTALIGN | win32.TPM_TOPALIGN, pt.x, pt.y, self.hwnd, null);
    if (cmd > 0) goCrumb(self, @intCast(cmd - 1));
}

/// 段后的箭头：列出这一级下面的子文件夹（“此电脑”列出驱动器），选中就进去。
/// 文件系统扫描在后台；完成时只有仍然对应同一个地址栏的选择才会弹菜单。
fn childMenu(self: *App, i: usize) void {
    const toggled = self.menu_crumb_job != null and (if (self.menu_crumb) |current| current == i else false);
    cancelChild(self);
    if (toggled) return;
    const c = self.crumbs.items[i];
    const dir = self.path.items[0..c.prefix_end];
    if (dir.len != 0 and !wsl.isRoot(dir)) {
        if (core.path.kind(dir) == null) return;
        const scans = self.nav.scans orelse return;
        self.menu_crumb_job = scans.start(.address, dir, .{ .visibility = .{ .hide_hidden = true } }) catch |e|
            return self.setNotice("无法列出子文件夹（{t}）", .{e}, true);
        self.menu_crumb = @intCast(i);
        self.invalidate();
        return;
    }
    // 原生菜单消息循环可以重入；WSL 根路径在菜单返回前要保留自己的副本。
    const dir_copy = self.gpa.dupe(u16, dir) catch return;
    defer self.gpa.free(dir_copy);

    var list: entries.List = .{};
    defer list.deinit(self.gpa);
    if (dir.len == 0) {
        const mask = win32.GetLogicalDrives();
        for (0..26) |l| {
            if (mask & (@as(u32, 1) << @intCast(l)) == 0) continue;
            const name = [_]u16{ 'A' + @as(u16, @intCast(l)), ':' };
            list.append(self.gpa, &name, .{ .attrs = .{ .DIRECTORY = true }, .size = 0, .mtime = 0 }) catch return;
        }
    } else if (wsl.isRoot(dir)) {
        if (wsl.Reader.open()) |r| {
            var reader = r;
            defer reader.close();
            var buf: [256]u16 = undefined;
            while (reader.next(&buf)) |name| {
                list.append(self.gpa, name, .{ .attrs = .{ .DIRECTORY = true }, .size = 0, .mtime = 0 }) catch return;
            }
        }
    }
    list.sort(self.gpa, .name, .asc) catch return;
    showChild(self, i, dir_copy, &list);
}

pub fn cancelChild(self: *App) void {
    if (self.menu_crumb_job == null) return;
    self.menu_crumb_job = null;
    self.menu_crumb = null;
    self.invalidate();
}

pub fn onChildDone(self: *App, job: *const folderscan.Job) void {
    if (self.menu_crumb_job != job.id) return;
    const i = self.menu_crumb orelse return cancelChild(self);
    cancelChild(self);
    if (i >= self.crumbs.items.len or self.edit != null or i < firstVisible(self)) return;
    const end = self.crumbs.items[i].prefix_end;
    if (end > self.path.items.len or !std.mem.eql(u16, self.path.items[0..end], job.path)) return;
    if (job.failure) |e| return self.setNotice("无法打开这个文件夹（{t}）", .{e}, true);
    showChild(self, i, job.path, &job.list);
}

fn showChild(self: *App, i: usize, dir: []const u16, list: *const entries.List) void {
    const menu = win32.CreatePopupMenu() orelse return;
    defer _ = win32.DestroyMenu(menu);
    // 下一级（当前路径里的下一段）在菜单里加粗不好做，改成把它排在原位、用勾号标出
    const next_name: ?[]const u16 = if (i + 1 < self.crumbs.items.len) label(self, i + 1) else null;
    const attrs = list.items.items(.attrs);
    const max_items = 1000; // 菜单太长没法用，超过部分提示用地址栏输入
    var shown: usize = 0;
    var zbuf: [300]u16 = undefined;
    for (list.order.items) |idx| {
        if (!attrs[idx].DIRECTORY or attrs[idx].HIDDEN) continue;
        const name = list.name(idx);
        if (name.len + 1 >= zbuf.len) continue;
        if (shown == max_items) {
            _ = win32.AppendMenuW(menu, win32.MF_STRING | win32.MF_GRAYED, 0, i18n.T("……（更多请在地址栏输入）"));
            break;
        }
        @memcpy(zbuf[0..name.len], name);
        zbuf[name.len] = 0;
        const checked: u32 = if (next_name) |n| (if (std.mem.eql(u16, n, name)) win32.MF_CHECKED else 0) else 0;
        _ = win32.AppendMenuW(menu, win32.MF_STRING | checked, idx + 1, zbuf[0..name.len :0]);
        shown += 1;
    }
    if (shown == 0) _ = win32.AppendMenuW(menu, win32.MF_STRING | win32.MF_GRAYED, 0, i18n.T("（没有子文件夹）"));

    var it = boxes(self, firstVisible(self));
    var at: d2d.RectF = self.addressRect();
    while (it.next()) |b| if (b.i == i) {
        at = b.chev;
        break;
    };
    self.menu_crumb = @intCast(i);
    self.invalidate();
    const pt = screenPoint(self, at.left, at.bottom + 2);
    const cmd = win32.TrackPopupMenuEx(menu, win32.TPM_RETURNCMD | win32.TPM_LEFTALIGN | win32.TPM_TOPALIGN, pt.x, pt.y, self.hwnd, null);
    self.menu_crumb = null;
    self.invalidate();
    if (cmd <= 0 or self.nav.scans == null) return;

    const name = list.name(@intCast(cmd - 1));
    const out = self.gpa.alloc(u16, core.path.max_len) catch return;
    defer self.gpa.free(out);
    const target = if (dir.len == 0) blk: {
        out[0] = name[0];
        out[1] = ':';
        out[2] = '\\';
        break :blk out[0..3];
    } else core.path.join(out, dir, name) catch return;
    self.navigate(target, .push) catch |e| self.report(e);
}

// ---------------------------------------------------------------- 路径输入

pub fn beginEdit(self: *App) void {
    cancelChild(self);
    if (self.edit != null) {
        if (self.edit_kind == .address) _ = win32.SetFocus(self.edit.?);
        return;
    }
    const a = self.addressRect();
    var db: [core.path.max_len]u16 = undefined;
    const text = displayPath(&db, self.path.items);
    const edit = self.createEdit(text, .{ .left = a.left + 8, .top = a.top + 7, .right = a.right - 6, .bottom = a.bottom - 6 }, core.path.max_len, false) orelse return;
    self.edit_kind = .address;
    _ = win32.SHAutoComplete(edit, win32.SHACF_FILESYSTEM);
    _ = win32.SendMessageW(edit, win32.EM_SETSEL, 0, -1);
    self.invalidate();
}

/// 回车：按资源管理器的规则解释输入。
pub fn commit(self: *App, raw: []u16) void {
    var s: []u16 = raw;
    // 去掉首尾空格和成对引号（从别处复制来的路径常带引号）
    while (s.len > 0 and (s[0] == ' ' or s[0] == '\t')) s = s[1..];
    while (s.len > 0 and (s[s.len - 1] == ' ' or s[s.len - 1] == '\t')) s = s[0 .. s.len - 1];
    if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"') s = s[1 .. s.len - 1];
    if (s.len == 0 or s.len > core.path.max_len) return;
    // 英文名字（This PC、Recycle Bin……）换成内部名字
    var rb: [core.path.max_len]u16 = undefined;
    const swapped = swapRoot(&rb, s, false);
    if (swapped.ptr != s.ptr and swapped.len <= raw.len) {
        @memcpy(raw[0..swapped.len], swapped);
        s = raw[0..swapped.len];
    }
    if (App.eqlIgnoreCase(s, L("此电脑"))) return self.navigate(&.{}, .push) catch |e| self.report(e);
    if (binview.isBinPath(s)) return self.navigate(binview.path, .push) catch |e| self.report(e);
    if (recentview.isRecentPath(s)) return self.navigate(recentview.path, .push) catch |e| self.report(e);
    if (recentview.isHomePath(s)) return self.navigate(recentview.home_path, .push) catch |e| self.report(e);
    if (libview.isLibPath(s)) return self.navigate(s, .push) catch |e| self.report(e);
    if (@import("galleryview.zig").isGalleryPath(s)) return self.navigate(s, .push) catch |e| self.report(e);
    if (networkview.isNetworkPath(s)) return self.navigate(networkview.path, .push) catch |e| self.report(e);
    if (wsl.isRoot(s)) return self.navigate(wsl.root(), .push) catch |e| self.report(e);
    if (devview.isDevPath(s)) {
        while (s.len > 0 and s[s.len - 1] == '\\') s = s[0 .. s.len - 1];
        return self.navigate(s, .push) catch |e| self.report(e);
    }
    if (sftpview.isSftpPath(s)) return self.navigate(s, .push) catch |e| self.report(e);

    // 长路径最长 32767 个字符，几块缓冲区放在堆上，不占 UI 线程的栈
    const n_max = core.path.max_len + 1;
    const scratch = self.gpa.alloc(u16, 4 * n_max) catch return;
    defer self.gpa.free(scratch);
    const zin = scratch[0..n_max];
    const exp = scratch[n_max..][0..n_max];
    const cand = scratch[2 * n_max ..][0..n_max];
    const full_buf = scratch[3 * n_max ..][0..n_max];

    @memcpy(zin[0..s.len], s);
    zin[s.len] = 0;
    const zs = zin[0..s.len :0];
    // %环境变量%
    const n_exp = win32.ExpandEnvironmentStringsW(zs, exp.ptr, n_max);
    const expanded: []const u16 = if (n_exp > 0 and n_exp <= n_max) exp[0 .. n_exp - 1] else zs;
    // `\\server`：列出这台计算机上的共享（netview.zig）
    if (core.path.server(expanded) != null) {
        const srv = full_buf[0..expanded.len];
        for (srv, expanded) |*d, c| d.* = if (c == '/') '\\' else c;
        return self.navigate(srv, .push) catch |e| self.report(e);
    }

    var full: []u16 = &.{};
    const drive_only = expanded.len == 2 and expanded[1] == ':' and std.ascii.isAlphabetic(@truncate(expanded[0]));
    const relative = core.path.kind(expanded) == null and !drive_only;
    if (drive_only) {
        // "d:" → "D:\"
        full_buf[0] = std.ascii.toUpper(@truncate(expanded[0]));
        full_buf[1] = ':';
        full_buf[2] = '\\';
        full = full_buf[0..3];
    } else if (!relative or self.path.items.len > 0) {
        // 相对路径（含 `..`）相对于当前文件夹；GetFullPathNameW 只做字符串处理，不访问磁盘
        const joined = if (relative)
            core.path.join(cand[0..core.path.max_len], self.path.items, expanded) catch return
        else blk: {
            @memcpy(cand[0..expanded.len], expanded);
            break :blk cand[0..expanded.len];
        };
        cand[joined.len] = 0;
        const n = win32.GetFullPathNameW(cand[0..joined.len :0], n_max, full_buf.ptr, null);
        full = if (n > 0 and n < n_max) full_buf[0..n] else joined;
    }

    if (full.len > 0 and core.path.kind(full) != null) {
        const normalized = core.path.normalize(full) catch full;
        normalized.ptr[normalized.len] = 0; // normalize 只会缩短，后面还有空间
        const z = normalized.ptr[0..normalized.len :0];
        const attrs = win32.GetFileAttributesW(z);
        if (attrs != win32.INVALID_FILE_ATTRIBUTES and attrs & win32.FILE_ATTRIBUTE_DIRECTORY != 0) {
            // %TEMP% 之类常展开成 8.3 短名（RUNNER~1）：换成长名，和资源管理器显示的一致。
            // zin 此后不再用到（`full` 只会指向 full_buf 或 cand），拿来放结果。
            if (std.mem.indexOfScalar(u16, z, '~') != null) {
                const ln = win32.GetLongPathNameW(z, zin.ptr, n_max);
                if (ln > 0 and ln < n_max) return self.navigate(zin[0..ln], .push) catch |e| self.report(e);
            }
            return self.navigate(normalized, .push) catch |e| self.report(e);
        }
        // zip 文件，或者 zip 里面的路径：当文件夹打开（资源管理器也这样）
        if (ziparchive.splitPath(normalized)) |zlen| {
            if (std.mem.indexOfScalar(u16, z[0..zlen], '~') != null) {
                const save = normalized.ptr[zlen];
                normalized.ptr[zlen] = 0;
                const ln = win32.GetLongPathNameW(normalized.ptr[0..zlen :0], zin.ptr, n_max);
                normalized.ptr[zlen] = save;
                if (ln > 0 and ln + (normalized.len - zlen) < n_max) {
                    @memcpy(zin[ln..][0 .. normalized.len - zlen], normalized[zlen..]);
                    return self.navigate(zin[0 .. ln + normalized.len - zlen], .push) catch |e| self.report(e);
                }
            }
            return self.navigate(normalized, .push) catch |e| self.report(e);
        }
        if (attrs != win32.INVALID_FILE_ATTRIBUTES) {
            _ = win32.ShellExecuteW(self.hwnd, null, z, null, null, win32.SW_SHOWNORMAL);
            return;
        }
        if (!relative) return notFound(self, s);
    }
    // 不是现有的路径：程序名、网址、shell: 命令等交给系统，和在资源管理器地址栏里输入一样
    const r = win32.ShellExecuteW(self.hwnd, null, zs, null, null, win32.SW_SHOWNORMAL);
    if ((if (r) |h| @intFromPtr(h) else 0) <= 32) notFound(self, s);
}

fn notFound(self: *App, s: []const u16) void {
    self.setNotice("找不到“{f}”。请检查拼写后重试。", .{std.unicode.fmtUtf16Le(s)}, true);
}
