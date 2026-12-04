//! 命令栏：地址栏下面那一行，照 Windows 11 资源管理器排：
//!   新建 ▾ | 剪切 复制 粘贴 重命名 删除 | 排序 ▾ 查看 ▾ | …        （右边：双栏、预览窗格开关）
//! 每个按钮都只是调现成的命令（palette.Cmd）或弹出和空白处右键菜单同一套的子菜单（bgmenu.zig）。
//!
//! 图标字形来自 Segoe Fluent Icons / Segoe MDL2 Assets，码位按 MS 文档的表格核对：
//! Add E710、Cut E8C6、Copy E8C8、Paste E77F、Rename E8AC、Delete E74D、Sort E8CB、ViewAll E8A9、
//! More E712、ChevronDown E70D。
//! https://learn.microsoft.com/en-us/windows/apps/design/iconography/segoe-ui-symbol-font

const std = @import("std");
const i18n = @import("core").i18n;
const d2d = @import("../platform/win/d2d.zig");
const win32 = @import("../platform/win/win32.zig");
const App = @import("App.zig");
const bgmenu = @import("bgmenu.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

pub const height: f32 = 44;
const btn_h: f32 = 32;
const icon_w: f32 = 40;
const label_w: f32 = 82;
const gap: f32 = 2;
const sep_w: f32 = 13;
const x0: f32 = 8;

pub const Item = enum(u8) {
    new,
    cut,
    copy,
    paste,
    rename,
    delete,
    sort,
    view,
    more,

    fn glyph(i: Item) u16 {
        return switch (i) {
            .new => 0xE710,
            .cut => 0xE8C6,
            .copy => 0xE8C8,
            .paste => 0xE77F,
            .rename => 0xE8AC,
            .delete => 0xE74D,
            .sort => 0xE8CB,
            .view => 0xE8A9,
            .more => 0xE712,
        };
    }

    /// 带文字和下拉箭头的按钮（其余只有图标，悬停时出提示）
    fn label(i: Item) ?[]const u16 {
        return switch (i) {
            .new => i18n.T("新建"),
            .sort => i18n.T("排序"),
            .view => i18n.T("查看"),
            else => null,
        };
    }

    pub fn tip(i: Item) []const u16 {
        return switch (i) {
            .new => i18n.T("新建"),
            .cut => i18n.T("剪切 (Ctrl+X)"),
            .copy => i18n.T("复制 (Ctrl+C)"),
            .paste => i18n.T("粘贴 (Ctrl+V)"),
            .rename => i18n.T("重命名 (F2)"),
            .delete => i18n.T("删除 (Delete)"),
            .sort => i18n.T("排序"),
            .view => i18n.T("查看"),
            .more => i18n.T("查看更多"),
        };
    }

    /// 这个按钮后面是不是一条分组竖线
    fn sepAfter(i: Item) bool {
        return i == .new or i == .delete or i == .view;
    }
};

pub fn top() f32 {
    return App.tabs_h + App.toolbar_h;
}

fn btnTop() f32 {
    return top() + (height - btn_h) / 2;
}

pub fn rect(i: Item) d2d.RectF {
    var x = x0;
    for (std.enums.values(Item)) |it| {
        const w = if (it.label() != null) label_w else icon_w;
        if (it == i) return .{ .left = x, .top = btnTop(), .right = x + w, .bottom = btnTop() + btn_h };
        x += w + gap;
        if (it.sepAfter()) x += sep_w;
    }
    unreachable;
}

/// 命令栏右端放窗格开关的位置（split.zig / preview.zig 的按钮从右往左排）
pub fn rightEdge(self: *const App) f32 {
    return self.width - 12;
}

pub fn buttonTop() f32 {
    return btnTop();
}

pub fn hitTest(self: *const App, x: f32, y: f32) ?Item {
    _ = self;
    for (std.enums.values(Item)) |it| {
        const r = rect(it);
        if (x >= r.left and x < r.right and y >= r.top and y < r.bottom) return it;
    }
    return null;
}

pub fn enabled(self: *const App, i: Item) bool {
    return switch (i) {
        .cut, .copy, .delete, .rename => self.selected.count() > 0,
        .paste => bgmenu.clipboardHasFiles(),
        else => true,
    };
}

pub fn paint(self: *App, p: App.Painter, hit: App.Hit) void {
    const pal = self.pal;
    const t = top();
    p.fill(.{ .left = 0, .top = t, .right = self.width, .bottom = t + height }, pal.toolbar);
    // 地址栏那一行和命令栏之间一条细线（Windows 11 资源管理器也是这样分开的）
    p.hline(0, self.width, t - 0.5, pal.line);
    for (std.enums.values(Item)) |it| {
        const r = rect(it);
        const on = enabled(self, it);
        if (on and hit == .cmd and hit.cmd == it) p.fillRound(r, App.corner, pal.hover);
        const color = if (on) pal.text else pal.text3;
        // 新建的加号用强调色，和资源管理器一样一眼能找到
        const icon_color = if (it == .new and on) pal.accent else color;
        const ir: d2d.RectF = .{ .left = r.left, .top = r.top, .right = r.left + icon_w, .bottom = r.bottom };
        if (it.label()) |text| {
            const gr: d2d.RectF = .{ .left = r.left + 4, .top = r.top, .right = r.left + 32, .bottom = r.bottom };
            glyph(self, p, it.glyph(), gr, icon_color);
            p.text(text, self.gfx.text, .{ .left = r.left + 34, .top = r.top, .right = r.right - 18, .bottom = r.bottom }, color);
            const cr: d2d.RectF = .{ .left = r.right - 20, .top = r.top + 1, .right = r.right - 6, .bottom = r.bottom + 1 };
            if (self.gfx.chevron) |f| {
                const g = [1]u16{0xE70D};
                p.text(&g, f, cr, pal.text2);
            }
        } else glyph(self, p, it.glyph(), ir, icon_color);
        if (it.sepAfter()) {
            const sx = r.right + gap + sep_w / 2;
            p.vline(sx, r.top + 6, r.bottom - 6, pal.line);
        }
    }
}

fn glyph(self: *App, p: App.Painter, code: u16, r: d2d.RectF, c: d2d.ColorF) void {
    const f = self.gfx.icon orelse return;
    const g = [1]u16{code};
    p.text(&g, f, r, c);
}

/// 鼠标按下：立刻执行（下拉的弹出菜单，菜单出现在按钮正下方）。
pub fn onMouseDown(self: *App, i: Item) void {
    if (!enabled(self, i)) return;
    switch (i) {
        .cut => self.runCommand(.cut),
        .copy => self.runCommand(.copy),
        .paste => self.runCommand(.paste),
        .rename => self.runCommand(.rename),
        .delete => self.runCommand(.recycle),
        .new, .sort, .view, .more => {
            const r = rect(i);
            var pt: win32.POINT = .{ .x = @intFromFloat(r.left * self.dpi / 96), .y = @intFromFloat((r.bottom + 2) * self.dpi / 96) };
            _ = win32.ClientToScreen(self.hwnd, &pt);
            switch (i) {
                .new => bgmenu.showNew(self, pt),
                .sort => bgmenu.showSort(self, pt),
                .view => bgmenu.showView(self, pt),
                .more => bgmenu.showMore(self, pt),
                else => unreachable,
            }
        },
    }
}
