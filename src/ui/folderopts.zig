//! “文件夹选项”：资源管理器“查看 → 选项”那个对话框（常规 / 查看两页）的自绘版，做成一页可滚动的面板。
//!
//! 每一项都是资源管理器自己的设置，改了资源管理器也跟着变（反过来也一样，收到 WM_SETTINGCHANGE 时重读）：
//!   SHELLSTATE（SHGetSetSettings）：单击 / 双击打开、隐藏的项目、扩展名、受保护的系统文件、复选框、彩色显示、
//!     提示信息、只显示图标、状态栏、删除确认
//!   CABINETSTATE（ReadCabinetState / WriteCabinetState）：在不同窗口打开文件夹、标题栏显示完整路径
//!   HKCU\…\Explorer\Advanced：LaunchTo、HideDrivesWithNoMedia、ShowPreviewHandlers、NavPane…
//!   HKCU\…\Explorer：ShowRecent、ShowFrequent（隐私）
//! 改了立刻生效（资源管理器要点“应用”；这里没有“取消”，再点一下就改回来）。
//!
//! 键盘：↑↓ 移动，空格 / 回车 勾选或选中，Esc 关闭；鼠标点一行就改那一行。

const std = @import("std");
const i18n = @import("core").i18n;
const win32 = @import("../platform/win/win32.zig");
const d2d = @import("../platform/win/d2d.zig");
const App = @import("App.zig");
const settings = @import("settings.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

pub const Group = enum { launch, browse, click };

pub const Row = union(enum) {
    /// 一节（常规 / 查看 / 导航窗格 / zfe），大字
    section: []const u16,
    /// 一组单选钮或复选框的组名
    header: []const u16,
    check: struct { label: []const u16, which: settings.Which },
    /// zfe 自己的设置：“大小”列显示文件夹大小
    folder_sizes: []const u16,
    radio: struct { label: []const u16, group: Group, value: u32 },
    restore,

    fn interactive(r: Row) bool {
        return r != .header and r != .section;
    }
};

pub const rows = blk: {
    @setEvalBranchQuota(100_000);
    break :blk [_]Row{
        .{ .section = L("常规") },
        .{ .header = i18n.T("打开 zfe 时打开") },
        .{ .radio = .{ .label = i18n.T("主文件夹"), .group = .launch, .value = @backingInt(settings.LaunchTo.home) } },
        .{ .radio = .{ .label = i18n.T("此电脑"), .group = .launch, .value = @backingInt(settings.LaunchTo.this_pc) } },
        .{ .radio = .{ .label = i18n.T("下载"), .group = .launch, .value = @backingInt(settings.LaunchTo.downloads) } },
        .{ .header = i18n.T("浏览文件夹") },
        .{ .radio = .{ .label = i18n.T("在同一窗口中打开每个文件夹"), .group = .browse, .value = 0 } },
        .{ .radio = .{ .label = i18n.T("在不同窗口中打开不同的文件夹"), .group = .browse, .value = 1 } },
        .{ .header = i18n.T("按如下方式单击项目") },
        .{ .radio = .{ .label = i18n.T("通过单击打开项目（指向时加下划线）"), .group = .click, .value = 1 } },
        .{ .radio = .{ .label = i18n.T("通过双击打开项目（单击时选定）"), .group = .click, .value = 0 } },
        .{ .header = i18n.T("隐私") },
        .{ .check = .{ .label = i18n.T("显示最近使用的文件"), .which = .show_recent } },
        .{ .check = .{ .label = i18n.T("显示常用文件夹"), .which = .show_frequent } },
        .{ .section = L("查看") },
        .{ .check = .{ .label = i18n.T("始终显示图标，从不显示缩略图"), .which = .icons_only } },
        .{ .check = .{ .label = i18n.T("在标题栏中显示完整路径"), .which = .full_path } },
        .{ .check = .{ .label = i18n.T("显示状态栏"), .which = .status_bar } },
        .{ .check = .{ .label = i18n.T("鼠标指向文件夹和桌面项时显示提示信息"), .which = .info_tip } },
        .{ .check = .{ .label = i18n.T("在预览窗格中显示预览处理程序"), .which = .preview_handlers } },
        .{ .check = .{ .label = i18n.T("使用复选框以选择项"), .which = .check_boxes } },
        .{ .check = .{ .label = i18n.T("用彩色显示加密或压缩的 NTFS 文件"), .which = .comp_color } },
        .{ .check = .{ .label = i18n.T("隐藏空的驱动器"), .which = .hide_empty_drives } },
        .{ .check = .{ .label = i18n.T("显示文件扩展名"), .which = .ext } },
        .{ .check = .{ .label = i18n.T("显示隐藏的文件、文件夹和驱动器"), .which = .hidden } },
        .{ .check = .{ .label = i18n.T("显示受保护的操作系统文件"), .which = .protected } },
        .{ .check = .{ .label = i18n.T("删除到回收站前先确认"), .which = .confirm_delete } },
        .{ .section = L("导航窗格") },
        .{ .check = .{ .label = i18n.T("显示所有文件夹"), .which = .nav_all } },
        .{ .check = .{ .label = i18n.T("展开到打开的文件夹"), .which = .nav_expand } },
        .{ .section = L("其他") },
        .{ .folder_sizes = i18n.T("“大小”列显示文件夹大小") },
        .restore,
    };
};

pub const State = struct {
    open: bool = false,
    /// 键盘焦点所在的行（rows 的下标，总是可操作的行）
    sel: usize = first_interactive,
    scroll: f32 = 0,
};

const first_interactive = blk: {
    for (rows, 0..) |r, i| if (r.interactive()) break :blk i;
    unreachable;
};

// ---------------------------------------------------------------- 几何

const dlg_w: f32 = 600;
const row_h: f32 = 32;
const head_h: f32 = 34;
const title_h: f32 = 60;
const foot_h: f32 = 64;

fn rowHeight(r: Row) f32 {
    return switch (r) {
        .section => head_h + 8,
        .header => head_h,
        .restore => row_h + 12,
        else => row_h,
    };
}

fn rowTop(i: usize) f32 {
    var y: f32 = 0;
    for (rows[0..i]) |r| y += rowHeight(r);
    return y;
}

const content_h = rowTop(rows.len);

const Geo = struct { dlg: d2d.RectF, list: d2d.RectF, close: d2d.RectF };

fn geo(self: *const App) Geo {
    const w = @min(dlg_w, self.width - 32);
    const h = @min(title_h + content_h + foot_h, @max(240, self.height - 64));
    const cx = self.width / 2;
    const cy = self.height / 2;
    const d: d2d.RectF = .{ .left = cx - w / 2, .top = cy - h / 2, .right = cx + w / 2, .bottom = cy + h / 2 };
    return .{
        .dlg = d,
        .list = .{ .left = d.left + 20, .top = d.top + title_h, .right = d.right - 20, .bottom = d.bottom - foot_h },
        .close = .{ .left = d.right - 20 - 96, .top = d.bottom - 48, .right = d.right - 20, .bottom = d.bottom - 16 },
    };
}

fn maxScroll(g: Geo) f32 {
    return @max(0, content_h - (g.list.bottom - g.list.top));
}

fn inside(r: d2d.RectF, x: f32, y: f32) bool {
    return x >= r.left and x < r.right and y >= r.top and y < r.bottom;
}

fn ensureVisible(self: *App) void {
    const st = &self.folderopts;
    const g = geo(self);
    const view = g.list.bottom - g.list.top;
    // 每节第一项往上带出节标题
    var j = st.sel;
    while (j > 0 and !rows[j - 1].interactive()) j -= 1;
    const top = rowTop(j);
    const bottom = rowTop(st.sel) + rowHeight(rows[st.sel]);
    if (top < st.scroll) st.scroll = top;
    if (bottom > st.scroll + view) st.scroll = bottom - view;
    st.scroll = std.math.clamp(st.scroll, 0, maxScroll(g));
}

fn rowAt(self: *const App, y: f32) ?usize {
    const g = geo(self);
    if (y < g.list.top or y >= g.list.bottom) return null;
    const cy = y - g.list.top + self.folderopts.scroll;
    var top: f32 = 0;
    for (rows, 0..) |r, i| {
        const h = rowHeight(r);
        if (cy >= top and cy < top + h) return if (r.interactive()) i else null;
        top += h;
    }
    return null;
}

// ---------------------------------------------------------------- 状态

pub fn isOn(self: *const App, r: Row) bool {
    const o = self.view_opts;
    return switch (r) {
        .check => |c| settings.get(o, c.which),
        .folder_sizes => self.folder_sizes,
        .radio => |rd| switch (rd.group) {
            // OneDrive（4）这里没有单独一项：zfe 启动时按主文件夹处理
            .launch => @backingInt(o.launch_to) == rd.value or (o.launch_to == .onedrive and rd.value == @backingInt(settings.LaunchTo.home)),
            .browse => @intFromBool(o.new_window) == rd.value,
            .click => @intFromBool(o.single_click) == rd.value,
        },
        .section, .header, .restore => false,
    };
}

fn activate(self: *App, i: usize) void {
    const r = rows[i];
    switch (r) {
        .section, .header => {},
        .check => |c| self.setOption(c.which, !settings.get(self.view_opts, c.which)),
        .folder_sizes => self.runCommand(.toggle_folder_sizes),
        .radio => |rd| switch (rd.group) {
            .launch => self.setLaunchTo(std.enums.fromInt(settings.LaunchTo, rd.value) orelse .home),
            .browse => self.setOption(.new_window, rd.value == 1),
            .click => self.setOption(.single_click, rd.value == 1),
        },
        .restore => self.restoreFolderOptions(),
    }
}

// ---------------------------------------------------------------- 开关

pub fn open(self: *App) void {
    self.endRename(true);
    self.folderopts = .{ .open = true };
    self.invalidate();
}

pub fn close(self: *App) void {
    self.folderopts.open = false;
    self.invalidate();
}

fn move(self: *App, delta: i32) void {
    const st = &self.folderopts;
    var i: i64 = @intCast(st.sel);
    while (true) {
        i += delta;
        if (i < 0 or i >= rows.len) return;
        if (rows[@intCast(i)].interactive()) break;
    }
    st.sel = @intCast(i);
    ensureVisible(self);
}

/// 面板开着时先给它处理的消息；返回 true 表示已经处理（模态：别的地方收不到）。
pub fn onMessage(self: *App, msg: u32, wp: win32.WPARAM, lp: win32.LPARAM) bool {
    if (!self.folderopts.open) return false;
    switch (msg) {
        win32.WM_MOUSEMOVE => {
            self.mouse_x = self.toDip(win32.xParam(lp));
            self.mouse_y = self.toDip(win32.yParam(lp));
            self.invalidate();
        },
        win32.WM_LBUTTONDOWN => {
            const x = self.toDip(win32.xParam(lp));
            const y = self.toDip(win32.yParam(lp));
            const g = geo(self);
            if (inside(g.close, x, y) or !inside(g.dlg, x, y)) {
                close(self);
                return true;
            }
            if (x >= g.list.left - 8 and x < g.list.right + 8) if (rowAt(self, y)) |i| {
                self.folderopts.sel = i;
                activate(self, i);
            };
            self.invalidate();
        },
        win32.WM_MOUSEWHEEL => {
            const delta: i16 = @bitCast(win32.hiword(@as(isize, @bitCast(wp))));
            const notches = @as(f32, @floatFromInt(delta)) / win32.WHEEL_DELTA;
            const st = &self.folderopts;
            st.scroll = std.math.clamp(st.scroll - notches * row_h * 3, 0, maxScroll(geo(self)));
            self.invalidate();
        },
        win32.WM_KEYDOWN => {
            switch (wp) {
                win32.VK_ESCAPE => close(self),
                win32.VK_UP => move(self, -1),
                win32.VK_DOWN, win32.VK_TAB => move(self, if (wp == win32.VK_TAB and App.keyDown(win32.VK_SHIFT)) -1 else 1),
                win32.VK_HOME => {
                    self.folderopts.sel = first_interactive;
                    self.folderopts.scroll = 0;
                },
                win32.VK_END => {
                    self.folderopts.sel = rows.len - 1;
                    ensureVisible(self);
                },
                win32.VK_SPACE, win32.VK_RETURN => activate(self, self.folderopts.sel),
                else => {},
            }
            self.invalidate();
        },
        win32.WM_LBUTTONUP, win32.WM_LBUTTONDBLCLK, win32.WM_RBUTTONDOWN, win32.WM_RBUTTONUP, win32.WM_CONTEXTMENU, win32.WM_CHAR, win32.WM_MBUTTONDOWN, win32.WM_MBUTTONUP, win32.WM_XBUTTONUP => {},
        win32.WM_SYSKEYDOWN => if (wp == win32.VK_F4) return false,
        else => return false,
    }
    return true;
}

// ---------------------------------------------------------------- 绘制

pub fn paint(self: *App, p: App.Painter) void {
    if (!self.folderopts.open) return;
    const pal = self.pal;
    const g = geo(self);
    const r = g.dlg;
    // 背后压暗一层，表示是模态的
    p.fill(.{ .left = 0, .top = 0, .right = self.width, .bottom = self.height }, .{ .r = 0, .g = 0, .b = 0, .a = if (pal.dark) 0.35 else 0.18 });
    var k: f32 = 1;
    while (k <= 8) : (k += 1) {
        p.fillRound(.{ .left = r.left - k, .top = r.top - k + 3, .right = r.right + k, .bottom = r.bottom + k + 3 }, 8 + k, .{ .r = 0, .g = 0, .b = 0, .a = if (pal.dark) 0.10 else 0.03 });
    }
    p.fillRound(r, 8, pal.toolbar);
    p.strokeRound(App.insetRect(r, 0.5), 8, pal.line, 1);
    p.text(i18n.T("文件夹选项"), self.gfx.address, .{ .left = r.left + 20, .top = r.top + 14, .right = r.right - 20, .bottom = r.top + 40 }, pal.text);
    p.text(i18n.T("和资源管理器共用这些设置，改了立即生效"), self.gfx.text, .{ .left = r.left + 20, .top = r.top + 36, .right = r.right - 20, .bottom = r.top + 56 }, pal.text2);

    const st = &self.folderopts;
    p.rt.pushClip(g.list);
    var y = g.list.top - st.scroll;
    for (rows, 0..) |row, i| {
        const h = rowHeight(row);
        defer y += h;
        if (y + h < g.list.top or y > g.list.bottom) continue;
        const rr: d2d.RectF = .{ .left = g.list.left, .top = y, .right = g.list.right, .bottom = y + h };
        switch (row) {
            .section => |t| {
                if (i > 0) p.hline(rr.left, rr.right, y + 8.5, pal.line);
                p.text(i18n.tr16(t), self.gfx.address, .{ .left = rr.left, .top = y + 14, .right = rr.right, .bottom = y + h }, pal.text);
            },
            .header => |t| p.text(i18n.tr16(t), self.gfx.text, .{ .left = rr.left + 4, .top = y + 8, .right = rr.right, .bottom = y + h }, pal.text2),
            .restore => {
                const b: d2d.RectF = .{ .left = rr.left + 4, .top = y + 8, .right = rr.left + 4 + 132, .bottom = y + 8 + row_h - 4 };
                const hot = inside(b, self.mouse_x, self.mouse_y);
                p.fillRound(b, 4, if (hot) pal.hover else pal.field);
                p.strokeRound(App.insetRect(b, 0.5), 4, if (i == st.sel) pal.accent else pal.field_border, 1);
                p.text(i18n.T("还原为默认值"), self.gfx.hint, b, pal.text);
            },
            else => {
                const hot = inside(rr, self.mouse_x, self.mouse_y) and inside(g.list, self.mouse_x, self.mouse_y);
                if (i == st.sel or hot) p.fillRound(.{ .left = rr.left - 6, .top = y + 1, .right = rr.right + 6, .bottom = y + h - 1 }, 4, if (i == st.sel) pal.sel else pal.hover);
                const box: d2d.RectF = .{ .left = rr.left + 12, .top = y + (h - 16) / 2, .right = rr.left + 28, .bottom = y + (h + 16) / 2 };
                const on = isOn(self, row);
                const label = switch (row) {
                    .check => |c| c.label,
                    .folder_sizes => |t| t,
                    .radio => |rd| rd.label,
                    else => unreachable,
                };
                if (row == .radio) radio(p, pal, box, on) else App.drawCheck(p, pal, box, on);
                p.text(i18n.tr16(label), self.gfx.text, .{ .left = box.right + 12, .top = y, .right = rr.right, .bottom = y + h }, pal.text);
            },
        }
    }
    p.rt.popClip();

    // 滚动条（内容比面板高时）
    const ms = maxScroll(g);
    if (ms > 0) {
        const view = g.list.bottom - g.list.top;
        const th = @max(24, view * view / content_h);
        const ty = g.list.top + (view - th) * (st.scroll / ms);
        p.fillRound(.{ .left = r.right - 10, .top = ty, .right = r.right - 6, .bottom = ty + th }, 2, pal.thumb);
    }

    p.hline(r.left, r.right, g.list.bottom + 0.5, pal.line);
    const hot_c = inside(g.close, self.mouse_x, self.mouse_y);
    p.fillRound(g.close, 4, if (hot_c) pal.sel_hover else pal.accent);
    p.text(i18n.T("完成"), self.gfx.hint, g.close, pal.content);
}

/// 单选钮：圆圈；选中的是强调色实心圈套白点（Win11 的样式）。
fn radio(p: App.Painter, pal: anytype, r: d2d.RectF, on: bool) void {
    const w = r.right - r.left;
    if (on) {
        p.fillRound(r, w / 2, pal.accent);
        const c = w * 0.28;
        p.fillRound(.{ .left = r.left + c, .top = r.top + c, .right = r.right - c, .bottom = r.bottom - c }, w / 2 - c, pal.content);
    } else {
        p.fillRound(r, w / 2, pal.field);
        p.strokeRound(App.insetRect(r, 0.5), w / 2 - 0.5, pal.text2, 1);
    }
}

test "行的布局：每节都有可操作的行，单选组各自完整" {
    var n_launch: usize = 0;
    var n_click: usize = 0;
    for (rows) |r| switch (r) {
        .radio => |rd| switch (rd.group) {
            .launch => n_launch += 1,
            .click => n_click += 1,
            .browse => {},
        },
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 3), n_launch);
    try std.testing.expectEqual(@as(usize, 2), n_click);
    try std.testing.expect(rows[first_interactive].interactive());
    try std.testing.expect(content_h > 0);
}
