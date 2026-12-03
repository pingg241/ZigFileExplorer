//! 双栏（Ctrl+\ 或工具栏按钮开关，Tab 或点击切换当前栏）。
//!
//! 做法和标签页一样：当前栏的状态就是 App 里的那些字段，另一栏把同样的字段存在 `Pane` 里，
//! 切换时逐个交换（只换指针和长度）。和后台标签页不同，另一栏一直是“活的”：
//!   * 每栏有自己的 Loader 和目录监视。扫描结果带着发起它的 Loader，目录变化带着全局唯一的标记，
//!     消息到达时按这两样判断属于哪一栏，属于另一栏就临时把它换进来处理（`enter` / `leave`）；
//!   * 所以在一栏里复制、删除、粘贴，另一栏显示的同一个文件夹也会立刻更新。
//! 地址栏、标签栏、搜索框和状态栏只跟随当前栏；另一栏画成“窗口失焦”的样子（选中项变灰）。

const std = @import("std");
const d2d = @import("../platform/win/d2d.zig");
const win32 = @import("../platform/win/win32.zig");
const watcher_mod = @import("../platform/win/watcher.zig");
const App = @import("App.zig");
const tabs_mod = @import("tabs.zig");
const loader_mod = @import("loader.zig");
const searchbox = @import("searchbox.zig");
const addressbar = @import("address.zig");

/// 每栏至少这么宽
const min_w: f32 = 220;
/// 分隔条左右各留的空隙（中间画一条线）
const gap: f32 = 3;
/// 分隔条的可拖动范围（半宽）
const grip: f32 = 5;
pub const timer_refresh_other: usize = 5;

/// 另一栏的全部状态。
pub const Pane = struct {
    state: tabs_mod.State = .{},
    tabs: tabs_mod.Tabs = .{},
    loader: *loader_mod.Loader,
    watcher: ?*watcher_mod.Watcher = null,
    watch_tag: usize = 0,
    refresh_pending: bool = false,
};

pub const Split = struct {
    other: ?*Pane = null,
    /// 当前栏是右边那栏
    right_active: bool = false,
    /// 分隔条位置（占文件区宽度的比例）
    ratio: f32 = 0.5,
    drag: ?f32 = null,
    /// 另一栏的状态此刻换进了 App（几何函数据此给出另一栏的位置）
    other_in: bool = false,
    /// 关掉双栏后留下的 Loader：可能还有扫描线程拿着它的地址，不释放，下次打开双栏复用
    spare_loader: ?*loader_mod.Loader = null,
};

fn swapPane(self: *App, o: *Pane) void {
    tabs_mod.swap(self, &o.state);
    std.mem.swap(tabs_mod.Tabs, &self.tabs, &o.tabs);
    std.mem.swap(*loader_mod.Loader, &self.loader, &o.loader);
    std.mem.swap(?*watcher_mod.Watcher, &self.watcher, &o.watcher);
    std.mem.swap(usize, &self.watch_tag, &o.watch_tag);
    std.mem.swap(bool, &self.refresh_pending, &o.refresh_pending);
}

pub fn isOn(self: *const App) bool {
    return self.split.other != null;
}

// ---------------------------------------------------------------- 临时换入另一栏

/// 换进另一栏时需要暂时屏蔽的、属于当前栏的东西。
pub const Saved = struct {
    search_active: bool,
    focused: bool,
    drag_grab: ?f32,
};

/// 把另一栏换进 App。之后调用的 App 方法都作用在另一栏上，直到 `leave`。
pub fn enter(self: *App) Saved {
    const o = self.split.other.?;
    swapPane(self, o);
    self.split.other_in = true;
    const s: Saved = .{ .search_active = self.search.active, .focused = self.focused, .drag_grab = self.drag_grab };
    self.search.active = false; // 搜索属于当前栏
    self.focused = false; // 另一栏画成失焦的样子
    self.drag_grab = null;
    return s;
}

pub fn leave(self: *App, s: Saved) void {
    self.search.active = s.search_active;
    self.focused = s.focused;
    self.drag_grab = s.drag_grab;
    self.split.other_in = false;
    swapPane(self, self.split.other.?);
}

// ---------------------------------------------------------------- 开关、切换

pub fn toggle(self: *App) void {
    if (isOn(self)) close(self) else open(self);
}

/// 打开双栏：右边新开一栏，显示和当前栏相同的文件夹；焦点留在左边。
fn open(self: *App) void {
    const gpa = self.gpa;
    const loader = self.split.spare_loader orelse blk: {
        const l = gpa.create(loader_mod.Loader) catch return;
        l.* = .{ .gpa = gpa, .hwnd = self.hwnd };
        break :blk l;
    };
    const o = gpa.create(Pane) catch return;
    o.* = .{ .loader = loader };
    o.tabs.init(gpa) catch {
        gpa.destroy(o);
        return;
    };
    self.split.spare_loader = null;
    o.state.sort_key = self.sort_key;
    o.state.sort_dir = self.sort_dir;
    self.split.other = o;
    self.split.right_active = false;

    const path = gpa.dupe(u16, self.path.items) catch return;
    defer gpa.free(path);
    const s = enter(self);
    self.navigate(path, .no_history) catch |e| self.report(e);
    leave(self, s);
    // navigate 会按“它的”路径改标题和地址栏，改回当前栏
    self.updateTitle();
    addressbar.rebuild(self);
    self.invalidate();
}

/// 关掉另一栏（保留当前栏）。
fn close(self: *App) void {
    const o = self.split.other orelse return;
    const s = enter(self);
    self.stopWatcher();
    self.loader.invalidate();
    leave(self, s);
    _ = win32.KillTimer(self.hwnd, timer_refresh_other);
    self.split.spare_loader = o.loader;
    o.state.deinit(self.gpa);
    for (o.tabs.items.items) |*t| t.deinit(self.gpa);
    o.tabs.items.deinit(self.gpa);
    for (o.tabs.closed.items) |c| self.gpa.free(c);
    o.tabs.closed.deinit(self.gpa);
    self.gpa.destroy(o);
    self.split.other = null;
    self.split.drag = null;
    self.invalidate();
}

/// 把另一栏变成当前栏。
pub fn focusOther(self: *App) void {
    const o = self.split.other orelse return;
    // 搜索、重命名属于离开的那一栏：搜索结果换回文件夹内容，编辑框收起
    searchbox.clear(self);
    searchbox.reset(self);
    self.endRename(true);
    self.rename_after_load = false;
    self.notice.clearRetainingCapacity();
    swapPane(self, o);
    // 防抖中的刷新跟着栏走：原来给“另一栏”定的定时器，现在要刷新的是当前栏，反之亦然
    // （不这样的话，刚复制进另一栏、马上按 Tab 切过去，那一栏会一直显示旧内容）
    _ = win32.KillTimer(self.hwnd, App.timer_refresh);
    _ = win32.KillTimer(self.hwnd, timer_refresh_other);
    if (self.refresh_pending) _ = win32.SetTimer(self.hwnd, App.timer_refresh, App.refresh_debounce_ms, null);
    if (o.refresh_pending) _ = win32.SetTimer(self.hwnd, timer_refresh_other, App.refresh_debounce_ms, null);
    self.split.right_active = !self.split.right_active;
    self.updateTitle();
    addressbar.rebuild(self);
    self.invalidate();
}

/// 窗口销毁：停掉另一栏的目录监视。
pub fn shutdown(self: *App) void {
    if (self.split.other == null) return;
    const s = enter(self);
    self.stopWatcher();
    self.loader.invalidate();
    leave(self, s);
}

// ---------------------------------------------------------------- 路由后台消息

/// 扫描结果：属于哪一栏就交给哪一栏，都不是（双栏已关）就丢掉。
pub fn onScanDone(self: *App, r: *loader_mod.Result, handle: *const fn (*App, *loader_mod.Result) void) void {
    if (r.owner == self.loader) return handle(self, r);
    if (self.split.other) |o| if (r.owner == o.loader) {
        const s = enter(self);
        handle(self, r);
        leave(self, s);
        return;
    };
    r.destroy(self.gpa);
}

/// 目录变化通知是不是另一栏的。
pub fn ownsWatchTag(self: *const App, tag: usize) bool {
    const o = self.split.other orelse return false;
    return o.watch_tag == tag;
}

pub fn refreshOther(self: *App) void {
    if (self.split.other == null) return;
    const s = enter(self);
    self.refreshSilent();
    leave(self, s);
}

// ---------------------------------------------------------------- 几何

/// 分隔线的 x。
fn divider(self: *const App) f32 {
    const l = self.nav.width;
    const r = self.filesRight();
    if (r - l < 2 * min_w) return (l + r) / 2;
    return std.math.clamp(l + (r - l) * self.split.ratio, l + min_w, r - min_w);
}

pub const Bounds = struct { l: f32, r: f32 };

/// 正在处理的那一栏（平时是当前栏；`enter` 之后是另一栏）的左右边界。
pub fn bounds(self: *const App) Bounds {
    const l0 = self.nav.width;
    const r0 = self.filesRight();
    if (!isOn(self)) return .{ .l = l0, .r = r0 };
    const d = divider(self);
    const left_side = self.split.right_active == self.split.other_in;
    return if (left_side) .{ .l = l0, .r = d - gap } else .{ .l = d + gap, .r = r0 };
}

/// 文件区（表头、列表）里的命中：分隔条或另一栏。其余返回 null，交给 App 处理当前栏。
pub fn hitTest(self: *const App, x: f32) ?App.Hit {
    if (!isOn(self)) return null;
    const d = divider(self);
    if (@abs(x - d) <= grip) return .pane_split;
    const b = bounds(self);
    if (x < b.l or x >= b.r) return .pane_other;
    return null;
}

pub fn startDrag(self: *App, x: f32) void {
    self.split.drag = x - divider(self);
    _ = win32.SetCapture(self.hwnd);
}

pub fn dragTo(self: *App, x: f32) void {
    const grab = self.split.drag orelse return;
    const l = self.nav.width;
    const w = self.filesRight() - l;
    if (w <= 2 * min_w) return;
    self.split.ratio = std.math.clamp((x - grab - l) / w, min_w / w, 1 - min_w / w);
    self.invalidate();
}

/// 滚轮在另一栏上：滚动另一栏，不切换焦点（和大多数双栏管理器一致）。
pub fn wheelOther(self: *App, dy: f32) void {
    const s = enter(self);
    self.jumpTo(self.scroll_target + dy);
    leave(self, s);
    self.invalidate();
}

// ---------------------------------------------------------------- 绘制

/// 当前栏画完以后：画另一栏、分隔线和当前栏顶上的强调色细条。
pub fn paint(self: *App, p: App.Painter) void {
    if (!isOn(self)) return;
    const pal = self.pal;
    const s = enter(self);
    self.paintHeader(p, .none);
    self.paintRows(p, .none);
    self.paintScrollbar(p, .none);
    leave(self, s);

    const d = divider(self);
    const active = self.currentHit() == .pane_split or self.split.drag != null;
    if (active) p.fill(.{ .left = d - 1.5, .top = App.chrome_h, .right = d + 1.5, .bottom = self.height - self.statusH() }, pal.accent) else p.vline(d, App.chrome_h, self.height - self.statusH(), pal.line);
    const b = bounds(self);
    p.fill(.{ .left = b.l, .top = App.chrome_h, .right = b.r, .bottom = App.chrome_h + 2 }, if (self.focused) pal.accent else pal.text3);
}

/// 工具栏上的双栏开关按钮（在搜索框左边）。
/// 命令栏最右边（Windows 11 资源管理器把窗格开关放在命令栏右端）
pub fn buttonRect(self: *const App) d2d.RectF {
    const cmdbar = @import("cmdbar.zig");
    const right = cmdbar.rightEdge(self);
    const t = cmdbar.buttonTop();
    return .{ .left = right - App.btn_size, .top = t, .right = right, .bottom = t + App.btn_size };
}

pub fn paintButton(self: *App, p: App.Painter, hit: App.Hit) void {
    const pal = self.pal;
    const r = buttonRect(self);
    if (isOn(self)) {
        p.fillRound(r, App.corner, if (hit == .split_toggle) pal.sel_hover else pal.sel);
    } else if (hit == .split_toggle) {
        p.fillRound(r, App.corner, pal.hover);
    }
    // 矢量画：一个圆角框，中间一条竖线
    const cx = (r.left + r.right) / 2;
    const cy = (r.top + r.bottom) / 2;
    const icon: d2d.RectF = .{ .left = cx - 8.5, .top = cy - 6.5, .right = cx + 8.5, .bottom = cy + 6.5 };
    p.strokeRound(icon, 2, pal.text, 1.2);
    p.vline(cx, icon.top + 1, icon.bottom - 1, pal.text);
}
