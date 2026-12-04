//! 悬停提示（资源管理器的“文件信息提示”）：鼠标在一项上停一会儿，旁边弹出类型、尺寸 / 时长、大小、修改日期。
//!
//! 和资源管理器共用“为文件夹和桌面项显示提示信息”这项设置（SHELLSTATE 的 fShowInfoTip，见 settings.zig）。
//! 停多久按系统的悬停时间（SPI_GETMOUSEHOVERTIME，和 TrackMouseEvent 的 HOVER_DEFAULT 一样），
//! 鼠标移到别的项、按键、点击、滚动或离开窗口就收起。尺寸、时长和属性列共用一份后台读的缓存（propcols.zig）。

const std = @import("std");
const i18n = @import("core").i18n;
const App = @import("App.zig");
const d2d = @import("../platform/win/d2d.zig");
const win32 = @import("../platform/win/win32.zig");
const propcols = @import("propcols.zig");
const drivesview = @import("drivesview.zig");
const devview = @import("devview.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

pub const timer_tip: usize = 8;
const SPI_GETMOUSEHOVERTIME: u32 = 0x0066; // winuser.h

pub const State = struct {
    /// 等着弹出 / 已经弹出的是哪一项（条目下标）
    idx: ?u32 = null,
    shown: bool = false,
    /// 弹出时鼠标的位置
    x: f32 = 0,
    y: f32 = 0,
};

fn hoverMs() u32 {
    var ms: u32 = 0;
    if (!win32.SystemParametersInfoW(SPI_GETMOUSEHOVERTIME, 0, @ptrCast(&ms), 0).toBool() or ms == 0) return 400;
    return ms;
}

/// 悬停目标变了（WM_MOUSEMOVE 里只在变化时调）。
pub fn onHover(self: *App, hit: App.Hit) void {
    const want: ?u32 = switch (hit) {
        .row => |row| if (row < self.list.order.items.len) self.list.order.items[row] else null,
        else => null,
    };
    if (want != null and self.tip.idx != null and want.? == self.tip.idx.? and !self.tip.shown) return;
    hide(self);
    if (want == null or !self.view_opts.info_tip or drivesview.active(self) or devview.active(self)) return;
    self.tip.idx = want;
    _ = win32.SetTimer(self.hwnd, timer_tip, hoverMs(), null);
}

/// 收起（按键、点击、滚动、离开窗口、换文件夹）。
pub fn hide(self: *App) void {
    _ = win32.KillTimer(self.hwnd, timer_tip);
    const was = self.tip.shown;
    self.tip = .{};
    if (was) self.invalidate();
}

pub fn onTimer(self: *App) void {
    _ = win32.KillTimer(self.hwnd, timer_tip);
    const idx = self.tip.idx orelse return;
    if (!self.mouse_in or idx >= self.list.len()) return hide(self);
    // 拖动、框选、开着菜单面板的时候不弹
    if (win32.GetCapture() != null or self.palette.open) return hide(self);
    self.tip.shown = true;
    self.tip.x = self.mouse_x;
    self.tip.y = self.mouse_y;
    self.invalidate();
}

const Line = struct { label: []const u16, value: []const u16 };

pub fn paint(self: *App, p: App.Painter) void {
    if (!self.tip.shown) return;
    const idx = self.tip.idx orelse return;
    if (idx >= self.list.len()) return;
    const pal = self.pal;
    const a = self.list.items.items(.attrs)[idx];

    var lines: [8]Line = undefined;
    var n: usize = 0;
    var bufs: [8][40]u16 = undefined;
    const add = struct {
        fn f(ls: *[8]Line, cnt: *usize, label: []const u16, value: []const u16) void {
            if (value.len == 0 or cnt.* == ls.len) return;
            ls[cnt.*] = .{ .label = label, .value = value };
            cnt.* += 1;
        }
    }.f;
    if (!a.DIRECTORY) add(&lines, &n, i18n.T("类型"), self.cellText(.type, idx, a, false, &bufs[0]));
    if (propcols.detail(self, idx)) |pr| {
        add(&lines, &n, i18n.T("尺寸"), propcols.format(pr, .dimensions, &bufs[1]));
        add(&lines, &n, i18n.T("时长"), propcols.format(pr, .duration, &bufs[2]));
        add(&lines, &n, i18n.T("标题"), clip(propcols.format(pr, .title, &bufs[3])));
        add(&lines, &n, i18n.T("作者"), clip(propcols.format(pr, .authors, &bufs[4])));
    }
    add(&lines, &n, i18n.T("大小"), self.cellText(.size, idx, a, false, &bufs[5]));
    add(&lines, &n, i18n.T("修改日期"), self.cellText(.modified, idx, a, false, &bufs[6]));
    if (n == 0) return;

    const pad: f32 = 10;
    const line_h: f32 = 20;
    const gap: f32 = 6;
    var w: f32 = 0;
    for (lines[0..n]) |ln| {
        var tb: [80]u16 = undefined;
        w = @max(w, self.gfx.dw.measure(join(&tb, ln), self.gfx.text));
    }
    w = @min(w + 2 * pad + 2, 420);
    const h = @as(f32, @floatFromInt(n)) * line_h + 2 * pad - gap + 4;
    // 默认在鼠标右下方，放不下就往左 / 往上挪
    var left = self.tip.x + 12;
    var top = self.tip.y + 22;
    if (left + w > self.width - 4) left = @max(4, self.width - 4 - w);
    if (top + h > self.height - 4) top = @max(4, self.tip.y - 8 - h);
    const r: d2d.RectF = .{ .left = left, .top = top, .right = left + w, .bottom = top + h };

    var k: f32 = 1;
    while (k <= 4) : (k += 1) {
        const al: f32 = if (pal.dark) 0.10 else 0.035;
        p.fillRound(.{ .left = r.left - k, .top = r.top - k + 2, .right = r.right + k, .bottom = r.bottom + k + 2 }, 6 + k, .{ .r = 0, .g = 0, .b = 0, .a = al });
    }
    p.fillRound(r, 6, pal.toolbar);
    p.strokeRound(App.insetRect(r, 0.5), 6, pal.line, 1);
    var y = r.top + pad;
    for (lines[0..n]) |ln| {
        var tb: [80]u16 = undefined;
        p.text(join(&tb, ln), self.gfx.text, .{ .left = r.left + pad, .top = y, .right = r.right - pad, .bottom = y + line_h }, pal.text);
        y += line_h;
    }
}

/// “标签: 值”（资源管理器的提示就是这个样子）
fn join(buf: *[80]u16, ln: Line) []const u16 {
    var n: usize = 0;
    for ([_][]const u16{ ln.label, L(": "), ln.value }) |part| {
        const m = @min(part.len, buf.len - n);
        @memcpy(buf[n..][0..m], part[0..m]);
        n += m;
    }
    return buf[0..n];
}

/// 太长的标题 / 作者截一下（提示框不该比窗口还宽）
fn clip(s: []const u16) []const u16 {
    return s[0..@min(s.len, 60)];
}

test "提示行拼接" {
    var b: [80]u16 = undefined;
    try std.testing.expectEqualSlices(u16, L("大小: 1.2 KB"), join(&b, .{ .label = L("大小"), .value = L("1.2 KB") }));
}
