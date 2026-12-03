//! 标签页（Windows 11 资源管理器的用法）：
//!   Ctrl+T 新标签页、Ctrl+W 关闭、Ctrl+Tab / Ctrl+Shift+Tab 切换、Ctrl+1…9 跳到第几个；
//!   中键点文件夹在新标签页打开；中键或 × 关闭标签页；关掉最后一个就关窗口。
//!
//! 做法：当前标签页的状态就是 App 里的那些字段，其余标签页把同样的字段存在 `State` 里。
//! 切换时用 comptime 遍历 `State` 的字段，和 App 的同名字段逐个交换（只交换指针和长度，
//! 不拷贝列表）。后台标签页不监视目录，切回来时静默重扫一遍（保留选中项和滚动位置），
//! 所以内容总是最新的，也不会有一堆监视线程。

const std = @import("std");
const core = @import("core");
const d2d = @import("../platform/win/d2d.zig");
const win32 = @import("../platform/win/win32.zig");
const App = @import("App.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

pub const height: f32 = 38;
const tab_max_w: f32 = 240;
const tab_min_w: f32 = 72;
const new_w: f32 = 36;
const x0: f32 = 6;

/// 一个标签页的全部状态（和 App 里的同名字段一一对应，类型必须相同）。
pub const State = struct {
    path: std.ArrayList(u16) = .empty,
    back: std.ArrayList([]u16) = .empty,
    forward: std.ArrayList([]u16) = .empty,
    list: core.entries.List = .{},
    sort_key: core.entries.SortKey = .name,
    sort_dir: core.entries.Direction = .asc,
    view: @import("grid.zig").View = .details,
    focus: ?u32 = null,
    anchor: ?u32 = null,
    selected: std.DynamicBitSetUnmanaged = .{},
    select_after_load: std.ArrayList(u16) = .empty,
    keep_selected: std.ArrayList([]u16) = .empty,
    keep_scroll: ?f32 = null,
    rename_after_load: bool = false,
    scroll: f32 = 0,
    scroll_target: f32 = 0,
    status: App.Status = .idle,
    /// 回收站视图的条目（binview.zig）和打开着的压缩包（zipview.zig），跟着标签页走
    bin_items: @import("binview.zig").Items = .empty,
    zip: ?*@import("../platform/win/ziparchive.zig").Archive = null,
    /// 最近使用的文件 / 主文件夹的条目（recentview.zig），主文件夹前面有几项是快速访问的文件夹
    recent: ?@import("../platform/win/recent.zig").Items = null,
    home_quick: u32 = 0,
    home_fav: u32 = 0,
    /// 哪些子文件夹的大小已经算好（放在 list 的 size 列里）
    dir_known: std.DynamicBitSetUnmanaged = .{},
    /// 分组依据和分好的组（groupview.zig）
    group_by: core.groups.Key = .none,
    groups: std.ArrayList(core.groups.Group) = .empty,
    /// 列标题的筛选（colfilter.zig）
    col_filter: @import("colfilter.zig").State = .{},

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        s.col_filter.deinit(gpa);
        s.groups.deinit(gpa);
        s.dir_known.deinit(gpa);
        @import("../platform/win/recyclebin.zig").freeItems(gpa, &s.bin_items);
        if (s.zip) |z| z.close();
        if (s.recent) |*r| r.deinit();
        s.path.deinit(gpa);
        for (s.back.items) |p| gpa.free(p);
        s.back.deinit(gpa);
        for (s.forward.items) |p| gpa.free(p);
        s.forward.deinit(gpa);
        s.list.deinit(gpa);
        s.selected.deinit(gpa);
        s.select_after_load.deinit(gpa);
        for (s.keep_selected.items) |n| gpa.free(n);
        s.keep_selected.deinit(gpa);
    }
};

/// 把 App 的当前标签页字段和 `s` 交换。
pub fn swap(self: *App, s: *State) void {
    const info = @typeInfo(State).@"struct";
    inline for (info.field_names, info.field_types) |name, T| {
        std.mem.swap(T, &@field(self, name), &@field(s, name));
    }
}

pub const Tabs = struct {
    /// 当前标签页对应的那一项是空的（数据在 App 里）。
    items: std.ArrayList(State) = .empty,
    active: usize = 0,
    /// 最近关掉的标签页的路径（Ctrl+Shift+T 按后关先开的顺序重新打开），最多记 `max_closed` 个
    closed: std.ArrayList([]u16) = .empty,
    /// 正按着拖动的标签页（拖过别的标签页就和它换位置，和浏览器一样）
    drag: ?usize = null,

    pub fn init(t: *Tabs, gpa: std.mem.Allocator) !void {
        try t.items.append(gpa, .{});
    }
};

/// 标签页的标题：文件夹名（根目录显示 “C:”，UNC 显示 “\\server\share”）。
fn titleOf(path: []const u16) []const u16 {
    if (path.len == 0) return L("此电脑");
    if (@import("../platform/win/wsl.zig").isRoot(path)) return @import("../platform/win/wsl.zig").label;
    var it = core.path.crumbs(path);
    var last: []const u16 = path;
    while (it.next()) |c| last = path[c.label_start..c.label_end];
    return last;
}

pub fn pathOf(self: *const App, i: usize) []const u16 {
    return tabPath(self, i);
}

fn tabPath(self: *const App, i: usize) []const u16 {
    return if (i == self.tabs.active) self.path.items else self.tabs.items.items[i].path.items;
}

pub fn count(self: *const App) usize {
    return self.tabs.items.items.len;
}

/// 切到第 i 个标签页。
pub fn activate(self: *App, i: usize) void {
    if (i == self.tabs.active or i >= count(self)) return;
    @import("searchbox.zig").reset(self); // 搜索不跟着标签页走：切回来时显示文件夹本身
    self.endRename(false);
    self.loader.invalidate(); // 丢弃正在进行的扫描结果
    self.stopWatcher();
    self.notice.clearRetainingCapacity();
    swap(self, &self.tabs.items.items[self.tabs.active]);
    self.tabs.active = i;
    swap(self, &self.tabs.items.items[i]);
    afterSwitch(self);
}

/// 切过来以后：更新标题和地址栏，重新监视目录，静默重扫（期间文件夹可能变了）。
fn afterSwitch(self: *App) void {
    self.updateTitle();
    @import("address.zig").rebuild(self);
    if (self.path.items.len == 0) {
        self.loadDrives() catch |e| self.report(e);
    } else {
        self.restartWatcher();
        if (self.list.len() == 0) self.status = .loading;
        self.refreshSilent();
    }
    self.invalidate();
}

/// 在当前标签页后面打开一个新标签页并切过去。
pub fn open(self: *App, path: []const u16) void {
    const at = self.tabs.active + 1;
    var fresh: State = .{};
    fresh.path.appendSlice(self.gpa, path) catch return;
    self.tabs.items.insert(self.gpa, at, fresh) catch {
        fresh.deinit(self.gpa);
        return;
    };
    @import("searchbox.zig").reset(self);
    self.endRename(false);
    self.loader.invalidate();
    self.stopWatcher();
    self.notice.clearRetainingCapacity();
    swap(self, &self.tabs.items.items[self.tabs.active]);
    self.tabs.active = at;
    swap(self, &self.tabs.items.items[at]);
    self.updateTitle();
    @import("address.zig").rebuild(self);
    const p = self.gpa.dupe(u16, self.path.items) catch return;
    defer self.gpa.free(p);
    self.navigate(p, .no_history) catch |e| self.report(e);
    self.invalidate();
}

const max_closed = 20;

fn rememberClosed(self: *App, i: usize) void {
    const p = self.gpa.dupe(u16, tabPath(self, i)) catch return;
    if (self.tabs.closed.items.len >= max_closed) self.gpa.free(self.tabs.closed.orderedRemove(0));
    self.tabs.closed.append(self.gpa, p) catch self.gpa.free(p);
}

/// 重新打开最近关掉的标签页（Ctrl+Shift+T）。
pub fn reopenClosed(self: *App) void {
    const p = self.tabs.closed.pop() orelse return;
    defer self.gpa.free(p);
    open(self, p);
}

/// 关闭第 i 个标签页。关掉最后一个就关窗口。
pub fn close(self: *App, i: usize) void {
    if (count(self) <= 1) {
        _ = win32.PostMessageW(self.hwnd, win32.WM_CLOSE, 0, 0);
        return;
    }
    rememberClosed(self, i);
    if (i == self.tabs.active) {
        // 切到右边那个（没有就左边），再关掉原来的
        const next = if (i + 1 < count(self)) i + 1 else i - 1;
        activate(self, next);
    }
    var s = self.tabs.items.orderedRemove(i);
    s.deinit(self.gpa);
    if (self.tabs.active > i) self.tabs.active -= 1;
    self.invalidate();
}

/// 关闭第 i 个以外的所有标签页（右键菜单“关闭其他标签页”）。
pub fn closeOthers(self: *App, i: usize) void {
    activate(self, i);
    var k = count(self);
    while (k > 0) {
        k -= 1;
        if (k != self.tabs.active) close(self, k);
    }
}

/// 关闭第 i 个右边的所有标签页。
pub fn closeRight(self: *App, i: usize) void {
    if (self.tabs.active > i) activate(self, i);
    while (count(self) > i + 1) close(self, count(self) - 1);
}

/// 复制第 i 个标签页：紧挨着它新开一个，打开同一个文件夹。
pub fn duplicate(self: *App, i: usize) void {
    activate(self, i);
    openCurrent(self);
}

/// 把第 `from` 个标签页挪到第 `to` 个位置（拖动标签页排序）。
pub fn move(self: *App, from: usize, to: usize) void {
    const n = count(self);
    if (from >= n or to >= n or from == to) return;
    const s = self.tabs.items.orderedRemove(from);
    self.tabs.items.insert(self.gpa, to, s) catch return; // 刚删掉一个，容量够，不会失败
    const a = self.tabs.active;
    self.tabs.active = if (a == from) to else if (from < a and to >= a) a - 1 else if (from > a and to <= a) a + 1 else a;
    self.invalidate();
}

const cmd_new = 1;
const cmd_duplicate = 2;
const cmd_window = 3;
const cmd_close = 4;
const cmd_close_others = 5;
const cmd_close_right = 6;
const cmd_reopen = 7;

/// 标签页的右键菜单（和 Windows 11 资源管理器的一样，再加“重新打开关闭的标签页”）。
pub fn contextMenu(self: *App, i: usize, pt: win32.POINT) void {
    const menu = win32.CreatePopupMenu() orelse return;
    defer _ = win32.DestroyMenu(menu);
    const gray: u32 = 0x1; // MF_GRAYED
    _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_new, L("新建标签页\tCtrl+T"));
    _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_duplicate, L("复制标签页"));
    _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_window, L("在新窗口中打开"));
    _ = win32.AppendMenuW(menu, win32.MF_SEPARATOR, 0, null);
    _ = win32.AppendMenuW(menu, win32.MF_STRING, cmd_close, L("关闭标签页\tCtrl+W"));
    _ = win32.AppendMenuW(menu, win32.MF_STRING | (if (count(self) > 1) 0 else gray), cmd_close_others, L("关闭其他标签页"));
    _ = win32.AppendMenuW(menu, win32.MF_STRING | (if (i + 1 < count(self)) 0 else gray), cmd_close_right, L("关闭右侧的标签页"));
    _ = win32.AppendMenuW(menu, win32.MF_SEPARATOR, 0, null);
    _ = win32.AppendMenuW(menu, win32.MF_STRING | (if (self.tabs.closed.items.len > 0) 0 else gray), cmd_reopen, L("重新打开关闭的标签页\tCtrl+Shift+T"));
    const cmd = win32.TrackPopupMenuEx(menu, win32.TPM_RETURNCMD | win32.TPM_RIGHTBUTTON, pt.x, pt.y, self.hwnd, null);
    switch (cmd) {
        cmd_new => openCurrent(self),
        cmd_duplicate => duplicate(self, i),
        cmd_window => self.newWindowAt(tabPath(self, i)),
        cmd_close => close(self, i),
        cmd_close_others => closeOthers(self, i),
        cmd_close_right => closeRight(self, i),
        cmd_reopen => reopenClosed(self),
        else => {},
    }
}

pub fn cycle(self: *App, delta: isize) void {
    const n: isize = @intCast(count(self));
    const i = @mod(@as(isize, @intCast(self.tabs.active)) + delta, n);
    activate(self, @intCast(i));
}

// ---------------------------------------------------------------- 几何、命中、绘制

fn tabWidth(self: *const App) f32 {
    const n: f32 = @floatFromInt(count(self));
    const avail = self.width - x0 - new_w - 140; // 右边留出拖动窗口的空白
    return std.math.clamp(avail / n, tab_min_w, tab_max_w);
}

fn tabRect(self: *const App, i: usize) d2d.RectF {
    const w = tabWidth(self);
    const l = x0 + @as(f32, @floatFromInt(i)) * w;
    return .{ .left = l, .top = 6, .right = l + w, .bottom = height };
}

fn closeRect(tab: d2d.RectF) d2d.RectF {
    const c = (tab.top + tab.bottom) / 2;
    return .{ .left = tab.right - 30, .top = c - 12, .right = tab.right - 6, .bottom = c + 12 };
}

fn newRect(self: *const App) d2d.RectF {
    const l = x0 + @as(f32, @floatFromInt(count(self))) * tabWidth(self) + 4;
    const c = (6 + height) / 2;
    return .{ .left = l, .top = c - 14, .right = l + 28, .bottom = c + 14 };
}

fn inRect(r: d2d.RectF, x: f32, y: f32) bool {
    return x >= r.left and x < r.right and y >= r.top and y < r.bottom;
}

pub fn hitTest(self: *const App, x: f32, y: f32) App.Hit {
    for (0..count(self)) |i| {
        const r = tabRect(self, i);
        if (!inRect(r, x, y)) continue;
        if (inRect(closeRect(r), x, y)) return .{ .tab_close = @intCast(i) };
        return .{ .tab = @intCast(i) };
    }
    if (inRect(newRect(self), x, y)) return .tab_new;
    return .none;
}

/// 拖动标签页：鼠标横向移到哪个标签页的位置，就把拖着的挪到那里。返回 true 表示在拖。
pub fn dragTo(self: *App, x: f32) bool {
    const from = self.tabs.drag orelse return false;
    self.invalidate(); // 拖出标签栏时要画跟着鼠标的标签页
    const w = tabWidth(self);
    if (w <= 0) return true;
    const pos = (x - x0) / w;
    const to: usize = if (pos < 0) 0 else @min(count(self) - 1, @as(usize, @intFromFloat(pos)));
    if (to != from) {
        move(self, from, to);
        self.tabs.drag = to;
    }
    return true;
}

/// 拖着标签页离开标签栏多远算“拖出来”（松开就拆成新窗口，和 Windows 11 资源管理器一样）。
const tear_dist: f32 = 48;

/// 正在把标签页拖出标签栏（只剩一个标签页时不拆）。
pub fn tearing(self: *const App, y: f32) bool {
    if (self.tabs.drag == null or count(self) < 2) return false;
    return y > height + tear_dist or y < -tear_dist;
}

/// 松开鼠标时：松在另一个 zfe 窗口上就把这个标签页交给那个窗口（它在新标签页里打开），
/// 否则拖出了标签栏就在新窗口里打开；两种情况都关掉原来的标签页（只剩一个标签页时就关窗口）。
/// 返回 true 表示拆了。
pub fn dropOut(self: *App, y: f32) bool {
    const i = self.tabs.drag orelse return false;
    const p = self.gpa.dupe(u16, tabPath(self, i)) catch return false;
    defer self.gpa.free(p);
    if (otherWindowAtCursor(self)) |w| if (handOver(w, p)) {
        close(self, i);
        return true;
    };
    if (!tearing(self, y)) return false;
    // 新窗口的标题栏放在松开的地方（左上角往左上挪一点，鼠标大致落在标签栏上）
    var pt: win32.POINT = .{ .x = @intFromFloat((self.mouse_x - 60) * self.dpi / 96), .y = @intFromFloat((y - 16) * self.dpi / 96) };
    _ = win32.ClientToScreen(self.hwnd, &pt);
    self.newWindowPos(p, pt);
    close(self, i);
    return true;
}

/// WM_COPYDATA 的 dwData：“把这个文件夹开成标签页”（"zfet"）
pub const copydata_tab: usize = 0x7A666574;

/// 鼠标下面是不是另一个 zfe 窗口（按窗口类名认）。
fn otherWindowAtCursor(self: *const App) ?win32.HWND {
    var pt: win32.POINT = undefined;
    if (!win32.GetCursorPos(&pt).toBool()) return null;
    // 拖的时候自己的窗口可能正好盖在目标上面（新拆出来的窗口常常叠在原窗口上），WindowFromPoint 只会给自己；
    // 所以按 Z 顺序从上往下找第一个包含光标的可见顶层窗口，跳过自己。它是别的程序的窗口就不算。
    var w = win32.GetTopWindow(null);
    var guard: usize = 0;
    while (w) |h| : (w = win32.GetWindow(h, win32.GW_HWNDNEXT)) {
        guard += 1;
        if (guard > 4096) return null;
        if (h == self.hwnd) continue;
        if (!win32.IsWindowVisible(h).toBool() or win32.IsIconic(h).toBool()) continue;
        var cloaked: u32 = 0;
        if (win32.DwmGetWindowAttribute(h, win32.DWMWA_CLOAKED, &cloaked, 4) >= 0 and cloaked != 0) continue;
        var r: win32.RECT = undefined;
        if (!win32.GetWindowRect(h, &r).toBool()) continue;
        if (pt.x < r.left or pt.x >= r.right or pt.y < r.top or pt.y >= r.bottom) continue;
        var cls: [32]u16 = undefined;
        const n = win32.GetClassNameW(h, &cls, cls.len);
        if (n <= 0 or !std.mem.eql(u16, cls[0..@intCast(n)], App.class_name)) return null;
        return h;
    }
    return null;
}

/// 用 WM_COPYDATA 把路径交给窗口 `w`；对方收下了返回 true。
fn handOver(w: win32.HWND, path: []const u16) bool {
    const cd: win32.COPYDATASTRUCT = .{ .dwData = copydata_tab, .cbData = @intCast(path.len * 2), .lpData = path.ptr };
    var result: usize = 0;
    if (win32.SendMessageTimeoutW(w, win32.WM_COPYDATA, 0, @bitCast(@intFromPtr(&cd)), win32.SMTO_ABORTIFHUNG, 3000, &result) == 0) return false;
    if (result != 1) return false;
    _ = win32.SetForegroundWindow(w);
    return true;
}

/// 收到别的 zfe 窗口交过来的标签页（WM_COPYDATA）：在新标签页里打开。认得返回 true。
pub fn onCopyData(self: *App, cd: *const win32.COPYDATASTRUCT) bool {
    if (cd.dwData != copydata_tab) return false;
    if (cd.cbData == 0 or cd.cbData % 2 != 0 or cd.cbData > 32767 * 2) return false;
    const src = cd.lpData orelse return false;
    const bytes: [*]const u8 = @ptrCast(src);
    const path = self.gpa.alloc(u16, cd.cbData / 2) catch return false;
    defer self.gpa.free(path);
    @memcpy(std.mem.sliceAsBytes(path), bytes[0..cd.cbData]);
    if (std.mem.indexOfScalar(u16, path, 0) != null) return false;
    open(self, path);
    return true;
}

/// 拖出标签栏时，被拖的标签页画在鼠标旁边（最后画，盖在最上面）。
pub fn paintTear(self: *App, p: App.Painter) void {
    if (!tearing(self, self.mouse_y)) return;
    const i = self.tabs.drag.?;
    const pal = self.pal;
    const w = tabWidth(self);
    const r: d2d.RectF = .{ .left = self.mouse_x - 24, .top = self.mouse_y - 16, .right = self.mouse_x - 24 + w, .bottom = self.mouse_y + 16 };
    var k: f32 = 1;
    while (k <= 4) : (k += 1) p.fillRound(.{ .left = r.left - k, .top = r.top - k + 2, .right = r.right + k, .bottom = r.bottom + k + 2 }, 8 + k, .{ .r = 0, .g = 0, .b = 0, .a = if (pal.dark) 0.10 else 0.035 });
    p.fillRound(r, 8, pal.toolbar);
    p.strokeRound(App.insetRect(r, 0.5), 8, pal.accent, 1);
    paintIcon(self, p, tabPath(self, i), r.left + 12, (r.top + r.bottom) / 2);
    p.text(titleOf(tabPath(self, i)), self.gfx.text, .{ .left = r.left + 36, .top = r.top, .right = r.right - 8, .bottom = r.bottom }, pal.text);
}

pub fn onMouseDown(self: *App, hit: App.Hit) void {
    switch (hit) {
        .tab => |i| {
            activate(self, i);
            self.tabs.drag = self.tabs.active;
            _ = win32.SetCapture(self.hwnd);
        },
        .tab_close => |i| close(self, i),
        .tab_new => openCurrent(self),
        else => {},
    }
}

/// 新标签页打开当前文件夹（和资源管理器的 Ctrl+T 一样）。
pub fn openCurrent(self: *App) void {
    const p = self.gpa.dupe(u16, self.path.items) catch return;
    defer self.gpa.free(p);
    open(self, p);
}

pub fn paint(self: *App, p: App.Painter, hit: App.Hit) void {
    const pal = self.pal;
    // Mica 打开时这里保持透明（App.paint 已经清成全透明）
    if (!self.mica) p.fill(.{ .left = 0, .top = 0, .right = self.width, .bottom = height }, pal.tabstrip);
    for (0..count(self)) |i| {
        const r = tabRect(self, i);
        const active = i == self.tabs.active;
        const hovered = (hit == .tab and hit.tab == i) or (hit == .tab_close and hit.tab_close == i);
        if (active) {
            // 当前标签页和下面的工具栏同色，连成一体
            p.fillRound(.{ .left = r.left, .top = r.top, .right = r.right, .bottom = r.bottom + 8 }, 8, pal.toolbar);
        } else {
            if (hovered) p.fillRound(App.insetRect(.{ .left = r.left, .top = r.top, .right = r.right, .bottom = r.bottom - 3 }, 1), 6, pal.hover);
            // 相邻的非当前标签页之间一条短竖线
            const next_active = i + 1 == self.tabs.active;
            if (i + 1 < count(self) and !next_active) p.vline(r.right - 0.5, r.top + 9, r.bottom - 9, pal.line);
        }
        paintIcon(self, p, tabPath(self, i), r.left + 12, (r.top + r.bottom) / 2);
        const cr = closeRect(r);
        p.text(titleOf(tabPath(self, i)), self.gfx.text, .{ .left = r.left + 36, .top = r.top, .right = cr.left - 2, .bottom = r.bottom }, pal.text);
        if (active or hovered) {
            if (hit == .tab_close and hit.tab_close == i) p.fillRound(cr, App.corner, pal.hover);
            glyph(self, p, 0xE711, L("×"), cr, pal.text2); // Cancel
        }
    }
    const nr = newRect(self);
    if (hit == .tab_new) p.fillRound(nr, App.corner, pal.hover);
    glyph(self, p, 0xE710, L("+"), nr, pal.text2); // Add
}

fn paintIcon(self: *App, p: App.Painter, path: []const u16, x: f32, y: f32) void {
    const ids = @import("icons.zig").namespace;
    const wsl = @import("../platform/win/wsl.zig");
    const id: ?[]const u16 = if (path.len == 0) ids.this_pc else if (@import("recentview.zig").isHomePath(path)) ids.home else if (@import("galleryview.zig").isGalleryPath(path)) ids.gallery else if (@import("binview.zig").isBinPath(path)) ids.recycle_bin else if (@import("networkview.zig").isNetworkPath(path)) ids.network else if (std.mem.eql(u16, path, @import("libview.zig").root)) ids.libraries else if (wsl.isRoot(path)) wsl.shell_id else null;
    if (id) |sid| {
        if (self.drawSystemIcon(p, .{ .kind = .shell, .id = sid }, x, y, 1)) return;
    } else if (core.path.kind(path) == .drive_root) {
        if (self.drawSystemIcon(p, .{ .kind = .drive, .id = path[0..2] }, x, y, 1)) return;
    } else if (self.drawSystemIcon(p, .{ .kind = .folder }, x, y, 1)) return;
    App.drawFolderIcon(p, self.pal, x, y);
}

fn glyph(self: *App, p: App.Painter, code: u16, fallback: []const u16, r: d2d.RectF, c: d2d.ColorF) void {
    if (self.gfx.chevron) |f| {
        const g = [1]u16{code};
        p.text(&g, f, r, c);
    } else {
        p.text(fallback, self.gfx.hint, r, c);
    }
}
