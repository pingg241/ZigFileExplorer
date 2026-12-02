//! 框选（橡皮筋选择）：在文件列表的空白处按住左键拖动，拉出一个半透明矩形，碰到的项都选中，
//! 和资源管理器一样：
//!   * 不按修饰键：只选框里的项；
//!   * 按住 Ctrl：框里的项在原有选择上反选（原来选中的变成不选）；
//!   * 按住 Shift：并入原有选择。
//! 拖到列表上下边缘以外会自动滚动（越远越快），框的起点跟着内容走（起点存的是内容坐标）。
//!
//! 每次指针移动都从“按下时的选择”重新算一遍：先把原选择整块拷回（按 64 位一字拷贝），
//! 再只遍历框住的那几行 / 那几排格子，不会扫整个列表。

const std = @import("std");
const App = @import("App.zig");
const grid = @import("grid.zig");
const groupview = @import("groupview.zig");
const d2d = @import("../platform/win/d2d.zig");
const win32 = @import("../platform/win/win32.zig");

pub const timer_scroll: usize = 7;
const scroll_ms: u32 = 16;

pub const Mode = enum { replace, toggle, add };

pub const State = struct {
    active: bool = false,
    /// 已经拖出了系统的拖动阈值（之前只是一次点击）
    moved: bool = false,
    /// 起点：沿滚动方向的那一维存内容坐标（含滚动），另一维存窗口坐标。
    /// 一般 y 跟着滚动；列表视图横向滚动，换成 x。
    x0: f32 = 0,
    y0: f32 = 0,
    /// 当前指针（窗口坐标）
    x1: f32 = 0,
    y1: f32 = 0,
    mode: Mode = .replace,
    /// 按下时的选择
    base: std.DynamicBitSetUnmanaged = .{},

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        s.base.deinit(gpa);
    }
};

/// 在列表空白处按下左键。
pub fn begin(self: *App, x: f32, y: f32, ctrl: bool, shift: bool) void {
    const s = &self.band;
    s.* = .{ .base = s.base };
    s.mode = if (ctrl) .toggle else if (shift) .add else .replace;
    if (s.mode == .replace) self.selected.unsetAll();
    s.base.resize(self.gpa, self.selected.bit_length, false) catch return;
    copyMasks(&s.base, &self.selected);
    s.active = true;
    if (grid.horizontal(self)) {
        s.x0 = x - self.listLeft() + self.scroll;
        s.y0 = y;
    } else {
        s.x0 = x;
        s.y0 = y - self.listTop() + self.scroll;
    }
    s.x1 = x;
    s.y1 = y;
    _ = win32.SetCapture(self.hwnd);
}

pub fn active(self: *const App) bool {
    return self.band.active;
}

pub fn move(self: *App, x: f32, y: f32) void {
    const s = &self.band;
    s.x1 = x;
    s.y1 = y;
    if (!s.moved) {
        const cx: f32 = @floatFromInt(win32.GetSystemMetrics(win32.SM_CXDRAG));
        const cy: f32 = @floatFromInt(win32.GetSystemMetrics(win32.SM_CYDRAG));
        const r0 = anchor(self);
        if (@abs(x - r0[0]) * self.dpi / 96 <= cx and @abs(y - r0[1]) * self.dpi / 96 <= cy) return;
        s.moved = true;
    }
    update(self);
    if (edgeSpeed(self) != 0) {
        _ = win32.SetTimer(self.hwnd, timer_scroll, scroll_ms, null);
    } else _ = win32.KillTimer(self.hwnd, timer_scroll);
    self.invalidate();
}

/// 松开左键或者失去鼠标捕获。
pub fn end(self: *App) void {
    if (!self.band.active) return;
    self.band.active = false;
    _ = win32.KillTimer(self.hwnd, timer_scroll);
    self.invalidate();
}

pub fn onTimer(self: *App) void {
    const sp = edgeSpeed(self);
    if (!self.band.active or sp == 0) {
        _ = win32.KillTimer(self.hwnd, timer_scroll);
        return;
    }
    self.jumpTo(self.scroll + sp);
    update(self);
    self.invalidate();
}

/// 指针在列表上下边缘外多远，就每 16 ms 滚多少（最多一屏的 1/4）。
fn edgeSpeed(self: *const App) f32 {
    const s = &self.band;
    if (grid.horizontal(self)) {
        // 列表视图：看左右边缘
        const l = self.listLeft();
        const r = self.contentRight();
        const d = if (s.x1 < l) s.x1 - l else if (s.x1 > r) s.x1 - r else 0;
        const cap = (r - l) / 4;
        return std.math.clamp(d / 2, -cap, cap);
    }
    const top = self.listTop();
    const bottom = top + self.listHeight();
    const d = if (s.y1 < top) s.y1 - top else if (s.y1 > bottom) s.y1 - bottom else 0;
    const cap = self.listHeight() / 4;
    return std.math.clamp(d / 2, -cap, cap);
}

fn copyMasks(dst: *std.DynamicBitSetUnmanaged, src: *const std.DynamicBitSetUnmanaged) void {
    const words = (@min(dst.bit_length, src.bit_length) + 63) / 64;
    if (words > 0) @memcpy(dst.masks[0..words], src.masks[0..words]);
}

/// 起点换回窗口坐标。
fn anchor(self: *const App) [2]f32 {
    const s = &self.band;
    if (grid.horizontal(self)) return .{ s.x0 + self.listLeft() - self.scroll, s.y0 };
    return .{ s.x0, s.y0 + self.listTop() - self.scroll };
}

/// 框在窗口坐标下的矩形（未裁剪）。
pub fn rect(self: *const App) d2d.RectF {
    const s = &self.band;
    const a = anchor(self);
    return .{ .left = @min(a[0], s.x1), .top = @min(a[1], s.y1), .right = @max(a[0], s.x1), .bottom = @max(a[1], s.y1) };
}

fn update(self: *App) void {
    const s = &self.band;
    if (s.base.bit_length != self.selected.bit_length) return; // 列表在拖动途中被换掉了
    copyMasks(&self.selected, &s.base);
    const r = rect(self);
    const order = self.list.order.items;
    if (order.len == 0) return;
    const top = self.listTop();
    var last: ?u32 = null;
    if (groupview.active(self)) {
        // 分组：只走框住的那些排，格子要和框有重叠（详细信息视图一行横跨整个宽度）
        if (r.right < self.listLeft() or r.left > self.contentRight()) return;
        const Ctx = struct {
            self: *App,
            r: d2d.RectF,
            last: ?u32 = null,
            fn f(c: *@This(), row: u32, pos: groupview.Pos) void {
                const app = c.self;
                if (app.view != .details) {
                    const cr = grid.cellRect(app, row);
                    if (c.r.right < cr.left + 2 or c.r.left > cr.right - 2 or c.r.bottom < cr.top + 2 or c.r.top > cr.bottom - 2) return;
                }
                _ = pos;
                apply(app, app.list.order.items[row]);
                c.last = row;
            }
        };
        var ctx: Ctx = .{ .self = self, .r = r };
        groupview.forRows(self, r.top - top + self.scroll, r.bottom - top + self.scroll, &ctx, Ctx.f);
        last = ctx.last;
    } else if (grid.horizontal(self)) {
        // 列表视图：按列排，只走框住的那几列、每列里框住的那几行
        const c = grid.cellOf(self);
        const k: usize = grid.perCol(self);
        const left = grid.left(self);
        const lo_f = @floor((r.left - left + self.scroll) / c.w);
        const hi_f = @floor((r.right - left + self.scroll) / c.w);
        const r_lo_f = @floor((r.top - top) / c.h);
        const r_hi_f = @floor((r.bottom - top) / c.h);
        if (hi_f < 0 or r_hi_f < 0) return;
        const ncols = (order.len + k - 1) / k;
        const lo: usize = @intFromFloat(@max(0, lo_f));
        const hi: usize = @min(ncols -| 1, @as(usize, @intFromFloat(hi_f)));
        const rlo: usize = @intFromFloat(@max(0, r_lo_f));
        const rhi: usize = @min(k - 1, @as(usize, @intFromFloat(r_hi_f)));
        var col = lo;
        while (col <= hi) : (col += 1) {
            var i = rlo;
            while (i <= rhi) : (i += 1) {
                const row = col * k + i;
                if (row >= order.len) break;
                const cr = grid.cellRect(self, @intCast(row));
                if (r.right < cr.left + 2 or r.left > cr.right - 2 or r.bottom < cr.top + 2 or r.top > cr.bottom - 2) continue;
                apply(self, order[row]);
                last = @intCast(row);
            }
        }
    } else if (self.view == .details) {
        // 一行横跨整个列表宽度：只要框和列表在横向上有重叠，碰到的行都算
        if (r.right < self.listLeft() or r.left > self.contentRight()) return;
        const rh = App.row_height;
        const lo_f = @floor((r.top - top + self.scroll) / rh);
        const hi_f = @floor((r.bottom - top + self.scroll) / rh);
        if (hi_f < 0) return;
        const lo: usize = @intFromFloat(@max(0, lo_f));
        const hi: usize = @min(order.len - 1, @as(usize, @intFromFloat(hi_f)));
        var row = lo;
        while (row <= hi) : (row += 1) {
            apply(self, order[row]);
            last = @intCast(row);
        }
    } else {
        const c = grid.cellOf(self);
        const n = grid.cols(self);
        const lo_f = @floor((r.top - top + self.scroll) / c.h);
        const hi_f = @floor((r.bottom - top + self.scroll) / c.h);
        if (hi_f < 0) return;
        const lines = (order.len + n - 1) / n;
        const lo: usize = @intFromFloat(@max(0, lo_f));
        const hi: usize = @min(lines -| 1, @as(usize, @intFromFloat(hi_f)));
        var line = lo;
        while (line <= hi) : (line += 1) {
            for (0..n) |col| {
                const row = line * n + col;
                if (row >= order.len) break;
                const cr = grid.cellRect(self, @intCast(row));
                // 格子之间的空白不算（和点击一致）
                if (r.right < cr.left + 2 or r.left > cr.right - 2 or r.bottom < cr.top + 2 or r.top > cr.bottom - 2) continue;
                apply(self, order[row]);
                last = @intCast(row);
            }
        }
    }
    if (last) |row| self.focus = row;
}

inline fn apply(self: *App, idx: u32) void {
    switch (self.band.mode) {
        .replace, .add => self.selected.set(idx),
        .toggle => self.selected.setValue(idx, !self.band.base.isSet(idx)),
    }
}

pub fn paint(self: *const App, p: App.Painter) void {
    const s = &self.band;
    if (!s.active or !s.moved) return;
    const top = self.listTop();
    const r0 = rect(self);
    const r: d2d.RectF = .{
        .left = @max(r0.left, self.listLeft()),
        .top = @max(r0.top, top),
        .right = @min(r0.right, self.contentRight()),
        .bottom = @min(r0.bottom, top + self.listHeight()),
    };
    if (r.right <= r.left or r.bottom <= r.top) return;
    var fill = self.pal.accent;
    fill.a = 0.18;
    p.fill(r, fill);
    var edge = self.pal.accent;
    edge.a = 0.85;
    p.strokeRound(r, 0, edge, 1);
}
